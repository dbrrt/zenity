//! What holds two bodies together.

const std = @import("std");
const math = @import("../math.zig");
const Vec3 = math.Vec3;
const Quat = math.Quat;
const shape_mod = @import("shape.zig");
const Pose = shape_mod.Pose;
const Mat3 = @import("Mat3.zig");
const solver = @import("solver.zig");
const Mover = solver.Mover;
const Softness = solver.Softness;

pub const Motor = struct {
    /// Of the second body relative to the first, in radians or metres per second.
    speed: f32,
    /// The most torque or force that it uses, in newton metres or newtons.
    strength: f32,
};

pub const Range = struct {
    min: f32 = -std.math.inf(f32),
    max: f32 = std.math.inf(f32),
};

pub const Kind = union(enum) {
    /// Holds a point of each together, and lets them turn freely.
    ball,
    /// Lets them turn about one axis, by an angle in radians that starts at 0.
    hinge: struct { limits: Range = .{}, motor: ?Motor = null },
    /// Lets them slide along one axis, by a distance that starts at 0.
    slider: struct { limits: Range = .{}, motor: ?Motor = null },
    /// Makes them one.
    weld,
    /// Keeps two points at a distance within these limits. The same twice makes a stiff rod, and 0
    /// for the first makes a rope.
    rod: struct { min: f32, max: f32 },
    /// Pulls two points to a distance.
    spring: struct {
        length: f32,
        /// How many times per second it swings, whatever the masses.
        frequency: f32,
        /// 0 swings on forever, and 1 comes to rest the soonest.
        damping: f32 = 0.2,
    },
};

/// One direction in which the bodies are held.
const Row = struct {
    /// The direction in which the second body is pushed, and the first one the other way.
    push: Vec3 = .zero,
    turn_a: Vec3,
    turn_b: Vec3,
    /// How far they are from where they should be.
    off: f32 = 0,
    min: f32 = -std.math.inf(f32),
    max: f32 = std.math.inf(f32),
    use: enum { hold, limit, motor, spring } = .hold,
    speed: f32 = 0,
};

