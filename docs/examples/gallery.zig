//! Scenes for the path tracer. Everything in them is made by code; there are no files to load.
//! Draws one of them to a file: zig build gallery -Doptimize=ReleaseFast -- still_life out.png 256

const std = @import("std");
const zenity = @import("zenity");
const Allocator = std.mem.Allocator;
const Vec3 = zenity.Vec3;
const Material = zenity.Material;
const Mesh = zenity.Mesh;

const Picture = struct { scene: zenity.Scene, options: zenity.trace.Options = .{} };
const names = .{ "still_life", "room", "neon", "sunlight", "stones" };

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len < 3) return error.NameAndFileExpected;
    var set: Set = .{ .a = a, .prng = .init(7) };
    const picture = inline for (names) |name| {
        if (std.mem.eql(u8, name, args[1])) break try @field(@This(), name)(&set);
    } else return error.NoSuchPicture;
    var options = picture.options;
    options.samples = if (args.len > 3) try std.fmt.parseInt(u32, args[3], 10) else 256;
    options.threads = threads();
    options.denoise = true;
    const width = if (args.len > 4) try std.fmt.parseInt(u32, args[4], 10) else 1200;
    var fb: zenity.Framebuffer = try .init(a, width, width * 5 / 8);
    var scene = picture.scene;
    scene.instances = set.instances.items;
    try zenity.trace.render(a, &fb, scene, options);
    try zenity.png.save(a, init.io, .cwd(), args[2], fb);
}

fn threads() usize {
    return std.Thread.getCpuCount() catch 1;
}

/// What is in a scene, and helpers to add to it.
const Set = struct {
    a: Allocator,
    prng: std.Random.DefaultPrng,
    instances: std.ArrayList(zenity.Instance) = .empty,
    sphere: ?*const Mesh = null,

    fn add(s: *Set, mesh: Mesh, material: Material, color: Vec3, transform: zenity.Transform) !void {
        const kept = try s.a.create(Mesh);
        kept.* = mesh;
        try s.place(kept, material, color, transform);
    }

    fn place(s: *Set, mesh: *const Mesh, material: Material, color: Vec3, transform: zenity.Transform) !void {
        const m = try s.a.create(Material);
        m.* = material;
        try s.instances.append(s.a, .{ .mesh = mesh, .material = m, .color = color, .transform = transform });
    }

    fn ball(s: *Set, material: Material, color: Vec3, at: Vec3, radius: f32) !void {
        // All share one, as traced pictures take a tree of boxes for each mesh.
        if (s.sphere == null) {
            const mesh = try s.a.create(Mesh);
            mesh.* = try zenity.shapes.sphere(s.a, .{ .radius = 1, .segments = 128, .rings = 64 });
            s.sphere = mesh;
        }
        try s.place(s.sphere.?, material, color, .{ .translation = at, .scale = .splat(radius) });
    }

    /// A box with round edges.
    fn block(s: *Set, material: Material, color: Vec3, transform: zenity.Transform, half: Vec3, edge: f32) !void {
        const sphere = try zenity.shapes.sphere(s.a, .{ .radius = 1, .segments = 48, .rings = 24 });
        const vertices = try s.a.dupe(zenity.Vertex, sphere.vertices);
        for (vertices) |*v| {
            const n = v.normal;
            const corner: Vec3 = .init(std.math.copysign(half.x - edge, n.x), std.math.copysign(half.y - edge, n.y), std.math.copysign(half.z - edge, n.z));
            v.position = corner.add(n.scale(edge));
        }
        try s.add(.{ .vertices = vertices, .triangles = sphere.triangles }, material, color, transform);
    }

    /// A rectangle that faces `towards`.
    fn sheet(s: *Set, material: Material, color: Vec3, center: Vec3, towards: Vec3, size: [2]f32) !void {
        const up: Vec3 = if (@abs(towards.normalize().y) > 0.9) .init(0, 0, -1) else .init(0, 1, 0);
        try s.add(zenity.meshes.quad, material, color, .{ .translation = center, .rotation = .lookRotation(towards.negate(), up), .scale = .init(size[0], size[1], 1) });
    }

    /// Turns a smooth line through `points` about the Y axis. See `shapes.lathe`.
    fn turned(s: *Set, points: []const [2]f32) !Mesh {
        var line: std.ArrayList([2]f32) = .empty;
        const steps = 10;
        for (0..points.len - 1) |i| {
            const p = [4][2]f32{ points[i -| 1], points[i], points[i + 1], points[@min(i + 2, points.len - 1)] };
            for (0..steps) |k| {
                const t = @as(f32, @floatFromInt(k)) / steps;
                var at: [2]f32 = undefined;
                for (&at, p[0], p[1], p[2], p[3]) |*o, w, x, y, z| {
                    o.* = 0.5 * (2 * x + (y - w) * t + (2 * w - 5 * x + 4 * y - z) * t * t + (3 * x - w - 3 * y + z) * t * t * t);
                }
                at[0] = @max(0, at[0]);
                if (k == 0 or !std.meta.eql(at, line.items[line.items.len - 1])) try line.append(s.a, at);
            }
        }
        try line.append(s.a, points[points.len - 1]);
        return zenity.shapes.lathe(s.a, line.items, .{ .segments = 128 });
    }

    /// An image from `paintAt(u, v)`, which returns red, green and blue.
    fn paint(s: *Set, size: u32, encoding: zenity.Texture.Encoding, comptime paintAt: fn (u: f32, v: f32) Vec3) !*zenity.Texture {
        const pixels = try s.a.alloc([4]u8, size * size);
        zenity.parallel.fill(threads(), [4]u8, pixels, struct {
            size: u32,
            srgb: bool,

            pub fn at(c: @This(), i: usize) [4]u8 {
                const n: f32 = @floatFromInt(c.size);
                const color = paintAt((@as(f32, @floatFromInt(i % c.size)) + 0.5) / n, (@as(f32, @floatFromInt(i / c.size)) + 0.5) / n);
                if (c.srgb) return zenity.Framebuffer.encode(color);
                var p: [4]u8 = @splat(255);
                for (p[0..3], color.toArray()) |*o, v| o.* = @intFromFloat(std.math.clamp(v, 0, 1) * 255 + 0.5);
                return p;
            }
        }{ .size = size, .srgb = encoding == .srgb });
        const out = try s.a.create(zenity.Texture);
        out.* = .{ .width = size, .height = size, .pixels = pixels, .encoding = encoding };
        return out;
    }

    fn between(s: *Set, low: f32, high: f32) f32 {
        return low + s.prng.random().float(f32) * (high - low);
    }
};

