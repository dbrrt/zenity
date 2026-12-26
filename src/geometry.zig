//! Simple shapes and tests between them. Used for culling, picking and physics.

const std = @import("std");
const math = @import("math.zig");
const Vec3 = math.Vec3;
const Mat4 = math.Mat4;

/// A box whose sides follow the axes. The default is empty and contains nothing.
pub const Aabb = struct {
    min: Vec3 = .init(std.math.inf(f32), std.math.inf(f32), std.math.inf(f32)),
    max: Vec3 = .init(-std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32)),

    pub const empty: Aabb = .{};

    pub fn fromPoints(points: []const Vec3) Aabb {
        var box: Aabb = .empty;
        for (points) |p| box = box.including(p);
        return box;
    }

    pub fn fromCenter(middle: Vec3, half_size: Vec3) Aabb {
        return .{ .min = middle.sub(half_size), .max = middle.add(half_size) };
    }

    pub fn isEmpty(b: Aabb) bool {
        return b.min.x > b.max.x or b.min.y > b.max.y or b.min.z > b.max.z;
    }

    pub fn including(b: Aabb, p: Vec3) Aabb {
        return .{ .min = b.min.min(p), .max = b.max.max(p) };
    }

    pub fn merge(a: Aabb, b: Aabb) Aabb {
        return .{ .min = a.min.min(b.min), .max = a.max.max(b.max) };
    }

    /// Larger by `margin` on every side.
    pub fn expand(b: Aabb, margin: f32) Aabb {
        const m: Vec3 = .init(margin, margin, margin);
        return .{ .min = b.min.sub(m), .max = b.max.add(m) };
    }

    pub fn center(b: Aabb) Vec3 {
        return b.min.add(b.max).scale(0.5);
    }

    pub fn halfSize(b: Aabb) Vec3 {
        return b.max.sub(b.min).scale(0.5);
    }

    pub fn surfaceArea(b: Aabb) f32 {
        if (b.isEmpty()) return 0;
        const d = b.max.sub(b.min);
        return 2 * (d.x * d.y + d.y * d.z + d.z * d.x);
    }

    pub fn contains(b: Aabb, p: Vec3) bool {
        return p.x >= b.min.x and p.x <= b.max.x and
            p.y >= b.min.y and p.y <= b.max.y and
            p.z >= b.min.z and p.z <= b.max.z;
    }

    pub fn containsBox(a: Aabb, b: Aabb) bool {
        return a.contains(b.min) and a.contains(b.max);
    }

    /// Touching counts.
    pub fn overlaps(a: Aabb, b: Aabb) bool {
        return a.min.x <= b.max.x and a.max.x >= b.min.x and
            a.min.y <= b.max.y and a.max.y >= b.min.y and
            a.min.z <= b.max.z and a.max.z >= b.min.z;
    }

    pub fn closestPoint(b: Aabb, p: Vec3) Vec3 {
        return p.max(b.min).min(b.max);
    }

    /// The box around this one after an affine transform.
    pub fn transform(b: Aabb, m: Mat4) Aabb {
        if (b.isEmpty()) return b;
        const c = m.transformPoint(b.center());
        const h = b.halfSize();
        var half: Vec3 = .zero;
        for ([_]Vec3{ m.cols[0].xyz(), m.cols[1].xyz(), m.cols[2].xyz() }, h.toArray()) |axis, size| {
            half = half.add(.init(@abs(axis.x) * size, @abs(axis.y) * size, @abs(axis.z) * size));
        }
        return .fromCenter(c, half);
    }
};

pub const Sphere = struct {
    center: Vec3,
    radius: f32,

    /// Around the middle of the points' box. Not always the smallest, but never too small.
    pub fn fromPoints(points: []const Vec3) Sphere {
        const box: Aabb = .fromPoints(points);
        if (box.isEmpty()) return .{ .center = .zero, .radius = 0 };
        const c = box.center();
        var radius: f32 = 0;
        for (points) |p| radius = @max(radius, p.distance(c));
        return .{ .center = c, .radius = radius };
    }

    pub fn contains(s: Sphere, p: Vec3) bool {
        return p.distance(s.center) <= s.radius;
    }

    pub fn overlaps(a: Sphere, b: Sphere) bool {
        return a.center.distance(b.center) <= a.radius + b.radius;
    }

    pub fn overlapsBox(s: Sphere, b: Aabb) bool {
        return s.contains(b.closestPoint(s.center));
    }
};

