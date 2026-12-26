//! Generated meshes. The caller owns each result and releases it with `Mesh.deinit`.
//!
//! All are centred on the origin, with Y as the axis where there is one. Textures run once around
//! the axis and from top to bottom.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("math.zig");
const Vec3 = math.Vec3;
const Quat = math.Quat;
const scene = @import("scene.zig");
const triangulate = @import("triangulate.zig");
const Mesh = scene.Mesh;
const Vertex = scene.Vertex;

pub const Error = error{
    /// A size is not positive and finite, or there are too few or too many segments.
    InvalidShape,
} || Allocator.Error;

pub const SphereOptions = struct {
    radius: f32 = 0.5,
    /// Around the axis; at least 3.
    segments: u32 = 32,
    /// From pole to pole; at least 2.
    rings: u32 = 16,
};

pub fn sphere(gpa: Allocator, o: SphereOptions) Error!Mesh {
    try check(&.{o.radius}, &.{ .{ o.segments, 3 }, .{ o.rings, 2 } });
    var b: Builder = .{ .gpa = gpa };
    defer b.deinit();
    const profile = try gpa.alloc(Vertex, o.rings + 1);
    defer gpa.free(profile);
    for (profile, 0..) |*p, i| p.* = arcPoint(o.radius, .zero, std.math.pi * fraction(i, o.rings));
    try b.revolve(profile, o.segments);
    return b.finish();
}

pub const CapsuleOptions = struct {
    radius: f32 = 0.25,
    /// Of the straight part, so the whole is `height + 2 * radius` tall.
    height: f32 = 0.5,
    segments: u32 = 32,
    /// In each rounded end; at least 1.
    rings: u32 = 8,
};

pub fn capsule(gpa: Allocator, o: CapsuleOptions) Error!Mesh {
    try check(&.{ o.radius, o.height }, &.{ .{ o.segments, 3 }, .{ o.rings, 1 } });
    var b: Builder = .{ .gpa = gpa };
    defer b.deinit();
    const half = try gpa.alloc(Vertex, 2 * (o.rings + 1));
    defer gpa.free(half);
    for (0..o.rings + 1) |i| {
        const angle = std.math.pi / 2.0 * fraction(i, o.rings);
        half[i] = arcPoint(o.radius, .init(0, o.height / 2, 0), angle);
        half[o.rings + 1 + i] = arcPoint(o.radius, .init(0, -o.height / 2, 0), std.math.pi / 2.0 + angle);
    }
    try b.revolve(half, o.segments);
    return b.finish();
}

pub const CylinderOptions = struct {
    /// Zero for a cone. At most one radius may be zero.
    top_radius: f32 = 0.5,
    bottom_radius: f32 = 0.5,
    height: f32 = 1,
    segments: u32 = 32,
    /// Closes the ends.
    caps: bool = true,
};

/// A cylinder, or a cone cut short, or a cone.
pub fn cylinder(gpa: Allocator, o: CylinderOptions) Error!Mesh {
    try check(&.{ o.height, @max(o.top_radius, o.bottom_radius) }, &.{.{ o.segments, 3 }});
    if (!(o.top_radius >= 0 and o.bottom_radius >= 0)) return error.InvalidShape;
    var b: Builder = .{ .gpa = gpa };
    defer b.deinit();
    const normal = Vec3.init(o.height, o.bottom_radius - o.top_radius, 0).normalize();
    const top: Vec3 = .init(o.top_radius, o.height / 2, 0);
    const bottom: Vec3 = .init(o.bottom_radius, -o.height / 2, 0);
    try b.revolve(&.{ .{ .position = top, .normal = normal }, .{ .position = bottom, .normal = normal } }, o.segments);
    if (o.caps) {
        const up: Vec3 = .init(0, 1, 0);
        const down = up.negate();
        if (o.top_radius > 0) try b.revolve(&.{
            .{ .position = .init(0, top.y, 0), .normal = up },
            .{ .position = top, .normal = up },
        }, o.segments);
        if (o.bottom_radius > 0) try b.revolve(&.{
            .{ .position = bottom, .normal = down },
            .{ .position = .init(0, bottom.y, 0), .normal = down },
        }, o.segments);
    }
    return b.finish();
}