const noise = zenity.noise;

/// Boards along U, eight of them side by side.
fn boards(u: f32, v: f32) struct { board: f32, grain: f32, gap: f32 } {
    const board = @floor(v * 8);
    const across = v * 8 - board;
    const p: Vec3 = .init(u * 3 + board * 7.3, v * 40, board * 3.1);
    const bend = noise.layered(.init(p.x * 1.2, p.y * 0.12, p.z), .{ .count = 3 });
    const rings = 0.5 + 0.5 * @sin((v * 60 + bend * 9 + board) * 2.2);
    const fibres = 0.5 + 0.5 * noise.layered(.init(p.x * 6, p.y * 14, p.z), .{ .count = 4 });
    const edge = @min(across, 1 - across);
    return .{
        .board = 0.5 + 0.5 * noise.smooth(.init(board * 0.77 + 0.4, 0.3, 0.6), 3),
        .grain = 0.55 * rings + 0.45 * fibres,
        .gap = std.math.clamp(edge * 60, 0, 1),
    };
}

fn oak(u: f32, v: f32) Vec3 {
    const b = boards(u, v);
    const c = Vec3.init(0.24, 0.115, 0.045).lerp(.init(0.42, 0.235, 0.11), b.grain);
    return c.scale((0.75 + 0.5 * b.board) * (0.15 + 0.85 * b.gap));
}

fn oakShine(u: f32, v: f32) Vec3 {
    const b = boards(u, v);
    return .init(0, 0.62 - 0.3 * b.grain + 0.3 * (1 - b.gap), 0);
}

/// Dimples, as a normal map.
fn peel(u: f32, v: f32) Vec3 {
    const at = struct {
        fn at(x: f32, y: f32) f32 {
            const down = y * std.math.pi;
            const round = x * std.math.tau;
            const p: Vec3 = .init(@cos(round) * @sin(down), @cos(down), @sin(round) * @sin(down));
            return @min(0.5, noise.cells(p.scale(22), 1).nearest) + 0.4 * noise.smooth(p.scale(3), 2);
        }
    }.at;
    const e = 1.0 / 1024.0;
    const dx = (at(u + e, v) - at(u - e, v)) * 2.2;
    const dy = (at(u, v + e) - at(u, v - e)) * 1.1;
    const n = Vec3.init(-dx, dy, 1).normalize();
    return n.scale(0.5).add(.splat(0.5));
}

fn plaster(u: f32, v: f32) Vec3 {
    const n = noise.layered(.init(u * 5, v * 5, 0), .{ .count = 7 });
    return Vec3.init(0.34, 0.33, 0.31).scale(1 + 0.22 * n);
}

const glass: Material = .{ .shading = .physical, .transmission = 1, .roughness = 0 };
const brass: Material = .{ .shading = .physical, .metallic = 1, .roughness = 0.18 };
const glaze: Material = .{ .shading = .physical, .roughness = 0.12 };
const paper: Material = .{ .shading = .physical, .roughness = 0.9, .specular = 0.5 };

