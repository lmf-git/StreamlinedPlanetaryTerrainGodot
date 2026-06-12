class_name InteriorLayout
extends RefCounted

## Defines a modular interior layout consisting of multiple rooms
## Rooms are arranged on a 3D grid and can be connected by removing walls

## Array of room definitions in this layout
var rooms: Array[RoomDefinition] = []

## Base scale multiplier for all rooms (used by containers to scale up)
var scale_multiplier: float = 1.0

func _init(p_scale_multiplier: float = 1.0) -> void:
	scale_multiplier = p_scale_multiplier

## Add a room to the layout
func add_room(room: RoomDefinition) -> void:
	rooms.append(room)

## Get all rooms at a specific grid position
func get_room_at(grid_pos: Vector3i) -> RoomDefinition:
	for room in rooms:
		if room.grid_position == grid_pos:
			return room
	return null

## Automatically remove walls between adjacent rooms to create doorways
func auto_connect_rooms() -> void:
	for i in range(rooms.size()):
		var room_a = rooms[i]
		for j in range(i + 1, rooms.size()):
			var room_b = rooms[j]
			var diff = room_b.grid_position - room_a.grid_position

			# Check if rooms are adjacent on X axis (left/right)
			if diff == Vector3i(1, 0, 0):  # room_b is to the right of room_a
				room_a.has_right_wall = false
				room_b.has_left_wall = false
			elif diff == Vector3i(-1, 0, 0):  # room_b is to the left of room_a
				room_a.has_left_wall = false
				room_b.has_right_wall = false
			# Check if rooms are adjacent on Z axis (front/back)
			elif diff == Vector3i(0, 0, 1):  # room_b is in front of room_a
				room_a.has_front_wall = false
				room_b.has_back_wall = false
			elif diff == Vector3i(0, 0, -1):  # room_b is behind room_a
				room_a.has_back_wall = false
				room_b.has_front_wall = false
			# Check if rooms are adjacent on Y axis (floor/ceiling)
			elif diff == Vector3i(0, 1, 0):  # room_b is above room_a
				room_a.has_ceiling = false
				room_b.has_floor = false
			elif diff == Vector3i(0, -1, 0):  # room_b is below room_a
				room_a.has_floor = false
				room_b.has_ceiling = false

## Create a simple single-room layout (backwards compatible with original system)
static func create_single_room(size_scale: float = 3.0) -> InteriorLayout:
	var layout = InteriorLayout.new(size_scale)
	var room = RoomDefinition.new(
		Vector3i.ZERO,
		Vector3(6.0 * size_scale, 3.0 * size_scale, 10.0 * size_scale),
		false,  # No front wall (entrance)
		true    # Has back wall
	)
	layout.add_room(room)
	return layout

## Create a two-room layout (main room + back room)
static func create_two_room_layout(size_scale: float = 3.0) -> InteriorLayout:
	var layout = InteriorLayout.new(size_scale)

	# Front room (main entrance)
	var front_room = RoomDefinition.new(
		Vector3i(0, 0, 0),
		Vector3(6.0 * size_scale, 3.0 * size_scale, 10.0 * size_scale),
		false,  # No front wall (entrance)
		true    # Has back wall initially (will be removed by auto_connect)
	)
	layout.add_room(front_room)

	# Back room (connected to front)
	var back_room = RoomDefinition.new(
		Vector3i(0, 0, -1),  # One room back on Z axis
		Vector3(6.0 * size_scale, 3.0 * size_scale, 10.0 * size_scale),
		true,   # Has front wall initially (will be removed by auto_connect)
		true    # Has back wall
	)
	layout.add_room(back_room)

	# Auto-connect the rooms (removes walls between them)
	layout.auto_connect_rooms()

	return layout

## Create a corridor-style layout (3 rooms in a line)
static func create_corridor_layout(size_scale: float = 3.0) -> InteriorLayout:
	var layout = InteriorLayout.new(size_scale)

	# Front room (entrance)
	layout.add_room(RoomDefinition.new(
		Vector3i(0, 0, 0),
		Vector3(6.0 * size_scale, 3.0 * size_scale, 8.0 * size_scale),
		false, true
	))

	# Middle room
	layout.add_room(RoomDefinition.new(
		Vector3i(0, 0, -1),
		Vector3(6.0 * size_scale, 3.0 * size_scale, 8.0 * size_scale),
		true, true
	))

	# Back room
	layout.add_room(RoomDefinition.new(
		Vector3i(0, 0, -2),
		Vector3(6.0 * size_scale, 3.0 * size_scale, 8.0 * size_scale),
		true, true
	))

	layout.auto_connect_rooms()
	return layout

