// Destructible-terrain edit overlay — the MICRO-scale interaction layer.
//
// An Edit is a smooth spherical SDF bump added on top of the procedural
// density: strength < 0 digs (air), strength > 0 places ground. Because the
// op lands on the implicit field itself, destruction blends seamlessly into
// terrain, erosion channels and cave networks at every LOD.
//
// Storage is a SPATIAL HASH of cells (copy-on-write per cell), not a flat
// list, so cost stays O(local edits) forever:
//   * mesh jobs snapshot only the cells overlapping their chunk AABB,
//   * point queries (player altitude / surface snap) touch ≤ 8 cells,
//   * a long multiplayer session with thousands of craters costs the same
//     per chunk as a fresh world.
// Cells are 64 m; edit radius is capped at MAX_RADIUS (< cell size), so an
// edit can only ever reach the 3×3×3 cell neighbourhood around its centre —
// point queries use the 2×2×2 corner trick below.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, OnceLock};

#[derive(Clone, Copy)]
pub struct Edit {
    pub pos: [f32; 3],
    pub radius: f32,
    pub strength: f32,
}

/// Total edit contribution at one point is clamped to ±MAX_DELTA so stacked
/// digs/piles can't push the surface outside the octree's culling shell
/// (density_bounds is inflated by the same constant on the lib.rs side).
pub const MAX_DELTA: f32 = 24.0;
/// Edit support radius cap. MUST stay below CELL so the spatial hash's
/// 1-cell neighbourhood reach assumption holds.
pub const MAX_RADIUS: f32 = 16.0;
const CELL: f32 = 64.0;

#[derive(Default)]
struct EditSet {
    cells: HashMap<[i32; 3], Arc<Vec<Edit>>>,
    count: usize,
}

static STORE: OnceLock<Mutex<HashMap<i32, EditSet>>> = OnceLock::new();

fn store() -> &'static Mutex<HashMap<i32, EditSet>> {
    STORE.get_or_init(|| Mutex::new(HashMap::new()))
}

#[inline]
fn cell_of(p: [f32; 3]) -> [i32; 3] {
    [
        (p[0] / CELL).floor() as i32,
        (p[1] / CELL).floor() as i32,
        (p[2] / CELL).floor() as i32,
    ]
}

fn add_locked(set: &mut EditSet, pos: [f32; 3], radius: f32, strength: f32) {
    let e = Edit {
        pos,
        radius: radius.clamp(0.01, MAX_RADIUS),
        strength,
    };
    let cell = cell_of(pos);
    let list = set.cells.entry(cell).or_insert_with(|| Arc::new(Vec::new()));
    // Copy-on-write: snapshots held by queued jobs stay valid.
    let mut new_list: Vec<Edit> = (**list).clone();
    new_list.push(e);
    *list = Arc::new(new_list);
    set.count += 1;
}

pub fn add(seed: i32, pos: [f32; 3], radius: f32, strength: f32) {
    let mut map = store().lock().unwrap();
    add_locked(map.entry(seed).or_default(), pos, radius, strength);
}

/// Bulk append (late-join sync payload).
pub fn add_many(seed: i32, batch: &[Edit]) {
    if batch.is_empty() {
        return;
    }
    let mut map = store().lock().unwrap();
    let set = map.entry(seed).or_default();
    for e in batch {
        add_locked(set, e.pos, e.radius, e.strength);
    }
}

pub fn clear(seed: i32) {
    store().lock().unwrap().remove(&seed);
}

pub fn count(seed: i32) -> usize {
    store()
        .lock()
        .unwrap()
        .get(&seed)
        .map(|s| s.count)
        .unwrap_or(0)
}

/// Every edit for this planet, flattened (for the late-join blob).
pub fn all(seed: i32) -> Vec<Edit> {
    let map = store().lock().unwrap();
    let mut out = Vec::new();
    if let Some(set) = map.get(&seed) {
        for list in set.cells.values() {
            out.extend_from_slice(list);
        }
    }
    out
}

