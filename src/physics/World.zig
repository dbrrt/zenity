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
const collide_mod = @import("collide.zig");
const solver = @import("solver.zig");
const Contact = solver.Contact;
const Mover = solver.Mover;
const joint_mod = @import("joint.zig");
const Joint = joint_mod.Joint;
const query = @import("query.zig");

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
contacts: std.ArrayList(Contact) = .empty,
/// Those of the last step, and where the first of each pair is in them.
last_contacts: std.ArrayList(Contact) = .empty,
known: std.AutoHashMapUnmanaged(Pair, u32) = .empty,
/// Shared by all free bodies that touch, directly or not. Refers to another slot, up to the first.
groups: std.ArrayList(u32) = .empty,
joints: std.ArrayList(JointSlot) = .empty,
first_free_joint: u32 = none,
/// Pairs that a joint keeps from touching.
joined: std.AutoHashMapUnmanaged(Pair, void) = .empty,
/// What began and stopped touching in the last step.
events: std.ArrayList(Event) = .empty,
touching: std.AutoHashMapUnmanaged(Pair, Touching) = .empty,
sensed: std.ArrayList(Sensed) = .empty,
steps: u32 = 0,
/// For queries, which see the bodies as they are now.
query_boxes: std.ArrayList(Aabb) = .empty,
query_tree: Bvh = .{ .nodes = &.{}, .items = &.{} },
is_current: bool = false,
/// Counts groups that fell asleep.
naps: u32 = 0,
/// Seconds for which bodies must be at rest to fall asleep. Null to keep them awake.
sleep_after: ?f32 = 0.5,

pub const castRay = query.castRay;
pub const castShape = query.castShape;
pub const overlap = query.overlap;

const none = std.math.maxInt(u32);

const Slot = struct { body: ?Body, generation: u32 = 0, next_free: u32 = none };

pub const Event = struct {
    kind: enum { began, ended },
    /// Either may be gone if the contact ended.
    a: Id,
    b: Id,
    /// The rest is only for contacts that began, and not for sensors.
    position: Vec3 = .zero,
    /// From the first to the second.
    normal: Vec3 = .zero,
    /// How fast they came together, in metres per second.
    speed: f32 = 0,
};

const Touching = struct { a: Id, b: Id, step: u32 };
const Sensed = struct { pair: Pair, position: Vec3 };

/// For slots without a body. Far from everything, since a tree cannot do without a box.
pub const nowhere: Aabb = .fromCenter(.splat(std.math.floatMax(f32) / 4), .zero);

const JointSlot = struct { joint: ?Joint, generation: u32 = 0, next_free: u32 = none };

/// Refers to a joint, and notices when it is gone.
pub const JointId = struct { index: u32, generation: u32 };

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
    /// How hard it is to slide on, from 0. Pairs use the geometric mean.
    friction: f32 = 0.6,
    /// The share of speed left after bouncing, from 0 to 1. Pairs use the larger one.
    restitution: f32 = 0,
    /// At rest until something touches it. Changing its velocity or pushing it wakes it. After
    /// moving it by hand, call `World.wake`.
    asleep: bool = false,
    /// For how many seconds it has been at rest.
    still_for: f32 = 0,
    /// Which bodies it fell asleep with.
    nap: u32 = 0,
    /// One bit for each group the body belongs to.
    layers: u32 = 1,
    /// Which groups it touches. Both bodies must agree.
    touches: u32 = std.math.maxInt(u32),
    /// Notices what touches it, and nothing more.
    sensor: bool = false,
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
    w.contacts.deinit(w.gpa);
    w.last_contacts.deinit(w.gpa);
    w.known.deinit(w.gpa);
    w.groups.deinit(w.gpa);
    w.joints.deinit(w.gpa);
    w.joined.deinit(w.gpa);
    w.events.deinit(w.gpa);
    w.touching.deinit(w.gpa);
    w.sensed.deinit(w.gpa);
    w.query_boxes.deinit(w.gpa);
    w.query_tree.deinit(w.gpa);
    w.* = undefined;
}

