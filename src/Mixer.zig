//! Plays many sounds at once. Ask it for the next piece of sound with `mix` whenever the output
//! needs more. It needs no memory. Not safe to use from several threads at a time.

const std = @import("std");
const Vec3 = @import("math.zig").Vec3;
const Sound = @import("Sound.zig");

const Mixer = @This();

pub const max_voices = 64;

voices: [max_voices]Voice = @splat(.{}),
volume: f32 = 1,
/// Whether anything was ever played.
used: bool = false,
/// Where the ears are, for sounds that come from a place.
listener: Listener = .{},

/// In metres per second.
pub const speed_of_sound = 343;

pub const Listener = struct {
    position: Vec3 = .zero,
    forward: Vec3 = .init(0, 0, -1),
    up: Vec3 = .init(0, 1, 0),
    velocity: Vec3 = .zero,
};

/// A place that a sound comes from.
pub const Source = struct {
    position: Vec3,
    velocity: Vec3 = .zero,
    /// Up to this distance it is as loud as it gets. From there on, twice the distance is half as
    /// loud.
    near: f32 = 1,
    /// From here on it cannot be heard.
    far: f32 = std.math.inf(f32),
};

pub const Options = struct {
    volume: f32 = 1,
    /// From -1 for left to 1 for right.
    pan: f32 = 0,
    /// How fast it plays, which also makes it higher. Must be positive.
    speed: f32 = 1,
    loop: bool = false,
    /// If set, this decides about left and right instead of `pan`.
    source: ?Source = null,
};

const Voice = struct {
    /// Null if it is free.
    sound: ?*const Sound = null,
    generation: u32 = 0,
    options: Options = .{},
    /// In frames of the sound.
    position: f64 = 0,
    /// What the last piece ended with. Changes are spread over a piece, so that nothing clicks.
    gains: ?[2]f32 = null,
    ending: bool = false,
};

/// Refers to a sound that plays, and notices when it is over.
pub const Id = struct { index: u32, generation: u32 };

/// The sound is borrowed and must stay until it is over. Null if the sound is not valid, or too
/// many play already.
pub fn play(m: *Mixer, sound: *const Sound, options: Options) ?Id {
    sound.validate() catch return null;
    if (sound.samples.len == 0) return null;
    for (&m.voices, 0..) |*v, i| if (v.sound == null) {
        v.* = .{ .sound = sound, .generation = v.generation +% 1, .options = options };
        m.used = true;
        return .{ .index = @intCast(i), .generation = v.generation };
    };
    return null;
}

/// To change how it plays, such as where it comes from. Null once it is over.
pub fn get(m: *Mixer, id: Id) ?*Options {
    const v = m.voice(id) orelse return null;
    return &v.options;
}

fn voice(m: *Mixer, id: Id) ?*Voice {
    const v = &m.voices[id.index];
    return if (v.generation == id.generation and v.sound != null and !v.ending) v else null;
}

/// Fades it out within the next piece. After that, the sound is no longer needed.
pub fn stop(m: *Mixer, id: Id) void {
    if (m.voice(id)) |v| v.ending = true;
}

/// Stops all voices that play a sound at once, so that it can be released.
pub fn forget(m: *Mixer, sound: *const Sound) void {
    for (&m.voices) |*v| if (v.sound == sound) {
        v.sound = null;
    };
}

/// Fills `out` with the next frames, left and right, at `rate` frames in a second. Pieces of about
/// 5 to 20 ms work best.
pub fn mix(m: *Mixer, out: [][2]f32, rate: u32) void {
    @memset(out, .{ 0, 0 });
    if (out.len == 0 or rate == 0) return;
    for (&m.voices) |*v| if (v.sound) |sound| {
        const heard = m.hear(v.options);
        const to: [2]f32 = if (v.ending) .{ 0, 0 } else heard.gains;
        const from = v.gains orelse to;
        v.gains = to;
        const frames: f64 = @floatFromInt(sound.frames());
        const step = @as(f64, @floatFromInt(sound.rate)) / @as(f64, @floatFromInt(rate)) * heard.speed;
        for (out, 0..) |*o, i| {
            if (v.position >= frames) {
                if (!v.options.loop) break;
                v.position = @mod(v.position, frames);
            }
            const s = at(sound.*, v.position, v.options.loop);
            const t = @as(f32, @floatFromInt(i + 1)) / @as(f32, @floatFromInt(out.len));
            for (o, s, from, to) |*sum, value, a, b| sum.* += value * std.math.lerp(a, b, t);
            v.position += step;
        }
        if (v.ending or (v.position >= frames and !v.options.loop)) v.sound = null;
    };
    for (out) |*o| for (o) |*s| {
        s.* = limit(s.*);
    };
}

