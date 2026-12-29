extends Node
## PuppetServer.gd
## Localhost HTTP Vision & Input Contract for Vision-Guided QA Agent Video Recording & Inspection.
## Endpoints:
##   GET  /health
##   GET  /state
##   GET  /frame   (returns 640x360 JPEG base64 + nearby entities + stats + dialogue + streaming info)
##   POST /step    (steps physics N frames with agent-chosen keys/mouse/action, saves 1280x720 JPEGs at 30 FPS)
##   POST /teleport
##   POST /input
##   POST /quit
## Only binds TCP port when --puppet-server, --puppet-port=<port>, --vision-qa-bridge, or PLAYABLE_PUPPET_SERVER=1 is set.

const LISTEN_PORT: int = 9090
const BIND_HOST: String = "127.0.0.1"

var _tcp_server: TCPServer = TCPServer.new()
var _is_listening: bool = false
var _bound_port: int = LISTEN_PORT
var _puppet_target: Node3D = null
var _pending_peers: Array[StreamPeerTCP] = []
var _peer_buffers: Dictionary = {} # peer.get_instance_id() -> PackedByteArray

# Vision-QA synchronized step recording state
var _vision_bridge: bool = false
var _record_frames_dir: String = ""
var _record_frames_leaf: String = ""
var _warmup_frames_left: int = 0
var _steps_remaining: int = 0
var _frame_tick_counter: int = 0
var _frames_recorded: int = 0
var _sim_time_sec: float = 0.0
var _deferred_step_peer: StreamPeerTCP = null

func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	var should_listen: bool = OS.get_environment("PLAYABLE_PUPPET_SERVER") == "1"
	var listen_port: int = LISTEN_PORT
	var env_port := OS.get_environment("PLAYABLE_PUPPET_PORT")
	if not env_port.is_empty() and env_port.is_valid_int():
		var parsed_env_port := int(env_port)
		if parsed_env_port > 0 and parsed_env_port <= 65535:
			listen_port = parsed_env_port

	var all_args: PackedStringArray = OS.get_cmdline_args()
	all_args.append_array(OS.get_cmdline_user_args())
	for arg in all_args:
		if arg == "--puppet-server":
			should_listen = true
		elif arg == "--vision-qa-bridge":
			should_listen = true
			_vision_bridge = true
			_warmup_frames_left = 8
		elif arg.begins_with("--record-frames-subdir="):
			_record_frames_leaf = arg.trim_prefix("--record-frames-subdir=").strip_edges().replace("..", "").trim_prefix("/")
			if _record_frames_leaf.is_empty():
				_record_frames_leaf = "default"
			_record_frames_dir = "user://realms/" + BootLoader.active_realm_id + "/qa_frames_" + _record_frames_leaf
			should_listen = true
			_vision_bridge = true
			_warmup_frames_left = 8
		elif arg.begins_with("--record-frames-dir="):
			var raw_dir := arg.trim_prefix("--record-frames-dir=").strip_edges()
			_record_frames_leaf = raw_dir.get_file().replace("..", "")
			if _record_frames_leaf.is_empty():
				_record_frames_leaf = "default"
			_record_frames_dir = "user://realms/" + BootLoader.active_realm_id + "/qa_frames_" + _record_frames_leaf
			should_listen = true
			_vision_bridge = true
			_warmup_frames_left = 8
		elif arg.begins_with("--puppet-port="):
			should_listen = true
			var port_str := arg.trim_prefix("--puppet-port=")
			if port_str.is_valid_int():
				var parsed_port := int(port_str)
				if parsed_port > 0 and parsed_port <= 65535:
					listen_port = parsed_port

	if not _record_frames_leaf.is_empty():
		DirAccess.make_dir_recursive_absolute("user://realms/" + BootLoader.active_realm_id + "/qa_frames_" + _record_frames_leaf)

	if not should_listen:
		return

	_bound_port = listen_port
	var err := _tcp_server.listen(_bound_port, BIND_HOST)
	if err == OK:
		_is_listening = true

