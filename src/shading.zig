//! What colour a point on a surface has. shader.wgsl does the same on the GPU; `zig build
//! web-check` compares the two.

const std = @import("std");
const math = @import("math.zig");
const Vec3 = math.Vec3;
const scene_mod = @import("scene.zig");
const Material = scene_mod.Material;
const Texture = @import("Texture.zig");
const shadows = @import("shadows.zig");
const area = @import("area.zig");
const fogs = @import("fog.zig");
const LightGrid = @import("LightGrid.zig");

/// A point on a surface, interpolated from the corners of its triangle.
pub const Surface = extern struct {
    position: Vec3,
    normal: Vec3,
    uv: [2]f32,
    color: math.Vec4,
};

/// How texture coordinates lie on the screen and on the surface.
pub const Footprint = struct {
    /// How they change from one pixel to the next, across and down.
    ddx: [2]f32,
    ddy: [2]f32,
    /// The directions in space in which U and V grow. Zero if there is none.
    along_u: Vec3 = .zero,
    along_v: Vec3 = .zero,
    /// At a right angle to the triangle, on either side. Only for shadows of lights with a size.
    face: Vec3 = .zero,
};

/// The directions for a triangle with these corners.
pub fn alongUv(p: [3]Vec3, uv: [3][2]f32) [2]Vec3 {
    const p1 = p[1].sub(p[0]);
    const p2 = p[2].sub(p[0]);
    const du1, const dv1 = .{ uv[1][0] - uv[0][0], uv[1][1] - uv[0][1] };
    const du2, const dv2 = .{ uv[2][0] - uv[0][0], uv[2][1] - uv[0][1] };
    const sign: f32 = std.math.sign(du1 * dv2 - du2 * dv1);
    return .{
        p1.scale(dv2).sub(p2.scale(dv1)).normalize().scale(sign),
        p2.scale(du1).sub(p1.scale(du2)).normalize().scale(sign),
    };
}

/// The normal that a normal map gives a surface whose own is `normal`.
pub fn bendNormal(material: Material, normal: Vec3, s: Surface, footprint: Footprint) Vec3 {
    const t = material.normal_texture orelse return normal;
    const flat = footprint.along_u.sub(normal.scale(normal.dot(footprint.along_u)));
    if (flat.maxAbs() < 1e-6) return normal;
    const right = flat.normalize();
    // V points down in the image, so up is against it.
    const across = normal.cross(right);
    const up = if (across.dot(footprint.along_v) > 0) across.negate() else across;
    const texel = sample(t.*, s, footprint);
    const x = (texel.x * 2 - 1) * material.normal_scale;
    const y = (texel.y * 2 - 1) * material.normal_scale;
    const z = texel.z * 2 - 1;
    const bent = right.scale(x).add(up.scale(y)).add(normal.scale(z));
    return if (bent.maxAbs() < 1e-6) normal else bent.normalize();
}

/// The parts of a scene that shading needs, prepared once per image.
pub const Lighting = struct {
    /// The camera's position with `w` 1. Without perspective, the direction to it with `w` 0.
    eye: math.Vec4,
    ambient: Vec3,
    ambient_ground: Vec3,
    surroundings: ?scene_mod.Surroundings,
    probes: ?*const @import("Probes.zig"),
    /// Points towards the light.
    to_light: Vec3,
    light: Vec3,
    point_lights: []const scene_mod.PointLight,
    area_lights: []const scene_mod.AreaLight,
    /// The first `light_shadows` belong to `light`.
    shadows: []const shadows.Map,
    light_shadows: usize,
    shadow_of_point_light: []const ?u8,
    grid: *const LightGrid,
    position: Vec3,
    fog: ?scene_mod.Fog,
    glowing: scene_mod.Scene.Glowing,

    pub fn init(scene: scene_mod.Scene, list: *const shadows.List, maps: []const shadows.Map, grid: *const LightGrid) Lighting {
        const light: scene_mod.DirectionalLight = scene.light orelse .{ .direction = .zero, .color = .zero };
        return .{
            .eye = scene.camera.eye(),
            .ambient = scene.ambient,
            .surroundings = scene.surroundings,
            .probes = scene.probes,
            .ambient_ground = scene.ambient_ground orelse scene.ambient,
            .to_light = light.direction.normalize().scale(-1),
            .light = light.color,
            .point_lights = scene.point_lights,
            .area_lights = scene.area_lights,
            .shadows = maps,
            .light_shadows = list.of_light,
            .shadow_of_point_light = &list.of_point_light,
            .grid = grid,
            .position = scene.camera.position,
            .fog = scene.fog,
            // Checked before.
            .glowing = scene.glowingLights() catch unreachable,
        };
    }
};

