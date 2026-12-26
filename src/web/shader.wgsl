// Matches Uniforms in gpu.zig.
struct Frame {
    view_proj: mat4x4f,
    // The camera's position, or the direction to it if w is 0.
    eye: vec4f,
    position: vec3f,
    fog_density: f32,
    fog_color: vec4f,
    // Camera.rays in scene.zig.
    ray_right: vec3f,
    sky_intensity: f32,
    ray_up: vec3f,
    sky_sin: f32,
    ray_forward: vec3f,
    sky_cos: f32,
    ambient: vec4f,
    ambient_ground: vec4f,
    to_light: vec4f,
    light: vec4f,
    // How many of the first shadows belong to it, from the smallest to the largest.
    light_shadows: u32,
    sky_lights: u32,
    area_light_count: u32,
    glow_count: u32,
    viewport: vec2f,
    grid_scale: f32,
    grid_offset: f32,
    harmonics: array<vec4f, 9>,
    fog_shape: vec4f,
    background: vec4f,
    probe_origin: vec4f,
    probe_spacing: vec4f,
    probe_inverse: vec4f,
    probe_counts: vec4u,
    glowing: array<vec4u, 4>,
    shadows: array<Shadow, 20>,
    area_lights: array<AreaLight, 8>,
}

struct AreaLight {
    corners: array<vec4f, 4>,
    color: vec4f,
}

// max_light in finish.zig.
const MAX_LIGHT = 65000.0;

struct Shadow {
    matrix: mat4x4f,
    texel: f32,
    softness: f32,
    spread: f32,
    reach: f32,
}

struct PointLight {
    position: vec3f,
    inverse_range: f32,
    color: vec3f,
    cone_scale: f32,
    cone_direction: vec3f,
    cone_offset: f32,
    // Negative without a shadow.
    shadow: i32,
    // Negative without a picture.
    picture: i32,
    radius: f32,
    glow: f32,
    picture_right: vec3f,
    picture_up: vec3f,
}

@group(0) @binding(0) var<uniform> frame: Frame;
@group(0) @binding(1) var shadow_maps: texture_depth_2d_array;
@group(0) @binding(2) var environment_sampler: sampler;
@group(0) @binding(3) var environment: texture_2d<f32>;
@group(0) @binding(4) var picture_sampler_0: sampler;
@group(0) @binding(5) var picture_0: texture_2d<f32>;
@group(0) @binding(6) var picture_sampler_1: sampler;
@group(0) @binding(7) var picture_1: texture_2d<f32>;
@group(0) @binding(8) var picture_sampler_2: sampler;
@group(0) @binding(9) var picture_2: texture_2d<f32>;
@group(0) @binding(10) var picture_sampler_3: sampler;
@group(0) @binding(11) var picture_3: texture_2d<f32>;
@group(0) @binding(12) var<storage, read> point_lights: array<PointLight>;
// See LightGrid.zig.
@group(0) @binding(13) var<storage, read> light_grid: array<u32>;
// Nine for each probe.
@group(0) @binding(14) var<storage, read> probes: array<vec4f>;
// While drawing a shadow, the light's view.
@group(0) @binding(0) var<uniform> shadow: Shadow;

// Matches MaterialUniforms in gpu.zig.
struct Material {
    emissive: vec3f,
    // Which textures are set; the others are blank.
    textures: u32,
    shading: u32,
    opacity: f32,
    // Negative if alpha has no effect, and zero to blend.
    alpha_cutoff: f32,
    metallic: f32,
    roughness: f32,
    normal_scale: f32,
    // Zero for smooth light.
    bands: f32,
    occlusion_strength: f32,
    // Reflectance if it is not metal: straight on, and at grazing angles.
    reflectance: vec3f,
    grazing: f32,
}
const COLOR_TEXTURE = 1u;
const EMISSIVE_TEXTURE = 2u;
const METALLIC_ROUGHNESS_TEXTURE = 4u;
const NORMAL_TEXTURE = 8u;
const OCCLUSION_TEXTURE = 16u;
const UNLIT = 1u;
const PHYSICAL = 2u;

// What a pipeline has to deal with, so that simple scenes do not pay for the rest. Matches Traits in
// gpu.zig. Above all, GPUs can skip hidden pixels early only in shaders without 'discard'.
override TEXTURES = 31u;
override SHADING = 0u;
override CUTOUT = true;
override ADDS = false;
override FOG = true;
override SKY_LIGHTS = true;
override SUN_SHADOW = true;
override POINT_LIGHTS = true;
override POINT_SHADOWS = true;
override WIDE_LIGHTS = true;
override AREA_LIGHTS = true;
override LIGHT_PICTURES = true;
override GLOW = true;
override PROBES = true;

