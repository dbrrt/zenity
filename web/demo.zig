//! Browser demo: a field of turning cubes.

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

    pub fn init(app: *App, _: std.mem.Allocator, renderer: *zenity.web.Renderer) !void {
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
        const t: f32 = @floatCast(f.time);
        for (app.instances[0 .. side * side]) |*instance| {
            const p = &instance.transform.translation;
            const wave = @sin(t * 1.5 + 0.3 * @sqrt(p.x * p.x + p.z * p.z));
            p.y = 1.6 + wave;
            instance.transform.rotation = .fromAxisAngle(.init(1, 2, 0.5), t * 0.5 + wave);
        }
        try renderer.render(.{
            .camera = .{ .position = .init(@sin(t * 0.1) * 26, 14, @cos(t * 0.1) * 26), .fov_y = 0.8, .far = 200 },
            .light = .{ .direction = .init(-0.5, -1, -0.7), .color = .init(0.95, 0.9, 0.8) },
            .ambient = .init(0.12, 0.14, 0.18),
            .background = .init(0.25, 0.42, 0.65),
            .instances = &app.instances,
        }, f);
    }
};
