extends Node3D

## Entry point. Shows a lobby (Solo / Host / Join — the multiplayer front
## door), then builds the solar system (sun + orbiting planet system), spawns
## the player as a child of the planet system so they travel with the orbit,
## and wires the planet's chunk streamer to the player's camera.
##
## The world is fully deterministic from the seed, so multiplayer only ships
## the seed + events (see scripts/net/network_manager.gd): a client builds the
## same planet locally from the seed the server sends in its welcome packet.

const PLANET_RADIUS    : float = 24000.0   # ~3× previous; reads as a proper planet from orbit and gives the atmosphere shell real visual thickness
const SPAWN_ALTITUDE   : float = 2500.0   # safely above the highest possible terrain (max surface ≈ radius +2130 m with the Earth-scale height budget)
const DEFAULT_SEED     : int   = 1337

var world  : PlanetaryWorld
var player : FlightPlayer
var hud_label : Label
var fps_label : Label
var time_label: Label
var net_label : Label

# Lobby UI (freed once the game starts).
var _lobby : CanvasLayer
var _lobby_status : Label
var _game_started := false

var _wireframe : bool = false
# Which body the player is parented to / focused on. false = Earth-like planet
# (the spawn default), true = moon. Toggled with [M].
var _focus_moon : bool = false
# Index of the settlement the camera last jumped to ([G] cycles through them).
var _settlement_index : int = -1


func _ready() -> void:
	# Confirm the native (Rust) GDExtension loaded in this Godot build.
	# Safe even if it didn't load (no hard class reference).
	if ClassDB.class_exists("NativeTerrain"):
		var nt : Object = ClassDB.instantiate("NativeTerrain")
		print("[native] transvoxel_native LOADED — ping = ", nt.call("ping"))
	else:
		print("[native] transvoxel_native NOT loaded (extension didn't register)")
	# Net session signals (used by both the lobby and the headless test paths).
	Net.welcome_received.connect(_on_welcome)
	Net.server_disconnected.connect(_on_server_lost)

	# Headless smoke-tests and `--solo` / `--host` / `--join=<ip>` launches
	# skip the lobby (the CLI is also how the automated multiplayer test runs
	# two instances against each other).
	var args := OS.get_cmdline_user_args()
	if args.has("--host"):
		Net.host()
		_start_game(DEFAULT_SEED)
		if args.has("--mptest"):
			_run_mp_host_test()
		return
	for a in args:
		if a.begins_with("--join"):
			var ip := "127.0.0.1"
			if "=" in a:
				ip = a.split("=")[1]
			Net.join(ip)   # world builds when the welcome packet arrives
			if args.has("--mptest"):
				_mp_client_test_armed = true
			return
	if DisplayServer.get_name() == "headless" or args.has("--solo"):
		_start_game(DEFAULT_SEED)
		if args.has("--smoke"):
			_run_smoke_test()
		elif args.has("--bench"):
			_run_streaming_bench()
		elif args.has("--town"):
			# Visual-check helper: hop straight to the first settlement.
			await get_tree().create_timer(8.0).timeout
			_jump_to_next_settlement()
		elif args.has("--shots"):
			_run_shot_tour()
		return
	_build_lobby()


