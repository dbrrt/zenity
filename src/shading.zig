//! What colour a point on a surface has. shader.wgsl does the same on the GPU; `zig build
//! web-check` compares the two.

const std = @import("std");
const math = @import("math.zig");
const Vec3 = math.Vec3;
const scene_mod = @import("scene.zig");
const Material = scene_mod.Material;

/// A point on a surface, interpolated from the corners of its triangle.
pub const Surface = extern struct {
    normal: Vec3,
    uv: [2]f32,
};

/// The parts of a scene that shading needs, prepared once per image.
pub const Lighting = struct {
    ambient: Vec3,
    /// Points towards the light.
    to_light: Vec3,
    light: Vec3,

    pub fn init(scene: scene_mod.Scene) Lighting {
        const light = scene.light orelse return .{ .ambient = scene.ambient, .to_light = .zero, .light = .zero };
        return .{
            .ambient = scene.ambient,
            .to_light = light.direction.normalize().scale(-1),
            .light = light.color,
        };
    }
};

pub fn shade(lighting: Lighting, material: Material, tint: Vec3, s: Surface) Vec3 {
    var color = tint;
    if (material.color_texture) |t| color = color.mul(t.sample(s.uv[0], s.uv[1]).xyz());
    const amount = @max(0, s.normal.normalize().dot(lighting.to_light));
    return color.mul(lighting.ambient.add(lighting.light.scale(amount)));
}