/// How loud a voice is on each side, and how fast it plays.
fn hear(m: *const Mixer, o: Options) struct { gains: [2]f32, speed: f64 } {
    var volume = finite(o.volume * m.volume, 0);
    var pan = finite(o.pan, 0);
    var speed = finite(o.speed, 1);
    if (o.source) |s| {
        const l = m.listener;
        const way = s.position.sub(l.position);
        const distance = way.length();
        const near = @max(1e-3, s.near);
        volume *= if (distance < s.far) near / @max(near, distance) else 0;
        const right = l.forward.cross(l.up).normalize();
        const direction = way.normalize();
        // Within the near distance it comes from all around.
        pan = direction.dot(right) * @min(1, distance / near);
        // Waves are pressed together in front of what moves.
        const limit_speed = 0.9 * @as(f32, speed_of_sound);
        const towards = std.math.clamp(l.velocity.dot(direction), -limit_speed, limit_speed);
        const away = std.math.clamp(s.velocity.dot(direction), -limit_speed, limit_speed);
        speed *= finite((speed_of_sound + towards) / (speed_of_sound + away), 1);
    }
    // Equal power, so that a sound that moves across is always as loud. The middle is 1.
    const angle = (std.math.clamp(finite(pan, 0), -1, 1) + 1) * std.math.pi / 4;
    const gain = finite(volume, 0);
    return .{ .gains = .{ gain * @cos(angle) * std.math.sqrt2, gain * @sin(angle) * std.math.sqrt2 }, .speed = std.math.clamp(speed, 1e-3, 64) };
}

fn finite(v: f32, instead: f32) f32 {
    return if (std.math.isFinite(v)) v else instead;
}

/// Between samples, on a smooth curve through the nearest four.
fn at(sound: Sound, position: f64, loop: bool) [2]f32 {
    const i: i64 = @intFromFloat(@floor(position));
    const t: f32 = @floatCast(position - @floor(position));
    var f: [4][2]f32 = undefined;
    for (&f, 0..) |*o, k| {
        const index = i - 1 + @as(i64, @intCast(k));
        o.* = sound.frame(if (loop) @mod(index, @as(i64, @intCast(sound.frames()))) else index);
    }
    if (t == 0) return f[1];
    var out: [2]f32 = undefined;
    for (&out, f[0], f[1], f[2], f[3]) |*o, a, b, c, d| {
        o.* = b + 0.5 * t * (c - a + t * (2 * a - 5 * b + 4 * c - d + t * (3 * (b - c) + d - a)));
    }
    return out;
}

/// Leaves quiet sound as it is, and bends loud sound so that it never goes beyond 1.
fn limit(v: f32) f32 {
    const start = 0.8;
    const size = @abs(v);
    if (size <= start) return v;
    const room = 1.0 - start;
    return std.math.sign(v) * (start + room * std.math.tanh((size - start) / room));
}

const testing = std.testing;

fn sine(buffer: []f32, rate: u32, hertz: f32, size: f32) Sound {
    for (buffer, 0..) |*s, i| s.* = size * @sin(std.math.tau * hertz * @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(rate)));
    return .{ .rate = rate, .channels = 1, .samples = buffer };
}

/// Plays all of `out` in small pieces.
fn mixAll(m: *Mixer, out: [][2]f32, rate: u32) void {
    var i: usize = 0;
    while (i < out.len) : (i += 256) m.mix(out[i..@min(out.len, i + 256)], rate);
}

fn crossings(out: []const [2]f32) usize {
    var n: usize = 0;
    for (out[0 .. out.len - 1], out[1..]) |a, b| {
        if ((a[0] < 0) != (b[0] < 0)) n += 1;
    }
    return n;
}