## Dispatch to the right factory based on an integer type index.
## type: 0=Single Room, 1=Two Rooms, 2=Corridor, 3=L-Shaped
static func create_from_type(type: int, size_scale: float = 3.0) -> InteriorLayout:
	match type:
		1: return create_two_room_layout(size_scale)
		2: return create_corridor_layout(size_scale)
		3: return create_l_shaped_layout(size_scale)
		_: return create_single_room(size_scale)


# ── Wave Function Collapse outposts ──────────────────────────────────────────
# Room-type modules collapsed over a 3×3 grid with adjacency constraints —
# the interior counterpart of town_wfc.gd's city blocks. Every outpost gets a
# unique but COHERENT floor plan: an entry hall, work/living rooms hanging off
# halls, storage tucked away from quarters, and walls auto-opened between
# adjacent rooms. Deterministic from the caller's seeded RNG (multiplayer
# peers regenerate identical interiors).

const RT_EMPTY    := 0   # no room (exterior)
const RT_HALL     := 1   # connector — compatible with everything
const RT_LAB      := 2   # workroom — never directly beside quarters
const RT_QUARTERS := 3   # living — never beside storage or labs
const RT_STORAGE  := 4   # depot — halls/labs only
const RT_ENTRY    := 5   # the entrance room (pre-seeded at the front)
const RT_COUNT    := 6

# compat[t] = bitmask of types allowed in a 4-neighbour (symmetric).
const RT_COMPAT : Array[int] = [
	(1 << RT_COUNT) - 1,                                                    # EMPTY
	(1 << RT_COUNT) - 1,                                                    # HALL
	(1 << RT_EMPTY) | (1 << RT_HALL) | (1 << RT_LAB) | (1 << RT_STORAGE) \
		| (1 << RT_ENTRY),                                                  # LAB
	(1 << RT_EMPTY) | (1 << RT_HALL) | (1 << RT_QUARTERS) | (1 << RT_ENTRY), # QUARTERS
	(1 << RT_EMPTY) | (1 << RT_HALL) | (1 << RT_LAB) | (1 << RT_STORAGE),   # STORAGE
	(1 << RT_EMPTY) | (1 << RT_HALL) | (1 << RT_LAB) | (1 << RT_QUARTERS),  # ENTRY
]
const RT_WEIGHTS : Array[float] = [1.0, 2.4, 1.5, 1.5, 1.2, 0.0]
# Type → [wall_color, floor_color] so room purpose reads at a glance.
const RT_COLORS := {
	RT_HALL:     [Color(0.78, 0.78, 0.80), Color(0.45, 0.45, 0.47)],
	RT_LAB:      [Color(0.70, 0.82, 0.84), Color(0.38, 0.48, 0.50)],
	RT_QUARTERS: [Color(0.84, 0.76, 0.62), Color(0.50, 0.42, 0.32)],
	RT_STORAGE:  [Color(0.62, 0.66, 0.54), Color(0.34, 0.36, 0.28)],
	RT_ENTRY:    [Color(0.80, 0.80, 0.74), Color(0.46, 0.46, 0.42)],
}


