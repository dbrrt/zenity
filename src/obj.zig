//! Reads Wavefront OBJ files.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Vec3 = @import("math.zig").Vec3;
const scene = @import("scene.zig");
const Vertex = scene.Vertex;
const Model = @import("Model.zig");

/// The caller owns the result. Curves and points are left out. Polygons must be convex.
pub fn read(gpa: Allocator, bytes: []const u8) Model.ReadError!Model {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var temp: std.heap.ArenaAllocator = .init(gpa);
    defer temp.deinit();
    var reader: Reader = .{ .temp = temp.allocator() };
    try reader.readAll(bytes);
    return reader.finish(&arena);
}

const Reader = struct {
    temp: Allocator,
    positions: std.ArrayList(Vec3) = .empty,
    colors: std.ArrayList([4]u8) = .empty,
    uvs: std.ArrayList([2]f32) = .empty,
    normals: std.ArrayList(Vec3) = .empty,
    corners: std.ArrayList(Corner) = .empty,
    /// Three corners each.
    triangles: std.ArrayList(Triangle) = .empty,
    /// Names of objects and groups that have faces.
    names: std.ArrayList([]const u8) = .empty,
    name: []const u8 = "",
    /// Whether `name` is the last of `names`.
    name_used: bool = false,
    smooth: u32 = 0,

    const Corner = struct { position: u32, uv: ?u32, normal: ?u32 };
    const Triangle = struct { corners: [3]Corner, smooth: u32, name: u32 };

    fn readAll(r: *Reader, bytes: []const u8) Model.ReadError!void {
        var text = bytes;
        // A backslash joins a line with the next.
        if (std.mem.indexOfScalar(u8, bytes, '\\') != null) {
            const copy = try r.temp.dupe(u8, bytes);
            for (copy, 0..) |*c, i| {
                if (c.* != '\\') continue;
                var end = i + 1;
                if (end < copy.len and copy[end] == '\r') end += 1;
                if (end < copy.len and copy[end] == '\n') @memset(copy[i .. end + 1], ' ');
            }
            text = copy;
        }
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |line| try r.readLine(line);
    }

    fn readLine(r: *Reader, whole: []const u8) Model.ReadError!void {
        const line = whole[0 .. std.mem.indexOfScalar(u8, whole, '#') orelse whole.len];
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const kind = std.meta.stringToEnum(Statement, words.next() orelse return) orelse return;
        switch (kind) {
            .v => {
                var values: [6]f32 = undefined;
                const n = try readFloats(&words, &values);
                if (n < 3) return error.InvalidModel;
                try r.positions.append(r.temp, .init(values[0], values[1], values[2]));
                var color: [4]u8 = @splat(255);
                if (n == 6) for (color[0..3], values[3..6]) |*c, v| {
                    c.* = @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
                };
                try r.colors.append(r.temp, color);
            },
            .vt => {
                var values: [3]f32 = @splat(0);
                if (try readFloats(&words, &values) < 1) return error.InvalidModel;
                // The origin of images is at the bottom in OBJ files.
                try r.uvs.append(r.temp, .{ values[0], 1 - values[1] });
            },
            .vn => {
                var values: [3]f32 = undefined;
                if (try readFloats(&words, &values) != 3) return error.InvalidModel;
                try r.normals.append(r.temp, Vec3.fromArray(values).normalize());
            },
            .o, .g => {
                const name = std.mem.trim(u8, words.rest(), " \t");
                if (!std.mem.eql(u8, name, r.name)) r.name_used = false;
                r.name = name;
            },
            .s => {
                const word = words.next() orelse return error.InvalidModel;
                r.smooth = if (std.mem.eql(u8, word, "off")) 0 else std.fmt.parseInt(u32, word, 10) catch return error.InvalidModel;
            },
            .f => {
                r.corners.clearRetainingCapacity();
                while (words.next()) |word| try r.corners.append(r.temp, try r.readCorner(word));
                const corners = r.corners.items;
                if (corners.len < 3) return error.InvalidModel;
                if (!r.name_used) {
                    try r.names.append(r.temp, r.name);
                    r.name_used = true;
                }
                for (1..corners.len - 1) |i| try r.triangles.append(r.temp, .{
                    .corners = .{ corners[0], corners[i], corners[i + 1] },
                    .smooth = r.smooth,
                    .name = @intCast(r.names.items.len - 1),
                });
            },
        }
    }

    const Statement = enum { v, vt, vn, o, g, s, f };

    fn readFloats(words: *std.mem.TokenIterator(u8, .any), out: []f32) Model.ReadError!usize {
        var n: usize = 0;
        while (words.next()) |word| {
            if (n == out.len) break;
            out[n] = std.fmt.parseFloat(f32, word) catch return error.InvalidModel;
            if (!std.math.isFinite(out[n])) return error.InvalidModel;
            n += 1;
        }
        return n;
    }

    fn readCorner(r: Reader, word: []const u8) Model.ReadError!Corner {
        var parts = std.mem.splitScalar(u8, word, '/');
        const position = try index(parts.first(), r.positions.items.len) orelse return error.InvalidModel;
        const uv = if (parts.next()) |p| try index(p, r.uvs.items.len) else null;
        const normal = if (parts.next()) |p| try index(p, r.normals.items.len) else null;
        return .{ .position = position, .uv = uv, .normal = normal };
    }

    /// Counts from 1, or backwards from the latest if negative. Null if left out.
    fn index(text: []const u8, len: usize) Model.ReadError!?u32 {
        if (text.len == 0) return null;
        const i = std.fmt.parseInt(i64, text, 10) catch return error.InvalidModel;
        const at = if (i < 0) i + @as(i64, @intCast(len)) else i - 1;
        if (at < 0 or at >= len) return error.InvalidModel;
        return std.math.cast(u32, at) orelse error.InvalidModel;
    }

    fn faceNormal(r: Reader, t: Triangle) Vec3 {
        const p = r.positions.items;
        const a = p[t.corners[0].position];
        return p[t.corners[1].position].sub(a).cross(p[t.corners[2].position].sub(a)).normalize();
    }

    const SmoothKey = struct { position: u32, group: u32 };

    /// The mean direction of the triangles around each point, weighted by their angle there.
    fn smoothNormals(r: Reader) Allocator.Error!std.AutoHashMapUnmanaged(SmoothKey, Vec3) {
        var out: std.AutoHashMapUnmanaged(SmoothKey, Vec3) = .empty;
        const p = r.positions.items;
        for (r.triangles.items) |t| {
            if (t.smooth == 0) continue;
            const normal = r.faceNormal(t);
            for (t.corners, 0..) |c, i| {
                const to_next = p[t.corners[(i + 1) % 3].position].sub(p[c.position]).normalize();
                const to_last = p[t.corners[(i + 2) % 3].position].sub(p[c.position]).normalize();
                const angle = std.math.acos(std.math.clamp(to_next.dot(to_last), -1, 1));
                const entry = try out.getOrPutValue(r.temp, .{ .position = c.position, .group = t.smooth }, .zero);
                entry.value_ptr.* = entry.value_ptr.add(normal.scale(angle));
            }
        }
        return out;
    }

    fn finish(r: *Reader, arena: *std.heap.ArenaAllocator) Model.ReadError!Model {
        const gpa = arena.allocator();
        const smooth = try r.smoothNormals();

        const Key = struct { corner: Corner, normal: enum { given, smooth, flat }, id: u32 };
        const Building = struct {
            vertices: std.ArrayList(Vertex) = .empty,
            triangles: std.ArrayList([3]u32) = .empty,
            known: std.AutoHashMapUnmanaged(Key, u32) = .empty,
        };
        const building = try r.temp.alloc(Building, r.names.items.len);
        @memset(building, .{});
        for (r.triangles.items, 0..) |t, number| {
            const b = &building[t.name];
            const flat = r.faceNormal(t);
            var out: [3]u32 = undefined;
            for (&out, t.corners) |*o, c| {
                const key: Key = if (c.normal != null)
                    .{ .corner = c, .normal = .given, .id = 0 }
                else if (t.smooth != 0)
                    .{ .corner = c, .normal = .smooth, .id = t.smooth }
                else
                    .{ .corner = c, .normal = .flat, .id = @truncate(number) };
                const entry = try b.known.getOrPut(r.temp, key);
                if (!entry.found_existing) {
                    entry.value_ptr.* = std.math.cast(u32, b.vertices.items.len) orelse return error.InvalidModel;
                    try b.vertices.append(gpa, .{
                        .position = r.positions.items[c.position],
                        .normal = switch (key.normal) {
                            .given => r.normals.items[c.normal.?],
                            .smooth => smooth.get(.{ .position = c.position, .group = t.smooth }).?.normalize(),
                            .flat => flat,
                        },
                        .uv = if (c.uv) |uv| r.uvs.items[uv] else .{ 0, 0 },
                        .color = r.colors.items[c.position],
                    });
                }
                o.* = entry.value_ptr.*;
            }
            try b.triangles.append(gpa, out);
        }

        const meshes = try gpa.alloc(scene.Mesh, building.len);
        const nodes = try gpa.alloc(Model.Node, building.len);
        const parts = try gpa.alloc(Model.Part, building.len);
        for (building, meshes, nodes, parts, 0..) |*b, *mesh, *node, *part, i| {
            mesh.* = .{ .vertices = b.vertices.items, .triangles = b.triangles.items };
            node.* = .{ .name = try gpa.dupe(u8, r.names.items[i]) };
            part.* = .{ .node = @intCast(i), .mesh = mesh };
        }
        return .{ .arena = arena.state, .meshes = meshes, .nodes = nodes, .parts = parts };
    }
};

