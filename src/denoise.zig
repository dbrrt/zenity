//! Takes the noise out of traced pictures: averages pixels with those nearby that seem to show the same
//! surface and differ by no more than their noise. After Dammertz and others, "Edge-Avoiding À-Trous Wavelet
//! Transform", and Schied and others, "Spatiotemporal Variance-Guided Filtering".

const std = @import("std");
const Allocator = std.mem.Allocator;
const Vec3 = @import("math.zig").Vec3;
const parallel = @import("parallel.zig");

/// What is known about a pixel.
pub const Pixel = struct {
    light: Vec3,
    /// The average colour of the surfaces, which has little noise.
    color: Vec3 = .one,
    /// Their average normal.
    normal: Vec3 = .zero,
    /// How far, squared and on average, the brightness of `light` is off.
    variance: f32,
};

const passes = 5;

/// Replaces the light of each pixel. The rest of `pixels` is used up.
pub fn run(gpa: Allocator, threads: usize, width: u32, height: u32, pixels: []Pixel) Allocator.Error!void {
    std.debug.assert(pixels.len == @as(usize, width) * height);
    const other = try gpa.alloc(Pixel, pixels.len);
    defer gpa.free(other);
    // Without the colours of surfaces, their patterns are not in the way, nor do they get blurred.
    for (pixels) |*p| {
        const c = divisor(p.color);
        p.light = .init(p.light.x / c.x, p.light.y / c.y, p.light.z / c.z);
        const b = brightness(c);
        p.variance /= b * b;
    }
    var from = pixels;
    var to = other;
    for (0..passes) |i| {
        parallel.fill(threads, Pixel, to, Pass{ .width = width, .height = height, .from = from, .step = @as(i32, 1) << @intCast(i) });
        std.mem.swap([]Pixel, &from, &to);
    }
    for (pixels, from) |*p, f| {
        p.* = f;
        p.light = f.light.mul(divisor(f.color));
    }
}

fn divisor(c: Vec3) Vec3 {
    return c.max(.splat(0.01));
}

fn brightness(c: Vec3) f32 {
    return c.dot(.init(0.2126, 0.7152, 0.0722));
}

const Pass = struct {
    width: u32,
    height: u32,
    from: []const Pixel,
    step: i32,

    fn get(p: Pass, x: i32, y: i32) ?*const Pixel {
        if (x < 0 or y < 0 or x >= p.width or y >= p.height) return null;
        return &p.from[@as(usize, @intCast(y)) * p.width + @as(usize, @intCast(x))];
    }

    pub fn at(p: Pass, i: usize) Pixel {
        const x: i32 = @intCast(i % p.width);
        const y: i32 = @intCast(i / p.width);
        const own = &p.from[i];
        // The noise is itself only an estimate, so neighbours are asked too.
        var noise: f32 = 0;
        var around: f32 = 0;
        for ([_]i32{ -1, 0, 1 }) |dy| for ([_]i32{ -1, 0, 1 }) |dx| {
            const n = p.get(x + dx, y + dy) orelse continue;
            const w: f32 = @floatFromInt((2 - dx * dx) * (2 - dy * dy));
            noise += n.variance * w;
            around += w;
        };
        const tolerance = 1 / (4 * @sqrt(@max(0, noise / around)) + 1e-4);
        const own_brightness = brightness(own.light);
        var light: Vec3 = .zero;
        var variance: f32 = 0;
        var total: f32 = 0;
        const kernel = [_]f32{ 1.0 / 16.0, 1.0 / 4.0, 3.0 / 8.0, 1.0 / 4.0, 1.0 / 16.0 };
        for (kernel, 0..) |ky, j| for (kernel, 0..) |kx, k| {
            const n = p.get(x + (@as(i32, @intCast(k)) - 2) * p.step, y + (@as(i32, @intCast(j)) - 2) * p.step) orelse continue;
            const turn = n.normal.sub(own.normal);
            const tint = n.color.sub(own.color);
            const apart = @abs(brightness(n.light) - own_brightness) * tolerance + turn.dot(turn) * 24 + tint.dot(tint) * 60;
            const w = kx * ky * @exp(-apart);
            light = light.add(n.light.scale(w));
            variance += n.variance * w * w;
            total += w;
        };
        return .{ .light = light.scale(1 / total), .color = own.color, .normal = own.normal, .variance = variance / (total * total) };
    }
};

test "noise goes, while edges and patterns stay" {
    const testing = std.testing;
    const gpa = testing.allocator;
    const size = 48;
    var prng: std.Random.DefaultPrng = .init(3);
    var pixels: [size * size]Pixel = undefined;
    var truth: [size * size]Vec3 = undefined;
    const noise = 0.3;
    for (&pixels, &truth, 0..) |*p, *t, i| {
        const x, const y = .{ i % size, i / size };
        // Stripes on two walls, one of which is darker, and a shadow that only the light shows.
        const color: Vec3 = if (y / 3 % 2 == 0) .init(0.8, 0.2, 0.1) else .splat(0.5);
        const lit: f32 = if (x < size / 2) 1 else if (y < size / 2) 0.3 else 4;
        t.* = color.scale(lit);
        const own = 1 + noise * prng.random().floatNorm(f32);
        const b = brightness(t.*) * noise;
        p.* = .{ .light = t.scale(own), .color = color, .normal = if (x < size / 2) .init(1, 0, 0) else .init(0, 0, 1), .variance = b * b };
    }
    const before = distance(&pixels, &truth);
    try run(gpa, 3, size, size, &pixels);
    const after = distance(&pixels, &truth);
    try testing.expect(after < before * 0.3);
}

fn distance(pixels: []const Pixel, truth: []const Vec3) f32 {
    var sum: f32 = 0;
    for (pixels, truth) |p, t| {
        const d = p.light.sub(t).scale(1 / t.length());
        sum += d.dot(d);
    }
    return @sqrt(sum / @as(f32, @floatFromInt(pixels.len)));
}
