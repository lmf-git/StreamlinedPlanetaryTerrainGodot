extends Node

## Multiplayer autoload ("Net"). ENet host/join, server-authoritative event
## replication, and lightweight state sync for a deterministic procedural
## world.
##
## What actually travels over the wire (everything else is regenerated
## identically from the seed on every peer):
##
##   * welcome      — seed + world clock + terrain-edit blob + destroyed
##                    buildings + live vehicles, sent reliably to a joining
##                    peer (late-join catch-up).
##   * world clock  — server broadcasts `world_time` at 0.5 Hz; peers slew.
##                    All celestial phases are pure functions of the clock.
##   * events       — terrain edits, building destroys, explosions, vehicle
##                    spawns. Client → server request, server → broadcast
##                    apply (call_local), reliable.
##   * player state — planet-LOCAL transform + locomotion at 12 Hz,
##                    unreliable; remote peers drive interpolated avatars.
##                    World-space coords would diverge per peer (floating
##                    origin, planet spin); planet-local never does.
##
## Offline play never touches this node beyond `session_active()` returning
## false — the world helpers fall straight through to their local apply.

const PORT          := 7000
const MAX_CLIENTS   := 8
const STATE_HZ      := 12.0
const CLOCK_SYNC_SEC := 2.0
# Server-side sanity caps for client event requests.
const MAX_EDIT_RADIUS   := 12.0
const MAX_EDIT_STRENGTH := 12.0

signal connection_failed
signal server_disconnected
signal welcome_received(seed: int)   # client got the catch-up payload; build world now
signal peer_count_changed

var world : PlanetaryWorld = null        # registered by main.gd once built
var local_player : CharacterBody3D = null

var _peer : ENetMultiplayerPeer = null
var _avatars : Dictionary = {}           # peer_id → RemoteAvatar
var _state_timer := 0.0
var _clock_timer := 0.0
# Client: welcome payload, held until main.gd builds the world and registers it.
var _pending_seed := 0
var _pending_clock := 0.0
var _pending_edits := PackedFloat32Array()
var _pending_destroyed := PackedInt32Array()
var _pending_vehicles : Array = []
var _has_pending_welcome := false
# Replicated vehicles: net id → vehicle node (Aircraft / Car).
var _vehicles : Dictionary = {}
var _next_vehicle_id := 1


func session_active() -> bool:
	return _peer != null and multiplayer.has_multiplayer_peer() \
		and multiplayer.multiplayer_peer.get_connection_status() == MultiplayerPeer.CONNECTION_CONNECTED


func is_server() -> bool:
	return session_active() and multiplayer.is_server()


func peer_count() -> int:
	return _avatars.size() + (1 if session_active() else 0)


func host() -> Error:
	_peer = ENetMultiplayerPeer.new()
	var err := _peer.create_server(PORT, MAX_CLIENTS)
	if err != OK:
		_peer = null
		return err
	multiplayer.multiplayer_peer = _peer
	_connect_signals()
	return OK


func join(address: String) -> Error:
	_peer = ENetMultiplayerPeer.new()
	var err := _peer.create_client(address, PORT)
	if err != OK:
		_peer = null
		return err
	multiplayer.multiplayer_peer = _peer
	_connect_signals()
	return OK


func stop() -> void:
	if multiplayer.has_multiplayer_peer():
		multiplayer.multiplayer_peer = null
	_peer = null
	for a in _avatars.values():
		if is_instance_valid(a):
			a.queue_free()
	_avatars.clear()
	_vehicles.clear()


## main.gd hands over the built world + the local player. On a client this is
## also the moment the held welcome payload gets applied (the world had to
## exist first).
func register_world(w: PlanetaryWorld, player: CharacterBody3D) -> void:
	world = w
	local_player = player
	if _has_pending_welcome:
		_has_pending_welcome = false
		world.set_world_time(_pending_clock)
		if not _pending_edits.is_empty():
			world.planet.apply_edit_blob(_pending_edits)
		# Buildings build deferred-ish inside world._ready, registry exists now.
		if world.building_registry != null and not _pending_destroyed.is_empty():
			world.building_registry.apply_destroyed_ids(_pending_destroyed)
		for v in _pending_vehicles:
			_spawn_vehicle_local(v["id"], v["plane"], v["p"], v["q"])


func _connect_signals() -> void:
	var mp := multiplayer
	if not mp.peer_connected.is_connected(_on_peer_connected):
		mp.peer_connected.connect(_on_peer_connected)
		mp.peer_disconnected.connect(_on_peer_disconnected)
		mp.connection_failed.connect(_on_connection_failed)
		mp.server_disconnected.connect(_on_server_disconnected)


