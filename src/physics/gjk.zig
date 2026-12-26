//! The distance between two convex sets of points, by the method of Gilbert, Johnson and Keerthi.

const std = @import("std");
const Vec3 = @import("../math.zig").Vec3;

pub const Result = struct {
    /// 0 if they overlap.
    distance: f32,
    /// The nearest points, on the first set and on the second. Only useful if they do not overlap.
    a: Vec3,
    b: Vec3,
};

/// A corner of the difference between both sets.
const Corner = struct { a: Vec3, b: Vec3, w: Vec3, weight: f32 = 1 };

/// Between the smallest convex shapes around the points of each set.
pub fn distance(a: []const Vec3, b: []const Vec3) Result {
    var simplex: [4]Corner = undefined;
    simplex[0] = .{ .a = a[0], .b = b[0], .w = a[0].sub(b[0]) };
    var len: usize = 1;
    var nearest = simplex[0].w;
    var best = nearest.dot(nearest);
    for (0..40) |_| {
        const largest = blk: {
            var m: f32 = 0;
            for (simplex[0..len]) |c| m = @max(m, c.w.dot(c.w));
            break :blk m;
        };
        // The origin is inside, as far as numbers of this size can tell.
        if (len == 4 or best <= 1e-10 * largest or best == 0) return .{ .distance = 0, .a = simplex[0].a, .b = simplex[0].b };
        const away = nearest.negate();
        const pa = furthest(a, away);
        const pb = furthest(b, nearest);
        const w = pa.sub(pb);
        // No point is nearer to the origin than the plane through the nearest one.
        if (best - nearest.dot(w) <= 1e-6 * best) break;
        const seen = for (simplex[0..len]) |c| {
            if (std.meta.eql(c.w, w)) break true;
        } else false;
        if (seen) break;
        const before = simplex;
        const before_len = len;
        simplex[len] = .{ .a = pa, .b = pb, .w = w };
        len += 1;
        reduce(&simplex, &len);
        const next = combine(simplex[0..len], "w");
        const size = next.dot(next);
        if (len < 4 and size >= best) {
            // Rounding keeps it from getting better.
            simplex = before;
            len = before_len;
            break;
        }
        nearest = next;
        best = size;
    }
    return .{ .distance = @sqrt(best), .a = combine(simplex[0..len], "a"), .b = combine(simplex[0..len], "b") };
}

pub fn furthest(points: []const Vec3, direction: Vec3) Vec3 {
    var best = points[0];
    var most = best.dot(direction);
    for (points[1..]) |p| {
        const d = p.dot(direction);
        if (d > most) {
            most = d;
            best = p;
        }
    }
    return best;
}

fn combine(corners: []const Corner, comptime field: []const u8) Vec3 {
    var sum: Vec3 = .zero;
    for (corners) |c| sum = sum.add(@field(c, field).scale(c.weight));
    return sum;
}

/// Keeps the corners whose hull holds the point nearest to the origin, with their weights. All four
/// are kept if the origin is inside.
fn reduce(s: *[4]Corner, len: *usize) void {
    switch (len.*) {
        2 => reduceTo(s, len, &.{ 0, 1 }, &segment(s[0].w, s[1].w)),
        3 => reduceTo(s, len, &.{ 0, 1, 2 }, &triangle(s[0].w, s[1].w, s[2].w)),
        4 => {
            var best = std.math.inf(f32);
            var best_face: [3]usize = undefined;
            var best_weights: [3]f32 = undefined;
            var inside = true;
            for ([4][4]usize{ .{ 0, 1, 2, 3 }, .{ 0, 1, 3, 2 }, .{ 0, 2, 3, 1 }, .{ 1, 2, 3, 0 } }) |f| {
                const p, const q, const r, const other = .{ s[f[0]].w, s[f[1]].w, s[f[2]].w, s[f[3]].w };
                const n = q.sub(p).cross(r.sub(p));
                const side = other.sub(p).dot(n);
                // On the same side of the face as the fourth corner. A flat tetrahedron has no
                // inside.
                if (side != 0 and p.negate().dot(n) * side >= 0) continue;
                inside = false;
                const weights = triangle(p, q, r);
                const near = p.scale(weights[0]).add(q.scale(weights[1])).add(r.scale(weights[2]));
                if (near.dot(near) < best) {
                    best = near.dot(near);
                    best_face = f[0..3].*;
                    best_weights = weights;
                }
            }
            if (!inside) reduceTo(s, len, &best_face, &best_weights);
        },
        else => {},
    }
}

