//! Cameras that follow the user's input.

const std = @import("std");
const math = @import("math.zig");
const Vec3 = math.Vec3;
const Camera = @import("scene.zig").Camera;
const Input = @import("Input.zig");
const easing = @import("easing.zig");

const max_pitch = std.math.pi / 2.0 - 0.01;

/// Looks at a target from any side. Dragging with the left button or one finger turns the camera,
/// with another button or two fingers it moves the target, and wheel and pinching change the
/// distance.
pub const Orbit = struct {
    /// Where the camera is going. Change it freely.
    goal: View = .{},
    /// Where it is now.
    now: ?View = null,
    min_distance: f32 = 0.1,
    max_distance: f32 = 1000,
    /// Seconds to get half of the way to the goal. 0 stops at once.
    half_life: f32 = 0.04,

    pub const View = struct {
        target: Vec3 = .zero,
        distance: f32 = 5,
        /// Around the Y axis, in radians. At 0, the camera is on the +Z side of the target.
        yaw: f32 = 0,
        /// Above the target, in radians.
        pitch: f32 = 0.3,

        /// The camera's right, up and back.
        fn axes(v: View) [3]Vec3 {
            const sy, const cy = .{ @sin(v.yaw), @cos(v.yaw) };
            const sp, const cp = .{ @sin(v.pitch), @cos(v.pitch) };
            return .{ .init(cy, 0, -sy), .init(-sy * sp, cp, -cy * sp), .init(sy * cp, sp, cy * cp) };
        }
    };

    /// `height` is that of the window in pixels, and `seconds` the time since the last call.
    pub fn update(o: *Orbit, in: *const Input, lens: Camera, height: u32, seconds: f32) void {
        const g = &o.goal;
        const h: f32 = @floatFromInt(@max(1, height));
        var turn: [2]f32 = .{ 0, 0 };
        var move: [2]f32 = .{ 0, 0 };
        if (in.pinch()) |p| {
            move = p.movement;
            g.distance /= p.scale;
        } else if (in.touches().len == 1) {
            turn = in.touches()[0].movement;
        } else if (in.buttons.contains(.left)) {
            turn = in.movement;
        } else if (in.buttons.contains(.right) or in.buttons.contains(.middle)) {
            move = in.movement;
        }
        // Half a turn from one edge of the window to the other.
        g.yaw -= turn[0] / h * std.math.pi;
        g.pitch = std.math.clamp(g.pitch + turn[1] / h * std.math.pi, -max_pitch, max_pitch);
        g.distance = std.math.clamp(g.distance * @exp(in.wheel[1] * 0.0015), o.min_distance, o.max_distance);
        // The target stays under the pointer.
        const pixel = (lens.orthographic_height orelse 2 * g.distance * @tan(lens.fov_y / 2)) / h;
        const axes = g.axes();
        g.target = g.target.add(axes[0].scale(-move[0] * pixel)).add(axes[1].scale(move[1] * pixel));

        const from = o.now orelse g.*;
        const share = 1 - easing.follow(f32, 1, 0, o.half_life, seconds);
        o.now = .{
            .target = from.target.lerp(g.target, share),
            .distance = std.math.lerp(from.distance, g.distance, share),
            .yaw = std.math.lerp(from.yaw, g.yaw, share),
            .pitch = std.math.lerp(from.pitch, g.pitch, share),
        };
    }

    /// `lens` gives everything but the place. Without perspective the distance does not change what
    /// is seen; set its `orthographic_height` instead.
    pub fn camera(o: Orbit, lens: Camera) Camera {
        const v = o.now orelse o.goal;
        var c = lens;
        c.target = v.target;
        c.position = v.target.add(v.axes()[2].scale(v.distance));
        c.up = .init(0, 1, 0);
        return c;
    }
};

