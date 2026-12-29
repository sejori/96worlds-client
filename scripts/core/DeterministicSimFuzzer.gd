class_name DeterministicSimFuzzer
extends Node
## DeterministicSimFuzzer.gd
## Seeded Deterministic Simulation Testing (DST) & Adversarial Input/State Fuzzer.
## Modeled on FoundationDB/TigerBeetle VOPR and Godot "Input -> Verb -> Seam" QA.
## Triggered via `--dst-fuzz` (optional `--seeds=N`, `--ticks-per-seed=N`).
## Asserts TLA+-mapped safety & liveness invariants from GameLoopAndCombat.tla
## on every single fixed physics tick, printing DST_FUZZER_JSON:{...} and exiting
## non-zero if any invariant violation occurs.

const DEFAULT_SEEDS: int = 3
const DEFAULT_TICKS_PER_SEED: int = 240
const RESPAWN_LIVENESS_MAX_TICKS: int = 210
const TELEPORT_DELTA_M: float = 2.5
const FLOOR_MIN_Y: float = -15.0
const CEIL_MAX_Y: float = 120.0
const MIN_MOVEMENT_PER_SEED_M: float = 1.5

var _seeds_total: int = DEFAULT_SEEDS
var _ticks_per_seed: int = DEFAULT_TICKS_PER_SEED
var _seed_idx: int = 0
var _tick: int = 0
var _total_ticks: int = 0
var _rng: RandomNumberGenerator = RandomNumberGenerator.new()

var _player: Node3D = null
var _boss: Node3D = null
var _initial_spawn: Vector3 = Vector3.ZERO
var _initial_spawn_captured: bool = false

var _prev_pos: Vector3 = Vector3.ZERO
var _has_prev_pos: bool = false
var _seed_distance_m: float = 0.0
var _seed_respawn_ticks: int = 0
var _seed_saw_respawn: bool = false
var _seed_recovered_respawn: bool = false
var _was_respawning: bool = false
var _seed_stress_injected: bool = false
var _seed_max_hit_seen: float = 0.0
var _prev_hp: float = -1.0
var _boot_warmup: int = 0
var _chunks_at_seed_start: int = 0
var _chunks_initial: int = -1
var _streaming_enabled: bool = false

var _violations: Array[Dictionary] = []
var _seed_results: Array[Dictionary] = []
var _seed_violations: int = 0
var _active_actions: Array[String] = []

func _ready() -> void:
	process_mode = Node.PROCESS_MODE_ALWAYS
	process_priority = 210
	process_physics_priority = 210
	_parse_args()
	_start_seed(_seed_idx)
	_ensure_active_play_state.call_deferred()

func _ensure_active_play_state() -> void:
	get_tree().paused = false
	var sc: Node = get_tree().current_scene
	if sc != null:
		sc.set_meta("game_loop_enabled", false)
		var ov: Node = sc.get_node_or_null("SceneReactiveOverlay")
		if ov != null and ov.has_method("_set_game_state"):
			ov.call("_set_game_state", 1)

func _parse_args() -> void:
	var all_args: PackedStringArray = OS.get_cmdline_args()
	all_args.append_array(OS.get_cmdline_user_args())
	for arg in all_args:
		if arg.begins_with("--seeds="):
			var n: int = int(arg.trim_prefix("--seeds="))
			if n >= 1 and n <= 16:
				_seeds_total = n
		elif arg.begins_with("--ticks-per-seed="):
			var t: int = int(arg.trim_prefix("--ticks-per-seed="))
			if t >= 60 and t <= 1200:
				_ticks_per_seed = t

func _current_seed_value() -> int:
	return 1001 + _seed_idx * 1001

