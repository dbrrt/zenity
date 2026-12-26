//! Finds where two shapes touch.

const std = @import("std");
const math = @import("../math.zig");
const Vec3 = math.Vec3;
const gjk = @import("gjk.zig");
const Polytope = @import("Polytope.zig");
const shape_mod = @import("shape.zig");
const Shape = shape_mod.Shape;
const Pose = shape_mod.Pose;
const Surface = @import("Surface.zig");

pub const Point = struct {
    /// Halfway between both surfaces.
    position: Vec3,
    /// Negative if the shapes overlap here.
    separation: f32,
};

pub const Manifold = struct {
    /// From the first shape to the second, of length 1.
    normal: Vec3 = .zero,
    buffer: [4]Point = undefined,
    len: usize = 0,

    pub fn points(m: *const Manifold) []const Point {
        return m.buffer[0..m.len];
    }

    fn add(m: *Manifold, position: Vec3, separation: f32) void {
        m.buffer[m.len] = .{ .position = position, .separation = separation };
        m.len += 1;
    }

    fn moved(m: Manifold, pose: Pose) Manifold {
        var out = m;
        out.normal = pose.rotation.rotate(m.normal);
        for (out.buffer[0..m.len]) |*p| p.position = pose.apply(p.position);
        return out;
    }

    pub fn flipped(m: Manifold) Manifold {
        var out = m;
        out.normal = m.normal.negate();
        return out;
    }
};

/// A line with a radius. Both ends are the same for a sphere.
const Round = struct {
    ends: [2]Vec3,
    radius: f32,

    fn from(shape: Shape, pose: Pose) ?Round {
        return switch (shape) {
            .sphere => |s| .{ .ends = @splat(pose.position), .radius = s.radius },
            .capsule => |c| blk: {
                const up = pose.rotation.rotate(.init(0, c.half_height, 0));
                break :blk .{ .ends = .{ pose.position.sub(up), pose.position.add(up) }, .radius = c.radius };
            },
            else => null,
        };
    }

    fn points(r: *const Round) []const Vec3 {
        return if (std.meta.eql(r.ends[0], r.ends[1])) r.ends[0..1] else &r.ends;
    }
};

/// Not for round shapes and surfaces.
pub fn polytope(shape: Shape, buffer: *Polytope.Buffer) Polytope {
    return switch (shape) {
        .box => |half| .fromBox(half, buffer),
        .hull => |h| h.polytope,
        .sphere, .capsule, .surface => unreachable,
    };
}

/// Where the shapes touch or are nearer than `margin`, in the world. Neither may be a surface.
pub fn collide(a: Shape, pose_a: Pose, b: Shape, pose_b: Pose, margin: f32) Manifold {
    // Everything is seen from the first shape, which keeps numbers small far from the origin.
    const relative = pose_a.inverse().mul(pose_b);
    var buffers: [3]Polytope.Buffer = undefined;
    const m = if (Round.from(a, .{})) |ra|
        if (Round.from(b, relative)) |rb|
            roundRound(ra, rb, margin)
        else
            roundPolytope(ra, polytope(b, &buffers[0]).moved(relative, &buffers[1]), margin)
    else if (Round.from(b, relative)) |rb|
        roundPolytope(rb, polytope(a, &buffers[0]), margin).flipped()
    else
        polytopes(polytope(a, &buffers[0]), polytope(b, &buffers[1]).moved(relative, &buffers[2]), margin);
    return m.moved(pose_a);
}

