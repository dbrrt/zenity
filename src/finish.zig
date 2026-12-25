//! What happens to a finished image between linear light and the screen. Mirrored in finish.wgsl.

const std = @import("std");
const Vec3 = @import("math.zig").Vec3;
const Framebuffer = @import("Framebuffer.zig");

pub const Finish = struct {
    /// Multiplies all light.
    exposure: f32 = 1,
    tone_mapping: ToneMapping = .neutral,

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
    }
};

/// The brightest light that an image keeps.
pub const max_light = 65000;

/// Turns linear light into the pixels to show.
pub fn apply(f: Finish, colors: []const Vec3, out: []Framebuffer.Pixel) void {
    for (colors, out) |c, *p| p.* = Framebuffer.encode(finish(f, c));
}

fn finish(f: Finish, light: Vec3) Vec3 {
    return toneMap(f.tone_mapping, light.scale(f.exposure));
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
    apply(.{ .exposure = 0.25, .tone_mapping = .none }, &.{.init(4, 2, 0)}, &out);
    try testing.expectEqual(Framebuffer.encode(.init(1, 0.5, 0)), out[0]);
}
