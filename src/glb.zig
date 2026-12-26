//! Writes models as binary glTF files (.glb), which most 3D programs can open.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("math.zig");
const Vec3 = math.Vec3;
const scene = @import("scene.zig");
const Texture = @import("Texture.zig");
const Framebuffer = @import("Framebuffer.zig");
const Model = @import("Model.zig");
const png = @import("png.zig");

pub const WriteError = std.Io.Writer.Error || Allocator.Error || error{ModelTooLarge};

/// Does not flush `out`. `gpa` is used only for temporary memory. Toon and matt materials become
/// rough physical ones, since the format knows no others.
pub fn write(gpa: Allocator, out: *std.Io.Writer, model: Model) WriteError!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var w: Writer = .{ .a = arena.allocator(), .model = model };
    const json = try w.document();
    const json_len = std.mem.alignForward(usize, json.len, 4);
    const binary = w.binary.items;
    const total = 12 + 8 + json_len + 8 + binary.len;
    if (total > std.math.maxInt(u32)) return error.ModelTooLarge;
    try out.writeAll("glTF");
    for ([_]usize{ 2, total, json_len }) |v| try out.writeInt(u32, @intCast(v), .little);
    try out.writeAll("JSON");
    try out.writeAll(json);
    try out.splatByteAll(' ', json_len - json.len);
    try out.writeInt(u32, @intCast(binary.len), .little);
    try out.writeAll("BIN\x00");
    try out.writeAll(binary);
}

// The format's structures. Fields that are null are left out of the file.
const View = struct { buffer: u32 = 0, byteOffset: usize, byteLength: usize };
const Accessor = struct {
    bufferView: usize,
    componentType: u32,
    normalized: ?bool = null,
    count: usize,
    type: []const u8,
    min: ?[3]f32 = null,
    max: ?[3]f32 = null,
};
const Attributes = struct { POSITION: usize, NORMAL: usize, TEXCOORD_0: usize, COLOR_0: ?usize };
const Primitive = struct { attributes: Attributes, indices: usize, material: ?usize };
const TextureInfo = struct { index: usize, scale: ?f32 = null, strength: ?f32 = null };
const Empty = struct {};
const Material = struct {
    pbrMetallicRoughness: struct {
        baseColorFactor: [4]f32,
        metallicFactor: f32,
        roughnessFactor: f32,
        baseColorTexture: ?TextureInfo,
        metallicRoughnessTexture: ?TextureInfo,
    },
    normalTexture: ?TextureInfo,
    occlusionTexture: ?TextureInfo,
    emissiveTexture: ?TextureInfo,
    emissiveFactor: [3]f32,
    alphaMode: []const u8,
    alphaCutoff: ?f32,
    doubleSided: bool,
    extensions: struct {
        KHR_materials_unlit: ?Empty,
        KHR_materials_emissive_strength: ?struct { emissiveStrength: f32 },
        KHR_materials_ior: ?struct { ior: f32 },
        KHR_materials_transmission: ?struct { transmissionFactor: f32 },
        KHR_materials_specular: ?struct { specularFactor: f32, specularColorFactor: [3]f32 },
    },
};
const Sampler = struct { magFilter: u32, minFilter: u32, wrapS: u32, wrapT: u32 };
const Camera = struct {
    type: []const u8,
    perspective: ?struct { yfov: f32, znear: f32, zfar: f32 } = null,
    orthographic: ?struct { xmag: f32, ymag: f32, znear: f32, zfar: f32 } = null,
};
const Light = struct {
    type: []const u8,
    color: [3]f32,
    intensity: f32,
    range: ?f32 = null,
    spot: ?struct { innerConeAngle: f32, outerConeAngle: f32 } = null,
};
const Node = struct {
    name: ?[]const u8,
    children: ?[]const usize = null,
    mesh: ?usize = null,
    camera: ?usize = null,
    translation: [3]f32,
    rotation: [4]f32,
    scale: [3]f32,
    extensions: ?struct { KHR_lights_punctual: struct { light: usize } } = null,
};

/// The format does not allow empty lists.
fn some(list: anytype) ?@TypeOf(list) {
    return if (list.len > 0) list else null;
}