# Self-screenshot tour (windowed run: godot --path . -- --solo --shots).
# Renders the viewport to PNGs at a set of vantage points — spawn, orbit,
# town, handover ring, fresh crater — so the far field / WFC districts /
# destruction can be verified visually without OS screen capture.
func _run_shot_tour() -> void:
	var shots := [
		["spawn", 14.0],          # default spawn view (2.5 km up, sunlit side)
		["spawn_noclouds", 4.0],  # same view, cloud deck off (FPS A/B)
		["orbit", 8.0],           # far field only: whole-planet view
		["town", 10.0],           # WFC districts — SUNLIT settlement
		["surface", 8.0],         # low flight: handover ring at the horizon
		["crater", 4.0],          # fresh dig + explosion up close
	]
	for s in shots:
		var shot_name : String = s[0]
		match shot_name:
			"spawn_noclouds":
				world.toggle_clouds()
			"orbit":
				world.toggle_clouds()   # clouds back on
				player.position = player.position.normalized() * (PLANET_RADIUS * 6.0)
				player.look_at(world.planet_system.global_position, Vector3.UP)
				player.velocity = Vector3.ZERO
			"town":
				_goto_settlement(_sunlit_settlement())
			"surface":
				# 120 m above the ground near the settlement, looking at the horizon.
				var ground := world.planet.surface_point_below(player.global_position)
				var up := (ground - world.planet_system.global_position).normalized()
				var fwd := up.cross(Vector3.FORWARD)
				if fwd.length() < 0.01:
					fwd = up.cross(Vector3.RIGHT)
				fwd = fwd.normalized()
				player.global_position = ground + up * 120.0
				player.look_at(player.global_position + fwd, up)
				player.velocity = Vector3.ZERO
			"crater":
				var ground2 := world.planet.surface_point_below(player.global_position)
				var up2 := (ground2 - world.planet_system.global_position).normalized()
				world.explode(ground2, 9.0, 300.0)
				player.global_position = ground2 + up2 * 35.0
				player.look_at(ground2, up2.cross(Vector3.RIGHT).normalized()
						if absf(up2.dot(Vector3.RIGHT)) < 0.9 else up2.cross(Vector3.FORWARD).normalized())
				player.velocity = Vector3.ZERO
		await get_tree().create_timer(s[1]).timeout
		var img := get_viewport().get_texture().get_image()
		img.save_png("/tmp/spt_tour_%s.png" % shot_name)
		print("[shots] %s saved  fps=%d  chunks=%d  patches=%d  tris=%d" % [
			shot_name, Engine.get_frames_per_second(),
			world.planet._chunks.size(),
			world.planet.far_field.patch_count if world.planet.far_field else 0,
			world.planet._total_tris])
	get_tree().quit()


# Streaming benchmark (godot --headless . -- --bench). Measures the spawn
# burst (time until the octree settles + how many chunks/tris it took), then
# a 90° turn (view-cone re-stream) — the two costs the macro/meso layers
# target. Prints comparable numbers and quits.
func _run_streaming_bench() -> void:
	var t0 := Time.get_ticks_msec()
	var settle_ms := -1
	var meshed_at_settle := 0
	var tris_at_settle := 0
	# Phase 1: spawn settle.
	while Time.get_ticks_msec() - t0 < 120_000:
		await get_tree().process_frame
		if world.planet._pending_load.is_empty() and world.planet._pending_remesh.is_empty() \
				and Time.get_ticks_msec() - t0 > 3000:
			settle_ms = Time.get_ticks_msec() - t0
			meshed_at_settle = world.planet._chunks.size()
			tris_at_settle = world.planet._total_tris
			break
	var jobs0 : int = world.planet.jobs_submitted
	print("[bench] spawn settle: %d ms  chunks=%d  tris=%d  jobs=%d" % [
		settle_ms, meshed_at_settle, tris_at_settle, jobs0])
	# Phase 2: turn 90° and settle again (view-cone re-stream cost).
	player.rotate_object_local(Vector3.UP, PI * 0.5)
	var t1 := Time.get_ticks_msec()
	var resettle_ms := -1
	while Time.get_ticks_msec() - t1 < 120_000:
		await get_tree().process_frame
		if world.planet._pending_load.is_empty() and world.planet._pending_remesh.is_empty() \
				and Time.get_ticks_msec() - t1 > 1000:
			resettle_ms = Time.get_ticks_msec() - t1
			break
	var jobs1 : int = world.planet.jobs_submitted
	print("[bench] 90-deg turn resettle: %d ms  chunks=%d  tris=%d  jobs=%d" % [
		resettle_ms, world.planet._chunks.size(), world.planet._total_tris, jobs1 - jobs0])
	# Phase 3: turn BACK — with the meso mesh cache this should be near-free.
	player.rotate_object_local(Vector3.UP, -PI * 0.5)
	var t2 := Time.get_ticks_msec()
	var back_ms := -1
	while Time.get_ticks_msec() - t2 < 120_000:
		await get_tree().process_frame
		if world.planet._pending_load.is_empty() and world.planet._pending_remesh.is_empty() \
				and Time.get_ticks_msec() - t2 > 1000:
			back_ms = Time.get_ticks_msec() - t2
			break
	print("[bench] turn-back resettle: %d ms  chunks=%d  tris=%d  jobs=%d  cache_hits=%d" % [
		back_ms, world.planet._chunks.size(), world.planet._total_tris,
		world.planet.jobs_submitted - jobs1, world.planet.cache_hits])
	# Phase 4: FLY ~8 km along the surface (continuous movement keeps the
	# streamer's stale-collection active, so the old region retires into the
	# meso cache), then fly back — the return should be cache reattachments,
	# not fresh mesh jobs.
	var jobs2 : int = world.planet.jobs_submitted
	var home := player.position
	for i in 700:
		player.position = home.rotated(Vector3.FORWARD, 0.35 * float(i + 1) / 700.0)
		await get_tree().process_frame
	for _i in 600:
		await get_tree().process_frame   # settle + age the old region out
	var jobs_away : int = world.planet.jobs_submitted - jobs2
	for i in 700:
		player.position = home.rotated(Vector3.FORWARD, 0.35 * float(699 - i) / 700.0)
		await get_tree().process_frame
	var t4 := Time.get_ticks_msec()
	var home_ms := -1
	while Time.get_ticks_msec() - t4 < 120_000:
		await get_tree().process_frame
		if world.planet._pending_load.is_empty() and world.planet._pending_remesh.is_empty() \
				and Time.get_ticks_msec() - t4 > 1000:
			home_ms = Time.get_ticks_msec() - t4
			break
	print("[bench] away jobs=%d | return: %d ms  jobs=%d  cache_hits=%d  cached=%d" % [
		jobs_away, home_ms, world.planet.jobs_submitted - jobs2 - jobs_away,
		world.planet.cache_hits, world.planet._mesh_cache.size()])
	# Phase 5: ORBIT — the far field's home turf. Pull out to 10× the radius
	# and report what it takes to show the whole planet.
	var jobs3 : int = world.planet.jobs_submitted
	player.position = player.position.normalized() * (PLANET_RADIUS * 10.0)
	var t5 := Time.get_ticks_msec()
	while Time.get_ticks_msec() - t5 < 25_000:
		await get_tree().process_frame
		if world.planet._pending_load.is_empty() and Time.get_ticks_msec() - t5 > 6000:
			break
	var patches := 0
	var pjobs := 0
	if world.planet.far_field != null:
		patches = world.planet.far_field.patch_count
		pjobs = world.planet.far_field.patch_jobs
	print("[bench] ORBIT view: voxel chunks=%d (jobs %d)  far patches=%d (built %d)  tris=%d" % [
		world.planet._chunks.size(), world.planet.jobs_submitted - jobs3,
		patches, pjobs, world.planet._total_tris])
	get_tree().quit()


