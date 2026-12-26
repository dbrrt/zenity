//! Light from rectangles. What matt surfaces scatter is exact. Highlights are close: they use the same formula on
//! a rectangle that is stretched around the mirrored direction, in the way of Heitz and others, "Real-Time
//! Polygonal-Light Shading with Linearly Transformed Cosines", but with one width instead of tables.
//! shader.wgsl does the same.

const std = @import("std");
const Vec3 = @import("math.zig").Vec3;
const AreaLight = @import("scene.zig").AreaLight;
const Brdf = @import("shading.zig").Brdf;

/// What `b` sends to the eye from a point at `position`.
pub fn reflect(b: Brdf, position: Vec3, l: AreaLight) Vec3 {
    const c = l.corners();
    const to_center = l.position.sub(position);
    if (l.normal().dot(to_center) >= 0) return .zero;
    var relative: [4]Vec3 = undefined;
    for (&relative, c) |*o, p| o.* = p.sub(position);
    const seen = clip(4, relative, 4, b.normal);
    if (seen.len == 0) return .zero;
    const scattered = b.scatter(cosineShare(seen, b.normal));
    if (!b.physical) return scattered.mul(l.color);

    // Rough surfaces send most light not quite in the mirrored direction, but closer to the normal.
    const mirrored = b.normal.scale(2 * b.normal.dot(b.to_eye)).sub(b.to_eye);
    const smooth = 1 - b.a;
    const axis = b.normal.lerp(mirrored, smooth * (@sqrt(smooth) + b.a)).normalize();
    const narrow = (1 + b.a) / (2 * b.a);
    var stretched = seen;
    for (stretched.points[0..seen.len]) |*p| p.* = p.scale(narrow).add(axis.scale(p.dot(axis) * (1 - narrow)));
    const highlight = cosineShare(clip(5, stretched.points[0..5].*, seen.len, axis), axis);
    const fresnel = b.fresnelAt(std.math.clamp(b.to_eye.dot(b.to_eye.add(to_center.normalize()).normalize()), 0, 1));
    return scattered.mul(Vec3.one.sub(fresnel)).add(b.ambientSpecular().scale(highlight)).mul(l.color);
}

/// A polygon with at most as many corners as cutting off two sides of a rectangle can leave.
const Polygon = struct { points: [6]Vec3 = @splat(.zero), len: usize = 0 };

/// The part on the side that `normal` points to of a plane through the origin.
fn clip(comptime most: usize, points: [most]Vec3, len: usize, normal: Vec3) Polygon {
    var out: Polygon = .{};
    for (0..len) |i| {
        const a = points[i];
        const b = points[if (i + 1 == len) 0 else i + 1];
        const da, const db = .{ a.dot(normal), b.dot(normal) };
        if (da > 0) {
            out.points[out.len] = a;
            out.len += 1;
        }
        if ((da > 0) != (db > 0) and out.len < 6) {
            out.points[out.len] = a.lerp(b, da / (da - db));
            out.len += 1;
        }
    }
    return out;
}

/// The share of all light from above, weighted by the cosine to `axis`, that a polygon seen from the origin has.
/// After Lambert.
fn cosineShare(p: Polygon, axis: Vec3) f32 {
    var sum: f32 = 0;
    for (0..p.len) |i| {
        const a = p.points[i].normalize();
        const b = p.points[if (i + 1 == p.len) 0 else i + 1].normalize();
        const cross = a.cross(b);
        const sin = cross.length();
        // The angle over its sine, which is 1 for small ones.
        const angle = if (sin > 1e-4) std.math.atan2(sin, a.dot(b)) / sin else 1;
        sum += cross.dot(axis) * angle;
    }
    return @min(1, @abs(sum) / std.math.tau);
}

const testing = std.testing;

/// The same by brute force.
fn integrate(b: Brdf, position: Vec3, l: AreaLight) Vec3 {
    const c = l.corners();
    const steps = 160;
    var sum: Vec3 = .zero;
    for (0..steps) |i| for (0..steps) |j| {
        const u = (@as(f32, @floatFromInt(i)) + 0.5) / steps;
        const v = (@as(f32, @floatFromInt(j)) + 0.5) / steps;
        const offset = c[0].lerp(c[1], u).lerp(c[3].lerp(c[2], u), v).sub(position);
        const d = offset.normalize();
        sum = sum.add(b.reflect(d).scale(@max(0, -l.normal().dot(d)) / offset.dot(offset)));
    };
    return sum.mul(l.color).scale(l.size[0] * l.size[1] / (std.math.pi * steps * steps));
}

test "rectangles light surfaces as much as the sum of their parts" {
    const lights = [_]AreaLight{
        .{ .position = .init(0, 2, 0), .rotation = .fromAxisAngle(.init(1, 0, 0), std.math.pi / 2.0), .size = .{ 2, 1 } },
        // Partly below the horizon.
        .{ .position = .init(2, 0.3, -1), .rotation = .fromAxisAngle(.init(0, 1, 0), -1), .size = .{ 3, 2 } },
        .{ .position = .init(-1, 1, 1), .rotation = .lookRotation(.init(-1, 1, 1), .init(0, 1, 0)), .size = .{ 1, 1 }, .color = .init(3, 2, 1) },
    };
    const eye = Vec3.init(1, 1, 0).normalize();
    for (lights) |l| for ([_]Vec3{ .zero, .init(0.5, 0, 0.3), .init(-0.4, 0, -0.8) }) |p| {
        const matt: Brdf = .init(.{}, .init(0.5, 0.6, 0.7), 0, 1, .init(0, 1, 0), eye);
        const expected = integrate(matt, p, l);
        try testing.expect(expected.y > 0.01);
        try testing.expect(reflect(matt, p, l).distance(expected) < 0.01 * expected.length());
        for ([_]f32{ 0.3, 0.5, 0.8, 1 }) |roughness| for ([_]f32{ 0, 1 }) |metallic| {
            const shiny: Brdf = .init(.{ .shading = .physical }, .splat(0.6), metallic, roughness, .init(0, 1, 0), eye);
            const sum = integrate(shiny, p, l);
            // Highlights are only close, above all at their edges.
            const most: f32 = if (metallic == 0) 0.05 else 0.25;
            const off = reflect(shiny, p, l).distance(sum) / l.color.length();
            if (off > most) {
                std.debug.print("roughness {d}, metallic {d}, at {any}: {any} instead of {any}\n", .{ roughness, metallic, p, reflect(shiny, p, l), sum });
                return error.TestUnexpectedResult;
            }
        };
    };
    // Nothing comes from behind.
    var turned = lights[0];
    turned.rotation = .fromAxisAngle(.init(1, 0, 0), -std.math.pi / 2.0);
    try testing.expectEqual(Vec3.zero, reflect(.init(.{}, .one, 0, 1, .init(0, 1, 0), eye), .zero, turned));
}

test "a mirror shows a rectangle as bright as it is" {
    const l: AreaLight = .{ .position = .init(-2, 2, 0), .rotation = .lookRotation(.init(-1, 1, 0), .init(0, 1, 0)), .size = .{ 2, 2 }, .color = .init(4, 3, 2) };
    const steel: Brdf = .init(.{ .shading = .physical }, .one, 1, 0.05, .init(0, 1, 0), Vec3.init(1, 1, 0).normalize());
    try testing.expect(reflect(steel, .zero, l).distance(l.color) < 0.3);
    try testing.expect(reflect(steel, .init(6, 0, 0), l).length() < 0.05);
}