pub const ConeOptions = struct { radius: f32 = 0.5, height: f32 = 1, segments: u32 = 32, caps: bool = true };

pub fn cone(gpa: Allocator, o: ConeOptions) Error!Mesh {
    return cylinder(gpa, .{ .top_radius = 0, .bottom_radius = o.radius, .height = o.height, .segments = o.segments, .caps = o.caps });
}

pub const TorusOptions = struct {
    /// From the centre to the middle of the tube.
    radius: f32 = 0.35,
    tube_radius: f32 = 0.15,
    segments: u32 = 48,
    /// Around the tube; at least 3.
    tube_segments: u32 = 16,
};

pub fn torus(gpa: Allocator, o: TorusOptions) Error!Mesh {
    try check(&.{ o.radius, o.tube_radius }, &.{ .{ o.segments, 3 }, .{ o.tube_segments, 3 } });
    if (o.tube_radius > o.radius) return error.InvalidShape;
    var b: Builder = .{ .gpa = gpa };
    defer b.deinit();
    const profile = try gpa.alloc(Vertex, o.tube_segments + 1);
    defer gpa.free(profile);
    for (profile, 0..) |*p, i| p.* = arcPoint(o.tube_radius, .init(o.radius, 0, 0), std.math.tau * fraction(i % o.tube_segments, o.tube_segments));
    try b.revolve(profile, o.segments);
    return b.finish();
}

pub const GridOptions = struct { width: f32 = 1, depth: f32 = 1, columns: u32 = 1, rows: u32 = 1 };

/// A flat rectangle in the XZ plane facing +Y, divided into cells.
pub fn grid(gpa: Allocator, o: GridOptions) Error!Mesh {
    try check(&.{ o.width, o.depth }, &.{ .{ o.columns, 1 }, .{ o.rows, 1 } });
    var b: Builder = .{ .gpa = gpa };
    defer b.deinit();
    for (0..o.rows + 1) |j| for (0..o.columns + 1) |i| {
        try b.vertices.append(gpa, .{
            .position = .init((fraction(i, o.columns) - 0.5) * o.width, 0, (fraction(j, o.rows) - 0.5) * o.depth),
            .normal = .init(0, 1, 0),
            .uv = .{ fraction(i, o.columns), fraction(j, o.rows) },
        });
    };
    try b.connect(0, o.rows, o.columns);
    return b.finish();
}

pub const LatheOptions = struct {
    segments: u32 = 48,
    /// Corners of the profile that turn by less than this, in radians, look round.
    smooth: f32 = 0.6,
};

/// Turns a profile about the Y axis, as a potter does. Each point is a distance from the axis and a
/// height, from top to bottom along the outside. To be closed, it must start and end on the axis.
pub fn lathe(gpa: Allocator, profile: []const [2]f32, o: LatheOptions) Error!Mesh {
    try check(&.{}, &.{.{ o.segments, 3 }});
    if (profile.len < 2) return error.InvalidShape;
    for (profile, 0..) |p, i| {
        if (!(p[0] >= 0 and std.math.isFinite(p[0]) and std.math.isFinite(p[1]))) return error.InvalidShape;
        if (i > 0 and std.meta.eql(p, profile[i - 1])) return error.InvalidShape;
    }
    var b: Builder = .{ .gpa = gpa };
    defer b.deinit();
    var points: std.ArrayList(Vertex) = .empty;
    defer points.deinit(gpa);
    for (0..profile.len) |i| {
        const at: Vec3 = .init(profile[i][0], profile[i][1], 0);
        const above: ?Vec3 = if (i > 0) sideNormal(profile[i - 1], profile[i]) else null;
        const below: ?Vec3 = if (i + 1 < profile.len) sideNormal(profile[i], profile[i + 1]) else null;
        const round = above != null and below != null and above.?.dot(below.?) > @cos(o.smooth);
        try points.append(gpa, .{ .position = at, .normal = if (round) above.?.add(below.?).normalize() else above orelse below.? });
        if (round or above == null) continue;
        try b.revolve(points.items, o.segments);
        points.clearRetainingCapacity();
        if (below) |n| try points.append(gpa, .{ .position = at, .normal = n });
    }
    return b.finish();
}

