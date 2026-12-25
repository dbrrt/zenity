// Turns the linear light of a finished scene into the picture. Mirrors finish.zig.

struct Finish {
    exposure: f32,
    tone_mapping: u32,
    bloom: f32,
    saturation: f32,
    tint: vec3f,
    contrast: f32,
    vignette: f32,
}

@group(0) @binding(0) var<uniform> settings: Finish;
@group(0) @binding(1) var image: texture_2d<f32>;
// The next smaller image of the glow.
@group(0) @binding(2) var smaller: texture_2d<f32>;
@group(0) @binding(3) var edge_sampler: sampler;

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

fn around(t: texture_2d<f32>, uv: vec2f, distance: f32) -> vec3f {
    let d = distance / vec2f(textureDimensions(t));
    return (textureSampleLevel(t, edge_sampler, uv - d, 0.0).rgb +
        textureSampleLevel(t, edge_sampler, uv + vec2f(d.x, -d.y), 0.0).rgb +
        textureSampleLevel(t, edge_sampler, uv + vec2f(-d.x, d.y), 0.0).rgb +
        textureSampleLevel(t, edge_sampler, uv + d, 0.0).rgb) * 0.25;
}

// To half the size of `image`, rounded down.
@fragment
fn shrink(@builtin(position) position: vec4f) -> @location(0) vec4f {
    let size = max(textureDimensions(image) / 2u, vec2u(1u));
    return vec4f(around(image, position.xy / vec2f(size), 1.0), 1.0);
}

// Adds the glow of the smaller sizes.
@fragment
fn grow(@builtin(position) position: vec4f) -> @location(0) vec4f {
    let own = textureLoad(image, vec2u(position.xy), 0).rgb;
    let uv = position.xy / vec2f(textureDimensions(image));
    return vec4f(mix(own, around(smaller, uv, 0.5), 0.7), 1.0);
}

@fragment
fn finish(@builtin(position) position: vec4f) -> @location(0) vec4f {
    let uv = position.xy / vec2f(textureDimensions(image));
    var light = textureLoad(image, vec2u(position.xy), 0).rgb;
    if (settings.bloom > 0.0) {
        light = mix(light, around(smaller, uv, 0.5), settings.bloom);
    }
    let outwards = 2.0 * dot(uv - 0.5, uv - 0.5);
    let shown = tone_map(light * settings.tint * (settings.exposure * (1.0 - settings.vignette * outwards)));
    let grey = dot(shown, vec3f(0.2126, 0.7152, 0.0722));
    let graded = max(mix(vec3f(grey), shown, settings.saturation), vec3f(0.0));
    if (settings.contrast == 1.0) {
        return vec4f(graded, 1.0);
    }
    return vec4f(0.18 * pow(graded / 0.18, vec3f(settings.contrast)), 1.0);
}