# ── Automated multiplayer test (two headless instances) ─────────────────────
var _mp_client_test_armed := false

# Host: wait for the client, dig once, then report what both sides should see.
func _run_mp_host_test() -> void:
	await get_tree().create_timer(16.0).timeout
	var surf := world.planet.surface_point_below(player.global_position)
	world.request_terrain_edit(surf, 4.0, -6.0)
	world.explode(surf + Vector3(20, 0, 0), 6.0, 100.0)
	await get_tree().create_timer(18.0).timeout
	print("[mp-host] peers=%d edits=%d time=%.1f" % [
		Net.peer_count(), world.planet.edit_count(), world.world_time])
	get_tree().quit()


# Client: report the replicated state (edit count must match the host's dig
# + explosion crater; world_time must track the host clock).
func _run_mp_client_test() -> void:
	await get_tree().create_timer(16.0).timeout
	print("[mp-client] peers=%d edits=%d time=%.1f seed=%d" % [
		Net.peer_count(), world.planet.edit_count(), world.world_time,
		world.world_seed])
	get_tree().quit()


# Automated destructibility check (run: godot --headless . -- --smoke).
# Exercises the terrain-edit pipeline (native store → remesh → density query),
# the building registry (area damage → destroy → debris) and the explosion
# path, then quits with a PASS/FAIL line per check.
func _run_smoke_test() -> void:
	await get_tree().create_timer(12.0).timeout   # let chunks stream in
	var p := world.planet

	# 1. Terrain edit: dig under the spawn point; the density query must see it
	# at the SAME planet-local point (world space drifts as the planet orbits).
	var surf := p.surface_point_below(player.global_position)
	var surf_local : Vector3 = p.to_local(surf)
	var d_before : float = p.density.sample(surf_local)
	world.request_terrain_edit(surf, 4.0, -6.0)
	await get_tree().create_timer(2.0).timeout
	var d_after : float = p.density.sample(surf_local)
	print("[smoke] terrain edit: count=%d  density %.2f → %.2f (dug %.2f m)  %s" % [
		p.edit_count(), d_before, d_after, d_before - d_after,
		"PASS" if p.edit_count() == 1 and d_before - d_after > 4.0 else "FAIL"])

	# 2. Edit blob round-trip (the late-join payload).
	var blob := p.edit_blob()
	print("[smoke] edit blob: %d floats  %s" % [
		blob.size(), "PASS" if blob.size() == 5 else "FAIL"])

	# 3. Building destruction: area-damage the first settlement's core.
	var reg := world.building_registry
	if reg != null and world.settlement_count() > 0:
		var total := reg.building_count()
		var ground := world.settlement_world_pos(0)
		world.explode(ground, 8.0, 400.0)
		reg.damage_radius(p.to_local(ground), 120.0, 500.0)
		await get_tree().create_timer(1.5).timeout
		var down := reg.destroyed_count()
		print("[smoke] buildings: total=%d destroyed=%d  %s" % [
			total, down, "PASS" if total > 0 and down > 0 else "FAIL"])
		print("[smoke] destroyed-ids payload: %d  %s" % [
			reg.destroyed_ids().size(),
			"PASS" if reg.destroyed_ids().size() == down else "FAIL"])
	else:
		print("[smoke] buildings: NO REGISTRY  FAIL")

	await get_tree().create_timer(3.0).timeout
	print("[smoke] done")
	get_tree().quit()


