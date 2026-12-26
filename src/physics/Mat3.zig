//! A 3 by 3 matrix, for how hard bodies are to turn about each axis.

const std = @import("std");
const math = @import("../math.zig");
const Vec3 = math.Vec3;
const Quat = math.Quat;

const Mat3 = @This();

cols: [3]Vec3,

pub const zero: Mat3 = .{ .cols = @splat(.zero) };

pub fn diagonal(d: Vec3) Mat3 {
    return .{ .cols = .{ .init(d.x, 0, 0), .init(0, d.y, 0), .init(0, 0, d.z) } };
}

pub fn fromQuat(q: Quat) Mat3 {
    return .{ .cols = .{ q.rotate(.init(1, 0, 0)), q.rotate(.init(0, 1, 0)), q.rotate(.init(0, 0, 1)) } };
}

/// The matrix that gives the cross product of `v` with what it is applied to.
pub fn cross(v: Vec3) Mat3 {
    return .{ .cols = .{ .init(0, v.z, -v.y), .init(-v.z, 0, v.x), .init(v.y, -v.x, 0) } };
}

pub fn apply(m: Mat3, v: Vec3) Vec3 {
    return m.cols[0].scale(v.x).add(m.cols[1].scale(v.y)).add(m.cols[2].scale(v.z));
}

pub fn mul(a: Mat3, b: Mat3) Mat3 {
    return .{ .cols = .{ a.apply(b.cols[0]), a.apply(b.cols[1]), a.apply(b.cols[2]) } };
}

pub fn add(a: Mat3, b: Mat3) Mat3 {
    return .{ .cols = .{ a.cols[0].add(b.cols[0]), a.cols[1].add(b.cols[1]), a.cols[2].add(b.cols[2]) } };
}

pub fn scale(m: Mat3, s: f32) Mat3 {
    return .{ .cols = .{ m.cols[0].scale(s), m.cols[1].scale(s), m.cols[2].scale(s) } };
}

pub fn transpose(m: Mat3) Mat3 {
    const a, const b, const c = m.cols;
    return .{ .cols = .{ .init(a.x, b.x, c.x), .init(a.y, b.y, c.y), .init(a.z, b.z, c.z) } };
}

/// Null if the matrix flattens space.
pub fn inverse(m: Mat3) ?Mat3 {
    const a, const b, const c = m.cols;
    const x = b.cross(c);
    const det = a.dot(x);
    if (det == 0 or !std.math.isFinite(1 / det)) return null;
    return (Mat3{ .cols = .{ x, c.cross(a), a.cross(b) } }).transpose().scale(1 / det);
}

/// What `m` does, as seen after turning by `q`.
pub fn turned(m: Mat3, q: Quat) Mat3 {
    const r = fromQuat(q);
    return r.mul(m).mul(r.transpose());
}

test "inverse and turning" {
    const testing = std.testing;
    const m: Mat3 = .{ .cols = .{ .init(2, 1, 0), .init(0, 3, 1), .init(1, 0, 4) } };
    const v: Vec3 = .init(1, -2, 3);
    try testing.expect(m.inverse().?.apply(m.apply(v)).distance(v) < 1e-5);
    try testing.expectEqual(null, diagonal(.init(1, 0, 1)).inverse());
    const quarter: Quat = .fromAxisAngle(.init(0, 0, 1), std.math.pi / 2.0);
    try testing.expect(diagonal(.init(1, 2, 3)).turned(quarter).apply(.one).distance(.init(2, 1, 3)) < 1e-5);
    try testing.expectEqual(v.cross(.init(4, 5, 6)), cross(v).apply(.init(4, 5, 6)));
}
