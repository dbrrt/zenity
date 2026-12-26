//! Which point lights can reach which part of what a camera sees, so that each surface only looks at a few of
//! many. The view is cut into columns, rows and slices; slices are thicker further away. The GPU uses `words` as
//! it is; shader.wgsl has a copy of `cellOf`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("math.zig");
const Vec3 = math.Vec3;
const scene_mod = @import("scene.zig");
const LightGrid = @This();

/// For each cell where its lights start in `words`, and where those of the last one end. Then the lights that
/// reach everywhere, up to where those of the first cell start, and then those of each cell. Lights are indices.
words: std.ArrayList(u32) = .empty,
matrix: math.Mat4 = undefined,
perspective: bool = true,
/// From the binary logarithm of the distance to the slice. Unused without perspective.
scale: f32 = 0,
offset: f32 = 0,

pub const columns = 16;
pub const rows = 8;
pub const slices = 16;
pub const cells = columns * rows * slices;

pub fn deinit(g: *LightGrid, gpa: Allocator) void {
    g.words.deinit(gpa);
}

/// `camera` must be valid, and so must `lights`. Reuses memory.
pub fn fill(g: *LightGrid, gpa: Allocator, camera: scene_mod.Camera, aspect: f32, lights: []const scene_mod.PointLight) (Allocator.Error || error{InvalidCamera})!void {
    g.matrix = try camera.viewProjection(aspect);
    g.perspective = camera.orthographic_height == null;
    if (g.perspective) {
        g.scale = slices / @max(1e-4, @log2(camera.far / camera.near));
        g.offset = -@log2(camera.near) * g.scale;
    }
    const view: View = .init(camera, aspect);

    // Count, then find where each cell starts, then write.
    try g.words.resize(gpa, cells + 1);
    @memset(g.words.items, 0);
    var everywhere: u32 = 0;
    for (lights) |l| {
        if (std.math.isInf(l.range)) everywhere += 1 else g.visit(view, l, null);
    }
    var next: u32 = cells + 1 + everywhere;
    for (g.words.items[0..cells]) |*w| {
        const count = w.*;
        w.* = next;
        next += count;
    }
    g.words.items[cells] = next;
    try g.words.resize(gpa, next);
    var to: u32 = cells + 1;
    for (lights, 0..) |l, i| {
        if (std.math.isInf(l.range)) {
            g.words.items[to] = @intCast(i);
            to += 1;
        } else g.visit(view, l, @intCast(i));
    }
    // Writing has moved each start to the next one.
    const starts = g.words.items[0 .. cells + 1];
    std.mem.copyBackwards(u32, starts[1..], starts[0..cells]);
    starts[0] = cells + 1 + everywhere;
}

/// Those that reach everywhere, and those that may reach `position`.
pub fn at(g: *const LightGrid, position: Vec3) [2][]const u32 {
    const w = g.words.items;
    const cell = g.cellOf(position);
    return .{ w[cells + 1 .. w[0]], w[w[cell]..w[cell + 1]] };
}

fn cellOf(g: *const LightGrid, position: Vec3) usize {
    const c = g.matrix.mulVec(.init(position.x, position.y, position.z, 1));
    const w = @max(c.w, 1e-30);
    const depth = if (g.perspective) @log2(w) * g.scale + g.offset else c.z * slices;
    return cellAt(whole((c.x / w * 0.5 + 0.5) * columns, columns), whole((0.5 - c.y / w * 0.5) * rows, rows), whole(depth, slices));
}

fn cellAt(column: usize, row: usize, slice: usize) usize {
    return (slice * rows + row) * columns + column;
}

/// Also turns NaN into 0.
fn whole(v: f32, count: usize) usize {
    return @intFromFloat(@min(@as(f32, @floatFromInt(count - 1)), @max(0, v)));
}

const View = struct {
    position: Vec3,
    /// Right, up and forward.
    axes: [3]Vec3,
    /// Half the size of the view. With perspective, at a distance of 1.
    half: [2]f32,
    near: f32,
    far: f32,

    fn init(c: scene_mod.Camera, aspect: f32) View {
        const forward = c.target.sub(c.position).normalize();
        const right = forward.cross(c.up.normalize()).normalize();
        const height = if (c.orthographic_height) |h| h / 2 else @tan(c.fov_y / 2);
        return .{ .position = c.position, .axes = .{ right, right.cross(forward), forward }, .half = .{ height * aspect, height }, .near = c.near, .far = c.far };
    }
};

