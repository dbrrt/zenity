//! What the user does with keyboard and mouse. The platform passes events to `handle`, and calls
//! `endFrame` after each frame.

const std = @import("std");

const Input = @This();

/// Down right now.
keys: std.EnumSet(Key) = .empty,
/// Went down or up since the last frame. A quick tap is in both.
keys_pressed: std.EnumSet(Key) = .empty,
keys_released: std.EnumSet(Key) = .empty,
buttons: std.EnumSet(Button) = .empty,
buttons_pressed: std.EnumSet(Button) = .empty,
buttons_released: std.EnumSet(Button) = .empty,
/// Where the pointer is, in pixels from the top left. Null until it is known.
pointer: ?[2]f32 = null,
/// How far the pointer moved since the last frame, in pixels.
movement: [2]f32 = .{ 0, 0 },
/// How far the wheel turned since the last frame, in pixels to scroll. Down is positive.
wheel: [2]f32 = .{ 0, 0 },
text_buffer: [max_text]u21 = undefined,
text_len: usize = 0,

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
    /// The program no longer hears about keys, so none count as held.
    focus_lost,
};

pub fn handle(in: *Input, event: Event) void {
    switch (event) {
        .key => |e| change(&in.keys, &in.keys_pressed, &in.keys_released, e.key, e.down),
        .button => |e| change(&in.buttons, &in.buttons_pressed, &in.buttons_released, e.button, e.down),
        .pointer => |e| {
            in.pointer = e.position;
            for (&in.movement, e.movement) |*m, d| m.* += d;
        },
        .wheel => |w| for (&in.wheel, w) |*to, d| {
            to.* += d;
        },
        .text => |c| if (in.text_len < max_text) {
            in.text_buffer[in.text_len] = c;
            in.text_len += 1;
        },
        .focus_lost => {
            in.keys_released.setUnion(in.keys);
            in.buttons_released.setUnion(in.buttons);
            in.keys = .empty;
            in.buttons = .empty;
        },
    }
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
    in.buttons_pressed = .empty;
    in.buttons_released = .empty;
    in.movement = .{ 0, 0 };
    in.wheel = .{ 0, 0 };
    in.text_len = 0;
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
    try testing.expect(in.keys.contains(.KeyD) and !in.keys_pressed.contains(.KeyD));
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
