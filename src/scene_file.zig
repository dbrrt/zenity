//! Scenes written in ZON, Zig's notation for data. Angles are in degrees, colours linear. Files are
//! named relative to the scene. For example:
//!
//!     .{
//!         .camera = .{ .position = .{ 0, 2, 5 } },
//!         .light = .{ .direction = .{ -1, -2, -1 }, .shadow = 10 },
//!         .materials = .{ .{ .name = "gold", .shading = .physical, .metallic = 1, .roughness = 0.3 } },
//!         .objects = .{
//!             .{ .shape = .{ .sphere = .{ .radius = 1 } }, .color = .{ 1, 0.7, 0.3 }, .material = "gold" },
//!             .{ .shape = .{ .model = "chair.glb" }, .position = .{ 2, 0, 0 } },
//!         },
//!     }

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("math.zig");
const Vec3 = math.Vec3;
const scene_mod = @import("scene.zig");
const shapes = @import("shapes.zig");
const Actor = @import("Actor.zig");
const Environment = @import("Environment.zig");
const Files = @import("Files.zig");
const Finish = @import("finish.zig").Finish;
const Model = @import("Model.zig");
const TextureCache = @import("TextureCache.zig");
const load_mod = @import("load.zig");

const Triple = [3]f32;

/// What a scene file says.
pub const SceneFile = struct {
    camera: Camera,
    light: ?Light = null,
    point_lights: []const PointLight = &.{},
    area_lights: []const AreaLight = &.{},
    ambient: Triple = .{ 1, 1, 1 },
    ambient_ground: ?Triple = null,
    background: Triple = .{ 0, 0, 0 },
    surroundings: ?Surroundings = null,
    fog: ?struct { color: Triple, density: f32, falloff: f32 = 0, height: f32 = 0 } = null,
    finish: ?FinishValues = null,
    antialias: bool = true,
    shadow_map_size: u32 = 1024,
    shadow_softness: f32 = 1,
    materials: []const Material = &.{},
    objects: []const Object = &.{},

    pub const Camera = struct {
        position: Triple,
        target: Triple = .{ 0, 0, 0 },
        up: Triple = .{ 0, 1, 0 },
        fov_y: f32 = 60,
        orthographic_height: ?f32 = null,
        near: f32 = 0.1,
        far: f32 = 100,
    };

    pub const Light = struct {
        direction: Triple,
        color: Triple = .{ 1, 1, 1 },
        /// Half the angle that it covers in the sky.
        angle: f32 = 0,
        /// The size of the area with shadows.
        shadow: ?f32 = null,
        shadow_center: Triple = .{ 0, 0, 0 },
        shadow_cascades: u32 = 1,
    };

    pub const PointLight = struct {
        position: Triple,
        color: Triple = .{ 1, 1, 1 },
        range: ?f32 = null,
        radius: f32 = 0,
        glow: f32 = 0,
        casts_shadow: bool = false,
        cone: ?struct { direction: Triple, inner_angle: f32 = 0, outer_angle: f32 = 45, casts_shadow: bool = false, picture: ?[]const u8 = null, picture_up: Triple = .{ 0, 1, 0 } } = null,
    };

    pub const AreaLight = struct { position: Triple, rotation: Triple = .{ 0, 0, 0 }, size: [2]f32 = .{ 1, 1 }, color: Triple = .{ 1, 1, 1 } };

    pub const Surroundings = struct {
        /// A Radiance HDR file, or a picture.
        file: []const u8,
        intensity: f32 = 1,
        rotation: f32 = 0,
        lights: bool = true,
    };

    pub const FinishValues = struct {
        exposure: f32 = 1,
        tone_mapping: Finish.ToneMapping = .neutral,
        bloom: f32 = 0,
        tint: Triple = .{ 1, 1, 1 },
        saturation: f32 = 1,
        contrast: f32 = 1,
        vignette: f32 = 0,
    };

    pub const Material = struct {
        name: []const u8,
        shading: scene_mod.Material.Shading = .matt,
        color_texture: ?[]const u8 = null,
        emissive: Triple = .{ 0, 0, 0 },
        emissive_texture: ?[]const u8 = null,
        metallic: f32 = 0,
        roughness: f32 = 1,
        ior: f32 = 1.5,
        transmission: f32 = 0,
        specular: f32 = 1,
        specular_color: Triple = .{ 1, 1, 1 },
        bands: u32 = 3,
        metallic_roughness_texture: ?[]const u8 = null,
        normal_texture: ?[]const u8 = null,
        normal_scale: f32 = 1,
        occlusion_texture: ?[]const u8 = null,
        occlusion_strength: f32 = 1,
        double_sided: bool = false,
        alpha: union(enum) { solid, cutout: f32, blend, add } = .solid,
        opacity: f32 = 1,
    };

    pub const Object = struct {
        shape: Shape,
        position: Triple = .{ 0, 0, 0 },
        /// About X, then Y, then Z.
        rotation: Triple = .{ 0, 0, 0 },
        scale: Triple = .{ 1, 1, 1 },
        /// Multiplies the colours of models.
        color: Triple = .{ 1, 1, 1 },
        /// The name of a material. Models have their own, which this replaces.
        material: ?[]const u8 = null,
        /// Shows a model as it is at some time of one of its animations.
        pose: ?struct { clip: []const u8, time: f32 = 0 } = null,
    };

    pub const Shape = union(enum) {
        /// The name of a file.
        model: []const u8,
        cube,
        plane,
        sphere: shapes.SphereOptions,
        capsule: shapes.CapsuleOptions,
        cylinder: shapes.CylinderOptions,
        cone: shapes.ConeOptions,
        torus: shapes.TorusOptions,
    };
};

