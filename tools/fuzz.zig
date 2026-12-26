//! Feeds damaged files to every decoder. They may refuse them, but must not crash, hang, leak or give
//! invalid results. Each case follows from its number, which is printed when something goes wrong.

const std = @import("std");
const builtin = @import("builtin");
const zenity = @import("zenity");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const usage =
    \\Usage: fuzz [--seconds <n>] [--case <number>] [file...]
    \\
    \\Damages built-in examples, and the given files as well. The default is 20 seconds on every
    \\processor. --case runs a single case again; pass the same files.
    \\
;

const Kind = enum { image, hdr, obj, stl, ply, gltf, font, wav, scene };

const Seed = struct { kind: Kind, bytes: []const u8 };

/// What each decoder may use at most. The examples are small, so this is plenty.
const memory_limit = 256 << 20;

threadlocal var current: ?u64 = null;

pub const panic = std.debug.FullPanic(struct {
    fn call(message: []const u8, address: ?usize) noreturn {
        if (current) |c| std.debug.print("\ncase {d} crashes\n", .{c});
        std.debug.defaultPanic(message, address);
    }
}.call);

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    var seconds: u32 = 20;
    var single: ?u64 = null;
    var seeds: std.ArrayList(Seed) = .empty;
    try addExamples(a, &seeds);
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const name = args[i];
        if (std.mem.startsWith(u8, name, "--")) {
            i += 1;
            if (i == args.len) fail("{s}", .{usage});
            if (std.mem.eql(u8, name, "--seconds")) {
                seconds = std.fmt.parseInt(u32, args[i], 10) catch fail("{s}", .{usage});
            } else if (std.mem.eql(u8, name, "--case")) {
                single = std.fmt.parseInt(u64, args[i], 10) catch fail("{s}", .{usage});
            } else fail("{s}", .{usage});
            continue;
        }
        const kind = kindOf(name) orelse fail("error: no decoder for '{s}'\n", .{name});
        try seeds.append(a, .{ .kind = kind, .bytes = try Io.Dir.cwd().readFileAlloc(init.io, name, a, .limited(1 << 26)) });
    }
    if (single) |case| return runCase(init.io, seeds.items, case);

    const threads = @min(64, std.Thread.getCpuCount() catch 1);
    var next: std.atomic.Value(u64) = .init(0);
    var others: [64]std.Thread = undefined;
    const end = Io.Clock.awake.now(init.io).addDuration(.fromSeconds(seconds));
    var busy: [64]Busy = @splat(.{});
    for (others[0..threads], busy[0..threads]) |*t, *b| t.* = try std.Thread.spawn(.{}, work, .{ init.io, seeds.items, &next, end, b });
    // Looks for cases that never end.
    var left = threads;
    while (left > 0) {
        try init.io.sleep(.fromMilliseconds(100), .awake);
        left = 0;
        for (busy[0..threads]) |*b| {
            const case = b.case.load(.monotonic);
            if (case == Busy.done) continue;
            left += 1;
            b.looks = if (case == b.last) b.looks + 1 else 0;
            b.last = case;
            if (b.looks > 150) fail("case {d} ({t}): does not end\n", .{ case, seeds.items[case % seeds.items.len].kind });
        }
    }
    for (others[0..threads]) |t| t.join();
    std.debug.print("{d} cases, {d} examples, nothing found\n", .{ next.load(.monotonic), seeds.items.len });
}

fn fail(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print(format, args);
    std.process.exit(1);
}

fn kindOf(name: []const u8) ?Kind {
    const ends = [_]struct { []const u8, Kind }{
        .{ ".png", .image }, .{ ".jpg", .image }, .{ ".qoi", .image }, .{ ".bmp", .image }, .{ ".tga", .image }, .{ ".hdr", .hdr }, .{ ".obj", .obj }, .{ ".stl", .stl }, .{ ".ply", .ply },
        .{ ".glb", .gltf },  .{ ".gltf", .gltf }, .{ ".ttf", .font },  .{ ".wav", .wav },   .{ ".zon", .scene },
    };
    for (ends) |e| if (std.ascii.endsWithIgnoreCase(name, e[0])) return e[1];
    return null;
}

/// What a thread is at.
const Busy = struct {
    case: std.atomic.Value(u64) = .init(0),
    last: u64 = 0,
    looks: usize = 0,

    const done = std.math.maxInt(u64);
};

fn work(io: Io, seeds: []const Seed, next: *std.atomic.Value(u64), end: Io.Timestamp, busy: *Busy) void {
    defer busy.case.store(Busy.done, .monotonic);
    while (Io.Clock.awake.now(io).nanoseconds < end.nanoseconds) {
        const case = next.fetchAdd(1, .monotonic);
        busy.case.store(case, .monotonic);
        runCase(io, seeds, case) catch |err| fail("error: {t}\n", .{err});
    }
}

