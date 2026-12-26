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
    light_shadows: u32,
    sky_lights: u32,
    area_light_count: u32,
    glow_count: u32,
    /// In pixels.
    viewport: [2]f32 = .{ 1, 1 },
    /// Of `LightGrid`.
    grid_scale: f32 = 0,
    grid_offset: f32 = 0,
    /// `Environment.harmonics`.
    harmonics: [9]math.Vec4,
    /// `Fog.falloff` and `Fog.height`.
    fog_shape: math.Vec4,
    /// Without surroundings.
    background: math.Vec4,
    /// Of `Probes`.
    probe_origin: math.Vec4,
    probe_spacing: math.Vec4,
    probe_inverse: math.Vec4,
    probe_counts: [4]u32,
    /// `Scene.glowingLights`.
    glowing: [Scene.max_glowing_lights]u32,
    shadows: [shadows.max_shadows]shadows.Projection,
    area_lights: [Scene.max_area_lights]AreaLight,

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
        /// Index in `Scene.lightPictures`, or -1 without a picture.
        picture: i32 = -1,
        /// `radius` and `glow`.
        radius: f32,
        glow: f32,
        /// `Cone.pictureAxes`.
        picture_right: math.Vec4,
        picture_up: math.Vec4,
    };

    /// Matches `AreaLight` in shader.wgsl.
    pub const AreaLight = extern struct { corners: [4]math.Vec4, color: math.Vec4 };

    /// What the GPU knows of each of `scene.point_lights`. `scene` must have passed `validateLighting`.
    pub fn pointLights(gpa: std.mem.Allocator, scene: Scene, list: *const shadows.List) (std.mem.Allocator.Error || error{TooManyLights})![]PointLight {
        const pictures = try scene.lightPictures();
        const out = try gpa.alloc(PointLight, scene.point_lights.len);
        for (out, scene.point_lights, 0..) |*to, from, i| {
            const cone = if (from.cone) |c| c.scaleAndOffset() else .{ 0, 1 };
            to.* = .{
                .position = from.position,
                .inverse_range = 1 / from.range,
                .color = from.color,
                .cone_scale = cone[0],
                .cone_direction = if (from.cone) |c| c.direction.normalize() else .zero,
                .cone_offset = cone[1],
                .shadow = if (list.of_point_light[i]) |s| s else -1,
                .radius = from.radius,
                .glow = from.glow,
                .picture_right = pad(.zero),
                .picture_up = pad(.zero),
            };
            if (from.cone) |c| if (c.picture) |t| {
                to.picture = @intCast(std.mem.indexOfScalar(?*const @import("Texture.zig"), &pictures, t).?);
                const right, const up = c.pictureAxes();
                to.picture_right = pad(right);
                to.picture_up = pad(up);
            };
        }
        return out;
    }

    /// `scene` must have passed `validateLighting`.
    pub fn init(scene: Scene, aspect: f32, list: *const shadows.List) error{ InvalidCamera, TooManyLights }!Uniforms {
        const glowing = try scene.glowingLights();
        const light: scene_mod.DirectionalLight = scene.light orelse .{ .direction = .zero, .color = .zero };
        var area_lights = std.mem.zeroes([Scene.max_area_lights]AreaLight);
        for (area_lights[0..scene.area_lights.len], scene.area_lights) |*to, from| {
            to.color = pad(from.color);
            for (&to.corners, from.corners()) |*c, p| c.* = pad(p);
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
            .fog_shape = if (scene.fog) |f| .init(f.falloff, f.height, 0, 0) else pad(.zero),
            .background = if (scene.surroundings == null) pad(scene.background) else pad(.zero),
            .glowing = glowing.items,
            .glow_count = @intCast(glowing.len),
            .probe_origin = if (scene.probes) |p| pad(p.origin) else pad(.zero),
            .probe_spacing = if (scene.probes) |p| pad(p.spacing) else pad(.zero),
            .probe_inverse = if (scene.probes) |p| pad(p.inverseSpacing()) else pad(.zero),
            .probe_counts = if (scene.probes) |p| p.counts ++ .{0} else @splat(0),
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
            .area_light_count = @intCast(scene.area_lights.len),
            .area_lights = area_lights,
            .light_shadows = @intCast(list.of_light),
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
    occlusion_strength: f32,
    reflectance: math.Vec3,
    grazing: f32,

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
            .occlusion_strength = material.occlusion_strength,
            .reflectance = material.reflectance(),
            .grazing = material.specular,
            .bands = if (material.shading == .toon) @floatFromInt(material.bands) else 0,
            .alpha_cutoff = switch (material.alpha) {
                .solid => -1,
                .blend, .add => 0,
                .cutout => |limit| limit,
            },
        };
    }
};

pub const Run = @import("gather.zig").Run;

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

