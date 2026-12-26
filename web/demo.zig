//! Browser demo: a field of turning cubes. Drag to look around.

const std = @import("std");
const zenity = @import("zenity");

comptime {
    zenity.web.exportApp(App);
}

const side = 24;

const App = struct {
    cube: zenity.Mesh,
    ground: zenity.Mesh,
    instances: [side * side + 1]zenity.Instance,
    orbit: zenity.controls.Orbit,
    touched: bool,
    last_time: f64,
    ui: zenity.Ui,
    speed: f32,
    /// Seconds in the world of the cubes.
    clock: f32,
    antialias: bool,
    shadows: bool,

    pub fn init(app: *App, gpa: std.mem.Allocator, renderer: *zenity.web.Renderer) !void {
        app.orbit = .{ .goal = .{ .distance = 30, .pitch = 0.5 }, .min_distance = 5, .max_distance = 100 };
        app.touched = false;
        app.ui = .init(gpa);
        app.speed = 1;
        app.clock = 0;
        app.antialias = true;
        app.shadows = true;
        try renderer.addTexture(app.ui.style.font.texture);
        app.last_time = 0;
        app.cube = zenity.meshes.cube;
        app.ground = zenity.meshes.plane;
        try renderer.addMesh(&app.cube);
        try renderer.addMesh(&app.ground);

        for (app.instances[0 .. side * side], 0..) |*instance, i| {
            const u = @as(f32, @floatFromInt(i % side)) / (side - 1);
            const v = @as(f32, @floatFromInt(i / side)) / (side - 1);
            instance.* = .{
                .mesh = &app.cube,
                .color = .init(0.08 + 0.8 * u, 0.12 + 0.3 * v, 0.75 - 0.6 * u),
                .transform = .{ .translation = .init((u - 0.5) * 34, 0, (v - 0.5) * 34), .scale = .init(0.8, 0.8, 0.8) },
            };
        }
        app.instances[side * side] = .{
            .mesh = &app.ground,
            .color = .init(0.25, 0.27, 0.3),
            .transform = .{ .scale = .init(60, 1, 60) },
        };
    }

    pub fn frame(app: *App, renderer: *zenity.web.Renderer, f: zenity.web.Frame) !void {
        const seconds: f32 = @floatCast(@min(0.1, f.time - app.last_time));
        app.last_time = f.time;
        app.ui.style = (zenity.Ui.Style{}).scaled(f.scale);
        app.ui.begin(f.input);
        try app.ui.beginPanel("zenity", .{ 12 * f.scale, 12 * f.scale }, 220 * f.scale);
        _ = try app.ui.slider("Speed", &app.speed, 0, 3);
        _ = try app.ui.checkbox("Shadows", &app.shadows);
        _ = try app.ui.checkbox("Smooth edges", &app.antialias);
        try app.ui.endPanel();
        app.ui.end();
        app.clock += seconds * app.speed;
        const t = app.clock;
        for (app.instances[0 .. side * side]) |*instance| {
            const p = &instance.transform.translation;
            const wave = @sin(t * 1.5 + 0.3 * @sqrt(p.x * p.x + p.z * p.z));
            p.y = 1.6 + wave;
            instance.transform.rotation = .fromAxisAngle(.init(1, 2, 0.5), t * 0.5 + wave);
        }
        const input = if (app.ui.busy()) &zenity.Input{} else f.input;
        app.touched = app.touched or input.buttons.count() > 0 or input.touches().len > 0;
        if (!app.touched) app.orbit.goal.yaw += seconds * 0.1;
        const lens: zenity.Camera = .{ .position = .zero, .fov_y = 0.8, .far = 200 };
        app.orbit.update(input, lens, f.height, seconds);
        try renderer.render(.{
            .camera = app.orbit.camera(lens),
            .light = .{ .direction = .init(-0.5, -1, -0.7), .color = .init(0.95, 0.9, 0.8), .shadow = if (app.shadows) .{ .size = 50 } else null },
            .shadow_map_size = 2048,
            .antialias = app.antialias,
            .overlay = app.ui.rects.items,
            .ambient = .init(0.12, 0.14, 0.18),
            .background = .init(0.25, 0.42, 0.65),
            .instances = &app.instances,
        }, f);
    }
};
