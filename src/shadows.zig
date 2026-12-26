//! Which parts of a scene the light reaches. Each shadow is an image of the scene's depth as seen
//! from its light. shader.wgsl has a copy of `Map.visibility`.

const std = @import("std");
const math = @import("math.zig");
const Vec3 = math.Vec3;
const scene_mod = @import("scene.zig");
const Camera = scene_mod.Camera;
const Scene = scene_mod.Scene;

pub const max_shadows = 1 + Scene.max_spot_shadows + 6 * Scene.max_round_shadows;

/// How a light sees the scene. Matches `Shadow` in shader.wgsl.
pub const Projection = extern struct {
    /// From the scene to the light's view.
    matrix: math.Mat4,
    /// The size of a map pixel in the scene, at a distance of 1 if there is perspective.
    texel: f32,
    /// `Scene.shadow_softness`.
    softness: f32,
    padding: [2]u32 = @splat(0),
};

pub const Shadow = struct {
    camera: Camera,
    projection: Projection,
};

const faces = [6]Vec3{ .init(1, 0, 0), .init(-1, 0, 0), .init(0, 1, 0), .init(0, -1, 0), .init(0, 0, 1), .init(0, 0, -1) };

/// Which of six views around a light shows what lies in direction `d` from it.
pub fn faceOf(d: Vec3) u8 {
    const x, const y, const z = .{ @abs(d.x), @abs(d.y), @abs(d.z) };
    if (x >= y and x >= z) return if (d.x >= 0) 0 else 1;
    if (y >= z) return if (d.y >= 0) 2 else 3;
    return if (d.z >= 0) 4 else 5;
}

/// The shadows of a scene that has passed `validateLighting`.
pub const List = struct {
    items: [max_shadows]Shadow = undefined,
    len: usize = 0,
    /// Which shadow belongs to each of the scene's point lights. Without a cone it is the first of six, in the
    /// order of `faceOf`.
    of_point_light: [Scene.max_point_lights]?u8 = @splat(null),

    pub fn init(scene: Scene) error{InvalidShadow}!List {
        var list: List = .{};
        if (scene.light) |light| if (light.shadow) |shadow| {
            const forward = light.direction.normalize();
            try list.add(scene, .{
                .position = shadow.center,
                .target = shadow.center.add(forward),
                .up = forward.perpendicular(),
                .orthographic_height = shadow.size,
                // Reaches far enough to include tall objects outside the area.
                .near = -2 * shadow.size,
                .far = 2 * shadow.size,
            }, shadow.size);
        };
        for (scene.point_lights, 0..) |light, i| {
            const far = @min(light.range, 1000);
            const cone = light.cone orelse {
                if (!light.casts_shadow) continue;
                list.of_point_light[i] = @intCast(list.len);
                // A little wider than a quarter turn, so that soft edges do not reach over the border.
                const border = 2 * (2.5 + 2 * scene.shadow_softness) / @as(f32, @floatFromInt(scene.shadow_map_size));
                const half = 1 / (1 - @min(0.8, border));
                for (faces) |forward| try list.add(scene, .{
                    .position = light.position,
                    .target = light.position.add(forward),
                    .up = forward.perpendicular(),
                    .fov_y = 2 * std.math.atan(half),
                    .near = @min(0.05, far / 100),
                    .far = far,
                }, 2 * half);
                continue;
            };
            if (!cone.casts_shadow) continue;
            const forward = cone.direction.normalize();
            // A view as wide as half a turn is not possible.
            const angle = @min(cone.outer_angle, 1.5);
            list.of_point_light[i] = @intCast(list.len);
            try list.add(scene, .{
                .position = light.position,
                .target = light.position.add(forward),
                .up = forward.perpendicular(),
                .fov_y = 2 * angle,
                .near = @min(0.05, far / 100),
                .far = far,
            }, 2 * @tan(angle));
        }
        return list;
    }

    fn add(list: *List, scene: Scene, camera: Camera, view_size: f32) error{InvalidShadow}!void {
        list.items[list.len] = .{
            .camera = camera,
            .projection = .{
                .matrix = camera.viewProjection(1) catch return error.InvalidShadow,
                .texel = view_size / @as(f32, @floatFromInt(scene.shadow_map_size)),
                .softness = scene.shadow_softness,
            },
        };
        list.len += 1;
    }

    pub fn slice(list: *const List) []const Shadow {
        return list.items[0..list.len];
    }
};

