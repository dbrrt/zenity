//! A figure that walks through a world, for a player or others. It is an upright capsule that goes
//! where it is told as far as the world allows.
//!
//! Call `update` before each `World.step`, with the same time.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("../math.zig");
const Vec3 = math.Vec3;
const shape_mod = @import("shape.zig");
const Shape = shape_mod.Shape;
const World = @import("World.zig");
const Id = World.Id;
const query = @import("query.zig");
const Filter = query.Filter;

const Character = @This();

/// Its body in the world, which others can touch.
body: Id,
shape: Shape,
/// Of the middle of the capsule.
position: Vec3,
/// Only up and down. Set it while on the ground to jump.
rise: f32 = 0,
/// What it stands on.
ground: ?Ground = null,
/// The steepest slope it can walk on, in radians.
steepest: f32 = std.math.degreesToRadians(50),
/// The highest step it can climb, in metres.
step_height: f32 = 0.35,
/// How hard it pushes loose things in its way, in newtons.
strength: f32 = 400,

pub const Ground = struct { body: Id, normal: Vec3, position: Vec3 };

pub const Options = struct {
    /// Where its feet are.
    feet: Vec3 = .zero,
    radius: f32 = 0.3,
    /// From its feet to the top. More than twice the radius.
    height: f32 = 1.8,
    layers: u32 = 1,
    touches: u32 = std.math.maxInt(u32),
    tag: u64 = 0,
};

pub fn init(w: *World, o: Options) World.AddError!Character {
    const shape: Shape = .{ .capsule = .{ .radius = o.radius, .half_height = o.height / 2 - o.radius } };
    // A little above the ground, so that it does not start inside of it.
    const position = o.feet.add(.init(0, o.height / 2 + 2 * query.gap, 0));
    const body = try w.add(.{ .shape = shape, .kind = .guided, .position = position, .layers = o.layers, .touches = o.touches, .tag = o.tag }, .{});
    return .{ .body = body, .shape = shape, .position = position };
}

pub fn deinit(c: Character, w: *World) void {
    w.remove(c.body);
}

pub fn feet(c: Character) Vec3 {
    const s = c.shape.capsule;
    return c.position.sub(.init(0, s.radius + s.half_height, 0));
}

/// Moves on by `seconds`. `walk` is how fast it wants to go, of which only the horizontal part
/// counts. Its body must still be in the world.
pub fn update(c: *Character, w: *World, walk: Vec3, seconds: f32) Allocator.Error!void {
    if (!(seconds > 0)) return;
    const filter = c.filterIn(w);
    const start = c.position;
    try c.getOut(w, filter);
    var velocity: Vec3 = .init(walk.x, 0, walk.z);
    if (c.ground) |g| if (w.get(g.body)) |b| {
        // Goes along with what it stands on.
        const carried = b.velocityAt(g.position);
        if (b.kind == .guided) {
            c.position = c.position.add(carried.scale(seconds));
            w.changed();
        }
    };
    const was_on_ground = c.ground != null and c.rise <= 0;
    if (was_on_ground) {
        c.rise = 0;
        // Along the slope, at the same horizontal speed.
        const n = c.ground.?.normal;
        velocity.y = -(n.x * velocity.x + n.z * velocity.z) / n.y;
        const before = c.position;
        const left = try c.slide(w, velocity.scale(seconds), filter, seconds);
        if (left.blocked) {
            const slid = c.position;
            c.position = before;
            if (!try c.climb(w, .init(walk.x * seconds, 0, walk.z * seconds), slid, filter)) c.position = slid;
        }
    } else {
        c.rise += w.gravity.y * seconds;
        velocity.y = c.rise;
        const before = c.position.y;
        const result = try c.slide(w, velocity.scale(seconds), filter, seconds);
        // Something above or below has stopped it.
        if (result.blocked) {
            const risen = (c.position.y - before) / seconds;
            if (c.rise > 0) {
                c.rise = @min(c.rise, @max(0, risen));
            } else if (risen > 0.1 * c.rise) {
                // Otherwise it slides down something steep, ever faster.
                c.rise = @min(0, risen);
            }
        }
    }
    try c.findGround(w, filter, if (was_on_ground) c.step_height else 4 * query.gap);

    const b = w.get(c.body).?;
    // The step moves the body to the new place, so that others feel how fast it goes.
    b.position = start;
    b.velocity = c.position.sub(start).scale(1 / seconds);
    w.changed();
}

