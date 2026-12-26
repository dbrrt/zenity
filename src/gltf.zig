//! Reads glTF 2.0 files, both the text form (.gltf) and the binary form (.glb).

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("math.zig");
const Vec3 = math.Vec3;
const scene_mod = @import("scene.zig");
const Vertex = scene_mod.Vertex;
const Mesh = scene_mod.Mesh;
const Transform = scene_mod.Transform;
const mesh_tools = @import("mesh_tools.zig");
const Texture = @import("Texture.zig");
const animation = @import("animation.zig");
const skinning = @import("skinning.zig");
const Influence = skinning.Influence;
const Skin = skinning.Skin;
const Shape = @import("morphing.zig").Shape;
const Model = @import("Model.zig");
const Files = @import("Files.zig");
const TextureCache = @import("TextureCache.zig");

pub const Options = struct {
    /// Where buffers and textures are that are not inside the file.
    files: ?Files = null,
    /// What to do about textures that cannot be found. Missing buffers are always an error.
    missing: TextureCache.Missing = .ignore,
    /// Which of the file's scenes to read. By default the one that the file suggests.
    scene: ?u32 = null,
};

pub const Error = TextureCache.Error;

/// The caller owns the result. Points and lines are left out.
pub fn read(gpa: Allocator, bytes: []const u8, options: Options) Error!Model {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var temp: std.heap.ArenaAllocator = .init(gpa);
    defer temp.deinit();

    const text, const binary = try splitGlb(bytes);
    const doc = std.json.parseFromSliceLeaky(Document, temp.allocator(), text, .{ .ignore_unknown_fields = true }) catch |err|
        return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidModel;
    if (!std.mem.startsWith(u8, doc.asset.version, "2.")) return error.UnsupportedModel;
    for (doc.extensionsRequired) |name| {
        for (supported_extensions) |known| {
            if (std.mem.eql(u8, name, known)) break;
        } else return error.UnsupportedModel;
    }

    var reader: Reader = .{
        .gpa = arena.allocator(),
        .temp = temp.allocator(),
        .doc = doc,
        .options = options,
    };
    try reader.readBuffers(binary);
    var model = try reader.readModel();
    model.arena = arena.state;
    return model;
}

const supported_extensions = [_][]const u8{
    "KHR_lights_punctual",
    "KHR_materials_emissive_strength",
    "KHR_materials_ior",
    "KHR_materials_specular",
    "KHR_materials_transmission",
    "KHR_materials_unlit",
    "KHR_mesh_quantization",
    "KHR_texture_transform",
};

/// The JSON text and the binary part, if any.
fn splitGlb(bytes: []const u8) Error!struct { []const u8, ?[]const u8 } {
    if (!std.mem.startsWith(u8, bytes, "glTF")) return .{ bytes, null };
    if (bytes.len < 12) return error.InvalidModel;
    if (std.mem.readInt(u32, bytes[4..8], .little) != 2) return error.UnsupportedModel;
    const length = std.mem.readInt(u32, bytes[8..12], .little);
    if (length > bytes.len) return error.InvalidModel;
    var text: ?[]const u8 = null;
    var binary: ?[]const u8 = null;
    var rest = bytes[12..@max(12, length)];
    while (rest.len >= 8) {
        const size = std.mem.readInt(u32, rest[0..4], .little);
        const kind = rest[4..8];
        if (size > rest.len - 8) return error.InvalidModel;
        const chunk = rest[8..][0..size];
        if (std.mem.eql(u8, kind, "JSON") and text == null) text = chunk;
        if (std.mem.eql(u8, kind, "BIN\x00") and binary == null) binary = chunk;
        rest = rest[@min(rest.len, 8 + std.mem.alignForward(usize, size, 4))..];
    }
    return .{ text orelse return error.InvalidModel, binary };
}

/// The parts of the format that are used. Names are those of the specification.
const Document = struct {
    asset: struct { version: []const u8 },
    extensionsRequired: []const []const u8 = &.{},
    buffers: []const Buffer = &.{},
    bufferViews: []const BufferView = &.{},
    accessors: []const Accessor = &.{},
    meshes: []const MeshGroup = &.{},
    nodes: []const Node = &.{},
    scenes: []const struct { nodes: []const u32 = &.{} } = &.{},
    scene: ?u32 = null,
    materials: []const Material = &.{},
    cameras: []const Camera = &.{},
    extensions: struct { KHR_lights_punctual: struct { lights: []const Light = &.{} } = .{} } = .{},
    textures: []const struct { sampler: ?u32 = null, source: ?u32 = null } = &.{},
    images: []const struct { uri: ?[]const u8 = null, bufferView: ?u32 = null } = &.{},
    samplers: []const Sampler = &.{},
    animations: []const Animation = &.{},
    skins: []const struct { inverseBindMatrices: ?u32 = null, joints: []const u32 } = &.{},

    const Camera = struct {
        perspective: ?struct { yfov: f32, znear: f32, zfar: ?f32 = null } = null,
        orthographic: ?struct { ymag: f32, znear: f32, zfar: f32 } = null,
    };
    const Light = struct {
        type: enum { directional, point, spot },
        color: [3]f32 = .{ 1, 1, 1 },
        intensity: f32 = 1,
        range: ?f32 = null,
        spot: struct { innerConeAngle: f32 = 0, outerConeAngle: f32 = std.math.pi / 4.0 } = .{},
    };

    const Material = struct {
        pbrMetallicRoughness: struct {
            baseColorFactor: [4]f32 = .{ 1, 1, 1, 1 },
            baseColorTexture: ?TextureInfo = null,
            metallicFactor: f32 = 1,
            roughnessFactor: f32 = 1,
            metallicRoughnessTexture: ?TextureInfo = null,
        } = .{},
        normalTexture: ?TextureInfo = null,
        occlusionTexture: ?TextureInfo = null,
        emissiveFactor: [3]f32 = .{ 0, 0, 0 },
        emissiveTexture: ?TextureInfo = null,
        alphaMode: enum { OPAQUE, MASK, BLEND } = .OPAQUE,
        alphaCutoff: f32 = 0.5,
        doubleSided: bool = false,
        extensions: struct {
            KHR_materials_unlit: ?struct {} = null,
            KHR_materials_emissive_strength: struct { emissiveStrength: f32 = 1 } = .{},
            KHR_materials_ior: struct { ior: f32 = 1.5 } = .{},
            KHR_materials_transmission: struct { transmissionFactor: f32 = 0 } = .{},
            KHR_materials_specular: struct { specularFactor: f32 = 1, specularColorFactor: [3]f32 = .{ 1, 1, 1 } } = .{},
        } = .{},
    };
    const TextureInfo = struct {
        index: u32,
        texCoord: u32 = 0,
        /// Only for normal textures.
        scale: f32 = 1,
        /// Only for occlusion textures.
        strength: f32 = 1,
        extensions: struct { KHR_texture_transform: UvTransform = .{} } = .{},
    };
    const UvTransform = struct {
        offset: [2]f32 = .{ 0, 0 },
        rotation: f32 = 0,
        scale: [2]f32 = .{ 1, 1 },
        texCoord: ?u32 = null,

        fn apply(t: UvTransform, uv: [2]f32) [2]f32 {
            const x, const y = .{ uv[0] * t.scale[0], uv[1] * t.scale[1] };
            const sin, const cos = .{ @sin(t.rotation), @cos(t.rotation) };
            return .{ cos * x + sin * y + t.offset[0], cos * y - sin * x + t.offset[1] };
        }
    };
    const Sampler = struct { magFilter: u32 = 9729, wrapS: u32 = 10497, wrapT: u32 = 10497 };

    const Animation = struct {
        name: []const u8 = "",
        channels: []const struct { sampler: u32, target: struct { node: ?u32 = null, path: []const u8 } },
        samplers: []const struct {
            input: u32,
            output: u32,
            interpolation: enum { LINEAR, STEP, CUBICSPLINE } = .LINEAR,
        },
    };

    const Buffer = struct { byteLength: u64, uri: ?[]const u8 = null };
    const BufferView = struct { buffer: u32, byteOffset: u64 = 0, byteLength: u64, byteStride: ?u32 = null };
    const Accessor = struct {
        bufferView: ?u32 = null,
        byteOffset: u64 = 0,
        componentType: u32,
        normalized: bool = false,
        count: u32,
        type: []const u8,
        sparse: ?Sparse = null,
    };
    const Sparse = struct {
        count: u32,
        indices: struct { bufferView: u32, byteOffset: u64 = 0, componentType: u32 },
        values: struct { bufferView: u32, byteOffset: u64 = 0 },
    };
    const MeshGroup = struct { primitives: []const Primitive, weights: []const f32 = &.{} };
    const Primitive = struct {
        attributes: Attributes,
        indices: ?u32 = null,
        material: ?u32 = null,
        mode: u32 = 4,
        targets: []const struct { POSITION: ?u32 = null, NORMAL: ?u32 = null } = &.{},
    };
    const Attributes = struct {
        POSITION: ?u32 = null,
        NORMAL: ?u32 = null,
        TEXCOORD_0: ?u32 = null,
        TEXCOORD_1: ?u32 = null,
        COLOR_0: ?u32 = null,
        JOINTS_0: ?u32 = null,
        WEIGHTS_0: ?u32 = null,
    };
    const Node = struct {
        name: []const u8 = "",
        children: []const u32 = &.{},
        mesh: ?u32 = null,
        skin: ?u32 = null,
        weights: ?[]const f32 = null,
        camera: ?u32 = null,
        extensions: struct { KHR_lights_punctual: ?struct { light: u32 } = null } = .{},
        matrix: ?[16]f32 = null,
        translation: [3]f32 = .{ 0, 0, 0 },
        rotation: [4]f32 = .{ 0, 0, 0, 1 },
        scale: [3]f32 = .{ 1, 1, 1 },
    };
};

