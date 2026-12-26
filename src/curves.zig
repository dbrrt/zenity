//! Smooth curves in space.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Vec3 = @import("math.zig").Vec3;

/// Goes smoothly through all points.
pub const Path = struct {
    /// Borrowed. At least 2, or 3 if closed.
    points: []const Vec3,
    closed: bool = false,

    /// How many parts there are between points. `at` takes values from 0 to this.
    pub fn parts(p: Path) usize {
        return if (p.closed) p.points.len else p.points.len - 1;
    }

    fn corner(p: Path, index: isize) Vec3 {
        const n: isize = @intCast(p.points.len);
        if (p.closed) return p.points[@intCast(@mod(index, n))];
        // Goes on straight beyond the ends.
        if (index < 0) return p.points[0].scale(2).sub(p.points[1]);
        if (index >= n) return p.points[p.points.len - 1].scale(2).sub(p.points[p.points.len - 2]);
        return p.points[@intCast(index)];
    }

    fn part(p: Path, t: f32) struct { Bezier, f32 } {
        const most = p.parts() - 1;
        const i: usize = @intFromFloat(std.math.clamp(@floor(t), 0, @as(f32, @floatFromInt(most))));
        const k: isize = @intCast(i);
        const a, const b, const c, const d = .{ p.corner(k - 1), p.corner(k), p.corner(k + 1), p.corner(k + 2) };
        return .{
            .{ .points = .{ b, b.add(c.sub(a).scale(1.0 / 6.0)), c.sub(d.sub(b).scale(1.0 / 6.0)), c } },
            std.math.clamp(t - @as(f32, @floatFromInt(i)), 0, 1),
        };
    }

    /// At whole numbers, this is one of the points.
    pub fn at(p: Path, t: f32) Vec3 {
        const b, const u = p.part(t);
        return b.at(u);
    }

    /// Where it goes, of length 1.
    pub fn direction(p: Path, t: f32) Vec3 {
        const b, const u = p.part(t);
        return b.direction(u);
    }

    pub fn length(p: Path) f32 {
        var sum: f32 = 0;
        for (0..p.parts()) |i| sum += p.part(@floatFromInt(i))[0].length();
        return sum;
    }

    /// Points at equal distances along the curve, from its start to its end. A closed one does not
    /// repeat its start. The caller frees them. At least 2.
    pub fn evenly(p: Path, gpa: Allocator, count: usize) Allocator.Error![]Vec3 {
        std.debug.assert(count >= 2);
        const out = try gpa.alloc(Vec3, count);
        errdefer gpa.free(out);
        const n = fineness * p.parts();
        const lengths = try gpa.alloc(f32, n + 1);
        defer gpa.free(lengths);
        lengths[0] = 0;
        var last = p.at(0);
        for (lengths[1..], 1..) |*l, i| {
            const next = p.at(@as(f32, @floatFromInt(i)) / fineness);
            l.* = lengths[i - 1] + next.distance(last);
            last = next;
        }
        const gaps: f32 = @floatFromInt(if (p.closed) count else count - 1);
        var i: usize = 0;
        for (out, 0..) |*o, k| {
            const wanted = lengths[n] * @as(f32, @floatFromInt(k)) / gaps;
            while (i + 1 < n and lengths[i + 1] < wanted) i += 1;
            const step = lengths[i + 1] - lengths[i];
            const u = if (step > 0) std.math.clamp((wanted - lengths[i]) / step, 0, 1) else 0;
            o.* = p.at((@as(f32, @floatFromInt(i)) + u) / fineness);
        }
        return out;
    }
};

const fineness = 32;

