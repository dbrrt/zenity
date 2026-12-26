//! The `zenity` command: looks at, converts and draws models and scenes.

const std = @import("std");
const zenity = @import("zenity");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const usage =
    \\Usage:
    \\  zenity info <file>
    \\  zenity convert <file> <out.glb|out.stl> [--simplify <share>] [--optimize]
    \\  zenity render <file> <out.png> [--size <W>x<H>] [--turn <degrees>] [--tilt <degrees>]
    \\                [--clip <name>] [--time <seconds>] [--sky <file>] [--trace <samples>]
    \\
    \\Files are models (.gltf, .glb, .obj, .stl, .ply) or scenes (.zon).
    \\
    \\  --simplify   Keeps about this share of the triangles, such as 0.25, or more if the shape
    \\               would suffer. Animated parts stay as they are.
    \\  --optimize   Orders triangles so that graphics cards draw them faster. Not for animated parts.
    \\  --turn       Looks from another side. Has no effect on scenes, nor have those below.
    \\  --tilt       Looks from higher up.
    \\  --clip       Shows the model during this animation, at the time that --time says.
    \\  --sky        Lights the model with a panoramic image.
    \\  --trace      Follows light with this many paths for each pixel, such as 64. Slow, but looks real.
    \\               Works for scenes too.
    \\
;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writer(init.io, &buffer);
    // Everything lives until the end.
    run(init.arena.allocator(), init.io, args[1..], &stdout.interface) catch |err| switch (err) {
        error.Usage => fatal("{s}", .{usage}),
        else => fatal("error: {t}\n", .{err}),
    };
    try stdout.interface.flush();
}

fn fatal(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print(format, args);
    std.process.exit(1);
}

const Options = struct {
    simplify: ?f32 = null,
    optimize: bool = false,
    size: [2]u32 = .{ 1280, 720 },
    turn: f32 = 30,
    tilt: f32 = 20,
    clip: ?[]const u8 = null,
    time: f32 = 0,
    sky: ?[]const u8 = null,
    trace: ?u32 = null,

    /// Takes the options out of `args`, and returns the rest.
    fn parse(o: *Options, a: Allocator, args: []const []const u8, allowed: []const []const u8) ![]const []const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            if (!std.mem.startsWith(u8, args[i], "--")) {
                try names.append(a, args[i]);
                continue;
            }
            const name = args[i][2..];
            for (allowed) |n| {
                if (std.mem.eql(u8, n, name)) break;
            } else return error.Usage;
            if (std.mem.eql(u8, name, "optimize")) {
                o.optimize = true;
                continue;
            }
            i += 1;
            if (i == args.len) return error.Usage;
            const value = args[i];
            if (std.mem.eql(u8, name, "size")) {
                const x = std.mem.indexOfScalar(u8, value, 'x') orelse return error.Usage;
                o.size = .{ std.fmt.parseInt(u32, value[0..x], 10) catch return error.Usage, std.fmt.parseInt(u32, value[x + 1 ..], 10) catch return error.Usage };
            } else if (std.mem.eql(u8, name, "trace")) {
                o.trace = std.fmt.parseInt(u32, value, 10) catch return error.Usage;
                if (o.trace == 0) return error.Usage;
            } else if (std.mem.eql(u8, name, "clip")) {
                o.clip = value;
            } else if (std.mem.eql(u8, name, "sky")) {
                o.sky = value;
            } else inline for (.{ "simplify", "turn", "tilt", "time" }) |field| if (std.mem.eql(u8, name, field)) {
                const number = std.fmt.parseFloat(f32, value) catch return error.Usage;
                if (!std.math.isFinite(number)) return error.Usage;
                @field(o, field) = number;
            };
        }
        return names.items;
    }
};

/// Without `Usage`, errors have been explained already or explain themselves.
fn run(a: Allocator, io: Io, args: []const []const u8, out: *Io.Writer) !void {
    if (args.len == 0) return error.Usage;
    const Command = enum { info, convert, render };
    const command = std.meta.stringToEnum(Command, args[0]) orelse return error.Usage;
    var o: Options = .{};
    const names = try o.parse(a, args[1..], switch (command) {
        .info => &.{},
        .convert => &.{ "simplify", "optimize" },
        .render => &.{ "size", "turn", "tilt", "clip", "time", "sky", "trace" },
    });
    if (names.len != @as(usize, if (command == .info) 1 else 2)) return error.Usage;
    var input: Input = try .open(io, names[0]);
    defer input.dir.close(io);
    switch (command) {
        .info => try info(a, &input, out),
        .convert => try convert(a, &input, names[1], o),
        .render => try render(a, &input, names[1], o),
    }
}

