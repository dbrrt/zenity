//! Reads PLY files, which are common for 3D scans.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Vec3 = @import("math.zig").Vec3;
const scene = @import("scene.zig");
const Mesh = scene.Mesh;
const Vertex = scene.Vertex;
const triangulate = @import("triangulate.zig");
const mesh_tools = @import("mesh_tools.zig");
const Model = @import("Model.zig");

/// The caller owns the result. Without faces the mesh has no triangles.
pub fn read(gpa: Allocator, bytes: []const u8) Model.ReadError!Mesh {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var r: Reader = .{ .temp = arena.allocator(), .bytes = bytes };
    const elements = try r.readHeader();

    var vertices: std.ArrayList(Vertex) = .empty;
    defer vertices.deinit(gpa);
    var triangles: std.ArrayList([3]u32) = .empty;
    defer triangles.deinit(gpa);
    var has_normals = false;
    for (elements) |e| {
        if (std.mem.eql(u8, e.name, "vertex")) {
            for (e.properties) |p| has_normals = has_normals or p.role == .normal;
            for (0..e.count) |_| try vertices.append(gpa, try r.readVertex(e.properties));
        } else {
            const is_face = std.mem.eql(u8, e.name, "face");
            for (0..e.count) |_| try r.readFace(gpa, e.properties, if (is_face) &triangles else null);
        }
    }
    if (vertices.items.len > std.math.maxInt(u32)) return error.InvalidModel;
    for (triangles.items) |t| for (t) |i| if (i >= vertices.items.len) return error.InvalidModel;
    for (r.fans.items) |fan| {
        const fanned = triangles.items[fan[0]..fan[1]];
        // The corners of the polygon, from its triangles.
        const corners = try gpa.alloc(u32, fanned.len + 2);
        defer gpa.free(corners);
        corners[0..2].* = fanned[0][0..2].*;
        for (corners[2..], fanned) |*c, t| c.* = t[2];
        const places = try gpa.alloc(Vec3, corners.len);
        defer gpa.free(places);
        for (places, corners) |*p, c| p.* = vertices.items[c].position;
        const cut = try triangulate.unlessConvex(gpa, places) orelse continue;
        defer gpa.free(cut);
        for (fanned, cut) |*to, t| to.* = .{ corners[t[0]], corners[t[1]], corners[t[2]] };
    }
    if (!has_normals) mesh_tools.computeNormals(vertices.items, triangles.items);

    const mesh_vertices = try vertices.toOwnedSlice(gpa);
    errdefer gpa.free(mesh_vertices);
    return .{ .vertices = mesh_vertices, .triangles = try triangles.toOwnedSlice(gpa) };
}

const Type = enum {
    i8,
    u8,
    i16,
    u16,
    i32,
    u32,
    f32,
    f64,

    fn parse(name: []const u8) ?Type {
        const old = [_][]const u8{ "char", "uchar", "short", "ushort", "int", "uint", "float", "double" };
        const new = [_][]const u8{ "int8", "uint8", "int16", "uint16", "int32", "uint32", "float32", "float64" };
        for (old, new, std.enums.values(Type)) |a, b, t| {
            if (std.mem.eql(u8, name, a) or std.mem.eql(u8, name, b)) return t;
        }
        return null;
    }
};

const Property = struct {
    type: Type,
    /// The type of the length, for lists.
    length: ?Type = null,
    role: Role,
    /// Which number of the role.
    index: u8 = 0,

    const Role = enum { position, normal, uv, color, corners, other };

    fn known(name: []const u8) struct { Role, u8 } {
        const names = [_]struct { []const u8, Role, u8 }{
            .{ "x", .position, 0 },  .{ "y", .position, 1 },             .{ "z", .position, 2 },
            .{ "nx", .normal, 0 },   .{ "ny", .normal, 1 },              .{ "nz", .normal, 2 },
            .{ "s", .uv, 0 },        .{ "t", .uv, 1 },                   .{ "u", .uv, 0 },
            .{ "v", .uv, 1 },        .{ "texture_u", .uv, 0 },           .{ "texture_v", .uv, 1 },
            .{ "red", .color, 0 },   .{ "green", .color, 1 },            .{ "blue", .color, 2 },
            .{ "alpha", .color, 3 }, .{ "vertex_indices", .corners, 0 }, .{ "vertex_index", .corners, 0 },
        };
        for (names) |n| if (std.mem.eql(u8, name, n[0])) return .{ n[1], n[2] };
        return .{ .other, 0 };
    }
};

