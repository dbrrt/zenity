//! Values that change over time.

const std = @import("std");
const math = @import("math.zig");
const Vec3 = math.Vec3;
const Quat = math.Quat;
const Transform = @import("scene.zig").Transform;
const Graph = @import("Graph.zig");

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
            for (values, weights) |v, w| sum += @as(@Vector(n, f32), math.sameBytes([n]f32, v)) * @as(@Vector(n, f32), @splat(w));
            const out: T = math.sameBytes(T, @as([n]f32, sum));
            return if (T == Quat) out.normalize() else out;
        }
    };
}

/// Several numbers that change together, one for each morph target. Borrows its slices.
pub const WeightTrack = struct {
    times: []const f32,
    /// All numbers for the first time, then for the next. If `cubic`, each time has all changes on
    /// arrival, then all numbers, then all changes when leaving.
    values: []const f32,
    /// How many numbers there are at a time.
    count: usize,
    interpolation: Interpolation = .linear,

    pub fn validate(t: WeightTrack) error{InvalidAnimation}!void {
        const per_time: usize = if (t.interpolation == .cubic) 3 else 1;
        if (t.values.len != t.times.len * per_time * t.count) return error.InvalidAnimation;
        // The times follow the same rules as everywhere.
        const times: Track(f32) = .{ .times = t.times, .values = t.times };
        try times.validate();
    }

    pub fn end(t: WeightTrack) f32 {
        return t.times[t.times.len - 1];
    }

    pub fn sample(t: WeightTrack, time: f32, out: []f32) void {
        const n = t.count;
        for (out[0..n], 0..) |*o, i| {
            // The two times around `time`, as a track of its own.
            const after = std.sort.upperBound(f32, t.times, time, Track(f32).order);
            const first = @min(after -| 1, t.times.len -| 2);
            const count = @min(2, t.times.len);
            const per_time: usize = if (t.interpolation == .cubic) 3 else 1;
            var values: [6]f32 = undefined;
            for (values[0 .. count * per_time], 0..) |*v, k| v.* = t.values[(first * per_time + k) * n + i];
            const single: Track(f32) = .{
                .times = t.times[first..][0..count],
                .values = values[0 .. count * per_time],
                .interpolation = t.interpolation,
            };
            o.* = single.sample(time);
        }
    }
};

/// Tracks that belong together, such as those of a walk. Borrows its channels.
pub const Clip = struct {
    name: []const u8 = "",
    channels: []const Channel,

    pub const Channel = struct {
        /// Index of the transform that it changes.
        target: u32,
        track: union(enum) {
            translation: Track(Vec3),
            rotation: Track(Quat),
            scale: Track(Vec3),
            weights: WeightTrack,
        },
    };

    /// Checks everything that `sample` relies on. `targets` is the length of the poses.
    pub fn validate(c: Clip, targets: usize) error{InvalidAnimation}!void {
        for (c.channels) |channel| {
            if (channel.target >= targets) return error.InvalidAnimation;
            switch (channel.track) {
                inline else => |t| try t.validate(),
            }
        }
    }

    /// The time of the last value.
    pub fn duration(c: Clip) f32 {
        var out: f32 = 0;
        for (c.channels) |channel| switch (channel.track) {
            inline else => |t| out = @max(out, t.end()),
        };
        return out;
    }

    /// Sets the weights of morph targets. `weights` has a list for each target, which must be as long
    /// as the track expects.
    pub fn sampleWeights(c: Clip, time: f32, weights: []const []f32) void {
        for (c.channels) |channel| {
            if (channel.track == .weights) channel.track.weights.sample(time, weights[channel.target]);
        }
    }

    /// Sets the parts of `pose` that the clip has tracks for. Start from the transforms at rest.
    pub fn sample(c: Clip, time: f32, pose: []Transform) void {
        for (c.channels) |channel| {
            const t = &pose[channel.target];
            switch (channel.track) {
                .translation => |track| t.translation = track.sample(time),
                .rotation => |track| t.rotation = track.sample(time),
                .scale => |track| t.scale = track.sample(time),
                .weights => {},
            }
        }
    }
};

/// Moves the nodes of a graph into a pose. Nodes that were removed are skipped.
pub fn applyPose(graph: *Graph, ids: []const Graph.Id, pose: []const Transform) void {
    for (ids, pose) |id, t| if (graph.get(id)) |node| {
        node.transform = t;
    };
}

/// Fills `out` with the poses `a` at `share` 0, `b` at 1, and a mix between. `out` may be `a` or `b`.
/// `mask`, if given, multiplies the share for each node, for example to move only the arms.
pub fn blend(a: []const Transform, b: []const Transform, share: f32, mask: ?[]const f32, out: []Transform) void {
    for (a, b, out, 0..) |from, to, *o, i| o.* = from.lerp(to, if (mask) |m| share * m[i] else share);
}

