//! Cuts polygons into triangles.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Vec3 = @import("math.zig").Vec3;

pub const Point = [2]f32;

const Node = struct { point: Point, index: u32, prev: u32, next: u32 };

/// Twice the area of a triangle. Positive if it is counter-clockwise, with Y up.
fn turn(a: Point, b: Point, c: Point) f64 {
    const ax, const ay = .{ @as(f64, a[0]), @as(f64, a[1]) };
    return (b[0] - ax) * (c[1] - ay) - (b[1] - ay) * (c[0] - ax);
}

/// Twice the area of a polygon. Positive if it is counter-clockwise, with Y up.
pub fn area(points: []const Point) f64 {
    var sum: f64 = 0;
    if (points.len < 3) return 0;
    for (points[1 .. points.len - 1], points[2..]) |b, c| sum += turn(points[0], b, c);
    return sum;
}

/// The first contour is the outline, and the others are holes in it. Their lines must not cross.
/// Returns counter-clockwise triangles, with indices as if all contours were one after another. The
/// caller frees them. Polygons that cross themselves give some triangles, but not useful ones.
pub fn polygon(gpa: Allocator, contours: []const []const Point) Allocator.Error![][3]u32 {
    var out: std.ArrayList([3]u32) = .empty;
    errdefer out.deinit(gpa);
    var nodes: std.ArrayList(Node) = .empty;
    defer nodes.deinit(gpa);
    if (contours.len > 0 and contours[0].len >= 3) {
        const start = try addLoop(&nodes, gpa, contours[0], 0, true);
        // Holes are joined to the outline from left to right.
        var holes: std.ArrayList(u32) = .empty;
        defer holes.deinit(gpa);
        var first: u32 = @intCast(contours[0].len);
        for (contours[1..]) |hole| {
            defer first += @intCast(hole.len);
            if (hole.len < 3) continue;
            const loop = try addLoop(&nodes, gpa, hole, first, false);
            var leftmost = loop;
            var n = nodes.items[loop].next;
            while (n != loop) : (n = nodes.items[n].next) {
                const p, const q = .{ nodes.items[n].point, nodes.items[leftmost].point };
                if (p[0] < q[0] or (p[0] == q[0] and p[1] < q[1])) leftmost = n;
            }
            try holes.append(gpa, leftmost);
        }
        std.mem.sort(u32, holes.items, nodes.items, struct {
            fn less(all: []const Node, a: u32, b: u32) bool {
                return all[a].point[0] < all[b].point[0];
            }
        }.less);
        for (holes.items) |hole| if (findBridge(nodes.items, start, hole)) |from| try join(&nodes, gpa, from, hole);
        try clip(gpa, nodes.items, start, &out);
    }
    return out.toOwnedSlice(gpa);
}

fn addLoop(nodes: *std.ArrayList(Node), gpa: Allocator, points: []const Point, first: u32, counter_clockwise: bool) Allocator.Error!u32 {
    const base: u32 = @intCast(nodes.items.len);
    const n: u32 = @intCast(points.len);
    const forward = (area(points) >= 0) == counter_clockwise;
    for (0..n) |k| {
        const i: u32 = @intCast(k);
        const index = if (forward) i else n - 1 - i;
        try nodes.append(gpa, .{ .point = points[index], .index = first + index, .prev = base + (i + n - 1) % n, .next = base + (i + 1) % n });
    }
    return base;
}