/// Points `p` with `normal.dot(p) == distance`.
pub const Plane = struct {
    /// Of length 1. The side it points to is the front.
    normal: Vec3,
    distance: f32,

    pub fn fromPoint(normal: Vec3, point: Vec3) Plane {
        const n = normal.normalize();
        return .{ .normal = n, .distance = n.dot(point) };
    }

    /// The front is the side from which the points are counter-clockwise.
    pub fn fromTriangle(a: Vec3, b: Vec3, c: Vec3) Plane {
        return .fromPoint(b.sub(a).cross(c.sub(a)), a);
    }

    /// Positive in front of the plane.
    pub fn signedDistance(p: Plane, point: Vec3) f32 {
        return p.normal.dot(point) - p.distance;
    }

    pub fn project(p: Plane, point: Vec3) Vec3 {
        return point.sub(p.normal.scale(p.signedDistance(point)));
    }
};

/// Distances are in multiples of the length of `direction`, and only hits ahead are found.
pub const Ray = struct {
    origin: Vec3,
    direction: Vec3,

    pub fn at(r: Ray, t: f32) Vec3 {
        return r.origin.add(r.direction.scale(t));
    }

    /// The same ray seen from a space that `m` maps to. Distances along it are unchanged.
    pub fn transform(r: Ray, m: Mat4) Ray {
        return .{ .origin = m.transformPoint(r.origin), .direction = m.transformDirection(r.direction) };
    }

    pub fn hitPlane(r: Ray, p: Plane) ?f32 {
        const speed = p.normal.dot(r.direction);
        if (speed == 0) return null;
        const t = -p.signedDistance(r.origin) / speed;
        return if (t >= 0) t else null;
    }

    /// Zero from inside the sphere.
    pub fn hitSphere(r: Ray, s: Sphere) ?f32 {
        const from = r.origin.sub(s.center);
        const a = r.direction.dot(r.direction);
        const c = from.dot(from) - s.radius * s.radius;
        if (c <= 0) return 0;
        const b = from.dot(r.direction);
        // Measuring the miss distance directly is more accurate for faraway spheres than b² - ac.
        const miss = from.sub(r.direction.scale(b / a));
        const inside = s.radius * s.radius - miss.dot(miss);
        if (b >= 0 or inside < 0) return null;
        return (-b - @sqrt(inside * a)) / a;
    }

    /// Zero from inside the box.
    pub fn hitBox(r: Ray, b: Aabb) ?f32 {
        var near: f32 = 0;
        var far: f32 = std.math.inf(f32);
        for (r.origin.toArray(), r.direction.toArray(), b.min.toArray(), b.max.toArray()) |o, d, lo, hi| {
            if (d == 0) {
                if (o < lo or o > hi) return null;
                continue;
            }
            const t0 = (lo - o) / d;
            const t1 = (hi - o) / d;
            near = @max(near, @min(t0, t1));
            far = @min(far, @max(t0, t1));
        }
        return if (near <= far) near else null;
    }

    pub const TriangleHit = struct {
        t: f32,
        /// Weights of the second and third corners; the first has the rest.
        u: f32,
        v: f32,
        /// The ray came from the side where the corners are counter-clockwise.
        front: bool,
    };

    /// Hits either side.
    pub fn hitTriangle(r: Ray, a: Vec3, b: Vec3, c: Vec3) ?TriangleHit {
        const ab = b.sub(a);
        const ac = c.sub(a);
        const p = r.direction.cross(ac);
        const det = ab.dot(p);
        if (det == 0) return null;
        const inv = 1 / det;
        const from = r.origin.sub(a);
        const u = from.dot(p) * inv;
        if (!(u >= 0 and u <= 1)) return null;
        const q = from.cross(ab);
        const v = r.direction.dot(q) * inv;
        if (!(v >= 0 and u + v <= 1)) return null;
        const t = ac.dot(q) * inv;
        if (!(t >= 0)) return null;
        return .{ .t = t, .u = u, .v = v, .front = det > 0 };
    }
};

