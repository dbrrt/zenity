//! A tree of boxes that finds quickly which of many boxes a ray or another box meets.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("math.zig");
const Vec3 = math.Vec3;
const geometry = @import("geometry.zig");
const Aabb = geometry.Aabb;
const Ray = geometry.Ray;

const Bvh = @This();

/// The first is the root. Children come after their parent, two next to each other.
nodes: []Node,
/// Indices of the boxes, in the order of the leaves.
items: []u32,

const Node = struct {
    box: Aabb,
    /// The first of `items` in a leaf, or else the first of the two children.
    first: u32,
    /// How many items a leaf has. 0 for other nodes.
    count: u32,
};

const max_leaf = 4;
/// Below this depth nodes are cut in half, so that no tree is deeper than `max_depth`.
const max_free_depth = 40;
const max_depth = max_free_depth + 32;

pub fn init(gpa: Allocator, boxes: []const Aabb) Allocator.Error!Bvh {
    const items = try gpa.alloc(u32, boxes.len);
    errdefer gpa.free(items);
    for (items, 0..) |*item, i| item.* = @intCast(i);
    if (boxes.len == 0) return .{ .nodes = &.{}, .items = items };
    var nodes: std.ArrayList(Node) = .empty;
    defer nodes.deinit(gpa);
    // Every leaf has an item, and a binary tree has one inner node less than leaves.
    try nodes.ensureTotalCapacity(gpa, 2 * boxes.len - 1);
    nodes.appendAssumeCapacity(.{ .box = undefined, .first = 0, .count = @intCast(boxes.len) });
    split(&nodes, boxes, items, 0, 0);
    return .{ .nodes = try gpa.dupe(Node, nodes.items), .items = items };
}

pub fn deinit(b: Bvh, gpa: Allocator) void {
    gpa.free(b.nodes);
    gpa.free(b.items);
}

fn split(nodes: *std.ArrayList(Node), boxes: []const Aabb, all: []u32, index: u32, depth: u32) void {
    const node = &nodes.items[index];
    const first = node.first;
    const items = all[first..][0..node.count];
    var box: Aabb = .empty;
    var centers: Aabb = .empty;
    for (items) |i| {
        box = box.merge(boxes[i]);
        centers = centers.including(boxes[i].center());
    }
    node.box = box;
    if (items.len <= max_leaf) return;
    const middle = if (depth < max_free_depth) partition(boxes, items, centers) else items.len / 2;
    const left: u32 = @intCast(nodes.items.len);
    node.* = .{ .box = box, .first = left, .count = 0 };
    nodes.appendAssumeCapacity(.{ .box = undefined, .first = first, .count = @intCast(middle) });
    nodes.appendAssumeCapacity(.{ .box = undefined, .first = @intCast(first + middle), .count = @intCast(items.len - middle) });
    split(nodes, boxes, all, left, depth + 1);
    split(nodes, boxes, all, left + 1, depth + 1);
}

/// Sorts the items into two groups and returns the size of the first. Tries a few places to cut
/// along each axis, and takes the one where rays are expected to meet the fewest items.
fn partition(boxes: []const Aabb, items: []u32, centers: Aabb) usize {
    const bins = 12;
    var best: struct { cost: f32 = std.math.inf(f32), axis: usize = 0, bin: usize = 0 } = .{};
    const low = centers.min.toArray();
    const high = centers.max.toArray();
    for (0..3) |axis| {
        const size = high[axis] - low[axis];
        if (!(size > 0)) continue;
        var bin_boxes: [bins]Aabb = @splat(.empty);
        var counts: [bins]f32 = @splat(0);
        for (items) |i| {
            const bin = binOf(boxes[i], axis, low[axis], size, bins);
            bin_boxes[bin] = bin_boxes[bin].merge(boxes[i]);
            counts[bin] += 1;
        }
        // The cost of everything right of each cut.
        var right: [bins]f32 = undefined;
        var box: Aabb = .empty;
        var count: f32 = 0;
        var i: usize = bins;
        while (i > 1) {
            i -= 1;
            box = box.merge(bin_boxes[i]);
            count += counts[i];
            right[i] = if (count > 0) count * box.surfaceArea() else 0;
        }
        box = .empty;
        count = 0;
        for (1..bins) |cut| {
            box = box.merge(bin_boxes[cut - 1]);
            count += counts[cut - 1];
            if (count == 0 or count == @as(f32, @floatFromInt(items.len))) continue;
            const cost = count * box.surfaceArea() + right[cut];
            if (cost < best.cost) best = .{ .cost = cost, .axis = axis, .bin = cut };
        }
    }
    // All in the same place.
    if (best.bin == 0) return items.len / 2;
    var start: usize = 0;
    var end = items.len;
    while (start < end) {
        const axis = best.axis;
        if (binOf(boxes[items[start]], axis, low[axis], high[axis] - low[axis], bins) < best.bin) {
            start += 1;
        } else {
            end -= 1;
            std.mem.swap(u32, &items[start], &items[end]);
        }
    }
    return start;
}

