//! Scene description. Everything here borrows from the caller and owns no memory.

const std = @import("std");
const math = @import("math.zig");
const Vec3 = math.Vec3;
const Mat4 = math.Mat4;
const Quat = math.Quat;
const geometry = @import("geometry.zig");
const Texture = @import("Texture.zig");
const Environment = @import("Environment.zig");
const Probes = @import("Probes.zig");
const Finish = @import("finish.zig").Finish;

/// Tightly packed so that a vertex slice can be uploaded to a GPU as it is.
pub const Vertex = extern struct {
    position: Vec3,
    normal: Vec3,
    /// Position in a texture; (0, 0) is its top left corner and (1, 1) its bottom right.
    uv: [2]f32 = .{ 0, 0 },
    /// Linear RGB and alpha, multiplied with the other colours.
    color: [4]u8 = .{ 255, 255, 255, 255 },
};

/// How a surface looks. Borrows its textures.
pub const Material = struct {
    shading: Shading = .matt,
    /// Multiplied with the colour of the instance.
    color_texture: ?*const Texture = null,

    /// Light that the surface gives off. It does not light other objects.
    emissive: Vec3 = .zero,
    /// Multiplied with `emissive`.
    emissive_texture: ?*const Texture = null,

    /// 1 for metals and 0 for everything else. This and `roughness` need `physical` shading.
    metallic: f32 = 0,
    /// From 0 for a mirror to 1 for chalk.
    roughness: f32 = 1,
    /// How strongly the material bends light: 1.33 for water, 1.5 for glass and most plastics, 2.4 for
    /// diamond. The higher, the more it mirrors. Has no effect on metals, and needs `physical` shading.
    ior: f32 = 1.5,
    /// Weakens what a material that is not metal mirrors, from 1 to 0 for nothing.
    specular: f32 = 1,
    /// Tints what a material that is not metal mirrors when seen straight on.
    specular_color: Vec3 = .one,
    /// The share of light that gets through a material that is not metal, bent by `ior` and tinted by its colour,
    /// as with glass and water. For closed shapes. Only `trace` shows it; the other renderers draw it solid.
    transmission: f32 = 0,
    /// How many shades `toon` shading has on the lit side, from 1.
    bands: u32 = 3,
    /// Multiplies `roughness` by its green and `metallic` by its blue channel. Must be `linear`.
    metallic_roughness_texture: ?*const Texture = null,
    /// Directions in tangent space, as in glTF: red points right in the image, green up and blue
    /// out of the surface. Must be `linear`.
    normal_texture: ?*const Texture = null,
    /// How strongly `normal_texture` bends the surface.
    normal_scale: f32 = 1,
    /// Its red channel says how much ambient light reaches each place: none for 0. Must be `linear`.
    occlusion_texture: ?*const Texture = null,
    /// How strongly `occlusion_texture` darkens, from 0 to 1.
    occlusion_strength: f32 = 1,
    /// Shows the back of triangles too, lit from their own side.
    double_sided: bool = false,
    alpha: Alpha = .solid,
    /// Multiplied with the alpha of the texture and the vertices. Has no effect if `alpha` is `solid`.
    opacity: f32 = 1,

    pub const Alpha = union(enum) {
        /// Ignores alpha.
        solid,
        /// Leaves out pixels with less alpha than this.
        cutout: f32,
        /// Mixes with what is behind. Objects are drawn from far to near for this, but the parts of
        /// one object are not sorted, so concave ones may show some of their own back.
        blend,
        /// Adds its light to what is behind, like fire. The order does not matter.
        add,

        /// Whether it lets through what is behind it, casts no shadow, and is drawn after the rest.
        pub fn mixes(a: Alpha) bool {
            return a == .blend or a == .add;
        }
    };

    pub const Shading = enum(u32) {
        /// Scatters light evenly, like paper.
        matt,
        /// Ignores lights and shows its colour as it is.
        unlit,
        /// Follows real materials, with highlights that depend on `metallic` and `roughness`.
        physical,
        /// Like `matt`, but in `bands` of even light, like a drawing.
        toon,
    };

    /// How much light a material that is not metal mirrors when seen straight on.
    pub fn reflectance(m: Material) Vec3 {
        const r = (m.ior - 1) / (m.ior + 1);
        return m.specular_color.scale(r * r).min(.one).scale(m.specular);
    }

    /// The names of the fields that hold textures.
    pub const texture_fields = [_][]const u8{ "color_texture", "emissive_texture", "metallic_roughness_texture", "normal_texture", "occlusion_texture" };
    /// How each of them should be read from a file.
    pub const texture_encodings = [_]Texture.Encoding{ .srgb, .srgb, .linear, .linear, .linear };

    pub fn validate(m: Material) error{ InvalidMaterial, InvalidTexture }!void {
        validateColor(m.emissive) catch return error.InvalidMaterial;
        for ([_]f32{ m.opacity, m.metallic, m.roughness, m.occlusion_strength, m.transmission }) |v| if (!(v >= 0 and v <= 1)) return error.InvalidMaterial;
        if (!std.math.isFinite(m.normal_scale)) return error.InvalidMaterial;
        validateColor(m.specular_color) catch return error.InvalidMaterial;
        if (!(m.ior >= 1 and m.ior <= 100 and m.specular >= 0 and m.specular <= 1)) return error.InvalidMaterial;
        if (m.bands == 0 or m.bands > 1000) return error.InvalidMaterial;
        if (m.alpha == .cutout and !std.math.isFinite(m.alpha.cutout)) return error.InvalidMaterial;
        inline for (texture_fields) |name| if (@field(m, name)) |t| try t.validate();
    }
};