const Writer = struct {
    a: Allocator,
    model: Model,
    binary: std.ArrayList(u8) = .empty,
    views: std.ArrayList(View) = .empty,
    accessors: std.ArrayList(Accessor) = .empty,
    materials: std.AutoArrayHashMapUnmanaged(MaterialKey, Material) = .empty,
    textures: std.AutoArrayHashMapUnmanaged(*const Texture, void) = .empty,

    /// The format keeps the colour in the material.
    const MaterialKey = struct { material: ?*const scene.Material, color: [3]u32 };

    fn document(w: *Writer) WriteError![]const u8 {
        const m = w.model;
        const geometry = try w.a.alloc(Primitive, m.meshes.len);
        for (geometry, m.meshes) |*g, mesh| g.* = try w.addMesh(mesh);

        // A node has one mesh, made of all of its parts.
        const nodes = try w.a.alloc(Node, m.nodes.len);
        const primitives = try w.a.alloc(std.ArrayList(Primitive), m.nodes.len);
        const children = try w.a.alloc(std.ArrayList(usize), m.nodes.len);
        @memset(primitives, .empty);
        @memset(children, .empty);
        for (m.parts) |p| {
            var primitive = geometry[p.mesh - m.meshes.ptr];
            if (p.mesh.triangles.len == 0 or p.mesh.vertices.len == 0) continue;
            primitive.material = try w.addMaterial(p.material, p.color);
            try primitives[p.node].append(w.a, primitive);
        }
        var roots: std.ArrayList(usize) = .empty;
        for (m.nodes, 0..) |n, i| try (if (n.parent) |p| &children[p] else &roots).append(w.a, i);
        const Group = struct { primitives: []const Primitive };
        var meshes: std.ArrayList(Group) = .empty;
        for (nodes, m.nodes, primitives, children) |*to, from, p, c| {
            to.* = .{
                .name = some(from.name),
                .children = some(@as([]const usize, c.items)),
                .translation = from.transform.translation.toArray(),
                .rotation = math.sameBytes([4]f32, from.transform.rotation.normalize()),
                .scale = from.transform.scale.toArray(),
            };
            if (p.items.len == 0) continue;
            to.mesh = meshes.items.len;
            try meshes.append(w.a, .{ .primitives = p.items });
        }

        // Nodes hold one camera and one light, so more of them get nodes of their own.
        var all_nodes: std.ArrayList(Node) = .fromOwnedSlice(nodes);
        const cameras = try w.a.alloc(Camera, m.cameras.len);
        const lights = try w.a.alloc(Light, m.lights.len);
        const extra = Node{ .name = null, .translation = .{ 0, 0, 0 }, .rotation = .{ 0, 0, 0, 1 }, .scale = .{ 1, 1, 1 } };
        for (cameras, m.cameras, 0..) |*to, from, i| {
            to.* = camera(from.lens);
            try children[from.node].append(w.a, all_nodes.items.len);
            var node = extra;
            node.camera = i;
            try all_nodes.append(w.a, node);
        }
        for (lights, m.lights, 0..) |*to, from, i| {
            to.* = light(from);
            try children[from.node].append(w.a, all_nodes.items.len);
            var node = extra;
            node.extensions = .{ .KHR_lights_punctual = .{ .light = i } };
            try all_nodes.append(w.a, node);
        }
        for (all_nodes.items[0..m.nodes.len], children) |*node, c| node.children = some(@as([]const usize, c.items));

        const Image = struct { bufferView: usize, mimeType: []const u8 = "image/png" };
        const images = try w.a.alloc(Image, w.textures.count());
        const samplers = try w.a.alloc(Sampler, images.len);
        const Reference = struct { source: usize, sampler: usize };
        const references = try w.a.alloc(Reference, images.len);
        for (images, samplers, references, w.textures.keys(), 0..) |*image, *s, *reference, t, i| {
            image.* = .{ .bufferView = try w.addImage(t.*) };
            const nearest = t.filter == .nearest;
            s.* = .{
                .magFilter = if (nearest) 9728 else 9729,
                .minFilter = if (t.levels > 1) 9987 else if (nearest) 9728 else 9729,
                .wrapS = wrap(t.wrap_u),
                .wrapT = wrap(t.wrap_v),
            };
            reference.* = .{ .source = i, .sampler = i };
        }

        var used: std.ArrayList([]const u8) = .empty;
        if (lights.len > 0) try used.append(w.a, "KHR_lights_punctual");
        var has_unlit = false;
        var has_strength = false;
        for (w.materials.values()) |v| {
            has_unlit = has_unlit or v.extensions.KHR_materials_unlit != null;
            has_strength = has_strength or v.extensions.KHR_materials_emissive_strength != null;
        }
        if (has_unlit) try used.append(w.a, "KHR_materials_unlit");
        if (has_strength) try used.append(w.a, "KHR_materials_emissive_strength");

        const LightList = struct { KHR_lights_punctual: struct { lights: []const Light } };
        const Buffer = struct { byteLength: usize };
        return std.json.Stringify.valueAlloc(w.a, .{
            .asset = .{ .version = "2.0", .generator = "Zenity" },
            .extensionsUsed = some(@as([]const []const u8, used.items)),
            .scene = 0,
            .scenes = .{.{ .nodes = some(@as([]const usize, roots.items)) }},
            .nodes = some(@as([]const Node, all_nodes.items)),
            .meshes = some(@as([]const Group, meshes.items)),
            .materials = some(@as([]const Material, w.materials.values())),
            .textures = some(@as([]const Reference, references)),
            .images = some(@as([]const Image, images)),
            .samplers = some(@as([]const Sampler, samplers)),
            .cameras = some(@as([]const Camera, cameras)),
            .extensions = if (lights.len > 0) @as(?LightList, .{ .KHR_lights_punctual = .{ .lights = lights } }) else null,
            .accessors = some(@as([]const Accessor, w.accessors.items)),
            .bufferViews = some(@as([]const View, w.views.items)),
            .buffers = if (w.binary.items.len > 0) @as(?[]const Buffer, &.{.{ .byteLength = w.binary.items.len }}) else null,
        }, .{ .emit_null_optional_fields = false });
    }

    fn wrap(mode: Texture.Wrap) u32 {
        return switch (mode) {
            .repeat => 10497,
            .clamp => 33071,
            .mirror => 33648,
        };
    }

    fn camera(c: scene.Camera) Camera {
        if (c.orthographic_height) |height| return .{
            .type = "orthographic",
            // The width depends on the window, but the file needs one.
            .orthographic = .{ .xmag = height / 2, .ymag = height / 2, .znear = c.near, .zfar = c.far },
        };
        return .{ .type = "perspective", .perspective = .{ .yfov = c.fov_y, .znear = c.near, .zfar = c.far } };
    }

    /// The file keeps brightness apart from colours, which go up to 1.
    fn split(color: Vec3) struct { [3]f32, f32 } {
        const brightest = color.maxAbs();
        if (brightest <= 1) return .{ color.toArray(), 1 };
        return .{ color.scale(1 / brightest).toArray(), brightest };
    }

    fn light(l: Model.Light) Light {
        const color, const strength = split(l.color);
        var out: Light = .{ .type = @tagName(l.kind), .color = color, .intensity = strength * std.math.pi };
        const range = switch (l.kind) {
            .directional => std.math.inf(f32),
            inline .point, .spot => |v| v.range,
        };
        if (std.math.isFinite(range)) out.range = range;
        if (l.kind == .spot) out.spot = .{ .innerConeAngle = l.kind.spot.inner_angle, .outerConeAngle = l.kind.spot.outer_angle };
        return out;
    }

    fn addMaterial(w: *Writer, material: ?*const scene.Material, color: Vec3) Allocator.Error!usize {
        const entry = try w.materials.getOrPut(w.a, .{ .material = material, .color = @bitCast(color.toArray()) });
        if (entry.found_existing) return entry.index;
        const m: scene.Material = if (material) |m| m.* else .{};
        const emissive, const strength = split(m.emissive);
        var infos: [scene.Material.texture_fields.len]?TextureInfo = @splat(null);
        inline for (&infos, scene.Material.texture_fields) |*info, field| if (@field(m, field)) |t| {
            info.* = .{ .index = (try w.textures.getOrPut(w.a, t)).index };
        };
        if (infos[3]) |*normal| normal.scale = m.normal_scale;
        if (infos[4]) |*occlusion| occlusion.strength = m.occlusion_strength;
        const physical = m.shading == .physical;
        entry.value_ptr.* = .{
            .pbrMetallicRoughness = .{
                .baseColorFactor = .{ color.x, color.y, color.z, m.opacity },
                .metallicFactor = if (physical) m.metallic else 0,
                .roughnessFactor = if (physical) m.roughness else 1,
                .baseColorTexture = infos[0],
                .metallicRoughnessTexture = infos[2],
            },
            .normalTexture = infos[3],
            .occlusionTexture = infos[4],
            .emissiveTexture = infos[1],
            .emissiveFactor = emissive,
            .alphaMode = switch (m.alpha) {
                .solid => "OPAQUE",
                .cutout => "MASK",
                // The format has no name for adding.
                .blend, .add => "BLEND",
            },
            .alphaCutoff = if (m.alpha == .cutout) m.alpha.cutout else null,
            .doubleSided = m.double_sided,
            .extensions = .{
                .KHR_materials_unlit = if (m.shading == .unlit) .{} else null,
                .KHR_materials_emissive_strength = if (strength > 1) .{ .emissiveStrength = strength } else null,
                .KHR_materials_transmission = if (m.transmission != 0) .{ .transmissionFactor = m.transmission } else null,
                .KHR_materials_ior = if (m.ior != 1.5) .{ .ior = m.ior } else null,
                .KHR_materials_specular = if (m.specular != 1 or !std.meta.eql(m.specular_color, .one)) .{ .specularFactor = m.specular, .specularColorFactor = m.specular_color.toArray() } else null,
            },
        };
        return entry.index;
    }

    fn addView(w: *Writer, start: usize) Allocator.Error!usize {
        try w.views.append(w.a, .{ .byteOffset = start, .byteLength = w.binary.items.len - start });
        while (w.binary.items.len % 4 != 0) try w.binary.append(w.a, 0);
        return w.views.items.len - 1;
    }

    fn addImage(w: *Writer, t: Texture) WriteError!usize {
        const start = w.binary.items.len;
        var out: std.Io.Writer.Allocating = .fromArrayList(w.a, &w.binary);
        const full = t.pixels[0 .. @as(usize, t.width) * t.height];
        // Only read from.
        const fb: Framebuffer = .{ .width = t.width, .height = t.height, .pixels = @constCast(full), .depth = &.{} };
        png.write(w.a, &out.writer, fb) catch return error.OutOfMemory;
        w.binary = out.toArrayList();
        return w.addView(start);
    }

    fn addNumbers(w: *Writer, comptime T: type, vertices: []const scene.Vertex, comptime field: []const u8, accessor: Accessor) Allocator.Error!usize {
        const start = w.binary.items.len;
        for (vertices) |v| {
            const value: T = math.sameBytes(T, @field(v, field));
            for (value) |c| {
                const Raw = @Int(.unsigned, @bitSizeOf(@TypeOf(c)));
                try w.binary.appendSlice(w.a, &std.mem.toBytes(std.mem.nativeToLittle(Raw, @bitCast(c))));
            }
        }
        var out = accessor;
        out.bufferView = try w.addView(start);
        out.count = vertices.len;
        try w.accessors.append(w.a, out);
        return w.accessors.items.len - 1;
    }

    fn addMesh(w: *Writer, mesh: scene.Mesh) Allocator.Error!Primitive {
        const v = mesh.vertices;
        // Not used, because empty meshes are left out.
        if (v.len == 0 or mesh.triangles.len == 0) return .{ .attributes = .{ .POSITION = 0, .NORMAL = 0, .TEXCOORD_0 = 0, .COLOR_0 = null }, .indices = 0, .material = null };
        var low = v[0].position;
        var high = low;
        var colored = false;
        for (v) |vertex| {
            low = low.min(vertex.position);
            high = high.max(vertex.position);
            colored = colored or @as(u32, @bitCast(vertex.color)) != 0xffffffff;
        }
        const floats: Accessor = .{ .bufferView = 0, .componentType = 5126, .count = 0, .type = "VEC3" };
        var positions = floats;
        positions.min = low.toArray();
        positions.max = high.toArray();
        var uvs = floats;
        uvs.type = "VEC2";
        const colors: Accessor = .{ .bufferView = 0, .componentType = 5121, .normalized = true, .count = 0, .type = "VEC4" };
        const attributes: Attributes = .{
            .POSITION = try w.addNumbers([3]f32, v, "position", positions),
            .NORMAL = try w.addNumbers([3]f32, v, "normal", floats),
            .TEXCOORD_0 = try w.addNumbers([2]f32, v, "uv", uvs),
            .COLOR_0 = if (colored) try w.addNumbers([4]u8, v, "color", colors) else null,
        };
        const start = w.binary.items.len;
        for (mesh.triangles) |t| for (t) |i| {
            try w.binary.appendSlice(w.a, &std.mem.toBytes(std.mem.nativeToLittle(u32, i)));
        };
        try w.accessors.append(w.a, .{
            .bufferView = try w.addView(start),
            .componentType = 5125,
            .count = mesh.triangles.len * 3,
            .type = "SCALAR",
        });
        return .{ .attributes = attributes, .indices = w.accessors.items.len - 1, .material = null };
    }
};

