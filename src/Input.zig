//! What the user does with keyboard, mouse, fingers and gamepads. The platform passes events to `handle`, and calls
//! `endFrame` after each frame.

const std = @import("std");

const Input = @This();

/// Down right now.
keys: std.EnumSet(Key) = .empty,
/// Went down or up since the last frame. A quick tap is in both.
keys_pressed: std.EnumSet(Key) = .empty,
keys_released: std.EnumSet(Key) = .empty,
/// Went down since the last frame, or repeated because it is held. For editing text.
keys_typed: std.EnumSet(Key) = .empty,
buttons: std.EnumSet(Button) = .empty,
buttons_pressed: std.EnumSet(Button) = .empty,
buttons_released: std.EnumSet(Button) = .empty,
/// Where the pointer is, in pixels from the top left. Null until it is known.
pointer: ?[2]f32 = null,
/// Whether the pointer is hidden and can move without end. Only `movement` matters then.
pointer_captured: bool = false,
/// How far the pointer moved since the last frame, in pixels.
movement: [2]f32 = .{ 0, 0 },
/// How far the wheel turned since the last frame, in pixels to scroll. Down is positive.
wheel: [2]f32 = .{ 0, 0 },
text_buffer: [max_text]u21 = undefined,
text_len: usize = 0,
touch_buffer: [max_touches]Touch = undefined,
touch_count: usize = 0,
gamepads: [max_gamepads]Gamepad = @splat(.{}),

/// More fingers are ignored.
pub const max_touches = 10;
pub const max_gamepads = 4;

/// A finger on the screen.
pub const Touch = struct {
    /// Stays the same while the finger is down.
    id: u32,
    start: [2]f32,
    position: [2]f32,
    /// Since the last frame.
    movement: [2]f32 = .{ 0, 0 },
    /// Whether it came down since the last frame.
    began: bool = true,
    /// Whether it was lifted since the last frame. It is gone in the next one.
    ended: bool = false,
};

/// A gamepad with the usual layout. Buttons are named after their place.
pub const Gamepad = struct {
    connected: bool = false,
    buttons: std.EnumSet(PadButton) = .empty,
    pressed: std.EnumSet(PadButton) = .empty,
    released: std.EnumSet(PadButton) = .empty,
    /// From -1 to 1, right and up. Zero when at rest.
    left: [2]f32 = .{ 0, 0 },
    right: [2]f32 = .{ 0, 0 },
    /// From 0 to 1.
    left_trigger: f32 = 0,
    right_trigger: f32 = 0,
};

/// In the order of the "standard" layout in browsers.
pub const PadButton = enum(u5) {
    /// The four round buttons: A, B, X and Y on many gamepads.
    south,
    east,
    west,
    north,
    left_shoulder,
    right_shoulder,
    left_trigger,
    right_trigger,
    select,
    start,
    left_stick,
    right_stick,
    up,
    down,
    left,
    right,
    home,
};

/// Sticks and triggers as the device reports them, with up as positive.
pub const PadState = struct {
    /// One bit for each `PadButton`.
    buttons: u32 = 0,
    left: [2]f32 = .{ 0, 0 },
    right: [2]f32 = .{ 0, 0 },
    left_trigger: f32 = 0,
    right_trigger: f32 = 0,
};

/// What does not fit is dropped. Nobody types this much in a frame.
pub const max_text = 32;

