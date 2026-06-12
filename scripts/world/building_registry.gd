class_name BuildingRegistry
extends Node3D

## Destructible placeholder buildings, kept optimised at planet scale.
##
## Rendering stays ONE MultiMesh of unit boxes for every building piece on the
## planet (world.gd builds it). This node adds the destructible layer on top:
##
##   * Registry — every building (a base box + its tiered-tower boxes) is one
##     entry with HP, mapped to its contiguous MultiMesh instance range.
##   * Streamed collision — a planet of buildings would need thousands of
##     static bodies; instead only buildings within COLLIDER_RADIUS of the
##     local camera carry a StaticBody3D + BoxShape3D, refreshed on a timer
##     through a spatial hash. Bullets/raycasts therefore hit buildings
##     wherever a player actually is, and the physics server never sees the
##     rest. (Same philosophy as terrain collision: collision_lod_max.)
##   * Destruction — zero-scale the instance range (MultiMesh has no per-
##     instance visibility), free the collider, and burst a capped pool of
##     debris rigid bodies that fall under planetary gravity and despawn.
##
## All positions are PLANET-LOCAL (this node is parented under the planet, so
## colliders/debris ride the planet's spin like the terrain chunks do).
## Multiplayer: damage is applied locally, but the destroy event itself is
## routed through Net (world.destroy_building) so every peer pops the same
## building; `destroyed_ids()` / `apply_destroyed_ids()` are the late-join sync.

signal building_destroyed(index: int, world_pos: Vector3)

const COLLIDER_RADIUS  := 220.0   # buildings inside this of the camera get bodies
const COLLIDER_REFRESH := 0.3     # seconds between streaming updates
const HASH_CELL        := 128.0   # spatial-hash cell size (≳ biggest footprint)
const MAX_DEBRIS       := 56      # active debris bodies, planet-wide
const DEBRIS_LIFE      := 9.0     # seconds before a debris body fades out
const DEBRIS_GRAVITY   := 22.0

var _mm           : MultiMesh                    # shared building MultiMesh
var _planet       : Node3D                       # for gravity dir / world frame
# Parallel per-building arrays (index = building id).
var _first        : PackedInt32Array = PackedInt32Array()   # first MultiMesh instance
var _count        : PackedInt32Array = PackedInt32Array()   # instances (base + tiers)
var _center       : PackedVector3Array = PackedVector3Array() # box centre, planet-local
var _box_size     : PackedVector3Array = PackedVector3Array() # base box full extents
var _body_basis   : Array[Basis] = []                        # orthonormal collider basis
var _hp           : PackedFloat32Array = PackedFloat32Array()
var _destroyed    : PackedByteArray = PackedByteArray()
# Spatial hash: Vector3i cell → PackedInt32Array of building ids.
var _hash         : Dictionary = {}
# Streaming state: building id → StaticBody3D, refreshed on a timer.
var _bodies       : Dictionary = {}
var _stream_timer : float = 0.0
# Debris pool (oldest evicted when full).
var _debris       : Array = []   # of Dictionary { body, age }
var _debris_mesh  : BoxMesh
var _debris_mats  : Array[StandardMaterial3D] = []


## Wire the registry to the buildings MultiMesh world.gd just built.
## `firsts[i]`/`counts[i]` give building i's contiguous instance range;
## `xforms` are the planet-local instance transforms (basis columns scaled by
## the box extents — the same array handed to the MultiMesh).
func setup(mm: MultiMesh, xforms: Array[Transform3D],
		firsts: PackedInt32Array, counts: PackedInt32Array, planet: Node3D) -> void:
	_mm = mm
	_planet = planet
	_first = firsts
	_count = counts
	var n := firsts.size()
	_center.resize(n)
	_box_size.resize(n)
	_body_basis.resize(n)
	_hp.resize(n)
	_destroyed.resize(n)   # zero-filled
	for i in n:
		var xf := xforms[_first[i]]   # the base box carries the footprint
		var sx := xf.basis.x.length()
		var sy := xf.basis.y.length()
		var sz := xf.basis.z.length()
		_center[i] = xf.origin
		_box_size[i] = Vector3(sx, sy, sz)
		_body_basis[i] = Basis(
			xf.basis.x / maxf(sx, 1e-5),
			xf.basis.y / maxf(sy, 1e-5),
			xf.basis.z / maxf(sz, 1e-5))
		# HP scales with bulk so sheds pop fast and towers soak a few hits more.
		_hp[i] = 60.0 + (sx + sz) * 1.5 + sy * 0.9
		var cell := Vector3i((_center[i] / HASH_CELL).floor())
		if not _hash.has(cell):
			_hash[cell] = PackedInt32Array()
		var arr : PackedInt32Array = _hash[cell]
		arr.append(i)
		_hash[cell] = arr
	_debris_mesh = BoxMesh.new()
	_debris_mesh.size = Vector3.ONE
	for c in [Color(0.5, 0.47, 0.44), Color(0.4, 0.38, 0.36), Color(0.62, 0.58, 0.52)]:
		var m := StandardMaterial3D.new()
		m.albedo_color = c
		m.roughness = 0.9
		_debris_mats.append(m)


