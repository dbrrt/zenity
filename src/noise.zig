//! Random values that change smoothly through space. The same place and seed always give the same
//! value.

const std = @import("std");
const Vec3 = @import("math.zig").Vec3;

/// Hills and valleys about 1 apart, from -1 to 1. It is 0 at whole numbers.
pub fn smooth(p: Vec3, seed: u32) f32 {
    const cell = [3]f32{ @floor(p.x), @floor(p.y), @floor(p.z) };
    const f = [3]f32{ p.x - cell[0], p.y - cell[1], p.z - cell[2] };
    var values: [8]f32 = undefined;
    for (&values, 0..) |*v, i| {
        const corner = [3]f32{ @floatFromInt(i & 1), @floatFromInt(i >> 1 & 1), @floatFromInt(i >> 2) };
        const h = hash(.{ cell[0] + corner[0], cell[1] + corner[1], cell[2] + corner[2] }, seed);
        const d = [3]f32{ f[0] - corner[0], f[1] - corner[1], f[2] - corner[2] };
        // One of 12 directions, towards the edges of a cube.
        const axis = h % 3;
        const a = d[(axis + 1) % 3];
        const b = d[(axis + 2) % 3];
        v.* = (if (h & 0x100 == 0) a else -a) + (if (h & 0x200 == 0) b else -b);
    }
    const u, const v, const w = .{ fade(f[0]), fade(f[1]), fade(f[2]) };
    const near = std.math.lerp(std.math.lerp(values[0], values[1], u), std.math.lerp(values[2], values[3], u), v);
    const far = std.math.lerp(std.math.lerp(values[4], values[5], u), std.math.lerp(values[6], values[7], u), v);
    return std.math.clamp(std.math.lerp(near, far, w), -1, 1);
}

pub const Layers = struct {
    seed: u32 = 0,
    count: u32 = 5,
    /// How much finer each layer is than the one before.
    finer: f32 = 2,
    /// How much weaker.
    weaker: f32 = 0.5,
    /// Turns valleys into sharp ridges.
    ridges: bool = false,
};

/// Adds up ever finer noise, as in clouds and mountains. From -1 to 1.
pub fn layered(p: Vec3, o: Layers) f32 {
    var sum: f32 = 0;
    var total: f32 = 0;
    var scale: f32 = 1;
    var strength: f32 = 1;
    for (0..o.count) |i| {
        // Moving each layer keeps them from all being 0 at the same places.
        const at = p.scale(scale).add(.splat(@as(f32, @floatFromInt(i)) * 17.37));
        const v = smooth(at, o.seed +% @as(u32, @intCast(i)));
        sum += strength * (if (o.ridges) 1 - 2 * @abs(v) else v);
        total += strength;
        scale *= o.finer;
        strength *= o.weaker;
    }
    return if (total > 0) sum / total else 0;
}

pub const Cells = struct {
    /// How far the nearest two points are.
    nearest: f32,
    second: f32,
    /// A number for the cell of the nearest point.
    id: u32,
};

/// Splits space into cells around random points, as in stone and skin. There is about one point in
/// each unit cube.
pub fn cells(p: Vec3, seed: u32) Cells {
    const cell = [3]f32{ @floor(p.x), @floor(p.y), @floor(p.z) };
    var out: Cells = .{ .nearest = std.math.inf(f32), .second = std.math.inf(f32), .id = 0 };
    for (0..125) |i| {
        // Usually a point in the next cubes is nearest, but the second nearest can be further away.
        const at = [3]f32{
            cell[0] + @as(f32, @floatFromInt(i % 5)) - 2,
            cell[1] + @as(f32, @floatFromInt(i / 5 % 5)) - 2,
            cell[2] + @as(f32, @floatFromInt(i / 25)) - 2,
        };
        const h = hash(at, seed);
        const point: Vec3 = .init(at[0] + part(h), at[1] + part(mix(h)), at[2] + part(mix(mix(h))));
        const d = p.distance(point);
        if (d < out.nearest) {
            out = .{ .nearest = d, .second = out.nearest, .id = h };
        } else out.second = @min(out.second, d);
    }
    return out;
}

fn fade(t: f32) f32 {
    return t * t * t * (t * (t * 6 - 15) + 10);
}

fn hash(at: [3]f32, seed: u32) u32 {
    var h = seed ^ 0x9e3779b9;
    for (at) |v| h = mix(h ^ @as(u32, @bitCast(std.math.lossyCast(i32, v))));
    return h;
}

fn mix(v: u32) u32 {
    var h = v +% 0x7f4a7c15;
    h = (h ^ h >> 16) *% 0x85ebca6b;
    h = (h ^ h >> 13) *% 0xc2b2ae35;
    return h ^ h >> 16;
}

/// From 0 to 1.
fn part(h: u32) f32 {
    return @as(f32, @floatFromInt(h >> 8)) / (1 << 24);
}

const testing = std.testing;

test "smooth noise has no jumps, no bias, and the whole range" {
    var sum: f64 = 0;
    var most: f32 = 0;
    const n = 20000;
    for (0..n) |i| {
        const t: f32 = @floatFromInt(i);
        const p: Vec3 = .init(t * 0.0437 - 300, t * 0.0211, t * 0.0173 - 99);
        const v = smooth(p, 3);
        const next = smooth(p.add(.init(1e-3, 1e-3, -1e-3)), 3);
        try testing.expect(@abs(v - next) < 0.01);
        sum += v;
        most = @max(most, @abs(v));
    }
    try testing.expect(@abs(sum / n) < 0.02);
    try testing.expect(most > 0.75 and most <= 1);
    try testing.expectEqual(0, smooth(.init(3, -7, 12), 1));
    try testing.expect(smooth(.splat(0.4), 1) != smooth(.splat(0.4), 2));
    // The same on every machine.
    try testing.expectApproxEqAbs(0.5679631, smooth(.init(0.5, 0.25, 0.75), 7), 1e-6);
    try testing.expectApproxEqAbs(0.28496912, smooth(.init(-10.3, 4.9, 77.1), 8), 1e-5);
}

test "layers stay in range" {
    for (0..2000) |i| {
        const p: Vec3 = .splat(@as(f32, @floatFromInt(i)) * 0.31);
        for ([_]bool{ false, true }) |ridges| try testing.expect(@abs(layered(p, .{ .ridges = ridges })) <= 1);
    }
    try testing.expectEqual(0, layered(.one, .{ .count = 0 }));
}

test "cells know their nearest points" {
    var ids: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer ids.deinit(testing.allocator);
    for (0..1000) |i| {
        const x: f32 = @as(f32, @floatFromInt(i)) * 0.01;
        const c = cells(.init(x, 0.5, 0.5), 1);
        try testing.expect(c.nearest <= c.second and c.nearest < 1.8);
        // The distance cannot change faster than the place.
        try testing.expect(@abs(c.nearest - cells(.init(x + 0.01, 0.5, 0.5), 1).nearest) < 0.0101);
        try ids.put(testing.allocator, c.id, {});
    }
    try testing.expect(ids.count() > 7 and ids.count() < 30);
}
