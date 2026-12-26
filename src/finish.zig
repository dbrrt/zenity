//! What happens to a finished image between linear light and the screen. Mirrored in finish.wgsl.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Vec3 = @import("math.zig").Vec3;
const Framebuffer = @import("Framebuffer.zig");
const parallel = @import("parallel.zig");

pub const Finish = struct {
    /// Multiplies all light.
    exposure: f32 = 1,
    tone_mapping: ToneMapping = .neutral,
    /// The share of light, from 0 to 1, that spreads into a wide glow around where it comes from.
    /// Shows best around things much brighter than white.
    bloom: f32 = 0,
    /// Multiplied with all light.
    tint: Vec3 = .one,
    /// 0 for greys only, 1 for no change.
    saturation: f32 = 1,
    /// Above 1, what is brighter than middle grey gets brighter, and the rest darker.
    contrast: f32 = 1,
    /// How much darker the corners are, from 0 to 1.
    vignette: f32 = 0,

    pub const ToneMapping = enum(u32) {
        /// Cuts off what is brighter than white.
        none,
        /// Khronos' curve for showing products: only changes bright colours, and keeps their hue.
        neutral,
        /// Like film: more contrast, and bright colours turn white.
        filmic,
    };

    pub fn validate(f: Finish) error{InvalidFinish}!void {
        if (!(f.exposure >= 0 and std.math.isFinite(f.exposure))) return error.InvalidFinish;
        for ([_]f32{ f.bloom, f.vignette }) |v| if (!(v >= 0 and v <= 1)) return error.InvalidFinish;
        for ([_]f32{ f.saturation, f.contrast, f.tint.x, f.tint.y, f.tint.z }) |v| {
            if (!(v >= 0 and v <= 100)) return error.InvalidFinish;
        }
    }
};

/// The brightest light that an image keeps.
pub const max_light = 65000;

/// Turns linear light into the pixels to show.
pub fn apply(gpa: Allocator, threads: usize, f: Finish, width: u32, height: u32, colors: []const Vec3, out: []Framebuffer.Pixel) Allocator.Error!void {
    const light: Image = .{ .width = width, .height = height, .colors = colors };
    const glow: ?Image = if (f.bloom > 0) try spread(gpa, threads, light) else null;
    defer if (glow) |g| gpa.free(g.colors);
    parallel.fill(threads, Framebuffer.Pixel, out, struct {
        f: Finish,
        light: Image,
        glow: ?Image,

        pub fn at(c: @This(), i: usize) Framebuffer.Pixel {
            const u, const v = .{ center(i % c.light.width, c.light.width), center(i / c.light.width, c.light.height) };
            const own = c.light.colors[i];
            return Framebuffer.encode(finish(c.f, if (c.glow) |g| own.lerp(g.grown(u, v), c.f.bloom) else own, u, v));
        }
    }{ .f = f, .light = light, .glow = glow });
}

pub const max_bloom_levels = 6;

/// The size of each image that bloom uses, the largest first.
pub fn bloomSizes(width: u32, height: u32, buffer: *[max_bloom_levels][2]u32) []const [2]u32 {
    var size: [2]u32 = .{ width, height };
    for (buffer, 0..) |*out, i| {
        if (i > 0 and @min(size[0], size[1]) < 4) return buffer[0..i];
        size = .{ @max(1, size[0] / 2), @max(1, size[1] / 2) };
        out.* = size;
    }
    return buffer;
}

/// How much of each size's glow comes from the smaller sizes.
const bloom_spread = 0.7;

fn center(i: usize, size: u32) f32 {
    return (@as(f32, @floatFromInt(i)) + 0.5) / @as(f32, @floatFromInt(size));
}