/// Out of a line that runs down on the outside.
fn sideNormal(from: [2]f32, to: [2]f32) Vec3 {
    return Vec3.init(from[1] - to[1], to[0] - from[0], 0).normalize();
}

pub const ExtrudeOptions = struct {
    depth: f32 = 1,
    /// Corners of the outline that turn by less than this, in radians, look round.
    smooth: f32 = 0.6,
};

/// Gives a flat shape in the XY plane some depth along Z. The first contour is its outline and the
/// others are holes, whichever way round they go. Lines must not cross.
pub fn extrude(gpa: Allocator, contours: []const []const [2]f32, o: ExtrudeOptions) Error!Mesh {
    try check(&.{o.depth}, &.{});
    if (contours.len == 0) return error.InvalidShape;
    var low: [2]f32 = @splat(std.math.inf(f32));
    var high: [2]f32 = @splat(-std.math.inf(f32));
    for (contours) |c| {
        if (c.len < 3) return error.InvalidShape;
        for (c, 0..) |p, i| {
            if (!std.math.isFinite(p[0]) or !std.math.isFinite(p[1]) or std.meta.eql(p, c[(i + 1) % c.len])) return error.InvalidShape;
            low = .{ @min(low[0], p[0]), @min(low[1], p[1]) };
            high = .{ @max(high[0], p[0]), @max(high[1], p[1]) };
        }
    }
    if (low[0] == high[0] or low[1] == high[1]) return error.InvalidShape;
    var b: Builder = .{ .gpa = gpa };
    defer b.deinit();
    const triangles = try triangulate.polygon(gpa, contours);
    defer gpa.free(triangles);
    for ([_]f32{ 1, -1 }) |side| {
        const first: u32 = @intCast(b.vertices.items.len);
        for (contours) |c| for (c) |p| {
            const u = (p[0] - low[0]) / (high[0] - low[0]);
            try b.vertices.append(gpa, .{
                .position = .init(p[0], p[1], side * o.depth / 2),
                .normal = .init(0, 0, side),
                .uv = .{ if (side > 0) u else 1 - u, (high[1] - p[1]) / (high[1] - low[1]) },
            });
        };
        for (triangles) |t| {
            try b.triangles.append(gpa, if (side > 0) .{ first + t[0], first + t[1], first + t[2] } else .{ first + t[0], first + t[2], first + t[1] });
        }
    }
    for (contours, 0..) |c, k| {
        // Outlines go counter-clockwise and holes clockwise, so that the solid is always to the left.
        const forward = (triangulate.area(c) > 0) == (k == 0);
        const n = c.len;
        const at = struct {
            fn at(points: []const [2]f32, i: usize, ahead: bool) [2]f32 {
                const m = points.len;
                return points[if (ahead) i % m else m - 1 - i % m];
            }
        }.at;
        for (0..n) |i| {
            const before, const from, const to, const after = .{ at(c, i + n - 1, forward), at(c, i, forward), at(c, i + 1, forward), at(c, i + 2, forward) };
            // This points inwards for lines that run down on the outside, and so has to be turned.
            const normal = sideNormal(from, to).negate();
            const first: u32 = @intCast(b.vertices.items.len);
            for ([_][2]f32{ from, to }, [_]Vec3{ sideNormal(before, from).negate(), sideNormal(to, after).negate() }, 0..) |p, other, end| {
                const round = normal.dot(other) > @cos(o.smooth);
                for ([_]f32{ 0.5, -0.5 }, 0..) |z, row| try b.vertices.append(gpa, .{
                    .position = .init(p[0], p[1], z * o.depth),
                    .normal = if (round) normal.add(other).normalize() else normal,
                    .uv = .{ fraction(i + end, @intCast(n)), @floatFromInt(row) },
                });
            }
            try b.triangles.append(gpa, .{ first, first + 1, first + 2 });
            try b.triangles.append(gpa, .{ first + 2, first + 1, first + 3 });
        }
    }
    return b.finish();
}