/// The result and `diagnostics` live in `arena`. `gpa` is only scratch memory for the parser.
pub fn parse(gpa: Allocator, arena: Allocator, text: [:0]const u8, diagnostics: *std.zon.parse.Diagnostics) error{ OutOfMemory, ParseZon }!SceneFile {
    @setEvalBranchQuota(10_000);
    return std.zon.parse.fromSlice(SceneFile, .{
        .gpa = gpa,
        .arena = arena,
        .source = text,
        .diagnostics = diagnostics,
    });
}

/// Leaves out what is as usual.
pub fn write(out: *std.Io.Writer, file: SceneFile) std.Io.Writer.Error!void {
    try std.zon.stringify.serialize(file, .{ .emit_default_optional_fields = false }, out);
    try out.writeByte('\n');
}

pub const Error = TextureCache.Error || shapes.Error || Environment.Error || error{
    /// An object names a material that is not in the scene.
    UnknownMaterial,
    /// A pose names an animation that the model does not have, or belongs to a simple shape.
    UnknownClip,
};

/// A scene with everything that it needs.
pub const Loaded = struct {
    arena: std.heap.ArenaAllocator.State,
    scene: scene_mod.Scene,

    pub fn deinit(l: Loaded, gpa: Allocator) void {
        l.arena.promote(gpa).deinit();
    }
};

/// Builds the scene, and loads its files. All of them must be there. The caller owns the result, which
/// does not refer to `file`.
pub fn load(gpa: Allocator, file: SceneFile, files: Files) Error!Loaded {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var temp: std.heap.ArenaAllocator = .init(gpa);
    defer temp.deinit();
    var l: Loader = .{ .a = arena.allocator(), .temp = temp.allocator(), .file = file, .files = files };
    const scene = try l.run();
    return .{ .arena = arena.state, .scene = scene };
}

