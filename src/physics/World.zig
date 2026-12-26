//! All bodies that can touch each other. Call `step` in equal steps of time, such as 1/60 s, for
//! motion that does not depend on the frame rate.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("../math.zig");
const Vec3 = math.Vec3;
const Quat = math.Quat;
const Aabb = @import("../geometry.zig").Aabb;
const Transform = @import("../scene.zig").Transform;
const Bvh = @import("../Bvh.zig");
const Mat3 = @import("Mat3.zig");
const shape_mod = @import("shape.zig");
const Shape = shape_mod.Shape;
const Pose = shape_mod.Pose;

const World = @This();

gpa: Allocator,
gravity: Vec3 = .init(0, -9.81, 0),
/// How many smaller steps each step has. More make stacks and joints stiffer.
substeps: u32 = 4,
slots: std.ArrayList(Slot) = .empty,
first_free: u32 = none,
/// Boxes of all slots, empty for those not in use, and a tree of them.
boxes: std.ArrayList(Aabb) = .empty,
tree: Bvh = .{ .nodes = &.{}, .items = &.{} },
pairs: std.ArrayList(Pair) = .empty,

const none = std.math.maxInt(u32);

const Slot = struct { body: ?Body, generation: u32 = 0, next_free: u32 = none };

/// Refers to a body, and notices when it is gone.
pub const Id = struct { index: u32, generation: u32 };

/// Two bodies that may touch, by index. The first is less than the second.
pub const Pair = struct { a: u32, b: u32 };

pub const Kind = enum {
    /// Never moves.
    fixed,
    /// Moves with the velocity it is given, whatever is in its way.
    guided,
    /// Moves as forces make it.
    free,
};

pub const Body = struct {
    shape: Shape,
    kind: Kind = .free,
    /// Of the centre of mass.
    position: Vec3 = .zero,
    rotation: Quat = .identity,
    /// In metres per second.
    velocity: Vec3 = .zero,
    /// In radians per second about each axis.
    spin: Vec3 = .zero,
    /// Collected until the next step.
    force: Vec3 = .zero,
    torque: Vec3 = .zero,
    gravity_scale: f32 = 1,
    /// The share of speed lost per second, roughly, as through air.
    drag: f32 = 0,
    spin_drag: f32 = 0.05,
    /// One bit for each group the body belongs to.
    layers: u32 = 1,
    /// Which groups it touches. Both bodies must agree.
    touches: u32 = std.math.maxInt(u32),
    /// For the program's own use.
    tag: u64 = 0,

    /// 0 if nothing can push it.
    inverse_mass: f32 = 0,
    /// As seen from the body.
    inverse_inertia: Mat3 = .zero,

    pub fn pose(b: Body) Pose {
        return .{ .position = b.position, .rotation = b.rotation };
    }

    /// For an instance whose mesh is centred like the shape.
    pub fn transform(b: Body) Transform {
        return .{ .translation = b.position, .rotation = b.rotation };
    }

    /// How fast the body's material moves at a point in the world.
    pub fn velocityAt(b: Body, point: Vec3) Vec3 {
        return b.velocity.add(b.spin.cross(point.sub(b.position)));
    }

    /// Pushes from now until the next step ends.
    pub fn applyForce(b: *Body, force: Vec3, point: Vec3) void {
        b.force = b.force.add(force);
        b.torque = b.torque.add(point.sub(b.position).cross(force));
    }

    /// Changes the velocity at once, as a hit does. In kilograms times metres per second.
    pub fn applyImpulse(b: *Body, impulse: Vec3, point: Vec3) void {
        b.velocity = b.velocity.add(impulse.scale(b.inverse_mass));
        b.spin = b.spin.add(b.worldInverseInertia().apply(point.sub(b.position).cross(impulse)));
    }

    pub fn worldInverseInertia(b: Body) Mat3 {
        return if (b.inverse_mass == 0) .zero else b.inverse_inertia.turned(b.rotation);
    }
};

pub const Options = struct {
    /// In kilograms per cubic metre. That of water is 1000.
    density: f32 = 1000,
    /// Instead of a density.
    mass: ?f32 = null,
};

pub const AddError = Allocator.Error || error{
    InvalidShape,
    /// A place, velocity or mass is not finite, or a mass is not positive.
    InvalidBody,
};

