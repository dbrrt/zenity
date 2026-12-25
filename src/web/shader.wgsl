// Matches Uniforms in gpu.zig.
struct Frame {
    view_proj: mat4x4f,
    ambient: vec4f,
    to_light: vec4f,
    light: vec4f,
}

@group(0) @binding(0) var<uniform> frame: Frame;

// Matches MaterialUniforms in gpu.zig.
struct Material {
    emissive: vec3f,
    // Which textures are set; the others are blank.
    textures: u32,
    shading: u32,
    opacity: f32,
    // Negative if alpha has no effect, and zero to blend.
    alpha_cutoff: f32,
}
const COLOR_TEXTURE = 1u;
const EMISSIVE_TEXTURE = 2u;
const UNLIT = 1u;

@group(1) @binding(0) var<uniform> material: Material;
@group(1) @binding(1) var color_sampler: sampler;
@group(1) @binding(2) var color_texture: texture_2d<f32>;
@group(1) @binding(3) var emissive_sampler: sampler;
@group(1) @binding(4) var emissive_texture: texture_2d<f32>;

struct VertexIn {
    @location(0) position: vec3f,
    @location(1) normal: vec3f,
    @location(6) uv: vec2f,
    @location(7) color: vec4f,
    // Per instance.
    @location(2) translation: vec3f,
    @location(3) rotation: vec4f,
    @location(4) scale: vec3f,
    @location(5) tint: vec3f,
}

struct VertexOut {
    @builtin(position) position: vec4f,
    @location(0) normal: vec3f,
    @location(1) color: vec4f,
    @location(2) uv: vec2f,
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
    out.color = in.color * vec4f(in.tint, 1.0);
    out.uv = in.uv;
    return out;
}

@fragment
fn fragment(in: VertexOut, @builtin(front_facing) front: bool) -> @location(0) vec4f {
    var color = in.color.rgb;
    var alpha = material.opacity * in.color.a;
    if ((material.textures & COLOR_TEXTURE) != 0u) {
        let texel = textureSample(color_texture, color_sampler, in.uv);
        color *= texel.rgb;
        alpha *= texel.a;
    }
    var emissive = material.emissive;
    if ((material.textures & EMISSIVE_TEXTURE) != 0u) {
        emissive *= textureSample(emissive_texture, emissive_sampler, in.uv).rgb;
    }
    // After every texture has been read, because that needs all neighbouring pixels.
    if (alpha < material.alpha_cutoff) {
        discard;
    }
    if (material.alpha_cutoff != 0.0) {
        alpha = 1.0;
    }
    if (material.shading == UNLIT) {
        return vec4f(color + emissive, alpha);
    }
    let normal = in.normal / max(length(in.normal), 1e-30) * select(-1.0, 1.0, front);
    let amount = max(0.0, dot(normal, frame.to_light.xyz));
    return vec4f(color * (frame.ambient.xyz + frame.light.xyz * amount) + emissive, alpha);
}
