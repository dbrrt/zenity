//! Makes new meshes from existing ones. The caller owns each result and releases it with
//! `Mesh.deinit`. The input must be valid, as checked by `Mesh.validate`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("math.zig");
const Vec3 = math.Vec3;
const scene = @import("scene.zig");
const Mesh = scene.Mesh;
const Vertex = scene.Vertex;
const Transform = scene.Transform;

/// Replaces normals by the average direction of the surrounding triangles, weighted by angle.
/// Only triangles that share a vertex index are smoothed together; `weld` first to join others.
pub fn smoothNormals(gpa: Allocator, mesh: Mesh) Allocator.Error!Mesh {
    const vertices = try gpa.dupe(Vertex, mesh.vertices);
    errdefer gpa.free(vertices);
    const triangles = try gpa.dupe([3]u32, mesh.triangles);
    computeNormals(vertices, triangles);
    return .{ .vertices = vertices, .triangles = triangles };
}

/// Like `smoothNormals`, but changes the vertices in place.
pub fn computeNormals(vertices: []Vertex, triangles: []const [3]u32) void {
    for (vertices) |*v| v.normal = .zero;
    for (triangles) |t| {
        const p = [3]Vec3{ vertices[t[0]].position, vertices[t[1]].position, vertices[t[2]].position };
        const face = p[1].sub(p[0]).normalize().cross(p[2].sub(p[0]).normalize()).normalize();
        for (t, 0..) |vertex, i| {
            const a = p[(i + 1) % 3].sub(p[i]).normalize();
            const b = p[(i + 2) % 3].sub(p[i]).normalize();
            // Weighting by angle makes the result independent of how a face is split up.
            const angle = std.math.acos(std.math.clamp(a.dot(b), -1, 1));
            vertices[vertex].normal = vertices[vertex].normal.add(face.scale(angle));
        }
    }
    for (vertices) |*v| v.normal = v.normal.normalize();
}

/// Gives every triangle its own three vertices and its own normal, for a faceted look.
pub fn flatNormals(gpa: Allocator, mesh: Mesh) Allocator.Error!Mesh {
    const vertices = try gpa.alloc(Vertex, mesh.triangles.len * 3);
    errdefer gpa.free(vertices);
    const triangles = try gpa.alloc([3]u32, mesh.triangles.len);
    for (mesh.triangles, triangles, 0..) |from, *to, i| {
        const base: u32 = @intCast(i * 3);
        to.* = .{ base, base + 1, base + 2 };
        const out = vertices[base..][0..3];
        for (out, from) |*v, index| v.* = mesh.vertices[index];
        const normal = out[1].position.sub(out[0].position).normalize()
            .cross(out[2].position.sub(out[0].position).normalize()).normalize();
        for (out) |*v| v.normal = normal;
    }
    return .{ .vertices = vertices, .triangles = triangles };
}

pub const Part = struct { mesh: Mesh, transform: Transform = .{} };

/// Joins meshes into one, so that they need a single draw call.
pub fn merge(gpa: Allocator, parts: []const Part) (Allocator.Error || error{MeshTooLarge})!Mesh {
    var vertex_count: usize = 0;
    var triangle_count: usize = 0;
    for (parts) |part| {
        vertex_count += part.mesh.vertices.len;
        triangle_count += part.mesh.triangles.len;
    }
    if (vertex_count > std.math.maxInt(u32)) return error.MeshTooLarge;
    const vertices = try gpa.alloc(Vertex, vertex_count);
    errdefer gpa.free(vertices);
    const triangles = try gpa.alloc([3]u32, triangle_count);

    var v: usize = 0;
    var t: usize = 0;
    for (parts) |part| {
        const model = part.transform.matrix();
        const normals: math.NormalMatrix = .init(model);
        const base: u32 = @intCast(v);
        for (part.mesh.vertices) |vertex| {
            vertices[v] = vertex;
            vertices[v].position = model.transformPoint(vertex.position);
            vertices[v].normal = normals.apply(vertex.normal);
            v += 1;
        }
        for (part.mesh.triangles) |triangle| {
            triangles[t] = .{ base + triangle[0], base + triangle[1], base + triangle[2] };
            if (normals.mirrored) std.mem.swap(u32, &triangles[t][1], &triangles[t][2]);
            t += 1;
        }
    }
    return .{ .vertices = vertices, .triangles = triangles };
}

