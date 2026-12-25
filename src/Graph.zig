//! A tree of objects, in which each moves with its parent.
//!
//! Change nodes through `get`, call `update`, then use `collect` to get the instances to render.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("math.zig");
const Mat4 = math.Mat4;
const Vec3 = math.Vec3;
const scene = @import("scene.zig");
const Instance = scene.Instance;
const Mesh = scene.Mesh;
const Transform = scene.Transform;

const Graph = @This();

gpa: Allocator,
slots: std.ArrayList(Slot) = .empty,
/// Top-level nodes, linked like children.
first_root: u32 = none,
first_free: u32 = none,

const none = std.math.maxInt(u32);

/// Stays distinct from the ids of nodes added later, also after the node is removed.
pub const Id = struct { index: u32, generation: u32 };

pub const Node = struct {
    /// Relative to the parent.
    transform: Transform = .{},
    /// Borrowed. Drawn at the node, if set.
    mesh: ?*const Mesh = null,
    color: Vec3 = .one,
    /// Borrowed.
    material: ?*const scene.Material = null,
    /// Hides the node and everything below it.
    visible: bool = true,
    /// Borrowed.
    name: []const u8 = "",
};

const Slot = struct {
    node: Node,
    world: Mat4 = .identity,
    generation: u32 = 0,
    used: bool = true,
    parent: u32 = none,
    first_child: u32 = none,
    /// The next free slot in unused slots.
    next: u32 = none,
    previous: u32 = none,
};

pub fn init(gpa: Allocator) Graph {
    return .{ .gpa = gpa };
}

pub fn deinit(g: *Graph) void {
    g.slots.deinit(g.gpa);
    g.* = undefined;
}

/// Adds `node` below `parent`, or at the top level. The parent must exist.
pub fn add(g: *Graph, parent: ?Id, node: Node) Allocator.Error!Id {
    const parent_index = if (parent) |p| g.indexOf(p).? else none;
    var index = g.first_free;
    if (index != none) {
        const slot = &g.slots.items[index];
        g.first_free = slot.next;
        slot.* = .{ .node = node, .generation = slot.generation };
    } else {
        index = @intCast(g.slots.items.len);
        try g.slots.append(g.gpa, .{ .node = node });
    }
    g.link(index, parent_index);
    return .{ .index = index, .generation = g.slots.items[index].generation };
}

/// Null if the node was removed. Valid until a node is added.
pub fn get(g: *Graph, id: Id) ?*Node {
    return &g.slots.items[g.indexOf(id) orelse return null].node;
}

pub fn parentOf(g: *const Graph, id: Id) ?Id {
    const parent = g.slots.items[g.indexOf(id) orelse return null].parent;
    return if (parent == none) null else g.idOf(parent);
}

/// The position in the scene as of the last `update`. The node must exist.
pub fn worldMatrix(g: *const Graph, id: Id) Mat4 {
    return g.slots.items[g.indexOf(id).?].world;
}

/// Removes a node and everything below it. Does nothing if it was removed before.
pub fn remove(g: *Graph, id: Id) void {
    const top = g.indexOf(id) orelse return;
    g.unlink(top);
    // Frees leaves first, so that no link is needed after its slot is gone.
    var index = top;
    while (true) {
        const slot = &g.slots.items[index];
        if (slot.first_child != none) {
            index = slot.first_child;
            continue;
        }
        const after = if (index == top) none else if (slot.next != none) slot.next else slot.parent;
        if (index != top and slot.next == none) g.slots.items[slot.parent].first_child = none;
        slot.used = false;
        slot.generation +%= 1;
        slot.next = g.first_free;
        g.first_free = index;
        if (after == none) return;
        index = after;
    }
}

/// Moves a node with everything below it. Its transform is then relative to the new parent.
pub fn setParent(g: *Graph, id: Id, parent: ?Id) error{WouldBeOwnAncestor}!void {
    const index = g.indexOf(id).?;
    const parent_index = if (parent) |p| g.indexOf(p).? else none;
    var above = parent_index;
    while (above != none) : (above = g.slots.items[above].parent) {
        if (above == index) return error.WouldBeOwnAncestor;
    }
    g.unlink(index);
    g.link(index, parent_index);
}