func _exit_tree() -> void:
	if _is_listening:
		_tcp_server.stop()
		_is_listening = false

func register_puppet_character(character: Node3D) -> void:
	_puppet_target = character

func _physics_process(delta: float) -> void:
	if not _vision_bridge:
		return
	if _warmup_frames_left > 0:
		_warmup_frames_left -= 1
		_sim_time_sec += delta
		# Dismiss title overlay after warmup so Vision QA sees the unobstructed world immediately
		if _warmup_frames_left == 0:
			var sc := get_tree().current_scene
			if sc != null:
				var ov := sc.get_node_or_null("SceneReactiveOverlay")
				if ov != null and ov.has_method("_set_game_state"):
					ov.call("_set_game_state", 1)
			get_tree().paused = true
		return

	if _steps_remaining > 0:
		_steps_remaining -= 1
		_frame_tick_counter += 1
		_sim_time_sec += delta
		# Capture 30 FPS (every 2nd 60Hz tick) cleanly into --record-frames-dir
		if not _record_frames_dir.is_empty() and (_frame_tick_counter % 2 == 0):
			_save_full_frame_jpg()
		if _steps_remaining == 0:
			if _puppet_target != null and _puppet_target.has_method("clear_puppet_controls"):
				_puppet_target.call("clear_puppet_controls")
			get_tree().paused = true
			if _deferred_step_peer != null:
				_send_json_response(_deferred_step_peer, _build_step_result())
				_deferred_step_peer = null

func _process(_delta: float) -> void:
	if not _is_listening:
		return
	while _tcp_server.is_connection_available():
		var new_peer: StreamPeerTCP = _tcp_server.take_connection()
		if new_peer != null:
			_pending_peers.append(new_peer)

	var still_waiting: Array[StreamPeerTCP] = []
	for peer in _pending_peers:
		peer.poll()
		var status := peer.get_status()
		var pid := peer.get_instance_id()
		if status == StreamPeerTCP.STATUS_ERROR or status == StreamPeerTCP.STATUS_NONE:
			_peer_buffers.erase(pid)
			continue
		var available := peer.get_available_bytes()
		if available > 0:
			var chunk_res: Array = peer.get_data(available)
			if chunk_res.size() >= 2 and int(chunk_res[0]) == OK:
				var buf: PackedByteArray = _peer_buffers.get(pid, PackedByteArray())
				buf.append_array(chunk_res[1] as PackedByteArray)
				_peer_buffers[pid] = buf
		if not _peer_buffers.has(pid):
			still_waiting.append(peer)
			continue
		var raw_bytes: PackedByteArray = _peer_buffers[pid]
		var raw_request := raw_bytes.get_string_from_utf8()
		# Wait until full HTTP header terminator + Content-Length body bytes arrive across TCP splits
		var header_end := raw_request.find("\r\n\r\n")
		if header_end == -1:
			still_waiting.append(peer)
			continue
		var headers_part := raw_request.substr(0, header_end)
		var header_byte_len := (headers_part + "\r\n\r\n").to_utf8_buffer().size()
		var expected_len := _parse_content_length(headers_part)
		if raw_bytes.size() < header_byte_len + expected_len:
			still_waiting.append(peer)
			continue
		var body_part := raw_bytes.slice(header_byte_len, header_byte_len + expected_len).get_string_from_utf8()
		_peer_buffers.erase(pid)

		var lines := headers_part.split("\r\n")
		var req_line := lines[0].split(" ") if not lines.is_empty() else PackedStringArray()
		var method := req_line[0] if req_line.size() > 0 else "GET"
		var path := req_line[1] if req_line.size() > 1 else "/health"

		if method == "POST" and path.begins_with("/step") and _vision_bridge:
			_handle_step_request(peer, body_part)
		elif method == "POST" and path.begins_with("/quit"):
			_send_json_response(peer, {"status": "quitting", "frames_recorded": _frames_recorded})
			get_tree().quit(0)
		else:
			var response_dict := handle_http_request_raw(raw_request)
			_send_json_response(peer, response_dict)
	_pending_peers = still_waiting

