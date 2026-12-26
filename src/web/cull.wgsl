// Copies the instances of a run that are in view, and counts them for the draw call. See Gatherer in
// gather.zig, which does the same for instances that are not in a batch.

struct View {
    // Normals and distances, as in geometry.Plane.
    planes: array<vec4f, 6>,
}

struct Run {
    // Of the mesh: centre and radius.
    sphere: vec4f,
    first: u32,
    count: u32,
    index: u32,
}

// The arguments of drawIndexedIndirect.
struct Draw {
    indices: u32,
    instances: atomic<u32>,
    first_index: u32,
    base_vertex: u32,
    first_instance: u32,
}

// Packed in gather.zig: position, scale, rotation and colour.
const STRIDE = 10u;

@group(0) @binding(0) var<uniform> view: View;
@group(0) @binding(1) var<uniform> run: Run;
@group(0) @binding(2) var<storage, read> all: array<u32>;
@group(0) @binding(3) var<storage, read_write> visible: array<u32>;
@group(0) @binding(4) var<storage, read_write> draws: array<Draw>;

fn number(at: u32) -> f32 {
    return bitcast<f32>(all[at]);
}

@compute @workgroup_size(64)
fn cull(@builtin(global_invocation_id) id: vec3u) {
    if (id.x >= run.count) {
        return;
    }
    let here = (run.first + id.x) * STRIDE;
    let translation = vec3f(number(here), number(here + 1u), number(here + 2u));
    let scale = vec3f(number(here + 3u), number(here + 4u), number(here + 5u));
    let q = vec4f(unpack2x16snorm(all[here + 6u]), unpack2x16snorm(all[here + 7u]));
    let v = run.sphere.xyz * scale;
    let t = cross(q.xyz, v) * 2.0;
    let center = translation + v + t * q.w + cross(q.xyz, t);
    let size = abs(scale);
    // A little larger, for rounding.
    let radius = run.sphere.w * max(max(size.x, size.y), size.z) * 1.001 + length(v) * 0.001;
    for (var i = 0u; i < 6u; i++) {
        if (dot(view.planes[i].xyz, center) - view.planes[i].w < -radius) {
            return;
        }
    }
    let place = (run.first + atomicAdd(&draws[run.index].instances, 1u)) * STRIDE;
    for (var i = 0u; i < STRIDE; i++) {
        visible[place + i] = all[here + i];
    }
}