func building_count() -> int:
	return _first.size()


func destroyed_count() -> int:
	var n := 0
	for d in _destroyed:
		if d != 0:
			n += 1
	return n


# ── Damage / destruction ─────────────────────────────────────────────────────

## Point damage from a bullet hit. Returns true if this killed the building.
## The destroy itself is routed through the world so multiplayer peers agree.
func damage_building(idx: int, amount: float) -> void:
	if idx < 0 or idx >= _hp.size() or _destroyed[idx] != 0:
		return
	_hp[idx] -= amount
	if _hp[idx] <= 0.0:
		# Route through the world/Net so every peer destroys the same building.
		var world := _find_world()
		if world != null:
			world.destroy_building(idx)
		else:
			apply_destroy(idx)


## Area damage (explosions). Applies falloff inside `radius` around the
## PLANET-LOCAL point and routes any kills through the world/Net.
func damage_radius(p_local: Vector3, radius: float, amount: float) -> void:
	var world := _find_world()
	var r2 := radius * radius
	for idx in _ids_near(p_local, radius):
		if _destroyed[idx] != 0:
			continue
		var d2 := _center[idx].distance_squared_to(p_local)
		if d2 > r2:
			continue
		var falloff := 1.0 - sqrt(d2) / radius
		_hp[idx] -= amount * falloff
		if _hp[idx] <= 0.0:
			if world != null:
				world.destroy_building(idx)
			else:
				apply_destroy(idx)


# Collapse animation: buildings sink/topple over COLLAPSE_DUR before their
# instances zero out (reads far better than an instant vanish). Deterministic
# per building id, so multiplayer peers play the same fall.
const COLLAPSE_DUR := 0.85
const MAX_COLLAPSING := 24
var _collapsing : Array = []   # of { first, count, t, orig: Array[Transform3D], pivot, axis, lean }


## The local, visual destroy — animate the collapse, drop the collider,
## burst debris. Called by the world (after Net routing) on EVERY peer, and
## directly when offline. Safe to call twice (idempotent).
func apply_destroy(idx: int) -> void:
	if idx < 0 or idx >= _hp.size() or _destroyed[idx] != 0:
		return
	_destroyed[idx] = 1
	_hp[idx] = 0.0
	if _bodies.has(idx):
		(_bodies[idx] as Node).queue_free()
		_bodies.erase(idx)
	if _collapsing.size() < MAX_COLLAPSING:
		var orig : Array[Transform3D] = []
		for k in _count[idx]:
			orig.append(_mm.get_instance_transform(_first[idx] + k))
		var up := _center[idx].normalized()
		var rng := RandomNumberGenerator.new()
		rng.seed = idx * 0x9E3779B1
		var tangent := up.cross(Vector3.RIGHT)
		if tangent.length() < 0.01:
			tangent = up.cross(Vector3.FORWARD)
		tangent = tangent.rotated(up, rng.randf_range(0.0, TAU)).normalized()
		_collapsing.append({
			"first": _first[idx], "count": int(_count[idx]), "t": 0.0,
			"orig": orig,
			"pivot": _center[idx] - up * (_box_size[idx].y * 0.5),
			"axis": tangent,
			"lean": rng.randf_range(0.12, 0.3),
		})
	else:
		var zero := Transform3D(Basis(Vector3.ZERO, Vector3.ZERO, Vector3.ZERO), Vector3.ZERO)
		for k in _count[idx]:
			_mm.set_instance_transform(_first[idx] + k, zero)
	_spawn_debris(idx)
	building_destroyed.emit(idx, to_global(_center[idx]))