/// Works out the mass of a free body and adds it.
pub fn add(w: *World, body: Body, options: Options) AddError!Id {
    try body.shape.validate();
    var b = body;
    const q = b.rotation.lengthSquared();
    if (!(b.position.isFinite() and b.velocity.isFinite() and b.spin.isFinite() and q > 1e-12 and q < 1e12)) return error.InvalidBody;
    if (!(b.friction >= 0 and std.math.isFinite(b.friction) and b.restitution >= 0 and b.restitution <= 1)) return error.InvalidBody;
    b.rotation = b.rotation.normalize();
    if (b.kind == .fixed) {
        b.velocity = .zero;
        b.spin = .zero;
    }
    b.asleep = false;
    b.inverse_mass = 0;
    b.inverse_inertia = .zero;
    if (b.kind == .free) {
        if (b.shape == .surface) return error.InvalidBody;
        const unit = b.shape.mass(1);
        const mass = options.mass orelse options.density * unit.mass;
        if (!(mass > 0 and std.math.isFinite(mass) and std.math.isFinite(1 / mass))) return error.InvalidBody;
        b.inverse_mass = 1 / mass;
        b.inverse_inertia = unit.inertia.scale(mass / unit.mass).inverse() orelse return error.InvalidBody;
    }
    w.is_current = false;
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
    w.is_current = false;
    // What rests on it has to fall.
    if (id.index < w.boxes.items.len) for (w.boxes.items, 0..) |box, i| {
        if (i < w.slots.items.len and box.overlaps(w.boxes.items[id.index])) w.wakeSlot(@intCast(i));
    };
    for (w.joints.items, 0..) |slot, i| if (slot.joint) |j| {
        if (j.a == id.index or j.b == id.index) w.removeJoint(.{ .index = @intCast(i), .generation = slot.generation });
    };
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

pub const JointOptions = struct {
    kind: joint_mod.Kind,
    /// Where they are joined, in the world.
    at: Vec3,
    /// For rods and springs, where the second body is held. `at` is for the first.
    at_b: ?Vec3 = null,
    /// What hinges turn about, and sliders move along.
    axis: Vec3 = .init(1, 0, 0),
    /// Whether the two bodies can touch each other.
    collide: bool = false,
};

/// Joins two bodies as they are now. To join one to the world, use a fixed body. The joint goes
/// away with either of them.
pub fn join(w: *World, a: Id, b: Id, options: JointOptions) (Allocator.Error || error{InvalidJoint})!JointId {
    const at_b = options.at_b orelse options.at;
    const body_a, const body_b = .{ w.get(a) orelse return error.InvalidJoint, w.get(b) orelse return error.InvalidJoint };
    if (a.index == b.index or !options.at.isFinite() or !at_b.isFinite() or !options.axis.isFinite() or options.axis.maxAbs() == 0) return error.InvalidJoint;
    const ok = switch (options.kind) {
        .ball, .weld => true,
        inline .hinge, .slider => |v| v.limits.min <= v.limits.max and (if (v.motor) |m| std.math.isFinite(m.speed) and m.strength >= 0 else true),
        .rod => |v| v.min >= 0 and v.min <= v.max,
        .spring => |v| v.length >= 0 and std.math.isFinite(v.length) and v.frequency > 0 and std.math.isFinite(v.frequency) and v.damping >= 0,
    };
    if (!ok) return error.InvalidJoint;
    const turn: Quat = .between(.init(1, 0, 0), options.axis);
    const joint: Joint = .{
        .a = a.index,
        .b = b.index,
        .kind = options.kind,
        .frames = .{ body_a.pose().inverse().mul(.{ .position = options.at, .rotation = turn }), body_b.pose().inverse().mul(.{ .position = at_b, .rotation = turn }) },
        .collide = options.collide,
    };
    w.wake(a);
    w.wake(b);
    if (w.first_free_joint != none) {
        const index = w.first_free_joint;
        const slot = &w.joints.items[index];
        w.first_free_joint = slot.next_free;
        slot.joint = joint;
        return .{ .index = index, .generation = slot.generation };
    }
    try w.joints.append(w.gpa, .{ .joint = joint });
    return .{ .index = @intCast(w.joints.items.len - 1), .generation = 0 };
}

/// Does nothing if the joint is gone already.
pub fn removeJoint(w: *World, id: JointId) void {
    const joint = w.getJoint(id) orelse return;
    w.wakeSlot(joint.a);
    w.wakeSlot(joint.b);
    w.joints.items[id.index] = .{ .joint = null, .generation = id.generation +% 1, .next_free = w.first_free_joint };
    w.first_free_joint = id.index;
}

/// Null if the joint is gone. Its `kind` may be changed, such as for the speed of a motor. Wake one
/// of its bodies after that.
pub fn getJoint(w: *World, id: JointId) ?*Joint {
    if (id.index >= w.joints.items.len) return null;
    const slot = &w.joints.items[id.index];
    if (slot.generation != id.generation) return null;
    return if (slot.joint) |*j| j else null;
}

/// The angle of a hinge, how far a slider has moved, or how far apart the points of others are.
pub fn travel(w: *World, id: JointId) ?f32 {
    const j = w.getJoint(id) orelse return null;
    return j.travel(w.slots.items[j.a].body.?.pose(), w.slots.items[j.b].body.?.pose());
}

/// Tells queries that bodies were moved by hand.
pub fn changed(w: *World) void {
    w.is_current = false;
}

/// Wakes a body and all that fell asleep with it.
pub fn wake(w: *World, id: Id) void {
    if (w.get(id) != null) w.wakeSlot(id.index);
}

fn wakeSlot(w: *World, index: u32) void {
    const body = w.slots.items[index].body orelse return;
    if (!body.asleep) return;
    for (w.slots.items) |*slot| if (slot.body) |*b| {
        if (b.asleep and b.nap == body.nap) {
            b.asleep = false;
            b.still_for = 0;
        }
    };
}

/// Moves everything on by `seconds`. If memory runs out, nothing has moved.
pub fn step(w: *World, seconds: f32) Allocator.Error!void {
    if (!(seconds > 0)) return;
    for (w.slots.items, 0..) |slot, i| if (slot.body) |b| {
        const pushed = b.velocity.maxAbs() + b.spin.maxAbs() + b.force.maxAbs() + b.torque.maxAbs() > 0;
        if (b.asleep and pushed) w.wakeSlot(@intCast(i));
    };
    w.wakeJoined();
    w.joined.clearRetainingCapacity();
    for (w.joints.items) |slot| if (slot.joint) |j| {
        if (!j.collide) try w.joined.put(w.gpa, .{ .a = @min(j.a, j.b), .b = @max(j.a, j.b) }, {});
    };
    // Each round wakes at least one body, or is the last.
    while (true) {
        try w.findPairs(seconds);
        if (!try w.findContacts(seconds)) break;
        w.wakeJoined();
    }
    try w.groups.resize(w.gpa, w.slots.items.len);
    const touches: u32 = @intCast(w.contacts.items.len + w.sensed.items.len);
    try w.touching.ensureUnusedCapacity(w.gpa, touches);
    w.events.clearRetainingCapacity();
    try w.events.ensureTotalCapacity(w.gpa, w.touching.count() + 2 * touches);
    // Everything that needs memory is done.
    w.is_current = false;
    std.mem.swap(std.ArrayList(Contact), &w.contacts, &w.last_contacts);
    const contacts = w.last_contacts.items;

    const h = seconds / @as(f32, @floatFromInt(w.substeps));
    const soft: solver.Softness = .forContacts(h);
    for (0..w.substeps) |_| {
        for (w.slots.items) |*slot| if (slot.body) |*b| {
            if (b.kind == .free and !b.asleep) accelerate(b, w.gravity, h);
        };
        w.solveJoints(h, soft, .start);
        for (contacts) |*c| c.warmStart(w.mover(c.a), w.mover(c.b));
        w.solveJoints(h, .init(@min(60, 0.25 / h), 2, h), .solve);
        for (contacts) |*c| c.solve(w.mover(c.a), w.mover(c.b), h, soft);
        for (w.slots.items) |*slot| if (slot.body) |*b| {
            if (b.kind != .fixed and !b.asleep) move(b, h);
        };
        w.solveJoints(h, null, .solve);
        // Takes back the speed that pushing overlaps apart has added.
        for (contacts) |*c| c.solve(w.mover(c.a), w.mover(c.b), h, null);
    }
    for (contacts) |*c| c.bounce(w.mover(c.a), w.mover(c.b));
    for (w.slots.items) |*slot| if (slot.body) |*b| {
        b.force = .zero;
        b.torque = .zero;
    };
    w.findEvents(contacts);
    w.fallAsleep(contacts, seconds);
}

fn findEvents(w: *World, contacts: []Contact) void {
    w.steps +%= 1;
    for (contacts) |*c| for (c.points()) |p| {
        // Fast bodies may have bounced within the step.
        if (p.separation > 0 and p.most_impulse == 0) continue;
        const at = w.slots.items[c.a].body.?.pose().apply(p.local[0]);
        w.noteTouch(.{ .a = c.a, .b = c.b }, at, c.normal, @max(0, -p.approach));
        break;
    };
    for (w.sensed.items) |s| w.noteTouch(s.pair, s.position, .zero, 0);
    const first_ended = w.events.items.len;
    var it = w.touching.iterator();
    while (it.next()) |entry| {
        const t = entry.value_ptr.*;
        if (t.step == w.steps) continue;
        if (w.get(t.a)) |a| if (w.get(t.b)) |b| {
            // Nobody has looked at bodies that rest.
            if (!looks(a.*) and !looks(b.*)) continue;
        };
        w.events.appendAssumeCapacity(.{ .kind = .ended, .a = t.a, .b = t.b });
    }
    for (w.events.items[first_ended..]) |e| _ = w.touching.remove(.{ .a = e.a.index, .b = e.b.index });
}

fn noteTouch(w: *World, pair: Pair, position: Vec3, normal: Vec3, speed: f32) void {
    const now: Touching = .{ .a = w.idOf(pair.a), .b = w.idOf(pair.b), .step = w.steps };
    const entry = w.touching.getOrPutAssumeCapacity(pair);
    defer entry.value_ptr.* = now;
    if (entry.found_existing) {
        const old = entry.value_ptr.*;
        if (std.meta.eql(old.a, now.a) and std.meta.eql(old.b, now.b)) return;
        // A new body has taken the place of one that is gone.
        w.events.appendAssumeCapacity(.{ .kind = .ended, .a = old.a, .b = old.b });
    }
    w.events.appendAssumeCapacity(.{ .kind = .began, .a = now.a, .b = now.b, .position = position, .normal = normal, .speed = speed });
}

/// Bodies that are joined to one that moves cannot sleep.
fn wakeJoined(w: *World) void {
    var again = true;
    while (again) {
        again = false;
        for (w.joints.items) |slot| if (slot.joint) |j| {
            const a, const b = .{ &w.slots.items[j.a].body.?, &w.slots.items[j.b].body.? };
            if (a.asleep and looks(b.*)) w.wakeSlot(j.a) else if (b.asleep and looks(a.*)) w.wakeSlot(j.b) else continue;
            again = true;
        };
    }
}

fn solveJoints(w: *World, h: f32, soft: ?solver.Softness, stage: enum { start, solve }) void {
    for (w.joints.items) |*slot| if (slot.joint) |*j| {
        const a, const b = .{ w.mover(j.a), w.mover(j.b) };
        if (!looks(a.body.*) and !looks(b.body.*)) continue;
        switch (stage) {
            .start => j.warmStart(a, b, h),
            .solve => j.solve(a, b, h, soft),
        }
    };
}

fn mover(w: *World, index: u32) Mover {
    return .init(&w.slots.items[index].body.?);
}

/// Fills `contacts` for all pairs. Returns whether a body woke, so that this has to be done again.
fn findContacts(w: *World, seconds: f32) Allocator.Error!bool {
    w.contacts.clearRetainingCapacity();
    w.known.clearRetainingCapacity();
    w.sensed.clearRetainingCapacity();
    for (w.last_contacts.items, 0..) |*c, i| {
        for (c.points()) |*p| p.used = false;
        const entry = try w.known.getOrPut(w.gpa, .{ .a = c.a, .b = c.b });
        if (!entry.found_existing) entry.value_ptr.* = @intCast(i);
    }
    var woke = false;
    for (w.pairs.items) |pair| {
        const a, const b = .{ w.mover(pair.a), w.mover(pair.b) };
        if (a.body.sensor or b.body.sensor) {
            if (senses(a.body.*, b.body.*)) |position| try w.sensed.append(w.gpa, .{ .pair = pair, .position = position });
            continue;
        }
        // Looking ahead as far as they move keeps fast bodies from passing through thin ones.
        const way = b.body.velocity.sub(a.body.velocity).length() * seconds;
        const margin = nearness + way;
        const first = w.contacts.items.len;
        if (a.body.shape == .surface or b.body.shape == .surface) {
            const flip = b.body.shape == .surface;
            const ground, const other = if (flip) .{ b.body, a.body } else .{ a.body, b.body };
            const found = collide_mod.collideSurface(ground.shape.surface, ground.pose(), other.shape, other.pose(), margin);
            for (0..found.len) |i| {
                const m = found.get(i);
                try w.contacts.append(w.gpa, .init(pair.a, pair.b, a, b, if (flip) m.flipped() else m));
            }
        } else {
            const m = collide_mod.collide(a.body.shape, a.body.pose(), b.body.shape, b.body.pose(), margin);
            if (m.len > 0) try w.contacts.append(w.gpa, .init(pair.a, pair.b, a, b, m));
        }
        const new = w.contacts.items[first..];
        if (new.len == 0) continue;
        for ([_]u32{ pair.a, pair.b }) |i| if (w.slots.items[i].body.?.asleep) {
            w.wakeSlot(i);
            woke = true;
        };
        if (w.known.get(pair)) |start| for (w.last_contacts.items[start..]) |*old| {
            if (old.a != pair.a or old.b != pair.b) break;
            for (new) |*c| c.continueFrom(old);
        };
    }
    return woke;
}

/// A place where two bodies touch, without looking ahead.
fn senses(a: Body, b: Body) ?Vec3 {
    if (a.shape == .surface or b.shape == .surface) {
        const ground, const other = if (a.shape == .surface) .{ a, b } else .{ b, a };
        if (other.shape == .surface) return null;
        const found = collide_mod.collideSurface(ground.shape.surface, ground.pose(), other.shape, other.pose(), 0);
        return if (found.len > 0) found.get(0).buffer[0].position else null;
    }
    const m = collide_mod.collide(a.shape, a.pose(), b.shape, b.pose(), 0);
    return if (m.len > 0) m.buffer[0].position else null;
}

/// Puts groups to sleep in which nothing has moved for a while.
fn fallAsleep(w: *World, contacts: []const Contact, seconds: f32) void {
    const patience = w.sleep_after orelse return;
    const groups = w.groups.items;
    for (groups, 0..) |*g, i| g.* = @intCast(i);
    for (w.slots.items) |*slot| if (slot.body) |*b| {
        if (b.asleep) continue;
        const still = b.velocity.length() < 0.05 and b.spin.length() < 0.05;
        b.still_for = if (still) b.still_for + seconds else 0;
    };
    for (contacts) |c| {
        const a, const b = .{ &w.slots.items[c.a].body.?, &w.slots.items[c.b].body.? };
        // What stands on a moving platform moves with it.
        for ([_]*Body{ a, b }, [_]*Body{ b, a }) |one, other| {
            if (one.kind == .guided and (one.velocity.maxAbs() > 0 or one.spin.maxAbs() > 0)) other.still_for = 0;
        }
        if (a.kind != .free or b.kind != .free) continue;
        const x, const y = .{ firstOf(groups, c.a), firstOf(groups, c.b) };
        groups[@max(x, y)] = @min(x, y);
    }
    for (w.joints.items) |slot| if (slot.joint) |j| {
        const a, const b = .{ &w.slots.items[j.a].body.?, &w.slots.items[j.b].body.? };
        for ([_]*Body{ a, b }, [_]*Body{ b, a }) |one, other| {
            if (one.kind == .guided and looks(one.*)) other.still_for = 0;
        }
        if (a.kind != .free or b.kind != .free) continue;
        const x, const y = .{ firstOf(groups, j.a), firstOf(groups, j.b) };
        groups[@max(x, y)] = @min(x, y);
    };
    // The first of each group gets the shortest rest of all.
    for (w.slots.items, 0..) |slot, i| if (slot.body) |b| {
        if (b.kind != .free or b.asleep) continue;
        const first = &w.slots.items[firstOf(groups, @intCast(i))].body.?;
        first.still_for = @min(first.still_for, b.still_for);
    };
    for (w.slots.items, 0..) |*slot, i| if (slot.body) |*b| {
        if (b.kind != .free or b.asleep) continue;
        const first = firstOf(groups, @intCast(i));
        if (w.slots.items[first].body.?.still_for < patience) continue;
        // The first of a group has the lowest index, so it is always the first to get here.
        if (first == i) w.naps +%= 1;
        b.nap = if (first == i) w.naps else w.slots.items[first].body.?.nap;
        b.asleep = true;
        b.velocity = .zero;
        b.spin = .zero;
    };
}

fn firstOf(groups: []u32, index: u32) u32 {
    var i = index;
    while (groups[i] != i) {
        groups[i] = groups[groups[i]];
        i = groups[i];
    }
    return i;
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
            box.* = nowhere;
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
        if (!looks(b)) continue;
        var it = tree.overlapping(box);
        while (it.next()) |j| {
            if (j == i or !w.boxes.items[j].overlaps(box)) continue;
            const other = slots[j].body orelse continue;
            if (looks(other) and j < i) continue;
            if (b.kind != .free and other.kind != .free and !b.sensor and !other.sensor) continue;
            if (b.layers & other.touches == 0 or other.layers & b.touches == 0) continue;
            const pair: Pair = .{ .a = @intCast(@min(i, j)), .b = @intCast(@max(i, j)) };
            if (w.joined.contains(pair)) continue;
            try w.pairs.append(w.gpa, pair);
        }
    }
}

