class_name TownWFC
extends RefCounted

## Wave Function Collapse over a settlement's BLOCK grid (Stålberg-style
## modular generation, adapted from triangle islands to city blocks).
##
## Each city block is a cell; the modules are district block types. Instead
## of every block independently rolling its archetype from a radial zone
## factor (the old way — which produced salt-and-pepper districts), the WFC
## loop collapses the lowest-entropy block to a weighted random module and
## PROPAGATES adjacency constraints, so towers cluster into a core that steps
## down through mid-rise into houses, warehouses pool at the fringe away from
## the towers, and parks can sit anywhere — coherent neighbourhoods emerge
## from local rules.
##
## Modules and adjacency (symmetric, enforced by bitmask propagation):
##   PARK   — open block; compatible with everything (the relaxer).
##   HOUSE  — low-rise;   beside PARK/HOUSE/MID/WARE (never under a tower).
##   MID    — mid-rise;   beside anything except... nothing — it's the bridge.
##   TOWER  — high-rise;  beside PARK/MID/TOWER only (height steps ≤ 1 class).
##   WARE   — industrial; beside PARK/HOUSE/MID/WARE (kept off the skyline).
##
## Module WEIGHTS come from the settlement's zone factor (0 = core, 1 =
## fringe) so the macro district shape survives; WFC adds the local coherence.
## Deterministic: driven entirely by the caller's seeded RNG.

const PARK  := 0
const HOUSE := 1
const MID   := 2
const TOWER := 3
const WARE  := 4
const COUNT := 5
const ALL_MASK := (1 << COUNT) - 1

# compat[m] = bitmask of modules allowed in a 4-neighbour of m.
const COMPAT : Array[int] = [
	ALL_MASK,                                                # PARK
	(1 << PARK) | (1 << HOUSE) | (1 << MID) | (1 << WARE),   # HOUSE
	ALL_MASK,                                                # MID (the bridge)
	(1 << PARK) | (1 << MID) | (1 << TOWER),                 # TOWER
	(1 << PARK) | (1 << HOUSE) | (1 << MID) | (1 << WARE),   # WARE
]


## Collapse the given block coordinates. `zone_of.call(c) -> float` is the
## 0..1 district factor for a cell; returns { Vector2i → module int }.
static func collapse(cells: Array, zone_of: Callable, rng: RandomNumberGenerator) -> Dictionary:
	var domain : Dictionary = {}   # Vector2i → bitmask
	var zone : Dictionary = {}     # Vector2i → zt (cached; zone_of can be pricey)
	for c in cells:
		domain[c] = ALL_MASK
		zone[c] = clampf(zone_of.call(c), 0.0, 1.0)

	var result : Dictionary = {}
	var remaining : int = cells.size()
	while remaining > 0:
		# Lowest-entropy uncollapsed cell (fewest remaining options).
		var best : Vector2i
		var best_n := 99
		for c in domain.keys():
			if result.has(c):
				continue
			var n := _popcount(domain[c])
			if n < best_n:
				best_n = n
				best = c
				if n == 1:
					break
		# Collapse: weighted choice among the remaining options.
		var m := _pick(domain[best], zone[best], rng)
		domain[best] = 1 << m
		result[best] = m
		remaining -= 1
		# Propagate: neighbours may only keep modules compatible with SOME
		# remaining option of each changed cell (BFS until stable).
		var queue : Array = [best]
		while not queue.is_empty():
			var cur : Vector2i = queue.pop_back()
			var allowed := 0
			var dm : int = domain[cur]
			for mi in COUNT:
				if dm & (1 << mi):
					allowed |= COMPAT[mi]
			for off in [Vector2i(1, 0), Vector2i(-1, 0), Vector2i(0, 1), Vector2i(0, -1)]:
				var nb : Vector2i = cur + off
				if not domain.has(nb) or result.has(nb):
					continue
				var nd : int = domain[nb] & allowed
				if nd == 0:
					nd = 1 << PARK   # contradiction → relax to open ground
				if nd != domain[nb]:
					domain[nb] = nd
					queue.push_back(nb)
	return result


static func _popcount(mask: int) -> int:
	var n := 0
	var m := mask
	while m != 0:
		n += m & 1
		m >>= 1
	return n


# Zone-shaped weights: core favours towers, the ring houses, the fringe
# industry; parks are a steady seasoning everywhere.
static func _pick(mask: int, zt: float, rng: RandomNumberGenerator) -> int:
	var w := PackedFloat32Array([0.0, 0.0, 0.0, 0.0, 0.0])
	if zt < 0.32:
		w[TOWER] = 6.0; w[MID] = 3.0; w[HOUSE] = 0.4; w[PARK] = 0.6; w[WARE] = 0.05
	elif zt < 0.68:
		w[HOUSE] = 4.0; w[MID] = 2.6; w[PARK] = 0.8; w[TOWER] = 0.25; w[WARE] = 0.5
	else:
		w[WARE] = 4.0; w[HOUSE] = 1.4; w[PARK] = 1.0; w[MID] = 0.3; w[TOWER] = 0.0
	var total := 0.0
	for mi in COUNT:
		if mask & (1 << mi):
			total += w[mi]
	if total <= 0.0:
		# Nothing weighted survived the constraints — take any allowed module.
		for mi in COUNT:
			if mask & (1 << mi):
				return mi
		return PARK
	var roll := rng.randf() * total
	for mi in COUNT:
		if mask & (1 << mi):
			roll -= w[mi]
			if roll <= 0.0:
				return mi
	return PARK