fn runCase(io: Io, seeds: []const Seed, case: u64) !void {
    current = case;
    defer current = null;
    const seed = seeds[case % seeds.len];
    var debug: std.heap.DebugAllocator(.{ .enable_memory_limit = true, .stack_trace_frames = 0, .safety = true }) = .{ .requested_memory_limit = memory_limit };
    const gpa = debug.allocator();
    var prng: std.Random.DefaultPrng = .init(case);
    const bytes = try damage(std.heap.page_allocator, prng.random(), seed.bytes, case < seeds.len);
    defer std.heap.page_allocator.free(bytes);
    const start = Io.Clock.awake.now(io);
    decode(gpa, seed.kind, bytes) catch |err| switch (err) {
        error.WrongResult => fail("case {d} ({t}): the result is not valid\n", .{ case, seed.kind }),
        // The first round has the examples as they are.
        else => if (case < seeds.len) fail("case {d} ({t}): an undamaged example fails: {t}\n", .{ case, seed.kind, err }),
    };
    if (debug.deinit() == .leak) fail("case {d} ({t}): memory leaks\n", .{ case, seed.kind });
    const ms = @divTrunc(start.durationTo(Io.Clock.awake.now(io)).nanoseconds, 1_000_000);
    if (ms > 5000) fail("case {d} ({t}): takes {d} ms\n", .{ case, seed.kind, ms });
}

/// Reads the file, and checks what comes out.
fn decode(gpa: Allocator, kind: Kind, bytes: []const u8) !void {
    const files: zenity.Files.Memory = .{
        .entries = &.{
            .{ .name = "a.png", .bytes = @embedFile("rgb8.png") },
            // The damaged file itself, wherever a file refers to one.
            .{ .name = "a.mtl", .bytes = bytes },
            .{ .name = "a.bin", .bytes = bytes },
            .{ .name = "a.obj", .bytes = triangle_obj },
        },
    };
    switch (kind) {
        .image => {
            const image = try zenity.Image.decode(gpa, bytes);
            defer image.deinit(gpa);
            if (image.pixels.len != @as(usize, image.width) * image.height) return error.WrongResult;
        },
        .hdr => {
            const e = try zenity.hdr.read(gpa, bytes);
            defer e.deinit(gpa);
        },
        .stl => try checkMesh(gpa, try zenity.stl.read(gpa, bytes)),
        .ply => try checkMesh(gpa, try zenity.ply.read(gpa, bytes)),
        .obj => {
            const m = try zenity.obj.read(gpa, bytes, .{ .files = files.files() });
            defer m.deinit(gpa);
            try checkModel(gpa, &m);
        },
        .gltf => {
            const m = try zenity.gltf.read(gpa, bytes, .{ .files = files.files() });
            defer m.deinit(gpa);
            try checkModel(gpa, &m);
        },
        .font => {
            const f = try zenity.Font.fromTrueType(gpa, bytes, .{ .size = 24 });
            defer f.deinit(gpa);
            for (f.font.glyphs) |g| if (!std.math.isFinite(g.advance)) return error.WrongResult;
        },
        .wav => {
            const s = try zenity.wav.read(gpa, bytes);
            defer s.deinit(gpa);
            s.validate() catch return error.WrongResult;
            for (s.samples) |v| if (!std.math.isFinite(v)) return error.WrongResult;
        },
        .scene => {
            const text = try gpa.dupeSentinel(u8, bytes, 0);
            defer gpa.free(text);
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            var diagnostics: std.zon.parse.Diagnostics = undefined;
            const file = try zenity.scene_file.parse(gpa, arena.allocator(), text, &diagnostics);
            const l = try zenity.scene_file.load(gpa, file, files.files());
            defer l.deinit(gpa);
            for (l.scene.instances) |i| i.mesh.validate() catch return error.WrongResult;
        },
    }
}

fn checkMesh(gpa: Allocator, mesh: zenity.Mesh) !void {
    defer mesh.deinit(gpa);
    mesh.validate() catch return error.WrongResult;
}

fn checkModel(gpa: Allocator, m: *const zenity.Model) !void {
    for (m.meshes) |mesh| mesh.validate() catch return error.WrongResult;
    for (m.materials) |material| material.validate() catch return error.WrongResult;
    // Goes through nodes, skins, morph targets and animations.
    var actor: zenity.Actor = try .init(gpa, m);
    defer actor.deinit(gpa);
    for (m.clips) |c| {
        actor.sample(c, 0.3);
        actor.update();
    }
    const placed = try m.place(gpa, .{});
    placed.deinit(gpa);
}