fn roundRound(a: Round, b: Round, margin: f32) Manifold {
    const r = gjk.distance(a.points(), b.points());
    const reach = a.radius + b.radius;
    if (r.distance - reach > margin) return .{};
    const along_a = a.ends[1].sub(a.ends[0]);
    const along_b = b.ends[1].sub(b.ends[0]);
    const across = along_a.cross(along_b);
    var m: Manifold = .{};
    // Lines that cross, or points in the same place, can go apart in more than one direction.
    m.normal = if (r.distance > 1e-6)
        r.b.sub(r.a).scale(1 / r.distance)
    else if (across.dot(across) > 1e-12)
        across.normalize()
    else if (along_a.maxAbs() + along_b.maxAbs() > 0)
        along_a.add(along_b).perpendicular().normalize()
    else
        .init(0, 1, 0);
    const length = along_a.length();
    const parallel = across.length() < 0.05 * length * along_b.length();
    if (parallel) {
        // Touching along a line: the ends of the part where they are side by side.
        const direction = along_a.scale(1 / length);
        const t0 = b.ends[0].sub(a.ends[0]).dot(direction);
        const t1 = b.ends[1].sub(a.ends[0]).dot(direction);
        const from = std.math.clamp(@min(t0, t1), 0, length);
        const to = std.math.clamp(@max(t0, t1), 0, length);
        if (to - from > 0.1 * reach) {
            for ([_]f32{ from, to }) |t| {
                const p = a.ends[0].add(direction.scale(t));
                const q = b.ends[0].add(along_b.scale(std.math.clamp((t - t0) / (t1 - t0), 0, 1)));
                const separation = q.sub(p).dot(m.normal) - reach;
                if (separation <= margin) m.add(p.add(m.normal.scale(a.radius + separation / 2)), separation);
            }
            if (m.len > 0) return m;
        }
    }
    const separation = r.distance - reach;
    m.add(r.a.add(m.normal.scale(a.radius + separation / 2)), separation);
    return m;
}

/// The normal points from the round shape to the polytope.
fn roundPolytope(a: Round, p: Polytope, margin: f32) Manifold {
    const core = a.points();
    const near = gjk.distance(core, p.vertices);
    if (near.distance - a.radius > margin) return .{};
    // Out of the polytope, towards the round shape.
    var out: Vec3 = undefined;
    var separation: f32 = undefined;
    if (near.distance > 1e-4) {
        out = near.a.sub(near.b).scale(1 / near.distance);
        separation = near.distance;
    } else {
        // The line goes into the polytope. Looks for the shortest way out.
        separation = -std.math.inf(f32);
        for (p.normals, p.offsets) |n, offset| {
            const s = gjk.furthest(core, n.negate()).dot(n) - offset;
            if (s > separation) {
                separation = s;
                out = n;
            }
        }
        if (core.len == 2) for (p.edges) |e| {
            const axis = core[1].sub(core[0]).cross(p.vertices[e.to].sub(p.vertices[e.from]));
            const size = axis.length();
            if (size < 1e-6) continue;
            for ([_]f32{ 1 / size, -1 / size }) |scale| {
                const n = axis.scale(scale);
                const s = gjk.furthest(core, n.negate()).dot(n) - gjk.furthest(p.vertices, n).dot(n);
                if (s > separation + 1e-4) {
                    separation = s;
                    out = n;
                }
            }
        };
    }
    var m: Manifold = .{ .normal = out.negate() };
    if (core.len == 2) {
        const f = mostAligned(p, out);
        if (p.normals[f].dot(out) > 0.999) {
            // Lying on a face: both ends of the part above it.
            var line: [2]Vec3 = a.ends;
            if (clipLine(p, f, &line)) {
                for (line) |v| {
                    const s = v.dot(p.normals[f]) - p.offsets[f] - a.radius;
                    if (s <= margin) m.add(v.sub(p.normals[f].scale(a.radius + s / 2)), s);
                }
                if (m.len > 0) {
                    m.normal = p.normals[f].negate();
                    return m;
                }
            }
        }
    }
    const surface = if (near.distance > 1e-4) near.a else gjk.furthest(core, out.negate());
    m.add(surface.sub(out.scale(a.radius + (separation - a.radius) / 2)), separation - a.radius);
    return m;
}

fn mostAligned(p: Polytope, direction: Vec3) usize {
    var best: usize = 0;
    for (p.normals, 0..) |n, i| if (n.dot(direction) > p.normals[best].dot(direction)) {
        best = i;
    };
    return best;
}