pub fn transformed(gpa: Allocator, mesh: Mesh, transform: Transform) (Allocator.Error || error{MeshTooLarge})!Mesh {
    return merge(gpa, &.{.{ .mesh = mesh, .transform = transform }});
}

pub const WeldOptions = struct {
    /// Positions closer than this are the same. Must be positive.
    distance: f32 = 1e-5,
    /// Also joins vertices whose other attributes differ, keeping those of the first.
    positions_only: bool = false,
};

/// Joins equal vertices, and drops triangles that collapse and vertices that nothing uses.
pub fn weld(gpa: Allocator, mesh: Mesh, options: WeldOptions) Allocator.Error!Mesh {
    std.debug.assert(options.distance > 0);
    const none = std.math.maxInt(u32);
    // Cells as large as the distance, each with a list of the vertices kept in it.
    var cells: std.AutoHashMapUnmanaged([3]i64, u32) = .empty;
    defer cells.deinit(gpa);
    var next: std.ArrayList(u32) = .empty;
    defer next.deinit(gpa);
    var vertices: std.ArrayList(Vertex) = .empty;
    defer vertices.deinit(gpa);
    var triangles: std.ArrayList([3]u32) = .empty;
    defer triangles.deinit(gpa);

    const remap = try gpa.alloc(u32, mesh.vertices.len);
    defer gpa.free(remap);
    @memset(remap, none);

    for (mesh.triangles) |triangle| {
        var out: [3]u32 = undefined;
        for (&out, triangle) |*to, from| {
            if (remap[from] == none) {
                const vertex = mesh.vertices[from];
                const cell = cellOf(vertex.position, options.distance);
                remap[from] = find(cells, next.items, vertices.items, vertex, cell, options) orelse new: {
                    const index: u32 = @intCast(vertices.items.len);
                    try vertices.append(gpa, vertex);
                    const entry = try cells.getOrPutValue(gpa, cell, none);
                    try next.append(gpa, entry.value_ptr.*);
                    entry.value_ptr.* = index;
                    break :new index;
                };
            }
            to.* = remap[from];
        }
        if (out[0] != out[1] and out[1] != out[2] and out[2] != out[0]) try triangles.append(gpa, out);
    }
    const owned = try vertices.toOwnedSlice(gpa);
    errdefer gpa.free(owned);
    return .{ .vertices = owned, .triangles = try triangles.toOwnedSlice(gpa) };
}

fn cellOf(p: Vec3, size: f32) [3]i64 {
    var out: [3]i64 = undefined;
    for (&out, p.toArray()) |*c, v| c.* = std.math.lossyCast(i64, @floor(@as(f64, v) / size));
    return out;
}

fn find(
    cells: std.AutoHashMapUnmanaged([3]i64, u32),
    next: []const u32,
    vertices: []const Vertex,
    vertex: Vertex,
    cell: [3]i64,
    options: WeldOptions,
) ?u32 {
    // A match may lie just across a border, so the neighbouring cells count too.
    for (0..27) |i| {
        const near = [3]i64{
            cell[0] +| (@as(i64, @intCast(i % 3)) - 1),
            cell[1] +| (@as(i64, @intCast(i / 3 % 3)) - 1),
            cell[2] +| (@as(i64, @intCast(i / 9)) - 1),
        };
        var index = cells.get(near) orelse continue;
        while (index != std.math.maxInt(u32)) : (index = next[index]) {
            const other = vertices[index];
            if (other.position.distance(vertex.position) > options.distance) continue;
            if (options.positions_only or sameAttributes(other, vertex)) return index;
        }
    }
    return null;
}

fn sameAttributes(a: Vertex, b: Vertex) bool {
    return std.mem.eql(u8, &a.color, &b.color) and a.normal.sub(b.normal).maxAbs() < 1e-4 and
        @abs(a.uv[0] - b.uv[0]) < 1e-5 and @abs(a.uv[1] - b.uv[1]) < 1e-5;
}

