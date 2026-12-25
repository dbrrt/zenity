//! Moves values smoothly from one to another.

const std = @import("std");
const math = @import("math.zig");
const Vec3 = math.Vec3;
const Quat = math.Quat;

/// How fast a movement goes along the way. `in` starts slowly, `out` ends slowly.
pub const Easing = enum {
    linear,
    quad_in,
    quad_out,
    quad_in_out,
    cubic_in,
    cubic_out,
    cubic_in_out,
    sine_in_out,
    expo_out,
    /// Goes a little too far, and comes back.
    back_out,
    /// Swings around the end.
    elastic_out,
    /// Drops, and bounces a few times.
    bounce_out,

    /// Goes from 0 at 0 to 1 at 1.
    pub fn at(e: Easing, time: f32) f32 {
        const x = std.math.clamp(time, 0, 1);
        const y = 1 - x;
        return switch (e) {
            .linear => x,
            .quad_in => x * x,
            .quad_out => 1 - y * y,
            .quad_in_out => if (x < 0.5) 2 * x * x else 1 - 2 * y * y,
            .cubic_in => x * x * x,
            .cubic_out => 1 - y * y * y,
            .cubic_in_out => if (x < 0.5) 4 * x * x * x else 1 - 4 * y * y * y,
            .sine_in_out => 0.5 - 0.5 * @cos(x * std.math.pi),
            .expo_out => if (x == 1) 1 else 1 - std.math.exp2(-10 * x),
            .back_out => 1 - y * y * (2.70158 * y - 1.70158),
            .elastic_out => if (x == 0 or x == 1) x else 1 + std.math.exp2(-10 * x) * @sin((10 * x - 0.75) * std.math.tau / 3.0),
            .bounce_out => bounce(x),
        };
    }

    fn bounce(x: f32) f32 {
        const k = 7.5625;
        const middles = [_]f32{ 0, 1.5 / 2.75, 2.25 / 2.75, 2.625 / 2.75 };
        const ends = [_]f32{ 1.0 / 2.75, 2.0 / 2.75, 2.5 / 2.75, 1 };
        const heights = [_]f32{ 0, 0.75, 0.9375, 0.984375 };
        for (middles, ends, heights) |middle, end, height| {
            if (x < end) return k * (x - middle) * (x - middle) + height;
        }
        return 1;
    }
};

/// `T` is `f32`, `Vec3` or `Quat`.
pub fn mix(comptime T: type, a: T, b: T, share: f32) T {
    return switch (T) {
        f32 => a + (b - a) * share,
        Quat => a.slerp(b, share),
        else => a.lerp(b, share),
    };
}

/// A movement from one value to another. Call `advance` each frame and use `value`.
pub fn Tween(comptime T: type) type {
    return struct {
        const Self = @This();

        from: T,
        to: T,
        /// In seconds, for one way.
        duration: f32,
        easing: Easing = .quad_in_out,
        /// Seconds to wait before starting.
        delay: f32 = 0,
        /// How many times to go. Null for ever.
        repeats: ?u32 = 1,
        /// Goes back every second time, instead of starting over.
        alternate: bool = false,
        time: f32 = 0,

        pub fn advance(t: *Self, seconds: f32) void {
            t.time += seconds;
        }

        pub fn finished(t: Self) bool {
            const repeats = t.repeats orelse return false;
            return t.time >= t.delay + t.duration * @as(f32, @floatFromInt(repeats));
        }

        pub fn value(t: Self) T {
            const time = t.time - t.delay;
            if (time <= 0 and !t.finished()) return t.from;
            var share: f32 = 1;
            var round: f32 = 0;
            if (t.finished()) {
                round = @as(f32, @floatFromInt(t.repeats.?)) - 1;
            } else {
                round = @floor(time / t.duration);
                share = time / t.duration - round;
            }
            if (t.alternate and @mod(round, 2) == 1) share = 1 - share;
            return mix(T, t.from, t.to, t.easing.at(share));
        }
    };
}

/// Moves `current` towards `goal`, covering half of the distance every `half_life` seconds. The
/// frame rate makes no difference.
pub fn follow(comptime T: type, current: T, goal: T, half_life: f32, seconds: f32) T {
    if (half_life <= 0) return goal;
    return mix(T, current, goal, 1 - std.math.exp2(-seconds / half_life));
}

const testing = std.testing;

test "every curve goes from 0 to 1 without jumps" {
    for (std.enums.values(Easing)) |e| {
        try testing.expectApproxEqAbs(0, e.at(0), 1e-5);
        try testing.expectApproxEqAbs(1, e.at(1), 1e-5);
        try testing.expectEqual(e.at(1), e.at(7));
        var last = e.at(0);
        for (1..1001) |i| {
            const now = e.at(@as(f32, @floatFromInt(i)) / 1000);
            try testing.expect(@abs(now - last) < 0.02);
            last = now;
        }
    }
    try testing.expectEqual(0.25, Easing.quad_in.at(0.5));
    try testing.expect(Easing.back_out.at(0.7) > 1);
}

test "tweens wait, repeat and go back" {
    var t: Tween(f32) = .{ .from = 10, .to = 20, .duration = 2, .easing = .linear, .delay = 1, .repeats = 2, .alternate = true };
    for ([_]f32{ 10, 15, 20, 15, 10, 10 }, 0..) |expected, i| {
        try testing.expectApproxEqAbs(expected, t.value(), 1e-5);
        try testing.expectEqual(i >= 4, t.finished());
        t.advance(1);
        if (i == 0) try testing.expectEqual(10, t.value());
        if (i == 0) t.advance(1);
    }
    var v: Tween(Vec3) = .{ .from = .zero, .to = .one, .duration = 0 };
    try testing.expect(v.finished() and v.value().x == 1);
    v.repeats = null;
    v.duration = 1;
    v.advance(100.5);
    try testing.expect(!v.finished());
    try testing.expectApproxEqAbs(0.5, v.value().x, 1e-4);
}

test "following does not depend on the frame rate" {
    try testing.expectApproxEqAbs(5, follow(f32, 0, 10, 0.5, 0.5), 1e-5);
    var x: f32 = 0;
    for (0..50) |_| x = follow(f32, x, 10, 0.5, 0.01);
    try testing.expectApproxEqAbs(5, x, 1e-3);
    try testing.expectEqual(10, follow(f32, 0, 10, 0, 0.1));
}