/// Points out of a face, along the edge that starts at its corner `i`.
fn sidePlane(p: Polytope, f: usize, i: usize) struct { normal: Vec3, offset: f32 } {
    const loop = p.face(f);
    const from = p.vertices[loop[i]];
    const n = p.vertices[loop[(i + 1) % loop.len]].sub(from).cross(p.normals[f]).normalize();
    return .{ .normal = n, .offset = n.dot(from) };
}

/// Cuts off what is not above the face. False if nothing is left.
fn clipLine(p: Polytope, f: usize, line: *[2]Vec3) bool {
    for (0..p.face(f).len) |i| {
        const side = sidePlane(p, f, i);
        const d0 = line[0].dot(side.normal) - side.offset;
        const d1 = line[1].dot(side.normal) - side.offset;
        if (d0 > 0 and d1 > 0) return false;
        const cut = line[0].lerp(line[1], if (d0 != d1) d0 / (d0 - d1) else 0);
        if (d0 > 0) line[0] = cut else if (d1 > 0) line[1] = cut;
    }
    return true;
}

const Axis = struct { separation: f32 = -std.math.inf(f32), index: usize = 0, other: usize = 0, normal: Vec3 = .zero };

/// The face of `a` that is furthest from `b`.
fn faceAxis(a: Polytope, b: Polytope) Axis {
    var best: Axis = .{};
    for (a.normals, a.offsets, 0..) |n, offset, i| {
        const s = gjk.furthest(b.vertices, n.negate()).dot(n) - offset;
        if (s > best.separation) best = .{ .separation = s, .index = i, .normal = n };
    }
    return best;
}

/// The pair of edges that is furthest apart.
fn edgeAxis(a: Polytope, b: Polytope) Axis {
    var best: Axis = .{};
    for (a.edges, 0..) |ea, i| {
        const a0, const a1 = .{ a.normals[ea.left], a.normals[ea.right] };
        const from = a.vertices[ea.from];
        const along = a.vertices[ea.to].sub(from);
        const arc_a = a1.cross(a0);
        for (b.edges, 0..) |eb, j| {
            // Two edges can only touch if, seen as arcs between the normals beside them, they
            // cross on the unit sphere.
            const b0, const b1 = .{ b.normals[eb.left].negate(), b.normals[eb.right].negate() };
            const c0, const c1 = .{ b0.dot(arc_a), b1.dot(arc_a) };
            if (c0 * c1 >= 0) continue;
            const arc_b = b1.cross(b0);
            const d0, const d1 = .{ a0.dot(arc_b), a1.dot(arc_b) };
            if (d0 * d1 >= 0 or c0 * d1 <= 0) continue;
            const axis = along.cross(b.vertices[eb.to].sub(b.vertices[eb.from]));
            const size = axis.length();
            if (size < 1e-6 * along.length()) continue;
            const n = axis.scale(if (axis.dot(a0.add(a1)) < 0) -1 / size else 1 / size);
            const s = b.vertices[eb.from].sub(from).dot(n);
            if (s > best.separation) best = .{ .separation = s, .index = i, .other = j, .normal = n };
        }
    }
    return best;
}

fn polytopes(a: Polytope, b: Polytope, margin: f32) Manifold {
    const from_a = faceAxis(a, b);
    if (from_a.separation > margin) return .{};
    const from_b = faceAxis(b, a);
    if (from_b.separation > margin) return .{};
    const edges = edgeAxis(a, b);
    if (edges.separation > margin) return .{};
    // Prefers faces, and those of the first shape, so that small changes do not make it jump.
    const slack = 0.002;
    if (edges.separation > @max(from_a.separation, from_b.separation) + slack) {
        const ea, const eb = .{ a.edges[edges.index], b.edges[edges.other] };
        const p, const q = nearestOnLines(a.vertices[ea.from], a.vertices[ea.to], b.vertices[eb.from], b.vertices[eb.to]);
        var m: Manifold = .{ .normal = edges.normal };
        m.add(p.lerp(q, 0.5), edges.separation);
        return m;
    }
    if (from_b.separation > from_a.separation + slack) {
        return (faceContact(b, from_b.index, a, margin) orelse besideFace(b, from_b.index, a)).flipped();
    }
    return faceContact(a, from_a.index, b, margin) orelse besideFace(a, from_a.index, b);
}

