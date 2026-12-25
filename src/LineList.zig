//! Collects lines to pass to `Scene.lines`, for showing what a program is doing. Fill it every
//! frame, starting with `clear`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("math.zig");
const Vec3 = math.Vec3;
const geometry = @import("geometry.zig");
const scene = @import("scene.zig");
const Line = scene.Line;
const Transform = scene.Transform;

const LineList = @This();

lines: std.ArrayList(Line) = .empty,
/// For lines added from now on.
color: Vec3 = .one,
width: f32 = 1,

pub fn deinit(l: *LineList, gpa: Allocator) void {
    l.lines.deinit(gpa);
    l.* = undefined;
}

/// Removes all lines but keeps the memory.
pub fn clear(l: *LineList) void {
    l.lines.clearRetainingCapacity();
}

pub fn add(l: *LineList, gpa: Allocator, from: Vec3, to: Vec3) Allocator.Error!void {
    try l.lines.append(gpa, .{ .from = from, .to = to, .color = l.color, .width = l.width });
}

pub const PathOptions = struct { closed: bool = false };

/// Joins neighbouring points.
pub fn path(l: *LineList, gpa: Allocator, points: []const Vec3, options: PathOptions) Allocator.Error!void {
    if (points.len < 2) return;
    for (points[0 .. points.len - 1], points[1..]) |a, b| try l.add(gpa, a, b);
    if (options.closed) try l.add(gpa, points[points.len - 1], points[0]);
}

/// The twelve edges of a box, placed by `transform`.
pub fn box(l: *LineList, gpa: Allocator, bounds: geometry.Aabb, transform: Transform) Allocator.Error!void {
    var corners: [8]Vec3 = undefined;
    const m = transform.matrix();
    for (&corners, 0..) |*c, i| c.* = m.transformPoint(.init(
        if (i & 1 == 0) bounds.min.x else bounds.max.x,
        if (i & 2 == 0) bounds.min.y else bounds.max.y,
        if (i & 4 == 0) bounds.min.z else bounds.max.z,
    ));
    try l.boxEdges(gpa, corners);
}

/// Corners whose numbers differ in one bit share an edge.
fn boxEdges(l: *LineList, gpa: Allocator, corners: [8]Vec3) Allocator.Error!void {
    for (0..8) |i| for ([_]usize{ 1, 2, 4 }) |bit| {
        if (i & bit == 0) try l.add(gpa, corners[i], corners[i | bit]);
    };
}

/// What a camera sees.
pub fn frustum(l: *LineList, gpa: Allocator, camera: scene.Camera, aspect: f32) (Allocator.Error || error{InvalidCamera})!void {
    const back = (try camera.viewProjection(aspect)).inverse() orelse return error.InvalidCamera;
    var corners: [8]Vec3 = undefined;
    for (&corners, 0..) |*c, i| {
        const p = back.mulVec(.init(if (i & 1 == 0) -1 else 1, if (i & 2 == 0) -1 else 1, if (i & 4 == 0) 0 else 1, 1));
        c.* = p.xyz().scale(1 / p.w);
    }
    try l.boxEdges(gpa, corners);
}

/// X in red, Y in green and Z in blue, each of length `size` before `transform`.
pub fn axes(l: *LineList, gpa: Allocator, transform: Transform, size: f32) Allocator.Error!void {
    const m = transform.matrix();
    const directions = [_]Vec3{ .init(1, 0, 0), .init(0, 1, 0), .init(0, 0, 1) };
    for (directions) |d| try l.lines.append(gpa, .{
        .from = transform.translation,
        .to = m.transformPoint(d.scale(size)),
        .color = d,
        .width = l.width,
    });
}

