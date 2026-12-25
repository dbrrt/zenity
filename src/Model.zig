//! What a model file holds: meshes with their materials, placed in a tree of named nodes. Owns all
//! of its memory.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("math.zig");
const Vec3 = math.Vec3;
const Mat4 = math.Mat4;
const scene = @import("scene.zig");
const Mesh = scene.Mesh;
const Material = scene.Material;
const Transform = scene.Transform;
const Texture = @import("Texture.zig");
const Graph = @import("Graph.zig");
const geometry = @import("geometry.zig");
const animation = @import("animation.zig");
const skinning = @import("skinning.zig");
const morphing = @import("morphing.zig");

const Model = @This();

arena: std.heap.ArenaAllocator.State,
meshes: []const Mesh = &.{},
materials: []const Material = &.{},
textures: []const *const Texture = &.{},
/// Parents come before their children.
nodes: []const Node = &.{},
parts: []const Part = &.{},
cameras: []const Camera = &.{},
lights: []const Light = &.{},
/// Targets are indices into `nodes`.
clips: []const animation.Clip = &.{},
skins: []const skinning.Skin = &.{},

pub const Node = struct {
    name: []const u8 = "",
    /// Index of an earlier node.
    parent: ?u32 = null,
    /// Relative to the parent.
    transform: Transform = .{},
    /// How much of each morph target its meshes show at rest.
    weights: []const f32 = &.{},
};

pub const Part = struct {
    /// Index of the node that places it.
    node: u32,
    /// Points into `meshes`.
    mesh: *const Mesh,
    /// Points into `materials`.
    material: ?*const Material = null,
    color: Vec3 = .one,
    /// Index into `skins`, for meshes that bend. Only an `Actor` shows
    /// these and morph targets.
    skin: ?u32 = null,
    /// What moves each vertex, if there is a skin.
    influences: []const skinning.Influence = &.{},
    /// Morph targets, as many as the node has weights.
    shapes: []const morphing.Shape = &.{},

    /// Whether the mesh changes shape.
    pub fn deforms(p: Part) bool {
        return p.skin != null or p.shapes.len > 0;
    }
};

/// Looks along -Z of its node, with +Y up.
pub const Camera = struct {
    node: u32,
    /// Its position, target and direction upwards are not used.
    lens: scene.Camera,

    /// `world` is the matrix of its node.
    pub fn place(c: Camera, world: Mat4) scene.Camera {
        var out = c.lens;
        out.position = world.cols[3].xyz();
        out.target = out.position.add(world.transformDirection(.init(0, 0, -1)).normalize());
        out.up = world.transformDirection(.init(0, 1, 0));
        return out;
    }
};