func _on_peer_connected(id: int) -> void:
	# Server: brief the newcomer with everything regeneration can't recover.
	if is_server() and world != null:
		var vehicles : Array = []
		for vid in _vehicles:
			var v = _vehicles[vid]
			if is_instance_valid(v):
				var xf : Transform3D = world.planet.global_transform.affine_inverse() * v.global_transform
				vehicles.append({
					"id": vid,
					"plane": v is Aircraft,
					"p": xf.origin,
					"q": xf.basis.get_rotation_quaternion(),
				})
		rpc_welcome.rpc_id(id,
			world.world_seed,
			world.world_time,
			world.planet.edit_blob(),
			world.building_registry.destroyed_ids() if world.building_registry else PackedInt32Array(),
			vehicles)
	peer_count_changed.emit()


func _on_peer_disconnected(id: int) -> void:
	if _avatars.has(id):
		var a = _avatars[id]
		if is_instance_valid(a):
			a.queue_free()
		_avatars.erase(id)
	peer_count_changed.emit()


func _on_connection_failed() -> void:
	stop()
	connection_failed.emit()


func _on_server_disconnected() -> void:
	stop()
	server_disconnected.emit()


# ── Late-join catch-up ───────────────────────────────────────────────────────

@rpc("authority", "call_remote", "reliable")
func rpc_welcome(world_seed: int, clock: float, edit_blob: PackedFloat32Array,
		destroyed: PackedInt32Array, vehicles: Array) -> void:
	_pending_seed = world_seed
	_pending_clock = clock
	_pending_edits = edit_blob
	_pending_destroyed = destroyed
	_pending_vehicles = vehicles
	_has_pending_welcome = true
	welcome_received.emit(world_seed)


# ── World clock ──────────────────────────────────────────────────────────────

@rpc("authority", "call_remote", "unreliable")
func rpc_clock(t: float) -> void:
	if world != null:
		world.set_world_time(t)


# ── Terrain edits ────────────────────────────────────────────────────────────

func request_edit(p_local: Vector3, radius: float, strength: float) -> void:
	if is_server():
		rpc_apply_edit.rpc(p_local, radius, strength)
	else:
		rpc_request_edit.rpc_id(1, p_local, radius, strength)


@rpc("any_peer", "call_remote", "reliable")
func rpc_request_edit(p_local: Vector3, radius: float, strength: float) -> void:
	if not is_server():
		return
	radius = clampf(radius, 0.25, MAX_EDIT_RADIUS)
	strength = clampf(strength, -MAX_EDIT_STRENGTH, MAX_EDIT_STRENGTH)
	rpc_apply_edit.rpc(p_local, radius, strength)


@rpc("authority", "call_local", "reliable")
func rpc_apply_edit(p_local: Vector3, radius: float, strength: float) -> void:
	if world != null:
		world.apply_terrain_edit_local(p_local, radius, strength)


# ── Building destruction ─────────────────────────────────────────────────────

func request_destroy_building(idx: int) -> void:
	if is_server():
		rpc_apply_destroy.rpc(idx)
	else:
		rpc_request_destroy.rpc_id(1, idx)


@rpc("any_peer", "call_remote", "reliable")
func rpc_request_destroy(idx: int) -> void:
	if is_server():
		rpc_apply_destroy.rpc(idx)


@rpc("authority", "call_local", "reliable")
func rpc_apply_destroy(idx: int) -> void:
	if world != null:
		world.apply_destroy_building_local(idx)


# ── Explosions ───────────────────────────────────────────────────────────────

func request_explosion(p_local: Vector3, radius: float, damage: float) -> void:
	if is_server():
		rpc_apply_explosion.rpc(p_local, radius, damage)
	else:
		rpc_request_explosion.rpc_id(1, p_local, radius, damage)


@rpc("any_peer", "call_remote", "reliable")
func rpc_request_explosion(p_local: Vector3, radius: float, damage: float) -> void:
	if is_server():
		rpc_apply_explosion.rpc(p_local, clampf(radius, 1.0, 16.0), clampf(damage, 0.0, 600.0))


@rpc("authority", "call_local", "reliable")
func rpc_apply_explosion(p_local: Vector3, radius: float, damage: float) -> void:
	if world != null:
		world.apply_explosion_local(p_local, radius, damage)


# ── Weapon fire (visual tracers on remote peers) ─────────────────────────────

func broadcast_fire(p_local: Vector3, dir_local: Vector3, cartridge: String) -> void:
	rpc_fire.rpc(p_local, dir_local, cartridge)


@rpc("any_peer", "call_remote", "unreliable")
func rpc_fire(p_local: Vector3, dir_local: Vector3, cartridge: String) -> void:
	if world == null:
		return
	var cart : Dictionary = Ballistics.CARTRIDGES.get(cartridge, {})
	if cart.is_empty():
		return
	var planet := world.planet
	var dir := dir_local.normalized()
	Effects.spawn_muzzle_flash(planet, planet.to_global(p_local),
			planet.global_transform.basis * dir, 1.0)
	var b := Node3D.new()
	b.set_script(load("res://scripts/player/weapons/bullet.gd"))
	b.bc_g7 = cart.bc_g7
	b.mass_gr = cart.mass_gr
	b.velocity = dir * cart.mv_mps
	b.damage = 0.0
	b.visual_only = true
	b.gravity = -p_local.normalized() * Ballistics.G   # planet-local radial
	planet.add_child(b)
	b.position = p_local


