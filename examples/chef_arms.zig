//! Textured, articulated chef arms prepping at a cutting board.
//! Draws the scene to a file: zig build chef-arms -- chef_arms.png

const std = @import("std");
const zenity = @import("zenity");
const ChefArms = @import("ChefArms.zig");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const path = if (args.len > 1) args[1] else "chef_arms.png";

    const arms_root: zenity.Transform = .{ .translation = .init(0, 1.18, 0.25) };
    var arms = try ChefArms.init(gpa, .{
        .sleeve = .rolled,
        .skin_tone = ChefArms.SkinTone.medium.color(),
        .texture_size = 256,
    });
    defer arms.deinit(gpa);

    arms.reach(.left, .{
        .wrist = .init(-0.14, -0.22, -0.34),
        .hand_rotation = zenity.Quat.fromEuler(.init(-0.22, -0.20, 0.28)),
        .hand = .cup,
    });
    arms.reach(.right, .{
        .wrist = .init(0.14, -0.20, -0.34),
        .hand_rotation = zenity.Quat.fromEuler(.init(-0.18, 0.12, -1.30)),
        .hand = .knife,
    });
    arms.update();

    const cube = zenity.meshes.cube;
    const counter = zenity.meshes.plane;
    const tomato = try zenity.shapes.sphere(gpa, .{ .radius = 0.036, .segments = 32, .rings = 16 });
    defer tomato.deinit(gpa);

    const wood: zenity.Material = .{ .shading = .physical, .roughness = 0.65 };
    const steel: zenity.Material = .{ .shading = .physical, .metallic = 0.92, .roughness = 0.22 };
    const handle_mat: zenity.Material = .{ .shading = .physical, .roughness = 0.45 };
    const slate: zenity.Material = .{ .shading = .physical, .roughness = 0.80 };
    const skin_mat: zenity.Material = .{ .shading = .physical, .roughness = 0.35 };

    const grip = arms.gripTransform(.right, arms_root);
    const grip_mat = grip.matrix();
    const handle_pos = grip_mat.transformPoint(.init(0, 0, -0.02));
    const blade_pos = grip_mat.transformPoint(.init(0.012, 0, -0.15));

    var instances: std.ArrayList(zenity.Instance) = .empty;
    defer instances.deinit(gpa);
    try arms.collect(gpa, arms_root, &instances);
    try instances.appendSlice(gpa, &.{
        // Countertop and wooden cutting board.
        .{ .mesh = &counter, .material = &slate, .color = .init(0.14, 0.15, 0.17), .transform = .{ .translation = .init(0, 0.88, -0.25), .scale = .init(3.0, 1, 2.0) } },
        .{ .mesh = &cube, .material = &wood, .color = .init(0.56, 0.36, 0.20), .transform = .{ .translation = .init(-0.02, 0.895, -0.20), .scale = .init(0.46, 0.03, 0.32) } },
        // Ingredient under the left hand.
        .{ .mesh = &tomato, .material = &skin_mat, .color = .init(0.75, 0.12, 0.08), .transform = .{ .translation = .init(-0.09, 0.942, -0.19), .scale = .init(1.05, 0.85, 1.05) } },
        // Chef's knife held in the right palm grip socket.
        .{ .mesh = &cube, .material = &handle_mat, .color = .init(0.08, 0.07, 0.07), .transform = .{ .translation = handle_pos, .rotation = grip.rotation, .scale = .init(0.022, 0.018, 0.12) } },
        .{ .mesh = &cube, .material = &steel, .color = .init(0.82, 0.84, 0.86), .transform = .{ .translation = blade_pos, .rotation = grip.rotation, .scale = .init(0.042, 0.003, 0.17) } },
    });

    var picture: zenity.Framebuffer = try .init(gpa, 1200, 675);
    defer picture.deinit(gpa);
    try zenity.renderOn(gpa, &picture, .{
        .camera = .{ .position = .init(0, 1.44, 0.22), .target = .init(0, 0.93, -0.20), .fov_y = 0.72 },
        .light = .{ .direction = .init(-0.45, -1, -0.55), .color = .init(1.6, 1.5, 1.38), .shadow = .{ .size = 1.8 } },
        .shadow_map_size = 2048,
        .ambient = .init(0.32, 0.34, 0.38),
        .ambient_ground = .init(0.14, 0.12, 0.10),
        .background = .init(0.18, 0.20, 0.23),
        .finish = .{},
        .antialias = true,
        .instances = instances.items,
    }, std.Thread.getCpuCount() catch 1);
    try zenity.png.save(gpa, init.io, .cwd(), path, picture);
}

test {
    _ = ChefArms;
}
