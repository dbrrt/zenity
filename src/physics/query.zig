//! Finds bodies in a world. These are methods of `World`.
//!
//! Bodies that were moved by hand are found at their new place after `World.changed` or the next
//! step.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("../math.zig");
const Vec3 = math.Vec3;
const geometry = @import("../geometry.zig");
const Aabb = geometry.Aabb;
const Ray = geometry.Ray;
const gjk = @import("gjk.zig");
const Polytope = @import("Polytope.zig");
const shape_mod = @import("shape.zig");
const Shape = shape_mod.Shape;
const Pose = shape_mod.Pose;
const collide = @import("collide.zig");
const World = @import("World.zig");
const Id = World.Id;
const Body = World.Body;

/// Which bodies to look for.
pub const Filter = struct {
    /// Bodies in any of these groups.
    layers: u32 = std.math.maxInt(u32),
    sensors: bool = false,
    ignore: ?Id = null,

    fn allows(f: Filter, w: *const World, index: u32) bool {
        const b = w.slots.items[index].body orelse return false;
        if (b.layers & f.layers == 0 or (b.sensor and !f.sensors)) return false;
        const ignored = f.ignore orelse return true;
        return !std.meta.eql(ignored, w.idOf(index));
    }
};

pub const Hit = struct {
    body: Id,
    /// How far along, in multiples of the direction or motion.
    t: f32,
    position: Vec3,
    /// Out of the body that was hit, of length 1.
    normal: Vec3,
};

const LocalHit = struct { t: f32, normal: Vec3 };

fn update(w: *World) Allocator.Error!void {
    if (w.is_current) return;
    try w.query_boxes.resize(w.gpa, w.slots.items.len);
    for (w.query_boxes.items, w.slots.items) |*box, slot| {
        box.* = if (slot.body) |b| b.shape.bounds(b.pose()) else World.nowhere;
    }
    const tree: @TypeOf(w.query_tree) = try .init(w.gpa, w.query_boxes.items);
    w.query_tree.deinit(w.gpa);
    w.query_tree = tree;
    w.is_current = true;
}

/// The first body that a ray hits before `limit`. A ray that starts inside of a body hits it at
/// once.
pub fn castRay(w: *World, ray: Ray, limit: f32, filter: Filter) Allocator.Error!?Hit {
    try update(w);
    const Search = struct {
        w: *const World,
        ray: Ray,
        filter: Filter,
        best: ?Hit = null,

        pub fn visit(s: *@This(), index: u32, most: f32) f32 {
            if (!s.filter.allows(s.w, index)) return most;
            const b = s.w.slots.items[index].body.?;
            const local: Ray = .{ .origin = b.pose().toLocal(s.ray.origin), .direction = b.rotation.conjugate().rotate(s.ray.direction) };
            const h = hitShape(b.shape, local, most) orelse return most;
            s.best = .{ .body = s.w.idOf(index), .t = h.t, .position = s.ray.at(h.t), .normal = b.rotation.rotate(h.normal) };
            return h.t;
        }
    };
    var search: Search = .{ .w = w, .ray = ray, .filter = filter };
    _ = w.query_tree.castRay(ray, limit, &search);
    return search.best;
}

/// The nearest hit before `limit`, as seen from the shape.
fn hitShape(shape: Shape, ray: Ray, limit: f32) ?LocalHit {
    const back = ray.direction.normalize().negate();
    const h: LocalHit = switch (shape) {
        .sphere => |s| hitBall(ray, .zero, s.radius) orelse return null,
        .capsule => |c| hitCapsule(ray, c.radius, c.half_height) orelse return null,
        .surface => |s| blk: {
            const h = s.tree.hit(ray, limit) orelse return null;
            break :blk .{ .t = h.where.t, .normal = (s.triangle(h.triangle) orelse return null).normal };
        },
        .box, .hull => blk: {
            var buffer: Polytope.Buffer = undefined;
            const p = collide.polytope(shape, &buffer);
            var enter: LocalHit = .{ .t = 0, .normal = back };
            var leave = std.math.inf(f32);
            for (p.normals, p.offsets) |n, offset| {
                const speed = n.dot(ray.direction);
                const height = n.dot(ray.origin) - offset;
                if (speed == 0) {
                    if (height > 0) return null;
                    continue;
                }
                const t = -height / speed;
                if (speed > 0) leave = @min(leave, t) else if (t > enter.t) enter = .{ .t = t, .normal = n };
            }
            if (enter.t > leave) return null;
            break :blk enter;
        },
    };
    return if (h.t < limit) h else null;
}

