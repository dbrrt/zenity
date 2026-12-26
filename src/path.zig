//! Finds the shortest way.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Step = struct { node: u32, cost: f32 };

/// The cheapest way through a graph with nodes below `count`, from `start` to `goal`, both included.
/// Null if there is none. The caller frees it.
///
/// `graph` needs `steps(self, node: u32, out: *std.ArrayList(Step), gpa: Allocator)`, which appends
/// where one can go from a node and at what cost, and `estimate(self, node: u32) f32`, which is a
/// cost to the goal that is never too high, and falls by no more than a step costs. 0 is always
/// right, and good estimates save time.
pub fn search(gpa: Allocator, graph: anytype, count: usize, start: u32, goal: u32) Allocator.Error!?[]u32 {
    if (start >= count or goal >= count) return null;
    const Node = struct { cost: f32 = std.math.inf(f32), from: u32 = std.math.maxInt(u32), done: bool = false };
    const nodes = try gpa.alloc(Node, count);
    defer gpa.free(nodes);
    @memset(nodes, .{});
    var open: std.PriorityQueue(Step, void, cheaper) = .empty;
    defer open.deinit(gpa);
    var steps: std.ArrayList(Step) = .empty;
    defer steps.deinit(gpa);
    nodes[start].cost = 0;
    try open.push(gpa, .{ .node = start, .cost = 0 });
    while (open.pop()) |next| {
        const node = &nodes[next.node];
        if (node.done) continue;
        node.done = true;
        if (next.node == goal) break;
        steps.clearRetainingCapacity();
        try graph.steps(next.node, &steps, gpa);
        for (steps.items) |s| {
            const to = &nodes[s.node];
            const cost = node.cost + s.cost;
            if (to.done or !(cost < to.cost)) continue;
            to.* = .{ .cost = cost, .from = next.node };
            try open.push(gpa, .{ .node = s.node, .cost = cost + graph.estimate(s.node) });
        }
    }
    if (!nodes[goal].done) return null;
    var out: std.ArrayList(u32) = .empty;
    errdefer out.deinit(gpa);
    var at = goal;
    while (at != start) : (at = nodes[at].from) try out.append(gpa, at);
    try out.append(gpa, start);
    std.mem.reverse(u32, out.items);
    return try out.toOwnedSlice(gpa);
}

fn cheaper(_: void, a: Step, b: Step) std.math.Order {
    return std.math.order(a.cost, b.cost);
}

/// Squares that one can walk over, also diagonally, but not between two blocked corners.
pub const Grid = struct {
    width: u32,
    height: u32,
    /// Row by row. How hard each square is to cross, at least 1, or infinite if it is blocked.
    costs: []const f32,

    pub fn isFree(g: Grid, x: i64, y: i64) bool {
        if (x < 0 or y < 0 or x >= g.width or y >= g.height) return false;
        return std.math.isFinite(g.costs[@intCast(y * g.width + x)]);
    }

    /// The squares on the way, both ends included. The caller frees them.
    pub fn find(g: Grid, gpa: Allocator, from: [2]u32, to: [2]u32) Allocator.Error!?[][2]u32 {
        if (!g.isFree(from[0], from[1]) or !g.isFree(to[0], to[1])) return null;
        const Graph = struct {
            grid: Grid,
            to: [2]u32,

            pub fn steps(s: @This(), node: u32, out: *std.ArrayList(Step), a: Allocator) Allocator.Error!void {
                const x: i64, const y: i64 = .{ node % s.grid.width, node / s.grid.width };
                for ([_][2]i64{ .{ 1, 0 }, .{ -1, 0 }, .{ 0, 1 }, .{ 0, -1 }, .{ 1, 1 }, .{ -1, 1 }, .{ 1, -1 }, .{ -1, -1 } }) |d| {
                    if (!s.grid.isFree(x + d[0], y + d[1])) continue;
                    const diagonal = d[0] != 0 and d[1] != 0;
                    if (diagonal and !(s.grid.isFree(x + d[0], y) and s.grid.isFree(x, y + d[1]))) continue;
                    const next: u32 = @intCast((y + d[1]) * s.grid.width + x + d[0]);
                    const length: f32 = if (diagonal) std.math.sqrt2 else 1;
                    try out.append(a, .{ .node = next, .cost = length * (s.grid.costs[node] + s.grid.costs[next]) / 2 });
                }
            }

            pub fn estimate(s: @This(), node: u32) f32 {
                const dx: f32 = @floatFromInt(@abs(@as(i64, node % s.grid.width) - s.to[0]));
                const dy: f32 = @floatFromInt(@abs(@as(i64, node / s.grid.width) - s.to[1]));
                // A little less, since rounding could make it too high.
                return 0.9999 * (@max(dx, dy) + (std.math.sqrt2 - 1.0) * @min(dx, dy));
            }
        };
        const graph: Graph = .{ .grid = g, .to = to };
        const nodes = try search(gpa, graph, g.costs.len, from[1] * g.width + from[0], to[1] * g.width + to[0]) orelse return null;
        defer gpa.free(nodes);
        const out = try gpa.alloc([2]u32, nodes.len);
        for (out, nodes) |*o, n| o.* = .{ n % g.width, n / g.width };
        return out;
    }

    /// Whether one can walk straight from the middle of one square to that of another.
    pub fn sees(g: Grid, from: [2]u32, to: [2]u32) bool {
        const dx, const dy = .{ @as(i64, to[0]) - from[0], @as(i64, to[1]) - from[1] };
        const w, const h = .{ @as(i64, @intCast(@abs(dx))), @as(i64, @intCast(@abs(dy))) };
        var x: i64, var y: i64 = .{ from[0], from[1] };
        const sx, const sy = .{ std.math.sign(dx), std.math.sign(dy) };
        var i: i64 = 0;
        var j: i64 = 0;
        if (!g.isFree(x, y)) return false;
        while (i < w or j < h) {
            // Which side of the square the line leaves through.
            const side = (1 + 2 * i) * h - (1 + 2 * j) * w;
            if (side == 0) {
                // Through a corner.
                if (!g.isFree(x + sx, y) or !g.isFree(x, y + sy)) return false;
                x += sx;
                y += sy;
                i += 1;
                j += 1;
            } else if (side < 0) {
                x += sx;
                i += 1;
            } else {
                y += sy;
                j += 1;
            }
            if (!g.isFree(x, y)) return false;
        }
        return true;
    }

    /// Leaves out squares of a way where one can walk straight on. For grids where all free squares
    /// cost the same. Changes `way` and returns the part that is left.
    pub fn straighten(g: Grid, way: [][2]u32) [][2]u32 {
        if (way.len < 3) return way;
        var len: usize = 1;
        var last: usize = 0;
        for (1..way.len) |i| {
            if (i + 1 < way.len and g.sees(way[last], way[i + 1])) continue;
            way[len] = way[i];
            // `len` never overtakes `i`, so what is ahead stays as it is.
            last = len;
            len += 1;
        }
        return way[0..len];
    }
};

