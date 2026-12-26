//! Particles that go on for ever, and whose places follow from the time alone. Nothing has to be
//! remembered from frame to frame, so a GPU can work out a hundred thousand of them by itself.
//!
//! They are not sorted by distance. Draw `mesh` with a material whose `alpha` is `.add`, for sparks, fire
//! and dust in the light. `Particles` can do smoke, bursts and changes on the way.
//!
//! In each frame, call `Renderer.updateSpray` in a browser, or `update` elsewhere.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("math.zig");
const Vec3 = math.Vec3;
const scene = @import("scene.zig");
const Vertex = scene.Vertex;
const Mesh = scene.Mesh;
const Camera = scene.Camera;
const geometry = @import("geometry.zig");
const Source = @import("Particles.zig").Source;

const Spray = @This();

/// Its `rate` has no meaning here: all are alive, and each is born again when it dies.
source: Source,
seed: u32,
vertices: []Vertex,
/// Belongs to the renderer or to the caller of `update`, by its address.
mesh: Mesh,

pub fn init(gpa: Allocator, count: u32, seed: u32, source: Source) Allocator.Error!Spray {
    const vertices = try gpa.alloc(Vertex, 4 * @as(usize, count));
    errdefer gpa.free(vertices);
    const triangles = try gpa.alloc([3]u32, 2 * @as(usize, count));
    for (0..count) |i| {
        const a: u32 = @intCast(4 * i);
        triangles[2 * i] = .{ a, a + 1, a + 2 };
        triangles[2 * i + 1] = .{ a, a + 2, a + 3 };
        for (vertices[a..][0..4], [_][2]f32{ .{ 0, 1 }, .{ 1, 1 }, .{ 1, 0 }, .{ 0, 0 } }) |*v, uv| {
            v.* = .{ .position = .zero, .normal = .init(0, 0, 1), .uv = uv };
        }
    }
    return .{ .source = source, .seed = seed, .vertices = vertices, .mesh = .{ .vertices = vertices, .triangles = triangles } };
}

pub fn deinit(s: *Spray, gpa: Allocator) void {
    s.mesh.deinit(gpa);
    s.* = undefined;
}

/// What the shader reads. Matches `Spray` in spray.wgsl.
pub const Uniforms = extern struct {
    position: Vec3,
    radius: f32,
    velocity: Vec3,
    spread: f32,
    pull: Vec3,
    drag: f32,
    color_from: Vec3,
    opacity_from: f32,
    color_to: Vec3,
    opacity_to: f32,
    right: Vec3,
    spin: f32,
    up: Vec3,
    time: f32,
    normal: Vec3,
    count: u32,
    life: [2]f32,
    size: [2]f32,
    seed: u32,
    padding: [3]u32 = @splat(0),

    pub fn init(s: Spray, time: f32, camera: Camera) Uniforms {
        const from = s.source;
        const forward = camera.target.sub(camera.position).normalize();
        const right = forward.cross(camera.up).normalize();
        return .{
            .position = from.position,
            .radius = from.radius,
            .velocity = from.velocity,
            .spread = from.spread,
            .pull = from.pull,
            .drag = from.drag,
            .color_from = from.color[0],
            .opacity_from = from.opacity[0],
            .color_to = from.color[1],
            .opacity_to = from.opacity[1],
            .right = right,
            .spin = from.spin,
            .up = right.cross(forward),
            .time = time,
            .normal = forward.negate(),
            .count = @intCast(s.vertices.len / 4),
            .life = from.life,
            .size = from.size,
            .seed = s.seed,
        };
    }
};

/// Numbers that look random but follow from a first one.
const Chance = struct {
    state: u32,

    fn mix(v: u32) u32 {
        const state = v *% 747796405 +% 2891336453;
        const word = ((state >> @intCast((state >> 28) + 4)) ^ state) *% 277803737;
        return (word >> 22) ^ word;
    }

    /// From 0 to 1.
    fn next(c: *Chance) f32 {
        c.state = mix(c.state);
        return @as(f32, @floatFromInt(c.state >> 8)) / 16777216.0;
    }

    fn inBall(c: *Chance) Vec3 {
        const z = c.next() * 2 - 1;
        const angle = c.next() * std.math.tau;
        const size = std.math.cbrt(c.next());
        const flat = @sqrt(@max(0, 1 - z * z));
        return Vec3.init(flat * @cos(angle), flat * @sin(angle), z).scale(size);
    }
};

