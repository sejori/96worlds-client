extends CharacterBody3D
## player_controller.gd
## Universal Genre-Adaptive Player Controller (Godot 4.7+):
##   - Supports bespoke camera modes: third_person, first_person, vehicle_chase, isometric_rpg, rts_overhead.
##   - Removes hardcoded arena clamps: respects world_bounds_half_extent or runs unbounded when procedural_streaming_enabled.
##   - Executes authentic genre verbs (voxel mining/building, track placement, clue/dialogue interaction,
##     RTS deity/rally/build, combat ONLY when combat_enabled == true).
##   - Accepts programmatic puppet input via set_puppet_controls() for Vision QA Agent playtesting.

const BASE_MOVE_SPEED: float = 9.5
const VEHICLE_MAX_SPEED: float = 22.0
const JUMP_VELOCITY: float = 6.8

var hp: float = 100.0
var max_hp: float = 100.0
var chi: float = 100.0

var _camera_mode: String = "third_person"
var _camera_dist: float = 9.0
var _camera_height: float = 4.2
var _camera_fov: float = 58.0
var _combat_enabled: bool = true
var _rig_cam: Camera3D = null
var _cam_yaw: float = 0.0
var _cam_pitch: float = -0.22
var _vehicle_speed: float = 0.0
var _action_cooldown: float = 0.0
var _deity_list: Array[String] = ["Zeus", "Athena", "Poseidon"]
var _deity_idx: int = 0
var _avatar_visual_node: Node3D = null
var _avatar_base_y: float = 0.0
var _walk_phase: float = 0.0

# Programmatic Vision-QA / Puppet controls
var _puppet_active: bool = false
var _puppet_keys: Dictionary = {}
var _puppet_action: String = ""
var _puppet_mouse_dx: float = 0.0
var _puppet_mouse_dy: float = 0.0

func _ready() -> void:
	collision_layer = 2 # Player_Character
	collision_mask = 1 | 3 | 4
	if not is_in_group("player"):
		add_to_group("player")
	var puppet := get_node_or_null("/root/PuppetServer")
	if puppet != null and puppet.has_method("register_puppet_character"):
		puppet.call("register_puppet_character", self)
	_ensure_collision_and_visuals()
	_sync_scene_config()
	_ensure_visible_hero_mesh()
	_ensure_rig_camera()

func _sync_scene_config() -> void:
	var sc := get_tree().current_scene
	if sc == null:
		return
	_camera_mode = str(sc.get_meta("camera_mode", "third_person")).to_lower()
	_camera_dist = float(sc.get_meta("camera_distance", 9.0))
	_camera_height = float(sc.get_meta("camera_height", 4.2))
	_camera_fov = float(sc.get_meta("camera_fov", 58.0))
	_combat_enabled = bool(sc.get_meta("combat_enabled", true))
	if not has_meta("current_hp"):
		set_meta("current_hp", hp)
	if not has_meta("max_hp"):
		set_meta("max_hp", max_hp)
	if not has_meta("blocks_mined"):
		set_meta("blocks_mined", 0)
	if not has_meta("blocks_placed"):
		set_meta("blocks_placed", 0)
	if not has_meta("clues_found"):
		set_meta("clues_found", 0)
	if not has_meta("pieces_placed"):
		set_meta("pieces_placed", 0)
	if not has_meta("structures_built"):
		set_meta("structures_built", 0)
	if not has_meta("quests_completed"):
		set_meta("quests_completed", 0)
	if not has_meta("deity_allegiance"):
		set_meta("deity_allegiance", _deity_list[0])
	if _camera_mode == "first_person":
		var av := get_node_or_null("PlayerAvatarMesh") as Node3D
		if av != null:
			av.visible = false

