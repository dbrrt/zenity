//! A ball knocks over a tower of blocks. Draws the moment to a file: zig build tower -- tower.png

const std = @import("std");
const zenity = @import("zenity");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const path = if (args.len > 1) args[1] else "tower.png";

    // The world of solid things. Units are metres, kilograms and seconds.
    var world: zenity.physics.World = .init(gpa);
    defer world.deinit();
    _ = try world.add(.{ .kind = .fixed, .shape = .{ .box = .init(20, 0.5, 20) }, .position = .init(0, -0.5, 0) }, .{});

    const levels = 10;
    var blocks: [levels * 3]zenity.physics.Id = undefined;
    for (&blocks, 0..) |*id, i| {
        // Three blocks side by side, turned on every other level.
        const level: f32 = @floatFromInt(i / 3);
        const along = (@as(f32, @floatFromInt(i % 3)) - 1) * 0.51;
        const turned = i / 3 % 2 == 1;
        id.* = try world.add(.{
            .shape = .{ .box = .init(0.75, 0.15, 0.25) },
            .position = if (turned) .init(along, 0.15 + 0.3 * level, 0) else .init(0, 0.15 + 0.3 * level, along),
            .rotation = .fromAxisAngle(.init(0, 1, 0), if (turned) std.math.pi / 2.0 else 0),
        }, .{ .density = 600 });
    }
    const ball = try world.add(.{ .shape = .{ .sphere = .{ .radius = 0.4 } }, .position = .init(-6, 2, 0.3), .velocity = .init(14, 2, 0) }, .{ .density = 3000 });
    for (0..42) |_| try world.step(1.0 / 60.0);

    // What to draw. Shapes for physics use half sizes; the cube has sides of 1.
    const cube = zenity.meshes.cube;
    const ground = zenity.meshes.plane;
    const sphere = try zenity.shapes.sphere(gpa, .{ .radius = 0.4 });
    defer sphere.deinit(gpa);
    const wood: zenity.Material = .{ .shading = .physical, .roughness = 0.7 };
    const steel: zenity.Material = .{ .shading = .physical, .metallic = 0.6, .roughness = 0.35 };

    var instances: [blocks.len + 2]zenity.Instance = undefined;
    for (instances[0..blocks.len], blocks, 0..) |*instance, id, i| {
        var transform = world.get(id).?.transform();
        transform.scale = .init(1.5, 0.3, 0.5);
        const shade = 0.8 + 0.2 * @as(f32, @floatFromInt(i % 3));
        instance.* = .{ .mesh = &cube, .material = &wood, .color = zenity.Vec3.init(0.7, 0.42, 0.2).scale(shade), .transform = transform };
    }
    instances[blocks.len] = .{ .mesh = &sphere, .material = &steel, .color = .init(0.5, 0.55, 0.6), .transform = world.get(ball).?.transform() };
    instances[blocks.len + 1] = .{ .mesh = &ground, .color = .init(0.32, 0.36, 0.34), .transform = .{ .scale = .init(40, 1, 40) } };

    var picture: zenity.Framebuffer = try .init(gpa, 1200, 675);
    defer picture.deinit(gpa);
    try zenity.renderOn(gpa, &picture, .{
        .camera = .{ .position = .init(4, 3.6, 8), .target = .init(0.8, 1.3, 0), .fov_y = 0.7 },
        .light = .{ .direction = .init(-0.4, -1, -0.5), .color = .init(1.7, 1.55, 1.35), .shadow = .{ .size = 16 } },
        .shadow_map_size = 2048,
        .ambient = .init(0.3, 0.36, 0.45),
        .ambient_ground = .init(0.14, 0.13, 0.11),
        .background = .init(0.45, 0.6, 0.78),
        .fog = .{ .color = .init(0.45, 0.6, 0.78), .density = 0.03 },
        .finish = .{},
        .antialias = true,
        .instances = &instances,
    }, std.Thread.getCpuCount() catch 1);
    try zenity.png.save(gpa, init.io, .cwd(), path, picture);
}
