//! Many small pictures that are born, move and die, for smoke, sparks or snow. All are drawn as one
//! mesh, so that thousands are cheap.
//!
//! In each frame, call `update`, then `face`, then tell the browser renderer with `updateMesh`. Draw
//! `mesh` with a blended, unlit material that has a round or soft texture.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Vec3 = @import("math.zig").Vec3;
const scene = @import("scene.zig");
const Vertex = scene.Vertex;
const Mesh = scene.Mesh;
const Camera = scene.Camera;

const Particles = @This();

/// All of this may change at any time. Pairs are a lowest and a highest value, or one at birth and
/// one at death.
pub const Source = struct {
    /// How many are born in a second.
    rate: f32 = 100,
    position: Vec3 = .zero,
    /// They are born within this distance.
    radius: f32 = 0,
    /// In seconds.
    life: [2]f32 = .{ 1, 2 },
    velocity: Vec3 = .init(0, 1, 0),
    /// How much the velocity differs, at most, in each direction.
    spread: f32 = 0.3,
    /// How velocities change per second.
    pull: Vec3 = .zero,
    /// The share of speed lost per second, roughly.
    drag: f32 = 0,
    /// At birth and at death.
    size: [2]f32 = .{ 0.1, 0.1 },
    color: [2]Vec3 = .{ .one, .one },
    opacity: [2]f32 = .{ 1, 0 },
    /// The fastest turn, either way, in radians per second.
    spin: f32 = 0,
};

const Particle = struct { position: Vec3, velocity: Vec3, age: f32, life: f32, angle: f32, spin: f32 };
const Entry = struct { index: u32, depth: f32 };

source: Source,
particles: []Particle,
/// How many of `particles` are alive. They come first.
count: usize = 0,
order: []Entry,
vertices: []Vertex,
triangles: [][3]u32,
prng: std.Random.DefaultPrng,
/// Parts of a birth that are left over.
due: f32 = 0,

/// No more than `most` live at once.
pub fn init(gpa: Allocator, most: u32, seed: u64, source: Source) Allocator.Error!Particles {
    const particles = try gpa.alloc(Particle, most);
    errdefer gpa.free(particles);
    const order = try gpa.alloc(Entry, most);
    errdefer gpa.free(order);
    const vertices = try gpa.alloc(Vertex, 4 * @as(usize, most));
    errdefer gpa.free(vertices);
    const triangles = try gpa.alloc([3]u32, 2 * @as(usize, most));
    @memset(vertices, .{ .position = .zero, .normal = .init(0, 0, 1) });
    for (0..most) |i| {
        const a: u32 = @intCast(4 * i);
        triangles[2 * i] = .{ a, a + 1, a + 2 };
        triangles[2 * i + 1] = .{ a, a + 2, a + 3 };
        for (vertices[a..][0..4], [_][2]f32{ .{ 0, 1 }, .{ 1, 1 }, .{ 1, 0 }, .{ 0, 0 } }) |*v, uv| v.uv = uv;
    }
    return .{ .source = source, .particles = particles, .order = order, .vertices = vertices, .triangles = triangles, .prng = .init(seed) };
}

pub fn deinit(p: *Particles, gpa: Allocator) void {
    gpa.free(p.particles);
    gpa.free(p.order);
    gpa.free(p.vertices);
    gpa.free(p.triangles);
    p.* = undefined;
}

/// Its size never changes, only where its corners are.
pub fn mesh(p: *const Particles) Mesh {
    return .{ .vertices = p.vertices, .triangles = p.triangles };
}

/// Moves on by `seconds`, and lets new ones be born.
pub fn update(p: *Particles, seconds: f32) void {
    if (!(seconds > 0)) return;
    const s = p.source;
    var i: usize = 0;
    while (i < p.count) {
        const one = &p.particles[i];
        one.age += seconds;
        if (one.age >= one.life) {
            p.count -= 1;
            one.* = p.particles[p.count];
            continue;
        }
        p.advance(one, seconds);
        i += 1;
    }
    p.due = @min(p.due + @max(0, s.rate) * seconds, @as(f32, @floatFromInt(p.particles.len)));
    while (p.due >= 1) {
        p.due -= 1;
        const one = p.add() orelse continue;
        // Born at any time since the last update, so that they do not come in bunches.
        const age = p.prng.random().float(f32) * @min(seconds, one.life / 2);
        one.age = age;
        p.advance(one, age);
    }
}

/// Lets some be born at once, as many as there is room for.
pub fn burst(p: *Particles, count: usize) void {
    for (0..count) |_| _ = p.add() orelse return;
}

fn advance(p: *const Particles, one: *Particle, seconds: f32) void {
    one.velocity = one.velocity.add(p.source.pull.scale(seconds)).scale(1 / (1 + p.source.drag * seconds));
    one.position = one.position.add(one.velocity.scale(seconds));
    one.angle += one.spin * seconds;
}