func _ensure_collision_and_visuals() -> void:
	if find_children("", "CollisionShape3D", true, false).is_empty():
		var col := CollisionShape3D.new()
		col.name = "PlayerCollider"
		var cap := CapsuleShape3D.new()
		cap.radius = 0.5
		cap.height = 1.8
		col.shape = cap
		col.position = Vector3(0.0, 0.9, 0.0)
		add_child(col)
	if find_children("", "MeshInstance3D", true, false).is_empty() and not has_meta("player_avatar_glb") and get_node_or_null("PlayerAvatarMesh") == null:
		var mesh_inst := MeshInstance3D.new()
		mesh_inst.name = "PlayerMesh"
		var box_m := BoxMesh.new()
		box_m.size = Vector3(0.65, 1.5, 0.45)
		var mat := StandardMaterial3D.new()
		mat.albedo_color = Color("#38bdf8")
		box_m.material = mat
		mesh_inst.mesh = box_m
		mesh_inst.position = Vector3(0.0, 0.85, 0.0)
		add_child(mesh_inst)

func _ensure_visible_hero_mesh() -> void:
	# Always hide any bare primitive CapsuleMesh inherited from hero_humanoid.tscn
	var existing_meshes := find_children("", "MeshInstance3D", true, false)
	for m in existing_meshes:
		if m is MeshInstance3D:
			var mi := m as MeshInstance3D
			if mi.mesh is CapsuleMesh:
				mi.visible = false

	var bespoke_avatar := get_node_or_null("PlayerAvatarMesh") as Node3D
	if bespoke_avatar == null and has_meta("player_avatar_glb"):
		var glb_check := str(get_meta("player_avatar_glb", "")).strip_edges()
		if not glb_check.is_empty():
			bespoke_avatar = Node3D.new()
			bespoke_avatar.name = "PlayerAvatarMesh"
			add_child(bespoke_avatar)

	if bespoke_avatar != null:
		_normalize_bespoke_avatar_scale(bespoke_avatar)
		_avatar_visual_node = bespoke_avatar
		_avatar_base_y = bespoke_avatar.position.y
		if _camera_mode == "first_person":
			bespoke_avatar.visible = false
		return

	if _camera_mode == "first_person":
		var av := get_node_or_null("PlayerAvatarMesh") as Node3D
		if av != null:
			av.visible = false

func _normalize_bespoke_avatar_scale(avatar: Node3D) -> void:
	if avatar == null:
		return
	var meshes := avatar.find_children("", "MeshInstance3D", true, false)
	# Runtime fallback: if a .tscn saved an empty PlayerAvatarMesh shell, load its GLB directly.
	if meshes.is_empty() and has_meta("player_avatar_glb"):
		var glb_path := str(get_meta("player_avatar_glb", "")).strip_edges()
		if not glb_path.is_empty() and (glb_path.ends_with(".glb") or glb_path.ends_with(".gltf")):
			var abs_glb := ProjectSettings.globalize_path(glb_path)
			var target_path := abs_glb if FileAccess.file_exists(abs_glb) else glb_path
			if FileAccess.file_exists(target_path):
				var gltf_doc := GLTFDocument.new()
				var gltf_state := GLTFState.new()
				if gltf_doc.append_from_file(target_path, gltf_state) == OK:
					var loaded_scene := gltf_doc.generate_scene(gltf_state) as Node3D
					if loaded_scene != null:
						avatar.add_child(loaded_scene)
						meshes = avatar.find_children("", "MeshInstance3D", true, false)
	if meshes.is_empty():
		return
	var has_bounds := false
	var combined_min := Vector3(999999.0, 999999.0, 999999.0)
	var combined_max := Vector3(-999999.0, -999999.0, -999999.0)
	var avatar_inv := avatar.global_transform.affine_inverse() if avatar.is_inside_tree() else Transform3D.IDENTITY
	for m in meshes:
		var mi := m as MeshInstance3D
		if mi.mesh != null:
			var local_xf := (avatar_inv * mi.global_transform) if (avatar.is_inside_tree() and mi.is_inside_tree()) else mi.transform
			var aabb := local_xf * mi.mesh.get_aabb()
			combined_min = Vector3(minf(combined_min.x, aabb.position.x), minf(combined_min.y, aabb.position.y), minf(combined_min.z, aabb.position.z))
			combined_max = Vector3(maxf(combined_max.x, aabb.end.x), maxf(combined_max.y, aabb.end.y), maxf(combined_max.z, aabb.end.z))
			has_bounds = true
	if not has_bounds:
		return
	var extent := (combined_max - combined_min) * avatar.scale
	var max_extent := maxf(extent.x, maxf(extent.y, extent.z))
	var motion_style := str(get_meta("player_motion_style", "humanoid")).strip_edges().to_lower()
	var target_extent := 2.4 if (motion_style == "vehicle" or motion_style == "hover") else 1.85
	if max_extent > 0.01 and max_extent < 1.0:
		var boost := clampf(target_extent / max_extent, 1.0, 8.0)
		avatar.scale *= boost
		avatar.position.y = -(combined_min.y * avatar.scale.y)