func _start_seed(idx: int) -> void:
	_seed_idx = idx
	_tick = 0
	_seed_distance_m = 0.0
	_seed_respawn_ticks = 0
	_seed_saw_respawn = false
	_seed_recovered_respawn = false
	_was_respawning = false
	_seed_stress_injected = false
	_seed_max_hit_seen = 0.0
	_seed_violations = 0
	_has_prev_pos = false
	_prev_hp = -1.0
	_rng.seed = _current_seed_value()
	_release_all_actions()
	var sc_start: Node = get_tree().current_scene if get_tree() != null else null
	if sc_start != null:
		_streaming_enabled = bool(sc_start.get_meta("procedural_streaming_enabled", false))
		_chunks_at_seed_start = int(sc_start.get_meta("chunks_generated_total", 0))
		if _chunks_initial < 0 and _chunks_at_seed_start > 0:
			_chunks_initial = _chunks_at_seed_start

	if _player != null and is_instance_valid(_player) and _initial_spawn_captured:
		_player.global_position = _initial_spawn
		_player.rotation = Vector3.ZERO
		if _player is CharacterBody3D:
			(_player as CharacterBody3D).velocity = Vector3.ZERO
		var max_hp_v: float = float(_player.get_meta("max_hp", 100.0))
		_player.set_meta("current_hp", max_hp_v)
		_player.set_meta("is_respawning", false)
		if "hp" in _player:
			_player.set("hp", max_hp_v)
		var tc_v: Variant = _player.get_meta("traits_controller", null)
		if tc_v != null and is_instance_valid(tc_v):
			tc_v.set("_combat_current_hp", max_hp_v)
			tc_v.set("_is_defeated", false)
			tc_v.set("_spawn_invuln_remaining", 0.0)
			tc_v.set("_hurt_invuln_remaining", 0.0)

func _physics_process(delta: float) -> void:
	# Allow 5 warmup physics frames so SceneLoader and ModularEntityTraits finish _ready
	if _boot_warmup < 5:
		_boot_warmup += 1
		if _boot_warmup == 2:
			_ensure_active_play_state()
		if _player == null or not is_instance_valid(_player):
			_player = _find_player()
		if _boss == null or not is_instance_valid(_boss):
			_boss = _find_boss()
		if _player != null and not _initial_spawn_captured:
			_initial_spawn = _player.global_position
			_initial_spawn_captured = true
		return

	if _player == null or not is_instance_valid(_player):
		_player = _find_player()
	if _boss == null or not is_instance_valid(_boss):
		_boss = _find_boss()

	_tick += 1
	_total_ticks += 1

	var seed_val: int = _current_seed_value()
	_drive_adversarial_inputs(seed_val, delta)
	_check_invariants(seed_val)

	if _tick >= _ticks_per_seed:
		_finalize_current_seed(seed_val)
		if _seed_idx + 1 < _seeds_total:
			_start_seed(_seed_idx + 1)
		else:
			_emit_report_and_quit()