/// A corner of the outline that can be seen from the leftmost corner of a hole.
fn findBridge(nodes: []const Node, start: u32, hole: u32) ?u32 {
    const h = nodes[hole].point;
    // The nearest line to the left.
    var x = -std.math.inf(f64);
    var best: ?u32 = null;
    var n = start;
    while (true) {
        const p, const q = .{ nodes[n].point, nodes[nodes[n].next].point };
        // The inside is to the right of lines that go down.
        if (p[1] >= h[1] and h[1] >= q[1] and p[1] != q[1]) {
            const at = p[0] + (@as(f64, h[1]) - p[1]) * (@as(f64, q[0]) - p[0]) / (@as(f64, q[1]) - p[1]);
            if (at <= h[0] and at > x) {
                x = at;
                best = if (p[0] < q[0]) n else nodes[n].next;
                if (at == h[0]) return best;
            }
        }
        n = nodes[n].next;
        if (n == start) break;
    }
    const first = best orelse return null;
    // Corners between that line and the hole may be in the way. The one with the smallest angle to
    // the hole is free.
    const m = nodes[first].point;
    const hit: Point = .{ @floatCast(x), h[1] };
    var smallest = std.math.inf(f64);
    n = start;
    while (true) {
        const p = nodes[n].point;
        if (p[0] <= h[0] and p[0] >= m[0] and p[0] != h[0] and sees(nodes, n, h)) {
            const inside = if (h[1] < m[1]) contains(h, m, hit, p) else contains(hit, m, h, p);
            if (inside) {
                const angle = @abs(@as(f64, h[1]) - p[1]) / (@as(f64, h[0]) - p[0]);
                if (angle < smallest or (angle == smallest and p[0] > nodes[best.?].point[0])) {
                    smallest = angle;
                    best = n;
                }
            }
        }
        n = nodes[n].next;
        if (n == start) break;
    }
    return best;
}

/// Whether the inside of the polygon at a corner is towards `to`.
fn sees(nodes: []const Node, corner: u32, to: Point) bool {
    const n = nodes[corner];
    const before, const after = .{ nodes[n.prev].point, nodes[n.next].point };
    const left = turn(before, n.point, to) >= 0;
    const right = turn(n.point, after, to) >= 0;
    return if (turn(before, n.point, after) >= 0) left and right else left or right;
}

/// Also on the edges. The corners may go either way round.
fn contains(a: Point, b: Point, c: Point, p: Point) bool {
    const x, const y, const z = .{ turn(a, b, p), turn(b, c, p), turn(c, a, p) };
    return (x >= 0 and y >= 0 and z >= 0) or (x <= 0 and y <= 0 and z <= 0);
}

/// Makes one loop of two, with a line there and back.
fn join(nodes: *std.ArrayList(Node), gpa: Allocator, a: u32, b: u32) Allocator.Error!void {
    try nodes.ensureUnusedCapacity(gpa, 2);
    const a2: u32 = @intCast(nodes.items.len);
    const b2 = a2 + 1;
    nodes.appendAssumeCapacity(nodes.items[a]);
    nodes.appendAssumeCapacity(nodes.items[b]);
    const all = nodes.items;
    const after_a = all[a].next;
    const before_b = all[b].prev;
    all[a].next = b;
    all[b].prev = a;
    all[a2].next = after_a;
    all[after_a].prev = a2;
    all[b2].next = a2;
    all[a2].prev = b2;
    all[before_b].next = b2;
    all[b2].prev = before_b;
}

fn clip(gpa: Allocator, nodes: []Node, start: u32, out: *std.ArrayList([3]u32)) Allocator.Error!void {
    var n = start;
    // How many corners in a row could not be cut off.
    var tried: usize = 0;
    var left: usize = 1;
    var i = nodes[start].next;
    while (i != start) : (i = nodes[i].next) left += 1;
    while (left > 2) {
        const node = nodes[n];
        const a, const b, const c = .{ nodes[node.prev].point, node.point, nodes[node.next].point };
        const size = turn(a, b, c);
        // Corners on a straight line are dropped once nothing else is left to do.
        const flat = size == 0 and tried >= left;
        if (!flat and !(size > 0 and isFree(nodes, n)) and tried < 2 * left) {
            tried += 1;
            n = node.next;
            continue;
        }
        if (size > 0) try out.append(gpa, .{ nodes[node.prev].index, node.index, nodes[node.next].index });
        nodes[node.prev].next = node.next;
        nodes[node.next].prev = node.prev;
        left -= 1;
        tried = 0;
        // Skipping one gives triangles that are less thin.
        n = nodes[node.next].next;
    }
}