pub const Joint = struct {
    /// Indices of the bodies.
    a: u32,
    b: u32,
    kind: Kind,
    /// Where it is as seen from each body. X is the axis.
    frames: [2]Pose,
    /// Whether the bodies can touch each other.
    collide: bool = false,
    /// What each row needed last time. A row keeps its place.
    impulses: [max_rows]f32 = @splat(0),

    const max_rows = 8;

    const Rows = struct {
        items: [max_rows]?Row = @splat(null),
        len: usize = 0,

        fn add(r: *Rows, row: ?Row) void {
            r.items[r.len] = row;
            r.len += 1;
        }

        fn linear(r: *Rows, arm_a: Vec3, arm_b: Vec3, n: Vec3, off: f32) void {
            r.add(.{ .push = n, .turn_a = arm_a.cross(n), .turn_b = arm_b.cross(n), .off = off });
        }

        fn angular(r: *Rows, axis: Vec3, off: f32) void {
            r.add(.{ .turn_a = axis, .turn_b = axis, .off = off });
        }

        /// Two rows that keep a value within limits, and one for a motor. `along` is how the value
        /// changes.
        fn range(r: *Rows, along: Row, value: f32, limits: Range) void {
            var low = along;
            low.use = .limit;
            low.min = 0;
            low.off = value - limits.min;
            r.add(if (std.math.isFinite(limits.min)) low else null);
            const high: Row = .{
                .push = along.push.negate(),
                .turn_a = along.turn_a.negate(),
                .turn_b = along.turn_b.negate(),
                .off = limits.max - value,
                .min = 0,
                .use = .limit,
            };
            r.add(if (std.math.isFinite(limits.max)) high else null);
        }

        fn motor(r: *Rows, along: Row, wanted: ?Motor, h: f32) void {
            const m = wanted orelse return r.add(null);
            var row = along;
            row.use = .motor;
            row.speed = m.speed;
            row.min = -m.strength * h;
            row.max = m.strength * h;
            r.add(row);
        }
    };

    fn rows(j: *const Joint, a: Pose, b: Pose, h: f32) Rows {
        const fa, const fb = .{ a.mul(j.frames[0]), b.mul(j.frames[1]) };
        const arm_a, const arm_b = .{ fa.position.sub(a.position), fb.position.sub(b.position) };
        const gap = fb.position.sub(fa.position);
        const x = fa.rotation.rotate(.init(1, 0, 0));
        const y = fa.rotation.rotate(.init(0, 1, 0));
        const z = fa.rotation.rotate(.init(0, 0, 1));
        const world = [3]Vec3{ .init(1, 0, 0), .init(0, 1, 0), .init(0, 0, 1) };
        var r: Rows = .{};
        switch (j.kind) {
            .ball, .hinge, .weld => for (world) |n| r.linear(arm_a, arm_b, n, gap.dot(n)),
            // The first body reaches to where the second one is now.
            .slider => for ([_]Vec3{ y, z }) |n| r.linear(arm_a.add(gap), arm_b, n, gap.dot(n)),
            .rod, .spring => {
                const length = gap.length();
                const n = if (length > 1e-6) gap.scale(1 / length) else y;
                const along: Row = .{ .push = n, .turn_a = arm_a.cross(n), .turn_b = arm_b.cross(n) };
                if (j.kind == .spring) {
                    r.add(along);
                    r.items[0].?.off = length - j.kind.spring.length;
                    r.items[0].?.use = .spring;
                } else if (j.kind.rod.min == j.kind.rod.max) {
                    r.linear(arm_a, arm_b, n, length - j.kind.rod.min);
                } else r.range(along, length, .{ .min = if (j.kind.rod.min > 0) j.kind.rod.min else -std.math.inf(f32), .max = j.kind.rod.max });
            },
        }
        switch (j.kind) {
            .weld, .slider => {
                const wrong = turnBetween(fa.rotation, fb.rotation);
                for (world) |n| r.angular(n, wrong.dot(n));
            },
            .hinge => |hinge| {
                const wrong = x.cross(fb.rotation.rotate(.init(1, 0, 0)));
                for ([_]Vec3{ y, z }) |n| r.angular(n, wrong.dot(n));
                const along: Row = .{ .turn_a = x, .turn_b = x };
                r.range(along, j.travel(a, b), hinge.limits);
                r.motor(along, hinge.motor, h);
            },
            else => {},
        }
        if (j.kind == .slider) {
            const slider = j.kind.slider;
            const along: Row = .{ .push = x, .turn_a = arm_a.add(gap).cross(x), .turn_b = arm_b.cross(x) };
            r.range(along, gap.dot(x), slider.limits);
            r.motor(along, slider.motor, h);
        }
        return r;
    }

    /// The angle of a hinge, how far a slider has moved, or how far apart the two points are.
    pub fn travel(j: Joint, a: Pose, b: Pose) f32 {
        const fa, const fb = .{ a.mul(j.frames[0]), b.mul(j.frames[1]) };
        const gap = fb.position.sub(fa.position);
        const x = fa.rotation.rotate(.init(1, 0, 0));
        switch (j.kind) {
            .hinge => {
                const from, const to = .{ fa.rotation.rotate(.init(0, 1, 0)), fb.rotation.rotate(.init(0, 1, 0)) };
                return std.math.atan2(from.cross(to).dot(x), from.dot(to));
            },
            .slider => return gap.dot(x),
            else => return gap.length(),
        }
    }

    pub fn warmStart(j: *Joint, ma: Mover, mb: Mover, h: f32) void {
        const all = j.rows(ma.body.pose(), mb.body.pose(), h);
        for (all.items, &j.impulses) |row, *impulse| {
            if (row) |r| apply(r, impulse.*, ma, mb) else impulse.* = 0;
        }
    }

    /// Corrects the velocities. With `soft`, the places are corrected as well.
    pub fn solve(j: *Joint, ma: Mover, mb: Mover, h: f32, soft: ?Softness) void {
        const all = j.rows(ma.body.pose(), mb.body.pose(), h);
        // Holding a point takes three rows, which are solved as one, since each depends on the others.
        const point: usize = switch (j.kind) {
            .ball, .hinge, .weld => 3,
            else => 0,
        };
        // The main hold comes last, as it matters the most.
        defer if (point > 0) j.solvePoint(all.items[0..3], ma, mb, soft);
        var i = all.len;
        while (i > point) {
            i -= 1;
            const r = all.items[i] orelse continue;
            var bias: f32 = 0;
            var mass_scale: f32 = 1;
            var impulse_scale: f32 = 0;
            const softness: ?Softness = switch (r.use) {
                .spring => .init(j.kind.spring.frequency, j.kind.spring.damping, h),
                .hold => soft,
                .limit => if (r.off > 0) null else soft,
                .motor => null,
            };
            if (r.use == .limit and r.off > 0) bias = r.off / h;
            if (softness) |s| {
                bias = s.bias_rate * r.off;
                mass_scale = s.mass_scale;
                impulse_scale = s.impulse_scale;
            }
            const ease = push(r, ma, mb);
            if (!(ease > 0)) continue;
            const speed = r.push.dot(mb.body.velocity.sub(ma.body.velocity)) + r.turn_b.dot(mb.body.spin) - r.turn_a.dot(ma.body.spin) - r.speed;
            const old = j.impulses[i];
            const total = std.math.clamp(old - mass_scale / ease * (speed + bias) - impulse_scale * old, r.min, r.max);
            j.impulses[i] = total;
            apply(r, total - old, ma, mb);
        }
    }

    fn solvePoint(j: *Joint, held: *const [3]?Row, ma: Mover, mb: Mover, soft: ?Softness) void {
        const s: Softness = soft orelse .{ .bias_rate = 0, .mass_scale = 1, .impulse_scale = 0 };
        var ease: Mat3 = .diagonal(.splat(ma.inverse_mass + mb.inverse_mass));
        var wrong: [3]f32 = undefined;
        for (held, &ease.cols, &wrong) |one, *col, *w| {
            const r = one.?;
            const a, const b = .{ ma.inverse_inertia.apply(r.turn_a), mb.inverse_inertia.apply(r.turn_b) };
            var sums: [3]f32 = undefined;
            for (&sums, held) |*sum, other| sum.* = other.?.turn_a.dot(a) + other.?.turn_b.dot(b);
            col.* = col.add(.fromArray(sums));
            w.* = r.push.dot(mb.body.velocity.sub(ma.body.velocity)) + r.turn_b.dot(mb.body.spin) - r.turn_a.dot(ma.body.spin) + s.bias_rate * r.off;
        }
        const needed = (ease.inverse() orelse return).apply(.fromArray(wrong)).toArray();
        for (held, needed, j.impulses[0..3]) |r, n, *impulse| {
            const change = -s.mass_scale * n - s.impulse_scale * impulse.*;
            impulse.* += change;
            apply(r.?, change, ma, mb);
        }
    }

    /// How easily the row changes the speed along it.
    fn push(r: Row, ma: Mover, mb: Mover) f32 {
        return r.push.dot(r.push) * (ma.inverse_mass + mb.inverse_mass) +
            r.turn_a.dot(ma.inverse_inertia.apply(r.turn_a)) + r.turn_b.dot(mb.inverse_inertia.apply(r.turn_b));
    }

    fn apply(r: Row, impulse: f32, ma: Mover, mb: Mover) void {
        const a, const b = .{ ma.body, mb.body };
        a.velocity = a.velocity.sub(r.push.scale(impulse * ma.inverse_mass));
        a.spin = a.spin.sub(ma.inverse_inertia.apply(r.turn_a).scale(impulse));
        b.velocity = b.velocity.add(r.push.scale(impulse * mb.inverse_mass));
        b.spin = b.spin.add(mb.inverse_inertia.apply(r.turn_b).scale(impulse));
    }
};

/// The axis from one rotation to another, times the angle, for small angles.
fn turnBetween(from: Quat, to: Quat) Vec3 {
    const q = to.mul(from.conjugate());
    return Vec3.init(q.x, q.y, q.z).scale(if (q.w < 0) -2 else 2);
}
