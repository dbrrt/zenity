//! Draws reference scenes with both renderers so that check.html can compare them.

const std = @import("std");
const zenity = @import("zenity");
const Instance = zenity.Instance;
const Quat = zenity.Quat;

comptime {
    zenity.web.exportApp(App);
}

const width = 320;
const height = 240;

const cube = zenity.meshes.cube;
const plane = zenity.meshes.plane;
/// Never added to the renderer. Differs from `cube` because equal constants can share an address.
const unknown: zenity.Mesh = .{ .vertices = cube.vertices, .triangles = cube.triangles[0..1] };

const camera: zenity.Camera = .{ .position = .init(2, 2.5, 5), .target = .init(0, 0.5, 0) };
const light: zenity.DirectionalLight = .{ .direction = .init(-0.5, -1, -0.7), .color = .init(0.95, 0.9, 0.8) };
const ambient: zenity.Vec3 = .init(0.12, 0.14, 0.18);
const background: zenity.Vec3 = .init(0.25, 0.42, 0.65);
const tilt: Quat = .fromAxisAngle(.init(1, 0.5, -1), 0.9);

const colored_vertices = blk: {
    var out = plane.vertices[0..4].*;
    for (&out, [_][4]u8{ .{ 255, 0, 0, 255 }, .{ 0, 255, 0, 255 }, .{ 0, 0, 255, 255 }, .{ 90, 90, 90, 255 } }) |*v, c| v.color = c;
    break :blk out;
};
const colored_plane: zenity.Mesh = .{ .vertices = &colored_vertices, .triangles = plane.triangles };

/// Uneven colours, so that a flipped or shifted texture is noticed.
const pattern_pixels = blk: {
    @setEvalBranchQuota(10000);
    var out: [16 * 8][4]u8 = undefined;
    for (&out, 0..) |*p, i| {
        const x = i % 16;
        const y = i / 16;
        p.* = .{ x * 16, y * 32, if ((x / 4 + y / 4) % 2 == 0) 220 else 40, 255 };
    }
    break :blk out;
};
const linear_texture: zenity.Texture = .{ .width = 16, .height = 8, .pixels = &pattern_pixels };
const nearest_texture: zenity.Texture = .{ .width = 16, .height = 8, .pixels = &pattern_pixels, .filter = .nearest, .encoding = .linear };
const wrapped_texture: zenity.Texture = .{ .width = 16, .height = 8, .pixels = &pattern_pixels, .wrap_u = .clamp, .wrap_v = .mirror };
const unknown_texture: zenity.Texture = .{ .width = 8, .height = 16, .pixels = &pattern_pixels };
const linear_material: zenity.Material = .{ .color_texture = &linear_texture };
const nearest_material: zenity.Material = .{ .color_texture = &nearest_texture };
const wrapped_material: zenity.Material = .{ .color_texture = &wrapped_texture };

const cut_texture: zenity.Texture = .{ .width = 16, .height = 8, .filter = .nearest, .pixels = &blk: {
    var out = pattern_pixels;
    for (&out, 0..) |*p, i| p[3] = if (i % 3 == 0) 0 else 200;
    const result = out;
    break :blk result;
} };
const cut_material: zenity.Material = .{ .color_texture = &cut_texture, .double_sided = true, .alpha = .{ .cutout = 0.5 } };

const glass: zenity.Material = .{ .alpha = .blend, .opacity = 0.4 };
const cut_glass: zenity.Material = .{ .color_texture = &cut_texture, .alpha = .blend };