/// Of two lines that are not parallel.
fn nearestOnLines(a0: Vec3, a1: Vec3, b0: Vec3, b1: Vec3) [2]Vec3 {
    const d, const e = .{ a1.sub(a0), b1.sub(b0) };
    const r = a0.sub(b0);
    const dd, const ee, const de = .{ d.dot(d), e.dot(e), d.dot(e) };
    const s = std.math.clamp((de * e.dot(r) - ee * d.dot(r)) / (dd * ee - de * de), 0, 1);
    const t = std.math.clamp((de * s + e.dot(r)) / ee, 0, 1);
    return .{ a0.add(d.scale(s)), b0.add(e.scale(t)) };
}

/// For shapes that only touch beside the face.
fn besideFace(a: Polytope, f: usize, b: Polytope) Manifold {
    const n = a.normals[f];
    const v = gjk.furthest(b.vertices, n.negate());
    const s = v.dot(n) - a.offsets[f];
    var m: Manifold = .{ .normal = n };
    m.add(v.sub(n.scale(s / 2)), s);
    return m;
}

/// The part of `b` that is over a face of `a`. Null if there is none.
fn faceContact(a: Polytope, f: usize, b: Polytope, margin: f32) ?Manifold {
    const n = a.normals[f];
    const facing = b.face(mostAligned(b, n.negate()));
    var buffers: [2][2 * Polytope.max_vertices]Vec3 = undefined;
    var from: []Vec3 = buffers[0][0..facing.len];
    for (from, facing) |*v, i| v.* = b.vertices[i];
    var other: usize = 1;
    for (0..a.face(f).len) |i| {
        const side = sidePlane(a, f, i);
        const to = &buffers[other];
        var len: usize = 0;
        for (from, 0..) |v, k| {
            const next = from[(k + 1) % from.len];
            const d0 = v.dot(side.normal) - side.offset;
            const d1 = next.dot(side.normal) - side.offset;
            if (d0 <= 0) {
                to[len] = v;
                len += 1;
            }
            if ((d0 < 0 and d1 > 0) or (d0 > 0 and d1 < 0)) {
                to[len] = v.lerp(next, d0 / (d0 - d1));
                len += 1;
            }
        }
        from = to[0..len];
        other = 1 - other;
    }
    var found: [2 * Polytope.max_vertices]Point = undefined;
    var count: usize = 0;
    for (from) |v| {
        const s = v.dot(n) - a.offsets[f];
        if (s > margin) continue;
        found[count] = .{ .position = v.sub(n.scale(s / 2)), .separation = s };
        count += 1;
    }
    if (count == 0) return null;
    return choose(found[0..count], n);
}

/// Keeps four points: the deepest, and others that are far apart.
fn choose(found: []const Point, normal: Vec3) Manifold {
    var m: Manifold = .{ .normal = normal };
    if (found.len <= 4) {
        for (found) |p| m.add(p.position, p.separation);
        return m;
    }
    var chosen: [4]usize = @splat(0);
    for (found, 0..) |p, i| if (p.separation < found[chosen[0]].separation) {
        chosen[0] = i;
    };
    const first = found[chosen[0]].position;
    var most: f32 = 0;
    for (found, 0..) |p, i| {
        const d = p.position.distance(first);
        if (d > most) {
            most = d;
            chosen[1] = i;
        }
    }
    // The largest triangles with these two, on either side.
    const across = found[chosen[1]].position.sub(first).cross(normal);
    var low: f32 = 0;
    var high: f32 = 0;
    chosen[2] = chosen[0];
    chosen[3] = chosen[0];
    for (found, 0..) |p, i| {
        const d = p.position.sub(first).dot(across);
        if (d > high) {
            high = d;
            chosen[2] = i;
        }
        if (d < low) {
            low = d;
            chosen[3] = i;
        }
    }
    for (chosen, 0..) |c, i| {
        if (std.mem.indexOfScalar(usize, chosen[0..i], c) == null) m.add(found[c].position, found[c].separation);
    }
    return m;
}