const tumbler = [_][2]f32{ .{ 0, 0.16 }, .{ 0.3, 0.17 }, .{ 0.4, 0.28 }, .{ 0.46, 0.8 }, .{ 0.5, 1.28 }, .{ 0.52, 1.31 }, .{ 0.54, 1.28 }, .{ 0.5, 0.7 }, .{ 0.44, 0.08 }, .{ 0.4, 0.01 }, .{ 0.2, 0 }, .{ 0, 0 } };
const vase = [_][2]f32{ .{ 0, 0.3 }, .{ 0.4, 0.5 }, .{ 0.5, 1.2 }, .{ 0.2, 1.9 }, .{ 0.24, 2.18 }, .{ 0.29, 2.22 }, .{ 0.32, 2.17 }, .{ 0.27, 1.95 }, .{ 0.36, 1.7 }, .{ 0.68, 1.15 }, .{ 0.66, 0.6 }, .{ 0.42, 0.08 }, .{ 0.38, 0 }, .{ 0, 0 } };
const candlestick = [_][2]f32{ .{ 0, 1.42 }, .{ 0.13, 1.42 }, .{ 0.17, 1.38 }, .{ 0.14, 1.3 }, .{ 0.07, 1.2 }, .{ 0.06, 0.95 }, .{ 0.14, 0.86 }, .{ 0.06, 0.78 }, .{ 0.08, 0.45 }, .{ 0.13, 0.3 }, .{ 0.38, 0.14 }, .{ 0.46, 0.05 }, .{ 0.45, 0 }, .{ 0, 0 } };

fn fruit(s: *Set, color: Vec3, at: Vec3, radius: f32, dimples: *zenity.Texture) !void {
    const sphere = try zenity.shapes.sphere(s.a, .{ .radius = 1, .segments = 128, .rings = 64 });
    const vertices = try s.a.dupe(zenity.Vertex, sphere.vertices);
    const seed = s.prng.random().int(u16);
    for (vertices) |*v| v.position = v.position.scale(1 + 0.035 * noise.smooth(v.position.scale(1.3), seed)).mul(.init(1, 0.95, 1));
    try s.add(.{ .vertices = vertices, .triangles = sphere.triangles }, .{ .shading = .physical, .roughness = 0.36, .normal_texture = dimples }, color, .{
        .translation = at,
        .scale = .splat(radius),
        .rotation = .fromEuler(.init(s.between(-0.5, 0.5), s.between(0, 6), s.between(-0.5, 0.5))),
    });
}

/// Fruit, glass, brass and glazed clay by a window.
fn still_life(s: *Set) !Picture {
    const table: Material = .{ .shading = .physical, .color_texture = try s.paint(2048, .srgb, oak), .metallic_roughness_texture = try s.paint(2048, .linear, oakShine) };
    try s.add(zenity.meshes.plane, table, .one, .{ .scale = .init(11, 1, 9), .translation = .init(0, 0, -0.6) });
    try s.sheet(.{ .color_texture = try s.paint(1024, .srgb, plaster) }, .one, .init(0, 4, -5.5), .init(0, 0, 1), .{ 24, 16 });

    try s.add(try s.turned(&vase), glaze, .init(0.13, 0.3, 0.33), .{ .translation = .init(-1.35, 0, -0.9) });
    // Twigs with cotton.
    for (0..7) |i| {
        const lean = (@as(f32, @floatFromInt(i)) - 3) * 0.16;
        var points: [12]Vec3 = undefined;
        for (&points, 0..) |*p, k| {
            const t = @as(f32, @floatFromInt(k)) / 11;
            p.* = .init(-1.35 + lean * t * t * 2.1 + 0.05 * @sin(t * 9 + lean * 20), 1 + t * (2.6 - @abs(lean)), -0.9 + s.between(-0.02, 0.02) + @sin(lean * 9) * 0.5 * t);
        }
        try s.add(try zenity.shapes.tube(s.a, &points, .{ .radius = 0.014, .segments = 8 }), paper, .init(0.16, 0.08, 0.04), .{});
        for ([_]usize{ 7, 9, 11 }) |k| {
            const at = points[k].add(.init(s.between(-0.07, 0.07), 0.03, s.between(-0.07, 0.07)));
            for (0..5) |_| try s.ball(paper, .init(0.78, 0.74, 0.68), at.add(.init(s.between(-0.05, 0.05), s.between(-0.04, 0.04), s.between(-0.05, 0.05))), s.between(0.055, 0.08));
        }
    }
    try s.add(try s.turned(&tumbler), glass, .init(0.97, 0.99, 0.98), .{ .translation = .init(1.25, 0, 0.75) });
    try s.add(try s.turned(&candlestick), brass, .init(0.93, 0.62, 0.26), .{ .translation = .init(1.75, 0.62, -0.9) });
    try s.add(try zenity.shapes.cylinder(s.a, .{ .top_radius = 0.085, .bottom_radius = 0.095, .height = 0.9, .segments = 48 }), .{ .shading = .physical, .roughness = 0.4 }, .init(0.8, 0.74, 0.6), .{ .translation = .init(1.75, 2.49, -0.9) });
    // Two books under it.
    for ([_]Vec3{ .init(0.28, 0.05, 0.045), .init(0.05, 0.09, 0.16) }, 0..) |color, i| {
        const y = 0.155 + 0.31 * @as(f32, @floatFromInt(i));
        const turn: zenity.Quat = .fromAxisAngle(.init(0, 1, 0), if (i == 0) 0.22 else -0.12);
        for ([_]f32{ -0.14, 0.14 }) |dy| try s.block(.{ .shading = .physical, .roughness = 0.6 }, color, .{ .translation = .init(1.75, y + dy, -0.9), .rotation = turn }, .init(1.1, 0.02, 0.76), 0.012);
        try s.block(paper, .init(0.72, 0.65, 0.5), .{ .translation = .init(1.75, y, -0.9), .rotation = turn }, .init(1.05, 0.125, 0.71), 0.01);
    }
    const dimples = try s.paint(1024, .linear, peel);
    try fruit(s, .init(0.88, 0.27, 0.015), .init(-0.35, 0.43, 0.55), 0.45, dimples);
    try fruit(s, .init(0.9, 0.31, 0.02), .init(0.42, 0.4, -0.15), 0.42, dimples);
    try fruit(s, .init(0.84, 0.23, 0.012), .init(-1.0, 0.4, 1.2), 0.42, dimples);
    try s.ball(.{ .shading = .physical, .metallic = 1, .roughness = 0.04 }, .init(0.9, 0.9, 0.92), .init(0.42, 0.2, 1.45), 0.2);

    // A window with four panes on the left, and a faint one on the right.
    for ([_]f32{ -1, 1 }) |x| for ([_]f32{ -1, 1 }) |y| {
        try s.sheet(.{ .emissive = Vec3.init(1, 0.93, 0.82).scale(17) }, .zero, .init(-5.6, 3.6 + y * 1.15, 1.6 + x * 0.95), .init(1, -0.32, -0.2), .{ 1.7, 2.1 });
    };
    try s.sheet(.{ .emissive = Vec3.init(0.6, 0.75, 1).scale(0.9) }, .zero, .init(7, 3, 3), .init(-1, -0.2, -0.4), .{ 4, 4 });
    return .{
        .scene = .{
            .camera = .{ .position = .init(0.35, 2.55, 8.2), .target = .init(0.12, 1.58, 0.2), .fov_y = 0.52 },
            .ambient = .init(0.02, 0.025, 0.035),
            .finish = .{ .exposure = 1.25, .tone_mapping = .filmic, .vignette = 0.25, .bloom = 0.02 },
        },
        .options = .{ .lens_radius = 0.075, .focus = 7.7, .bounces = 12 },
    };
}

