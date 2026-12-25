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
            sum += @as(Flat, @as([16]f32, @bitCast(joints[j]))) * @as(Flat, @splat(w));
        }
        const m: Mat4 = @bitCast(@as([16]f32, sum));
        o.* = v;
        o.position = m.transformPoint(v.position);
        o.normal = m.transformDirection(v.normal).normalize();
    }
}

const testing = std.testing;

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