/// A file, and the directory that it and what it refers to are in.
const Input = struct {
    io: Io,
    path: []const u8,
    name: []const u8,
    dir: Io.Dir,
    directory: zenity.Files.Directory = undefined,

    fn open(io: Io, path: []const u8) !Input {
        const dir = Io.Dir.cwd().openDir(io, std.fs.path.dirname(path) orelse ".", .{}) catch |err|
            fatal("error: cannot open the directory of '{s}': {t}\n", .{ path, err });
        return .{ .io = io, .path = path, .name = std.fs.path.basename(path), .dir = dir };
    }

    fn files(in: *Input) zenity.Files {
        in.directory = .{ .io = in.io, .dir = in.dir };
        return in.directory.files();
    }

    fn isScene(in: Input) bool {
        return std.mem.endsWith(u8, in.name, ".zon");
    }

    fn model(in: *Input, a: Allocator) !*zenity.Model {
        if (zenity.load.kindOf(in.name) == null) fatal("error: '{s}' is not a kind of model that zenity knows\n", .{in.path});
        const m = try a.create(zenity.Model);
        m.* = zenity.load.model(a, in.files(), in.name) catch |err| fatal("error: cannot read '{s}': {t}\n", .{ in.path, err });
        return m;
    }

    fn scene(in: *Input, a: Allocator) !zenity.Scene {
        const text = in.files().read(a, in.name) catch |err| fatal("error: cannot read '{s}': {t}\n", .{ in.path, err });
        var diagnostics: std.zon.parse.Diagnostics = undefined;
        const file = zenity.scene_file.parse(a, a, try a.dupeSentinel(u8, text, 0), &diagnostics) catch |err| switch (err) {
            error.ParseZon => fatal("error: mistakes in '{s}':\n{f}", .{ in.path, diagnostics.fmt(in.path) }),
            else => return err,
        };
        const loaded = zenity.scene_file.load(a, file, in.files()) catch |err| fatal("error: cannot load what '{s}' needs: {t}\n", .{ in.path, err });
        return loaded.scene;
    }
};

fn boundsOf(instances: []const zenity.Instance) ?zenity.Aabb {
    const placed: zenity.Model.Placed = .{ .instances = @constCast(instances) };
    return placed.bounds();
}

fn info(a: Allocator, input: *Input, out: *Io.Writer) !void {
    if (input.isScene()) {
        const s = try input.scene(a);
        try out.print("{s}: a scene\n", .{input.path});
        try sizes(out, s.instances);
        return out.print("  lights     {d}\n", .{s.point_lights.len + @intFromBool(s.light != null)});
    }
    const m = try input.model(a);
    try out.print("{s}: a model\n", .{input.path});
    const placed = try m.place(a, .{});
    try sizes(out, placed.instances);
    try out.print("  nodes      {d}\n  meshes     {d}\n  materials  {d}\n  cameras    {d}\n  lights     {d}\n  skins      {d}\n", .{ m.nodes.len, m.meshes.len, m.materials.len, m.cameras.len, m.lights.len, m.skins.len });
    for (m.textures) |t| try out.print("  texture    {d} x {d}\n", .{ t.width, t.height });
    // Names come from the file, which may hold anything.
    for (m.clips) |c| try out.print("  animation  \"{f}\", {d:.2} s\n", .{ std.zig.fmtString(c.name), c.duration() });
}

fn sizes(out: *Io.Writer, instances: []const zenity.Instance) !void {
    var vertices: usize = 0;
    var triangles: usize = 0;
    for (instances) |i| {
        vertices += i.mesh.vertices.len;
        triangles += i.mesh.triangles.len;
    }
    try out.print("  objects    {d}\n  vertices   {d}\n  triangles  {d}\n", .{ instances.len, vertices, triangles });
    if (boundsOf(instances)) |b| {
        const size = b.max.sub(b.min);
        try out.print("  size       {d:.3} x {d:.3} x {d:.3}\n  from       {d:.3}, {d:.3}, {d:.3}\n", .{ size.x, size.y, size.z, b.min.x, b.min.y, b.min.z });
    }
}

