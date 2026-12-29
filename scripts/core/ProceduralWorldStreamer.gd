class_name ProceduralWorldStreamer
extends Node3D
## ProceduralWorldStreamer.gd
## Generic Infinite Procedural Chunk Streaming Engine (Godot 4.7+).
## Supports:
##   - "voxel_streaming": Face-culled SurfaceTool 16x16 voxel chunks with caves,
##     trees, ore veins, shallow water, live mining/placing, and optional day/night cycle.
##   - "heightmap_streaming": Rolling 32m x 32m FastNoiseLite terrain chunks with smooth
##     starter plateau and deterministic biome props beyond spawn.
##   - "tile_world_streaming": Expansive 32m x 32m seeded tile districts with cobble paths,
##     groves, and landmark stones expanding seamlessly as the player explores.

@export var stream_kind: String = "voxel_streaming"
@export var world_seed: int = 1337
@export var chunk_size: int = 16
@export var render_radius: int = 3
@export var day_night_cycle: bool = false
@export var surface_color: Color = Color(0.28, 0.56, 0.24)
@export var accent_color: Color = Color(0.45, 0.48, 0.52)
@export var biome_style: String = "temperate"

const BLOCK_AIR: int = 0
const BLOCK_GRASS: int = 1
const BLOCK_DIRT: int = 2
const BLOCK_STONE: int = 3
const BLOCK_WOOD: int = 4
const BLOCK_LEAVES: int = 5
const BLOCK_ORE_IRON: int = 6
const BLOCK_ORE_GOLD: int = 7
const BLOCK_WALL: int = 8
const BLOCK_WATER: int = 9

const MAX_HEIGHT: int = 18
const SPAWN_FLAT_RADIUS: float = 8.0
const COLLISION_RADIUS_CHUNKS: int = 2
const MAX_CHUNKS_PER_TICK: int = 2

var _noise_height: FastNoiseLite = null
var _noise_moisture: FastNoiseLite = null
var _noise_cave: FastNoiseLite = null

var _active_chunks: Dictionary = {} # Vector2i -> Node3D
var _voxel_chunk_data: Dictionary = {} # Vector2i -> Dictionary (Vector3i local -> int block_id)
var _chunk_overrides: Dictionary = {} # Vector2i -> Dictionary (Vector3i local -> int block_id)
var _chunks_generated_total: int = 0
var _last_player_chunk: Vector2i = Vector2i(999999, 999999)
var _player_ref: Node3D = null
var _shared_voxel_mat: StandardMaterial3D = null
var _shared_terrain_mat: StandardMaterial3D = null
var _shared_water_mat: StandardMaterial3D = null
var _day_time_sec: float = 0.0
var _sun_ref: DirectionalLight3D = null
var _env_sky_mat: ProceduralSkyMaterial = null
var _initialized_spawn: bool = false

func _ready() -> void:
	_setup_noise()
	_setup_materials()
	_sync_scene_meta()
	_resolve_player_and_sun()
	_ensure_initial_chunks()
	call_deferred("_sync_scene_meta")
	_initialized_spawn = true

func _setup_noise() -> void:
	_noise_height = FastNoiseLite.new()
	_noise_height.seed = world_seed
	_noise_height.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	_noise_height.fractal_type = FastNoiseLite.FRACTAL_FBM
	_noise_height.fractal_octaves = 4
	_noise_height.frequency = 0.028 if stream_kind == "voxel_streaming" else 0.012

	_noise_moisture = FastNoiseLite.new()
	_noise_moisture.seed = world_seed + 7919
	_noise_moisture.noise_type = FastNoiseLite.TYPE_SIMPLEX_SMOOTH
	_noise_moisture.frequency = 0.045

	_noise_cave = FastNoiseLite.new()
	_noise_cave.seed = world_seed + 15401
	_noise_cave.noise_type = FastNoiseLite.TYPE_PERLIN
	_noise_cave.frequency = 0.095