/// Keys by their place on the keyboard, not by what is printed on them. `KeyW` is above `KeyS` on
/// every keyboard. The names are those of `KeyboardEvent.code` in browsers. For typing, use `text`.
pub const Key = enum {
    KeyA,
    KeyB,
    KeyC,
    KeyD,
    KeyE,
    KeyF,
    KeyG,
    KeyH,
    KeyI,
    KeyJ,
    KeyK,
    KeyL,
    KeyM,
    KeyN,
    KeyO,
    KeyP,
    KeyQ,
    KeyR,
    KeyS,
    KeyT,
    KeyU,
    KeyV,
    KeyW,
    KeyX,
    KeyY,
    KeyZ,
    Digit0,
    Digit1,
    Digit2,
    Digit3,
    Digit4,
    Digit5,
    Digit6,
    Digit7,
    Digit8,
    Digit9,
    F1,
    F2,
    F3,
    F4,
    F5,
    F6,
    F7,
    F8,
    F9,
    F10,
    F11,
    F12,
    ArrowUp,
    ArrowDown,
    ArrowLeft,
    ArrowRight,
    Space,
    Enter,
    Escape,
    Tab,
    Backspace,
    Delete,
    Insert,
    Home,
    End,
    PageUp,
    PageDown,
    ShiftLeft,
    ShiftRight,
    ControlLeft,
    ControlRight,
    AltLeft,
    AltRight,
    MetaLeft,
    MetaRight,
    CapsLock,
    Minus,
    Equal,
    BracketLeft,
    BracketRight,
    Backslash,
    Semicolon,
    Quote,
    Backquote,
    Comma,
    Period,
    Slash,
    IntlBackslash,
    Numpad0,
    Numpad1,
    Numpad2,
    Numpad3,
    Numpad4,
    Numpad5,
    Numpad6,
    Numpad7,
    Numpad8,
    Numpad9,
    NumpadAdd,
    NumpadSubtract,
    NumpadMultiply,
    NumpadDivide,
    NumpadDecimal,
    NumpadEnter,
};

pub const Button = enum { left, middle, right, back, forward };

pub const Event = union(enum) {
    key: struct { key: Key, down: bool },
    button: struct { button: Button, down: bool },
    pointer: struct { position: [2]f32, movement: [2]f32 },
    wheel: [2]f32,
    /// A typed character.
    text: u21,
    touch: struct { id: u32, phase: enum { down, move, up }, position: [2]f32 },
    /// Send this every frame. Null if there is no such gamepad.
    gamepad: struct { index: usize, state: ?PadState },
    pointer_captured: bool,
    /// The program no longer hears about keys, so none count as held.
    focus_lost,
};

pub fn handle(in: *Input, event: Event) void {
    switch (event) {
        .key => |e| {
            change(&in.keys, &in.keys_pressed, &in.keys_released, e.key, e.down);
            if (e.down) in.keys_typed.insert(e.key);
        },
        .button => |e| change(&in.buttons, &in.buttons_pressed, &in.buttons_released, e.button, e.down),
        .pointer => |e| {
            in.pointer = e.position;
            for (&in.movement, e.movement) |*m, d| m.* += d;
        },
        .pointer_captured => |captured| in.pointer_captured = captured,
        .wheel => |w| for (&in.wheel, w) |*to, d| {
            to.* += d;
        },
        .text => |c| if (in.text_len < max_text) {
            in.text_buffer[in.text_len] = c;
            in.text_len += 1;
        },
        .touch => |e| in.handleTouch(e.id, e.phase, e.position),
        .gamepad => |e| if (e.index < max_gamepads) setGamepad(&in.gamepads[e.index], e.state),
        .focus_lost => {
            for (in.touch_buffer[0..in.touch_count]) |*t| t.ended = true;
            in.keys_released.setUnion(in.keys);
            in.buttons_released.setUnion(in.buttons);
            in.keys = .empty;
            in.buttons = .empty;
        },
    }
}

fn handleTouch(in: *Input, id: u32, phase: anytype, position: [2]f32) void {
    for (in.touch_buffer[0..in.touch_count]) |*t| {
        if (t.id != id or t.ended) continue;
        for (&t.movement, position, t.position) |*m, new, old| m.* += new - old;
        t.position = position;
        if (phase == .up) t.ended = true;
        return;
    }
    if (phase != .down or in.touch_count == max_touches) return;
    in.touch_buffer[in.touch_count] = .{ .id = id, .start = position, .position = position };
    in.touch_count += 1;
}

fn setGamepad(pad: *Gamepad, state: ?PadState) void {
    const new = state orelse PadState{};
    pad.connected = state != null;
    for (std.enums.values(PadButton)) |b| {
        change(&pad.buttons, &pad.pressed, &pad.released, b, new.buttons >> @intFromEnum(b) & 1 != 0);
    }
    pad.left = withDeadZone(new.left);
    pad.right = withDeadZone(new.right);
    pad.left_trigger = std.math.clamp(new.left_trigger, 0, 1);
    pad.right_trigger = std.math.clamp(new.right_trigger, 0, 1);
}

