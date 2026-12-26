//! Buttons, sliders and other widgets over the picture.
//!
//! Call `begin` each frame, then a function for each widget that should be there, then `end`, and
//! draw `rects` as the scene's overlay. Each widget is known by its panel and its text. Where two
//! have the same text, add `##` and something different, which is not shown.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Font = @import("Font.zig");
const Input = @import("Input.zig");
const Rect = @import("scene.zig").Rect;
const text_mod = @import("text.zig");

const Ui = @This();

gpa: Allocator,
style: Style = .{},
/// What to draw, as of the last `end`.
rects: std.ArrayList(Rect) = .empty,
input: *const Input = &no_input,
pointer: Pointer = .{},
/// The widget that the pointer went down on, until it goes up.
active: ?Id = null,
/// The widget that keys go to.
focused: ?Id = null,
/// Where the next character goes, in bytes, in the focused text field.
cursor: usize = 0,
/// Every widget that can have the focus, in order.
order: std.ArrayList(Id) = .empty,
/// Areas of all panels, in this frame and the last. Later ones are on top.
panels: std.ArrayList(Area) = .empty,
last_panels: std.ArrayList(Area) = .empty,
panel: ?Open = null,

const no_input: Input = .{};
const Id = u64;

const Pointer = struct { position: ?[2]f32 = null, down: bool = false, pressed: bool = false, released: bool = false };

/// Left, top, right and bottom.
const Area = [4]f32;

const Open = struct {
    area: Area,
    seed: u64,
    /// Where its background is in `rects`.
    background: usize,
    /// Whether the pointer is on this panel and not on another above it.
    under_pointer: bool,
};

pub const Style = struct {
    font: *const Font = &Font.built_in,
    /// Sizes in pixels.
    text_size: f32 = 20,
    /// Around text and between widgets.
    padding: f32 = 6,
    radius: f32 = 6,
    /// Linear, with opacity.
    text: [4]f32 = .{ 0.9, 0.9, 0.9, 1 },
    panel: [4]f32 = .{ 0.012, 0.014, 0.02, 0.9 },
    widget: [4]f32 = .{ 0.05, 0.06, 0.08, 1 },
    /// Under the pointer.
    hovered: [4]f32 = .{ 0.09, 0.11, 0.15, 1 },
    /// Held, filled or ticked.
    accent: [4]f32 = .{ 0.03, 0.16, 0.5, 1 },
    /// Around the widget that has the focus.
    focus: [4]f32 = .{ 0.4, 0.65, 1, 1 },

    /// All sizes multiplied, for example by `Frame.scale`.
    pub fn scaled(s: Style, by: f32) Style {
        var out = s;
        out.text_size *= by;
        out.padding *= by;
        out.radius *= by;
        return out;
    }

    fn rowHeight(s: Style) f32 {
        return s.font.line_height / s.font.size * s.text_size + s.padding;
    }
};

pub fn init(gpa: Allocator) Ui {
    return .{ .gpa = gpa };
}

pub fn deinit(ui: *Ui) void {
    ui.rects.deinit(ui.gpa);
    ui.order.deinit(ui.gpa);
    ui.panels.deinit(ui.gpa);
    ui.last_panels.deinit(ui.gpa);
    ui.* = undefined;
}

/// `input` must stay where it is until `end`.
pub fn begin(ui: *Ui, input: *const Input) void {
    ui.input = input;
    ui.rects.clearRetainingCapacity();
    ui.order.clearRetainingCapacity();
    std.mem.swap(std.ArrayList(Area), &ui.panels, &ui.last_panels);
    ui.panels.clearRetainingCapacity();
    ui.pointer = if (input.touches().len > 0) blk: {
        const t = input.touches()[0];
        break :blk .{ .position = t.position, .down = !t.ended, .pressed = t.began, .released = t.ended };
    } else .{
        .position = input.pointer,
        .down = input.buttons.contains(.left),
        .pressed = input.buttons_pressed.contains(.left),
        .released = input.buttons_released.contains(.left),
    };
    // Clicking anywhere takes the focus away. The widget under the pointer takes it back.
    if (ui.pointer.pressed) ui.focused = null;
}

