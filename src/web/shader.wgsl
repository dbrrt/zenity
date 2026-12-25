// Matches Uniforms in gpu.zig.
struct Frame {
    view_proj: mat4x4f,
    ambient: vec4f,
    to_light: vec4f,
    light: vec4f,
}

@group(0) @binding(0) var<uniform> frame: Frame;

struct VertexIn {
    @location(0) position: vec3f,
    @location(1) normal: vec3f,
    // Per instance.
    @location(2) translation: vec3f,
    @location(3) rotation: vec4f,
    @location(4) scale: vec3f,
    @location(5) color: vec3f,
}

struct VertexOut {
    @builtin(position) position: vec4f,
    @location(0) normal: vec3f,
    @location(1) @interpolate(flat) color: vec3f,
}

fn rotate(q: vec4f, v: vec3f) -> vec3f {
    let t = cross(q.xyz, v) * (2.0 / dot(q, q));
    return v + t * q.w + cross(q.xyz, t);
}

@vertex
fn vertex(in: VertexIn) -> VertexOut {
    // Cofactors of the scale rather than its inverse, so flattened objects work.
    let largest = max(max(abs(in.scale.x), abs(in.scale.y)), abs(in.scale.z));
    let s = in.scale / max(largest, 1e-30);
    let mirror = select(1.0, -1.0, s.x * s.y * s.z < 0.0);
    let normal = rotate(in.rotation, in.normal * s.yzx * s.zxy * mirror);

    var out: VertexOut;
    out.position = frame.view_proj * vec4f(rotate(in.rotation, in.position * in.scale) + in.translation, 1.0);
    out.normal = normal / max(length(normal), 1e-30);
    out.color = in.color;
    return out;
}

@fragment
fn fragment(in: VertexOut) -> @location(0) vec4f {
    let normal = in.normal / max(length(in.normal), 1e-30);
    let amount = max(0.0, dot(normal, frame.to_light.xyz));
    return vec4f(in.color * (frame.ambient.xyz + frame.light.xyz * amount), 1.0);
}
