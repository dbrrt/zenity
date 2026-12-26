//! Metal and plastic from smooth to rough, under the sky of any hour.

const std = @import("std");
const zenity = @import("zenity");
const Viewer = @import("Viewer.zig");
const Vec3 = zenity.Vec3;

comptime {
    zenity.web.exportApp(App);
}

const columns = 7;

const App = struct {
    gpa: std.mem.Allocator,
    viewer: Viewer,
    sphere: zenity.Mesh,
    tile: zenity.Mesh,
    materials: [2 * columns]zenity.Material,
    instances: [2 * columns + 1]zenity.Instance,
    checks: zenity.Texture,
    floor: zenity.Material,
    hour: f32,
    haze: f32,
    sky: zenity.Environment,
    sun: @FieldType(zenity.Scene, "light"),

    pub fn init(app: *App, gpa: std.mem.Allocator, renderer: *zenity.web.Renderer) !void {
        app.gpa = gpa;
        app.viewer = try .init(gpa, renderer, .{ .goal = .{ .target = .init(0, 1.15, 0), .distance = 9, .yaw = -0.5, .pitch = 0.12 }, .min_distance = 2, .max_distance = 30 });
        app.sphere = try zenity.shapes.sphere(gpa, .{ .radius = 0.5, .segments = 64, .rings = 32 });
        app.tile = zenity.meshes.plane;
        // One tile of the floor is two by two checks.
        const vertices = try gpa.dupe(zenity.Vertex, app.tile.vertices);
        for (vertices) |*v| v.uv = .{ v.uv[0] * 20, v.uv[1] * 20 };
        app.tile.vertices = vertices;
        try renderer.addMesh(&app.sphere);
        try renderer.addMesh(&app.tile);

        const size = 64;
        const pixels = try gpa.alloc([4]u8, size * size);
        defer gpa.free(pixels);
        for (pixels, 0..) |*p, i| {
            const light = (i % size < size / 2) == (i / size < size / 2);
            p.* = if (light) .{ 205, 200, 194, 255 } else .{ 120, 114, 110, 255 };
        }
        app.checks = try (zenity.Texture{ .width = size, .height = size, .pixels = pixels }).withMipmaps(gpa);
        try renderer.addTexture(&app.checks);
        app.floor = .{ .shading = .physical, .roughness = 0.6, .color_texture = &app.checks };

        for (&app.materials, app.instances[0 .. 2 * columns], 0..) |*material, *instance, i| {
            const metal = i < columns;
            const at = @as(f32, @floatFromInt(i % columns)) / (columns - 1);
            material.* = .{ .shading = .physical, .metallic = if (metal) 1 else 0, .roughness = 0.03 + 0.8 * at };
            instance.* = .{
                .mesh = &app.sphere,
                .material = material,
                .color = if (metal) .init(1, 0.77, 0.34) else .init(0.7, 0.03, 0.05),
                .transform = .{ .translation = .init((at - 0.5) * 7.2, if (metal) 1.75 else 0.5, if (metal) -0.4 else 0.4) },
            };
        }
        app.instances[2 * columns] = .{ .mesh = &app.tile, .material = &app.floor, .transform = .{ .scale = .init(40, 1, 40) } };

        app.hour = 16.5;
        app.haze = 1.5;
        app.sky = try app.makeSky();
        try renderer.addEnvironment(&app.sky);
    }

    fn makeSky(app: *App) !zenity.Environment {
        const o: zenity.sky.Options = .{ .to_sun = zenity.sky.sunDirection(app.hour, 200, 47), .haze = app.haze, .size = 128 };
        app.sun = zenity.sky.sunlight(o);
        app.sun.?.shadow = .{ .size = 16 };
        return zenity.sky.environment(app.gpa, o);
    }

    pub fn frame(app: *App, renderer: *zenity.web.Renderer, f: zenity.web.Frame) !void {
        const seconds = try app.viewer.begin(f, "Materials");
        const ui = &app.viewer.ui;
        const hour_changed = try ui.slider("Hour", &app.hour, 5, 19);
        const haze_changed = try ui.slider("Haze", &app.haze, 0, 10);
        if (hour_changed or haze_changed) {
            const sky = try app.makeSky();
            try renderer.removeEnvironment(&app.sky);
            app.sky.deinit(app.gpa);
            app.sky = sky;
            try renderer.addEnvironment(&app.sky);
        }
        const camera = try app.viewer.end(f, seconds);
        try renderer.render(.{
            .camera = camera,
            .light = app.sun,
            .shadow_map_size = 2048,
            .surroundings = .{ .map = &app.sky },
            .finish = .{ .exposure = 0.85 },
            .antialias = true,
            .overlay = ui.rects.items,
            .instances = &app.instances,
        }, f);
    }
};