test "other rates and speeds keep the sound's form" {
    var buffer: [22050]f32 = undefined;
    const sound = sine(&buffer, 22050, 440, 0.5);
    var m: Mixer = .{};
    const id = m.play(&sound, .{}).?;
    var out: [24000][2]f32 = undefined;
    mixAll(&m, &out, 48000);
    for (out[10..], 10..) |o, i| {
        const expected = 0.5 * @sin(std.math.tau * 440.0 * @as(f32, @floatFromInt(i)) / 48000);
        try testing.expectApproxEqAbs(expected, o[0], 2e-3);
        try testing.expectApproxEqAbs(o[0], o[1], 1e-6);
    }
    // Half of it is left, which takes a quarter of a second at twice the speed.
    m.get(id).?.speed = 2;
    mixAll(&m, out[0..13000], 48000);
    try testing.expectApproxEqAbs(440, @as(f32, @floatFromInt(crossings(out[0..12000]))), 2);
    try testing.expectEqual([2]f32{ 0, 0 }, out[12999]);
    try testing.expectEqual(null, m.get(id));
}

test "loops have no seam, and changes and stops do not click" {
    var buffer: [480]f32 = undefined;
    const sound = sine(&buffer, 48000, 100, 0.5);
    var m: Mixer = .{};
    const id = m.play(&sound, .{ .loop = true }).?;
    var out: [4096][2]f32 = undefined;
    mixAll(&m, out[0..1500], 48000);
    m.get(id).?.volume = 0.1;
    m.get(id).?.pan = 1;
    mixAll(&m, out[1500..3000], 48000);
    m.stop(id);
    mixAll(&m, out[3000..], 48000);
    // The steepest part of the wave rises by 0.0065 in each frame.
    for (out[0 .. out.len - 1], out[1..]) |a, b| for (a, b) |x, y| try testing.expect(@abs(x - y) < 0.011);
    try testing.expectEqual([2]f32{ 0, 0 }, out[4000]);
    for (out[1800..3000]) |o| try testing.expect(@abs(o[0]) < 1e-6);
}

test "many loud sounds stay within bounds" {
    var buffer: [4800]f32 = undefined;
    const sound = sine(&buffer, 48000, 300, 1);
    var m: Mixer = .{};
    for (0..max_voices) |_| try testing.expect(m.play(&sound, .{}) != null);
    try testing.expectEqual(null, m.play(&sound, .{}));
    var out: [4000][2]f32 = undefined;
    mixAll(&m, &out, 48000);
    for (out) |o| for (o) |s| try testing.expect(@abs(s) <= 1);
    m.forget(&sound);
    mixAll(&m, &out, 48000);
    for (out) |o| try testing.expectEqual([2]f32{ 0, 0 }, o);
}

fn loudness(m: *Mixer, out: [][2]f32) [2]f32 {
    mixAll(m, out, 48000);
    var most: [2]f32 = .{ 0, 0 };
    for (out[256..]) |o| most = .{ @max(most[0], @abs(o[0])), @max(most[1], @abs(o[1])) };
    return most;
}

test "places decide about volume, side and pitch" {
    var buffer: [480]f32 = undefined;
    const sound = sine(&buffer, 48000, 1000, 0.25);
    var m: Mixer = .{};
    var out: [48000][2]f32 = undefined;
    const id = m.play(&sound, .{ .loop = true, .source = .{ .position = .init(2, 0, 0), .far = 50 } }).?;
    const right = loudness(&m, out[0..4800]);
    try testing.expectApproxEqAbs(0, right[0], 1e-6);
    try testing.expectApproxEqAbs(0.25 * std.math.sqrt2 / 2.0, right[1], 1e-3);
    // Turned towards it, twice as far away.
    m.listener.forward = .init(1, 0, 0);
    m.get(id).?.source.?.position = .init(4, 0, 0);
    const ahead = loudness(&m, out[0..4800]);
    try testing.expectApproxEqAbs(0.25 / 4.0, ahead[0], 1e-3);
    try testing.expectApproxEqAbs(ahead[0], ahead[1], 1e-5);
    m.get(id).?.source.?.velocity = .init(-34.3, 0, 0);
    mixAll(&m, &out, 48000);
    try testing.expectApproxEqAbs(2 * 1000.0 / 0.9, @as(f32, @floatFromInt(crossings(&out))), 4);
    m.get(id).?.source.?.position = .init(60, 0, 0);
    try testing.expectEqual([2]f32{ 0, 0 }, loudness(&m, out[0..4800]));
}
