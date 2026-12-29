class_name AutonomousShowcaseAgent3D
extends Node3D

const ModularEntityTraitsScript := preload("res://library/modular/ModularEntityTraits.gd")
## AutonomousShowcaseAgent3D.gd
## Goal-Driven Autonomous Playtester & Camera Director (Phase 5).
## Universally tests and dramatizes any prompted cartridge scene during --showcase-demo / --write-movie.

var protagonist: CharacterBody3D = null

# Camera director state
var _smooth_focus: Vector3 = Vector3.ZERO
var _orbit_angle: float = 0.0

# AI Loop Timers
var _attack_timer: float = 0.0
var _harvest_timer: float = 0.0
var _turn_timer: float = 0.0
var _voxel_timer: float = 0.0

# Harvester state
var _current_harvest_target: Node3D = null
var _harvest_ticks_done: int = 0

# Runner state
var _current_runner_target: Node3D = null
var _recent_runner_ids: Dictionary = {} # instance_id -> ticks_msec

# Tactical unit state
var _tactical_clash_cooldown: float = 0.0

# Live input visualization & synthetic input state
var _pulse_timers: Dictionary = {} # key_name -> remaining_sec
var _key_hold_timers: Dictionary = {} # WASD hysteresis hold timers to prevent 60Hz keycap flicker
var _active_action_caption: String = "WASD · Explore"
var _voxel_hotbar_slot: int = 1
var _hero_anim_phase: float = 0.0
var _hero_left_leg: Node3D = null
var _hero_right_leg: Node3D = null
var _hero_left_arm: Node3D = null
var _hero_right_arm: Node3D = null
var _avatar_visual_node: Node3D = null
var _avatar_base_y: float = 0.0
var _visited_trigger_ids: Dictionary = {} # instance_id -> sim elapsed sec
var _trigger_pause_timer: float = 0.0
var _showcase_sim_time: float = 0.0
var _prev_hero_yaw: float = 0.0
var _locked_hostile: Node3D = null
var _hostile_lock_timer: float = 0.0
var _smooth_vel_xz: Vector3 = Vector3.ZERO

func _ready() -> void:
	# Priority 100 ensures camera director runs after CameraHost3D and other controllers
	process_priority = 100
	process_physics_priority = 100

	# Disable any CameraHost3D from overriding showcase camera
	_disable_competing_camera_hosts()

	# Resolve or instantiate the hero protagonist
	_resolve_protagonist()

func _disable_competing_camera_hosts() -> void:
	var hosts := get_tree().get_nodes_in_group("camera_hosts")
	for h in hosts:
		if h is Node:
			(h as Node).set_process(false)

	var sc := get_tree().current_scene
	if sc != null:
		var found_hosts := sc.find_children("", "CameraHost3D", true, false)
		for fh in found_hosts:
			fh.set_process(false)

# -----------------------------------------------------------------------------
# Protagonist Resolution
# -----------------------------------------------------------------------------
func _resolve_protagonist() -> void:
	# 1. Look for existing PlayerCharacter or group "player"
	var sc := get_tree().current_scene
	if sc != null:
		var pk := sc.find_child("PlayerKnight", true, false)
		if pk is CharacterBody3D and is_instance_valid(pk):
			protagonist = pk as CharacterBody3D
			var old_pc := sc.find_child("PlayerCharacter", true, false)
			if old_pc is Node3D and old_pc != protagonist:
				(old_pc as Node3D).visible = false
				old_pc.set_physics_process(false)

	var player_group := get_tree().get_nodes_in_group("player")
	if protagonist == null:
		for node in player_group:
			if node is CharacterBody3D and is_instance_valid(node):
				protagonist = node as CharacterBody3D
				break

	if protagonist == null and sc != null:
		var pc := sc.find_child("PlayerCharacter", true, false)
		if pc is CharacterBody3D:
			protagonist = pc as CharacterBody3D

	if protagonist == null and sc != null:
		var tactical_units := get_tree().get_nodes_in_group("tactical_unit")
		for tu in tactical_units:
			if tu is CharacterBody3D:
				var tu_name := tu.name.to_lower()
				if tu_name.contains("blue") or tu_name.contains("player"):
					protagonist = tu as CharacterBody3D
					break
		if protagonist == null and not tactical_units.is_empty():
			for tu in tactical_units:
				if tu is CharacterBody3D:
					protagonist = tu as CharacterBody3D
					break

	if protagonist == null and sc != null:
		var all_bodies := sc.find_children("", "CharacterBody3D", true, false)
		for b in all_bodies:
			if b is CharacterBody3D:
				protagonist = b as CharacterBody3D
				break

	# 2. If none exists, create a visible hero avatar CharacterBody3D at Vector3(0, 1.0, 6.0)
	if protagonist == null:
		protagonist = CharacterBody3D.new()
		protagonist.name = "PlayerCharacter"
		protagonist.position = Vector3(0.0, 1.0, 6.0)

		var col := CollisionShape3D.new()
		col.name = "CollisionShape3D"
		var cap := CapsuleShape3D.new()
		cap.radius = 0.5
		cap.height = 1.8
		col.shape = cap
		col.position = Vector3(0.0, 0.9, 0.0)
		protagonist.add_child(col)

		if sc != null:
			sc.add_child(protagonist)
		else:
			add_child(protagonist)

	# 3. Ensure in group "player"
	if not protagonist.is_in_group("player"):
		protagonist.add_to_group("player")

	# 4. Check ground level (start at y = 1.0 if spawned at y > 4.0)
	if protagonist.position.y > 4.0:
		protagonist.position.y = 1.0

	# 5. Disable default input movers on protagonist so Showcase AI drives steering
	var movers := protagonist.find_children("", "MoverComponentBase", true, false)
	for m in movers:
		if "is_enabled" in m:
			m.set("is_enabled", false)

	# 6. Ensure visible 3D mesh (if first-person or empty, attach sleek cyan/steel armor capsule + visor)
	_ensure_visible_hero_mesh()