/// A part of a surface.
pub const Triangle = struct {
    corners: [3]Vec3,
    /// Out of the solid side, from which the corners are counter-clockwise.
    normal: Vec3,
    /// Which edges stick out, so that something can touch them from the side.
    sharp: u3,

    const starts = [_]u16{ 0, 3 };
    const loop = [_]u8{ 0, 1, 2 };

    /// Only the front.
    fn front(t: *const Triangle, offset: *[1]f32) Polytope {
        offset[0] = t.normal.dot(t.corners[0]);
        return .{ .vertices = &t.corners, .normals = (&t.normal)[0..1], .offsets = offset, .starts = &starts, .corners = &loop, .edges = &.{} };
    }

    /// Whether the surface can be touched here by something in this direction. Elsewhere the
    /// triangle next to this one is in the way.
    pub fn allows(t: Triangle, direction: Vec3) bool {
        const up = t.normal.dot(direction);
        if (up > 0.999999) return true;
        if (up < -0.01) return false;
        var reach: [3]f32 = undefined;
        for (&reach, t.corners) |*r, c| r.* = c.sub(t.corners[0]).dot(direction);
        const most = @max(reach[0], reach[1], reach[2]);
        const tolerance = 1e-3 * @max(t.corners[0].distance(t.corners[1]), t.corners[0].distance(t.corners[2]));
        var near: u3 = 0;
        for (reach, 0..) |r, i| {
            if (r > most - tolerance) near |= @as(u3, 1) << @intCast(i);
        }
        return switch (near) {
            0b011 => t.sharp & 0b001 != 0,
            0b110 => t.sharp & 0b010 != 0,
            0b101 => t.sharp & 0b100 != 0,
            // Edge i starts at corner i.
            0b001 => t.sharp & 0b101 != 0,
            0b010 => t.sharp & 0b011 != 0,
            0b100 => t.sharp & 0b110 != 0,
            else => true,
        };
    }
};

/// Contacts with a surface, with one manifold for each direction.
pub const Manifolds = struct {
    items: [16]Cluster = undefined,
    len: usize = 0,

    const Cluster = struct { normal: Vec3, points: [16]Point, len: usize };

    fn add(ms: *Manifolds, m: Manifold) void {
        const cluster = for (ms.items[0..ms.len]) |*c| {
            if (c.normal.dot(m.normal) > 0.999) break c;
        } else blk: {
            if (ms.len == ms.items.len) return;
            ms.len += 1;
            const c = &ms.items[ms.len - 1];
            c.* = .{ .normal = m.normal, .points = undefined, .len = 0 };
            break :blk c;
        };
        for (m.points()) |p| {
            const known = for (cluster.points[0..cluster.len]) |q| {
                if (q.position.distance(p.position) < 1e-3) break true;
            } else false;
            if (known) continue;
            if (cluster.len == cluster.points.len) {
                const kept = choose(&cluster.points, cluster.normal);
                @memcpy(cluster.points[0..kept.len], kept.points());
                cluster.len = kept.len;
            }
            cluster.points[cluster.len] = p;
            cluster.len += 1;
        }
    }

    pub fn get(ms: *const Manifolds, index: usize) Manifold {
        const c = &ms.items[index];
        return choose(c.points[0..c.len], c.normal);
    }
};