func _setup_materials() -> void:
	_shared_voxel_mat = StandardMaterial3D.new()
	_shared_voxel_mat.vertex_color_use_as_albedo = true
	_shared_voxel_mat.roughness = 0.94
	_shared_voxel_mat.metallic = 0.04

	_shared_terrain_mat = StandardMaterial3D.new()
	_shared_terrain_mat.vertex_color_use_as_albedo = true
	_shared_terrain_mat.roughness = 0.90
	_shared_terrain_mat.metallic = 0.05

	_shared_water_mat = StandardMaterial3D.new()
	_shared_water_mat.albedo_color = Color(0.14, 0.46, 0.78, 0.72)
	_shared_water_mat.transparency = BaseMaterial3D.TRANSPARENCY_ALPHA
	_shared_water_mat.roughness = 0.14
	_shared_water_mat.metallic = 0.25

func _resolve_player_and_sun() -> void:
	var sc := get_tree().current_scene
	if sc == null:
		return
	var p := sc.find_child("PlayerCharacter", true, false) as Node3D
	if p == null:
		var pg := get_tree().get_nodes_in_group("player")
		if not pg.is_empty() and pg[0] is Node3D:
			p = pg[0] as Node3D
	_player_ref = p

	var lights := sc.find_children("", "DirectionalLight3D", true, false)
	if not lights.is_empty():
		_sun_ref = lights[0] as DirectionalLight3D
		if _sun_ref != null and _sun_ref.light_energy > 1.55:
			_sun_ref.light_energy = 1.35

	var envs := sc.find_children("", "WorldEnvironment", true, false)
	if not envs.is_empty():
		var we := envs[0] as WorldEnvironment
		if we.environment != null and we.environment.sky != null and we.environment.sky.sky_material is ProceduralSkyMaterial:
			_env_sky_mat = we.environment.sky.sky_material as ProceduralSkyMaterial

func _ensure_initial_chunks() -> void:
	var origin_chunk := _get_player_chunk()
	var init_radius := mini(render_radius, 3)
	for cz in range(-init_radius, init_radius + 1):
		for cx in range(-init_radius, init_radius + 1):
			var cpos := origin_chunk + Vector2i(cx, cz)
			if not _active_chunks.has(cpos):
				_create_chunk(cpos, abs(cx) <= COLLISION_RADIUS_CHUNKS and abs(cz) <= COLLISION_RADIUS_CHUNKS)
	_last_player_chunk = origin_chunk
	_sync_scene_meta()

func _physics_process(delta: float) -> void:
	if _player_ref == null or not is_instance_valid(_player_ref):
		_resolve_player_and_sun()

	if get_tree().current_scene != null and not get_tree().current_scene.has_meta("chunks_generated_total"):
		_sync_scene_meta()

	var cur_chunk := _get_player_chunk()
	if cur_chunk != _last_player_chunk or _active_chunks.is_empty():
		_update_stream_window(cur_chunk)

	if day_night_cycle:
		_update_day_night(delta)

func _get_player_chunk() -> Vector2i:
	var pos := _player_ref.global_position if (_player_ref != null and is_instance_valid(_player_ref)) else Vector3.ZERO
	return Vector2i(floori(pos.x / float(chunk_size)), floori(pos.z / float(chunk_size)))

func _update_stream_window(center: Vector2i) -> void:
	var generated_this_tick := 0
	var needed_coords: Array[Vector2i] = []

	for cz in range(-render_radius, render_radius + 1):
		for cx in range(-render_radius, render_radius + 1):
			needed_coords.append(center + Vector2i(cx, cz))

	# Prioritize closest missing chunks first so player never reaches void
	needed_coords.sort_custom(func(a: Vector2i, b: Vector2i) -> bool:
		return a.distance_squared_to(center) < b.distance_squared_to(center)
	)

	for cpos in needed_coords:
		var wants_col := absi(cpos.x - center.x) <= COLLISION_RADIUS_CHUNKS and absi(cpos.y - center.y) <= COLLISION_RADIUS_CHUNKS
		if not _active_chunks.has(cpos):
			_create_chunk(cpos, wants_col)
			generated_this_tick += 1
			if _initialized_spawn and generated_this_tick >= MAX_CHUNKS_PER_TICK:
				break
		elif wants_col and _active_chunks[cpos].get_node_or_null("ChunkBody") == null:
			_attach_collision_to_existing_chunk(cpos)

	# Unload far chunks beyond render_radius + 1
	var existing := _active_chunks.keys()
	for cpos in existing:
		var dist_x := absi(cpos.x - center.x)
		var dist_z := absi(cpos.y - center.y)
		if dist_x > render_radius + 1 or dist_z > render_radius + 1:
			var node: Node3D = _active_chunks[cpos]
			node.queue_free()
			_active_chunks.erase(cpos)
			_voxel_chunk_data.erase(cpos)

	if generated_this_tick == 0:
		_last_player_chunk = center
	_sync_scene_meta()

