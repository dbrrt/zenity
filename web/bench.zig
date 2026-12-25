//! zenity's side of the benchmark. bench.html describes the same scene to three.js.

const std = @import("std");
const zenity = @import("zenity");

comptime {
    zenity.web.exportApp(App);
}

const cube = zenity.meshes.cube;
var instances: []zenity.Instance = &.{};
var side: usize = 1;
var moving = true;
var use_batch = false;
var batch: ?zenity.web.Batch = null;

/// Returns false when out of memory.
/// Called once, before the first frame.
export fn bench_configure(count: usize, move: bool, batched: bool) bool {
    const gpa = std.heap.wasm_allocator;
    instances = gpa.alloc(zenity.Instance, count) catch return false;
    moving = move;
    use_batch = batched;
    side = 1;
    while (side * side * side < count) side += 1;
    const offset = @as(f32, @floatFromInt(side - 1)) / 2;
    for (instances, 0..) |*instance, i| {
        const x: f32 = @floatFromInt(i % side);
        const y: f32 = @floatFromInt(i / side % side);
        const z: f32 = @floatFromInt(i / (side * side));
        const c: f32 = @floatFromInt(i % 8);
        instance.* = .{
            .mesh = &cube,
            .transform = .{ .translation = .init((x - offset) * 2, (y - offset) * 2, (z - offset) * 2) },
            .color = .init(0.2 + 0.1 * c, 0.5, 0.9 - 0.1 * c),
        };
    }
    turn(1);
    return true;
}

fn turn(time: f32) void {
    for (instances, 0..) |*instance, i| {
        instance.transform.rotation = .fromAxisAngle(.init(0, 1, 0), time + @as(f32, @floatFromInt(i)) * 0.01);
    }
}

const App = struct {
    pub fn init(_: *App, _: std.mem.Allocator, renderer: *zenity.web.Renderer) !void {
        try renderer.addMesh(&cube);
    }

    pub fn frame(_: *App, renderer: *zenity.web.Renderer, f: zenity.web.Frame) !void {
        if (moving) turn(@floatCast(f.time));
        const s: f32 = @floatFromInt(side);
        if (use_batch and batch == null) batch = try renderer.createBatch(instances);
        try renderer.renderWithBatches(.{
            .camera = .{ .position = .init(s * 0.8, s * 1.2, s * 2.6), .far = s * 10 },
            .light = .{ .direction = .init(-0.5, -1, -0.7) },
            .ambient = .init(0.15, 0.15, 0.15),
            .background = .init(0.02, 0.02, 0.04),
            .instances = if (use_batch) &.{} else instances,
        }, if (batch) |b| &.{b} else &.{}, f);
    }
};