pub const Mesh = struct {
    vertices: []const Vertex,
    /// Vertex indices, counter-clockwise when seen from the front.
    triangles: []const [3]u32,

    /// Frees a mesh made by a function that says the caller owns it. Not for borrowed slices.
    pub fn deinit(mesh: Mesh, gpa: std.mem.Allocator) void {
        gpa.free(mesh.vertices);
        gpa.free(mesh.triangles);
    }

    /// A sphere that contains every vertex.
    pub fn bounds(mesh: Mesh) geometry.Sphere {
        var box: geometry.Aabb = .empty;
        for (mesh.vertices) |v| box = box.including(v.position);
        if (box.isEmpty()) return .{ .center = .zero, .radius = 0 };
        const center = box.center();
        var radius: f32 = 0;
        for (mesh.vertices) |v| radius = @max(radius, v.position.distance(center));
        return .{ .center = center, .radius = radius };
    }

    pub fn validate(mesh: Mesh) error{InvalidMesh}!void {
        for (mesh.triangles) |triangle| {
            for (triangle) |i| if (i >= mesh.vertices.len) return error.InvalidMesh;
        }
        for (mesh.vertices) |v| {
            if (!v.position.isFinite() or !v.normal.isFinite()) return error.InvalidMesh;
            for (v.uv) |c| if (!std.math.isFinite(c)) return error.InvalidMesh;
        }
    }
};

/// Applied in the order scale, rotation, translation.
pub const Transform = extern struct {
    translation: Vec3 = .zero,
    rotation: Quat = .identity,
    scale: Vec3 = .one,

    pub fn matrix(t: Transform) Mat4 {
        const x = t.rotation.rotate(.init(t.scale.x, 0, 0));
        const y = t.rotation.rotate(.init(0, t.scale.y, 0));
        const z = t.rotation.rotate(.init(0, 0, t.scale.z));
        const p = t.translation;
        return .{ .cols = .{
            .init(x.x, x.y, x.z, 0),
            .init(y.x, y.y, y.z, 0),
            .init(z.x, z.y, z.z, 0),
            .init(p.x, p.y, p.z, 1),
        } };
    }

    /// A sphere that contains `s` after the transform.
    pub fn applySphere(t: Transform, s: geometry.Sphere) geometry.Sphere {
        // Runs for every instance on every frame, and most meshes are centred.
        const offset: Vec3 = if (s.center.maxAbs() == 0) .zero else t.rotation.rotate(s.center.mul(t.scale));
        return .{ .center = t.translation.add(offset), .radius = s.radius * t.scale.maxAbs() };
    }

    /// The transform whose matrix is `m`. Mirroring goes into the X scale. Shear, which a
    /// transform cannot hold, is lost. Null if `m` flattens space.
    pub fn fromMatrix(m: Mat4) ?Transform {
        var x = m.cols[0].xyz();
        const y = m.cols[1].xyz();
        const z = m.cols[2].xyz();
        var s: Vec3 = .init(x.length(), y.length(), z.length());
        if (s.x == 0 or s.y == 0 or s.z == 0) return null;
        const volume = x.normalize().dot(y.normalize().cross(z.normalize()));
        if (@abs(volume) < 1e-6) return null;
        if (volume < 0) {
            s.x = -s.x;
            x = x.negate();
        }
        // Straightens the axes in case of shear.
        const ux = x.normalize();
        const uz = ux.cross(y).normalize();
        return .{
            .translation = m.cols[3].xyz(),
            .rotation = .fromAxes(ux, uz.cross(ux), uz),
            .scale = s,
        };
    }

    /// Blends positions and scales in a straight line, and rotations at constant speed.
    pub fn lerp(a: Transform, b: Transform, t: f32) Transform {
        return .{
            .translation = a.translation.lerp(b.translation, t),
            .rotation = a.rotation.slerp(b.rotation, t),
            .scale = a.scale.lerp(b.scale, t),
        };
    }
};