const Image = struct {
    width: u32,
    height: u32,
    colors: []const Vec3,

    fn sample(m: Image, u: f32, v: f32) Vec3 {
        const x = std.math.clamp(u * @as(f32, @floatFromInt(m.width)) - 0.5, 0, @as(f32, @floatFromInt(m.width - 1)));
        const y = std.math.clamp(v * @as(f32, @floatFromInt(m.height)) - 0.5, 0, @as(f32, @floatFromInt(m.height - 1)));
        const x0: usize = @intFromFloat(x);
        const y0: usize = @intFromFloat(y);
        const x1 = @min(x0 + 1, m.width - 1);
        const y1 = @min(y0 + 1, m.height - 1);
        const fx = x - @floor(x);
        const top = m.colors[y0 * m.width + x0].lerp(m.colors[y0 * m.width + x1], fx);
        const bottom = m.colors[y1 * m.width + x0].lerp(m.colors[y1 * m.width + x1], fx);
        return top.lerp(bottom, y - @floor(y));
    }

    /// The mean of four places, each `distance` pixels away sideways and up or down.
    fn around(m: Image, u: f32, v: f32, distance: f32) Vec3 {
        const du = distance / @as(f32, @floatFromInt(m.width));
        const dv = distance / @as(f32, @floatFromInt(m.height));
        return m.sample(u - du, v - dv).add(m.sample(u + du, v - dv))
            .add(m.sample(u - du, v + dv)).add(m.sample(u + du, v + dv)).scale(0.25);
    }

    fn shrunk(m: Image, u: f32, v: f32) Vec3 {
        return m.around(u, v, 1);
    }

    fn grown(m: Image, u: f32, v: f32) Vec3 {
        return m.around(u, v, 0.5);
    }
};

/// A blurred image of half the size. The caller frees its colours.
fn spread(gpa: Allocator, threads: usize, light: Image) Allocator.Error!Image {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var buffer: [max_bloom_levels][2]u32 = undefined;
    const sizes = bloomSizes(light.width, light.height, &buffer);
    var down: [max_bloom_levels][]Vec3 = undefined;
    var from = light;
    for (sizes, down[0..sizes.len]) |size, *to| {
        to.* = try arena.allocator().alloc(Vec3, @as(usize, size[0]) * size[1]);
        parallel.fill(threads, Vec3, to.*, struct {
            from: Image,
            size: [2]u32,

            pub fn at(c: @This(), i: usize) Vec3 {
                return c.from.shrunk(center(i % c.size[0], c.size[0]), center(i / c.size[0], c.size[1]));
            }
        }{ .from = from, .size = size });
        from = .{ .width = size[0], .height = size[1], .colors = to.* };
    }
    var level = sizes.len - 1;
    while (level > 0) {
        level -= 1;
        const size = sizes[level];
        parallel.fill(threads, Vec3, down[level], struct {
            own: []const Vec3,
            from: Image,
            size: [2]u32,

            pub fn at(c: @This(), i: usize) Vec3 {
                return c.own[i].lerp(c.from.grown(center(i % c.size[0], c.size[0]), center(i / c.size[0], c.size[1])), bloom_spread);
            }
        }{ .own = down[level], .from = from, .size = size });
        from = .{ .width = size[0], .height = size[1], .colors = down[level] };
    }
    from.colors = try gpa.dupe(Vec3, from.colors);
    return from;
}

const middle_grey = 0.18;

fn finish(f: Finish, light: Vec3, u: f32, v: f32) Vec3 {
    // The squared distance from the middle, scaled to 1 in the corners.
    const outwards = 2 * ((u - 0.5) * (u - 0.5) + (v - 0.5) * (v - 0.5));
    const shown = toneMap(f.tone_mapping, light.mul(f.tint).scale(f.exposure * (1 - f.vignette * outwards)));
    const grey = shown.dot(.init(0.2126, 0.7152, 0.0722));
    const graded = Vec3.splat(grey).lerp(shown, f.saturation).max(.zero);
    if (f.contrast == 1) return graded;
    var out = graded.toArray();
    for (&out) |*c| c.* = middle_grey * std.math.pow(f32, c.* / middle_grey, f.contrast);
    return .fromArray(out);
}

pub fn toneMap(curve: Finish.ToneMapping, c: Vec3) Vec3 {
    switch (curve) {
        .none => return c,
        .neutral => {
            const start = 0.8 - 0.04;
            const low = @min(c.x, c.y, c.z);
            const offset = if (low < 0.08) low - 6.25 * low * low else 0.04;
            const color = c.sub(.splat(offset));
            const peak = @max(color.x, color.y, color.z);
            if (peak < start) return color;
            const d = 1.0 - start;
            const new_peak = 1 - d * d / (peak + d - start);
            const g = 1 - 1 / (0.15 * (peak - new_peak) + 1);
            return color.scale(new_peak / peak).lerp(.splat(new_peak), g);
        },
        .filmic => {
            // Narkowicz's fit of the ACES curve.
            var out: [3]f32 = c.toArray();
            for (&out) |*v| v.* = (v.* * (2.51 * v.* + 0.03)) / (v.* * (2.43 * v.* + 0.59) + 0.14);
            return .fromArray(out);
        },
    }
}