# ── Lobby ────────────────────────────────────────────────────────────────────

func _build_lobby() -> void:
	Input.mouse_mode = Input.MOUSE_MODE_VISIBLE
	_lobby = CanvasLayer.new()
	_lobby.name = "Lobby"
	add_child(_lobby)

	var panel := PanelContainer.new()
	panel.set_anchors_and_offsets_preset(Control.PRESET_CENTER)
	panel.custom_minimum_size = Vector2(380, 0)
	_lobby.add_child(panel)

	var vbox := VBoxContainer.new()
	vbox.add_theme_constant_override("separation", 10)
	panel.add_child(vbox)

	var title := Label.new()
	title.text = "STREAMLINED PLANETARY TERRAIN"
	title.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	vbox.add_child(title)

	var solo := Button.new()
	solo.text = "Play Solo"
	solo.pressed.connect(func() -> void: _start_game(DEFAULT_SEED))
	vbox.add_child(solo)

	var host := Button.new()
	host.text = "Host (port %d)" % Net.PORT
	host.pressed.connect(_on_host_pressed)
	vbox.add_child(host)

	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 8)
	vbox.add_child(row)
	var ip_edit := LineEdit.new()
	ip_edit.text = "127.0.0.1"
	ip_edit.placeholder_text = "host address"
	ip_edit.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	row.add_child(ip_edit)
	var join := Button.new()
	join.text = "Join"
	join.pressed.connect(func() -> void: _on_join_pressed(ip_edit.text))
	row.add_child(join)

	_lobby_status = Label.new()
	_lobby_status.text = "Multiplayer shares one destructible planet."
	_lobby_status.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_lobby_status.modulate = Color(1, 1, 1, 0.7)
	vbox.add_child(_lobby_status)

	# (welcome/server-lost are connected in _ready; only the lobby-local
	# status feedback is wired here.)
	Net.connection_failed.connect(func() -> void:
		_lobby_status.text = "Connection failed.")


func _on_host_pressed() -> void:
	var err := Net.host()
	if err != OK:
		_lobby_status.text = "Could not host (port busy?)."
		return
	_start_game(DEFAULT_SEED)


func _on_join_pressed(address: String) -> void:
	if address.strip_edges().is_empty():
		_lobby_status.text = "Enter the host address."
		return
	var err := Net.join(address.strip_edges())
	if err != OK:
		_lobby_status.text = "Could not start client."
		return
	_lobby_status.text = "Connecting to %s …" % address


# Client path: the server's welcome packet carries the seed; build the same
# world from it. (Edits/destroyed-buildings catch-up applies in register_world.)
func _on_welcome(world_seed: int) -> void:
	if not _game_started:
		_start_game(world_seed)
		if _mp_client_test_armed:
			_mp_client_test_armed = false
			_run_mp_client_test()


