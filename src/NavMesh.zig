//! Finds ways over ground made of triangles, such as a level or terrain. Triangles are connected
//! where they share an edge.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Vec3 = @import("math.zig").Vec3;
const Mesh = @import("scene.zig").Mesh;
const path = @import("path.zig");

const NavMesh = @This();

/// The corners of those triangles that are flat enough.
triangles: []const [3]Vec3,
/// The triangle beyond each edge, which goes from the corner with the same number to the next.
neighbors: []const [3]u32,

const none = std.math.maxInt(u32);

pub const Options = struct {
    /// The steepest slope to walk on, in radians.
    steepest: f32 = std.math.degreesToRadians(50),
};

pub fn init(gpa: Allocator, mesh: Mesh, options: Options) (Allocator.Error || error{InvalidMesh})!NavMesh {
    mesh.validate() catch return error.InvalidMesh;
    var triangles: std.ArrayList([3]Vec3) = .empty;
    defer triangles.deinit(gpa);
    for (mesh.triangles) |t| {
        const a, const b, const c = .{ mesh.vertices[t[0]].position, mesh.vertices[t[1]].position, mesh.vertices[t[2]].position };
        if (b.sub(a).cross(c.sub(a)).normalize().y > @cos(options.steepest)) try triangles.append(gpa, .{ a, b, c });
    }
    const Edge = [2][3]u32;
    var edges: std.AutoHashMapUnmanaged(Edge, u32) = .empty;
    defer edges.deinit(gpa);
    const bits = struct {
        fn bits(v: Vec3) [3]u32 {
            return .{ @bitCast(v.x + 0), @bitCast(v.y + 0), @bitCast(v.z + 0) };
        }
    }.bits;
    for (triangles.items, 0..) |t, i| for (0..3) |k| try edges.put(gpa, .{ bits(t[k]), bits(t[(k + 1) % 3]) }, @intCast(i));
    const neighbors = try gpa.alloc([3]u32, triangles.items.len);
    errdefer gpa.free(neighbors);
    for (neighbors, triangles.items) |*n, t| for (n, 0..) |*o, k| {
        o.* = edges.get(.{ bits(t[(k + 1) % 3]), bits(t[k]) }) orelse none;
    };
    return .{ .triangles = try triangles.toOwnedSlice(gpa), .neighbors = neighbors };
}

pub fn deinit(n: NavMesh, gpa: Allocator) void {
    gpa.free(n.triangles);
    gpa.free(n.neighbors);
}

pub const Place = struct { triangle: u32, position: Vec3 };

/// The nearest place to walk on. Null if there is none at all.
pub fn nearest(n: NavMesh, p: Vec3) ?Place {
    var best: ?Place = null;
    var least = std.math.inf(f32);
    for (n.triangles, 0..) |t, i| {
        const w = @import("physics/gjk.zig").triangle(t[0].sub(p), t[1].sub(p), t[2].sub(p));
        const q = t[0].scale(w[0]).add(t[1].scale(w[1])).add(t[2].scale(w[2]));
        const d = q.distance(p);
        if (d < least) {
            least = d;
            best = .{ .triangle = @intCast(i), .position = q };
        }
    }
    return best;
}

/// The corners of a short way between the places nearest to `from` and `to`, both included. Null if
/// they are not connected. Keeps `radius` away from corners where there is room. The way is straight
/// as seen from above, so between corners take the height from the ground. The caller frees it.
pub fn find(n: NavMesh, gpa: Allocator, from: Vec3, to: Vec3, radius: f32) Allocator.Error!?[]Vec3 {
    const start = n.nearest(from) orelse return null;
    const goal = n.nearest(to) orelse return null;
    const Graph = struct {
        n: NavMesh,
        goal: Vec3,

        fn middle(g: @This(), triangle: u32) Vec3 {
            const t = g.n.triangles[triangle];
            return t[0].add(t[1]).add(t[2]).scale(1.0 / 3.0);
        }

        pub fn steps(g: @This(), node: u32, out: *std.ArrayList(path.Step), a: Allocator) Allocator.Error!void {
            for (g.n.neighbors[node]) |other| if (other != none) {
                try out.append(a, .{ .node = other, .cost = g.middle(node).distance(g.middle(other)) });
            };
        }

        pub fn estimate(g: @This(), node: u32) f32 {
            return 0.9999 * g.middle(node).distance(g.goal);
        }
    };
    var graph: Graph = .{ .n = n, .goal = undefined };
    graph.goal = graph.middle(goal.triangle);
    const way = try path.search(gpa, graph, n.triangles.len, start.triangle, goal.triangle) orelse return null;
    defer gpa.free(way);

    // The doors between the triangles on the way, with the left and right side as one walks.
    const doors = try gpa.alloc([2]Vec3, way.len + 1);
    defer gpa.free(doors);
    doors[0] = @splat(start.position);
    doors[way.len] = @splat(goal.position);
    for (doors[1..way.len], way[0 .. way.len - 1], way[1..]) |*door, a, b| {
        const k = std.mem.indexOfScalar(u32, &n.neighbors[a], b).?;
        // Corners are counter-clockwise from above, so an edge runs from right to left.
        const right, const left = .{ n.triangles[a][k], n.triangles[a][(k + 1) % 3] };
        const share = @min(0.49, radius / @max(1e-6, right.distance(left)));
        door.* = .{ left.lerp(right, share), right.lerp(left, share) };
    }
    var out = try pull(gpa, doors);
    errdefer gpa.free(out);
    // The triangles on the way are not always those under the shortest one, so this leaves out
    // corners where one can walk straight on.
    var len: usize = 1;
    for (1..out.len) |i| {
        if (i + 1 < out.len and n.isFree(out[len - 1], out[i + 1], radius)) continue;
        out[len] = out[i];
        len += 1;
    }
    return try gpa.realloc(out, len);
}