/// Bent by `App.init` after the renderer has a straight copy.
var bent: zenity.Mesh = undefined;
/// Filled in by `App.init`.
var spray: zenity.Spray = undefined;
/// Placed by `App.init`. The last two are out of view.
var acting: [4]Instance = undefined;
var actor: zenity.Actor = undefined;
var actor_parts: [4]zenity.Model.Part = undefined;
var actor_model: zenity.Model = .{
    .arena = .{},
    .nodes = &.{ .{ .weights = &.{ 0, 0, 0, 0, 0 } }, .{ .parent = 0, .transform = .{ .translation = .init(0, 1.5, 0) } }, .{} },
    .skins = &.{.{ .joints = &.{ 0, 1 }, .inverse_bind = &.{ .identity, (zenity.Transform{ .translation = .init(0, -1.5, 0) }).matrix() } }},
};
/// Filled in by `App.init`.
var sphere: zenity.Mesh = undefined;
const roughness_texture: zenity.Texture = .{ .width = 16, .height = 8, .pixels = &pattern_pixels, .encoding = .linear };
const bumpy_texture: zenity.Texture = .{ .width = 16, .height = 8, .encoding = .linear, .filter = .nearest, .pixels = &blk: {
    @setEvalBranchQuota(10000);
    var out = pattern_pixels;
    for (&out, 0..) |*p, i| p.* = .{ 60 + (i % 5) * 34, 60 + (i % 7) * 22, 220, 255 };
    const result = out;
    break :blk result;
} };
const bumpy_material: zenity.Material = .{ .normal_texture = &bumpy_texture, .normal_scale = 0.8, .double_sided = true, .shading = .physical, .roughness = 0.6 };
/// Filled in by `App.init`.
var surroundings: zenity.Environment = undefined;
const unknown_surroundings: zenity.Environment = .{ .width = 1, .height = 1, .pixels = &.{@splat(1)} };
const room = [_]Instance{
    .{ .mesh = &plane, .transform = .{ .scale = .init(6, 1, 6) } },
    .{ .mesh = &cube, .transform = .{ .translation = .init(-1.5, 0.5, 0) } },
    .{ .mesh = &sphere, .color = .init(0.8, 0.8, 0.8), .material = &.{ .shading = .physical, .roughness = 0.4 }, .transform = .{ .translation = .init(0.5, 0.5, 0) } },
};
const many_lights: [300]zenity.PointLight = blk: {
    @setEvalBranchQuota(20000);
    var out: [300]zenity.PointLight = undefined;
    for (&out, 0..) |*l, i| l.* = .{
        .position = .init(@as(f32, i % 20) * 0.5 - 5, 0.1 + 0.2 * @as(f32, i % 3), @as(f32, i / 20) * 0.6 - 5),
        .color = .init(0.1 * @as(f32, i % 2), 0.1 * @as(f32, i % 5) / 4, 0.1 * @as(f32, i % 3) / 2),
        .range = if (i == 150) std.math.inf(f32) else 1.2,
    };
    break :blk out;
};
const probes: zenity.Probes = .{ .origin = .init(-2, -1, -2), .spacing = .init(2, 1.5, 1.3), .counts = .{ 3, 2, 4 }, .probes = &probe_values };
const probe_values: [24]zenity.Probes.Probe = blk: {
    @setEvalBranchQuota(10000);
    var out: [24]zenity.Probes.Probe = undefined;
    for (&out, 0..) |*p, i| for (p, 0..) |*h, k| {
        h.* = .init(0.1 * @as(f32, (i * 7 + k * 3) % 5), 0.1 * @as(f32, (i * 3 + k) % 4), 0.1 * @as(f32, (i + k) % 3), if (i % 5 == 1) 0 else 1);
        if (k == 0) h.x += 0.5;
    };
    break :blk out;
};
// Equal constants could share an address.
const unknown_probes: zenity.Probes = .{ .origin = .zero, .spacing = .one, .counts = .{ 1, 1, 1 }, .probes = probe_values[0..1] };
const area_lights = [_]zenity.AreaLight{
    .{ .position = .init(-0.4, 1.4, 1.5), .rotation = .fromAxisAngle(.init(0, 1, 0), 2.9), .size = .{ 1.5, 0.5 }, .color = .init(3, 1, 0.5) },
    .{ .position = .init(2, 0.4, 0.3), .rotation = .fromAxisAngle(.init(0, 1, 0), -1.4), .size = .{ 1, 2 }, .color = .init(0.5, 1, 3) },
};
const physical_spheres = [_]Instance{
    .{ .mesh = &sphere, .color = .init(0.9, 0.6, 0.2), .material = &.{ .shading = .physical, .metallic = 1, .roughness = 0.3 }, .transform = .{ .translation = .init(-1.2, 1.1, 0) } },
    .{ .mesh = &sphere, .color = .init(0.8, 0.1, 0.1), .material = &.{ .shading = .physical, .roughness = 0.4 }, .transform = .{ .translation = .init(0, 1.1, 0) } },
    .{ .mesh = &sphere, .color = .init(0.8, 0.8, 0.8), .material = &.{ .shading = .physical, .roughness = 1 }, .transform = .{ .translation = .init(1.2, 1.1, 0) } },
    .{ .mesh = &sphere, .color = .init(0.8, 0.8, 0.8), .material = &.{ .shading = .physical, .metallic = 1, .metallic_roughness_texture = &roughness_texture }, .transform = .{ .translation = .init(0, 0, 0) } },
    .{ .mesh = &sphere, .color = .init(0.8, 0.8, 0.8), .transform = .{ .translation = .init(1.2, 0, 0) } },
};

/// Filled in by `App.init`.
var small_texture: zenity.Texture = undefined;
const small_material: zenity.Material = .{ .color_texture = &small_texture };

/// Texture coordinates from -1 to 2.
const wide_plane: zenity.Mesh = .{
    .vertices = &.{
        .{ .position = .init(-0.5, 0, 0.5), .normal = .init(0, 1, 0), .uv = .{ -1, 2 } },
        .{ .position = .init(0.5, 0, 0.5), .normal = .init(0, 1, 0), .uv = .{ 2, 2 } },
        .{ .position = .init(0.5, 0, -0.5), .normal = .init(0, 1, 0), .uv = .{ 2, -1 } },
        .{ .position = .init(-0.5, 0, -0.5), .normal = .init(0, 1, 0), .uv = .{ -1, -1 } },
    },
    .triangles = plane.triangles,
};

