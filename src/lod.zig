//! Levels of detail: the same object with fewer and fewer triangles, for when it is far away.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Vec3 = @import("math.zig").Vec3;
const scene = @import("scene.zig");
const Mesh = scene.Mesh;
const Instance = scene.Instance;
const Camera = scene.Camera;
const geometry = @import("geometry.zig");
const simplify = @import("simplify.zig");

pub const Level = struct {
    mesh: Mesh,
    /// About how far its surface is from that of the first level, in the units of the mesh.
    err: f32,
};

/// The caller releases it with `deinit`. Must stay where it is while instances refer to its meshes.
pub const Levels = struct {
    /// From fine to coarse.
    items: []Level,
    bounds: geometry.Sphere,

    pub fn deinit(l: Levels, gpa: Allocator) void {
        for (l.items) |level| level.mesh.deinit(gpa);
        gpa.free(l.items);
    }

    /// The coarsest level that looks right. `height` is that of the picture in pixels, and
    /// `tolerance` how many pixels the surface may be off.
    pub fn choose(l: *const Levels, transform: scene.Transform, camera: Camera, height: f32, tolerance: f32) *const Mesh {
        const s = transform.applySphere(l.bounds);
        const scale = @max(@abs(transform.scale.x), @abs(transform.scale.y), @abs(transform.scale.z));
        const pixels = pixelsPerUnit(camera, height, camera.position.distance(s.center) - s.radius);
        var i = l.items.len - 1;
        while (i > 0 and !(l.items[i].err * scale * pixels <= tolerance)) i -= 1;
        return &l.items[i].mesh;
    }
};

/// How large one unit looks at a distance.
fn pixelsPerUnit(camera: Camera, height: f32, distance: f32) f32 {
    if (camera.orthographic_height) |h| return height / h;
    if (distance <= 0) return std.math.inf(f32);
    return height / (2 * @tan(camera.fov_y / 2) * distance);
}

/// Makes up to `count` levels, each with about half as many triangles as the one before. The first
/// is a copy of the mesh. There are fewer if the mesh cannot get simpler without losing its shape.
pub fn build(gpa: Allocator, mesh: Mesh, count: usize) (Allocator.Error || error{InvalidMesh})!Levels {
    mesh.validate() catch return error.InvalidMesh;
    var items: std.ArrayList(Level) = .empty;
    errdefer {
        for (items.items) |level| level.mesh.deinit(gpa);
        items.deinit(gpa);
    }
    try items.ensureTotalCapacityPrecise(gpa, @max(1, count));
    const vertices = try gpa.dupe(scene.Vertex, mesh.vertices);
    {
        errdefer gpa.free(vertices);
        items.appendAssumeCapacity(.{ .mesh = .{ .vertices = vertices, .triangles = try gpa.dupe([3]u32, mesh.triangles) }, .err = 0 });
    }
    const bounds = mesh.bounds();
    while (items.items.len < count) {
        const last = items.items[items.items.len - 1];
        const wanted = last.mesh.triangles.len / 2;
        const r = try simplify.simplify(gpa, last.mesh, .{ .triangles = wanted });
        const unlike = !(last.err + r.err <= bounds.radius / 4);
        if (unlike or r.mesh.triangles.len == 0 or r.mesh.triangles.len > wanted + wanted / 2) {
            r.mesh.deinit(gpa);
            break;
        }
        // Each level is off by its own error and those before it.
        items.appendAssumeCapacity(.{ .mesh = r.mesh, .err = last.err + r.err });
    }
    return .{ .items = try items.toOwnedSlice(gpa), .bounds = bounds };
}

const testing = std.testing;

test "coarser with distance, and never off by more than allowed" {
    const gpa = testing.allocator;
    const sphere = try @import("shapes.zig").sphere(gpa, .{ .radius = 1, .segments = 64, .rings = 32 });
    defer sphere.deinit(gpa);
    const levels = try build(gpa, sphere, 6);
    defer levels.deinit(gpa);
    try testing.expectEqual(6, levels.items.len);
    for (levels.items[0..5], levels.items[1..]) |a, b| {
        try testing.expect(b.mesh.triangles.len <= a.mesh.triangles.len / 2 and b.err > a.err);
    }
    var last: usize = 0;
    for (0..60) |i| {
        const distance = 1.5 * std.math.pow(f32, 1.15, @floatFromInt(i));
        const camera: Camera = .{ .position = .init(0, 0, distance) };
        const mesh = levels.choose(.{}, camera, 1080, 1);
        const k = (@intFromPtr(mesh) - @intFromPtr(levels.items.ptr)) / @sizeOf(Level);
        try testing.expect(k >= last);
        last = k;
        if (k > 0) try testing.expect(levels.items[k].err * 1080 / (2 * @tan(camera.fov_y / 2) * (distance - 1)) <= 1);
    }
    try testing.expectEqual(5, last);
    // From inside, and larger objects need more detail.
    try testing.expectEqual(&levels.items[0].mesh, levels.choose(.{}, .{ .position = .init(0, 0, 0.5) }, 1080, 1));
    const far: Camera = .{ .position = .init(0, 0, 5000) };
    try testing.expectEqual(&levels.items[5].mesh, levels.choose(.{}, far, 1080, 1));
    try testing.expect(&levels.items[5].mesh != levels.choose(.{ .scale = .splat(500) }, far, 1080, 1));
}

test "a mesh that cannot get simpler has one level" {
    const levels = try build(testing.allocator, scene.meshes.plane, 4);
    defer levels.deinit(testing.allocator);
    try testing.expectEqual(1, levels.items.len);
}
