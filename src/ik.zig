//! Inverse kinematics: finds how to bend a limb so that its end reaches a point. The results are
//! places. `Quat.between` gives the rotation that turns a bone from its old direction to the new.

const std = @import("std");
const math = @import("math.zig");
const Vec3 = math.Vec3;
const Quat = math.Quat;

/// Where the elbow or knee of a limb goes, and where its hand or foot ends up.
pub const Limb = struct { middle: Vec3, end: Vec3 };

/// A rotation split into a bend (`swing`) and a roll (`twist`) around an axis.
pub const SwingTwist = struct { swing: Quat, twist: Quat };

/// Settings for `solveArm`.
pub const ArmOptions = struct {
    /// Unit direction along the arm at rest, from shoulder towards elbow and wrist.
    rest_along: Vec3 = .init(0, -1, 0),
    /// Direction perpendicular to `rest_along` that the elbow bends towards at rest.
    rest_pole: Vec3 = .init(0, 0, 1),
    /// Limits reach to this share of `upper + lower`, so the elbow bends smoothly instead of snapping.
    max_reach: f32 = 0.995,
    /// Forearm pronation or supination in radians around the forearm axis.
    forearm_twist: f32 = 0,
};

/// Joint places and rotations for an articulated two-bone arm.
pub const ArmPose = struct {
    elbow: Vec3,
    wrist: Vec3,
    /// Orientation of the upper arm relative to the shoulder's parent.
    upper_rotation: Quat,
    /// Orientation of the twisted forearm relative to the shoulder's parent.
    lower_rotation: Quat,
    /// Local rotation of the elbow relative to the upper arm, without forearm twist.
    elbow_local: Quat,
    /// Local rotation of the forearm twist bone around `rest_along`.
    twist_local: Quat,
    /// Bend angle at the elbow in radians, from 0 (straight) to pi.
    elbow_angle: f32,
};

/// Bends two bones that start at `root`. The middle joint bends towards the point `pole`. If the
/// goal is out of reach, the limb points at it.
pub fn twoBones(root: Vec3, upper: f32, lower: f32, goal: Vec3, pole: Vec3) Limb {
    const to_goal = goal.sub(root);
    const wanted = to_goal.length();
    const direction = if (wanted > 1e-6) to_goal.scale(1 / wanted) else towards(root, pole) orelse Vec3.init(0, -1, 0);
    const reach = std.math.clamp(wanted, @abs(upper - lower), upper + lower);
    // How far along the straight line the middle is, from the law of cosines.
    const along = if (reach > 1e-6) std.math.clamp((reach * reach + upper * upper - lower * lower) / (2 * reach), -upper, upper) else 0;
    const aside = @sqrt(@max(0, upper * upper - along * along));
    const to_pole = pole.sub(root);
    const flat = to_pole.sub(direction.scale(to_pole.dot(direction)));
    const side = if (flat.length() > 1e-6) flat.normalize() else anyPerpendicular(direction);
    return .{
        .middle = root.add(direction.scale(along)).add(side.scale(aside)),
        .end = root.add(direction.scale(reach)),
    };
}

/// Moves the joints of a chain so that the last one reaches `goal`, or comes as near as it can. The
/// first stays, and distances between neighbours stay the same. Returns the remaining distance.
pub fn chain(joints: []Vec3, goal: Vec3, options: struct { tolerance: f32 = 1e-3, rounds: u32 = 32 }) f32 {
    if (joints.len == 0) return 0;
    const root = joints[0];
    const last = joints.len - 1;
    var total: f32 = 0;
    for (joints[0..last], joints[1..]) |a, b| total += a.distance(b);
    if (root.distance(goal) >= total) {
        // Out of reach, so it is stretched.
        const direction = towards(root, goal) orelse return joints[last].distance(goal);
        var length: f32 = 0;
        var previous = root;
        for (joints[1..]) |*j| {
            length += previous.distance(j.*);
            previous = j.*;
            j.* = root.add(direction.scale(length));
        }
        return joints[last].distance(goal);
    }
    bendIfStraight(joints, goal);
    for (0..options.rounds) |_| {
        if (joints[last].distance(goal) <= options.tolerance) break;
        // From the end back to the root, then from the root to the end. Every joint is pulled to
        // the right distance from the one before.
        var target = goal;
        var i = last;
        while (i > 0) : (i -= 1) {
            const length = joints[i].distance(joints[i - 1]);
            joints[i] = target;
            target = target.add((towards(target, joints[i - 1]) orelse Vec3.init(0, 1, 0)).scale(length));
        }
        // The lengths are now those between the new places, except for the first.
        const first_length = joints[1].distance(target);
        joints[0] = root;
        var length = first_length;
        for (1..joints.len) |k| {
            const next = if (k < last) joints[k].distance(joints[k + 1]) else 0;
            joints[k] = joints[k - 1].add((towards(joints[k - 1], joints[k]) orelse Vec3.init(0, 1, 0)).scale(length));
            length = next;
        }
    }
    return joints[last].distance(goal);
}