/// `tolerance` is the difference that counts, out of 255. It is higher where GPUs may choose their
/// precision, as in how far to blend between the sizes of a texture. `drawn` is how many instances
/// are in view. `batch` is off where a batch is meant to differ.
const scenes = [_]struct { name: []const u8, scene: zenity.Scene, drawn: ?usize = null, tolerance: u8 = 2, batch: bool = true }{
    .{ .name = "empty", .scene = .{ .camera = camera, .background = background } },
    .{ .name = "unlit", .scene = .{ .camera = camera, .instances = &.{.{ .mesh = &cube, .color = .init(0.5, 0.2, 0.9) }} } },
    .{ .name = "mixed meshes", .scene = .{
        .camera = camera,
        .light = light,
        .ambient = ambient,
        .background = background,
        .instances = &.{
            .{ .mesh = &cube, .color = .init(0.8, 0.12, 0.08), .transform = .{ .translation = .init(-1.5, 0.5, 0) } },
            .{ .mesh = &plane, .color = .init(0.35, 0.37, 0.4), .transform = .{ .scale = .init(12, 1, 12) } },
            .{ .mesh = &cube, .color = .init(0.08, 0.2, 0.75), .transform = .{ .translation = .init(1.5, 1, 0), .rotation = tilt } },
        },
    } },
    .{ .name = "mirrored and uneven scale", .scene = .{
        .camera = camera,
        .light = light,
        .ambient = ambient,
        .background = background,
        .instances = &.{
            .{ .mesh = &cube, .transform = .{ .translation = .init(-1.5, 0.5, 0), .rotation = tilt, .scale = .init(-1, 2, 0.5) } },
            .{ .mesh = &cube, .transform = .{ .translation = .init(0, 0.5, 0), .rotation = tilt, .scale = .init(0.4, -1.5, -1) } },
            .{ .mesh = &cube, .transform = .{ .translation = .init(1.5, 0.5, 0), .rotation = tilt, .scale = .init(-1, -1, -1.7) } },
            .{ .mesh = &cube, .transform = .{ .scale = .zero } },
        },
    } },
    .{ .name = "near plane", .scene = .{
        .camera = .{ .position = .init(0, 0.6, 0), .target = .init(0, 0.4, -1), .near = 0.5 },
        .light = light,
        .ambient = ambient,
        .background = background,
        .instances = &.{
            .{ .mesh = &plane, .color = .init(0.4, 0.8, 0.4), .transform = .{ .scale = .init(50, 1, 50) } },
            .{ .mesh = &cube, .transform = .{ .translation = .init(0.4, 0.5, -0.8), .rotation = tilt } },
        },
    } },
    .{ .name = "textures", .scene = .{
        .camera = camera,
        .light = light,
        .ambient = ambient,
        .background = background,
        .instances = &.{
            .{ .mesh = &wide_plane, .material = &wrapped_material, .transform = .{ .scale = .init(6, 1, 6) } },
            .{ .mesh = &cube, .material = &linear_material, .transform = .{ .translation = .init(-1.2, 0.8, 0.5), .rotation = tilt } },
            .{ .mesh = &cube, .material = &nearest_material, .color = .init(1, 0.7, 0.7), .transform = .{ .translation = .init(1.2, 0.8, 0.5), .rotation = tilt } },
            .{ .mesh = &cube, .transform = .{ .translation = .init(0, 0.5, -1) } },
        },
    } },
    .{ .name = "vertex colours", .scene = .{ .camera = camera, .light = light, .ambient = ambient, .instances = &.{
        .{ .mesh = &colored_plane, .color = .init(1, 0.8, 0.6), .transform = .{ .scale = .init(4, 1, 4) } },
    } } },
    .{ .name = "unlit and emissive", .scene = .{ .camera = camera, .light = light, .ambient = ambient, .instances = &.{
        .{ .mesh = &cube, .color = .init(0.5, 0.2, 0.1), .material = &.{ .shading = .unlit }, .transform = .{ .translation = .init(-1.5, 0, 0) } },
        .{ .mesh = &cube, .color = .init(0.5, 0.2, 0.1), .material = &.{ .emissive = .init(0, 0.1, 0.4) } },
        .{ .mesh = &cube, .material = &.{ .emissive = .init(0.8, 0.8, 0.8), .emissive_texture = &linear_texture }, .transform = .{ .translation = .init(1.5, 0, 0) } },
    } } },
    .{ .name = "double-sided and cutout", .scene = .{ .camera = camera, .light = light, .ambient = ambient, .background = background, .instances = &.{
        .{ .mesh = &plane, .material = &.{ .double_sided = true }, .transform = .{ .translation = .init(-1.5, 0.5, 0), .rotation = .fromAxisAngle(.init(1, 0, 0), 2.5) } },
        .{ .mesh = &plane, .material = &.{ .double_sided = true }, .transform = .{ .translation = .init(-1.5, 1.5, 0), .rotation = tilt, .scale = .init(-1, 1, 1) } },
        .{ .mesh = &cube, .material = &cut_material, .transform = .{ .rotation = tilt } },
        .{ .mesh = &cube, .color = .init(0.1, 0.5, 0.1), .transform = .{ .translation = .init(-0.5, 0, -2) } },
    } } },
    .{ .name = "blended", .batch = false, .drawn = 5, .scene = .{ .camera = camera, .light = light, .ambient = ambient, .background = background, .instances = &.{
        .{ .mesh = &cube, .color = .init(0.9, 0.2, 0.2), .material = &glass, .transform = .{ .translation = .init(0.8, 0.8, 1.5) } },
        .{ .mesh = &cube, .material = &cut_glass, .transform = .{ .translation = .init(-0.8, 0.8, 1) } },
        .{ .mesh = &cube, .color = .init(0.2, 0.9, 0.2), .material = &glass, .transform = .{ .translation = .init(0.2, 0.6, -0.5) } },
        .{ .mesh = &cube, .transform = .{ .translation = .init(-0.5, 0.5, -1.5), .rotation = tilt } },
        .{ .mesh = &plane, .color = .init(0.3, 0.3, 0.4), .transform = .{ .scale = .init(5, 1, 5) } },
    } } },
    .{ .name = "physical", .scene = .{ .camera = camera, .light = light, .ambient = ambient, .background = background, .instances = &physical_spheres } },
    .{ .name = "physical, orthographic", .scene = .{
        .camera = .{ .position = .init(2, 2.5, 5), .target = .init(0, 0.5, 0), .orthographic_height = 4 },
        .light = light,
        .ambient = ambient,
        .instances = &physical_spheres,
    } },
    .{ .name = "normal maps", .scene = .{ .camera = camera, .light = light, .ambient = ambient, .background = background, .instances = &.{
        .{ .mesh = &cube, .material = &bumpy_material, .transform = .{ .translation = .init(-1.2, 0.8, 0), .rotation = tilt } },
        .{ .mesh = &cube, .material = &bumpy_material, .transform = .{ .translation = .init(0.6, 0.8, 0), .rotation = tilt, .scale = .init(-1, 1.5, 1) } },
        .{ .mesh = &plane, .material = &bumpy_material, .transform = .{ .scale = .init(4, 1, 4) } },
        .{ .mesh = &plane, .material = &bumpy_material, .transform = .{ .translation = .init(1.8, 0.6, 0.5), .rotation = .fromAxisAngle(.init(1, 0, 0), 2.5) } },
    } } },
    .{ .name = "occlusion", .scene = .{ .camera = camera, .light = light, .ambient = .splat(0.6), .instances = &.{
        .{ .mesh = &cube, .material = &.{ .occlusion_texture = &roughness_texture, .shading = .physical }, .transform = .{ .translation = .init(-1.2, 0.8, 0), .rotation = tilt } },
        .{ .mesh = &cube, .material = &.{ .occlusion_texture = &roughness_texture, .occlusion_strength = 0.4, .color_texture = &linear_texture }, .transform = .{ .translation = .init(0.8, 0.8, 0), .rotation = tilt } },
    } } },
    .{ .name = "refraction index and specular", .scene = .{ .camera = camera, .light = light, .ambient = ambient, .surroundings = .{ .map = &surroundings, .rotation = 2 }, .instances = &.{
        .{ .mesh = &sphere, .color = .init(0.2, 0.05, 0.05), .material = &.{ .shading = .physical, .roughness = 0.2, .ior = 2.4 }, .transform = .{ .translation = .init(-1.2, 0.5, 0) } },
        .{ .mesh = &sphere, .color = .init(0.2, 0.05, 0.05), .material = &.{ .shading = .physical, .roughness = 0.2, .specular = 0.3 }, .transform = .{ .translation = .init(0, 0.5, 0) } },
        .{ .mesh = &sphere, .color = .init(0.2, 0.05, 0.05), .material = &.{ .shading = .physical, .roughness = 0.2, .ior = 3, .specular_color = .init(0.2, 1, 2) }, .transform = .{ .translation = .init(1.2, 0.5, 0) } },
    } } },
    .{ .name = "point lights", .scene = .{ .camera = camera, .ambient = .init(0.02, 0.02, 0.02), .instances = &room, .point_lights = &.{
        .{ .position = .init(-0.6, 0.8, 1), .color = .init(1, 0.2, 0.1) },
        .{ .position = .init(1.8, 1.5, 0.5), .color = .init(0.2, 0.5, 2), .range = 2.5 },
    } } },
    .{ .name = "light pictures", .scene = .{ .camera = camera, .ambient = .init(0.02, 0.02, 0.02), .instances = &room, .point_lights = &.{
        .{ .position = .init(-1, 3, 1), .color = .init(9, 9, 9), .cone = .{ .direction = .init(0.1, -1, -0.2), .inner_angle = 0.4, .outer_angle = 0.5, .picture = &small_texture } },
        .{ .position = .init(1.8, 2, 1.5), .color = .init(6, 6, 6), .cone = .{ .direction = .init(-1, -1.2, -1), .picture = &nearest_texture, .picture_up = .init(1, 1, 0) } },
        .{ .position = .init(0, 1, 3), .color = .init(3, 3, 3), .cone = .{ .direction = .init(0, -0.2, -1), .outer_angle = 0.3, .picture = &small_texture } },
    } } },
    .{ .name = "low fog", .scene = .{ .camera = camera, .light = light, .ambient = ambient, .background = background, .fog = .{ .color = background, .density = 0.4, .falloff = 1.5, .height = -0.5 }, .instances = &room } },
    .{ .name = "glowing fog", .scene = .{ .camera = camera, .ambient = .init(0.02, 0.02, 0.02), .background = background, .fog = .{ .color = background, .density = 0.05 }, .instances = &room, .point_lights = &.{
        .{ .position = .init(-1, 2, 1), .color = .init(6, 4, 2), .glow = 2, .cone = .{ .direction = .init(0.1, -1, -0.2), .inner_angle = 0.2, .outer_angle = 0.4 } },
        .{ .position = .init(1.8, 1, 0.5), .color = .init(1, 3, 6), .range = 3, .glow = 1 },
        .{ .position = .init(0, 1.5, 2), .color = .init(3, 3, 3), .glow = 1, .range = 5, .cone = .{ .direction = .init(0, -0.4, -1), .outer_angle = 0.4, .picture = &small_texture } },
    } } },
    .{ .name = "probes", .scene = .{ .camera = camera, .light = light, .ambient = ambient, .instances = &room, .probes = &probes } },
    .{ .name = "probes with surroundings", .scene = .{ .camera = camera, .surroundings = .{ .map = &surroundings }, .instances = &physical_spheres, .probes = &probes } },
    .{ .name = "many lights", .scene = .{ .camera = camera, .ambient = .init(0.02, 0.02, 0.02), .instances = &room, .point_lights = &many_lights } },
    .{ .name = "many lights, orthographic", .scene = .{ .camera = .{ .position = .init(3, 4, 5), .orthographic_height = 6 }, .ambient = .init(0.02, 0.02, 0.02), .instances = &room, .point_lights = &many_lights } },
    .{ .name = "area lights", .scene = .{ .camera = camera, .ambient = .init(0.02, 0.02, 0.02), .instances = &room, .area_lights = &area_lights } },
    .{ .name = "area lights on metal", .scene = .{ .camera = camera, .ambient = .init(0.02, 0.02, 0.02), .instances = &physical_spheres, .area_lights = &area_lights } },
    .{ .name = "spot lights", .scene = .{ .camera = camera, .ambient = .init(0.02, 0.02, 0.02), .instances = &room, .point_lights = &.{
        .{ .position = .init(-1, 3, 1), .color = .init(6, 4, 2), .cone = .{ .direction = .init(0.1, -1, -0.2), .inner_angle = 0.2, .outer_angle = 0.4 } },
        .{ .position = .init(1.8, 2, 1.5), .color = .init(1, 3, 6), .range = 6, .cone = .{ .direction = .init(-1, -1.2, -1) } },
    } } },
    .{ .name = "sky and ground light", .scene = .{ .camera = camera, .ambient = .init(0.4, 0.6, 0.9), .ambient_ground = .init(0.3, 0.2, 0.1), .instances = &room } },
    .{ .name = "fog", .scene = .{ .camera = camera, .light = light, .ambient = ambient, .background = background, .fog = .{ .color = background, .density = 0.15 }, .instances = &room } },
    .{
        .name = "directional shadow",
        .scene = .{
            .camera = camera,
            .light = .{ .direction = .init(-0.5, -1, -0.7), .color = .init(0.95, 0.9, 0.8), .shadow = .{ .size = 8 } },
            .ambient = ambient,
            .background = background,
            .shadow_map_size = 512,
            .instances = &(room ++ [_]Instance{
                .{ .mesh = &cube, .material = &cut_material, .transform = .{ .translation = .init(1.6, 1.4, 0.2), .rotation = tilt } },
                .{ .mesh = &cube, .material = &glass, .transform = .{ .translation = .init(-0.4, 0.5, 1.5) } },
                // Out of view.
                .{ .mesh = &cube, .transform = .{ .translation = .init(2, 4, 3.5) } },
            }),
        },
    },
    .{ .name = "soft shadow", .scene = .{
        .camera = camera,
        .light = .{ .direction = .init(0.7, -1, -0.3), .shadow = .{ .center = .init(0, 0.5, 0), .size = 6 } },
        .ambient = ambient,
        .shadow_map_size = 256,
        .shadow_softness = 2.5,
        .instances = &room,
    } },
    .{ .name = "shadow cascades", .scene = .{
        .camera = camera,
        .light = .{ .direction = .init(0.7, -1, -0.3), .shadow = .{ .size = 90, .cascades = 3 } },
        .ambient = ambient,
        .shadow_map_size = 256,
        .instances = &room,
    } },
    .{ .name = "shadows of wide lights", .scene = .{
        .camera = camera,
        .light = .{ .direction = .init(0.7, -1, -0.3), .angle = 0.12, .shadow = .{ .size = 24, .cascades = 2 } },
        .ambient = ambient,
        .shadow_map_size = 512,
        .instances = &room,
    } },
    .{ .name = "shadows of wide lamps", .scene = .{
        .camera = camera,
        .ambient = .init(0.05, 0.05, 0.05),
        .shadow_map_size = 512,
        .instances = &room,
        .point_lights = &.{
            .{ .position = .init(0.3, 1.9, 1.4), .radius = 0.15, .color = .init(3, 2, 1), .casts_shadow = true },
            .{ .position = .init(2.5, 2.5, 1), .radius = 0.2, .color = .init(1, 3, 6), .cone = .{ .direction = .init(-1, -1, -0.5), .casts_shadow = true } },
            .{ .position = .init(-2.5, 2.5, 1), .color = .init(4, 3, 1), .cone = .{ .direction = .init(1, -1, -0.5), .casts_shadow = true } },
        },
    } },
    .{ .name = "round shadows", .scene = .{
        .camera = camera,
        .ambient = .init(0.05, 0.05, 0.05),
        .shadow_map_size = 256,
        .instances = &room,
        .point_lights = &.{
            .{ .position = .init(0.3, 0.9, 0.9), .color = .init(3, 2, 1), .casts_shadow = true },
            .{ .position = .init(2.5, 2.5, 1), .color = .init(1, 3, 6), .cone = .{ .direction = .init(-1, -1, -0.5), .casts_shadow = true } },
            .{ .position = .init(-2, 1.5, -1), .color = .init(0.5, 1, 3), .range = 9, .casts_shadow = true },
        },
    } },
    .{ .name = "spot shadows", .scene = .{
        .camera = camera,
        .light = .{ .direction = .init(0.7, -1, -0.3), .color = .init(0.2, 0.2, 0.2), .shadow = .{ .size = 8 } },
        .ambient = .init(0.05, 0.05, 0.05),
        .shadow_map_size = 256,
        .instances = &room,
        .point_lights = &.{
            .{ .position = .init(2, 1, 2), .color = .init(0.5, 0.1, 0.1) },
            .{ .position = .init(-2.5, 3, 1.5), .color = .init(6, 4, 2), .cone = .{ .direction = .init(1, -1.2, -0.7), .outer_angle = 0.6, .casts_shadow = true } },
            .{ .position = .init(2.5, 2.5, 1), .color = .init(1, 3, 6), .range = 8, .cone = .{ .direction = .init(-1, -1, -0.5), .casts_shadow = true } },
        },
    } },
    .{ .name = "sky", .scene = .{
        .camera = .{ .position = .init(2, 2.5, 5), .target = .init(0, 3, 0), .fov_y = 1.5 },
        .light = light,
        .ambient = ambient,
        .surroundings = .{ .map = &surroundings, .intensity = 0.8, .rotation = 1, .lights = false },
        .instances = &(room ++ [_]Instance{.{ .mesh = &cube, .material = &glass, .transform = .{ .translation = .init(-0.4, 1.5, 1.5) } }}),
    } },
    .{ .name = "sky light", .scene = .{ .camera = camera, .surroundings = .{ .map = &surroundings, .rotation = 2 }, .instances = &room } },
    .{ .name = "reflections", .scene = .{ .camera = camera, .surroundings = .{ .map = &surroundings, .rotation = 2 }, .instances = &(physical_spheres ++ [_]Instance{
        .{ .mesh = &sphere, .material = &.{ .shading = .physical, .metallic = 1, .roughness = 0 }, .transform = .{ .translation = .init(-1.2, 0, 0.5) } },
    }) } },
    .{ .name = "antialiased", .scene = .{
        .camera = camera,
        .light = .{ .direction = .init(0.7, -1, -0.3), .shadow = .{ .size = 8 } },
        .surroundings = .{ .map = &surroundings },
        .antialias = true,
        .instances = &(room ++ [_]Instance{
            .{ .mesh = &cube, .material = &cut_material, .transform = .{ .translation = .init(1.6, 1.4, 0.2), .rotation = tilt } },
            .{ .mesh = &cube, .material = &glass, .transform = .{ .translation = .init(-0.4, 0.5, 1.5), .rotation = tilt } },
        }),
    } },
    .{ .name = "neutral finish", .scene = .{
        .camera = camera,
        .surroundings = .{ .map = &surroundings, .rotation = 2, .intensity = 2 },
        .finish = .{},
        .antialias = true,
        .instances = &(physical_spheres ++ [_]Instance{.{ .mesh = &cube, .material = &glass, .transform = .{ .translation = .init(-0.4, 0.5, 1.5) } }}),
    } },
    .{ .name = "filmic finish", .scene = .{
        .camera = camera,
        .light = .{ .direction = .init(0.7, -1, -0.3), .color = .init(4, 4, 3) },
        .background = .init(0.5, 1, 3),
        .finish = .{ .exposure = 0.6, .tone_mapping = .filmic },
        .instances = &room,
    } },
    .{ .name = "bloom", .scene = .{
        .camera = camera,
        .surroundings = .{ .map = &surroundings, .rotation = 2 },
        .finish = .{ .bloom = 0.2 },
        .instances = &physical_spheres,
    } },
    .{ .name = "graded", .scene = .{
        .camera = camera,
        .light = light,
        .ambient = ambient,
        .background = .init(0.3, 0.5, 0.9),
        .finish = .{ .tone_mapping = .neutral, .tint = .init(1.1, 1, 0.8), .saturation = 1.4, .contrast = 1.2, .vignette = 0.6 },
        .instances = &room,
    } },
    .{ .name = "toon", .scene = .{ .camera = camera, .light = light, .ambient = ambient, .instances = &.{
        .{ .mesh = &sphere, .color = .init(0.9, 0.3, 0.2), .material = &.{ .shading = .toon }, .transform = .{ .translation = .init(-1.2, 0, 0) } },
        .{ .mesh = &sphere, .color = .init(0.2, 0.4, 0.9), .material = &.{ .shading = .toon, .bands = 1 }, .transform = .{ .translation = .init(1.2, 0, 0) } },
    }, .point_lights = &.{.{ .position = .init(0, 2, 1), .color = .init(1, 1, 0.5) }} } },
    .{ .name = "lines", .scene = .{ .camera = camera, .light = light, .ambient = ambient, .fog = .{ .color = background, .density = 0.05 }, .instances = &room, .lines = &.{
        .{ .from = .init(-3, 0, 1), .to = .init(3, 1, 1), .color = .init(1, 0.2, 0.1), .width = 5 },
        .{ .from = .init(0, 0, 10), .to = .init(1, 0, -10), .color = .init(0.1, 1, 0.2), .width = 2.5 },
        .{ .from = .init(-1, 2, 0), .to = .init(-1, 2, 0), .width = 9 },
        .{ .from = .init(1, 0, 2), .to = .init(1, 2, 2), .width = 1 },
    } } },
    .{ .name = "skinned", .scene = .{ .camera = camera, .light = light, .ambient = ambient, .instances = &.{
        .{ .mesh = &bent, .color = .init(0.4, 0.8, 0.5), .transform = .{ .translation = .init(0, -0.5, 0) } },
    } } },
    .{ .name = "bent on the GPU", .batch = false, .drawn = 2, .scene = .{ .camera = camera, .light = light, .ambient = ambient, .instances = &acting } },
    .{ .name = "spray", .scene = .{ .camera = camera, .light = light, .ambient = ambient, .fog = .{ .color = background, .density = 0.05 }, .instances = &.{
        .{ .mesh = &spray.mesh, .material = &.{ .shading = .unlit, .alpha = .add, .color_texture = &linear_texture } },
        .{ .mesh = &cube },
    } } },
    .{ .name = "overlay", .scene = .{ .camera = camera, .finish = .{}, .antialias = true, .background = .splat(0.2), .instances = &.{.{ .mesh = &cube }}, .overlay = &overlay } },
    .{ .name = "mipmaps", .tolerance = 8, .scene = .{
        .camera = .{ .position = .init(0, 1, 5), .target = .init(0, 0.5, 0) },
        .background = background,
        .instances = &.{
            .{ .mesh = &wide_plane, .material = &small_material, .transform = .{ .scale = .init(8, 1, 20), .translation = .init(0, 0, -5) } },
            .{ .mesh = &cube, .material = &small_material, .transform = .{ .translation = .init(0, 1.5, -9), .rotation = tilt } },
        },
    } },
    .{ .name = "orthographic", .scene = .{
        .camera = .{ .position = .init(2, 2.5, 5), .target = .init(0, 0.5, 0), .orthographic_height = 4, .near = -20 },
        .light = light,
        .ambient = ambient,
        .background = background,
        .instances = &.{
            .{ .mesh = &plane, .color = .init(0.4, 0.8, 0.4), .transform = .{ .scale = .init(3, 1, 3) } },
            .{ .mesh = &cube, .transform = .{ .translation = .init(0.4, 0.8, 0), .rotation = tilt } },
        },
    } },
    .{ .name = "partly outside the view", .drawn = 2, .scene = .{ .camera = camera, .light = light, .instances = &.{
        .{ .mesh = &cube, .color = .init(1, 0, 0), .transform = .{ .translation = .init(0, 0, 20) } },
        .{ .mesh = &cube, .color = .init(0, 1, 0) },
        .{ .mesh = &cube, .color = .init(0, 0, 1), .transform = .{ .translation = .init(40, 0, 0) } },
        .{ .mesh = &cube, .color = .init(1, 1, 0), .transform = .{ .translation = .init(1.5, 0, 0) } },
    } } },
    .{ .name = "many", .scene = .{ .camera = camera, .light = light, .ambient = ambient, .instances = &many } },
    .{ .name = "among many", .scene = .{ .camera = .{ .position = .init(0.3, 0.3, 0.2), .target = .init(1, 0.5, -3), .fov_y = 0.8 }, .light = light, .ambient = ambient, .instances = &many } },
};

