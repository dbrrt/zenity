//! Prepares instances for a GPU in one pass: checks them, leaves out what cannot be seen, and packs
//! the rest. It runs for every instance on every frame, so it is written with vectors.

const std = @import("std");
const Allocator = std.mem.Allocator;
const geometry = @import("geometry.zig");
const math = @import("math.zig");
const scene_mod = @import("scene.zig");
const Instance = scene_mod.Instance;
const Material = scene_mod.Material;
const Mesh = scene_mod.Mesh;
const View = @import("arrange.zig").View;

const F4 = @Vector(4, f32);

/// What the vertex shader reads for each instance.
pub const Packed = extern struct {
    translation: [3]f32,
    scale: [3]f32,
    small: Small,

    pub const Small = extern struct {
        /// Of length 32767.
        rotation: [4]i16,
        /// Half floats, of which the last is not used.
        color: [4]u16,
    };

    /// The instance must be valid.
    pub fn init(instance: *const Instance) Packed {
        const t = &instance.transform;
        const q: F4 = .{ t.rotation.x, t.rotation.y, t.rotation.z, t.rotation.w };
        return .{
            .translation = .{ t.translation.x, t.translation.y, t.translation.z },
            .scale = .{ t.scale.x, t.scale.y, t.scale.z },
            .small = shrink(q, sum(q * q), .{ instance.color.x, instance.color.y, instance.color.z, 0 }),
        };
    }

    fn shrink(q: F4, squared: f32, color: F4) Small {
        const v = q * @as(F4, @splat(32767 / @sqrt(squared)));
        // Rounds halves away from zero.
        const half = @select(f32, v < @as(F4, @splat(0)), @as(F4, @splat(-0.5)), @as(F4, @splat(0.5)));
        // Rounding errors may make the longest component a little too long.
        const rotation: @Vector(4, i32) = @intFromFloat(smaller(v + half, @splat(32767)));
        // One shuffle takes the lower halves of all eight numbers.
        const all: @Vector(16, u16) = @bitCast(@as([2]@Vector(4, u32), .{ @bitCast(rotation), halves(color) }));
        return math.sameBytes(Small, @shuffle(u16, all, undefined, [8]i32{ 0, 2, 4, 6, 8, 10, 12, 14 }));
    }
};

/// The content of `Packed` in registers.
const Pieces = extern struct {
    a: [4]u32 align(4),
    b: [4]u32 align(4),
    c: u64 align(4),

    fn init(translation: F4, scale: F4, small: Packed.Small) Pieces {
        const ends: @Vector(2, u64) = math.sameBytes(@Vector(2, u64), small);
        const wide: F4 = math.sameBytes(F4, small);
        return .{
            .a = @bitCast(@shuffle(f32, translation, scale, [4]i32{ 0, 1, 2, -1 })),
            .b = @bitCast(@shuffle(f32, scale, wide, [4]i32{ 1, 2, -1, -2 })),
            .c = ends[1],
        };
    }

    comptime {
        std.debug.assert(@sizeOf(Pieces) == @sizeOf(Packed));
    }
};

fn sum(v: F4) f32 {
    const pairs = v + @shuffle(f32, v, undefined, [4]i32{ 2, 3, 0, 1 });
    return pairs[0] + pairs[1];
}

/// Unlike `@min`, one instruction in WebAssembly, because it does not care about NaN.
fn smaller(a: F4, b: F4) F4 {
    return @select(f32, a < b, a, b);
}

fn longest(v: F4) f32 {
    const xy = if (v[0] > v[1]) v[0] else v[1];
    return if (xy > v[2]) xy else v[2];
}

/// The nearest 16 bit floats of numbers that are not negative.
fn halves(v: F4) @Vector(4, u32) {
    // Dividing moves the exponent to where the smaller format has it, also for its tiny numbers.
    const moved = smaller(v, @splat(65504)) * @as(F4, @splat(0x1p-112));
    return (@as(@Vector(4, u32), @bitCast(moved)) + @as(@Vector(4, u32), @splat(0x1000))) >> @splat(13);
}

/// Consecutive instances that one draw call can cover.
pub const Run = struct {
    mesh: *const Mesh,
    material: ?*const Material,
    /// Turned inside out by its scale, which reverses the winding.
    mirrored: bool,
    first: u32,
    count: u32,
};