const Component = enum(u32) {
    i8 = 5120,
    u8 = 5121,
    i16 = 5122,
    u16 = 5123,
    u32 = 5125,
    f32 = 5126,

    fn size(c: Component) u32 {
        return switch (c) {
            .i8, .u8 => 1,
            .i16, .u16 => 2,
            .u32, .f32 => 4,
        };
    }

    fn readFloat(c: Component, bytes: []const u8, normalized: bool) f32 {
        const value: f32, const largest: f32 = switch (c) {
            .i8 => .{ @floatFromInt(@as(i8, @bitCast(bytes[0]))), 127 },
            .u8 => .{ @floatFromInt(bytes[0]), 255 },
            .i16 => .{ @floatFromInt(std.mem.readInt(i16, bytes[0..2], .little)), 32767 },
            .u16 => .{ @floatFromInt(std.mem.readInt(u16, bytes[0..2], .little)), 65535 },
            .u32 => .{ @floatFromInt(std.mem.readInt(u32, bytes[0..4], .little)), 4294967296 },
            .f32 => return @bitCast(std.mem.readInt(u32, bytes[0..4], .little)),
        };
        return if (normalized) @max(-1, value / largest) else value;
    }

    fn readInt(c: Component, bytes: []const u8) Error!u32 {
        return switch (c) {
            .u8 => bytes[0],
            .u16 => std.mem.readInt(u16, bytes[0..2], .little),
            .u32 => std.mem.readInt(u32, bytes[0..4], .little),
            else => error.InvalidModel,
        };
    }
};

/// Elements at even distances in a buffer.
const Elements = struct {
    /// Null if all are zero.
    bytes: ?[]const u8,
    stride: usize,
    count: usize,

    fn at(e: Elements, i: usize) ?[]const u8 {
        return (e.bytes orelse return null)[i * e.stride ..];
    }
};

/// The item with an index that comes from the file.
fn get(list: anytype, index: usize) Error!std.meta.Elem(@TypeOf(list)) {
    return if (index < list.len) list[index] else error.InvalidModel;
}