/// Null if the material leaves the point out.
pub fn alphaAt(material: Material, s: Surface, footprint: Footprint) ?f32 {
    if (material.alpha == .solid) return 1;
    var alpha = material.opacity * s.color.w;
    if (material.color_texture) |t| alpha *= sample(t.*, s, footprint).w;
    return if (material.alpha == .cutout and alpha < material.alpha.cutout) null else alpha;
}

fn ambientLight(lighting: Lighting, position: Vec3, normal: Vec3) Vec3 {
    if (lighting.probes) |p| if (p.at(position, normal)) |light| return light;
    return evenLight(lighting, normal);
}

/// The ambient light without probes.
fn evenLight(lighting: Lighting, normal: Vec3) Vec3 {
    if (lighting.surroundings) |s| if (s.lights) return s.map.irradiance(turn(s, normal)).scale(s.intensity);
    return lighting.ambient_ground.lerp(lighting.ambient, normal.y * 0.5 + 0.5);
}

/// The ambient light that arrives from the mirrored direction.
fn mirrored(lighting: Lighting, b: Brdf, ambient: Vec3) Vec3 {
    if (lighting.surroundings) |s| if (s.lights) {
        const d = b.normal.scale(2 * b.normal.dot(b.to_eye)).sub(b.to_eye).normalize();
        const seen = s.map.sample(turn(s, d), b.roughness).scale(s.intensity);
        if (lighting.probes == null) return seen;
        const weights: Vec3 = .init(0.2126, 0.7152, 0.0722);
        return seen.scale(@min(1, ambient.dot(weights) / @max(1e-6, evenLight(lighting, b.normal).dot(weights))));
    };
    return ambient;
}

/// The colour of the surroundings in direction `d`.
pub fn sky(s: scene_mod.Surroundings, d: Vec3) Vec3 {
    return s.map.sample(turn(s, d.normalize()), 0).scale(s.intensity);
}

/// From the scene to the image.
fn turn(s: scene_mod.Surroundings, d: Vec3) Vec3 {
    const sin = @sin(s.rotation);
    const cos = @cos(s.rotation);
    return .init(d.x * cos - d.z * sin, d.y, d.x * sin + d.z * cos);
}

/// Linear RGB and alpha. Null if the material leaves the point out. `front` is whether its front side is seen.
pub fn shade(lighting: Lighting, material: Material, tint: Vec3, s: Surface, footprint: Footprint, front: bool) ?math.Vec4 {
    var color = tint.mul(s.color.xyz());
    if (material.color_texture) |t| color = color.mul(sample(t.*, s, footprint).xyz());
    const alpha = alphaAt(material, s, footprint) orelse return null;
    var emissive = material.emissive;
    if (material.emissive_texture) |t| emissive = emissive.mul(sample(t.*, s, footprint).xyz());
    if (material.shading == .unlit) return finish(lighting, material, s, color.add(emissive), alpha);
    var metallic = material.metallic;
    var roughness = material.roughness;
    if (material.metallic_roughness_texture) |t| {
        const texel = sample(t.*, s, footprint);
        roughness *= texel.y;
        metallic *= texel.z;
    }
    const to_eye = lighting.eye.xyz().sub(s.position.scale(lighting.eye.w)).normalize();
    const normal = bendNormal(material, s.normal.normalize(), s, footprint).scale(if (front) 1 else -1);
    var brdf: Brdf = .init(material, color, metallic, roughness, normal, to_eye);
    if (material.shading == .toon) brdf.bands = @floatFromInt(material.bands);

    const ambient = ambientLight(lighting, s.position, normal);
    var light = brdf.diffuse.mul(ambient);
    if (material.shading == .physical) light = light.add(brdf.ambientSpecular().mul(mirrored(lighting, brdf, ambient)));
    if (material.occlusion_texture) |t| light = light.scale(1 + material.occlusion_strength * (sample(t.*, s, footprint).x - 1));
    const lit = shadows.lightVisibility(lighting.shadows[0..lighting.light_shadows], s.position, normal, footprint.face);
    light = light.add(brdf.reflect(lighting.to_light).mul(lighting.light).scale(lit));
    if (lighting.point_lights.len > 0) for (lighting.grid.at(s.position)) |some| for (some) |index| {
        const l = lighting.point_lights[index];
        const shadow = lighting.shadow_of_point_light[index];
        const offset = l.position.sub(s.position);
        const strength = falloff(l, offset.length());
        if (strength == 0) continue;
        const to_light = offset.normalize();
        const cone = if (l.cone) |c| c.tint(to_light.negate()) else Vec3.one;
        const visible = if (shadow) |i| lighting.shadows[if (l.cone == null) i + shadows.faceOf(offset.negate()) else i].visibility(s.position, normal, footprint.face) else 1;
        light = light.add(brdf.reflect(to_light).mul(l.color).mul(cone).scale(strength * visible));
    };
    for (lighting.area_lights) |l| light = light.add(area.reflect(brdf, s.position, l));
    return finish(lighting, material, s, light.add(emissive), alpha);
}

