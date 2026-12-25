//! Inverse kinematics: finds how to bend a limb so that its end reaches a point.

const std = @import("std");
const math = @import("math.zig");
const Vec3 = math.Vec3;
const Quat = math.Quat;

/// Where the elbow or knee of a limb goes, and where its hand or foot ends up.
pub const Limb = struct { middle: Vec3, end: Vec3 };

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

/// The shortest rotation that turns the direction `from` into `to`. Multiply it with the rotation
/// of a bone in the world to make the bone point elsewhere.
pub fn turn(from: Vec3, to: Vec3) Quat {
    const a = from.normalize();
    const b = to.normalize();
    const cosine = a.dot(b);
    if (cosine < -0.999999) return .fromAxisAngle(anyPerpendicular(a), std.math.pi);
    const axis = a.cross(b);
    return (Quat{ .x = axis.x, .y = axis.y, .z = axis.z, .w = 1 + cosine }).normalize();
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

test "turns" {
    for ([_][2]Vec3{
        .{ .init(1, 0, 0), .init(0, 2, 0) },
        .{ .init(1, 2, 3), .init(1, 2, 3) },
        .{ .init(0, 1, 0), .init(0, -1, 0) },
    }) |c| try expectNear(c[1].normalize(), turn(c[0], c[1]).rotate(c[0].normalize()));
}