/// A finished depth image.
pub const Map = struct {
    projection: Projection,
    size: u32,
    /// Row by row from the top left.
    depth: []const f32,

    /// The share of the light that reaches a point, from 0 to 1.
    pub fn visibility(m: Map, position: Vec3, normal: Vec3) f32 {
        const p = m.projection;
        const w = p.matrix.mulVec(.init(position.x, position.y, position.z, 1)).w;
        // Moving off the surface keeps it from shadowing itself where the map is coarse.
        const moved = position.add(normal.scale((1.5 + p.softness) * p.texel * w));
        const c = p.matrix.mulVec(.init(moved.x, moved.y, moved.z, 1));
        if (c.w <= 0) return 1;
        const size: f32 = @floatFromInt(m.size);
        const x = (c.x / c.w * 0.5 + 0.5) * size;
        const y = (0.5 - c.y / c.w * 0.5) * size;
        const depth = c.z / c.w;
        if (depth > 1) return 1;
        const r = p.softness;
        if (r == 0) return m.compare(@floor(x), @floor(y), depth);
        // Everything outside the map is lit. This also keeps the loops below from places so far away
        // that adding 1 changes nothing.
        if (!(x > -r and y > -r and x < size + r and y < size + r)) return 1;
        // The mean over a square, in which partly covered pixels count for the covered part.
        var sum: f32 = 0;
        var j = @floor(y - r);
        while (j < y + r) : (j += 1) {
            const height = @min(j + 1, y + r) - @max(j, y - r);
            var i = @floor(x - r);
            while (i < x + r) : (i += 1) {
                const width = @min(i + 1, x + r) - @max(i, x - r);
                sum += width * height * m.compare(i, j, depth);
            }
        }
        return sum / (4 * r * r);
    }

    /// 1 if nothing in this map pixel is nearer to the light. Outside the map there is no shadow.
    fn compare(m: Map, x: f32, y: f32, depth: f32) f32 {
        const size: f32 = @floatFromInt(m.size);
        if (!(x >= 0 and y >= 0 and x < size and y < size)) return 1;
        const stored = m.depth[@as(usize, @intFromFloat(y)) * m.size + @as(usize, @intFromFloat(x))];
        return if (depth <= stored) 1 else 0;
    }
};

test "a map pixel is lit up to its depth, and outside the map all is lit" {
    const scene: Scene = .{
        .camera = .{ .position = .init(0, 0, 1) },
        .shadow_map_size = 2,
        .shadow_softness = 0,
        .light = .{ .direction = .init(0, -1, 0), .shadow = .{ .size = 2 } },
    };
    const list: List = try .init(scene);
    // A roof at height 1 over a quarter of the area. Depth runs from height 4 down to -4.
    const depth = (4.0 - 1.0) / 8.0;
    const map: Map = .{ .projection = list.items[0].projection, .size = 2, .depth = &.{ depth, 1, 1, 1 } };
    const up: Vec3 = .init(0, 1, 0);
    var dark: usize = 0;
    for ([_]Vec3{ .init(-0.5, 0, -0.5), .init(0.5, 0, -0.5), .init(-0.5, 0, 0.5), .init(0.5, 0, 0.5) }) |p| {
        if (map.visibility(p.add(.init(0, -2, 0)), up) == 0) dark += 1;
        try std.testing.expectEqual(1, map.visibility(p.add(.init(0, 1, 0)), up));
        try std.testing.expectEqual(1, map.visibility(p.scale(5), up));
        // Beyond the depth that the map covers.
        try std.testing.expectEqual(1, map.visibility(p.add(.init(0, -9, 0)), up));
    }
    try std.testing.expectEqual(1, dark);
}

test "soft edges change evenly across their width" {
    const scene: Scene = .{
        .camera = .{ .position = .init(0, 0, 1) },
        .shadow_map_size = 16,
        .shadow_softness = 2,
        .light = .{ .direction = .init(0, -1, 0), .shadow = .{ .size = 16 } },
    };
    const list: List = try .init(scene);
    // Dark in the left half of the map.
    var depth: [256]f32 = undefined;
    for (&depth, 0..) |*d, i| d.* = if (i % 16 < 8) 0 else 1;
    const map: Map = .{ .projection = list.items[0].projection, .size = 16, .depth = &depth };
    // The map's own directions in the scene.
    const right = map.projection.matrix.transpose().cols[0].xyz().normalize();
    for (0..33) |i| {
        const x = (@as(f32, @floatFromInt(i)) - 16) / 4;
        try std.testing.expectApproxEqAbs(std.math.clamp(x / 4 + 0.5, 0, 1), map.visibility(right.scale(x), .zero), 1e-4);
    }
}

test "places level with the light, which are far outside the map, are lit" {
    const scene: Scene = .{
        .camera = .{ .position = .init(0, 0, 1) },
        .shadow_map_size = 2048,
        .point_lights = &.{.{ .position = .init(0, 3, 0), .cone = .{ .direction = .init(0, -1, 0), .outer_angle = 0.4, .casts_shadow = true } }},
    };
    const list: List = try .init(scene);
    const map: Map = .{ .projection = list.items[0].projection, .size = 2048, .depth = &.{} };
    for ([_]f32{ 1e-3, 1e-5, 1e-7, 0 }) |below| {
        try std.testing.expectEqual(1, map.visibility(.init(5, 3 - below, 5), .zero));
    }
}