pub const TubeOptions = struct {
    radius: f32 = 0.1,
    /// One for each point, instead of `radius`.
    radii: ?[]const f32 = null,
    segments: u32 = 12,
    /// Joins the end to the start.
    closed: bool = false,
    caps: bool = true,
};

/// A tube around a line through points, such as from `curves.Path.evenly`.
pub fn tube(gpa: Allocator, points: []const Vec3, o: TubeOptions) Error!Mesh {
    try check(&.{o.radius}, &.{.{ o.segments, 3 }});
    const n = points.len;
    if (n < @as(usize, if (o.closed) 3 else 2)) return error.InvalidShape;
    if (o.radii) |radii| {
        if (radii.len != n) return error.InvalidShape;
        try check(radii, &.{});
    }
    for (points, 0..) |p, i| {
        if (!p.isFinite() or ((i + 1 < n or o.closed) and std.meta.eql(p, points[(i + 1) % n]))) return error.InvalidShape;
    }
    // Turning from each direction to the next in the shortest way keeps the tube from twisting.
    const frames = try gpa.alloc([2]Vec3, n);
    defer gpa.free(frames);
    for (frames, 0..) |*f, i| {
        const before = if (i > 0) points[i - 1] else if (o.closed) points[n - 1] else points[0];
        const after = if (i + 1 < n) points[i + 1] else if (o.closed) points[0] else points[n - 1];
        // Seen from the point, so that far steps do not count more than near ones.
        const direction = points[i].sub(before).normalize().add(after.sub(points[i]).normalize());
        const forward = if (direction.maxAbs() > 1e-5) direction.normalize() else after.sub(points[i]).normalize();
        f.* = .{ forward, if (i == 0) forward.perpendicular() else follow(frames[i - 1], forward) };
    }
    var twist: f32 = 0;
    if (o.closed) {
        // What is missing after a full round is spread over all of it.
        const end = follow(frames[n - 1], frames[0][0]);
        twist = -std.math.atan2(frames[0][1].cross(end).dot(frames[0][0]), frames[0][1].dot(end));
    }
    var b: Builder = .{ .gpa = gpa };
    defer b.deinit();
    const rows: u32 = @intCast(if (o.closed) n else n - 1);
    for (0..rows + 1) |j| {
        const i = j % n;
        const forward, const start = frames[i];
        const side = forward.cross(start);
        // The last row repeats the first exactly, so there is no gap.
        const extra = twist * fraction(i, rows);
        for (0..o.segments + 1) |k| {
            const angle = extra - std.math.tau * fraction(k % o.segments, o.segments);
            const normal = start.scale(@cos(angle)).add(side.scale(@sin(angle)));
            const radius = if (o.radii) |radii| radii[i] else o.radius;
            try b.vertices.append(gpa, .{
                .position = points[i].add(normal.scale(radius)),
                .normal = normal,
                .uv = .{ fraction(k, o.segments), fraction(j, rows) },
            });
        }
    }
    try b.connect(0, rows, o.segments);
    if (o.caps and !o.closed) for ([_]usize{ 0, n - 1 }) |i| {
        const first: u32 = @intCast(b.vertices.items.len);
        const normal = if (i == 0) frames[0][0].negate() else frames[i][0];
        try b.vertices.append(gpa, .{ .position = points[i], .normal = normal, .uv = .{ 0.5, 0.5 } });
        for (0..o.segments) |k| {
            const angle = std.math.tau * fraction(k, o.segments);
            const rim = b.vertices.items[i * (o.segments + 1) + k].position;
            try b.vertices.append(gpa, .{ .position = rim, .normal = normal, .uv = .{ 0.5 + 0.5 * @cos(angle), 0.5 + 0.5 * @sin(angle) } });
        }
        for (0..o.segments) |k| {
            const p: u32 = first + 1 + @as(u32, @intCast(k));
            const q: u32 = first + 1 + @as(u32, @intCast((k + 1) % o.segments));
            try b.triangles.append(gpa, if (i == 0) .{ first, p, q } else .{ first, q, p });
        }
    };
    return b.finish();
}

