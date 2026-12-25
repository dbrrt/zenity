//! An image with a depth value per pixel. Row 0 is the top.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Vec3 = @import("math.zig").Vec3;

const Framebuffer = @This();

pub const max_size = 16384;

/// sRGB-encoded colour with opaque alpha.
pub const Pixel = [4]u8;

width: u32,
height: u32,
pixels: []Pixel,
depth: []f32,

pub const InitError = error{InvalidSize} || Allocator.Error;

/// The caller owns the result and releases it with `deinit`. Starts out black.
pub fn init(gpa: Allocator, width: u32, height: u32) InitError!Framebuffer {
    if (width == 0 or height == 0 or width > max_size or height > max_size) return error.InvalidSize;
    const n = @as(usize, width) * height;
    const pixels = try gpa.alloc(Pixel, n);
    errdefer gpa.free(pixels);
    var fb: Framebuffer = .{
        .width = width,
        .height = height,
        .pixels = pixels,
        .depth = try gpa.alloc(f32, n),
    };
    fb.clear(.zero);
    return fb;
}

pub fn deinit(fb: *Framebuffer, gpa: Allocator) void {
    gpa.free(fb.pixels);
    gpa.free(fb.depth);
    fb.* = undefined;
}

pub fn clear(fb: *Framebuffer, color: Vec3) void {
    @memset(fb.pixels, encode(color));
    @memset(fb.depth, std.math.inf(f32));
}

pub fn pixel(fb: Framebuffer, x: u32, y: u32) Pixel {
    std.debug.assert(x < fb.width and y < fb.height);
    return fb.pixels[@as(usize, y) * fb.width + x];
}

/// Converts linear RGB to a stored pixel, clamping to the displayable range.
pub fn encode(color: Vec3) Pixel {
    return .{ encodeChannel(color.x), encodeChannel(color.y), encodeChannel(color.z), 255 };
}

/// The linear RGB of a stored pixel.
pub fn decode(p: Pixel) Vec3 {
    const table = &@import("Texture.zig").srgb_to_linear;
    return .init(table[p[0]], table[p[1]], table[p[2]]);
}

fn encodeChannel(linear: f32) u8 {
    const c = std.math.clamp(linear, 0, 1);
    const s = if (c <= 0.0031308) c * 12.92 else 1.055 * std.math.pow(f32, c, 1.0 / 2.4) - 0.055;
    return @intFromFloat(@round(s * 255));
}

test "size limits" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.InvalidSize, init(gpa, 0, 4));
    try std.testing.expectError(error.InvalidSize, init(gpa, 4, 0));
    try std.testing.expectError(error.InvalidSize, init(gpa, max_size + 1, 4));
}

fn initAndDeinit(gpa: Allocator) !void {
    var fb: Framebuffer = try .init(gpa, 3, 2);
    fb.deinit(gpa);
}

test "init frees everything when allocation fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, initAndDeinit, .{});
}

test "sRGB encoding" {
    try std.testing.expectEqual(Pixel{ 0, 188, 255, 255 }, encode(.init(-1, 0.5, 7)));
}
