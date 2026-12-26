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
/// Linear RGB, which may exceed 1, row by row from the top left. The last value is unused. The
/// image is followed by smaller ones, each half the size, that show it mirrored by ever rougher
/// surfaces.
pixels: []const [4]f16,
/// How many images `pixels` holds. The last one is for a roughness of 1.
levels: u32 = 1,
/// What a matt white surface shows when lit by the environment, as spherical harmonics of its
/// normal. See `irradiance`.
harmonics: [9]Vec3 = @splat(.zero),

pub const Error = error{InvalidEnvironment} || Allocator.Error;

/// Takes linear colours. They are copied.
pub fn init(gpa: Allocator, width: u32, height: u32, colors: []const Vec3) Error!Environment {
    if (width == 0 or height == 0 or width > max_size or height > max_size) return error.InvalidEnvironment;
    if (colors.len != @as(usize, width) * height) return error.InvalidEnvironment;
    for (colors) |c| if (!c.isFinite() or @min(c.x, c.y, c.z) < 0) return error.InvalidEnvironment;
    var e: Environment = .{
        .width = width,
        .height = height,
        .pixels = undefined,
        // Down to about 8 pixels across, which is enough for the roughest surfaces.
        .levels = std.math.clamp(std.math.log2_int(u32, @max(width, height)) -| 2, 1, 7),
        .harmonics = project(width, height, colors),
    };
    const last = e.level(e.levels - 1);
    const pixels = try gpa.alloc([4]f16, last.start + @as(usize, last.width) * last.height);
    errdefer gpa.free(pixels);
    for (pixels[0..colors.len], colors) |*p, c| p.* = pack(c);
    if (e.levels > 1) try e.blur(gpa, colors, pixels);
    e.pixels = pixels;
    return e;
}

pub fn level(e: Environment, index: u32) Texture.Level {
    return (Texture{ .width = e.width, .height = e.height, .pixels = &.{} }).level(index);
}

/// An image while levels are being made.
const Source = struct {
    width: u32,
    height: u32,
    colors: []const Vec3,

    pub fn pixel(s: Source, x: f32, y: f32) Vec3 {
        return s.colors[wrapIndex(s.width, s.height, x, y)];
    }
};

/// Fills every level but the first.
fn blur(e: Environment, gpa: Allocator, colors: []const Vec3, pixels: [][4]f16) Allocator.Error!void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    // Plainly averaged sizes. Reading these where samples are far apart prevents noise.
    var sources: std.ArrayList(Source) = .empty;
    try sources.append(arena.allocator(), .{ .width = e.width, .height = e.height, .colors = colors });
    while (true) {
        const from = sources.items[sources.items.len - 1];
        if (from.width <= 4 or from.height <= 2) break;
        const to = try arena.allocator().alloc(Vec3, @as(usize, from.width / 2) * (from.height / 2));
        for (to, 0..) |*c, i| {
            const x = i % (from.width / 2) * 2;
            const y = i / (from.width / 2) * 2;
            const top = from.colors[y * from.width + x].add(from.colors[y * from.width + x + 1]);
            const bottom = from.colors[(y + 1) * from.width + x].add(from.colors[(y + 1) * from.width + x + 1]);
            c.* = top.add(bottom).scale(0.25);
        }
        try sources.append(arena.allocator(), .{ .width = from.width / 2, .height = from.height / 2, .colors = to });
    }

    const pixel_angle = 4 * std.math.pi / @as(f32, @floatFromInt(colors.len));
    for (1..e.levels) |i| {
        const out = e.level(@intCast(i));
        const roughness = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(e.levels - 1));
        const samples = makeSamples(roughness, pixel_angle, @floatFromInt(sources.items.len - 1));
        for (0..out.height) |y| for (0..out.width) |x| {
            const z = uvToDirection(.{
                (@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(out.width)),
                (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(out.height)),
            });
            const side = z.perpendicular();
            const other = z.cross(side);
            var sum: Vec3 = .zero;
            var total: f32 = 0;
            for (samples) |s| {
                const d = side.scale(s.direction.x).add(other.scale(s.direction.y)).add(z.scale(s.direction.z));
                const source = sources.items[s.source];
                sum = sum.add(sampleImage(source, source.width, source.height, d).scale(s.direction.z));
                total += s.direction.z;
            }
            pixels[out.start + y * out.width + x] = pack(sum.scale(1 / total));
        };
    }
}

const Sample = struct {
    /// Where light comes from when the mirrored direction is +Z. Zero if from below the surface.
    direction: Vec3,
    source: usize,
};

/// Directions as they are mirrored by a surface seen straight on, evenly by share of light.
fn makeSamples(roughness: f32, pixel_angle: f32, last_source: f32) [64]Sample {
    var out: [64]Sample = undefined;
    const a = roughness * roughness;
    for (&out, 0..) |*s, i| {
        // A Hammersley point set covers the unit square more evenly than random numbers.
        const u = (@as(f32, @floatFromInt(i)) + 0.5) / out.len;
        const v = @as(f32, @floatFromInt(@bitReverse(@as(u32, @intCast(i))))) / (1 << 32);
        const cos2 = (1 - v) / (1 + (a * a - 1) * v);
        const cos = @sqrt(cos2);
        const sin = @sqrt(1 - cos2);
        // Mirroring +Z about the microfacet doubles its angle.
        const down = 2 * cos * sin;
        const direction: Vec3 = .init(down * @cos(std.math.tau * u), down * @sin(std.math.tau * u), @max(0, 2 * cos2 - 1));
        const d = cos2 * (a * a - 1) + 1;
        const density = a * a / (std.math.pi * d * d) / 4;
        const sample_angle = 1 / (@as(f32, out.len) * density);
        const source = std.math.clamp(0.5 * @log2(sample_angle / pixel_angle), 0, last_source);
        s.* = .{ .direction = direction, .source = @intFromFloat(@round(source)) };
    }
    return out;
}