const testing = std.testing;

const two_objects =
    \\# A square and a triangle that share points.
    \\v 0 0 0
    \\v 1 0 0
    \\v 1 1 0 1 0 0
    \\v 0 1 0
    \\vt 0 0
    \\vt 1 0.25
    \\vn 0 0 2
    \\o first
    \\f 1/1/1 2/2/1 3//1 \
    \\  4//1
    \\o second one
    \\f -4 -2 -1
    \\
;

fn readTwo(gpa: Allocator) !void {
    const m = try read(gpa, two_objects);
    defer m.deinit(gpa);
    try testing.expectEqual(2, m.meshes.len);
    try testing.expectEqualStrings("second one", m.nodes[m.parts[1].node].name);
    const mesh = m.meshes[0];
    try testing.expectEqual(4, mesh.vertices.len);
    try testing.expectEqualSlices([3]u32, &.{ .{ 0, 1, 2 }, .{ 0, 2, 3 } }, mesh.triangles);
    try testing.expectEqual(Vec3.init(0, 0, 1), mesh.vertices[0].normal);
    try testing.expectEqual([2]f32{ 1, 0.75 }, mesh.vertices[1].uv);
    try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, mesh.vertices[2].color);
    // Computed.
    try testing.expectEqual(Vec3.init(0, 0, 1), m.meshes[1].vertices[0].normal);
    for (m.meshes) |each| try each.validate();
}