/// A straight chain that points at the goal, or away from it, would never leave its line.
fn bendIfStraight(joints: []Vec3, goal: Vec3) void {
    if (joints.len < 3) return;
    const line = towards(joints[0], goal) orelse return;
    for (joints[1..]) |j| {
        const d = j.sub(joints[0]);
        if (d.sub(line.scale(d.dot(line))).length() > 1e-4 * d.length()) return;
    }
    // Turns the bones a little to alternate sides, which keeps their lengths.
    const axis = anyPerpendicular(line);
    var old = joints[0];
    for (1..joints.len) |i| {
        const bone = joints[i].sub(old);
        old = joints[i];
        const angle: f32 = if (i % 2 == 1) 0.1 else -0.1;
        joints[i] = joints[i - 1].add(Quat.fromAxisAngle(axis, angle).rotate(bone));
    }
}

/// Splits `q` into a `twist` rotation around `axis` followed by a `swing` that aims `axis`.
/// Both have length 1, and `swing.mul(twist)` equals `q`.
pub fn swingTwist(q: Quat, axis: Vec3) SwingTwist {
    const n = q.normalize();
    const a = axis.normalize();
    const proj = n.x * a.x + n.y * a.y + n.z * a.z;
    var twist: Quat = .{ .x = a.x * proj, .y = a.y * proj, .z = a.z * proj, .w = n.w };
    if (twist.lengthSquared() < 1e-12) return .{ .swing = n, .twist = .identity };
    twist = twist.normalize();
    if (twist.w < 0) twist = .{ .x = -twist.x, .y = -twist.y, .z = -twist.z, .w = -twist.w };
    return .{ .swing = n.mul(twist.conjugate()), .twist = twist };
}

/// Signed rotation angle of `q` around `axis`, in radians from -pi to pi.
pub fn twistAngle(q: Quat, axis: Vec3) f32 {
    const st = swingTwist(q, axis);
    const sin_half = Vec3.init(st.twist.x, st.twist.y, st.twist.z).dot(axis.normalize());
    return 2 * std.math.atan2(sin_half, st.twist.w);
}

/// Keeps `q`'s cone angle from `axis` within `max_swing` and its roll around `axis` within
/// `[min_twist, max_twist]`, all in radians.
pub fn clampSwingTwist(q: Quat, axis: Vec3, max_swing: f32, min_twist: f32, max_twist: f32) Quat {
    const a = axis.normalize();
    const st = swingTwist(q, a);
    var swing = st.swing;
    if (swing.w < 0) swing = .{ .x = -swing.x, .y = -swing.y, .z = -swing.z, .w = -swing.w };
    const swing_vec: Vec3 = .init(swing.x, swing.y, swing.z);
    const swing_len = swing_vec.length();
    if (swing_len > 1e-6) {
        const angle = 2 * std.math.atan2(swing_len, swing.w);
        if (angle > max_swing) swing = Quat.fromAxisAngle(swing_vec.scale(1 / swing_len), @max(0, max_swing));
    }
    const angle = std.math.clamp(twistAngle(st.twist, a), min_twist, max_twist);
    return swing.mul(Quat.fromAxisAngle(a, angle));
}

/// Projects `q` onto a rotation around `axis` and clamps its angle to `[min_angle, max_angle]`.
pub fn clampHinge(q: Quat, axis: Vec3, min_angle: f32, max_angle: f32) Quat {
    const a = axis.normalize();
    return Quat.fromAxisAngle(a, std.math.clamp(twistAngle(q, a), min_angle, max_angle));
}

/// The rotation that maps `from_dir` to `to_dir` and keeps `from_up` as close to `to_up` as
/// possible without axial twist drift.
pub fn aim(from_dir: Vec3, to_dir: Vec3, from_up: Vec3, to_up: Vec3) Quat {
    const a = frame(from_dir, from_up);
    const b = frame(to_dir, to_up);
    const q0 = Quat.fromAxes(a[0], a[1], a[2]);
    const q1 = Quat.fromAxes(b[0], b[1], b[2]);
    return q1.mul(q0.conjugate());
}