/// Whether a body can come to touch others by itself. Pairs without such a body are never visited.
fn looks(b: Body) bool {
    return switch (b.kind) {
        .fixed => false,
        .guided => b.velocity.maxAbs() > 0 or b.spin.maxAbs() > 0,
        .free => !b.asleep,
    };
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

const floor: Body = .{ .shape = .{ .box = .init(50, 1, 50) }, .kind = .fixed, .position = .init(0, -1, 0) };

fn run(w: *World, seconds: f32) !void {
    for (0..@intFromFloat(@round(seconds * 60))) |_| try w.step(1.0 / 60.0);
}

test "bodies come to rest on the floor" {
    var w: World = .init(testing.allocator);
    defer w.deinit();
    _ = try w.add(floor, .{});
    const shapes = [_]Shape{ ball, .{ .box = .init(0.5, 0.25, 0.5) }, .{ .capsule = .{ .radius = 0.2, .half_height = 0.5 } } };
    var ids: [3]Id = undefined;
    for (&ids, shapes, 0..) |*id, s, i| id.* = try w.add(.{ .shape = s, .position = .init(@as(f32, @floatFromInt(i)) * 3, 2, 0), .rotation = if (i == 2) .fromAxisAngle(.init(0, 0, 1), 1.2) else .identity }, .{});
    try run(&w, 4);
    for (ids, [_]f32{ 0.5, 0.25, 0.2 }) |id, height| {
        const b = w.get(id).?;
        try testing.expectApproxEqAbs(height, b.position.y, 0.01);
        try testing.expect(b.velocity.length() < 0.05);
    }
}

test "friction stops a sliding box after the right distance" {
    var w: World = .init(testing.allocator);
    defer w.deinit();
    _ = try w.add(floor, .{});
    // The mean of 0.6 and this is 0.5.
    const id = try w.add(.{ .shape = .{ .box = .init(0.5, 0.2, 0.5) }, .position = .init(0, 0.195, 0), .velocity = .init(4, 0, 0), .friction = 0.25 / 0.6 }, .{});
    try run(&w, 2);
    try testing.expectApproxEqAbs(4.0 * 4.0 / (2 * 0.5 * 9.81), w.get(id).?.position.x, 0.08);
}

test "a slope holds a box up to the angle of its friction" {
    for ([_]f32{ 0.45, 0.65 }) |angle| {
        var w: World = .init(testing.allocator);
        defer w.deinit();
        const turn: Quat = .fromAxisAngle(.init(0, 0, 1), angle);
        _ = try w.add(.{ .shape = .{ .box = .init(50, 1, 50) }, .kind = .fixed, .rotation = turn }, .{});
        const start = turn.rotate(.init(0, 1.295, 0));
        const id = try w.add(.{ .shape = .{ .box = .init(0.5, 0.3, 0.5) }, .position = start, .rotation = turn }, .{});
        try run(&w, 1);
        const way = w.get(id).?.position.distance(start);
        // The tangent of the limit is 0.6, so it is at 0.54.
        const speeding = 9.81 * (@sin(angle) - 0.6 * @cos(angle));
        if (angle < 0.54) try testing.expect(way < 0.01) else try testing.expectApproxEqRel(speeding / 2, way, 0.1);
    }
}

test "bouncing keeps the given share of speed, and hits keep the momentum" {
    var w: World = .init(testing.allocator);
    defer w.deinit();
    _ = try w.add(floor, .{});
    const id = try w.add(.{ .shape = ball, .position = .init(0, 2.5, 0), .restitution = 0.8 }, .{});
    var top: f32 = 0;
    for (0..90) |i| {
        try w.step(1.0 / 60.0);
        const b = w.get(id).?;
        if (i > 40 and b.velocity.y > 0) top = @max(top, b.position.y - 0.5);
    }
    try testing.expectApproxEqAbs(0.64 * 2, top, 0.12);

    w.gravity = .zero;
    const light = try w.add(.{ .shape = ball, .position = .init(20, 5, 0), .velocity = .init(3, 0, 0), .restitution = 1, .friction = 0 }, .{ .mass = 1 });
    const heavy = try w.add(.{ .shape = ball, .position = .init(22, 5, 0), .restitution = 1 }, .{ .mass = 2 });
    try run(&w, 1);
    try testing.expectApproxEqAbs(-1, w.get(light).?.velocity.x, 0.02);
    try testing.expectApproxEqAbs(2, w.get(heavy).?.velocity.x, 0.02);
}

test "fast bodies do not pass through thin walls" {
    for ([_]Shape{ .{ .sphere = .{ .radius = 0.1 } }, .{ .box = .splat(0.1) } }) |s| {
        var w: World = .init(testing.allocator);
        defer w.deinit();
        _ = try w.add(.{ .shape = .{ .box = .init(0.02, 5, 5) }, .kind = .fixed }, .{});
        const id = try w.add(.{ .shape = s, .position = .init(-10.3, 0, 0), .velocity = .init(300, 0, 0) }, .{});
        try run(&w, 0.5);
        try testing.expect(w.get(id).?.position.x < 0);
    }
}

test "a stack stands, sleeps, and falls when its floor goes" {
    var w: World = .init(testing.allocator);
    defer w.deinit();
    const ground = try w.add(floor, .{});
    var ids: [10]Id = undefined;
    for (&ids, 0..) |*id, i| id.* = try w.add(.{ .shape = .{ .box = .splat(0.5) }, .position = .init(0, 0.5 + @as(f32, @floatFromInt(i)) * 1.01, 0) }, .{});
    try run(&w, 5);
    for (ids, 0..) |id, i| {
        const b = w.get(id).?;
        try testing.expect(b.asleep);
        try testing.expect(b.position.distance(.init(0, 0.5 + @as(f32, @floatFromInt(i)), 0)) < 0.08);
    }
    try testing.expectEqual(0, w.last_contacts.items.len);
    // Something that lands on top wakes them all.
    const visitor = try w.add(.{ .shape = ball, .position = .init(0, 11, 0) }, .{});
    try run(&w, 0.4);
    try testing.expect(!w.get(ids[0]).?.asleep);
    w.remove(visitor);
    try run(&w, 4);
    try testing.expect(w.get(ids[0]).?.asleep);
    w.remove(ground);
    try run(&w, 0.5);
    for (ids) |id| try testing.expect(!w.get(id).?.asleep and w.get(id).?.velocity.y < -4);
}

test "a sleeping body notices pushes and platforms" {
    var w: World = .init(testing.allocator);
    defer w.deinit();
    const lift = try w.add(.{ .shape = .{ .box = .init(2, 0.5, 2) }, .kind = .guided, .position = .init(0, -0.5, 0) }, .{});
    const id = try w.add(.{ .shape = .{ .box = .splat(0.5) }, .position = .init(0, 0.5, 0) }, .{});
    try run(&w, 2);
    try testing.expect(w.get(id).?.asleep);
    w.get(lift).?.velocity = .init(0, 1, 0);
    try run(&w, 1);
    try testing.expectApproxEqAbs(1.5, w.get(id).?.position.y, 0.03);
    w.get(lift).?.velocity = .zero;
    try run(&w, 2);
    try testing.expect(w.get(id).?.asleep);
    w.get(id).?.applyImpulse(.init(0, 9000, 0), w.get(id).?.position);
    try run(&w, 0.1);
    try testing.expect(!w.get(id).?.asleep and w.get(id).?.velocity.y > 5);
}

test "hulls stack like boxes" {
    var w: World = .init(testing.allocator);
    defer w.deinit();
    _ = try w.add(floor, .{});
    var points: [12]Vec3 = undefined;
    for (&points, 0..) |*p, i| {
        const a = std.math.tau * @as(f32, @floatFromInt(i % 6)) / 6;
        p.* = .init(@cos(a) * 0.5, if (i < 6) 0 else 0.4, @sin(a) * 0.5);
    }
    const hull: @import("Hull.zig") = try .init(testing.allocator, &points);
    defer hull.deinit(testing.allocator);
    try testing.expectEqual(8, hull.polytope.normals.len);
    var ids: [5]Id = undefined;
    for (&ids, 0..) |*id, i| id.* = try w.add(.{ .shape = .{ .hull = &hull }, .position = .init(0, 0.25 + 0.42 * @as(f32, @floatFromInt(i)), 0), .rotation = .fromAxisAngle(.init(0, 1, 0), @floatFromInt(i)) }, .{});
    try run(&w, 4);
    for (ids, 0..) |id, i| {
        const b = w.get(id).?;
        try testing.expect(b.asleep);
        try testing.expect(b.position.distance(.init(0, 0.2 + 0.4 * @as(f32, @floatFromInt(i)), 0)) < 0.05);
    }
}

test "nothing trips over the inner edges of a surface" {
    const gpa = testing.allocator;
    const mesh = try @import("../shapes.zig").grid(gpa, .{ .width = 40, .depth = 40, .columns = 37, .rows = 41 });
    defer mesh.deinit(gpa);
    const surface: @import("Surface.zig") = try .init(gpa, mesh);
    defer surface.deinit(gpa);
    const shapes = [_]Shape{ ball, .{ .box = .init(0.4, 0.2, 0.3) }, .{ .capsule = .{ .radius = 0.2, .half_height = 0.4 } } };
    for (shapes, [_]f32{ 0.5, 0.2, 0.2 }) |s, height| {
        var w: World = .init(gpa);
        defer w.deinit();
        _ = try w.add(.{ .shape = .{ .surface = &surface }, .kind = .fixed, .friction = 0 }, .{});
        const id = try w.add(.{
            .shape = s,
            .position = .init(-8, height - 0.004, 0.3),
            .rotation = if (s == .capsule) .fromAxisAngle(.init(0, 0, 1), std.math.pi / 2.0) else .identity,
            .velocity = .init(5, 0, 1.3),
        }, .{});
        for (0..180) |_| {
            try w.step(1.0 / 60.0);
            const b = w.get(id).?;
            try testing.expect(b.velocity.distance(.init(5, 0, 1.3)) < 0.02);
            try testing.expectApproxEqAbs(height, b.position.y, 0.006);
        }
    }
}

test "bodies land on the outside of a surface, and rest on its edges" {
    const gpa = testing.allocator;
    const surface: @import("Surface.zig") = try .init(gpa, @import("../zenity.zig").meshes.cube);
    defer surface.deinit(gpa);
    for ([_]Shape{ ball, .{ .box = .splat(0.3) }, .{ .capsule = .{ .radius = 0.2, .half_height = 0.4 } } }, [_]f32{ 0.5, 0.3, 0.6 }) |s, height| {
        var w: World = .init(gpa);
        defer w.deinit();
        w.gravity = .init(0, -5, 0);
        _ = try w.add(.{ .shape = .{ .surface = &surface }, .kind = .fixed }, .{});
        const id = try w.add(.{ .shape = s, .position = .init(0.05, 1.5, 0.1) }, .{});
        try run(&w, 1.5);
        try testing.expectApproxEqAbs(0.5 + height, w.get(id).?.position.y, 0.02);
        // From the side it is stopped as well.
        const side = try w.add(.{ .shape = s, .position = .init(-3, 0.4, 0), .velocity = .init(6, 0, 0), .gravity_scale = 0 }, .{});
        for (0..60) |_| {
            try w.step(1.0 / 60.0);
            try testing.expect(w.get(side).?.position.x < -0.6);
        }
    }
    var w: World = .init(gpa);
    defer w.deinit();
    try testing.expectError(error.InvalidBody, w.add(.{ .shape = .{ .surface = &surface } }, .{}));
}

test "a ball rolls over a gently rounded hill without sinking in" {
    const gpa = testing.allocator;
    const mesh = try @import("../shapes.zig").sphere(gpa, .{ .radius = 20, .segments = 128, .rings = 64 });
    defer mesh.deinit(gpa);
    const surface: @import("Surface.zig") = try .init(gpa, mesh);
    defer surface.deinit(gpa);
    var w: World = .init(gpa);
    defer w.deinit();
    _ = try w.add(.{ .shape = .{ .surface = &surface }, .kind = .fixed }, .{});
    const id = try w.add(.{ .shape = ball, .position = .init(0.3, 20.48, 0.2), .velocity = .init(1, 0, 0.7) }, .{});
    for (0..180) |_| {
        try w.step(1.0 / 60.0);
        // The flat parts are up to 0.03 below the round ones.
        const height = w.get(id).?.position.length();
        try testing.expect(height > 20.45 and height < 20.52);
    }
}

const small_box: Shape = .{ .box = .splat(0.1) };

test "a pendulum swings as long as the formula says, and keeps its length" {
    var w: World = .init(testing.allocator);
    defer w.deinit();
    const hook = try w.add(.{ .shape = small_box, .kind = .fixed }, .{});
    for ([_]joint_mod.Kind{ .{ .rod = .{ .min = 2, .max = 2 } }, .ball }) |kind| {
        const start: Vec3 = .init(2 * @sin(0.2), -2 * @cos(0.2), 0);
        const bob = try w.add(.{ .shape = .{ .sphere = .{ .radius = 0.01 } }, .position = start, .spin_drag = 0 }, .{});
        _ = try w.join(hook, bob, .{ .kind = kind, .at = .zero, .at_b = if (kind == .rod) start else null });
        var crossings: usize = 0;
        var last: f32 = 1;
        var time: f32 = 0;
        // The third crossing of the middle is after one and a quarter swings.
        while (crossings < 3) : (time += 1.0 / 60.0) {
            try testing.expect(time < 10);
            try w.step(1.0 / 60.0);
            const p = w.get(bob).?.position;
            try testing.expectApproxEqAbs(2, p.length(), 0.01);
            if (p.x * last < 0) crossings += 1;
            last = p.x;
        }
        // Wider swings take slightly longer.
        const period = std.math.tau * @sqrt(2.0 / 9.81) * (1 + 0.04 / 16.0);
        try testing.expectApproxEqAbs(1.25 * period, time, 0.04);
        w.remove(bob);
    }
}

test "a hinge turns about its axis only, up to its limits, and its motor drives it" {
    var w: World = .init(testing.allocator);
    defer w.deinit();
    const wall = try w.add(.{ .shape = small_box, .kind = .fixed }, .{});
    const door = try w.add(.{ .shape = .{ .box = .init(0.5, 1, 0.05) }, .position = .init(0.6, 0, 0) }, .{});
    const hinge = try w.join(wall, door, .{ .kind = .{ .hinge = .{ .limits = .{ .min = -0.5, .max = 1.2 } } }, .at = .init(0.1, 0, 0), .axis = .init(0, 1, 0) });
    w.get(door).?.applyImpulse(.init(0, 200, -400), .init(1, 0.4, 0));
    var most: f32 = 0;
    for (0..120) |_| {
        try w.step(1.0 / 60.0);
        most = @max(most, w.travel(hinge).?);
        try testing.expect(w.get(door).?.rotation.rotate(.init(0, 1, 0)).y > 0.9999);
        try testing.expectApproxEqAbs(0, w.get(door).?.position.y, 0.01);
    }
    try testing.expect(most > 1.1 and most < 1.23);
    w.getJoint(hinge).?.kind.hinge.motor = .{ .speed = 2, .strength = 1e4 };
    w.wake(door);
    try run(&w, 1.5);
    try testing.expectApproxEqAbs(1.2, w.travel(hinge).?, 0.02);
    w.getJoint(hinge).?.kind.hinge.motor.?.speed = -2;
    w.wake(door);
    try run(&w, 0.4);
    try testing.expectApproxEqAbs(-2, w.get(door).?.spin.y, 0.02);
    try run(&w, 1.5);
    try testing.expectApproxEqAbs(-0.5, w.travel(hinge).?, 0.02);
}

test "a slider with a motor lifts as much as it is strong" {
    var w: World = .init(testing.allocator);
    defer w.deinit();
    const base = try w.add(.{ .shape = small_box, .kind = .fixed }, .{});
    const cage = try w.add(.{ .shape = small_box, .position = .init(0.5, 0, 0) }, .{ .mass = 10 });
    const lift = try w.join(base, cage, .{ .kind = .{ .slider = .{ .limits = .{ .min = -1, .max = 2 }, .motor = .{ .speed = 1, .strength = 120 } } }, .at = .init(0.5, 0, 0), .axis = .init(0, 1, 0) });
    try run(&w, 1);
    // It has 21.9 N to spare, so it takes about half a second to get up to speed.
    try testing.expectApproxEqAbs(1, w.get(cage).?.velocity.y, 0.02);
    try testing.expectApproxEqAbs(0.77, w.travel(lift).?, 0.05);
    try run(&w, 2);
    try testing.expectApproxEqAbs(2, w.travel(lift).?, 0.02);
    // Too weak.
    w.getJoint(lift).?.kind.slider.motor.?.strength = 90;
    w.wake(cage);
    try run(&w, 4);
    try testing.expectApproxEqAbs(-1, w.travel(lift).?, 0.02);
    try testing.expect(@abs(w.get(cage).?.position.x - 0.5) < 0.01);
    try testing.expect(w.get(cage).?.rotation.rotate(.init(1, 0, 0)).x > 0.999);
}

test "a spring swings at its frequency and comes to rest where forces balance" {
    var w: World = .init(testing.allocator);
    defer w.deinit();
    const hook = try w.add(.{ .shape = small_box, .kind = .fixed }, .{});
    const bob = try w.add(.{ .shape = small_box, .position = .init(0, -1, 0) }, .{});
    _ = try w.join(hook, bob, .{ .kind = .{ .spring = .{ .length = 1, .frequency = 1, .damping = 0.1 } }, .at = .zero, .at_b = .init(0, -1, 0) });
    // The stretch is g / (2 pi f)^2.
    const rest = -1 - 9.81 / (std.math.tau * std.math.tau);
    try run(&w, 0.5);
    // The far end of the first swing, which damping makes a little shorter.
    try testing.expectApproxEqAbs(rest - 0.248 * 0.73, w.get(bob).?.position.y, 0.03);
    try run(&w, 8);
    try testing.expectApproxEqAbs(rest, w.get(bob).?.position.y, 0.01);
}

test "a chain hangs together, and a welded cantilever stays stiff" {
    var w: World = .init(testing.allocator);
    defer w.deinit();
    var ids: [2][8]Id = undefined;
    for (&ids, [_]joint_mod.Kind{ .ball, .weld }, 0..) |*row, kind, k| {
        const z: f32 = @floatFromInt(k * 5);
        for (row, 0..) |*id, i| {
            const x: f32 = @floatFromInt(i);
            id.* = try w.add(.{ .shape = .{ .box = .init(0.5, 0.1, 0.1) }, .kind = if (i == 0) .fixed else .free, .position = .init(x, 0, z) }, .{});
            if (i > 0) _ = try w.join(row[i - 1], id.*, .{ .kind = kind, .at = .init(x - 0.5, 0, z) });
        }
    }
    for (0..240) |_| {
        try w.step(1.0 / 60.0);
        const row = ids[0];
        for (row[0 .. row.len - 1], row[1..]) |a, b| {
            const end = w.get(a).?.pose().apply(.init(0.5, 0, 0));
            try testing.expect(end.distance(w.get(b).?.pose().apply(.init(-0.5, 0, 0))) < 0.03);
        }
    }
    try testing.expect(w.get(ids[1][7]).?.position.y > -1);
    // Without the first link, everything falls, and its joint is gone.
    const joints = w.joints.items.len;
    w.remove(ids[1][0]);
    try testing.expectEqual(1, w.joints.items[7].generation);
    try testing.expectEqual(joints, w.joints.items.len);
    try run(&w, 1);
    try testing.expect(w.get(ids[1][7]).?.velocity.y < -8);
    try testing.expectError(error.InvalidJoint, w.join(ids[0][0], ids[1][0], .{ .kind = .ball, .at = .zero }));
}

fn countEvents(w: *const World, kind: @FieldType(Event, "kind"), a: Id, b: Id) usize {
    var n: usize = 0;
    for (w.events.items) |e| {
        const same = (std.meta.eql(e.a, a) and std.meta.eql(e.b, b)) or (std.meta.eql(e.a, b) and std.meta.eql(e.b, a));
        if (e.kind == kind and same) n += 1;
    }
    return n;
}

test "contacts begin once and end once, also through sleep and removal" {
    var w: World = .init(testing.allocator);
    defer w.deinit();
    const ground = try w.add(floor, .{});
    const id = try w.add(.{ .shape = .{ .box = .splat(0.5) }, .position = .init(0, 2, 0) }, .{});
    var began: usize = 0;
    var ended: usize = 0;
    for (0..180) |_| {
        try w.step(1.0 / 60.0);
        began += countEvents(&w, .began, ground, id);
        ended += countEvents(&w, .ended, ground, id);
        if (began == 1 and w.events.items.len > 0) {
            // Falling by 1.5 m.
            try testing.expectApproxEqAbs(@sqrt(2 * 9.81 * 1.5), w.events.items[0].speed, 0.2);
            try testing.expectApproxEqAbs(0, w.events.items[0].position.y, 0.1);
        }
    }
    try testing.expect(w.get(id).?.asleep);
    try testing.expectEqual(1, began);
    try testing.expectEqual(0, ended);
    w.remove(id);
    // Takes the slot of the old one at the same place.
    const new = try w.add(.{ .shape = .{ .box = .splat(0.5) }, .position = .init(0, 0.495, 0) }, .{});
    try testing.expectEqual(id.index, new.index);
    try w.step(1.0 / 60.0);
    try testing.expectEqual(1, countEvents(&w, .ended, ground, id));
    try testing.expectEqual(1, countEvents(&w, .began, ground, new));
}

test "sensors notice bodies and let them through" {
    var w: World = .init(testing.allocator);
    defer w.deinit();
    const gate = try w.add(.{ .shape = .{ .box = .init(1, 0.5, 1) }, .kind = .fixed, .sensor = true }, .{});
    const falling = try w.add(.{ .shape = ball, .position = .init(0, 3, 0) }, .{});
    const cart = try w.add(.{ .shape = ball, .kind = .guided, .position = .init(-3, 0, 1.2), .velocity = .init(3, 0, 0), .layers = 2 }, .{});
    const other = try w.add(.{ .shape = ball, .position = .init(0.5, 3, 0), .layers = 4, .touches = 4 }, .{});
    var counts: [3][2]usize = @splat(@splat(0));
    for (0..120) |_| {
        try w.step(1.0 / 60.0);
        for (&counts, [_]Id{ falling, cart, other }) |*c, id| {
            c[0] += countEvents(&w, .began, gate, id);
            c[1] += countEvents(&w, .ended, gate, id);
        }
    }
    try testing.expectEqual([3][2]usize{ .{ 1, 1 }, .{ 1, 1 }, .{ 0, 0 } }, counts);
    try testing.expectApproxEqAbs(3 - 9.81 * 2, w.get(falling).?.position.y, 0.4);
}