/// A rectangle over the picture, in pixels from the top left. `text.zig` makes them for texts.
pub const Rect = extern struct {
    min: [2]f32,
    max: [2]f32,
    /// Which part of the texture to show.
    uv_min: [2]f32 = .{ 0, 0 },
    uv_max: [2]f32 = .{ 1, 1 },
    /// Linear, with opacity.
    color: [4]f32 = @splat(1),
    /// Left, top, right and bottom of the area outside which nothing shows.
    clip: [4]f32 = everywhere,
    /// Of the corners.
    radius: f32 = 0,
    /// Multiplies the colour.
    texture: ?*const Texture = null,

    pub const everywhere: [4]f32 = .{ -1e6, -1e6, 1e6, 1e6 };

    pub fn validate(r: Rect) error{InvalidOverlay}!void {
        for (r.min ++ r.max ++ r.uv_min ++ r.uv_max ++ r.color ++ r.clip) |v| if (!std.math.isFinite(v)) return error.InvalidOverlay;
        for (r.color) |c| if (c < 0) return error.InvalidOverlay;
        if (!(r.radius >= 0)) return error.InvalidOverlay;
    }
};

pub const Instance = extern struct {
    mesh: *const Mesh,
    transform: Transform = .{},
    color: Vec3 = .one,
    /// The default is matt and has no texture.
    material: ?*const Material = null,

    /// Does not check the material.
    pub fn validate(instance: Instance) error{ InvalidColor, InvalidTransform }!void {
        // Runs for every instance on every frame, hence the vectors. Only finite values
        // give zero when multiplied by zero.
        const t: @Vector(10, f32) = math.sameBytes([10]f32, instance.transform);
        const zeros: @Vector(10, f32) = @splat(0);
        const q = instance.transform.rotation.lengthSquared();
        const rotation_ok = q >= std.math.floatMin(f32) and q <= std.math.floatMax(f32);
        if (!rotation_ok or !@reduce(.And, t * zeros == zeros)) return error.InvalidTransform;
        try validateColor(instance.color);
    }
};

pub fn validateColor(c: Vec3) error{InvalidColor}!void {
    if (!c.isFinite() or c.x < 0 or c.y < 0 or c.z < 0) return error.InvalidColor;
}

pub const Camera = struct {
    position: Vec3,
    target: Vec3 = .zero,
    up: Vec3 = .init(0, 1, 0),
    /// Vertical field of view in radians.
    fov_y: f32 = std.math.degreesToRadians(60),
    /// If set, there is no perspective, and this is the height of the view in scene units.
    orthographic_height: ?f32 = null,
    /// Nothing closer than this is drawn. Must be positive, except without perspective.
    near: f32 = 0.1,
    far: f32 = 100,

    /// The position with `w` 1. Without perspective every point sees the camera in the same
    /// direction, which is returned with `w` 0.
    pub fn eye(c: Camera) math.Vec4 {
        const p = if (c.orthographic_height == null) c.position else c.position.sub(c.target).normalize();
        return .init(p.x, p.y, p.z, if (c.orthographic_height == null) 1 else 0);
    }

    /// The rotation that makes `meshes.quad` face the camera squarely, for sprites and text.
    pub fn facing(c: Camera) Quat {
        return .lookRotation(c.target.sub(c.position), c.up);
    }

    /// The rotation that turns `meshes.quad` at `position` towards the camera about the Y axis only,
    /// for things that stand on the ground, such as trees.
    pub fn facingUpright(c: Camera, position: Vec3) Quat {
        const away = if (c.orthographic_height == null) position.sub(c.position) else c.target.sub(c.position);
        return .lookRotation(.init(away.x, 0, away.z), .init(0, 1, 0));
    }

    /// What decides which instances are visible and how far they are.
    pub fn view(c: Camera, aspect: f32) error{InvalidCamera}!@import("arrange.zig").View {
        return .{
            .frustum = .fromViewProjection(try c.viewProjection(aspect)),
            .position = c.position,
            .forward = c.target.sub(c.position).normalize(),
        };
    }

    /// Turns a position on screen, from -1 to 1 rightwards and upwards, into a direction in the
    /// scene: the sum of the first two weighted by it and the third. Not of length 1.
    pub fn rays(c: Camera, aspect: f32) [3]Vec3 {
        const forward = c.target.sub(c.position).normalize();
        if (c.orthographic_height != null) return .{ .zero, .zero, forward };
        const right = forward.cross(c.up.normalize()).normalize();
        const half = @tan(c.fov_y / 2);
        return .{ right.scale(half * aspect), right.cross(forward).scale(half), forward };
    }

    /// What is seen at a place in a window of the given size, in pixels from the top left.
    pub fn ray(c: Camera, x: f32, y: f32, width: u32, height: u32) geometry.Ray {
        const w: f32 = @floatFromInt(width);
        const h: f32 = @floatFromInt(height);
        const right = 2 * x / w - 1;
        const up = 1 - 2 * y / h;
        const forward = c.target.sub(c.position).normalize();
        if (c.orthographic_height) |size| {
            const side = forward.cross(c.up.normalize()).normalize();
            const offset = side.scale(right * size / 2 * w / h).add(side.cross(forward).scale(up * size / 2));
            return .{ .origin = c.position.add(offset), .direction = forward };
        }
        const axes = c.rays(w / h);
        return .{ .origin = c.position, .direction = axes[0].scale(right).add(axes[1].scale(up)).add(axes[2]).normalize() };
    }

    pub fn viewProjection(c: Camera, aspect: f32) error{InvalidCamera}!Mat4 {
        // Written so that NaN fails every comparison.
        const range_ok = c.near < c.far and std.math.isFinite(c.near) and std.math.isFinite(c.far);
        const lens_ok = if (c.orthographic_height) |height|
            height > 0 and std.math.isFinite(height)
        else
            c.fov_y > 0 and c.fov_y < std.math.pi and c.near > 0;
        if (!range_ok or !lens_ok) return error.InvalidCamera;
        const forward = c.target.sub(c.position);
        if (!forward.isFinite() or !c.up.isFinite()) return error.InvalidCamera;
        // Also catches a zero `forward` or `up`.
        if (forward.normalize().cross(c.up.normalize()).maxAbs() < 1e-6) return error.InvalidCamera;

        const from_world: Mat4 = .lookAt(c.position, c.target, c.up);
        const projection: Mat4 = if (c.orthographic_height) |height|
            .orthographic(height * aspect, height, c.near, c.far)
        else
            .perspective(c.fov_y, aspect, c.near, c.far);
        const m = projection.mul(from_world);
        return if (m.isFinite()) m else error.InvalidCamera;
    }
};

