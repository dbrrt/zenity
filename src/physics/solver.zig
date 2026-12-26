//! Keeps bodies from going through each other. Each contact acts like a stiff, strongly damped
//! spring that only pushes, which stays stable in tall stacks.

const std = @import("std");
const math = @import("../math.zig");
const Vec3 = math.Vec3;
const Mat3 = @import("Mat3.zig");
const Manifold = @import("collide.zig").Manifold;
const Body = @import("World.zig").Body;

/// Overlap that is left alone, in metres, so that resting bodies stay in touch.
pub const slop = 0.005;
/// Slower hits than this, in metres per second, do not bounce.
const bounce_threshold = 0.5;
/// How fast overlapping bodies are pushed apart, at most.
const max_push = 3;

/// Body data that every contact needs.
pub const Mover = struct {
    body: *Body,
    inverse_mass: f32,
    inverse_inertia: Mat3,

    pub fn init(b: *Body) Mover {
        return .{ .body = b, .inverse_mass = b.inverse_mass, .inverse_inertia = b.worldInverseInertia() };
    }

    fn velocityAt(m: Mover, r: Vec3) Vec3 {
        return m.body.velocity.add(m.body.spin.cross(r));
    }

    fn push(m: Mover, impulse: Vec3, r: Vec3) void {
        m.body.velocity = m.body.velocity.add(impulse.scale(m.inverse_mass));
        m.body.spin = m.body.spin.add(m.inverse_inertia.apply(r.cross(impulse)));
    }

    /// How easily a push along `n` at `r` changes the speed there.
    fn ease(m: Mover, n: Vec3, r: Vec3) f32 {
        const turn = r.cross(n);
        return m.inverse_mass + turn.dot(m.inverse_inertia.apply(turn));
    }
};