/// Keeps its memory between frames, and knows what changes from one to the next.
pub const Gatherer = struct {
    /// The solid ones in their original order, then blended ones from far to near.
    instances: std.ArrayList(Packed) = .empty,
    /// Cover `instances` in order.
    runs: std.ArrayList(Run) = .empty,
    solid_runs: usize = 0,
    blended: std.ArrayList(Blended) = .empty,
    /// One for each `block` of instances, whether some differ from the GPU's copy.
    changed: std.ArrayList(bool) = .empty,
    /// The GPU has a copy of this many, apart from those that changed.
    copied: usize = 0,

    pub const block = 256;

    const Blended = struct { distance: f32, instance: *const Instance, mirrored: bool };

    pub fn deinit(g: *Gatherer, gpa: Allocator) void {
        g.instances.deinit(gpa);
        g.runs.deinit(gpa);
        g.blended.deinit(gpa);
        g.changed.deinit(gpa);
        g.* = undefined;
    }

    /// `known` tells about meshes and materials, and refuses those that cannot be used:
    /// `mesh(*const Mesh) !Sphere` and `material(?*const Material) !void`. Without `blends`, blended
    /// instances are left out.
    pub fn gather(g: *Gatherer, gpa: Allocator, view: View, known: anytype, instances: []const Instance, blends: bool) !void {
        g.runs.clearRetainingCapacity();
        g.blended.clearRetainingCapacity();
        // The old content stays, to compare with.
        try g.instances.ensureTotalCapacity(gpa, instances.len);
        const blocks = std.math.divCeil(usize, g.instances.capacity, block) catch unreachable;
        try g.changed.appendNTimes(gpa, false, blocks -| g.changed.items.len);

        const planes: Planes = .init(view.frustum);
        const zero: F4 = @splat(0);
        var mesh: ?*const Mesh = null;
        var sphere: geometry.Sphere = undefined;
        // As most are.
        var centred = false;
        var material: ?*const Material = null;
        var blend = false;
        var run: ?Run = null;
        var count: u32 = 0;

        for (instances) |*instance| {
            if (instance.mesh != mesh) {
                sphere = try known.mesh(instance.mesh);
                centred = sphere.center.maxAbs() == 0;
                mesh = instance.mesh;
            }
            if (instance.material != material) {
                try known.material(instance.material);
                material = instance.material;
                blend = if (material) |m| m.alpha.mixes() else false;
            }

            const t = &instance.transform;
            const q: F4 = .{ t.rotation.x, t.rotation.y, t.rotation.z, t.rotation.w };
            const p: F4 = .{ t.translation.x, t.translation.y, t.translation.z, 0 };
            const s: F4 = .{ t.scale.x, t.scale.y, t.scale.z, 0 };
            const c: F4 = .{ instance.color.x, instance.color.y, instance.color.z, 0 };
            const squared = sum(q * q);
            // Only finite numbers give zero when multiplied by zero.
            const finite = @reduce(.And, p * zero + s * zero + q * zero == zero);
            if (!finite or !(squared >= std.math.floatMin(f32) and squared <= std.math.floatMax(f32))) return error.InvalidTransform;
            if (!@reduce(.And, c * zero == zero) or @reduce(.Or, c < zero)) return error.InvalidColor;

            const placed: geometry.Sphere = if (centred)
                .{ .center = t.translation, .radius = sphere.radius * longest(@abs(s)) }
            else
                t.applySphere(sphere);
            if (!planes.overlap(placed)) continue;
            const mirrored = (s[0] < 0) != ((s[1] < 0) != (s[2] < 0));
            if (blend) {
                if (blends) try g.blended.append(gpa, .{
                    .distance = placed.center.sub(view.position).dot(view.forward),
                    .instance = instance,
                    .mirrored = mirrored,
                });
                continue;
            }
            if (run == null or run.?.mesh != instance.mesh or run.?.material != material or run.?.mirrored != mirrored) {
                if (run) |r| try g.endRun(gpa, r, count);
                run = .{ .mesh = instance.mesh, .material = material, .mirrored = mirrored, .first = count, .count = 0 };
            }
            g.put(count, .init(p, s, Packed.shrink(q, squared, c)));
            count += 1;
        }
        if (run) |r| try g.endRun(gpa, r, count);
        g.solid_runs = g.runs.items.len;

        // Stable, so that objects at the same distance do not swap from frame to frame.
        std.sort.block(Blended, g.blended.items, {}, struct {
            fn farther(_: void, a: Blended, b: Blended) bool {
                return a.distance > b.distance;
            }
        }.farther);
        run = null;
        for (g.blended.items) |b| {
            const i = b.instance;
            if (run == null or run.?.mesh != i.mesh or run.?.material != i.material or run.?.mirrored != b.mirrored) {
                if (run) |r| try g.endRun(gpa, r, count);
                run = .{ .mesh = i.mesh, .material = i.material, .mirrored = b.mirrored, .first = count, .count = 0 };
            }
            const packed_one: Packed = .init(i);
            g.put(count, math.sameBytes(Pieces, packed_one));
            count += 1;
        }
        if (run) |r| try g.endRun(gpa, r, count);
        g.instances.items.len = count;
    }

    fn put(g: *Gatherer, i: u32, new: Pieces) void {
        const old: *align(4) Pieces = @ptrCast(&g.instances.allocatedSlice()[i]);
        const old_a: @Vector(4, u32) = old.a;
        const new_a: @Vector(4, u32) = new.a;
        const old_b: @Vector(4, u32) = old.b;
        const new_b: @Vector(4, u32) = new.b;
        const differs = (old_a ^ new_a) | (old_b ^ new_b);
        if (i >= g.copied or @reduce(.Or, differs) != 0 or old.c != new.c) {
            old.* = new;
            g.changed.items[i / block] = true;
        }
    }

    /// The next piece of `instances` that the GPU needs, and where it starts. After the last one,
    /// the GPU has them all. Null if there is none.
    pub fn nextChange(g: *Gatherer) ?struct { usize, []const Packed } {
        const all = g.instances.items;
        const used = g.changed.items[0 .. std.math.divCeil(usize, all.len, block) catch unreachable];
        const first = std.mem.indexOfScalar(bool, used, true) orelse {
            g.copied = @max(g.copied, all.len);
            return null;
        };
        var end = first;
        while (end < used.len and used[end]) : (end += 1) used[end] = false;
        const from = first * block;
        // Those after the end may have changed too, and may be used again.
        return .{ from, g.instances.allocatedSlice()[from..@min(@max(all.len, g.copied), end * block)] };
    }

    /// The GPU's copy is gone.
    pub fn forgetCopy(g: *Gatherer) void {
        g.copied = 0;
        @memset(g.changed.items, true);
    }

    fn endRun(g: *Gatherer, gpa: Allocator, run: Run, end: u32) Allocator.Error!void {
        var ended = run;
        ended.count = end - run.first;
        try g.runs.append(gpa, ended);
    }
};