/// The share of a lamp's light that arrives from this far away.
pub fn falloff(l: scene_mod.PointLight, distance: f32) f32 {
    const d2 = @max(distance * distance, 1e-4);
    const part = d2 / (l.range * l.range);
    const window = std.math.clamp(1 - part * part, 0, 1);
    return window / d2;
}

/// How a point reflects light towards the eye.
pub const Brdf = struct {
    diffuse: Vec3,
    /// Reflectance seen straight on. Zero for matt surfaces.
    specular: Vec3,
    /// Reflectance at grazing angles.
    grazing: f32,
    physical: bool,
    /// Squared roughness, which looks even when it changes evenly.
    a: f32,
    roughness: f32,
    normal: Vec3,
    to_eye: Vec3,
    n_dot_v: f32,
    /// Zero for smooth light.
    bands: f32 = 0,

    pub fn init(material: Material, color: Vec3, metallic: f32, roughness_in: f32, normal: Vec3, to_eye: Vec3) Brdf {
        const physical = material.shading == .physical;
        // Below this, highlights are too small for f32.
        const roughness = @max(roughness_in, 0.045);
        return .{
            .diffuse = if (physical) color.scale(1 - metallic) else color,
            .specular = if (physical) material.reflectance().lerp(color, metallic) else .zero,
            .grazing = if (physical) std.math.lerp(material.specular, 1, metallic) else 0,
            .physical = physical,
            .a = roughness * roughness,
            .roughness = roughness,
            .normal = normal,
            .to_eye = to_eye,
            .n_dot_v = @max(@abs(normal.dot(to_eye)), 1e-4),
        };
    }

    /// The share of light from direction `l` that reaches the eye, times pi. This makes a white
    /// matt surface facing the light as bright as the light's colour.
    pub fn reflect(b: Brdf, l: Vec3) Vec3 {
        const n_dot_l = b.normal.dot(l);
        if (n_dot_l <= 0) return .zero;
        if (!b.physical) return b.scatter(n_dot_l);
        const h = l.add(b.to_eye).normalize();
        const n_dot_h = std.math.clamp(b.normal.dot(h), 0, 1);
        const v_dot_h = std.math.clamp(b.to_eye.dot(h), 0, 1);

        const a2 = b.a * b.a;
        // Microfacets that face `h` (GGX), and those not hidden by others (Smith). Without pi.
        const d = (n_dot_h * a2 - n_dot_h) * n_dot_h + 1;
        const distribution = a2 / (d * d);
        const visibility = 0.5 / (n_dot_l * @sqrt(b.n_dot_v * b.n_dot_v * (1 - a2) + a2) +
            b.n_dot_v * @sqrt(n_dot_l * n_dot_l * (1 - a2) + a2));
        const fresnel = b.fresnelAt(v_dot_h);
        const kept = Vec3.one.sub(fresnel);
        return b.diffuse.mul(kept).add(fresnel.scale(distribution * visibility)).scale(n_dot_l);
    }

    /// The share that a matt surface scatters when it receives this share of light.
    pub fn scatter(b: Brdf, light: f32) Vec3 {
        return b.diffuse.scale(if (b.bands > 0) banded(light, b.bands) else light);
    }

    /// The share that is mirrored at an angle with this cosine.
    pub fn fresnelAt(b: Brdf, cos: f32) Vec3 {
        const grazing = std.math.pow(f32, 1 - cos, 5);
        return b.specular.scale(1 - grazing).add(.splat(b.grazing * grazing));
    }

    /// The share of light that arrives evenly from everywhere.
    pub fn ambient(b: Brdf) Vec3 {
        if (!b.physical) return b.diffuse;
        return b.diffuse.add(b.ambientSpecular());
    }

    /// The part of `ambient` that is mirrored rather than scattered. A fit by Brian Karis
    /// ("Physically Based Shading on Mobile") of the integral of `reflect` over all directions.
    pub fn ambientSpecular(b: Brdf) Vec3 {
        const r0 = 1 - b.roughness;
        const r1 = 0.0425 - 0.0275 * b.roughness;
        const r2 = 1.04 - 0.572 * b.roughness;
        const r3 = 0.022 * b.roughness - 0.04;
        const a004 = @min(r0 * r0, @exp2(-9.28 * b.n_dot_v)) * r0 + r1;
        const scale = -1.04 * a004 + r2;
        const bias = 1.04 * a004 + r3;
        return b.specular.scale(scale).add(.splat(b.grazing * bias));
    }
};