/// Starts at the first point towards the second, and arrives at the fourth from the third.
pub const Bezier = struct {
    points: [4]Vec3,

    /// From 0 to 1.
    pub fn at(b: Bezier, t: f32) Vec3 {
        const u = 1 - t;
        return b.points[0].scale(u * u * u).add(b.points[1].scale(3 * u * u * t))
            .add(b.points[2].scale(3 * u * t * t)).add(b.points[3].scale(t * t * t));
    }

    /// Where it goes, of length 1.
    pub fn direction(b: Bezier, t: f32) Vec3 {
        const u = 1 - t;
        const p = b.points;
        const d = p[1].sub(p[0]).scale(u * u).add(p[2].sub(p[1]).scale(2 * u * t)).add(p[3].sub(p[2]).scale(t * t));
        // Points in the same place leave no direction at the ends.
        if (d.maxAbs() > 1e-6 * p[3].sub(p[0]).maxAbs()) return d.normalize();
        return b.at(@min(1, t + 0.01)).sub(b.at(@max(0, t - 0.01))).normalize();
    }

    /// The parts before and after `t`.
    pub fn split(b: Bezier, t: f32) [2]Bezier {
        const p = b.points;
        const ab, const bc, const cd = .{ p[0].lerp(p[1], t), p[1].lerp(p[2], t), p[2].lerp(p[3], t) };
        const abc, const bcd = .{ ab.lerp(bc, t), bc.lerp(cd, t) };
        const middle = abc.lerp(bcd, t);
        return .{ .{ .points = .{ p[0], ab, abc, middle } }, .{ .points = .{ middle, bcd, cd, p[3] } } };
    }

    pub fn length(b: Bezier) f32 {
        var sum: f32 = 0;
        var last = b.points[0];
        for (1..fineness + 1) |i| {
            const next = b.at(@as(f32, @floatFromInt(i)) / fineness);
            sum += next.distance(last);
            last = next;
        }
        return sum;
    }
};

const testing = std.testing;

test "a path goes through its points without corners" {
    const points = [_]Vec3{ .init(0, 0, 0), .init(1, 2, 0), .init(3, 1, 1), .init(2, -1, 4) };
    for ([_]bool{ false, true }) |closed| {
        const p: Path = .{ .points = &points, .closed = closed };
        for (points, 0..) |v, i| {
            const t: f32 = @floatFromInt(i);
            try testing.expect(p.at(t).distance(v) < 1e-5);
            if (i > 0 and i < p.parts()) try testing.expect(p.direction(t - 1e-4).distance(p.direction(t + 1e-4)) < 5e-3);
        }
        if (closed) {
            try testing.expect(p.at(4).distance(points[0]) < 1e-5);
            try testing.expect(p.direction(0).distance(p.direction(4)) < 1e-4);
        }
    }
}

test "even steps, also along a circle" {
    const gpa = testing.allocator;
    var points: [12]Vec3 = undefined;
    for (&points, 0..) |*p, i| {
        // Unevenly spaced.
        const a = (@as(f32, @floatFromInt(i)) + 0.3 * @as(f32, @floatFromInt(i % 2))) / 12 * std.math.tau;
        p.* = .init(@cos(a), @sin(a), 0);
    }
    const p: Path = .{ .points = &points, .closed = true };
    try testing.expectApproxEqAbs(std.math.tau, p.length(), 0.02);
    const even = try p.evenly(gpa, 50);
    defer gpa.free(even);
    for (even, 0..) |v, i| {
        try testing.expectApproxEqAbs(1, v.length(), 0.04);
        try testing.expectApproxEqAbs(p.length() / 50, v.distance(even[(i + 1) % 50]), 2e-3);
    }
    const line: Path = .{ .points = &.{ .zero, .init(4, 0, 0) } };
    const ends = try line.evenly(gpa, 5);
    defer gpa.free(ends);
    for (ends, 0..) |v, i| try testing.expect(v.distance(.init(@floatFromInt(i), 0, 0)) < 1e-4);
}

test "splitting changes nothing" {
    const b: Bezier = .{ .points = .{ .init(0, 0, 0), .init(1, 3, 0), .init(4, 3, 1), .init(5, 0, 2) } };
    const first, const second = b.split(0.3);
    for (0..11) |i| {
        const t: f32 = @as(f32, @floatFromInt(i)) / 10;
        try testing.expect(first.at(t).distance(b.at(0.3 * t)) < 1e-5);
        try testing.expect(second.at(t).distance(b.at(0.3 + 0.7 * t)) < 1e-5);
    }
    try testing.expectApproxEqAbs(b.length(), first.length() + second.length(), 5e-3);
}
