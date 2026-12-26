//! What bodies are made of.

const std = @import("std");
const math = @import("../math.zig");
const Vec3 = math.Vec3;
const Quat = math.Quat;
const Aabb = @import("../geometry.zig").Aabb;
const Mat3 = @import("Mat3.zig");
const Hull = @import("Hull.zig");
const Surface = @import("Surface.zig");

/// Where a body is.
pub const Pose = struct {
    position: Vec3 = .zero,
    rotation: Quat = .identity,

    pub fn apply(p: Pose, v: Vec3) Vec3 {
        return p.rotation.rotate(v).add(p.position);
    }

    /// The point `v` as seen from the body.
    pub fn toLocal(p: Pose, v: Vec3) Vec3 {
        return p.rotation.conjugate().rotate(v.sub(p.position));
    }

    /// Where something is that is at `child` as seen from here.
    pub fn mul(p: Pose, child: Pose) Pose {
        return .{ .position = p.apply(child.position), .rotation = p.rotation.mul(child.rotation).normalize() };
    }

    pub fn matrix(p: Pose) math.Mat4 {
        return (@import("../scene.zig").Transform{ .translation = p.position, .rotation = p.rotation }).matrix();
    }

    pub fn inverse(p: Pose) Pose {
        const back = p.rotation.conjugate();
        return .{ .position = back.rotate(p.position).negate(), .rotation = back };
    }
};

pub const Mass = struct {
    mass: f32,
    /// How hard it is to turn about each axis.
    inertia: Mat3,
};

/// The origin is the centre of mass.
pub const Shape = union(enum) {
    sphere: struct { radius: f32 },
    /// Half of the size along each axis.
    box: Vec3,
    /// A cylinder along Y with round ends. `half_height` is from the centre to where they start.
    capsule: struct { radius: f32, half_height: f32 },
    /// Borrowed, and may be shared by many bodies.
    hull: *const Hull,
    /// Borrowed. Not for free bodies, as it has no inside.
    surface: *const Surface,

    pub fn validate(s: Shape) error{InvalidShape}!void {
        const ok = switch (s) {
            .sphere => |v| usable(v.radius),
            .box => |h| usable(h.x) and usable(h.y) and usable(h.z),
            .capsule => |v| usable(v.radius) and usable(v.half_height),
            .hull, .surface => true,
        };
        if (!ok) return error.InvalidShape;
    }

    fn usable(size: f32) bool {
        return size > 0 and size < 1e6;
    }

    pub fn bounds(s: Shape, pose: Pose) Aabb {
        if (s == .surface) {
            const tree = s.surface.tree.bvh;
            return if (tree.nodes.len == 0) .empty else tree.nodes[0].box.transform(pose.matrix());
        }
        if (s == .hull) {
            const r = Mat3.fromQuat(pose.rotation);
            var box: Aabb = .empty;
            for (s.hull.polytope.vertices) |v| box = box.including(r.apply(v).add(pose.position));
            return box;
        }
        const half: Vec3 = switch (s) {
            .sphere => |v| .splat(v.radius),
            .box => |h| blk: {
                const r = Mat3.fromQuat(pose.rotation).cols;
                break :blk absolute(r[0]).scale(h.x).add(absolute(r[1]).scale(h.y)).add(absolute(r[2]).scale(h.z));
            },
            .capsule => |v| absolute(pose.rotation.rotate(.init(0, v.half_height, 0))).add(.splat(v.radius)),
            .hull, .surface => unreachable,
        };
        return .fromCenter(pose.position, half);
    }

    fn absolute(v: Vec3) Vec3 {
        return .init(@abs(v.x), @abs(v.y), @abs(v.z));
    }

    /// Not for surfaces. `density` is in kilograms per cubic metre.
    pub fn mass(s: Shape, density: f32) Mass {
        const pi = std.math.pi;
        switch (s) {
            .sphere => |v| {
                const m = density * 4.0 / 3.0 * pi * v.radius * v.radius * v.radius;
                return .{ .mass = m, .inertia = .diagonal(.splat(0.4 * m * v.radius * v.radius)) };
            },
            .box => |h| {
                const m = density * 8 * h.x * h.y * h.z;
                const xx, const yy, const zz = .{ h.x * h.x, h.y * h.y, h.z * h.z };
                return .{ .mass = m, .inertia = .diagonal(Vec3.init(yy + zz, xx + zz, xx + yy).scale(m / 3)) };
            },
            .capsule => |v| {
                const r = v.radius;
                const h = v.half_height;
                const cylinder = density * pi * r * r * 2 * h;
                const ball = density * 4.0 / 3.0 * pi * r * r * r;
                // Each half ball's centre of mass is 3/8 of the radius beyond the end.
                const side = cylinder * (r * r / 4 + h * h / 3) + ball * (0.4 * r * r + h * h + 0.75 * h * r);
                return .{ .mass = cylinder + ball, .inertia = .diagonal(.init(side, (cylinder / 2 + 0.4 * ball) * r * r, side)) };
            },
            .hull => |v| return .{ .mass = density * v.volume, .inertia = v.inertia.scale(density) },
            .surface => unreachable,
        }
    }
};

