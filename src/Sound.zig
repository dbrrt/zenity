//! A recorded or computed sound.

const std = @import("std");
const Allocator = std.mem.Allocator;

const Sound = @This();

/// How many frames play in a second.
rate: u32,
/// 1, or 2 for left and right.
channels: u32,
/// From -1 to 1. A frame has one sample for each channel, one after another.
samples: []const f32,

pub fn deinit(s: Sound, gpa: Allocator) void {
    gpa.free(s.samples);
}

pub fn validate(s: Sound) error{InvalidSound}!void {
    if (s.rate == 0 or s.rate > 1_000_000 or s.channels == 0 or s.channels > 2) return error.InvalidSound;
    if (s.samples.len % s.channels != 0) return error.InvalidSound;
}

pub fn frames(s: Sound) usize {
    return s.samples.len / s.channels;
}

/// In seconds.
pub fn duration(s: Sound) f64 {
    return @as(f64, @floatFromInt(s.frames())) / @as(f64, @floatFromInt(s.rate));
}

/// Left and right. Nothing before the start and after the end.
pub fn frame(s: Sound, index: i64) [2]f32 {
    if (index < 0 or index >= s.frames()) return .{ 0, 0 };
    const i: usize = @intCast(index);
    return if (s.channels == 1) @splat(s.samples[i]) else s.samples[2 * i ..][0..2].*;
}