func _sync_scene_meta() -> void:
	var sc := get_tree().current_scene if get_tree() != null else null
	if sc != null:
		sc.set_meta("procedural_streaming_enabled", true)
		sc.set_meta("stream_kind", stream_kind)
		sc.set_meta("chunks_generated_total", _chunks_generated_total)
		sc.set_meta("active_chunk_count", _active_chunks.size())
		sc.set_meta("player_chunk_x", _last_player_chunk.x)
		sc.set_meta("player_chunk_z", _last_player_chunk.y)
		sc.set_meta("world_bounds_half_extent", 0.0)

func _create_chunk(cpos: Vector2i, with_collision: bool) -> void:
	var chunk_node: Node3D = null
	match stream_kind:
		"heightmap_streaming":
			chunk_node = _build_heightmap_chunk(cpos, with_collision)
		"tile_world_streaming":
			chunk_node = _build_tile_world_chunk(cpos, with_collision)
		_:
			chunk_node = _build_voxel_chunk(cpos, with_collision)
	if chunk_node != null:
		chunk_node.name = "Chunk_%d_%d" % [cpos.x, cpos.y]
		add_child(chunk_node)
		_active_chunks[cpos] = chunk_node
		_chunks_generated_total += 1

func _attach_collision_to_existing_chunk(cpos: Vector2i) -> void:
	var node: Node3D = _active_chunks.get(cpos, null)
	if node == null:
		return
	var mi := node.get_node_or_null("ChunkMesh") as MeshInstance3D
	if mi == null or mi.mesh == null:
		return
	var sb := StaticBody3D.new()
	sb.name = "ChunkBody"
	sb.collision_layer = 1
	sb.collision_mask = 0
	var col := CollisionShape3D.new()
	col.shape = mi.mesh.create_trimesh_shape()
	sb.add_child(col)
	node.add_child(sb)

# -----------------------------------------------------------------------------
# Voxel Streaming (face-culled SurfaceTool chunks + trees + ores + caves)
# -----------------------------------------------------------------------------
func _sample_voxel_surface_height(wx: int, wz: int) -> int:
	var dist_origin := sqrt(float(wx * wx + wz * wz))
	if dist_origin <= SPAWN_FLAT_RADIUS:
		return 0
	var n := _noise_height.get_noise_2d(float(wx), float(wz))
	var blend := clampf((dist_origin - SPAWN_FLAT_RADIUS) / 14.0, 0.0, 1.0)
	var hills := (n * 0.5 + 0.5) * 7.5 - 1.5
	return clampi(int(round(hills * blend)), -3, 10)