pub fn init(gpa: Allocator) World {
    return .{ .gpa = gpa };
}

pub fn deinit(w: *World) void {
    w.slots.deinit(w.gpa);
    w.boxes.deinit(w.gpa);
    w.tree.deinit(w.gpa);
    w.pairs.deinit(w.gpa);
    w.* = undefined;
}

/// Works out the mass of a free body and adds it.
pub fn add(w: *World, body: Body, options: Options) AddError!Id {
    try body.shape.validate();
    var b = body;
    const q = b.rotation.lengthSquared();
    if (!(b.position.isFinite() and b.velocity.isFinite() and b.spin.isFinite() and q > 1e-12 and q < 1e12)) return error.InvalidBody;
    b.rotation = b.rotation.normalize();
    b.inverse_mass = 0;
    b.inverse_inertia = .zero;
    if (b.kind == .free) {
        const unit = b.shape.mass(1);
        const mass = options.mass orelse options.density * unit.mass;
        if (!(mass > 0 and std.math.isFinite(mass) and std.math.isFinite(1 / mass))) return error.InvalidBody;
        b.inverse_mass = 1 / mass;
        b.inverse_inertia = unit.inertia.scale(mass / unit.mass).inverse() orelse return error.InvalidBody;
    }
    if (w.first_free != none) {
        const index = w.first_free;
        const slot = &w.slots.items[index];
        w.first_free = slot.next_free;
        slot.body = b;
        return .{ .index = index, .generation = slot.generation };
    }
    try w.boxes.ensureTotalCapacity(w.gpa, w.slots.items.len + 1);
    try w.slots.append(w.gpa, .{ .body = b });
    return .{ .index = @intCast(w.slots.items.len - 1), .generation = 0 };
}

/// Does nothing if the body is gone already.
pub fn remove(w: *World, id: Id) void {
    if (w.get(id) == null) return;
    const slot = &w.slots.items[id.index];
    slot.* = .{ .body = null, .generation = slot.generation +% 1, .next_free = w.first_free };
    w.first_free = id.index;
}

/// Null if the body is gone. Valid until a body is added.
pub fn get(w: *World, id: Id) ?*Body {
    if (id.index >= w.slots.items.len) return null;
    const slot = &w.slots.items[id.index];
    if (slot.generation != id.generation) return null;
    return if (slot.body) |*b| b else null;
}

pub fn idOf(w: *const World, index: u32) Id {
    return .{ .index = index, .generation = w.slots.items[index].generation };
}

/// Moves everything on by `seconds`. If memory runs out, nothing has moved.
pub fn step(w: *World, seconds: f32) Allocator.Error!void {
    if (!(seconds > 0)) return;
    try w.findPairs(seconds);
    const h = seconds / @as(f32, @floatFromInt(w.substeps));
    for (0..w.substeps) |_| {
        for (w.slots.items) |*slot| if (slot.body) |*b| {
            if (b.kind == .free) accelerate(b, w.gravity, h);
        };
        for (w.slots.items) |*slot| if (slot.body) |*b| {
            if (b.kind != .fixed) move(b, h);
        };
    }
    for (w.slots.items) |*slot| if (slot.body) |*b| {
        b.force = .zero;
        b.torque = .zero;
    };
}

fn accelerate(b: *Body, gravity: Vec3, h: f32) void {
    b.velocity = b.velocity.add(gravity.scale(b.gravity_scale).add(b.force.scale(b.inverse_mass)).scale(h));
    b.velocity = b.velocity.scale(1 / (1 + h * b.drag));
    b.spin = b.spin.add(b.worldInverseInertia().apply(b.torque).scale(h));
    b.spin = b.spin.scale(1 / (1 + h * b.spin_drag));

    // Long bodies wobble when they spin. One round of Newton's method for the spin at the end of
    // the step, seen from the body, never adds energy, as a simple step would.
    const inertia = b.inverse_inertia.inverse() orelse return;
    const spin = b.rotation.conjugate().rotate(b.spin);
    const momentum = inertia.apply(spin);
    const wrong = spin.cross(momentum).scale(h);
    const slope = inertia.add(Mat3.cross(spin).mul(inertia).add(Mat3.cross(momentum).scale(-1)).scale(h));
    const correction = (slope.inverse() orelse return).apply(wrong);
    b.spin = b.rotation.rotate(spin.sub(correction));
}