## Collapse a 3×3 outpost floor plan. The entry is pre-seeded at the front
## centre (grid z = 0, opening toward +Z); rooms unreachable from it after
## collapse are dropped so every generated room is walkable.
static func create_wfc_layout(rng: RandomNumberGenerator, size_scale: float = 1.0) -> InteriorLayout:
	var cells : Array[Vector2i] = []
	for x in range(-1, 2):
		for z in range(0, -3, -1):
			cells.append(Vector2i(x, z))
	var all_mask := (1 << RT_COUNT) - 1
	var domain : Dictionary = {}
	for c in cells:
		domain[c] = all_mask & ~(1 << RT_ENTRY)   # ENTRY only via the seed
	var result : Dictionary = {}

	# Seed the entrance, then propagate from it.
	var entry := Vector2i(0, 0)
	domain[entry] = 1 << RT_ENTRY
	result[entry] = RT_ENTRY
	var queue : Array = [entry]
	while not queue.is_empty():
		var cur : Vector2i = queue.pop_back()
		var allowed := 0
		var dm : int = domain[cur]
		for t in RT_COUNT:
			if dm & (1 << t):
				allowed |= RT_COMPAT[t]
		for off in [Vector2i(1, 0), Vector2i(-1, 0), Vector2i(0, 1), Vector2i(0, -1)]:
			var nb : Vector2i = cur + off
			if not domain.has(nb) or result.has(nb):
				continue
			var nd : int = domain[nb] & allowed
			if nd == 0:
				nd = 1 << RT_EMPTY
			if nd != domain[nb]:
				domain[nb] = nd
				queue.push_back(nb)

	# Collapse loop: lowest entropy → weighted pick → propagate.
	while result.size() < cells.size():
		var best : Vector2i
		var best_n := 99
		for c in cells:
			if result.has(c):
				continue
			var n := 0
			var m : int = domain[c]
			while m != 0:
				n += m & 1
				m >>= 1
			if n < best_n:
				best_n = n
				best = c
		var total := 0.0
		for t in RT_COUNT:
			if domain[best] & (1 << t):
				total += RT_WEIGHTS[t]
		var pick := RT_EMPTY
		if total > 0.0:
			var roll := rng.randf() * total
			for t in RT_COUNT:
				if domain[best] & (1 << t):
					roll -= RT_WEIGHTS[t]
					if roll <= 0.0:
						pick = t
						break
		domain[best] = 1 << pick
		result[best] = pick
		queue = [best]
		while not queue.is_empty():
			var cur2 : Vector2i = queue.pop_back()
			var allowed2 := 0
			var dm2 : int = domain[cur2]
			for t in RT_COUNT:
				if dm2 & (1 << t):
					allowed2 |= RT_COMPAT[t]
			for off in [Vector2i(1, 0), Vector2i(-1, 0), Vector2i(0, 1), Vector2i(0, -1)]:
				var nb2 : Vector2i = cur2 + off
				if not domain.has(nb2) or result.has(nb2):
					continue
				var nd2 : int = domain[nb2] & allowed2
				if nd2 == 0:
					nd2 = 1 << RT_EMPTY
				if nd2 != domain[nb2]:
					domain[nb2] = nd2
					queue.push_back(nb2)

	# Reachability: drop rooms not connected to the entry (walls only open
	# between adjacent rooms, so an isolated cluster would be sealed).
	var reach : Dictionary = { entry: true }
	var bfs : Array = [entry]
	while not bfs.is_empty():
		var cur3 : Vector2i = bfs.pop_back()
		for off in [Vector2i(1, 0), Vector2i(-1, 0), Vector2i(0, 1), Vector2i(0, -1)]:
			var nb3 : Vector2i = cur3 + off
			if result.has(nb3) and not reach.has(nb3) and result[nb3] != RT_EMPTY:
				reach[nb3] = true
				bfs.push_back(nb3)

	var layout := InteriorLayout.new(size_scale)
	var dims := Vector3(5.0 * size_scale, 3.0 * size_scale, 5.0 * size_scale)
	for c in cells:
		var t : int = result.get(c, RT_EMPTY)
		if t == RT_EMPTY or not reach.has(c):
			continue
		var room := RoomDefinition.new(
			Vector3i(c.x, 0, c.y), dims,
			t != RT_ENTRY,   # only the entry opens to the outside (+Z)
			true)
		var cols : Array = RT_COLORS.get(t, RT_COLORS[RT_HALL])
		room.wall_color = cols[0]
		room.floor_color = cols[1]
		layout.add_room(room)
	layout.auto_connect_rooms()
	return layout

## Create an L-shaped layout (2 rooms at right angle)
static func create_l_shaped_layout(size_scale: float = 3.0) -> InteriorLayout:
	var layout = InteriorLayout.new(size_scale)

	# Main room (entrance)
	layout.add_room(RoomDefinition.new(
		Vector3i(0, 0, 0),
		Vector3(6.0 * size_scale, 3.0 * size_scale, 10.0 * size_scale),
		false, true
	))

	# Side room (connected to right wall of main room)
	layout.add_room(RoomDefinition.new(
		Vector3i(1, 0, 0),
		Vector3(6.0 * size_scale, 3.0 * size_scale, 10.0 * size_scale),
		true, true
	))

	layout.auto_connect_rooms()
	return layout