const Reader = struct {
    /// Owns the result.
    gpa: Allocator,
    temp: Allocator,
    doc: Document,
    options: Options,
    buffers: []const []const u8 = &.{},
    materials: []const LoadedMaterial = &.{},

    const LoadedMaterial = struct {
        material: scene_mod.Material,
        color: Vec3 = .one,
        /// How the first texture is placed. The others are expected to be placed the same way.
        uv_transform: Document.UvTransform = .{},
        uv_set: u32 = 0,
    };

    /// What a primitive without a material looks like.
    const default_material: scene_mod.Material = .{ .shading = .physical, .metallic = 1, .roughness = 1 };

    fn readMaterial(r: *Reader, textures: *TextureCache, m: Document.Material) Error!LoadedMaterial {
        const pbr = m.pbrMetallicRoughness;
        var out: LoadedMaterial = .{
            .material = .{
                .shading = if (m.extensions.KHR_materials_unlit != null) .unlit else .physical,
                .metallic = pbr.metallicFactor,
                .roughness = pbr.roughnessFactor,
                // 0 stands for a material that mirrors everything.
                .ior = if (m.extensions.KHR_materials_ior.ior == 0) 100 else m.extensions.KHR_materials_ior.ior,
                .specular = m.extensions.KHR_materials_specular.specularFactor,
                .transmission = m.extensions.KHR_materials_transmission.transmissionFactor,
                .specular_color = .fromArray(m.extensions.KHR_materials_specular.specularColorFactor),
                .emissive = Vec3.fromArray(m.emissiveFactor).scale(m.extensions.KHR_materials_emissive_strength.emissiveStrength),
                .double_sided = m.doubleSided,
                .opacity = pbr.baseColorFactor[3],
                .alpha = switch (m.alphaMode) {
                    .OPAQUE => .solid,
                    .MASK => .{ .cutout = m.alphaCutoff },
                    .BLEND => .blend,
                },
            },
            .color = .fromArray(pbr.baseColorFactor[0..3].*),
        };
        if (!out.color.isFinite() or @min(out.color.x, out.color.y, out.color.z) < 0) return error.InvalidModel;
        const infos = [_]?Document.TextureInfo{ pbr.baseColorTexture, m.emissiveTexture, pbr.metallicRoughnessTexture, m.normalTexture, m.occlusionTexture };
        var first = true;
        inline for (scene_mod.Material.texture_fields, infos, scene_mod.Material.texture_encodings) |field, maybe_info, encoding| if (maybe_info) |info| {
            @field(out.material, field) = try r.readTexture(textures, info.index, encoding);
            if (first) {
                out.uv_transform = info.extensions.KHR_texture_transform;
                out.uv_set = out.uv_transform.texCoord orelse info.texCoord;
                first = false;
            }
        };
        if (m.normalTexture) |info| out.material.normal_scale = info.scale;
        if (m.occlusionTexture) |info| out.material.occlusion_strength = info.strength;
        out.material.validate() catch return error.InvalidModel;
        return out;
    }

    fn readTexture(r: *Reader, textures: *TextureCache, index: u32, encoding: Texture.Encoding) Error!?*const Texture {
        const t = try get(r.doc.textures, index);
        // Only extensions allow this to be missing.
        const source = t.source orelse return if (r.options.missing == .fail) error.UnsupportedModel else null;
        const image = try get(r.doc.images, source);
        const sampler = if (t.sampler) |s| try get(r.doc.samplers, s) else Document.Sampler{};
        const options: TextureCache.Options = .{
            .encoding = encoding,
            .filter = if (sampler.magFilter == 9728) .nearest else .linear,
            .wrap_u = try wrap(sampler.wrapS),
            .wrap_v = try wrap(sampler.wrapT),
        };
        if (image.uri) |uri| if (!std.mem.startsWith(u8, uri, "data:")) return textures.file(try r.fileName(uri), options);
        const bytes = if (image.uri) |uri|
            (try r.readUri(uri, .fail)).?
        else
            (try r.view(image.bufferView orelse return error.InvalidModel))[0];
        // Not a possible file name.
        return try textures.embedded(try std.fmt.allocPrint(r.temp, "/{d}", .{source}), bytes, options);
    }

    fn wrap(code: u32) Error!Texture.Wrap {
        return switch (code) {
            10497 => .repeat,
            33071 => .clamp,
            33648 => .mirror,
            else => error.InvalidModel,
        };
    }

    fn readBuffers(r: *Reader, binary: ?[]const u8) Error!void {
        const out = try r.temp.alloc([]const u8, r.doc.buffers.len);
        for (out, r.doc.buffers, 0..) |*o, b, i| {
            const bytes = if (b.uri) |uri|
                try r.readUri(uri, .fail) orelse unreachable
            else if (i == 0) binary orelse return error.InvalidModel else return error.InvalidModel;
            if (bytes.len < b.byteLength) return error.InvalidModel;
            o.* = bytes[0..@intCast(b.byteLength)];
        }
        r.buffers = out;
    }

    fn readUri(r: *Reader, uri: []const u8, missing: TextureCache.Missing) Error!?[]const u8 {
        if (std.mem.startsWith(u8, uri, "data:")) {
            const marker = ";base64,";
            const start = std.mem.indexOf(u8, uri, marker) orelse return error.UnsupportedModel;
            const text = uri[start + marker.len ..];
            const decoder = std.base64.standard.Decoder;
            const out = try r.temp.alloc(u8, decoder.calcSizeForSlice(text) catch return error.InvalidModel);
            decoder.decode(out, text) catch return error.InvalidModel;
            return out;
        }
        return TextureCache.readFile(r.temp, r.options.files, missing, try r.fileName(uri));
    }

    fn fileName(r: *Reader, uri: []const u8) Error![]const u8 {
        return std.Uri.percentDecodeInPlace(try r.temp.dupe(u8, uri));
    }

    fn view(r: *Reader, index: u32) Error!struct { []const u8, ?u32 } {
        const v = try get(r.doc.bufferViews, index);
        const buffer = try get(r.buffers, v.buffer);
        if (v.byteOffset > buffer.len or v.byteLength > buffer.len - v.byteOffset) return error.InvalidModel;
        return .{ buffer[@intCast(v.byteOffset)..][0..@intCast(v.byteLength)], v.byteStride };
    }

    fn elements(r: *Reader, view_index: ?u32, offset: u64, size: u32, count: u32) Error!Elements {
        const bytes, const stride = try r.view(view_index orelse {
            // Without data in the file, only the size of the file itself limits the count.
            if (count > 1 << 26) return error.InvalidModel;
            return .{ .bytes = null, .stride = 0, .count = count };
        });
        const step = stride orelse size;
        if (step < size or offset > bytes.len) return error.InvalidModel;
        const needed = if (count == 0) 0 else @as(u64, step) * (count - 1) + size;
        if (needed > bytes.len - offset) return error.InvalidModel;
        return .{ .bytes = bytes[@intCast(offset)..], .stride = step, .count = count };
    }

    fn component(code: u32) Error!Component {
        return std.enums.fromInt(Component, code) orelse error.InvalidModel;
    }

    /// Fills in `n` numbers per element, and leaves those that the file does not have.
    fn readFloats(r: *Reader, comptime n: usize, index: u32, missing: [n]f32) Error![][n]f32 {
        const a = try get(r.doc.accessors, index);
        const c = try component(a.componentType);
        const width = componentCount(a.type) orelse return error.InvalidModel;
        const source = try r.elements(a.bufferView, a.byteOffset, width * c.size(), a.count);
        const out = try r.temp.alloc([n]f32, a.count);
        for (out, 0..) |*o, i| {
            o.* = missing;
            if (source.at(i)) |bytes| readElement(n, o, c, width, a.normalized, bytes) else @memset(o[0..@min(n, width)], 0);
        }
        if (a.sparse) |s| {
            const changes = try r.sparse(s, width * c.size());
            for (0..s.count) |i| {
                const at = try changes.places.kind.readInt(changes.places.source.at(i).?);
                if (at >= out.len) return error.InvalidModel;
                readElement(n, &out[at], c, width, a.normalized, changes.values.at(i).?);
            }
        }
        for (out) |o| for (o) |v| if (!std.math.isFinite(v)) return error.InvalidModel;
        return out;
    }

    /// Which elements to replace, and with what.
    fn sparse(r: *Reader, s: Document.Sparse, size: u32) Error!struct { places: struct { kind: Component, source: Elements }, values: Elements } {
        const kind = try component(s.indices.componentType);
        return .{
            .places = .{ .kind = kind, .source = try r.elements(s.indices.bufferView, s.indices.byteOffset, kind.size(), s.count) },
            .values = try r.elements(s.values.bufferView, s.values.byteOffset, size, s.count),
        };
    }

    fn readElement(comptime n: usize, out: *[n]f32, c: Component, width: u32, normalized: bool, bytes: []const u8) void {
        for (out[0..@min(n, width)], 0..) |*o, i| o.* = c.readFloat(bytes[i * c.size() ..], normalized);
    }

    fn componentCount(name: []const u8) ?u32 {
        const known = [_]struct { []const u8, u32 }{ .{ "SCALAR", 1 }, .{ "VEC2", 2 }, .{ "VEC3", 3 }, .{ "VEC4", 4 }, .{ "MAT4", 16 } };
        for (known) |k| if (std.mem.eql(u8, name, k[0])) return k[1];
        return null;
    }

    fn readIndices(r: *Reader, index: u32) Error![]u32 {
        const a = try get(r.doc.accessors, index);
        const c = try component(a.componentType);
        if (!std.mem.eql(u8, a.type, "SCALAR") or (a.sparse == null and a.bufferView == null)) return error.InvalidModel;
        const source = try r.elements(a.bufferView, a.byteOffset, c.size(), a.count);
        const out = try r.temp.alloc(u32, a.count);
        for (out, 0..) |*o, i| o.* = if (source.at(i)) |bytes| try c.readInt(bytes) else 0;
        if (a.sparse) |s| {
            const changes = try r.sparse(s, c.size());
            for (0..s.count) |i| {
                const at = try changes.places.kind.readInt(changes.places.source.at(i).?);
                if (at >= out.len) return error.InvalidModel;
                out[at] = try c.readInt(changes.values.at(i).?);
            }
        }
        return out;
    }

    const Geometry = struct { mesh: Mesh, influences: []const Influence, shapes: []const Shape };

    /// Null for points, lines and primitives without positions.
    fn readPrimitive(r: *Reader, p: Document.Primitive) Error!?Geometry {
        if (p.mode > 6) return error.InvalidModel;
        const position_accessor = p.attributes.POSITION orelse return null;
        if (p.mode < 4) return null;
        const positions = try r.readFloats(3, position_accessor, @splat(0));
        const vertices = try r.gpa.alloc(Vertex, positions.len);
        for (vertices, positions) |*v, position| v.* = .{ .position = .fromArray(position), .normal = .zero };
        if (p.attributes.NORMAL) |a| {
            const normals = try r.readFloats(3, a, @splat(0));
            if (normals.len != vertices.len) return error.InvalidModel;
            for (vertices, normals) |*v, n| v.normal = Vec3.fromArray(n).normalize();
        }
        const material: LoadedMaterial = if (p.material) |m| try get(r.materials, m) else .{ .material = default_material };
        const uv_accessor = switch (material.uv_set) {
            0 => p.attributes.TEXCOORD_0,
            1 => p.attributes.TEXCOORD_1,
            else => return error.UnsupportedModel,
        };
        if (uv_accessor) |a| {
            const uvs = try r.readFloats(2, a, @splat(0));
            if (uvs.len != vertices.len) return error.InvalidModel;
            for (vertices, uvs) |*v, uv| {
                v.uv = material.uv_transform.apply(uv);
                for (v.uv) |c| if (!std.math.isFinite(c)) return error.InvalidModel;
            }
        }
        if (p.attributes.COLOR_0) |a| {
            const colors = try r.readFloats(4, a, @splat(1));
            if (colors.len != vertices.len) return error.InvalidModel;
            for (vertices, colors) |*v, color| for (&v.color, color) |*to, from| {
                to.* = @intFromFloat(@round(std.math.clamp(from, 0, 1) * 255));
            };
        }

        const indices = if (p.indices) |a| try r.readIndices(a) else blk: {
            const all = try r.temp.alloc(u32, vertices.len);
            for (all, 0..) |*o, i| o.* = @intCast(i);
            break :blk all;
        };
        for (indices) |i| if (i >= vertices.len) return error.InvalidModel;
        const triangles = try r.gpa.alloc([3]u32, if (p.mode == 4) indices.len / 3 else indices.len -| 2);
        for (triangles, 0..) |*t, i| t.* = switch (p.mode) {
            4 => indices[i * 3 ..][0..3].*,
            // Every other triangle of a strip is the other way round.
            5 => .{ indices[i], indices[i + 1 + i % 2], indices[i + 2 - i % 2] },
            else => .{ indices[i + 1], indices[i + 2], indices[0] },
        };
        const mesh: Mesh = .{ .vertices = vertices, .triangles = triangles };
        const influences = try r.readInfluences(p.attributes, vertices.len);
        const shapes = try r.gpa.alloc(Shape, p.targets.len);
        for (shapes, p.targets) |*shape, target| {
            const none = try r.gpa.alloc(Vec3, if (target.POSITION == null) vertices.len else 0);
            @memset(none, .zero);
            shape.* = .{ .positions = if (target.POSITION) |a| try r.readVectors(a, vertices.len) else none };
            if (target.NORMAL) |a| shape.normals = try r.readVectors(a, vertices.len);
        }
        if (p.attributes.NORMAL != null) return .{ .mesh = mesh, .influences = influences, .shapes = shapes };
        for (shapes) |*s| {
            s.positions = try r.separateCorners(Vec3, s.positions, triangles);
            // The mesh has no normals of its own that these could change.
            s.normals = &.{};
        }
        return .{
            .mesh = try mesh_tools.flatNormals(r.gpa, mesh),
            .influences = if (influences.len > 0) try r.separateCorners(Influence, influences, triangles) else influences,
            .shapes = shapes,
        };
    }

    fn readVectors(r: *Reader, accessor: u32, count: usize) Error![]const Vec3 {
        const numbers = try r.readFloats(3, accessor, @splat(0));
        if (numbers.len != count) return error.InvalidModel;
        return r.gpa.dupe(Vec3, @ptrCast(numbers));
    }

    /// Gives every triangle its own three items, as `flatNormals` does.
    fn separateCorners(r: *Reader, comptime T: type, items: []const T, triangles: []const [3]u32) Error![]const T {
        const out = try r.gpa.alloc(T, triangles.len * 3);
        for (triangles, 0..) |t, i| for (t, 0..) |corner, c| {
            out[i * 3 + c] = items[corner];
        };
        return out;
    }

    fn readInfluences(r: *Reader, attributes: Document.Attributes, count: usize) Error![]const Influence {
        const joints = try r.readFloats(4, attributes.JOINTS_0 orelse return &.{}, @splat(0));
        const weights = try r.readFloats(4, attributes.WEIGHTS_0 orelse return &.{}, @splat(0));
        if (joints.len != count or weights.len != count) return error.InvalidModel;
        const out = try r.gpa.alloc(Influence, count);
        for (out, joints, weights) |*o, j, w| {
            const shares: @Vector(4, f32) = w;
            const total = @reduce(.Add, shares);
            o.* = .{};
            // Without any, the first joint moves it.
            if (total > 0) o.weights = shares / @as(@Vector(4, f32), @splat(total));
            for (&o.joints, j) |*to, from| {
                if (!(from >= 0 and from <= std.math.maxInt(u16))) return error.InvalidModel;
                to.* = @intFromFloat(from);
            }
        }
        return out;
    }

    /// `places` tells where in the model each node of the file is.
    fn readSkins(r: *Reader, places: []const ?u32) Error![]const Skin {
        const out = try r.gpa.alloc(Skin, r.doc.skins.len);
        for (out, r.doc.skins) |*to, from| {
            const joints = try r.gpa.alloc(u32, from.joints.len);
            for (joints, from.joints) |*j, node| j.* = try get(places, node) orelse {
                // Belongs to a scene that is not read. Nothing that is read may use it.
                to.* = .{ .joints = &.{}, .inverse_bind = &.{} };
                break;
            } else {
                const inverse = try r.gpa.alloc(math.Mat4, joints.len);
                @memset(inverse, .identity);
                if (from.inverseBindMatrices) |a| {
                    const matrices = try r.readFloats(16, a, @splat(0));
                    if (matrices.len < inverse.len) return error.InvalidModel;
                    for (inverse, matrices[0..inverse.len]) |*i, m| i.* = math.sameBytes(math.Mat4, m);
                }
                to.* = .{ .joints = joints, .inverse_bind = inverse };
            }
        }
        return out;
    }

    fn readTrack(r: *Reader, comptime T: type, times: []const f32, output: u32, interpolation: animation.Interpolation) Error!animation.Track(T) {
        const n = @divExact(@sizeOf(T), 4);
        const numbers = try r.readFloats(n, output, @splat(0));
        const values = try r.gpa.alloc(T, numbers.len);
        for (values, numbers, 0..) |*v, number, i| {
            v.* = math.sameBytes(T, number);
            const is_tangent = interpolation == .cubic and i % 3 != 1;
            if (T == math.Quat and !is_tangent) {
                if (v.dot(v.*) < 1e-12) return error.InvalidModel;
                v.* = v.normalize();
            }
        }
        const track: animation.Track(T) = .{ .times = times, .values = values, .interpolation = interpolation };
        track.validate() catch return error.InvalidModel;
        return track;
    }

    fn readWeights(r: *Reader, times: []const f32, output: u32, interpolation: animation.Interpolation, count: usize) Error!animation.WeightTrack {
        const values = try r.gpa.dupe(f32, @ptrCast(try r.readFloats(1, output, @splat(0))));
        const track: animation.WeightTrack = .{ .times = times, .values = values, .count = count, .interpolation = interpolation };
        track.validate() catch return error.InvalidModel;
        return track;
    }

    fn readClips(r: *Reader, places: []const ?u32, nodes: []const Model.Node) Error![]const animation.Clip {
        const out = try r.gpa.alloc(animation.Clip, r.doc.animations.len);
        for (out, r.doc.animations) |*clip, from| {
            var channels: std.ArrayList(animation.Clip.Channel) = .empty;
            for (from.channels) |c| {
                const Path = enum { translation, rotation, scale, weights };
                const path = std.meta.stringToEnum(Path, c.target.path) orelse continue;
                const target = try get(places, c.target.node orelse continue) orelse continue;
                const sampler = try get(from.samplers, c.sampler);
                const interpolation: animation.Interpolation = switch (sampler.interpolation) {
                    .LINEAR => .linear,
                    .STEP => .step,
                    .CUBICSPLINE => .cubic,
                };
                const times = try r.gpa.dupe(f32, @ptrCast(try r.readFloats(1, sampler.input, @splat(0))));
                try channels.append(r.gpa, .{ .target = target, .track = switch (path) {
                    .translation => .{ .translation = try r.readTrack(Vec3, times, sampler.output, interpolation) },
                    .rotation => .{ .rotation = try r.readTrack(math.Quat, times, sampler.output, interpolation) },
                    .weights => .{ .weights = try r.readWeights(times, sampler.output, interpolation, nodes[target].weights.len) },
                    .scale => .{ .scale = try r.readTrack(Vec3, times, sampler.output, interpolation) },
                } });
            }
            clip.* = .{ .name = try r.gpa.dupe(u8, from.name), .channels = channels.items };
        }
        return out;
    }

    fn readModel(r: *Reader) Error!Model {
        var textures: TextureCache = .{ .gpa = r.gpa, .temp = r.temp, .files = r.options.files, .missing = r.options.missing };
        const loaded = try r.temp.alloc(LoadedMaterial, r.doc.materials.len);
        // The last one is for primitives without a material.
        const materials = try r.gpa.alloc(scene_mod.Material, loaded.len + 1);
        for (loaded, r.doc.materials, materials[0..loaded.len]) |*l, m, *out| {
            l.* = try r.readMaterial(&textures, m);
            out.* = l.material;
        }
        materials[loaded.len] = default_material;
        r.materials = loaded;

        var meshes: std.ArrayList(Mesh) = .empty;
        var mesh_materials: std.ArrayList(?u32) = .empty;
        var influences: std.ArrayList([]const Influence) = .empty;
        var shapes: std.ArrayList([]const Shape) = .empty;
        // The primitives of glTF mesh i are those from `starts[i]` to `starts[i + 1]`.
        const starts = try r.temp.alloc(usize, r.doc.meshes.len + 1);
        starts[0] = 0;
        for (r.doc.meshes, 1..) |group, i| {
            for (group.primitives) |p| {
                const geometry = try r.readPrimitive(p) orelse continue;
                try meshes.append(r.gpa, geometry.mesh);
                try influences.append(r.temp, geometry.influences);
                try shapes.append(r.temp, geometry.shapes);
                try mesh_materials.append(r.temp, p.material);
            }
            starts[i] = meshes.items.len;
        }

        const order = try r.nodeOrder();
        const nodes = try r.gpa.alloc(Model.Node, order.len);
        const places = try r.temp.alloc(?u32, r.doc.nodes.len);
        @memset(places, null);
        for (order, 0..) |item, i| places[item.node] = @intCast(i);
        const skins = try r.readSkins(places);
        var parts: std.ArrayList(Model.Part) = .empty;
        var cameras: std.ArrayList(Model.Camera) = .empty;
        var lights: std.ArrayList(Model.Light) = .empty;
        for (nodes, order, 0..) |*to, item, i| {
            const node = r.doc.nodes[item.node];
            to.* = .{ .name = try r.gpa.dupe(u8, node.name), .parent = item.parent, .transform = try nodeTransform(node) };
            if (node.camera) |c| try cameras.append(r.gpa, .{ .node = @intCast(i), .lens = try readCamera(try get(r.doc.cameras, c)) });
            if (node.extensions.KHR_lights_punctual) |l| {
                const light = try get(r.doc.extensions.KHR_lights_punctual.lights, l.light);
                try lights.append(r.gpa, try readLight(light, @intCast(i)));
            }
            const m = node.mesh orelse continue;
            if (m >= r.doc.meshes.len) return error.InvalidModel;
            to.weights = try r.readRestWeights(node, r.doc.meshes[m]);
            for (meshes.items[starts[m]..starts[m + 1]], mesh_materials.items[starts[m]..starts[m + 1]], influences.items[starts[m]..starts[m + 1]], shapes.items[starts[m]..starts[m + 1]]) |*mesh, material, moved_by, targets| {
                if (targets.len != to.weights.len) return error.InvalidModel;
                const skin = if (moved_by.len > 0) node.skin else null;
                if (skin) |s| {
                    const joints = (try get(skins, s)).joints.len;
                    for (moved_by) |influence| for (influence.joints) |j| if (j >= joints) return error.InvalidModel;
                }
                try parts.append(r.gpa, .{
                    .node = @intCast(i),
                    .mesh = mesh,
                    .material = &materials[material orelse loaded.len],
                    .color = if (material) |index| loaded[index].color else .one,
                    .skin = skin,
                    .influences = if (skin != null) moved_by else &.{},
                    .shapes = targets,
                });
            }
        }
        return .{ .arena = undefined, .meshes = meshes.items, .nodes = nodes, .parts = parts.items, .materials = materials, .textures = try textures.textures(), .cameras = cameras.items, .lights = lights.items, .skins = skins, .clips = try r.readClips(places, nodes) };
    }

    fn readCamera(c: Document.Camera) Error!scene_mod.Camera {
        var out: scene_mod.Camera = .{ .position = .init(0, 0, 1) };
        if (c.perspective) |p| {
            out.fov_y = p.yfov;
            out.near = p.znear;
            // Without a limit in the file, as far as depth values can still tell apart.
            out.far = p.zfar orelse p.znear * 1e5;
        } else if (c.orthographic) |o| {
            out.orthographic_height = 2 * o.ymag;
            out.near = o.znear;
            out.far = o.zfar;
        } else return error.InvalidModel;
        _ = out.viewProjection(1) catch return error.InvalidModel;
        return out;
    }

    fn readLight(l: Document.Light, node: u32) Error!Model.Light {
        const range = l.range orelse std.math.inf(f32);
        const out: Model.Light = .{
            .node = node,
            // Files count the light that arrives. Here, 1 is what makes white paper look white.
            .color = Vec3.fromArray(l.color).scale(l.intensity / std.math.pi),
            .kind = switch (l.type) {
                .directional => .directional,
                .point => .{ .point = .{ .range = range } },
                .spot => .{ .spot = .{ .range = range, .inner_angle = l.spot.innerConeAngle, .outer_angle = l.spot.outerConeAngle } },
            },
        };
        switch (out.place(.identity)) {
            .directional => if (!out.color.isFinite() or @min(out.color.x, out.color.y, out.color.z) < 0) return error.InvalidModel,
            .point => |p| p.validate() catch return error.InvalidModel,
        }
        return out;
    }

    fn readRestWeights(r: *Reader, node: Document.Node, group: Document.MeshGroup) Error![]const f32 {
        // Every primitive of a mesh has the same number of targets.
        const count = if (group.primitives.len > 0) group.primitives[0].targets.len else 0;
        const given = node.weights orelse group.weights;
        const out = try r.gpa.alloc(f32, count);
        @memset(out, 0);
        const used = @min(count, given.len);
        @memcpy(out[0..used], given[0..used]);
        for (out) |w| if (!std.math.isFinite(w)) return error.InvalidModel;
        return out;
    }

    const Ordered = struct { node: u32, parent: ?u32 };

    /// The nodes of the scene to show, parents first.
    fn nodeOrder(r: *Reader) Error![]const Ordered {
        const seen = try r.temp.alloc(bool, r.doc.nodes.len);
        @memset(seen, false);
        var out: std.ArrayList(Ordered) = .empty;
        if (r.doc.scenes.len > 0 or r.options.scene != null) {
            const chosen = try get(r.doc.scenes, r.options.scene orelse r.doc.scene orelse 0);
            for (chosen.nodes) |n| try r.visit(&out, seen, n, null);
        } else {
            // Without scenes, everything that is not a child.
            const is_child = try r.temp.alloc(bool, r.doc.nodes.len);
            @memset(is_child, false);
            for (r.doc.nodes) |n| for (n.children) |c| {
                if (c >= is_child.len) return error.InvalidModel;
                is_child[c] = true;
            };
            for (is_child, 0..) |child, i| if (!child) try r.visit(&out, seen, @intCast(i), null);
        }
        // The list grows while this goes along it.
        var i: usize = 0;
        while (i < out.items.len) : (i += 1) {
            for (r.doc.nodes[out.items[i].node].children) |c| try r.visit(&out, seen, c, @intCast(i));
        }
        return out.items;
    }

    fn visit(r: *Reader, out: *std.ArrayList(Ordered), seen: []bool, node: u32, parent: ?u32) Error!void {
        // A node in two places would allow loops.
        if (node >= seen.len or seen[node]) return error.InvalidModel;
        seen[node] = true;
        try out.append(r.temp, .{ .node = node, .parent = parent });
    }

    fn nodeTransform(node: Document.Node) Error!Transform {
        const t: Transform = if (node.matrix) |m| blk: {
            const matrix: math.Mat4 = math.sameBytes(math.Mat4, m);
            // Objects that are flattened to nothing are not drawn anyway.
            break :blk Transform.fromMatrix(matrix) orelse .{ .translation = matrix.cols[3].xyz(), .scale = .zero };
        } else .{
            .translation = .fromArray(node.translation),
            .rotation = math.sameBytes(math.Quat, node.rotation),
            .scale = .fromArray(node.scale),
        };
        const r = t.rotation;
        const length = r.x * r.x + r.y * r.y + r.z * r.z + r.w * r.w;
        if (!t.translation.isFinite() or !t.scale.isFinite() or !std.math.isFinite(length) or length < 1e-12) return error.InvalidModel;
        return t;
    }
};

