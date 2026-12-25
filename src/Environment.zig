//! The distant surroundings of a scene, as a panoramic image. Owns its pixels.
//!
//! The image covers a full turn from left to right, with -Z in the middle, and runs from straight
//! up at the top to straight down at the bottom.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("math.zig");
const Vec3 = math.Vec3;
const Texture = @import("Texture.zig");

const Environment = @This();

pub const max_size = 8192;

width: u32,
height: u32,
/// Linear RGB, which may exceed 1, row by row from the top left. The last value is unused.
pixels: []const [4]f16,
/// What a matt white surface shows when lit by the environment, as spherical harmonics of its
/// normal. See `irradiance`.
harmonics: [9]Vec3 = @splat(.zero),

pub const Error = error{InvalidEnvironment} || Allocator.Error;

/// Takes linear colours. They are copied.
pub fn init(gpa: Allocator, width: u32, height: u32, colors: []const Vec3) Error!Environment {
    if (width == 0 or height == 0 or width > max_size or height > max_size) return error.InvalidEnvironment;
    if (colors.len != @as(usize, width) * height) return error.InvalidEnvironment;
    for (colors) |c| if (!c.isFinite() or @min(c.x, c.y, c.z) < 0) return error.InvalidEnvironment;
    const pixels = try gpa.alloc([4]f16, colors.len);
    for (pixels, colors) |*p, c| p.* = pack(c);
    return .{ .width = width, .height = height, .pixels = pixels, .harmonics = project(width, height, colors) };
}

/// The nine lowest spherical harmonics, without their constant factors.
fn basis(n: Vec3) [9]f32 {
    return .{ 1, n.y, n.z, n.x, n.x * n.y, n.y * n.z, 3 * n.z * n.z - 1, n.x * n.z, n.x * n.x - n.y * n.y };
}

fn project(width: u32, height: u32, colors: []const Vec3) [9]Vec3 {
    var sums: [9]@Vector(3, f64) = @splat(@splat(0));
    var total: f64 = 0;
    for (0..height) |y| {
        const v = (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(height));
        // Rows near the poles cover less of the sphere.
        const weight: f64 = @sin(v * std.math.pi);
        for (0..width) |x| {
            const u = (@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(width));
            const c: @Vector(3, f64) = @floatCast(@as(@Vector(3, f32), colors[y * width + x].toArray()));
            for (&sums, basis(uvToDirection(.{ u, v }))) |*sum, b| sum.* += c * @as(@Vector(3, f64), @splat(b * weight));
            total += weight;
        }
    }
    // The squares of the usual constant factors, times how much of each order is left after
    // averaging over a hemisphere weighted by the cosine (1, 2/3 and 1/4).
    const factors = [9]f64{ 1, 2, 2, 2, 15.0 / 4.0, 15.0 / 4.0, 5.0 / 16.0, 15.0 / 4.0, 15.0 / 16.0 };
    var out: [9]Vec3 = undefined;
    for (&out, sums, factors) |*o, sum, f| {
        const c: @Vector(3, f32) = @floatCast(sum * @as(@Vector(3, f64), @splat(f / total)));
        o.* = .fromArray(c);
    }
    return out;
}

/// The light on a surface with this normal, as the colour of a white matt surface.
pub fn irradiance(e: Environment, normal: Vec3) Vec3 {
    var sum: Vec3 = .zero;
    for (e.harmonics, basis(normal)) |h, b| sum = sum.add(h.scale(b));
    return sum.max(.zero);
}

/// Copies the full size of a valid texture.
pub fn fromTexture(gpa: Allocator, texture: Texture) Error!Environment {
    texture.validate() catch return error.InvalidEnvironment;
    const colors = try gpa.alloc(Vec3, @as(usize, texture.width) * texture.height);
    defer gpa.free(colors);
    for (colors, texture.pixels[0..colors.len]) |*c, p| c.* = texture.decode(p).xyz();
    return init(gpa, texture.width, texture.height, colors);
}

pub fn deinit(e: Environment, gpa: Allocator) void {
    gpa.free(e.pixels);
}

fn pack(c: Vec3) [4]f16 {
    var out: [4]f16 = .{ 0, 0, 0, 1 };
    for (out[0..3], c.toArray()) |*o, v| o.* = @floatCast(@min(v, std.math.floatMax(f16)));
    return out;
}

/// Where in the image a direction of length 1 is.
pub fn directionToUv(d: Vec3) [2]f32 {
    return .{
        std.math.atan2(d.x, -d.z) / std.math.tau + 0.5,
        std.math.acos(std.math.clamp(d.y, -1, 1)) / std.math.pi,
    };
}

