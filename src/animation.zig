//! Values that change over time.

const std = @import("std");
const math = @import("math.zig");
const Vec3 = math.Vec3;
const Quat = math.Quat;

pub const Interpolation = enum {
    /// Keeps each value until the next time.
    step,
    /// In a straight line, or at constant speed for rotations.
    linear,
    /// Along a smooth curve. Each time has three values: how fast it changes on arrival, the value
    /// itself, and how fast it changes when leaving.
    cubic,
};

/// A value given at certain times. `T` is `f32`, `Vec3` or `Quat`. Borrows its slices.
pub fn Track(comptime T: type) type {
    return struct {
        const Self = @This();

        /// In seconds, rising.
        times: []const f32,
        /// One for each time, or three if `cubic`.
        values: []const T,
        interpolation: Interpolation = .linear,

        pub fn validate(t: Self) error{InvalidAnimation}!void {
            const per_time: usize = if (t.interpolation == .cubic) 3 else 1;
            if (t.times.len == 0 or t.values.len != t.times.len * per_time) return error.InvalidAnimation;
            if (!std.math.isFinite(t.times[t.times.len - 1]) or !std.math.isFinite(t.times[0])) return error.InvalidAnimation;
            for (t.times[0 .. t.times.len - 1], t.times[1..]) |a, b| if (!(a <= b)) return error.InvalidAnimation;
        }

        pub fn end(t: Self) f32 {
            return t.times[t.times.len - 1];
        }

        /// The track must be valid.
        pub fn sample(t: Self, time: f32) T {
            const after = std.sort.upperBound(f32, t.times, time, order);
            if (after == 0) return t.valueAt(0);
            const i = after - 1;
            if (after == t.times.len or t.interpolation == .step) return t.valueAt(i);
            const length = t.times[after] - t.times[i];
            const x = (time - t.times[i]) / length;
            if (t.interpolation == .linear) return mix(t.values[i], t.values[after], x);
            const x2 = x * x;
            const x3 = x2 * x;
            return curve(.{ t.values[i * 3 + 1], t.values[i * 3 + 2], t.values[after * 3 + 1], t.values[after * 3] }, .{
                2 * x3 - 3 * x2 + 1,
                (x3 - 2 * x2 + x) * length,
                3 * x2 - 2 * x3,
                (x3 - x2) * length,
            });
        }

        fn valueAt(t: Self, i: usize) T {
            return if (t.interpolation == .cubic) t.values[i * 3 + 1] else t.values[i];
        }

        fn order(time: f32, item: f32) std.math.Order {
            return std.math.order(time, item);
        }

        fn mix(a: T, b: T, x: f32) T {
            return switch (T) {
                f32 => std.math.lerp(a, b, x),
                Quat => a.slerp(b, x),
                else => a.lerp(b, x),
            };
        }

        fn curve(values: [4]T, weights: [4]f32) T {
            const n = @divExact(@sizeOf(T), 4);
            var sum: @Vector(n, f32) = @splat(0);
            for (values, weights) |v, w| sum += @as(@Vector(n, f32), @as([n]f32, @bitCast(v))) * @as(@Vector(n, f32), @splat(w));
            const out: T = @bitCast(@as([n]f32, sum));
            return if (T == Quat) out.normalize() else out;
        }
    };
}

const testing = std.testing;

test "steps, lines and curves pass through their values" {
    const times = [_]f32{ 1, 2, 4 };
    const linear: Track(f32) = .{ .times = &times, .values = &.{ 10, 20, 0 } };
    try linear.validate();
    for ([_][2]f32{ .{ 0, 10 }, .{ 1, 10 }, .{ 1.5, 15 }, .{ 2, 20 }, .{ 3, 10 }, .{ 4, 0 }, .{ 9, 0 } }) |case| {
        try testing.expectEqual(case[1], linear.sample(case[0]));
    }
    var step = linear;
    step.interpolation = .step;
    try testing.expectEqual(10, step.sample(1.99));
    try testing.expectEqual(20, step.sample(2));

    // With the slope of a straight line at both ends, the curve is that line.
    const cubic: Track(Vec3) = .{ .times = &.{ 0, 2 }, .interpolation = .cubic, .values = &.{ .zero, .zero, .init(3, 0, 0), .init(3, 0, 0), .init(6, 0, 0), .zero } };
    try cubic.validate();
    try testing.expectApproxEqAbs(1.5, cubic.sample(0.5).x, 1e-6);
    try testing.expectEqual(6, cubic.sample(2).x);
}

test "rotations turn at constant speed" {
    const y: Vec3 = .init(0, 1, 0);
    const track: Track(Quat) = .{ .times = &.{ 0, 1 }, .values = &.{ .identity, .fromAxisAngle(y, 2) } };
    const quarter = track.sample(0.25).rotate(.init(1, 0, 0));
    try testing.expect(quarter.distance(Quat.fromAxisAngle(y, 0.5).rotate(.init(1, 0, 0))) < 1e-6);
}

test "unusable tracks are refused" {
    const bad = [_]Track(f32){
        .{ .times = &.{}, .values = &.{} },
        .{ .times = &.{ 0, 1 }, .values = &.{0} },
        .{ .times = &.{ 1, 0 }, .values = &.{ 0, 0 } },
        .{ .times = &.{ 0, std.math.nan(f32), 1 }, .values = &.{ 0, 0, 0 } },
        .{ .times = &.{0}, .values = &.{0}, .interpolation = .cubic },
    };
    for (bad) |t| try testing.expectError(error.InvalidAnimation, t.validate());
}
