class_name FarFieldSphere
extends Node3D

## MACRO-scale terrain: a cube-sphere QUADTREE of curved heightfield patches —
## grid cells generated in SPHERICAL space (each cell is a curved wedge, not a
## cube), the planet-native counterpart of a flat-world quadtree.
##
## Hybrid contract with the voxel octree (the meso/micro layers):
##   * The octree only streams within `near_radius` of the camera — caves,
##     overhangs and destructible detail live there.
##   * Everything beyond is THIS: per cube face a quadtree splits by
##     screen-space error (patch arc / camera distance); leaves are GRID×GRID
##     lattices of unit directions, Newton-solved to the carved surface radius
##     on the shared Rust worker pool (plus the destruction-edit overlay, so
##     big craters read from orbit). ~2 triangles per cell, no 3D voxel scans:
##     from orbit the whole planet is 6 patches (~3k tris) instead of
##     thousands of marching-cubes chunks.
##   * Patches are biased DOWN a few metres (scaled with cell size) so where
##     the two representations overlap at the handover ring the voxel skin
##     always wins depth — no z-fighting, no double-image.
##   * Skirts: every patch drops an apron one cell deep around its rim, so
##     LOD steps between neighbouring patches can't open sky-cracks. The
##     skirt is the standard quadtree-planet answer to seams — exact edge
##     stitching across a 4-way quadtree is not worth its complexity here.
##
## All math is in the planet's LOCAL frame (this node is a child of Planet).

const GRID := 16                      # cells per patch side
const SPLIT_K := 1.1                  # split while patch_arc > SPLIT_K * distance
const MAX_LEVEL := 6                  # finest patch ≈ (π/2·R)/2^6 ≈ 590 m at R=24k
const PATCH_BUDGET_PER_TICK := 24     # async submits per frame (burst control)
const STALE_FREE_TOLERANCE := 40      # generations unseen before a patch frees

var planet_radius : float = 24000.0
var world_seed    : int = 1337
var native        : Object            # NativeTerrain (shared with the planet)
var material      : Material
var near_radius   : float = 7000.0    # the voxel octree's reach; patches fully
									  # inside ~0.8× of it are skipped
var max_surface   : float = 26612.0   # global peak bound (horizon-cull math)

var patch_count : int = 0             # live patches (diagnostics)
var patch_jobs  : int = 0             # total patch meshes built (diagnostics)

class PatchRec:
	var mi        : MeshInstance3D
	var pending   : bool = false
	var has_mesh  : bool = false
	var last_seen : int = 0
	var dirs      : PackedVector3Array   # vertex lattice incl. skirt ring
	var arc       : float                # patch arc length (m) at the surface

var _patches : Dictionary = {}        # key (int) → PatchRec
var _generation : int = 0
var _camera : Camera3D
var _submits_this_tick : int = 0

# Cube-face frames: (right, up, forward) per face, forward = face normal.
const FACES := [
	[Vector3(0, 0, -1), Vector3(0, 1, 0), Vector3(1, 0, 0)],    # +X
	[Vector3(0, 0, 1), Vector3(0, 1, 0), Vector3(-1, 0, 0)],    # -X
	[Vector3(1, 0, 0), Vector3(0, 0, -1), Vector3(0, 1, 0)],    # +Y
	[Vector3(1, 0, 0), Vector3(0, 0, 1), Vector3(0, -1, 0)],    # -Y
	[Vector3(1, 0, 0), Vector3(0, 1, 0), Vector3(0, 0, 1)],     # +Z
	[Vector3(-1, 0, 0), Vector3(0, 1, 0), Vector3(0, 0, -1)],   # -Z
]


func set_camera(c: Camera3D) -> void:
	_camera = c


func _process(_dt: float) -> void:
	if native == null or _camera == null:
		return
	_generation += 1
	_submits_this_tick = 0
	var cam_local := to_local(_camera.global_position)
	for f in 6:
		_visit(f, 0, 0, 0, cam_local)
	_drain_results()
	_free_stale()
	patch_count = _patches.size()


## Destruction edits: rebuild any leaf patch whose footprint contains the
## edited point (planet-local), so craters imprint the far field too.
func invalidate(p_local: Vector3, _radius: float) -> void:
	var dir := p_local.normalized()
	for key in _patches.keys():
		var rec : PatchRec = _patches[key]
		if rec.dirs.is_empty() or not rec.has_mesh:
			continue
		# Patch centre direction sits mid-lattice; accept if the edit direction
		# is within the patch's angular radius (arc/R, with margin).
		var c : Vector3 = rec.dirs[rec.dirs.size() >> 1].normalized()
		var ang := acos(clampf(c.dot(dir), -1.0, 1.0))
		if ang < rec.arc / planet_radius * 0.85:
			rec.has_mesh = false
			_submit_patch(key, rec)