/// Whether no other corner is in the triangle at this one.
fn isFree(nodes: []const Node, ear: u32) bool {
    const e = nodes[ear];
    const a, const b, const c = .{ nodes[e.prev].point, e.point, nodes[e.next].point };
    const low: Point = .{ @min(a[0], b[0], c[0]), @min(a[1], b[1], c[1]) };
    const high: Point = .{ @max(a[0], b[0], c[0]), @max(a[1], b[1], c[1]) };
    var n = nodes[e.next].next;
    while (n != e.prev) : (n = nodes[n].next) {
        const p = nodes[n].point;
        if (p[0] < low[0] or p[1] < low[1] or p[0] > high[0] or p[1] > high[1]) continue;
        // Bridges have corners in the same place.
        if (std.meta.eql(p, a) or std.meta.eql(p, b) or std.meta.eql(p, c)) continue;
        if (contains(a, b, c, p) and turn(nodes[nodes[n].prev].point, p, nodes[nodes[n].next].point) <= 0) return false;
    }
    return true;
}

/// Faces of files are cut into a fan around their first corner. This gives other triangles for those
/// where a fan would be wrong, and null for the rest. Faces with very many corners are left as they
/// are, as this would take too long.
pub fn unlessConvex(gpa: Allocator, corners: []const Vec3) Allocator.Error!?[][3]u32 {
    if (corners.len < 4 or corners.len > 4096) return null;
    var normal: Vec3 = .zero;
    for (corners[1 .. corners.len - 1], corners[2..]) |b, c| normal = normal.add(b.sub(corners[0]).cross(c.sub(corners[0])));
    const convex = for (corners[1 .. corners.len - 1], corners[2..]) |b, c| {
        if (b.sub(corners[0]).cross(c.sub(corners[0])).dot(normal) < 0) break false;
    } else true;
    if (convex) return null;
    const triangles = try polygon3(gpa, corners);
    if (triangles.len == corners.len - 2) return triangles;
    gpa.free(triangles);
    return null;
}

/// A flat polygon in space. The triangles face to where its corners are counter-clockwise from.
pub fn polygon3(gpa: Allocator, corners: []const Vec3) Allocator.Error![][3]u32 {
    var normal: Vec3 = .zero;
    for (corners, 0..) |p, i| {
        const q = corners[(i + 1) % corners.len];
        // Near the first corner, numbers are the most precise.
        normal = normal.add(p.sub(corners[0]).cross(q.sub(corners[0])));
    }
    const flat = try gpa.alloc(Point, corners.len);
    defer gpa.free(flat);
    const n = normal.normalize();
    const x: Vec3 = if (n.maxAbs() > 0) n.perpendicular() else .init(1, 0, 0);
    const y = n.cross(x);
    for (flat, corners) |*f, p| f.* = .{ p.sub(corners[0]).dot(x), p.sub(corners[0]).dot(y) };
    return polygon(gpa, &.{flat});
}

const testing = std.testing;

/// Checks that the triangles cover the polygon, without holes or overlaps.
fn expectCovers(contours: []const []const Point) !void {
    const gpa = testing.allocator;
    const triangles = try polygon(gpa, contours);
    defer gpa.free(triangles);
    var points: std.ArrayList(Point) = .empty;
    defer points.deinit(gpa);
    var expected: f64 = 0;
    for (contours, 0..) |c, i| {
        try points.appendSlice(gpa, c);
        expected += if (i == 0) @abs(area(c)) else -@abs(area(c));
    }
    // If nothing sticks out, the same area can only mean that nothing overlaps.
    var sum: f64 = 0;
    for (triangles) |t| {
        const size = turn(points.items[t[0]], points.items[t[1]], points.items[t[2]]);
        try testing.expect(size > 0);
        sum += size;
        const middle: Point = .{
            (points.items[t[0]][0] + points.items[t[1]][0] + points.items[t[2]][0]) / 3,
            (points.items[t[0]][1] + points.items[t[1]][1] + points.items[t[2]][1]) / 3,
        };
        if (size > 1e-5 * expected) try testing.expect(isInside(contours, middle));
    }
    try testing.expectApproxEqRel(expected, sum, 1e-5);
}

fn isInside(contours: []const []const Point, p: Point) bool {
    var inside = false;
    for (contours) |c| for (c, 0..) |a, i| {
        const b = c[(i + 1) % c.len];
        if ((a[1] > p[1]) == (b[1] > p[1])) continue;
        if (p[0] < a[0] + (p[1] - a[1]) * (b[0] - a[0]) / (b[1] - a[1])) inside = !inside;
    };
    return inside;
}