const Element = struct { name: []const u8, count: usize, properties: []const Property };

const Reader = struct {
    temp: Allocator,
    bytes: []const u8,
    position: usize = 0,
    /// Where the triangles of each polygon with more than three corners start and end.
    fans: std.ArrayList([2]usize) = .empty,
    /// Null for text.
    byte_order: ?std.builtin.Endian = null,

    fn line(r: *Reader) Model.ReadError![]const u8 {
        const rest = r.bytes[r.position..];
        const end = std.mem.indexOfScalar(u8, rest, '\n') orelse return error.InvalidModel;
        r.position += end + 1;
        return std.mem.trimEnd(u8, rest[0..end], "\r");
    }

    fn readHeader(r: *Reader) Model.ReadError![]const Element {
        if (!std.mem.eql(u8, try r.line(), "ply")) return error.InvalidModel;
        var elements: std.ArrayList(Element) = .empty;
        var properties: std.ArrayList(Property) = .empty;
        var has_format = false;
        while (true) {
            var words = std.mem.tokenizeScalar(u8, try r.line(), ' ');
            const Statement = enum { format, element, property, end_header };
            const kind = std.meta.stringToEnum(Statement, words.next() orelse continue) orelse continue;
            if (kind != .format and !has_format) return error.InvalidModel;
            if (kind == .element or kind == .end_header) {
                if (elements.items.len > 0) elements.items[elements.items.len - 1].properties = try properties.toOwnedSlice(r.temp);
            }
            switch (kind) {
                .format => {
                    const Format = enum { ascii, binary_little_endian, binary_big_endian };
                    r.byte_order = switch (std.meta.stringToEnum(Format, words.next() orelse "") orelse return error.InvalidModel) {
                        .ascii => null,
                        .binary_little_endian => .little,
                        .binary_big_endian => .big,
                    };
                    has_format = true;
                },
                .element => {
                    const name = words.next() orelse return error.InvalidModel;
                    const count = std.fmt.parseInt(usize, words.next() orelse "", 10) catch return error.InvalidModel;
                    // Every element takes at least a byte.
                    if (count > r.bytes.len) return error.InvalidModel;
                    try elements.append(r.temp, .{ .name = name, .count = count, .properties = &.{} });
                },
                .property => {
                    if (elements.items.len == 0) return error.InvalidModel;
                    var type_name = words.next() orelse return error.InvalidModel;
                    var length: ?Type = null;
                    if (std.mem.eql(u8, type_name, "list")) {
                        length = Type.parse(words.next() orelse "") orelse return error.InvalidModel;
                        type_name = words.next() orelse return error.InvalidModel;
                    }
                    const role, const index = Property.known(words.next() orelse return error.InvalidModel);
                    try properties.append(r.temp, .{
                        .type = Type.parse(type_name) orelse return error.InvalidModel,
                        .length = length,
                        // Lists hold the corners of faces and nothing else that is known.
                        .role = if ((role == .corners) == (length != null)) role else .other,
                        .index = index,
                    });
                },
                .end_header => break,
            }
        }
        for (elements.items) |e| if (e.properties.len == 0 and e.count > 0) return error.InvalidModel;
        return elements.items;
    }

    fn readNumber(r: *Reader, t: Type) Model.ReadError!f64 {
        const order = r.byte_order orelse {
            const separators = " \t\r\n";
            const start = std.mem.indexOfNonePos(u8, r.bytes, r.position, separators) orelse return error.InvalidModel;
            const end = std.mem.indexOfAnyPos(u8, r.bytes, start, separators) orelse r.bytes.len;
            r.position = end;
            return std.fmt.parseFloat(f64, r.bytes[start..end]) catch error.InvalidModel;
        };
        switch (t) {
            inline else => |tag| {
                const N = switch (tag) {
                    .i8 => i8,
                    .u8 => u8,
                    .i16 => i16,
                    .u16 => u16,
                    .i32 => i32,
                    .u32, .f32 => u32,
                    .f64 => u64,
                };
                const size = @sizeOf(N);
                if (r.bytes.len - r.position < size) return error.InvalidModel;
                const v = std.mem.readInt(N, r.bytes[r.position..][0..size], order);
                r.position += size;
                return switch (tag) {
                    .f32 => @as(f32, @bitCast(v)),
                    .f64 => @bitCast(v),
                    else => @floatFromInt(v),
                };
            },
        }
    }

    /// Reads a whole number from 0 to `max`.
    fn readCount(r: *Reader, t: Type, max: f64) Model.ReadError!u32 {
        const v = try r.readNumber(t);
        if (!(v >= 0 and v <= max) or v != @floor(v)) return error.InvalidModel;
        return @intFromFloat(v);
    }

    fn skipList(r: *Reader, p: Property) Model.ReadError!void {
        for (0..try r.readCount(p.length.?, 1 << 30)) |_| _ = try r.readNumber(p.type);
    }

    fn readVertex(r: *Reader, properties: []const Property) Model.ReadError!Vertex {
        var position: [3]f32 = @splat(0);
        var normal: [3]f32 = @splat(0);
        var out: Vertex = .{ .position = .zero, .normal = .zero };
        for (properties) |p| {
            if (p.length != null) {
                try r.skipList(p);
                continue;
            }
            const v = try r.readNumber(p.type);
            const single: f32 = @floatCast(v);
            if (p.role != .other and !std.math.isFinite(single)) return error.InvalidModel;
            switch (p.role) {
                .position => position[p.index] = single,
                .normal => normal[p.index] = single,
                // The origin of images is at the bottom, as in most programs that write these files.
                .uv => out.uv[p.index] = if (p.index == 1) 1 - single else single,
                .color => {
                    const largest: f64 = switch (p.type) {
                        .f32, .f64 => 1,
                        .u16 => 65535,
                        else => 255,
                    };
                    out.color[p.index] = @intFromFloat(@round(std.math.clamp(v / largest, 0, 1) * 255));
                },
                .corners, .other => {},
            }
        }
        out.position = .fromArray(position);
        out.normal = Vec3.fromArray(normal).normalize();
        return out;
    }

    fn readFace(r: *Reader, gpa: Allocator, properties: []const Property, triangles: ?*std.ArrayList([3]u32)) Model.ReadError!void {
        for (properties) |p| {
            if (p.length == null) {
                _ = try r.readNumber(p.type);
                continue;
            }
            const out = triangles orelse {
                try r.skipList(p);
                continue;
            };
            if (p.role != .corners) {
                try r.skipList(p);
                continue;
            }
            var first: u32 = 0;
            var last: u32 = 0;
            const start = out.items.len;
            for (0..try r.readCount(p.length.?, 1 << 30)) |i| {
                const corner = try r.readCount(p.type, std.math.maxInt(u32));
                if (i == 0) first = corner;
                if (i >= 2) try out.append(gpa, .{ first, last, corner });
                last = corner;
            }
            if (out.items.len > start + 1) try r.fans.append(r.temp, .{ start, out.items.len });
        }
    }
};