func _on_server_lost() -> void:
	# Keep it simple and robust: back to a clean slate.
	get_tree().reload_current_scene()


# ── Game start ───────────────────────────────────────────────────────────────

func _start_game(world_seed: int) -> void:
	if _game_started:
		return
	_game_started = true
	if _lobby != null:
		_lobby.queue_free()
		_lobby = null

	world = PlanetaryWorld.new()
	# planet_radius is the single size knob: world derives the atmosphere/cloud
	# shell radii from it (planet_radius + fixed absolute offsets) in _ready.
	world.planet_radius = PLANET_RADIUS
	world.world_seed = world_seed
	# --nofar: A/B switch back to the pure-octree reference architecture.
	world.far_field_enabled = not OS.get_cmdline_user_args().has("--nofar")
	world.name = "World"
	add_child(world)

	player = FlightPlayer.new()
	player.name = "Player"
	# Parent to the PlanetSystem so the player travels with the orbit.
	world.planet_system.add_child(player)
	# Spawn over the equator on the SUNLIT side. The star is at the world
	# origin and the planet orbits out toward +X, so the planet's lit hemisphere
	# faces -X (back toward the sun); the +X face is night. Spawning at -X puts
	# the player over daylit, varied-biome terrain instead of a dark hemisphere
	# that reads as empty void. Expressed in the PlanetSystem local frame.
	# Each multiplayer peer gets a small tangential offset so players don't
	# spawn inside each other.
	var peer_off := 0.0
	if Net.session_active():
		peer_off = float(multiplayer.get_unique_id() % 16) * 6.0
	player.position = Vector3(-(PLANET_RADIUS + SPAWN_ALTITUDE), peer_off, 0)
	# look_at uses GLOBAL coordinates and aims the node's -Z at the target.
	# Target = planet center. Up = world up (perpendicular to the +X view dir).
	player.look_at(world.planet_system.global_position, Vector3.UP)

	# Hand the planet reference to the player for gravity/altitude queries.
	player.set_planet(world.planet)
	# Hand the player's camera to the planet for LOD streaming.
	world.planet.set_camera(player.get_viewport().get_camera_3d())

	# Multiplayer: hand the built world over (a joining client's held welcome
	# payload — edits, destroyed buildings, vehicles — applies here too).
	Net.register_world(world, player)

	_build_hud()
	world.planet.stats_changed.connect(_on_planet_stats)
	player.mode_changed.connect(_on_mode_changed)
	Input.mouse_mode = Input.MOUSE_MODE_CAPTURED


func _build_hud() -> void:
	var canvas := CanvasLayer.new()
	canvas.name = "HUD"
	add_child(canvas)

	var vbox := VBoxContainer.new()
	vbox.add_theme_constant_override("separation", 4)
	vbox.position = Vector2(14, 12)
	canvas.add_child(vbox)

	hud_label  = _make_label("")
	fps_label  = _make_label("")
	time_label = _make_label("")
	net_label  = _make_label("")
	vbox.add_child(hud_label)
	vbox.add_child(fps_label)
	vbox.add_child(time_label)
	vbox.add_child(net_label)

	var help := _make_label("")
	help.text = "[WASD] move  [Space/Shift] up-down  [Q/E] roll  [LAlt] boost  [F] flight/walk  [M] planet/moon  [G] next town  [C] clouds  [`] wireframe  [Esc] release mouse\nWALK: [1] rifle  [2] pistol  [RMB] aim  [LMB] fire  [O] 1st/3rd person  [E] enter/exit vehicle  [V] spawn plane  [B] spawn car\nDESTRUCTION: [X] dig terrain  [Z] place terrain  [T] grenade — buildings collapse under fire"
	help.modulate = Color(1, 1, 1, 0.75)
	vbox.add_child(help)


func _make_label(text: String) -> Label:
	var l := Label.new()
	l.text = text
	l.add_theme_color_override("font_color", Color(1, 1, 1, 0.92))
	l.add_theme_color_override("font_shadow_color", Color(0, 0, 0, 0.85))
	l.add_theme_constant_override("shadow_offset_x", 1)
	l.add_theme_constant_override("shadow_offset_y", 1)
	l.add_theme_constant_override("shadow_outline_size", 2)
	return l


