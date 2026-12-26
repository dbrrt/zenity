//! Surfaces described by how far each place is from them: negative inside, positive outside.
//!
//! A field is any value with `pub fn distance(self, p: Vec3) f32`. The functions here help to write
//! one. The distance need not be exact, but should change about as fast as the place does.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Vec3 = @import("math.zig").Vec3;
const Aabb = @import("geometry.zig").Aabb;
const scene = @import("scene.zig");
const Mesh = scene.Mesh;

pub fn sphere(p: Vec3, radius: f32) f32 {
    return p.length() - radius;
}

pub fn box(p: Vec3, half_size: Vec3) f32 {
    const q: Vec3 = .init(@abs(p.x) - half_size.x, @abs(p.y) - half_size.y, @abs(p.z) - half_size.z);
    return q.max(.zero).length() + @min(0, @max(q.x, q.y, q.z));
}

/// Around the Y axis.
pub fn torus(p: Vec3, radius: f32, tube_radius: f32) f32 {
    return std.math.hypot(std.math.hypot(p.x, p.z) - radius, p.y) - tube_radius;
}

pub fn capsule(p: Vec3, a: Vec3, b: Vec3, radius: f32) f32 {
    const ab = b.sub(a);
    const size = ab.dot(ab);
    const t = if (size > 0) std.math.clamp(p.sub(a).dot(ab) / size, 0, 1) else 0;
    return p.distance(a.add(ab.scale(t))) - radius;
}

/// Around the Y axis.
pub fn cylinder(p: Vec3, radius: f32, half_height: f32) f32 {
    const x, const y = .{ std.math.hypot(p.x, p.z) - radius, @abs(p.y) - half_height };
    return std.math.hypot(@max(x, 0), @max(y, 0)) + @min(0, @max(x, y));
}

/// Both shapes, with a rounded joint about as wide as `soft`. 0 gives a sharp one.
pub fn join(a: f32, b: f32, soft: f32) f32 {
    if (!(soft > 0)) return @min(a, b);
    const h = @max(0, soft - @abs(a - b)) / soft;
    return @min(a, b) - h * h * soft / 4;
}

/// What is in both.
pub fn both(a: f32, b: f32, soft: f32) f32 {
    return -join(-a, -b, soft);
}

/// The first without the second.
pub fn without(a: f32, b: f32, soft: f32) f32 {
    return -join(-a, b, soft);
}

pub const Error = error{
    /// The box is empty, or there are too many cells.
    InvalidField,
} || Allocator.Error;

/// The surface within a box. `cells` is how many there are along its longest side. The surface is
/// open where it leaves the box. The caller owns the mesh, which has no texture positions.
pub fn mesh(gpa: Allocator, bounds: Aabb, cells: u32, field: anytype) Error!Mesh {
    const size = bounds.max.sub(bounds.min);
    if (!size.isFinite() or !(@min(size.x, size.y, size.z) > 0) or cells == 0 or cells > 1024) return error.InvalidField;
    const step = @max(size.x, size.y, size.z) / @as(f32, @floatFromInt(cells));
    var n: [3]usize = undefined;
    for (&n, size.toArray()) |*c, s| c.* = @intFromFloat(@max(1, @ceil(s / step - 1e-3)));

    // The distance at each corner of a cell.
    const strides = [3]usize{ 1, n[0] + 1, (n[0] + 1) * (n[1] + 1) };
    const values = try gpa.alloc(f32, strides[2] * (n[2] + 1));
    defer gpa.free(values);
    for (values, 0..) |*v, i| v.* = field.distance(cornerAt(bounds.min, step, .{ i % strides[1], i / strides[1] % (n[1] + 1), i / strides[2] }));

    var vertices: std.ArrayList(scene.Vertex) = .empty;
    defer vertices.deinit(gpa);
    var triangles: std.ArrayList([3]u32) = .empty;
    defer triangles.deinit(gpa);
    // Each cell that the surface goes through gets one vertex.
    const vertex_of = try gpa.alloc(u32, values.len);
    defer gpa.free(vertex_of);
    for (0..n[2]) |z| for (0..n[1]) |y| for (0..n[0]) |x| {
        const first = x + y * strides[1] + z * strides[2];
        var corners: [8]f32 = undefined;
        for (&corners, 0..) |*c, i| c.* = values[first + (i & 1) + (i >> 1 & 1) * strides[1] + (i >> 2) * strides[2]];
        var sum: Vec3 = .zero;
        var crossings: f32 = 0;
        for (0..3) |axis| for (0..8) |i| {
            const j = i | @as(usize, 1) << @intCast(axis);
            if (i == j or (corners[i] < 0) == (corners[j] < 0)) continue;
            var at = [3]f32{ @floatFromInt(i & 1), @floatFromInt(i >> 1 & 1), @floatFromInt(i >> 2) };
            at[axis] = std.math.clamp(corners[i] / (corners[i] - corners[j]), 0, 1);
            sum = sum.add(.fromArray(at));
            crossings += 1;
        };
        if (crossings == 0) continue;
        const low = cornerAt(bounds.min, step, .{ x, y, z });
        var p = low.add(sum.scale(step / crossings));
        // The average cuts corners, so it goes on towards the surface.
        var normal = slope(field, p, step);
        for (0..3) |_| {
            p = p.sub(normal.scale(field.distance(p))).max(low).min(low.add(.splat(step)));
            normal = slope(field, p, step);
        }
        vertex_of[first] = std.math.cast(u32, vertices.items.len) orelse return error.InvalidField;
        try vertices.append(gpa, .{ .position = p, .normal = normal });
    };
    // Each edge that the surface crosses gets a face between the four cells around it.
    for (0..n[2] + 1) |z| for (0..n[1] + 1) |y| for (0..n[0] + 1) |x| {
        const at = [3]usize{ x, y, z };
        const first = x + y * strides[1] + z * strides[2];
        for (0..3) |axis| {
            const b, const c = .{ (axis + 1) % 3, (axis + 2) % 3 };
            if (at[axis] == n[axis] or at[b] == 0 or at[c] == 0 or at[b] == n[b] or at[c] == n[c]) continue;
            const inside = values[first] < 0;
            if (inside == (values[first + strides[axis]] < 0)) continue;
            var q = [4]u32{ vertex_of[first - strides[b] - strides[c]], vertex_of[first - strides[c]], vertex_of[first], vertex_of[first - strides[b]] };
            if (!inside) std.mem.swap(u32, &q[1], &q[3]);
            const v = vertices.items;
            const short = v[q[0]].position.distance(v[q[2]].position) <= v[q[1]].position.distance(v[q[3]].position);
            try triangles.appendSlice(gpa, &if (short)
                [2][3]u32{ .{ q[0], q[1], q[2] }, .{ q[0], q[2], q[3] } }
            else
                [2][3]u32{ .{ q[1], q[2], q[3] }, .{ q[1], q[3], q[0] } });
        }
    };
    const out = try vertices.toOwnedSlice(gpa);
    errdefer gpa.free(out);
    return .{ .vertices = out, .triangles = try triangles.toOwnedSlice(gpa) };
}