const testing = std.testing;

/// Four corners of a square, with bytes for colours, then indices.
const test_buffer = std.mem.sliceAsBytes(&[_]f32{ 0, 0, 0, 1, 0, 0, 0, 1, 0, 1, 1, 0 }) ++
    std.mem.sliceAsBytes(&[_]u16{ 0, 1, 2, 2, 1, 3 }) ++
    std.mem.sliceAsBytes(&[_]i8{ 0, 0, 127, 0, 0, 0, 127, 0, 0, 0, 127, 0, 0, 0, 127, 0 }) ++
    std.mem.sliceAsBytes(&[_]u8{ 3, 0, 0, 0 }) ++ std.mem.sliceAsBytes(&[_]f32{ 2, 2, 0 });

const test_json =
    \\{ "asset": {"version": "2.0"}, "scene": 0,
    \\  "scenes": [{"nodes": [2]}],
    \\  "nodes": [
    \\    {"name": "leaf", "mesh": 0, "scale": [2, 2, 2]},
    \\    {"name": "unused"},
    \\    {"name": "root", "children": [0], "mesh": 1, "matrix": [1,0,0,0, 0,1,0,0, 0,0,1,0, 5,6,7,1]}],
    \\  "meshes": [
    \\    {"primitives": [{"attributes": {"POSITION": 0, "NORMAL": 2}, "indices": 1}]},
    \\    {"primitives": [{"attributes": {"POSITION": 3}, "mode": 5}, {"attributes": {"POSITION": 0}, "mode": 1}]}],
    \\  "accessors": [
    \\    {"bufferView": 0, "componentType": 5126, "count": 4, "type": "VEC3"},
    \\    {"bufferView": 1, "componentType": 5123, "count": 6, "type": "SCALAR"},
    \\    {"bufferView": 2, "componentType": 5120, "normalized": true, "count": 4, "type": "VEC3"},
    \\    {"bufferView": 0, "componentType": 5126, "count": 4, "type": "VEC3", "sparse": {"count": 1,
    \\      "indices": {"bufferView": 3, "componentType": 5121}, "values": {"bufferView": 3, "byteOffset": 4}}}],
    \\  "bufferViews": [
    \\    {"buffer": 0, "byteLength": 48},
    \\    {"buffer": 0, "byteOffset": 48, "byteLength": 12},
    \\    {"buffer": 0, "byteOffset": 60, "byteLength": 16, "byteStride": 4},
    \\    {"buffer": 0, "byteOffset": 76, "byteLength": 16}],
    \\  "buffers": [{"byteLength": 92, "uri": "my%20data.bin"}] }