fn reduceTo(s: *[4]Corner, len: *usize, indices: []const usize, weights: []const f32) void {
    const old = s.*;
    len.* = 0;
    for (indices, weights) |i, w| {
        if (w <= 0) continue;
        s[len.*] = old[i];
        s[len.*].weight = w;
        len.* += 1;
    }
}

/// Weights of the point of a line nearest to the origin.
fn segment(a: Vec3, b: Vec3) [2]f32 {
    const ab = b.sub(a);
    const size = ab.dot(ab);
    const t = if (size > 0) std.math.clamp(-a.dot(ab) / size, 0, 1) else 0;
    return .{ 1 - t, t };
}

/// Weights of the point of a triangle nearest to the origin.
pub fn triangle(a: Vec3, b: Vec3, c: Vec3) [3]f32 {
    const ab = b.sub(a);
    const ac = c.sub(a);
    const d1, const d2 = .{ -ab.dot(a), -ac.dot(a) };
    if (d1 <= 0 and d2 <= 0) return .{ 1, 0, 0 };
    const d3, const d4 = .{ -ab.dot(b), -ac.dot(b) };
    if (d3 >= 0 and d4 <= d3) return .{ 0, 1, 0 };
    const d5, const d6 = .{ -ab.dot(c), -ac.dot(c) };
    if (d6 >= 0 and d5 <= d6) return .{ 0, 0, 1 };
    const vc = d1 * d4 - d3 * d2;
    if (vc <= 0 and d1 >= 0 and d3 <= 0) {
        const t = if (d1 - d3 > 0) d1 / (d1 - d3) else 0;
        return .{ 1 - t, t, 0 };
    }
    const vb = d5 * d2 - d1 * d6;
    if (vb <= 0 and d2 >= 0 and d6 <= 0) {
        const t = if (d2 - d6 > 0) d2 / (d2 - d6) else 0;
        return .{ 1 - t, 0, t };
    }
    const va = d3 * d6 - d5 * d4;
    if (va <= 0 and d4 - d3 >= 0 and d5 - d6 >= 0) {
        const sum = (d4 - d3) + (d5 - d6);
        const t = if (sum > 0) (d4 - d3) / sum else 0;
        return .{ 0, 1 - t, t };
    }
    const sum = va + vb + vc;
    return .{ va / sum, vb / sum, vc / sum };
}

const testing = std.testing;

test "known distances" {
    const cube = [_]Vec3{ .init(-1, -1, -1), .init(1, -1, -1), .init(-1, 1, -1), .init(1, 1, -1), .init(-1, -1, 1), .init(1, -1, 1), .init(-1, 1, 1), .init(1, 1, 1) };
    const Case = struct { points: []const Vec3, distance: f32 };
    for ([_]Case{
        .{ .points = &.{.init(3, 0.2, 0.3)}, .distance = 2 },
        .{ .points = &.{.init(3, 3, 0)}, .distance = @sqrt(8.0) },
        .{ .points = &.{ .init(2, -5, 0), .init(2, 5, 0) }, .distance = 1 },
        .{ .points = &.{ .init(5, 0, 0), .init(0, 5, 0), .init(5, 5, 9) }, .distance = 3.0 / @sqrt(2.0) },
        .{ .points = &.{.init(0.5, 0.5, 0.9)}, .distance = 0 },
        .{ .points = &.{ .init(-9, 0, 0), .init(9, 0.1, 0) }, .distance = 0 },
    }) |case| {
        const r = distance(&cube, case.points);
        try testing.expectApproxEqAbs(case.distance, r.distance, 1e-4);
        if (case.distance > 0) try testing.expectApproxEqAbs(r.distance, r.a.distance(r.b), 1e-4);
    }
}

test "never further than the best direction, and never nearer" {
    var prng: std.Random.DefaultPrng = .init(9);
    const random = prng.random();
    var separate: usize = 0;
    for (0..2000) |_| {
        var points: [2][6]Vec3 = undefined;
        for (&points, 0..) |*set, k| for (set) |*p| {
            p.* = .init(random.float(f32) + 0.6 * @as(f32, @floatFromInt(k)), random.float(f32), random.float(f32));
        };
        const r = distance(&points[0], &points[1]);
        if (r.distance < 1e-3) continue;
        separate += 1;
        // The nearest points prove that it is no more, and the plane between them that it is no less.
        try testing.expectApproxEqAbs(r.distance, r.a.distance(r.b), 1e-4);
        const n = r.b.sub(r.a).normalize();
        const gap = furthest(&points[1], n.negate()).dot(n) - furthest(&points[0], n).dot(n);
        try testing.expectApproxEqAbs(r.distance, gap, 2e-3);
    }
    try testing.expect(separate > 300 and separate < 1900);
}