func _build_voxel_chunk(cpos: Vector2i, with_collision: bool) -> Node3D:
	var data: Dictionary = {}
	var ox := cpos.x * chunk_size
	var oz := cpos.y * chunk_size
	var overrides: Dictionary = _chunk_overrides.get(cpos, {})

	for lz in range(chunk_size):
		for lx in range(chunk_size):
			var wx := ox + lx
			var wz := oz + lz
			var top_y := _sample_voxel_surface_height(wx, wz)
			var base_y := mini(-4, top_y - 3)
			for y in range(base_y, top_y + 1):
				# Subtle 3D cave carving on elevated hills only (never punch holes in spawn floor)
				if y > -3 and y < top_y - 1 and sqrt(float(wx * wx + wz * wz)) > SPAWN_FLAT_RADIUS + 4.0:
					var cval := _noise_cave.get_noise_3d(float(wx), float(y), float(wz))
					if absf(cval) < 0.08:
						continue
				var btype := BLOCK_STONE
				if y == top_y:
					btype = BLOCK_GRASS if top_y >= 0 else BLOCK_DIRT
				elif y >= top_y - 2:
					btype = BLOCK_DIRT
				else:
					var ore_h := absi(wx * 73856093 ^ y * 19349663 ^ wz * 83492791) % 100
					if ore_h < 6:
						btype = BLOCK_ORE_IRON
					elif ore_h == 7:
						btype = BLOCK_ORE_GOLD
				data[Vector3i(lx, y, lz)] = btype

	# Deterministic voxel oak/pine trees on outer grass columns (well clear of spawn)
	var rng_seed := (cpos.x * 92837111) ^ (cpos.y * 689287499) ^ world_seed
	var rng := RandomNumberGenerator.new()
	rng.seed = rng_seed
	var tree_attempts := 2 if absi(cpos.x) + absi(cpos.y) > 0 else 1
	for _t in range(tree_attempts):
		var tx := rng.randi_range(2, chunk_size - 3)
		var tz := rng.randi_range(2, chunk_size - 3)
		var wx := ox + tx
		var wz := oz + tz
		if sqrt(float(wx * wx + wz * wz)) < SPAWN_FLAT_RADIUS + 3.0:
			continue
		var ty := _sample_voxel_surface_height(wx, wz)
		if ty < 0:
			continue
		var trunk_h := rng.randi_range(3, 5)
		for h in range(1, trunk_h + 1):
			data[Vector3i(tx, ty + h, tz)] = BLOCK_WOOD
		for dy in range(-1, 2):
			var r := 2 if dy <= 0 else 1
			for dz in range(-r, r + 1):
				for dx in range(-r, r + 1):
					if absi(dx) == r and absi(dz) == r and dy == 1:
						continue
					var lpos := Vector3i(tx + dx, ty + trunk_h + dy, tz + dz)
					if not data.has(lpos):
						data[lpos] = BLOCK_LEAVES

	# Exposed ore boulders on surface for clear mining readability
	if absi(cpos.x) + absi(cpos.y) > 0:
		var bx := rng.randi_range(2, chunk_size - 3)
		var bz := rng.randi_range(2, chunk_size - 3)
		var by := _sample_voxel_surface_height(ox + bx, oz + bz)
		if by >= 0 and not data.has(Vector3i(bx, by + 1, bz)):
			data[Vector3i(bx, by + 1, bz)] = BLOCK_ORE_IRON if rng.randf() < 0.72 else BLOCK_ORE_GOLD

	# Apply persistent player edits (mined/placed blocks)
	for lkey in overrides:
		var bval: int = int(overrides[lkey])
		if bval == BLOCK_AIR:
			data.erase(lkey)
		else:
			data[lkey] = bval

	_voxel_chunk_data[cpos] = data

	var root := Node3D.new()
	root.position = Vector3(float(ox), 0.0, float(oz))

	var mi := MeshInstance3D.new()
	mi.name = "ChunkMesh"
	mi.mesh = _mesh_voxel_data(data)
	mi.material_override = _shared_voxel_mat
	root.add_child(mi)

	if with_collision and mi.mesh != null and mi.mesh.get_surface_count() > 0:
		var sb := StaticBody3D.new()
		sb.name = "ChunkBody"
		sb.collision_layer = 1
		sb.collision_mask = 0
		var col := CollisionShape3D.new()
		col.shape = mi.mesh.create_trimesh_shape()
		sb.add_child(col)
		root.add_child(sb)

	# Low basin water plane if this chunk dips below y = -0.3
	var has_basin := false
	for lz in range(0, chunk_size, 4):
		for lx in range(0, chunk_size, 4):
			if _sample_voxel_surface_height(ox + lx, oz + lz) < 0:
				has_basin = true
				break
		if has_basin:
			break
	if has_basin:
		var wm := MeshInstance3D.new()
		wm.name = "ChunkWater"
		var pm := PlaneMesh.new()
		pm.size = Vector2(float(chunk_size), float(chunk_size))
		wm.mesh = pm
		wm.material_override = _shared_water_mat
		wm.position = Vector3(float(chunk_size) * 0.5, -0.35, float(chunk_size) * 0.5)
		root.add_child(wm)

	return root