/// Steps up to the next of `bands` levels, by a short ramp at the start of each.
fn banded(light: f32, bands: f32) f32 {
    const x = light * bands;
    return (@floor(x) + @min(1, (x - @floor(x)) * 20)) / bands;
}

fn finish(lighting: Lighting, material: Material, s: Surface, color: Vec3, alpha: f32) math.Vec4 {
    // The fog in front of added light is already there.
    var c = color;
    if (lighting.fog) |fog| {
        const adds = material.alpha == .add;
        c = (if (adds) Vec3.zero else fog.color).lerp(color, fogs.clarity(fog, lighting.position, s.position));
        const way = s.position.sub(lighting.position);
        if (!adds) c = c.add(glow(lighting, way.normalize(), way.length()));
    }
    return .init(c.x, c.y, c.z, alpha);
}

/// The light that fog scatters towards the camera, up to `distance` along `d`.
pub fn glow(lighting: Lighting, d: Vec3, distance: f32) Vec3 {
    var sum: Vec3 = .zero;
    for (lighting.glowing.slice()) |i| sum = sum.add(fogs.glow(lighting.fog.?, lighting.point_lights[i], lighting.position, d, distance));
    return sum;
}

fn sample(t: Texture, s: Surface, footprint: Footprint) math.Vec4 {
    return t.sample(s.uv[0], s.uv[1], t.lodFor(footprint.ddx, footprint.ddy));
}

const testing = std.testing;

/// Light reflected from evenly lit surroundings, by brute force over the hemisphere.
fn integrate(b: Brdf) Vec3 {
    const steps = 120;
    var sum: Vec3 = .zero;
    for (0..steps) |i| for (0..steps) |j| {
        // Rings of equal weight once multiplied by the cosine that `reflect` includes.
        const z = (@as(f32, @floatFromInt(i)) + 0.5) / steps;
        const phi = std.math.tau * (@as(f32, @floatFromInt(j)) + 0.5) / steps;
        const r = @sqrt(1 - z * z);
        sum = sum.add(b.reflect(.init(r * @cos(phi), r * @sin(phi), z)));
    };
    return sum.scale(2.0 / @as(f32, steps * steps));
}