/// The sides of a view, arranged so that one operation deals with four of them.
const Planes = struct {
    x: [2]F4,
    y: [2]F4,
    z: [2]F4,
    distance: [2]F4,

    fn init(f: geometry.Frustum) Planes {
        // Two are there twice, because there are six.
        var out: Planes = undefined;
        inline for (0..2) |half| inline for (0..4) |i| {
            const p = f.planes[@min(half * 4 + i, 5)];
            out.x[half][i] = p.normal.x;
            out.y[half][i] = p.normal.y;
            out.z[half][i] = p.normal.z;
            out.distance[half][i] = p.distance;
        };
        return out;
    }

    /// As `Frustum.overlapsSphere`.
    fn overlap(p: *const Planes, s: geometry.Sphere) bool {
        const x: F4, const y: F4, const z: F4 = .{ @splat(s.center.x), @splat(s.center.y), @splat(s.center.z) };
        const reach: F4 = @splat(-s.radius);
        const a = p.x[0] * x + p.y[0] * y + p.z[0] * z - p.distance[0] < reach;
        const b = p.x[1] * x + p.y[1] * y + p.z[1] * z - p.distance[1] < reach;
        return !(@reduce(.Or, a) or @reduce(.Or, b));
    }
};

const testing = std.testing;

const Known = struct {
    pub fn mesh(_: Known, m: *const Mesh) error{UnknownMesh}!geometry.Sphere {
        return if (m.vertices.len == 0) error.UnknownMesh else m.bounds();
    }
    pub fn material(_: Known, m: ?*const Material) error{ InvalidMaterial, InvalidTexture }!void {
        if (m) |given| try given.validate();
    }
};