pub fn end(ui: *Ui) void {
    std.debug.assert(ui.panel == null);
    if (!ui.pointer.down) ui.active = null;
    const keys = ui.input.keys_typed;
    const back = ui.input.keys.contains(.ShiftLeft) or ui.input.keys.contains(.ShiftRight);
    const items = ui.order.items;
    const at = if (ui.focused) |f| std.mem.indexOfScalar(Id, items, f) else null;
    // Gone, so keys must not go to it.
    if (at == null) ui.focused = null;
    if (keys.contains(.Escape)) ui.focused = null;
    if (items.len == 0) return;
    const tab = keys.contains(.Tab);
    if ((tab and !back) or (at != null and keys.contains(.ArrowDown))) {
        ui.setFocus(items[if (at) |i| (i + 1) % items.len else 0]);
    } else if (tab or (at != null and keys.contains(.ArrowUp))) {
        ui.setFocus(items[if (at) |i| (i + items.len - 1) % items.len else items.len - 1]);
    }
}

fn setFocus(ui: *Ui, id: Id) void {
    if (ui.focused != id) ui.cursor = std.math.maxInt(usize);
    ui.focused = id;
}

/// Whether pointer or keys are meant for the interface, and not for the scene behind it.
pub fn busy(ui: *const Ui) bool {
    return ui.active != null or ui.focused != null or ui.panelAt(ui.panels.items) != null;
}

fn panelAt(ui: *const Ui, panels: []const Area) ?usize {
    var i = panels.len;
    while (i > 0) {
        i -= 1;
        if (ui.isOver(panels[i])) return i;
    }
    return null;
}

fn isOver(ui: *const Ui, a: Area) bool {
    const p = ui.pointer.position orelse return false;
    return p[0] >= a[0] and p[0] < a[2] and p[1] >= a[1] and p[1] < a[3];
}

/// Widgets until `endPanel` go below each other inside it. `title` is shown unless it is empty or
/// starts with `##`.
pub fn beginPanel(ui: *Ui, title: []const u8, position: [2]f32, width: f32) Allocator.Error!void {
    std.debug.assert(ui.panel == null);
    const pad = ui.style.padding;
    try ui.rects.append(ui.gpa, undefined);
    ui.panel = .{
        .area = .{ position[0], position[1], position[0] + width, position[1] + pad },
        .seed = std.hash.Wyhash.hash(0, title),
        .background = ui.rects.items.len - 1,
        .under_pointer = ui.panelAt(ui.last_panels.items) == ui.panels.items.len,
    };
    if (visible(title).len > 0) try ui.label(title);
}

pub fn endPanel(ui: *Ui) Allocator.Error!void {
    const p = ui.panel.?;
    ui.panel = null;
    try ui.panels.append(ui.gpa, p.area);
    ui.rects.items[p.background] = .{ .min = p.area[0..2].*, .max = p.area[2..4].*, .color = ui.style.panel, .radius = ui.style.radius };
}

fn visible(title: []const u8) []const u8 {
    return title[0 .. std.mem.indexOf(u8, title, "##") orelse title.len];
}

/// Takes the next part of the panel.
fn row(ui: *Ui, height: f32) Area {
    const p = &ui.panel.?;
    const pad = ui.style.padding;
    const top = p.area[3];
    p.area[3] = top + height + pad;
    return .{ p.area[0] + pad, top, p.area[2] - pad, top + height };
}

/// Text, broken into lines that fit.
pub fn label(ui: *Ui, string: []const u8) Allocator.Error!void {
    const s = ui.style;
    const shown = visible(string);
    const area = ui.panel.?.area;
    const options: text_mod.Options = .{ .font = s.font, .size = s.text_size, .max_width = area[2] - area[0] - 2 * s.padding };
    const at = ui.row(text_mod.measure(shown, options)[1]);
    try text_mod.draw(ui.gpa, &ui.rects, shown, at[0..2].*, s.text, Rect.everywhere, options);
}

const Widget = struct {
    id: Id,
    area: Area,
    hovered: bool,
    /// Clicked, or chosen by key.
    chosen: bool,
};