const testing = std.testing;

const text_file =
    \\ply
    \\format ascii 1.0
    \\comment a square
    \\element vertex 4
    \\property float x
    \\property float y
    \\property double z
    \\property uchar red
    \\property uchar green
    \\property uchar blue
    \\property float confidence
    \\property float s
    \\property float t
    \\element face 1
    \\property uchar flags
    \\property list uchar int vertex_indices
    \\end_header
    \\0 0 0 255 0 0 0.5 0 0
    \\1 0 0 0 255 0 0.5 1 0
    \\1 1 0 0 0 255 0.5 1 1
    \\0 1 0 9 9 9 0.5 0 1
    \\7 4 0 1 2 3
    \\
;

fn readText(gpa: Allocator) !void {
    const mesh = try read(gpa, text_file);
    defer mesh.deinit(gpa);
    try mesh.validate();
    try testing.expectEqualSlices([3]u32, &.{ .{ 0, 1, 2 }, .{ 0, 2, 3 } }, mesh.triangles);
    try testing.expectEqual(Vec3.init(1, 1, 0), mesh.vertices[2].position);
    try testing.expectEqual(Vec3.init(0, 0, 1), mesh.vertices[2].normal);
    try testing.expectEqual([4]u8{ 0, 0, 255, 255 }, mesh.vertices[2].color);
    try testing.expectEqual([2]f32{ 1, 0 }, mesh.vertices[2].uv);
}

