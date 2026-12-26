//! The smallest convex shape around some points, centred at its centre of mass.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Vec3 = @import("../math.zig").Vec3;
const Mesh = @import("../scene.zig").Mesh;
const Mat3 = @import("Mat3.zig");
const Polytope = @import("Polytope.zig");

const Hull = @This();

polytope: Polytope,
/// Where the centre of mass is among the points that the hull was made from.
center: Vec3,
volume: f32,
/// For a density of 1.
inertia: Mat3,
arena: std.heap.ArenaAllocator.State,

pub const Error = Allocator.Error || error{
    /// There are not enough points, they all lie in a plane, or they are not finite.
    InvalidShape,
};

const Face = struct {
    corners: [3]u8,
    normal: Vec3,
    offset: f32,
    /// The point furthest outside.
    point: u32 = 0,
    distance: f32 = 0,
};

const max_faces = Polytope.max_faces;

const Builder = struct {
    points: []const Vec3,
    tolerance: f32,
    vertices: [Polytope.max_vertices]Vec3 = undefined,
    vertex_count: usize = 0,
    faces: [2 * max_faces]Face = undefined,
    face_count: usize = 0,

    fn addVertex(b: *Builder, p: Vec3) u8 {
        b.vertices[b.vertex_count] = p;
        b.vertex_count += 1;
        return @intCast(b.vertex_count - 1);
    }

    fn addFace(b: *Builder, corners: [3]u8) void {
        const p, const q, const r = .{ b.vertices[corners[0]], b.vertices[corners[1]], b.vertices[corners[2]] };
        const n = q.sub(p).cross(r.sub(p));
        const size = n.length();
        var f: Face = .{ .corners = corners, .normal = if (size > 0) n.scale(1 / size) else .zero, .offset = undefined };
        f.offset = f.normal.dot(p);
        for (b.points, 0..) |point, i| {
            const d = f.normal.dot(point) - f.offset;
            if (d > f.distance) {
                f.distance = d;
                f.point = @intCast(i);
            }
        }
        b.faces[b.face_count] = f;
        b.face_count += 1;
    }

    /// The face on the other side of the edge between corners `i` and `i + 1`.
    fn neighbor(b: *const Builder, face: usize, i: usize) usize {
        const from, const to = .{ b.faces[face].corners[i], b.faces[face].corners[(i + 1) % 3] };
        for (b.faces[0..b.face_count], 0..) |f, k| for (0..3) |j| {
            if (f.corners[j] == to and f.corners[(j + 1) % 3] == from) return k;
        };
        unreachable; // The surface is always closed.
    }

    /// Adds the furthest point of the face, or gives up on it if rounding gets in the way.
    fn grow(b: *Builder, face: usize) void {
        const p = b.points[b.faces[face].point];
        var seen: [2 * max_faces]bool = @splat(false);
        var queue: [2 * max_faces]usize = undefined;
        seen[face] = true;
        queue[0] = face;
        var len: usize = 1;
        // Where the visible part ends, as the corner that follows each corner.
        var next: [Polytope.max_vertices]?u8 = @splat(null);
        var rim: usize = 0;
        var first: u8 = 0;
        var i: usize = 0;
        while (i < len) : (i += 1) for (0..3) |edge| {
            const other = b.neighbor(queue[i], edge);
            if (seen[other]) continue;
            const f = b.faces[other];
            if (f.normal.dot(p) - f.offset > -0.01 * b.tolerance) {
                seen[other] = true;
                queue[len] = other;
                len += 1;
            }
        };
        for (queue[0..len]) |old| for (0..3) |edge| {
            if (seen[b.neighbor(old, edge)]) continue;
            const from = b.faces[old].corners[edge];
            if (next[from] != null) return b.giveUp(face);
            next[from] = b.faces[old].corners[(edge + 1) % 3];
            first = from;
            rim += 1;
        };
        // It must be one loop.
        var around: usize = 0;
        var at = first;
        while (rim > 0) {
            at = next[at] orelse return b.giveUp(face);
            around += 1;
            if (at == first or around > rim) break;
        }
        if (around != rim or rim < 3) return b.giveUp(face);

        var kept: usize = 0;
        for (b.faces[0..b.face_count], seen[0..b.face_count]) |f, gone| if (!gone) {
            b.faces[kept] = f;
            kept += 1;
        };
        b.face_count = kept;
        const tip = b.addVertex(p);
        for (0..rim) |_| {
            b.addFace(.{ at, next[at].?, tip });
            at = next[at].?;
        }
    }

    fn giveUp(b: *Builder, face: usize) void {
        b.faces[face].distance = 0;
    }
};

