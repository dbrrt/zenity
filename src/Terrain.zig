//! Ground given by its height at evenly spaced points. Centred on the origin, with Y up. For
//! physics, make a `physics.Surface` from its mesh.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Vec3 = @import("math.zig").Vec3;
const scene = @import("scene.zig");
const Mesh = scene.Mesh;
const Texture = @import("Texture.zig");

const Terrain = @This();

pub const Size = struct {
    /// How many points along X and Z. At least 2.
    columns: u32,
    rows: u32,
    /// The whole size.
    width: f32,
    depth: f32,
};

size: Size,
/// Row by row, from the lowest X and Z. May be changed.
heights: []f32,

pub const Error = error{InvalidTerrain} || Allocator.Error;

/// All flat.
pub fn init(gpa: Allocator, size: Size) Error!Terrain {
    for ([_]f32{ size.width, size.depth }) |s| if (!(s > 0 and std.math.isFinite(s))) return error.InvalidTerrain;
    for ([_]u32{ size.columns, size.rows }) |n| if (n < 2 or n > 16384) return error.InvalidTerrain;
    const heights = try gpa.alloc(f32, @as(usize, size.columns) * size.rows);
    @memset(heights, 0);
    return .{ .size = size, .heights = heights };
}

/// From the brightness of an image, which gives heights from 0 to `height`. The top of the image is
/// at the lowest Z.
pub fn fromTexture(gpa: Allocator, texture: Texture, width: f32, depth: f32, height: f32) Error!Terrain {
    texture.validate() catch return error.InvalidTerrain;
    if (!std.math.isFinite(height)) return error.InvalidTerrain;
    const t: Terrain = try .init(gpa, .{ .columns = texture.width, .rows = texture.height, .width = width, .depth = depth });
    for (t.heights, texture.pixels[0..t.heights.len]) |*h, p| {
        h.* = height * @as(f32, @floatFromInt(@as(u32, p[0]) + p[1] + p[2])) / (3 * 255);
    }
    return t;
}

pub fn deinit(t: Terrain, gpa: Allocator) void {
    gpa.free(t.heights);
}

/// Where the point in a column and row is.
pub fn point(t: Terrain, column: usize, row: usize) Vec3 {
    const c = t.cell();
    return .init(
        @as(f32, @floatFromInt(column)) * c[0] - t.size.width / 2,
        t.heights[row * t.size.columns + column],
        @as(f32, @floatFromInt(row)) * c[1] - t.size.depth / 2,
    );
}

/// The distance between points along X and Z.
fn cell(t: Terrain) [2]f32 {
    return .{ t.size.width / @as(f32, @floatFromInt(t.size.columns - 1)), t.size.depth / @as(f32, @floatFromInt(t.size.rows - 1)) };
}

const Place = struct { heights: [4]f32, u: f32, v: f32 };

/// Places outside get the nearest edge.
fn find(t: Terrain, x: f32, z: f32) Place {
    const c = t.cell();
    const column = std.math.clamp((x + t.size.width / 2) / c[0], 0, @as(f32, @floatFromInt(t.size.columns - 1)));
    const row = std.math.clamp((z + t.size.depth / 2) / c[1], 0, @as(f32, @floatFromInt(t.size.rows - 1)));
    const i = @min(@as(usize, @intFromFloat(column)), t.size.columns - 2);
    const j = @min(@as(usize, @intFromFloat(row)), t.size.rows - 2);
    const first = j * t.size.columns + i;
    const next = first + t.size.columns;
    return .{
        .heights = .{ t.heights[first], t.heights[first + 1], t.heights[next], t.heights[next + 1] },
        .u = column - @as(f32, @floatFromInt(i)),
        .v = row - @as(f32, @floatFromInt(j)),
    };
}

/// The height of the mesh at a place.
pub fn heightAt(t: Terrain, x: f32, z: f32) f32 {
    const p = t.find(x, z);
    const a, const b, const c, const d = p.heights;
    return if (p.u + p.v <= 1) a + p.u * (b - a) + p.v * (c - a) else d + (1 - p.u) * (c - d) + (1 - p.v) * (b - d);
}