@group(1) @binding(0) var<uniform> material: Material;
@group(1) @binding(1) var color_sampler: sampler;
@group(1) @binding(2) var color_texture: texture_2d<f32>;
@group(1) @binding(3) var emissive_sampler: sampler;
@group(1) @binding(4) var emissive_texture: texture_2d<f32>;
@group(1) @binding(5) var metallic_roughness_sampler: sampler;
@group(1) @binding(6) var metallic_roughness_texture: texture_2d<f32>;
@group(1) @binding(7) var normal_sampler: sampler;
@group(1) @binding(8) var normal_texture: texture_2d<f32>;
@group(1) @binding(9) var occlusion_sampler: sampler;
@group(1) @binding(10) var occlusion_texture: texture_2d<f32>;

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
    @location(3) world: vec3f,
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
    out.world = rotate(in.rotation, in.position * in.scale) + in.translation;
    out.position = frame.view_proj * vec4f(out.world, 1.0);
    out.normal = normal / max(length(normal), 1e-30);
    out.color = in.color * vec4f(in.tint, 1.0);
    out.uv = in.uv;
    return out;
}

// See Brdf in shading.zig for what these mean.
struct Brdf {
    diffuse: vec3f,
    specular: vec3f,
    grazing: f32,
    physical: bool,
    a: f32,
    roughness: f32,
    normal: vec3f,
    to_eye: vec3f,
    n_dot_v: f32,
}

fn make_brdf(color: vec3f, metallic: f32, roughness_in: f32, normal: vec3f, to_eye: vec3f) -> Brdf {
    let physical = SHADING == PHYSICAL;
    let roughness = max(roughness_in, 0.045);
    var b: Brdf;
    b.diffuse = select(color, color * (1.0 - metallic), physical);
    b.specular = select(vec3f(0.0), mix(material.reflectance, color, metallic), physical);
    b.grazing = mix(material.grazing, 1.0, metallic);
    b.physical = physical;
    b.a = roughness * roughness;
    b.roughness = roughness;
    b.normal = normal;
    b.to_eye = to_eye;
    b.n_dot_v = max(abs(dot(normal, to_eye)), 1e-4);
    return b;
}

fn scatter(b: Brdf, light: f32) -> vec3f {
    if (material.bands > 0.0) {
        let x = light * material.bands;
        return b.diffuse * ((floor(x) + min(1.0, fract(x) * 20.0)) / material.bands);
    }
    return b.diffuse * light;
}

fn fresnel_at(b: Brdf, cos: f32) -> vec3f {
    return mix(b.specular, vec3f(b.grazing), pow(1.0 - cos, 5.0));
}

fn reflect_light(b: Brdf, l: vec3f) -> vec3f {
    let n_dot_l = dot(b.normal, l);
    if (n_dot_l <= 0.0) {
        return vec3f(0.0);
    }
    if (!b.physical) {
        return scatter(b, n_dot_l);
    }
    let h = normalize(l + b.to_eye);
    let n_dot_h = saturate(dot(b.normal, h));
    let v_dot_h = saturate(dot(b.to_eye, h));
    let a2 = b.a * b.a;
    let d = (n_dot_h * a2 - n_dot_h) * n_dot_h + 1.0;
    let distribution = a2 / (d * d);
    let visibility = 0.5 / (n_dot_l * sqrt(b.n_dot_v * b.n_dot_v * (1.0 - a2) + a2) +
        b.n_dot_v * sqrt(n_dot_l * n_dot_l * (1.0 - a2) + a2));
    let fresnel = fresnel_at(b, v_dot_h);
    return (b.diffuse * (1.0 - fresnel) + fresnel * distribution * visibility) * n_dot_l;
}

fn ambient_specular(b: Brdf) -> vec3f {
    let r = b.roughness * vec4f(-1.0, -0.0275, -0.572, 0.022) + vec4f(1.0, 0.0425, 1.04, -0.04);
    let a004 = min(r.x * r.x, exp2(-9.28 * b.n_dot_v)) * r.x + r.y;
    return b.specular * (-1.04 * a004 + r.z) + b.grazing * (1.04 * a004 + r.w);
}

// See LightGrid.zig.
const GRID = vec3f(16.0, 8.0, 16.0);
const CELLS = 2048u;

fn light_cell(world: vec3f) -> u32 {
    let c = frame.view_proj * vec4f(world, 1.0);
    let w = max(c.w, 1e-30);
    let depth = select(c.z * GRID.z, log2(w) * frame.grid_scale + frame.grid_offset, frame.eye.w == 1.0);
    let place = vec3f((c.x / w * 0.5 + 0.5) * GRID.x, (0.5 - c.y / w * 0.5) * GRID.y, depth);
    let cell = vec3u(clamp(place, vec3f(0.0), GRID - 1.0));
    return (cell.z * 8u + cell.y) * 16u + cell.x;
}

// See Cone.tint in scene.zig.
fn light_picture(l: PointLight, d: vec3f) -> vec3f {
    let ahead = max(dot(d, l.cone_direction), 1e-6);
    let uv = vec2f(0.5 + dot(d, l.picture_right) / ahead, 0.5 - dot(d, l.picture_up) / ahead);
    switch l.picture {
        case 0: { return textureSampleLevel(picture_0, picture_sampler_0, uv, 0.0).rgb; }
        case 1: { return textureSampleLevel(picture_1, picture_sampler_1, uv, 0.0).rgb; }
        case 2: { return textureSampleLevel(picture_2, picture_sampler_2, uv, 0.0).rgb; }
        case 3: { return textureSampleLevel(picture_3, picture_sampler_3, uv, 0.0).rgb; }
        default: { return vec3f(1.0); }
    }
}