/// What every widget has in common: its place, the pointer and the focus.
fn widget(ui: *Ui, title: []const u8) Allocator.Error!Widget {
    const p = ui.panel.?;
    const id = std.hash.Wyhash.hash(p.seed, title);
    const area = ui.row(ui.style.rowHeight());
    const hovered = p.under_pointer and ui.isOver(area);
    if (hovered and ui.pointer.pressed) {
        ui.active = id;
        ui.setFocus(id);
    }
    try ui.order.append(ui.gpa, id);
    const clicked = hovered and ui.pointer.released and ui.active == id;
    if (ui.focused == id) {
        const wide = ui.style.padding / 3;
        try ui.rects.append(ui.gpa, .{
            .min = .{ area[0] - wide, area[1] - wide },
            .max = .{ area[2] + wide, area[3] + wide },
            .color = ui.style.focus,
            .radius = ui.style.radius + wide,
        });
    }
    return .{ .id = id, .area = area, .hovered = hovered, .chosen = clicked };
}

fn keyChooses(ui: *const Ui, id: Id) bool {
    return ui.focused == id and (ui.input.keys_pressed.contains(.Enter) or ui.input.keys_pressed.contains(.Space));
}

fn box(ui: *Ui, area: Area, color: [4]f32) Allocator.Error!void {
    try ui.rects.append(ui.gpa, .{ .min = area[0..2].*, .max = area[2..4].*, .color = color, .radius = ui.style.radius });
}

fn background(ui: *const Ui, w: Widget) [4]f32 {
    if (ui.active == w.id and w.hovered) return ui.style.accent;
    return if (w.hovered or ui.active == w.id) ui.style.hovered else ui.style.widget;
}

/// One line inside `area`, cut off at its edges.
fn line(ui: *Ui, area: Area, string: []const u8, alignment: text_mod.Alignment) Allocator.Error!void {
    const s = ui.style;
    const width = area[2] - area[0] - 2 * s.padding;
    const wanted = text_mod.measure(string, .{ .font = s.font, .size = s.text_size })[0];
    const x = area[0] + s.padding + switch (alignment) {
        .left => 0,
        .center => @max(0, (width - wanted) / 2),
        .right => width - wanted,
    };
    try text_mod.draw(ui.gpa, &ui.rects, string, .{ x, area[1] + s.padding / 2 }, s.text, area, .{ .font = s.font, .size = s.text_size });
}

/// Returns whether it was pressed.
pub fn button(ui: *Ui, title: []const u8) Allocator.Error!bool {
    const w = try ui.widget(title);
    try ui.box(w.area, ui.background(w));
    try ui.line(w.area, visible(title), .center);
    return w.chosen or ui.keyChooses(w.id);
}

/// Returns whether `value` changed.
pub fn checkbox(ui: *Ui, title: []const u8, value: *bool) Allocator.Error!bool {
    const w = try ui.widget(title);
    const changed = w.chosen or ui.keyChooses(w.id);
    if (changed) value.* = !value.*;
    const a = w.area;
    const size = a[3] - a[1];
    try ui.box(.{ a[0], a[1], a[0] + size, a[3] }, ui.background(w));
    const gap = @round(size / 4);
    if (value.*) try ui.box(.{ a[0] + gap, a[1] + gap, a[0] + size - gap, a[3] - gap }, ui.style.focus);
    try ui.line(.{ a[0] + size, a[1], a[2], a[3] }, visible(title), .left);
    return changed;
}

/// Lets the user choose a number from `min` to `max`. Returns whether `value` changed.
pub fn slider(ui: *Ui, title: []const u8, value: *f32, min: f32, max: f32) Allocator.Error!bool {
    const w = try ui.widget(title);
    const a = w.area;
    const old = value.*;
    if (ui.active == w.id and (ui.pointer.down or ui.pointer.released)) {
        if (ui.pointer.position) |p| value.* = min + (max - min) * (p[0] - a[0]) / (a[2] - a[0]);
    }
    if (ui.focused == w.id) {
        const step = (max - min) / 20;
        if (ui.input.keys_typed.contains(.ArrowLeft)) value.* -= step;
        if (ui.input.keys_typed.contains(.ArrowRight)) value.* += step;
    }
    value.* = @min(max, @max(min, value.*));
    try ui.box(a, if (w.hovered or ui.active == w.id) ui.style.hovered else ui.style.widget);
    // The filled part is the whole bar, cut off.
    try ui.box(a, ui.style.accent);
    const filled = &ui.rects.items[ui.rects.items.len - 1];
    filled.clip[2] = a[0] + (a[2] - a[0]) * if (max > min) (value.* - min) / (max - min) else 0;
    var buffer: [64]u8 = undefined;
    const number = std.fmt.bufPrint(&buffer, "{d:.2}", .{value.*}) catch "";
    try ui.line(a, visible(title), .left);
    try ui.line(a, number, .right);
    return value.* != old;
}