fn filterIn(c: Character, w: *World) Filter {
    return .{ .layers = w.get(c.body).?.touches, .ignore = c.body };
}

fn cast(c: Character, w: *World, motion: Vec3, filter: Filter) Allocator.Error!?query.Hit {
    return w.castShape(c.shape, .{ .position = c.position }, motion, filter);
}

fn walkable(c: Character, normal: Vec3) bool {
    return normal.y >= @cos(c.steepest);
}

/// Leaves things that have moved into it.
fn getOut(c: *Character, w: *World, filter: Filter) Allocator.Error!void {
    for (0..4) |_| {
        const touches = try w.overlap(w.gpa, c.shape, .{ .position = c.position }, filter);
        defer w.gpa.free(touches);
        var deepest: ?query.Touch = null;
        for (touches) |t| {
            // Loose things have to give way themselves.
            if (w.get(t.body).?.kind == .free) continue;
            if (deepest == null or t.depth > deepest.?.depth) deepest = t;
        }
        const t = deepest orelse return;
        if (t.depth < query.gap / 4.0) return;
        c.position = c.position.add(t.normal.scale(t.depth + query.gap));
    }
}

/// Moves as far as possible, and along what is in the way.
fn slide(c: *Character, w: *World, motion: Vec3, filter: Filter, seconds: f32) Allocator.Error!struct { blocked: bool } {
    var left = motion;
    var walls: [5]Vec3 = undefined;
    var blocked = false;
    for (0..walls.len) |i| {
        if (left.length() < 1e-6) break;
        const hit = try c.cast(w, left, filter) orelse {
            c.position = c.position.add(left);
            break;
        };
        c.position = c.position.add(left.scale(hit.t));
        left = left.scale(1 - hit.t);
        c.push(w, hit, motion.scale(1 / seconds), seconds);
        var n = hit.normal;
        if (!c.walkable(n)) {
            blocked = true;
            // Steep slopes are walls to someone who walks on the ground.
            if (c.ground != null and c.rise <= 0 and n.y > 0) n = Vec3.init(n.x, 0, n.z).normalize();
        } else if (c.ground == null) blocked = true;
        walls[i] = n;
        const before = left;
        left = before.sub(n.scale(before.dot(n)));
        if (!c.walkable(n) and n.y > 0 and left.y > @max(0, before.y)) {
            // Nor does running at them lead up in the air.
            n = Vec3.init(n.x, 0, n.z).normalize();
            walls[i] = n;
            left = before.sub(n.scale(before.dot(n)));
        }
        left = left.add(n.scale(1e-5));
        // In a corner, only the way along both walls is left.
        for (walls[0..i]) |other| if (left.dot(other) < -1e-6) {
            const along = other.cross(n).normalize();
            left = along.scale(left.dot(along));
            for (walls[0..i]) |third| if (left.dot(third) < -1e-6) return .{ .blocked = true };
        };
    }
    return .{ .blocked = blocked };
}

fn push(c: Character, w: *World, hit: query.Hit, velocity: Vec3, seconds: f32) void {
    const b = w.get(hit.body).?;
    if (b.kind != .free or hit.normal.y > 0.7) return;
    const direction = Vec3.init(-hit.normal.x, 0, -hit.normal.z).normalize();
    const missing = velocity.dot(direction) - b.velocity.dot(direction);
    if (missing <= 0) return;
    const impulse = @min(c.strength * seconds, missing / b.inverse_mass);
    w.wake(hit.body);
    // At the height of its centre, so that it slides rather than falls over.
    b.applyImpulse(direction.scale(impulse), .init(hit.position.x, b.position.y, hit.position.z));
}

/// Goes up, forwards and down. False if this leads nowhere better than `slid`.
fn climb(c: *Character, w: *World, motion: Vec3, slid: Vec3, filter: Filter) Allocator.Error!bool {
    if (motion.length() < 1e-6) return false;
    const start = c.position;
    const up: Vec3 = .init(0, c.step_height, 0);
    const above = if (try c.cast(w, up, filter)) |h| h.t else 1;
    c.position = c.position.add(up.scale(above));
    // At least far enough to stand on the step with the middle of its foot.
    const far = motion.normalize().scale(@max(motion.length(), 0.02));
    const ahead = if (try c.cast(w, far, filter)) |h| h.t else 1;
    c.position = c.position.add(far.scale(ahead));
    const down = up.scale(-above);
    const hit = try c.cast(w, down, filter) orelse return false;
    c.position = c.position.add(down.scale(hit.t));
    // The round end of the capsule reaches over things that are higher than a step.
    const lowest = start.y - c.shape.capsule.radius - c.shape.capsule.half_height;
    if (hit.position.y > lowest + c.step_height) return false;
    const progress = motion.normalize();
    if (c.position.sub(start).dot(progress) < slid.sub(start).dot(progress) + 1e-4) return false;
    return try c.normalBelow(w, hit, filter) != null;
}

