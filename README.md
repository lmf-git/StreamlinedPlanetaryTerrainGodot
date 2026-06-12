# Streamlined Planetary Terrain — Godot 4.7

A multiplayer, destructible, LOD-streamed voxel planet in Godot 4.7 (Forward+)
with a Rust (GDExtension) transvoxel mesher. Built by studying and merging the
strongest parts of the `reference/` projects, then adding the missing pillars:
**multiplayer**, **destructible terrain**, and **destructible buildings**.

## Run it

Open the folder in Godot 4.7 and press F5 (the Rust dylib for macOS is
prebuilt in `rust/target/release/`; rebuild with `cd rust && cargo build
--release`).

The lobby offers **Play Solo**, **Host** (port 7000) and **Join \<ip\>**.
The world is deterministic from one seed, so multiplayer ships only the seed
plus events — a client regenerates the identical planet locally.

CLI: `--solo`, `--host`, `--join=<ip>`, `-- --smoke` (headless destructibility
self-test), `--mptest` (paired host/client sync test).

```
FLIGHT  WASD move · Space/Shift up/down · Q/E roll · LAlt boost · F → walk
WALK    WASD move · Space jump · O 1st/3rd person · Alt free-look
        1 rifle · 2 pistol · RMB aim · LMB fire
DESTROY X dig terrain · Z place terrain · T grenade · bullets damage buildings
WORLD   M planet/moon · G next town · C clouds · ` wireframe · V/B spawn plane/car
        E enter/exit vehicle · Esc release mouse
```

## Three-scale terrain architecture

The terrain pipeline is split by interaction distance (macro / meso / micro),
which is where the performance comes from:

- **Macro — spherical-space far field + sparse occupancy.** Beyond ~7 km the
  terrain is NOT voxels at all: `far_field.gd` runs a cube-sphere quadtree of
  curved heightfield patches — grid cells generated in spherical space (each
  cell a curved wedge), Newton-solved to the carved surface on the Rust
  worker pool with the destruction-edit overlay baked in, ~2 triangles per
  cell with skirts and a downward bias at the voxel handover ring. From orbit
  the planet is **6 patches** instead of thousands of marching-cubes chunks
  (`--nofar` is the A/B switch). Inside the near bubble, a surface-interval
  occupancy map (supersampled parallel bake, mip chain) culls octree nodes
  above the *local* ground; the lower bound stays global so caves keep
  meshing. Measured at spawn: 96 voxel chunks / 8k tris vs the reference's
  728 / 24.7k. `SURF_MAP_PAD` in planet.gd is the conservativeness knob.
- **Meso — cached polygonal meshes.** Chunks retired by LOD swaps or culling
  park their finished mesh (hidden, collision off) in an LRU (1500 entries)
  instead of being freed; revisiting a cell reattaches the mesh with zero
  re-meshing. The voxel field is only consulted for genuinely new cells — or
  cells invalidated by a destruction edit, which evicts the cached mesh.
  Meshes are standard `ArrayMesh`es, so all stock lighting/shadow/physics
  apply (the role dual contouring plays in other engines; transvoxel was kept
  because its LOD seams are crack-free, which DC stitching is not).
- **Micro — implicit SDF interaction layer.** Destruction ops land on the
  signed-distance field itself (smooth-sphere bumps with smoothstep falloff),
  so craters blend seamlessly into terrain, erosion channels and caves at
  every LOD. The store is a spatial hash of 64 m cells (copy-on-write per
  cell): mesh jobs snapshot only the cells overlapping their chunk, point
  queries touch ≤ 8 cells — cost stays flat no matter how many thousands of
  craters a long multiplayer session accumulates.

## What's here

- **Whole-planet LOD terrain** — octree streaming in the planet's local frame,
  crack-free LOD seams via Transvoxel transition cells, 2:1 balance enforced
  structurally, horizon + view-cone culling, occluder sphere, meshing on a
  shared Rust worker pool (one job queue per process, results drained in one
  FFI hop per frame).
- **Destructible terrain** — smooth-sphere SDF edits layered over the
  procedural density *inside the native mesher* (`rust/src/edits.rs`), so any
  chunk at any LOD, meshed at any time, sees the same carved ground. Edits are
  clamped (±24 m) so the octree's culling shell stays valid; affected chunks
  re-mesh (collision included) and the altitude/surface queries share the same
  field. Dig/place tools, grenade craters, explosion craters.
- **Cities & towns (placeholders) with destructible buildings** — settlements
  carved into the terrain by the Rust density (pads, road corridors), four
  layout archetypes, and **Wave Function Collapse** over each block grid
  (`town_wfc.gd`: PARK/HOUSE/MID/TOWER/WARE modules, height-class adjacency
  ≤ 1 step, zone-shaped weights) so towers cluster into cores that step down
  through mid-rise to houses with industry pooling at the fringe — coherent
  districts from local rules, ~9000 buildings planet-wide in ONE MultiMesh. The
  destructible layer (`building_registry.gd`) gives each building HP and a
  contiguous instance range; **collision is streamed** (only buildings within
  220 m of the camera have physics bodies, via a spatial hash); destruction
  zero-scales the instances and bursts pooled debris under planetary gravity.
- **Multiplayer** (`scripts/net/`) — ENet host/join; server-authoritative
  events (terrain edits, building destroys, explosions, vehicle spawns)
  broadcast reliably; player state at 12 Hz unreliable driving animated remote
  avatars (same 3-rig character); shared world clock (all celestial phases are
  pure functions of it); late-join catch-up packet = seed + edit blob +
  destroyed-building ids + live vehicles. All spatial payloads travel in the
  planet-LOCAL frame — world space differs per peer (floating origin, spin).
- **Clouds / oceans / rivers / atmosphere** — raymarched volumetric cloud deck
  with FPS-adaptive quality, tessellated ocean sphere (waves, Fresnel,
  underwater fog), rivers traced down baked erosion channels (widening
  downstream, with lakes), Rayleigh/Mie atmosphere, day/night + seasons from
  axial tilt, a cratered voxel moon.
- **Character** — FPS *and* third-person on spherical gravity; IK weapon
  aiming (two-bone arm IK, ADS, recoil); 3-rig physical animation
  (anim → physics bones → visual) so hits/ragdoll come from PhysX-style
  physical bones; rifle/pistol with RK4 ballistics (drag, wind, spin-frame
  integration).
- **Vehicles** — fixed-wing aircraft (lift/drag flight model, propeller,
  mountable with seat IK) and a car; both park kinematically frozen so the
  spinning planet carries them, and free bodies inherit the co-rotating
  frame velocity (`world.frame_velocity_at`) — at this scale the ground moves
  hundreds of m/s through world space.

## Architecture

```
rust/src/
  lib.rs        NativeTerrain GDExtension: job pool, edits API, settlement/
                river/erosion data exports, batched mesh marshalling
  density.rs    planet SDF: continents, ridges, caves, erosion, settlements
  edits.rs      destructible-terrain edit store (per-seed, copy-on-write)
  mesher.rs     marching cubes + transvoxel transitions (+ edit overlay)
  erosion.rs    droplet erosion bake (disk-cached), drainage → rivers
  scatter.rs    worker-side rock/foliage scatter + rock collision soup