fn frame(dir: Vec3, up: Vec3) [3]Vec3 {
    const f = dir.normalize();
    const flat = up.sub(f.scale(up.dot(f)));
    const u = if (flat.maxAbs() > 1e-6) flat.normalize() else anyPerpendicular(f);
    return .{ f, u, f.cross(u) };
}

/// Solves a two-bone arm from `shoulder` towards `goal`, bending the elbow towards `pole`, and
/// computes twist-free joint rotations plus forearm pronation/supination.
pub fn solveArm(shoulder: Vec3, upper_length: f32, lower_length: f32, goal: Vec3, pole: Vec3, options: ArmOptions) ArmPose {
    const rest_along = options.rest_along.normalize();
    const rest_pole_flat = options.rest_pole.sub(rest_along.scale(options.rest_pole.dot(rest_along)));
    const rest_pole = if (rest_pole_flat.maxAbs() > 1e-6) rest_pole_flat.normalize() else anyPerpendicular(rest_along);
    const rest_normal = rest_along.cross(rest_pole);

    const to_goal = goal.sub(shoulder);
    const raw_dist = to_goal.length();
    const max_dist = (upper_length + lower_length) * std.math.clamp(options.max_reach, 0.05, 1.0);
    const min_dist = @abs(upper_length - lower_length) + 1e-4;
    const clamped_dist = std.math.clamp(raw_dist, min_dist, @max(min_dist, max_dist));
    const chord = if (raw_dist > 1e-6) to_goal.scale(1 / raw_dist) else towards(shoulder, pole) orelse rest_along;
    const clamped_goal = shoulder.add(chord.scale(clamped_dist));

    const limb = twoBones(shoulder, upper_length, lower_length, clamped_goal, pole);
    const to_pole = pole.sub(shoulder);
    const flat = to_pole.sub(chord.scale(to_pole.dot(chord)));
    const side = if (flat.maxAbs() > 1e-6) flat.normalize() else anyPerpendicular(chord);
    const bend_normal = chord.cross(side).normalize();

    const upper_dir = towards(shoulder, limb.middle) orelse chord;
    const lower_dir = towards(limb.middle, limb.end) orelse chord;
    const upper_rot = aim(rest_along, upper_dir, rest_normal, bend_normal);
    const lower_no_twist = aim(rest_along, lower_dir, rest_normal, bend_normal);
    const twist_local = Quat.fromAxisAngle(rest_along, options.forearm_twist);
    return .{
        .elbow = limb.middle,
        .wrist = limb.end,
        .upper_rotation = upper_rot,
        .lower_rotation = lower_no_twist.mul(twist_local),
        .elbow_local = upper_rot.conjugate().mul(lower_no_twist),
        .twist_local = twist_local,
        .elbow_angle = std.math.acos(std.math.clamp(upper_dir.dot(lower_dir), -1, 1)),
    };
}

fn towards(from: Vec3, to: Vec3) ?Vec3 {
    const d = to.sub(from);
    const length = d.length();
    return if (length > 1e-9) d.scale(1 / length) else null;
}

fn anyPerpendicular(v: Vec3) Vec3 {
    const other: Vec3 = if (@abs(v.x) < 0.7) .init(1, 0, 0) else .init(0, 1, 0);
    return v.cross(other).normalize();
}

const testing = std.testing;

fn expectNear(expected: Vec3, actual: Vec3) !void {
    if (expected.distance(actual) > 1e-3) {
        std.debug.print("expected {any}, found {any}\n", .{ expected, actual });
        return error.TestExpectedApproxEq;
    }
}

test "two bones reach their goal and bend towards the pole" {
    const root: Vec3 = .init(1, 2, 3);
    const goal = root.add(.init(0, -5, 0));
    // A triangle with sides 3, 4 and 5.
    const limb = twoBones(root, 3, 4, goal, root.add(.init(0, 0, 9)));
    try expectNear(goal, limb.end);
    try expectNear(root.add(.init(0, -1.8, 2.4)), limb.middle);
    // Too far, too near, and right at the root.
    const far = twoBones(.zero, 1, 1, .init(10, 0, 0), .init(0, 1, 0));
    try expectNear(.init(1, 0, 0), far.middle);
    try expectNear(.init(2, 0, 0), far.end);
    const near = twoBones(.zero, 3, 1, .init(0.5, 0, 0), .init(0, 1, 0));
    try testing.expectApproxEqAbs(1, near.middle.distance(near.end), 1e-3);
    const folded = twoBones(.zero, 1, 1, .zero, .zero);
    try expectNear(.zero, folded.end);
    try testing.expectApproxEqAbs(1, folded.middle.length(), 1e-3);
}