/// The first node with this name in the subtree below `under`, or in the whole graph.
pub fn find(g: *const Graph, under: ?Id, name: []const u8) ?Id {
    var it = g.iterate(under);
    while (it.next()) |index| {
        if (std.mem.eql(u8, g.slots.items[index].node.name, name)) return g.idOf(index);
    }
    return null;
}

/// Works out where everything is.
pub fn update(g: *Graph) void {
    var it = g.iterate(null);
    while (it.next()) |index| {
        const slot = &g.slots.items[index];
        const local = slot.node.transform.matrix();
        slot.world = if (slot.parent == none) local else g.slots.items[slot.parent].world.mul(local);
    }
}

/// Appends an instance for every visible node with a mesh, as of the last `update`. An uneven
/// scale above a rotated node would need shear, which an instance cannot hold; it is dropped.
/// Objects flattened by their scale are left out.
pub fn collect(g: *const Graph, gpa: Allocator, out: *std.ArrayList(Instance)) Allocator.Error!void {
    var it = g.iterate(null);
    while (it.next()) |index| {
        const slot = &g.slots.items[index];
        if (!slot.node.visible) {
            it.skipChildren();
            continue;
        }
        const mesh = slot.node.mesh orelse continue;
        const transform = Transform.fromMatrix(slot.world) orelse continue;
        try out.append(gpa, .{ .mesh = mesh, .transform = transform, .color = slot.node.color, .material = slot.node.material });
    }
}

pub fn count(g: *const Graph) usize {
    var it = g.iterate(null);
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    return n;
}

fn indexOf(g: *const Graph, id: Id) ?u32 {
    if (id.index >= g.slots.items.len) return null;
    const slot = &g.slots.items[id.index];
    return if (slot.used and slot.generation == id.generation) id.index else null;
}

fn idOf(g: *const Graph, index: u32) Id {
    return .{ .index = index, .generation = g.slots.items[index].generation };
}

fn firstChild(g: *Graph, parent: u32) *u32 {
    return if (parent == none) &g.first_root else &g.slots.items[parent].first_child;
}

fn link(g: *Graph, index: u32, parent: u32) void {
    const first = g.firstChild(parent);
    const slot = &g.slots.items[index];
    slot.parent = parent;
    slot.previous = none;
    slot.next = first.*;
    if (first.* != none) g.slots.items[first.*].previous = index;
    first.* = index;
}

fn unlink(g: *Graph, index: u32) void {
    const slot = &g.slots.items[index];
    if (slot.previous == none) g.firstChild(slot.parent).* = slot.next else g.slots.items[slot.previous].next = slot.next;
    if (slot.next != none) g.slots.items[slot.next].previous = slot.previous;
    slot.next = none;
    slot.previous = none;
}

/// Visits parents before their children, without recursion, so depth is not limited.
const Iterator = struct {
    graph: *const Graph,
    /// Where to stop climbing; `none` for the whole graph.
    top: u32,
    upcoming: u32,
    current: u32 = none,

    fn next(it: *Iterator) ?u32 {
        const index = it.upcoming;
        if (index == none) return null;
        it.current = index;
        const child = it.graph.slots.items[index].first_child;
        if (child != none) it.upcoming = child else it.skipChildren();
        return index;
    }

    /// Continues after the subtree of the node last returned.
    fn skipChildren(it: *Iterator) void {
        const slots = it.graph.slots.items;
        var index = it.current;
        while (index != none and index != it.top) : (index = slots[index].parent) {
            if (slots[index].next != none) {
                it.upcoming = slots[index].next;
                return;
            }
        }
        it.upcoming = none;
    }
};

fn iterate(g: *const Graph, under: ?Id) Iterator {
    const top = if (under) |id| g.indexOf(id).? else none;
    return .{ .graph = g, .top = top, .upcoming = if (top == none) g.first_root else top };
}

const testing = std.testing;
const cube = scene.meshes.cube;

