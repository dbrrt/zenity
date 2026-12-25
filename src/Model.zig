//! What a model file holds: meshes with their materials, placed in a tree of named nodes. Owns all
//! of its memory.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Vec3 = @import("math.zig").Vec3;
const scene = @import("scene.zig");
const Mesh = scene.Mesh;
const Material = scene.Material;
const Transform = scene.Transform;
const Texture = @import("Texture.zig");
const Graph = @import("Graph.zig");
const geometry = @import("geometry.zig");

const Model = @This();

arena: std.heap.ArenaAllocator.State,
meshes: []const Mesh = &.{},
materials: []const Material = &.{},
textures: []const *const Texture = &.{},
/// Parents come before their children.
nodes: []const Node = &.{},
parts: []const Part = &.{},

pub const Node = struct {
    name: []const u8 = "",
    /// Index of an earlier node.
    parent: ?u32 = null,
    /// Relative to the parent.
    transform: Transform = .{},
};

pub const Part = struct {
    /// Index of the node that places it.
    node: u32,
    /// Points into `meshes`.
    mesh: *const Mesh,
    /// Points into `materials`.
    material: ?*const Material = null,
    color: Vec3 = .one,
};

pub const ReadError = error{
    /// The file is damaged, or not of the expected kind.
    InvalidModel,
    /// The file is valid but needs a feature that is not implemented.
    UnsupportedModel,
} || Allocator.Error;

pub fn deinit(m: Model, gpa: Allocator) void {
    m.arena.promote(gpa).deinit();
}

/// Adds the nodes to a graph below `parent`, or at the top level, with extra nodes for the parts.
/// The graph borrows the model. Returns the ids of `nodes`, which the caller frees.
pub fn addTo(m: Model, gpa: Allocator, graph: *Graph, parent: ?Graph.Id) Allocator.Error![]Graph.Id {
    const ids = try gpa.alloc(Graph.Id, m.nodes.len);
    errdefer gpa.free(ids);
    var added: usize = 0;
    // Children go with their parents.
    errdefer for (ids[0..added]) |id| graph.remove(id);
    for (m.nodes, ids) |node, *id| {
        id.* = try graph.add(if (node.parent) |p| ids[p] else parent, .{ .name = node.name, .transform = node.transform });
        added += 1;
    }
    for (m.parts) |p| _ = try graph.add(ids[p.node], .{ .mesh = p.mesh, .material = p.material, .color = p.color });
    return ids;
}

/// Everything in the model, placed by `transform`. The caller frees the result, which borrows the
/// model. Use `addTo` to move nodes on their own.
pub fn instances(m: Model, gpa: Allocator, transform: Transform) Allocator.Error![]scene.Instance {
    var graph: Graph = .init(gpa);
    defer graph.deinit();
    const root = try graph.add(null, .{ .transform = transform });
    gpa.free(try m.addTo(gpa, &graph, root));
    graph.update();
    var out: std.ArrayList(scene.Instance) = .empty;
    errdefer out.deinit(gpa);
    try graph.collect(gpa, &out);
    return out.toOwnedSlice(gpa);
}

/// The box around everything that `instances` returned. Null if that is nothing.
pub fn bounds(placed: []const scene.Instance) ?geometry.Aabb {
    var out: ?geometry.Aabb = null;
    for (placed) |instance| {
        const matrix = instance.transform.matrix();
        for (instance.mesh.vertices) |v| {
            const p = matrix.transformPoint(v.position);
            out = if (out) |b| .{ .min = b.min.min(p), .max = b.max.max(p) } else .{ .min = p, .max = p };
        }
    }
    return out;
}

const testing = std.testing;

fn placeAll(gpa: Allocator) !void {
    const material: Material = .{};
    const m: Model = .{
        .arena = .{},
        .nodes = &.{
            .{ .name = "a", .transform = .{ .translation = .init(1, 0, 0) } },
            .{ .name = "b", .parent = 0, .transform = .{ .translation = .init(0, 2, 0) } },
        },
        .parts = &.{
            .{ .node = 0, .mesh = &scene.meshes.cube, .material = &material },
            .{ .node = 1, .mesh = &scene.meshes.cube },
        },
    };
    defer m.deinit(gpa);
    const placed = try m.instances(gpa, .{ .scale = .splat(2) });
    defer gpa.free(placed);
    try testing.expectEqual(2, placed.len);
    const box = bounds(placed).?;
    try testing.expect(box.min.distance(.init(1, -1, -1)) < 1e-6 and box.max.distance(.init(3, 5, 1)) < 1e-6);
}

test "placing a model frees everything when allocation fails" {
    try testing.checkAllAllocationFailures(testing.allocator, placeAll, .{});
    try testing.expectEqual(null, bounds(&.{}));
}