const Loader = struct {
    a: Allocator,
    temp: Allocator,
    file: SceneFile,
    files: Files,
    models: std.StringHashMapUnmanaged(*const Model) = .empty,

    fn run(l: *Loader) Error!scene_mod.Scene {
        const f = l.file;
        const c = f.camera;
        var scene: scene_mod.Scene = .{
            .camera = .{
                .position = vec(c.position),
                .target = vec(c.target),
                .up = vec(c.up),
                .fov_y = radians(c.fov_y),
                .orthographic_height = c.orthographic_height,
                .near = c.near,
                .far = c.far,
            },
            .ambient = vec(f.ambient),
            .ambient_ground = if (f.ambient_ground) |v| vec(v) else null,
            .background = vec(f.background),
            .fog = if (f.fog) |v| .{ .color = vec(v.color), .density = v.density, .falloff = v.falloff, .height = v.height } else null,
            .antialias = f.antialias,
            .shadow_map_size = f.shadow_map_size,
            .shadow_softness = f.shadow_softness,
        };
        if (f.light) |v| scene.light = .{
            .direction = vec(v.direction),
            .color = vec(v.color),
            .angle = radians(v.angle),
            .shadow = if (v.shadow) |size| .{ .size = size, .center = vec(v.shadow_center), .cascades = v.shadow_cascades } else null,
        };
        if (f.finish) |v| {
            scene.finish = .{};
            const to = &scene.finish.?;
            const info = @typeInfo(SceneFile.FinishValues).@"struct";
            inline for (info.field_names, info.field_types) |field_name, field_type| {
                const value = @field(v, field_name);
                @field(to, field_name) = if (field_type == Triple) vec(value) else value;
            }
        }
        const lights = try l.a.alloc(scene_mod.PointLight, f.point_lights.len);
        var pictures: TextureCache = .{ .gpa = l.a, .temp = l.temp, .files = l.files, .missing = .fail };
        for (lights, f.point_lights) |*to, v| to.* = .{
            .position = vec(v.position),
            .color = vec(v.color),
            .range = v.range orelse std.math.inf(f32),
            .radius = v.radius,
            .glow = v.glow,
            .casts_shadow = v.casts_shadow,
            .cone = if (v.cone) |k| .{
                .direction = vec(k.direction),
                .inner_angle = radians(k.inner_angle),
                .outer_angle = radians(k.outer_angle),
                .casts_shadow = k.casts_shadow,
                .picture = if (k.picture) |name| try pictures.file(name, .{ .encoding = .srgb }) else null,
                .picture_up = vec(k.picture_up),
            } else null,
        };
        scene.point_lights = lights;
        const areas = try l.a.alloc(scene_mod.AreaLight, f.area_lights.len);
        for (areas, f.area_lights) |*to, v| to.* = .{ .position = vec(v.position), .rotation = .fromEuler(.init(radians(v.rotation[0]), radians(v.rotation[1]), radians(v.rotation[2]))), .size = v.size, .color = vec(v.color) };
        scene.area_lights = areas;
        if (f.surroundings) |s| {
            const map = try l.a.create(Environment);
            map.* = try l.environment(s.file);
            scene.surroundings = .{ .map = map, .intensity = s.intensity, .rotation = radians(s.rotation), .lights = s.lights };
        }
        scene.instances = try l.objects(try l.materials());
        return scene;
    }

    fn environment(l: *Loader, name: []const u8) Error!Environment {
        const bytes = try l.files.read(l.temp, name);
        if (std.mem.startsWith(u8, bytes, "#?")) return @import("hdr.zig").read(l.a, bytes);
        const image = try @import("Image.zig").decode(l.temp, bytes);
        return .fromTexture(l.a, image.texture());
    }

    fn materials(l: *Loader) Error![]const scene_mod.Material {
        var cache: TextureCache = .{ .gpa = l.a, .temp = l.temp, .files = l.files, .missing = .fail };
        const out = try l.a.alloc(scene_mod.Material, l.file.materials.len);
        for (out, l.file.materials) |*to, m| {
            to.* = .{
                .shading = m.shading,
                .emissive = vec(m.emissive),
                .metallic = m.metallic,
                .roughness = m.roughness,
                .ior = m.ior,
                .transmission = m.transmission,
                .specular = m.specular,
                .specular_color = vec(m.specular_color),
                .bands = m.bands,
                .normal_scale = m.normal_scale,
                .occlusion_strength = m.occlusion_strength,
                .double_sided = m.double_sided,
                .alpha = switch (m.alpha) {
                    .solid => .solid,
                    .blend => .blend,
                    .add => .add,
                    .cutout => |v| .{ .cutout = v },
                },
                .opacity = m.opacity,
            };
            inline for (scene_mod.Material.texture_fields, scene_mod.Material.texture_encodings) |field, encoding| {
                if (@field(m, field)) |name| @field(to, field) = try cache.file(name, .{ .encoding = encoding });
            }
        }
        return out;
    }

    fn objects(l: *Loader, known: []const scene_mod.Material) Error![]const scene_mod.Instance {
        var out: std.ArrayList(scene_mod.Instance) = .empty;
        for (l.file.objects) |o| {
            const material: ?*const scene_mod.Material = if (o.material) |name| for (l.file.materials, known) |m, *k| {
                if (std.mem.eql(u8, m.name, name)) break k;
            } else return error.UnknownMaterial else null;
            const r = o.rotation;
            const transform: scene_mod.Transform = .{
                .translation = vec(o.position),
                .rotation = .fromEuler(.init(radians(r[0]), radians(r[1]), radians(r[2]))),
                .scale = vec(o.scale),
            };
            if (o.shape != .model) {
                if (o.pose != null) return error.UnknownClip;
                const mesh = try l.a.create(scene_mod.Mesh);
                mesh.* = switch (o.shape) {
                    .model => unreachable,
                    .cube => scene_mod.meshes.cube,
                    .plane => scene_mod.meshes.plane,
                    inline else => |options, kind| try @field(shapes, @tagName(kind))(l.a, options),
                };
                try out.append(l.a, .{ .mesh = mesh, .transform = transform, .color = vec(o.color), .material = material });
                continue;
            }
            const model = try l.modelNamed(o.shape.model);
            const actor = try l.a.create(Actor);
            actor.* = try .init(l.a, model);
            if (o.pose) |p| {
                actor.sample(model.findClip(p.clip) orelse return error.UnknownClip, p.time);
                actor.update();
            }
            const first = out.items.len;
            try actor.collect(l.a, transform, &out);
            for (out.items[first..]) |*instance| {
                instance.color = instance.color.mul(vec(o.color));
                if (material) |m| instance.material = m;
            }
        }
        return out.items;
    }

    fn modelNamed(l: *Loader, name: []const u8) Error!*const Model {
        const entry = try l.models.getOrPut(l.temp, name);
        if (!entry.found_existing) {
            // So that a failure does not leave an entry without a model.
            errdefer l.models.removeByPtr(entry.key_ptr);
            const new = try l.a.create(Model);
            new.* = try load_mod.model(l.a, l.files, name);
            entry.value_ptr.* = new;
        }
        return entry.value_ptr.*;
    }
};

