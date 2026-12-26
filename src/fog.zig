//! What fog hides, and the light that it scatters around lamps. shader.wgsl does the same.

const std = @import("std");
const Vec3 = @import("math.zig").Vec3;
const scene_mod = @import("scene.zig");
const Fog = scene_mod.Fog;
const PointLight = scene_mod.PointLight;

/// How thick the fog is at a height, where 1 stands for `density`.
fn thickness(f: Fog, y: f32) f32 {
    return @exp(@min(20, f.falloff * (f.height - y)));
}

/// The mean thickness between two heights.
fn meanThickness(f: Fog, a: f32, b: f32) f32 {
    const t = f.falloff * (b - a);
    if (@abs(t) < 0.01) return thickness(f, 0.5 * (a + b));
    return (thickness(f, a) - thickness(f, b)) / t;
}

/// The share of light that still arrives at `eye` from `point`.
pub fn clarity(f: Fog, eye: Vec3, point: Vec3) f32 {
    const x = eye.distance(point) * f.density * @max(0, meanThickness(f, eye.y, point.y));
    return @exp(-x * x);
}

/// Further than anything.
pub const far_away = 1e6;

/// The light of a lamp that fog sends to `eye`, looking up to `distance` along `d`, which has length 1.
pub fn glow(f: Fog, l: PointLight, eye: Vec3, d: Vec3, distance: f32) Vec3 {
    const o = eye.sub(l.position);
    // Where the lamp is closest, and how close.
    const middle = -o.dot(d);
    const h = @max(@max(0.01, l.radius), @sqrt(@max(0, o.dot(o) - middle * middle)));
    if (h >= l.range) return .zero;
    var start: f32 = 0;
    var end = distance;
    const fade = 1 / (l.range * l.range);
    if (fade > 0) {
        const half = @sqrt(l.range * l.range - h * h);
        start = @max(start, middle - half);
        end = @min(end, middle + half);
    }
    if (l.cone) |c| start, end = withinCone(c.direction.normalize(), @cos(c.outer_angle), o, d, start, end);
    if (!(start < end)) return .zero;
    const first = std.math.atan((start - middle) / h);
    const last = std.math.atan((end - middle) / h);
    var sum: Vec3 = .zero;
    if (l.cone) |c| {
        // Steps of equal angle, seen from the lamp, are close together near it.
        const step = (last - first) / steps;
        for (0..steps) |i| {
            const v = o.add(d.scale(middle + h * @tan(first + step * (@as(f32, @floatFromInt(i)) + 0.5))));
            sum = sum.add(c.tint(v.normalize()).scale(@max(0, 1 - v.dot(v) * fade)));
        }
        sum = sum.scale(step / h);
    } else sum = .splat((last - first) / h - (end - start) * fade);
    const place = eye.add(d.scale(std.math.clamp(middle, start, end)));
    return sum.mul(l.color).scale(@max(0, l.glow * f.density * thickness(f, l.position.y) * clarity(f, eye, place)));
}

const steps = 16;

/// The part of a line from `start` to `end` that lies in a cone, whose tip is at the origin.
fn withinCone(axis: Vec3, cos: f32, o: Vec3, d: Vec3, start: f32, end: f32) [2]f32 {
    const da = d.dot(axis);
    const oa = o.dot(axis);
    const a = da * da - cos * cos;
    const b = da * oa - d.dot(o) * cos * cos;
    const c = oa * oa - o.dot(o) * cos * cos;
    const root = @sqrt(@max(0, b * b - a * c));
    const divisor = if (@abs(a) < 1e-6) std.math.copysign(@as(f32, 1e-6), a) else a;
    const x = std.math.clamp((-b - root) / divisor, start, end);
    const y = std.math.clamp((-b + root) / divisor, start, end);
    // A cone is convex, so the parts inside are next to each other.
    const cuts = [4]f32{ start, @min(x, y), @max(x, y), end };
    var out: [2]f32 = .{ end, start };
    for (cuts[0..3], cuts[1..4]) |from, to| {
        const v = o.add(d.scale(0.5 * (from + to)));
        if (from < to and v.dot(axis) > cos * v.length()) out = .{ @min(out[0], from), @max(out[1], to) };
    }
    return out;
}

