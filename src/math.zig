//! Vector, matrix and quaternion maths.

const std = @import("std");

pub const Vec3 = extern struct {
    x: f32,
    y: f32,
    z: f32,

    pub const zero: Vec3 = .init(0, 0, 0);
    pub const one: Vec3 = .init(1, 1, 1);

    pub fn init(x: f32, y: f32, z: f32) Vec3 {
        return .{ .x = x, .y = y, .z = z };
    }

    pub fn add(a: Vec3, b: Vec3) Vec3 {
        return .init(a.x + b.x, a.y + b.y, a.z + b.z);
    }

    pub fn sub(a: Vec3, b: Vec3) Vec3 {
        return .init(a.x - b.x, a.y - b.y, a.z - b.z);
    }

    /// Component-wise product.
    pub fn mul(a: Vec3, b: Vec3) Vec3 {
        return .init(a.x * b.x, a.y * b.y, a.z * b.z);
    }

    pub fn scale(a: Vec3, s: f32) Vec3 {
        return .init(a.x * s, a.y * s, a.z * s);
    }

    pub fn dot(a: Vec3, b: Vec3) f32 {
        return a.x * b.x + a.y * b.y + a.z * b.z;
    }

    pub fn cross(a: Vec3, b: Vec3) Vec3 {
        return .init(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x);
    }

    pub fn maxAbs(a: Vec3) f32 {
        return @max(@abs(a.x), @abs(a.y), @abs(a.z));
    }

    /// Unit vector in the same direction, or zero if `a` is zero.
    pub fn normalize(a: Vec3) Vec3 {
        // Scaling first keeps the squares in range for very large and very small vectors.
        const m = a.maxAbs();
        if (m == 0) return zero;
        const s: Vec3 = .init(a.x / m, a.y / m, a.z / m);
        return s.scale(1 / @sqrt(s.dot(s)));
    }

    pub fn isFinite(a: Vec3) bool {
        return std.math.isFinite(a.x) and std.math.isFinite(a.y) and std.math.isFinite(a.z);
    }
};

pub const Vec4 = extern struct {
    x: f32,
    y: f32,
    z: f32,
    w: f32,

    pub fn init(x: f32, y: f32, z: f32, w: f32) Vec4 {
        return .{ .x = x, .y = y, .z = z, .w = w };
    }

    pub fn add(a: Vec4, b: Vec4) Vec4 {
        return .init(a.x + b.x, a.y + b.y, a.z + b.z, a.w + b.w);
    }

    pub fn scale(a: Vec4, s: f32) Vec4 {
        return .init(a.x * s, a.y * s, a.z * s, a.w * s);
    }

    pub fn lerp(a: Vec4, b: Vec4, t: f32) Vec4 {
        return a.scale(1 - t).add(b.scale(t));
    }

    pub fn xyz(a: Vec4) Vec3 {
        return .init(a.x, a.y, a.z);
    }
};

/// Column-major 4x4 matrix.
pub const Mat4 = extern struct {
    cols: [4]Vec4,

    pub const identity: Mat4 = .{ .cols = .{
        .init(1, 0, 0, 0),
        .init(0, 1, 0, 0),
        .init(0, 0, 1, 0),
        .init(0, 0, 0, 1),
    } };

    pub fn mulVec(m: Mat4, v: Vec4) Vec4 {
        return m.cols[0].scale(v.x)
            .add(m.cols[1].scale(v.y))
            .add(m.cols[2].scale(v.z))
            .add(m.cols[3].scale(v.w));
    }

    /// `a.mul(b)` applies `b` first.
    pub fn mul(a: Mat4, b: Mat4) Mat4 {
        var out: Mat4 = undefined;
        for (&out.cols, b.cols) |*col, bc| col.* = a.mulVec(bc);
        return out;
    }

    pub fn lookAt(eye: Vec3, target: Vec3, up: Vec3) Mat4 {
        const f = target.sub(eye).normalize();
        const s = f.cross(up.normalize()).normalize();
        const u = s.cross(f);
        return .{ .cols = .{
            .init(s.x, u.x, -f.x, 0),
            .init(s.y, u.y, -f.y, 0),
            .init(s.z, u.z, -f.z, 0),
            .init(-s.dot(eye), -u.dot(eye), f.dot(eye), 1),
        } };
    }

    /// `fov_y` is in radians. Depth maps to 0 at `near` and 1 at `far`.
    pub fn perspective(fov_y: f32, aspect: f32, near: f32, far: f32) Mat4 {
        const f = 1 / @tan(fov_y / 2);
        const r = far / (near - far);
        return .{ .cols = .{
            .init(f / aspect, 0, 0, 0),
            .init(0, f, 0, 0),
            .init(0, 0, r, -1),
            .init(0, 0, near * r, 0),
        } };
    }

    pub fn isFinite(m: Mat4) bool {
        for (m.cols) |c| if (!c.xyz().isFinite() or !std.math.isFinite(c.w)) return false;
        return true;
    }
};