const testing = std.testing;

test "curves rise steadily and stay displayable" {
    for (std.enums.values(Finish.ToneMapping)) |curve| {
        var last: f32 = -1;
        var x: f32 = 0;
        while (x < 100) : (x = x * 1.1 + 0.001) {
            const y = toneMap(curve, .splat(x)).x;
            try testing.expect(y >= last);
            if (curve != .none) try testing.expect(y <= 1.04);
            last = y;
        }
    }
    try testing.expect(toneMap(.neutral, .splat(10)).x > 0.95);
}

test "the neutral curve keeps ordinary colours apart from a small offset" {
    const c = toneMap(.neutral, .init(0.5, 0.3, 0.2));
    try testing.expectApproxEqAbs(0.46, c.x, 1e-6);
    try testing.expectApproxEqAbs(0.16, c.z, 1e-6);
}

test "exposure scales light" {
    var out: [1]Framebuffer.Pixel = undefined;
    try apply(testing.allocator, 1, .{ .exposure = 0.25, .tone_mapping = .none }, 1, 1, &.{.init(4, 2, 0)}, &out);
    try testing.expectEqual(Framebuffer.encode(.init(1, 0.5, 0)), out[0]);
}

test "bloom spreads light evenly and keeps its amount" {
    const gpa = testing.allocator;
    const size = 64;
    var colors: [size * size]Vec3 = @splat(.zero);
    // Four pixels around the middle.
    for ([_]usize{ 31 * size + 31, 31 * size + 32, 32 * size + 31, 32 * size + 32 }) |i| colors[i] = .splat(100);
    const glow = try spread(gpa, 1, .{ .width = size, .height = size, .colors = &colors });
    defer gpa.free(glow.colors);
    try testing.expectEqual(size / 2, glow.width);
    var sum: f32 = 0;
    for (glow.colors, 0..) |c, i| {
        sum += c.x * 4;
        const x = i % glow.width;
        const y = i / glow.width;
        try testing.expectApproxEqAbs(c.x, glow.colors[y * glow.width + glow.width - 1 - x].x, 1e-4);
        try testing.expectApproxEqAbs(c.x, glow.colors[x * glow.width + y].x, 1e-4);
    }
    try testing.expectApproxEqRel(400, sum, 0.05);
    // Far away there is still some.
    try testing.expect(glow.colors[16 * glow.width + 4].x > 0.001);
}

fn bloomOnce(gpa: Allocator) !void {
    var out: [35]Framebuffer.Pixel = undefined;
    const colors: [35]Vec3 = @splat(.init(0.5, 0.2, 0));
    try apply(gpa, 1, .{ .bloom = 0.5, .tone_mapping = .none }, 7, 5, &colors, &out);
    // An even image stays as it is.
    for (out) |p| try testing.expectEqual(Framebuffer.encode(colors[0]), p);
}

test "bloom handles odd sizes and frees everything when allocation fails" {
    try testing.checkAllAllocationFailures(testing.allocator, bloomOnce, .{});
}

test "grading" {
    const c: Vec3 = .init(0.5, 0.2, 0.1);
    const plain: Finish = .{ .tone_mapping = .none };
    try testing.expect(finish(plain, c, 0, 0).distance(c) < 1e-6);
    var f = plain;
    f.saturation = 0;
    const grey = finish(f, c, 0.5, 0.5);
    try testing.expectApproxEqAbs(grey.x, grey.z, 1e-6);
    f = plain;
    f.contrast = 2;
    try testing.expectApproxEqAbs(middle_grey, finish(f, .splat(middle_grey), 0.5, 0.5).x, 1e-6);
    try testing.expect(finish(f, c, 0.5, 0.5).x > 0.5 and finish(f, c, 0.5, 0.5).z < 0.1);
    f = plain;
    f.vignette = 0.5;
    f.tint = .init(1, 0, 1);
    try testing.expect(finish(f, c, 0.5, 0.5).distance(.init(0.5, 0, 0.1)) < 1e-6);
    try testing.expectApproxEqAbs(0.25, finish(f, c, 1, 0).x, 1e-6);
    f.vignette = 1.5;
    try testing.expectError(error.InvalidFinish, f.validate());
}
