// Turns the linear light of a finished scene into the picture. Mirrors finish.zig.

struct Finish {
    exposure: f32,
    tone_mapping: u32,
}

@group(0) @binding(0) var<uniform> settings: Finish;
@group(0) @binding(1) var image: texture_2d<f32>;

fn tone_map(c: vec3f) -> vec3f {
    if (settings.tone_mapping == 1u) {
        let start = 0.8 - 0.04;
        let low = min(c.x, min(c.y, c.z));
        let offset = select(0.04, low - 6.25 * low * low, low < 0.08);
        let color = c - offset;
        let peak = max(color.x, max(color.y, color.z));
        if (peak < start) {
            return color;
        }
        let d = 1.0 - start;
        let new_peak = 1.0 - d * d / (peak + d - start);
        let g = 1.0 - 1.0 / (0.15 * (peak - new_peak) + 1.0);
        return mix(color * (new_peak / peak), vec3f(new_peak), g);
    }
    if (settings.tone_mapping == 2u) {
        return (c * (2.51 * c + 0.03)) / (c * (2.43 * c + 0.59) + 0.14);
    }
    return c;
}

// One triangle that covers the view.
@vertex
fn cover(@builtin(vertex_index) i: u32) -> @builtin(position) vec4f {
    return vec4f(f32(i & 1u) * 4.0 - 1.0, f32(i >> 1u) * 4.0 - 1.0, 0.0, 1.0);
}

@fragment
fn finish(@builtin(position) position: vec4f) -> @location(0) vec4f {
    let light = textureLoad(image, vec2u(position.xy), 0).rgb;
    return vec4f(tone_map(light * settings.exposure), 1.0);
}