func _ensure_visible_hero_mesh() -> void:
	if protagonist == null:
		return

	# Always hide any bare primitive CapsuleMesh
	var existing_meshes := protagonist.find_children("", "MeshInstance3D", true, false)
	var has_custom_mesh := false
	for m in existing_meshes:
		if m is MeshInstance3D:
			var mi := m as MeshInstance3D
			if mi.mesh is CapsuleMesh:
				mi.visible = false
			elif mi.mesh != null:
				has_custom_mesh = true

	var bespoke_avatar := protagonist.get_node_or_null("PlayerAvatarMesh") as Node3D
	if bespoke_avatar != null:
		_normalize_bespoke_avatar_scale(bespoke_avatar)
		_avatar_visual_node = bespoke_avatar
		_avatar_base_y = bespoke_avatar.position.y
		return

	if protagonist.has_meta("player_avatar_glb") or has_custom_mesh:
		for ch in protagonist.get_children():
			if ch is Node3D and ch.name != "CollisionShape3D" and ch.name != "ActionMover3D":
				_avatar_visual_node = ch as Node3D
				_avatar_base_y = _avatar_visual_node.position.y
				return
		return

	if protagonist.get_node_or_null("ShowcaseHeroAvatar") != null:
		return

	var avatar_root := Node3D.new()
	avatar_root.name = "ShowcaseHeroAvatar"

	var armor_mat := StandardMaterial3D.new()
	armor_mat.albedo_color = Color(0.16, 0.24, 0.38)
	armor_mat.metallic = 0.72
	armor_mat.roughness = 0.30

	var accent_mat := StandardMaterial3D.new()
	accent_mat.albedo_color = Color(0.10, 0.75, 0.98)
	accent_mat.emission_enabled = true
	accent_mat.emission = Color(0.10, 0.78, 1.0)
	accent_mat.emission_energy_multiplier = 2.6

	var dark_mat := StandardMaterial3D.new()
	dark_mat.albedo_color = Color(0.10, 0.12, 0.16)
	dark_mat.roughness = 0.65

	var cape_mat := StandardMaterial3D.new()
	cape_mat.albedo_color = Color(0.76, 0.16, 0.18)
	cape_mat.roughness = 0.75

	# Torso & chest core
	var torso := MeshInstance3D.new()
	var torso_box := BoxMesh.new()
	torso_box.size = Vector3(0.58, 0.68, 0.34)
	torso.mesh = torso_box
	torso.material_override = armor_mat
	torso.position = Vector3(0.0, 1.12, 0.0)
	avatar_root.add_child(torso)

	var core := MeshInstance3D.new()
	var core_box := BoxMesh.new()
	core_box.size = Vector3(0.18, 0.18, 0.37)
	core.mesh = core_box
	core.material_override = accent_mat
	core.position = Vector3(0.0, 1.18, 0.0)
	avatar_root.add_child(core)

	# Shoulder Pauldrons
	for side in [-1.0, 1.0]:
		var pauldron := MeshInstance3D.new()
		var p_box := BoxMesh.new()
		p_box.size = Vector3(0.24, 0.22, 0.36)
		pauldron.mesh = p_box
		pauldron.material_override = armor_mat
		pauldron.position = Vector3(side * 0.38, 1.38, 0.0)
		avatar_root.add_child(pauldron)

	# Helmet Head + Glowing Visor
	var head := MeshInstance3D.new()
	var head_box := BoxMesh.new()
	head_box.size = Vector3(0.38, 0.38, 0.40)
	head.mesh = head_box
	head.material_override = armor_mat
	head.position = Vector3(0.0, 1.68, 0.0)
	avatar_root.add_child(head)

	var visor := MeshInstance3D.new()
	var v_box := BoxMesh.new()
	v_box.size = Vector3(0.34, 0.12, 0.14)
	visor.mesh = v_box
	visor.material_override = accent_mat
	visor.position = Vector3(0.0, 1.69, -0.17)
	avatar_root.add_child(visor)

	# Cloak on back
	var cape := MeshInstance3D.new()
	var cape_box := BoxMesh.new()
	cape_box.size = Vector3(0.52, 0.92, 0.06)
	cape.mesh = cape_box
	cape.material_override = cape_mat
	cape.position = Vector3(0.0, 0.96, 0.22)
	cape.rotation_degrees.x = 12.0
	avatar_root.add_child(cape)

	# Articulated Legs
	_hero_left_leg = Node3D.new()
	_hero_left_leg.position = Vector3(-0.16, 0.78, 0.0)
	avatar_root.add_child(_hero_left_leg)
	var ll_mesh := MeshInstance3D.new()
	var leg_box := BoxMesh.new()
	leg_box.size = Vector3(0.22, 0.76, 0.24)
	ll_mesh.mesh = leg_box
	ll_mesh.material_override = dark_mat
	ll_mesh.position = Vector3(0.0, -0.38, 0.0)
	_hero_left_leg.add_child(ll_mesh)

	_hero_right_leg = Node3D.new()
	_hero_right_leg.position = Vector3(0.16, 0.78, 0.0)
	avatar_root.add_child(_hero_right_leg)
	var rl_mesh := MeshInstance3D.new()
	rl_mesh.mesh = leg_box
	rl_mesh.material_override = dark_mat
	rl_mesh.position = Vector3(0.0, -0.38, 0.0)
	_hero_right_leg.add_child(rl_mesh)

	# Articulated Arms + Right-Hand Energy Blade
	_hero_left_arm = Node3D.new()
	_hero_left_arm.position = Vector3(-0.40, 1.32, 0.0)
	avatar_root.add_child(_hero_left_arm)
	var la_mesh := MeshInstance3D.new()
	var arm_box := BoxMesh.new()
	arm_box.size = Vector3(0.18, 0.62, 0.20)
	la_mesh.mesh = arm_box
	la_mesh.material_override = armor_mat
	la_mesh.position = Vector3(0.0, -0.28, 0.0)
	_hero_left_arm.add_child(la_mesh)

	_hero_right_arm = Node3D.new()
	_hero_right_arm.position = Vector3(0.40, 1.32, 0.0)
	avatar_root.add_child(_hero_right_arm)
	var ra_mesh := MeshInstance3D.new()
	ra_mesh.mesh = arm_box
	ra_mesh.material_override = armor_mat
	ra_mesh.position = Vector3(0.0, -0.28, 0.0)
	_hero_right_arm.add_child(ra_mesh)

	var blade := MeshInstance3D.new()
	var blade_box := BoxMesh.new()
	blade_box.size = Vector3(0.08, 0.10, 1.05)
	blade.mesh = blade_box
	blade.material_override = accent_mat
	blade.position = Vector3(0.0, -0.52, -0.52)
	_hero_right_arm.add_child(blade)

	protagonist.add_child(avatar_root)