fn add(p: *Particles) ?*Particle {
    if (p.count == p.particles.len) return null;
    const s = p.source;
    const random = p.prng.random();
    const one = &p.particles[p.count];
    p.count += 1;
    one.* = .{
        .position = s.position.add(inBall(random).scale(s.radius)),
        .velocity = s.velocity.add(inBall(random).scale(s.spread)),
        .age = 0,
        .life = @max(1e-3, std.math.lerp(s.life[0], s.life[1], random.float(f32))),
        .angle = if (s.spin != 0) random.float(f32) * std.math.tau else 0,
        .spin = (random.float(f32) * 2 - 1) * s.spin,
    };
    return one;
}

fn inBall(random: std.Random) Vec3 {
    while (true) {
        const v = Vec3.init(random.float(f32), random.float(f32), random.float(f32)).scale(2).sub(.one);
        if (v.dot(v) <= 1) return v;
    }
}

/// Turns all to the camera, and puts those that are further away first, as blending needs.
pub fn face(p: *Particles, camera: Camera) void {
    const s = p.source;
    const forward = camera.target.sub(camera.position).normalize();
    const right = forward.cross(camera.up).normalize();
    const up = right.cross(forward);
    for (p.order[0..p.count], p.particles[0..p.count], 0..) |*e, one, i| {
        e.* = .{ .index = @intCast(i), .depth = one.position.sub(camera.position).dot(forward) };
    }
    std.mem.sortUnstable(Entry, p.order[0..p.count], {}, struct {
        fn further(_: void, a: Entry, b: Entry) bool {
            return a.depth > b.depth;
        }
    }.further);
    for (p.order[0..p.count], 0..) |e, i| {
        const one = p.particles[e.index];
        const t = one.age / one.life;
        const half = @max(0, std.math.lerp(s.size[0], s.size[1], t)) / 2;
        const c, const n = .{ @cos(one.angle) * half, @sin(one.angle) * half };
        const x = right.scale(c).add(up.scale(n));
        const y = up.scale(c).sub(right.scale(n));
        const color = s.color[0].lerp(s.color[1], t);
        const rgba = [4]u8{ byte(color.x), byte(color.y), byte(color.z), byte(std.math.lerp(s.opacity[0], s.opacity[1], t)) };
        const corners = [4]Vec3{ x.add(y).negate(), x.sub(y), x.add(y), y.sub(x) };
        for (p.vertices[4 * i ..][0..4], corners) |*v, corner| {
            v.position = one.position.add(corner);
            v.normal = forward.negate();
            v.color = rgba;
        }
    }
    // The rest have no size, so nothing of them is drawn.
    for (p.vertices[4 * p.count ..]) |*v| v.position = .zero;
}

fn byte(v: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
}

const testing = std.testing;

test "births, deaths and a limit" {
    var p: Particles = try .init(testing.allocator, 150, 1, .{ .rate = 100, .life = .{ 1, 1 } });
    defer p.deinit(testing.allocator);
    for (0..30) |_| p.update(1.0 / 60.0);
    try testing.expect(p.count >= 49 and p.count <= 50);
    for (0..300) |_| p.update(1.0 / 60.0);
    try testing.expect(p.count >= 96 and p.count <= 102);
    p.burst(1000);
    try testing.expectEqual(150, p.count);
    p.source.rate = 0;
    for (0..70) |_| p.update(1.0 / 60.0);
    try testing.expectEqual(0, p.count);
}

test "they fall as forces say" {
    var p: Particles = try .init(testing.allocator, 1, 1, .{ .rate = 0, .life = .{ 9, 9 }, .velocity = .init(1, 5, 0), .spread = 0, .pull = .init(0, -10, 0) });
    defer p.deinit(testing.allocator);
    p.burst(1);
    for (0..200) |_| p.update(0.005);
    try testing.expect(p.particles[0].position.distance(.init(1, 0, 0)) < 0.03);
}

test "they face the camera, the furthest first, and fade" {
    var p: Particles = try .init(testing.allocator, 8, 1, .{ .rate = 0, .life = .{ 2, 2 }, .radius = 2, .velocity = .zero, .spread = 0, .size = .{ 0.2, 0.4 }, .spin = 1 });
    defer p.deinit(testing.allocator);
    p.burst(5);
    p.update(1);
    const camera: Camera = .{ .position = .init(3, 4, 5) };
    p.face(camera);
    const m = p.mesh();
    try m.validate();
    var last = std.math.inf(f32);
    const forward = camera.position.normalize().negate();
    for (m.triangles[0..10], 0..) |t, i| {
        const a, const b, const c = .{ m.vertices[t[0]], m.vertices[t[1]], m.vertices[t[2]] };
        const n = b.position.sub(a.position).cross(c.position.sub(a.position));
        // Half of a square of 0.3.
        try testing.expectApproxEqAbs(0.045, n.length() / 2, 1e-5);
        try testing.expect(n.normalize().dot(forward) < -0.999);
        try testing.expect(a.color[3] == 127 or a.color[3] == 128);
        if (i % 2 == 1) continue;
        const depth = a.position.lerp(c.position, 0.5).sub(camera.position).dot(forward);
        try testing.expect(depth <= last);
        last = depth;
    }
    for (m.vertices[20..]) |v| try testing.expectEqual(Vec3.zero, v.position);
}
