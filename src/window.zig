//! Shows a scene in a window on Linux. Drag to look around, turn the wheel to come closer.

const std = @import("std");
const zenity = @import("zenity");

pub fn main(init: std.process.Init) !void {
    const gpa, const io = .{ init.gpa, init.io };
    const window = zenity.x11.Window.open(gpa, io, init.environ_map, .{ .title = "zenity", .width = 960, .height = 540 }) catch |err| {
        std.debug.print("error: cannot open a window: {t}\n", .{err});
        std.process.exit(1);
    };
    defer window.close();
    const threads = std.Thread.getCpuCount() catch 1;

    const ball = try zenity.shapes.sphere(gpa, .{ .radius = 0.5 });
    defer ball.deinit(gpa);
    const ground: zenity.Mesh = zenity.meshes.plane;
    var instances: [28]zenity.Instance = undefined;
    instances[27] = .{ .mesh = &ground, .color = .init(0.35, 0.37, 0.4), .transform = .{ .scale = .init(16, 1, 16) } };

    var fb: zenity.Framebuffer = try .init(gpa, window.width, window.height);
    defer fb.deinit(gpa);
    var orbit: zenity.controls.Orbit = .{ .goal = .{ .distance = 9, .pitch = 0.4 }, .min_distance = 3, .max_distance = 30 };
    const start = std.Io.Clock.awake.now(io);
    var last: f32 = 0;
    while (!window.closed and !window.input.keys.contains(.Escape)) {
        const now: f32 = @floatCast(@as(f64, @floatFromInt(start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds)) / 1e9);
        try window.poll();
        if (window.width != fb.width or window.height != fb.height) {
            const new: zenity.Framebuffer = try .init(gpa, window.width, window.height);
            fb.deinit(gpa);
            fb = new;
        }
        for (instances[0..27], 0..) |*o, i| {
            const x: f32 = @floatFromInt(i % 9);
            const z: f32 = @floatFromInt(i / 9);
            const height = @abs(@sin(now * 2 + 0.7 * x + z));
            o.* = .{ .mesh = &ball, .color = .init(0.1 + 0.09 * x, 0.25, 0.8 - 0.25 * z), .transform = .{ .translation = .init(1.2 * (x - 4), 0.5 + height, 1.5 * (z - 1)) } };
        }
        const lens: zenity.Camera = .{ .position = .zero, .fov_y = 0.8 };
        orbit.update(&window.input, lens, window.height, @min(0.1, now - last));
        last = now;
        try zenity.renderOn(gpa, &fb, .{
            .camera = orbit.camera(lens),
            .light = .{ .direction = .init(-0.5, -1, -0.6), .shadow = .{ .size = 20 } },
            .background = .init(0.25, 0.42, 0.65),
            .instances = &instances,
        }, threads);
        try window.present(fb);
        // Faster than most screens show would only waste power.
        const used = start.durationTo(std.Io.Clock.awake.now(io)).nanoseconds - @as(i96, @intFromFloat(now * 1e9));
        if (used < 15_000_000) try io.sleep(.fromNanoseconds(15_000_000 - used), .awake);
    }
}