func _normalize_bespoke_avatar_scale(avatar: Node3D) -> void:
	if avatar == null or protagonist == null:
		return
	var meshes := avatar.find_children("", "MeshInstance3D", true, false)
	# Runtime fallback: if a pre-fix .tscn saved an empty PlayerAvatarMesh shell, load its GLB directly.
	if meshes.is_empty() and protagonist.has_meta("player_avatar_glb"):
		var glb_path := str(protagonist.get_meta("player_avatar_glb", "")).strip_edges()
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
	var motion_style := str(protagonist.get_meta("player_motion_style", "humanoid")).strip_edges().to_lower()
	var target_extent := 2.4 if (motion_style == "vehicle" or motion_style == "hover") else 1.85
	if max_extent > 0.01 and max_extent < 1.0:
		var boost := clampf(target_extent / max_extent, 1.0, 8.0)
		avatar.scale *= boost
		avatar.position.y = -(combined_min.y * avatar.scale.y)

# -----------------------------------------------------------------------------
# Utility AI Process Loop
# -----------------------------------------------------------------------------
func _physics_process(delta: float) -> void:
	if protagonist == null or not is_instance_valid(protagonist):
		_resolve_protagonist()
		if protagonist == null:
			return

	# Pause movement & clear inputs cleanly during death/respawn countdown
	if bool(protagonist.get_meta("is_respawning", false)):
		_smooth_vel_xz = Vector3.ZERO
		protagonist.velocity.x = 0.0
		protagonist.velocity.z = 0.0
		_pulse_timers.clear()
		_key_hold_timers.clear()
		var root := get_tree().root
		if root != null:
			root.set_meta("showcase_input_state", {
				"keys": {},
				"caption": "Defeated · Respawning...",
				"mode": "Respawn",
			})
		return

	# Substrate-specific systems (run concurrently if active)
	if _is_strategy_scene():
		_step_tactical_hex_system(delta)
		_pulse_key("LMB", 0.35, "LMB · Command Unit")
		_emit_showcase_input_state(delta, "Tactical Command")
		return

	_step_voxel_builder_system(delta)

	# Steer protagonist according to current priority goal
	var hostile := _find_nearest_active_hostile()
	var harvestable := _find_nearest_harvestable()
	var collectible := _find_nearest_runner_target()
	var trigger := _find_nearest_unvisited_dialogue_trigger()

	if hostile != null and hostile.global_position.distance_to(protagonist.global_position) <= 18.0:
		# Behavior 3: Combat & Boss Skirmisher
		_physics_combat_skirmisher(delta, hostile)
		if _attack_timer < 0.25:
			_pulse_key("LMB", 0.30, "LMB · Attack")
		_emit_showcase_input_state(delta, "Combat")
	elif collectible != null:
		# Behavior 1: Collectible, Track & Impulse Pad Runner / Racer
		_physics_runner(delta, collectible)
		if protagonist.velocity.y > 1.5 or not protagonist.is_on_floor():
			_pulse_key("SPACE", 0.30, "SPACE · Boost")
		_emit_showcase_input_state(delta, "Race" if str(protagonist.get_meta("player_motion_style", "")).to_lower() == "vehicle" else "Traversal")
	elif harvestable != null and not _is_strategy_scene():
		# Behavior 2: Resource Harvester
		_physics_resource_harvester(delta, harvestable)
		if protagonist.velocity.length() < 0.5:
			_pulse_key("E", 0.35, "E · Harvest")
		_emit_showcase_input_state(delta, "Harvest")
	elif trigger != null:
		# Behavior 4: Clue / NPC / Quest Investigation
		_physics_investigator(delta, trigger)
		if protagonist.velocity.length() < 0.5:
			_pulse_key("E", 0.40, "E · Investigate")
		_emit_showcase_input_state(delta, "Investigate")
	elif hostile != null:
		_physics_combat_skirmisher(delta, hostile)
		if _attack_timer < 0.25:
			_pulse_key("LMB", 0.30, "LMB · Attack")
		_emit_showcase_input_state(delta, "Combat")
	else:
		# Default traversal / gentle wander
		_physics_idle_patrol(delta)
		_emit_showcase_input_state(delta, "Explore")

func _pulse_key(key_name: String, duration: float, caption: String = "") -> void:
	_pulse_timers[key_name] = maxf(float(_pulse_timers.get(key_name, 0.0)), duration)
	if not caption.is_empty():
		_active_action_caption = caption