/// If the shape needs more than `Polytope.max_vertices` corners, those that matter least are left
/// out.
pub fn init(gpa: Allocator, points: []const Vec3) Error!Hull {
    if (points.len < 4 or points.len > std.math.maxInt(u32)) return error.InvalidShape;
    var low = points[0];
    var high = points[0];
    for (points) |p| {
        if (!p.isFinite() or p.maxAbs() > 1e6) return error.InvalidShape;
        low = low.min(p);
        high = high.max(p);
    }
    const size = high.sub(low).maxAbs();
    const middle = low.lerp(high, 0.5);
    if (size < 1e-6) return error.InvalidShape;
    // Near the origin, numbers are the most precise.
    const moved = try gpa.alloc(Vec3, points.len);
    defer gpa.free(moved);
    for (moved, points) |*to, p| to.* = p.sub(middle);

    var b: Builder = .{ .points = moved, .tolerance = 1e-4 * size };
    try start(&b);
    while (b.vertex_count < Polytope.max_vertices) {
        var furthest: usize = 0;
        for (b.faces[0..b.face_count], 0..) |f, i| if (f.distance > b.faces[furthest].distance) {
            furthest = i;
        };
        if (b.faces[furthest].distance <= b.tolerance) break;
        b.grow(furthest);
    }
    return finish(gpa, &b, middle);
}

/// The hull of all vertices.
pub fn fromMesh(gpa: Allocator, mesh: Mesh) Error!Hull {
    const points = try gpa.alloc(Vec3, mesh.vertices.len);
    defer gpa.free(points);
    for (points, mesh.vertices) |*p, v| p.* = v.position;
    return init(gpa, points);
}

pub fn deinit(h: Hull, gpa: Allocator) void {
    h.arena.promote(gpa).deinit();
}

/// Four points that are far apart.
fn start(b: *Builder) error{InvalidShape}!void {
    const p = b.points;
    var lowest: usize = 0;
    for (p, 0..) |v, i| if (v.x < p[lowest].x) {
        lowest = i;
    };
    const a = p[lowest];
    var second = a;
    for (p) |v| if (v.distance(a) > second.distance(a)) {
        second = v;
    };
    const along = second.sub(a).normalize();
    var third = a;
    var most: f32 = 0;
    for (p) |v| {
        const d = v.sub(a).cross(along).length();
        if (d > most) {
            most = d;
            third = v;
        }
    }
    if (most <= b.tolerance) return error.InvalidShape;
    const n = second.sub(a).cross(third.sub(a)).normalize();
    var fourth = a;
    most = 0;
    for (p) |v| {
        const d = @abs(v.sub(a).dot(n));
        if (d > most) {
            most = d;
            fourth = v;
        }
    }
    if (most <= b.tolerance) return error.InvalidShape;
    for ([_]Vec3{ a, second, third, fourth }) |v| _ = b.addVertex(v);
    const below = fourth.sub(a).dot(n) < 0;
    for ([4][3]u8{ .{ 0, 1, 2 }, .{ 0, 3, 1 }, .{ 1, 3, 2 }, .{ 2, 3, 0 } }) |c| {
        b.addFace(if (below) c else .{ c[0], c[2], c[1] });
    }
}