;
const test_files: Files.Memory = .{ .entries = &.{.{ .name = "my data.bin", .bytes = test_buffer }} };

fn readGeometry(gpa: Allocator) !void {
    const m = try read(gpa, test_json, .{ .files = test_files.files() });
    defer m.deinit(gpa);
    try testing.expectEqual(2, m.nodes.len);
    try testing.expectEqualStrings("leaf", m.nodes[1].name);
    try testing.expectEqual(0, m.nodes[1].parent);
    try testing.expectEqual(Vec3.init(5, 6, 7), m.nodes[0].transform.translation);
    try testing.expectEqual(2, m.parts.len);
    const indexed = m.parts[1].mesh.*;
    try testing.expectEqualSlices([3]u32, &.{ .{ 0, 1, 2 }, .{ 2, 1, 3 } }, indexed.triangles);
    try testing.expectEqual(Vec3.init(0, 0, 1), indexed.vertices[2].normal);
    // Without normals, triangles have corners of their own. The sparse part moved the last one.
    const strip = m.parts[0].mesh.*;
    try testing.expectEqual(6, strip.vertices.len);
    for (strip.vertices) |v| try testing.expectEqual(Vec3.init(0, 0, 1), v.normal);
    try testing.expectEqual(Vec3.init(2, 2, 0), strip.vertices[5].position.max(strip.vertices[4].position));
}

