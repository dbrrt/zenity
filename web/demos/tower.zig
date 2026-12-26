//! A tower of wooden blocks to knock over with steel balls.

const std = @import("std");
const zenity = @import("zenity");
const Viewer = @import("Viewer.zig");
const Vec3 = zenity.Vec3;
const Id = zenity.physics.Id;

comptime {
    zenity.web.exportApp(App);
}

const block_count = 14 * 3;
const max_balls = 12;
const radius = 0.4;
const step = 1.0 / 60.0;
const sky: Vec3 = .init(0.45, 0.6, 0.78);
const wood: zenity.Material = .{ .shading = .physical, .roughness = 0.7 };
const steel: zenity.Material = .{ .shading = .physical, .metallic = 0.6, .roughness = 0.35 };

const App = struct {
    gpa: std.mem.Allocator,
    viewer: Viewer,
    world: zenity.physics.World,
    blocks: [block_count]Id,
    /// The oldest makes room for the next.
    balls: [max_balls]?Id,
    next_ball: usize,
    speed: f32,
    /// Seconds that physics has yet to catch up with.
    behind: f32,
    cube: zenity.Mesh,
    ground: zenity.Mesh,
    sphere: zenity.Mesh,

    pub fn init(app: *App, gpa: std.mem.Allocator, renderer: *zenity.web.Renderer) !void {
        app.gpa = gpa;
        app.viewer = try .init(gpa, renderer, .{ .goal = .{ .target = .init(0, 1.7, 0), .distance = 10, .yaw = 0.5, .pitch = 0.2 }, .min_distance = 3, .max_distance = 30 });
        app.speed = 16;
        app.cube = zenity.meshes.cube;
        app.ground = zenity.meshes.plane;
        app.sphere = try zenity.shapes.sphere(gpa, .{ .radius = radius });
        for ([_]*const zenity.Mesh{ &app.cube, &app.ground, &app.sphere }) |mesh| try renderer.addMesh(mesh);
        app.world = .init(gpa);
        try app.build();
    }

    fn build(app: *App) !void {
        app.world.deinit();
        app.world = .init(app.gpa);
        app.balls = @splat(null);
        app.next_ball = 0;
        app.behind = 0;
        _ = try app.world.add(.{ .kind = .fixed, .shape = .{ .box = .init(20, 0.5, 20) }, .position = .init(0, -0.5, 0) }, .{});
        for (&app.blocks, 0..) |*id, i| {
            // Three blocks side by side, turned on every other level.
            const height = 0.15 + 0.3 * @as(f32, @floatFromInt(i / 3));
            const along = (@as(f32, @floatFromInt(i % 3)) - 1) * 0.51;
            const turned = i / 3 % 2 == 1;
            id.* = try app.world.add(.{
                .shape = .{ .box = .init(0.75, 0.15, 0.25) },
                .position = if (turned) .init(along, height, 0) else .init(0, height, along),
                .rotation = .fromAxisAngle(.init(0, 1, 0), if (turned) std.math.pi / 2.0 else 0),
            }, .{ .density = 600 });
        }
    }

    fn throw(app: *App, from: Vec3, direction: Vec3) !void {
        const slot = &app.balls[app.next_ball];
        app.next_ball = (app.next_ball + 1) % max_balls;
        if (slot.*) |old| app.world.remove(old);
        slot.* = null;
        // A little upwards, to make up for the fall on the way.
        const velocity = direction.scale(app.speed).add(.init(0, 2, 0));
        slot.* = try app.world.add(.{ .shape = .{ .sphere = .{ .radius = radius } }, .position = from, .velocity = velocity }, .{ .density = 3000 });
    }

    pub fn frame(app: *App, renderer: *zenity.web.Renderer, f: zenity.web.Frame) !void {
        const seconds = try app.viewer.begin(f, "Tower");
        const ui = &app.viewer.ui;
        _ = try ui.slider("Ball speed", &app.speed, 5, 30);
        const wanted = try ui.button("Throw a ball");
        if (try ui.button("Build it again")) try app.build();
        const camera = try app.viewer.end(f, seconds);

        if (app.viewer.tapped(f)) |at| {
            const direction = camera.ray(at[0], at[1], f.width, f.height).direction;
            try app.throw(camera.position.add(direction), direction);
        } else if (wanted) {
            const direction = Vec3.init(0, 2.2, 0).sub(camera.position).normalize();
            try app.throw(camera.position.add(direction), direction);
        }

        app.behind += seconds;
        while (app.behind >= step) : (app.behind -= step) try app.world.step(step);

        var instances: [block_count + max_balls + 1]zenity.Instance = undefined;
        for (instances[0..block_count], app.blocks, 0..) |*instance, id, i| {
            var transform = app.world.get(id).?.transform();
            transform.scale = .init(1.5, 0.3, 0.5);
            const shade = 0.8 + 0.2 * @as(f32, @floatFromInt(i % 3));
            instance.* = .{ .mesh = &app.cube, .material = &wood, .color = Vec3.init(0.7, 0.42, 0.2).scale(shade), .transform = transform };
        }
        var count: usize = block_count;
        for (app.balls) |ball| if (ball) |id| {
            instances[count] = .{ .mesh = &app.sphere, .material = &steel, .color = .init(0.5, 0.55, 0.6), .transform = app.world.get(id).?.transform() };
            count += 1;
        };
        instances[count] = .{ .mesh = &app.ground, .color = .init(0.2, 0.24, 0.2), .transform = .{ .scale = .init(40, 1, 40) } };
        count += 1;

        try renderer.render(.{
            .camera = camera,
            .light = .{ .direction = .init(-0.8, -1, -0.15), .color = .init(1.15, 1.05, 0.9), .shadow = .{ .size = 16 } },
            .shadow_map_size = 2048,
            .ambient = .init(0.3, 0.36, 0.45),
            .ambient_ground = .init(0.14, 0.13, 0.11),
            .background = sky,
            .fog = .{ .color = sky, .density = 0.03 },
            .finish = .{},
            .antialias = true,
            .overlay = ui.rects.items,
            .instances = instances[0..count],
        }, f);
    }
};