fn binOf(box: Aabb, axis: usize, low: f32, size: f32, bins: usize) usize {
    const share = (box.center().toArray()[axis] - low) / size;
    return @min(bins - 1, @as(usize, @intFromFloat(@max(0, share) * @as(f32, @floatFromInt(bins)))));
}

/// Follows boxes that moved, which is faster than `init`. After large changes the tree still works,
/// but gets slower. There must be as many boxes as before.
pub fn refit(b: Bvh, boxes: []const Aabb) void {
    var i = b.nodes.len;
    while (i > 0) {
        i -= 1;
        const node = &b.nodes[i];
        var box: Aabb = .empty;
        if (node.count == 0) {
            box = b.nodes[node.first].box.merge(b.nodes[node.first + 1].box);
        } else for (b.items[node.first..][0..node.count]) |item| {
            box = box.merge(boxes[item]);
        }
        node.box = box;
    }
}

/// Tests boxes faster than `Ray.hitBox`, but may also say yes for one just missed.
const Slabs = struct {
    origin: V,
    inverse: V,

    const V = @Vector(4, f32);

    fn init(ray: Ray) Slabs {
        var inverse: V = @splat(0);
        const d = ray.direction.toArray();
        inline for (0..3) |i| {
            // Never infinite, which could not be multiplied by zero.
            inverse[i] = if (@abs(d[i]) > 1e-30) 1 / d[i] else std.math.copysign(@as(f32, 1e30), d[i]);
        }
        return .{ .origin = .{ ray.origin.x, ray.origin.y, ray.origin.z, 0 }, .inverse = inverse };
    }

    fn hit(s: Slabs, box: Aabb) ?f32 {
        const a = (V{ box.min.x, box.min.y, box.min.z, 0 } - s.origin) * s.inverse;
        const b = (V{ box.max.x, box.max.y, box.max.z, 0 } - s.origin) * s.inverse;
        // Not @min and @max, which are slow for vectors in WebAssembly.
        const low = @select(f32, a < b, a, b);
        const high = @select(f32, a < b, b, a);
        const near = @max(@max(low[0], low[1]), @max(low[2], 0));
        const far = @min(@min(high[0], high[1]), high[2]);
        return if (near <= far * (1 + 1e-6)) near else null;
    }
};

/// Visits the items whose leaf the ray meets before `limit`, roughly from near to far. `context`
/// needs `visit(context, item: u32, limit: f32) f32`, which returns the new limit: smaller if the
/// item was hit. Returns the last limit.
pub fn castRay(b: Bvh, ray: Ray, limit: f32, context: anytype) f32 {
    if (b.nodes.len == 0) return limit;
    const slabs: Slabs = .init(ray);
    var nearest = limit;
    const Entry = struct { node: u32, t: f32 };
    var stack: [max_depth + 1]Entry = undefined;
    stack[0] = .{ .node = 0, .t = slabs.hit(b.nodes[0].box) orelse return limit };
    var len: usize = 1;
    while (len > 0) {
        len -= 1;
        const entry = stack[len];
        if (entry.t >= nearest) continue;
        const node = b.nodes[entry.node];
        if (node.count > 0) {
            for (b.items[node.first..][0..node.count]) |item| nearest = context.visit(item, nearest);
            continue;
        }
        var near: ?Entry = if (slabs.hit(b.nodes[node.first].box)) |t| .{ .node = node.first, .t = t } else null;
        var far: ?Entry = if (slabs.hit(b.nodes[node.first + 1].box)) |t| .{ .node = node.first + 1, .t = t } else null;
        if (near != null and far != null and far.?.t < near.?.t) std.mem.swap(?Entry, &near, &far);
        for ([_]?Entry{ far, near }) |child| if (child) |c| {
            stack[len] = c;
            len += 1;
        };
    }
    return nearest;
}

