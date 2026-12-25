//! An image for use on surfaces. Borrows its pixels.

const std = @import("std");
const Vec4 = @import("math.zig").Vec4;

const Texture = @This();

pub const max_size = 8192;

width: u32,
height: u32,
/// Row by row from the top left. Smaller levels, if any, follow the full image.
pixels: []const [4]u8,
/// How many sizes `pixels` holds, each half the one before, rounded down. See `withMipmaps`.
levels: u32 = 1,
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
    if (t.levels == 0 or t.levels > fullLevels(t.width, t.height)) return error.InvalidTexture;
    const last = t.level(t.levels - 1);
    if (t.pixels.len != last.start + @as(usize, last.width) * last.height) return error.InvalidTexture;
}

fn fullLevels(width: u32, height: u32) u32 {
    return std.math.log2_int(u32, @max(width, height)) + 1;
}

pub const Level = struct {
    width: u32,
    height: u32,
    /// Index of the first pixel.
    start: usize,
};

pub fn level(t: Texture, index: u32) Level {
    var out: Level = .{ .width = t.width, .height = t.height, .start = 0 };
    for (0..index) |_| {
        out.start += @as(usize, out.width) * out.height;
        out.width = @max(1, out.width / 2);
        out.height = @max(1, out.height / 2);
    }
    return out;
}

/// Adds every smaller size, so that the texture does not shimmer when seen from afar. The caller
/// owns the pixels of the result. `t` must be valid; levels it already has are made again.
pub fn withMipmaps(t: Texture, gpa: std.mem.Allocator) std.mem.Allocator.Error!Texture {
    var out = t;
    out.levels = fullLevels(t.width, t.height);
    const last = out.level(out.levels - 1);
    const pixels = try gpa.alloc([4]u8, last.start + @as(usize, last.width) * last.height);
    const base = @as(usize, t.width) * t.height;
    @memcpy(pixels[0..base], t.pixels[0..base]);
    out.pixels = pixels;
    for (1..out.levels) |i| {
        const from = out.level(@intCast(i - 1));
        const to = out.level(@intCast(i));
        for (0..to.height) |y| for (0..to.width) |x| {
            pixels[to.start + y * to.width + x] = out.average(from, to, x, y);
        };
    }
    return out;
}

/// The mean of the area of `from` that pixel (x, y) of `to` covers. Sizes that are not powers of
/// two make it cover parts of pixels.
fn average(t: Texture, from: Level, to: Level, x: usize, y: usize) [4]u8 {
    const w = @as(f32, @floatFromInt(from.width)) / @as(f32, @floatFromInt(to.width));
    const h = @as(f32, @floatFromInt(from.height)) / @as(f32, @floatFromInt(to.height));
    const x0 = @as(f32, @floatFromInt(x)) * w;
    const y0 = @as(f32, @floatFromInt(y)) * h;
    var sum: Vec4 = .init(0, 0, 0, 0);
    var total: f32 = 0;
    var j = @floor(y0);
    while (j < y0 + h) : (j += 1) {
        const part_y = @min(j + 1, y0 + h) - @max(j, y0);
        var i = @floor(x0);
        while (i < x0 + w) : (i += 1) {
            const part = part_y * (@min(i + 1, x0 + w) - @max(i, x0));
            // Rounding can produce slivers beyond the last pixel.
            if (part <= 0 or i >= @as(f32, @floatFromInt(from.width)) or j >= @as(f32, @floatFromInt(from.height))) continue;
            const c = t.decode(t.pixels[from.start + @as(usize, @intFromFloat(j)) * from.width + @as(usize, @intFromFloat(i))]);
            // Weighting by alpha keeps the colour of invisible pixels out.
            sum = sum.add(Vec4.init(c.x * c.w, c.y * c.w, c.z * c.w, c.w).scale(part));
            total += part;
        }
    }
    const rgb = if (sum.w > 0) sum.xyz().scale(1 / sum.w) else sum.xyz();
    const alpha: u8 = @intFromFloat(@round(std.math.clamp(sum.w / total, 0, 1) * 255));
    switch (t.encoding) {
        .srgb => {
            var out = @import("Framebuffer.zig").encode(rgb);
            out[3] = alpha;
            return out;
        },
        .linear => {
            var out: [4]u8 = .{ 0, 0, 0, alpha };
            for (out[0..3], rgb.toArray()) |*o, v| o.* = @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
            return out;
        },
    }
}

/// The colour at (`u`, `v`) in linear light. (0, 0) is the top left corner of the image. `lod`
/// picks the size: 0 is the full image, 1 half of it, and values between are blended.
pub fn sample(t: Texture, u: f32, v: f32, lod: f32) Vec4 {
    const last: f32 = @floatFromInt(t.levels - 1);
    // Written so that an undefined value gives the smallest size.
    const l = if (lod < last) @max(lod, 0) else last;
    if (t.filter == .nearest) return t.sampleLevel(@intFromFloat(@round(l)), u, v);
    const low = @floor(l);
    const a = t.sampleLevel(@intFromFloat(low), u, v);
    return if (l == low) a else a.lerp(t.sampleLevel(@intFromFloat(low + 1), u, v), l - low);
}