test "nodes and meshes" {
    try testing.checkAllAllocationFailures(testing.allocator, readGeometry, .{});
}

test "indices can be given by what differs" {
    const gpa = testing.allocator;
    const change = "\"componentType\": 5123, \"count\": 6, \"type\": \"SCALAR\", \"sparse\": {\"count\": 1, \"indices\": {\"bufferView\": 3, \"componentType\": 5121}, \"values\": {\"bufferView\": 1, \"byteOffset\": 10}}}";
    const before = "\"componentType\": 5123, \"count\": 6, \"type\": \"SCALAR\"}";
    const kept = try std.mem.replaceOwned(u8, gpa, test_json, before, change);
    defer gpa.free(kept);
    const m = try read(gpa, kept, .{ .files = test_files.files() });
    defer m.deinit(gpa);
    try testing.expectEqualSlices([3]u32, &.{ .{ 0, 1, 2 }, .{ 3, 1, 3 } }, m.parts[1].mesh.triangles);
    // Without data, everything else is zero.
    const blank = try std.mem.replaceOwned(u8, gpa, test_json, "\"bufferView\": 1, " ++ before, change);
    defer gpa.free(blank);
    const n = try read(gpa, blank, .{ .files = test_files.files() });
    defer n.deinit(gpa);
    try testing.expectEqualSlices([3]u32, &.{ .{ 0, 0, 0 }, .{ 3, 0, 0 } }, n.parts[1].mesh.triangles);
}