func _key(face: int, level: int, x: int, y: int) -> int:
	return (face << 28) | (level << 24) | (x << 12) | y


func _visit(face: int, level: int, x: int, y: int, cam_local: Vector3) -> void:
	var n := 1 << level
	var cu := (float(x) + 0.5) / float(n) * 2.0 - 1.0
	var cv := (float(y) + 0.5) / float(n) * 2.0 - 1.0
	var center_dir := _cube_dir(face, cu, cv)
	var arc := PI * 0.5 * planet_radius / float(n)     # patch arc length
	var center := center_dir * planet_radius
	var dist := cam_local.distance_to(center)
	# Patch bounding radius ≈ half its diagonal arc + the terrain height band.
	var bound := arc * 0.75 + 3000.0

	# Horizon cull: same idea as the octree's — skip patches whose entire
	# bound sits behind the planet's limb.
	if _beyond_horizon(center, bound, cam_local):
		return

	if level < MAX_LEVEL and arc > SPLIT_K * maxf(dist - bound, 1.0):
		for sy in 2:
			for sx in 2:
				_visit(face, level + 1, x * 2 + sx, y * 2 + sy, cam_local)
		return

	# Skip leaves fully inside the voxel octree's reach (it owns that ground).
	if dist + arc * 0.75 < near_radius * 0.8:
		return

	var key := _key(face, level, x, y)
	var rec : PatchRec = _patches.get(key)
	if rec == null:
		rec = PatchRec.new()
		rec.arc = arc
		_patches[key] = rec
		_build_dirs(rec, face, level, x, y)
		_submit_patch(key, rec)
	rec.last_seen = _generation


func _cube_dir(face: int, u: float, v: float) -> Vector3:
	var fr : Array = FACES[face]
	return (fr[2] + fr[0] * u + fr[1] * v).normalized()


func _beyond_horizon(center: Vector3, bound: float, cam_local: Vector3) -> bool:
	var cam_dist := cam_local.length()
	if cam_dist <= planet_radius:
		return false
	var center_dist := center.length()
	var ang := acos(clampf(cam_local.dot(center) / (cam_dist * center_dist), -1.0, 1.0))
	var cam_horizon := acos(clampf(planet_radius / cam_dist, -1.0, 1.0))
	var peak := acos(clampf(planet_radius / max_surface, -1.0, 1.0))
	var node_ang := asin(clampf(bound / center_dist, -1.0, 1.0))
	return ang > cam_horizon + peak + node_ang + 0.05


# Vertex lattice: (GRID+1)² surface vertices plus one skirt ring (the same
# directions as the rim, flagged by index — heights get dropped at build).
func _build_dirs(rec: PatchRec, face: int, level: int, x: int, y: int) -> void:
	var n := 1 << level
	var dirs := PackedVector3Array()
	dirs.resize((GRID + 1) * (GRID + 1))
	var i := 0
	for gy in GRID + 1:
		for gx in GRID + 1:
			var u := (float(x) + float(gx) / GRID) / float(n) * 2.0 - 1.0
			var v := (float(y) + float(gy) / GRID) / float(n) * 2.0 - 1.0
			dirs[i] = _cube_dir(face, u, v)
			i += 1
	rec.dirs = dirs


func _submit_patch(key: int, rec: PatchRec) -> void:
	if rec.pending or _submits_this_tick >= PATCH_BUDGET_PER_TICK:
		return
	rec.pending = true
	patch_jobs += 1
	_submits_this_tick += 1
	native.call("submit_patch", key, world_seed, planet_radius, rec.dirs)


func _drain_results() -> void:
	var batch : Array = native.call("take_all_patches")
	for res in batch:
		var key : int = res["id"]
		var rec : PatchRec = _patches.get(key)
		if rec == null:
			continue
		rec.pending = false
		_apply_patch(rec, res["heights"])