func _block_color(btype: int) -> Color:
	match btype:
		BLOCK_GRASS:
			return surface_color.darkened(0.14)
		BLOCK_DIRT:
			return Color(0.46, 0.31, 0.19)
		BLOCK_STONE:
			return accent_color
		BLOCK_WOOD:
			return Color(0.40, 0.25, 0.14)
		BLOCK_LEAVES:
			return surface_color.darkened(0.14)
		BLOCK_ORE_IRON:
			return Color(0.62, 0.72, 0.80)
		BLOCK_ORE_GOLD:
			return Color(0.95, 0.76, 0.20)
		BLOCK_WALL:
			return Color(0.56, 0.50, 0.42)
		_:
			return Color(0.5, 0.5, 0.5)

func _add_quad(st: SurfaceTool, p0: Vector3, p1: Vector3, p2: Vector3, p3: Vector3, normal: Vector3, col: Color) -> void:
	st.set_normal(normal)
	st.set_color(col)
	st.add_vertex(p0)
	st.add_vertex(p1)
	st.add_vertex(p2)
	st.add_vertex(p0)
	st.add_vertex(p2)
	st.add_vertex(p3)

func _mesh_voxel_data(data: Dictionary) -> ArrayMesh:
	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)

	for pos_key in data:
		var p: Vector3i = pos_key
		var btype: int = int(data[pos_key])
		var base_col := _block_color(btype)
		var x := float(p.x)
		var y := float(p.y)
		var z := float(p.z)

		# +Y top
		if not data.has(Vector3i(p.x, p.y + 1, p.z)):
			_add_quad(st, Vector3(x, y + 1, z), Vector3(x + 1, y + 1, z), Vector3(x + 1, y + 1, z + 1), Vector3(x, y + 1, z + 1), Vector3.UP, base_col.lightened(0.03))
		# -Y bottom
		if not data.has(Vector3i(p.x, p.y - 1, p.z)):
			_add_quad(st, Vector3(x, y, z + 1), Vector3(x + 1, y, z + 1), Vector3(x + 1, y, z), Vector3(x, y, z), Vector3.DOWN, base_col.darkened(0.32))
		# +X east
		if not data.has(Vector3i(p.x + 1, p.y, p.z)):
			var side_c := _block_color(BLOCK_DIRT if btype == BLOCK_GRASS else btype).darkened(0.10)
			_add_quad(st, Vector3(x + 1, y, z + 1), Vector3(x + 1, y + 1, z + 1), Vector3(x + 1, y + 1, z), Vector3(x + 1, y, z), Vector3.RIGHT, side_c)
		# -X west
		if not data.has(Vector3i(p.x - 1, p.y, p.z)):
			var side_c := _block_color(BLOCK_DIRT if btype == BLOCK_GRASS else btype).darkened(0.14)
			_add_quad(st, Vector3(x, y, z), Vector3(x, y + 1, z), Vector3(x, y + 1, z + 1), Vector3(x, y, z + 1), Vector3.LEFT, side_c)
		# +Z south
		if not data.has(Vector3i(p.x, p.y, p.z + 1)):
			var side_c := _block_color(BLOCK_DIRT if btype == BLOCK_GRASS else btype).darkened(0.08)
			_add_quad(st, Vector3(x, y, z + 1), Vector3(x, y + 1, z + 1), Vector3(x + 1, y + 1, z + 1), Vector3(x + 1, y, z + 1), Vector3.BACK, side_c)
		# -Z north
		if not data.has(Vector3i(p.x, p.y, p.z - 1)):
			var side_c := _block_color(BLOCK_DIRT if btype == BLOCK_GRASS else btype).darkened(0.18)
			_add_quad(st, Vector3(x + 1, y, z), Vector3(x + 1, y + 1, z), Vector3(x, y + 1, z), Vector3(x, y, z), Vector3.FORWARD, side_c)

	return st.commit()