/// The space a camera sees, bounded by six planes facing inwards.
pub const Frustum = struct {
    planes: [6]Plane,

    pub fn fromViewProjection(m: Mat4) Frustum {
        const rows = m.transpose().cols;
        const combined = [6]math.Vec4{
            rows[3].add(rows[0]), rows[3].add(rows[0].scale(-1)),
            rows[3].add(rows[1]), rows[3].add(rows[1].scale(-1)),
            // Depth runs from 0 to 1, not from -1.
            rows[2],              rows[3].add(rows[2].scale(-1)),
        };
        var out: Frustum = undefined;
        for (&out.planes, combined) |*plane, c| {
            const len = c.xyz().length();
            plane.* = .{ .normal = c.xyz().scale(1 / len), .distance = -c.w / len };
        }
        return out;
    }

    /// May say yes for a sphere just outside a corner, and never says no for a visible one.
    pub fn overlapsSphere(f: Frustum, s: Sphere) bool {
        for (f.planes) |p| if (p.signedDistance(s.center) < -s.radius) return false;
        return true;
    }

    /// Whether all of the box is inside.
    pub fn containsBox(f: Frustum, b: Aabb) bool {
        const c = b.center();
        const h = b.halfSize();
        for (f.planes) |p| {
            const reach = @abs(p.normal.x) * h.x + @abs(p.normal.y) * h.y + @abs(p.normal.z) * h.z;
            if (p.signedDistance(c) < reach) return false;
        }
        return true;
    }

    /// May say yes for a box just outside a corner, and never says no for a visible one.
    pub fn overlapsBox(f: Frustum, b: Aabb) bool {
        const c = b.center();
        const h = b.halfSize();
        for (f.planes) |p| {
            const reach = @abs(p.normal.x) * h.x + @abs(p.normal.y) * h.y + @abs(p.normal.z) * h.z;
            if (p.signedDistance(c) < -reach) return false;
        }
        return true;
    }
};

const testing = std.testing;

fn randomVec(random: std.Random, size: f32) Vec3 {
    return .init(
        (random.float(f32) * 2 - 1) * size,
        (random.float(f32) * 2 - 1) * size,
        (random.float(f32) * 2 - 1) * size,
    );
}

test "bounds contain their points, also after a transform" {
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    var points: [50]Vec3 = undefined;
    for (&points) |*p| p.* = randomVec(random, 3).add(.init(5, 0, 0));
    const box: Aabb = .fromPoints(&points);
    const sphere: Sphere = .fromPoints(&points);
    const m = Mat4.lookAt(.init(1, 2, 3), .init(5, 1, 0), .init(0, 1, 0));
    const moved = box.transform(m).expand(1e-4);
    for (points) |p| {
        try testing.expect(box.contains(p));
        try testing.expect(p.distance(sphere.center) <= sphere.radius);
        try testing.expect(moved.contains(m.transformPoint(p)));
    }
    try testing.expect(Aabb.empty.isEmpty() and Aabb.empty.transform(m).isEmpty());
    try testing.expectEqual(box, Aabb.empty.merge(box));
    try testing.expectEqual(0, Aabb.empty.surfaceArea());
}

test "overlap tests" {
    const unit: Aabb = .fromCenter(.zero, .one);
    try testing.expect(unit.overlaps(.fromCenter(.init(2, 0, 0), .one)));
    try testing.expect(!unit.overlaps(.fromCenter(.init(2.1, 0, 0), .one)));
    // Near a corner, where testing each axis on its own would be wrong.
    try testing.expect(!(Sphere{ .center = .init(1.8, 1.8, 1.8), .radius = 1.3 }).overlapsBox(unit));
    try testing.expect((Sphere{ .center = .init(1.8, 1.8, 1.8), .radius = 1.4 }).overlapsBox(unit));
}

test "rays hit planes, spheres and boxes at the right distance" {
    const ray: Ray = .{ .origin = .init(0, 0, 5), .direction = .init(0, 0, -2) };
    try testing.expectEqual(2.5, ray.hitPlane(.fromPoint(.init(0, 0, 3), .zero)));
    try testing.expectEqual(null, ray.hitPlane(.fromPoint(.init(0, 0, 1), .init(0, 0, 6))));
    try testing.expectEqual(null, ray.hitPlane(.fromPoint(.init(0, 1, 0), .zero)));
    try testing.expectEqual(2, ray.hitSphere(.{ .center = .zero, .radius = 1 }));
    try testing.expectEqual(0, ray.hitSphere(.{ .center = .init(0, 0, 5), .radius = 1 }));
    try testing.expectEqual(null, ray.hitSphere(.{ .center = .init(0, 1.01, 0), .radius = 1 }));
    try testing.expectEqual(null, ray.hitSphere(.{ .center = .init(0, 0, 9), .radius = 1 }));
    const box: Aabb = .fromCenter(.zero, .one);
    try testing.expectEqual(2, ray.hitBox(box));
    try testing.expectEqual(0, ray.hitBox(.fromCenter(.init(0, 0, 5), .one)));
    try testing.expectEqual(null, ray.hitBox(.fromCenter(.init(0, 0, 9), .one)));
    try testing.expectEqual(null, ray.hitBox(.fromCenter(.init(3, 0, 0), .one)));
}