/// Lets the user edit one line of UTF-8, which the caller owns. `title` shows while it is empty.
/// Returns whether it changed.
pub fn textField(ui: *Ui, title: []const u8, value: *std.ArrayList(u8), gpa: Allocator) Allocator.Error!bool {
    const w = try ui.widget(title);
    const s = ui.style;
    var changed = false;
    const has_focus = ui.focused == w.id;
    if (has_focus) {
        const keys = ui.input.keys_typed;
        ui.cursor = @min(ui.cursor, value.items.len);
        for (ui.input.text()) |c| {
            var buffer: [4]u8 = undefined;
            const n = std.unicode.utf8Encode(c, &buffer) catch continue;
            if (c < ' ' or c == 0x7f) continue;
            try value.insertSlice(gpa, ui.cursor, buffer[0..n]);
            ui.cursor += n;
            changed = true;
        }
        const left = before(value.items, ui.cursor);
        const right = after(value.items, ui.cursor);
        if (keys.contains(.Backspace) and left < ui.cursor) {
            value.replaceRangeAssumeCapacity(left, ui.cursor - left, &.{});
            ui.cursor = left;
            changed = true;
        } else if (keys.contains(.Delete) and right > ui.cursor) {
            value.replaceRangeAssumeCapacity(ui.cursor, right - ui.cursor, &.{});
            changed = true;
        } else if (keys.contains(.ArrowLeft)) {
            ui.cursor = left;
        } else if (keys.contains(.ArrowRight)) {
            ui.cursor = right;
        } else if (keys.contains(.Home)) {
            ui.cursor = 0;
        } else if (keys.contains(.End)) {
            ui.cursor = value.items.len;
        }
    }
    const a = w.area;
    try ui.box(a, if (w.hovered) s.hovered else s.widget);
    if (value.items.len == 0 and !has_focus) {
        try ui.line(a, visible(title), .left);
        ui.fadeLast(visible(title).len);
        return changed;
    }
    const options: text_mod.Options = .{ .font = s.font, .size = s.text_size };
    const x = if (has_focus) text_mod.measure(value.items[0..ui.cursor], options)[0] else 0;
    const bar = @max(1, @round(s.text_size / 10));
    // Moves the text so that the cursor shows.
    const shift = @max(0, x + bar - (a[2] - a[0] - 2 * s.padding));
    const start = a[0] + s.padding - shift;
    const inside: Area = .{ a[0] + s.padding / 2, a[1], a[2] - s.padding / 2, a[3] };
    try text_mod.draw(ui.gpa, &ui.rects, value.items, .{ start, a[1] + s.padding / 2 }, s.text, inside, options);
    if (has_focus) try ui.rects.append(ui.gpa, .{
        .min = .{ @round(start + x), a[1] + s.padding / 2 },
        .max = .{ @round(start + x) + bar, a[3] - s.padding / 2 },
        .color = s.text,
    });
    return changed;
}

/// Makes hints look different from what the user wrote.
fn fadeLast(ui: *Ui, most: usize) void {
    const items = ui.rects.items;
    for (items[items.len - @min(most, items.len) ..]) |*r| {
        if (r.texture == ui.style.font.texture) r.color[3] *= 0.6;
    }
}

fn before(bytes: []const u8, at: usize) usize {
    var i = at;
    while (i > 0) {
        i -= 1;
        if (bytes[i] & 0xc0 != 0x80) break;
    }
    return i;
}

fn after(bytes: []const u8, at: usize) usize {
    var i = @min(at + 1, bytes.len);
    while (i < bytes.len and bytes[i] & 0xc0 == 0x80) i += 1;
    return i;
}

const testing = std.testing;