fn cornerAt(low: Vec3, step: f32, at: [3]usize) Vec3 {
    return low.add(Vec3.init(@floatFromInt(at[0]), @floatFromInt(at[1]), @floatFromInt(at[2])).scale(step));
}

/// Where the distance grows the fastest, of length 1.
fn slope(field: anytype, p: Vec3, step: f32) Vec3 {
    const h = step * 0.05;
    var d: [3]f32 = undefined;
    for (&d, [_]Vec3{ .init(h, 0, 0), .init(0, h, 0), .init(0, 0, h) }) |*o, e| o.* = field.distance(p.add(e)) - field.distance(p.sub(e));
    const n = Vec3.fromArray(d);
    return if (n.isFinite() and n.maxAbs() > 0) n.normalize() else .init(0, 1, 0);
}

const testing = std.testing;

const Blob = struct {
    pub fn distance(_: Blob, p: Vec3) f32 {
        const pair = join(sphere(p, 0.6), sphere(p.sub(.init(0.8, 0, 0)), 0.4), 0.3);
        return without(pair, cylinder(p, 0.2, 2), 0.05);
    }
};

test "the mesh is closed and lies on the surface" {
    const gpa = testing.allocator;
    const m = try mesh(gpa, .{ .min = .init(-1, -1, -1), .max = .init(1.5, 1, 1) }, 60, Blob{});
    defer m.deinit(gpa);
    try m.validate();
    for (m.vertices) |v| try testing.expect(@abs((Blob{}).distance(v.position)) < 2e-3);
    var edges: std.AutoHashMapUnmanaged([2]u32, void) = .empty;
    defer edges.deinit(gpa);
    for (m.triangles) |t| {
        for (0..3) |i| try edges.put(gpa, .{ t[i], t[(i + 1) % 3] }, {});
        const a = m.vertices[t[0]];
        const n = m.vertices[t[1]].position.sub(a.position).cross(m.vertices[t[2]].position.sub(a.position));
        if (n.length() > 1e-5) try testing.expect(n.normalize().dot(a.normal) > 0.2);
    }
    var it = edges.keyIterator();
    while (it.next()) |e| try testing.expect(edges.contains(.{ e[1], e[0] }));
    // A torus-like shape: V - E + F = 0.
    try testing.expectEqual(m.vertices.len + m.triangles.len, edges.count() / 2);
}

test "distances to simple shapes" {
    try testing.expectApproxEqAbs(@sqrt(2.0), box(.init(2, 2, 0), .one), 1e-6);
    try testing.expectApproxEqAbs(-0.5, box(.init(0.5, 0, 0), .one), 1e-6);
    try testing.expectApproxEqAbs(1, torus(.init(4, 0, 0), 2, 1), 1e-6);
    try testing.expectApproxEqAbs(1, capsule(.init(1.5, 1, 0), .zero, .init(0, 2, 0), 0.5), 1e-6);
    try testing.expectApproxEqAbs(1, cylinder(.init(0, 3, 0), 1, 2), 1e-6);
    try testing.expectApproxEqAbs(1, join(1, 5, 0.5), 1e-6);
    try testing.expect(join(1, 1, 0.5) < 1);
    try testing.expectError(error.InvalidField, mesh(testing.allocator, .empty, 4, Blob{}));
}