// See area.zig for these.
struct Polygon {
    points: array<vec3f, 6>,
    len: u32,
}

fn clip(in: Polygon, normal: vec3f) -> Polygon {
    var given = in;
    var out: Polygon;
    for (var i = 0u; i < given.len; i++) {
        let a = given.points[i];
        let b = given.points[select(i + 1u, 0u, i + 1u == given.len)];
        let da = dot(a, normal);
        let db = dot(b, normal);
        if (da > 0.0) {
            out.points[out.len] = a;
            out.len++;
        }
        if ((da > 0.0) != (db > 0.0) && out.len < 6u) {
            out.points[out.len] = mix(a, b, da / (da - db));
            out.len++;
        }
    }
    return out;
}

fn cosine_share(in: Polygon, axis: vec3f) -> f32 {
    var p = in;
    var sum = 0.0;
    for (var i = 0u; i < p.len; i++) {
        let a = p.points[i] / max(length(p.points[i]), 1e-30);
        let next = p.points[select(i + 1u, 0u, i + 1u == p.len)];
        let b = next / max(length(next), 1e-30);
        let c = cross(a, b);
        let s = length(c);
        sum += dot(c, axis) * select(1.0, atan2(s, dot(a, b)) / max(s, 1e-30), s > 1e-4);
    }
    return min(1.0, abs(sum) / 6.283185307);
}

fn reflect_area(b: Brdf, position: vec3f, index: u32) -> vec3f {
    var rectangle: Polygon;
    rectangle.len = 4u;
    for (var i = 0u; i < 4u; i++) {
        rectangle.points[i] = frame.area_lights[index].corners[i].xyz - position;
    }
    let color = frame.area_lights[index].color.rgb;
    let to_center = (rectangle.points[0] + rectangle.points[2]) * 0.5;
    let facing = cross(rectangle.points[1] - rectangle.points[0], rectangle.points[3] - rectangle.points[0]);
    if (dot(facing, to_center) >= 0.0) {
        return vec3f(0.0);
    }
    var seen = clip(rectangle, b.normal);
    if (seen.len == 0u) {
        return vec3f(0.0);
    }
    let scattered = scatter(b, cosine_share(seen, b.normal));
    if (!b.physical) {
        return scattered * color;
    }
    let mirrored = b.normal * (2.0 * dot(b.normal, b.to_eye)) - b.to_eye;
    let smooth_part = 1.0 - b.a;
    let axis = normalize(mix(b.normal, mirrored, smooth_part * (sqrt(smooth_part) + b.a)));
    let narrow = (1.0 + b.a) / (2.0 * b.a);
    for (var i = 0u; i < seen.len; i++) {
        let p = seen.points[i];
        seen.points[i] = p * narrow + axis * (dot(p, axis) * (1.0 - narrow));
    }
    let highlight = cosine_share(clip(seen, axis), axis);
    let fresnel = fresnel_at(b, saturate(dot(b.to_eye, normalize(b.to_eye + normalize(to_center)))));
    return (scattered * (1.0 - fresnel) + ambient_specular(b) * highlight) * color;
}

// See bendNormal and alongUv in shading.zig. Neighbouring pixels stand in for the corners.
fn bend_normal(normal: vec3f, world: vec3f, uv: vec2f) -> vec3f {
    let texel = textureSample(normal_texture, normal_sampler, uv).xyz * 2.0 - 1.0;
    let p1 = dpdx(world);
    let p2 = dpdy(world);
    let uv1 = dpdx(uv);
    let uv2 = dpdy(uv);
    let turn = sign(uv1.x * uv2.y - uv2.x * uv1.y);
    let along_u = (p1 * uv2.y - p2 * uv1.y) * turn;
    let along_v = (p2 * uv1.x - p1 * uv2.x) * turn;
    let flat_u = along_u - normal * dot(normal, along_u);
    let size = length(flat_u);
    if (size <= 1e-6 * length(along_u) || turn == 0.0) {
        return normal;
    }
    let right = flat_u / size;
    let across = cross(normal, right);
    let up = select(across, -across, dot(across, along_v) > 0.0);
    let bent = right * texel.x * material.normal_scale + up * texel.y * material.normal_scale + normal * texel.z;
    return bent / max(length(bent), 1e-6);
}

// See fog.zig for these.
fn thickness(y: f32) -> f32 {
    return exp(min(20.0, frame.fog_shape.x * (frame.fog_shape.y - y)));
}

fn clarity(point: vec3f) -> f32 {
    let t = frame.fog_shape.x * (point.y - frame.position.y);
    var mean = thickness(0.5 * (point.y + frame.position.y));
    if (abs(t) >= 0.01) {
        mean = (thickness(frame.position.y) - thickness(point.y)) / t;
    }
    let x = distance(point, frame.position) * frame.fog_density * max(0.0, mean);
    return exp(-x * x);
}