/// A closed room with one lamp. All other light has bounced.
fn room(s: *Set) !Picture {
    const wall: Material = .{};
    const white: Vec3 = .splat(0.74);
    // It goes on behind the camera.
    try s.sheet(wall, white, .init(0, 0, 3), .init(0, 1, 0), .{ 8, 14 });
    try s.sheet(wall, white, .init(0, 5, 3), .init(0, -1, 0), .{ 8, 14 });
    try s.sheet(wall, white, .init(0, 2.5, 10), .init(0, 0, -1), .{ 8, 5 });
    try s.sheet(wall, white, .init(0, 2.5, -4), .init(0, 0, 1), .{ 8, 5 });
    try s.sheet(wall, .init(0.72, 0.12, 0.05), .init(-4, 2.5, 3), .init(1, 0, 0), .{ 14, 5 });
    try s.sheet(wall, .init(0.04, 0.3, 0.4), .init(4, 2.5, 3), .init(-1, 0, 0), .{ 14, 5 });
    try s.sheet(.{ .emissive = Vec3.init(1, 0.86, 0.68).scale(15) }, .zero, .init(0, 4.98, -0.6), .init(0, -1, 0), .{ 2.4, 1.6 });
    try s.block(.{ .shading = .physical, .metallic = 1, .roughness = 0.08 }, .init(0.93, 0.93, 0.95), .{ .translation = .init(-1.7, 1.5, -1.9), .rotation = .fromAxisAngle(.init(0, 1, 0), 0.4) }, .init(0.85, 1.5, 0.85), 0.05);
    try s.ball(glass, .init(0.98, 1, 0.99), .init(1.5, 1.0, 0.1), 1.0);
    try s.ball(.{ .shading = .physical, .metallic = 1, .roughness = 0.28 }, .init(1, 0.7, 0.3), .init(2.5, 0.6, -2.4), 0.6);
    try s.ball(glaze, .init(0.8, 0.8, 0.78), .init(-0.5, 0.5, 1.1), 0.5);
    return .{
        .scene = .{
            .camera = .{ .position = .init(0, 2.5, 9.6), .target = .init(0, 2.4, 0), .fov_y = 0.56 },
            .ambient = .zero,
            .finish = .{ .tone_mapping = .filmic, .exposure = 1.1 },
        },
        .options = .{ .bounces = 12 },
    };
}

fn asphalt(u: f32, v: f32) Vec3 {
    const p: Vec3 = .init(u * 9, v * 9, 0.5);
    const wet = std.math.clamp(noise.layered(p.scale(0.45), .{ .seed = 4, .count = 4 }) * 5 + 0.6, 0, 1);
    const grain = 0.5 + 0.5 * noise.layered(p.scale(24), .{ .count = 3 });
    return .init(0, std.math.lerp(0.42 + 0.3 * grain, 0.03, wet), 0);
}

fn bricks(u: f32, v: f32) Vec3 {
    const row = @floor(v * 24);
    const x = u * 20 + @mod(row, 2) * 0.5;
    const edge = @min(@min(x - @floor(x), @ceil(x) - x) * 2, @min(v * 24 - row, row + 1 - v * 24));
    const shade = 0.75 + 0.25 * noise.smooth(.init(@floor(x) * 1.7 + 0.5, row * 2.3 + 0.5, 0.5), 9);
    const grain = 1 + 0.35 * noise.layered(.init(u * 90, v * 90, 0), .{ .count = 4 });
    const mortar = std.math.clamp(edge * 14, 0, 1);
    return Vec3.init(0.1, 0.1, 0.1).lerp(.init(0.2 * shade, 0.095 * shade, 0.07 * shade), mortar).scale(grain);
}

