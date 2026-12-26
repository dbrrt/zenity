//! A copy of a model that moves on its own: it has a pose, and meshes that follow it. Many actors
//! can share one model.
//!
//! Change `pose` and `weights`, for example with `sample`, call `update`, then `collect` the instances.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("math.zig");
const Mat4 = math.Mat4;
const scene = @import("scene.zig");
const Transform = scene.Transform;
const Vertex = scene.Vertex;
const Mesh = scene.Mesh;
const Model = @import("Model.zig");
const skinning = @import("skinning.zig");
const morphing = @import("morphing.zig");

const Actor = @This();

arena: std.heap.ArenaAllocator.State,
/// Borrowed.
model: *const Model,
/// Where each node of the model is, relative to its parent.
pose: []Transform,
/// For each node, how much of each morph target its meshes show.
weights: []const []f32,
/// Where each node is relative to the actor, as of the last `update`.
nodes: []Mat4,
/// The meshes that change shape. In a browser, add each to the renderer once, and call
/// `Renderer.updateMesh` for each after `update`.
meshes: []Mesh,
/// Which part each of `meshes` is, and memory for it.
moving: []const Moving,
joints: []Mat4,

const Moving = struct { part: usize, vertices: []Vertex };

/// Starts at rest.
pub fn init(gpa: Allocator, model: *const Model) Allocator.Error!Actor {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var moving: std.ArrayList(Moving) = .empty;
    for (model.parts, 0..) |p, i| {
        if (p.deforms()) try moving.append(a, .{ .part = i, .vertices = try a.dupe(Vertex, p.mesh.vertices) });
    }
    const meshes = try a.alloc(Mesh, moving.items.len);
    for (meshes, moving.items) |*mesh, m| mesh.* = .{ .vertices = m.vertices, .triangles = model.parts[m.part].mesh.triangles };
    var most_joints: usize = 0;
    for (model.skins) |s| most_joints = @max(most_joints, s.joints.len);
    const joints = try a.alloc(Mat4, most_joints);
    const pose = try a.alloc(Transform, model.nodes.len);
    const nodes = try a.alloc(Mat4, model.nodes.len);
    const weights = try a.alloc([]f32, model.nodes.len);
    for (weights, model.nodes) |*w, n| w.* = try a.alloc(f32, n.weights.len);
    // The arena's state must be taken after the last allocation.
    var out: Actor = .{ .arena = arena.state, .model = model, .pose = pose, .weights = weights, .nodes = nodes, .meshes = meshes, .moving = moving.items, .joints = joints };
    out.rest();
    out.update();
    return out;
}

pub fn deinit(a: Actor, gpa: Allocator) void {
    a.arena.promote(gpa).deinit();
}

/// Puts every node where the model has it. Do this before sampling a clip that does not move all.
pub fn rest(a: *Actor) void {
    for (a.pose, a.weights, a.model.nodes) |*p, w, n| {
        p.* = n.transform;
        @memcpy(w, n.weights);
    }
}

/// Moves everything that the clip has tracks for. Follow with `update`.
pub fn sample(a: *Actor, clip: @import("animation.zig").Clip, time: f32) void {
    clip.sample(time, a.pose);
    clip.sampleWeights(time, a.weights);
}

/// Makes everything follow the pose. In a browser, `updateNodes` and `Renderer.poseActor` do the same
/// with less work for the CPU.
pub fn update(a: *Actor) void {
    a.updateNodes();
    for (a.moving) |m| {
        const part = a.model.parts[m.part];
        var from = part.mesh.vertices;
        if (part.shapes.len > 0) {
            morphing.deform(from, part.shapes, a.weights[part.node], m.vertices);
            from = m.vertices;
        }
        if (part.skin != null) skinning.deform(from, part.influences, a.jointsOf(part), m.vertices);
    }
}

/// Makes nodes follow the pose, but not the shapes of meshes.
pub fn updateNodes(a: *Actor) void {
    for (a.nodes, a.model.nodes, a.pose) |*to, node, pose| {
        const local = pose.matrix();
        to.* = if (node.parent) |p| a.nodes[p].mul(local) else local;
    }
}

/// How each joint of a part with a skin moves it. Valid until the next call.
pub fn jointsOf(a: *const Actor, part: Model.Part) []const Mat4 {
    const skin = a.model.skins[part.skin.?];
    const joints = a.joints[0..skin.joints.len];
    skin.matrices(a.nodes, joints);
    return joints;
}

/// Appends everything there is to draw, placed by `transform`. The instances borrow the actor.
pub fn collect(a: Actor, gpa: Allocator, transform: Transform, out: *std.ArrayList(scene.Instance)) Allocator.Error!void {
    const root = transform.matrix();
    var next: usize = 0;
    for (a.model.parts, 0..) |p, i| {
        const moves = next < a.moving.len and a.moving[next].part == i;
        const mesh = if (moves) &a.meshes[next] else p.mesh;
        next += @intFromBool(moves);
        // The joints already say where a skinned mesh is.
        const placed = if (p.skin != null) transform else Transform.fromMatrix(root.mul(a.nodes[p.node])) orelse continue;
        try out.append(gpa, .{ .mesh = mesh, .transform = placed, .material = p.material, .color = p.color });
    }
}

const testing = std.testing;
const Vec3 = math.Vec3;

fn bendArm(gpa: Allocator) !void {
    const arm: Mesh = .{
        .vertices = &.{ .{ .position = .init(0, 0, 0), .normal = .init(0, 0, 1) }, .{ .position = .init(0, 2, 0), .normal = .init(0, 0, 1) }, .{ .position = .init(1, 0, 0), .normal = .init(0, 0, 1) } },
        .triangles = &.{.{ 0, 2, 1 }},
    };
    const model: Model = .{
        .arena = .{},
        .nodes = &.{ .{}, .{ .parent = 0, .transform = .{ .translation = .init(0, 1, 0) } }, .{ .transform = .{ .translation = .init(9, 9, 9) } } },
        .skins = &.{.{ .joints = &.{ 0, 1 }, .inverse_bind = &.{ .identity, (Transform{ .translation = .init(0, -1, 0) }).matrix() } }},
        .parts = &.{
            .{ .node = 1, .mesh = &scene.meshes.cube },
            .{ .node = 2, .mesh = &arm, .skin = 0, .influences = &.{ .{}, .{ .joints = .{ 1, 0, 0, 0 } }, .{} } },
        },
    };
    const actor = blk: {
        var a: Actor = try .init(gpa, &model);
        a.pose[1].rotation = .fromAxisAngle(.init(0, 0, 1), std.math.pi / 2.0);
        a.update();
        break :blk a;
    };
    defer actor.deinit(gpa);
    // Moving one actor leaves others alone.
    const other: Actor = try .init(gpa, &model);
    defer other.deinit(gpa);
    try testing.expectEqual(arm.vertices[1].position, other.meshes[0].vertices[1].position);

    var out: std.ArrayList(scene.Instance) = .empty;
    defer out.deinit(gpa);
    try actor.collect(gpa, .{ .translation = .init(5, 0, 0) }, &out);
    try testing.expectEqual(2, out.items.len);
    try testing.expect(out.items[0].transform.translation.distance(.init(5, 1, 0)) < 1e-6);
    // The node of a skinned mesh does not place it.
    try testing.expectEqual(Vec3.init(5, 0, 0), out.items[1].transform.translation);
    try testing.expect(out.items[1].mesh.vertices[1].position.distance(.init(-1, 1, 0)) < 1e-6);
}

test "actors move their own meshes" {
    try testing.checkAllAllocationFailures(testing.allocator, bendArm, .{});
}