fn within_cone(axis: vec3f, cos: f32, o: vec3f, d: vec3f, start: f32, end: f32) -> vec2f {
    let da = dot(d, axis);
    let oa = dot(o, axis);
    let a = da * da - cos * cos;
    let b = da * oa - dot(d, o) * cos * cos;
    let c = oa * oa - dot(o, o) * cos * cos;
    let root = sqrt(max(0.0, b * b - a * c));
    let divisor = select(a, select(1e-6, -1e-6, a < 0.0), abs(a) < 1e-6);
    let x = clamp((-b - root) / divisor, start, end);
    let y = clamp((-b + root) / divisor, start, end);
    var cuts = array<f32, 4>(start, min(x, y), max(x, y), end);
    var out = vec2f(end, start);
    for (var i = 0u; i < 3u; i++) {
        let v = o + d * (0.5 * (cuts[i] + cuts[i + 1u]));
        if (cuts[i] < cuts[i + 1u] && dot(v, axis) > cos * length(v)) {
            out = vec2f(min(out.x, cuts[i]), max(out.y, cuts[i + 1u]));
        }
    }
    return out;
}

fn glow_of(l: PointLight, d: vec3f, distance: f32) -> vec3f {
    let o = frame.position - l.position;
    let middle = -dot(o, d);
    let h = max(max(0.01, l.radius), sqrt(max(0.0, dot(o, o) - middle * middle)));
    if (h * l.inverse_range >= 1.0) {
        return vec3f(0.0);
    }
    var part = vec2f(0.0, distance);
    let fade = l.inverse_range * l.inverse_range;
    if (fade > 0.0) {
        let half = sqrt(1.0 / fade - h * h);
        part = vec2f(max(0.0, middle - half), min(distance, middle + half));
    }
    let has_cone = l.cone_scale != 0.0;
    if (has_cone) {
        part = within_cone(l.cone_direction, -l.cone_offset / l.cone_scale, o, d, part.x, part.y);
    }
    if (!(part.x < part.y)) {
        return vec3f(0.0);
    }
    let first = atan((part.x - middle) / h);
    let last = atan((part.y - middle) / h);
    var sum = vec3f((last - first) / h - (part.y - part.x) * fade);
    if (has_cone) {
        sum = vec3f(0.0);
        let step = (last - first) / 16.0;
        for (var i = 0u; i < 16u; i++) {
            let v = o + d * (middle + h * tan(first + step * (f32(i) + 0.5)));
            let towards = v / max(length(v), 1e-30);
            let cone = saturate(dot(l.cone_direction, towards) * l.cone_scale + l.cone_offset);
            var color = vec3f(cone * cone);
            if (LIGHT_PICTURES) {
                color *= light_picture(l, towards);
            }
            sum += color * max(0.0, 1.0 - dot(v, v) * fade);
        }
        sum *= step / h;
    }
    let place = frame.position + d * clamp(middle, part.x, part.y);
    return sum * l.color * max(0.0, l.glow * frame.fog_density * thickness(l.position.y) * clarity(place));
}

fn glow(d: vec3f, distance: f32) -> vec3f {
    var sum = vec3f(0.0);
    for (var i = 0u; i < frame.glow_count; i++) {
        sum += glow_of(point_lights[frame.glowing[i / 4u][i % 4u]], d, distance);
    }
    return sum;
}

fn finish(color: vec3f, alpha: f32, world: vec3f) -> vec4f {
    var out = color;
    if (FOG) {
        out = mix(select(frame.fog_color.rgb, vec3f(0.0), ADDS), color, clarity(world));
        if (GLOW && !ADDS) {
            let way = world - frame.position;
            out += glow(way / max(length(way), 1e-30), length(way));
        }
    }
    return vec4f(min(out, vec3f(MAX_LIGHT)), alpha);
}

// See Map in shadows.zig.
fn shadow_at(index: u32, pixel: vec2f) -> f32 {
    let size = f32(textureDimensions(shadow_maps).x);
    if (!(all(pixel >= vec2f(0.0)) && all(pixel < vec2f(size)))) {
        return 1.0;
    }
    return textureLoad(shadow_maps, vec2u(pixel), index, 0);
}

fn shadow_compare(index: u32, pixel: vec2f, depth: f32) -> f32 {
    return select(0.0, 1.0, depth <= shadow_at(index, pixel));
}

fn shadow_change(index: u32, c: vec4f, d: vec3f) -> vec3f {
    let e = frame.shadows[index].matrix * vec4f(d, 0.0);
    return vec3f(e.x * c.w - c.x * e.w, c.y * e.w - e.y * c.w, e.z * c.w - c.z * e.w);
}

fn shadow_slope(index: u32, c: vec4f, face: vec3f) -> vec2f {
    let t = normalize(cross(face, select(vec3f(0.0, 1.0, 0.0), vec3f(1.0, 0.0, 0.0), abs(face.x) < 0.6)));
    let a = shadow_change(index, c, t);
    let b = shadow_change(index, c, cross(face, t));
    let det = a.x * b.y - b.x * a.y;
    if (!(abs(det) > 1e-4 * length(a.xy) * length(b.xy))) {
        return vec2f(0.0);
    }
    let half_size = 0.5 * f32(textureDimensions(shadow_maps).x);
    return vec2f(a.z * b.y - b.z * a.y, b.z * a.x - a.z * b.x) / (det * half_size);
}