test "children move with their parent, and hidden subtrees are left out" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    const quarter: math.Quat = .fromAxisAngle(.init(0, 0, 1), std.math.pi / 2.0);
    const arm = try g.add(null, .{ .transform = .{ .translation = .init(10, 0, 0), .rotation = quarter, .scale = .init(2, 2, 2) } });
    const hand = try g.add(arm, .{ .mesh = &cube, .color = .init(1, 0, 0), .transform = .{ .translation = .init(1, 0, 0) } });
    const finger = try g.add(hand, .{ .mesh = &cube, .name = "finger", .transform = .{ .translation = .init(1, 0, 0) } });
    g.update();
    const p = g.worldMatrix(finger).transformPoint(.zero);
    try testing.expectApproxEqAbs(10, p.x, 1e-5);
    try testing.expectApproxEqAbs(4, p.y, 1e-5);

    var list: std.ArrayList(Instance) = .empty;
    defer list.deinit(gpa);
    try g.collect(gpa, &list);
    try testing.expectEqual(2, list.items.len);
    try testing.expectApproxEqAbs(2, list.items[0].transform.scale.x, 1e-5);
    try testing.expectEqual(Vec3.init(1, 0, 0), list.items[0].color);

    try testing.expectEqual(finger, g.find(null, "finger"));
    try testing.expectEqual(finger, g.find(arm, "finger"));
    try testing.expectEqual(null, g.find(null, "toe"));

    g.get(hand).?.visible = false;
    list.clearRetainingCapacity();
    try g.collect(gpa, &list);
    try testing.expectEqual(0, list.items.len);
}

test "removed nodes take their children along, and their ids stay invalid" {
    var g: Graph = .init(testing.allocator);
    defer g.deinit();
    const a = try g.add(null, .{});
    const b = try g.add(a, .{});
    const c = try g.add(b, .{});
    const other = try g.add(a, .{});
    g.remove(b);
    g.remove(b);
    try testing.expectEqual(null, g.get(b));
    try testing.expectEqual(null, g.get(c));
    try testing.expect(g.get(other) != null);
    const d = try g.add(a, .{});
    const e = try g.add(d, .{});
    try testing.expectEqual(4, g.slots.items.len);
    try testing.expectEqual(null, g.get(b));
    try testing.expectEqual(null, g.get(c));
    try testing.expectEqual(d, g.parentOf(e));
    try testing.expectEqual(4, g.count());
}

test "a node cannot be moved below itself" {
    var g: Graph = .init(testing.allocator);
    defer g.deinit();
    const a = try g.add(null, .{});
    const b = try g.add(a, .{ .transform = .{ .translation = .init(1, 0, 0) } });
    const c = try g.add(null, .{ .transform = .{ .translation = .init(0, 1, 0) } });
    try testing.expectError(error.WouldBeOwnAncestor, g.setParent(a, b));
    try testing.expectError(error.WouldBeOwnAncestor, g.setParent(a, a));
    try g.setParent(b, c);
    g.update();
    try testing.expectEqual(Vec3.init(1, 1, 0), g.worldMatrix(b).transformPoint(.zero));
    try g.setParent(b, null);
    try testing.expectEqual(null, g.parentOf(b));
}

test "random edits keep the tree consistent, however deep" {
    const gpa = testing.allocator;
    var g: Graph = .init(gpa);
    defer g.deinit();
    var ids: std.ArrayList(Id) = .empty;
    defer ids.deinit(gpa);
    var prng: std.Random.DefaultPrng = .init(4);
    const random = prng.random();
    for (0..3000) |_| {
        const pick = if (ids.items.len == 0) null else ids.items[random.uintLessThan(usize, ids.items.len)];
        switch (random.uintLessThan(u8, 10)) {
            0...5 => try ids.append(gpa, try g.add(pick, .{})),
            6...8 => if (pick) |id| g.setParent(id, ids.items[random.uintLessThan(usize, ids.items.len)]) catch {},
            else => if (pick) |id| if (random.uintLessThan(u8, 4) == 0) {
                g.remove(id);
                var i: usize = 0;
                while (i < ids.items.len) if (g.get(ids.items[i]) == null) {
                    _ = ids.swapRemove(i);
                } else {
                    i += 1;
                };
            },
        }
        try testing.expectEqual(ids.items.len, g.count());
    }
    var chain = try g.add(null, .{});
    for (0..100_000) |_| chain = try g.add(chain, .{ .transform = .{ .translation = .init(1, 0, 0) } });
    g.update();
    try testing.expectEqual(100_000, g.worldMatrix(chain).transformPoint(.zero).x);
}