/// The bytes with a few changes, of kinds that tend to matter.
fn damage(gpa: Allocator, random: std.Random, bytes: []const u8, keep: bool) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, bytes);
    if (keep) return out.toOwnedSlice(gpa);
    // Headers matter most, and are at the start.
    const reach = if (random.boolean()) @min(out.items.len, 200) else out.items.len;
    for (0..random.intRangeAtMost(usize, 1, 6)) |_| {
        if (out.items.len == 0) break;
        const at = random.uintLessThan(usize, @min(out.items.len, @max(1, reach)));
        const rest = out.items[at..];
        const some = @min(rest.len, random.intRangeAtMost(usize, 1, 40));
        switch (random.uintLessThan(u32, 9)) {
            0 => rest[0] ^= @as(u8, 1) << random.int(u3),
            1 => rest[0] = random.int(u8),
            2 => rest[0] = ([_]u8{ 0, 1, 0x7f, 0x80, 0xff, '0', '9', '-', '.', '"', '{', '}', '[', ']', ' ', '\n' })[random.uintLessThan(usize, 16)],
            3 => if (rest.len >= 4) {
                const numbers = [_]u32{ 0, 1, 0x7fffffff, 0x80000000, 0xffffffff, 0xfffffffe, 0x7fc00000, 0x7f800000, 0x10000, @truncate(out.items.len) };
                std.mem.writeInt(u32, rest[0..4], numbers[random.uintLessThan(usize, numbers.len)], if (random.boolean()) .little else .big);
            },
            4 => out.replaceRangeAssumeCapacity(at, some, &.{}),
            5 => {
                const copy = try gpa.dupe(u8, rest[0..some]);
                defer gpa.free(copy);
                try out.insertSlice(gpa, random.uintAtMost(usize, out.items.len), copy);
            },
            6 => if (random.uintLessThan(u32, 4) == 0) out.shrinkRetainingCapacity(at),
            // Another number in a text.
            7, 8 => if (std.mem.indexOfAny(u8, rest, "0123456789")) |digit| {
                const from = at + digit;
                const len = std.mem.indexOfNone(u8, out.items[from..], "0123456789.") orelse out.items.len - from;
                const numbers = [_][]const u8{ "0", "1", "-1", "2", "3", "255", "65535", "65536", "4294967295", "4294967296", "2147483647", "18446744073709551615", "99999999999999999999999", "1e30", "1e-30", "1e999", "-0", "nan", "inf", "0.5", "5121", "5123", "5125", "5126" };
                try out.replaceRange(gpa, from, len, numbers[random.uintLessThan(usize, numbers.len)]);
            },
            else => unreachable,
        }
    }
    return out.toOwnedSlice(gpa);
}

const triangle_obj = "mtllib a.mtl\nv 0 0 0\nv 1 0 0\nv 0 1 0\nvt 0 0\nvt 1 0\nvt 0 1\nvn 0 0 1\nusemtl red\nf 1/1/1 2/2/1 3/3/1\n";