func _process(_dt: float) -> void:
	if world == null:
		return
	fps_label.text = "FPS  %d" % Engine.get_frames_per_second()
	# Time of day / year readouts (phases in [0, 1]).
	var day_t := fposmod(world._spin_phase / TAU, 1.0)
	var year_t := fposmod(world._orbit_phase / TAU, 1.0)
	time_label.text = "Day  %d%% (length %.0fs)   Year  %d%% (length %.0fs)   Tilt %.1f°" % [
		int(day_t * 100.0), world.day_length_sec,
		int(year_t * 100.0), world.orbit_period_sec,
		world.axial_tilt_deg
	]
	# Multiplayer + destruction status line.
	var net_txt : String
	if Net.session_active():
		net_txt = "NET  %s — %d player(s)" % [
			"hosting" if Net.is_server() else "client", Net.peer_count()]
	else:
		net_txt = "NET  offline"
	var destroyed := 0
	if world.building_registry != null:
		destroyed = world.building_registry.destroyed_count()
	net_label.text = "%s   Terrain edits %d   Buildings down %d" % [
		net_txt, world.planet.edit_count(), destroyed]


func _input(event: InputEvent) -> void:
	if world == null:
		return
	if event.is_action_pressed("toggle_wireframe"):
		_wireframe = not _wireframe
		var debug := Viewport.DEBUG_DRAW_WIREFRAME if _wireframe else Viewport.DEBUG_DRAW_DISABLED
		get_viewport().debug_draw = debug
	# [C] toggles the volumetric cloud deck.
	if event is InputEventKey and event.pressed and not event.echo \
			and (event as InputEventKey).keycode == KEY_C:
		world.toggle_clouds()
	# [M] toggles focus between the planet and the moon: reparents the player to
	# the chosen body so it travels with that body's orbit, drops it above the
	# surface and aims at the body, and repoints gravity/altitude queries there.
	if event is InputEventKey and event.pressed and not event.echo \
			and (event as InputEventKey).keycode == KEY_M:
		_set_focus_to_moon(not _focus_moon)
	# [G] cycles the camera to the next settlement so you don't have to hunt for
	# them. Only meaningful on the planet (the moon has no towns).
	if event is InputEventKey and event.pressed and not event.echo \
			and (event as InputEventKey).keycode == KEY_G:
		_jump_to_next_settlement()
	# Debug vehicle spawns for testing: [V] = aircraft, [B] = car, dropped on
	# the ground just in front of the player.
	if event is InputEventKey and event.pressed and not event.echo \
			and (event as InputEventKey).keycode == KEY_V:
		_spawn_test_vehicle(true)
	if event is InputEventKey and event.pressed and not event.echo \
			and (event as InputEventKey).keycode == KEY_B:
		_spawn_test_vehicle(false)


# Spawn a test vehicle ~12 m ahead of the player, sitting on the terrain
# surface, facing the same way. Parented to the focused planet so it rides the
# spin (vehicles freeze kinematic while parked).
func _spawn_test_vehicle(is_plane: bool) -> void:
	var target_planet : Planet = world.moon if _focus_moon else world.planet
	var up := (-target_planet.gravity_dir(player.global_position)).normalized()
	var fwd := -player.global_transform.basis.z
	fwd = (fwd - up * fwd.dot(up)).normalized()
	if fwd.length_squared() < 1e-4:
		fwd = up.cross(Vector3.RIGHT).normalized()
	# Drop point: ahead of the player, snapped to the surface via altitude.
	var ahead := player.global_position + fwd * 12.0
	var alt := target_planet.altitude_above_surface(ahead)
	var ground := ahead - up * alt

	# Right-handed: x = y × z = up × (-fwd).
	var vbasis := Basis(up.cross(-fwd).normalized(), up, -fwd).orthonormalized()
	var vxf := Transform3D(vbasis, ground + up * (1.6 if is_plane else 1.0))

	# Multiplayer (planet only — the moon isn't replicated): route the spawn
	# through the server so every peer gets the same vehicle with the same id.
	if Net.session_active() and not _focus_moon:
		var lxf : Transform3D = target_planet.global_transform.affine_inverse() * vxf
		Net.request_spawn_vehicle(is_plane, lxf.origin, lxf.basis.get_rotation_quaternion())
		return

	var v : RigidBody3D
	if is_plane:
		var a := Aircraft.new()
		a.planet = target_planet
		v = a
	else:
		var c := Car.new()
		c.planet = target_planet
		v = c
	v.name = ("TestPlane" if is_plane else "TestCar") + str(Time.get_ticks_msec())
	v.freeze = true   # parked: ride the planet spin until mounted
	target_planet.add_child(v)
	v.global_transform = vxf