/// Like `collide`, for a surface. The normals point away from it.
pub fn collideSurface(surface: *const Surface, pose: Pose, other: Shape, other_pose: Pose, margin: f32) Manifolds {
    var out: Manifolds = .{};
    const relative = pose.inverse().mul(other_pose);
    var buffers: [2]Polytope.Buffer = undefined;
    const round = Round.from(other, relative);
    const solid = if (round == null) polytope(other, &buffers[0]).moved(relative, &buffers[1]) else undefined;
    const box = other.bounds(relative).expand(margin);
    var it = surface.tree.bvh.overlapping(box);
    while (it.next()) |i| {
        const t = surface.triangle(i) orelse continue;
        // What is behind a triangle is not held by it.
        if (relative.position.sub(t.corners[0]).dot(t.normal) < 0) continue;
        const m = if (round) |r| roundTriangle(r, &t, margin) else polytopeTriangle(solid, &t, margin);
        if (m.len > 0) out.add(m.moved(pose));
    }
    return out;
}

/// The normal points away from the triangle.
fn roundTriangle(a: Round, t: *const Triangle, margin: f32) Manifold {
    const core = a.points();
    const near = gjk.distance(core, &t.corners);
    if (near.distance - a.radius > margin) return .{};
    const deep = near.distance < 1e-4;
    var out = if (deep) t.normal else near.a.sub(near.b).scale(1 / near.distance);
    if (!t.allows(out)) {
        // Over a smooth edge, each side pushes in its own direction. Together they leave no gap.
        if (out.dot(t.normal) < 0.995) return .{};
        out = t.normal;
    }
    var m: Manifold = .{ .normal = out };
    var offset: [1]f32 = undefined;
    const front = t.front(&offset);
    if (core.len == 2 and out.dot(t.normal) > 0.999) {
        var line: [2]Vec3 = a.ends;
        if (clipLine(front, 0, &line)) {
            for (line) |v| {
                const s = v.dot(t.normal) - offset[0] - a.radius;
                if (s <= margin) m.add(v.sub(t.normal.scale(a.radius + s / 2)), s);
            }
            m.normal = t.normal;
            if (m.len > 0) return m;
        }
    }
    const from = if (deep) gjk.furthest(core, out.negate()) else near.a;
    const s = (if (deep) from.dot(out) - offset[0] else near.distance) - a.radius;
    m.normal = out;
    m.add(from.sub(out.scale(a.radius + s / 2)), s);
    return m;
}

/// The normal points away from the triangle.
fn polytopeTriangle(p: Polytope, t: *const Triangle, margin: f32) Manifold {
    if (gjk.distance(p.vertices, &t.corners).distance > margin) return .{};
    var offset: [1]f32 = undefined;
    const front = t.front(&offset);
    const above = faceAxis(front, p).separation;

    // The sides of the triangle, as if it had some thickness.
    var normals: [4]Vec3 = undefined;
    normals[0] = t.normal;
    var edge_buffer: [3]Polytope.Edge = undefined;
    var edge_count: usize = 0;
    var beside: Axis = .{};
    for (0..3) |i| {
        if (t.sharp & @as(u3, 1) << @intCast(i) == 0) continue;
        const next = (i + 1) % 3;
        const n = t.corners[next].sub(t.corners[i]).cross(t.normal).normalize();
        normals[1 + i] = n;
        edge_buffer[edge_count] = .{ .from = @intCast(i), .to = @intCast(next), .left = 0, .right = @intCast(1 + i) };
        edge_count += 1;
        const s = gjk.furthest(p.vertices, n.negate()).dot(n) - n.dot(t.corners[i]);
        if (s > beside.separation) beside = .{ .separation = s, .normal = n };
    }
    var sides = front;
    sides.normals = &normals;
    sides.edges = edge_buffer[0..edge_count];
    const edges = edgeAxis(sides, p);
    var face: Axis = .{};
    for (p.normals, p.offsets, 0..) |n, d, i| {
        const s = gjk.furthest(&t.corners, n.negate()).dot(n) - d;
        if (s > face.separation and t.allows(n.negate())) face = .{ .separation = s, .index = i, .normal = n.negate() };
    }
    const slack = 0.002;
    if (edges.separation > @max(above, face.separation, beside.separation) + slack) {
        const ea, const eb = .{ sides.edges[edges.index], p.edges[edges.other] };
        const q, const r = nearestOnLines(t.corners[ea.from], t.corners[ea.to], p.vertices[eb.from], p.vertices[eb.to]);
        var m: Manifold = .{ .normal = edges.normal };
        m.add(q.lerp(r, 0.5), edges.separation);
        return m;
    }
    if (face.separation > @max(above, beside.separation - 2 * slack) + slack) {
        return (faceContact(p, face.index, front, margin) orelse return .{}).flipped();
    }
    if (beside.separation > above + slack) {
        const n = beside.normal;
        const v = gjk.furthest(p.vertices, n.negate());
        var m: Manifold = .{ .normal = n };
        m.add(v.sub(n.scale(beside.separation / 2)), beside.separation);
        return m;
    }
    return faceContact(front, 0, p, margin) orelse .{};
}

