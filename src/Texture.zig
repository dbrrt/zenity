//! An image for use on surfaces. Borrows its pixels.

const std = @import("std");
const Vec4 = @import("math.zig").Vec4;

const Texture = @This();

pub const max_size = 8192;

width: u32,
height: u32,
/// Row by row from the top left.
pixels: []const [4]u8,
/// Whether RGB is sRGB-encoded, as in ordinary images. Alpha never is.
encoding: Encoding = .srgb,
filter: Filter = .linear,
wrap_u: Wrap = .repeat,
wrap_v: Wrap = .repeat,

pub const Encoding = enum { srgb, linear };
pub const Filter = enum { nearest, linear };
/// What lies outside the coordinates 0 to 1.
pub const Wrap = enum { repeat, mirror, clamp };

pub fn validate(t: Texture) error{InvalidTexture}!void {
    if (t.width == 0 or t.height == 0 or t.width > max_size or t.height > max_size) return error.InvalidTexture;
    if (t.pixels.len != @as(usize, t.width) * t.height) return error.InvalidTexture;
}

/// The colour at (`u`, `v`) in linear light. (0, 0) is the top left corner of the image.
pub fn sample(t: Texture, u: f32, v: f32) Vec4 {
    const x = u * @as(f32, @floatFromInt(t.width));
    const y = v * @as(f32, @floatFromInt(t.height));
    if (t.filter == .nearest) return t.texel(@floor(x), @floor(y));
    // Texel centres lie at halves.
    const x0 = @floor(x - 0.5);
    const y0 = @floor(y - 0.5);
    const fx = x - 0.5 - x0;
    const fy = y - 0.5 - y0;
    const top = t.texel(x0, y0).lerp(t.texel(x0 + 1, y0), fx);
    const bottom = t.texel(x0, y0 + 1).lerp(t.texel(x0 + 1, y0 + 1), fx);
    return top.lerp(bottom, fy);
}

fn texel(t: Texture, x: f32, y: f32) Vec4 {
    const p = t.pixels[@as(usize, wrap(y, t.height, t.wrap_v)) * t.width + wrap(x, t.width, t.wrap_u)];
    return switch (t.encoding) {
        .srgb => .init(srgb_to_linear[p[0]], srgb_to_linear[p[1]], srgb_to_linear[p[2]], unorm(p[3])),
        .linear => .init(unorm(p[0]), unorm(p[1]), unorm(p[2]), unorm(p[3])),
    };
}

fn wrap(coordinate: f32, size: u32, mode: Wrap) u32 {
    // Also gives far-off and undefined coordinates some valid texel.
    const i = std.math.lossyCast(i64, coordinate);
    const n: i64 = size;
    return @intCast(switch (mode) {
        .repeat => @mod(i, n),
        .clamp => std.math.clamp(i, 0, n - 1),
        .mirror => blk: {
            const m = @mod(i, 2 * n);
            break :blk if (m < n) m else 2 * n - 1 - m;
        },
    });
}

fn unorm(v: u8) f32 {
    return @as(f32, @floatFromInt(v)) / 255;
}

const srgb_to_linear: [256]f32 = blk: {
    @setEvalBranchQuota(100_000);
    var out: [256]f32 = undefined;
    for (&out, 0..) |*o, i| {
        const c = @as(f64, @floatFromInt(i)) / 255;
        o.* = @floatCast(if (c <= 0.04045) c / 12.92 else std.math.pow(f64, (c + 0.055) / 1.055, 2.4));
    }
    break :blk out;
};

const testing = std.testing;
const black: [4]u8 = .{ 0, 0, 0, 255 };
const white: [4]u8 = .{ 255, 255, 255, 255 };

test "filtering" {
    var t: Texture = .{ .width = 2, .height = 1, .pixels = &.{ black, white }, .wrap_u = .clamp, .filter = .nearest };
    try testing.expectEqual(0, t.sample(0.49, 0.5).x);
    try testing.expectEqual(1, t.sample(0.51, 0.5).x);
    t.filter = .linear;
    try testing.expectEqual(0, t.sample(0.25, 0.5).x);
    try testing.expectApproxEqAbs(0.5, t.sample(0.5, 0.5).x, 1e-6);
    try testing.expectEqual(1, t.sample(0.9, 0.5).x);
    // Repeating blends the right edge into the left.
    t.wrap_u = .repeat;
    try testing.expectApproxEqAbs(0.5, t.sample(1, 0.5).x, 1e-6);
}

test "wrapping" {
    const expected = [_]struct { Wrap, [7]u32 }{
        .{ .repeat, .{ 0, 1, 2, 0, 1, 2, 0 } },
        .{ .clamp, .{ 0, 0, 0, 0, 1, 2, 2 } },
        .{ .mirror, .{ 2, 1, 0, 0, 1, 2, 2 } },
    };
    for (expected) |case| for (case[1], 0..) |want, i| {
        try testing.expectEqual(want, wrap(@as(f32, @floatFromInt(i)) - 3, 3, case[0]));
    };
    for (std.enums.values(Wrap)) |mode| for ([_]f32{ std.math.inf(f32), -std.math.inf(f32), std.math.nan(f32), 1e30 }) |bad| {
        try testing.expect(wrap(bad, 3, mode) < 3);
    };
}

test "decoding" {
    const pixels = [_][4]u8{.{ 188, 128, 0, 51 }};
    var t: Texture = .{ .width = 1, .height = 1, .pixels = &pixels };
    try testing.expectApproxEqAbs(0.5, t.sample(0, 0).x, 0.005);
    try testing.expectApproxEqAbs(0.2, t.sample(0, 0).w, 1e-6);
    t.encoding = .linear;
    try testing.expectApproxEqAbs(128.0 / 255.0, t.sample(0, 0).y, 1e-6);
}

test "validation" {
    const ok: Texture = .{ .width = 2, .height = 1, .pixels = &.{ black, white } };
    try ok.validate();
    var bad = ok;
    bad.height = 2;
    try testing.expectError(error.InvalidTexture, bad.validate());
    bad.height = 0;
    try testing.expectError(error.InvalidTexture, bad.validate());
}