pub const DirectionalLight = struct {
    /// The direction the light travels in.
    direction: Vec3,
    color: Vec3 = .one,
    /// Half the angle that the light covers in the sky, in radians, below a quarter turn. That of the sun is
    /// 0.00465. More than 0 makes shadows softer the further they are from what casts them, up to a
    /// sixteenth of the area's width to either side.
    angle: f32 = 0,
    /// Makes objects cast shadows. Blended objects never do.
    shadow: ?Shadow = null,

    /// The cube-shaped area that has shadows. The smaller it is, the sharper they are.
    pub const Shadow = struct {
        center: Vec3 = .zero,
        size: f32 = 20,
        /// How many areas there are, up to `max_cascades`. All but the first lie in front of the camera, each
        /// a quarter as wide as the one before, for shadows that are sharp up close in large scenes.
        cascades: u32 = 1,

        pub const max_cascades = 4;
    };
};

/// Shines from a point, in every direction or within a cone.
pub const PointLight = struct {
    position: Vec3,
    /// How bright a white matt surface at distance 1 is. It falls with the square of the distance.
    color: Vec3 = .one,
    /// Where the light has faded to nothing.
    range: f32 = std.math.inf(f32),
    /// How much of the light `Scene.fog` scatters, for a glow around the lamp or a beam. 1 is a good start. Things
    /// do not cast shadows into it. Needs a camera with perspective; see `Scene.max_glowing_lights`.
    glow: f32 = 0,
    /// The size of the lamp. Has the same effect on shadows as `DirectionalLight.angle`.
    radius: f32 = 0,
    /// Makes this a spot light.
    cone: ?Cone = null,
    /// Makes objects cast shadows all around it. Costs as much as six spot lights with shadows. Those have
    /// `Cone.casts_shadow` instead. Blended objects never cast shadows.
    casts_shadow: bool = false,

    pub const Cone = struct {
        /// The direction the light travels in.
        direction: Vec3,
        /// Angles in radians between the middle of the cone and where it starts to fade, and where
        /// it ends.
        inner_angle: f32 = 0,
        outer_angle: f32 = std.math.pi / 4.0,
        /// Makes objects cast shadows. Blended objects never do.
        casts_shadow: bool = false,
        /// Colours the light, like a slide in a projector. Fills the square around the cone, whose outer angle must
        /// then be below 1.5. A scene can have up to `Scene.max_light_pictures` different ones.
        picture: ?*const Texture = null,
        /// Which way is up in the picture.
        picture_up: Vec3 = .init(0, 1, 0),

        /// The light that goes in direction `d`, of length 1, for each part that leaves the lamp.
        pub fn tint(c: Cone, d: Vec3) Vec3 {
            const share = c.strength(d);
            const t = c.picture orelse return .splat(share);
            if (share == 0) return .zero;
            const right, const up = c.pictureAxes();
            const ahead = d.dot(c.direction.normalize());
            const color = t.sample(0.5 + d.dot(right) / ahead, 0.5 - d.dot(up) / ahead, 0);
            return color.xyz().scale(share);
        }

        /// How the place in the picture changes, right and up, for a direction that is 1 long straight ahead.
        pub fn pictureAxes(c: Cone) [2]Vec3 {
            const forward = c.direction.normalize();
            const sideways = forward.cross(c.picture_up.normalize());
            const right = if (sideways.length() > 1e-3) sideways.normalize() else forward.perpendicular();
            const size = 0.5 / @tan(c.outer_angle);
            return .{ right.scale(size), right.cross(forward).scale(size) };
        }

        /// How much of the light goes in direction `d`, of length 1, without the picture.
        pub fn strength(c: Cone, d: Vec3) f32 {
            const scale, const offset = c.scaleAndOffset();
            const t = std.math.clamp(c.direction.normalize().dot(d) * scale + offset, 0, 1);
            return t * t;
        }

        /// Maps the cosine of the angle to 0 at the outer and 1 at the inner angle.
        pub fn scaleAndOffset(c: Cone) [2]f32 {
            const outer = @cos(c.outer_angle);
            const scale = 1 / @max(0.001, @cos(c.inner_angle) - outer);
            return .{ scale, -outer * scale };
        }
    };

    pub fn validate(l: PointLight) error{ InvalidColor, InvalidLight, InvalidTexture }!void {
        if (!l.position.isFinite() or !(l.range > 0)) return error.InvalidLight;
        if (!(l.radius >= 0 and std.math.isFinite(l.radius))) return error.InvalidLight;
        if (!(l.glow >= 0 and std.math.isFinite(l.glow))) return error.InvalidLight;
        if (l.cone) |c| {
            if (!c.direction.isFinite() or c.direction.maxAbs() == 0) return error.InvalidLight;
            const angles_ok = c.inner_angle >= 0 and c.inner_angle <= c.outer_angle and c.outer_angle <= std.math.pi / 2.0;
            if (!angles_ok) return error.InvalidLight;
            if (c.picture) |t| {
                if (!(c.outer_angle > 0 and c.outer_angle < 1.5) or !c.picture_up.isFinite()) return error.InvalidLight;
                try t.validate();
            }
        }
        try validateColor(l.color);
    }
};