const TAPS = 32u;

fn tap_distance(i: u32) -> f32 {
    return sqrt((f32(i) + 0.5) / f32(TAPS));
}

fn next_tap(d: vec2f) -> vec2f {
    const COS = -0.73736888;
    const SIN = 0.67549029;
    return vec2f(d.x * COS - d.y * SIN, d.x * SIN + d.y * COS);
}

fn wide_visibility(index: u32, p: vec2f, depth: f32, along: vec2f) -> f32 {
    let s = frame.shadows[index];
    let search = min(s.reach, s.spread * depth);
    let most = max(search, s.softness) + 1.0;
    if (!(all(p > vec2f(-most)) && all(p < vec2f(f32(textureDimensions(shadow_maps).x) + most)))) {
        return 1.0;
    }
    var gap = 0.0;
    var hits = 0.0;
    var direction = vec2f(1.0, 0.0);
    for (var i = 0u; i < TAPS; i++) {
        let share = tap_distance(i) * tap_distance(i);
        let from_here = share * share * search;
        let pixel = floor(p + direction * from_here);
        let stored = shadow_at(index, pixel);
        if (stored < min(1.0, depth + dot(along, pixel + 0.5 - p)) && s.spread * (depth - stored) >= from_here) {
            gap += depth - stored;
            hits += 1.0;
        }
        direction = next_tap(direction);
    }
    let r = max(s.softness, min(s.reach, s.spread * gap / max(hits, 1.0)));
    var sum = 0.0;
    direction = vec2f(1.0, 0.0);
    for (var i = 0u; i < TAPS; i++) {
        let t = p + direction * (tap_distance(i) * r) - 0.5;
        let corner = floor(t);
        let f = t - corner;
        for (var j = 0u; j < 4u; j++) {
            let n = vec2f(f32(j & 1u), f32(j >> 1u));
            let share = mix(1.0 - f, f, n);
            let pixel = corner + n;
            sum += share.x * share.y * shadow_compare(index, pixel, min(1.0, depth + dot(along, pixel + 0.5 - p)));
        }
        direction = next_tap(direction);
    }
    return sum / f32(TAPS);
}

// See faceOf in shadows.zig.
fn face_of(d: vec3f) -> u32 {
    let a = abs(d);
    if (a.x >= a.y && a.x >= a.z) {
        return select(1u, 0u, d.x >= 0.0);
    }
    if (a.y >= a.z) {
        return select(3u, 2u, d.y >= 0.0);
    }
    return select(5u, 4u, d.z >= 0.0);
}

fn shadow_visibility(index: u32, position: vec3f, normal: vec3f, face: vec3f) -> f32 {
    let s = frame.shadows[index];
    let w = (s.matrix * vec4f(position, 1.0)).w;
    let c = s.matrix * vec4f(position + normal * ((1.5 + s.softness) * s.texel * w), 1.0);
    if (c.w <= 0.0) {
        return 1.0;
    }
    let size = f32(textureDimensions(shadow_maps).x);
    let p = vec2f(c.x / c.w * 0.5 + 0.5, 0.5 - c.y / c.w * 0.5) * size;
    let depth = c.z / c.w;
    if (depth > 1.0) {
        return 1.0;
    }
    if (WIDE_LIGHTS) {
        if (s.spread > 0.0) {
            return wide_visibility(index, p, depth, shadow_slope(index, c, face));
        }
    }
    let r = s.softness;
    if (r == 0.0) {
        return shadow_compare(index, floor(p), depth);
    }
    // See Map.visibility for why this comes before the loops.
    if (!(all(p > vec2f(-r)) && all(p < vec2f(size + r)))) {
        return 1.0;
    }
    var sum = 0.0;
    for (var y = floor(p.y - r); y < p.y + r; y += 1.0) {
        for (var x = floor(p.x - r); x < p.x + r; x += 1.0) {
            let covered = min(vec2f(x, y) + 1.0, p + r) - max(vec2f(x, y), p - r);
            sum += covered.x * covered.y * shadow_compare(index, vec2f(x, y), depth);
        }
    }
    return sum / (4.0 * r * r);
}

// See lightVisibility in shadows.zig.
fn light_visibility(position: vec3f, normal: vec3f, face: vec3f) -> f32 {
    var i = 0u;
    for (; i + 1u < frame.light_shadows; i++) {
        let c = abs((frame.shadows[i].matrix * vec4f(position, 1.0)).xy);
        let border = 2.0 * (2.5 + 2.0 * frame.shadows[i].softness + frame.shadows[i].reach) / f32(textureDimensions(shadow_maps).x);
        if (max(c.x, c.y) < 1.0 - border) {
            break;
        }
    }
    return shadow_visibility(i, position, normal, face);
}

