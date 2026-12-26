//! What the demos share: a camera that people can turn, a clock and a panel for settings.

const std = @import("std");
const zenity = @import("zenity");

const Viewer = @This();

orbit: zenity.controls.Orbit,
ui: zenity.Ui,
lens: zenity.Camera = .{ .position = .zero, .fov_y = 0.8, .far = 200 },
last_time: f64 = 0,
/// The camera turns by itself until someone takes over.
touched: bool = false,
/// Pixels that the pointer moved since it went down, or null if it went down on the panel.
dragged: ?f32 = null,

pub fn init(gpa: std.mem.Allocator, renderer: *zenity.web.Renderer, orbit: zenity.controls.Orbit) !Viewer {
    const v: Viewer = .{ .orbit = orbit, .ui = .init(gpa) };
    try renderer.addTexture(v.ui.style.font.texture);
    return v;
}

/// Opens the panel; add widgets to `ui` until `end`. Returns the seconds since the last frame.
pub fn begin(v: *Viewer, f: zenity.web.Frame, title: []const u8) !f32 {
    const seconds: f32 = @floatCast(std.math.clamp(f.time - v.last_time, 0, 0.1));
    v.last_time = f.time;
    v.ui.style = (zenity.Ui.Style{}).scaled(f.scale);
    v.ui.begin(f.input);
    try v.ui.beginPanel(title, .{ 12 * f.scale, 12 * f.scale }, 220 * f.scale);
    return seconds;
}

/// Closes the panel and moves the camera.
pub fn end(v: *Viewer, f: zenity.web.Frame, seconds: f32) !zenity.Camera {
    try v.ui.endPanel();
    v.ui.end();
    const input = if (v.ui.busy()) &zenity.Input{} else f.input;
    v.touched = v.touched or input.buttons.count() > 0 or input.touches().len > 0;
    if (!v.touched) v.orbit.goal.yaw += seconds * 0.1;
    v.orbit.update(input, v.lens, f.height, seconds);
    return v.orbit.camera(v.lens);
}

/// Where the scene was clicked or tapped, as opposed to dragged. Call it once a frame, after `end`.
pub fn tapped(v: *Viewer, f: zenity.web.Frame) ?[2]f32 {
    const pointer = v.ui.pointer;
    if (pointer.pressed) v.dragged = if (v.ui.busy()) null else 0;
    const moved = if (f.input.touches().len > 0) f.input.touches()[0].movement else f.input.movement;
    if (v.dragged) |*d| d.* += @abs(moved[0]) + @abs(moved[1]);
    if (!pointer.released) return null;
    defer v.dragged = null;
    return if ((v.dragged orelse return null) < 6 * f.scale) pointer.position else null;
}