/// The nine lowest spherical harmonics, without their constant factors.
pub fn basis(n: Vec3) [9]f32 {
    return .{ 1, n.y, n.z, n.x, n.x * n.y, n.y * n.z, 3 * n.z * n.z - 1, n.x * n.z, n.x * n.x - n.y * n.y };
}

/// Turns the mean of light times `basis` over all directions into `harmonics`: the squares of the usual constant
/// factors, times how much of each order is left after averaging over a hemisphere weighted by the cosine
/// (1, 2/3 and 1/4).
pub const factors = [9]f64{ 1, 2, 2, 2, 15.0 / 4.0, 15.0 / 4.0, 5.0 / 16.0, 15.0 / 4.0, 15.0 / 16.0 };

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

/// The colour in a direction of length 1, as a surface of this roughness mirrors it.
pub fn sample(e: Environment, d: Vec3, roughness: f32) Vec3 {
    const lod = roughness * @as(f32, @floatFromInt(e.levels - 1));
    const low = @floor(lod);
    const a = e.sampleLevel(@intFromFloat(low), d);
    return if (lod == low) a else a.lerp(e.sampleLevel(@intFromFloat(low + 1), d), lod - low);
}

fn sampleLevel(e: Environment, index: u32, d: Vec3) Vec3 {
    const l = e.level(index);
    const View = struct {
        level: Texture.Level,
        pixels: []const [4]f16,

        pub fn pixel(v: @This(), x: f32, y: f32) Vec3 {
            const p = v.pixels[wrapIndex(v.level.width, v.level.height, x, y)];
            return .init(p[0], p[1], p[2]);
        }
    };
    return sampleImage(View{ .level = l, .pixels = e.pixels[l.start..] }, l.width, l.height, d);
}

fn sampleImage(image: anytype, width: u32, height: u32, d: Vec3) Vec3 {
    const uv = directionToUv(d);
    const x = uv[0] * @as(f32, @floatFromInt(width)) - 0.5;
    const y = uv[1] * @as(f32, @floatFromInt(height)) - 0.5;
    const x0 = @floor(x);
    const y0 = @floor(y);
    const top = image.pixel(x0, y0).lerp(image.pixel(x0 + 1, y0), x - x0);
    const bottom = image.pixel(x0, y0 + 1).lerp(image.pixel(x0 + 1, y0 + 1), x - x0);
    return top.lerp(bottom, y - y0);
}

/// Goes round sideways, and stops at the top and bottom.
fn wrapIndex(width: u32, height: u32, x: f32, y: f32) usize {
    const column: usize = @intCast(@mod(std.math.lossyCast(i64, x), width));
    const row: usize = @intCast(std.math.clamp(std.math.lossyCast(i64, y), 0, @as(i64, height) - 1));
    return row * width + column;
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
    const c = e.sample(.init(0, 0, 1), 0);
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

test "rough reflections match a sum over the highlight model" {
    const Brdf = @import("shading.zig").Brdf;
    const gpa = testing.allocator;
    var colors: [64 * 32]Vec3 = undefined;
    for (&colors, 0..) |*c, i| {
        const d = uvToDirection(.{ (@as(f32, @floatFromInt(i % 64)) + 0.5) / 64, (@as(f32, @floatFromInt(i / 64)) + 0.5) / 32 });
        c.* = .init(1, if (d.x > 0) 1 else 0, @max(0, d.y * d.y * d.y));
    }
    const e: Environment = try .init(gpa, 64, 32, &colors);
    defer e.deinit(gpa);
    try testing.expectEqual(4, e.levels);
    for ([_]f32{ 1.0 / 3.0, 2.0 / 3.0, 1 }) |roughness| for ([_]Vec3{ .init(0.6, 0, -0.8), .init(0, 1, 0), .init(-0.6, 0.8, 0) }) |n| {
        // Seen straight on, by a perfect metal.
        const brdf: Brdf = .init(.{ .shading = .physical }, .one, 1, roughness, n, n);
        var sum: Vec3 = .zero;
        var total: f32 = 0;
        for (colors, 0..) |c, i| {
            const v = (@as(f32, @floatFromInt(i / 64)) + 0.5) / 32;
            const d = uvToDirection(.{ (@as(f32, @floatFromInt(i % 64)) + 0.5) / 64, v });
            const weight = brdf.reflect(d).x * @sin(v * std.math.pi);
            sum = sum.add(c.scale(weight));
            total += weight;
        }
        const actual = e.sample(n, roughness);
        try testing.expectApproxEqAbs(1, actual.x, 0.01);
        try testing.expect(actual.distance(sum.scale(1 / total)) < 0.12);
    };
}

fn makeAndFree(gpa: Allocator) !void {
    (try init(gpa, 16, 8, &@as([128]Vec3, @splat(.one)))).deinit(gpa);
}

test "nothing leaks when allocation fails" {
    try testing.checkAllAllocationFailures(testing.allocator, makeAndFree, .{});
}