fn move(b: *Body, h: f32) void {
    b.position = b.position.add(b.velocity.scale(h));
    const s = b.spin.scale(h / 2);
    const turn = (Quat{ .x = s.x, .y = s.y, .z = s.z, .w = 0 }).mul(b.rotation);
    const q = b.rotation;
    b.rotation = (Quat{ .x = q.x + turn.x, .y = q.y + turn.y, .z = q.z + turn.z, .w = q.w + turn.w }).normalize();
}

/// How near two bodies must be for `findPairs`, in metres.
const nearness = 0.02;

/// Fills `pairs` with bodies that may touch within `seconds`.
fn findPairs(w: *World, seconds: f32) Allocator.Error!void {
    const slots = w.slots.items;
    try w.boxes.resize(w.gpa, slots.len);
    for (w.boxes.items, slots) |*box, slot| {
        const b = slot.body orelse {
            // Far from everything, since the tree cannot do without it.
            box.* = .fromCenter(.splat(std.math.floatMax(f32) / 4), .zero);
            continue;
        };
        const now = b.shape.bounds(b.pose()).expand(nearness / 2.0);
        const way = b.velocity.scale(seconds);
        box.* = now.merge(.{ .min = now.min.add(way), .max = now.max.add(way) });
    }
    const tree: Bvh = try .init(w.gpa, w.boxes.items);
    w.tree.deinit(w.gpa);
    w.tree = tree;
    w.pairs.clearRetainingCapacity();
    for (slots, w.boxes.items, 0..) |slot, box, i| {
        const b = slot.body orelse continue;
        // Free bodies look for all others, so that pairs without one are never visited.
        if (b.kind != .free) continue;
        var it = tree.overlapping(box);
        while (it.next()) |j| {
            if (j == i or !w.boxes.items[j].overlaps(box)) continue;
            const other = slots[j].body orelse continue;
            if (other.kind == .free and j < i) continue;
            if (b.layers & other.touches == 0 or other.layers & b.touches == 0) continue;
            try w.pairs.append(w.gpa, .{ .a = @intCast(@min(i, j)), .b = @intCast(@max(i, j)) });
        }
    }
}

const testing = std.testing;

const ball: Shape = .{ .sphere = .{ .radius = 0.5 } };

test "bodies fall, and others do not" {
    var w: World = .init(testing.allocator);
    defer w.deinit();
    const falling = try w.add(.{ .shape = ball, .velocity = .init(2, 5, 0) }, .{});
    const fixed = try w.add(.{ .shape = ball, .kind = .fixed, .position = .init(50, 0, 0), .velocity = .one }, .{});
    const guided = try w.add(.{ .shape = ball, .kind = .guided, .position = .init(90, 0, 0), .velocity = .init(0, 1, 0) }, .{});
    for (0..120) |_| try w.step(1.0 / 60.0);
    // Small steps fall slightly further than the formula, by half a small step.
    try testing.expect(w.get(falling).?.position.distance(.init(4, 10 - 9.81 * 2, 0)) < 0.05);
    try testing.expectApproxEqAbs(5 - 9.81 * 2, w.get(falling).?.velocity.y, 1e-2);
    try testing.expectEqual(Vec3.init(50, 0, 0), w.get(fixed).?.position);
    try testing.expectApproxEqAbs(2, w.get(guided).?.position.y, 1e-4);
}

test "forces and impulses" {
    var w: World = .init(testing.allocator);
    defer w.deinit();
    w.gravity = .zero;
    const id = try w.add(.{ .shape = .{ .box = .splat(0.5) }, .spin_drag = 0 }, .{ .mass = 2 });
    const b = w.get(id).?;
    for (0..60) |_| {
        b.applyForce(.init(4, 0, 0), b.position);
        try w.step(1.0 / 60.0);
    }
    try testing.expectApproxEqAbs(2, b.velocity.x, 1e-4);
    // A push at a corner turns it as well. The inertia is 2/6.
    b.applyImpulse(.init(0, 2, 0), b.position.add(.init(0.5, 0, 0)));
    try testing.expectApproxEqAbs(1, b.velocity.y, 1e-4);
    try testing.expectApproxEqAbs(3, b.spin.z, 1e-3);
    try testing.expectApproxEqAbs(2.5, b.velocityAt(b.position.add(.init(0.5, 0, 0))).y, 1e-3);
}