const testing = std.testing;

test "fog thins with height" {
    const flat: Fog = .{ .color = .one, .density = 0.1 };
    try testing.expectApproxEqAbs(@exp(-0.25), clarity(flat, .zero, .init(3, 4, 0)), 1e-6);
    const low: Fog = .{ .color = .one, .density = 0.1, .falloff = 0.7, .height = 1 };
    const pairs = [_][2]Vec3{ .{ .init(0, 2, 0), .init(5, 0.5, 3) }, .{ .init(0, 1, 0), .init(5, 1.001, 3) }, .{ .init(0, -2, 0), .init(1, 9, 1) } };
    for (pairs) |p| {
        var sum: f32 = 0;
        for (0..1000) |i| sum += thickness(low, p[0].lerp(p[1], (@as(f32, @floatFromInt(i)) + 0.5) / 1000).y) / 1000;
        const x = sum * 0.1 * p[0].distance(p[1]);
        try testing.expectApproxEqAbs(@exp(-x * x), clarity(low, p[0], p[1]), 1e-3);
        try testing.expectEqual(clarity(low, p[0], p[1]), clarity(low, p[1], p[0]));
    }
    // Far above and far below stay in range.
    try testing.expectEqual(0, clarity(low, .init(0, 5, 0), .init(0, -1e5, 0)));
    try testing.expect(clarity(low, .init(0, 50, 0), .init(0, 1e5, 0)) > 0.99);
}

test "the glow is the sum of the light along the way" {
    const f: Fog = .{ .color = .one, .density = 0.05 };
    const cone: PointLight.Cone = .{ .direction = .init(0.2, -1, 0.1), .inner_angle = 0.1, .outer_angle = 0.5 };
    const lamps = [_]PointLight{
        .{ .position = .init(0, 2, -5), .glow = 1 },
        .{ .position = .init(0, 2, -5), .glow = 2, .range = 4, .color = .init(1, 2, 3) },
        .{ .position = .init(0, 2, -5), .glow = 1, .cone = cone },
        .{ .position = .init(0, 2, -5), .glow = 1, .range = 3, .cone = cone },
        // The eye is inside.
        .{ .position = .init(0, 1.5, 0.2), .glow = 1, .range = 6, .cone = .{ .direction = .init(0, -1, -1), .outer_angle = 1.5 } },
        .{ .position = .init(0, 0, 1), .glow = 1, .cone = .{ .direction = .init(0, 0, -1), .outer_angle = 0.2 } },
    };
    var lit: usize = 0;
    for (lamps) |l| for ([_]Vec3{ .init(0, 0, -1), .init(0.05, 0.3, -1), .init(-0.2, 0.1, -1), .init(0, -0.3, -1) }) |towards| for ([_]f32{ 3, 30 }) |distance| {
        const d = towards.normalize();
        var sum: Vec3 = .zero;
        const count = 30000;
        for (0..count) |i| {
            const v = d.scale(distance * (@as(f32, @floatFromInt(i)) + 0.5) / count).sub(l.position);
            const strength = if (l.cone) |c| c.strength(v.normalize()) else 1;
            sum = sum.add(l.color.scale(strength * @max(0, 1 / v.dot(v) - 1 / (l.range * l.range)) * distance / count));
        }
        const middle = std.math.clamp(l.position.dot(d), 0, distance);
        const expected = sum.scale(l.glow * f.density);
        const found = glow(f, l, .zero, d, distance);
        // `glow` takes the fog in front from one place, which is not always the closest to the lamp.
        const hidden = clarity(f, .zero, d.scale(middle));
        lit += @intFromBool(expected.x > 1e-3);
        try testing.expect(found.length() <= expected.length() * 1.05 + 1e-4);
        try testing.expect(found.length() >= expected.length() * hidden * 0.7 - 1e-4);
        if (l.cone == null) try testing.expect(found.distance(expected.scale(hidden)) < 0.02 * expected.length() + 1e-4);
    };
    try testing.expect(lit > 25);
}
