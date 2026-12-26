//! Renders a lit scene of cubes to a PNG file.

const std = @import("std");
const zenity = @import("zenity");

const usage =
    \\Usage: zenity-demo [--size WxH] <output.png>
    \\
    \\Renders a lit scene of cubes. The default size is 1280x720.
    \\
;

const Options = struct { width: u32 = 1280, height: u32 = 720, path: []const u8 };

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const options = parse(args[1..]) orelse fatal("{s}", .{usage});

    var fb = zenity.Framebuffer.init(init.gpa, options.width, options.height) catch |err|
        fatal("error: cannot create a {d}x{d} image: {t}\n", .{ options.width, options.height, err });
    defer fb.deinit(init.gpa);
    try zenity.renderOn(init.gpa, &fb, scene(), std.Thread.getCpuCount() catch 1);
    zenity.png.save(init.gpa, init.io, .cwd(), options.path, fb) catch |err|
        fatal("error: cannot save '{s}': {t}\n", .{ options.path, err });
}

fn parse(args: []const []const u8) ?Options {
    var rest = args;
    var options: Options = .{ .path = undefined };
    if (rest.len == 3 and std.mem.eql(u8, rest[0], "--size")) {
        const x = std.mem.indexOfScalar(u8, rest[1], 'x') orelse return null;
        options.width = std.fmt.parseInt(u32, rest[1][0..x], 10) catch return null;
        options.height = std.fmt.parseInt(u32, rest[1][x + 1 ..], 10) catch return null;
        rest = rest[2..];
    }
    if (rest.len != 1 or rest[0].len == 0 or rest[0][0] == '-') return null;
    options.path = rest[0];
    return options;
}

fn fatal(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print(format, args);
    std.process.exit(1);
}

fn scene() zenity.Scene {
    const static = struct {
        const cube = zenity.meshes.cube;
        const plane = zenity.meshes.plane;
        var instances: [4]zenity.Instance = undefined;
    };
    const up: zenity.Vec3 = .init(0, 1, 0);
    static.instances = .{
        .{
            .mesh = &static.plane,
            .color = .init(0.35, 0.37, 0.4),
            .transform = .{ .scale = .init(12, 1, 12) },
        },
        .{
            .mesh = &static.cube,
            .color = .init(0.8, 0.12, 0.08),
            .transform = .{ .translation = .init(-1.7, 0.5, 0.3), .rotation = .fromAxisAngle(up, 0.5) },
        },
        .{
            .mesh = &static.cube,
            .color = .init(0.1, 0.45, 0.15),
            .transform = .{
                .translation = .init(0.1, 1, -0.8),
                .rotation = .fromAxisAngle(up, -0.35),
                .scale = .init(1, 2, 1),
            },
        },
        .{
            .mesh = &static.cube,
            .color = .init(0.08, 0.2, 0.75),
            .transform = .{
                .translation = .init(1.8, 0.87, 0.5),
                // Balanced on a corner.
                .rotation = .fromAxisAngle(.init(1, 0, -1), std.math.acos(@as(f32, 1.0) / @sqrt(3.0))),
            },
        },
    };
    return .{
        .camera = .{ .position = .init(2.2, 2.6, 5), .target = .init(0, 0.6, 0), .fov_y = std.math.degreesToRadians(45) },
        .light = .{ .direction = .init(-0.5, -1, -0.7), .color = .init(0.95, 0.9, 0.8) },
        .ambient = .init(0.12, 0.14, 0.18),
        .background = .init(0.25, 0.42, 0.65),
        .instances = &static.instances,
    };
}