test "half floats are the nearest ones" {
    var prng: std.Random.DefaultPrng = .init(3);
    const random = prng.random();
    for ([_]f32{ 1, 100, 1e-6, 3e-8, 60000 }) |size| for (0..200) |_| {
        const v: F4 = .{ random.float(f32) * size, random.float(f32) * size, 0, size };
        for (@as([4]u32, halves(v)), @as([4]f32, v)) |h, f| {
            const back: f32 = @as(f16, @bitCast(@as(u16, @intCast(h))));
            const best: f32 = @as(f16, @floatCast(f));
            try testing.expect(@abs(back - f) <= @abs(best - f));
        }
    };
    try testing.expectEqual(@as(u16, @bitCast(@as(f16, 65504))), @as(u16, @intCast(halves(@splat(1e30))[0])));
}

test "packed rotations are close to the original" {
    var prng: std.Random.DefaultPrng = .init(3);
    const random = prng.random();
    for (0..500) |i| {
        var q: [4]f32 = undefined;
        for (&q) |*v| v.* = random.float(f32) * 2 - 1;
        if (i < 4) {
            q = @splat(0);
            q[i] = -1e-15;
        }
        const instance: Instance = .{ .mesh = undefined, .transform = .{ .rotation = math.sameBytes(math.Quat, q) } };
        const got: Packed = .init(&instance);
        const length = @sqrt(q[0] * q[0] + q[1] * q[1] + q[2] * q[2] + q[3] * q[3]);
        for (q, got.small.rotation) |a, b| try testing.expectApproxEqAbs(a / length, @as(f32, @floatFromInt(b)) / 32767, 2e-5);
    }
}

test "gathers what arranging and splitting into runs gives" {
    const gpa = testing.allocator;
    const arrange = @import("arrange.zig");
    const Bounds = struct {
        pub fn get(_: @This(), m: *const Mesh) geometry.Sphere {
            return m.bounds();
        }
    };
    var prng: std.Random.DefaultPrng = .init(5);
    const random = prng.random();
    const all_meshes = [_]Mesh{ scene_mod.meshes.cube, scene_mod.meshes.plane, .{ .vertices = &.{.{ .position = .init(3, 1, 0), .normal = .zero }}, .triangles = &.{} } };
    const all_materials = [_]Material{ .{}, .{ .alpha = .blend, .opacity = 0.5 }, .{ .metallic = 1 } };
    var g: Gatherer = .{};
    defer g.deinit(gpa);
    var a: arrange.Arranger = .{};
    defer a.deinit(gpa);
    for (0..40) |round| {
        var instances: [60]Instance = undefined;
        for (&instances) |*i| i.* = .{
            .mesh = &all_meshes[if (random.float(f32) < 0.7) 0 else random.uintLessThan(usize, 3)],
            .material = if (random.float(f32) < 0.6) null else &all_materials[random.uintLessThan(usize, 3)],
            .color = .init(random.float(f32), 2, 0),
            .transform = .{
                .translation = .init(random.float(f32) * 20 - 10, random.float(f32) * 6 - 3, random.float(f32) * 30 - 20),
                .scale = .init(random.float(f32) * 2 - 0.3, 1, 1),
            },
        };
        const camera: scene_mod.Camera = .{ .position = .init(0, 1, 5) };
        const view = try camera.view(1.5);
        const blends = round % 2 == 0;
        try g.gather(gpa, view, Known{}, &instances, blends);
        const expected = try a.arrange(gpa, view, Bounds{}, &instances);
        const wanted = if (blends) expected.instances else expected.instances[0..expected.solid_count];
        try testing.expect(wanted.len > 5 and wanted.len < 60);
        try testing.expectEqual(wanted.len, g.instances.items.len);
        for (wanted, g.instances.items) |*w, got| try testing.expectEqual(Packed.init(w), got);
        var it: RunIterator = .{ .instances = wanted, .split = @intCast(expected.solid_count) };
        for (g.runs.items, 0..) |run, i| {
            if (i == g.solid_runs) try testing.expectEqual(expected.solid_count, run.first);
            try testing.expectEqualDeep(it.next(), run);
        }
        try testing.expectEqual(null, it.next());
    }
}