/// Edits whose support sphere can intersect the AABB [lo, hi] — the per-chunk
/// subset a mesh job snapshots at submit time. Iterates whichever is smaller:
/// the AABB's cell span (near chunks) or the set's non-empty cells (coarse
/// chunks whose span would cover thousands of cells).
pub fn in_aabb(seed: i32, lo: [f32; 3], hi: [f32; 3]) -> Vec<Edit> {
    let map = store().lock().unwrap();
    let Some(set) = map.get(&seed) else {
        return Vec::new();
    };
    if set.cells.is_empty() {
        return Vec::new();
    }
    // Inflate by the worst-case reach so centre-in-neighbour-cell edits are kept.
    let lo_i = cell_of([lo[0] - MAX_RADIUS, lo[1] - MAX_RADIUS, lo[2] - MAX_RADIUS]);
    let hi_i = cell_of([hi[0] + MAX_RADIUS, hi[1] + MAX_RADIUS, hi[2] + MAX_RADIUS]);
    let span = (hi_i[0] - lo_i[0] + 1) as i64
        * (hi_i[1] - lo_i[1] + 1) as i64
        * (hi_i[2] - lo_i[2] + 1) as i64;

    let mut out = Vec::new();
    let mut take = |list: &Arc<Vec<Edit>>| {
        for e in list.iter() {
            let mut d2 = 0.0f32;
            for a in 0..3 {
                let c = e.pos[a].clamp(lo[a], hi[a]);
                let d = e.pos[a] - c;
                d2 += d * d;
            }
            if d2 <= e.radius * e.radius {
                out.push(*e);
            }
        }
    };
    if span <= set.cells.len() as i64 {
        for cz in lo_i[2]..=hi_i[2] {
            for cy in lo_i[1]..=hi_i[1] {
                for cx in lo_i[0]..=hi_i[0] {
                    if let Some(list) = set.cells.get(&[cx, cy, cz]) {
                        take(list);
                    }
                }
            }
        }
    } else {
        for list in set.cells.values() {
            take(list);
        }
    }
    out
}

/// Summed (clamped) edit contribution at a single world point, via the
/// spatial hash. Since edit radius < CELL, only the 2×2×2 cells around the
/// point's MAX_RADIUS-neighbourhood corners can contain a reaching edit.
pub fn apply_at(seed: i32, x: f32, y: f32, z: f32) -> f32 {
    let map = store().lock().unwrap();
    let Some(set) = map.get(&seed) else {
        return 0.0;
    };
    if set.cells.is_empty() {
        return 0.0;
    }
    let lo = cell_of([x - MAX_RADIUS, y - MAX_RADIUS, z - MAX_RADIUS]);
    let hi = cell_of([x + MAX_RADIUS, y + MAX_RADIUS, z + MAX_RADIUS]);
    let mut acc = 0.0f32;
    for cz in lo[2]..=hi[2] {
        for cy in lo[1]..=hi[1] {
            for cx in lo[0]..=hi[0] {
                if let Some(list) = set.cells.get(&[cx, cy, cz]) {
                    acc += apply_unclamped(list, x, y, z);
                }
            }
        }
    }
    acc.clamp(-MAX_DELTA, MAX_DELTA)
}

/// Summed (clamped) edit contribution at a world-space point from a job's
/// pre-filtered snapshot (the mesher hot loop). Smoothstep falloff keeps the
/// carved surface round and the gradient (normals) continuous.
#[inline]
pub fn apply(edits: &[Edit], x: f32, y: f32, z: f32) -> f32 {
    if edits.is_empty() {
        return 0.0;
    }
    apply_unclamped(edits, x, y, z).clamp(-MAX_DELTA, MAX_DELTA)
}

#[inline]
fn apply_unclamped(edits: &[Edit], x: f32, y: f32, z: f32) -> f32 {
    let mut acc = 0.0f32;
    for e in edits {
        let dx = x - e.pos[0];
        let dy = y - e.pos[1];
        let dz = z - e.pos[2];
        let d2 = dx * dx + dy * dy + dz * dz;
        let r2 = e.radius * e.radius;
        if d2 < r2 {
            let t = 1.0 - (d2 / r2).sqrt();
            acc += e.strength * (t * t * (3.0 - 2.0 * t));
        }
    }
    acc
}