const many = blk: {
    @setEvalBranchQuota(10000);
    var out: [512]Instance = undefined;
    for (&out, 0..) |*instance, i| {
        const x: f32 = @floatFromInt(i % 8);
        const y: f32 = @floatFromInt(i / 8 % 8);
        const z: f32 = @floatFromInt(i / 64);
        instance.* = .{
            .mesh = &cube,
            .color = .init(x / 7, y / 7, z / 7),
            .transform = .{
                .translation = .init(x * 0.6 - 2.1, y * 0.6 - 1.6, z * 0.6 - 2.1),
                .rotation = .{ .x = x, .y = y, .z = z, .w = 5 },
                .scale = .init(0.4, 0.4, 0.4),
            },
        };
    }
    break :blk out;
};

/// `App.init` adds text at the end.
var overlay = [_]zenity.Rect{
    .{ .min = .{ 10, 10 }, .max = .{ 90, 60 }, .color = .{ 0.8, 0.1, 0.1, 0.5 }, .radius = 12 },
    .{ .min = .{ 100.3, 20.6 }, .max = .{ 140.5, 40.2 }, .color = .{ 0, 4, 0.3, 1 } },
    .{ .min = .{ 60, 40 }, .max = .{ 200, 120 }, .texture = &nearest_texture, .clip = .{ 80, 50, 190, 400 } },
    .{ .min = .{ -20, 180 }, .max = .{ 60, 400 }, .texture = &linear_texture, .radius = 30 },
    .{ .min = .{ 50, 50 }, .max = .{ 50, 80 } },
} ++ @as([32]zenity.Rect, @splat(.{ .min = .{ 0, 0 }, .max = .{ 0, 0 } }));