/// Shines from its node, along -Z if it has a direction.
pub const Light = struct {
    node: u32,
    color: Vec3 = .one,
    kind: Kind,

    pub const Kind = union(enum) {
        directional,
        point: struct { range: f32 = std.math.inf(f32) },
        spot: struct { range: f32 = std.math.inf(f32), inner_angle: f32 = 0, outer_angle: f32 = std.math.pi / 4.0 },
    };

    /// `world` is the matrix of its node.
    pub fn place(l: Light, world: Mat4) union(enum) { directional: scene.DirectionalLight, point: scene.PointLight } {
        const direction = world.transformDirection(.init(0, 0, -1)).normalize();
        const position = world.cols[3].xyz();
        return switch (l.kind) {
            .directional => .{ .directional = .{ .direction = direction, .color = l.color } },
            .point => |p| .{ .point = .{ .position = position, .color = l.color, .range = p.range } },
            .spot => |s| .{ .point = .{ .position = position, .color = l.color, .range = s.range, .cone = .{
                .direction = direction,
                .inner_angle = s.inner_angle,
                .outer_angle = s.outer_angle,
            } } },
        };
    }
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

/// A model with a node for each instance. Copies the meshes and materials, but borrows their
/// vertices, triangles and textures.
pub fn fromInstances(gpa: Allocator, placed: []const scene.Instance) Allocator.Error!Model {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var mesh_set: std.AutoArrayHashMapUnmanaged(*const Mesh, void) = .empty;
    var material_set: std.AutoArrayHashMapUnmanaged(*const Material, void) = .empty;
    for (placed) |instance| {
        try mesh_set.put(a, instance.mesh, {});
        if (instance.material) |m| try material_set.put(a, m, {});
    }
    const meshes = try a.alloc(Mesh, mesh_set.count());
    for (meshes, mesh_set.keys()) |*to, from| to.* = from.*;
    const materials = try a.alloc(Material, material_set.count());
    for (materials, material_set.keys()) |*to, from| to.* = from.*;
    const nodes = try a.alloc(Node, placed.len);
    const parts = try a.alloc(Part, placed.len);
    for (nodes, parts, placed, 0..) |*node, *part, instance, i| {
        node.* = .{ .transform = instance.transform };
        part.* = .{
            .node = @intCast(i),
            .mesh = &meshes[mesh_set.getIndex(instance.mesh).?],
            .material = if (instance.material) |m| &materials[material_set.getIndex(m).?] else null,
            .color = instance.color,
        };
    }
    return .{ .arena = arena.state, .meshes = meshes, .materials = materials, .nodes = nodes, .parts = parts };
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

/// A model at rest, ready for a `Scene`.
pub const Placed = struct {
    instances: []scene.Instance = &.{},
    cameras: []scene.Camera = &.{},
    directional_lights: []scene.DirectionalLight = &.{},
    point_lights: []scene.PointLight = &.{},

    pub fn deinit(p: Placed, gpa: Allocator) void {
        gpa.free(p.instances);
        gpa.free(p.cameras);
        gpa.free(p.directional_lights);
        gpa.free(p.point_lights);
    }

    /// The box around all instances. Null if there are none.
    pub fn bounds(p: Placed) ?geometry.Aabb {
        var out: geometry.Aabb = .empty;
        for (p.instances) |instance| {
            const matrix = instance.transform.matrix();
            for (instance.mesh.vertices) |v| out = out.including(matrix.transformPoint(v.position));
        }
        return if (out.isEmpty()) null else out;
    }
};

/// The first clip with this name.
pub fn findClip(m: Model, name: []const u8) ?animation.Clip {
    for (m.clips) |c| if (std.mem.eql(u8, c.name, name)) return c;
    return null;
}

/// Everything in the model, moved by `transform`. The caller frees the result, which borrows the
/// model. Use `addTo` to move nodes on their own.
pub fn place(m: Model, gpa: Allocator, transform: Transform) Allocator.Error!Placed {
    var graph: Graph = .init(gpa);
    defer graph.deinit();
    const root = try graph.add(null, .{ .transform = transform });
    const ids = try m.addTo(gpa, &graph, root);
    defer gpa.free(ids);
    graph.update();

    var out: Placed = .{};
    errdefer out.deinit(gpa);
    var instances: std.ArrayList(scene.Instance) = .empty;
    defer instances.deinit(gpa);
    try graph.collect(gpa, &instances);
    out.instances = try instances.toOwnedSlice(gpa);
    out.cameras = try gpa.alloc(scene.Camera, m.cameras.len);
    for (out.cameras, m.cameras) |*to, c| to.* = c.place(graph.worldMatrix(ids[c.node]));
    var directional: std.ArrayList(scene.DirectionalLight) = .empty;
    defer directional.deinit(gpa);
    var points: std.ArrayList(scene.PointLight) = .empty;
    defer points.deinit(gpa);
    for (m.lights) |l| switch (l.place(graph.worldMatrix(ids[l.node]))) {
        .directional => |light| try directional.append(gpa, light),
        .point => |light| try points.append(gpa, light),
    };
    out.directional_lights = try directional.toOwnedSlice(gpa);
    out.point_lights = try points.toOwnedSlice(gpa);
    return out;
}

const testing = std.testing;

fn placeAll(gpa: Allocator) !void {
    const material: Material = .{};
    const m: Model = .{
        .arena = .{},
        .nodes = &.{
            .{ .name = "a", .transform = .{ .translation = .init(1, 0, 0) } },
            .{ .name = "b", .parent = 0, .transform = .{ .translation = .init(0, 2, 0), .rotation = .fromAxisAngle(.init(0, 1, 0), std.math.pi / 2.0) } },
        },
        .parts = &.{
            .{ .node = 0, .mesh = &scene.meshes.cube, .material = &material },
            .{ .node = 1, .mesh = &scene.meshes.cube },
        },
        .cameras = &.{.{ .node = 1, .lens = .{ .position = .zero } }},
        .lights = &.{ .{ .node = 1, .kind = .directional }, .{ .node = 0, .kind = .{ .spot = .{ .range = 3 } } } },
    };
    defer m.deinit(gpa);
    const placed = try m.place(gpa, .{ .scale = .splat(2) });
    defer placed.deinit(gpa);
    try testing.expectEqual(2, placed.instances.len);
    const box = placed.bounds().?;
    try testing.expect(placed.cameras[0].position.distance(.init(2, 4, 0)) < 1e-6);
    try testing.expect(placed.cameras[0].target.distance(.init(1, 4, 0)) < 1e-6);
    try testing.expect(placed.directional_lights[0].direction.distance(.init(-1, 0, 0)) < 1e-6);
    try testing.expectEqual(3, placed.point_lights[0].range);
    try testing.expect(box.min.distance(.init(1, -1, -1)) < 1e-5 and box.max.distance(.init(3, 5, 1)) < 1e-5);
}

test "placing a model frees everything when allocation fails" {
    try testing.checkAllAllocationFailures(testing.allocator, placeAll, .{});
    try testing.expectEqual(null, (Placed{}).bounds());
}
