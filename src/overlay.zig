//! Draws rectangles over a finished picture. Mirrored by `rect_vertex` and `rect_fragment` in
//! shader.wgsl.

const std = @import("std");
const math = @import("math.zig");
const Vec3 = math.Vec3;
const Framebuffer = @import("Framebuffer.zig");
const Rect = @import("scene.zig").Rect;

pub fn draw(fb: *Framebuffer, rects: []const Rect) void {
    for (rects) |r| {
        const x0 = first(@max(r.min[0] - 1, r.clip[0]), fb.width);
        const x1 = first(@min(r.max[0] + 1, r.clip[2]), fb.width);
        const y0 = first(@max(r.min[1] - 1, r.clip[1]), fb.height);
        const y1 = first(@min(r.max[1] + 1, r.clip[3]), fb.height);
        if (x1 <= x0) continue;
        const size = [2]f32{ r.max[0] - r.min[0], r.max[1] - r.min[1] };
        if (!(size[0] > 0 and size[1] > 0)) continue;
        for (y0..@max(y0, y1)) |y| {
            for (fb.pixels[y * fb.width ..][x0..x1], x0..) |*pixel, x| {
                const p = [2]f32{ @as(f32, @floatFromInt(x)) + 0.5, @as(f32, @floatFromInt(y)) + 0.5 };
                var color = r.color;
                color[3] *= coverage(r, p);
                if (r.texture) |t| {
                    var uv: [2]f32 = undefined;
                    for (&uv, p, r.min, size, r.uv_min, r.uv_max) |*o, at, low, length, from, to| {
                        o.* = std.math.lerp(from, to, std.math.clamp((at - low) / length, 0, 1));
                    }
                    const texel = t.sample(uv[0], uv[1], 0);
                    for (&color, [4]f32{ texel.x, texel.y, texel.z, texel.w }) |*c, share| c.* *= share;
                }
                if (color[3] <= 0) continue;
                const over = Vec3.init(color[0], color[1], color[2]).min(.one);
                pixel.* = Framebuffer.encode(Framebuffer.decode(pixel.*).lerp(over, @min(1, color[3])));
            }
        }
    }
}

/// The first pixel whose centre is at or after `edge`.
fn first(edge: f32, limit: u32) usize {
    return @intFromFloat(std.math.clamp(@ceil(edge - 0.5), 0, @as(f32, @floatFromInt(limit))));
}

/// How much of the pixel at `p` is inside, judged by the distance to the edge.
fn coverage(r: Rect, p: [2]f32) f32 {
    const half = [2]f32{ (r.max[0] - r.min[0]) / 2, (r.max[1] - r.min[1]) / 2 };
    const radius = @min(r.radius, half[0], half[1]);
    const x = @abs(p[0] - r.min[0] - half[0]) - half[0] + radius;
    const y = @abs(p[1] - r.min[1] - half[1]) - half[1] + radius;
    const outside = @sqrt(@max(x, 0) * @max(x, 0) + @max(y, 0) * @max(y, 0));
    return std.math.clamp(0.5 - (outside + @min(@max(x, y), 0) - radius), 0, 1);
}

const testing = std.testing;

test "whole, partial, clipped and rounded rectangles" {
    var fb: Framebuffer = try .init(testing.allocator, 10, 10);
    defer fb.deinit(testing.allocator);
    draw(&fb, &.{
        .{ .min = .{ 1, 1 }, .max = .{ 3, 3 }, .color = .{ 1, 0, 0, 1 } },
        .{ .min = .{ 5, 1 }, .max = .{ 6.5, 2 } },
        .{ .min = .{ -5, 5 }, .max = .{ 50, 50 }, .color = .{ 0, 9, 0, 1 }, .clip = .{ 2, 6, 5, 50 } },
    });
    const none: Framebuffer.Pixel = .{ 0, 0, 0, 255 };
    try testing.expectEqual(none, fb.pixel(0, 1));
    try testing.expectEqual(.{ 255, 0, 0, 255 }, fb.pixel(1, 1));
    try testing.expectEqual(.{ 255, 0, 0, 255 }, fb.pixel(2, 2));
    try testing.expectEqual(none, fb.pixel(3, 2));
    try testing.expectEqual(.{ 255, 255, 255, 255 }, fb.pixel(5, 1));
    try testing.expectEqual(Framebuffer.encode(.splat(0.5)), fb.pixel(6, 1));
    try testing.expectEqual(none, fb.pixel(1, 6));
    try testing.expectEqual(none, fb.pixel(2, 5));
    try testing.expectEqual(.{ 0, 255, 0, 255 }, fb.pixel(2, 6));
    try testing.expectEqual(none, fb.pixel(5, 6));

    fb.clear(.zero);
    draw(&fb, &.{.{ .min = .{ 0, 0 }, .max = .{ 10, 10 }, .radius = 100 }});
    try testing.expectEqual(none, fb.pixel(0, 0));
    try testing.expectEqual(.{ 255, 255, 255, 255 }, fb.pixel(5, 1));
    try testing.expectEqual(.{ 255, 255, 255, 255 }, fb.pixel(2, 2));
}

test "text covers its pixels" {
    var fb: Framebuffer = try .init(testing.allocator, 12, 11);
    defer fb.deinit(testing.allocator);
    var rects: std.ArrayList(Rect) = .empty;
    defer rects.deinit(testing.allocator);
    try @import("text.zig").draw(testing.allocator, &rects, "Li", .{ 1, 0 }, @splat(1), Rect.everywhere, .{ .size = 10 });
    draw(&fb, rects.items);
    var out: [11 * 13]u8 = undefined;
    for (0..11) |y| {
        for (0..12) |x| out[y * 13 + x] = if (fb.pixel(@intCast(x), @intCast(y))[0] > 0) '#' else '.';
        out[y * 13 + 12] = '\n';
    }
    try testing.expectEqualStrings(
        \\............
        \\.#.....#....
        \\.#..........
        \\.#.....#....
        \\.#.....#....
        \\.#.....#....
        \\.#.....#....
        \\.#####.#....
        \\............
        \\............
        \\............
        \\
    , &out);
}