func mine_block_at(world_pos: Vector3) -> String:
	var wx := floori(world_pos.x)
	var wy := floori(world_pos.y)
	var wz := floori(world_pos.z)
	# Search nearest solid voxel within 1 block vertically/horizontally
	var best_world := Vector3i.ZERO
	var found := false
	for dy in [0, 1, -1]:
		var cand := Vector3i(wx, wy + dy, wz)
		var cpos := Vector2i(floori(float(cand.x) / float(chunk_size)), floori(float(cand.z) / float(chunk_size)))
		var lpos := Vector3i(cand.x - cpos.x * chunk_size, cand.y, cand.z - cpos.y * chunk_size)
		if _voxel_chunk_data.has(cpos) and _voxel_chunk_data[cpos].has(lpos):
			best_world = cand
			found = true
			break
	if not found:
		return ""
	var tcpos := Vector2i(floori(float(best_world.x) / float(chunk_size)), floori(float(best_world.z) / float(chunk_size)))
	var tlpos := Vector3i(best_world.x - tcpos.x * chunk_size, best_world.y, best_world.z - tcpos.y * chunk_size)
	var btype: int = int(_voxel_chunk_data[tcpos][tlpos])
	_voxel_chunk_data[tcpos].erase(tlpos)
	if not _chunk_overrides.has(tcpos):
		_chunk_overrides[tcpos] = {}
	_chunk_overrides[tcpos][tlpos] = BLOCK_AIR
	_rebuild_voxel_chunk_mesh(tcpos)
	match btype:
		BLOCK_ORE_IRON: return "Iron Ore"
		BLOCK_ORE_GOLD: return "Gold Ore"
		BLOCK_WOOD: return "Timber"
		BLOCK_STONE: return "Stone"
		BLOCK_DIRT: return "Dirt"
		_: return "Block"

func place_block_at(world_pos: Vector3, block_id: int = BLOCK_WALL) -> bool:
	var wx := floori(world_pos.x)
	var wy := maxi(1, floori(world_pos.y))
	var wz := floori(world_pos.z)
	var cpos := Vector2i(floori(float(wx) / float(chunk_size)), floori(float(wz) / float(chunk_size)))
	var lpos := Vector3i(wx - cpos.x * chunk_size, wy, wz - cpos.y * chunk_size)
	if not _voxel_chunk_data.has(cpos):
		return false
	_voxel_chunk_data[cpos][lpos] = block_id
	if not _chunk_overrides.has(cpos):
		_chunk_overrides[cpos] = {}
	_chunk_overrides[cpos][lpos] = block_id
	_rebuild_voxel_chunk_mesh(cpos)
	return true

func _rebuild_voxel_chunk_mesh(cpos: Vector2i) -> void:
	if not _active_chunks.has(cpos) or not _voxel_chunk_data.has(cpos):
		return
	var root: Node3D = _active_chunks[cpos]
	var mi := root.get_node_or_null("ChunkMesh") as MeshInstance3D
	if mi == null:
		return
	mi.mesh = _mesh_voxel_data(_voxel_chunk_data[cpos])
	var old_body := root.get_node_or_null("ChunkBody")
	if old_body != null:
		root.remove_child(old_body)
		old_body.free()
	if mi.mesh != null and mi.mesh.get_surface_count() > 0:
		var sb := StaticBody3D.new()
		sb.name = "ChunkBody"
		sb.collision_layer = 1
		sb.collision_mask = 0
		var col := CollisionShape3D.new()
		col.shape = mi.mesh.create_trimesh_shape()
		sb.add_child(col)
		root.add_child(sb)

# -----------------------------------------------------------------------------
# Heightmap Streaming (rolling hills, valleys, smooth spawn plateau)
# -----------------------------------------------------------------------------
func _sample_heightmap_y(wx: float, wz: float) -> float:
	var dist := sqrt(wx * wx + wz * wz)
	var plateau_blend := clampf((dist - 18.0) / 26.0, 0.0, 1.0)
	var n := _noise_height.get_noise_2d(wx, wz)
	return (n * 11.0 + 1.5) * plateau_blend