/// What it stands on, if that is not too steep. On the edge of a step, the capsule is touched from
/// the side, so this looks at the step itself.
fn normalBelow(c: Character, w: *World, hit: query.Hit, filter: Filter) Allocator.Error!?Vec3 {
    if (c.walkable(hit.normal)) return hit.normal;
    if (hit.normal.y <= 0.05) return null;
    const outwards = Vec3.init(hit.normal.x, 0, hit.normal.z).normalize();
    const above = hit.position.sub(outwards.scale(0.01)).add(.init(0, 0.05, 0));
    const h = try w.castRay(.{ .origin = above, .direction = .init(0, -0.1, 0) }, 1, filter) orelse return null;
    return if (h.t > 0 and c.walkable(h.normal)) h.normal else null;
}

/// Looks for ground up to `reach` below, and goes down to it.
fn findGround(c: *Character, w: *World, filter: Filter, reach: f32) Allocator.Error!void {
    c.ground = null;
    if (c.rise > 0) return;
    const down: Vec3 = .init(0, -reach, 0);
    const hit = try c.cast(w, down, filter) orelse return;
    const normal = try c.normalBelow(w, hit, filter) orelse return;
    c.position = c.position.add(down.scale(hit.t));
    c.rise = 0;
    c.ground = .{ .body = hit.body, .normal = normal, .position = hit.position };
}

const testing = std.testing;

const Walk = struct {
    w: World,
    c: Character,
    seen: f32 = 0,

    fn init(feet_at: Vec3) !Walk {
        var w: World = .init(testing.allocator);
        errdefer w.deinit();
        _ = try w.add(.{ .shape = .{ .box = .init(50, 1, 50) }, .kind = .fixed, .position = .init(0, -1, 0) }, .{});
        const c: Character = try .init(&w, .{ .feet = feet_at });
        return .{ .w = w, .c = c };
    }

    fn block(k: *Walk, half: Vec3, position: Vec3, angle: f32) !Id {
        return k.w.add(.{ .shape = .{ .box = half }, .kind = .fixed, .position = position, .rotation = .fromAxisAngle(.init(0, 0, 1), angle) }, .{});
    }

    fn go(k: *Walk, walk: Vec3, seconds: f32) !void {
        for (0..@intFromFloat(@round(seconds * 60))) |_| {
            try k.c.update(&k.w, walk, 1.0 / 60.0);
            try k.w.step(1.0 / 60.0);
            try testing.expect(k.w.get(k.c.body).?.position.distance(k.c.position) < 1e-3);
        }
    }
};

test "walks, slides along walls, and stops in corners" {
    var k: Walk = try .init(.zero);
    defer k.w.deinit();
    _ = try k.block(.init(0.5, 2, 5), .init(3.5, 2, 0), 0);
    _ = try k.block(.init(5, 2, 0.5), .init(0, 2, 4.5), 0);
    try k.go(.init(2, 0, 0), 1);
    try testing.expectApproxEqAbs(2, k.c.position.x, 0.02);
    try testing.expectApproxEqAbs(0, k.c.feet().y, 0.01);
    try testing.expect(k.c.ground != null);
    try k.go(.init(2, 0, 1), 1);
    try testing.expectApproxEqAbs(2.7, k.c.position.x, 0.01);
    try testing.expectApproxEqAbs(1, k.c.position.z, 0.03);
    try k.go(.init(2, 0, 2), 3);
    try testing.expectApproxEqAbs(2.7, k.c.position.x, 0.01);
    try testing.expectApproxEqAbs(3.7, k.c.position.z, 0.01);
}