test "reflected energy stays within the known limits of the model, and ambient light is close to it" {
    for ([_]f32{ 0.3, 0.6, 1 }) |roughness| for ([_]f32{ 0, 1 }) |metallic| for ([_]f32{ 0.25, 0.9 }) |cos| {
        const eye: Vec3 = .init(@sqrt(1 - cos * cos), 0, cos);
        const b: Brdf = .init(.{ .shading = .physical }, .one, metallic, roughness, .init(0, 0, 1), eye);
        const total = integrate(b).x;
        // Metals never add light. glTF's formula lets pure white plastic add up to 16% at grazing
        // angles, and rough metals lose the light that would bounce between microfacets.
        try testing.expect(total < @as(f32, if (metallic == 1) 1 else 1.17));
        try testing.expect(total > 0.3);
        const specular = integrate(.init(.{ .shading = .physical }, .zero, 0, roughness, .init(0, 0, 1), eye)).x;
        const fitted = Brdf.init(.{ .shading = .physical }, .zero, 0, roughness, .init(0, 0, 1), eye).ambientSpecular().x;
        try testing.expectApproxEqAbs(specular, fitted, 0.05);
        if (metallic == 1) try testing.expectApproxEqAbs(total, b.ambient().x, 0.17);
    };
}

test "highlights appear in the mirror direction, tinted by metals only" {
    const n: Vec3 = .init(0, 0, 1);
    const eye = Vec3.init(1, 0, 1).normalize();
    const mirror = Vec3.init(-1, 0, 1).normalize();
    const red: Vec3 = .init(1, 0, 0);
    const metal: Brdf = .init(.{ .shading = .physical }, red, 1, 0.2, n, eye);
    try testing.expect(metal.reflect(mirror).x > 20 * metal.reflect(n).x);
    try testing.expect(metal.reflect(mirror).y < 0.1 * metal.reflect(mirror).x);
    const plastic: Brdf = .init(.{ .shading = .physical }, red, 0, 0.2, n, eye);
    try testing.expect(plastic.reflect(mirror).y > 1);
    // Light and eye can be swapped.
    const other = Vec3.init(0.3, 0.8, 0.5).normalize();
    const forth = Brdf.init(.{ .shading = .physical }, red, 0.5, 0.4, n, eye).reflect(other).scale(1 / n.dot(other));
    const back = Brdf.init(.{ .shading = .physical }, red, 0.5, 0.4, n, other).reflect(eye).scale(1 / n.dot(eye));
    try testing.expectApproxEqRel(forth.x, back.x, 1e-4);
    try testing.expectEqual(Vec3.zero, metal.reflect(.init(0, 0, -1)));
}

test "the index of refraction and specular strength change what plastic mirrors, but not metal" {
    const n: Vec3 = .init(0, 0, 1);
    const at = struct {
        fn at(m: Material, metallic: f32) Vec3 {
            var material = m;
            material.shading = .physical;
            return Brdf.init(material, .splat(0.5), metallic, 0.2, .init(0, 0, 1), .init(0, 0, 1)).specular;
        }
    }.at;
    try testing.expectApproxEqAbs(0.04, at(.{}, 0).x, 1e-6);
    try testing.expectApproxEqAbs(0.02, at(.{ .ior = 1.33 }, 0).x, 1e-3);
    try testing.expectApproxEqAbs(0.17, at(.{ .ior = 2.4 }, 0).x, 3e-3);
    try testing.expect(at(.{ .ior = 1e2, .specular_color = .init(2, 0.5, 0) }, 0).distance(.init(1, 0.48, 0)) < 1e-2);
    try testing.expectEqual(at(.{}, 1), at(.{ .ior = 2, .specular = 0 }, 1));
    // Without it, plastic is matt.
    const dull: Brdf = .init(.{ .shading = .physical, .specular = 0 }, .splat(0.5), 0, 0.2, n, n);
    const l = Vec3.init(0, 3, 1).normalize();
    try testing.expectEqual(dull.diffuse.scale(l.z), dull.reflect(l));
    try testing.expectEqual(dull.diffuse, dull.ambient());
    try testing.expectError(error.InvalidMaterial, (Material{ .ior = 0.9 }).validate());
}

test "toon shading has as many levels as bands" {
    var levels: [3]usize = @splat(0);
    for (0..1000) |i| {
        const level = banded((@as(f32, @floatFromInt(i)) + 0.5) / 1000, 3) * 3;
        if (@abs(level - @round(level)) < 1e-4 and level > 0.5) levels[@intFromFloat(@round(level) - 1)] += 1;
    }
    for (levels) |n| try testing.expect(n > 300);
    try testing.expectEqual(1, banded(1, 3));
    try testing.expectEqual(0, banded(0, 3));
}