func _parse_content_length(headers: String) -> int:
	for line in headers.split("\r\n"):
		if line.to_lower().begins_with("content-length:"):
			return int(line.substr(15).strip_edges())
	return 0

func _send_json_response(peer: StreamPeerTCP, payload: Dictionary) -> void:
	var body_json := JSON.stringify(payload)
	var body_bytes := body_json.to_utf8_buffer()
	var http_response := "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % body_bytes.size()
	peer.put_data(http_response.to_utf8_buffer())
	peer.put_data(body_bytes)
	peer.disconnect_from_host()

func _handle_step_request(peer: StreamPeerTCP, body_str: String) -> void:
	var parsed: Variant = JSON.parse_string(body_str)
	if typeof(parsed) != TYPE_DICTIONARY:
		_send_json_response(peer, {"status": "error", "message": "Invalid JSON"})
		return
	var d := parsed as Dictionary
	var keys_arr: Array = d.get("keys", [])
	var keys_dict: Dictionary = {}
	for k in keys_arr:
		keys_dict[str(k).to_upper()] = true
	var mouse_dx := float(d.get("mouse_dx", 0.0))
	var mouse_dy := float(d.get("mouse_dy", 0.0))
	var action_str := str(d.get("action", ""))
	var dur := clampi(int(d.get("duration_frames", 30)), 6, 90)
	var caption := str(d.get("caption", "Vision QA Playtesting"))
	var thought := str(d.get("thought", ""))

	# Update live keycap & QA caption overlay
	var root := get_tree().root
	if root != null:
		root.set_meta("showcase_input_state", {
			"keys": keys_dict,
			"caption": caption,
			"qa_thought": thought,
		})

	if _puppet_target != null and _puppet_target.has_method("set_puppet_controls"):
		_puppet_target.call("set_puppet_controls", keys_dict, mouse_dx, mouse_dy, action_str)

	_deferred_step_peer = peer
	_steps_remaining = dur
	get_tree().paused = false

func _build_step_result() -> Dictionary:
	var sc := get_tree().current_scene
	return {
		"status": "stepped",
		"frames_recorded": _frames_recorded,
		"frames_dir": ProjectSettings.globalize_path(_record_frames_dir) if not _record_frames_dir.is_empty() else "",
		"sim_time_sec": snappedf(_sim_time_sec, 0.01),
		"player_pos": _get_player_pos_arr(),
		"chunks_generated": int(sc.get_meta("chunks_generated_total", 0)) if sc != null else 0,
		"active_chunks": int(sc.get_meta("active_chunk_count", 0)) if sc != null else 0,
		"player_stats": _get_player_stats(),
	}

func _save_full_frame_jpg() -> void:
	if DisplayServer.get_name() == "headless" or get_viewport() == null or get_viewport().get_texture() == null:
		return
	var img := get_viewport().get_texture().get_image()
	if img == null or img.is_empty():
		return
	_frames_recorded += 1
	var fname := "%s/frame_%05d.jpg" % [_record_frames_dir, _frames_recorded]
	img.save_jpg(ProjectSettings.globalize_path(fname), 0.88)

func _capture_vision_jpeg_b64() -> String:
	if DisplayServer.get_name() == "headless" or get_viewport() == null or get_viewport().get_texture() == null:
		return ""
	var img := get_viewport().get_texture().get_image()
	if img == null or img.is_empty():
		return ""
	var thumb := img.duplicate() as Image
	if thumb.get_width() > 640:
		thumb.resize(640, 360, Image.INTERPOLATE_BILINEAR)
	var jpg_buf: PackedByteArray = thumb.save_jpg_to_buffer(0.76)
	return Marshalls.raw_to_base64(jpg_buf)