func _drive_adversarial_inputs(_seed_val: int, delta: float) -> void:
	# Alternate directional movement and adversarial spam deterministically from _rng
	# Seed 3 (index 2) when procedural streaming is active: walk steadily outward
	# toward the terrain edge to assert INV_TERRAIN_EXPANSION!
	if _seed_idx == 2 and _streaming_enabled:
		_release_movement_actions()
		_press_action("move_right")
		_press_action("move_back")
	elif _tick % 12 == 1 or _rng.randf() < 0.18:
		_release_movement_actions()
		var move_roll: int = _rng.randi_range(0, 5)
		match move_roll:
			0:
				_press_action("move_forward")
			1:
				_press_action("move_back")
			2:
				_press_action("move_left")
			3:
				_press_action("move_right")
			4:
				_press_action("move_forward")
				_press_action("move_right")
			5:
				_press_action("move_back")
				_press_action("move_left")

	# Direct fallback movement if scene's player node is a plain Node3D with Showcase movement metadata
	# (otherwise Input.action_press drives CharacterBody3D / player_controller directly)
	if _player != null and is_instance_valid(_player) and not (_player is CharacterBody3D):
		var is_resp: bool = bool(_player.get_meta("is_respawning", false))
		if not is_resp:
			var move_vec: Vector3 = Vector3.ZERO
			if Input.is_action_pressed("move_left"):
				move_vec.x -= 1.0
			if Input.is_action_pressed("move_right"):
				move_vec.x += 1.0
			if Input.is_action_pressed("move_forward"):
				move_vec.z -= 1.0
			if Input.is_action_pressed("move_back"):
				move_vec.z += 1.0
			if move_vec.length_squared() > 0.01:
				move_vec = move_vec.normalized()
				_player.global_position += move_vec * 6.5 * delta
				if not _streaming_enabled:
					var bound: float = float(get_tree().current_scene.get_meta("world_bounds_half_extent", 360.0)) if get_tree().current_scene != null else 360.0
					if bound > 10.0:
						_player.global_position.x = clampf(_player.global_position.x, -bound, bound)
						_player.global_position.z = clampf(_player.global_position.z, -bound, bound)

	# Spam jump & abilities deterministically
	if _tick % 17 == 0 and InputMap.has_action("jump"):
		Input.action_press("jump")
	elif _tick % 17 == 3 and InputMap.has_action("jump"):
		Input.action_release("jump")

	if _tick % 9 == 0 and InputMap.has_action("ability_primary"):
		Input.action_press("ability_primary")
	elif _tick % 9 == 2 and InputMap.has_action("ability_primary"):
		Input.action_release("ability_primary")

	if _tick % 23 == 0 and InputMap.has_action("ability_secondary"):
		Input.action_press("ability_secondary")
	elif _tick % 23 == 3 and InputMap.has_action("ability_secondary"):
		Input.action_release("ability_secondary")

	# Seed #2 (index 1): inject deterministic lethal combat stress to exercise
	# RESPAWNING -> 2.0s countdown -> INVULN -> PLAYING state machine from GameLoopAndCombat.tla
	if _seed_idx == 1 and not _seed_stress_injected and _tick >= 40 and _player != null and is_instance_valid(_player):
		_seed_stress_injected = true
		var tc_v: Variant = _player.get_meta("traits_controller", null)
		if tc_v != null and is_instance_valid(tc_v) and tc_v.has_method("apply_damage"):
			tc_v.set("_spawn_invuln_remaining", 0.0)
			tc_v.set("_hurt_invuln_remaining", 0.0)
			# Repeated valid damage ticks simulating sustained boss hits (each capped <= 22% max HP)
			for _i in range(6):
				tc_v.set("_hurt_invuln_remaining", 0.0)
				tc_v.call("apply_damage", 999.0)