fn convert(a: Allocator, input: *Input, path: []const u8, o: Options) !void {
    const Kind = enum { glb, stl };
    const dot = std.mem.lastIndexOfScalar(u8, path, '.') orelse return error.Usage;
    const kind = std.meta.stringToEnum(Kind, path[dot + 1 ..]) orelse return error.Usage;
    if (o.simplify) |s| if (!(s > 0 and s <= 1)) return error.Usage;
    // Scenes become models without a camera and lights.
    const m = if (input.isScene()) blk: {
        const m = try a.create(zenity.Model);
        m.* = try .fromInstances(a, (try input.scene(a)).instances);
        break :blk m;
    } else try input.model(a);
    try improve(a, m, o);
    var bytes: Io.Writer.Allocating = .init(a);
    switch (kind) {
        .glb => try zenity.glb.write(a, &bytes.writer, m.*),
        .stl => {
            const placed = try m.place(a, .{});
            const parts = try a.alloc(zenity.mesh_tools.Part, placed.instances.len);
            for (parts, placed.instances) |*p, i| p.* = .{ .mesh = i.mesh.*, .transform = i.transform };
            try zenity.stl.write(&bytes.writer, try zenity.mesh_tools.merge(a, parts));
        },
    }
    try save(input.io, path, bytes.written());
}

/// Written next to the target and then renamed, so that a failure does not harm a file already there.
fn save(io: Io, path: []const u8, bytes: []const u8) !void {
    var file = Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true }) catch |err| fatal("error: cannot write '{s}': {t}\n", .{ path, err });
    defer file.deinit(io);
    file.file.writeStreamingAll(io, bytes) catch |err| fatal("error: cannot write '{s}': {t}\n", .{ path, err });
    file.replace(io) catch |err| fatal("error: cannot write '{s}': {t}\n", .{ path, err });
}

fn improve(a: Allocator, m: *zenity.Model, o: Options) !void {
    if (o.simplify == null and !o.optimize) return;
    const meshes = try a.dupe(zenity.Mesh, m.meshes);
    for (meshes, m.meshes) |*new, *old| {
        // What moves single vertices counts on their order.
        const deforms = for (m.parts) |p| {
            if (p.mesh == old and p.deforms()) break true;
        } else false;
        if (deforms) continue;
        if (o.simplify) |share| {
            const wanted: usize = @intFromFloat(@ceil(@as(f32, @floatFromInt(old.triangles.len)) * share));
            // Simple shapes have nothing to spare, and would lose their form.
            new.* = (try zenity.simplify.simplify(a, new.*, .{ .triangles = wanted, .most_error = old.bounds().radius * 0.03 })).mesh;
        }
        if (o.optimize) new.* = try zenity.mesh_tools.optimize(a, new.*);
    }
    const parts = try a.dupe(zenity.Model.Part, m.parts);
    for (parts) |*p| p.mesh = &meshes[p.mesh - m.meshes.ptr];
    m.meshes = meshes;
    m.parts = parts;
}

fn render(a: Allocator, input: *Input, path: []const u8, o: Options) !void {
    var fb = zenity.Framebuffer.init(a, o.size[0], o.size[1]) catch |err| fatal("error: cannot make a picture of this size: {t}\n", .{err});
    const scene = if (input.isScene()) try input.scene(a) else try portrait(a, try input.model(a), input.io, o);
    const threads = std.Thread.getCpuCount() catch 1;
    const result = if (o.trace) |samples| zenity.trace.render(a, &fb, scene, .{ .samples = samples, .threads = threads, .denoise = true }) else zenity.renderOn(a, &fb, scene, threads);
    result catch |err| fatal("error: cannot draw '{s}': {t}\n", .{ input.path, err });
    zenity.png.save(a, input.io, .cwd(), path, fb) catch |err| fatal("error: cannot write '{s}': {t}\n", .{ path, err });
}

/// A model on its own, seen as a whole and well lit.
fn portrait(a: Allocator, m: *zenity.Model, io: Io, o: Options) !zenity.Scene {
    var actor: zenity.Actor = try .init(a, m);
    if (o.clip) |name| {
        actor.sample(m.findClip(name) orelse fatal("error: there is no animation '{s}'\n", .{name}), o.time);
        actor.update();
    }
    var instances: std.ArrayList(zenity.Instance) = .empty;
    try actor.collect(a, .{}, &instances);
    const box = boundsOf(instances.items) orelse fatal("error: there is nothing to draw\n", .{});
    const center = box.center();
    const radius = @max(1e-6, box.halfSize().length());
    const turn = std.math.degreesToRadians(o.turn);
    const tilt = std.math.degreesToRadians(std.math.clamp(o.tilt, -89, 89));
    const back: zenity.Vec3 = .init(@sin(turn) * @cos(tilt), @sin(tilt), @cos(turn) * @cos(tilt));
    const fov = 0.6;
    const aspect = @as(f32, @floatFromInt(o.size[0])) / @as(f32, @floatFromInt(o.size[1]));
    // Far enough for the sphere around it to fit into the narrower side.
    const narrow = std.math.atan(@tan(@as(f32, fov) / 2) * @min(1, aspect));
    const distance = radius / @sin(narrow) * 1.02;

    var scene: zenity.Scene = .{
        .camera = .{ .position = center.add(back.scale(distance)), .target = center, .fov_y = fov, .near = (distance - radius) * 0.5, .far = distance + radius * 2 },
        .light = .{ .direction = .init(-0.5, -1, -0.6), .color = .splat(0.85), .shadow = .{ .center = center, .size = radius * 2.2 } },
        .shadow_map_size = 2048,
        .ambient = .init(0.35, 0.37, 0.4),
        .ambient_ground = .init(0.16, 0.15, 0.14),
        .background = .init(0.6, 0.65, 0.7),
        .antialias = true,
        .instances = instances.items,
    };
    if (o.sky) |name| {
        const map = try a.create(zenity.Environment);
        const bytes = Io.Dir.cwd().readFileAlloc(io, name, a, .limited(1 << 30)) catch |err| fatal("error: cannot read '{s}': {t}\n", .{ name, err });
        map.* = readSky(a, bytes) catch |err| fatal("error: cannot read '{s}': {t}\n", .{ name, err });
        scene.surroundings = .{ .map = map };
        scene.finish = .{};
        scene.light = null;
    }
    return scene;
}