/// Scenes the renderer must refuse.
const refused = [_]struct { err: anyerror, scene: zenity.Scene }{
    .{ .err = error.UnknownMesh, .scene = .{ .camera = camera, .instances = &.{.{ .mesh = &unknown }} } },
    .{ .err = error.UnknownTexture, .scene = .{ .camera = camera, .instances = &.{
        .{ .mesh = &cube, .material = &.{ .color_texture = &unknown_texture } },
    } } },
    .{ .err = error.UnknownProbes, .scene = .{ .camera = camera, .probes = &unknown_probes } },
    .{ .err = error.UnknownEnvironment, .scene = .{ .camera = camera, .surroundings = .{ .map = &unknown_surroundings } } },
    .{ .err = error.InvalidCamera, .scene = .{ .camera = .{ .position = .zero } } },
    .{ .err = error.InvalidLight, .scene = .{ .camera = camera, .light = .{ .direction = .zero } } },
    .{ .err = error.TooManyLights, .scene = .{ .camera = camera, .point_lights = &@as([zenity.Scene.max_point_lights + 1]zenity.PointLight, @splat(.{ .position = .zero })) } },
    .{ .err = error.InvalidColor, .scene = .{ .camera = camera, .instances = &.{.{ .mesh = &cube, .color = .init(-1, 0, 0) }} } },
    .{ .err = error.InvalidTransform, .scene = .{ .camera = camera, .instances = &.{.{
        .mesh = &cube,
        .transform = .{ .translation = .init(std.math.nan(f32), 0, 0) },
    }} } },
};

