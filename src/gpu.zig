//! The parts of GPU rendering that do not talk to a GPU, so they can be tested anywhere.

const std = @import("std");
const math = @import("math.zig");
const scene_mod = @import("scene.zig");
const shadows = @import("shadows.zig");
const Instance = scene_mod.Instance;
const Mesh = scene_mod.Mesh;
const Material = scene_mod.Material;
const Vertex = scene_mod.Vertex;
const Scene = scene_mod.Scene;

/// Matches `Frame` in shader.wgsl.
pub const Uniforms = extern struct {
    view_proj: math.Mat4,
    eye: math.Vec4,
    position: math.Vec3,
    fog_density: f32,
    fog_color: math.Vec4,
    /// See `Camera.rays`.
    ray_right: math.Vec3,
    sky_intensity: f32,
    ray_up: math.Vec3,
    sky_sin: f32,
    ray_forward: math.Vec3,
    sky_cos: f32,
    ambient: math.Vec4,
    ambient_ground: math.Vec4,
    to_light: math.Vec4,
    light: math.Vec4,
    point_light_count: u32,
    light_has_shadow: u32,
    sky_lights: u32,
    padding: u32 = 0,
    /// In pixels.
    viewport: [2]f32 = .{ 1, 1 },
    more_padding: [2]u32 = @splat(0),
    /// `Environment.harmonics`.
    harmonics: [9]math.Vec4,
    shadows: [shadows.max_shadows]shadows.Projection,
    point_lights: [Scene.max_point_lights]PointLight,

    /// Matches `PointLight` in shader.wgsl.
    pub const PointLight = extern struct {
        position: math.Vec3,
        inverse_range: f32,
        color: math.Vec3,
        cone_scale: f32,
        cone_direction: math.Vec3,
        /// With a scale of 0 this is 1, so that there is no cone.
        cone_offset: f32,
        /// Index in `shadows`, or -1 without a shadow.
        shadow: i32,
        padding: [3]u32 = @splat(0),
    };

    /// `scene` must have passed `validateLighting`.
    pub fn init(scene: Scene, aspect: f32, list: shadows.List) error{InvalidCamera}!Uniforms {
        const light: scene_mod.DirectionalLight = scene.light orelse .{ .direction = .zero, .color = .zero };
        var point_lights = std.mem.zeroes([Scene.max_point_lights]PointLight);
        for (point_lights[0..scene.point_lights.len], scene.point_lights, 0..) |*to, from, i| {
            const cone = if (from.cone) |c| c.scaleAndOffset() else .{ 0, 1 };
            to.* = .{
                .position = from.position,
                .inverse_range = 1 / from.range,
                .color = from.color,
                .cone_scale = cone[0],
                .cone_direction = if (from.cone) |c| c.direction.normalize() else .zero,
                .cone_offset = cone[1],
                .shadow = if (list.of_point_light[i]) |s| s else -1,
            };
        }
        const rays = scene.camera.rays(aspect);
        const sky_intensity, const sky_rotation = if (scene.surroundings) |s| .{ s.intensity, s.rotation } else .{ 0, 0 };
        var harmonics: [9]math.Vec4 = @splat(pad(.zero));
        if (scene.surroundings) |s| for (&harmonics, s.map.harmonics) |*to, from| {
            to.* = pad(from);
        };
        var projections = std.mem.zeroes([shadows.max_shadows]shadows.Projection);
        for (projections[0..list.len], list.slice()) |*to, from| to.* = from.projection;
        return .{
            .view_proj = try scene.camera.viewProjection(aspect),
            .eye = scene.camera.eye(),
            .position = scene.camera.position,
            .fog_density = if (scene.fog) |f| f.density else 0,
            .fog_color = if (scene.fog) |f| pad(f.color) else pad(.zero),
            .ray_right = rays[0],
            .sky_intensity = sky_intensity,
            .ray_up = rays[1],
            .sky_sin = @sin(sky_rotation),
            .ray_forward = rays[2],
            .sky_cos = @cos(sky_rotation),
            .ambient = pad(scene.ambient),
            .ambient_ground = pad(scene.ambient_ground orelse scene.ambient),
            .to_light = pad(light.direction.normalize().scale(-1)),
            .light = pad(light.color),
            .point_light_count = @intCast(scene.point_lights.len),
            .point_lights = point_lights,
            .light_has_shadow = @intFromBool(light.shadow != null),
            .shadows = projections,
            .sky_lights = if (scene.surroundings) |s| @intFromBool(s.lights) else 0,
            .harmonics = harmonics,
        };
    }

    fn pad(v: math.Vec3) math.Vec4 {
        return .init(v.x, v.y, v.z, 0);
    }
};