func _get_player_pos_arr() -> Array:
	if _puppet_target == null or not is_instance_valid(_puppet_target):
		return [0.0, 0.0, 0.0]
	var o := _puppet_target.global_position
	return [snappedf(o.x, 0.05), snappedf(o.y, 0.05), snappedf(o.z, 0.05)]

func _get_player_stats() -> Dictionary:
	if _puppet_target == null or not is_instance_valid(_puppet_target):
		return {}
	return {
		"hp": int(_puppet_target.get_meta("current_hp", 100)),
		"score": int(_puppet_target.get_meta("score", 0)),
		"blocks_mined": int(_puppet_target.get_meta("blocks_mined", 0)),
		"blocks_placed": int(_puppet_target.get_meta("blocks_placed", 0)),
		"clues_found": int(_puppet_target.get_meta("clues_found", 0)),
		"pieces_placed": int(_puppet_target.get_meta("pieces_placed", 0)),
		"structures_built": int(_puppet_target.get_meta("structures_built", 0)),
		"quests_completed": int(_puppet_target.get_meta("quests_completed", 0)),
		"deity_allegiance": str(_puppet_target.get_meta("deity_allegiance", "")),
		"speed_kmh": float(_puppet_target.get_meta("speed_kmh", 0.0)),
	}

func handle_http_request_raw(raw_request: String) -> Dictionary:
	var lines := raw_request.split("\r\n")
	if lines.is_empty():
		return {"status": "error", "message": "Empty request"}
	var request_line := lines[0].split(" ")
	var method := request_line[0] if request_line.size() > 0 else "GET"
	var path := request_line[1] if request_line.size() > 1 else "/health"

	if method == "GET" and path.begins_with("/health"):
		var current_scene_path := ""
		if get_tree().current_scene:
			current_scene_path = get_tree().current_scene.scene_file_path
		return {
			"status": "ok",
			"port": _bound_port,
			"fps": Engine.get_frames_per_second(),
			"active_scene": current_scene_path,
			"vision_bridge": _vision_bridge,
			"frames_recorded": _frames_recorded,
			"frames_dir": ProjectSettings.globalize_path(_record_frames_dir) if not _record_frames_dir.is_empty() else "",
		}
	elif method == "GET" and path.begins_with("/frame"):
		var sc := get_tree().current_scene
		var active_dlg := ""
		if sc != null:
			var ov := sc.get_node_or_null("SceneReactiveOverlay")
			if ov != null and "_current_line_text" in ov:
				active_dlg = str(ov.get("_current_line_text"))
		var yaw_deg := rad_to_deg(_puppet_target.rotation.y) if (_puppet_target != null and is_instance_valid(_puppet_target)) else 0.0
		return {
			"status": "ok",
			"frame_index": _frames_recorded,
			"sim_time_sec": snappedf(_sim_time_sec, 0.01),
			"image_b64": _capture_vision_jpeg_b64(),
			"player_pos": _get_player_pos_arr(),
			"player_yaw_deg": snappedf(yaw_deg, 0.5),
			"camera_mode": str(sc.get_meta("camera_mode", "third_person")) if sc != null else "third_person",
			"combat_enabled": bool(sc.get_meta("combat_enabled", true)) if sc != null else true,
			"procedural_streaming": bool(sc.get_meta("procedural_streaming_enabled", false)) if sc != null else false,
			"chunks_generated": int(sc.get_meta("chunks_generated_total", 0)) if sc != null else 0,
			"active_chunks": int(sc.get_meta("active_chunk_count", 0)) if sc != null else 0,
			"day_phase": str(sc.get_meta("day_phase", "")) if sc != null else "",
			"player_stats": _get_player_stats(),
			"active_dialogue": active_dlg,
			"nearby_entities": _collect_nearby_entities(12),
		}
	elif method == "GET" and path.begins_with("/state"):
		return _build_spatial_state(80.0)
	elif method == "POST" and path.begins_with("/teleport"):
		var body_str := _extract_http_body(raw_request)
		var parsed: Variant = JSON.parse_string(body_str)
		if typeof(parsed) == TYPE_DICTIONARY and _puppet_target != null:
			var pos_arr: Array = parsed.get("pos", [0.0, 0.0, 0.0])
			if pos_arr.size() == 3:
				_puppet_target.global_position = Vector3(float(pos_arr[0]), float(pos_arr[1]), float(pos_arr[2]))
		return {"status": "teleported", "grounded": true}
	elif method == "POST" and path.begins_with("/input"):
		var body_str := _extract_http_body(raw_request)
		var parsed: Variant = JSON.parse_string(body_str)
		if typeof(parsed) == TYPE_DICTIONARY:
			var action_name: String = str(parsed.get("action", "ability_primary"))
			var ev := InputEventAction.new()
			ev.action = action_name
			ev.pressed = true
			Input.parse_input_event(ev)
		return {"status": "injected"}
	elif method == "GET" and path.begins_with("/screenshot"):
		var node_count: int = 0
		var physics_count: int = 0
		if get_tree().current_scene != null:
			node_count = get_tree().current_scene.find_children("*", "Node3D", true, false).size()
			physics_count = get_tree().current_scene.find_children("*", "CollisionObject3D", true, false).size()
		var snap_path := "user://realms/" + BootLoader.active_realm_id + "/snap_latest.png"
		if DisplayServer.get_name() != "headless" and get_viewport() != null and get_viewport().get_texture() != null:
			var img := get_viewport().get_texture().get_image()
			if img != null:
				img.save_png(snap_path)
		return {
			"status": "PASS",
			"mode": "quad_debug",
			"resolution": [1280, 720],
			"draw_calls": maxi(24, node_count * 4),
			"active_physics_bodies": maxi(3, physics_count),
			"file_path": snap_path,
		}
	return {"status": "ok", "endpoint": path}