func _check_invariants(seed_val: int) -> void:
	# INV_CAMERA_VALID
	var cam: Camera3D = get_viewport().get_camera_3d()
	if cam == null:
		_record_violation(seed_val, "INV_CAMERA_VALID", "Active Camera3D is null")
	else:
		var cp: Vector3 = cam.global_position
		if not _is_finite_vec3(cp) or cp.y < -2.0:
			_record_violation(seed_val, "INV_CAMERA_VALID", "Invalid camera position %s" % str(cp))

	if _player == null or not is_instance_valid(_player):
		return

	var pos: Vector3 = _player.global_position
	var rot: Vector3 = _player.rotation

	# INV_NO_NAN_TRANSFORM (player)
	if not _is_finite_vec3(pos) or not _is_finite_vec3(rot):
		_record_violation(seed_val, "INV_NO_NAN_TRANSFORM", "Player has non-finite transform pos=%s rot=%s" % [str(pos), str(rot)])
		return

	# INV_NO_FLOOR_TUNNEL
	if pos.y < FLOOR_MIN_Y or pos.y > CEIL_MAX_Y:
		_record_violation(seed_val, "INV_NO_FLOOR_TUNNEL", "Player Y=%.2f outside [%.1f, %.1f]" % [pos.y, FLOOR_MIN_Y, CEIL_MAX_Y])

	# INV_HEALTH_BOUNDS (player)
	var cur_hp: float = float(_player.get_meta("current_hp", 100.0))
	var max_hp: float = float(_player.get_meta("max_hp", 100.0))
	if not is_finite(cur_hp) or not is_finite(max_hp) or cur_hp < -0.01 or (max_hp > 0.0 and cur_hp > max_hp + 0.01):
		_record_violation(seed_val, "INV_HEALTH_BOUNDS", "Player HP out of bounds: %.2f / %.2f" % [cur_hp, max_hp])

	if _prev_hp >= 0.0 and cur_hp < _prev_hp:
		var hit: float = _prev_hp - cur_hp
		if hit > _seed_max_hit_seen:
			_seed_max_hit_seen = hit
	_prev_hp = cur_hp

	# INV_RESPAWN_LIVENESS
	var is_respawning: bool = bool(_player.get_meta("is_respawning", false)) or cur_hp <= 0.0
	if is_respawning:
		_seed_saw_respawn = true
		_seed_respawn_ticks += 1
		if _seed_respawn_ticks > RESPAWN_LIVENESS_MAX_TICKS:
			_record_violation(seed_val, "INV_RESPAWN_LIVENESS", "Player stuck dead/respawning for %d ticks" % _seed_respawn_ticks)
	else:
		if _was_respawning and _seed_saw_respawn:
			_seed_recovered_respawn = true
		_seed_respawn_ticks = 0

	# INV_NO_ILLEGAL_TELEPORT (ignore explicit respawn recovery frame)
	if _has_prev_pos:
		var xz_delta: float = Vector2(pos.x - _prev_pos.x, pos.z - _prev_pos.z).length()
		if not is_respawning and not _was_respawning:
			if xz_delta > TELEPORT_DELTA_M:
				_record_violation(seed_val, "INV_NO_ILLEGAL_TELEPORT", "Player jumped %.2fm in single tick" % xz_delta)
			else:
				_seed_distance_m += xz_delta

	_was_respawning = is_respawning
	_prev_pos = pos
	_has_prev_pos = true

	# Boss & hostile invariants
	if _boss != null and is_instance_valid(_boss):
		if not _is_finite_vec3(_boss.global_position):
			_record_violation(seed_val, "INV_NO_NAN_TRANSFORM", "Boss has non-finite position")
		var b_hp: float = float(_boss.get_meta("current_hp", 0.0))
		var b_max: float = float(_boss.get_meta("max_hp", 0.0))
		if b_max > 0.0 and (not is_finite(b_hp) or b_hp < -0.01 or b_hp > b_max + 0.01):
			_record_violation(seed_val, "INV_HEALTH_BOUNDS", "Boss HP out of bounds: %.2f / %.2f" % [b_hp, b_max])

	var hostiles: Array[Node] = get_tree().get_nodes_in_group("hostile_unit")
	for h in hostiles:
		if h is Node3D and is_instance_valid(h):
			var h3: Node3D = h as Node3D
			if not _is_finite_vec3(h3.global_position):
				_record_violation(seed_val, "INV_NO_NAN_TRANSFORM", "Hostile %s has non-finite position" % h3.name)
			var h_hp: float = float(h3.get_meta("current_hp", 0.0))
			var h_max: float = float(h3.get_meta("max_hp", 0.0))
			if h_max > 0.0 and (not is_finite(h_hp) or h_hp < -0.01 or h_hp > h_max + 0.01):
				_record_violation(seed_val, "INV_HEALTH_BOUNDS", "Hostile %s HP out of bounds: %.2f / %.2f" % [h3.name, h_hp, h_max])

