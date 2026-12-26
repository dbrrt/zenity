//! A night scene: spot lights with shadows, a swarm of small lights, and bloom.

const std = @import("std");
const zenity = @import("zenity");
const Viewer = @import("Viewer.zig");
const Vec3 = zenity.Vec3;

comptime {
    zenity.web.exportApp(App);
}

const max_flies = 400;
const pillars = 14;
const spots = [_]Vec3{ .init(1, 0.75, 0.45), .init(0.15, 0.8, 1), .init(1, 0.15, 0.6) };
const night: Vec3 = .init(0.004, 0.006, 0.016);

const stone: zenity.Material = .{ .shading = .physical, .roughness = 0.55 };
const wet: zenity.Material = .{ .shading = .physical, .roughness = 0.35 };
const black: zenity.Material = .{ .shading = .physical, .roughness = 0.15 };
const glowing: zenity.Material = .{ .shading = .unlit };

/// A light that wanders around a place of its own.
const Fly = struct { home: Vec3, pace: f32, phase: f32, color: Vec3 };

const App = struct {
    viewer: Viewer,
    cube: zenity.Mesh,
    ground: zenity.Mesh,
    sphere: zenity.Mesh,
    dot: zenity.Mesh,
    ring: zenity.Mesh,
    flies: [max_flies]Fly,
    still: [pillars + 2]zenity.Instance,
    clock: f32,
    swarm: f32,
    bloom: f32,
    beams: bool,

    pub fn init(app: *App, gpa: std.mem.Allocator, renderer: *zenity.web.Renderer) !void {
        app.viewer = try .init(gpa, renderer, .{ .goal = .{ .target = .init(0, 0.9, 0), .distance = 11, .yaw = 0.3, .pitch = 0.32 }, .min_distance = 3, .max_distance = 30 });
        app.cube = zenity.meshes.cube;
        app.ground = zenity.meshes.plane;
        app.sphere = try zenity.shapes.sphere(gpa, .{ .radius = 1, .segments = 64, .rings = 32 });
        app.dot = try zenity.shapes.sphere(gpa, .{ .radius = 0.035, .segments = 8, .rings = 6 });
        app.ring = try zenity.shapes.torus(gpa, .{ .radius = 1.5, .tube_radius = 0.05, .segments = 96 });
        for ([_]*const zenity.Mesh{ &app.cube, &app.ground, &app.sphere, &app.dot, &app.ring }) |mesh| try renderer.addMesh(mesh);
        app.clock = 0;
        app.swarm = 150;
        app.bloom = 0.15;
        app.beams = true;

        var prng: std.Random.DefaultPrng = .init(3);
        const random = prng.random();
        for (&app.flies) |*fly| {
            const distance = 2 + 9 * @sqrt(random.float(f32));
            const angle = std.math.tau * random.float(f32);
            const warm = random.float(f32);
            fly.* = .{
                .home = .init(distance * @cos(angle), 0.25 + 1.2 * random.float(f32), distance * @sin(angle)),
                .pace = 0.3 + 0.7 * random.float(f32),
                .phase = std.math.tau * random.float(f32),
                .color = Vec3.init(1, 0.45, 0.1).lerp(.init(0.2, 0.7, 1), if (warm < 0.7) 0 else 1),
            };
        }
        for (app.still[0..pillars], 0..) |*instance, i| {
            const angle = std.math.tau * @as(f32, @floatFromInt(i)) / pillars;
            const distance: f32 = if (i % 2 == 0) 3.6 else 5.4;
            const height = 0.7 + 1.3 * random.float(f32);
            instance.* = .{ .mesh = &app.cube, .material = &stone, .color = .init(0.6, 0.58, 0.55), .transform = .{
                .translation = .init(distance * @cos(angle), height / 2, distance * @sin(angle)),
                .rotation = .fromAxisAngle(.init(0, 1, 0), random.float(f32) * 3),
                .scale = .init(0.7, height, 0.7),
            } };
        }
        app.still[pillars] = .{ .mesh = &app.sphere, .material = &black, .color = .splat(0.02), .transform = .{ .translation = .init(0, 1, 0) } };
        app.still[pillars + 1] = .{ .mesh = &app.ground, .material = &wet, .color = .splat(0.22), .transform = .{ .scale = .init(60, 1, 60) } };
    }

    pub fn frame(app: *App, renderer: *zenity.web.Renderer, f: zenity.web.Frame) !void {
        const seconds = try app.viewer.begin(f, "Lights");
        const ui = &app.viewer.ui;
        _ = try ui.slider("Small lights", &app.swarm, 0, max_flies);
        _ = try ui.slider("Bloom", &app.bloom, 0, 0.5);
        _ = try ui.checkbox("Beams in the mist", &app.beams);
        const camera = try app.viewer.end(f, seconds);
        app.clock += seconds;
        const t = app.clock;

        var lights: [spots.len + max_flies]zenity.PointLight = undefined;
        var instances: [app.still.len + 1 + max_flies]zenity.Instance = undefined;
        instances[0..app.still.len].* = app.still;
        instances[app.still.len] = .{ .mesh = &app.ring, .material = &glowing, .color = .init(0.5, 3, 4), .transform = .{
            .translation = .init(0, 1, 0),
            .rotation = .fromAxisAngle(.init(@sin(t * 0.3), 0.3, @cos(t * 0.3)), t * 0.5),
        } };
        for (lights[0..spots.len], spots, 0..) |*light, color, i| {
            const angle = t * 0.25 + std.math.tau * @as(f32, @floatFromInt(i)) / spots.len;
            const position: Vec3 = .init(6.5 * @cos(angle), 6, 6.5 * @sin(angle));
            light.* = .{ .position = position, .color = color.scale(55), .range = 25, .glow = if (app.beams) 1 else 0, .cone = .{
                .direction = Vec3.init(0, 0.3, 0).sub(position),
                .inner_angle = 0.2,
                .outer_angle = 0.42,
                .casts_shadow = true,
            } };
        }
        const count: usize = @intFromFloat(app.swarm);
        for (app.flies[0..count], lights[spots.len..][0..count], instances[app.still.len + 1 ..][0..count]) |fly, *light, *instance| {
            const s = t * fly.pace + fly.phase;
            const position = fly.home.add(.init(0.6 * @sin(s), 0.15 * @sin(2.3 * s), 0.6 * @cos(1.3 * s)));
            light.* = .{ .position = position, .color = fly.color.scale(0.35), .range = 1.8 };
            instance.* = .{ .mesh = &app.dot, .material = &glowing, .color = fly.color.scale(6), .transform = .{ .translation = position } };
        }
        try renderer.render(.{
            .camera = camera,
            .point_lights = lights[0 .. spots.len + count],
            .ambient = .init(0.012, 0.015, 0.03),
            .background = night,
            .fog = .{ .color = night, .density = 0.035 },
            .finish = .{ .bloom = app.bloom },
            .antialias = true,
            .overlay = ui.rects.items,
            .instances = instances[0 .. app.still.len + 1 + count],
        }, f);
    }
};