/// Matches `Material` in shader.wgsl.
pub const MaterialUniforms = extern struct {
    emissive: math.Vec3,
    /// One bit for each of `slots` that is set.
    textures: u32,
    shading: Material.Shading,
    opacity: f32,
    alpha_cutoff: f32,
    metallic: f32,
    roughness: f32,
    normal_scale: f32,
    /// Zero for smooth light.
    bands: f32,
    padding: u32 = 0,

    /// The order of the texture bindings.
    pub const slots = Material.texture_fields;

    pub fn init(material: Material) MaterialUniforms {
        var textures: u32 = 0;
        inline for (slots, 0..) |name, i| {
            if (@field(material, name) != null) textures |= 1 << i;
        }
        return .{
            .emissive = material.emissive,
            .textures = textures,
            .shading = material.shading,
            .opacity = material.opacity,
            .metallic = material.metallic,
            .roughness = material.roughness,
            .normal_scale = material.normal_scale,
            .bands = if (material.shading == .toon) @floatFromInt(material.bands) else 0,
            .alpha_cutoff = switch (material.alpha) {
                .solid => -1,
                .blend => 0,
                .cutout => |limit| limit,
            },
        };
    }
};

/// Consecutive instances that one draw call can cover.
pub const Run = struct {
    mesh: *const Mesh,
    material: ?*const Material,
    /// Turned inside out by its scale, which reverses the winding.
    mirrored: bool,
    first: u32,
    count: u32,
};

pub const RunIterator = struct {
    instances: []const Instance,
    next_index: u32 = 0,
    /// Runs end here too, so that what comes after can be drawn differently.
    split: u32 = std.math.maxInt(u32),

    pub fn next(it: *RunIterator) ?Run {
        const first = it.next_index;
        if (first == it.instances.len) return null;
        const mesh = it.instances[first].mesh;
        const material = it.instances[first].material;
        const mirrored = isMirrored(it.instances[first]);
        var end = first + 1;
        while (end < it.instances.len) : (end += 1) {
            const instance = &it.instances[end];
            if (instance.mesh != mesh or instance.material != material or isMirrored(instance.*) != mirrored or end == it.split) break;
        }
        it.next_index = end;
        return .{ .mesh = mesh, .material = material, .mirrored = mirrored, .first = first, .count = end - first };
    }

    fn isMirrored(instance: Instance) bool {
        const s = instance.transform.scale;
        return (s.x < 0) != ((s.y < 0) != (s.z < 0));
    }
};

/// An entry of WebGPU's GPUVertexBufferLayout.
pub const Attribute = struct { shaderLocation: u32, format: []const u8, offset: usize };
pub const VertexBuffer = struct { arrayStride: usize, stepMode: []const u8 = "vertex", attributes: []const Attribute };

/// How the vertex shader reads `Vertex` and `Instance` slices.
pub const vertex_buffers = [_]VertexBuffer{
    .{ .arrayStride = @sizeOf(Vertex), .attributes = &.{
        .{ .shaderLocation = 0, .format = "float32x3", .offset = @offsetOf(Vertex, "position") },
        .{ .shaderLocation = 1, .format = "float32x3", .offset = @offsetOf(Vertex, "normal") },
        .{ .shaderLocation = 6, .format = "float32x2", .offset = @offsetOf(Vertex, "uv") },
        .{ .shaderLocation = 7, .format = "unorm8x4", .offset = @offsetOf(Vertex, "color") },
    } },
    .{ .arrayStride = @sizeOf(Instance), .stepMode = "instance", .attributes = &.{
        .{ .shaderLocation = 2, .format = "float32x3", .offset = transform_offset + @offsetOf(Transform, "translation") },
        .{ .shaderLocation = 3, .format = "float32x4", .offset = transform_offset + @offsetOf(Transform, "rotation") },
        .{ .shaderLocation = 4, .format = "float32x3", .offset = transform_offset + @offsetOf(Transform, "scale") },
        .{ .shaderLocation = 5, .format = "float32x3", .offset = @offsetOf(Instance, "color") },
    } },
};
/// One rectangle for each line. See `line_vertex` in shader.wgsl.
pub const line_buffers = [_]VertexBuffer{.{ .arrayStride = @sizeOf(Line), .stepMode = "instance", .attributes = &.{
    .{ .shaderLocation = 0, .format = "float32x3", .offset = @offsetOf(Line, "from") },
    .{ .shaderLocation = 1, .format = "float32x3", .offset = @offsetOf(Line, "to") },
    .{ .shaderLocation = 2, .format = "float32x3", .offset = @offsetOf(Line, "color") },
    .{ .shaderLocation = 3, .format = "float32", .offset = @offsetOf(Line, "width") },
} }};
const Rect = scene_mod.Rect;
/// See `rect_vertex` in shader.wgsl.
pub const rect_buffers = [_]VertexBuffer{.{ .arrayStride = @sizeOf(Rect), .stepMode = "instance", .attributes = &.{
    .{ .shaderLocation = 0, .format = "float32x2", .offset = @offsetOf(Rect, "min") },
    .{ .shaderLocation = 1, .format = "float32x2", .offset = @offsetOf(Rect, "max") },
    .{ .shaderLocation = 2, .format = "float32x2", .offset = @offsetOf(Rect, "uv_min") },
    .{ .shaderLocation = 3, .format = "float32x2", .offset = @offsetOf(Rect, "uv_max") },
    .{ .shaderLocation = 4, .format = "float32x4", .offset = @offsetOf(Rect, "color") },
    .{ .shaderLocation = 5, .format = "float32x4", .offset = @offsetOf(Rect, "clip") },
    .{ .shaderLocation = 6, .format = "float32", .offset = @offsetOf(Rect, "radius") },
} }};
const Line = scene_mod.Line;
const Transform = scene_mod.Transform;
const transform_offset = @offsetOf(Instance, "transform");