// See shading.zig.
fn turn(d: vec3f) -> vec3f {
    return vec3f(d.x * frame.sky_cos - d.z * frame.sky_sin, d.y, d.x * frame.sky_sin + d.z * frame.sky_cos);
}

// See Environment.irradiance.
fn irradiance(n: vec3f) -> vec3f {
    let h = &frame.harmonics;
    let sum = (*h)[0] + (*h)[1] * n.y + (*h)[2] * n.z + (*h)[3] * n.x + (*h)[4] * n.x * n.y + (*h)[5] * n.y * n.z +
        (*h)[6] * (3.0 * n.z * n.z - 1.0) + (*h)[7] * n.x * n.z + (*h)[8] * (n.x * n.x - n.y * n.y);
    return max(sum.xyz, vec3f(0.0));
}

// See Probes.at. In w it is 0 if no probe near the place counts.
fn probe_light(place: vec3f, n: vec3f) -> vec4f {
    let relative = place - frame.probe_origin.xyz;
    let last = vec3f(frame.probe_counts.xyz - 1u);
    let x = clamp(relative * frame.probe_inverse.xyz, vec3f(0.0), last);
    let base = floor(min(x, max(vec3f(0.0), last - 1.0)));
    let part = x - base;
    var sum = vec3f(0.0);
    var total = 0.0;
    for (var corner = 0u; corner < 8u; corner++) {
        let next = vec3f(vec3u(corner, corner >> 1u, corner >> 2u) & vec3u(1u));
        let shares = mix(1.0 - part, part, next);
        var weight = shares.x * shares.y * shares.z;
        if (weight == 0.0) {
            continue;
        }
        let cell = base + next;
        let c = vec3u(cell);
        let first = ((c.z * frame.probe_counts.y + c.y) * frame.probe_counts.x + c.x) * 9u;
        let way = cell * frame.probe_spacing.xyz - relative;
        let front = 0.5 + 0.5 * dot(way / max(length(way), 1e-30), n);
        weight *= probes[first].w * (front * front + 0.05);
        sum += weight * (probes[first].xyz + probes[first + 1u].xyz * n.y + probes[first + 2u].xyz * n.z +
            probes[first + 3u].xyz * n.x + probes[first + 4u].xyz * n.x * n.y + probes[first + 5u].xyz * n.y * n.z +
            probes[first + 6u].xyz * (3.0 * n.z * n.z - 1.0) + probes[first + 7u].xyz * n.x * n.z +
            probes[first + 8u].xyz * (n.x * n.x - n.y * n.y));
        total += weight;
    }
    if (total <= 1e-6) {
        return vec4f(0.0);
    }
    return vec4f(max(sum / total, vec3f(0.0)), 1.0);
}

fn ambient_light(position: vec3f, normal: vec3f) -> vec3f {
    if (PROBES) {
        let light = probe_light(position, normal);
        if (light.w > 0.0) {
            return light.rgb;
        }
    }
    return even_light(normal);
}

fn even_light(normal: vec3f) -> vec3f {
    if (SKY_LIGHTS) {
        return irradiance(turn(normal)) * frame.sky_intensity;
    }
    return mix(frame.ambient_ground.xyz, frame.ambient.xyz, normal.y * 0.5 + 0.5);
}

// See Environment.directionToUv.
fn environment_uv(d: vec3f) -> vec2f {
    let t = turn(d);
    return vec2f(atan2(t.x, -t.z) / 6.283185307 + 0.5, acos(clamp(t.y, -1.0, 1.0)) / 3.141592654);
}

// See shading.zig.
fn mirrored(b: Brdf, ambient: vec3f) -> vec3f {
    if (!SKY_LIGHTS) {
        return ambient;
    }
    let uv = environment_uv(normalize(reflect(-b.to_eye, b.normal)));
    let lod = b.roughness * f32(textureNumLevels(environment) - 1u);
    var seen = textureSampleLevel(environment, environment_sampler, uv, lod).rgb * frame.sky_intensity;
    if (PROBES) {
        let weights = vec3f(0.2126, 0.7152, 0.0722);
        seen *= min(1.0, dot(ambient, weights) / max(1e-6, dot(even_light(b.normal), weights)));
    }
    return seen;
}

struct SkyOut {
    @builtin(position) position: vec4f,
    @location(0) direction: vec3f,
}

// One triangle that covers the view, at the greatest depth.
@vertex
fn sky_vertex(@builtin(vertex_index) i: u32) -> SkyOut {
    let p = vec2f(f32(i & 1u) * 4.0 - 1.0, f32(i >> 1u) * 4.0 - 1.0);
    var out: SkyOut;
    out.position = vec4f(p, 1.0, 1.0);
    out.direction = frame.ray_right * p.x + frame.ray_up * p.y + frame.ray_forward;
    return out;
}

@fragment
fn sky_fragment(in: SkyOut) -> @location(0) vec4f {
    let uv = environment_uv(normalize(in.direction));
    var color = textureSampleLevel(environment, environment_sampler, uv, 0.0).rgb * frame.sky_intensity + frame.background.rgb;
    if (GLOW) {
        color += glow(normalize(in.direction), 1e6);
    }
    return vec4f(min(color, vec3f(MAX_LIGHT)), 1.0);
}

