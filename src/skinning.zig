//! Bends meshes with joints, as for characters.

const std = @import("std");
const math = @import("math.zig");
const Vec3 = math.Vec3;
const Mat4 = math.Mat4;
const Vertex = @import("scene.zig").Vertex;

/// What moves a vertex: up to four joints and the share of each. Shares should add up to 1.
pub const Influence = extern struct {
    joints: [4]u16 = @splat(0),
    weights: [4]f32 = .{ 1, 0, 0, 0 },
};

/// Joints that move a mesh together. Borrows its slices.
pub const Skin = struct {
    /// Which node of the model each joint is.
    joints: []const u32,
    /// For each joint, the inverse of where it was when the mesh was made.
    inverse_bind: []const Mat4,

    /// How each joint moves the mesh, given where all nodes are now.
    pub fn matrices(s: Skin, nodes: []const Mat4, out: []Mat4) void {
        for (out, s.joints, s.inverse_bind) |*o, node, inverse| o.* = nodes[node].mul(inverse);
    }
};

/// Fills `out` with `rest` moved by the joints. Every joint index must be less than `joints.len`.
pub fn deform(rest: []const Vertex, influences: []const Influence, joints: []const Mat4, out: []Vertex) void {
    const Flat = @Vector(16, f32);
    for (rest, influences, out) |v, influence, *o| {
        var sum: Flat = @splat(0);
        for (influence.joints, influence.weights) |j, w| {
            if (w == 0) continue;
            sum += @as(Flat, math.sameBytes([16]f32, joints[j])) * @as(Flat, @splat(w));
        }
        const m: Mat4 = math.sameBytes(Mat4, @as([16]f32, sum));
        o.* = v;
        o.position = m.transformPoint(v.position);
        o.normal = m.transformDirection(v.normal).normalize();
    }
}

/// Where a skinned mesh can be in any pose: a sphere around the vertices that each joint moves, at rest.
pub const Reach = struct {
    spheres: []const Sphere,

    /// The caller owns the spheres.
    pub fn init(gpa: std.mem.Allocator, rest: []const Vertex, influences: []const Influence, joint_count: usize) std.mem.Allocator.Error!Reach {
        const boxes = try gpa.alloc(Aabb, joint_count);
        defer gpa.free(boxes);
        @memset(boxes, .empty);
        for (rest, influences) |v, influence| for (influence.joints, influence.weights) |j, w| {
            if (w != 0) boxes[j] = boxes[j].including(v.position);
        };
        const spheres = try gpa.alloc(Sphere, joint_count);
        for (spheres, boxes) |*s, box| s.* = .{ .center = if (box.isEmpty()) .zero else box.center(), .radius = if (box.isEmpty()) -1 else box.halfSize().length() };
        return .{ .spheres = spheres };
    }

    /// Contains the mesh when its joints are at `joints`, and its vertices moved at most `extra`
    /// before that.
    pub fn bounds(r: Reach, joints: []const Mat4, extra: f32) Sphere {
        var box: Aabb = .empty;
        for (r.spheres, joints) |s, m| {
            if (s.radius < 0) continue;
            const stretch = @sqrt(sizeSquared(m.cols[0]) + sizeSquared(m.cols[1]) + sizeSquared(m.cols[2]));
            box = box.merge(.fromCenter(m.transformPoint(s.center), .splat((s.radius + extra) * stretch)));
        }
        return if (box.isEmpty()) .{ .center = .zero, .radius = 0 } else .{ .center = box.center(), .radius = box.halfSize().length() };
    }
};

fn sizeSquared(v: math.Vec4) f32 {
    return v.xyz().dot(v.xyz());
}

const Sphere = @import("geometry.zig").Sphere;
const Aabb = @import("geometry.zig").Aabb;

const testing = std.testing;

test "bounds contain a mesh in every pose" {
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(4);
    const random = prng.random();
    var rest: [100]Vertex = undefined;
    var influences: [100]Influence = undefined;
    for (&rest, &influences) |*v, *i| {
        v.* = .{ .position = .init(random.float(f32), random.float(f32) * 3, random.float(f32)), .normal = .init(0, 0, 1) };
        const share = random.float(f32);
        i.* = .{ .joints = .{ random.uintLessThan(u16, 3), random.uintLessThan(u16, 3), 0, 0 }, .weights = .{ share, 1 - share, 0, 0 } };
    }
    // The last joint moves nothing.
    const reach: Reach = try .init(gpa, &rest, &influences, 4);
    defer gpa.free(reach.spheres);
    for (0..50) |_| {
        var joints: [4]Mat4 = undefined;
        for (&joints) |*j| j.* = (@import("scene.zig").Transform{
            .translation = .init(random.float(f32) * 5, random.float(f32), 0),
            .rotation = .fromAxisAngle(.init(random.float(f32), 1, 0), random.float(f32) * 6),
            .scale = .init(random.float(f32) * 2, 1, 1),
        }).matrix();
        joints[3] = (@import("scene.zig").Transform{ .translation = .splat(1000) }).matrix();
        var out: [100]Vertex = undefined;
        deform(&rest, &influences, &joints, &out);
        const bounds = reach.bounds(&joints, 0);
        try testing.expect(bounds.radius < 20);
        for (out) |v| try testing.expect(v.position.distance(bounds.center) <= bounds.radius * 1.0001);
    }
}

test "vertices follow their joints, and blend between them" {
    const rest = [_]Vertex{
        .{ .position = .init(0, 0, 0), .normal = .init(1, 0, 0), .uv = .{ 0.5, 0.25 } },
        .{ .position = .init(0, 2, 0), .normal = .init(1, 0, 0) },
        .{ .position = .init(0, 1, 0), .normal = .init(1, 0, 0) },
    };
    const influences = [_]Influence{
        .{},
        .{ .joints = .{ 1, 0, 0, 0 } },
        .{ .joints = .{ 0, 1, 0, 0 }, .weights = .{ 0.5, 0.5, 0, 0 } },
    };
    // The second joint is an elbow at height 1, which bends by a quarter turn.
    const skin: Skin = .{ .joints = &.{ 0, 1 }, .inverse_bind = &.{ .identity, elbowMatrix(-1, 0) } };
    const nodes = [_]Mat4{ .identity, elbowMatrix(1, std.math.pi / 2.0) };
    var joints: [2]Mat4 = undefined;
    skin.matrices(&nodes, &joints);
    var out: [3]Vertex = undefined;
    deform(&rest, &influences, &joints, &out);
    try testing.expectEqual(rest[0], out[0]);
    try testing.expect(out[1].position.distance(.init(-1, 1, 0)) < 1e-6);
    try testing.expect(out[1].normal.distance(.init(0, 1, 0)) < 1e-6);
    try testing.expect(out[2].position.distance(.init(0, 1, 0)) < 1e-6);
    try testing.expect(out[2].normal.distance(Vec3.init(1, 1, 0).normalize()) < 1e-6);
}

fn elbowMatrix(height: f32, angle: f32) Mat4 {
    const t: @import("scene.zig").Transform = .{ .translation = .init(0, height, 0), .rotation = .fromAxisAngle(.init(0, 0, 1), angle) };
    return t.matrix();
}