func _ensure_rig_camera() -> void:
	if _rig_cam != null and is_instance_valid(_rig_cam):
		return
	var sc := get_tree().current_scene
	if sc == null:
		return
	# Disable competing CameraHost3D so genre camera owns viewport cleanly
	for h in sc.find_children("", "CameraHost3D", true, false):
		h.set_process(false)
	_rig_cam = Camera3D.new()
	_rig_cam.name = "PlayerRigCamera"
	_rig_cam.fov = _camera_fov
	_rig_cam.far = 800.0
	_rig_cam.current = true
	sc.add_child(_rig_cam)
	_update_rig_camera(1.0)

func apply_camera_look(relative: Vector2) -> void:
	_cam_yaw -= relative.x * 0.005
	if _camera_mode == "first_person":
		_cam_pitch = clampf(_cam_pitch - relative.y * 0.004, -1.1, 0.85)
		rotation.y = _cam_yaw

func set_puppet_controls(keys: Dictionary, mouse_dx: float = 0.0, mouse_dy: float = 0.0, action_str: String = "") -> void:
	_puppet_active = true
	_puppet_keys = keys.duplicate()
	_puppet_mouse_dx = mouse_dx
	_puppet_mouse_dy = mouse_dy
	_puppet_action = action_str.strip_edges().to_lower()

func clear_puppet_controls() -> void:
	_puppet_active = false
	_puppet_keys.clear()
	_puppet_mouse_dx = 0.0
	_puppet_mouse_dy = 0.0
	_puppet_action = ""

func _key_down(k: String, action_name: String) -> bool:
	if _puppet_active:
		return bool(_puppet_keys.get(k, false))
	if InputMap.has_action(action_name) and Input.is_action_pressed(action_name):
		return true
	var kc: int = OS.find_keycode_from_string(k)
	if kc != KEY_NONE and Input.is_key_pressed(kc):
		return true
	return false