func _apply_patch(rec: PatchRec, heights: PackedFloat32Array) -> void:
	var side := GRID + 1
	if heights.size() != side * side:
		return
	# Depth bias: sink the far-field skin under the voxel terrain where they
	# overlap (handover ring) — grows with cell size so coarse patches with
	# big chord error sit safely below.
	var cell := rec.arc / GRID
	var bias := maxf(2.0, cell * 0.04)
	var skirt_drop := maxf(6.0, cell * 0.5)

	var verts := PackedVector3Array()
	var norms := PackedVector3Array()
	verts.resize(side * side)
	norms.resize(side * side)
	for i in side * side:
		verts[i] = rec.dirs[i] * (heights[i] - bias)
	# Normals via central differences on the lattice.
	for gy in side:
		for gx in side:
			var i := gy * side + gx
			var xa : Vector3 = verts[gy * side + maxi(gx - 1, 0)]
			var xb : Vector3 = verts[gy * side + mini(gx + 1, side - 1)]
			var ya : Vector3 = verts[maxi(gy - 1, 0) * side + gx]
			var yb : Vector3 = verts[mini(gy + 1, side - 1) * side + gx]
			var nrm := (xb - xa).cross(yb - ya)
			if nrm.length_squared() < 1e-9:
				nrm = rec.dirs[i]
			elif nrm.dot(rec.dirs[i]) < 0.0:
				nrm = -nrm   # always outward
			norms[i] = nrm.normalized()

	var idx := PackedInt32Array()
	idx.resize(GRID * GRID * 6)
	var k := 0
	for gy in GRID:
		for gx in GRID:
			var a := gy * side + gx
			var b := a + 1
			var c := a + side
			var d := c + 1
			# Winding so faces look OUT (away from the planet centre).
			idx[k] = a; idx[k + 1] = c; idx[k + 2] = b
			idx[k + 3] = b; idx[k + 4] = c; idx[k + 5] = d
			k += 6

	# Skirt: duplicate the rim verts dropped radially, stitched as a quad apron.
	var rim : Array = []
	for gx in side:
		rim.append(gx)                              # bottom row
	for gy in range(1, side):
		rim.append(gy * side + (side - 1))          # right col
	for gx in range(side - 2, -1, -1):
		rim.append((side - 1) * side + gx)          # top row (reverse)
	for gy in range(side - 2, 0, -1):
		rim.append(gy * side)                       # left col (reverse)
	var base := verts.size()
	var rim_n := rim.size()
	for ri in rim_n:
		var src : int = rim[ri]
		verts.append(rec.dirs[src] * (heights[src] - bias - skirt_drop))
		norms.append(norms[src])
	# Skirt quads are emitted DOUBLE-SIDED: their correct winding flips with
	# the rim's traversal direction and they're a tiny share of the triangles,
	# so paying 2× here buys guaranteed visibility from every angle.
	for ri in rim_n:
		var a2 : int = rim[ri]
		var b2 : int = rim[(ri + 1) % rim_n]
		var a2s := base + ri
		var b2s := base + (ri + 1) % rim_n
		idx.append(a2); idx.append(a2s); idx.append(b2)
		idx.append(b2); idx.append(a2s); idx.append(b2s)
		idx.append(b2); idx.append(a2s); idx.append(a2)
		idx.append(b2s); idx.append(a2s); idx.append(b2)

	var mesh := ArrayMesh.new()
	var arr := []
	arr.resize(Mesh.ARRAY_MAX)
	arr[Mesh.ARRAY_VERTEX] = verts
	arr[Mesh.ARRAY_NORMAL] = norms
	arr[Mesh.ARRAY_INDEX] = idx
	mesh.add_surface_from_arrays(Mesh.PRIMITIVE_TRIANGLES, arr)
	if material:
		mesh.surface_set_material(0, material)
	if rec.mi == null:
		rec.mi = MeshInstance3D.new()
		rec.mi.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
		rec.mi.gi_mode = GeometryInstance3D.GI_MODE_DISABLED
		add_child(rec.mi)
		# Geomorph-lite: a quadtree split pops finer detail in over the parent
		# patch, which keeps drawing underneath for STALE_FREE_TOLERANCE
		# generations — crossfading the child in turns the pop into a blend.
		# (A full vertex morph against the parent lattice is the upgrade path
		# if descent popping is still visible.)
		rec.mi.transparency = 1.0
		var tw := rec.mi.create_tween()
		tw.tween_property(rec.mi, "transparency", 0.0, 0.35)
	rec.mi.mesh = mesh
	rec.has_mesh = true


func _free_stale() -> void:
	for key in _patches.keys():
		var rec : PatchRec = _patches[key]
		if _generation - rec.last_seen > STALE_FREE_TOLERANCE:
			if rec.mi:
				rec.mi.queue_free()
			_patches.erase(key)