/// A glowing rectangle, such as a window or a lamp with a shade. Casts no shadows, except in `trace`. It is not
/// drawn itself; for that, add `meshes.quad` with the same place, rotation and size, and an unlit material. Not
/// for `trace`, where the quad would light the scene a second time.
pub const AreaLight = struct {
    /// Of the middle.
    position: Vec3,
    /// Without it, it faces +Z, and is upright. It shines to the front only.
    rotation: Quat = .identity,
    /// Width and height.
    size: [2]f32 = .{ 1, 1 },
    /// How bright the rectangle itself is.
    color: Vec3 = .one,

    pub fn normal(l: AreaLight) Vec3 {
        return l.rotation.rotate(.init(0, 0, 1));
    }

    /// Counter-clockwise seen from the front.
    pub fn corners(l: AreaLight) [4]Vec3 {
        const x = l.rotation.rotate(.init(l.size[0] / 2, 0, 0));
        const y = l.rotation.rotate(.init(0, l.size[1] / 2, 0));
        const low, const high = .{ l.position.sub(y), l.position.add(y) };
        return .{ low.sub(x), low.add(x), high.add(x), high.sub(x) };
    }

    pub fn validate(l: AreaLight) error{ InvalidColor, InvalidLight }!void {
        const q = l.rotation.lengthSquared();
        if (!l.position.isFinite() or !(q >= std.math.floatMin(f32) and q <= std.math.floatMax(f32))) return error.InvalidLight;
        for (l.size) |s| if (!(s > 0 and std.math.isFinite(s))) return error.InvalidLight;
        try validateColor(l.color);
    }
};

/// Hides distant objects. Does not affect the background, which should have a similar colour.
pub const Fog = struct {
    color: Vec3,
    /// At a distance of 1 / density, about two thirds of an object's colour is lost.
    density: f32,
    /// More than 0 makes fog thinner higher up: by about two thirds for each 1 / falloff.
    falloff: f32 = 0,
    /// Where the fog has its `density`, if it has a `falloff`.
    height: f32 = 0,
};

/// A straight line that looks equally wide from everywhere. It ignores light but not fog. If both
/// ends are the same it is a square dot.
pub const Line = extern struct {
    from: Vec3,
    to: Vec3,
    color: Vec3 = .one,
    /// In pixels.
    width: f32 = 1,

    /// How far lines are moved towards the eye, as a share of the distance, so that they show on
    /// surfaces they lie on.
    pub const lift = 0.002;

    pub fn validate(l: Line) error{ InvalidColor, InvalidLine }!void {
        if (!l.from.isFinite() or !l.to.isFinite()) return error.InvalidLine;
        if (!(l.width > 0 and l.width <= 1000)) return error.InvalidLine;
        try validateColor(l.color);
    }
};