func _physics_process(delta: float) -> void:
	if _rig_cam == null or not is_instance_valid(_rig_cam):
		_sync_scene_config()
		_ensure_rig_camera()

	if _action_cooldown > 0.0:
		_action_cooldown -= delta

	# Apply puppet mouse look smoothly per physics frame
	if _puppet_active and (absf(_puppet_mouse_dx) > 0.01 or absf(_puppet_mouse_dy) > 0.01):
		_cam_yaw -= _puppet_mouse_dx * 0.015
		if _camera_mode == "first_person":
			_cam_pitch = clampf(_cam_pitch - _puppet_mouse_dy * 0.008, -0.9, 0.8)
		rotation.y = _cam_yaw

	var fwd_in := (1.0 if _key_down("W", "move_forward") else 0.0) - (1.0 if _key_down("S", "move_back") else 0.0)
	var side_in := (1.0 if _key_down("D", "move_right") else 0.0) - (1.0 if _key_down("A", "move_left") else 0.0)
	var jump_in := _key_down("SPACE", "jump")
	var sprint_in := _key_down("SHIFT", "sprint")

	if not is_on_floor():
		velocity.y -= 14.0 * delta

	if _camera_mode == "vehicle_chase":
		var accel := 24.0 if not jump_in else 38.0
		var target_spd := fwd_in * (VEHICLE_MAX_SPEED * (1.4 if jump_in else 1.0))
		_vehicle_speed = move_toward(_vehicle_speed, target_spd, accel * delta)
		if absf(_vehicle_speed) < 0.1 and absf(fwd_in) < 0.01:
			_vehicle_speed = 0.0
		var steer_factor := clampf(absf(_vehicle_speed) / 6.0, 0.25, 1.0)
		var steer_dir := -1.0 if fwd_in < -0.1 else 1.0
		if absf(side_in) > 0.01:
			_cam_yaw -= side_in * 2.1 * steer_factor * steer_dir * delta
			rotation.y = _cam_yaw
		var forward := -global_transform.basis.z
		velocity.x = forward.x * _vehicle_speed
		velocity.z = forward.z * _vehicle_speed
		set_meta("speed_kmh", snappedf(absf(_vehicle_speed) * 4.5, 0.1))
		# Subtle visual lean on turns
		var av := get_node_or_null("PlayerAvatarMesh") as Node3D
		if av != null:
			av.rotation.z = lerpf(av.rotation.z, -side_in * 0.14 * steer_factor, minf(1.0, delta * 8.0))
	else:
		var move_speed := BASE_MOVE_SPEED * (1.45 if sprint_in else 1.0)
		var move_dir := Vector3.ZERO
		if _camera_mode == "isometric_rpg" or _camera_mode == "rts_overhead":
			move_dir = Vector3(side_in, 0.0, -fwd_in)
		else:
			var cam_basis := Basis(Vector3.UP, _cam_yaw)
			move_dir = (cam_basis * Vector3(side_in, 0.0, -fwd_in))
		if move_dir.length_squared() > 0.01:
			move_dir = move_dir.normalized()
			velocity.x = move_dir.x * move_speed
			velocity.z = move_dir.z * move_speed
			if _camera_mode == "isometric_rpg" or _camera_mode == "third_person":
				var target_yaw := atan2(-move_dir.x, -move_dir.z)
				rotation.y = lerp_angle(rotation.y, target_yaw, minf(1.0, delta * 10.0))
		else:
			velocity.x = move_toward(velocity.x, 0.0, move_speed * 6.0 * delta)
			velocity.z = move_toward(velocity.z, 0.0, move_speed * 6.0 * delta)
		if jump_in and is_on_floor():
			velocity.y = JUMP_VELOCITY

	move_and_slide()

	# Subtle walk stride bob on bespoke avatar when moving in non-vehicle/non-FPS modes
	if _avatar_visual_node != null and is_instance_valid(_avatar_visual_node) and _camera_mode != "vehicle_chase" and _camera_mode != "first_person":
		var hspeed := Vector2(velocity.x, velocity.z).length()
		if hspeed > 0.5 and is_on_floor():
			_walk_phase += delta * clampf(hspeed * 1.4, 5.0, 14.0)
			_avatar_visual_node.position.y = _avatar_base_y + absf(sin(_walk_phase)) * 0.08
		else:
			_walk_phase = 0.0
			_avatar_visual_node.position.y = lerpf(_avatar_visual_node.position.y, _avatar_base_y, minf(1.0, delta * 10.0))

	# Respect unbounded procedural streaming vs explicit world extent (no hardcoded [-22, 22]!)
	var sc := get_tree().current_scene
	var streaming := bool(sc.get_meta("procedural_streaming_enabled", false)) if sc != null else false
	if not streaming:
		var bound := float(sc.get_meta("world_bounds_half_extent", 360.0)) if sc != null else 360.0
		if bound > 10.0:
			global_position.x = clampf(global_position.x, -bound, bound)
			global_position.z = clampf(global_position.z, -bound, bound)
	if global_position.y < -12.0:
		global_position.y = 2.0
		velocity.y = 0.0

	# Genre-authentic actions (triggered by real player or Vision QA Agent)
	if _action_cooldown <= 0.0:
		var act := _puppet_action
		if act == "interact" or _key_down("E", "interact"):
			_perform_interact()
			_action_cooldown = 0.55
		elif act == "build" or act == "secondary" or _key_down("B", "ability_secondary"):
			_perform_build_or_secondary()
			_action_cooldown = 0.55
		elif act == "primary" or _key_down("LMB", "ability_primary"):
			_perform_primary()
			_action_cooldown = 0.45
		elif act == "deity_1" or _key_down("1", ""):
			_switch_deity(0)
			_action_cooldown = 0.4
		elif act == "deity_2" or _key_down("2", ""):
			_switch_deity(1)
			_action_cooldown = 0.4
		elif act == "deity_3" or _key_down("3", ""):
			_switch_deity(2)
			_action_cooldown = 0.4
		_puppet_action = ""

	_update_rig_camera(delta)