fn vec(t: Triple) Vec3 {
    return .fromArray(t);
}

fn radians(degrees: f32) f32 {
    return std.math.degreesToRadians(degrees);
}

const testing = std.testing;

const example =
    \\.{
    \\    // A camera is all that is needed.
    \\    .camera = .{ .position = .{ 0, 2, 5 }, .fov_y = 90 },
    \\    .light = .{ .direction = .{ -1, -2, -1 }, .angle = 3, .shadow = 10 },
    \\    .point_lights = .{ .{ .position = .{ 0, 3, 0 }, .cone = .{ .direction = .{ 0, -1, 0 }, .outer_angle = 30 } } },
    \\    .finish = .{ .tone_mapping = .filmic, .tint = .{ 1, 0.9, 0.8 } },
    \\    .materials = .{
    \\        .{ .name = "glass", .alpha = .blend, .opacity = 0.5 },
    \\        .{ .name = "leaf", .alpha = .{ .cutout = 0.4 }, .double_sided = true },
    \\    },
    \\    .objects = .{
    \\        .{ .shape = .{ .sphere = .{ .segments = 8, .rings = 4 } }, .material = "glass", .rotation = .{ 0, 90, 0 } },
    \\        .{ .shape = .cube, .scale = .{ 2, 2, 2 } },
    \\        .{ .shape = .{ .model = "m/a.obj" }, .color = .{ 0.5, 0.5, 0.5 } },
    \\        .{ .shape = .{ .model = "m/a.obj" }, .material = "leaf" },
    \\    },
    \\}
;