/// Glowing tubes at night over a wet street.
fn neon(s: *Set) !Picture {
    try s.add(zenity.meshes.plane, .{ .shading = .physical, .metallic_roughness_texture = try s.paint(1024, .linear, asphalt) }, .splat(0.025), .{ .scale = .init(18, 1, 18) });
    try s.sheet(.{ .shading = .physical, .roughness = 0.75, .color_texture = try s.paint(2048, .srgb, bricks) }, .one, .init(0, 5, -3.2), .init(0, 0, 1), .{ 18, 10 });

    const pink = Vec3.init(1, 0.07, 0.32).scale(16);
    const blue = Vec3.init(0.06, 0.38, 1).scale(16);
    const amber = Vec3.init(1, 0.36, 0.04).scale(15);
    const steps = 96;
    var ring: [steps]Vec3 = undefined;
    var flower: [steps]Vec3 = undefined;
    for (&ring, &flower, 0..) |*r, *f, i| {
        const t = std.math.tau * @as(f32, @floatFromInt(i)) / steps;
        r.* = .init(1.55 * @cos(t), 1.55 * @sin(t), 0);
        const wide = 0.86 + 0.26 * @cos(5 * t);
        f.* = .init(wide * @cos(t), wide * @sin(t), 0);
    }
    const behind = -2.95;
    try s.add(try zenity.shapes.tube(s.a, &ring, .{ .radius = 0.045, .closed = true }), .{ .emissive = blue }, .zero, .{ .translation = .init(-0.3, 2.5, behind) });
    try s.add(try zenity.shapes.tube(s.a, &flower, .{ .radius = 0.045, .closed = true }), .{ .emissive = pink }, .zero, .{ .translation = .init(-0.3, 2.5, behind) });
    for (0..4) |i| {
        const y = 1.3 + 0.75 * @as(f32, @floatFromInt(i));
        var wave: [40]Vec3 = undefined;
        for (&wave, 0..) |*p, k| {
            const t = @as(f32, @floatFromInt(k)) / 39;
            p.* = .init(2.1 + 2.7 * t, y + 0.16 * @sin(t * 12.5 + @as(f32, @floatFromInt(i))), behind);
        }
        try s.add(try zenity.shapes.tube(s.a, &wave, .{ .radius = 0.04 }), .{ .emissive = if (i % 2 == 0) amber else pink }, .zero, .{});
    }
    try s.add(try zenity.shapes.tube(s.a, &.{ .init(-4.6, 0.5, behind), .init(-3.5, 4.3, behind), .init(-2.4, 0.5, behind) }, .{ .radius = 0.045, .closed = true }), .{ .emissive = Vec3.init(0.1, 1, 0.45).scale(11) }, .zero, .{});

    try s.ball(.{ .shading = .physical, .metallic = 1, .roughness = 0.03 }, .splat(0.92), .init(-1.9, 0.75, -0.6), 0.75);
    try s.ball(glass, .one, .init(0.45, 0.6, 0.7), 0.6);
    try s.ball(.{ .shading = .physical, .roughness = 0.35 }, .splat(0.7), .init(2.3, 0.5, -0.7), 0.5);
    try s.block(.{ .shading = .physical, .metallic = 1, .roughness = 0.3 }, .init(0.95, 0.64, 0.5), .{ .translation = .init(3.6, 0.55, -1.3), .rotation = .fromAxisAngle(.init(0, 1, 0), 0.5) }, .splat(0.55), 0.06);
    return .{
        .scene = .{
            .camera = .{ .position = .init(0, 1.35, 7.4), .target = .init(0, 1.75, 0), .fov_y = 0.66 },
            .ambient = .init(0.003, 0.004, 0.008),
            .finish = .{ .tone_mapping = .filmic, .exposure = 1.3, .bloom = 0.06, .vignette = 0.25 },
        },
        .options = .{ .bounces = 8, .most_light = 12 },
    };
}