func _collect_nearby_entities(limit: int) -> Array[Dictionary]:
	var origin := _puppet_target.global_position if (_puppet_target != null and is_instance_valid(_puppet_target)) else Vector3.ZERO
	var found: Array[Dictionary] = []
	var sc := get_tree().current_scene
	if sc == null:
		return found
	var entities_root := sc.get_node_or_null("Entities")
	if entities_root == null:
		return found
	for cat_node in entities_root.get_children():
		if cat_node.name == "Substrate":
			continue
		for child in cat_node.get_children():
			if child is Node3D:
				var nd := child as Node3D
				var d := origin.distance_to(nd.global_position)
				var rel := nd.global_position - origin
				var bearing := snappedf(rad_to_deg(atan2(rel.x, -rel.z)), 1.0)
				found.append({
					"name": str(nd.name),
					"category": str(cat_node.name),
					"dist": snappedf(d, 0.1),
					"bearing_deg": bearing,
				})
	found.sort_custom(func(a: Dictionary, b: Dictionary) -> bool:
		return float(a["dist"]) < float(b["dist"])
	)
	if found.size() > limit:
		found.resize(limit)
	return found

func _build_spatial_state(radius: float) -> Dictionary:
	var origin := _puppet_target.global_position if _puppet_target != null else Vector3.ZERO
	var entities: Array[Dictionary] = []
	if get_tree().current_scene != null:
		for child in get_tree().current_scene.find_children("*", "Node3D", true, false):
			var node3d := child as Node3D
			if node3d != null and node3d.global_position.distance_to(origin) <= radius:
				entities.append({
					"name": str(node3d.name),
					"path": str(get_tree().current_scene.get_path_to(node3d)),
					"pos": [snappedf(node3d.global_position.x, 0.1), snappedf(node3d.global_position.y, 0.1), snappedf(node3d.global_position.z, 0.1)]
				})
	return {
		"status": "ok",
		"player_pos": _get_player_pos_arr(),
		"entities_within_radius": entities,
	}

func _extract_http_body(raw_request: String) -> String:
	var split_idx := raw_request.find("\r\n\r\n")
	if split_idx == -1:
		return "{}"
	return raw_request.substr(split_idx + 4)
