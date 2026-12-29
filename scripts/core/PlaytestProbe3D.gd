class_name PlaytestProbe3D
extends Node
## PlaytestProbe3D.gd
## Generic Headless Runtime Playtest & Visual Composition Probe.
## Attaches when --playtest-probe is passed to entrypoint.tscn.
## Simulates 360 physics frames (6.0 simulated seconds at 60 Hz), collects
## objective gameplay, smoothness, spatial composition, bespoke GLB, environment,
## and UI/dialogue telemetry, prints PLAYTEST_PROBE_JSON:{...}, and exits 0.

const TOTAL_FRAMES: int = 360
const TELEPORT_DELTA_M: float = 2.5

var _frame: int = 0
var _sim_time: float = 0.0

# Player & combat metrics
var _player: Node3D = null
var _player_hp_start: float = -1.0
var _player_hp_min: float = 999999.0
var _player_hp_end: float = -1.0
var _prev_player_hp: float = -1.0
var _player_death_count: int = 0
var _was_respawning: bool = false
var _time_to_first_death: float = -1.0
var _max_single_hit_damage: float = 0.0

# Boss & hostile metrics
var _boss: Node3D = null
var _boss_name: String = ""
var _boss_hp_start: float = -1.0
var _boss_hp_end: float = -1.0
var _hostiles_start: int = 0
var _hostiles_end: int = 0

# Smoothness & responsiveness
var _prev_player_pos: Vector3 = Vector3.ZERO
var _has_prev_player_pos: bool = false
var _distance_traveled_m: float = 0.0
var _stuck_frames: int = 0
var _abrupt_teleport_count: int = 0
var _prev_keys_sig: String = ""
var _input_key_changes: int = 0
var _prev_cam_pos: Vector3 = Vector3.ZERO
var _has_prev_cam_pos: bool = false
var _camera_max_jump_m: float = 0.0

# Visual & composition sampling (frames 30, 150, 270)
var _sample_count: int = 0
var _in_frustum_count: int = 0
var _occluded_count: int = 0
var _title_card_text: String = ""
var _title_card_truncated: bool = false

func _ready() -> void:
	process_priority = 200
	process_physics_priority = 200