func _switch_deity(idx: int) -> void:
	_deity_idx = clampi(idx, 0, _deity_list.size() - 1)
	set_meta("deity_allegiance", _deity_list[_deity_idx])

func _perform_interact() -> void:
	var sc := get_tree().current_scene
	if sc == null:
		return
	var best_node: Node3D = null
	var best_dist := 14.0
	for n in sc.find_children("*", "Node3D", true, false):
		var nd := n as Node3D
		if nd == self or not nd.is_inside_tree():
			continue
		if nd.has_meta("entity_traits") or nd.is_in_group("dialogue_trigger") or nd.is_in_group("harvestable") or nd.is_in_group("collectible"):
			var d := global_position.distance_to(nd.global_position)
			if d < best_dist:
				best_dist = d
				best_node = nd
	if best_node != null:
		var tc_v: Variant = best_node.get_meta("traits_controller", null)
		if tc_v != null and is_instance_valid(tc_v) and tc_v.has_method("_trigger_dialogue"):
			tc_v.call("_trigger_dialogue")
		var nlow := best_node.name.to_lower()
		if nlow.contains("clue") or nlow.contains("console") or nlow.contains("evidence") or nlow.contains("terminal"):
			set_meta("clues_found", int(get_meta("clues_found", 0)) + 1)
		elif best_node.is_in_group("harvestable"):
			set_meta("quests_completed", int(get_meta("quests_completed", 0)) + 1)
			set_meta("score", int(get_meta("score", 0)) + 50)
		elif best_node.is_in_group("dialogue_trigger"):
			set_meta("clues_found", int(get_meta("clues_found", 0)) + 1)
			set_meta("score", int(get_meta("score", 0)) + 100)

func _perform_primary() -> void:
	var sc := get_tree().current_scene
	if sc == null:
		return
	var streamer := sc.find_child("ProceduralWorldStreamer", true, false)
	if streamer != null and str(streamer.get("stream_kind")) == "voxel_streaming":
		var target_pos := global_position + (-global_transform.basis.z * 2.2) + Vector3(0.0, 0.2, 0.0)
		var mined := str(streamer.call("mine_block_at", target_pos))
		if not mined.is_empty():
			set_meta("blocks_mined", int(get_meta("blocks_mined", 0)) + 1)
			set_meta("score", int(get_meta("score", 0)) + 25)
		return
	if _camera_mode == "rts_overhead":
		# Rally nearby allied units toward player's command position
		for u in get_tree().get_nodes_in_group("ally_unit"):
			if u is Node3D and is_instance_valid(u):
				var u3 := u as Node3D
				var dir := (global_position - u3.global_position)
				dir.y = 0.0
				if dir.length() > 3.0:
					u3.global_position += dir.normalized() * 3.0
		return
	if not _combat_enabled:
		return
	# Combat ONLY if combat_enabled AND a hostile unit is nearby
	var nearest_h: Node3D = null
	var nearest_d := 16.0
	for h in get_tree().get_nodes_in_group("hostile_unit"):
		if h is Node3D and is_instance_valid(h):
			var d := global_position.distance_to((h as Node3D).global_position)
			if d < nearest_d:
				nearest_d = d
				nearest_h = h as Node3D
	if nearest_h != null:
		var tc_v: Variant = nearest_h.get_meta("traits_controller", null)
		if tc_v != null and is_instance_valid(tc_v) and tc_v.has_method("apply_damage"):
			tc_v.call("apply_damage", 35.0)