pub const Contact = struct {
    /// Indices of the bodies.
    a: u32,
    b: u32,
    /// From the first to the second.
    normal: Vec3,
    tangents: [2]Vec3,
    friction: f32,
    restitution: f32,
    buffer: [4]Point = undefined,
    len: usize,

    pub const Point = struct {
        /// The same place as seen from each body, which moves apart as they do.
        local: [2]Vec3,
        /// From the centre of each body, at the start of the step.
        arms: [2]Vec3,
        separation: f32,
        mass: f32,
        tangent_masses: [2]f32,
        /// How fast the bodies came together before the step. Negative if they did.
        approach: f32,
        impulse: f32 = 0,
        tangent_impulses: [2]f32 = .{ 0, 0 },
        most_impulse: f32 = 0,
        /// Whether a point of the next step has gone on from this one.
        used: bool = false,
    };

    pub fn init(a: u32, b: u32, ma: Mover, mb: Mover, m: Manifold) Contact {
        const side = m.normal.perpendicular().normalize();
        var c: Contact = .{
            .a = a,
            .b = b,
            .normal = m.normal,
            .tangents = .{ side, m.normal.cross(side) },
            .friction = @sqrt(ma.body.friction * mb.body.friction),
            .restitution = @max(ma.body.restitution, mb.body.restitution),
            .len = m.len,
        };
        for (c.buffer[0..m.len], m.points()) |*p, from| {
            const arms = [2]Vec3{ from.position.sub(ma.body.position), from.position.sub(mb.body.position) };
            p.* = .{
                .local = .{ ma.body.rotation.conjugate().rotate(arms[0]), mb.body.rotation.conjugate().rotate(arms[1]) },
                .arms = arms,
                .separation = from.separation,
                .mass = inverseOf(ma.ease(m.normal, arms[0]) + mb.ease(m.normal, arms[1])),
                .tangent_masses = undefined,
                .approach = mb.velocityAt(arms[1]).sub(ma.velocityAt(arms[0])).dot(m.normal),
            };
            for (&p.tangent_masses, c.tangents) |*mass, t| mass.* = inverseOf(ma.ease(t, arms[0]) + mb.ease(t, arms[1]));
        }
        return c;
    }

    pub fn points(c: *Contact) []Point {
        return c.buffer[0..c.len];
    }

    /// Starts with the impulses that the same places needed in the last step.
    pub fn continueFrom(c: *Contact, old: *Contact) void {
        if (c.normal.dot(old.normal) < 0.9) return;
        for (c.points()) |*p| {
            if (p.impulse > 0) continue;
            var best: ?*Point = null;
            // Further than this, it is another place.
            var nearest: f32 = 0.02;
            for (old.points()) |*q| {
                if (q.used) continue;
                const d = @min(p.local[0].distance(q.local[0]), p.local[1].distance(q.local[1]));
                if (d < nearest) {
                    nearest = d;
                    best = q;
                }
            }
            const q = best orelse continue;
            q.used = true;
            p.impulse = q.impulse;
            const sideways = old.tangents[0].scale(q.tangent_impulses[0]).add(old.tangents[1].scale(q.tangent_impulses[1]));
            for (&p.tangent_impulses, c.tangents) |*to, t| to.* = sideways.dot(t);
        }
    }

    /// Applies the impulses found so far.
    pub fn warmStart(c: *Contact, ma: Mover, mb: Mover) void {
        for (c.points()) |*p| {
            const total = c.normal.scale(p.impulse).add(c.tangents[0].scale(p.tangent_impulses[0])).add(c.tangents[1].scale(p.tangent_impulses[1]));
            ma.push(total.negate(), p.arms[0]);
            mb.push(total, p.arms[1]);
        }
    }

    /// Corrects the velocities. With `soft`, overlaps are pushed apart as well.
    pub fn solve(c: *Contact, ma: Mover, mb: Mover, h: f32, soft: ?Softness) void {
        for (c.points()) |*p| {
            const place_a = ma.body.position.add(ma.body.rotation.rotate(p.local[0]));
            const place_b = mb.body.position.add(mb.body.rotation.rotate(p.local[1]));
            const s = p.separation + place_b.sub(place_a).dot(c.normal);
            var bias: f32 = 0;
            var mass_scale: f32 = 1;
            var impulse_scale: f32 = 0;
            if (s > 0) {
                // The bodies have moved already. One of them may stop before the gap closes.
                if (soft == null and p.impulse == 0) continue;
                // May come together, but no further.
                bias = s / h;
            } else if (soft) |k| {
                bias = @max(k.bias_rate * @min(0, s + slop), -max_push);
                mass_scale = k.mass_scale;
                impulse_scale = k.impulse_scale;
            }
            const speed = mb.velocityAt(p.arms[1]).sub(ma.velocityAt(p.arms[0])).dot(c.normal);
            const wanted = p.impulse - p.mass * mass_scale * (speed + bias) - impulse_scale * p.impulse;
            const total = @max(0, wanted);
            const change = c.normal.scale(total - p.impulse);
            p.impulse = total;
            p.most_impulse = @max(p.most_impulse, total);
            ma.push(change.negate(), p.arms[0]);
            mb.push(change, p.arms[1]);
        }
        for (c.points()) |*p| {
            const v = mb.velocityAt(p.arms[1]).sub(ma.velocityAt(p.arms[0]));
            var wanted: [2]f32 = undefined;
            for (&wanted, p.tangent_impulses, p.tangent_masses, c.tangents) |*w, old, mass, t| w.* = old - mass * v.dot(t);
            // Friction is limited by how hard the bodies are pressed together.
            const most = c.friction * p.impulse;
            const size = std.math.hypot(wanted[0], wanted[1]);
            if (size > most) for (&wanted) |*w| {
                w.* *= most / size;
            };
            const change = c.tangents[0].scale(wanted[0] - p.tangent_impulses[0]).add(c.tangents[1].scale(wanted[1] - p.tangent_impulses[1]));
            p.tangent_impulses = wanted;
            ma.push(change.negate(), p.arms[0]);
            mb.push(change, p.arms[1]);
        }
    }

    pub fn bounce(c: *Contact, ma: Mover, mb: Mover) void {
        if (c.restitution == 0) return;
        for (c.points()) |*p| {
            if (p.approach > -bounce_threshold or p.most_impulse == 0) continue;
            const speed = mb.velocityAt(p.arms[1]).sub(ma.velocityAt(p.arms[0])).dot(c.normal);
            const total = @max(0, p.impulse - p.mass * (speed + c.restitution * p.approach));
            const change = c.normal.scale(total - p.impulse);
            p.impulse = total;
            ma.push(change.negate(), p.arms[0]);
            mb.push(change, p.arms[1]);
        }
    }
};

fn inverseOf(v: f32) f32 {
    return if (v > 0) 1 / v else 0;
}

/// How a spring behaves over one small step, whatever the masses.
pub const Softness = struct {
    bias_rate: f32,
    mass_scale: f32,
    impulse_scale: f32,

    pub fn init(hertz: f32, damping: f32, h: f32) Softness {
        const omega = std.math.tau * hertz;
        const a1 = 2 * damping + h * omega;
        const a2 = h * omega * a1;
        const a3 = 1 / (1 + a2);
        return .{ .bias_rate = omega / a1, .mass_scale = a2 * a3, .impulse_scale = a3 };
    }

    /// As stiff as steps of this length allow.
    pub fn forContacts(h: f32) Softness {
        return .init(@min(30, 0.25 / h), 10, h);
    }
};
