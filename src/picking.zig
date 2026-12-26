//! Finds what a ray hits, for example under the pointer. Tests every
//! triangle, which is fine for small scenes.

const std = @import("std");
const math = @import("math.zig");
const Vec3 = math.Vec3;
const Ray = @import("geometry.zig").Ray;
const scene = @import("scene.zig");
const Instance = scene.Instance;
const Mesh = scene.Mesh;

pub const MeshHit = struct {
    /// Index into the mesh's triangles.
    triangle: u32,
    where: Ray.TriangleHit,
};

/// The nearest hit closer than `limit`, in multiples of the ray's direction.
pub fn hitMesh(ray: Ray, mesh: Mesh, limit: f32) ?MeshHit {
    var best: ?MeshHit = null;
    for (0..mesh.triangles.len) |i| {
        if (hitTriangle(ray, mesh, @intCast(i), if (best) |b| b.where.t else limit)) |h| best = h;
    }
    return best;
}

pub fn hitTriangle(ray: Ray, mesh: Mesh, index: u32, limit: f32) ?MeshHit {
    const t = mesh.triangles[index];
    const v = mesh.vertices;
    const where = ray.hitTriangle(v[t[0]].position, v[t[1]].position, v[t[2]].position) orelse return null;
    return if (where.t < limit) .{ .triangle = index, .where = where } else null;
}

pub const Hit = struct {
    /// Index into the instances.
    instance: usize,
    triangle: u32,
    /// Distance in multiples of the length of the ray's direction.
    t: f32,
    position: Vec3,
    /// Points out of the triangle, also when it was hit from behind. Length 1.
    normal: Vec3,
    uv: [2]f32,
    /// Whether the ray came from outside.
    front: bool,

    pub fn from(ray: Ray, instance: Instance, index: usize, hit: MeshHit) Hit {
        const t = instance.mesh.triangles[hit.triangle];
        const a, const b, const c = .{ instance.mesh.vertices[t[0]], instance.mesh.vertices[t[1]], instance.mesh.vertices[t[2]] };
        const w = hit.where;
        var uv: [2]f32 = undefined;
        for (&uv, a.uv, b.uv, c.uv) |*o, x, y, z| o.* = x + (y - x) * w.u + (z - x) * w.v;
        const m = instance.transform.matrix();
        const p = m.transformPoint(a.position);
        const face = m.transformPoint(b.position).sub(p).cross(m.transformPoint(c.position).sub(p)).normalize();
        // Mirroring turns triangles inside out.
        const s = instance.transform.scale;
        const normal = if (s.x * s.y * s.z < 0) face.negate() else face;
        return .{
            .instance = index,
            .triangle = hit.triangle,
            .t = w.t,
            .position = ray.at(w.t),
            .normal = normal,
            .uv = uv,
            .front = normal.dot(ray.direction) < 0,
        };
    }
};

/// The ray as seen by the instance's mesh. Null if its scale is zero in some direction.
pub fn toMesh(ray: Ray, instance: Instance) ?Ray {
    return ray.transform(instance.transform.matrix().inverse() orelse return null);
}

/// The nearest hit.
pub fn pick(ray: Ray, instances: []const Instance) ?Hit {
    var best: ?Hit = null;
    for (instances, 0..) |instance, i| {
        const limit = if (best) |b| b.t else std.math.inf(f32);
        const local = toMesh(ray, instance) orelse continue;
        if (hitMesh(local, instance.mesh.*, limit)) |h| best = .from(ray, instance, i, h);
    }
    return best;
}

const testing = std.testing;

test "the nearest object under a pixel" {
    const camera: scene.Camera = .{ .position = .init(0, 0, 10), .fov_y = std.math.pi / 2.0 };
    const cube = &scene.meshes.cube;
    const instances = [_]Instance{
        .{ .mesh = cube, .transform = .{ .translation = .init(0, 0, -5) } },
        .{ .mesh = cube, .transform = .{ .scale = .init(-2, 2, 2) } },
        .{ .mesh = cube, .transform = .{ .scale = .init(1, 0, 1) } },
    };
    // The middle of the window.
    const hit = pick(camera.ray(100, 50, 200, 100), &instances).?;
    try testing.expectEqual(1, hit.instance);
    try testing.expect(hit.position.distance(.init(0, 0, 1)) < 1e-5);
    try testing.expect(hit.normal.distance(.init(0, 0, 1)) < 1e-6);
    try testing.expect(hit.front);
    try testing.expectApproxEqAbs(0.5, hit.uv[0], 1e-5);
    try testing.expectEqual(null, pick(camera.ray(0, 0, 200, 100), &instances));
    // Seen from inside.
    const inside = pick(.{ .origin = .zero, .direction = .init(0, 0, 2) }, &instances).?;
    try testing.expect(!inside.front and inside.t == 0.5);
}

test "rays go where the camera projects" {
    for ([_]?f32{ null, 6 }) |height| {
        const camera: scene.Camera = .{ .position = .init(3, 4, 5), .target = .init(1, 0, 0), .orthographic_height = height };
        const ray = camera.ray(30, 80, 200, 100);
        const p = (try camera.viewProjection(2)).mulVec(.init(ray.at(7).x, ray.at(7).y, ray.at(7).z, 1));
        try testing.expectApproxEqAbs((p.x / p.w + 1) / 2 * 200, 30, 1e-2);
        try testing.expectApproxEqAbs((1 - p.y / p.w) / 2 * 100, 80, 1e-2);
    }
}
