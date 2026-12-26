//! Vector, matrix and quaternion maths.

const std = @import("std");

/// The same bytes as another type of the same size. `@bitCast` no longer takes `extern` values.
pub fn sameBytes(comptime To: type, value: anytype) To {
    comptime if (@sizeOf(To) != @sizeOf(@TypeOf(value))) @compileError("sizes differ");
    return @as(*align(1) const To, @ptrCast(&value)).*;
}

pub const Vec3 = extern struct {
    x: f32,
    y: f32,
    z: f32,

    pub const zero: Vec3 = .init(0, 0, 0);
    pub const one: Vec3 = .init(1, 1, 1);

    pub fn splat(v: f32) Vec3 {
        return .init(v, v, v);
    }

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

    pub fn length(a: Vec3) f32 {
        return @sqrt(a.dot(a));
    }

    pub fn distance(a: Vec3, b: Vec3) f32 {
        return a.sub(b).length();
    }

    pub fn lerp(a: Vec3, b: Vec3, t: f32) Vec3 {
        return a.scale(1 - t).add(b.scale(t));
    }

    pub fn negate(a: Vec3) Vec3 {
        return .init(-a.x, -a.y, -a.z);
    }

    /// Component-wise minimum.
    pub fn min(a: Vec3, b: Vec3) Vec3 {
        return .init(@min(a.x, b.x), @min(a.y, b.y), @min(a.z, b.z));
    }

    /// Component-wise maximum.
    pub fn max(a: Vec3, b: Vec3) Vec3 {
        return .init(@max(a.x, b.x), @max(a.y, b.y), @max(a.z, b.z));
    }

    pub fn toArray(a: Vec3) [3]f32 {
        return .{ a.x, a.y, a.z };
    }

    pub fn fromArray(a: [3]f32) Vec3 {
        return .init(a[0], a[1], a[2]);
    }

    /// Some unit vector at right angles to `a`, which must not be zero.
    pub fn perpendicular(a: Vec3) Vec3 {
        const n = a.normalize();
        // Crossing with the axis least like `a` avoids a near-zero result.
        const axis: Vec3 = if (@abs(n.x) < 0.6) .init(1, 0, 0) else .init(0, 1, 0);
        return n.cross(axis).normalize();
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

    /// The direction that a counter-clockwise triangle faces, or zero if it has no area. Finite even
    /// for corners at the ends of what numbers can hold.
    pub fn faceNormal(a: Vec3, b: Vec3, c: Vec3) Vec3 {
        // Halved, so that the differences stay in range.
        const p = a.scale(0.5);
        return b.scale(0.5).sub(p).normalize().cross(c.scale(0.5).sub(p).normalize()).normalize();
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

    pub fn transpose(m: Mat4) Mat4 {
        const a: [4][4]f32 = sameBytes([4][4]f32, m);
        var out: [4][4]f32 = undefined;
        for (&out, 0..) |*col, i| for (col, 0..) |*v, j| {
            v.* = a[j][i];
        };
        return sameBytes(Mat4, out);
    }

    /// Null if the matrix flattens space and so cannot be undone.
    pub fn inverse(m: Mat4) ?Mat4 {
        // f64 keeps perspective matrices, whose entries differ widely in size, accurate.
        const f: [4][4]f32 = sameBytes([4][4]f32, m);
        var a: [4][4]f64 = undefined;
        for (&a, f) |*to, from| for (to, from) |*t, v| {
            t.* = v;
        };
        // 2x2 minors of the first and last pairs of columns.
        const s0 = a[0][0] * a[1][1] - a[1][0] * a[0][1];
        const s1 = a[0][0] * a[1][2] - a[1][0] * a[0][2];
        const s2 = a[0][0] * a[1][3] - a[1][0] * a[0][3];
        const s3 = a[0][1] * a[1][2] - a[1][1] * a[0][2];
        const s4 = a[0][1] * a[1][3] - a[1][1] * a[0][3];
        const s5 = a[0][2] * a[1][3] - a[1][2] * a[0][3];
        const c5 = a[2][2] * a[3][3] - a[3][2] * a[2][3];
        const c4 = a[2][1] * a[3][3] - a[3][1] * a[2][3];
        const c3 = a[2][1] * a[3][2] - a[3][1] * a[2][2];
        const c2 = a[2][0] * a[3][3] - a[3][0] * a[2][3];
        const c1 = a[2][0] * a[3][2] - a[3][0] * a[2][2];
        const c0 = a[2][0] * a[3][1] - a[3][0] * a[2][1];
        const det = s0 * c5 - s1 * c4 + s2 * c3 + s3 * c2 - s4 * c1 + s5 * c0;
        if (det == 0 or !std.math.isFinite(det)) return null;
        const adjugate = [4][4]f64{
            .{
                a[1][1] * c5 - a[1][2] * c4 + a[1][3] * c3,
                -a[0][1] * c5 + a[0][2] * c4 - a[0][3] * c3,
                a[3][1] * s5 - a[3][2] * s4 + a[3][3] * s3,
                -a[2][1] * s5 + a[2][2] * s4 - a[2][3] * s3,
            },
            .{
                -a[1][0] * c5 + a[1][2] * c2 - a[1][3] * c1,
                a[0][0] * c5 - a[0][2] * c2 + a[0][3] * c1,
                -a[3][0] * s5 + a[3][2] * s2 - a[3][3] * s1,
                a[2][0] * s5 - a[2][2] * s2 + a[2][3] * s1,
            },
            .{
                a[1][0] * c4 - a[1][1] * c2 + a[1][3] * c0,
                -a[0][0] * c4 + a[0][1] * c2 - a[0][3] * c0,
                a[3][0] * s4 - a[3][1] * s2 + a[3][3] * s0,
                -a[2][0] * s4 + a[2][1] * s2 - a[2][3] * s0,
            },
            .{
                -a[1][0] * c3 + a[1][1] * c1 - a[1][2] * c0,
                a[0][0] * c3 - a[0][1] * c1 + a[0][2] * c0,
                -a[3][0] * s3 + a[3][1] * s1 - a[3][2] * s0,
                a[2][0] * s3 - a[2][1] * s1 + a[2][2] * s0,
            },
        };
        var out: [4][4]f32 = undefined;
        for (&out, adjugate) |*to, from| for (to, from) |*t, v| {
            t.* = @floatCast(v / det);
        };
        const result: Mat4 = sameBytes(Mat4, out);
        return if (result.isFinite()) result else null;
    }

    /// Transforms a position, dividing by w.
    pub fn transformPoint(m: Mat4, p: Vec3) Vec3 {
        const v = m.mulVec(.init(p.x, p.y, p.z, 1));
        return if (v.w == 1) v.xyz() else v.xyz().scale(1 / v.w);
    }

    /// Transforms a direction, which translation does not affect.
    pub fn transformDirection(m: Mat4, d: Vec3) Vec3 {
        return m.mulVec(.init(d.x, d.y, d.z, 0)).xyz();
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

    /// Shows a box `width` by `height` around the view axis, without perspective. Depth maps to 0
    /// at `near` and 1 at `far`.
    pub fn orthographic(width: f32, height: f32, near: f32, far: f32) Mat4 {
        const r = 1 / (near - far);
        return .{ .cols = .{
            .init(2 / width, 0, 0, 0),
            .init(0, 2 / height, 0, 0),
            .init(0, 0, r, 0),
            .init(0, 0, near * r, 1),
        } };
    }

    pub fn isFinite(m: Mat4) bool {
        for (m.cols) |c| if (!c.xyz().isFinite() or !std.math.isFinite(c.w)) return false;
        return true;
    }
};

/// Transforms normals. Built from cofactors rather than an inverse, so flattened objects work.
pub const NormalMatrix = struct {
    cols: [3]Vec3,
    /// The transform turns the object inside out, which reverses its winding.
    mirrored: bool,

    pub fn init(model: Mat4) NormalMatrix {
        // One common factor keeps the products in range without changing any direction.
        const raw = [3]Vec3{ model.cols[0].xyz(), model.cols[1].xyz(), model.cols[2].xyz() };
        const largest = @max(raw[0].maxAbs(), raw[1].maxAbs(), raw[2].maxAbs());
        if (largest == 0) return .{ .cols = @splat(.zero), .mirrored = false };
        var axes: [3]Vec3 = undefined;
        for (&axes, raw) |*axis, r| axis.* = .init(r.x / largest, r.y / largest, r.z / largest);
        const x = axes[1].cross(axes[2]);
        const y = axes[2].cross(axes[0]);
        const z = axes[0].cross(axes[1]);
        const mirrored = axes[0].normalize().dot(axes[1].normalize().cross(axes[2].normalize())) < 0;
        const sign: f32 = if (mirrored) -1 else 1;
        return .{ .cols = .{ x.scale(sign), y.scale(sign), z.scale(sign) }, .mirrored = mirrored };
    }

    /// The result has length 1, or is zero if `n` is.
    pub fn apply(m: NormalMatrix, n: Vec3) Vec3 {
        return m.cols[0].scale(n.x).add(m.cols[1].scale(n.y)).add(m.cols[2].scale(n.z)).normalize();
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

    /// Rotations about X, then Y, then Z, in radians, each about the fixed axes.
    pub fn fromEuler(angles: Vec3) Quat {
        const x: Quat = .fromAxisAngle(.init(1, 0, 0), angles.x);
        const y: Quat = .fromAxisAngle(.init(0, 1, 0), angles.y);
        const z: Quat = .fromAxisAngle(.init(0, 0, 1), angles.z);
        return z.mul(y).mul(x);
    }

    /// The angles that `fromEuler` turns back into this rotation. `y` is within a quarter turn.
    pub fn toEuler(q: Quat) Vec3 {
        const n = q.normalize();
        const sin_y = std.math.clamp(2 * (n.w * n.y - n.z * n.x), -1, 1);
        if (@abs(sin_y) > 0.99999) {
            // X and Z turn about the same axis here, so give it all to X.
            const x = 2 * std.math.atan2(n.x, n.w);
            return .init(x, std.math.copysign(@as(f32, std.math.pi / 2.0), sin_y), 0);
        }
        return .init(
            std.math.atan2(2 * (n.w * n.x + n.y * n.z), 1 - 2 * (n.x * n.x + n.y * n.y)),
            std.math.asin(sin_y),
            std.math.atan2(2 * (n.w * n.z + n.x * n.y), 1 - 2 * (n.y * n.y + n.z * n.z)),
        );
    }

    /// From three axes at right angles, each of length 1, that form a right-handed set.
    pub fn fromAxes(x: Vec3, y: Vec3, z: Vec3) Quat {
        // Dividing by the largest component keeps every case accurate.
        const trace = x.x + y.y + z.z;
        const q: Quat = if (trace > 0)
            .{ .x = y.z - z.y, .y = z.x - x.z, .z = x.y - y.x, .w = 1 + trace }
        else if (x.x >= y.y and x.x >= z.z)
            .{ .x = 1 + x.x - y.y - z.z, .y = x.y + y.x, .z = x.z + z.x, .w = y.z - z.y }
        else if (y.y >= z.z)
            .{ .x = x.y + y.x, .y = 1 + y.y - x.x - z.z, .z = y.z + z.y, .w = z.x - x.z }
        else
            .{ .x = x.z + z.x, .y = y.z + z.y, .z = 1 + z.z - x.x - y.y, .w = x.y - y.x };
        return q.normalize();
    }

    /// Turns -Z towards `forward`, keeping +Y as close to `up` as possible.
    pub fn lookRotation(forward: Vec3, up: Vec3) Quat {
        const z = forward.normalize().negate();
        var x = up.normalize().cross(z);
        if (x.maxAbs() < 1e-6) x = z.perpendicular();
        x = x.normalize();
        return .fromAxes(x, z.cross(x), z);
    }

    /// The shortest rotation that turns the direction of `from` into that of `to`.
    pub fn between(from: Vec3, to: Vec3) Quat {
        const a = from.normalize();
        const b = to.normalize();
        const d = a.dot(b);
        if (d < -0.999999) return .fromAxisAngle(a.perpendicular(), std.math.pi);
        const c = a.cross(b);
        return (Quat{ .x = c.x, .y = c.y, .z = c.z, .w = 1 + d }).normalize();
    }

    pub fn normalize(q: Quat) Quat {
        const s = 1 / @sqrt(q.lengthSquared());
        return .{ .x = q.x * s, .y = q.y * s, .z = q.z * s, .w = q.w * s };
    }

    /// The opposite rotation, if `q` has length 1.
    pub fn conjugate(q: Quat) Quat {
        return .{ .x = -q.x, .y = -q.y, .z = -q.z, .w = q.w };
    }

    pub fn dot(a: Quat, b: Quat) f32 {
        return a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w;
    }

    /// Turns from `a` to `b` at constant speed, the shorter way round. Both must have length 1.
    pub fn slerp(a: Quat, b: Quat, t: f32) Quat {
        const d = a.dot(b);
        const cos = @abs(d);
        var wa = 1 - t;
        var wb = t;
        // Nearly equal rotations would divide by zero, and there a straight line is as good.
        if (cos < 0.9995) {
            const angle = std.math.acos(cos);
            const s = 1 / @sin(angle);
            wa = @sin(wa * angle) * s;
            wb = @sin(wb * angle) * s;
        }
        if (d < 0) wb = -wb;
        return (Quat{
            .x = a.x * wa + b.x * wb,
            .y = a.y * wa + b.y * wb,
            .z = a.z * wa + b.z * wb,
            .w = a.w * wa + b.w * wb,
        }).normalize();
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

test "orthographic maps the edges of its box to the edges of the view" {
    const m: Mat4 = .orthographic(8, 4, -1, 9);
    try expectVec3(.init(1, 1, 0), m.transformPoint(.init(4, 2, 1)));
    try expectVec3(.init(-1, -1, 1), m.transformPoint(.init(-4, -2, -9)));
}

fn expectMat4(expected: Mat4, actual: Mat4, tolerance: f32) !void {
    const e: [16]f32 = sameBytes([16]f32, expected);
    const a: [16]f32 = sameBytes([16]f32, actual);
    for (e, a) |x, y| try std.testing.expectApproxEqAbs(x, y, tolerance);
}

/// Equal as rotations: `q` and `-q` turn the same way.
fn expectRotation(expected: Quat, actual: Quat) !void {
    try std.testing.expectApproxEqAbs(1, @abs(expected.normalize().dot(actual.normalize())), 1e-5);
}

test "inverse undoes a matrix, and singular matrices have none" {
    const view: Mat4 = .lookAt(.init(1, 2, 3), .init(-4, 0, 1), .init(0, 1, 0));
    const both = Mat4.perspective(1, 1.5, 0.1, 100).mul(view);
    for ([_]Mat4{ .identity, view, both }) |m| {
        try expectMat4(.identity, m.inverse().?.mul(m), 1e-4);
        try expectMat4(.identity, m.mul(m.inverse().?), 1e-4);
    }
    var flat = view;
    flat.cols[1] = flat.cols[0];
    try std.testing.expectEqual(null, flat.inverse());
}

test "transpose swaps rows and columns" {
    var m: Mat4 = .identity;
    m.cols[3] = .init(1, 2, 3, 1);
    try std.testing.expectEqual(3, m.transpose().cols[2].w);
    try std.testing.expectEqual(m, m.transpose().transpose());
}

test "points are moved by translation and directions are not" {
    var m: Mat4 = .identity;
    m.cols[3] = .init(1, 2, 3, 1);
    try expectVec3(.init(2, 2, 3), m.transformPoint(.init(1, 0, 0)));
    try expectVec3(.init(1, 0, 0), m.transformDirection(.init(1, 0, 0)));
    const p: Mat4 = .perspective(1, 1, 0.5, 20);
    try std.testing.expectApproxEqAbs(1, p.transformPoint(.init(0, 0, -20)).z, 1e-6);
}

test "Euler angles survive a round trip, also at the poles" {
    const angles = [_]f32{ -3, -1.2, 0, 0.4, 2.5 };
    for (angles) |x| for (angles) |z| for ([_]f32{ -std.math.pi / 2.0, -1, 0, 0.7, std.math.pi / 2.0 }) |y| {
        const q: Quat = .fromEuler(.init(x, y, z));
        try expectRotation(q, .fromEuler(q.toEuler()));
    };
    // X is applied first.
    const q: Quat = .fromEuler(.init(std.math.pi / 2.0, 0, std.math.pi / 2.0));
    try expectVec3(.init(0, 0, 1), q.rotate(.init(0, 1, 0)));
}

test "rotation from axes covers every branch" {
    for ([_]Quat{
        .identity,
        .fromAxisAngle(.init(1, 0.1, 0), 3),
        .fromAxisAngle(.init(0.1, 1, 0), 3),
        .fromAxisAngle(.init(0, 0.1, 1), 3),
    }) |q| {
        try expectRotation(q, .fromAxes(q.rotate(.init(1, 0, 0)), q.rotate(.init(0, 1, 0)), q.rotate(.init(0, 0, 1))));
    }
}

test "look and shortest rotations point the right way" {
    const directions = [_]Vec3{ .init(1, 0, 0), .init(0, 1, 0), .init(0, -1, 0), .init(1, -2, 3), .init(0, 0, 1) };
    for (directions) |d| {
        try expectVec3(d.normalize(), Quat.lookRotation(d, .init(0, 1, 0)).rotate(.init(0, 0, -1)));
        for (directions) |from| {
            try expectVec3(d.normalize(), Quat.between(from, d).rotate(from.normalize()));
            try expectVec3(d.negate().normalize(), Quat.between(from, d.negate()).rotate(from.normalize()));
        }
    }
    const level = Quat.lookRotation(.init(1, -1, 2), .init(0, 1, 0));
    try std.testing.expectApproxEqAbs(0, level.rotate(.init(1, 0, 0)).y, 1e-6);
}

test "slerp turns evenly and takes the shorter way" {
    const axis: Vec3 = .init(1, 2, 3);
    const a: Quat = .fromAxisAngle(axis, 0.2);
    const b: Quat = .fromAxisAngle(axis, 1.8);
    const flipped: Quat = .{ .x = -b.x, .y = -b.y, .z = -b.z, .w = -b.w };
    for ([_]f32{ 0, 0.25, 0.5, 1 }) |t| {
        try expectRotation(.fromAxisAngle(axis, 0.2 + 1.6 * t), a.slerp(b, t));
        try expectRotation(.fromAxisAngle(axis, 0.2 + 1.6 * t), a.slerp(flipped, t));
    }
    try expectRotation(a, a.slerp(a, 0.5));
}

test "faces have a direction at any size" {
    const huge = std.math.floatMax(f32);
    for ([_]f32{ 1e-40, 1e-20, 1, 1e20, huge }) |size| {
        const n: Vec3 = .faceNormal(.init(-size, -size, 0), .init(size, -size, 0), .init(-size, size, 0));
        try std.testing.expect(n.distance(.init(0, 0, 1)) < 1e-6);
    }
    try std.testing.expectEqual(Vec3.zero, Vec3.faceNormal(.one, .one, .init(huge, 0, 0)));
}