const animated =
    \\{ "asset": {"version": "2.0"}, "nodes": [{"mesh": 0, "skin": 0, "weights": [0.5]}, {"children": [2]}, {"rotation": [0, 0, 0, 1]}],
    \\  "meshes": [{"primitives": [{"attributes": {"POSITION": 0, "JOINTS_0": 1, "WEIGHTS_0": 2}, "targets": [{"POSITION": 5}], "material": 0}]}],
    \\  "materials": [{"pbrMetallicRoughness": {"baseColorTexture": {"index": 0}, "metallicFactor": 0.5}, "alphaMode": "MASK", "alphaCutoff": 0.5}],
    \\  "textures": [{"source": 0, "sampler": 0}], "samplers": [{"wrapS": 33071}], "images": [{"uri": "a.png"}],
    \\  "skins": [{"joints": [1, 2]}], "cameras": [{"type": "perspective", "perspective": {"yfov": 0.6, "znear": 0.1}}],
    \\  "animations": [{"name": "slide", "samplers": [{"input": 3, "output": 4}, {"input": 3, "output": 3, "interpolation": "STEP"}],
    \\    "channels": [{"sampler": 0, "target": {"node": 2, "path": "translation"}}, {"sampler": 1, "target": {"node": 0, "path": "weights"}}]}],
    \\  "accessors": [
    \\    {"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"},
    \\    {"bufferView": 0, "byteOffset": 36, "componentType": 5121, "count": 3, "type": "VEC4"},
    \\    {"bufferView": 0, "byteOffset": 48, "componentType": 5126, "count": 3, "type": "VEC4"},
    \\    {"bufferView": 0, "byteOffset": 96, "componentType": 5126, "count": 2, "type": "SCALAR"},
    \\    {"bufferView": 0, "byteOffset": 104, "componentType": 5126, "count": 2, "type": "VEC3"},
    \\    {"componentType": 5126, "count": 3, "type": "VEC3", "sparse": {"count": 2, "indices": {"bufferView": 0, "byteOffset": 128, "componentType": 5121}, "values": {"bufferView": 0, "byteOffset": 0}}}],
    \\  "bufferViews": [{"buffer": 0, "byteLength": 132}],
    \\  "buffers": [{"byteLength": 132, "uri": "data:application/octet-stream;base64,
;

/// Small files of every kind, some made by the engine's own writers.
fn addExamples(a: Allocator, seeds: *std.ArrayList(Seed)) !void {
    inline for (.{ "full", "gray", "progressive", "progressive_restart", "quarter", "rgb" }) |name| {
        try seeds.append(a, .{ .kind = .image, .bytes = @embedFile(name ++ ".jpg") });
    }
    inline for (.{ "gray16", "gray1_interlaced", "gray2_key", "gray_alpha8", "palette1_alpha", "palette4", "rgb16_interlaced", "rgb8", "rgba8", "rgb_key" }) |name| {
        try seeds.append(a, .{ .kind = .image, .bytes = @embedFile(name ++ ".png") });
    }
    try seeds.append(a, .{ .kind = .obj, .bytes = triangle_obj });
    // As the library that the obj file names, this is read as one.
    for ([_][]const u8{
        "qoif\x00\x00\x00\x05\x00\x00\x00\x02\x04\x00\xfe\x0a\x14\x1e\xc1\x7b\xaa\x9a\xff\x01\x02\x03\x04\x08\x09\xc0\xc0\x00\x00\x00\x00\x00\x00\x00\x01",
        "\x00\x01\x01\x00\x00\x02\x00\x18\x00\x00\x00\x00\x02\x00\x02\x00\x08\x20\x00\x00\xff\x00\xff\x00\x00\x01\x01\x00",
        "\x00\x00\x0a\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x02\x00\x20\x08\x82\x00\x00\xff\x09\x00\xff\x00\x00\x08",
        "BM" ++ @as([8]u8, @splat(0)) ++ "\x46\x00\x00\x00\x28\x00\x00\x00\x02\x00\x00\x00\x02\x00\x00\x00\x01\x00\x04\x00\x02\x00\x00\x00" ++ @as([12]u8, @splat(0)) ++ "\x04" ++ @as([7]u8, @splat(0)) ++ "\x01\x02\x03\x04\x01\x02\x03\x04\x01\x02\x03\x04\x01\x02\x03\x04" ++ "\x02\x12\x00\x00\x00\x02\x01\x01\x00\x03\x12\x30\x00\x01",
        "BM" ++ @as([8]u8, @splat(0)) ++ "\x42\x00\x00\x00\x28\x00\x00\x00\x02\x00\x00\x00\xff\xff\xff\xff\x01\x00\x10\x00\x03" ++ @as([23]u8, @splat(0)) ++ "\x00\xf8\x00\x00\xe0\x07\x00\x00\x1f\x00\x00\x00\x12\x34\x56\x78",
    }) |bytes| try seeds.append(a, .{ .kind = .image, .bytes = bytes });
    try seeds.append(a, .{ .kind = .obj, .bytes = "mtllib a.mtl\nnewmtl red\nKd 1 0 0\nmap_Kd -s 1 1 1 a.png\nd 0.5\nNs 20\nv 0 0 0\nv 1 0 0\nv 1 1 0\nv 0.1 0.2 0\nusemtl red\nf 1 2 3 4\nf -1 -2 -3\n" });

    const ball = try zenity.shapes.sphere(a, .{ .segments = 6, .rings = 4 });
    var stl: Io.Writer.Allocating = .init(a);
    try zenity.stl.write(&stl.writer, ball);
    try seeds.append(a, .{ .kind = .stl, .bytes = stl.written() });
    try seeds.append(a, .{ .kind = .stl, .bytes = "solid x\nfacet normal 0 0 1\nouter loop\nvertex 0 0 0\nvertex 1 0 0\nvertex 0 1 0\nendloop\nendfacet\nendsolid x\n" });
    const ply_header = "element vertex 4\nproperty float x\nproperty float y\nproperty float z\nproperty uchar red\nelement face 1\nproperty list uchar int vertex_indices\nend_header\n";
    try seeds.append(a, .{ .kind = .ply, .bytes = "ply\nformat ascii 1.0\n" ++ ply_header ++ "0 0 0 9\n1 0 0 9\n1 1 0 9\n0.2 0.3 0 9\n4 0 1 2 3\n" });
    const corners = comptime blk: {
        var out: []const u8 = "";
        for ([_][3]f32{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0.2, 0.3, 0 } }) |p| {
            const b: [12]u8 = @bitCast(p);
            out = out ++ b ++ "\x09";
        }
        break :blk out ++ "\x04" ++ "\x00\x00\x00\x00\x01\x00\x00\x00\x02\x00\x00\x00\x03\x00\x00\x00";
    };
    try seeds.append(a, .{ .kind = .ply, .bytes = "ply\nformat binary_little_endian 1.0\n" ++ ply_header ++ corners });

    const checks: zenity.Texture = .{ .width = 2, .height = 2, .pixels = &.{ .{ 255, 0, 0, 255 }, .{ 0, 255, 0, 255 }, .{ 0, 0, 255, 255 }, .{ 9, 9, 9, 9 } } };
    const tiles: zenity.Material = .{ .shading = .physical, .color_texture = &checks, .alpha = .blend };
    const model: zenity.Model = try .fromInstances(a, &.{ .{ .mesh = &ball, .material = &tiles }, .{ .mesh = &zenity.meshes.cube, .transform = .{ .translation = .init(1, 2, 3) } } });
    var glb: Io.Writer.Allocating = .init(a);
    try zenity.glb.write(a, &glb.writer, model);
    try seeds.append(a, .{ .kind = .gltf, .bytes = glb.written() });

    var binary: [132]u8 = @splat(0);
    const floats = struct {
        fn put(to: []u8, values: []const f32) void {
            for (values, 0..) |v, i| std.mem.writeInt(u32, to[4 * i ..][0..4], @bitCast(v), .little);
        }
    };
    floats.put(binary[0..36], &.{ 0, 0, 0, 1, 0, 0, 0, 1, 0 });
    binary[36 + 5] = 1;
    floats.put(binary[48..96], &.{ 1, 0, 0, 0, 0.5, 0.5, 0, 0, 1, 0, 0, 0 });
    floats.put(binary[96..128], &.{ 0, 1, 0, 0, 0, 1, 2, 3 });
    binary[128..132].* = .{ 1, 2, 0, 0 };
    var text: [std.base64.standard.Encoder.calcSize(132)]u8 = undefined;
    try seeds.append(a, .{ .kind = .gltf, .bytes = try std.mem.concat(a, u8, &.{ animated, std.base64.standard.Encoder.encode(&text, &binary), "\"}] }" }) });

    var wav: Io.Writer.Allocating = .init(a);
    try zenity.wav.write(&wav.writer, .{ .rate = 8000, .channels = 2, .samples = &@as([40]f32, @splat(0.5)) });
    try seeds.append(a, .{ .kind = .wav, .bytes = wav.written() });
    // Rows of 8 with separate channels, and one of single pixels.
    const run = "\x02\x02\x00\x08" ++ "\x88\x40\x88\x40\x88\x40" ++ "\x08\x80\x81\x82\x83\x80\x80\x80\x80";
    try seeds.append(a, .{ .kind = .hdr, .bytes = "#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 4 +X 8\n" ++ run ++ run ++ run ++ run });
    try seeds.append(a, .{ .kind = .scene, .bytes =
        \\.{ .camera = .{ .position = .{ 0, 2, 5 }, .fov_y = 40 }, .ambient = .{ 1, 1, 1 }, .finish = .{ .bloom = 0.1, .tone_mapping = .filmic },
        \\ .light = .{ .direction = .{ -1, -2, -1 }, .shadow = 10 }, .surroundings = .{ .file = "a.png" },
        \\ .materials = .{ .{ .name = "x", .alpha = .{ .cutout = 0.4 }, .color_texture = "a.png" } },
        \\ .objects = .{ .{ .shape = .{ .sphere = .{ .segments = 8, .rings = 4 } }, .material = "x" }, .{ .shape = .{ .torus = .{ .segments = 5 } } }, .{ .shape = .{ .model = "a.obj" } }, .{ .shape = .cube, .rotation = .{ 1, 2, 3 } } } }
    });
}

test "a short run" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var seeds: std.ArrayList(Seed) = .empty;
    try addExamples(arena.allocator(), &seeds);
    for (0..40 * seeds.items.len) |case| try runCase(std.testing.io, seeds.items, case);
}