test "rays hit triangles from either side, with the right weights" {
    var prng: std.Random.DefaultPrng = .init(2);
    const random = prng.random();
    for (0..200) |_| {
        const a = randomVec(random, 5);
        const b = randomVec(random, 5);
        const c = randomVec(random, 5);
        const plane: Plane = .fromTriangle(a, b, c);
        const origin = randomVec(random, 5);
        // Edge-on and point-blank rays are too sensitive to rounding to compare.
        if (@abs(plane.signedDistance(origin)) < 0.5 or b.sub(a).cross(c.sub(a)).length() < 1) continue;
        const u = random.float(f32) * 0.4 + 0.05;
        const v = random.float(f32) * 0.4 + 0.05;
        const target = a.scale(1 - u - v).add(b.scale(u)).add(c.scale(v));
        const hit = (Ray{ .origin = origin, .direction = target.sub(origin) }).hitTriangle(a, b, c).?;
        try testing.expectApproxEqAbs(1, hit.t, 1e-3);
        try testing.expectApproxEqAbs(u, hit.u, 1e-3);
        try testing.expectApproxEqAbs(v, hit.v, 1e-3);
        try testing.expectEqual(plane.signedDistance(origin) > 0, hit.front);

        const outside = a.add(a.sub(b.lerp(c, 0.5)).scale(0.1));
        try testing.expectEqual(null, (Ray{ .origin = origin, .direction = outside.sub(origin) }).hitTriangle(a, b, c));
        try testing.expectEqual(null, (Ray{ .origin = origin, .direction = origin.sub(target) }).hitTriangle(a, b, c));
    }
}

test "boxes inside a frustum have all corners inside" {
    var prng: std.Random.DefaultPrng = .init(8);
    const random = prng.random();
    const f: Frustum = .fromViewProjection(Mat4.perspective(1, 1.5, 0.5, 20).mul(.lookAt(.init(0, 0, 5), .zero, .init(0, 1, 0))));
    var counts: [2]usize = @splat(0);
    for (0..2000) |_| {
        const b: Aabb = .fromCenter(randomVec(random, 8), .init(random.float(f32) * 2, random.float(f32), 1));
        var inside = true;
        for (0..8) |i| {
            const corner: Vec3 = .init(if (i & 1 == 0) b.min.x else b.max.x, if (i & 2 == 0) b.min.y else b.max.y, if (i & 4 == 0) b.min.z else b.max.z);
            for (f.planes) |p| inside = inside and p.signedDistance(corner) >= 0;
        }
        // Rounding may differ for corners right on a plane.
        try testing.expectEqual(inside, f.containsBox(b));
        if (inside) try testing.expect(f.overlapsBox(b));
        counts[@intFromBool(inside)] += 1;
    }
    try testing.expect(counts[0] > 100 and counts[1] > 100);
}

test "a frustum agrees with projection" {
    const m = Mat4.perspective(1, 1.5, 0.5, 20).mul(.lookAt(.init(1, 2, 3), .init(-2, 0, -4), .init(0, 1, 0)));
    const frustum: Frustum = .fromViewProjection(m);
    var prng: std.Random.DefaultPrng = .init(3);
    const random = prng.random();
    var visible: usize = 0;
    for (0..2000) |_| {
        const p = randomVec(random, 15);
        const c = m.mulVec(.init(p.x, p.y, p.z, 1));
        const inside = c.w > 0 and @abs(c.x) <= c.w and @abs(c.y) <= c.w and c.z >= 0 and c.z <= c.w;
        visible += @intFromBool(inside);
        var margin: f32 = std.math.inf(f32);
        for (frustum.planes) |plane| margin = @min(margin, plane.signedDistance(p));
        if (@abs(margin) < 1e-3) continue;
        try testing.expectEqual(inside, frustum.overlapsSphere(.{ .center = p, .radius = 0 }));
        try testing.expectEqual(inside, frustum.overlapsBox(.fromCenter(p, .zero)));
        // Something that reaches into view must be kept.
        const reach = @max(0, -margin) + 0.01;
        if (inside) try testing.expect(frustum.overlapsSphere(.{ .center = p, .radius = reach }));
    }
    try testing.expect(visible > 50);
}