struct LineIn {
    @location(0) start: vec3f,
    @location(1) end: vec3f,
    @location(2) color: vec3f,
    @location(3) width: f32,
}

struct LineOut {
    @builtin(position) position: vec4f,
    @location(0) color: vec3f,
    @location(1) world: vec3f,
}

struct RectIn {
    @location(0) low: vec2f,
    @location(1) high: vec2f,
    @location(2) uv_low: vec2f,
    @location(3) uv_high: vec2f,
    @location(4) color: vec4f,
    @location(5) clip: vec4f,
    @location(6) radius: f32,
}

struct RectOut {
    @builtin(position) position: vec4f,
    @location(0) @interpolate(flat, either) area: vec4f,
    @location(1) @interpolate(flat, either) uv: vec4f,
    @location(2) @interpolate(flat, either) color: vec4f,
    @location(3) @interpolate(flat, either) clip: vec4f,
    @location(4) @interpolate(flat, either) radius: f32,
}

// A rectangle over the picture. See overlay.zig.
@vertex
fn rect_vertex(in: RectIn, @builtin(vertex_index) index: u32) -> RectOut {
    var corners = array<vec2f, 6>(vec2f(0.0, 0.0), vec2f(1.0, 0.0), vec2f(0.0, 1.0), vec2f(0.0, 1.0), vec2f(1.0, 0.0), vec2f(1.0, 1.0));
    // One pixel larger, for edges that cover pixels in part.
    let place = mix(in.low - 1.0, in.high + 1.0, corners[index]) / frame.viewport * 2.0 - 1.0;
    let empty = any(in.high <= in.low);
    return RectOut(vec4f(place.x, -place.y, 0.0, select(1.0, 0.0, empty)), vec4f(in.low, in.high), vec4f(in.uv_low, in.uv_high), in.color, in.clip, in.radius);
}

@fragment
fn rect_fragment(in: RectOut) -> @location(0) vec4f {
    let p = in.position.xy;
    if (any(p < in.clip.xy) || any(p >= in.clip.zw)) {
        discard;
    }
    let size = in.area.zw - in.area.xy;
    let half = size / 2.0;
    let radius = min(in.radius, min(half.x, half.y));
    let q = abs(p - in.area.xy - half) - half + radius;
    let coverage = clamp(0.5 - (length(max(q, vec2f(0.0))) + min(max(q.x, q.y), 0.0) - radius), 0.0, 1.0);
    let uv = mix(in.uv.xy, in.uv.zw, clamp((p - in.area.xy) / size, vec2f(0.0), vec2f(1.0)));
    let color = in.color * textureSampleLevel(color_texture, color_sampler, uv, 0.0);
    return vec4f(min(color.rgb, vec3f(1.0)), min(color.a * coverage, 1.0));
}

// See drawLine in raster.zig.
@vertex
fn line_vertex(in: LineIn, @builtin(vertex_index) index: u32) -> LineOut {
    var corners = array<u32, 6>(0u, 1u, 2u, 2u, 1u, 3u);
    let corner = corners[index];
    var world = array<vec3f, 2>(in.start, in.end);
    var ends: array<vec4f, 2>;
    for (var k = 0u; k < 2u; k++) {
        world[k] += (frame.eye.xyz - world[k] * frame.eye.w) * 0.002;
        ends[k] = frame.view_proj * vec4f(world[k], 1.0);
    }
    var out: LineOut;
    out.color = in.color;
    let near = vec2f(ends[0].z, ends[1].z);
    if (near.x < 0.0 && near.y < 0.0) {
        out.position = vec4f(0.0, 0.0, -1.0, 1.0);
        return out;
    }
    if (near.x < 0.0) {
        let t = near.y / (near.y - near.x);
        ends[0] = mix(ends[1], ends[0], t);
        world[0] = mix(world[1], world[0], t);
    } else if (near.y < 0.0) {
        let t = near.x / (near.x - near.y);
        ends[1] = mix(ends[0], ends[1], t);
        world[1] = mix(world[0], world[1], t);
    }
    let half = frame.viewport / 2.0;
    let across = (ends[1].xy / ends[1].w - ends[0].xy / ends[0].w) * half;
    let size = length(across);
    var along = vec2f(in.width / 2.0, 0.0);
    if (size > 1e-4) {
        along = across * (in.width / 2.0 / size);
    }
    let end = select(1.0, -1.0, corner < 2u);
    let side = select(1.0, -1.0, corner % 2u == 0u);
    out.position = ends[corner / 2u];
    out.world = world[corner / 2u];
    let offset = along * end + vec2f(-along.y, along.x) * side;
    out.position += vec4f(offset / half * out.position.w, 0.0, 0.0);
    return out;
}

@fragment
fn line_fragment(in: LineOut) -> @location(0) vec4f {
    return finish(in.color, 1.0, in.world);
}

struct ShadowOut {
    @builtin(position) position: vec4f,
    @location(0) alpha: f32,
    @location(1) uv: vec2f,
}