fn hitBall(ray: Ray, center: Vec3, radius: f32) ?LocalHit {
    const t = ray.hitSphere(.{ .center = center, .radius = radius }) orelse return null;
    return .{ .t = t, .normal = if (t == 0) ray.direction.normalize().negate() else ray.at(t).sub(center).scale(1 / radius) };
}

fn hitCapsule(ray: Ray, radius: f32, half_height: f32) ?LocalHit {
    var best: ?LocalHit = null;
    for ([_]f32{ -half_height, half_height }) |y| {
        const h = hitBall(ray, .init(0, y, 0), radius) orelse continue;
        if (best == null or h.t < best.?.t) best = h;
    }
    // The cylinder in between.
    const o, const d = .{ ray.origin, ray.direction };
    const a = d.x * d.x + d.z * d.z;
    const b = o.x * d.x + o.z * d.z;
    const c = o.x * o.x + o.z * o.z - radius * radius;
    if (c <= 0 and @abs(o.y) <= half_height) return .{ .t = 0, .normal = d.normalize().negate() };
    const inside = b * b - a * c;
    if (a > 0 and inside >= 0) {
        const t = (-b - @sqrt(inside)) / a;
        const p = ray.at(t);
        if (t >= 0 and @abs(p.y) <= half_height and (best == null or t < best.?.t)) {
            best = .{ .t = t, .normal = .init(p.x / radius, 0, p.z / radius) };
        }
    }
    return best;
}

/// The corners of a shape and the radius around them.
const Solid = struct {
    points: []const Vec3,
    radius: f32,

    fn init(shape: Shape, pose: Pose, buffers: *[2]Polytope.Buffer) Solid {
        switch (shape) {
            .sphere => |s| {
                buffers[0].vertices[0] = pose.position;
                return .{ .points = buffers[0].vertices[0..1], .radius = s.radius };
            },
            .capsule => |c| {
                buffers[0].vertices[0] = pose.apply(.init(0, -c.half_height, 0));
                buffers[0].vertices[1] = pose.apply(.init(0, c.half_height, 0));
                return .{ .points = buffers[0].vertices[0..2], .radius = c.radius };
            },
            else => return .{ .points = collide.polytope(shape, &buffers[0]).moved(pose, &buffers[1]).vertices, .radius = 0 },
        }
    }
};

/// How near moving shapes get to others before they stop, in metres.
pub const gap = 1e-3;

/// The first body that a shape touches when it moves from `pose` by `motion` without turning. It
/// may leave bodies that it touches already, but not go further into them. Not for surfaces.
pub fn castShape(w: *World, shape: Shape, pose: Pose, motion: Vec3, filter: Filter) Allocator.Error!?Hit {
    try update(w);
    const start = shape.bounds(pose);
    const box = start.merge(.{ .min = start.min.add(motion), .max = start.max.add(motion) }).expand(2 * gap);
    var best: ?Hit = null;
    var it = w.query_tree.overlapping(box);
    while (it.next()) |index| {
        if (!w.query_boxes.items[index].overlaps(box) or !filter.allows(w, index)) continue;
        const b = w.slots.items[index].body.?;
        const h = castAt(b.shape, b.pose(), shape, pose, motion) orelse continue;
        if (best == null or h.t < best.?.t) best = .{ .body = w.idOf(index), .t = h.t, .position = h.position, .normal = h.normal };
    }
    return best;
}

const CastHit = struct { t: f32, position: Vec3, normal: Vec3 };

fn castAt(target: Shape, target_pose: Pose, shape: Shape, pose: Pose, motion: Vec3) ?CastHit {
    const relative = target_pose.inverse().mul(pose);
    const way = target_pose.rotation.conjugate().rotate(motion);
    var buffers: [4]Polytope.Buffer = undefined;
    const moving: Solid = .init(shape, relative, buffers[0..2]);
    var best: ?CastHit = null;
    if (target == .surface) {
        const start = shape.bounds(relative);
        const box = start.merge(.{ .min = start.min.add(way), .max = start.max.add(way) }).expand(2 * gap);
        var it = target.surface.tree.bvh.overlapping(box);
        while (it.next()) |i| {
            const t = target.surface.triangle(i) orelse continue;
            if (way.dot(t.normal) >= 0 or relative.position.sub(t.corners[0]).dot(t.normal) < 0) continue;
            var h = advance(.{ .points = &t.corners, .radius = 0 }, moving, way, t.normal) orelse continue;
            if (!t.allows(h.normal)) h.normal = t.normal;
            if (best == null or h.t < best.?.t) best = h;
        }
    } else {
        const inside: Vec3 = blk: {
            const m = collide.collide(target, .{}, shape, relative, 0);
            break :blk if (m.len > 0) m.normal else .zero;
        };
        best = advance(.init(target, .{}, buffers[2..4]), moving, way, inside);
    }
    var h = best orelse return null;
    h.position = target_pose.apply(h.position);
    h.normal = target_pose.rotation.rotate(h.normal);
    return h;
}