/// Whether there is ground all along a line, and on both sides of it within `radius`.
fn isFree(n: NavMesh, from: Vec3, to: Vec3, radius: f32) bool {
    const side = Vec3.init(from.z - to.z, 0, to.x - from.x).normalize().scale(radius);
    if (!n.sees(from, to)) return false;
    return radius == 0 or (n.sees(from.add(side), to.add(side)) and n.sees(from.sub(side), to.sub(side)));
}

/// Whether one can walk straight from one place to another. Lines that go exactly through corners
/// may be refused.
pub fn sees(n: NavMesh, from: Vec3, to: Vec3) bool {
    const start = n.nearest(from) orelse return false;
    if (!same(start.position, from)) return false;
    var triangle = start.triangle;
    // A line crosses each triangle once at most.
    for (0..n.triangles.len) |_| {
        const t = n.triangles[triangle];
        var next: ?u32 = null;
        var inside = true;
        for (0..3) |k| {
            const p, const q = .{ t[k], t[(k + 1) % 3] };
            if (turn(p, q, to) >= 0) continue;
            inside = false;
            if (turn(from, to, p) <= 0 and turn(from, to, q) >= 0) next = n.neighbors[triangle][k];
        }
        if (inside) return true;
        triangle = next orelse return false;
        if (triangle == none) return false;
    }
    return false;
}

/// The shortest way through doors, like a string that is pulled tight.
fn pull(gpa: Allocator, doors: []const [2]Vec3) Allocator.Error![]Vec3 {
    var out: std.ArrayList(Vec3) = .empty;
    errdefer out.deinit(gpa);
    var at = doors[0][0];
    try out.append(gpa, at);
    // The sides of the view from `at`, and the doors that they come from.
    var sides = [2]Vec3{ at, at };
    var from = [2]usize{ 0, 0 };
    var i: usize = 1;
    while (i < doors.len) : (i += 1) {
        const left, const right = doors[i];
        const l, const r = sides;
        // Each side moves only inwards. If it moves past the other one, the way bends there.
        if (turn(at, r, right) >= 0) {
            if (same(at, r) or turn(at, l, right) < 0) {
                sides[1] = right;
                from[1] = i;
            } else {
                at = l;
                i = from[0];
                try add(gpa, &out, at);
                sides = .{ at, at };
                from = .{ i, i };
                continue;
            }
        }
        if (turn(at, l, left) <= 0) {
            if (same(at, l) or turn(at, r, left) > 0) {
                sides[0] = left;
                from[0] = i;
            } else {
                at = r;
                i = from[1];
                try add(gpa, &out, at);
                sides = .{ at, at };
                from = .{ i, i };
                continue;
            }
        }
    }
    try add(gpa, &out, doors[doors.len - 1][0]);
    return out.toOwnedSlice(gpa);
}

fn add(gpa: Allocator, out: *std.ArrayList(Vec3), p: Vec3) Allocator.Error!void {
    if (out.items.len > 1 and same(out.items[out.items.len - 1], p)) return;
    try out.append(gpa, p);
}

fn same(a: Vec3, b: Vec3) bool {
    return @abs(a.x - b.x) < 1e-5 and @abs(a.z - b.z) < 1e-5;
}