/// Straight out of the triangle at a place.
pub fn normalAt(t: Terrain, x: f32, z: f32) Vec3 {
    const p = t.find(x, z);
    const a, const b, const c, const d = p.heights;
    const size = t.cell();
    const slope: [2]f32 = if (p.u + p.v <= 1) .{ b - a, c - a } else .{ d - c, d - b };
    return Vec3.init(-slope[0] / size[0], 1, -slope[1] / size[1]).normalize();
}

/// With smooth normals, and a texture stretched over all of it. The caller owns it.
pub fn mesh(t: Terrain, gpa: Allocator) Error!Mesh {
    for (t.heights) |h| if (!std.math.isFinite(h)) return error.InvalidTerrain;
    const columns, const rows = .{ t.size.columns, t.size.rows };
    const vertices = try gpa.alloc(scene.Vertex, t.heights.len);
    errdefer gpa.free(vertices);
    const triangles = try gpa.alloc([3]u32, 2 * @as(usize, columns - 1) * (rows - 1));
    for (0..rows) |j| for (0..columns) |i| {
        const left, const right = .{ t.point(i -| 1, j), t.point(@min(i + 1, columns - 1), j) };
        const back, const front = .{ t.point(i, j -| 1), t.point(i, @min(j + 1, rows - 1)) };
        vertices[j * columns + i] = .{
            .position = t.point(i, j),
            .normal = Vec3.init((left.y - right.y) / (right.x - left.x), 1, (back.y - front.y) / (front.z - back.z)).normalize(),
            .uv = .{ @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(columns - 1)), @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(rows - 1)) },
        };
    };
    for (0..rows - 1) |j| for (0..columns - 1) |i| {
        const a: u32 = @intCast(j * columns + i);
        const n = 2 * (j * (columns - 1) + i);
        triangles[n] = .{ a, a + columns, a + 1 };
        triangles[n + 1] = .{ a + 1, a + columns, a + columns + 1 };
    };
    return .{ .vertices = vertices, .triangles = triangles };
}

const testing = std.testing;

test "heights and normals between points match the mesh" {
    const gpa = testing.allocator;
    const t: Terrain = try .init(gpa, .{ .columns = 9, .rows = 6, .width = 8, .depth = 3 });
    defer t.deinit(gpa);
    var prng: std.Random.DefaultPrng = .init(1);
    for (t.heights) |*h| h.* = prng.random().float(f32);
    const m = try t.mesh(gpa);
    defer m.deinit(gpa);
    try m.validate();
    const picking = @import("picking.zig");
    for (0..200) |_| {
        const x = prng.random().float(f32) * 7.9 - 3.95;
        const z = prng.random().float(f32) * 2.9 - 1.45;
        const hit = picking.hitMesh(.{ .origin = .init(x, 5, z), .direction = .init(0, -1, 0) }, m, 100).?;
        try testing.expect(hit.where.front);
        try testing.expectApproxEqAbs(5 - hit.where.t, t.heightAt(x, z), 1e-4);
        const c = m.triangles[hit.triangle];
        const p = m.vertices[c[0]].position;
        const n = m.vertices[c[1]].position.sub(p).cross(m.vertices[c[2]].position.sub(p)).normalize();
        try testing.expect(n.distance(t.normalAt(x, z)) < 1e-3);
    }
    try testing.expectEqual(t.heights[0], t.heightAt(-99, -99));
}

test "slopes and images" {
    const gpa = testing.allocator;
    const pixels = [_][4]u8{ .{ 0, 0, 0, 255 }, .{ 255, 255, 255, 255 }, .{ 0, 0, 0, 255 }, .{ 255, 255, 255, 255 } };
    const t: Terrain = try .fromTexture(gpa, .{ .width = 2, .height = 2, .pixels = &pixels }, 2, 2, 2);
    defer t.deinit(gpa);
    const m = try t.mesh(gpa);
    defer m.deinit(gpa);
    for (m.vertices) |v| try testing.expect(v.normal.distance(Vec3.init(-1, 1, 0).normalize()) < 1e-6);
    try testing.expectApproxEqAbs(1, t.heightAt(0, 0.3), 1e-6);
    try testing.expectError(error.InvalidTerrain, init(gpa, .{ .columns = 1, .rows = 2, .width = 1, .depth = 1 }));
}