fn readSky(a: Allocator, bytes: []const u8) !zenity.Environment {
    if (std.mem.startsWith(u8, bytes, "#?")) return zenity.hdr.read(a, bytes);
    return .fromTexture(a, (try zenity.Image.decode(a, bytes)).texture());
}

const testing = std.testing;

test "options" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var o: Options = .{};
    const names = try o.parse(a, &.{ "in", "--size", "30x40", "out", "--turn", "-90" }, &.{ "size", "turn" });
    try testing.expect(names.len == 2 and std.mem.eql(u8, names[1], "out"));
    try testing.expect(o.size[0] == 30 and o.size[1] == 40 and o.turn == -90);
    for ([_][]const []const u8{ &.{"--size"}, &.{ "--size", "3" }, &.{ "--turn", "nan" }, &.{"--other"} }) |bad| {
        try testing.expectError(error.Usage, o.parse(a, bad, &.{ "size", "turn" }));
    }
}

test "models are converted, simplified, described and drawn" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/", .{&tmp.sub_path});
    const file = struct {
        fn file(arena_: Allocator, dir: []const u8, name: []const u8) ![]const u8 {
            return std.mem.concat(arena_, u8, &.{ dir, name });
        }
    }.file;
    const ball = try zenity.shapes.sphere(a, .{});
    var stl: Io.Writer.Allocating = .init(a);
    try zenity.stl.write(&stl.writer, ball);
    try tmp.dir.writeFile(io, .{ .sub_path = "ball.stl", .data = stl.written() });
    try tmp.dir.writeFile(io, .{ .sub_path = "s.zon", .data = ".{ .camera = .{ .position = .{ 0, 0, 3 } }, .objects = .{ .{ .shape = .plane, .position = .{ 0, -1, 0 } }, .{ .shape = .{ .model = \"small.glb\" }, .color = .{ 1, 0, 0 } } } }" });

    var none: Io.Writer.Discarding = .init(&.{});
    try run(a, io, &.{ "convert", try file(a, base, "ball.stl"), try file(a, base, "small.glb"), "--simplify", "0.25", "--optimize" }, &none.writer);
    try run(a, io, &.{ "convert", try file(a, base, "s.zon"), try file(a, base, "again.stl"), "--simplify", "0.9" }, &none.writer);
    for ([_][]const u8{ "small.glb", "again.stl", "s.zon" }) |name| {
        var out: Io.Writer.Allocating = .init(a);
        try run(a, io, &.{ "info", try file(a, base, name) }, &out.writer);
        const at = std.mem.indexOf(u8, out.written(), "triangles  ").? + 11;
        const end = std.mem.indexOfScalarPos(u8, out.written(), at, '\n').?;
        const count = try std.fmt.parseInt(usize, out.written()[at..end], 10);
        try testing.expect(count <= ball.triangles.len / 4 + 2 and count > ball.triangles.len / 6);
    }
    for ([_][]const u8{ "ball.stl", "s.zon", "ball.stl", "s.zon" }, 0..) |name, i| {
        const command = [_][]const u8{ "render", try file(a, base, name), try file(a, base, "out.png"), "--size", "40x30", "--trace", "2" };
        try run(a, io, command[0..if (i < 2) 5 else 7], &none.writer);
        const image = try zenity.png.decode(a, try tmp.dir.readFileAlloc(io, "out.png", a, .unlimited));
        try testing.expect(image.width == 40 and image.height == 30);
        try testing.expect(!std.meta.eql(image.pixels[15 * 40 + 20], image.pixels[0]));
    }
}