func _emit_showcase_input_state(delta: float, mode_label: String) -> void:
	var active_keys: Dictionary = {}

	# Decay timed action pulses
	for k in _pulse_timers.keys().duplicate():
		var rem: float = float(_pulse_timers[k]) - delta
		if rem > 0.0:
			_pulse_timers[k] = rem
			active_keys[k] = true
		else:
			_pulse_timers.erase(k)

	# Map protagonist horizontal velocity into camera-relative W/A/S/D with 0.24s hold hysteresis
	var move_labels: Array[String] = []
	var raw_move_keys: Dictionary = {}
	if protagonist != null and is_instance_valid(protagonist):
		var vel_xz := Vector3(protagonist.velocity.x, 0.0, protagonist.velocity.z)
		if vel_xz.length() > 0.65:
			var cam := get_viewport().get_camera_3d()
			var fwd := Vector3.FORWARD
			var right := Vector3.RIGHT
			if cam != null:
				fwd = -cam.global_transform.basis.z
				fwd.y = 0.0
				fwd = fwd.normalized() if fwd.length() > 0.01 else Vector3.FORWARD
				right = cam.global_transform.basis.x
				right.y = 0.0
				right = right.normalized() if right.length() > 0.01 else Vector3.RIGHT
			var dir := vel_xz.normalized()
			var f_dot := dir.dot(fwd)
			var r_dot := dir.dot(right)
			if f_dot > 0.38:
				raw_move_keys["W"] = true
			elif f_dot < -0.38:
				raw_move_keys["S"] = true
			if r_dot > 0.38:
				raw_move_keys["D"] = true
			elif r_dot < -0.38:
				raw_move_keys["A"] = true

		if not protagonist.is_on_floor() and protagonist.velocity.y > 1.2:
			_pulse_timers["SPACE"] = maxf(float(_pulse_timers.get("SPACE", 0.0)), 0.28)
			active_keys["SPACE"] = true

	for mk in ["W", "A", "S", "D"]:
		if raw_move_keys.get(mk, false):
			_key_hold_timers[mk] = 0.24
			active_keys[mk] = true
			move_labels.append(mk)
		else:
			var hold_rem: float = float(_key_hold_timers.get(mk, 0.0)) - delta
			if hold_rem > 0.0:
				# Prevent simultaneous opposite keys while holding
				var opp := "S" if mk == "W" else ("W" if mk == "S" else ("D" if mk == "A" else "A"))
				if not raw_move_keys.get(opp, false):
					_key_hold_timers[mk] = hold_rem
					active_keys[mk] = true
					move_labels.append(mk)
				else:
					_key_hold_timers.erase(mk)
			else:
				_key_hold_timers.erase(mk)

	# Dispatch real Godot Input actions when present in InputMap
	var action_map := {
		"W": "move_forward",
		"S": "move_back",
		"A": "move_left",
		"D": "move_right",
		"SPACE": "jump",
		"E": "interact",
		"LMB": "attack",
	}
	for k in action_map:
		var act: String = action_map[k]
		if InputMap.has_action(act):
			if active_keys.get(k, false):
				if not Input.is_action_pressed(act):
					Input.action_press(act)
			elif Input.is_action_pressed(act):
				Input.action_release(act)

	var caption := _active_action_caption
	if active_keys.has("LMB"):
		caption = "LMB · Attack / Action"
	elif active_keys.has("RMB"):
		caption = "RMB · Place Block"
	elif active_keys.has("E"):
		caption = "E · Interact / Harvest"
	elif active_keys.has("SPACE"):
		caption = "SPACE · Jump / Boost"
	elif not move_labels.is_empty():
		caption = "+".join(move_labels) + " · " + mode_label
	else:
		caption = "WASD · " + mode_label

	# Animate bespoke player avatar (vehicle / hover / commander / humanoid) OR fallback rig
	if protagonist != null and is_instance_valid(protagonist):
		_showcase_sim_time += delta
		var spd := Vector2(protagonist.velocity.x, protagonist.velocity.z).length()
		var yaw_delta := angle_difference(_prev_hero_yaw, protagonist.rotation.y)
		_prev_hero_yaw = protagonist.rotation.y
		var motion_style := str(protagonist.get_meta("player_motion_style", "humanoid")).to_lower()

		if _avatar_visual_node != null and is_instance_valid(_avatar_visual_node):
			match motion_style:
				"vehicle":
					var bank := clampf(-yaw_delta * 2.8, -0.22, 0.22)
					_avatar_visual_node.rotation.z = lerp(_avatar_visual_node.rotation.z, bank, clampf(delta * 8.0, 0.0, 1.0))
					var engine_bounce := sin(_showcase_sim_time * 24.0) * (0.025 if spd > 0.5 else 0.006)
					_avatar_visual_node.position.y = _avatar_base_y + engine_bounce
					_avatar_visual_node.rotation.x = lerp(_avatar_visual_node.rotation.x, clampf(spd * 0.006, 0.0, 0.06), clampf(delta * 6.0, 0.0, 1.0))
				"hover":
					_avatar_visual_node.position.y = _avatar_base_y + 0.18 + sin(_showcase_sim_time * 3.5) * 0.12
					_avatar_visual_node.rotation.z = lerp(_avatar_visual_node.rotation.z, clampf(-yaw_delta * 2.2, -0.25, 0.25), clampf(delta * 6.0, 0.0, 1.0))
				"commander":
					_avatar_visual_node.position.y = _avatar_base_y + sin(_showcase_sim_time * 2.4) * 0.04
					_avatar_visual_node.rotation.z = lerp(_avatar_visual_node.rotation.z, clampf(-yaw_delta * 1.2, -0.10, 0.10), clampf(delta * 5.0, 0.0, 1.0))
				_:
					if spd > 0.35:
						_hero_anim_phase += delta * clampf(spd * 1.5, 4.5, 13.0)
						_avatar_visual_node.position.y = _avatar_base_y + absf(sin(_hero_anim_phase)) * 0.09
						_avatar_visual_node.rotation.z = sin(_hero_anim_phase) * 0.06
						_avatar_visual_node.rotation.x = lerp(_avatar_visual_node.rotation.x, 0.10 if not active_keys.has("LMB") else 0.22, clampf(delta * 10.0, 0.0, 1.0))
					else:
						_avatar_visual_node.position.y = _avatar_base_y + sin(_showcase_sim_time * 2.2) * 0.025
						_avatar_visual_node.rotation.z = lerp(_avatar_visual_node.rotation.z, 0.0, clampf(delta * 6.0, 0.0, 1.0))
						_avatar_visual_node.rotation.x = lerp(_avatar_visual_node.rotation.x, 0.0, clampf(delta * 6.0, 0.0, 1.0))
		else:
			if spd > 0.35:
				_hero_anim_phase += delta * clampf(spd * 1.4, 4.0, 14.0)
				var swing := sin(_hero_anim_phase) * 0.65
				if _hero_left_leg != null: _hero_left_leg.rotation.x = swing
				if _hero_right_leg != null: _hero_right_leg.rotation.x = -swing
				if _hero_left_arm != null: _hero_left_arm.rotation.x = -swing * 0.7
				if _hero_right_arm != null: _hero_right_arm.rotation.x = swing * 0.7
			if active_keys.has("LMB") and _hero_right_arm != null:
				_hero_right_arm.rotation.x = -1.25

	var root := get_tree().root
	if root != null:
		root.set_meta("showcase_input_state", {
			"keys": active_keys,
			"caption": caption,
			"mode": mode_label,
		})

# -----------------------------------------------------------------------------
# 1. Collectible & Impulse Pad Runner
# -----------------------------------------------------------------------------
func _physics_runner(delta: float, target: Node3D) -> void:
	var now := Time.get_ticks_msec()
	var is_boosted := protagonist.has_meta("speed_boost_until") and now < int(protagonist.get_meta("speed_boost_until"))
	var speed: float = 16.0 if is_boosted else 10.5

	var target_pos := target.global_position
	var to_target := (target_pos - protagonist.global_position)
	to_target.y = 0.0

	var dist := to_target.length()
	if dist > 0.4:
		var dir := to_target.normalized()
		var face_pos := Vector3(target_pos.x, protagonist.global_position.y, target_pos.z)
		if protagonist.global_position.distance_squared_to(face_pos) > 0.01:
			protagonist.look_at(face_pos, Vector3.UP)
		protagonist.velocity.x = dir.x * speed
		protagonist.velocity.z = dir.z * speed
	else:
		_recent_runner_ids[target.get_instance_id()] = now
		protagonist.velocity.x = 0.0
		protagonist.velocity.z = 0.0

	protagonist.velocity.y -= 19.6 * delta
	protagonist.move_and_slide()