# Step the collapse animations: lean around a base-pivot tangent axis while
# the boxes pancake down (Y-scale → 0), then zero the instances out.
func _step_collapses(delta: float) -> void:
	if _collapsing.is_empty():
		return
	var zero := Transform3D(Basis(Vector3.ZERO, Vector3.ZERO, Vector3.ZERO), Vector3.ZERO)
	var i := _collapsing.size() - 1
	while i >= 0:
		var c : Dictionary = _collapsing[i]
		c["t"] = float(c["t"]) + delta
		var k := clampf(float(c["t"]) / COLLAPSE_DUR, 0.0, 1.0)
		var ease_k := k * k   # accelerating fall
		if k >= 1.0:
			for j in int(c["count"]):
				_mm.set_instance_transform(int(c["first"]) + j, zero)
			_collapsing.remove_at(i)
		else:
			var pivot : Vector3 = c["pivot"]
			var lean := Basis(c["axis"] as Vector3, float(c["lean"]) * ease_k)
			var orig : Array[Transform3D] = c["orig"]
			for j in int(c["count"]):
				var xf : Transform3D = orig[j]
				# Pancake: squash toward the base pivot…
				xf.basis.y = xf.basis.y * (1.0 - ease_k * 0.96)
				var h := (xf.origin - pivot)
				xf.origin = pivot + h * (1.0 - ease_k * 0.8)
				# …while the whole stack leans over its footprint edge.
				xf = Transform3D(lean, pivot) * Transform3D(Basis.IDENTITY, -pivot) * xf
				_mm.set_instance_transform(int(c["first"]) + j, xf)
		i -= 1


## Late-join sync: which buildings are already rubble.
func destroyed_ids() -> PackedInt32Array:
	var out := PackedInt32Array()
	for i in _destroyed.size():
		if _destroyed[i] != 0:
			out.append(i)
	return out


## Late-join sync: collapse everything the server says is gone (no debris —
## the destruction happened before we arrived).
func apply_destroyed_ids(ids: PackedInt32Array) -> void:
	var zero := Transform3D(Basis(Vector3.ZERO, Vector3.ZERO, Vector3.ZERO), Vector3.ZERO)
	for idx in ids:
		if idx < 0 or idx >= _hp.size() or _destroyed[idx] != 0:
			continue
		_destroyed[idx] = 1
		_hp[idx] = 0.0
		for k in _count[idx]:
			_mm.set_instance_transform(_first[idx] + k, zero)
		if _bodies.has(idx):
			(_bodies[idx] as Node).queue_free()
			_bodies.erase(idx)


func _find_world() -> PlanetaryWorld:
	var n : Node = self
	while n != null:
		if n is PlanetaryWorld:
			return n
		n = n.get_parent()
	return null


# ── Streamed collision ───────────────────────────────────────────────────────

func _physics_process(delta: float) -> void:
	_step_debris(delta)
	_step_collapses(delta)
	_stream_timer += delta
	if _stream_timer < COLLIDER_REFRESH:
		return
	_stream_timer = 0.0
	var cam := get_viewport().get_camera_3d()
	if cam == null:
		return
	var p_local := to_local(cam.global_position)
	var want := {}
	for idx in _ids_near(p_local, COLLIDER_RADIUS):
		if _destroyed[idx] != 0:
			continue
		if _center[idx].distance_squared_to(p_local) > COLLIDER_RADIUS * COLLIDER_RADIUS:
			continue
		want[idx] = true
		if not _bodies.has(idx):
			_bodies[idx] = _make_body(idx)
	# Free bodies that drifted out of range.
	for idx in _bodies.keys():
		if not want.has(idx):
			(_bodies[idx] as Node).queue_free()
			_bodies.erase(idx)


func _make_body(idx: int) -> StaticBody3D:
	var body := StaticBody3D.new()
	body.collision_layer = 1
	body.collision_mask = 0
	body.set_meta("building_index", idx)
	var cs := CollisionShape3D.new()
	var box := BoxShape3D.new()
	box.size = _box_size[idx]
	cs.shape = box
	body.add_child(cs)
	body.transform = Transform3D(_body_basis[idx], _center[idx])
	add_child(body)
	return body