/// Surroundings that are too far away to move closer to.
pub const Surroundings = struct {
    map: *const Environment,
    /// Multiplies the brightness.
    intensity: f32 = 1,
    /// Turns the image about the Y axis, in radians, counter-clockwise seen from above.
    rotation: f32 = 0,
    /// Whether they light the scene, in place of `Scene.ambient` and `Scene.ambient_ground`.
    lights: bool = true,
};

pub const Scene = struct {
    pub const max_point_lights = 1024;
    pub const max_area_lights = 8;
    pub const max_light_pictures = 4;
    pub const max_glowing_lights = 16;
    pub const max_spot_shadows = 4;
    /// Of lights without a cone.
    pub const max_round_shadows = 2;
    pub const max_shadow_map_size = 8192;

    camera: Camera,
    light: ?DirectionalLight = null,
    /// Many of them are fast if each has a `range` that keeps it to a small part of the view.
    point_lights: []const PointLight = &.{},
    area_lights: []const AreaLight = &.{},
    /// Light that reaches every surface. The default with no `light` shows plain colours.
    ambient: Vec3 = .one,
    /// If set, this is what surfaces facing down receive instead, and `ambient` is for those facing
    /// up. Others get a mix.
    ambient_ground: ?Vec3 = null,
    background: Vec3 = .zero,
    /// Covers the background. Without perspective, only the colour straight ahead is seen.
    surroundings: ?Surroundings = null,
    /// Take the place of all even ambient light, and dim reflections of `surroundings` where they are darker. Not
    /// used by `trace`, which makes them.
    probes: ?*const Probes = null,
    fog: ?Fog = null,
    /// How to turn light into a picture. Without it, light is shown as it is, and whatever is
    /// brighter than white is cut off.
    finish: ?Finish = null,
    /// Smooths the edges of objects by looking at four places in each pixel. Holes in `cutout`
    /// materials keep their hard edges.
    antialias: bool = false,
    /// Width and height in pixels of the image behind each shadow.
    shadow_map_size: u32 = 1024,
    /// How far shadow edges blend to either side, in pixels of that image. At most 4, and 0 for
    /// hard edges. Lights with a size blend them further.
    shadow_softness: f32 = 1,
    instances: []const Instance = &.{},
    lines: []const Line = &.{},
    /// Drawn over everything, in order. Not affected by light, fog or the finish.
    overlay: []const Rect = &.{},

    /// The different pictures of spot lights, from the first on.
    pub fn lightPictures(scene: Scene) error{TooManyLights}![max_light_pictures]?*const Texture {
        var out: [max_light_pictures]?*const Texture = @splat(null);
        for (scene.point_lights) |l| if (l.cone) |c| if (c.picture) |t| {
            for (&out) |*o| {
                if (o.* == null) o.* = t;
                if (o.* == t) break;
            } else return error.TooManyLights;
        };
        return out;
    }

    /// The point lights whose glow can be seen, by index.
    pub const Glowing = struct {
        items: [max_glowing_lights]u32 = @splat(0),
        len: usize = 0,

        pub fn slice(g: *const Glowing) []const u32 {
            return g.items[0..g.len];
        }
    };

    pub fn glowingLights(scene: Scene) error{TooManyLights}!Glowing {
        var out: Glowing = .{};
        if (scene.fog == null or scene.camera.orthographic_height != null) return out;
        for (scene.point_lights, 0..) |l, i| if (l.glow > 0) {
            if (out.len == max_glowing_lights) return error.TooManyLights;
            out.items[out.len] = @intCast(i);
            out.len += 1;
        };
        return out;
    }

    /// Checks everything except the camera and the instances.
    pub fn validateLighting(scene: Scene) error{ InvalidColor, InvalidEnvironment, InvalidFinish, InvalidFog, InvalidLight, InvalidLine, InvalidProbes, InvalidShadow, InvalidTexture, TooManyLights }!void {
        if (scene.finish) |f| try f.validate();
        for (scene.lines) |l| try l.validate();
        if (scene.surroundings) |s| {
            if (!(s.intensity >= 0 and std.math.isFinite(s.intensity) and std.math.isFinite(s.rotation))) return error.InvalidEnvironment;
        }
        if (scene.probes) |p| try p.validate();
        for (scene.area_lights) |l| try l.validate();
        if (scene.point_lights.len > max_point_lights or scene.area_lights.len > max_area_lights) return error.TooManyLights;
        var spot_shadows: usize = 0;
        var round_shadows: usize = 0;
        for (scene.point_lights) |l| {
            try l.validate();
            if (l.cone) |c| spot_shadows += @intFromBool(c.casts_shadow) else round_shadows += @intFromBool(l.casts_shadow);
        }
        _ = try scene.lightPictures();
        _ = try scene.glowingLights();
        if (spot_shadows > max_spot_shadows or round_shadows > max_round_shadows) return error.TooManyLights;
        try validateColor(scene.ambient);
        if (scene.ambient_ground) |c| try validateColor(c);
        try validateColor(scene.background);
        if (scene.fog) |f| {
            try validateColor(f.color);
            if (!(f.density >= 0 and std.math.isFinite(f.density))) return error.InvalidFog;
            if (!(f.falloff >= 0 and std.math.isFinite(f.falloff) and std.math.isFinite(f.height))) return error.InvalidFog;
        }
        if (scene.shadow_map_size == 0 or scene.shadow_map_size > max_shadow_map_size) return error.InvalidShadow;
        if (!(scene.shadow_softness >= 0 and scene.shadow_softness <= 4)) return error.InvalidShadow;
        const light = scene.light orelse return;
        if (light.shadow) |s| {
            if (!s.center.isFinite() or !(s.size > 0 and std.math.isFinite(s.size))) return error.InvalidShadow;
            if (s.cascades == 0 or s.cascades > DirectionalLight.Shadow.max_cascades) return error.InvalidShadow;
        }
        if (!light.direction.isFinite() or light.direction.maxAbs() == 0) return error.InvalidLight;
        if (!(light.angle >= 0 and light.angle < std.math.pi / 2.0)) return error.InvalidLight;
        try validateColor(light.color);
    }
};

