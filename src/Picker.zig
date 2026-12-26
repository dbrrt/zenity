//! Finds objects quickly by rays, boxes and spheres in scenes with many of them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const geometry = @import("geometry.zig");
const Aabb = geometry.Aabb;
const Ray = geometry.Ray;
const scene = @import("scene.zig");
const Instance = scene.Instance;
const Mesh = scene.Mesh;
const Bvh = @import("Bvh.zig");
const MeshTree = @import("MeshTree.zig");
const picking = @import("picking.zig");

const Picker = @This();

/// One tree for each mesh, however many instances it has.
trees: std.AutoHashMapUnmanaged(*const Mesh, Shape) = .empty,
/// In scene space, one for each instance.
boxes: []Aabb = &.{},
bvh: Bvh = .{ .nodes = &.{}, .items = &.{} },
/// Borrowed until the next `set`.
instances: []const Instance = &.{},

const Shape = struct { tree: MeshTree, box: Aabb };

pub const empty: Picker = .{};

pub fn deinit(p: *Picker, gpa: Allocator) void {
    var it = p.trees.valueIterator();
    while (it.next()) |shape| shape.tree.deinit(gpa);
    p.trees.deinit(gpa);
    gpa.free(p.boxes);
    p.bvh.deinit(gpa);
    p.* = undefined;
}

/// Looks for these instances from now on. Trees of meshes are kept, so meshes must not change or go
/// away. If this fails, the picker is as before.
pub fn set(p: *Picker, gpa: Allocator, instances: []const Instance) Allocator.Error!void {
    for (instances) |i| if (!p.trees.contains(i.mesh)) {
        try p.trees.ensureUnusedCapacity(gpa, 1);
        var box: Aabb = .empty;
        for (i.mesh.vertices) |v| box = box.including(v.position);
        p.trees.putAssumeCapacity(i.mesh, .{ .tree = try .init(gpa, i.mesh.*), .box = box });
    };
    const boxes = try gpa.alloc(Aabb, instances.len);
    errdefer gpa.free(boxes);
    p.fillBoxes(instances, boxes);
    const bvh: Bvh = try .init(gpa, boxes);
    gpa.free(p.boxes);
    p.bvh.deinit(gpa);
    p.boxes = boxes;
    p.bvh = bvh;
    p.instances = instances;
}

/// Call after the instances moved. Much faster than `set`, but after large changes finding things
/// gets slower. The meshes must be the same.
pub fn update(p: *Picker) void {
    p.fillBoxes(p.instances, p.boxes);
    p.bvh.refit(p.boxes);
}

fn fillBoxes(p: Picker, instances: []const Instance, out: []Aabb) void {
    for (out, instances) |*box, i| box.* = p.trees.get(i.mesh).?.box.transform(i.transform.matrix());
}

/// The nearest hit closer than `limit`, in multiples of the ray's direction.
pub fn pick(p: Picker, ray: Ray, limit: f32) ?picking.Hit {
    var search: Search = .{ .picker = p, .ray = ray };
    _ = p.bvh.castRay(ray, limit, &search);
    const best = search.best orelse return null;
    return .from(ray, p.instances[best.instance], best.instance, best.hit);
}

const Search = struct {
    picker: Picker,
    ray: Ray,
    best: ?struct { instance: u32, hit: picking.MeshHit } = null,

    pub fn visit(s: *Search, index: u32, limit: f32) f32 {
        const near = s.ray.hitBox(s.picker.boxes[index]) orelse return limit;
        if (near >= limit) return limit;
        const instance = s.picker.instances[index];
        const local = picking.toMesh(s.ray, instance) orelse return limit;
        const hit = s.picker.trees.get(instance.mesh).?.tree.hit(local, limit) orelse return limit;
        s.best = .{ .instance = index, .hit = hit };
        return hit.where.t;
    }
};

/// Appends the instances whose box overlaps `area`, an `Aabb` or a `Sphere`.
pub fn find(p: Picker, gpa: Allocator, area: anytype, out: *std.ArrayList(u32)) Allocator.Error!void {
    const is_sphere = @TypeOf(area) == geometry.Sphere;
    const around: Aabb = if (is_sphere) .fromCenter(area.center, .splat(area.radius)) else area;
    var it = p.bvh.overlapping(around);
    while (it.next()) |i| {
        const box = p.boxes[i];
        if (if (is_sphere) area.overlapsBox(box) else around.overlaps(box)) try out.append(gpa, i);
    }
}

const testing = std.testing;

fn checkGrid(gpa: Allocator) !void {
    var instances: [400]Instance = undefined;
    for (&instances, 0..) |*i, n| i.* = .{
        .mesh = if (n % 2 == 0) &scene.meshes.cube else &scene.meshes.plane,
        .transform = .{ .translation = .init(@floatFromInt(n % 20), 0, @floatFromInt(n / 20)), .scale = .splat(0.8), .rotation = .fromAxisAngle(.init(0, 1, 0), @floatFromInt(n)) },
    };
    var p: Picker = .empty;
    defer p.deinit(gpa);
    try p.set(gpa, &instances);
    try testing.expectEqual(2, p.trees.count());
    for (0..2) |_| {
        for (0..60) |n| {
            const x: f32 = @floatFromInt(n % 20);
            const ray: Ray = .{ .origin = .init(x, 3, 1), .direction = .init(0.1 * x - 1, -1, 0.3 * x) };
            const expected = picking.pick(ray, &instances);
            const found = p.pick(ray, std.math.inf(f32));
            try testing.expectEqual(expected == null, found == null);
            if (expected) |e| {
                try testing.expectEqual(e.instance, found.?.instance);
                try testing.expect(e.position.distance(found.?.position) < 1e-5);
            }
        }
        for (&instances) |*i| i.transform.translation.x += 2;
        p.update();
    }
    var found: std.ArrayList(u32) = .empty;
    defer found.deinit(gpa);
    // They moved by 4 in all.
    try p.find(gpa, geometry.Sphere{ .center = .init(4, 0, 0), .radius = 0.1 }, &found);
    try testing.expectEqualSlices(u32, &.{0}, found.items);
    found.clearRetainingCapacity();
    try p.find(gpa, Aabb.fromCenter(.init(5.5, 0, 0), .init(0.6, 0.1, 0.1)), &found);
    try testing.expectEqual(2, found.items.len);
}

test "finds the same as looking at everything" {
    try testing.checkAllAllocationFailures(testing.allocator, checkGrid, .{});
}