func _physics_process(delta: float) -> void:
	_frame += 1
	_sim_time += delta

	var sc := get_tree().current_scene
	if sc == null:
		return

	if _player == null or not is_instance_valid(_player):
		_player = _find_player()
	if _boss == null or not is_instance_valid(_boss):
		_boss = _find_boss()

	# Capture start state on frame 5 (after _ready initializes traits)
	if _frame == 5:
		_hostiles_start = _count_alive_hostiles()
		if _player != null:
			_player_hp_start = float(_player.get_meta("current_hp", 100.0))
			_player_hp_min = _player_hp_start
			_prev_player_hp = _player_hp_start
		if _boss != null:
			_boss_name = str(_boss.get_meta("display_name", _boss.name))
			_boss_hp_start = float(_boss.get_meta("current_hp", _boss.get_meta("max_hp", 0.0)))

	# Capture title card text while visible (around frame 10)
	if _frame == 10:
		_capture_title_card_info(sc)

	# Track player HP, deaths, damage, movement smoothness
	if _player != null and is_instance_valid(_player):
		var cur_hp: float = float(_player.get_meta("current_hp", 100.0))
		_player_hp_end = cur_hp
		if cur_hp < _player_hp_min:
			_player_hp_min = cur_hp
		if _prev_player_hp >= 0.0 and cur_hp < _prev_player_hp:
			var hit := _prev_player_hp - cur_hp
			if hit > _max_single_hit_damage:
				_max_single_hit_damage = hit
		_prev_player_hp = cur_hp

		var is_respawning := bool(_player.get_meta("is_respawning", false))
		if (is_respawning or cur_hp <= 0.0) and not _was_respawning:
			_player_death_count += 1
			if _time_to_first_death < 0.0:
				_time_to_first_death = _sim_time
		_was_respawning = is_respawning or cur_hp <= 0.0

		var cur_pos := _player.global_position
		if _has_prev_player_pos:
			var xz_delta := Vector2(cur_pos.x - _prev_player_pos.x, cur_pos.z - _prev_player_pos.z).length()
			if not is_respawning and not _was_respawning:
				if xz_delta > TELEPORT_DELTA_M:
					_abrupt_teleport_count += 1
				else:
					_distance_traveled_m += xz_delta
				if _frame >= 60 and xz_delta < 0.005:
					_stuck_frames += 1
		_prev_player_pos = cur_pos
		_has_prev_player_pos = true

	# Track live input state transitions
	var root := get_tree().root
	if root != null and root.has_meta("showcase_input_state"):
		var st: Variant = root.get_meta("showcase_input_state")
		if st is Dictionary:
			var keys_v: Variant = (st as Dictionary).get("keys", {})
			if keys_v is Dictionary:
				var active_list: Array[String] = []
				for k in (keys_v as Dictionary).keys():
					if bool((keys_v as Dictionary)[k]):
						active_list.append(str(k))
				active_list.sort()
				var sig := ",".join(active_list)
				if not _prev_keys_sig.is_empty() and sig != _prev_keys_sig:
					_input_key_changes += 1
				_prev_keys_sig = sig

	# Track camera jump smoothness (skip initial spawn placement frames)
	var cam := get_viewport().get_camera_3d()
	if cam != null and _frame >= 6:
		var cpos := cam.global_position
		if _has_prev_cam_pos:
			var cd := cpos.distance_to(_prev_cam_pos)
			if cd > _camera_max_jump_m:
				_camera_max_jump_m = cd
		_prev_cam_pos = cpos
		_has_prev_cam_pos = true

	# Sample visual framing & occlusion at frames 30, 150, 270
	if _frame == 30 or _frame == 150 or _frame == 270:
		_sample_visual_framing(sc, cam)

	if _frame >= TOTAL_FRAMES:
		_emit_report_and_quit(sc)

func _sample_visual_framing(sc: Node, cam: Camera3D) -> void:
	if cam == null or _player == null or not is_instance_valid(_player):
		return
	_sample_count += 1
	var hero_center := _player.global_position + Vector3(0.0, 1.0, 0.0)
	if cam.is_position_in_frustum(hero_center):
		_in_frustum_count += 1

	var world_3d: World3D = (sc as Node3D).get_world_3d() if sc is Node3D else null
	if world_3d != null:
		var space: PhysicsDirectSpaceState3D = world_3d.direct_space_state
		var q := PhysicsRayQueryParameters3D.create(cam.global_position, hero_center)
		q.collide_with_areas = false
		q.collide_with_bodies = true
		if _player is CollisionObject3D:
			q.exclude = [(_player as CollisionObject3D).get_rid()]
		var hit: Dictionary = space.intersect_ray(q)
		if not hit.is_empty():
			var collider: Variant = hit.get("collider", null)
			if collider != null and collider != _player:
				_occluded_count += 1

func _capture_title_card_info(sc: Node) -> void:
	var overlay := sc.get_node_or_null("SceneReactiveOverlay")
	if overlay == null:
		return
	var title_ov := overlay.find_child("TitleMenuOverlay", true, false)
	if title_ov != null:
		var labels := title_ov.find_children("", "Label", true, false)
		if not labels.is_empty():
			var lbl := labels[0] as Label
			_title_card_text = lbl.text
			_title_card_truncated = lbl.text.ends_with("...")