# Building ids in the spatial-hash cells overlapping a sphere.
func _ids_near(p_local: Vector3, radius: float) -> PackedInt32Array:
	var out := PackedInt32Array()
	var lo := Vector3i(((p_local - Vector3.ONE * radius) / HASH_CELL).floor())
	var hi := Vector3i(((p_local + Vector3.ONE * radius) / HASH_CELL).floor())
	for cz in range(lo.z, hi.z + 1):
		for cy in range(lo.y, hi.y + 1):
			for cx in range(lo.x, hi.x + 1):
				var cell := Vector3i(cx, cy, cz)
				if _hash.has(cell):
					out.append_array(_hash[cell])
	return out


# ── Debris ───────────────────────────────────────────────────────────────────

func _spawn_debris(idx: int) -> void:
	var size := _box_size[idx]
	var center := _center[idx]
	var up := center.normalized()
	# Piece count scales with bulk, capped; pool evicts oldest when full.
	var pieces := clampi(int(3.0 + size.y * 0.12 + (size.x + size.z) * 0.1), 4, 10)
	var rng := RandomNumberGenerator.new()
	rng.seed = idx * 2654435761
	for _i in pieces:
		while _debris.size() >= MAX_DEBRIS:
			var old : Dictionary = _debris.pop_front()
			(old["body"] as Node).queue_free()
		var b := RigidBody3D.new()
		b.collision_layer = 0
		b.collision_mask = 1          # terrain / streets / remaining buildings
		b.gravity_scale = 0.0          # project gravity is 0; we integrate ours
		b.mass = 40.0
		var ps := Vector3(
			rng.randf_range(0.18, 0.42) * size.x,
			rng.randf_range(0.14, 0.30) * size.y,
			rng.randf_range(0.18, 0.42) * size.z)
		ps = ps.clampf(0.5, 6.0)
		var cs := CollisionShape3D.new()
		var box := BoxShape3D.new()
		box.size = ps
		cs.shape = box
		b.add_child(cs)
		var mi := MeshInstance3D.new()
		mi.mesh = _debris_mesh
		mi.scale = ps
		mi.material_override = _debris_mats[rng.randi_range(0, _debris_mats.size() - 1)]
		b.add_child(mi)
		add_child(b)
		b.transform = Transform3D(
			_body_basis[idx].rotated(up, rng.randf_range(0.0, TAU)),
			center + Vector3(
				rng.randf_range(-0.4, 0.4) * size.x,
				rng.randf_range(-0.2, 0.45) * size.y,
				rng.randf_range(-0.4, 0.4) * size.z))
		# Outward + upward burst, in WORLD space, on top of the co-rotating
		# frame's velocity — without the frame term the spinning/orbiting
		# planet leaves the debris behind at hundreds of m/s.
		var dir := (b.position - center).normalized() if b.position != center else up
		var burst_local := dir * rng.randf_range(3.0, 9.0) + up * rng.randf_range(4.0, 10.0)
		var fv := Vector3.ZERO
		var w := _find_world()
		if w != null:
			fv = w.frame_velocity_at(b.global_position)
		b.linear_velocity = fv + global_transform.basis * burst_local
		b.angular_velocity = Vector3(
			rng.randf_range(-3, 3), rng.randf_range(-3, 3), rng.randf_range(-3, 3))
		_debris.append({ "body": b, "age": 0.0 })


func _step_debris(delta: float) -> void:
	if _debris.is_empty():
		return
	var i := _debris.size() - 1
	while i >= 0:
		var d : Dictionary = _debris[i]
		var b := d["body"] as RigidBody3D
		if not is_instance_valid(b):
			_debris.remove_at(i)
			i -= 1
			continue
		d["age"] = float(d["age"]) + delta
		if float(d["age"]) > DEBRIS_LIFE:
			b.queue_free()
			_debris.remove_at(i)
		else:
			# Gravity toward the planet centre, in WORLD space (linear_velocity
			# is world-space; this node sits at the planet origin).
			var down := (global_position - b.global_position).normalized()
			b.linear_velocity += down * DEBRIS_GRAVITY * delta
		i -= 1