var current: usize = 0;
/// Whether the scene's instances go through a batch.
var batched = false;
var pixels: [width * height][4]u8 = undefined;
var reference: zenity.Framebuffer = undefined;

const App = struct {
    pub fn init(_: *App, gpa: std.mem.Allocator, renderer: *zenity.web.Renderer) !void {
        // Adding, removing and adding again must leave a usable mesh.
        try renderer.addMesh(&cube);
        renderer.removeMesh(&cube);
        try renderer.addMesh(&plane);
        try renderer.addMesh(&cube);
        try renderer.addMesh(&wide_plane);
        sphere = try zenity.shapes.sphere(gpa, .{});
        try renderer.addMesh(&sphere);
        const straight = try zenity.mesh_tools.transformed(gpa, sphere, .{ .scale = .init(0.8, 3, 0.8) });
        const straight_kept = try gpa.create(zenity.Mesh);
        straight_kept.* = straight;
        const vertices = try gpa.dupe(zenity.Vertex, straight.vertices);
        bent = .{ .vertices = vertices, .triangles = straight.triangles };
        try renderer.addMesh(&bent);
        const influences = try gpa.alloc(zenity.skinning.Influence, vertices.len);
        for (influences, vertices) |*i, v| {
            const share = std.math.clamp(v.position.y + 0.5, 0, 1);
            i.* = .{ .joints = .{ 0, 1, 0, 0 }, .weights = .{ 1 - share, share, 0, 0 } };
        }
        const bend: zenity.Transform = .{ .rotation = .fromAxisAngle(.init(0, 0, 1), 1) };
        zenity.skinning.deform(straight.vertices, influences, &.{ .identity, bend.matrix() }, vertices);
        try renderer.updateMesh(&bent);
        const bulge = try gpa.alloc(zenity.Vec3, vertices.len);
        const tilts = try gpa.alloc(zenity.Vec3, vertices.len);
        for (bulge, tilts, straight.vertices) |*b, *t, v| {
            b.* = .init(v.normal.x * 0.5, 0, v.normal.z * 0.5);
            t.* = .init(0, v.position.y, 0);
        }
        const still: zenity.morphing.Shape = .{ .positions = tilts };
        const shapes = try gpa.dupe(zenity.morphing.Shape, &.{ .{ .positions = bulge, .normals = tilts }, still, still, still, .{ .positions = tilts, .normals = bulge } });
        actor_parts = .{
            .{ .node = 0, .mesh = straight_kept, .color = .init(0.8, 0.5, 0.4), .skin = 0, .influences = influences, .shapes = shapes },
            .{ .node = 0, .mesh = straight_kept, .color = .init(0.4, 0.5, 0.8), .shapes = shapes },
            .{ .node = 0, .mesh = straight_kept, .skin = 0, .influences = influences },
            .{ .node = 0, .mesh = straight_kept, .skin = 0, .influences = influences },
        };
        actor_model.parts = &actor_parts;
        actor = try .init(gpa, &actor_model);
        try renderer.addActor(&actor);
        renderer.removeActor(&actor);
        try renderer.addActor(&actor);
        actor.pose[1].rotation = .fromAxisAngle(.init(0, 0, 1), -1.2);
        actor.weights[0][0] = 0.7;
        actor.weights[0][4] = -0.3;
        // For the CPU to compare with.
        actor.update();
        try renderer.poseActor(&actor);
        var instances: std.ArrayList(Instance) = .empty;
        try actor.collect(gpa, .{}, &instances);
        acting = instances.items[0..4].*;
        acting[0].transform.translation = .init(-1.2, -0.5, 0);
        acting[1].transform.translation = .init(1.6, 0, 0);
        acting[2].transform.translation = .init(0, 40, 0);
        acting[3].transform.translation = .init(0, -40, 0);
        spray = try .init(gpa, 400, 5, .{ .life = .{ 1, 2 }, .velocity = .init(1, 3, 0), .spread = 1.5, .pull = .init(0, -4, 0), .drag = 0.5, .radius = 0.3, .size = .{ 0.4, 0.1 }, .color = .{ .init(1, 0.8, 0.3), .init(0.8, 0.1, 0) }, .spin = 2 });
        try renderer.addProbes(&probes);
        try renderer.removeProbes(&probes);
        try renderer.addProbes(&probes);
        try renderer.addSpray(&spray);
        renderer.removeSpray(&spray);
        try renderer.addSpray(&spray);
        try renderer.updateSpray(&spray, 7.3, camera);
        // For the CPU to compare with.
        spray.update(7.3, camera);
        var colors: [64 * 32]zenity.Vec3 = undefined;
        for (&colors, 0..) |*c, i| {
            const x: f32 = @floatFromInt(i % 64);
            const y: f32 = @floatFromInt(i / 64);
            c.* = .init(0.1 + 0.4 * @abs(@sin(x * 0.2)), y / 40, 0.8 - y / 50);
        }
        // A sun.
        for ([_]usize{ 8 * 64 + 40, 8 * 64 + 41, 9 * 64 + 40, 9 * 64 + 41 }) |i| colors[i] = .init(60, 50, 40);
        surroundings = try .init(gpa, 64, 32, &colors);
        try renderer.addEnvironment(&surroundings);
        try renderer.removeEnvironment(&surroundings);
        try renderer.addEnvironment(&surroundings);
        try renderer.addMesh(&colored_plane);
        try renderer.addTexture(&linear_texture);
        try renderer.removeTexture(&linear_texture);
        var large: [128 * 64][4]u8 = undefined;
        for (&large, 0..) |*p, i| p.* = pattern_pixels[(i / 128 / 8) * 16 + i % 128 / 8];
        small_texture = try (zenity.Texture{ .width = 128, .height = 64, .pixels = &large }).withMipmaps(gpa);
        for ([_]*const zenity.Texture{ &small_texture, &cut_texture, &roughness_texture, &bumpy_texture, &linear_texture, &nearest_texture, &wrapped_texture }) |t| try renderer.addTexture(t);
        try renderer.addTexture(zenity.Font.built_in.texture);
        var placed: std.ArrayList(zenity.Rect) = .empty;
        defer placed.deinit(gpa);
        try zenity.text.draw(gpa, &placed, "Hello, {world}!\nWaves & text", .{ 150, 150 }, .{ 1, 0.8, 0.2, 0.9 }, zenity.Rect.everywhere, .{ .size = 20 });
        @memcpy(overlay[5..][0..placed.items.len], placed.items);
        if (renderer.addMesh(&cube)) |_| return error.DuplicateAccepted else |err| {
            if (err != error.MeshAlreadyAdded) return err;
        }
        reference = try .init(gpa, width, height);
    }

    pub fn frame(_: *App, renderer: *zenity.web.Renderer, f: zenity.web.Frame) !void {
        input = f.input.*;
        audio = f.audio;
        var scene = scenes[current].scene;
        if (batched) {
            var batch = try renderer.createBatch(scene.instances);
            defer renderer.destroyBatch(&batch);
            scene.instances = &.{};
            try renderer.renderWithBatches(scene, &.{batch}, f);
        } else {
            try renderer.render(scene, f);
            if (scenes[current].drawn) |count| if (renderer.stats.instances != count) return error.WrongInstanceCount;
        }

        for (refused) |case| {
            if (renderer.render(case.scene, f)) |_| return error.InvalidSceneAccepted else |err| {
                if (err != case.err) return error.WrongError;
            }
        }
    }
};