func _find_nearest_runner_target() -> Node3D:
	var now := Time.get_ticks_msec()
	var best_node: Node3D = null
	var best_dist: float = 999.0
	var my_pos := protagonist.global_position

	var candidates: Array[Node] = []
	candidates.append_array(get_tree().get_nodes_in_group("collectible"))
	candidates.append_array(get_tree().get_nodes_in_group("impulse_pad"))
	candidates.append_array(get_tree().get_nodes_in_group("multiplier_gate"))

	for c in candidates:
		if c is Node3D and is_instance_valid(c):
			var n := c as Node3D
			if not n.visible:
				continue
			var inst_id := n.get_instance_id()
			var last_visited: int = int(_recent_runner_ids.get(inst_id, 0))
			if now - last_visited < 3000:
				continue
			var d := my_pos.distance_to(n.global_position)
			if d < best_dist:
				best_dist = d
				best_node = n

	return best_node

# -----------------------------------------------------------------------------
# 2. Resource Harvester
# -----------------------------------------------------------------------------
func _physics_resource_harvester(delta: float, target: Node3D) -> void:
	var target_pos := target.global_position
	var to_target := (target_pos - protagonist.global_position)
	to_target.y = 0.0

	var dist := to_target.length()
	var face_pos := Vector3(target_pos.x, protagonist.global_position.y, target_pos.z)
	if protagonist.global_position.distance_squared_to(face_pos) > 0.01:
		protagonist.look_at(face_pos, Vector3.UP)

	if dist > 2.4:
		var dir := to_target.normalized()
		protagonist.velocity.x = dir.x * 6.5
		protagonist.velocity.z = dir.z * 6.5
	else:
		protagonist.velocity.x = 0.0
		protagonist.velocity.z = 0.0

		_harvest_timer += delta
		if _harvest_timer >= 0.55:
			_harvest_timer = 0.0
			_harvest_ticks_done += 1
			_spawn_harvest_swing_effect(target)

			# Trigger harvesting tick on target
			if target.has_node("ModularEntityTraits"):
				var traits_comp: Variant = target.get_node("ModularEntityTraits")
				if traits_comp != null and traits_comp.has_method("trigger_harvest_tick"):
					traits_comp.call("trigger_harvest_tick")
			elif target.has_meta("traits_controller"):
				var tc: Variant = target.get_meta("traits_controller")
				if tc != null and tc.has_method("trigger_harvest_tick"):
					tc.call("trigger_harvest_tick")
			else:
				_manual_harvest_fallback(target)

			if _harvest_ticks_done >= 3:
				_harvest_ticks_done = 0
				_current_harvest_target = null

	protagonist.velocity.y -= 19.6 * delta
	protagonist.move_and_slide()

func _find_nearest_harvestable() -> Node3D:
	if _current_harvest_target != null and is_instance_valid(_current_harvest_target):
		if _current_harvest_target.has_meta("charges_remaining") and int(_current_harvest_target.get_meta("charges_remaining")) <= 0:
			_current_harvest_target = null
		else:
			return _current_harvest_target

	var nodes := get_tree().get_nodes_in_group("harvestable")
	var best_node: Node3D = null
	var best_dist: float = 999.0
	var my_pos := protagonist.global_position

	for n in nodes:
		if n is Node3D and is_instance_valid(n):
			var node3d := n as Node3D
			if node3d.has_meta("charges_remaining") and int(node3d.get_meta("charges_remaining")) <= 0:
				continue
			var d := my_pos.distance_to(node3d.global_position)
			if d < best_dist:
				best_dist = d
				best_node = node3d

	_current_harvest_target = best_node
	return _current_harvest_target

func _spawn_harvest_swing_effect(target: Node3D) -> void:
	var swing := MeshInstance3D.new()
	var torus := TorusMesh.new()
	torus.inner_radius = 0.6
	torus.outer_radius = 0.95
	torus.ring_segments = 6
	torus.rings = 16
	swing.mesh = torus

	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.25, 1.0, 0.65)
	mat.emission_enabled = true
	mat.emission = Color(0.25, 1.0, 0.65)
	mat.emission_energy_multiplier = 4.0
	mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	swing.set_surface_override_material(0, mat)

	var mid_pos := protagonist.global_position.lerp(target.global_position, 0.55) + Vector3(0.0, 1.1, 0.0)
	swing.global_position = mid_pos
	swing.scale = Vector3(0.2, 0.2, 0.2)

	var sc := get_tree().current_scene
	var container: Node = sc if sc != null else self
	container.add_child(swing)

	var tw := swing.create_tween()
	tw.tween_property(swing, "scale", Vector3(1.8, 0.3, 1.8), 0.25).set_trans(Tween.TRANS_QUAD).set_ease(Tween.EASE_OUT)
	tw.parallel().tween_property(mat, "albedo_color:a", 0.0, 0.25)
	tw.tween_callback(swing.queue_free)

func _find_nearest_unvisited_dialogue_trigger() -> Node3D:
	var candidates: Array[Node] = []
	candidates.append_array(get_tree().get_nodes_in_group("dialogue_trigger"))
	candidates.append_array(get_tree().get_nodes_in_group("objective"))
	var best: Node3D = null
	var best_dist: float = 999.0
	for c in candidates:
		if c is Node3D and is_instance_valid(c):
			var n := c as Node3D
			var last_t: float = float(_visited_trigger_ids.get(n.get_instance_id(), -999.0))
			if _showcase_sim_time - last_t < 6.0:
				continue
			var d := protagonist.global_position.distance_to(n.global_position)
			if d < best_dist:
				best_dist = d
				best = n
	return best