/// Sticks hardly ever rest exactly in the middle. Starts at 0 past the dead zone, without a jump.
fn withDeadZone(stick: [2]f32) [2]f32 {
    const dead = 0.15;
    const length = @sqrt(stick[0] * stick[0] + stick[1] * stick[1]);
    if (!(length > dead)) return .{ 0, 0 };
    const scale = @min(1, (length - dead) / (1 - dead)) / length;
    return .{ stick[0] * scale, stick[1] * scale };
}

/// Fingers on the screen, including those lifted since the last frame.
pub fn touches(in: *const Input) []const Touch {
    return in.touch_buffer[0..in.touch_count];
}

/// What the first two fingers did together since the last frame. Null with fewer fingers.
pub fn pinch(in: *const Input) ?Pinch {
    if (in.touch_count < 2) return null;
    const a, const b = in.touch_buffer[0..2].*;
    const now = distance(a.position, b.position);
    const before = distance(.{ a.position[0] - a.movement[0], a.position[1] - a.movement[1] }, .{ b.position[0] - b.movement[0], b.position[1] - b.movement[1] });
    return .{
        .center = .{ (a.position[0] + b.position[0]) / 2, (a.position[1] + b.position[1]) / 2 },
        .movement = .{ (a.movement[0] + b.movement[0]) / 2, (a.movement[1] + b.movement[1]) / 2 },
        .scale = if (before > 0 and now > 0) now / before else 1,
    };
}

/// `scale` is above 1 when the fingers moved apart.
pub const Pinch = struct { center: [2]f32, movement: [2]f32, scale: f32 };

fn distance(a: [2]f32, b: [2]f32) f32 {
    return std.math.hypot(a[0] - b[0], a[1] - b[1]);
}

/// Holding a key sends it again and again, which is not another press.
fn change(held: anytype, pressed: anytype, released: anytype, item: anytype, down: bool) void {
    if (held.contains(item) == down) return;
    held.setPresent(item, down);
    (if (down) pressed else released).insert(item);
}

/// Forgets what only counts for one frame.
pub fn endFrame(in: *Input) void {
    in.keys_pressed = .empty;
    in.keys_released = .empty;
    in.keys_typed = .empty;
    in.buttons_pressed = .empty;
    in.buttons_released = .empty;
    in.movement = .{ 0, 0 };
    in.wheel = .{ 0, 0 };
    in.text_len = 0;
    var kept: usize = 0;
    for (in.touch_buffer[0..in.touch_count]) |t| {
        if (t.ended) continue;
        in.touch_buffer[kept] = t;
        in.touch_buffer[kept].movement = .{ 0, 0 };
        in.touch_buffer[kept].began = false;
        kept += 1;
    }
    in.touch_count = kept;
    for (&in.gamepads) |*pad| {
        pad.pressed = .empty;
        pad.released = .empty;
    }
}

/// Characters typed since the last frame.
pub fn text(in: *const Input) []const u21 {
    return in.text_buffer[0..in.text_len];
}

/// -1, 0 or 1, depending on which of two keys is held. For example, `axis(.KeyA, .KeyD)`.
pub fn axis(in: *const Input, negative: Key, positive: Key) f32 {
    return @as(f32, @floatFromInt(@intFromBool(in.keys.contains(positive)))) - @as(f32, @floatFromInt(@intFromBool(in.keys.contains(negative))));
}

const testing = std.testing;

test "keys are held until released, and pressed for one frame" {
    var in: Input = .{};
    in.handle(.{ .key = .{ .key = .KeyD, .down = true } });
    try testing.expect(in.keys.contains(.KeyD) and in.keys_pressed.contains(.KeyD));
    try testing.expectEqual(1, in.axis(.KeyA, .KeyD));
    in.endFrame();
    in.handle(.{ .key = .{ .key = .KeyD, .down = true } });
    try testing.expect(in.keys.contains(.KeyD) and !in.keys_pressed.contains(.KeyD) and in.keys_typed.contains(.KeyD));
    in.handle(.{ .key = .{ .key = .KeyD, .down = false } });
    in.handle(.{ .button = .{ .button = .left, .down = true } });
    in.handle(.{ .button = .{ .button = .left, .down = false } });
    try testing.expect(!in.keys.contains(.KeyD) and in.keys_released.contains(.KeyD));
    try testing.expect(in.buttons_pressed.contains(.left) and in.buttons_released.contains(.left) and !in.buttons.contains(.left));
}