# Reparent + reposition the player onto the planet (false) or the moon (true).
func _set_focus_to_moon(to_moon: bool) -> void:
	_focus_moon = to_moon
	var target_system : Node3D = world.moon_system if to_moon else world.planet_system
	var target_planet : Planet = world.moon if to_moon else world.planet
	# Clear the tallest terrain on whichever body we're dropping onto.
	var surf_max : float = target_planet.density.max_surface_radius()
	# reparent() so the player rides the chosen body's orbit. _ready runs only on
	# first tree entry, so the camera rig isn't rebuilt; pass keep_global=false
	# since we set a fresh local position right after.
	player.reparent(target_system, false)
	# Drop in over the sunlit hemisphere (toward -X, back toward the star), clear
	# of terrain — same convention as the initial spawn in _ready().
	player.position = Vector3(-(surf_max + 500.0), 0.0, 0.0)
	player.look_at(target_system.global_position, Vector3.UP)
	player.set_planet(target_planet)
	player.velocity = Vector3.ZERO


# Fly the camera to an oblique overhead view of the next settlement. Cycles
# through every town on repeated presses. Placed BELOW the cloud deck bottom so
# the town isn't hidden behind cloud, looking down at a slight angle so the
# buildings read with height (a pure top-down shot flattens them).
func _jump_to_next_settlement() -> void:
	if _focus_moon:
		return   # the moon has no settlements
	var n := world.settlement_count()
	if n == 0:
		return
	_settlement_index = (_settlement_index + 1) % n
	_goto_settlement(_settlement_index)


# Settlement whose pad faces the sun most directly (daylight screenshots).
func _sunlit_settlement() -> int:
	var best := 0
	var best_d := -2.0
	for i in world.settlement_count():
		var g := world.settlement_world_pos(i)
		var up := (g - world.planet_system.global_position).normalized()
		var d := up.dot((world.star.global_position - g).normalized())
		if d > best_d:
			best_d = d
			best = i
	return best


func _goto_settlement(idx: int) -> void:
	var ground := world.settlement_world_pos(idx)
	var ps := world.planet_system
	var up := (ground - ps.global_position).normalized()
	# A horizontal direction for the oblique offset (any tangent to the surface).
	var tangent := up.cross(Vector3.FORWARD)
	if tangent.length() < 0.01:
		tangent = up.cross(Vector3.RIGHT)
	tangent = tangent.normalized()
	# Vantage: 280 m up + 360 m back along the surface — clear of the +400 m cloud
	# base, ~450 m from the pad, a comfortable establishing shot of the town.
	var cam_world := ground + up * 280.0 + tangent * 360.0
	if mode_is_walk():
		player.mode = FlightPlayer.Mode.FLIGHT
	player.position = ps.to_local(cam_world)
	player.velocity = Vector3.ZERO
	player.look_at(ground, up)


func mode_is_walk() -> bool:
	return player.mode == FlightPlayer.Mode.WALK


func _on_planet_stats(active: int, pending: int, tris: int, lod_violations: int) -> void:
	var focused_planet : Planet = world.moon if _focus_moon else world.planet
	var alt := focused_planet.altitude_above_surface(player.global_position)
	hud_label.text = "Chunks %d (+%d pending)   Tris %s   2:1 violations %d   Altitude %.0f m   Mode %s" % [
		active, pending, _comma(tris), lod_violations, alt,
		"FLIGHT" if player.mode == FlightPlayer.Mode.FLIGHT else "WALK"
	]


func _on_mode_changed(_m: String) -> void:
	pass


func _comma(n: int) -> String:
	var s := str(n)
	var out := ""
	var c := 0
	for i in range(s.length() - 1, -1, -1):
		out = s[i] + out
		c += 1
		if c == 3 and i > 0 and s[i - 1].is_valid_int():
			out = "," + out
			c = 0
	return out