const testing = std.testing;

fn gridFrom(comptime text: []const u8) Grid {
    const width: u32 = comptime @intCast(std.mem.indexOfScalar(u8, text, '\n').?);
    const costs = comptime blk: {
        @setEvalBranchQuota(10_000);
        var out: []const f32 = &.{};
        for (text) |c| if (c != '\n') {
            out = out ++ .{if (c == '#') std.math.inf(f32) else if (c == '~') 5.0 else 1.0};
        };
        break :blk out;
    };
    return .{ .width = width, .height = @intCast(costs.len / width), .costs = costs };
}

test "around walls, not through corners, and around mud" {
    const gpa = testing.allocator;
    const g = gridFrom(
        \\.......
        \\.####..
        \\.#..#..
        \\.#.##..
        \\...#...
        \\
    );
    const way = (try g.find(gpa, .{ 3, 2 }, .{ 6, 4 })).?;
    defer gpa.free(way);
    try testing.expectEqual([2]u32{ 3, 2 }, way[0]);
    try testing.expectEqual([2]u32{ 6, 4 }, way[way.len - 1]);
    for (way[0 .. way.len - 1], way[1..]) |a, b| try testing.expect(g.sees(a, b));
    try testing.expectEqual(19, way.len);
    const straight = g.straighten(way);
    try testing.expect(straight.len < 10);
    for (straight[0 .. straight.len - 1], straight[1..]) |a, b| try testing.expect(g.sees(a, b));

    const closed = gridFrom("..#..\n..#..\n");
    try testing.expectEqual(null, try closed.find(gpa, .{ 0, 0 }, .{ 4, 0 }));
    try testing.expectEqual(null, try closed.find(gpa, .{ 0, 0 }, .{ 2, 0 }));

    const mud = gridFrom("..~..\n..~..\n..~..\n.....\n");
    const around = (try mud.find(gpa, .{ 0, 2 }, .{ 4, 2 })).?;
    defer gpa.free(around);
    for (around) |p| try testing.expect(mud.costs[p[1] * mud.width + p[0]] == 1);
}

test "as short as trying everything" {
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(6);
    const random = prng.random();
    const n = 12;
    for (0..100) |_| {
        var costs: [n * n]f32 = undefined;
        for (&costs) |*c| c.* = if (random.uintLessThan(u32, 100) < 30) std.math.inf(f32) else 1 + @as(f32, @floatFromInt(random.uintLessThan(u32, 3)));
        costs[0] = 1;
        costs[n * n - 1] = 1;
        const g: Grid = .{ .width = n, .height = n, .costs = &costs };
        // Improves every square again and again until nothing changes.
        var best: [n * n]f32 = @splat(std.math.inf(f32));
        best[0] = 0;
        for (0..n * n) |_| for (0..n * n) |i| {
            const x, const y = .{ @as(i64, @intCast(i % n)), @as(i64, @intCast(i / n)) };
            if (!g.isFree(x, y)) continue;
            for ([_]i64{ -1, 0, 1 }) |dx| for ([_]i64{ -1, 0, 1 }) |dy| {
                if (!g.isFree(x + dx, y) or !g.isFree(x, y + dy) or !g.isFree(x + dx, y + dy)) continue;
                const j: usize = @intCast((y + dy) * n + x + dx);
                const length: f32 = if (dx != 0 and dy != 0) std.math.sqrt2 else 1;
                if (i != j) best[i] = @min(best[i], best[j] + length * (costs[i] + costs[j]) / 2);
            };
        };
        const way = try g.find(gpa, .{ 0, 0 }, .{ n - 1, n - 1 }) orelse {
            try testing.expect(std.math.isInf(best[n * n - 1]));
            continue;
        };
        defer gpa.free(way);
        var sum: f32 = 0;
        for (way[0 .. way.len - 1], way[1..]) |a, b| {
            const length: f32 = if (a[0] != b[0] and a[1] != b[1]) std.math.sqrt2 else 1;
            sum += length * (costs[a[1] * n + a[0]] + costs[b[1] * n + b[0]]) / 2;
        }
        try testing.expectApproxEqAbs(best[n * n - 1], sum, 1e-3);
    }
}