/// The side of a frame after turning to a new direction.
fn follow(frame: [2]Vec3, forward: Vec3) Vec3 {
    const turned = Quat.between(frame[0], forward).rotate(frame[1]);
    // Rounding errors would add up along the way.
    return turned.sub(forward.scale(turned.dot(forward))).normalize();
}

const max_segments = 4096;

fn check(sizes: []const f32, counts: []const [2]u32) error{InvalidShape}!void {
    for (sizes) |s| if (!(s > 0 and std.math.isFinite(s))) return error.InvalidShape;
    for (counts) |c| if (c[0] < c[1] or c[0] > max_segments) return error.InvalidShape;
}

fn fraction(i: usize, n: u32) f32 {
    return @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(n));
}

/// On a circle in the XY plane, `angle` clockwise from the top.
fn arcPoint(radius: f32, center: Vec3, angle: f32) Vertex {
    // sin(pi) is not quite zero in floating point, which would leave a pinhole at the pole.
    const s = if (angle >= std.math.pi and angle < 3.1415930) 0 else @sin(angle);
    const normal: Vec3 = .init(s, @cos(angle), 0);
    return .{ .position = center.add(normal.scale(radius)), .normal = normal };
}

const Builder = struct {
    gpa: Allocator,
    vertices: std.ArrayList(Vertex) = .empty,
    triangles: std.ArrayList([3]u32) = .empty,

    fn deinit(b: *Builder) void {
        b.vertices.deinit(b.gpa);
        b.triangles.deinit(b.gpa);
    }

    /// Turns a profile in the XY plane, running from top to bottom, about the Y axis.
    fn revolve(b: *Builder, profile: []const Vertex, segments: u32) Allocator.Error!void {
        const first: u32 = @intCast(b.vertices.items.len);
        for (0..segments + 1) |i| {
            // The last column repeats the first exactly, so there is no gap.
            const q: Quat = .fromAxisAngle(.init(0, -1, 0), std.math.tau * fraction(i % segments, segments));
            for (profile, 0..) |p, j| try b.vertices.append(b.gpa, .{
                .position = if (p.position.x == 0) p.position else q.rotate(p.position),
                .normal = q.rotate(p.normal),
                // Turning clockwise seen from above runs right to left seen from outside.
                .uv = .{ 1 - fraction(i, segments), fraction(j, @intCast(profile.len - 1)) },
            });
        }
        try b.connect(first, segments, @intCast(profile.len - 1));
    }

    /// Joins `rows + 1` rows of `columns + 1` vertices each into quads.
    fn connect(b: *Builder, first: u32, rows: u32, columns: u32) Allocator.Error!void {
        const stride = columns + 1;
        for (0..rows) |j| for (0..columns) |i| {
            const a: u32 = first + @as(u32, @intCast(j)) * stride + @as(u32, @intCast(i));
            try b.addTriangle(.{ a, a + stride, a + 1 });
            try b.addTriangle(.{ a + 1, a + stride, a + stride + 1 });
        };
    }

    /// Leaves out triangles that have shrunk to a line, as at a pole.
    fn addTriangle(b: *Builder, t: [3]u32) Allocator.Error!void {
        const v = b.vertices.items;
        for ([_][2]u32{ .{ t[0], t[1] }, .{ t[1], t[2] }, .{ t[2], t[0] } }) |e| {
            if (std.meta.eql(v[e[0]].position, v[e[1]].position)) return;
        }
        try b.triangles.append(b.gpa, t);
    }

    fn finish(b: *Builder) Allocator.Error!Mesh {
        const vertices = try b.vertices.toOwnedSlice(b.gpa);
        errdefer b.gpa.free(vertices);
        return .{ .vertices = vertices, .triangles = try b.triangles.toOwnedSlice(b.gpa) };
    }
};

const testing = std.testing;

fn volume(mesh: Mesh) f32 {
    var sum: f32 = 0;
    for (mesh.triangles) |t| {
        const a = mesh.vertices[t[0]].position;
        sum += a.dot(mesh.vertices[t[1]].position.cross(mesh.vertices[t[2]].position)) / 6;
    }
    return sum;
}

