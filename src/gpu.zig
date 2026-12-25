//! The parts of GPU rendering that do not talk to a GPU, so they can be tested anywhere.

const std = @import("std");
const math = @import("math.zig");
const geometry = @import("geometry.zig");
const Frustum = geometry.Frustum;
const Sphere = geometry.Sphere;
const scene_mod = @import("scene.zig");
const Instance = scene_mod.Instance;
const Mesh = scene_mod.Mesh;
const Vertex = scene_mod.Vertex;
const Scene = scene_mod.Scene;

/// Matches `Frame` in shader.wgsl.
pub const Uniforms = extern struct {
    view_proj: math.Mat4,
    ambient: math.Vec4,
    to_light: math.Vec4,
    light: math.Vec4,

    pub fn init(scene: Scene, aspect: f32) error{InvalidCamera}!Uniforms {
        const light: scene_mod.DirectionalLight = scene.light orelse .{ .direction = .zero, .color = .zero };
        return .{
            .view_proj = try scene.camera.viewProjection(aspect),
            .ambient = pad(scene.ambient),
            .to_light = pad(light.direction.normalize().scale(-1)),
            .light = pad(light.color),
        };
    }

    fn pad(v: math.Vec3) math.Vec4 {
        return .init(v.x, v.y, v.z, 0);
    }
};

/// Consecutive instances that one draw call can cover.
pub const Run = struct {
    mesh: *const Mesh,
    /// Turned inside out by its scale, which reverses the winding.
    mirrored: bool,
    first: u32,
    count: u32,
};

pub const RunIterator = struct {
    instances: []const Instance,
    next_index: u32 = 0,

    pub fn next(it: *RunIterator) ?Run {
        const first = it.next_index;
        if (first == it.instances.len) return null;
        const mesh = it.instances[first].mesh;
        const mirrored = isMirrored(it.instances[first]);
        var end = first + 1;
        while (end < it.instances.len) : (end += 1) {
            const instance = &it.instances[end];
            if (instance.mesh != mesh or isMirrored(instance.*) != mirrored) break;
        }
        it.next_index = end;
        return .{ .mesh = mesh, .mirrored = mirrored, .first = first, .count = end - first };
    }

    fn isMirrored(instance: Instance) bool {
        const s = instance.transform.scale;
        return (s.x < 0) != ((s.y < 0) != (s.z < 0));
    }
};

/// The instances that can be seen. Returns `instances` itself if that is all of them, and
/// otherwise copies them to the start of `scratch`, which must be as long. `bounds` has a method
/// `get(*const Mesh) Sphere`.
pub fn cull(frustum: Frustum, bounds: anytype, instances: []const Instance, scratch: []Instance) []const Instance {
    var known: ?*const Mesh = null;
    var sphere: Sphere = undefined;
    var count: usize = 0;
    var copying = false;
    for (instances, 0..) |*instance, i| {
        if (instance.mesh != known) {
            sphere = bounds.get(instance.mesh);
            known = instance.mesh;
        }
        const visible = frustum.overlapsSphere(instance.transform.applySphere(sphere));
        if (!visible and !copying) {
            @memcpy(scratch[0..i], instances[0..i]);
            count = i;
            copying = true;
        } else if (visible and copying) {
            scratch[count] = instance.*;
            count += 1;
        }
    }
    return if (copying) scratch[0..count] else instances;
}

/// WebGPU pipeline state as JSON. The loader adds the shader module, layout and target format.
pub fn pipelineDescriptor(comptime front_face: []const u8) []const u8 {
    const t = @offsetOf(Instance, "transform");
    return std.fmt.comptimePrint(
        \\{{"vertex":{{"buffers":[
        \\{{"arrayStride":{d},"attributes":[
        \\{{"shaderLocation":0,"format":"float32x3","offset":{d}}},
        \\{{"shaderLocation":1,"format":"float32x3","offset":{d}}}]}},
        \\{{"arrayStride":{d},"stepMode":"instance","attributes":[
        \\{{"shaderLocation":2,"format":"float32x3","offset":{d}}},
        \\{{"shaderLocation":3,"format":"float32x4","offset":{d}}},
        \\{{"shaderLocation":4,"format":"float32x3","offset":{d}}},
        \\{{"shaderLocation":5,"format":"float32x3","offset":{d}}}]}}]}},
        \\"primitive":{{"topology":"triangle-list","cullMode":"back","frontFace":"{s}"}},
        \\"depthStencil":{{"format":"depth32float","depthWriteEnabled":true,"depthCompare":"less"}}}}
    , .{
        @sizeOf(Vertex),
        @offsetOf(Vertex, "position"),
        @offsetOf(Vertex, "normal"),
        @sizeOf(Instance),
        t + @offsetOf(scene_mod.Transform, "translation"),
        t + @offsetOf(scene_mod.Transform, "rotation"),
        t + @offsetOf(scene_mod.Transform, "scale"),
        @offsetOf(Instance, "color"),
        front_face,
    });
}