/// As of the last frame.
var input: zenity.Input = .{};

/// Compares the input with what check.html did. Returns the number of the first thing that is wrong,
/// or 0.
export fn check_input(step: u32) u32 {
    const expectations: []const bool = switch (step) {
        0 => &.{
            input.keys.contains(.KeyW) and input.keys.count() == 1,
            input.keys_pressed.contains(.ShiftLeft) and input.keys_released.contains(.ShiftLeft),
            std.mem.eql(u21, input.text(), &.{ 'w', 'é' }),
            std.meta.eql(input.pointer, .{ 40, 60 }),
            std.meta.eql(input.movement, .{ 12, -8 }),
            input.buttons.contains(.right) and input.buttons.count() == 1,
            std.meta.eql(input.wheel, .{ 0, 32 }),
            input.touches().len == 1 and std.meta.eql(input.touches()[0].position, .{ 40, 60 }),
            input.gamepads[1].connected and input.gamepads[1].buttons.contains(.north) and input.gamepads[1].buttons.count() == 1,
            std.meta.eql(input.gamepads[1].left, .{ 0, 0 }) and input.gamepads[1].right[1] < -0.99 and input.gamepads[1].right_trigger == 0.5,
        },
        else => &.{
            input.keys.count() == 0 and input.keys_released.contains(.KeyW),
            input.buttons.count() == 0 and input.buttons_released.contains(.right),
            input.text().len == 0 and input.wheel[1] == 0,
            input.touches().len == 1 and input.touches()[0].ended,
        },
    };
    for (expectations, 1..) |met, i| if (!met) return @intCast(i);
    return 0;
}