test "movement adds up within a frame" {
    var in: Input = .{};
    in.handle(.{ .pointer = .{ .position = .{ 5, 6 }, .movement = .{ 1, 2 } } });
    in.handle(.{ .pointer = .{ .position = .{ 7, 7 }, .movement = .{ 2, 1 } } });
    in.handle(.{ .wheel = .{ 0, 100 } });
    try testing.expectEqual([2]f32{ 7, 7 }, in.pointer.?);
    try testing.expectEqual([2]f32{ 3, 3 }, in.movement);
    in.endFrame();
    try testing.expectEqual([2]f32{ 0, 0 }, in.movement);
    try testing.expectEqual([2]f32{ 0, 0 }, in.wheel);
    try testing.expectEqual([2]f32{ 7, 7 }, in.pointer.?);
}

test "text, and losing focus" {
    var in: Input = .{};
    for (0..max_text + 5) |_| in.handle(.{ .text = 'é' });
    try testing.expectEqual(max_text, in.text().len);
    in.handle(.{ .key = .{ .key = .Space, .down = true } });
    in.endFrame();
    in.handle(.focus_lost);
    try testing.expect(in.keys.count() == 0 and in.keys_released.contains(.Space));
    try testing.expectEqual(0, in.text().len);
}

test "fingers come, move, pinch and go" {
    var in: Input = .{};
    in.handle(.{ .touch = .{ .id = 7, .phase = .down, .position = .{ 0, 0 } } });
    in.handle(.{ .touch = .{ .id = 9, .phase = .down, .position = .{ 10, 0 } } });
    try testing.expect(in.touches().len == 2 and in.touches()[0].began);
    in.endFrame();
    in.handle(.{ .touch = .{ .id = 9, .phase = .move, .position = .{ 20, 0 } } });
    const p = in.pinch().?;
    try testing.expectEqual(2, p.scale);
    try testing.expectEqual([2]f32{ 10, 0 }, p.center);
    try testing.expectEqual([2]f32{ 5, 0 }, p.movement);
    in.handle(.{ .touch = .{ .id = 7, .phase = .up, .position = .{ 0, 0 } } });
    try testing.expect(in.touches()[0].ended and !in.touches()[0].began);
    in.endFrame();
    try testing.expectEqual(1, in.touches().len);
    try testing.expectEqual(9, in.touches()[0].id);
    try testing.expectEqual(null, in.pinch());
    for (0..max_touches + 3) |i| in.handle(.{ .touch = .{ .id = @intCast(i + 20), .phase = .down, .position = .{ 0, 0 } } });
    try testing.expectEqual(max_touches, in.touches().len);
    in.handle(.focus_lost);
    in.endFrame();
    try testing.expectEqual(0, in.touches().len);
}

test "gamepads" {
    var in: Input = .{};
    in.handle(.{ .gamepad = .{ .index = 1, .state = .{ .buttons = 1 | 1 << 12, .left = .{ 0.05, 0.1 }, .right = .{ 0, -1 }, .right_trigger = 0.5 } } });
    const pad = &in.gamepads[1];
    try testing.expect(pad.connected and !in.gamepads[0].connected);
    try testing.expect(pad.pressed.contains(.south) and pad.buttons.contains(.up) and pad.buttons.count() == 2);
    try testing.expectEqual([2]f32{ 0, 0 }, pad.left);
    try testing.expectApproxEqAbs(-1, pad.right[1], 1e-6);
    try testing.expectEqual(0.5, pad.right_trigger);
    in.endFrame();
    in.handle(.{ .gamepad = .{ .index = 1, .state = null } });
    in.handle(.{ .gamepad = .{ .index = 99, .state = .{} } });
    try testing.expect(!pad.connected and pad.released.contains(.south) and pad.buttons.count() == 0);
}