func _emit_report_and_quit(sc: Node) -> void:
	_hostiles_end = _count_alive_hostiles()
	if _boss != null and is_instance_valid(_boss):
		_boss_hp_end = float(_boss.get_meta("current_hp", 0.0))

	var score_gained: int = int(sc.get_meta("score", 0))
	var resources_harvested: int = int(sc.get_meta("harvested_total", 0))
	var sim_sec := maxf(0.1, _sim_time)

	# Gather spatial quadrants, bespoke GLBs, environment, and dialogue checks
	var quadrants := {"left": 0, "center": 0, "right": 0, "front": 0, "back": 0}
	var bespoke_glbs: Array[String] = []
	var glb_scale_anomalies: Array[String] = []
	var gpu_particles_count := 0
	var omni_lights_count := 0
	var visible_capsule_meshes := 0
	var has_world_env := false
	var has_sun := false
	var sun_energy := 0.0
	var vol_fog_density := 0.0

	var all_nodes: Array[Node] = []
	_collect_nodes(sc, all_nodes)
	for n in all_nodes:
		if n is WorldEnvironment:
			has_world_env = true
			var env := (n as WorldEnvironment).environment
			if env != null and env.volumetric_fog_enabled:
				vol_fog_density = env.volumetric_fog_density
		elif n is DirectionalLight3D:
			has_sun = true
			sun_energy = (n as DirectionalLight3D).light_energy
		elif n is GPUParticles3D:
			gpu_particles_count += 1
		elif n is OmniLight3D:
			omni_lights_count += 1
		elif n is MeshInstance3D:
			var mi_chk := n as MeshInstance3D
			if mi_chk.visible and mi_chk.mesh is CapsuleMesh:
				visible_capsule_meshes += 1

		if n is Node3D and n.has_meta("source_glb"):
			var glb_path := str(n.get_meta("source_glb"))
			if not bespoke_glbs.has(glb_path):
				bespoke_glbs.append(glb_path)
			var n3 := n as Node3D
			var aabb_info := _estimate_node_aabb(n3)
			if bool(aabb_info.get("valid", false)):
				var h: float = float(aabb_info["height"])
				var min_y: float = float(aabb_info["min_y"])
				if h < 0.25 or h > 35.0 or min_y > 1.2:
					glb_scale_anomalies.append("%s (h=%.2f, min_y=%.2f)" % [n3.name, h, min_y])

	var composed_root: Node = sc.find_child("Entities", true, false)
	if composed_root == null:
		composed_root = sc.find_child("ComposedEntities", true, false)
	var quadrant_nodes: Array[Node] = []
	if composed_root != null:
		for ch in composed_root.get_children():
			if ch is Node3D:
				# Descend into category containers (Architecture, Characters, Props, etc.)
				var sub_children: Array[Node] = ch.get_children()
				var has_node3d_sub := false
				for sc_ch in sub_children:
					if sc_ch is Node3D and not (sc_ch is MeshInstance3D):
						quadrant_nodes.append(sc_ch)
						has_node3d_sub = true
				if not has_node3d_sub:
					quadrant_nodes.append(ch)
	else:
		for n in all_nodes:
			if n is Node3D and n.has_meta("source_glb"):
				quadrant_nodes.append(n)
	for qn in quadrant_nodes:
		var p: Vector3 = (qn as Node3D).global_position
		if p.x < -3.5:
			quadrants["left"] = int(quadrants["left"]) + 1
		elif p.x > 3.5:
			quadrants["right"] = int(quadrants["right"]) + 1
		else:
			quadrants["center"] = int(quadrants["center"]) + 1
		if p.z < 0.0:
			quadrants["front"] = int(quadrants["front"]) + 1
		else:
			quadrants["back"] = int(quadrants["back"]) + 1

	# Dialogue status
	var dialogue_loaded := false
	var dialogue_first_line := ""
	var d_path := "res://dialogues/prison_break.dialogue"
	if FileAccess.file_exists(d_path):
		var df := FileAccess.open(d_path, FileAccess.READ)
		if df != null:
			var d_text := df.get_as_text()
			df.close()
			for line in d_text.split("\n"):
				var t := line.strip_edges()
				if t.contains(":") and not t.begins_with("~") and not t.begins_with("-"):
					dialogue_loaded = true
					dialogue_first_line = t
					break

	var boss_dmg_dealt := 0.0
	if _boss_hp_start > 0.0 and _boss_hp_end >= 0.0:
		boss_dmg_dealt = maxf(0.0, _boss_hp_start - _boss_hp_end)

	var has_bespoke_avatar: bool = _player != null and (_player.has_meta("player_avatar_glb") or _player.get_node_or_null("PlayerAvatarMesh") != null)
	var player_avatar_glb: String = str(_player.get_meta("player_avatar_glb", "")) if _player != null else ""
	var player_motion_style: String = str(_player.get_meta("player_motion_style", "humanoid")) if _player != null else "humanoid"
	var d_low: String = dialogue_first_line.to_lower()
	var generic_markers: Array[String] = [
		"be ready, danger awaits", "survive the realm", "scout:", "prison break", "fire prison",
		"ancient seal", "master forester", "frontier pioneer", "circuit announcer",
		"vault keeper", "field marshal", "mainframe ai"
	]
	var dialogue_is_generic: bool = dialogue_first_line.strip_edges().is_empty()
	for gm in generic_markers:
		if d_low.contains(gm):
			dialogue_is_generic = true
			break
	var avatar_file_low: String = player_avatar_glb.get_file().to_lower()
	var static_prop_tokens: Array[String] = [
		"altar", "shrine", "statue", "tower", "pillar", "monolith", "bench", "table",
		"door", "gate", "arch", "wall", "tree", "crate", "chest", "lamp", "torch",
		"fountain", "well", "building", "house", "temple"
	]
	var player_avatar_is_static_prop: bool = false
	for tok in static_prop_tokens:
		if avatar_file_low.contains(tok):
			player_avatar_is_static_prop = true
			break
	var mode_pill_text: String = ""
	var hud_voxel_hotbar_visible: bool = false
	var ov_node: Node = sc.get_node_or_null("SceneReactiveOverlay")
	if ov_node != null:
		var mp_node: Node = ov_node.find_child("ModePillLabel", true, false)
		if mp_node is Label:
			mode_pill_text = (mp_node as Label).text
		var vr_node: Node = ov_node.find_child("VoxelRow", true, false)
		if vr_node is CanvasItem:
			hud_voxel_hotbar_visible = (vr_node as CanvasItem).visible

	var report := {
		"frames_simulated": _frame,
		"sim_duration_sec": snappedf(_sim_time, 0.01),
		"has_bespoke_player_avatar": has_bespoke_avatar,
		"player_avatar_glb": player_avatar_glb,
		"player_avatar_is_static_prop": player_avatar_is_static_prop,
		"hud_voxel_hotbar_visible": hud_voxel_hotbar_visible,
		"player_motion_style": player_motion_style,
		"camera_mode": str(sc.get_meta("camera_mode", "third_person")),
		"combat_enabled": bool(sc.get_meta("combat_enabled", true)),
		"world_extent_m": snappedf(float(sc.get_meta("world_bounds_half_extent", 0.0)) * 2.0, 0.1),
		"procedural_streaming_enabled": bool(sc.get_meta("procedural_streaming_enabled", false)),
		"stream_kind": str(sc.get_meta("stream_kind", "")),
		"chunks_generated_total": int(sc.get_meta("chunks_generated_total", 0)),
		"active_chunk_count": int(sc.get_meta("active_chunk_count", 0)),
		"capsule_mesh_count": visible_capsule_meshes,
		"player_hp_start": snappedf(_player_hp_start, 0.1),
		"player_hp_min": snappedf(_player_hp_min if _player_hp_min < 99999.0 else -1.0, 0.1),
		"player_hp_end": snappedf(_player_hp_end, 0.1),
		"player_death_count": _player_death_count,
		"time_to_first_death_sec": snappedf(_time_to_first_death, 0.01) if _time_to_first_death >= 0.0 else -1.0,
		"max_single_hit_damage": snappedf(_max_single_hit_damage, 0.1),
		"boss_present": _boss != null,
		"boss_name": _boss_name,
		"boss_hp_start": snappedf(_boss_hp_start, 0.1),
		"boss_hp_end": snappedf(_boss_hp_end, 0.1),
		"boss_damage_dealt": snappedf(boss_dmg_dealt, 0.1),
		"hostiles_start": _hostiles_start,
		"hostiles_end": _hostiles_end,
		"score_gained": score_gained,
		"resources_harvested": resources_harvested,
		"distance_traveled_m": snappedf(_distance_traveled_m, 0.01),
		"avg_player_speed": snappedf(_distance_traveled_m / sim_sec, 0.01),
		"stuck_frame_ratio": snappedf(float(_stuck_frames) / float(max(1, _frame - 60)), 0.001),
		"abrupt_teleport_count": _abrupt_teleport_count,
		"input_key_changes_per_sec": snappedf(float(_input_key_changes) / sim_sec, 0.01),
		"camera_max_jump_m": snappedf(_camera_max_jump_m, 0.01),
		"camera_hero_in_frustum_ratio": snappedf(float(_in_frustum_count) / float(max(1, _sample_count)), 0.01),
		"camera_hero_occluded_ratio": snappedf(float(_occluded_count) / float(max(1, _sample_count)), 0.01),
		"spatial_quadrants": quadrants,
		"bespoke_glbs_loaded": bespoke_glbs,
		"glb_scale_anomalies": glb_scale_anomalies,
		"environment": {
			"has_world_env": has_world_env,
			"has_sun": has_sun,
			"sun_energy": snappedf(sun_energy, 0.01),
			"volumetric_fog_density": snappedf(vol_fog_density, 0.0001),
			"gpu_particles_count": gpu_particles_count,
			"omni_lights_count": omni_lights_count,
		},
		"ui_and_dialogue": {
			"title_card_text": _title_card_text,
			"title_card_truncated": _title_card_truncated,
			"mode_pill_text": mode_pill_text,
			"dialogue_loaded": dialogue_loaded,
			"dialogue_first_line": dialogue_first_line,
			"dialogue_is_generic": dialogue_is_generic,
		},
	}

	print("PLAYTEST_PROBE_JSON:" + JSON.stringify(report))
	get_tree().quit(0)