/// `Finish` in finish.wgsl.
pub const FinishUniforms = extern struct {
    exposure: f32,
    tone_mapping: u32,
    bloom: f32,
    saturation: f32,
    tint: math.Vec3,
    contrast: f32,
    vignette: f32,
    padding: [3]u32 = @splat(0),

    pub fn init(f: @import("finish.zig").Finish) FinishUniforms {
        return .{ .exposure = f.exposure, .tone_mapping = @intFromEnum(f.tone_mapping), .bloom = f.bloom, .saturation = f.saturation, .tint = f.tint, .contrast = f.contrast, .vignette = f.vignette };
    }
};

const testing = std.testing;

test "uniform layout matches WGSL alignment" {
    try testing.expectEqual(0, @offsetOf(Uniforms, "harmonics") % 16);
    try testing.expectEqual(0, @offsetOf(Uniforms, "point_lights") % 16);
    try testing.expectEqual(160, @offsetOf(Uniforms, "ambient"));
}

test "material layout matches WGSL alignment" {
    try testing.expectEqual(0, @sizeOf(MaterialUniforms) % 16);
    try testing.expectEqual(12, @offsetOf(MaterialUniforms, "textures"));
}

test "runs split on mesh, material and handedness and cover every instance" {
    const a = scene_mod.meshes.cube;
    const b = scene_mod.meshes.plane;
    const material: Material = .{};
    const flipped: scene_mod.Transform = .{ .scale = .init(-1, 1, 1) };
    const twice: scene_mod.Transform = .{ .scale = .init(-1, -1, 1) };
    var it: RunIterator = .{ .instances = &.{
        .{ .mesh = &a },
        .{ .mesh = &a, .transform = twice },
        .{ .mesh = &a, .transform = flipped },
        .{ .mesh = &b },
        .{ .mesh = &a },
        .{ .mesh = &a, .material = &material },
        .{ .mesh = &a, .material = &material },
    }, .split = 6 };
    try testing.expectEqual(Run{ .mesh = &a, .material = null, .mirrored = false, .first = 0, .count = 2 }, it.next().?);
    try testing.expectEqual(Run{ .mesh = &a, .material = null, .mirrored = true, .first = 2, .count = 1 }, it.next().?);
    try testing.expectEqual(Run{ .mesh = &b, .material = null, .mirrored = false, .first = 3, .count = 1 }, it.next().?);
    try testing.expectEqual(Run{ .mesh = &a, .material = null, .mirrored = false, .first = 4, .count = 1 }, it.next().?);
    try testing.expectEqual(Run{ .mesh = &a, .material = &material, .mirrored = false, .first = 5, .count = 1 }, it.next().?);
    try testing.expectEqual(Run{ .mesh = &a, .material = &material, .mirrored = false, .first = 6, .count = 1 }, it.next().?);
    try testing.expectEqual(null, it.next());

    var empty: RunIterator = .{ .instances = &.{} };
    try testing.expectEqual(null, empty.next());
}

test "vertex attributes are aligned and have distinct locations" {
    var used: u32 = 0;
    for (vertex_buffers) |buffer| {
        try testing.expectEqual(0, buffer.arrayStride % 4);
        for (buffer.attributes) |attribute| {
            try testing.expectEqual(0, attribute.offset % 4);
            const bit = @as(u32, 1) << @intCast(attribute.shaderLocation);
            try testing.expectEqual(0, used & bit);
            used |= bit;
        }
    }
}
