//! Finds quickly where rays hit a mesh, and which triangles are near a place.

const std = @import("std");
const Allocator = std.mem.Allocator;
const geometry = @import("geometry.zig");
const Aabb = geometry.Aabb;
const Ray = geometry.Ray;
const Mesh = @import("scene.zig").Mesh;
const Bvh = @import("Bvh.zig");
const picking = @import("picking.zig");

const MeshTree = @This();

/// Borrowed.
mesh: Mesh,
bvh: Bvh,

/// The mesh must be valid, and stay as it is.
pub fn init(gpa: Allocator, mesh: Mesh) Allocator.Error!MeshTree {
    const boxes = try gpa.alloc(Aabb, mesh.triangles.len);
    defer gpa.free(boxes);
    for (boxes, mesh.triangles) |*b, t| {
        b.* = .empty;
        for (t) |i| b.* = b.including(mesh.vertices[i].position);
    }
    return .{ .mesh = mesh, .bvh = try .init(gpa, boxes) };
}

pub fn deinit(t: MeshTree, gpa: Allocator) void {
    t.bvh.deinit(gpa);
}

/// The nearest hit closer than `limit`, in multiples of the ray's direction.
pub fn hit(t: MeshTree, ray: Ray, limit: f32) ?picking.MeshHit {
    var search: Search = .{ .ray = ray, .mesh = t.mesh };
    _ = t.bvh.castRay(ray, limit, &search);
    return search.best;
}

const Search = struct {
    ray: Ray,
    mesh: Mesh,
    best: ?picking.MeshHit = null,

    pub fn visit(s: *Search, triangle: u32, limit: f32) f32 {
        const h = picking.hitTriangle(s.ray, s.mesh, triangle, limit) orelse return limit;
        s.best = h;
        return h.where.t;
    }
};

test "hits the same as testing every triangle" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const torus = try @import("shapes.zig").torus(gpa, .{});
    defer torus.deinit(gpa);
    const tree: MeshTree = try .init(gpa, torus);
    defer tree.deinit(gpa);
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    var hits: usize = 0;
    for (0..200) |_| {
        var numbers: [6]f32 = undefined;
        for (&numbers) |*n| n.* = random.float(f32) - 0.5;
        const ray: Ray = .{ .origin = .init(numbers[0], numbers[1] + 2, numbers[2]), .direction = .init(numbers[3], -2, numbers[4]) };
        const expected = picking.hitMesh(ray, torus, std.math.inf(f32));
        const found = tree.hit(ray, std.math.inf(f32));
        try testing.expectEqual(expected == null, found == null);
        if (expected) |e| {
            // Rays through a shared edge may name either triangle.
            try testing.expectApproxEqAbs(e.where.t, found.?.where.t, 1e-6);
            hits += 1;
        }
    }
    try testing.expect(hits > 20 and hits < 190);
}