/// Puts all where they are at `time`, in seconds, turned to the camera.
pub fn update(s: *Spray, time: f32, camera: Camera) void {
    const u: Uniforms = .init(s.*, time, camera);
    for (0..u.count) |i| {
        var steady: Chance = .{ .state = Chance.mix(@as(u32, @intCast(i)) ^ Chance.mix(u.seed)) };
        const life = @max(1e-3, std.math.lerp(u.life[0], u.life[1], steady.next()));
        const turns = u.time / life - steady.next();
        const share = @max(turns, 0) - @floor(@max(turns, 0));
        const age = share * life;
        // Every life is different.
        var c: Chance = .{ .state = steady.state ^ Chance.mix(@intFromFloat(std.math.clamp(@floor(turns), 0, 4e9))) };

        const start = u.position.add(c.inBall().scale(u.radius));
        const velocity = u.velocity.add(c.inBall().scale(u.spread));
        const turned = c.next() * std.math.tau * @as(f32, if (u.spin != 0) 1 else 0);
        const angle = turned + (c.next() * 2 - 1) * u.spin * age;
        const place = start.add(wayAt(u.pull, u.drag, velocity, age));

        const half = if (turns >= 0) @max(0, std.math.lerp(u.size[0], u.size[1], share)) / 2 else 0;
        const x = u.right.scale(@cos(angle) * half).add(u.up.scale(@sin(angle) * half));
        const y = u.up.scale(@cos(angle) * half).sub(u.right.scale(@sin(angle) * half));
        const color = u.color_from.lerp(u.color_to, share);
        const rgba = [4]u8{ byte(color.x), byte(color.y), byte(color.z), byte(std.math.lerp(u.opacity_from, u.opacity_to, share)) };
        for (s.vertices[4 * i ..][0..4], [4]Vec3{ x.add(y).negate(), x.sub(y), x.add(y), y.sub(x) }) |*v, corner| {
            v.position = place.add(corner);
            v.normal = u.normal;
            v.color = rgba;
        }
    }
}

/// How far something gets that is pulled and slowed down.
fn wayAt(pull: Vec3, drag: f32, velocity: Vec3, age: f32) Vec3 {
    if (drag > 1e-3) {
        const last = pull.scale(1 / drag);
        return last.scale(age).add(velocity.sub(last).scale((1 - @exp(-drag * age)) / drag));
    }
    return velocity.scale(age).add(pull.scale(age * age / 2));
}

fn byte(v: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
}

/// Contains all at any time.
pub fn bounds(s: Spray) geometry.Sphere {
    const from = s.source;
    const longest = @max(1e-3, from.life[0], from.life[1]);
    var box: geometry.Aabb = .empty;
    const steps = 16;
    for (0..steps + 1) |i| {
        const age = longest * @as(f32, @floatFromInt(i)) / steps;
        box = box.including(from.position.add(wayAt(from.pull, from.drag, from.velocity, age)));
    }
    // The way bends between two steps, by at most this much.
    const step = longest / steps;
    const speeding = from.pull.length() + from.velocity.length() * @max(0, from.drag);
    const extra = from.radius + from.spread * longest + @max(0, from.size[0], from.size[1]) + speeding * step * step;
    return .{ .center = box.center(), .radius = box.halfSize().length() + extra };
}

const testing = std.testing;

test "all stay within the bounds, and are born again elsewhere" {
    const gpa = testing.allocator;
    const sources = [_]Source{
        .{ .life = .{ 0.5, 2 }, .velocity = .init(1, 5, 0), .spread = 1, .pull = .init(0, -10, 0), .size = .{ 0.1, 0.3 }, .spin = 3, .radius = 0.5, .position = .init(3, 0, 0) },
        .{ .life = .{ 1, 3 }, .velocity = .init(8, 5, 0), .spread = 0.5, .pull = .init(0, -10, 2), .drag = 2, .size = .{ 0.2, 0 } },
    };
    for (sources) |source| {
        var s: Spray = try .init(gpa, 300, 7, source);
        defer s.deinit(gpa);
        const sphere = s.bounds();
        try testing.expect(sphere.radius < 20);
        const camera: Camera = .{ .position = .init(3, 4, 15) };
        var seen: [2]Vec3 = undefined;
        for (0..40) |i| {
            s.update(@as(f32, @floatFromInt(i)) * 0.37 + 4, camera);
            try s.mesh.validate();
            for (s.vertices) |v| try testing.expect(v.position.distance(sphere.center) <= sphere.radius);
            if (i < 2) seen[i] = s.vertices[0].position;
        }
        try testing.expect(seen[0].distance(seen[1]) > 0.01);
    }
}

test "a few start at once, and more follow" {
    const gpa = testing.allocator;
    var s: Spray = try .init(gpa, 1000, 1, .{ .life = .{ 2, 2 }, .size = .{ 0.1, 0.1 } });
    defer s.deinit(gpa);
    for ([_]f32{ 0, 0.5, 1, 2 }, [_]usize{ 0, 250, 500, 1000 }) |time, expected| {
        s.update(time, .{ .position = .init(0, 0, 5) });
        var alive: usize = 0;
        for (0..1000) |i| alive += @intFromBool(s.vertices[4 * i].position.distance(s.vertices[4 * i + 2].position) > 0.05);
        try testing.expect(@abs(@as(f32, @floatFromInt(alive)) - @as(f32, @floatFromInt(expected))) < 60);
    }
}

test "drag follows small steps" {
    var place: Vec3 = .zero;
    var velocity: Vec3 = .init(4, 2, 0);
    const pull: Vec3 = .init(0, -9, 1);
    for (0..20000) |_| {
        velocity = velocity.add(pull.sub(velocity.scale(1.5)).scale(1e-4));
        place = place.add(velocity.scale(1e-4));
    }
    try testing.expect(place.distance(wayAt(pull, 1.5, .init(4, 2, 0), 2)) < 1e-2);
    try testing.expect(wayAt(pull, 2e-3, .init(4, 2, 0), 2).distance(wayAt(pull, 0, .init(4, 2, 0), 2)) < 0.05);
}