func _collect_nodes(node: Node, out: Array[Node]) -> void:
	out.append(node)
	for child in node.get_children():
		_collect_nodes(child, out)

func _estimate_node_aabb(node: Node3D) -> Dictionary:
	var min_y := 999999.0
	var max_y := -999999.0
	var found := false
	var meshes := node.find_children("", "MeshInstance3D", true, false)
	for m in meshes:
		if m is MeshInstance3D and (m as MeshInstance3D).mesh != null:
			var mi := m as MeshInstance3D
			var aabb := mi.global_transform * mi.mesh.get_aabb()
			min_y = minf(min_y, aabb.position.y)
			max_y = maxf(max_y, aabb.end.y)
			found = true
	if not found:
		return {"valid": false}
	return {"valid": true, "min_y": min_y, "max_y": max_y, "height": max_y - min_y}

func _find_player() -> Node3D:
	var grp := get_tree().get_nodes_in_group("player")
	for g in grp:
		if g is Node3D and is_instance_valid(g):
			return g as Node3D
	var sc := get_tree().current_scene
	if sc != null:
		var pc := sc.find_child("PlayerCharacter", true, false)
		if pc is Node3D:
			return pc as Node3D
	return null

func _find_boss() -> Node3D:
	var grp := get_tree().get_nodes_in_group("boss_target")
	for g in grp:
		if g is Node3D and is_instance_valid(g):
			return g as Node3D
	return null

func _count_alive_hostiles() -> int:
	var cnt := 0
	var grp := get_tree().get_nodes_in_group("hostile_unit")
	for g in grp:
		if g is Node3D and is_instance_valid(g):
			var hp: float = float(g.get_meta("current_hp", 1.0))
			if hp > 0.0:
				cnt += 1
	return cnt