var audio: *zenity.Mixer = undefined;

/// Plays a steady tone on the left.
export fn check_play() void {
    const tone = struct {
        var samples: [500]f32 = undefined;
        const sound: zenity.Sound = .{ .rate = 22050, .channels = 1, .samples = &samples };
    };
    for (&tone.samples, 0..) |*s, i| s.* = 0.5 / std.math.sqrt2 * @sin(std.math.tau * 441 * @as(f32, @floatFromInt(i)) / 22050);
    _ = audio.play(&tone.sound, .{ .loop = true, .pan = -1 });
}

export fn check_count() usize {
    return scenes.len;
}

/// Returns whether there is something to compare.
export fn check_select(index: usize, batch: bool) bool {
    if (batch and !scenes[index].batch) return false;
    current = index;
    batched = batch;
    return true;
}

export fn check_name() [*]const u8 {
    return scenes[current].name.ptr;
}

export fn check_name_len() usize {
    return scenes[current].name.len;
}

/// Where the page puts the canvas contents before calling `check_compare`.
export fn check_pixels() [*]u8 {
    return @ptrCast(&pixels);
}

/// Number of pixels that differ from the CPU renderer by more than the scene's tolerance, or -1 on
/// failure.
export fn check_compare() i32 {
    zenity.render(std.heap.wasm_allocator, &reference, scenes[current].scene) catch return -1;
    var count: i32 = 0;
    largest = 0;
    for (reference.pixels, pixels) |a, b| {
        var difference: u8 = 0;
        for (a, b) |x, y| difference = @max(difference, @max(x, y) - @min(x, y));
        largest = @max(largest, difference);
        if (difference > scenes[current].tolerance) count += 1;
    }
    return count;
}

var largest: u8 = 0;

/// The largest difference that the last `check_compare` saw, out of 255.
export fn check_largest() u32 {
    return largest;
}

export fn check_tolerance() u32 {
    return scenes[current].tolerance;
}