/// Joins triangles that lie in a plane, and works out the mass.
fn finish(gpa: Allocator, b: *Builder, middle: Vec3) Error!Hull {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena_state.deinit();
    const arena = arena_state.allocator();
    const vertices = b.vertices[0..b.vertex_count];
    const faces = b.faces[0..b.face_count];

    var volume: f32 = 0;
    var center: Vec3 = .zero;
    for (faces) |f| {
        const p, const q, const r = .{ vertices[f.corners[0]], vertices[f.corners[1]], vertices[f.corners[2]] };
        const det = p.dot(q.cross(r));
        volume += det / 6;
        center = center.add(p.add(q).add(r).scale(det / 24));
    }
    if (!(volume > 0)) return error.InvalidShape;
    center = center.scale(1 / volume);
    for (vertices) |*v| v.* = v.sub(center);
    // The sums of x², xy and so on over the volume.
    var squares: Mat3 = .zero;
    for (faces) |*f| {
        f.offset -= f.normal.dot(center);
        const p, const q, const r = .{ vertices[f.corners[0]], vertices[f.corners[1]], vertices[f.corners[2]] };
        const det = p.dot(q.cross(r)) / 120;
        for ([_]Vec3{ p, q, r, p.add(q).add(r) }) |v| {
            for (&squares.cols, v.scale(det).toArray()) |*col, s| col.* = col.add(v.scale(s));
        }
    }
    const trace = squares.cols[0].x + squares.cols[1].y + squares.cols[2].z;

    var starts: std.ArrayList(u16) = .empty;
    var corners: std.ArrayList(u8) = .empty;
    var normals: std.ArrayList(Vec3) = .empty;
    var offsets: std.ArrayList(f32) = .empty;
    try starts.append(arena, 0);
    var used: [2 * max_faces]bool = @splat(false);
    // Large ones first, as their directions are the most precise.
    var order: [2 * max_faces]usize = undefined;
    for (order[0..faces.len], 0..) |*o, i| o.* = i;
    std.mem.sort(usize, order[0..faces.len], @as(*const Builder, b), struct {
        fn area(builder: *const Builder, i: usize) f32 {
            const c = builder.faces[i].corners;
            const p = builder.vertices[c[0]];
            return builder.vertices[c[1]].sub(p).cross(builder.vertices[c[2]].sub(p)).length();
        }
        fn larger(builder: *const Builder, x: usize, y: usize) bool {
            return area(builder, x) > area(builder, y);
        }
    }.larger);
    for (order[0..faces.len]) |first| {
        if (used[first]) continue;
        var group: [2 * max_faces]bool = @splat(false);
        var queue: [2 * max_faces]usize = undefined;
        queue[0] = first;
        group[first] = true;
        var len: usize = 1;
        var i: usize = 0;
        while (i < len) : (i += 1) for (0..3) |edge| {
            const other = b.neighbor(queue[i], edge);
            if (group[other] or used[other]) continue;
            const flat = for (faces[other].corners) |c| {
                if (@abs(faces[first].normal.dot(vertices[c]) - faces[first].offset) > 2 * b.tolerance) break false;
            } else true;
            if (!flat or faces[other].normal.dot(faces[first].normal) < 0) continue;
            group[other] = true;
            queue[len] = other;
            len += 1;
        };
        var loop: [Polytope.max_vertices]u8 = undefined;
        const outline = outlineOf(b, queue[0..len], &group, &loop) orelse blk: {
            // It is not a simple polygon, so leaves the triangle as it is.
            len = 1;
            loop[0..3].* = faces[first].corners;
            break :blk loop[0..3];
        };
        for (queue[0..len]) |f| used[f] = true;
        try corners.appendSlice(arena, outline);
        try starts.append(arena, @intCast(corners.items.len));
        const n = faces[first].normal;
        var offset = -std.math.inf(f32);
        for (vertices) |v| offset = @max(offset, v.dot(n));
        try normals.append(arena, n);
        try offsets.append(arena, offset);
    }
    const edges = try arena.alloc(Polytope.Edge, corners.items.len / 2);
    const polytope: Polytope = .{
        .vertices = try arena.dupe(Vec3, vertices),
        .normals = normals.items,
        .offsets = offsets.items,
        .starts = starts.items,
        .corners = corners.items,
        .edges = Polytope.findEdges(starts.items, corners.items, edges) orelse return error.InvalidShape,
    };
    return .{
        .polytope = polytope,
        .center = middle.add(center),
        .volume = volume,
        .inertia = Mat3.diagonal(.splat(trace)).add(squares.scale(-1)),
        .arena = arena_state.state,
    };
}