/// Makes a binary file. The caller frees it.
fn testGlb(gpa: Allocator, json: []const u8, binary: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const w = &out.writer;
    const json_len = std.mem.alignForward(usize, json.len, 4);
    try w.writeAll("glTF");
    try w.writeInt(u32, 2, .little);
    try w.writeInt(u32, @intCast(12 + 8 + json_len + 8 + binary.len), .little);
    try w.writeInt(u32, @intCast(json_len), .little);
    try w.writeAll("JSON");
    try w.writeAll(json);
    try w.splatByteAll(' ', json_len - json.len);
    try w.writeInt(u32, @intCast(binary.len), .little);
    try w.writeAll("BIN\x00");
    try w.writeAll(binary);
    return out.toOwnedSlice();
}

test "binary files, and data inside the text" {
    const gpa = testing.allocator;
    const inside = try std.mem.replaceOwned(u8, gpa, test_json, ", \"uri\": \"my%20data.bin\"", "");
    defer gpa.free(inside);
    const glb = try testGlb(gpa, inside, test_buffer);
    defer gpa.free(glb);
    const m = try read(gpa, glb, .{});
    defer m.deinit(gpa);
    try testing.expectEqual(2, m.parts.len);
    for (0..glb.len / 7) |i| try testing.expectError(error.InvalidModel, read(gpa, glb[0 .. i * 7], .{}));

    var encoded: [std.base64.standard.Encoder.calcSize(test_buffer.len)]u8 = undefined;
    const uri = std.base64.standard.Encoder.encode(&encoded, test_buffer);
    const replaced = try std.mem.replaceOwned(u8, gpa, test_json, "my%20data.bin", uri);
    defer gpa.free(replaced);
    const with_scheme = try std.mem.replaceOwned(u8, gpa, replaced, "\"uri\": \"", "\"uri\": \"data:application/octet-stream;base64,");
    defer gpa.free(with_scheme);
    const embedded = try read(gpa, with_scheme, .{});
    defer embedded.deinit(gpa);
    try testing.expectEqual(2, embedded.parts.len);
}

test "files that contradict themselves are refused" {
    const gpa = testing.allocator;
    const changes = [_]struct { []const u8, []const u8, Error }{
        .{ "\"count\": 6", "\"count\": 7", error.InvalidModel },
        .{ "\"count\": 6", "\"count\": 4294967295", error.InvalidModel },
        .{ "\"byteOffset\": 76", "\"byteOffset\": 18446744073709551615", error.InvalidModel },
        .{ "\"buffer\": 0", "\"buffer\": 1", error.InvalidModel },
        .{ "\"byteLength\": 92", "\"byteLength\": 93", error.InvalidModel },
        .{ "\"byteStride\": 4", "\"byteStride\": 2", error.InvalidModel },
        .{ "\"children\": [0]", "\"children\": [2]", error.InvalidModel },
        .{ "\"children\": [0]", "\"children\": [0, 0]", error.InvalidModel },
        .{ "\"children\": [0]", "\"children\": [9]", error.InvalidModel },
        .{ "\"mesh\": 1", "\"mesh\": 2", error.InvalidModel },
        .{ "\"indices\": 1", "\"indices\": 0", error.InvalidModel },
        .{ "\"version\": \"2.0\"", "\"version\": \"1.0\"", error.UnsupportedModel },
        .{ "\"scene\": 0", "\"extensionsRequired\": [\"X\"]", error.UnsupportedModel },
        .{ "my%20data", "other", error.FileNotFound },
    };
    for (changes) |change| {
        const json = try std.mem.replaceOwned(u8, gpa, test_json, change[0], change[1]);
        defer gpa.free(json);
        try testing.expectError(change[2], read(gpa, json, .{ .files = test_files.files() }));
    }
}

const material_json =
    \\{ "asset": {"version": "2.0"}, "extensionsRequired": ["KHR_texture_transform"],
    \\  "nodes": [{"mesh": 0}],
    \\  "meshes": [{"primitives": [
    \\    {"attributes": {"POSITION": 0, "TEXCOORD_1": 1}, "material": 0},
    \\    {"attributes": {"POSITION": 0}, "material": 1},
    \\    {"attributes": {"POSITION": 0}}]}],
    \\  "materials": [
    \\    {"pbrMetallicRoughness": {"baseColorFactor": [0.5, 0.25, 1, 0.75], "metallicFactor": 0, "roughnessFactor": 0.5,
    \\        "baseColorTexture": {"index": 0, "texCoord": 1, "extensions": {"KHR_texture_transform": {"offset": [0.5, 0], "scale": [2, 2]}}}},
    \\      "normalTexture": {"index": 0, "texCoord": 1, "scale": 0.5}, "occlusionTexture": {"index": 0, "texCoord": 1, "strength": 0.5}, "alphaMode": "BLEND", "doubleSided": true},
    \\    {"emissiveFactor": [1, 0.5, 0], "alphaMode": "MASK", "alphaCutoff": 0.25, "emissiveTexture": {"index": 1},
    \\      "extensions": {"KHR_materials_unlit": {}, "KHR_materials_emissive_strength": {"emissiveStrength": 4}}}],
    \\  "textures": [{"source": 0, "sampler": 0}, {"source": 1}],
    \\  "samplers": [{"magFilter": 9728, "wrapS": 33071, "wrapT": 33648}],
    \\  "images": [{"uri": "a.png"}, {"bufferView": 1, "mimeType": "image/png"}],
    \\  "accessors": [
    \\    {"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"},
    \\    {"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC2", "byteOffset": 8}],
    \\  "bufferViews": [{"buffer": 0, "byteLength": 48}, {"buffer": 0, "byteOffset": 48, "byteLength": PNG_SIZE}],
    \\  "buffers": [{"byteLength": BUFFER_SIZE, "uri": "b.bin"}] }
;

fn readMaterials(gpa: Allocator) !void {
    const image = @embedFile("testdata/png/rgb8.png");
    const buffer = test_buffer[0..48] ++ image;
    const json = comptime replaceSizes(image.len, buffer.len);
    const files: Files.Memory = .{ .entries = &.{ .{ .name = "a.png", .bytes = image }, .{ .name = "b.bin", .bytes = buffer } } };
    const m = try read(gpa, json, .{ .files = files.files(), .missing = .fail });
    defer m.deinit(gpa);
    try testing.expectEqual(3, m.parts.len);

    const first = m.parts[0].material.?;
    try testing.expectEqual(Vec3.init(0.5, 0.25, 1), m.parts[0].color);
    try testing.expect(first.alpha == .blend and first.opacity == 0.75 and first.double_sided);
    try testing.expect(first.shading == .physical and first.metallic == 0 and first.roughness == 0.5 and first.normal_scale == 0.5);
    const t = first.color_texture.?;
    try testing.expect(t.filter == .nearest and t.wrap_u == .clamp and t.wrap_v == .mirror and t.encoding == .srgb);
    try testing.expectEqual(.linear, first.normal_texture.?.encoding);
    try testing.expect(first.occlusion_texture == first.normal_texture and first.occlusion_strength == 0.5);
    // The second set starts at the third number of the buffer: (0, 1), (0, 0), (0, 1).
    try testing.expectEqual([2]f32{ 0.5, 2 }, m.parts[0].mesh.vertices[0].uv);

    const second = m.parts[1].material.?;
    try testing.expect(second.shading == .unlit and second.alpha.cutout == 0.25);
    try testing.expectEqual(Vec3.init(4, 2, 0), second.emissive);
    try testing.expectEqual(t.width, second.emissive_texture.?.width);

    try testing.expectEqual(1, m.parts[2].material.?.metallic);
    try testing.expectEqual(3, m.textures.len);
}

fn replaceSizes(comptime image: usize, comptime buffer: usize) []const u8 {
    @setEvalBranchQuota(100_000);
    const a = std.mem.indexOf(u8, material_json, "PNG_SIZE").?;
    const b = std.mem.indexOf(u8, material_json, "BUFFER_SIZE").?;
    return material_json[0..a] ++ std.fmt.comptimePrint("{d}", .{image}) ++ material_json[a + 8 .. b] ++
        std.fmt.comptimePrint("{d}", .{buffer}) ++ material_json[b + 11 ..];
}