pub const meshes = struct {
    /// Cube with sides of length 1, centred on the origin. Textures appear upright on each side.
    pub const cube: Mesh = .{ .vertices = &cube_vertices, .triangles = &cube_triangles };

    /// Square with sides of length 1 in the XZ plane, facing +Y.
    pub const plane: Mesh = .{
        .vertices = &.{
            .{ .position = .init(-0.5, 0, 0.5), .normal = .init(0, 1, 0), .uv = .{ 0, 1 } },
            .{ .position = .init(0.5, 0, 0.5), .normal = .init(0, 1, 0), .uv = .{ 1, 1 } },
            .{ .position = .init(0.5, 0, -0.5), .normal = .init(0, 1, 0), .uv = .{ 1, 0 } },
            .{ .position = .init(-0.5, 0, -0.5), .normal = .init(0, 1, 0), .uv = .{ 0, 0 } },
        },
        .triangles = &.{ .{ 0, 1, 2 }, .{ 0, 2, 3 } },
    };

    /// Upright square with sides of length 1, centred on the origin and facing +Z.
    pub const quad: Mesh = .{
        .vertices = &.{
            .{ .position = .init(-0.5, -0.5, 0), .normal = .init(0, 0, 1), .uv = .{ 0, 1 } },
            .{ .position = .init(0.5, -0.5, 0), .normal = .init(0, 0, 1), .uv = .{ 1, 1 } },
            .{ .position = .init(0.5, 0.5, 0), .normal = .init(0, 0, 1), .uv = .{ 1, 0 } },
            .{ .position = .init(-0.5, 0.5, 0), .normal = .init(0, 0, 1), .uv = .{ 0, 0 } },
        },
        .triangles = &.{ .{ 0, 1, 2 }, .{ 0, 2, 3 } },
    };

    const cube_vertices = blk: {
        // Each face is a normal n and a tangent u; v = n x u completes the basis.
        const faces = [6][2]Vec3{
            .{ .init(1, 0, 0), .init(0, 1, 0) },
            .{ .init(-1, 0, 0), .init(0, 1, 0) },
            .{ .init(0, 1, 0), .init(0, 0, 1) },
            .{ .init(0, -1, 0), .init(0, 0, 1) },
            .{ .init(0, 0, 1), .init(1, 0, 0) },
            .{ .init(0, 0, -1), .init(1, 0, 0) },
        };
        var out: [24]Vertex = undefined;
        for (faces, 0..) |face, i| {
            const n = face[0];
            const u = face[1];
            const v = n.cross(u);
            const corners = [4]Vec3{
                n.sub(u).sub(v), n.add(u).sub(v), n.add(u).add(v), n.sub(u).add(v),
            };
            // The top and bottom are seen with -Z and +Z up.
            const up: Vec3 = if (n.y == 0) .init(0, 1, 0) else .init(0, 0, -n.y);
            const right = up.cross(n);
            for (corners, 0..) |p, j| out[i * 4 + j] = .{
                .position = p.scale(0.5),
                .normal = n,
                .uv = .{ (1 + p.dot(right)) / 2, (1 - p.dot(up)) / 2 },
            };
        }
        break :blk out;
    };

    const cube_triangles = blk: {
        var out: [12][3]u32 = undefined;
        for (0..6) |i| {
            const base = i * 4;
            out[i * 2] = .{ base, base + 1, base + 2 };
            out[i * 2 + 1] = .{ base, base + 2, base + 3 };
        }
        break :blk out;
    };
};