func _physics_investigator(delta: float, target: Node3D) -> void:
	var to_t := target.global_position - protagonist.global_position
	to_t.y = 0.0
	var dist := to_t.length()
	if to_t.length_squared() > 0.01:
		var yaw := atan2(-to_t.x, -to_t.z)
		protagonist.rotation.y = lerp_angle(protagonist.rotation.y, yaw, clampf(delta * 6.5, 0.0, 1.0))
	if dist > 2.6:
		var dir := to_t.normalized()
		protagonist.velocity.x = dir.x * 6.2
		protagonist.velocity.z = dir.z * 6.2
		_trigger_pause_timer = 0.0
	else:
		protagonist.velocity.x = 0.0
		protagonist.velocity.z = 0.0
		_trigger_pause_timer += delta
		if _trigger_pause_timer >= 1.2:
			_trigger_pause_timer = 0.0
			_visited_trigger_ids[target.get_instance_id()] = _showcase_sim_time
			var sc := get_tree().current_scene
			if sc != null:
				sc.set_meta("score", int(sc.get_meta("score", 0)) + 1)
			_spawn_floating_label("Clue / Quest +1", Color(0.35, 0.88, 1.0), target.global_position + Vector3(0.0, 2.2, 0.0))
	protagonist.velocity.y -= 19.6 * delta
	protagonist.move_and_slide()

func _manual_harvest_fallback(target: Node3D) -> void:
	var res_name := str(target.get_meta("resource_name", "Resource"))
	var charges: int = int(target.get_meta("charges_remaining", 5)) - 1
	target.set_meta("charges_remaining", charges)

	var sc := get_tree().current_scene
	if sc != null:
		var tot: int = int(sc.get_meta("harvested_total", 0)) + 1
		sc.set_meta("harvested_total", tot)
		var safe := res_name.strip_edges().to_lower().replace(" ", "_").replace("-", "_")
		var sanitized := ""
		for ch_i in range(safe.length()):
			var ch := safe[ch_i]
			if (ch >= "a" and ch <= "z") or (ch >= "0" and ch <= "9") or ch == "_":
				sanitized += ch
		if sanitized.is_empty():
			sanitized = "resource"
		var key := "harvested_" + sanitized
		var item_tot: int = int(sc.get_meta(key, 0)) + 1
		sc.set_meta(key, item_tot)

	_spawn_floating_label("+1 %s" % res_name, Color(0.2, 0.9, 0.4), target.global_position + Vector3(0.0, 2.2, 0.0))

# -----------------------------------------------------------------------------
# 3. Combat & Boss Skirmisher
# -----------------------------------------------------------------------------
func _physics_combat_skirmisher(delta: float, hostile: Node3D) -> void:
	var h_pos := hostile.global_position
	var to_hostile := h_pos - protagonist.global_position
	to_hostile.y = 0.0
	if to_hostile.length_squared() > 0.01:
		var target_yaw := atan2(-to_hostile.x, -to_hostile.z)
		protagonist.rotation.y = lerp_angle(protagonist.rotation.y, target_yaw, clampf(delta * 7.5, 0.0, 1.0))

	var cur_dist := to_hostile.length()
	var fwd := to_hostile.normalized() if cur_dist > 0.05 else Vector3.FORWARD
	var strafe := Vector3(-fwd.z, 0.0, fwd.x)

	# Continuous smooth radial spring around ideal 7.8m skirmish ring + steady orbit strafe (zero boundary flip-flop!)
	var radial_weight := clampf((cur_dist - 7.8) / 2.8, -0.75, 0.85)
	var move_vec := fwd * radial_weight + strafe * 0.85

	# Soft smooth repulsion from hazard emitters
	var hazards := get_tree().get_nodes_in_group("hazard_emitter")
	for haz in hazards:
		if haz is Node3D and is_instance_valid(haz):
			var hz_pos := (haz as Node3D).global_position
			var hz_dist := protagonist.global_position.distance_to(hz_pos)
			if hz_dist < 4.2 and hz_dist > 0.05:
				var repulse := (protagonist.global_position - hz_pos).normalized()
				repulse.y = 0.0
				var strength := clampf((4.2 - hz_dist) / 4.2, 0.0, 1.0) * 1.6
				move_vec += repulse * strength

	move_vec.y = 0.0
	var desired_vel := move_vec.normalized() * 6.8 if move_vec.length_squared() > 0.01 else Vector3.ZERO
	_smooth_vel_xz = _smooth_vel_xz.lerp(desired_vel, clampf(delta * 5.0, 0.0, 1.0))
	protagonist.velocity.x = _smooth_vel_xz.x
	protagonist.velocity.z = _smooth_vel_xz.z

	protagonist.velocity.y -= 19.6 * delta
	protagonist.move_and_slide()

	# Steady deliberate projectile cadence every 0.55s
	_attack_timer += delta
	if _attack_timer >= 0.55:
		_attack_timer = 0.0
		_fire_combat_projectile(hostile)

func _find_nearest_active_hostile() -> Node3D:
	# Keep target lock for 2.0s to prevent abrupt target/camera ping-ponging
	_hostile_lock_timer = maxf(0.0, _hostile_lock_timer - get_physics_process_delta_time())
	if _locked_hostile != null and is_instance_valid(_locked_hostile) and _hostile_lock_timer > 0.0:
		var alive := not _locked_hostile.has_meta("current_hp") or float(_locked_hostile.get_meta("current_hp")) > 0.0
		if alive and protagonist.global_position.distance_to(_locked_hostile.global_position) < 34.0:
			return _locked_hostile

	var best_hostile: Node3D = null
	var best_dist: float = 35.0
	var my_pos := protagonist.global_position

	var candidates: Array[Node] = []
	candidates.append_array(get_tree().get_nodes_in_group("boss_target"))
	candidates.append_array(get_tree().get_nodes_in_group("hostile_unit"))

	var combat_units := get_tree().get_nodes_in_group("combat_unit")
	for cu in combat_units:
		if cu is Node3D and not candidates.has(cu):
			if cu.has_meta("role") and (str(cu.get_meta("role")) == "boss" or str(cu.get_meta("role")) == "minion"):
				candidates.append(cu)
			elif cu.has_meta("faction") and str(cu.get_meta("faction")) == "hostile":
				candidates.append(cu)

	for c in candidates:
		if c is Node3D and is_instance_valid(c) and c != protagonist:
			var n := c as Node3D
			if n.has_meta("current_hp") and float(n.get_meta("current_hp")) <= 0.0:
				continue
			var d := my_pos.distance_to(n.global_position)
			if d < best_dist:
				best_dist = d
				best_hostile = n

	if best_hostile != null:
		_locked_hostile = best_hostile
		_hostile_lock_timer = 2.0
	return best_hostile