# ── Vehicles ─────────────────────────────────────────────────────────────────

## Spawn a replicated vehicle. Offline callers should not come here (main.gd
## spawns locally); online the server assigns the id and broadcasts.
func request_spawn_vehicle(is_plane: bool, p_local: Vector3, q: Quaternion) -> void:
	if is_server():
		var vid := _next_vehicle_id
		_next_vehicle_id += 1
		rpc_apply_spawn_vehicle.rpc(vid, is_plane, p_local, q)
	else:
		rpc_request_spawn_vehicle.rpc_id(1, is_plane, p_local, q)


@rpc("any_peer", "call_remote", "reliable")
func rpc_request_spawn_vehicle(is_plane: bool, p_local: Vector3, q: Quaternion) -> void:
	if is_server():
		var vid := _next_vehicle_id
		_next_vehicle_id += 1
		rpc_apply_spawn_vehicle.rpc(vid, is_plane, p_local, q)


@rpc("authority", "call_local", "reliable")
func rpc_apply_spawn_vehicle(vid: int, is_plane: bool, p_local: Vector3, q: Quaternion) -> void:
	_spawn_vehicle_local(vid, is_plane, p_local, q)


func _spawn_vehicle_local(vid: int, is_plane: bool, p_local: Vector3, q: Quaternion) -> void:
	if world == null or _vehicles.has(vid):
		return
	var v : RigidBody3D
	if is_plane:
		var a := Aircraft.new()
		a.planet = world.planet
		v = a
	else:
		var c := Car.new()
		c.planet = world.planet
		v = c
	v.name = "NetVehicle%d" % vid
	v.set_meta("net_id", vid)
	v.freeze = true   # parked until someone mounts it
	world.planet.add_child(v)
	v.global_transform = world.planet.global_transform * Transform3D(Basis(q), p_local)
	_vehicles[vid] = v


## Register a locally-spawned vehicle (offline play, or host before anyone
## joined) so it can still be synced later. Returns the assigned id.
func track_vehicle(v: RigidBody3D) -> int:
	var vid := _next_vehicle_id
	_next_vehicle_id += 1
	v.set_meta("net_id", vid)
	_vehicles[vid] = v
	return vid


# ── Player + piloted-vehicle state ───────────────────────────────────────────

func _process(delta: float) -> void:
	if not session_active() or world == null:
		return
	# Server broadcasts the world clock.
	if is_server():
		_clock_timer += delta
		if _clock_timer >= CLOCK_SYNC_SEC:
			_clock_timer = 0.0
			rpc_clock.rpc(world.world_time)
	# Everyone broadcasts their own player state.
	_state_timer += delta
	if _state_timer >= 1.0 / STATE_HZ and local_player != null:
		_state_timer = 0.0
		rpc_player_state.rpc(_gather_local_state())


func _gather_local_state() -> Dictionary:
	var planet := world.planet
	var inv := planet.global_transform.affine_inverse()
	var xf : Transform3D = inv * local_player.global_transform
	var state := {
		"p": xf.origin,
		"q": xf.basis.get_rotation_quaternion(),
		"loco": local_player._loco_state,
		"walk": local_player.mode == FlightPlayer.Mode.WALK,
	}
	# Piloted vehicle rides along in the same packet.
	var v : RigidBody3D = local_player.mounted_vehicle
	if v != null and is_instance_valid(v) and v.has_meta("net_id"):
		var vxf : Transform3D = inv * v.global_transform
		state["vid"] = v.get_meta("net_id")
		state["vp"] = vxf.origin
		state["vq"] = vxf.basis.get_rotation_quaternion()
	return state


@rpc("any_peer", "call_remote", "unreliable")
func rpc_player_state(state: Dictionary) -> void:
	if world == null:
		return
	var id := multiplayer.get_remote_sender_id()
	var avatar : RemoteAvatar = _avatars.get(id)
	if avatar == null or not is_instance_valid(avatar):
		avatar = RemoteAvatar.new()
		avatar.name = "RemotePlayer%d" % id
		avatar.peer_name = "Player %d" % id
		world.planet.add_child(avatar)
		_avatars[id] = avatar
		peer_count_changed.emit()
	avatar.push_state(state)
	# Remote-piloted vehicle: drive its transform kinematically.
	if state.has("vid"):
		var v = _vehicles.get(int(state["vid"]))
		if v != null and is_instance_valid(v):
			if not v.freeze:
				v.freeze = true
			var target := Transform3D(Basis(state["vq"] as Quaternion), state["vp"] as Vector3)
			var cur : Transform3D = world.planet.global_transform.affine_inverse() * v.global_transform
			v.global_transform = world.planet.global_transform * cur.interpolate_with(target, 0.45)