test "climbs stairs up and down, but no walls" {
    var k: Walk = try .init(.zero);
    defer k.w.deinit();
    for (0..5) |i| {
        const n: f32 = @floatFromInt(i);
        _ = try k.block(.init(0.2, 0.125 * (n + 1), 2), .init(1.2 + 0.4 * n, 0.125 * (n + 1), 0), 0);
    }
    for (0..180) |_| {
        try k.go(.init(1.5, 0, 0), 1.0 / 60.0);
        try testing.expect(k.c.ground != null);
        if (k.c.position.x > 2.9) break;
    }
    try testing.expectApproxEqAbs(1.25, k.c.feet().y, 0.02);
    for (0..240) |_| {
        try k.go(.init(-1.5, 0, 0), 1.0 / 60.0);
        try testing.expect(k.c.ground != null);
    }
    try testing.expectApproxEqAbs(0, k.c.feet().y, 0.02);
    // From the other side it is a wall.
    var other: Walk = try .init(.init(5, 0, 0));
    defer other.w.deinit();
    _ = try other.block(.init(0.2, 0.3, 2), .init(3, 0.3, 0), 0);
    try other.go(.init(-2, 0, 0), 2);
    try testing.expectApproxEqAbs(3.5, other.c.position.x, 0.01);
}

test "walks up gentle slopes, stays on the ground downhill, and slides off steep ones" {
    for ([_]f32{ 0.5, 1.1 }) |angle| {
        var k: Walk = try .init(.init(-3, 0, 0));
        defer k.w.deinit();
        // The top of the slope goes through the origin.
        _ = try k.block(.init(6, 1, 3), .init(@sin(angle), -@cos(angle), 0), angle);
        try k.go(.init(2, 0, 0), 3);
        if (angle < 0.8) {
            try testing.expectApproxEqAbs(3, k.c.position.x, 0.1);
            try testing.expect(k.c.feet().y > 1.4);
            for (0..60) |_| {
                try k.go(.init(-2, 0, 0), 1.0 / 60.0);
                try testing.expect(k.c.ground != null);
            }
        } else {
            try testing.expect(k.c.feet().y < 0.3);
            // Dropped onto it, it comes down.
            k.c.position = .init(1, 4, 0);
            k.c.ground = null;
            try k.go(.zero, 3);
            try testing.expect(k.c.feet().y < 0.1);
        }
    }
}

test "jumps as high as physics says, and bumps its head" {
    var k: Walk = try .init(.zero);
    defer k.w.deinit();
    try k.go(.zero, 0.2);
    k.c.rise = 5;
    var top: f32 = 0;
    for (0..80) |_| {
        try k.go(.zero, 1.0 / 60.0);
        top = @max(top, k.c.feet().y);
    }
    try testing.expectApproxEqAbs(25.0 / (2 * 9.81), top, 0.06);
    try testing.expect(k.c.ground != null);
    _ = try k.block(.init(1, 0.1, 1), .init(0, 2.1, 0), 0);
    k.c.rise = 5;
    top = 0;
    for (0..40) |_| {
        try k.go(.zero, 1.0 / 60.0);
        top = @max(top, k.c.feet().y);
    }
    try testing.expectApproxEqAbs(0.2, top, 0.01);
    try testing.expect(k.c.ground != null);
}

test "rides platforms and pushes boxes" {
    var k: Walk = try .init(.init(0, 0.5, 0));
    defer k.w.deinit();
    const lift = try k.w.add(.{ .shape = .{ .box = .init(1, 0.25, 1) }, .kind = .guided, .position = .init(0, 0.25, 0), .velocity = .init(0.5, 0.5, 0) }, .{});
    try k.go(.zero, 2);
    try testing.expectApproxEqAbs(1.5, k.c.feet().y, 0.03);
    try testing.expectApproxEqAbs(1, k.c.position.x, 0.05);
    k.w.get(lift).?.velocity = .init(0, -0.5, 0);
    try k.go(.zero, 1);
    try testing.expectApproxEqAbs(1, k.c.feet().y, 0.03);
    try testing.expect(k.c.ground != null);

    var p: Walk = try .init(.zero);
    defer p.w.deinit();
    const light = try p.w.add(.{ .shape = .{ .box = .splat(0.4) }, .position = .init(1.5, 0.4, 0) }, .{ .mass = 20 });
    const heavy = try p.w.add(.{ .shape = .{ .box = .splat(0.4) }, .position = .init(0, 0.4, 1.5) }, .{ .mass = 2000 });
    try p.go(.init(1.5, 0, 0), 2);
    try testing.expect(p.w.get(light).?.position.x > 2.5);
    try p.go(.init(-3, 0, 0), 1);
    p.c.position = .init(0, p.c.position.y, 0);
    try p.go(.init(0, 0, 1.5), 2);
    try testing.expectApproxEqAbs(1.5, p.w.get(heavy).?.position.z, 0.03);
    try testing.expect(p.c.position.z < 0.83);
}