func _perform_build_or_secondary() -> void:
	var sc := get_tree().current_scene
	if sc == null:
		return
	var forward_pos := global_position + (-global_transform.basis.z * 3.6)
	var streamer := sc.find_child("ProceduralWorldStreamer", true, false)
	if streamer != null and str(streamer.get("stream_kind")) == "voxel_streaming":
		var ok := bool(streamer.call("place_block_at", forward_pos + Vector3(0.0, 0.8, 0.0)))
		if ok:
			set_meta("blocks_placed", int(get_meta("blocks_placed", 0)) + 1)
		return
	# Place a visible theme-matched modular marker (track ramp/pad, RTS shrine/wall, camp torch)
	var piece := MeshInstance3D.new()
	piece.name = "PlayerBuiltPiece_%d" % (int(get_meta("pieces_placed", 0)) + 1)
	var bm := BoxMesh.new()
	var mat := StandardMaterial3D.new()
	if _camera_mode == "vehicle_chase":
		bm.size = Vector3(3.2, 0.35, 4.5)
		mat.albedo_color = Color(1.0, 0.56, 0.14)
		set_meta("pieces_placed", int(get_meta("pieces_placed", 0)) + 1)
	elif _camera_mode == "rts_overhead":
		bm.size = Vector3(2.2, 3.2, 2.2)
		mat.albedo_color = Color(0.92, 0.89, 0.82)
		set_meta("structures_built", int(get_meta("structures_built", 0)) + 1)
	else:
		bm.size = Vector3(1.8, 1.4, 1.8)
		mat.albedo_color = Color(0.55, 0.48, 0.38)
		set_meta("blocks_placed", int(get_meta("blocks_placed", 0)) + 1)
	piece.mesh = bm
	piece.material_override = mat
	piece.global_position = Vector3(forward_pos.x, maxf(0.18, global_position.y), forward_pos.z)
	piece.rotation.y = rotation.y
	sc.add_child(piece)

func _update_rig_camera(delta: float) -> void:
	if _rig_cam == null or not is_instance_valid(_rig_cam):
		return
	var target_pos := Vector3.ZERO
	var look_pos := global_position + Vector3(0.0, 1.3, 0.0)
	match _camera_mode:
		"first_person":
			_rig_cam.global_position = global_position + Vector3(0.0, 1.65, 0.0)
			_rig_cam.rotation = Vector3(_cam_pitch, _cam_yaw, 0.0)
			return
		"vehicle_chase":
			var back := global_transform.basis.z * _camera_dist
			target_pos = global_position + back + Vector3(0.0, _camera_height, 0.0)
			look_pos = global_position + (-global_transform.basis.z * 3.5) + Vector3(0.0, 0.9, 0.0)
		"isometric_rpg":
			target_pos = global_position + Vector3(0.0, _camera_height, _camera_dist)
			look_pos = global_position + Vector3(0.0, 0.8, 0.0)
		"rts_overhead":
			target_pos = global_position + Vector3(0.0, _camera_height, _camera_dist * 0.85)
			look_pos = global_position + Vector3(0.0, 0.5, -2.0)
		_:
			var orbit := Basis(Vector3.UP, _cam_yaw) * Vector3(0.0, _camera_height, _camera_dist)
			target_pos = global_position + orbit
			look_pos = global_position + Vector3(0.0, 1.5, 0.0)

	var t := minf(1.0, delta * 8.0) if delta < 0.5 else 1.0
	_rig_cam.global_position = _rig_cam.global_position.lerp(target_pos, t)
	_rig_cam.look_at(look_pos, Vector3.UP)