/// Squares with sides of length `cell` in the XZ plane, `half_count` to each side of the origin.
pub fn grid(l: *LineList, gpa: Allocator, cell: f32, half_count: u32, transform: Transform) Allocator.Error!void {
    const m = transform.matrix();
    const end = cell * @as(f32, @floatFromInt(half_count));
    for (0..half_count * 2 + 1) |i| {
        const at = cell * @as(f32, @floatFromInt(i)) - end;
        try l.add(gpa, m.transformPoint(.init(at, 0, -end)), m.transformPoint(.init(at, 0, end)));
        try l.add(gpa, m.transformPoint(.init(-end, 0, at)), m.transformPoint(.init(end, 0, at)));
    }
}

const circle_segments = 32;

/// `axis` need not have length 1, but must not be zero.
pub fn circle(l: *LineList, gpa: Allocator, center: Vec3, axis: Vec3, radius: f32) Allocator.Error!void {
    const x = axis.normalize().perpendicular();
    const y = axis.normalize().cross(x);
    var points: [circle_segments]Vec3 = undefined;
    for (&points, 0..) |*p, i| {
        const angle = std.math.tau * @as(f32, @floatFromInt(i)) / circle_segments;
        p.* = center.add(x.scale(radius * @cos(angle))).add(y.scale(radius * @sin(angle)));
    }
    try l.path(gpa, &points, .{ .closed = true });
}

/// A circle about each axis.
pub fn sphere(l: *LineList, gpa: Allocator, s: geometry.Sphere) Allocator.Error!void {
    for ([_]Vec3{ .init(1, 0, 0), .init(0, 1, 0), .init(0, 0, 1) }) |axis| try l.circle(gpa, s.center, axis, s.radius);
}

/// The head takes up a fifth of the length.
pub fn arrow(l: *LineList, gpa: Allocator, from: Vec3, to: Vec3) Allocator.Error!void {
    try l.add(gpa, from, to);
    const along = to.sub(from);
    if (along.maxAbs() == 0) return;
    const x = along.normalize().perpendicular().scale(along.length() * 0.08);
    const y = along.normalize().cross(x);
    const base = to.sub(along.scale(0.2));
    for ([_]Vec3{ x, x.negate(), y, y.negate() }) |side| try l.add(gpa, to, base.add(side));
}

pub const MeshOptions = struct {
    /// Leaves out edges where the surface bends by less than this, in radians. The default leaves
    /// out nothing.
    min_angle: f32 = 0,
};

/// The edges of a mesh, each once. Corners at exactly the same place count as one. The mesh must be
/// valid.
pub fn mesh(l: *LineList, gpa: Allocator, m: scene.Mesh, transform: Transform, options: MeshOptions) Allocator.Error!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const temp = arena.allocator();

    var places: std.AutoHashMapUnmanaged([3]u32, u32) = .empty;
    const place = try temp.alloc(u32, m.vertices.len);
    for (place, m.vertices, 0..) |*p, v, i| {
        // Adding zero turns -0 into 0.
        const key: [3]u32 = @bitCast(v.position.add(.zero).toArray());
        const entry = try places.getOrPut(temp, key);
        if (!entry.found_existing) entry.value_ptr.* = @intCast(i);
        p.* = entry.value_ptr.*;
    }

    const Edge = struct { normal: Vec3, triangles: u32 = 1, bent: bool = false };
    var edges: std.AutoArrayHashMapUnmanaged([2]u32, Edge) = .empty;
    const least = @cos(options.min_angle);
    for (m.triangles) |t| {
        const a, const b, const c = .{ m.vertices[t[0]].position, m.vertices[t[1]].position, m.vertices[t[2]].position };
        const normal = b.sub(a).cross(c.sub(a)).normalize();
        for (0..3) |i| {
            const from, const to = .{ place[t[i]], place[t[(i + 1) % 3]] };
            if (from == to) continue;
            const entry = try edges.getOrPut(temp, .{ @min(from, to), @max(from, to) });
            if (entry.found_existing) {
                entry.value_ptr.triangles += 1;
                if (entry.value_ptr.normal.dot(normal) < least) entry.value_ptr.bent = true;
            } else entry.value_ptr.* = .{ .normal = normal };
        }
    }
    const matrix = transform.matrix();
    for (edges.keys(), edges.values()) |ends, edge| {
        // Edges with a triangle on one side only are always shown.
        if (options.min_angle > 0 and edge.triangles > 1 and !edge.bent) continue;
        try l.add(gpa, matrix.transformPoint(m.vertices[ends[0]].position), matrix.transformPoint(m.vertices[ends[1]].position));
    }
}