/// How far down to go when one step on screen moves (`dudx`, `dvdx`) or (`dudy`, `dvdy`).
pub fn lodFor(t: Texture, ddx: [2]f32, ddy: [2]f32) f32 {
    if (t.levels == 1) return 0;
    const w: f32 = @floatFromInt(t.width);
    const h: f32 = @floatFromInt(t.height);
    const x = std.math.hypot(ddx[0] * w, ddx[1] * h);
    const y = std.math.hypot(ddy[0] * w, ddy[1] * h);
    return @log2(@max(x, y));
}

fn sampleLevel(t: Texture, index: u32, u: f32, v: f32) Vec4 {
    const l = t.level(index);
    const x = u * @as(f32, @floatFromInt(l.width));
    const y = v * @as(f32, @floatFromInt(l.height));
    if (t.filter == .nearest) return t.texel(l, @floor(x), @floor(y));
    // Texel centres lie at halves.
    const x0 = @floor(x - 0.5);
    const y0 = @floor(y - 0.5);
    const fx = x - 0.5 - x0;
    const fy = y - 0.5 - y0;
    const top = t.texel(l, x0, y0).lerp(t.texel(l, x0 + 1, y0), fx);
    const bottom = t.texel(l, x0, y0 + 1).lerp(t.texel(l, x0 + 1, y0 + 1), fx);
    return top.lerp(bottom, fy);
}

fn texel(t: Texture, l: Level, x: f32, y: f32) Vec4 {
    return t.decode(t.pixels[l.start + @as(usize, wrap(y, l.height, t.wrap_v)) * l.width + wrap(x, l.width, t.wrap_u)]);
}

/// Linear RGB and alpha of a stored pixel.
pub fn decode(t: Texture, p: [4]u8) Vec4 {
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

pub const srgb_to_linear: [256]f32 = blk: {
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
    try testing.expectEqual(0, t.sample(0.49, 0.5, 0).x);
    try testing.expectEqual(1, t.sample(0.51, 0.5, 0).x);
    t.filter = .linear;
    try testing.expectEqual(0, t.sample(0.25, 0.5, 0).x);
    try testing.expectApproxEqAbs(0.5, t.sample(0.5, 0.5, 0).x, 1e-6);
    try testing.expectEqual(1, t.sample(0.9, 0.5, 0).x);
    // Repeating blends the right edge into the left.
    t.wrap_u = .repeat;
    try testing.expectApproxEqAbs(0.5, t.sample(1, 0.5, 0).x, 1e-6);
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
    try testing.expectApproxEqAbs(0.5, t.sample(0, 0, 0).x, 0.005);
    try testing.expectApproxEqAbs(0.2, t.sample(0, 0, 0).w, 1e-6);
    t.encoding = .linear;
    try testing.expectApproxEqAbs(128.0 / 255.0, t.sample(0, 0, 0).y, 1e-6);
}

test "validation" {
    const ok: Texture = .{ .width = 2, .height = 1, .pixels = &.{ black, white } };
    try ok.validate();
    var bad = ok;
    bad.height = 2;
    try testing.expectError(error.InvalidTexture, bad.validate());
    bad.height = 1;
    bad.levels = 2;
    try testing.expectError(error.InvalidTexture, bad.validate());
    bad.levels = 0;
    try testing.expectError(error.InvalidTexture, bad.validate());
    bad.height = 0;
    try testing.expectError(error.InvalidTexture, bad.validate());
}

test "mipmaps average in linear light, for any size, and are blended by distance" {
    const gpa = testing.allocator;
    const checks: Texture = .{ .width = 4, .height = 2, .pixels = &.{ black, white, black, white, white, black, white, black } };
    const t = try checks.withMipmaps(gpa);
    defer gpa.free(t.pixels);
    try t.validate();
    try testing.expectEqual(3, t.levels);
    for (t.pixels[8..]) |p| try testing.expectEqual([4]u8{ 188, 188, 188, 255 }, p);
    try testing.expectEqual(1, t.sample(0.375, 0.25, 0).x);
    try testing.expectApproxEqAbs(0.75, t.sample(0.375, 0.25, 0.5).x, 0.005);
    try testing.expectApproxEqAbs(0.5, t.sample(0.375, 0.25, 99).x, 0.005);
    try testing.expectApproxEqAbs(0.5, t.sample(0.375, 0.25, std.math.nan(f32)).x, 0.005);
    try testing.expectApproxEqAbs(1, t.lodFor(.{ 0.5, 0 }, .{ 0, 0.5 }), 1e-6);

    // A third of a 3 pixel row is white, and so must be its single smaller pixel.
    const odd: Texture = .{ .width = 3, .height = 1, .encoding = .linear, .pixels = &.{ black, white, black } };
    const o = try odd.withMipmaps(gpa);
    defer gpa.free(o.pixels);
    try o.validate();
    try testing.expectEqual([4]u8{ 85, 85, 85, 255 }, o.pixels[3]);

    // Invisible pixels do not darken the edge of what is visible.
    const cut: Texture = .{ .width = 2, .height = 1, .pixels = &.{ white, .{ 0, 0, 0, 0 } } };
    const c = try cut.withMipmaps(gpa);
    defer gpa.free(c.pixels);
    try testing.expectEqual([4]u8{ 255, 255, 255, 128 }, c.pixels[2]);
}