/// The corners around a group of triangles. Null if it has holes or touches itself.
fn outlineOf(b: *const Builder, group: []const usize, member: []const bool, out: *[Polytope.max_vertices]u8) ?[]u8 {
    var next: [Polytope.max_vertices]?u8 = @splat(null);
    var count: usize = 0;
    var at: u8 = 0;
    for (group) |face| for (0..3) |edge| {
        if (member[b.neighbor(face, edge)]) continue;
        const c = b.faces[face].corners;
        if (next[c[edge]] != null) return null;
        next[c[edge]] = c[(edge + 1) % 3];
        at = c[edge];
        count += 1;
    };
    if (count < 3) return null;
    const first = at;
    for (0..count) |i| {
        out[i] = at;
        at = next[at] orelse return null;
        if (at == first and i + 1 < count) return null;
    }
    return if (at == first) out[0..count] else null;
}

const testing = std.testing;

fn expectSound(h: Hull, points: []const Vec3, slack: f32) !void {
    const p = h.polytope;
    // Euler's formula holds for every closed surface without holes.
    var used: [Polytope.max_vertices]bool = @splat(false);
    for (p.corners) |c| used[c] = true;
    const vertices = std.mem.count(bool, used[0..p.vertices.len], &.{true});
    try testing.expectEqual(p.edges.len + 2, vertices + p.normals.len);
    for (p.normals, p.offsets) |n, offset| {
        try testing.expectApproxEqAbs(1, n.length(), 1e-4);
        for (points) |v| try testing.expect(v.sub(h.center).dot(n) <= offset + slack);
    }
}

test "a cube, with points inside and on its faces" {
    var points: std.ArrayList(Vec3) = .empty;
    defer points.deinit(testing.allocator);
    for (0..125) |i| try points.append(testing.allocator, Vec3.init(@floatFromInt(i % 5), @floatFromInt(i / 5 % 5), @floatFromInt(i / 25)).scale(0.5).add(.init(7, 0, 0)));
    const h: Hull = try .init(testing.allocator, points.items);
    defer h.deinit(testing.allocator);
    try expectSound(h, points.items, 1e-3);
    try testing.expectEqual(6, h.polytope.normals.len);
    try testing.expectApproxEqRel(8, h.volume, 1e-3);
    try testing.expect(h.center.distance(.init(8, 1, 1)) < 1e-3);
    try testing.expectApproxEqRel(8.0 * 2.0 / 3.0, h.inertia.cols[1].y, 1e-3);
    try testing.expectApproxEqAbs(0, h.inertia.cols[1].x, 1e-3);
}

test "random points, few and many" {
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(3);
    const random = prng.random();
    for (0..60) |round| {
        const points = try gpa.alloc(Vec3, 4 + round * round / 4);
        defer gpa.free(points);
        for (points) |*p| p.* = .init(random.float(f32), random.float(f32) * 3, @round(random.float(f32) * 4) / 4);
        // Fewer than five heights would make it flat now and then.
        points[0].z = 0;
        points[1].z = 1;
        const h: Hull = init(gpa, points) catch |err| switch (err) {
            error.InvalidShape => continue,
            else => |e| return e,
        };
        defer h.deinit(gpa);
        try expectSound(h, points, 0.06);
    }
}

test "a ball is cut down to the most important corners" {
    const gpa = testing.allocator;
    const mesh = try @import("../shapes.zig").sphere(gpa, .{ .radius = 1 });
    defer mesh.deinit(gpa);
    const h: Hull = try .fromMesh(gpa, mesh);
    defer h.deinit(gpa);
    try testing.expectEqual(64, h.polytope.vertices.len);
    try testing.expectApproxEqRel(4.0 / 3.0 * std.math.pi, h.volume, 0.15);
    try testing.expect(h.center.length() < 0.03);
}

test "flat and broken points are refused" {
    const flat = [_]Vec3{ .init(0, 0, 0), .init(1, 0, 0), .init(0, 1, 0), .init(1, 1, 0) };
    try testing.expectError(error.InvalidShape, init(testing.allocator, &flat));
    try testing.expectError(error.InvalidShape, init(testing.allocator, flat[0..3]));
    try testing.expectError(error.InvalidShape, init(testing.allocator, &(@as([5]Vec3, @splat(.one)))));
    try testing.expectError(error.InvalidShape, init(testing.allocator, &.{ .zero, .one, .init(0, 1, 0), .init(std.math.nan(f32), 0, 0) }));
}