const example_files: Files.Memory = .{ .entries = &.{
    .{ .name = "m/a.obj", .bytes = "mtllib a.mtl\nv 0 0 0\nv 1 0 0\nv 0 1 0\nusemtl red\nf 1 2 3\n" },
    .{ .name = "m/a.mtl", .bytes = "newmtl red\nKd 1 0 0\n" },
} };

fn loadExample(gpa: Allocator) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const file = try parse(gpa, arena.allocator(), example, &diagnostics);
    const loaded = try load(gpa, file, example_files.files());
    defer loaded.deinit(gpa);
    const s = loaded.scene;
    try testing.expectApproxEqAbs(std.math.pi / 2.0, s.camera.fov_y, 1e-6);
    try testing.expect(s.light.?.shadow.?.size == 10 and s.finish.?.tone_mapping == .filmic and s.finish.?.tint.z == 0.8);
    try testing.expectApproxEqAbs(std.math.pi / 60.0, s.light.?.angle, 1e-6);
    try testing.expectApproxEqAbs(std.math.pi / 6.0, s.point_lights[0].cone.?.outer_angle, 1e-6);
    try testing.expectEqual(4, s.instances.len);
    try testing.expect(s.instances[0].material.?.alpha == .blend and s.instances[1].material == null);
    try testing.expect(s.instances[0].transform.rotation.rotate(.init(0, 0, 1)).distance(.init(1, 0, 0)) < 1e-6);
    try testing.expectEqual(0.4, s.instances[3].material.?.alpha.cutout);
    try testing.expect(s.instances[2].color.x < 1 and s.instances[2].mesh.triangles.len == 1);

    var fb: @import("Framebuffer.zig") = try .init(gpa, 32, 32);
    defer fb.deinit(gpa);
    var small = s;
    small.shadow_map_size = 16;
    try @import("raster.zig").render(gpa, &fb, small);
}

test "a scene is read, loaded and drawn" {
    try loadExample(testing.allocator);
}

test "nothing leaks when memory runs out" {
    try testing.checkAllAllocationFailures(testing.allocator, loadExample, .{});
}

test "written scenes read back" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const file = try parse(gpa, arena.allocator(), example, &diagnostics);
    var texts: [2]std.Io.Writer.Allocating = .{ .init(gpa), .init(gpa) };
    defer for (&texts) |*t| t.deinit();
    try write(&texts[0].writer, file);
    const text = try gpa.dupeSentinel(u8, texts[0].written(), 0);
    defer gpa.free(text);
    const again = try parse(gpa, arena.allocator(), text, &diagnostics);
    try write(&texts[1].writer, again);
    try testing.expectEqualStrings(texts[0].written(), texts[1].written());
    try testing.expect(std.mem.indexOf(u8, text, "glass") != null and std.mem.indexOf(u8, text, "roughness") == null);
}

test "mistakes are reported" {
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    try testing.expectError(error.ParseZon, parse(gpa, arena.allocator(), ".{\n .camera = .{ .position = .{ 0, 0, 1 }, .fov = 3 } }", &diagnostics));
    const message = try std.fmt.allocPrint(gpa, "{f}", .{diagnostics.fmt("scene.zon")});
    defer gpa.free(message);
    try testing.expect(std.mem.indexOf(u8, message, ":2:") != null and std.mem.indexOf(u8, message, "fov") != null);

    const camera = ".camera = .{ .position = .{ 0, 0, 1 } }";
    inline for (.{
        .{ ".{ .shape = .cube, .material = \"x\" }", error.UnknownMaterial },
        .{ ".{ .shape = .cube, .pose = .{ .clip = \"x\" } }", error.UnknownClip },
        .{ ".{ .shape = .{ .model = \"x.obj\" } }", error.FileNotFound },
        .{ ".{ .shape = .{ .model = \"../x.obj\" } }", error.FileNotFound },
        .{ ".{ .shape = .{ .sphere = .{ .radius = -1 } } }", error.InvalidShape },
    }) |c| {
        const file = try parse(gpa, arena.allocator(), ".{ " ++ camera ++ ", .objects = .{ " ++ c[0] ++ " } }", &diagnostics);
        try testing.expectError(c[1], load(gpa, file, example_files.files()));
    }
}