/// Sunlight through two windows.
fn sunlight(s: *Set) !Picture {
    const sky = try s.a.create(zenity.Environment);
    const colors = try s.a.alloc(Vec3, 128 * 64);
    for (colors, 0..) |*c, i| {
        const v = (@as(f32, @floatFromInt(i / 128)) + 0.5) / 64;
        c.* = if (v < 0.5) Vec3.init(0.9, 1.1, 1.35).lerp(.init(0.25, 0.5, 1.1), std.math.pow(f32, 1 - 2 * v, 0.6)).scale(2.2) else .init(0.35, 0.33, 0.26);
    }
    sky.* = try .init(s.a, 128, 64, colors);

    const wall: Material = .{};
    const light: Vec3 = .init(0.78, 0.75, 0.7);
    const wood: Material = .{ .shading = .physical, .color_texture = try s.paint(2048, .srgb, oak), .metallic_roughness_texture = try s.paint(2048, .linear, oakShine) };
    try s.add(zenity.meshes.plane, wood, .init(1.25, 1.2, 1.1), .{ .scale = .init(9, 1, 9) });
    try s.sheet(.{}, .splat(0.78), .init(0, 4, 0), .init(0, -1, 0), .{ 9, 9 });
    try s.sheet(wall, light, .init(0, 2, -4), .init(0, 0, 1), .{ 9, 4 });
    try s.sheet(wall, light, .init(4.2, 2, 0), .init(-1, 0, 0), .{ 9, 4 });
    try s.sheet(wall, light, .init(0, 2, 4.4), .init(0, 0, -1), .{ 9, 4 });
    // The wall on the left has two openings, with frames.
    const cube = zenity.meshes.cube;
    const x = -4.2;
    const part = struct {
        fn part(set: *Set, m: Material, c: Vec3, at: Vec3, size: Vec3) !void {
            try set.add(cube, m, c, .{ .translation = at, .scale = size });
        }
    }.part;
    try part(s, .{}, .splat(0.74), .init(x, 0.4, 0), .init(0.3, 0.8, 9));
    try part(s, .{}, .splat(0.74), .init(x, 3.7, 0), .init(0.3, 0.6, 9));
    for ([_][2]f32{ .{ -3.75, 1.1 }, .{ -0.6, 1.2 }, .{ 3.1, 2.6 } }) |p| try part(s, .{}, .splat(0.74), .init(x, 2, p[0]), .init(0.3, 4, p[1]));
    for ([_]f32{ -2.2, 0.9 }) |z| {
        const frame: Material = .{ .shading = .physical, .roughness = 0.35 };
        for ([_]f32{ -1.0, 0, 1.0 }) |dz| try part(s, frame, .splat(0.8), .init(x, 2.1, z + dz * 0.96), .init(0.09, 2.6, 0.07));
        for ([_]f32{ 0.84, 1.65, 2.5, 3.37 }) |y| try part(s, frame, .splat(0.8), .init(x, y, z), .init(0.09, 0.07, 2));
    }

    // A low table with things on it.
    const top = 0.95;
    try s.block(.{ .shading = .physical, .roughness = 0.3 }, .init(0.2, 0.085, 0.04), .{ .translation = .init(0.7, top - 0.05, -1.2) }, .init(1.45, 0.05, 0.75), 0.03);
    for ([_]f32{ -1, 1 }) |i| for ([_]f32{ -1, 1 }) |k| {
        try s.add(try zenity.shapes.tube(s.a, &.{ .init(0.7 + i * 1.32, 0, -1.2 + k * 0.62), .init(0.7 + i * 1.15, top - 0.08, -1.2 + k * 0.5) }, .{ .radius = 0.045, .segments = 24 }), .{ .shading = .physical, .roughness = 0.3 }, .init(0.2, 0.085, 0.04), .{});
    };
    try s.add(try s.turned(&vase), glaze, .init(0.75, 0.72, 0.66), .{ .translation = .init(0.1, top, -1.3), .scale = .splat(0.42) });
    try s.add(try s.turned(&tumbler), glass, .init(0.96, 0.99, 0.98), .{ .translation = .init(0.85, top, -0.95), .scale = .splat(0.32) });
    const dimples = try s.paint(1024, .linear, peel);
    for ([_][2]f32{ .{ 1.35, -1.2 }, .{ 1.64, -1.1 }, .{ 1.5, -1.45 } }) |p| try fruit(s, .init(0.86, 0.26, 0.015), .init(p[0], top + 0.14, p[1]), 0.145, dimples);

    // A plant with leaves on bent stalks.
    const pot = [_][2]f32{ .{ 0, 0.62 }, .{ 0.38, 0.62 }, .{ 0.42, 0.74 }, .{ 0.46, 0.75 }, .{ 0.47, 0.7 }, .{ 0.42, 0.4 }, .{ 0.32, 0.02 }, .{ 0.28, 0 }, .{ 0, 0 } };
    const foot: Vec3 = .init(3.0, 0, -2.8);
    try s.add(try s.turned(&pot), .{ .shading = .physical, .roughness = 0.8 }, .init(0.5, 0.19, 0.09), .{ .translation = foot });
    for (0..34) |i| {
        const angle = @as(f32, @floatFromInt(i)) * 2.4;
        const lift = s.between(0.2, 1.25);
        const out: Vec3 = .init(@cos(angle), 0, @sin(angle));
        const reach = s.between(0.45, 0.85) * (1.25 - lift * 0.5);
        const base = foot.add(.init(0, 0.6, 0));
        var stalk: [10]Vec3 = undefined;
        for (&stalk, 0..) |*p, k| {
            const t = @as(f32, @floatFromInt(k)) / 9;
            p.* = base.add(out.scale(reach * t * t)).add(.init(0, (0.4 + lift * 1.3) * (t * 1.5 - t * t * 0.5), 0));
        }
        try s.add(try zenity.shapes.tube(s.a, &stalk, .{ .radius = 0.011, .segments = 8 }), paper, .init(0.09, 0.16, 0.04), .{});
        try s.add(try leaf(s.a), .{ .shading = .physical, .roughness = 0.35, .double_sided = true }, Vec3.init(0.045, 0.17, 0.035).scale(s.between(0.7, 1.5)), .{
            .translation = stalk[9],
            .rotation = .lookRotation(out.add(.init(s.between(-0.3, 0.3), s.between(-0.7, 0.1), s.between(-0.3, 0.3))), .init(0, 1, 0)),
            .scale = .splat(s.between(0.42, 0.72)),
        });
    }
    // A rug, and a picture on the wall.
    try s.block(paper, .init(0.55, 0.5, 0.42), .{ .translation = .init(0.4, 0.015, 0) }, .init(2.3, 0.015, 1.7), 0.01);
    try s.block(.{ .shading = .physical, .roughness = 0.4 }, .splat(0.03), .{ .translation = .init(0.4, 2.35, -3.96) }, .init(0.95, 0.68, 0.03), 0.01);
    try s.sheet(.{ .color_texture = try s.paint(512, .srgb, hills) }, .one, .init(0.4, 2.35, -3.92), .init(0, 0, 1), .{ 1.76, 1.22 });
    return .{
        .scene = .{
            .camera = .{ .position = .init(0.9, 1.75, 4.2), .target = .init(0.05, 1.45, -2), .fov_y = 0.92 },
            .light = .{ .direction = .init(1, -0.62, -0.38), .color = Vec3.init(1, 0.84, 0.62).scale(13) },
            .surroundings = .{ .map = sky },
            .finish = .{ .tone_mapping = .filmic, .exposure = 1.05, .bloom = 0.03, .vignette = 0.15 },
        },
        .options = .{ .bounces = 12, .most_light = 8 },
    };
}