/// Goes through the items whose leaf overlaps `box`, so some of the items may not.
pub fn overlapping(b: Bvh, box: Aabb) Iterator {
    var it: Iterator = .{ .bvh = b, .box = box };
    if (b.nodes.len > 0) {
        it.stack[0] = 0;
        it.len = 1;
    }
    return it;
}

pub const Iterator = struct {
    bvh: Bvh,
    box: Aabb,
    leaf: []const u32 = &.{},
    stack: [max_depth + 1]u32 = undefined,
    len: usize = 0,

    pub fn next(it: *Iterator) ?u32 {
        while (it.leaf.len == 0) {
            if (it.len == 0) return null;
            it.len -= 1;
            const node = it.bvh.nodes[it.stack[it.len]];
            if (!node.box.overlaps(it.box)) continue;
            if (node.count > 0) {
                it.leaf = it.bvh.items[node.first..][0..node.count];
            } else {
                it.stack[it.len] = node.first + 1;
                it.stack[it.len + 1] = node.first;
                it.len += 2;
            }
        }
        defer it.leaf = it.leaf[1..];
        return it.leaf[0];
    }
};

const testing = std.testing;

fn randomBoxes(random: std.Random, out: []Aabb, spread: f32) void {
    for (out) |*b| b.* = .fromCenter(randomPoint(random).scale(spread), randomPoint(random).add(.splat(1)).scale(0.5));
}

fn randomPoint(random: std.Random) Vec3 {
    return .init(random.float(f32) * 2 - 1, random.float(f32) * 2 - 1, random.float(f32) * 2 - 1);
}

const FirstBox = struct {
    ray: Ray,
    boxes: []const Aabb,
    visited: usize = 0,

    pub fn visit(c: *FirstBox, item: u32, limit: f32) f32 {
        c.visited += 1;
        return @min(limit, c.ray.hitBox(c.boxes[item]) orelse limit);
    }
};

fn checkAgainstAll(tree: Bvh, boxes: []const Aabb, random: std.Random) !void {
    var visited: usize = 0;
    for (0..50) |_| {
        const ray: Ray = .{ .origin = randomPoint(random).scale(60), .direction = randomPoint(random) };
        var nearest = std.math.inf(f32);
        for (boxes) |b| nearest = @min(nearest, ray.hitBox(b) orelse nearest);
        var context: FirstBox = .{ .ray = ray, .boxes = boxes };
        try testing.expectEqual(nearest, tree.castRay(ray, std.math.inf(f32), &context));
        visited += context.visited;

        const area: Aabb = .fromCenter(randomPoint(random).scale(20), .splat(4));
        var expected: usize = 0;
        for (boxes) |b| expected += @intFromBool(b.overlaps(area));
        var found: usize = 0;
        var it = tree.overlapping(area);
        while (it.next()) |i| found += @intFromBool(boxes[i].overlaps(area));
        try testing.expectEqual(expected, found);
    }
    // Far fewer than all of them.
    try testing.expect(visited < 50 * boxes.len / 10 + 50 * max_leaf);
}

test "finds the same as looking at every box" {
    var prng: std.Random.DefaultPrng = .init(5);
    var boxes: [1000]Aabb = undefined;
    for ([_]usize{ 0, 1, 7, 1000 }) |n| {
        randomBoxes(prng.random(), boxes[0..n], 30);
        const tree: Bvh = try .init(testing.allocator, boxes[0..n]);
        defer tree.deinit(testing.allocator);
        try checkAgainstAll(tree, boxes[0..n], prng.random());
        for (boxes[0..n]) |*b| {
            const move = randomPoint(prng.random());
            b.* = .{ .min = b.min.add(move), .max = b.max.add(move) };
        }
        tree.refit(boxes[0..n]);
        try checkAgainstAll(tree, boxes[0..n], prng.random());
    }
}

test "many boxes in one place, and lack of memory" {
    const boxes: [100]Aabb = @splat(.fromCenter(.one, .one));
    const Check = struct {
        fn run(gpa: Allocator, all: []const Aabb) !void {
            const tree: Bvh = try .init(gpa, all);
            defer tree.deinit(gpa);
            var it = tree.overlapping(.fromCenter(.one, .one));
            var n: usize = 0;
            while (it.next()) |_| n += 1;
            try testing.expectEqual(all.len, n);
        }
    };
    try testing.checkAllAllocationFailures(testing.allocator, Check.run, .{&boxes});
}