func _build_heightmap_chunk(cpos: Vector2i, with_collision: bool) -> Node3D:
	var ox := float(cpos.x * chunk_size)
	var oz := float(cpos.y * chunk_size)
	var steps := 8
	var step_m := float(chunk_size) / float(steps)

	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)

	for gz in range(steps):
		for gx in range(steps):
			var x0 := float(gx) * step_m
			var z0 := float(gz) * step_m
			var x1 := x0 + step_m
			var z1 := z0 + step_m
			var y00 := _sample_heightmap_y(ox + x0, oz + z0)
			var y10 := _sample_heightmap_y(ox + x1, oz + z0)
			var y01 := _sample_heightmap_y(ox + x0, oz + z1)
			var y11 := _sample_heightmap_y(ox + x1, oz + z1)
			var avg_y := (y00 + y10 + y01 + y11) * 0.25
			var col := surface_color
			if avg_y > 6.5:
				col = accent_color.lightened(0.15)
			elif avg_y > 3.2:
				col = surface_color.lerp(accent_color, 0.45)
			elif avg_y < -0.5:
				col = surface_color.darkened(0.18)

			st.set_color(col)
			st.add_vertex(Vector3(x0, y00, z0))
			st.add_vertex(Vector3(x1, y10, z0))
			st.add_vertex(Vector3(x1, y11, z1))
			st.add_vertex(Vector3(x0, y00, z0))
			st.add_vertex(Vector3(x1, y11, z1))
			st.add_vertex(Vector3(x0, y01, z1))

	st.generate_normals()
	var mesh_res := st.commit()

	var root := Node3D.new()
	root.position = Vector3(ox, 0.0, oz)
	var mi := MeshInstance3D.new()
	mi.name = "ChunkMesh"
	mi.mesh = mesh_res
	mi.material_override = _shared_terrain_mat
	root.add_child(mi)

	if with_collision and mesh_res != null:
		var sb := StaticBody3D.new()
		sb.name = "ChunkBody"
		sb.collision_layer = 1
		var col := CollisionShape3D.new()
		col.shape = mesh_res.create_trimesh_shape()
		sb.add_child(col)
		root.add_child(sb)

	# Outer biome landmarks (low-poly trees / columns / boulders) outside central plateau
	if absi(cpos.x) + absi(cpos.y) >= 1:
		var rng := RandomNumberGenerator.new()
		rng.seed = (cpos.x * 73856093) ^ (cpos.y * 19349663) ^ world_seed
		for _i in range(3):
			var px := rng.randf_range(3.0, float(chunk_size) - 3.0)
			var pz := rng.randf_range(3.0, float(chunk_size) - 3.0)
			var wx := ox + px
			var wz := oz + pz
			if sqrt(wx * wx + wz * wz) < 20.0:
				continue
			var py := _sample_heightmap_y(wx, wz)
			var prop := Node3D.new()
			prop.position = Vector3(px, py, pz)
			var trunk := MeshInstance3D.new()
			var cyl := CylinderMesh.new()
			cyl.top_radius = 0.25
			cyl.bottom_radius = 0.35
			cyl.height = 3.2
			trunk.mesh = cyl
			trunk.position.y = 1.6
			var tmat := StandardMaterial3D.new()
			tmat.albedo_color = accent_color if biome_style == "mediterranean" else Color(0.36, 0.25, 0.16)
			trunk.material_override = tmat
			prop.add_child(trunk)
			var crown := MeshInstance3D.new()
			var sph := SphereMesh.new()
			sph.radius = 1.6
			sph.height = 2.4
			crown.mesh = sph
			crown.position.y = 3.6
			var cmat := StandardMaterial3D.new()
			cmat.albedo_color = surface_color.darkened(0.12)
			crown.material_override = cmat
			prop.add_child(crown)
			root.add_child(prop)

	return root