fn ground(x: f32, z: f32) f32 {
    const far = std.math.hypot(x, z);
    const rolling = noise.layered(.init(x * 0.022, 0.3, z * 0.022), .{ .seed = 5, .count = 4 }) * std.math.clamp((far - 9) / 30, 0, 1) * 9;
    return rolling + 0.07 * noise.layered(.init(x * 0.6, 0.7, z * 0.6), .{ .count = 5 });
}

/// A circle of stones in the evening. The sky and the sun follow from the hour.
fn stones(s: *Set) !Picture {
    const o: zenity.sky.Options = .{ .to_sun = zenity.sky.sunDirection(18.25, 205, 51), .haze = 2.5, .size = 512, .ground = .init(0.1, 0.11, 0.05) };
    const map = try s.a.create(zenity.Environment);
    map.* = try zenity.sky.environment(s.a, o);

    const land = try zenity.shapes.grid(s.a, .{ .width = 260, .depth = 260, .columns = 400, .rows = 400 });
    const vertices = try s.a.dupe(zenity.Vertex, land.vertices);
    for (vertices) |*v| {
        const p = v.position;
        v.position.y = ground(p.x, p.z);
        const dry = 0.5 + 0.5 * noise.layered(.init(p.x * 0.35, 0.2, p.z * 0.35), .{ .seed = 8, .count = 6 });
        const c = Vec3.init(0.065, 0.095, 0.02).lerp(.init(0.2, 0.165, 0.055), dry);
        v.color = .{ @intFromFloat(c.x * 255), @intFromFloat(c.y * 255), @intFromFloat(c.z * 255), 255 };
    }
    zenity.mesh_tools.computeNormals(vertices, land.triangles);
    try s.add(.{ .vertices = vertices, .triangles = land.triangles }, .{}, .splat(1.3), .{});
    // Blades of grass near the camera.
    const blade: Mesh = .{ .vertices = &.{
        .{ .position = .init(-0.5, 0, 0), .normal = .init(0, 0.8, 0.6) },
        .{ .position = .init(0.5, 0, 0), .normal = .init(0, 0.8, 0.6) },
        .{ .position = .init(0.3, 0.6, 0.12), .normal = .init(0, 0.8, 0.6) },
        .{ .position = .init(0, 1, 0.45), .normal = .init(0, 0.8, 0.6) },
        .{ .position = .init(-0.3, 0.6, 0.12), .normal = .init(0, 0.8, 0.6) },
    }, .triangles = &.{ .{ 0, 1, 2 }, .{ 0, 2, 4 }, .{ 4, 2, 3 } } };
    const parts = try s.a.alloc(zenity.mesh_tools.Part, 1500);
    for (parts) |*p| p.* = .{ .mesh = blade, .transform = .{
        .translation = .init(s.between(-0.5, 0.5), 0, s.between(-0.5, 0.5)),
        .rotation = .fromAxisAngle(.init(0, 1, 0), s.between(0, 6.3)),
        .scale = .init(s.between(0.006, 0.011), s.between(0.05, 0.17), 0.13),
    } };
    const tuft = try s.a.create(Mesh);
    tuft.* = try zenity.mesh_tools.merge(s.a, parts);
    for (0..26) |i| for (0..18) |k| {
        const at: Vec3 = .init(@as(f32, @floatFromInt(i)) - 12.5, 0, 15 - @as(f32, @floatFromInt(k)));
        try s.place(tuft, .{ .double_sided = true }, Vec3.init(0.15, 0.2, 0.045).scale(s.between(0.8, 1.2)), .{ .translation = at.add(.init(0, ground(at.x, at.z) - 0.02, 0)), .rotation = .fromAxisAngle(.init(0, 1, 0), s.between(0, 6.3)) });
    };

    const count = 13;
    for (0..count) |i| {
        const angle = std.math.tau * (@as(f32, @floatFromInt(i)) + 0.35) / count;
        const at: Vec3 = .init(7.2 * @cos(angle), 0, 7.2 * @sin(angle));
        const half: Vec3 = .init(s.between(0.62, 0.85), 1.95, s.between(0.36, 0.48));
        try stone(s, half, .{ .translation = at.add(.init(0, 1.75, 0)), .rotation = .fromEuler(.init(s.between(-0.03, 0.03), std.math.pi / 2.0 - angle, s.between(-0.04, 0.04))) });
        // Some still carry a lintel.
        if (i % 13 < 6 or i == 9) {
            const middle = angle + std.math.pi / @as(f32, count);
            try stone(s, .init(1.75, 0.33, 0.45), .{ .translation = .init(7.0 * @cos(middle), 4.0, 7.0 * @sin(middle)), .rotation = .fromEuler(.init(0, std.math.pi / 2.0 - middle, s.between(-0.015, 0.015))) });
        }
    }
    try stone(s, .init(1.5, 0.35, 0.7), .{ .translation = .init(1.0, 0.25, 1.2), .rotation = .fromEuler(.init(0.05, 0.5, 0.08)) });
    try stone(s, .init(0.6, 0.4, 0.45), .{ .translation = .init(-3.2, 0.25, 9.4), .rotation = .fromEuler(.init(0.2, 1.3, 0.1)) });
    return .{
        .scene = .{
            .camera = .{ .position = .init(3.6, 1.5, 17.2), .target = .init(-0.4, 2.35, 0), .fov_y = 0.68, .far = 400 },
            .light = zenity.sky.sunlight(o),
            .surroundings = .{ .map = map },
            .finish = .{ .tone_mapping = .filmic, .exposure = 1.9, .bloom = 0.04, .vignette = 0.2 },
        },
        .options = .{ .bounces = 5 },
    };
}