test "chains reach their goal and keep their lengths" {
    const start = [_]Vec3{ .zero, .init(0, 1, 0), .init(0, 3, 0), .init(0, 4, 0), .init(0, 4.5, 0) };
    const lengths = [_]f32{ 1, 2, 1, 0.5 };
    for ([_]Vec3{ .init(2, 1, 1), .init(0, 2, 0), .init(0, -2, 0), .init(-3, 0, 2) }) |goal| {
        var joints = start;
        try testing.expect(chain(&joints, goal, .{}) <= 1e-3);
        try expectNear(.zero, joints[0]);
        for (lengths, joints[0..4], joints[1..]) |l, a, b| try testing.expectApproxEqAbs(l, a.distance(b), 1e-4);
    }
    var joints = start;
    try testing.expectApproxEqAbs(5.5, chain(&joints, .init(10, 0, 0), .{}), 1e-4);
    try expectNear(.init(3, 0, 0), joints[2]);
}

test "swing-twist and joint clamps keep rotations within limits" {
    const axis: Vec3 = .init(0, 0, -1);
    const swing = Quat.fromAxisAngle(.init(1, 0, 0), 0.7);
    const twist = Quat.fromAxisAngle(axis, -0.9);
    const combined = swing.mul(twist);

    const st = swingTwist(combined, axis);
    try testing.expectApproxEqAbs(1, @abs(st.swing.mul(st.twist).dot(combined)), 1e-5);
    try testing.expectApproxEqAbs(-0.9, twistAngle(combined, axis), 1e-5);
    try expectNear(swing.rotate(axis), st.swing.rotate(axis));

    const clamped = clampSwingTwist(combined, axis, 0.3, -0.4, 0.4);
    const after = swingTwist(clamped, axis);
    try testing.expect(std.math.acos(std.math.clamp(after.swing.rotate(axis).dot(axis), -1, 1)) <= 0.3 + 1e-4);
    try testing.expectApproxEqAbs(-0.4, twistAngle(after.twist, axis), 1e-5);

    const hinged = clampHinge(combined, axis, -0.5, 0.5);
    try expectNear(axis, hinged.rotate(axis));
    try testing.expectApproxEqAbs(-0.5, twistAngle(hinged, axis), 1e-5);
}

test "arm IK reproduces elbow and wrist positions and forearm twist" {
    const shoulder: Vec3 = .init(0.2, 0.0, 0.0);
    const upper_len: f32 = 0.28;
    const lower_len: f32 = 0.25;
    const rest_along: Vec3 = .init(0, 0, -1);
    const rest_pole: Vec3 = .init(0, -1, 0);

    for ([_]Vec3{
        .init(0.12, -0.18, -0.36),
        .init(0.35, 0.15, -0.32),
        .init(0.2, -0.02, -0.05),
        .init(0.2, 0.0, -2.0), // beyond max reach -> soft-clamped
    }) |goal| {
        const pole = shoulder.add(.init(0.15, -0.4, 0.1));
        const pose = solveArm(shoulder, upper_len, lower_len, goal, pole, .{
            .rest_along = rest_along,
            .rest_pole = rest_pole,
            .forearm_twist = 0.85,
        });
        // Forward kinematics from shoulder -> elbow -> wrist.
        const elbow_fk = shoulder.add(pose.upper_rotation.rotate(rest_along.scale(upper_len)));
        const lower_rot = pose.upper_rotation.mul(pose.elbow_local).mul(pose.twist_local);
        const wrist_fk = elbow_fk.add(lower_rot.rotate(rest_along.scale(lower_len)));
        try expectNear(pose.elbow, elbow_fk);
        try expectNear(pose.wrist, wrist_fk);
        try testing.expectApproxEqAbs(upper_len, shoulder.distance(pose.elbow), 1e-4);
        try testing.expectApproxEqAbs(lower_len, pose.elbow.distance(pose.wrist), 1e-4);
        try testing.expectApproxEqAbs(0.85, twistAngle(pose.twist_local, rest_along), 1e-5);
    }
}