test "simple shapes, either way round" {
    const arrow = [_]Point{ .{ 0, 0 }, .{ 2, 1 }, .{ 0, 2 }, .{ 0.5, 1 } };
    const backwards = [_]Point{ .{ 0.5, 1 }, .{ 0, 2 }, .{ 2, 1 }, .{ 0, 0 } };
    const with_straight = [_]Point{ .{ 0, 0 }, .{ 1, 0 }, .{ 2, 0 }, .{ 2, 2 }, .{ 1, 2 }, .{ 1, 1 }, .{ 0, 1 } };
    try expectCovers(&.{&arrow});
    try expectCovers(&.{&backwards});
    try expectCovers(&.{&with_straight});
    const none = try polygon(testing.allocator, &.{arrow[0..2]});
    try testing.expectEqual(0, none.len);
}

test "stars with holes" {
    var prng: std.Random.DefaultPrng = .init(8);
    const random = prng.random();
    for (0..300) |round| {
        var outline: [60]Point = undefined;
        const count = 5 + random.uintLessThan(usize, 55);
        for (outline[0..count], 0..) |*p, i| {
            const angle = std.math.tau * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(count));
            const r = 4 + 6 * random.float(f32);
            p.* = .{ r * @cos(angle), r * @sin(angle) };
        }
        // Holes in a grid, well inside of the outline and apart from each other.
        var holes: [9][7]Point = undefined;
        var contours: [10][]const Point = undefined;
        contours[0] = outline[0..count];
        const hole_count = if (count < 12) 0 else round % 10;
        for (holes[0..hole_count], contours[1..][0..hole_count], 0..) |*hole, *c, k| {
            const x = @as(f32, @floatFromInt(k % 3)) * 1.6 - 1.6;
            const y = @as(f32, @floatFromInt(k / 3)) * 1.6 - 1.6;
            const n = 3 + random.uintLessThan(usize, 5);
            for (hole[0..n], 0..) |*p, i| {
                const angle = std.math.tau * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
                const r = 0.2 + 0.5 * random.float(f32);
                p.* = .{ x + r * @cos(angle), y + r * @sin(angle) };
            }
            if (k % 2 == 0) std.mem.reverse(Point, hole[0..n]);
            c.* = hole[0..n];
        }
        try expectCovers(contours[0 .. 1 + hole_count]);
    }
}

test "square holes in line, where many corners share a height" {
    var holes: [9][4]Point = undefined;
    var contours: [10][]const Point = undefined;
    contours[0] = &.{ .{ 0, 0 }, .{ 7, 0 }, .{ 7, 7 }, .{ 0, 7 } };
    for (&holes, contours[1..], 0..) |*h, *c, i| {
        const x: f32 = @floatFromInt(1 + i % 3 * 2);
        const y: f32 = @floatFromInt(1 + i / 3 * 2);
        h.* = .{ .{ x, y }, .{ x + 1, y }, .{ x + 1, y + 1 }, .{ x, y + 1 } };
        c.* = h;
    }
    try expectCovers(&contours);
}

test "polygons in space keep their direction, and broken ones end" {
    const gpa = testing.allocator;
    const corners = [_]Vec3{ .init(100, 0, 0), .init(100, 2, 1), .init(100, 0, 2), .init(100, 0.5, 1) };
    const triangles = try polygon3(gpa, &corners);
    defer gpa.free(triangles);
    try testing.expectEqual(2, triangles.len);
    for (triangles) |t| try testing.expect(corners[t[1]].sub(corners[t[0]]).cross(corners[t[2]].sub(corners[t[0]])).x > 0);

    var prng: std.Random.DefaultPrng = .init(1);
    for (0..200) |_| {
        var points: [20]Point = undefined;
        for (&points) |*p| p.* = .{ @floatFromInt(prng.random().uintLessThan(u32, 6)), @floatFromInt(prng.random().uintLessThan(u32, 6)) };
        gpa.free(try polygon(gpa, &.{ points[0..12], points[12..] }));
    }
}