test "only what changed is sent" {
    const gpa = testing.allocator;
    const cube = scene_mod.meshes.cube;
    const view = try (scene_mod.Camera{ .position = .init(0, 0, 50) }).view(1);
    var prng: std.Random.DefaultPrng = .init(9);
    const random = prng.random();
    var instances: [2000]Instance = undefined;
    for (&instances, 0..) |*i, n| i.* = .{ .mesh = &cube, .transform = .{ .translation = .init(0, 0, @as(f32, @floatFromInt(n)) * 0.01) } };
    var g: Gatherer = .{};
    defer g.deinit(gpa);
    // Stands for the GPU's memory.
    var copy: [2000]Packed = undefined;
    var sent: usize = 0;
    for (0..60) |round| {
        const n: usize = if (round < 10) 1500 else if (round < 20) 700 else 100 + random.uintLessThan(usize, 1900);
        if (round > 0) {
            // The first ones leave the view now and then, which moves all others.
            if (round % 7 == 0) instances[random.uintLessThan(usize, 2000)].transform.translation.x = if (round % 2 == 0) 0 else 1000;
            instances[random.uintLessThan(usize, 2000)].color.x = random.float(f32);
        }
        const bad: Instance = .{ .mesh = &cube, .color = .splat(-1) };
        if (round % 5 == 4) {
            // A refused scene comes between, after some of it has been looked at.
            var broken = instances;
            broken[3].color.y = 9;
            broken[900] = bad;
            try testing.expectError(error.InvalidColor, g.gather(gpa, view, Known{}, &broken, true));
        }
        if (round == 30) {
            g.forgetCopy();
            copy = undefined;
        }
        try g.gather(gpa, view, Known{}, instances[0..n], true);
        sent = 0;
        while (g.nextChange()) |change| {
            @memcpy(copy[change[0]..][0..change[1].len], change[1]);
            sent += change[1].len;
        }
        try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(g.instances.items), std.mem.sliceAsBytes(copy[0..g.instances.items.len]));
        if (round == 0) try testing.expectEqual(1500, sent);
        if (round == 1) try testing.expect(sent <= Gatherer.block);
    }
}

test "refuses what is not valid, also outside the view" {
    const gpa = testing.allocator;
    const cube = scene_mod.meshes.cube;
    const far: @import("math.zig").Vec3 = .init(1000, 0, 0);
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    const empty: Mesh = .{ .vertices = &.{}, .triangles = &.{} };
    const cases = [_]struct { anyerror, Instance }{
        .{ error.InvalidTransform, .{ .mesh = &cube, .transform = .{ .translation = .init(nan, 0, 0) } } },
        .{ error.InvalidTransform, .{ .mesh = &cube, .transform = .{ .translation = far, .scale = .init(1, inf, 1) } } },
        .{ error.InvalidTransform, .{ .mesh = &cube, .transform = .{ .translation = far, .rotation = .{ .x = 0, .y = 0, .z = 0, .w = 0 } } } },
        .{ error.InvalidTransform, .{ .mesh = &cube, .transform = .{ .translation = far, .rotation = .{ .x = 1e30, .y = 0, .z = 0, .w = 0 } } } },
        .{ error.InvalidColor, .{ .mesh = &cube, .transform = .{ .translation = far }, .color = .init(0, -1, 0) } },
        .{ error.InvalidColor, .{ .mesh = &cube, .color = .init(0, 0, inf) } },
        .{ error.InvalidColor, .{ .mesh = &cube, .color = .init(nan, 0, 0) } },
        .{ error.UnknownMesh, .{ .mesh = &empty } },
        .{ error.InvalidMaterial, .{ .mesh = &cube, .material = &.{ .roughness = 2 } } },
    };
    var g: Gatherer = .{};
    defer g.deinit(gpa);
    const camera: scene_mod.Camera = .{ .position = .init(0, 1, 5) };
    for (cases) |c| try testing.expectError(c[0], g.gather(gpa, try camera.view(1), Known{}, &.{ .{ .mesh = &cube }, c[1] }, true));
    try g.gather(gpa, try camera.view(1), Known{}, &.{.{ .mesh = &cube }}, true);
    try testing.expectEqual(1, g.instances.items.len);
}

const RunIterator = @import("gpu.zig").RunIterator;