/// Moves on by as much as is certainly free, until it touches. `out` is the way out if they overlap
/// so much that there is no nearest point.
fn advance(target: Solid, moving: Solid, way: Vec3, out: Vec3) ?CastHit {
    const reach = target.radius + moving.radius;
    var buffer: [Polytope.max_vertices]Vec3 = undefined;
    const points = buffer[0..moving.points.len];
    var t: f32 = 0;
    for (0..64) |_| {
        for (points, moving.points) |*p, from| p.* = from.add(way.scale(t));
        const near = gjk.distance(target.points, points);
        const normal = if (near.distance > 1e-5) near.b.sub(near.a).scale(1 / near.distance) else out;
        const closing = -way.dot(normal);
        if (closing <= 0) return null;
        const free = near.distance - reach - gap;
        if (free <= gap / 4.0) return .{ .t = t, .position = near.a.add(normal.scale(target.radius)), .normal = normal };
        t += free / closing;
        if (t > 1) return null;
    }
    // Hardly gets nearer. Stopping early is safe.
    const near = gjk.distance(target.points, points);
    return .{ .t = t, .position = near.a, .normal = if (near.distance > 1e-5) near.b.sub(near.a).normalize() else out };
}

pub const Touch = struct {
    body: Id,
    position: Vec3,
    /// Out of the body.
    normal: Vec3,
    /// How far the shape is inside.
    depth: f32,
};

/// Everything that a shape would touch in a place, with the deepest contact of each direction. The
/// caller frees the result.
pub fn overlap(w: *World, gpa: Allocator, shape: Shape, pose: Pose, filter: Filter) Allocator.Error![]Touch {
    try update(w);
    var found: std.ArrayList(Touch) = .empty;
    errdefer found.deinit(gpa);
    const box = shape.bounds(pose);
    var it = w.query_tree.overlapping(box);
    while (it.next()) |index| {
        if (!w.query_boxes.items[index].overlaps(box) or !filter.allows(w, index)) continue;
        const b = w.slots.items[index].body.?;
        if (b.shape == .surface) {
            const all = collide.collideSurface(b.shape.surface, b.pose(), shape, pose, 0);
            for (0..all.len) |i| try found.append(gpa, deepest(all.get(i), w.idOf(index)) orelse continue);
        } else if (deepest(collide.collide(b.shape, b.pose(), shape, pose, 0), w.idOf(index))) |touch| {
            try found.append(gpa, touch);
        }
    }
    return found.toOwnedSlice(gpa);
}

fn deepest(m: collide.Manifold, body: Id) ?Touch {
    var best: ?Touch = null;
    for (m.points()) |p| {
        if (p.separation > 0 or (best != null and -p.separation <= best.?.depth)) continue;
        best = .{ .body = body, .position = p.position, .normal = m.normal, .depth = -p.separation };
    }
    return best;
}

const testing = std.testing;

fn randomVec(random: std.Random) Vec3 {
    return .init(random.float(f32) * 2 - 1, random.float(f32) * 2 - 1, random.float(f32) * 2 - 1);
}

fn randomPose(random: std.Random) Pose {
    return .{ .rotation = (math.Quat{ .x = random.floatNorm(f32), .y = random.floatNorm(f32), .z = random.floatNorm(f32), .w = random.floatNorm(f32) }).normalize() };
}

const some_shapes = [_]Shape{
    .{ .sphere = .{ .radius = 0.5 } },
    .{ .box = .init(0.3, 0.5, 0.7) },
    .{ .capsule = .{ .radius = 0.3, .half_height = 0.5 } },
};