func _fire_combat_projectile(target: Node3D) -> void:
	var proj := MeshInstance3D.new()
	var sm := SphereMesh.new()
	sm.radius = 0.24
	sm.height = 0.48
	proj.mesh = sm

	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.20, 0.90, 1.0) # Bright cyan
	mat.emission_enabled = true
	mat.emission = Color(0.20, 0.90, 1.0)
	mat.emission_energy_multiplier = 4.0
	proj.set_surface_override_material(0, mat)

	var start_pos := protagonist.global_position + Vector3(0.0, 1.2, 0.0)
	var target_pos := target.global_position + Vector3(0.0, 1.0, 0.0)
	var sc := get_tree().current_scene
	var container: Node = sc if sc != null else self
	container.add_child(proj)
	proj.global_position = start_pos

	var dist := start_pos.distance_to(target_pos)
	var flight_time := clampf(dist / 28.0, 0.1, 0.45)

	var tw := proj.create_tween()
	tw.tween_property(proj, "global_position", target_pos, flight_time)
	tw.tween_callback(func():
		if is_instance_valid(target):
			ModularEntityTraitsScript.damage_entity(target, 75.0)
		if is_instance_valid(proj):
			proj.queue_free()
	)

# -----------------------------------------------------------------------------
# 4. Tactical Hex Commander
# -----------------------------------------------------------------------------
func _step_tactical_hex_system(delta: float) -> void:
	if not _is_strategy_scene():
		return

	_turn_timer += delta
	if _turn_timer < 0.85:
		return
	_turn_timer = 0.0

	var sc := get_tree().current_scene
	var tm: TurnManager = null
	var tms := get_tree().get_nodes_in_group("turn_manager")
	if not tms.is_empty() and tms[0] is TurnManager:
		tm = tms[0] as TurnManager
	elif sc != null:
		var found_tms := sc.find_children("", "TurnManager", true, false)
		if not found_tms.is_empty():
			tm = found_tms[0] as TurnManager

	if tm != null:
		var did_consume := tm.consume_ap(1)
		if not did_consume or tm.current_ap <= 0:
			tm.end_current_turn()
			_spawn_floating_label("ROUND ADVANCED", Color(0.3, 0.85, 1.0), Vector3(0.0, 3.2, 0.0))
		else:
			_spawn_floating_label("TACTICAL COMMAND", Color(1.0, 0.85, 0.2), Vector3(0.0, 3.2, 0.0))

	# Advance opposing tactical units toward each other across the hex board
	_advance_tactical_knights()

func _advance_tactical_knights() -> void:
	var units := get_tree().get_nodes_in_group("tactical_unit")
	if units.is_empty():
		units = get_tree().get_nodes_in_group("combat_unit")

	var blue_knights: Array[Node3D] = []
	var red_knights: Array[Node3D] = []

	for u in units:
		if u is Node3D and is_instance_valid(u):
			var n := u as Node3D
			if n.has_meta("current_hp") and float(n.get_meta("current_hp")) <= 0.0:
				continue
			var faction: String = str(n.get_meta("faction", "")).to_lower()
			var uname: String = n.name.to_lower()
			if faction == "blue_army" or uname.contains("blue") or faction == "player":
				blue_knights.append(n)
			elif faction == "hostile" or uname.contains("crimson") or uname.contains("red"):
				red_knights.append(n)

	if blue_knights.is_empty() or red_knights.is_empty():
		return

	# Pair the closest blue and red knight
	var closest_blue: Node3D = null
	var closest_red: Node3D = null
	var min_dist: float = 999.0

	for bk in blue_knights:
		for rk in red_knights:
			var d := bk.global_position.distance_to(rk.global_position)
			if d < min_dist:
				min_dist = d
				closest_blue = bk
				closest_red = rk

	if closest_blue != null and closest_red != null:
		if min_dist <= 3.2:
			# Combat clash!
			ModularEntityTraitsScript.damage_entity(closest_red, 40.0)
			_spawn_floating_label("TACTICAL STRIKE -40", Color(1.0, 0.3, 0.2), closest_red.global_position + Vector3(0.0, 2.2, 0.0))
			_spawn_tactical_bolt(closest_blue.global_position + Vector3(0.0, 1.0, 0.0), closest_red.global_position + Vector3(0.0, 1.0, 0.0), Color(0.1, 0.8, 1.0))
			_spawn_tactical_bolt(closest_red.global_position + Vector3(0.0, 1.0, 0.0), closest_blue.global_position + Vector3(0.0, 1.0, 0.0), Color(1.0, 0.2, 0.1))
		else:
			var step_dir := (closest_red.global_position - closest_blue.global_position).normalized()
			step_dir.y = 0.0
			var next_b := closest_blue.global_position + step_dir * 1.2
			var next_r := closest_red.global_position - step_dir * 1.2

			var tw_b := closest_blue.create_tween()
			tw_b.tween_property(closest_blue, "global_position", next_b, 0.35).set_trans(Tween.TRANS_QUAD).set_ease(Tween.EASE_OUT)

			var tw_r := closest_red.create_tween()
			tw_r.tween_property(closest_red, "global_position", next_r, 0.35).set_trans(Tween.TRANS_QUAD).set_ease(Tween.EASE_OUT)

			closest_blue.look_at(Vector3(closest_red.global_position.x, closest_blue.global_position.y, closest_red.global_position.z), Vector3.UP)
			closest_red.look_at(Vector3(closest_blue.global_position.x, closest_red.global_position.y, closest_blue.global_position.z), Vector3.UP)

			_spawn_tactical_bolt(next_b + Vector3(0.0, 1.0, 0.0), next_r + Vector3(0.0, 1.0, 0.0), Color(0.2, 0.7, 1.0))