const testing = std.testing;
const cube = scene.meshes.cube;

test "smooth normals of a welded cube point along its diagonals" {
    const gpa = testing.allocator;
    const welded = try weld(gpa, cube, .{ .positions_only = true });
    defer welded.deinit(gpa);
    try testing.expectEqual(8, welded.vertices.len);
    try testing.expectEqual(12, welded.triangles.len);
    const smooth = try smoothNormals(gpa, welded);
    defer smooth.deinit(gpa);
    for (smooth.vertices) |v| try testing.expect(v.normal.dot(v.position.normalize()) > 0.99999);
}

test "flat normals match the faces" {
    const gpa = testing.allocator;
    const ball = try @import("shapes.zig").sphere(gpa, .{ .segments = 8, .rings = 4 });
    defer ball.deinit(gpa);
    const flat = try flatNormals(gpa, ball);
    defer flat.deinit(gpa);
    try testing.expectEqual(ball.triangles.len * 3, flat.vertices.len);
    for (flat.triangles) |t| {
        const a = flat.vertices[t[0]];
        for (t) |i| {
            try testing.expectEqual(a.normal, flat.vertices[i].normal);
            try testing.expectApproxEqAbs(0, flat.vertices[i].position.sub(a.position).dot(a.normal), 1e-6);
        }
        try testing.expect(a.normal.dot(a.position) > 0);
    }
}

test "welding keeps corners with different normals, and finds pairs across cell borders" {
    const gpa = testing.allocator;
    const kept = try weld(gpa, cube, .{});
    defer kept.deinit(gpa);
    try testing.expectEqual(24, kept.vertices.len);

    const n: Vec3 = .init(0, 0, 1);
    const near: Mesh = .{
        .vertices = &.{
            .{ .position = .init(0.0999, 0, 0), .normal = n },
            .{ .position = .init(1, 0, 0), .normal = n },
            .{ .position = .init(0, 1, 0), .normal = n },
            .{ .position = .init(0.1001, 0, 0), .normal = n },
            .{ .position = .init(9, 9, 9), .normal = n }, // Unused.
        },
        .triangles = &.{ .{ 0, 1, 2 }, .{ 3, 1, 2 }, .{ 0, 3, 1 } },
    };
    const joined = try weld(gpa, near, .{ .distance = 0.1 });
    defer joined.deinit(gpa);
    try testing.expectEqual(3, joined.vertices.len);
    try testing.expectEqual(2, joined.triangles.len);
}

test "merging applies transforms and keeps faces outward when mirrored" {
    const gpa = testing.allocator;
    const both = try merge(gpa, &.{
        .{ .mesh = cube, .transform = .{ .translation = .init(5, 0, 0) } },
        .{ .mesh = cube, .transform = .{ .translation = .init(-5, 0, 0), .scale = .init(-1, 2, 1) } },
    });
    defer both.deinit(gpa);
    try both.validate();
    try testing.expectEqual(48, both.vertices.len);
    for (both.triangles) |t| {
        const a = both.vertices[t[0]];
        const face = both.vertices[t[1]].position.sub(a.position).cross(both.vertices[t[2]].position.sub(a.position));
        try testing.expect(face.dot(a.normal) > 0);
        const middle: Vec3 = .init(std.math.copysign(@as(f32, 5), a.position.x), 0, 0);
        try testing.expect(a.position.sub(middle).dot(a.normal) > 0);
    }
}

fn useAll(gpa: Allocator) !void {
    const a = try weld(gpa, cube, .{ .positions_only = true });
    defer a.deinit(gpa);
    const b = try smoothNormals(gpa, a);
    defer b.deinit(gpa);
    const c = try flatNormals(gpa, b);
    defer c.deinit(gpa);
    const d = try transformed(gpa, c, .{});
    d.deinit(gpa);
}

test "nothing leaks when allocation fails" {
    try testing.checkAllAllocationFailures(testing.allocator, useAll, .{});
}