const testing = std.testing;

/// Adds up many small cubes.
fn expectMass(shape: Shape, comptime inside: fn (Vec3) bool, size: f32) !void {
    const n = 48;
    const step = 2 * size / n;
    var total: f64 = 0;
    var turning: [3]f64 = @splat(0);
    for (0..n * n * n) |i| {
        const cell: Vec3 = .init(@floatFromInt(i % n), @floatFromInt(i / n % n), @floatFromInt(i / n / n));
        const p = cell.add(.splat(0.5)).scale(step).sub(.splat(size));
        if (!inside(p)) continue;
        total += 1;
        turning[0] += p.y * p.y + p.z * p.z;
        turning[1] += p.x * p.x + p.z * p.z;
    }
    const m = shape.mass(2);
    const each = 2 * step * step * step;
    try testing.expectApproxEqRel(m.mass, @as(f32, @floatCast(total * each)), 0.02);
    try testing.expectApproxEqRel(m.inertia.cols[0].x, @as(f32, @floatCast(turning[0] * each)), 0.03);
    try testing.expectApproxEqRel(m.inertia.cols[1].y, @as(f32, @floatCast(turning[1] * each)), 0.03);
}

test "masses match adding up small cubes" {
    const inside = struct {
        fn capsule(p: Vec3) bool {
            const end = std.math.clamp(p.y, -0.6, 0.6);
            return p.distance(.init(0, end, 0)) < 0.4;
        }
        fn box(p: Vec3) bool {
            return @abs(p.x) < 0.25 and @abs(p.y) < 1 and @abs(p.z) < 0.5;
        }
        fn sphere(p: Vec3) bool {
            return p.length() < 1;
        }
    };
    try expectMass(.{ .capsule = .{ .radius = 0.4, .half_height = 0.6 } }, inside.capsule, 1);
    try expectMass(.{ .box = .init(0.25, 1, 0.5) }, inside.box, 1);
    try expectMass(.{ .sphere = .{ .radius = 1 } }, inside.sphere, 1);
}

test "boxes around turned shapes" {
    const pose: Pose = .{ .position = .init(1, 0, 0), .rotation = .fromAxisAngle(.init(0, 0, 1), std.math.pi / 2.0) };
    const b = (Shape{ .box = .init(1, 2, 3) }).bounds(pose);
    try testing.expect(b.min.distance(.init(-1, -1, -3)) < 1e-5 and b.max.distance(.init(3, 1, 3)) < 1e-5);
    const c = (Shape{ .capsule = .{ .radius = 1, .half_height = 2 } }).bounds(pose);
    try testing.expect(c.max.distance(.init(4, 1, 1)) < 1e-5);
}

test "poses" {
    const a: Pose = .{ .position = .init(1, 2, 3), .rotation = .fromAxisAngle(.init(1, 1, 0), 1) };
    const v: Vec3 = .init(4, 5, 6);
    try testing.expect(a.toLocal(a.apply(v)).distance(v) < 1e-5);
    try testing.expect(a.mul(a.inverse()).apply(v).distance(v) < 1e-5);
}