test "a spinning body keeps its momentum and never gains energy" {
    var w: World = .init(testing.allocator);
    defer w.deinit();
    w.gravity = .zero;
    // Spinning about the middle axis is unstable, so it turns over again and again.
    const id = try w.add(.{ .shape = .{ .box = .init(0.1, 0.3, 0.6) }, .spin = .init(0.01, 5, 0), .spin_drag = 0 }, .{});
    const b = w.get(id).?;
    const Energy = struct {
        fn of(body: Body) [2]f32 {
            const momentum = body.worldInverseInertia().inverse().?.apply(body.spin);
            return .{ momentum.length(), momentum.dot(body.spin) / 2 };
        }
    };
    const start = Energy.of(b.*);
    var turned_over = false;
    for (0..600) |_| {
        try w.step(1.0 / 60.0);
        turned_over = turned_over or b.rotation.rotate(.init(0, 1, 0)).y < -0.9;
    }
    const end = Energy.of(b.*);
    try testing.expect(turned_over);
    try testing.expect(end[1] <= start[1] * 1.001 and end[1] > start[1] * 0.8);
    try testing.expectApproxEqRel(start[0], end[0], 0.1);
}

test "ids notice removal, and unusable bodies are refused" {
    var w: World = .init(testing.allocator);
    defer w.deinit();
    const a = try w.add(.{ .shape = ball }, .{});
    w.remove(a);
    w.remove(a);
    const b = try w.add(.{ .shape = ball }, .{});
    try testing.expect(a.index == b.index and w.get(a) == null and w.get(b) != null);
    try testing.expectError(error.InvalidShape, w.add(.{ .shape = .{ .box = .init(1, 0, 1) } }, .{}));
    try testing.expectError(error.InvalidBody, w.add(.{ .shape = ball }, .{ .mass = 0 }));
    try testing.expectError(error.InvalidBody, w.add(.{ .shape = ball, .position = .splat(std.math.nan(f32)) }, .{}));
}

test "pairs are the same as from looking at all" {
    var w: World = .init(testing.allocator);
    defer w.deinit();
    var prng: std.Random.DefaultPrng = .init(2);
    const random = prng.random();
    for (0..400) |i| {
        const id = try w.add(.{
            .shape = if (i % 3 == 0) .{ .box = .init(0.5, 1, 0.3) } else ball,
            .kind = if (i % 5 == 0) .fixed else .free,
            .position = .init(random.float(f32) * 12, random.float(f32) * 12, random.float(f32) * 12),
            .velocity = .init(random.float(f32) * 9, 0, 0),
            .layers = if (i % 7 == 0) 2 else 1,
            .touches = if (i % 7 == 0) 1 else 3,
        }, .{});
        if (i % 11 == 0) w.remove(id);
    }
    try w.findPairs(0.1);
    var expected: usize = 0;
    for (w.slots.items, 0..) |x, i| for (w.slots.items[0..i], 0..) |y, j| {
        const a = x.body orelse continue;
        const b = y.body orelse continue;
        if (a.kind == .fixed and b.kind == .fixed) continue;
        if (a.layers == 2 and b.layers == 2) continue;
        expected += @intFromBool(w.boxes.items[i].overlaps(w.boxes.items[j]));
    };
    try testing.expect(expected > 100);
    try testing.expectEqual(expected, w.pairs.items.len);
    for (w.pairs.items) |p| try testing.expect(p.a < p.b);
}

fn stepTwo(gpa: Allocator) !void {
    var w: World = .init(gpa);
    defer w.deinit();
    for (0..2) |i| _ = try w.add(.{ .shape = ball, .position = .init(@floatFromInt(i), 0, 0) }, .{});
    for (0..2) |_| try w.step(0.1);
}

test "running out of memory" {
    try testing.checkAllAllocationFailures(testing.allocator, stepTwo, .{});
}