/// Rotation quaternion.
pub const Quat = extern struct {
    x: f32,
    y: f32,
    z: f32,
    w: f32,

    pub const identity: Quat = .{ .x = 0, .y = 0, .z = 0, .w = 1 };

    /// Counter-clockwise rotation by `angle` radians about `axis`, seen with the axis pointing at you.
    pub fn fromAxisAngle(axis: Vec3, angle: f32) Quat {
        const v = axis.normalize().scale(@sin(angle / 2));
        return .{ .x = v.x, .y = v.y, .z = v.z, .w = @cos(angle / 2) };
    }

    /// `a.mul(b)` applies `b` first.
    pub fn mul(a: Quat, b: Quat) Quat {
        return .{
            .x = a.w * b.x + a.x * b.w + a.y * b.z - a.z * b.y,
            .y = a.w * b.y - a.x * b.z + a.y * b.w + a.z * b.x,
            .z = a.w * b.z + a.x * b.y - a.y * b.x + a.z * b.w,
            .w = a.w * b.w - a.x * b.x - a.y * b.y - a.z * b.z,
        };
    }

    pub fn lengthSquared(q: Quat) f32 {
        return q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w;
    }

    /// Rotates `v`. The quaternion does not have to be normalised, only non-zero.
    pub fn rotate(q: Quat, v: Vec3) Vec3 {
        const u: Vec3 = .init(q.x, q.y, q.z);
        const t = u.cross(v).scale(2 / q.lengthSquared());
        return v.add(t.scale(q.w)).add(u.cross(t));
    }
};

fn expectVec3(expected: Vec3, actual: Vec3) !void {
    try std.testing.expectApproxEqAbs(expected.x, actual.x, 1e-5);
    try std.testing.expectApproxEqAbs(expected.y, actual.y, 1e-5);
    try std.testing.expectApproxEqAbs(expected.z, actual.z, 1e-5);
}

test "cross product is right-handed" {
    try expectVec3(.init(0, 0, 1), Vec3.init(1, 0, 0).cross(.init(0, 1, 0)));
}

test "normalize handles zero and extreme lengths" {
    try expectVec3(.zero, Vec3.zero.normalize());
    try expectVec3(.init(0.6, 0.8, 0), Vec3.init(3e30, 4e30, 0).normalize());
    try expectVec3(.init(0.6, 0.8, 0), Vec3.init(3e-30, 4e-30, 0).normalize());
}

test "quaternion rotation and composition" {
    const half_pi = std.math.pi / 2.0;
    const about_y: Quat = .fromAxisAngle(.init(0, 1, 0), half_pi);
    const about_x: Quat = .fromAxisAngle(.init(1, 0, 0), half_pi);
    try expectVec3(.init(0, 0, -1), about_y.rotate(.init(1, 0, 0)));
    const v: Vec3 = .init(1, 2, 3);
    try expectVec3(about_x.rotate(about_y.rotate(v)), about_x.mul(about_y).rotate(v));
    const unnormalised: Quat = .{ .x = 0, .y = 5, .z = 0, .w = 5 };
    try expectVec3(about_y.rotate(v), unnormalised.rotate(v));
}

test "matrix product applies the right operand first" {
    const a: Mat4 = .lookAt(.init(1, 2, 3), .zero, .init(0, 1, 0));
    const b: Mat4 = .perspective(1, 1.5, 0.1, 10);
    const v: Vec4 = .init(0.3, -0.2, 0.5, 1);
    const both = b.mul(a).mulVec(v);
    const steps = b.mulVec(a.mulVec(v));
    try expectVec3(steps.xyz(), both.xyz());
    try std.testing.expectApproxEqAbs(steps.w, both.w, 1e-5);
}

test "lookAt puts the target on -Z" {
    const m: Mat4 = .lookAt(.init(3, 4, 0), .zero, .init(0, 1, 0));
    try expectVec3(.init(0, 0, -5), m.mulVec(.init(0, 0, 0, 1)).xyz());
}

test "perspective maps near to 0 and far to 1" {
    const m: Mat4 = .perspective(1, 1, 0.5, 20);
    const n = m.mulVec(.init(0, 0, -0.5, 1));
    const f = m.mulVec(.init(0, 0, -20, 1));
    try std.testing.expectApproxEqAbs(0, n.z / n.w, 1e-6);
    try std.testing.expectApproxEqAbs(1, f.z / f.w, 1e-6);
}