/// Finds the cells that a light may reach. Without `index` it counts them, otherwise it writes `index`.
fn visit(g: *LightGrid, view: View, l: scene_mod.PointLight, index: ?u32) void {
    var center = l.position;
    var radius = l.range;
    if (l.cone) |c| {
        // The smallest ball around a cone.
        const cos = @cos(c.outer_angle);
        const wide = c.outer_angle > std.math.pi / 4.0;
        const along = l.range * if (wide) cos else 0.5 / cos;
        center = center.add(c.direction.normalize().scale(along));
        radius = if (wide) l.range * @sin(c.outer_angle) else along;
    }
    const from_eye = center.sub(view.position);
    // Leaves room for rounding, here and in `cellOf`.
    radius = radius * 1.001 + 1e-4 * from_eye.maxAbs();
    const p = [3]f32{ from_eye.dot(view.axes[0]), from_eye.dot(view.axes[1]), from_eye.dot(view.axes[2]) };
    if (p[2] + radius < view.near or p[2] - radius > view.far) return;
    const first = g.sliceOf(view, p[2] - radius) -| 1;
    const last: usize = @min(slices - 1, g.sliceOf(view, p[2] + radius) + 1);
    for (first..last + 1) |slice| {
        // Slightly more than the slice, for rounding.
        const start = g.startOf(view, slice);
        const end = g.startOf(view, slice + 1);
        const slack = 1e-3 * @max(@abs(start), @abs(end));
        const gap = @max(0, @max(start - slack - p[2], p[2] - end - slack));
        if (gap > radius) continue;
        // The ball is thinner where it leaves the slice that its middle is in.
        const r = @sqrt(radius * radius - gap * gap);
        var limits: [2][2]usize = undefined;
        for (&limits, p[0..2], view.half, [2]f32{ columns, rows }) |*limit, middle, half, count| {
            const a, const b = if (g.perspective)
                .{ @min((middle - r) / start, (middle - r) / end), @max((middle + r) / start, (middle + r) / end) }
            else
                .{ middle - r, middle + r };
            const low = (a / half * 0.5 + 0.5) * count - 0.01;
            const high = (b / half * 0.5 + 0.5) * count + 0.01;
            if (!(high >= 0 and low <= count)) break;
            limit.* = .{ whole(low, @intFromFloat(count)), whole(high, @intFromFloat(count)) };
        } else for (rows - 1 - limits[1][1]..rows - limits[1][0]) |row| for (limits[0][0]..limits[0][1] + 1) |column| {
            const word = &g.words.items[cellAt(column, row, slice)];
            if (index) |i| g.words.items[word.*] = i;
            word.* += 1;
        };
    }
}

fn sliceOf(g: *const LightGrid, view: View, distance: f32) usize {
    if (!g.perspective) return whole((distance - view.near) / (view.far - view.near) * slices, slices);
    return whole(@log2(@max(distance, view.near)) * g.scale + g.offset, slices);
}

/// The distance at which a slice starts.
fn startOf(g: *const LightGrid, view: View, slice: usize) f32 {
    const s: f32 = @floatFromInt(slice);
    return if (g.perspective) @exp2((s - g.offset) / g.scale) else view.near + (view.far - view.near) * s / slices;
}

const testing = std.testing;

test "each place finds every light that reaches it, and few others" {
    var prng: std.Random.DefaultPrng = .init(5);
    const random = prng.random();
    const around = struct {
        fn around(rng: std.Random, size: f32) Vec3 {
            return .init((rng.float(f32) * 2 - 1) * size, (rng.float(f32) * 2 - 1) * size, (rng.float(f32) * 2 - 1) * size);
        }
    }.around;
    var lights: [300]scene_mod.PointLight = undefined;
    for (&lights, 0..) |*l, i| l.* = .{
        .position = around(random, 30),
        .range = if (i % 100 == 7) std.math.inf(f32) else 0.5 + 5 * random.float(f32),
        .cone = if (i % 3 == 0) .{ .direction = around(random, 1), .outer_angle = 0.1 + 1.4 * random.float(f32) } else null,
    };
    var grid: LightGrid = .{};
    defer grid.deinit(testing.allocator);
    for ([_]scene_mod.Camera{
        .{ .position = .init(20, 10, 20) },
        .{ .position = .init(0, 0, 1), .near = 0.01, .far = 1000, .fov_y = 2 },
        .{ .position = .init(0, 20, 1), .orthographic_height = 20, .near = -20 },
    }) |camera| {
        try grid.fill(testing.allocator, camera, 1.5, &lights);
        const inverse = grid.matrix;
        var looked: usize = 0;
        var seen: usize = 0;
        for (0..20000) |_| {
            const p = around(random, 30);
            const c = inverse.mulVec(.init(p.x, p.y, p.z, 1));
            if (@max(@abs(c.x), @abs(c.y)) > c.w or c.z < 0 or c.z > c.w) continue;
            seen += 1;
            const everywhere, const here = grid.at(p);
            try testing.expectEqual(3, everywhere.len);
            try testing.expect(std.sort.isSorted(u32, here, {}, std.sort.asc(u32)));
            looked += here.len;
            for (lights, 0..) |l, i| {
                const offset = p.sub(l.position);
                const reached = offset.length() < l.range and if (l.cone) |k| k.strength(offset.normalize()) > 0 else true;
                if (reached and !std.math.isInf(l.range)) try testing.expect(std.mem.indexOfScalar(u32, here, @intCast(i)) != null);
            }
        }
        try testing.expect(seen > 500);
        try testing.expect(looked < seen * 30);
    }
}

test "no lights, and more than are visible" {
    var grid: LightGrid = .{};
    defer grid.deinit(testing.allocator);
    const camera: scene_mod.Camera = .{ .position = .init(0, 0, 5) };
    try grid.fill(testing.allocator, camera, 1, &.{});
    try testing.expectEqual(0, grid.at(.zero)[0].len + grid.at(.zero)[1].len);
    try grid.fill(testing.allocator, camera, 1, &.{.{ .position = .init(0, 0, 50), .range = 10 }});
    try testing.expectEqual(cells + 1, grid.words.items.len);
}