pub fn uvToDirection(uv: [2]f32) Vec3 {
    const angle = (uv[0] - 0.5) * std.math.tau;
    const down = uv[1] * std.math.pi;
    return .init(@sin(angle) * @sin(down), @cos(down), -@cos(angle) * @sin(down));
}

/// The colour in a direction of length 1.
pub fn sample(e: Environment, d: Vec3) Vec3 {
    const uv = directionToUv(d);
    const x = uv[0] * @as(f32, @floatFromInt(e.width)) - 0.5;
    const y = uv[1] * @as(f32, @floatFromInt(e.height)) - 0.5;
    const x0 = @floor(x);
    const y0 = @floor(y);
    const top = e.pixel(x0, y0).lerp(e.pixel(x0 + 1, y0), x - x0);
    const bottom = e.pixel(x0, y0 + 1).lerp(e.pixel(x0 + 1, y0 + 1), x - x0);
    return top.lerp(bottom, y - y0);
}

fn pixel(e: Environment, x: f32, y: f32) Vec3 {
    const column: usize = @intCast(@mod(std.math.lossyCast(i64, x), e.width));
    const row: usize = @intCast(std.math.clamp(std.math.lossyCast(i64, y), 0, @as(i64, e.height) - 1));
    const p = e.pixels[row * e.width + column];
    return .init(p[0], p[1], p[2]);
}

const testing = std.testing;

test "directions and image positions convert both ways" {
    try testing.expectApproxEqAbs(0.5, directionToUv(.init(0, 0, -1))[0], 1e-6);
    try testing.expectApproxEqAbs(0.5, directionToUv(.init(0, 0, -1))[1], 1e-6);
    try testing.expectApproxEqAbs(0.75, directionToUv(.init(1, 0, 0))[0], 1e-6);
    try testing.expectApproxEqAbs(0, directionToUv(.init(0, 1, 0))[1], 1e-6);
    for ([_]f32{ 0.1, 0.4, 0.7 }) |u| for ([_]f32{ 0.2, 0.5, 0.9 }) |v| {
        const uv = directionToUv(uvToDirection(.{ u, v }));
        try testing.expectApproxEqAbs(u, uv[0], 1e-5);
        try testing.expectApproxEqAbs(v, uv[1], 1e-5);
    };
}

test "sampling blends across the seam behind the camera" {
    const gpa = testing.allocator;
    const e: Environment = try .init(gpa, 4, 1, &.{ .init(8, 0, 0), .zero, .zero, .init(0, 2, 0) });
    defer e.deinit(gpa);
    const c = e.sample(.init(0, 0, 1));
    try testing.expectApproxEqAbs(4, c.x, 1e-3);
    try testing.expectApproxEqAbs(1, c.y, 1e-3);
}

test "unusable images are refused" {
    const gpa = testing.allocator;
    try testing.expectError(error.InvalidEnvironment, init(gpa, 2, 2, &.{.zero}));
    try testing.expectError(error.InvalidEnvironment, init(gpa, 0, 2, &.{}));
    try testing.expectError(error.InvalidEnvironment, init(gpa, 1, 1, &.{.init(0, -1, 0)}));
}

test "irradiance matches a sum over the image" {
    const gpa = testing.allocator;
    var colors: [32 * 16]Vec3 = undefined;
    for (&colors, 0..) |*c, i| {
        const d = uvToDirection(.{ (@as(f32, @floatFromInt(i % 32)) + 0.5) / 32, (@as(f32, @floatFromInt(i / 32)) + 0.5) / 16 });
        // Grey, a gradient, and something of higher order.
        c.* = .init(0.5, 0.5 + 0.5 * d.y, 1 + d.x * d.z);
    }
    const e: Environment = try .init(gpa, 32, 16, &colors);
    defer e.deinit(gpa);
    for ([_]Vec3{ .init(0, 1, 0), .init(1, 0, 0), .init(0.6, 0, -0.8), .init(0, -0.6, 0.8), Vec3.one.normalize() }) |n| {
        var sum: Vec3 = .zero;
        var total: f32 = 0;
        for (colors, 0..) |c, i| {
            const v = (@as(f32, @floatFromInt(i / 32)) + 0.5) / 16;
            const d = uvToDirection(.{ (@as(f32, @floatFromInt(i % 32)) + 0.5) / 32, v });
            const weight = @max(0, d.dot(n)) * @sin(v * std.math.pi);
            sum = sum.add(c.scale(weight));
            total += weight;
        }
        const expected = sum.scale(1 / total);
        const actual = e.irradiance(n);
        try testing.expectApproxEqAbs(0.5, actual.x, 0.005);
        try testing.expectApproxEqAbs(expected.y, actual.y, 0.01);
        try testing.expectApproxEqAbs(expected.z, actual.z, 0.01);
    }
}