/// A block, worn by the weather.
fn stone(s: *Set, half: Vec3, transform: zenity.Transform) !void {
    const Field = struct {
        half: Vec3,
        seed: u32,

        pub fn distance(f: @This(), p: Vec3) f32 {
            const from = p.add(.splat(@floatFromInt(f.seed % 97)));
            const dents = 0.17 * noise.layered(from.scale(1.1), .{ .seed = f.seed, .count = 5 });
            return zenity.sdf.box(p, f.half.sub(.splat(0.1))) - 0.1 - dents;
        }
    };
    const field: Field = .{ .half = half, .seed = s.prng.random().int(u16) };
    const mesh = try zenity.sdf.mesh(s.a, .fromCenter(.zero, half.add(.splat(0.3))), 40, field);
    const vertices = try s.a.dupe(zenity.Vertex, mesh.vertices);
    for (vertices) |*v| {
        const lichen = std.math.clamp(noise.layered(v.position.scale(2.3), .{ .seed = field.seed, .count = 6 }) * 3 + 0.3, 0, 1);
        const c = Vec3.init(0.215, 0.19, 0.16).lerp(.init(0.14, 0.14, 0.105), lichen);
        v.color = .{ @intFromFloat(c.x * 255), @intFromFloat(c.y * 255), @intFromFloat(c.z * 255), 255 };
    }
    try s.add(.{ .vertices = vertices, .triangles = mesh.triangles }, .{ .shading = .physical, .roughness = 0.9 }, .splat(1.3), transform);
}

/// Points along -Z.
fn leaf(a: Allocator) !Mesh {
    const grid = try zenity.shapes.grid(a, .{ .columns = 8, .rows = 16 });
    const vertices = try a.dupe(zenity.Vertex, grid.vertices);
    for (vertices) |*v| {
        const t = 0.5 - v.position.z;
        const side = v.position.x * 2;
        const half = 0.3 * std.math.pow(f32, @max(0, @sin(std.math.pi * std.math.pow(f32, std.math.clamp(t, 0, 1), 0.75))), 0.8);
        v.position = .init(side * half, 0.1 * @abs(side) * half * 2 - 0.35 * t * t, -t);
    }
    zenity.mesh_tools.computeNormals(vertices, grid.triangles);
    return .{ .vertices = vertices, .triangles = grid.triangles };
}

fn hills(u: f32, v: f32) Vec3 {
    var c = Vec3.init(0.85, 0.5, 0.25).lerp(.init(0.75, 0.68, 0.55), 1 - v);
    if (std.math.hypot(u - 0.68, v - 0.36) < 0.09) c = .init(0.9, 0.3, 0.12);
    for (0..4) |i| {
        const k: f32 = @floatFromInt(i);
        const height = 0.48 + 0.13 * k + 0.1 * noise.layered(.init(u * (2 + k) + k * 9, 0.5, 0.5), .{ .count = 3 });
        if (v > height) c = Vec3.init(0.35, 0.33, 0.36).lerp(.init(0.03, 0.07, 0.1), k / 3);
    }
    return c;
}