/// Fills `out` with what turns the pose `from` into `to`, for `addOnTop`.
pub fn difference(from: []const Transform, to: []const Transform, out: []Transform) void {
    for (from, to, out) |a, b, *o| o.* = .{
        .translation = b.translation.sub(a.translation),
        .rotation = a.rotation.normalize().conjugate().mul(b.rotation),
        // Joints that are flattened to nothing stay as they are.
        .scale = .init(ratio(b.scale.x, a.scale.x), ratio(b.scale.y, a.scale.y), ratio(b.scale.z, a.scale.z)),
    };
}

fn ratio(a: f32, b: f32) f32 {
    return if (b == 0) 1 else a / b;
}

/// Adds a share of a `difference` to `pose`.
pub fn addOnTop(pose: []Transform, added: []const Transform, share: f32) void {
    for (pose, added) |*p, d| p.* = .{
        .translation = p.translation.add(d.translation.scale(share)),
        .rotation = p.rotation.mul(math.Quat.identity.slerp(d.rotation, share)),
        .scale = p.scale.mul(Vec3.one.lerp(d.scale, share)),
    };
}

/// Plays one clip at a time, and fades smoothly from one to the next.
pub const Mixer = struct {
    current: ?Playing = null,
    /// What is fading out.
    last: ?Playing = null,
    fade_time: f32 = 0,
    fade_length: f32 = 0,

    pub const Playing = struct { clip: Clip, player: Player };

    /// Starts a clip, which takes `fade` seconds to replace the one before.
    pub fn play(m: *Mixer, clip: Clip, options: struct { loop: bool = true, speed: f32 = 1, fade: f32 = 0.2 }) void {
        m.last = if (options.fade > 0) m.current else null;
        m.current = .{ .clip = clip, .player = .{ .duration = clip.duration(), .loop = options.loop, .speed = options.speed } };
        m.fade_time = 0;
        m.fade_length = options.fade;
    }

    pub fn advance(m: *Mixer, seconds: f32) void {
        if (m.current) |*c| c.player.advance(seconds);
        if (m.last) |*l| l.player.advance(seconds);
        m.fade_time += seconds;
        if (m.fade_time >= m.fade_length) m.last = null;
    }

    /// `rest` is where nodes are that the clips do not move. `scratch` is as long as `out`.
    pub fn sample(m: Mixer, rest: []const Transform, scratch: []Transform, out: []Transform) void {
        @memcpy(out, rest);
        const current = m.current orelse return;
        const last = m.last orelse return current.clip.sample(current.player.time, out);
        last.clip.sample(last.player.time, out);
        @memcpy(scratch, rest);
        current.clip.sample(current.player.time, scratch);
        blend(out, scratch, m.fade_time / m.fade_length, null, out);
    }
};

/// Keeps track of where in a clip we are.
pub const Player = struct {
    duration: f32,
    time: f32 = 0,
    /// Negative to play backwards, and 0 to pause.
    speed: f32 = 1,
    loop: bool = true,

    pub fn advance(p: *Player, seconds: f32) void {
        const time = p.time + seconds * p.speed;
        p.time = if (p.loop and p.duration > 0) @mod(time, p.duration) else std.math.clamp(time, 0, @max(0, p.duration));
    }

    /// Always false when looping.
    pub fn finished(p: Player) bool {
        return !p.loop and if (p.speed < 0) p.time <= 0 else p.time >= p.duration;
    }
};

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

test "a clip moves the nodes of a graph" {
    const gpa = testing.allocator;
    var graph: Graph = .init(gpa);
    defer graph.deinit();
    const rest = [_]Transform{ .{ .translation = .init(1, 0, 0) }, .{ .scale = .splat(2) } };
    var ids: [2]Graph.Id = undefined;
    ids[0] = try graph.add(null, .{ .transform = rest[0] });
    ids[1] = try graph.add(ids[0], .{ .transform = rest[1] });

    const clip: Clip = .{ .channels = &.{
        .{ .target = 0, .track = .{ .rotation = .{ .times = &.{ 0, 1 }, .values = &.{ .identity, .fromAxisAngle(.init(0, 0, 1), std.math.pi / 2.0) } } } },
        .{ .target = 1, .track = .{ .translation = .{ .times = &.{ 0, 2 }, .values = &.{ .zero, .init(4, 0, 0) } } } },
    } };
    try clip.validate(2);
    try testing.expectError(error.InvalidAnimation, clip.validate(1));
    try testing.expectEqual(2, clip.duration());

    var pose = rest;
    clip.sample(1, &pose);
    applyPose(&graph, &ids, &pose);
    graph.update();
    // One to the right, and two up after a quarter turn.
    const world = graph.worldMatrix(ids[1]);
    try testing.expect(world.cols[3].xyz().distance(.init(1, 2, 0)) < 1e-6);
    try testing.expectEqual(2, pose[1].scale.x);
}