const testing = std.testing;

fn roundTrip(gpa: Allocator) !void {
    const shapes = @import("shapes.zig");
    const sphere = try shapes.sphere(gpa, .{ .segments = 8, .rings = 4 });
    defer sphere.deinit(gpa);
    const texture: Texture = .{ .width = 2, .height = 2, .pixels = &.{ .{ 1, 2, 3, 4 }, .{ 5, 6, 7, 8 }, .{ 9, 10, 11, 12 }, .{ 13, 14, 15, 16 } }, .filter = .nearest, .wrap_u = .clamp };
    const shiny: scene.Material = .{ .shading = .physical, .metallic = 0.5, .roughness = 0.25, .color_texture = &texture, .occlusion_texture = &texture, .occlusion_strength = 0.5, .ior = 1.25, .transmission = 0.75, .specular = 0.5, .specular_color = .init(1, 0.5, 0.25), .emissive = .init(0, 6, 3), .double_sided = true };
    const see_through: scene.Material = .{ .shading = .unlit, .alpha = .blend, .opacity = 0.5 };
    const tilt: math.Quat = .fromAxisAngle(.init(1, 2, 3), 1);
    var built = try Model.fromInstances(gpa, &.{
        .{ .mesh = &sphere, .material = &shiny, .color = .init(0.5, 0.25, 1), .transform = .{ .translation = .init(1, 2, 3), .rotation = tilt } },
        .{ .mesh = &scene.meshes.cube, .material = &see_through, .transform = .{ .scale = .init(1, 2, -3) } },
        .{ .mesh = &sphere },
    });
    defer built.deinit(gpa);
    built.cameras = &.{.{ .node = 1, .lens = .{ .position = .zero, .fov_y = 0.75, .near = 0.5, .far = 50 } }};
    built.lights = &.{
        .{ .node = 0, .kind = .directional, .color = .init(4, 2, 0) },
        .{ .node = 0, .kind = .{ .spot = .{ .range = 7, .outer_angle = 0.5 } } },
    };
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    write(gpa, &out.writer, built) catch |err| return if (err == error.WriteFailed) error.OutOfMemory else err;

    const read_back = try @import("gltf.zig").read(gpa, out.written(), .{ .missing = .fail });
    defer read_back.deinit(gpa);
    const before = try built.place(gpa, .{});
    defer before.deinit(gpa);
    const after = try read_back.place(gpa, .{});
    defer after.deinit(gpa);
    try testing.expectEqual(3, after.instances.len);
    for (before.instances, after.instances) |a, b| {
        try testing.expectEqualSlices([3]u32, a.mesh.triangles, b.mesh.triangles);
        for (a.mesh.vertices, b.mesh.vertices) |v, u| {
            // Normals are brought to length 1 when reading.
            try testing.expect(v.normal.distance(u.normal) < 1e-6);
            try testing.expectEqualDeep(.{ v.position, v.uv, v.color }, .{ u.position, u.uv, u.color });
        }
        try testing.expectEqual(a.color, b.color);
        const c: [16]f32 = math.sameBytes([16]f32, a.transform.matrix());
        const d: [16]f32 = math.sameBytes([16]f32, b.transform.matrix());
        for (c, d) |x, y| try testing.expectApproxEqAbs(x, y, 1e-5);
    }
    const first = after.instances[2].material.?;
    try testing.expect(first.metallic == 0.5 and first.roughness == 0.25 and first.double_sided);
    try testing.expect(first.emissive.distance(shiny.emissive) < 1e-5);
    const t = first.color_texture.?;
    try testing.expectEqualSlices([4]u8, texture.pixels, t.pixels[0..4]);
    try testing.expect(t.filter == .nearest and t.wrap_u == .clamp and t.wrap_v == .repeat);
    try testing.expect(first.occlusion_strength == 0.5 and first.occlusion_texture.?.encoding == .linear);
    try testing.expect(first.ior == 1.25 and first.transmission == 0.75 and first.specular == 0.5 and std.meta.eql(first.specular_color, shiny.specular_color));
    const second = after.instances[1].material.?;
    try testing.expect(second.shading == .unlit and second.alpha == .blend and second.opacity == 0.5);
    try testing.expectEqual(0.75, after.cameras[0].fov_y);
    try testing.expect(after.directional_lights[0].color.distance(.init(4, 2, 0)) < 1e-5);
    try testing.expect(after.point_lights[0].range == 7 and after.point_lights[0].position.distance(.init(1, 2, 3)) < 1e-5);
}

test "what is written reads back the same" {
    try testing.checkAllAllocationFailures(testing.allocator, roundTrip, .{});
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try write(testing.allocator, &out.writer, .{ .arena = .{} });
    (try @import("gltf.zig").read(testing.allocator, out.written(), .{})).deinit(testing.allocator);
}