const testing = std.testing;

fn expectBounds(l: LineList, min: Vec3, max: Vec3, tolerance: f32) !void {
    var lo: Vec3 = .splat(std.math.inf(f32));
    var hi: Vec3 = lo.negate();
    for (l.lines.items) |line| {
        try line.validate();
        lo = lo.min(line.from).min(line.to);
        hi = hi.max(line.from).max(line.to);
    }
    try testing.expect(lo.distance(min) <= tolerance and hi.distance(max) <= tolerance);
}

test "shapes have the right size and number of lines" {
    const gpa = testing.allocator;
    var l: LineList = .{ .color = .init(1, 0, 0), .width = 3 };
    defer l.deinit(gpa);

    try l.box(gpa, .{ .min = .init(-1, 0, 2), .max = .init(1, 3, 4) }, .{ .translation = .init(1, 1, 1), .scale = .init(2, 1, 1) });
    try testing.expectEqual(12, l.lines.items.len);
    try testing.expectEqual(3, l.lines.items[0].width);
    try expectBounds(l, .init(-1, 1, 3), .init(3, 4, 5), 1e-6);

    l.clear();
    try l.sphere(gpa, .{ .center = .init(1, 2, 3), .radius = 2 });
    try expectBounds(l, .init(-1, 0, 1), .init(3, 4, 5), 0.02);

    l.clear();
    try l.grid(gpa, 0.5, 4, .{});
    try testing.expectEqual(18, l.lines.items.len);
    try expectBounds(l, .init(-2, 0, -2), .init(2, 0, 2), 1e-6);

    l.clear();
    try l.axes(gpa, .{ .translation = .one }, 2);
    try testing.expectEqual(Vec3.init(0, 1, 0), l.lines.items[1].color);
    try expectBounds(l, .one, .init(3, 3, 3), 1e-6);

    l.clear();
    try l.arrow(gpa, .zero, .init(0, 0, 10));
    try l.arrow(gpa, .one, .one);
    try testing.expectEqual(6, l.lines.items.len);
    try expectBounds(l, .init(-0.8, -0.8, 0), .init(1, 1, 10), 0.3);

    l.clear();
    try l.frustum(gpa, .{ .position = .init(0, 0, 5), .fov_y = std.math.pi / 2.0, .near = 1, .far = 4 }, 2);
    try testing.expectEqual(12, l.lines.items.len);
    try expectBounds(l, .init(-8, -4, 1), .init(8, 4, 4), 1e-3);
}

fn cubeEdges(gpa: Allocator) !void {
    var l: LineList = .{};
    defer l.deinit(gpa);
    // Twelve edges, and a diagonal on each side.
    try l.mesh(gpa, scene.meshes.cube, .{}, .{});
    try testing.expectEqual(18, l.lines.items.len);
    try expectBounds(l, .splat(-0.5), .splat(0.5), 1e-6);
    l.clear();
    try l.mesh(gpa, scene.meshes.cube, .{ .scale = .init(2, 2, 2) }, .{ .min_angle = 0.1 });
    try testing.expectEqual(12, l.lines.items.len);
    try expectBounds(l, .splat(-1), .splat(1), 1e-6);
    l.clear();
    try l.mesh(gpa, scene.meshes.quad, .{}, .{ .min_angle = 0.1 });
    try testing.expectEqual(4, l.lines.items.len);
}

test "wireframes show each edge once and free everything when allocation fails" {
    try testing.checkAllAllocationFailures(testing.allocator, cubeEdges, .{});
}