test "rays hit where walking along them first gets inside" {
    var prng: std.Random.DefaultPrng = .init(2);
    const random = prng.random();
    for (some_shapes) |shape| {
        var hits: usize = 0;
        for (0..150) |_| {
            var w: World = .init(testing.allocator);
            defer w.deinit();
            const pose = randomPose(random);
            const id = try w.add(.{ .shape = shape, .kind = .fixed, .rotation = pose.rotation, .position = .init(3, 0, 0) }, .{});
            const from: Vec3 = randomVec(random).add(.init(3, 3, 0));
            const ray: Ray = .{ .origin = from, .direction = randomVec(random).scale(0.6).add(.init(3, 0, 0)).sub(from) };
            // A tiny ball tells whether a point is inside.
            const probe: Shape = .{ .sphere = .{ .radius = 1e-4 } };
            const expected: ?f32 = for (0..600) |i| {
                const t = @as(f32, @floatFromInt(i)) / 300;
                if (collide.collide(shape, w.get(id).?.pose(), probe, .{ .position = ray.at(t) }, 0).len > 0) break t;
            } else null;
            const found = try w.castRay(ray, 2, .{});
            if (expected == null) {
                // It may have cut a corner between two points.
                if (found) |f| try testing.expect(@abs(f.normal.dot(ray.direction.normalize())) < 0.75);
                continue;
            }
            hits += 1;
            try testing.expectApproxEqAbs(expected.?, found.?.t, 5e-3);
            try testing.expect(found.?.normal.dot(ray.direction) < 0);
            try testing.expectEqual(null, try w.castRay(ray, found.?.t * 0.99, .{}));
        }
        try testing.expect(hits > 30);
    }
}

test "moving shapes stop just before they touch" {
    var prng: std.Random.DefaultPrng = .init(5);
    const random = prng.random();
    var hits: usize = 0;
    for (0..600) |i| {
        var w: World = .init(testing.allocator);
        defer w.deinit();
        const target = some_shapes[i % 3];
        const shape = some_shapes[i / 3 % 3];
        const id = try w.add(.{ .shape = target, .kind = .fixed, .rotation = randomPose(random).rotation }, .{});
        var pose = randomPose(random);
        pose.position = randomVec(random).normalize().scale(3);
        const motion = randomVec(random).scale(0.8).sub(pose.position);
        const hit = try w.castShape(shape, pose, motion, .{});
        const free = if (hit) |h| h.t else 1;
        for (0..60) |k| {
            var there = pose;
            there.position = there.position.add(motion.scale(free * @as(f32, @floatFromInt(k)) / 59));
            try testing.expectEqual(0, collide.collide(target, w.get(id).?.pose(), shape, there, 0).len);
        }
        const h = hit orelse continue;
        hits += 1;
        var end = pose;
        end.position = end.position.add(motion.scale(h.t));
        const m = collide.collide(target, w.get(id).?.pose(), shape, end, 2 * gap);
        try testing.expect(m.len > 0);
        try testing.expect(m.normal.dot(h.normal) > 0.9);
    }
    try testing.expect(hits > 300);
}

test "filters, overlaps, and leaving what is touched already" {
    var w: World = .init(testing.allocator);
    defer w.deinit();
    const cube: Shape = .{ .box = .splat(0.5) };
    const near = try w.add(.{ .shape = cube, .kind = .fixed, .position = .init(2, 0, 0), .layers = 2 }, .{});
    const far = try w.add(.{ .shape = cube, .kind = .fixed, .position = .init(4, 0, 0) }, .{});
    const sensor = try w.add(.{ .shape = cube, .kind = .fixed, .position = .init(1, 0, 0), .sensor = true }, .{});
    const ray: Ray = .{ .origin = .zero, .direction = .init(1, 0, 0) };
    try testing.expectEqual(near, (try w.castRay(ray, 9, .{})).?.body);
    try testing.expectEqual(sensor, (try w.castRay(ray, 9, .{ .sensors = true })).?.body);
    try testing.expectEqual(far, (try w.castRay(ray, 9, .{ .layers = 1 })).?.body);
    try testing.expectEqual(far, (try w.castRay(ray, 9, .{ .ignore = near })).?.body);
    w.remove(near);
    try testing.expectEqual(far, (try w.castRay(ray, 9, .{})).?.body);

    const inside: Pose = .{ .position = .init(4, 0.9, 0) };
    const touches = try w.overlap(testing.allocator, cube, inside, .{});
    defer testing.allocator.free(touches);
    try testing.expectEqual(1, touches.len);
    try testing.expectApproxEqAbs(0.1, touches[0].depth, 1e-4);
    try testing.expect(touches[0].normal.distance(.init(0, 1, 0)) < 1e-4);
    try testing.expectEqual(null, try w.castShape(cube, inside, .init(0, 1, 0), .{}));
    try testing.expectEqual(0, (try w.castShape(cube, inside, .init(0, -1, 0), .{})).?.t);
}