const testing = std.testing;

fn at(x: f32, y: f32, z: f32) Pose {
    return .{ .position = .init(x, y, z) };
}

fn expectManifold(m: Manifold, normal: Vec3, len: usize, separation: f32) !void {
    try testing.expectEqual(len, m.len);
    if (m.normal.distance(normal) > 1e-3) {
        std.debug.print("expected normal {any}, found {any}\n", .{ normal, m.normal });
        return error.WrongNormal;
    }
    var least = std.math.inf(f32);
    for (m.points()) |p| least = @min(least, p.separation);
    try testing.expectApproxEqAbs(separation, least, 1e-4);
}

test "simple contacts" {
    const ball: Shape = .{ .sphere = .{ .radius = 1 } };
    const cube: Shape = .{ .box = .one };
    const pill: Shape = .{ .capsule = .{ .radius = 0.5, .half_height = 1 } };
    const up: Vec3 = .init(0, 1, 0);
    const lying: math.Quat = .fromAxisAngle(.init(0, 0, 1), std.math.pi / 2.0);

    try expectManifold(collide(ball, at(100, 0, 0), ball, at(100, 1.5, 0), 0), up, 1, -0.5);
    try expectManifold(collide(ball, at(0, 0, 0), ball, at(0, 2.1, 0), 0.2), up, 1, 0.1);
    try testing.expectEqual(0, collide(ball, at(0, 0, 0), ball, at(0, 2.1, 0), 0).len);
    try expectManifold(collide(ball, at(0, 0, 0), ball, at(0, 0, 0), 0), up, 1, -2);
    try expectManifold(collide(cube, at(0, 0, 0), ball, at(0.5, 1.9, 0), 0), up, 1, -0.1);
    // Inside, the nearest face counts.
    try expectManifold(collide(cube, at(0, 0, 0), ball, at(0.1, 0.8, 0), 0), up, 1, -1.2);
    try expectManifold(collide(cube, at(0, 0, 0), ball, at(2, 2, 0), 1), Vec3.init(1, 1, 0).normalize(), 1, @sqrt(2.0) - 1);
    try expectManifold(collide(cube, at(0, 0, 0), cube, at(0.5, 1.9, 0.5), 0), up, 4, -0.1);
    try expectManifold(collide(cube, at(0, 0, 0), pill, at(0, 2.4, 0), 0), up, 1, -0.1);
    try expectManifold(collide(cube, at(0, 0, 0), pill, .{ .position = .init(0, 1.4, 0), .rotation = lying }, 0), up, 2, -0.1);
    // Deep inside, with the line going through.
    try expectManifold(collide(cube, at(0, 0, 0), pill, .{ .position = .init(0, 0.9, 0), .rotation = lying }, 0), up, 2, -0.6);
    try expectManifold(collide(pill, at(0, 0, 0), pill, at(0.9, 0.5, 0), 0), .init(1, 0, 0), 2, -0.1);
    try expectManifold(collide(pill, at(0, 0, 0), pill, .{ .position = .init(0, 0, 0.9), .rotation = lying }, 0), .init(0, 0, 1), 1, -0.1);

    // Two edges crossing.
    const tilted: Pose = .{ .position = .init(0, 2 * @sqrt(2.0) - 0.05, 0), .rotation = .fromAxisAngle(.init(0, 0, 1), std.math.pi / 4.0) };
    const other: Pose = .{ .rotation = .fromAxisAngle(.init(1, 0, 0), std.math.pi / 4.0) };
    try expectManifold(collide(cube, other, cube, tilted, 0), up, 1, -0.05);
}

