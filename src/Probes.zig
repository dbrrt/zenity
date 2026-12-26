//! The ambient light at the points of a grid, for light that differs from place to place, such as in rooms and
//! under trees. Made by `trace.probes`. shader.wgsl does the same as `at`.

const std = @import("std");
const math = @import("math.zig");
const Vec3 = math.Vec3;
const Environment = @import("Environment.zig");
const Probes = @This();

/// The first probe, and the way to the next ones.
origin: Vec3,
spacing: Vec3,
/// Along X, Y and Z.
counts: [3]u32,
/// Along X first, then Y. Written by whoever made them; the GPU gets a copy.
probes: []const Probe,

/// `Environment.harmonics` of the light that arrives. `w` of the first is how much the probe counts, which is 0
/// inside of things.
pub const Probe = [9]math.Vec4;

pub const max_probes = 1 << 16;

pub fn deinit(p: Probes, gpa: std.mem.Allocator) void {
    gpa.free(p.probes);
}

pub fn validate(p: Probes) error{InvalidProbes}!void {
    if (!p.origin.isFinite() or !p.spacing.isFinite() or @min(p.spacing.x, p.spacing.y, p.spacing.z) <= 0) return error.InvalidProbes;
    var count: u64 = 1;
    for (p.counts) |c| {
        count *= c;
        if (count == 0 or count > max_probes) return error.InvalidProbes;
    }
    if (count != p.probes.len) return error.InvalidProbes;
}

pub fn position(p: Probes, index: usize) Vec3 {
    const row = index / p.counts[0];
    const step: Vec3 = .init(@floatFromInt(index % p.counts[0]), @floatFromInt(row % p.counts[1]), @floatFromInt(row / p.counts[1]));
    return p.origin.add(step.mul(p.spacing));
}

/// The light on a white matt surface at `place`. Null if no probe near it counts.
pub fn at(p: Probes, place: Vec3, normal: Vec3) ?Vec3 {
    const relative = place.sub(p.origin);
    const inverse = p.inverseSpacing();
    var base: [3]f32 = undefined;
    var part: [3]f32 = undefined;
    for (&base, &part, relative.toArray(), inverse.toArray(), p.counts) |*b, *f, r, i, count| {
        const last: f32 = @floatFromInt(count - 1);
        const x = @min(last, @max(0, r * i));
        b.* = @floor(@min(x, @max(0, last - 1)));
        f.* = x - b.*;
    }
    const basis = Environment.basis(normal);
    var sum: Vec3 = .zero;
    var total: f32 = 0;
    for (0..8) |corner| {
        var weight: f32 = 1;
        var cell: [3]f32 = undefined;
        for (&cell, base, part, 0..) |*c, b, f, axis| {
            const next: f32 = @floatFromInt(corner >> @intCast(axis) & 1);
            c.* = b + next;
            weight *= if (next == 1) f else 1 - f;
        }
        if (weight == 0) continue;
        const x: usize, const y: usize, const z: usize = .{ @intFromFloat(cell[0]), @intFromFloat(cell[1]), @intFromFloat(cell[2]) };
        const probe = &p.probes[(z * p.counts[1] + y) * p.counts[0] + x];
        // Probes behind the surface likely stand in other light.
        const towards = Vec3.fromArray(cell).mul(p.spacing).sub(relative).normalize();
        const front = 0.5 + 0.5 * towards.dot(normal);
        weight *= probe[0].w * (front * front + 0.05);
        for (probe, basis) |h, b| sum = sum.add(h.xyz().scale(b * weight));
        total += weight;
    }
    return if (total > 1e-6) sum.scale(1 / total).max(.zero) else null;
}

pub fn inverseSpacing(p: Probes) Vec3 {
    return .init(1 / p.spacing.x, 1 / p.spacing.y, 1 / p.spacing.z);
}

const testing = std.testing;

test "light changes evenly between probes, and those inside of things do not count" {
    var probes: [8]Probe = @splat(@splat(.init(0, 0, 0, 0)));
    for (&probes, 0..) |*p, i| p[0] = .init(@floatFromInt(i & 1), 1, 0, 1);
    var p: Probes = .{ .origin = .zero, .spacing = .splat(2), .counts = .{ 2, 2, 2 }, .probes = &probes };
    try p.validate();
    var last: f32 = -1;
    for (0..11) |i| {
        const c = p.at(.init(0.2 * @as(f32, @floatFromInt(i)), 1, 1), .init(0, 1, 0)).?;
        try testing.expect(c.x > last);
        try testing.expectApproxEqAbs(1, c.y, 1e-6);
        last = c.x;
    }
    try testing.expectEqual(0, p.at(.init(-50, 1, 1), .init(0, 1, 0)).?.x);
    try testing.expectEqual(1, p.at(.init(50, 1, 1), .init(0, 1, 0)).?.x);
    for (0..4) |i| probes[2 * i][0].w = 0;
    try testing.expectApproxEqAbs(1, p.at(.init(0.1, 1, 1), .init(0, 1, 0)).?.x, 1e-6);
    try testing.expectEqual(null, p.at(.init(0, 1, 1), .init(0, 1, 0)));
    try testing.expectEqual(Vec3.init(2, 0, 2), p.position(5));
    p.counts = .{ 2, 2, 3 };
    try testing.expectError(error.InvalidProbes, p.validate());
    p.counts = .{ 0, 2, 2 };
    try testing.expectError(error.InvalidProbes, p.validate());
}