test "objects, polygons, relative indices, colours and joined lines" {
    try testing.checkAllAllocationFailures(testing.allocator, readTwo, .{});
}

test "smoothing groups" {
    // Two sides of a roof.
    const points = "v 0 0 1\nv 0 0 -1\nv 1 -1 0\nv -1 -1 0\n";
    const faces = "f 1 3 2\nf 1 2 4\n";
    const flat = try read(testing.allocator, points ++ faces);
    defer flat.deinit(testing.allocator);
    try testing.expectEqual(6, flat.meshes[0].vertices.len);
    const smooth = try read(testing.allocator, points ++ "s 1\n" ++ faces);
    defer smooth.deinit(testing.allocator);
    try testing.expectEqual(4, smooth.meshes[0].vertices.len);
    try testing.expect(smooth.meshes[0].vertices[0].normal.distance(.init(0, 1, 0)) < 1e-6);
}

test "damaged files are refused" {
    for ([_][]const u8{ "v 1 2", "v 1 2 x", "v nan 0 0", "f 1 2 3", "v 0 0 0\nf 1 1", "v 0 0 0\nf 0 1 1", "v 0 0 0\nf 1/1 1 1", "vn 1 0", "s x" }) |text| {
        try testing.expectError(error.InvalidModel, read(testing.allocator, text));
    }
    const empty = try read(testing.allocator, "");
    defer empty.deinit(testing.allocator);
    try testing.expectEqual(0, empty.parts.len);
}