/// A panel with one of each, at the top left corner. Each row is 28 high with 6 between.
const Form = struct {
    ui: Ui,
    in: Input = .{},
    pressed: bool = false,
    on: bool = false,
    amount: f32 = 0,
    name: std.ArrayList(u8) = .empty,

    fn step(f: *Form) !void {
        f.ui.begin(&f.in);
        try f.ui.beginPanel("##form", .{ 0, 0 }, 212);
        f.pressed = try f.ui.button("Press");
        _ = try f.ui.checkbox("Tick", &f.on);
        _ = try f.ui.slider("Slide", &f.amount, 0, 10);
        _ = try f.ui.textField("Name", &f.name, testing.allocator);
        try f.ui.endPanel();
        f.ui.end();
        f.in.endFrame();
    }

    fn point(f: *Form, x: f32, widget_row: f32) void {
        f.in.handle(.{ .pointer = .{ .position = .{ x, 6 + 34 * widget_row + 10 }, .movement = .{ 0, 0 } } });
    }

    fn mouse(f: *Form, down: bool) void {
        f.in.handle(.{ .button = .{ .button = .left, .down = down } });
    }

    fn key(f: *Form, k: Input.Key) !void {
        f.in.handle(.{ .key = .{ .key = k, .down = true } });
        try f.step();
        f.in.handle(.{ .key = .{ .key = k, .down = false } });
    }

    fn deinit(f: *Form) void {
        f.ui.deinit();
        f.name.deinit(testing.allocator);
    }
};

test "clicking and dragging" {
    var f: Form = .{ .ui = .init(testing.allocator) };
    defer f.deinit();
    try f.step();
    try testing.expect(!f.ui.busy());
    f.point(50, 0);
    f.mouse(true);
    try f.step();
    try testing.expect(!f.pressed and f.ui.busy());
    f.mouse(false);
    try f.step();
    try testing.expect(f.pressed);
    try f.step();
    try testing.expect(!f.pressed);
    // Moving away before letting go changes nothing.
    f.point(50, 1);
    f.mouse(true);
    try f.step();
    f.point(50, 0);
    f.mouse(false);
    try f.step();
    try testing.expect(!f.on and !f.pressed);
    // Down and up in one frame.
    f.point(10, 1);
    f.mouse(true);
    f.mouse(false);
    try f.step();
    try testing.expect(f.on);
    // A slider follows the pointer past its end.
    f.point(106, 2);
    f.mouse(true);
    try f.step();
    try testing.expectEqual(5, f.amount);
    f.point(900, 9);
    try f.step();
    try testing.expectEqual(10, f.amount);
    f.mouse(false);
    try f.step();
    f.mouse(true);
    try f.step();
    try testing.expect(!f.ui.busy());
}

test "using only keys" {
    var f: Form = .{ .ui = .init(testing.allocator) };
    defer f.deinit();
    try f.step();
    try f.key(.Tab);
    try f.key(.Enter);
    try testing.expect(f.pressed);
    try f.key(.ArrowDown);
    try f.key(.Space);
    try testing.expect(f.on);
    try f.key(.Tab);
    try f.key(.ArrowRight);
    try testing.expectEqual(0.5, f.amount);
    try f.key(.Tab);
    for ("Zoé!"[0..2]) |c| f.in.handle(.{ .text = c });
    f.in.handle(.{ .text = 'é' });
    f.in.handle(.{ .text = '!' });
    try f.step();
    try testing.expectEqualStrings("Zoé!", f.name.items);
    try f.key(.ArrowLeft);
    try f.key(.Backspace);
    try testing.expectEqualStrings("Zo!", f.name.items);
    try f.key(.Home);
    try f.key(.Delete);
    try testing.expectEqualStrings("o!", f.name.items);
    try f.key(.Escape);
    try testing.expect(!f.ui.busy());
}

test "a touch works like a click, and panels cover each other" {
    var ui: Ui = .init(testing.allocator);
    defer ui.deinit();
    var in: Input = .{};
    var pressed = [2]bool{ false, false };
    for (0..3) |i| {
        if (i == 1) in.handle(.{ .touch = .{ .id = 1, .phase = .down, .position = .{ 20, 20 } } });
        if (i == 2) in.handle(.{ .touch = .{ .id = 1, .phase = .up, .position = .{ 20, 20 } } });
        ui.begin(&in);
        for (&pressed) |*p| {
            try ui.beginPanel("", .{ 0, 0 }, 100);
            p.* = try ui.button("Same");
            try ui.endPanel();
        }
        ui.end();
        in.endFrame();
    }
    // Both have the same name, which is a mistake, but only the upper one is under the finger.
    try testing.expectEqual([2]bool{ false, true }, pressed);
    for (ui.rects.items) |r| try r.validate();
}
