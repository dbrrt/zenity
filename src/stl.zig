//! Reads and writes STL files, which hold triangles and nothing else.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Vec3 = @import("math.zig").Vec3;
const scene = @import("scene.zig");
const Mesh = scene.Mesh;
const Vertex = scene.Vertex;
const Model = @import("Model.zig");

const header_len = 80;
const triangle_len = 50;

/// The caller owns the result. Every triangle has corners of its own; use `mesh_tools.weld` and
/// `mesh_tools.smoothNormals` to join them.
pub fn read(gpa: Allocator, bytes: []const u8) Model.ReadError!Mesh {
    var corners: std.ArrayList(Vec3) = .empty;
    defer corners.deinit(gpa);
    // Text files start with "solid", but so do some binary ones.
    if (binaryCount(bytes)) |count| {
        try corners.ensureTotalCapacityPrecise(gpa, count * 3);
        for (0..count) |i| {
            const triangle = bytes[header_len + 4 + i * triangle_len ..][0..triangle_len];
            for (0..3) |c| corners.appendAssumeCapacity(readVec3(triangle[12 + c * 12 ..][0..12]));
        }
    } else {
        var words = std.mem.tokenizeAny(u8, bytes, " \t\r\n");
        if (!std.mem.eql(u8, words.next() orelse "", "solid")) return error.InvalidModel;
        while (words.next()) |word| {
            if (!std.mem.eql(u8, word, "vertex")) continue;
            var p: [3]f32 = undefined;
            for (&p) |*v| v.* = std.fmt.parseFloat(f32, words.next() orelse return error.InvalidModel) catch return error.InvalidModel;
            try corners.append(gpa, .fromArray(p));
        }
    }
    if (corners.items.len % 3 != 0 or corners.items.len > std.math.maxInt(u32)) return error.InvalidModel;
    for (corners.items) |p| if (!p.isFinite()) return error.InvalidModel;

    const vertices = try gpa.alloc(Vertex, corners.items.len);
    errdefer gpa.free(vertices);
    const triangles = try gpa.alloc([3]u32, corners.items.len / 3);
    for (triangles, 0..) |*t, i| {
        const p = corners.items[i * 3 ..][0..3];
        const normal = p[1].sub(p[0]).cross(p[2].sub(p[0])).normalize();
        for (t, p, 0..) |*index, position, c| {
            index.* = @intCast(i * 3 + c);
            vertices[index.*] = .{ .position = position, .normal = normal };
        }
    }
    return .{ .vertices = vertices, .triangles = triangles };
}

fn binaryCount(bytes: []const u8) ?usize {
    if (bytes.len < header_len + 4) return null;
    const count = std.mem.readInt(u32, bytes[header_len..][0..4], .little);
    return if (bytes.len == header_len + 4 + @as(u64, count) * triangle_len) count else null;
}

fn readVec3(bytes: *const [12]u8) Vec3 {
    var out: [3]f32 = undefined;
    for (&out, 0..) |*o, i| o.* = @bitCast(std.mem.readInt(u32, bytes[i * 4 ..][0..4], .little));
    return .fromArray(out);
}

/// Writes a valid mesh in binary form. Does not flush `out`.
pub fn write(out: *std.Io.Writer, mesh: Mesh) std.Io.Writer.Error!void {
    try out.splatByteAll(0, header_len);
    try out.writeInt(u32, @intCast(mesh.triangles.len), .little);
    for (mesh.triangles) |t| {
        var p: [3]Vec3 = undefined;
        for (&p, t) |*to, i| to.* = mesh.vertices[i].position;
        const normal = p[1].sub(p[0]).cross(p[2].sub(p[0])).normalize();
        for ([_]Vec3{ normal, p[0], p[1], p[2] }) |v| for (v.toArray()) |c| try out.writeInt(u32, @bitCast(c), .little);
        try out.writeInt(u16, 0, .little);
    }
}

const testing = std.testing;

fn roundTrip(gpa: Allocator) !void {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    write(&out.writer, scene.meshes.cube) catch return error.OutOfMemory;
    const mesh = try read(gpa, out.written());
    defer mesh.deinit(gpa);
    try testing.expectEqual(12, mesh.triangles.len);
    for (scene.meshes.cube.triangles, 0..) |t, i| for (t, 0..) |index, c| {
        const v = scene.meshes.cube.vertices[index];
        try testing.expectEqual(v.position, mesh.vertices[i * 3 + c].position);
        try testing.expect(v.normal.distance(mesh.vertices[i * 3 + c].normal) < 1e-6);
    };
}

test "binary files" {
    try testing.checkAllAllocationFailures(testing.allocator, roundTrip, .{});
}

test "text files and damaged ones" {
    const text =
        \\solid thing
        \\ facet normal 0 0 0
        \\  outer loop
        \\   vertex 0 0 0
        \\   vertex 1 0 0
        \\   vertex 0 1e0 0
        \\  endloop
        \\ endfacet
        \\endsolid thing
    ;
    const mesh = try read(testing.allocator, text);
    defer mesh.deinit(testing.allocator);
    try testing.expectEqual(1, mesh.triangles.len);
    try testing.expectEqual(Vec3.init(0, 0, 1), mesh.vertices[2].normal);
    for ([_][]const u8{ "", "liquid", "solid vertex 1 2", "solid vertex 1 2 3", "solid vertex 1 2 x", "solid vertex nan 1 1 vertex 0 0 0 vertex 0 0 0" }) |bad| {
        try testing.expectError(error.InvalidModel, read(testing.allocator, bad));
    }
}