test "built-in meshes wind counter-clockwise around their normals" {
    for ([_]Mesh{ meshes.cube, meshes.plane }) |mesh| {
        for (mesh.triangles) |t| {
            const a = mesh.vertices[t[0]];
            const b = mesh.vertices[t[1]].position.sub(a.position);
            const c = mesh.vertices[t[2]].position.sub(a.position);
            try std.testing.expect(b.cross(c).dot(a.normal) > 0);
        }
    }
}

test "transform scales, then rotates, then translates" {
    const t: Transform = .{
        .translation = .init(10, 0, 0),
        .rotation = .fromAxisAngle(.init(0, 0, 1), std.math.pi / 2.0),
        .scale = .init(2, 1, 1),
    };
    const p = t.matrix().mulVec(.init(1, 0, 0, 1));
    try std.testing.expectApproxEqAbs(10, p.x, 1e-5);
    try std.testing.expectApproxEqAbs(2, p.y, 1e-5);
}

test "a transform survives conversion to a matrix and back" {
    const rotation: Quat = .fromAxisAngle(.init(1, 2, 3), 1.1);
    for ([_]Vec3{ .init(1, 2, 3), .init(-1, 2, 3), .init(1, -2, 3), .init(-1, -2, -0.5) }) |s| {
        const m = (Transform{ .translation = .init(4, 5, 6), .rotation = rotation, .scale = s }).matrix();
        const back: [4][4]f32 = math.sameBytes([4][4]f32, Transform.fromMatrix(m).?.matrix());
        for (math.sameBytes([4][4]f32, m), back) |e, a| for (e, a) |x, y| try std.testing.expectApproxEqAbs(x, y, 1e-5);
    }
    try std.testing.expectEqual(null, Transform.fromMatrix((Transform{ .scale = .init(1, 0, 1) }).matrix()));
}

test "mesh bounds hold every vertex after a transform" {
    const t: Transform = .{ .translation = .init(4, 5, 6), .rotation = .fromAxisAngle(.init(1, 2, 3), 1.1), .scale = .init(-1, 3, 0.5) };
    const off_centre: Mesh = .{ .vertices = &.{
        .{ .position = .init(3, 0, 0), .normal = .zero },
        .{ .position = .init(5, 1, 0), .normal = .zero },
        .{ .position = .init(3, 0, 2), .normal = .zero },
    }, .triangles = &.{} };
    for ([_]Mesh{ meshes.cube, off_centre }) |mesh| {
        const sphere = t.applySphere(mesh.bounds());
        for (mesh.vertices) |v| {
            try std.testing.expect(t.matrix().transformPoint(v.position).distance(sphere.center) <= sphere.radius + 1e-4);
        }
    }
}

test "instance validation" {
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    const mesh = meshes.cube;
    try (Instance{ .mesh = &mesh }).validate();
    // Every float of the transform is checked.
    for (0..10) |i| for ([_]f32{ nan, inf, -inf }) |bad| {
        var values: [10]f32 = math.sameBytes([10]f32, Transform{});
        values[i] = bad;
        const instance: Instance = .{ .mesh = &mesh, .transform = math.sameBytes(Transform, values) };
        try std.testing.expectError(error.InvalidTransform, instance.validate());
    };
    const no_rotation: Quat = .{ .x = 0, .y = 0, .z = 0, .w = 0 };
    try std.testing.expectError(error.InvalidTransform, (Instance{ .mesh = &mesh, .transform = .{ .rotation = no_rotation } }).validate());
    for ([_]f32{ nan, inf, -1 }) |bad| {
        const instance: Instance = .{ .mesh = &mesh, .color = .init(0, bad, 0) };
        try std.testing.expectError(error.InvalidColor, instance.validate());
    }
}

test "vertex layout is tightly packed" {
    try std.testing.expectEqual(36, @sizeOf(Vertex));
}

test "billboards face the camera" {
    const camera: Camera = .{ .position = .init(3, 5, 2), .target = .init(-1, 0, 1), .up = .init(0.2, 1, 0) };
    const forward = camera.target.sub(camera.position).normalize();
    const q = camera.facing();
    try std.testing.expect(q.rotate(.init(0, 0, 1)).distance(forward.negate()) < 1e-6);
    // Horizontal on screen.
    try std.testing.expectApproxEqAbs(0, q.rotate(.init(1, 0, 0)).dot(camera.up), 1e-6);

    const position: Vec3 = .init(10, 1, -4);
    const upright = camera.facingUpright(position);
    try std.testing.expect(upright.rotate(.init(0, 1, 0)).distance(.init(0, 1, 0)) < 1e-6);
    const towards = camera.position.sub(position);
    try std.testing.expect(upright.rotate(.init(0, 0, 1)).distance(Vec3.init(towards.x, 0, towards.z).normalize()) < 1e-6);
}