# -----------------------------------------------------------------------------
# Tile World Streaming (medieval / settlement districts expanding outward)
# -----------------------------------------------------------------------------
func _build_tile_world_chunk(cpos: Vector2i, with_collision: bool) -> Node3D:
	var ox := float(cpos.x * chunk_size)
	var oz := float(cpos.y * chunk_size)
	var tiles_per_side := 4
	var tile_m := float(chunk_size) / float(tiles_per_side)

	var st := SurfaceTool.new()
	st.begin(Mesh.PRIMITIVE_TRIANGLES)

	for tz in range(tiles_per_side):
		for tx in range(tiles_per_side):
			var wx := ox + (float(tx) + 0.5) * tile_m
			var wz := oz + (float(tz) + 0.5) * tile_m
			var is_road := absf(wx) < 3.5 or absf(wz) < 3.5
			var checker := ((tx + tz + cpos.x + cpos.y) % 2) == 0
			var col := accent_color if is_road else (surface_color.lightened(0.05) if checker else surface_color.darkened(0.06))
			var x0 := float(tx) * tile_m
			var z0 := float(tz) * tile_m
			var x1 := x0 + tile_m
			var z1 := z0 + tile_m
			st.set_color(col)
			st.add_vertex(Vector3(x0, 0.0, z0))
			st.add_vertex(Vector3(x1, 0.0, z0))
			st.add_vertex(Vector3(x1, 0.0, z1))
			st.add_vertex(Vector3(x0, 0.0, z0))
			st.add_vertex(Vector3(x1, 0.0, z1))
			st.add_vertex(Vector3(x0, 0.0, z1))

	st.generate_normals()
	var mesh_res := st.commit()
	var root := Node3D.new()
	root.position = Vector3(ox, 0.0, oz)
	var mi := MeshInstance3D.new()
	mi.name = "ChunkMesh"
	mi.mesh = mesh_res
	mi.material_override = _shared_terrain_mat
	root.add_child(mi)

	if with_collision and mesh_res != null:
		var sb := StaticBody3D.new()
		sb.name = "ChunkBody"
		sb.collision_layer = 1
		var col := CollisionShape3D.new()
		col.shape = mesh_res.create_trimesh_shape()
		sb.add_child(col)
		root.add_child(sb)

	# Outer hamlet hedges / trees / waystones for clear sense of expanding world
	if absi(cpos.x) + absi(cpos.y) >= 1:
		var rng := RandomNumberGenerator.new()
		rng.seed = (cpos.x * 49979687) ^ (cpos.y * 67867967) ^ world_seed
		for _i in range(4):
			var px := rng.randf_range(2.5, float(chunk_size) - 2.5)
			var pz := rng.randf_range(2.5, float(chunk_size) - 2.5)
			if absf(ox + px) < 5.0 or absf(oz + pz) < 5.0:
				continue
			var marker := MeshInstance3D.new()
			var bm := BoxMesh.new()
			if rng.randf() < 0.65:
				bm.size = Vector3(1.8, 3.6, 1.8)
				var mmat := StandardMaterial3D.new()
				mmat.albedo_color = surface_color.darkened(0.16)
				marker.material_override = mmat
				marker.position = Vector3(px, 1.8, pz)
			else:
				bm.size = Vector3(1.2, 2.2, 1.2)
				var smat := StandardMaterial3D.new()
				smat.albedo_color = accent_color.lightened(0.1)
				marker.material_override = smat
				marker.position = Vector3(px, 1.1, pz)
			marker.mesh = bm
			root.add_child(marker)

	return root

# -----------------------------------------------------------------------------
# Dynamic Day/Night Cycle
# -----------------------------------------------------------------------------
func _update_day_night(delta: float) -> void:
	_day_time_sec += delta
	# Smooth 90-second cycle: start in golden late-afternoon so showcase frames show dusk-to-night drama!
	var phase_t := fmod(_day_time_sec / 90.0 + 0.12, 1.0)
	var sun_pitch: float = lerpf(-22.0, -82.0, absf(sin(phase_t * PI * 2.0)))
	if _sun_ref != null and is_instance_valid(_sun_ref):
		_sun_ref.rotation_degrees.x = sun_pitch
		var twilight: float = clampf(1.0 - absf(phase_t - 0.5) * 2.2, 0.0, 1.0)
		_sun_ref.light_energy = lerpf(1.30, 0.50, twilight)
		_sun_ref.light_color = Color(1.0, 0.92, 0.78).lerp(Color(0.45, 0.56, 0.92), twilight)
	if _env_sky_mat != null:
		var tw := clampf(1.0 - absf(phase_t - 0.5) * 2.2, 0.0, 1.0)
		_env_sky_mat.sky_top_color = Color(0.28, 0.52, 0.88).lerp(Color(0.04, 0.06, 0.16), tw)
		_env_sky_mat.sky_horizon_color = Color(0.95, 0.72, 0.48).lerp(Color(0.16, 0.18, 0.36), tw)
	var sc := get_tree().current_scene
	if sc != null:
		var label := "DAY"
		if phase_t > 0.25 and phase_t < 0.72:
			label = "NIGHT"
		elif phase_t >= 0.15:
			label = "DUSK"
		sc.set_meta("day_phase", label)