test "players loop, stop and run backwards" {
    var p: Player = .{ .duration = 2 };
    p.advance(5);
    try testing.expectEqual(1, p.time);
    p.speed = -1;
    p.advance(1.5);
    try testing.expectEqual(1.5, p.time);
    p.loop = false;
    try testing.expect(!p.finished());
    p.advance(9);
    try testing.expect(p.finished() and p.time == 0);
    p.speed = 1;
    p.advance(9);
    try testing.expect(p.finished() and p.time == 2);
    p = .{ .duration = 0 };
    p.advance(1);
    try testing.expectEqual(0, p.time);
}

test "weights change together" {
    const times = [_]f32{ 0, 1, 2 };
    const t: WeightTrack = .{ .times = &times, .count = 2, .values = &.{ 0, 1, 1, 1, 0, 3 } };
    try t.validate();
    var out: [2]f32 = undefined;
    for ([_][3]f32{ .{ -1, 0, 1 }, .{ 0.5, 0.5, 1 }, .{ 1.5, 0.5, 2 }, .{ 2, 0, 3 }, .{ 5, 0, 3 } }) |case| {
        t.sample(case[0], &out);
        try testing.expectEqual(case[1..3].*, out);
    }
    const cubic: WeightTrack = .{ .times = &.{ 0, 1 }, .count = 1, .values = &.{ 0, 0, 2, 2, 2, 0 }, .interpolation = .cubic };
    try cubic.validate();
    cubic.sample(0.25, out[0..1]);
    try testing.expectApproxEqAbs(0.5, out[0], 1e-6);
    try testing.expectError(error.InvalidAnimation, (WeightTrack{ .times = &times, .count = 1, .values = &.{ 0, 1 } }).validate());
}

test "poses blend, and differences go on top" {
    const z: Vec3 = .init(0, 0, 1);
    const a = [_]Transform{ .{ .translation = .init(1, 0, 0) }, .{ .rotation = .fromAxisAngle(z, 1), .scale = .splat(2) } };
    const b = [_]Transform{ .{ .translation = .init(3, 0, 0) }, .{ .rotation = .fromAxisAngle(z, 2), .scale = .splat(4) } };
    var out: [2]Transform = undefined;
    blend(&a, &b, 0.5, &.{ 0, 1 }, &out);
    try testing.expectEqual(1, out[0].translation.x);
    try testing.expectApproxEqAbs(3, out[1].scale.x, 1e-6);
    try testing.expectApproxEqAbs(1.5, out[1].rotation.toEuler().z, 1e-5);

    var d: [2]Transform = undefined;
    difference(&a, &b, &d);
    out = a;
    addOnTop(&out, &d, 1);
    try testing.expectEqual(3, out[0].translation.x);
    try testing.expectApproxEqAbs(2, out[1].rotation.toEuler().z, 1e-5);
    try testing.expectApproxEqAbs(4, out[1].scale.x, 1e-6);
    addOnTop(&out, &d, 0);
    try testing.expectApproxEqAbs(2, out[1].rotation.toEuler().z, 1e-5);
}

test "clips fade into each other" {
    const still: Clip = .{ .channels = &.{.{ .target = 0, .track = .{ .translation = .{ .times = &.{0}, .values = &.{.init(2, 0, 0)} } } }} };
    const other: Clip = .{ .channels = &.{.{ .target = 0, .track = .{ .translation = .{ .times = &.{0}, .values = &.{.init(4, 0, 0)} } } }} };
    const rest = [_]Transform{.{}};
    var scratch: [1]Transform = undefined;
    var out: [1]Transform = undefined;
    var m: Mixer = .{};
    m.sample(&rest, &scratch, &out);
    try testing.expectEqual(0, out[0].translation.x);
    m.play(still, .{});
    m.sample(&rest, &scratch, &out);
    try testing.expectEqual(2, out[0].translation.x);
    m.play(other, .{ .fade = 1 });
    for ([_]f32{ 2.5, 3, 3.5, 4, 4 }) |x| {
        m.advance(0.25);
        m.sample(&rest, &scratch, &out);
        try testing.expectApproxEqAbs(x, out[0].translation.x, 1e-6);
    }
    try testing.expectEqual(null, m.last);
}