@vertex
fn shadow_vertex(in: VertexIn) -> ShadowOut {
    var out: ShadowOut;
    let world = rotate(in.rotation, in.position * in.scale) + in.translation;
    out.position = shadow.matrix * vec4f(world, 1.0);
    out.alpha = in.color.a * material.opacity;
    out.uv = in.uv;
    return out;
}

// Only for cutouts; other materials need nothing but their depth.
@fragment
fn shadow_fragment(in: ShadowOut) {
    var alpha = in.alpha;
    if ((material.textures & COLOR_TEXTURE) != 0u) {
        alpha *= textureSample(color_texture, color_sampler, in.uv).a;
    }
    if (alpha < material.alpha_cutoff) {
        discard;
    }
}

@fragment
fn fragment(in: VertexOut, @builtin(front_facing) front: bool) -> @location(0) vec4f {
    var color = in.color.rgb;
    var alpha = material.opacity * in.color.a;
    if ((TEXTURES & COLOR_TEXTURE) != 0u) {
        let texel = textureSample(color_texture, color_sampler, in.uv);
        color *= texel.rgb;
        alpha *= texel.a;
    }
    var emissive = material.emissive;
    if ((TEXTURES & EMISSIVE_TEXTURE) != 0u) {
        emissive *= textureSample(emissive_texture, emissive_sampler, in.uv).rgb;
    }
    var metallic = material.metallic;
    var roughness = material.roughness;
    if ((TEXTURES & METALLIC_ROUGHNESS_TEXTURE) != 0u) {
        let texel = textureSample(metallic_roughness_texture, metallic_roughness_sampler, in.uv);
        roughness *= texel.g;
        metallic *= texel.b;
    }
    var normal = in.normal / max(length(in.normal), 1e-30);
    if ((TEXTURES & NORMAL_TEXTURE) != 0u) {
        normal = bend_normal(normal, in.world, in.uv);
    }
    var open = 1.0;
    if ((TEXTURES & OCCLUSION_TEXTURE) != 0u) {
        open = mix(1.0, textureSample(occlusion_texture, occlusion_sampler, in.uv).r, material.occlusion_strength);
    }
    var face = vec3f(0.0, 1.0, 0.0);
    if (WIDE_LIGHTS) {
        // Scaled first, because the square of a small step is too small.
        let across = dpdx(in.world);
        let down = dpdy(in.world);
        let d = cross(across / max(length(across), 1e-30), down / max(length(down), 1e-30));
        face = d / max(length(d), 1e-30);
    }
    // After every texture has been read, because that needs all neighbouring pixels.
    if (CUTOUT) {
        if (alpha < material.alpha_cutoff) {
            discard;
        }
    }
    if (material.alpha_cutoff != 0.0) {
        alpha = 1.0;
    }
    if (SHADING == UNLIT) {
        return finish(color + emissive, alpha, in.world);
    }
    normal *= select(-1.0, 1.0, front);
    let to_eye = normalize(frame.eye.xyz - in.world * frame.eye.w);
    let brdf = make_brdf(color, metallic, roughness, normal, to_eye);
    let ambient = ambient_light(in.world, normal);
    var light = brdf.diffuse * ambient;
    if (SHADING == PHYSICAL) {
        light += ambient_specular(brdf) * mirrored(brdf, ambient);
    }
    light *= open;
    var lit = 1.0;
    if (SUN_SHADOW) {
        lit = light_visibility(in.world, normal, face);
    }
    light += reflect_light(brdf, frame.to_light.xyz) * frame.light.xyz * lit;
    var everywhere = 0u;
    var here = 0u;
    var found = 0u;
    if (POINT_LIGHTS) {
        let cell = light_cell(in.world);
        everywhere = light_grid[0] - (CELLS + 1u);
        here = light_grid[cell];
        found = everywhere + light_grid[cell + 1u] - here;
    }
    for (var i = 0u; i < found; i++) {
        let l = point_lights[light_grid[select(here + i - everywhere, CELLS + 1u + i, i < everywhere)]];
        let offset = l.position - in.world;
        let d2 = max(dot(offset, offset), 1e-4);
        let part = d2 * l.inverse_range * l.inverse_range;
        let window = saturate(1.0 - part * part);
        if (window == 0.0) {
            continue;
        }
        let to_light = offset / max(length(offset), 1e-30);
        var visible = 1.0;
        if (POINT_SHADOWS) {
            if (l.shadow >= 0) {
                // Without a cone there are six views.
                let side = select(0u, face_of(in.world - l.position), l.cone_scale == 0.0);
                visible = shadow_visibility(u32(l.shadow) + side, in.world, normal, face);
            }
        }
        let cone = saturate(dot(l.cone_direction, -to_light) * l.cone_scale + l.cone_offset);
        var color = l.color;
        if (LIGHT_PICTURES) {
            color *= light_picture(l, -to_light);
        }
        light += reflect_light(brdf, to_light) * color * (window / d2 * cone * cone * visible);
    }
    for (var i = 0u; AREA_LIGHTS && i < frame.area_light_count; i++) {
        light += reflect_area(brdf, in.world, i);
    }
    return finish(light + emissive, alpha, in.world);
}