scripts/
  planet/       octree streamer (planet.gd), chunks, density facade
  world/        world.gd (solar system, settlements, rivers, clock, events),
                building_registry.gd (destructible buildings)
  net/          network_manager.gd (autoload "Net"), remote_avatar.gd
  player/       flight/walk controller, IK aim, physx rigs, weapons, grenade
  vehicles/     aircraft.gd, car.gd
  interior/     enterable outpost interiors
shaders/        terrain, atmosphere, clouds, water, rivers, stars, scatter
main.gd         lobby → world bootstrap, HUD, smoke/MP self-tests
```

### How destructible terrain works

`Planet.apply_edit(world_pos, r, s)` → native `add_edit` stores the sphere in
a per-seed copy-on-write list → every live chunk whose sampling AABB (+2-voxel
halo, the same margin the Rust job snapshot uses) intersects the sphere gets
`request_rebuild()` → worker re-meshes with `density + Σ edits` → collision
shape refreshes with the mesh. Multiplayer: client request → server clamp +
broadcast → every peer applies the identical edit; the full edit blob (5
floats/edit) replays for late joiners.

### How destructible buildings work

World generation records each building's contiguous MultiMesh instance range.
Bullets hit a streamed per-building `StaticBody3D` (only near the camera) and
apply HP damage; explosions apply radius falloff damage through the spatial
hash. A kill routes through `Net` (server-ordered) and every peer zero-scales
the instances, drops the collider and bursts debris.

## Verification

`godot --headless . -- --smoke` exercises: terrain edit (density at the dig
point goes 0 → −6), edit-blob round trip, building area-destruction (~48
buildings down), destroyed-ids payload. `--host --mptest` + `--join --mptest`
run a paired sync test (peer count, replicated edit count, clock).