test "points of a flat contact are the corners where both overlap" {
    const m = collide(.{ .box = .init(2, 1, 2) }, at(0, 0, 0), .{ .box = .splat(0.5) }, at(1.8, 1.5, 0), 0.01);
    try testing.expectEqual(4, m.len);
    for (m.points()) |p| {
        try testing.expect(@abs(p.position.x - 1.3) < 1e-4 or @abs(p.position.x - 2) < 1e-4);
        try testing.expectApproxEqAbs(0.5, @abs(p.position.z), 1e-4);
        try testing.expectApproxEqAbs(1, p.position.y, 1e-4);
    }
}

/// How far apart two shapes are along a direction.
fn gapAlong(a: Shape, pa: Pose, b: Shape, pb: Pose, n: Vec3) f32 {
    return reachAlong(b, pb, n.negate()) * -1 - reachAlong(a, pa, n);
}

fn reachAlong(s: Shape, pose: Pose, n: Vec3) f32 {
    if (Round.from(s, pose)) |r| return gjk.furthest(&r.ends, n).dot(n) + r.radius;
    var buffers: [2]Polytope.Buffer = undefined;
    return gjk.furthest(polytope(s, &buffers[0]).moved(pose, &buffers[1]).vertices, n).dot(n);
}

test "no direction separates shapes better than the one found" {
    var prng: std.Random.DefaultPrng = .init(4);
    const random = prng.random();
    const shapes = [_]Shape{ .{ .sphere = .{ .radius = 0.5 } }, .{ .box = .init(0.3, 0.5, 0.7) }, .{ .capsule = .{ .radius = 0.3, .half_height = 0.5 } } };
    var touching: usize = 0;
    for (0..1500) |i| {
        const a, const b = .{ shapes[i % 3], shapes[i / 3 % 3] };
        var poses: [2]Pose = undefined;
        for (&poses) |*p| p.* = .{
            .position = .init(random.float(f32), random.float(f32), random.float(f32)),
            .rotation = (math.Quat{ .x = random.floatNorm(f32), .y = random.floatNorm(f32), .z = random.floatNorm(f32), .w = random.floatNorm(f32) }).normalize(),
        };
        const m = collide(a, poses[0], b, poses[1], 0);
        var best = -std.math.inf(f32);
        for (0..400) |_| {
            const n = Vec3.init(random.floatNorm(f32), random.floatNorm(f32), random.floatNorm(f32)).normalize();
            best = @max(best, gapAlong(a, poses[0], b, poses[1], n));
        }
        if (m.len == 0) continue;
        touching += 1;
        const gap = gapAlong(a, poses[0], b, poses[1], m.normal);
        var least = std.math.inf(f32);
        for (m.points()) |p| least = @min(least, p.separation);
        // A capsule within 2.5 degrees of lying on a face counts as flat, and an end that hangs over
        // the edge does not count. Over its length of 1 this makes up to 0.044.
        const flat = m.len == 2 and (a == .box) != (b == .box);
        const tolerance: f32 = if (flat) 0.045 else 5e-3;
        // The deepest point is as deep as the overlap in that direction.
        try testing.expect(least >= gap - 1e-3 and least <= gap + tolerance);
        try testing.expect(gap >= best - tolerance);
    }
    try testing.expect(touching > 700);
}