test "text files" {
    try testing.checkAllAllocationFailures(testing.allocator, readText, .{});
}

test "binary files of both byte orders" {
    const gpa = testing.allocator;
    inline for (.{ std.builtin.Endian.little, std.builtin.Endian.big }) |order| {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        const w = &out.writer;
        try w.print("ply\r\nformat binary_{t}_endian 1.0\r\nelement vertex 3\r\nproperty float x\r\nproperty short y\r\nproperty float nz\r\n" ++
            "element face 1\r\nproperty list uint8 uint32 vertex_index\r\nend_header\r\n", .{order});
        for ([_]f32{ 0.5, 1, 0 }, [_]i16{ 0, 0, -3 }) |x, y| {
            try w.writeInt(u32, @bitCast(x), order);
            try w.writeInt(i16, y, order);
            try w.writeInt(u32, @bitCast(@as(f32, 2)), order);
        }
        try w.writeByte(3);
        for ([_]u32{ 2, 1, 0 }) |i| try w.writeInt(u32, i, order);
        const mesh = try read(gpa, out.written());
        defer mesh.deinit(gpa);
        try testing.expectEqualSlices([3]u32, &.{.{ 2, 1, 0 }}, mesh.triangles);
        try testing.expectEqual(Vec3.init(0, -3, 0), mesh.vertices[2].position);
        try testing.expectEqual(Vec3.init(0, 0, 1), mesh.vertices[0].normal);
        try testing.expectError(error.InvalidModel, read(gpa, out.written()[0 .. out.written().len - 1]));
    }
}

test "damaged files are refused" {
    const gpa = testing.allocator;
    for ([_][2][]const u8{
        .{ "vertex 4", "vertex 5" },    .{ "vertex 4", "vertex 99999999999" },  .{ "4 0 1 2 3", "4 0 1 2 4" },
        .{ "4 0 1 2 3", "4 0 1 2 -1" }, .{ "4 0 1 2 3", "4000000000 0 1 2 3" }, .{ "ascii", "text" },
        .{ "float x", "number x" },     .{ "1 1 0 0", "1 nan 0 0" },            .{ "end_header", "" },
    }) |change| {
        const text = try std.mem.replaceOwned(u8, gpa, text_file, change[0], change[1]);
        defer gpa.free(text);
        try testing.expectError(error.InvalidModel, read(gpa, text));
    }
}

test "faces that are not convex" {
    const file =
        \\ply
        \\format ascii 1.0
        \\element vertex 4
        \\property float x
        \\property float y
        \\property float z
        \\element face 1
        \\property list uchar int vertex_indices
        \\end_header
        \\0 0 0
        \\2 1 0
        \\0 2 0
        \\0.5 1 0
        \\4 0 1 2 3
        \\
    ;
    const mesh = try read(testing.allocator, file);
    defer mesh.deinit(testing.allocator);
    try testing.expectEqual(2, mesh.triangles.len);
    for (mesh.triangles) |t| {
        const a = mesh.vertices[t[0]].position;
        try testing.expect(mesh.vertices[t[1]].position.sub(a).cross(mesh.vertices[t[2]].position.sub(a)).z > 0);
    }
}
