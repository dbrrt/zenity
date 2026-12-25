//! Decides which instances to draw, and in what order.

const std = @import("std");
const Allocator = std.mem.Allocator;
const geometry = @import("geometry.zig");
const Vec3 = @import("math.zig").Vec3;
const scene_mod = @import("scene.zig");
const Instance = scene_mod.Instance;
const Material = scene_mod.Material;
const Mesh = scene_mod.Mesh;

pub const View = struct {
    frustum: geometry.Frustum,
    position: Vec3,
    /// Of length 1.
    forward: Vec3,
};

/// Keeps its memory between frames.
pub const Arranger = struct {
    copies: std.ArrayList(Instance) = .empty,
    blended: std.ArrayList(Blended) = .empty,

    const Blended = struct { distance: f32, instance: *const Instance };

    pub const Result = struct {
        /// The solid ones in their original order, then blended ones from far to near.
        instances: []const Instance,
        solid_count: usize,
    };

    pub fn deinit(a: *Arranger, gpa: Allocator) void {
        a.copies.deinit(gpa);
        a.blended.deinit(gpa);
        a.* = undefined;
    }

    /// Leaves out what cannot be seen. The result is `instances` itself if it needs no change, and
    /// is otherwise valid until the next call. `bounds` has a method `get(*const Mesh) Sphere`.
    pub fn arrange(a: *Arranger, gpa: Allocator, view: View, bounds: anytype, instances: []const Instance) Allocator.Error!Result {
        a.copies.clearRetainingCapacity();
        a.blended.clearRetainingCapacity();
        try a.copies.ensureTotalCapacity(gpa, instances.len);

        // Neighbours usually share these, so looking them up again is avoided.
        var mesh: ?*const Mesh = null;
        var sphere: geometry.Sphere = undefined;
        var material: ?*const Material = null;
        var blend = false;

        var copying = false;
        for (instances, 0..) |*instance, i| {
            if (instance.mesh != mesh) {
                mesh = instance.mesh;
                sphere = bounds.get(instance.mesh);
            }
            if (instance.material != material) {
                material = instance.material;
                blend = if (material) |m| m.alpha == .blend else false;
            }
            const placed = instance.transform.applySphere(sphere);
            const visible = view.frustum.overlapsSphere(placed);
            if (visible and !blend) {
                if (copying) a.copies.appendAssumeCapacity(instance.*);
                continue;
            }
            if (!copying) {
                a.copies.appendSliceAssumeCapacity(instances[0..i]);
                copying = true;
            }
            if (visible) try a.blended.append(gpa, .{
                .distance = placed.center.sub(view.position).dot(view.forward),
                .instance = instance,
            });
        }
        if (!copying) return .{ .instances = instances, .solid_count = instances.len };

        const solid_count = a.copies.items.len;
        // Stable, so that objects at the same distance do not swap from frame to frame.
        std.sort.block(Blended, a.blended.items, {}, struct {
            fn farther(_: void, x: Blended, y: Blended) bool {
                return x.distance > y.distance;
            }
        }.farther);
        for (a.blended.items) |b| a.copies.appendAssumeCapacity(b.instance.*);
        return .{ .instances = a.copies.items, .solid_count = solid_count };
    }
};

const testing = std.testing;

const MeshBounds = struct {
    pub fn get(_: MeshBounds, mesh: *const Mesh) geometry.Sphere {
        return mesh.bounds();
    }
};

const test_camera: scene_mod.Camera = .{ .position = .init(0, 0, 5) };

fn testView() !View {
    return test_camera.view(1);
}

test "visible instances stay in order, and are not copied when all are visible" {
    const gpa = testing.allocator;
    const cube = scene_mod.meshes.cube;
    var all: [6]Instance = undefined;
    for (&all, 0..) |*instance, i| {
        // Odd ones are behind the camera.
        const x: f32 = @floatFromInt(i);
        instance.* = .{ .mesh = &cube, .transform = .{ .translation = .init(x * 0.1, 0, if (i % 2 == 0) 0 else 50) } };
    }
    var a: Arranger = .{};
    defer a.deinit(gpa);
    const some = try a.arrange(gpa, try testView(), MeshBounds{}, &all);
    try testing.expectEqual(3, some.solid_count);
    for (some.instances, 0..) |instance, i| try testing.expectEqual(all[i * 2], instance);

    const one = try a.arrange(gpa, try testView(), MeshBounds{}, all[0..1]);
    try testing.expectEqual(all[0..1].ptr, one.instances.ptr);
    try testing.expectEqual(0, (try a.arrange(gpa, try testView(), MeshBounds{}, all[1..2])).instances.len);
}

test "blended instances come last, from far to near" {
    const gpa = testing.allocator;
    const cube = scene_mod.meshes.cube;
    const glass: Material = .{ .alpha = .blend, .opacity = 0.5 };
    var all: [5]Instance = undefined;
    for (&all, [_]f32{ 1, -3, 0, 2, -1 }, 0..) |*instance, z, i| instance.* = .{
        .mesh = &cube,
        .material = if (i == 2) null else &glass,
        .transform = .{ .translation = .init(0, 0, z) },
    };
    var a: Arranger = .{};
    defer a.deinit(gpa);
    const result = try a.arrange(gpa, try testView(), MeshBounds{}, &all);
    try testing.expectEqual(1, result.solid_count);
    for (result.instances, [_]f32{ 0, -3, -1, 1, 2 }) |instance, z| try testing.expectEqual(z, instance.transform.translation.z);
}
