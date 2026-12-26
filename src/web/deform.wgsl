// Bends a mesh as skinning.deform and morphing.deform do, straight into its vertex buffer.

// Vertices are nine numbers: position, normal, texture coordinates and colour. The last three are
// already in place.
const STRIDE = 9u;

struct Settings {
    vertices: u32,
    shapes: u32,
    has_skin: u32,
}

@group(0) @binding(0) var<uniform> settings: Settings;
@group(0) @binding(1) var<storage, read> rest: array<f32>;
// Two joints in each of the first two numbers, then their four shares.
@group(0) @binding(2) var<storage, read> influences: array<u32>;
// For each shape, the change in position and normal of each vertex.
@group(0) @binding(3) var<storage, read> shapes: array<f32>;
// The share of each shape, four to a vector up to the next joint, and then the joints.
@group(0) @binding(4) var<storage, read> shares: array<vec4f>;
@group(0) @binding(5) var<storage, read_write> out: array<f32>;

fn column(joint: u32, i: u32) -> vec4f {
    return shares[(settings.shapes + 3u) / 4u + joint * 4u + i];
}

@compute @workgroup_size(64)
fn deform(@builtin(global_invocation_id) id: vec3u) {
    let v = id.x;
    if (v >= settings.vertices) {
        return;
    }
    let at = v * STRIDE;
    var position = vec3f(rest[at], rest[at + 1u], rest[at + 2u]);
    var normal = vec3f(rest[at + 3u], rest[at + 4u], rest[at + 5u]);
    for (var i = 0u; i < settings.shapes; i++) {
        let share = shares[i / 4u][i % 4u];
        let d = (i * settings.vertices + v) * 6u;
        position += vec3f(shapes[d], shapes[d + 1u], shapes[d + 2u]) * share;
        normal += vec3f(shapes[d + 3u], shapes[d + 4u], shapes[d + 5u]) * share;
    }
    if (settings.has_skin != 0u) {
        var m = mat4x4f();
        for (var i = 0u; i < 4u; i++) {
            let joint = (influences[v * 6u + i / 2u] >> (16u * (i % 2u))) & 0xffffu;
            let share = bitcast<f32>(influences[v * 6u + 2u + i]);
            if (share != 0.0) {
                m += mat4x4f(column(joint, 0u), column(joint, 1u), column(joint, 2u), column(joint, 3u)) * share;
            }
        }
        position = (m * vec4f(position, 1.0)).xyz;
        normal = (m * vec4f(normal, 0.0)).xyz;
    }
    normal /= max(length(normal), 1e-30);
    out[at] = position.x;
    out[at + 1u] = position.y;
    out[at + 2u] = position.z;
    out[at + 3u] = normal.x;
    out[at + 4u] = normal.y;
    out[at + 5u] = normal.z;
}