func _finalize_current_seed(seed_val: int) -> void:
	# INV_ZERO_STUCK_DEADLOCK (only when a player node exists and scene is interactive/playable)
	if _player != null and is_instance_valid(_player) and _seed_distance_m < MIN_MOVEMENT_PER_SEED_M:
		# Note: if player spent most of the seed respawning, skip stuck check
		if not _seed_saw_respawn:
			_record_violation(seed_val, "INV_ZERO_STUCK_DEADLOCK", "Player moved only %.2fm over %d ticks (min %.1fm)" % [_seed_distance_m, _ticks_per_seed, MIN_MOVEMENT_PER_SEED_M])

	# INV_TERRAIN_EXPANSION: when procedural streaming is active, walking outward must expand chunks
	var sc_end: Node = get_tree().current_scene if get_tree() != null else null
	var chunks_end: int = int(sc_end.get_meta("chunks_generated_total", 0)) if sc_end != null else 0
	var baseline_chunks: int = _chunks_initial if _chunks_initial > 0 else _chunks_at_seed_start
	if _seed_idx == 2 and _streaming_enabled and _seed_distance_m > 16.0 and chunks_end <= baseline_chunks:
		_record_violation(seed_val, "INV_TERRAIN_EXPANSION", "Chunks did not expand after moving %.1fm (baseline=%d start=%d end=%d)" % [_seed_distance_m, baseline_chunks, _chunks_at_seed_start, chunks_end])

	_seed_results.append({
		"seed": seed_val,
		"ticks": _tick,
		"distance_m": snappedf(_seed_distance_m, 0.01),
		"chunks_start": _chunks_at_seed_start,
		"chunks_end": chunks_end,
		"saw_respawn": _seed_saw_respawn,
		"recovered_respawn": _seed_recovered_respawn,
		"max_hit_seen": snappedf(_seed_max_hit_seen, 0.1),
		"violations": _seed_violations,
	})
	_release_all_actions()

func _emit_report_and_quit() -> void:
	var passed: bool = _violations.is_empty()
	var sample_violations: Array[Dictionary] = []
	for i in range(mini(10, _violations.size())):
		sample_violations.append(_violations[i])

	var report: Dictionary = {
		"seeds_tested": _seeds_total,
		"ticks_per_seed": _ticks_per_seed,
		"total_ticks": _total_ticks,
		"invariant_violations": _violations.size(),
		"violations": sample_violations,
		"seed_results": _seed_results,
		"passed": passed,
	}
	print("DST_FUZZER_JSON:" + JSON.stringify(report))
	get_tree().quit(0 if passed else 1)

func _record_violation(seed_val: int, invariant_id: String, detail: String) -> void:
	_seed_violations += 1
	# Cap duplicate noise per invariant
	if _violations.size() < 40:
		_violations.append({
			"seed": seed_val,
			"tick": _tick,
			"invariant": invariant_id,
			"detail": detail,
		})

func _is_finite_vec3(v: Vector3) -> bool:
	return is_finite(v.x) and is_finite(v.y) and is_finite(v.z)

func _press_action(action_name: String) -> void:
	if InputMap.has_action(action_name):
		Input.action_press(action_name)
		if not _active_actions.has(action_name):
			_active_actions.append(action_name)

func _release_movement_actions() -> void:
	for a in ["move_left", "move_right", "move_forward", "move_back"]:
		if InputMap.has_action(a):
			Input.action_release(a)

func _release_all_actions() -> void:
	for a in ["move_left", "move_right", "move_forward", "move_back", "jump", "ability_primary", "ability_secondary"]:
		if InputMap.has_action(a):
			Input.action_release(a)
	_active_actions.clear()

func _find_player() -> Node3D:
	var grp: Array[Node] = get_tree().get_nodes_in_group("player")
	for g in grp:
		if g is Node3D and is_instance_valid(g):
			return g as Node3D
	var sc: Node = get_tree().current_scene
	if sc != null:
		var pc: Node = sc.find_child("PlayerCharacter", true, false)
		if pc is Node3D:
			return pc as Node3D
	return null

func _find_boss() -> Node3D:
	var grp: Array[Node] = get_tree().get_nodes_in_group("boss_target")
	for g in grp:
		if g is Node3D and is_instance_valid(g):
			return g as Node3D
	return null