# -----------------------------------------------------------------------------
# 5. Voxel Builder & Miner
# -----------------------------------------------------------------------------
func _step_voxel_builder_system(delta: float) -> void:
	if not _is_voxel_scene():
		return

	_voxel_timer += delta
	if _voxel_timer < 0.75:
		return
	_voxel_timer = 0.0

	var sc := get_tree().current_scene
	if sc == null or protagonist == null:
		return

	var edits: int = int(sc.get_meta("voxel_edits", 0)) + 1
	sc.set_meta("voxel_edits", edits)

	# Spawn / mine a visible 1x1x1 terraced voxel block near protagonist
	var block := MeshInstance3D.new()
	block.name = "ShowcaseVoxel_%d" % edits
	var bm := BoxMesh.new()
	bm.size = Vector3(1.0, 1.0, 1.0)
	block.mesh = bm

	var mat := StandardMaterial3D.new()
	mat.albedo_color = Color(0.24, 0.68, 0.28) if (edits % 2 == 0) else Color(0.48, 0.35, 0.20)
	mat.roughness = 0.85
	block.set_surface_override_material(0, mat)

	var angle: float = float(edits) * 1.3
	var offset := Vector3(cos(angle) * 2.4, 0.5, sin(angle) * 2.4)
	block.global_position = protagonist.global_position + offset
	block.scale = Vector3(0.01, 0.01, 0.01)

	sc.add_child(block)

	var tw := block.create_tween()
	tw.tween_property(block, "scale", Vector3(1.0, 1.0, 1.0), 0.22).set_trans(Tween.TRANS_BACK).set_ease(Tween.EASE_OUT)
	tw.tween_interval(2.5)
	tw.tween_property(block, "scale", Vector3(0.01, 0.01, 0.01), 0.22)
	tw.tween_callback(block.queue_free)

	_spawn_floating_label("+1 Voxel Block", Color(0.3, 1.0, 0.5), block.global_position + Vector3(0.0, 1.4, 0.0))

# -----------------------------------------------------------------------------
# Idle Patrol Traversal
# -----------------------------------------------------------------------------
func _physics_idle_patrol(delta: float) -> void:
	var objectives := get_tree().get_nodes_in_group("objective")
	var target_pos := Vector3.ZERO
	if not objectives.is_empty() and objectives[0] is Node3D:
		target_pos = (objectives[0] as Node3D).global_position

	var to_obj := (target_pos - protagonist.global_position)
	to_obj.y = 0.0
	if to_obj.length() > 3.0:
		var dir := to_obj.normalized()
		protagonist.velocity.x = dir.x * 5.0
		protagonist.velocity.z = dir.z * 5.0
	else:
		protagonist.velocity.x = 0.0
		protagonist.velocity.z = 0.0

	protagonist.velocity.y -= 19.6 * delta
	protagonist.move_and_slide()

# -----------------------------------------------------------------------------
# Cinematic Action Camera Director
# -----------------------------------------------------------------------------
func _process(delta: float) -> void:
	var cam := get_viewport().get_camera_3d()
	if cam == null:
		var sc := get_tree().current_scene
		if sc != null:
			var cams := sc.find_children("", "Camera3D", true, false)
			if not cams.is_empty():
				cam = cams[0] as Camera3D
				cam.current = true

	if cam == null or protagonist == null or not is_instance_valid(protagonist):
		return

	# Compute smooth focus point blending 70% protagonist + 30% target
	var best_target := _find_best_camera_target()
	var target_pos := best_target.global_position if best_target != null else protagonist.global_position
	var raw_focus := protagonist.global_position * 0.7 + target_pos * 0.3 + Vector3(0.0, 1.4, 0.0)

	if _smooth_focus == Vector3.ZERO:
		_smooth_focus = raw_focus
	else:
		_smooth_focus = _smooth_focus.lerp(raw_focus, clampf(delta * 3.2, 0.0, 1.0))

	# Smooth gentle orbit around _smooth_focus at 11.0 deg/s
	_orbit_angle += deg_to_rad(11.0 * delta)

	var is_hex := _is_strategy_scene()
	var radius: float = 13.5 if is_hex else 11.5
	var height: float = 11.0 if is_hex else 5.8

	var cam_pos := _smooth_focus + Vector3(cos(_orbit_angle) * radius, height, sin(_orbit_angle) * radius)

	cam.fov = 58.0
	cam.look_at_from_position(cam_pos, _smooth_focus, Vector3.UP)

func _find_best_camera_target() -> Node3D:
	var hostile := _find_nearest_active_hostile()
	if hostile != null:
		return hostile

	var harvestable := _find_nearest_harvestable()
	if harvestable != null:
		return harvestable

	var runner := _find_nearest_runner_target()
	if runner != null:
		return runner

	var objectives := get_tree().get_nodes_in_group("objective")
	for o in objectives:
		if o is Node3D and is_instance_valid(o):
			return o as Node3D

	return null

# -----------------------------------------------------------------------------
# Helper Queries
# -----------------------------------------------------------------------------
func _is_strategy_scene() -> bool:
	var sc := get_tree().current_scene
	if sc == null:
		return false
	if sc.has_meta("hex_substrate") or not get_tree().get_nodes_in_group("hex_tile").is_empty():
		return true
	return sc.find_children("", "TurnManager", true, false).size() > 0

func _is_voxel_scene() -> bool:
	var sc := get_tree().current_scene
	if sc == null:
		return false
	if sc.has_meta("voxel_substrate"):
		return true
	return sc.find_children("", "VoxelWorldGenerator", true, false).size() > 0

func _spawn_floating_label(text: String, color: Color, world_pos: Vector3) -> void:
	if not is_inside_tree():
		return

	var lbl := Label3D.new()
	lbl.text = text
	lbl.billboard = BaseMaterial3D.BILLBOARD_ENABLED
	lbl.modulate = color
	lbl.font_size = 36
	lbl.outline_size = 8
	lbl.outline_modulate = Color.BLACK
	var sc := get_tree().current_scene
	var container: Node = sc if sc != null else self
	container.add_child(lbl)
	lbl.global_position = world_pos

	var tw := lbl.create_tween()
	tw.tween_property(lbl, "global_position:y", lbl.global_position.y + 1.2, 0.9)
	tw.parallel().tween_property(lbl, "modulate:a", 0.0, 0.9).set_delay(0.3)
	tw.tween_callback(lbl.queue_free)


func _spawn_tactical_bolt(from_pos: Vector3, to_pos: Vector3, color: Color) -> void:
	var bolt := MeshInstance3D.new()
	var sm := SphereMesh.new()
	sm.radius = 0.18
	sm.height = 0.36
	bolt.mesh = sm

	var mat := StandardMaterial3D.new()
	mat.albedo_color = color
	mat.emission_enabled = true
	mat.emission = color
	mat.emission_energy_multiplier = 4.0
	bolt.set_surface_override_material(0, mat)

	var sc := get_tree().current_scene
	var container: Node = sc if sc != null else self
	container.add_child(bolt)
	bolt.global_position = from_pos

	var tw := bolt.create_tween()
	tw.tween_property(bolt, "global_position", to_pos, 0.28).set_trans(Tween.TRANS_QUAD).set_ease(Tween.EASE_OUT)
	tw.tween_callback(bolt.queue_free)