/// Every edge is used once in each direction, so the surface has no holes.
fn expectClosed(mesh: Mesh) !void {
    var edges: std.AutoHashMapUnmanaged([6]u32, i32) = .empty;
    defer edges.deinit(testing.allocator);
    for (mesh.triangles) |t| for (0..3) |i| {
        const a: [3]u32 = math.sameBytes([3]u32, mesh.vertices[t[i]].position.add(.zero));
        const b: [3]u32 = math.sameBytes([3]u32, mesh.vertices[t[(i + 1) % 3]].position.add(.zero));
        (try edges.getOrPutValue(testing.allocator, a ++ b, 0)).value_ptr.* += 1;
        (try edges.getOrPutValue(testing.allocator, b ++ a, 0)).value_ptr.* -= 1;
    };
    var it = edges.valueIterator();
    while (it.next()) |n| try testing.expectEqual(0, n.*);
}

fn expectOutwardNormals(mesh: Mesh) !void {
    try mesh.validate();
    for (mesh.vertices) |v| try testing.expectApproxEqAbs(1, v.normal.length(), 1e-4);
    for (mesh.triangles) |t| {
        const a = mesh.vertices[t[0]];
        const face = mesh.vertices[t[1]].position.sub(a.position).cross(mesh.vertices[t[2]].position.sub(a.position));
        for (t) |i| try testing.expect(face.normalize().dot(mesh.vertices[i].normal) > 0.5);
    }
}

test "shapes are closed, face outwards and have the right volume" {
    const gpa = testing.allocator;
    const pi = std.math.pi;
    const cases = [_]struct { Mesh, f32 }{
        .{ try sphere(gpa, .{ .segments = 64, .rings = 32 }), pi / 6.0 },
        .{ try cylinder(gpa, .{ .segments = 64 }), pi / 4.0 },
        .{ try cylinder(gpa, .{ .segments = 64, .top_radius = 0.25 }), pi / 3.0 * (0.25 + 0.0625 + 0.125) },
        .{ try cone(gpa, .{ .segments = 64 }), pi / 12.0 },
        .{ try capsule(gpa, .{ .segments = 64, .rings = 16 }), pi * 0.0625 * (0.5 + 4.0 / 3.0 * 0.25) },
        .{ try torus(gpa, .{ .segments = 96, .tube_segments = 48 }), 2 * pi * pi * 0.35 * 0.0225 },
    };
    defer for (cases) |case| case[0].deinit(gpa);
    for (cases) |case| {
        try expectOutwardNormals(case[0]);
        try expectClosed(case[0]);
        try testing.expectApproxEqRel(case[1], volume(case[0]), 0.01);
    }
}

test "textures are not mirrored on shapes" {
    const gpa = testing.allocator;
    for ([_]Mesh{ try sphere(gpa, .{}), try torus(gpa, .{}), try grid(gpa, .{}), scene.meshes.cube, scene.meshes.plane }, 0..) |mesh, i| {
        defer if (i < 3) mesh.deinit(gpa);
        for (mesh.triangles) |t| {
            const a, const b, const c = .{ mesh.vertices[t[0]].uv, mesh.vertices[t[1]].uv, mesh.vertices[t[2]].uv };
            // Counter-clockwise in space is counter-clockwise in the image, where V points down.
            const area = (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]);
            try testing.expect(area < 0);
        }
    }
}

test "the coarsest shapes work, and impossible ones are refused" {
    const gpa = testing.allocator;
    const coarse = try sphere(gpa, .{ .segments = 3, .rings = 2 });
    defer coarse.deinit(gpa);
    try testing.expectEqual(6, coarse.triangles.len);
    try expectClosed(coarse);
    const flat = try grid(gpa, .{ .width = 2, .depth = 3, .columns = 2, .rows = 3 });
    defer flat.deinit(gpa);
    try expectOutwardNormals(flat);
    try testing.expectEqual(12, flat.triangles.len);

    try testing.expectError(error.InvalidShape, sphere(gpa, .{ .segments = 2 }));
    try testing.expectError(error.InvalidShape, sphere(gpa, .{ .radius = std.math.nan(f32) }));
    try testing.expectError(error.InvalidShape, cylinder(gpa, .{ .top_radius = 0, .bottom_radius = 0 }));
    try testing.expectError(error.InvalidShape, cylinder(gpa, .{ .top_radius = -1 }));
    try testing.expectError(error.InvalidShape, torus(gpa, .{ .tube_radius = 1 }));
    try testing.expectError(error.InvalidShape, grid(gpa, .{ .rows = max_segments + 1 }));
}