const Packed = @import("gather.zig").Packed;
/// How the vertex shader reads `Vertex` and `Packed` slices.
pub const vertex_buffers = [_]VertexBuffer{
    .{ .arrayStride = @sizeOf(Vertex), .attributes = &.{
        .{ .shaderLocation = 0, .format = "float32x3", .offset = @offsetOf(Vertex, "position") },
        .{ .shaderLocation = 1, .format = "float32x3", .offset = @offsetOf(Vertex, "normal") },
        .{ .shaderLocation = 6, .format = "float32x2", .offset = @offsetOf(Vertex, "uv") },
        .{ .shaderLocation = 7, .format = "unorm8x4", .offset = @offsetOf(Vertex, "color") },
    } },
    .{ .arrayStride = @sizeOf(Packed), .stepMode = "instance", .attributes = &.{
        .{ .shaderLocation = 2, .format = "float32x3", .offset = @offsetOf(Packed, "translation") },
        .{ .shaderLocation = 3, .format = "snorm16x4", .offset = @offsetOf(Packed, "small") + @offsetOf(Packed.Small, "rotation") },
        .{ .shaderLocation = 4, .format = "float32x3", .offset = @offsetOf(Packed, "scale") },
        .{ .shaderLocation = 5, .format = "float16x4", .offset = @offsetOf(Packed, "small") + @offsetOf(Packed.Small, "color") },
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

/// `Finish` in finish.wgsl.
/// What has an effect on the pixels of a material in a scene. Each combination has a shader of its own.
/// The names are those of the constants in shader.wgsl.
pub const Traits = struct {
    /// Of the material: one bit for each of `MaterialUniforms.slots` that is set.
    TEXTURES: u32 = 0,
    SHADING: Material.Shading = .matt,
    CUTOUT: bool = false,
    ADDS: bool = false,
    /// Of the scene.
    FOG: bool = true,
    SKY_LIGHTS: bool = false,
    SUN_SHADOW: bool = false,
    POINT_LIGHTS: bool = false,
    POINT_SHADOWS: bool = false,
    /// Whether a light with shadows has a size.
    WIDE_LIGHTS: bool = false,
    AREA_LIGHTS: bool = false,
    LIGHT_PICTURES: bool = false,
    GLOW: bool = false,
    PROBES: bool = false,

    /// Only what the scene decides.
    pub fn ofScene(scene: Scene) Traits {
        var t: Traits = .{
            .FOG = scene.fog != null,
            .PROBES = scene.probes != null,
            .GLOW = if (scene.glowingLights()) |g| g.len > 0 else |_| false,
            .SKY_LIGHTS = if (scene.surroundings) |s| s.lights else false,
            .SUN_SHADOW = if (scene.light) |l| l.shadow != null else false,
            .POINT_LIGHTS = scene.point_lights.len > 0,
            .AREA_LIGHTS = scene.area_lights.len > 0,
        };
        if (scene.light) |l| t.WIDE_LIGHTS = l.shadow != null and l.angle > 0;
        for (scene.point_lights) |l| {
            const shadow = if (l.cone) |c| c.casts_shadow else l.casts_shadow;
            t.WIDE_LIGHTS = t.WIDE_LIGHTS or (shadow and l.radius > 0);
            t.POINT_SHADOWS = t.POINT_SHADOWS or shadow;
            if (l.cone) |c| t.LIGHT_PICTURES = t.LIGHT_PICTURES or c.picture != null;
        }
        return t;
    }

    pub fn with(t: Traits, material: Material) Traits {
        var out = t;
        const uniforms: MaterialUniforms = .init(material);
        out.TEXTURES = uniforms.textures;
        out.SHADING = material.shading;
        out.CUTOUT = material.alpha == .cutout;
        out.ADDS = material.alpha == .add;
        // Without light, the rest makes no difference.
        if (material.shading == .unlit) out = .{ .TEXTURES = out.TEXTURES, .SHADING = .unlit, .CUTOUT = out.CUTOUT, .ADDS = out.ADDS, .FOG = t.FOG, .GLOW = t.GLOW, .LIGHT_PICTURES = t.GLOW and t.LIGHT_PICTURES };
        return out;
    }

    /// WebGPU wants numbers.
    pub fn jsonStringify(t: Traits, jw: anytype) !void {
        try jw.beginObject();
        const info = @typeInfo(Traits).@"struct";
        inline for (info.field_names, info.field_types) |field_name, field_type| {
            try jw.objectField(field_name);
            const value = @field(t, field_name);
            try jw.write(switch (field_type) {
                bool => @intFromBool(value),
                u32 => value,
                else => @backingInt(value),
            });
        }
        try jw.endObject();
    }
};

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
        return .{ .exposure = f.exposure, .tone_mapping = @backingInt(f.tone_mapping), .bloom = f.bloom, .saturation = f.saturation, .tint = f.tint, .contrast = f.contrast, .vignette = f.vignette };
    }
};

const testing = std.testing;

test "uniform layout matches WGSL alignment" {
    try testing.expectEqual(0, @offsetOf(Uniforms, "harmonics") % 16);
    try testing.expectEqual(0, @offsetOf(Uniforms.PointLight, "picture_right") % 16);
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

test "shader variants depend on what matters, and name constants that exist" {
    const texture: @import("Texture.zig") = .{ .width = 1, .height = 1, .pixels = &.{@splat(255)} };
    const camera: scene_mod.Camera = .{ .position = .one };
    const plain: Traits = .ofScene(.{ .camera = camera });
    try testing.expectEqual(Traits{ .FOG = false }, plain);
    const lit: Traits = .ofScene(.{ .camera = camera, .light = .{ .direction = .one, .shadow = .{} }, .point_lights = &.{ .{ .position = .one, .cone = .{ .direction = .one, .casts_shadow = true } }, .{ .position = .one } } });
    try testing.expect(lit.SUN_SHADOW and lit.POINT_LIGHTS and lit.POINT_SHADOWS);
    try testing.expect(!lit.WIDE_LIGHTS);
    try testing.expect(Traits.ofScene(.{ .camera = camera, .light = .{ .direction = .one, .angle = 0.1, .shadow = .{} } }).WIDE_LIGHTS);
    try testing.expect(!Traits.ofScene(.{ .camera = camera, .point_lights = &.{.{ .position = .one, .radius = 1 }} }).WIDE_LIGHTS);
    try testing.expectEqual(plain.with(.{ .shading = .unlit }), lit.with(.{ .shading = .unlit }));
    const leaf = lit.with(.{ .alpha = .{ .cutout = 0.5 }, .normal_texture = &texture });
    try testing.expect(leaf.CUTOUT and leaf.TEXTURES == 8);

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try std.json.Stringify.value(leaf, .{}, &out.writer);
    try testing.expectEqualStrings("{\"TEXTURES\":8,\"SHADING\":0,\"CUTOUT\":1,\"ADDS\":0,\"FOG\":0,\"SKY_LIGHTS\":0,\"SUN_SHADOW\":1,\"POINT_LIGHTS\":1,\"POINT_SHADOWS\":1,\"WIDE_LIGHTS\":0,\"AREA_LIGHTS\":0,\"LIGHT_PICTURES\":0,\"GLOW\":0,\"PROBES\":0}", out.written());
    const shader = @embedFile("web/shader.wgsl");
    inline for (@typeInfo(Traits).@"struct".field_names) |field_name| {
        try testing.expect(std.mem.indexOf(u8, shader, "\noverride " ++ field_name ++ " = ") != null);
    }
}

test "shaders do not use names that WGSL reserves" {
    // From "Reserved Words" in the WGSL specification.
    const reserved =
        \\NULL Self abstract active alignas alignof as asm asm_fragment async attribute auto await become cast
        \\catch class co_await co_return co_yield coherent column_major common compile compile_fragment
        \\concept const_cast consteval constexpr constinit crate debugger decltype delete demote
        \\demote_to_helper do dynamic_cast enum explicit export extends extern external fallthrough filter
        \\final finally friend from fxgroup get goto groupshared highp impl implements import inline
        \\instanceof interface layout lowp macro macro_rules match mediump meta mod module move mut mutable
        \\namespace new nil noexcept noinline nointerpolation non_coherent noncoherent noperspective null
        \\nullptr of operator package packoffset partial pass patch pixelfragment precise precision premerge
        \\priv protected pub public readonly ref regardless register reinterpret_cast require resource
        \\restrict self set shared sizeof smooth snorm static static_assert static_cast std subroutine super
        \\target template this thread_local throw trait try type typedef typeid typename typeof union unless
        \\unorm unsafe unsized use using varying virtual volatile wgsl where with writeonly yield
    ;
    inline for (.{ "shader", "finish", "deform", "cull", "spray" }) |name| {
        var lines = std.mem.splitScalar(u8, @embedFile("web/" ++ name ++ ".wgsl"), '\n');
        while (lines.next()) |line| {
            const code = line[0 .. std.mem.indexOf(u8, line, "//") orelse line.len];
            var words = std.mem.tokenizeAny(u8, code, " \t.,;:()[]{}<>+-*/%&|!=@");
            while (words.next()) |word| {
                var bad = std.mem.tokenizeAny(u8, reserved, " \n");
                while (bad.next()) |r| if (std.mem.eql(u8, word, r)) {
                    std.debug.print("{s}.wgsl uses {s}: {s}\n", .{ name, word, line });
                    return error.TestUnexpectedResult;
                };
            }
        }
    }
}