test "materials and textures" {
    try testing.checkAllAllocationFailures(testing.allocator, readMaterials, .{});
}

test "scenes, cameras and lights" {
    const gpa = testing.allocator;
    const json =
        \\{ "asset": {"version": "2.0"}, "scene": 1, "scenes": [{"nodes": [0]}, {"nodes": [1, 2]}],
        \\  "nodes": [{"camera": 1}, {"camera": 0, "translation": [1, 2, 3], "children": [3]},
        \\    {"extensions": {"KHR_lights_punctual": {"light": 0}}}, {"extensions": {"KHR_lights_punctual": {"light": 1}}}],
        \\  "cameras": [{"type": "perspective", "perspective": {"yfov": 0.5, "znear": 0.01}},
        \\    {"type": "orthographic", "orthographic": {"xmag": 2, "ymag": 3, "znear": 0, "zfar": 10}}],
        \\  "extensions": {"KHR_lights_punctual": {"lights": [{"type": "directional", "intensity": 3.14159265},
        \\    {"type": "spot", "color": [1, 0, 0], "range": 5, "spot": {"outerConeAngle": 0.5}}]}} }
    ;
    const m = try read(gpa, json, .{});
    defer m.deinit(gpa);
    const placed = try m.place(gpa, .{});
    defer placed.deinit(gpa);
    try testing.expectEqual(1, placed.cameras.len);
    try testing.expectEqual(Vec3.init(1, 2, 3), placed.cameras[0].position);
    try testing.expectEqual(0.5, placed.cameras[0].fov_y);
    try testing.expectApproxEqAbs(1, placed.directional_lights[0].color.x, 1e-6);
    const spot = placed.point_lights[0];
    try testing.expect(spot.range == 5 and spot.cone.?.outer_angle == 0.5 and spot.position.z == 3);

    const other = try read(gpa, json, .{ .scene = 0 });
    defer other.deinit(gpa);
    try testing.expectEqual(6, other.cameras[0].lens.orthographic_height);
    try testing.expectError(error.InvalidModel, read(gpa, json, .{ .scene = 2 }));
}

const animated_buffer = std.mem.sliceAsBytes(&[_]f32{ 0, 0, 0, 1, 0, 0, 0, 2, 0 }) ++
    std.mem.sliceAsBytes(&[_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0 }) ++
    std.mem.sliceAsBytes(&[_]f32{ 1, 0, 0, 0, 1, 0, 0, 0, 2, 0, 0, 0 }) ++
    std.mem.sliceAsBytes(&[_]f32{ 0, 1 }) ++ std.mem.sliceAsBytes(&[_]f32{ 0, 0, 0, 3, 0, 0 });
const animated_json =
    \\{ "asset": {"version": "2.0"}, "nodes": [{"mesh": 0, "skin": 0}, {"children": [2]}, {}],
    \\  "meshes": [{"primitives": [{"attributes": {"POSITION": 0, "JOINTS_0": 1, "WEIGHTS_0": 2}}]}],
    \\  "skins": [{"joints": [1, 2]}],
    \\  "animations": [{"name": "slide", "samplers": [{"input": 3, "output": 4}],
    \\    "channels": [{"sampler": 0, "target": {"node": 2, "path": "translation"}}, {"sampler": 0, "target": {"path": "scale"}}]}],
    \\  "accessors": [
    \\    {"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"},
    \\    {"bufferView": 0, "byteOffset": 36, "componentType": 5121, "count": 3, "type": "VEC4"},
    \\    {"bufferView": 0, "byteOffset": 48, "componentType": 5126, "count": 3, "type": "VEC4"},
    \\    {"bufferView": 0, "byteOffset": 96, "componentType": 5126, "count": 2, "type": "SCALAR"},
    \\    {"bufferView": 0, "byteOffset": 104, "componentType": 5126, "count": 2, "type": "VEC3"}],
    \\  "bufferViews": [{"buffer": 0, "byteLength": 128}],
    \\  "buffers": [{"byteLength": 128, "uri": "a.bin"}] }
;

fn readAnimated(gpa: Allocator) !void {
    const files: Files.Memory = .{ .entries = &.{.{ .name = "a.bin", .bytes = animated_buffer }} };
    const m = try read(gpa, animated_json, .{ .files = files.files() });
    defer m.deinit(gpa);
    const clip = m.findClip("slide").?;
    try testing.expectEqual(1, clip.channels.len);
    try clip.validate(m.nodes.len);
    var actor: @import("Actor.zig") = try .init(gpa, &m);
    defer actor.deinit(gpa);
    actor.sample(clip, 0.5);
    actor.update();
    // Only the last corner follows the second joint. Its share was 2, which counts as 1.
    try testing.expectEqual(Vec3.init(1.5, 2, 0), actor.meshes[0].vertices[2].position);
    try testing.expectEqual(Vec3.init(1, 0, 0), actor.meshes[0].vertices[1].position);
}

test "animations and skins" {
    try testing.checkAllAllocationFailures(testing.allocator, readAnimated, .{});
    const files: Files.Memory = .{ .entries = &.{.{ .name = "a.bin", .bytes = animated_buffer }} };
    const fewer = try std.mem.replaceOwned(u8, testing.allocator, animated_json, "[1, 2]", "[1]");
    defer testing.allocator.free(fewer);
    try testing.expectError(error.InvalidModel, read(testing.allocator, fewer, .{ .files = files.files() }));
}

test "morph targets and their animation" {
    const gpa = testing.allocator;
    const buffer = comptime std.mem.sliceAsBytes(&[_]f32{ 0, 0, 0, 1, 0, 0, 0, 1, 0 }) ++
        std.mem.sliceAsBytes(&[_]f32{ 0, 0, 0, 0, 0, 0, 0, 0, 2 }) ++ std.mem.sliceAsBytes(&[_]f32{ 0, 2, 0.5, 1 });
    const json =
        \\{ "asset": {"version": "2.0"}, "nodes": [{"mesh": 0}],
        \\  "meshes": [{"weights": [0.25], "primitives": [{"attributes": {"POSITION": 0}, "targets": [{"POSITION": 1}]}]}],
        \\  "animations": [{"samplers": [{"input": 2, "output": 3}], "channels": [{"sampler": 0, "target": {"node": 0, "path": "weights"}}]}],
        \\  "accessors": [
        \\    {"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"},
        \\    {"bufferView": 0, "byteOffset": 36, "componentType": 5126, "count": 3, "type": "VEC3"},
        \\    {"bufferView": 0, "byteOffset": 72, "componentType": 5126, "count": 2, "type": "SCALAR"},
        \\    {"bufferView": 0, "byteOffset": 80, "componentType": 5126, "count": 2, "type": "SCALAR"}],
        \\  "bufferViews": [{"buffer": 0, "byteLength": 88}], "buffers": [{"byteLength": 88, "uri": "a.bin"}] }
    ;
    const files: Files.Memory = .{ .entries = &.{.{ .name = "a.bin", .bytes = buffer }} };
    const m = try read(gpa, json, .{ .files = files.files() });
    defer m.deinit(gpa);
    var actor: @import("Actor.zig") = try .init(gpa, &m);
    defer actor.deinit(gpa);
    try testing.expectEqual(0.5, actor.meshes[0].vertices[2].position.z);
    actor.sample(m.clips[0], 1);
    actor.update();
    try testing.expectEqual(1.5, actor.meshes[0].vertices[2].position.z);
    actor.rest();
    try testing.expectEqual(0.25, actor.weights[0][0]);
}