fn makeAll(gpa: Allocator) !void {
    (try capsule(gpa, .{ .segments = 4, .rings = 2 })).deinit(gpa);
    (try cone(gpa, .{ .segments = 4 })).deinit(gpa);
}

test "nothing leaks when allocation fails" {
    try testing.checkAllAllocationFailures(testing.allocator, makeAll, .{});
}

test "lathes, extrusions and tubes are closed, face outwards and have the right volume" {
    const gpa = testing.allocator;
    const pi = std.math.pi;
    var circle: [64][2]f32 = undefined;
    var ring: [64]Vec3 = undefined;
    var knot: [200]Vec3 = undefined;
    for (&circle, &ring, 0..) |*c, *r, i| {
        const a = std.math.tau * fraction(i, 64);
        c.* = .{ @cos(a), @sin(a) };
        r.* = .init(@cos(a), 0, @sin(a));
    }
    for (&knot, 0..) |*k, i| {
        const a = std.math.tau * fraction(i, 200);
        k.* = .init(@sin(a) + 2 * @sin(2 * a), @cos(a) - 2 * @cos(2 * a), -@sin(3 * a));
    }
    const square = [_][2]f32{ .{ -0.5, -0.5 }, .{ -0.5, 0.5 }, .{ 0.5, 0.5 }, .{ 0.5, -0.5 } };
    const cases = [_]struct { Mesh, f32 }{
        // A cylinder, and a vase with a hollow.
        .{ try lathe(gpa, &.{ .{ 0, 1 }, .{ 0.5, 1 }, .{ 0.5, 0 }, .{ 0, 0 } }, .{ .segments = 64 }), pi / 4.0 },
        .{ try lathe(gpa, &.{ .{ 0, 0.5 }, .{ 0.5, 0.5 }, .{ 0.5, 1 }, .{ 1, 1 }, .{ 1, 0 }, .{ 0, 0 } }, .{ .segments = 64 }), pi * (1 - 0.125) },
        .{ try extrude(gpa, &.{&square}, .{ .depth = 2 }), 2 },
        .{ try extrude(gpa, &.{ &circle, &square }, .{}), pi - 1 },
        .{ try tube(gpa, &.{ .init(1, 1, 1), .init(1, 2, 1), .init(1, 4, 1) }, .{ .radius = 0.5, .segments = 64 }), 3 * pi / 4.0 },
        .{ try tube(gpa, &ring, .{ .segments = 48, .closed = true }), 2 * pi * pi * 0.01 },
        .{ try tube(gpa, &.{ .zero, .init(0, 0, 3) }, .{ .radii = &.{ 1, 0.5 }, .segments = 64 }), pi * (1 + 0.5 + 0.25) },
        .{ try tube(gpa, &knot, .{ .segments = 24, .closed = true }), 0 },
    };
    defer for (cases) |case| case[0].deinit(gpa);
    for (cases) |case| {
        try expectClosed(case[0]);
        try expectOutwardNormals(case[0]);
        if (case[1] > 0) try testing.expectApproxEqRel(case[1], volume(case[0]), 0.01);
    }
    try testing.expectError(error.InvalidShape, tube(gpa, &.{ .one, .one }, .{}));
    try testing.expectError(error.InvalidShape, extrude(gpa, &.{square[0..2]}, .{}));
    try testing.expectError(error.InvalidShape, lathe(gpa, &.{ .{ -1, 0 }, .{ 1, 0 } }, .{}));
}

test "round corners share a normal and sharp ones do not" {
    const gpa = testing.allocator;
    const m = try lathe(gpa, &.{ .{ 1, 2 }, .{ 1.1, 1 }, .{ 1, 0 }, .{ 0, 0 } }, .{ .segments = 8 });
    defer m.deinit(gpa);
    // Three points in the first part, and two in the second.
    try testing.expectEqual(9 * 5, m.vertices.len);
}