const testing = std.testing;

test "uniform layout matches WGSL alignment" {
    try testing.expectEqual(112, @sizeOf(Uniforms));
    try testing.expectEqual(64, @offsetOf(Uniforms, "ambient"));
}

test "runs split on mesh and handedness and cover every instance" {
    const a = scene_mod.meshes.cube;
    const b = scene_mod.meshes.plane;
    const flipped: scene_mod.Transform = .{ .scale = .init(-1, 1, 1) };
    const twice: scene_mod.Transform = .{ .scale = .init(-1, -1, 1) };
    var it: RunIterator = .{ .instances = &.{
        .{ .mesh = &a },
        .{ .mesh = &a, .transform = twice },
        .{ .mesh = &a, .transform = flipped },
        .{ .mesh = &b },
        .{ .mesh = &a },
    } };
    try testing.expectEqual(Run{ .mesh = &a, .mirrored = false, .first = 0, .count = 2 }, it.next().?);
    try testing.expectEqual(Run{ .mesh = &a, .mirrored = true, .first = 2, .count = 1 }, it.next().?);
    try testing.expectEqual(Run{ .mesh = &b, .mirrored = false, .first = 3, .count = 1 }, it.next().?);
    try testing.expectEqual(Run{ .mesh = &a, .mirrored = false, .first = 4, .count = 1 }, it.next().?);
    try testing.expectEqual(null, it.next());

    var empty: RunIterator = .{ .instances = &.{} };
    try testing.expectEqual(null, empty.next());
}

test "culling keeps visible instances in order, and does not copy when all are visible" {
    const Bounds = struct {
        pub fn get(_: @This(), mesh: *const Mesh) Sphere {
            return mesh.bounds();
        }
    };
    const cube = scene_mod.meshes.cube;
    const camera: scene_mod.Camera = .{ .position = .init(0, 0, 5) };
    const frustum: Frustum = .fromViewProjection(try camera.viewProjection(1));
    var all: [6]Instance = undefined;
    for (&all, 0..) |*instance, i| {
        // Odd ones are behind the camera.
        const x: f32 = @floatFromInt(i);
        instance.* = .{ .mesh = &cube, .transform = .{ .translation = .init(x * 0.1, 0, if (i % 2 == 0) 0 else 50) } };
    }
    var scratch: [6]Instance = undefined;
    const some = cull(frustum, Bounds{}, &all, &scratch);
    try testing.expectEqual(3, some.len);
    for (some, 0..) |instance, i| try testing.expectEqual(all[i * 2], instance);

    try testing.expectEqual(all[0..1].ptr, cull(frustum, Bounds{}, all[0..1], &scratch).ptr);
    try testing.expectEqual(0, cull(frustum, Bounds{}, all[1..2], &scratch).len);
}

test "pipeline descriptor is valid JSON with aligned offsets" {
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, pipelineDescriptor("ccw"), .{});
    defer parsed.deinit();
    const buffers = parsed.value.object.get("vertex").?.object.get("buffers").?.array.items;
    try testing.expectEqual(2, buffers.len);
    for (buffers) |buffer| {
        try testing.expectEqual(0, @rem(buffer.object.get("arrayStride").?.integer, 4));
        for (buffer.object.get("attributes").?.array.items) |attribute|
            try testing.expectEqual(0, @rem(attribute.object.get("offset").?.integer, 4));
    }
}