/// Moves freely, as in games. W, A, S and D or the left stick move, E and Q go up and down, and Shift
/// is faster. Dragging, a captured pointer or the right stick look around.
pub const Fly = struct {
    position: Vec3 = .zero,
    /// Around the Y axis, in radians. At 0, it looks towards -Z.
    yaw: f32 = 0,
    /// Upwards, in radians.
    pitch: f32 = 0,
    /// In units per second.
    speed: f32 = 5,
    /// How much faster it is with Shift.
    boost: f32 = 4,
    /// Radians per pixel.
    sensitivity: f32 = 0.0025,

    pub fn forward(f: Fly) Vec3 {
        return .init(-@sin(f.yaw) * @cos(f.pitch), @sin(f.pitch), -@cos(f.yaw) * @cos(f.pitch));
    }

    /// `seconds` is the time since the last call.
    pub fn update(f: *Fly, in: *const Input, seconds: f32) void {
        const pad = in.gamepads[0];
        if (in.pointer_captured or in.buttons.count() > 0) {
            f.yaw -= in.movement[0] * f.sensitivity;
            f.pitch -= in.movement[1] * f.sensitivity;
        }
        f.yaw -= pad.right[0] * 2.5 * seconds;
        f.pitch = std.math.clamp(f.pitch + pad.right[1] * 2.5 * seconds, -max_pitch, max_pitch);

        const right: Vec3 = .init(@cos(f.yaw), 0, -@sin(f.yaw));
        const sum = right.scale(in.axis(.KeyA, .KeyD) + pad.left[0])
            .add(f.forward().scale(in.axis(.KeyS, .KeyW) + pad.left[1]))
            .add(.init(0, in.axis(.KeyQ, .KeyE) + pad.right_trigger - pad.left_trigger, 0));
        // Two keys at once are not faster than one.
        const length = sum.length();
        const direction = if (length > 1) sum.scale(1 / length) else sum;
        const speed = if (in.keys.contains(.ShiftLeft) or in.keys.contains(.ShiftRight)) f.speed * f.boost else f.speed;
        f.position = f.position.add(direction.scale(speed * seconds));
    }

    /// `lens` gives everything but the place.
    pub fn camera(f: Fly, lens: Camera) Camera {
        var c = lens;
        c.position = f.position;
        c.target = f.position.add(f.forward());
        c.up = .init(0, 1, 0);
        return c;
    }
};

const testing = std.testing;

fn drag(button: Input.Button, movement: [2]f32) Input {
    var in: Input = .{};
    in.handle(.{ .button = .{ .button = button, .down = true } });
    in.handle(.{ .pointer = .{ .position = .{ 0, 0 }, .movement = movement } });
    return in;
}

test "orbiting turns, moves and zooms" {
    const lens: Camera = .{ .position = .zero, .fov_y = std.math.pi / 2.0 };
    var o: Orbit = .{ .goal = .{ .pitch = 0, .distance = 10 }, .half_life = 0 };
    try testing.expect(o.camera(lens).position.distance(.init(0, 0, 10)) < 1e-5);
    // The scene follows the pointer to the right, so the camera goes left.
    o.update(&drag(.left, .{ 50, 0 }), lens, 100, 0.01);
    try testing.expect(o.camera(lens).position.distance(.init(-10, 0, 0)) < 1e-4);
    o.goal.yaw = 0;
    // The window shows 20 units of height at the target.
    o.update(&drag(.right, .{ 5, 10 }), lens, 100, 0.01);
    try testing.expect(o.camera(lens).target.distance(.init(-1, 2, 0)) < 1e-5);
    // Never goes over the top.
    o.update(&drag(.left, .{ 0, 5000 }), lens, 100, 0.01);
    _ = try o.camera(lens).viewProjection(1);
    var in: Input = .{};
    in.handle(.{ .wheel = .{ 0, -100000 } });
    o.update(&in, lens, 100, 0.01);
    try testing.expectEqual(o.min_distance, o.goal.distance);

    in = .{};
    o.goal.distance = 10;
    for ([_]u32{ 1, 2 }, [_]f32{ 0, 10 }) |id, x| in.handle(.{ .touch = .{ .id = id, .phase = .down, .position = .{ x, 0 } } });
    in.handle(.{ .touch = .{ .id = 2, .phase = .move, .position = .{ 20, 0 } } });
    o.update(&in, lens, 100, 0.01);
    try testing.expectEqual(5, o.goal.distance);
}

test "the camera arrives softly" {
    const lens: Camera = .{ .position = .zero };
    var o: Orbit = .{ .half_life = 1 };
    o.update(&.{}, lens, 100, 1);
    o.goal.distance = 15;
    o.update(&.{}, lens, 100, 1);
    try testing.expectApproxEqAbs(10, o.now.?.distance, 1e-5);
}

test "flying" {
    var f: Fly = .{ .speed = 2, .boost = 3 };
    var in: Input = .{};
    in.handle(.{ .key = .{ .key = .KeyW, .down = true } });
    f.update(&in, 0.5);
    try testing.expect(f.position.distance(.init(0, 0, -1)) < 1e-6);
    in.handle(.{ .key = .{ .key = .KeyD, .down = true } });
    in.handle(.{ .key = .{ .key = .ShiftLeft, .down = true } });
    f.position = .zero;
    f.update(&in, 0.5);
    try testing.expectApproxEqAbs(3, f.position.length(), 1e-5);
    try testing.expect(f.position.x > 2 and f.position.z < -2);

    // The pointer only counts when it is dragged or captured.
    in = .{};
    in.handle(.{ .pointer = .{ .position = .{ 0, 0 }, .movement = .{ 100, -9999 } } });
    f.update(&in, 0.5);
    try testing.expectEqual(0, f.yaw);
    in.handle(.{ .pointer_captured = true });
    f.update(&in, 0.5);
    try testing.expect(f.yaw < 0 and f.forward().y > 0.99);
    _ = try f.camera(.{ .position = .zero }).viewProjection(1);
}