/// Positive if `c` is to the left of the line from `a` to `b`, seen from above.
fn turn(a: Vec3, b: Vec3, c: Vec3) f32 {
    return (b.z - a.z) * (c.x - a.x) - (b.x - a.x) * (c.z - a.z);
}

const testing = std.testing;

/// A flat floor with some squares missing.
fn floorFrom(gpa: Allocator, comptime text: []const u8) !Mesh {
    const width = comptime std.mem.indexOfScalar(u8, text, '\n').?;
    var vertices: std.ArrayList(@import("scene.zig").Vertex) = .empty;
    defer vertices.deinit(gpa);
    var triangles: std.ArrayList([3]u32) = .empty;
    defer triangles.deinit(gpa);
    for (text, 0..) |c, i| if (c == '.') {
        const x, const z = .{ @as(f32, @floatFromInt(i % (width + 1))), @as(f32, @floatFromInt(i / (width + 1))) };
        const a: u32 = @intCast(vertices.items.len);
        for ([_][2]f32{ .{ 0, 0 }, .{ 0, 1 }, .{ 1, 1 }, .{ 1, 0 } }) |d| try vertices.append(gpa, .{ .position = .init(x + d[0], 0, z + d[1]), .normal = .init(0, 1, 0) });
        try triangles.appendSlice(gpa, &.{ .{ a, a + 1, a + 2 }, .{ a, a + 2, a + 3 } });
    };
    const v = try vertices.toOwnedSlice(gpa);
    return .{ .vertices = v, .triangles = try triangles.toOwnedSlice(gpa) };
}

fn lengthOf(way: []const Vec3) f32 {
    var sum: f32 = 0;
    for (way[0 .. way.len - 1], way[1..]) |a, b| sum += a.distance(b);
    return sum;
}

test "straight across open ground, and tightly around corners" {
    const gpa = testing.allocator;
    const mesh = try floorFrom(gpa,
        \\.....
        \\.....
        \\.###.
        \\.###.
        \\.....
        \\
    );
    defer mesh.deinit(gpa);
    const n: NavMesh = try .init(gpa, mesh, .{});
    defer n.deinit(gpa);
    const across = (try n.find(gpa, .init(0.2, 1, 0.3), .init(4.7, 1, 1.6), 0)).?;
    defer gpa.free(across);
    try testing.expectEqual(2, across.len);
    const around = (try n.find(gpa, .init(0.5, 0, 1.5), .init(1.5, 0, 4.5), 0)).?;
    defer gpa.free(around);
    try testing.expectEqual(3, around.len);
    try testing.expect(around[1].distance(.init(1, 0, 4)) < 1e-5);
    // With a radius it keeps away from the corner, but is not much longer.
    const wide = (try n.find(gpa, .init(0.5, 0, 1.5), .init(1.5, 0, 4.5), 0.2)).?;
    defer gpa.free(wide);
    for (wide) |p| try testing.expect(p.distance(.init(1, 0, 4)) > 0.13);
    try testing.expect(lengthOf(wide) < lengthOf(around) + 0.3);
}

test "through a maze, never leaving the ground" {
    const gpa = testing.allocator;
    const mesh = try floorFrom(gpa,
        \\...#...#.
        \\.#.#.#.#.
        \\.#...#...
        \\.#######.
        \\.........
        \\
    );
    defer mesh.deinit(gpa);
    const n: NavMesh = try .init(gpa, mesh, .{});
    defer n.deinit(gpa);
    const way = (try n.find(gpa, .init(0.5, 0, 2.5), .init(8.5, 0, 0.5), 0)).?;
    defer gpa.free(way);
    for (way[0 .. way.len - 1], way[1..]) |a, b| for (0..50) |i| {
        const p = a.lerp(b, @as(f32, @floatFromInt(i)) / 50);
        try testing.expect(n.nearest(p).?.position.distance(p) < 1e-4);
    };
    // Down, along the bottom and up, by corners at (1, 4) and (8, 4).
    try testing.expectApproxEqAbs(@sqrt(0.25 + 2.25) + 7 + @sqrt(0.25 + 3.5 * 3.5), lengthOf(way), 1e-3);
}

test "islands and steep slopes" {
    const gpa = testing.allocator;
    const mesh = try floorFrom(gpa, "..#..\n");
    defer mesh.deinit(gpa);
    const n: NavMesh = try .init(gpa, mesh, .{});
    defer n.deinit(gpa);
    try testing.expectEqual(null, try n.find(gpa, .zero, .init(5, 0, 0), 0));
    const cube: NavMesh = try .init(gpa, @import("scene.zig").meshes.cube, .{});
    defer cube.deinit(gpa);
    try testing.expectEqual(2, cube.triangles.len);
}
