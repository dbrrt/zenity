//! Makes meshes simpler. Edges are collapsed one by one, starting with those that change the shape
//! the least. Vertices never move, so normals, textures and colours stay right where they are kept.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("math.zig");
const Vec3 = math.Vec3;
const scene = @import("scene.zig");
const Mesh = scene.Mesh;

pub const Options = struct {
    /// Stops when no more triangles than this are left.
    triangles: usize,
    /// Never moves the surface by more than about this, in the units of the mesh.
    most_error: f32 = std.math.inf(f32),
};

pub const Result = struct {
    /// Owned by the caller.
    mesh: Mesh,
    /// About how far the surface is from that of the first mesh.
    err: f32,
};

/// The sum of squared distances to planes, by area.
const Quadric = struct {
    /// Of the products of x, y, z and 1: xx, xy, xz, xw, yy, yz, yw, zz, zw, ww.
    v: [10]f64 = @splat(0),
    weight: f64 = 0,

    fn plane(normal: Vec3, point: Vec3, weight: f64) Quadric {
        const n = [4]f64{ normal.x, normal.y, normal.z, -(@as(f64, normal.x) * point.x + @as(f64, normal.y) * point.y + @as(f64, normal.z) * point.z) };
        var q: Quadric = .{ .weight = weight };
        var k: usize = 0;
        for (0..4) |i| for (i..4) |j| {
            q.v[k] = n[i] * n[j] * weight;
            k += 1;
        };
        return q;
    }

    fn add(q: *Quadric, other: Quadric) void {
        for (&q.v, other.v) |*a, b| a.* += b;
        q.weight += other.weight;
    }

    /// The mean squared distance.
    fn at(q: Quadric, p: Vec3) f64 {
        const x, const y, const z = .{ @as(f64, p.x), @as(f64, p.y), @as(f64, p.z) };
        const v = q.v;
        const sum = x * (v[0] * x + 2 * (v[1] * y + v[2] * z + v[3])) + y * (v[4] * y + 2 * (v[5] * z + v[6])) + z * (v[7] * z + 2 * v[8]) + v[9];
        return if (q.weight > 0) @max(0, sum) / q.weight else 0;
    }
};

const Collapse = struct { from: u32, to: u32, cost: f32 };

const State = struct {
    mesh: Mesh,
    /// Shared by all vertices in one place. The number of one of them.
    place: []u32,
    triangles: std.ArrayList([3]u32),
    quadrics: []Quadric,
    /// The triangles around each place: those of place `p` start at `starts[p]`.
    starts: []u32,
    around: []u32,
    /// Places whose surroundings have changed in this round.
    locked: []bool,

    fn position(s: *const State, vertex: u32) Vec3 {
        return s.mesh.vertices[vertex].position;
    }

    fn trianglesAt(s: *const State, place: u32) []const u32 {
        return s.around[s.starts[place]..s.starts[place + 1]];
    }

    fn findAround(s: *State) void {
        @memset(s.starts, 0);
        for (s.triangles.items) |t| for (t) |v| {
            s.starts[s.place[v] + 1] += 1;
        };
        for (s.starts[1..], s.starts[0 .. s.starts.len - 1]) |*next, sum| next.* += sum;
        // Filling moves each start to the next one, so they are moved back afterwards.
        for (s.triangles.items, 0..) |t, i| for (t) |v| {
            const p = s.place[v];
            s.around[s.starts[p]] = @intCast(i);
            s.starts[p] += 1;
        };
        std.mem.copyBackwards(u32, s.starts[1..], s.starts[0 .. s.starts.len - 1]);
        s.starts[0] = 0;
    }

    /// How many triangles are at the edge between two places.
    fn sharedBy(s: *const State, a: u32, b: u32) usize {
        var n: usize = 0;
        for (s.trianglesAt(a)) |t| for (s.triangles.items[t]) |v| if (s.place[v] == b) {
            n += 1;
        };
        return n;
    }

    /// Whether the surface ends at a place, or is torn there.
    fn isBorder(s: *const State, place: u32) bool {
        for (s.trianglesAt(place)) |t| for (s.triangles.items[t]) |v| {
            const other = s.place[v];
            if (other != place and s.sharedBy(place, other) != 2) return true;
        };
        return false;
    }

    /// Whether everything around `from` can be moved to `to`. If so, `map` tells what becomes of
    /// each vertex there.
    fn check(s: *const State, from: u32, to: u32, map: *Map) bool {
        map.len = 0;
        const shared = s.sharedBy(from, to);
        if (shared == 0 or shared > 2) return false;
        // Edges move only along themselves.
        if (s.isBorder(from) and shared != 1) return false;
        // Two places with more neighbours in common than triangles would pinch the surface.
        var common: [3]u32 = undefined;
        var count: usize = 0;
        for (s.trianglesAt(from)) |t| for (s.triangles.items[t]) |v| {
            const p = s.place[v];
            if (p == from or p == to or std.mem.indexOfScalar(u32, common[0..count], p) != null) continue;
            if (s.sharedBy(p, to) == 0) continue;
            if (count == 3) return false;
            common[count] = p;
            count += 1;
        };
        if (count != shared) return false;

        const target = s.position(to);
        for (s.trianglesAt(from)) |i| {
            const t = s.triangles.items[i];
            const k: usize = for (t, 0..) |v, k| {
                if (s.place[v] == from) break k;
            } else unreachable;
            const b, const c = .{ t[(k + 1) % 3], t[(k + 2) % 3] };
            const beside: ?u32 = if (s.place[b] == to) b else if (s.place[c] == to) c else null;
            if (beside) |v| {
                if (!map.put(t[k], v)) return false;
                continue;
            }
            // Nothing may fold over.
            const pb, const pc = .{ s.position(b), s.position(c) };
            const before = pb.sub(s.position(from)).cross(pc.sub(s.position(from)));
            const after = pb.sub(target).cross(pc.sub(target));
            if (before.dot(after) <= 0.2 * before.length() * after.length()) return false;
        }
        // Where the vertices of a place differ, as at the seam of a texture, each has to find one of
        // its own side.
        for (s.trianglesAt(from)) |i| for (s.triangles.items[i]) |v| {
            if (s.place[v] == from and map.get(v) == null) return false;
        };
        return true;
    }
};

/// A few pairs of vertices.
const Map = struct {
    pairs: [8][2]u32 = undefined,
    len: usize = 0,

    fn get(m: *const Map, from: u32) ?u32 {
        for (m.pairs[0..m.len]) |p| if (p[0] == from) return p[1];
        return null;
    }

    fn put(m: *Map, from: u32, to: u32) bool {
        if (m.get(from)) |known| return known == to;
        if (m.len == m.pairs.len) return false;
        m.pairs[m.len] = .{ from, to };
        m.len += 1;
        return true;
    }
};

/// Triangles must share vertices, or at least their exact places. See `mesh_tools.weld`.
pub fn simplify(gpa: Allocator, mesh: Mesh, options: Options) (Allocator.Error || error{InvalidMesh})!Result {
    mesh.validate() catch return error.InvalidMesh;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const n = mesh.vertices.len;
    var s: State = .{
        .mesh = mesh,
        .place = try arena.alloc(u32, n),
        .triangles = .empty,
        .quadrics = try arena.alloc(Quadric, n),
        .starts = try arena.alloc(u32, n + 1),
        .around = try arena.alloc(u32, 3 * mesh.triangles.len),
        .locked = try arena.alloc(bool, n),
    };
    var places: std.AutoHashMapUnmanaged([3]u32, u32) = .empty;
    try places.ensureTotalCapacity(arena, @intCast(n));
    for (s.place, mesh.vertices, 0..) |*p, v, i| {
        // Adding zero turns -0 into 0.
        const entry = places.getOrPutAssumeCapacity(math.sameBytes([3]u32, v.position.add(.zero)));
        if (!entry.found_existing) entry.value_ptr.* = @intCast(i);
        p.* = entry.value_ptr.*;
    }
    try s.triangles.ensureTotalCapacity(arena, mesh.triangles.len);
    for (mesh.triangles) |t| if (!isFlat(s.place, t)) s.triangles.appendAssumeCapacity(t);
    s.findAround();
    addQuadrics(&s);

    const becomes = try arena.alloc(u32, n);
    var collapses: std.ArrayList(Collapse) = .empty;
    const limit = options.most_error * options.most_error;
    var worst: f32 = 0;
    while (s.triangles.items.len > options.triangles) {
        collapses.clearRetainingCapacity();
        for (s.triangles.items) |t| for (0..3) |k| {
            const a, const b = .{ s.place[t[k]], s.place[t[(k + 1) % 3]] };
            // Each inner edge is seen from both sides, and one at a border only once.
            const pair = [2][2]u32{ .{ a, b }, .{ b, a } };
            for (pair[0..if (s.sharedBy(a, b) == 1) 2 else 1]) |e| {
                var q = s.quadrics[e[0]];
                q.add(s.quadrics[e[1]]);
                const cost: f32 = @floatCast(q.at(s.position(e[1])));
                if (cost <= limit) try collapses.append(arena, .{ .from = e[0], .to = e[1], .cost = cost });
            }
        };
        std.mem.sortUnstable(Collapse, collapses.items, {}, struct {
            fn less(_: void, x: Collapse, y: Collapse) bool {
                if (x.cost != y.cost) return x.cost < y.cost;
                return if (x.from != y.from) x.from < y.from else x.to < y.to;
            }
        }.less);
        @memset(s.locked, false);
        for (becomes, 0..) |*b, i| b.* = @intCast(i);
        var left = s.triangles.items.len;
        const before = left;
        // The worst ones wait for the next round, when better ones may have turned up.
        const enough = collapses.items.len / 3 + 8;
        for (collapses.items, 0..) |c, i| {
            if (left <= options.triangles or (i > enough and left < before)) break;
            if (s.locked[c.from] or s.locked[c.to]) continue;
            var map: Map = .{};
            if (!s.check(c.from, c.to, &map)) continue;
            left -= s.sharedBy(c.from, c.to);
            for (map.pairs[0..map.len]) |p| becomes[p[0]] = p[1];
            s.quadrics[c.to].add(s.quadrics[c.from]);
            worst = @max(worst, c.cost);
            // What was checked must stay true for the rest of this round.
            for ([_]u32{ c.from, c.to }) |p| for (s.trianglesAt(p)) |t| for (s.triangles.items[t]) |v| {
                s.locked[s.place[v]] = true;
            };
        }
        if (left == before) break;
        var kept: usize = 0;
        for (s.triangles.items) |t| {
            const moved = [3]u32{ becomes[t[0]], becomes[t[1]], becomes[t[2]] };
            if (isFlat(s.place, moved)) continue;
            s.triangles.items[kept] = moved;
            kept += 1;
        }
        s.triangles.shrinkRetainingCapacity(kept);
        s.findAround();
    }
    return .{ .mesh = try compact(gpa, mesh.vertices, s.triangles.items, becomes), .err = @sqrt(worst) };
}

fn isFlat(place: []const u32, t: [3]u32) bool {
    const a, const b, const c = .{ place[t[0]], place[t[1]], place[t[2]] };
    return a == b or b == c or c == a;
}

fn addQuadrics(s: *State) void {
    @memset(s.quadrics, .{});
    for (s.triangles.items) |t| {
        const p, const q, const r = .{ s.position(t[0]), s.position(t[1]), s.position(t[2]) };
        const cross = q.sub(p).cross(r.sub(p));
        const area = cross.length();
        const normal = cross.normalize();
        const flat: Quadric = .plane(normal, p, area);
        for (t) |v| s.quadrics[s.place[v]].add(flat);
        for (0..3) |k| {
            const a, const b = .{ t[k], t[(k + 1) % 3] };
            if (!isEdge(s, a, b)) continue;
            // Borders and seams keep their course, by a plane that stands on them.
            const along = s.position(b).sub(s.position(a));
            var wall: Quadric = .plane(along.cross(normal).normalize(), s.position(a), 2 * along.dot(along));
            // It counts for the error, but not as a part of the surface.
            wall.weight = 0;
            s.quadrics[s.place[a]].add(wall);
            s.quadrics[s.place[b]].add(wall);
        }
    }
}

/// Whether no other triangle uses the same two vertices the other way round.
fn isEdge(s: *const State, a: u32, b: u32) bool {
    for (s.trianglesAt(s.place[a])) |i| {
        const t = s.triangles.items[i];
        for (0..3) |k| if (t[k] == b and t[(k + 1) % 3] == a) return false;
    }
    return true;
}

/// Leaves out vertices that nothing uses. Overwrites `new`.
fn compact(gpa: Allocator, vertices: []const scene.Vertex, triangles: []const [3]u32, new: []u32) Allocator.Error!Mesh {
    const none = std.math.maxInt(u32);
    @memset(new, none);
    var kept: std.ArrayList(scene.Vertex) = .empty;
    defer kept.deinit(gpa);
    const out = try gpa.alloc([3]u32, triangles.len);
    errdefer gpa.free(out);
    for (out, triangles) |*o, t| for (o, t) |*i, v| {
        if (new[v] == none) {
            new[v] = @intCast(kept.items.len);
            try kept.append(gpa, vertices[v]);
        }
        i.* = new[v];
    };
    return .{ .vertices = try kept.toOwnedSlice(gpa), .triangles = out };
}

const testing = std.testing;
const shapes = @import("shapes.zig");

fn countOpenEdges(mesh: Mesh) !usize {
    var edges: std.AutoHashMapUnmanaged([6]u32, i32) = .empty;
    defer edges.deinit(testing.allocator);
    for (mesh.triangles) |t| for (0..3) |i| {
        const a: [3]u32 = math.sameBytes([3]u32, mesh.vertices[t[i]].position.add(.zero));
        const b: [3]u32 = math.sameBytes([3]u32, mesh.vertices[t[(i + 1) % 3]].position.add(.zero));
        (try edges.getOrPutValue(testing.allocator, a ++ b, 0)).value_ptr.* += 1;
        (try edges.getOrPutValue(testing.allocator, b ++ a, 0)).value_ptr.* -= 1;
    };
    var n: usize = 0;
    var it = edges.valueIterator();
    while (it.next()) |v| if (v.* > 0) {
        n += 1;
    };
    return n;
}

test "a sphere and a torus keep their shape, and stay closed" {
    const gpa = testing.allocator;
    const sphere = try shapes.sphere(gpa, .{ .radius = 1, .segments = 64, .rings = 32 });
    defer sphere.deinit(gpa);
    const torus = try shapes.torus(gpa, .{});
    defer torus.deinit(gpa);
    for ([_]Mesh{ sphere, torus }, 0..) |m, k| for ([_]usize{ 2, 4, 8 }) |less| {
        const r = try simplify(gpa, m, .{ .triangles = m.triangles.len / less });
        defer r.mesh.deinit(gpa);
        try r.mesh.validate();
        try testing.expect(r.mesh.triangles.len <= m.triangles.len / less);
        try testing.expect(r.mesh.triangles.len > m.triangles.len / less - 4);
        try testing.expectEqual(0, try countOpenEdges(r.mesh));
        // Vertices keep their places, so only the middles of triangles are off.
        var most: f32 = 0;
        for (r.mesh.triangles) |t| {
            const v = r.mesh.vertices;
            const p = v[t[0]].position.add(v[t[1]].position).add(v[t[2]].position).scale(1.0 / 3.0);
            most = @max(most, @abs(if (k == 0) p.length() - 1 else @import("sdf.zig").torus(p, 0.35, 0.15)));
        }
        try testing.expect(most < 0.002 * @as(f32, @floatFromInt(less * less)) + 0.02);
        try testing.expect(r.err > most / 20 and r.err < 0.1);
    };
}

test "flat parts vanish without any error, and edges stay" {
    const gpa = testing.allocator;
    const grid = try shapes.grid(gpa, .{ .width = 3, .depth = 2, .columns = 24, .rows = 16 });
    defer grid.deinit(gpa);
    const r = try simplify(gpa, grid, .{ .triangles = 2, .most_error = 1e-4 });
    defer r.mesh.deinit(gpa);
    try testing.expectEqual(2, r.mesh.triangles.len);
    var area: f32 = 0;
    for (r.mesh.triangles) |t| {
        const v = r.mesh.vertices;
        area += v[t[1]].position.sub(v[t[0]].position).cross(v[t[2]].position.sub(v[t[0]].position)).y / 2;
    }
    try testing.expectApproxEqAbs(6, area, 1e-4);
    // A cube has nothing to spare.
    const cube = try simplify(gpa, scene.meshes.cube, .{ .triangles = 1, .most_error = 0.01 });
    defer cube.mesh.deinit(gpa);
    try testing.expectEqual(12, cube.mesh.triangles.len);
}

test "the limit for the error holds, and textures stay in place" {
    const gpa = testing.allocator;
    const Terrain = @import("Terrain.zig");
    const t: Terrain = try .init(gpa, .{ .columns = 40, .rows = 40, .width = 8, .depth = 8 });
    defer t.deinit(gpa);
    for (t.heights, 0..) |*h, i| {
        const p = t.point(i % 40, i / 40);
        h.* = @import("noise.zig").layered(.init(p.x * 0.5, 0.5, p.z * 0.5), .{ .count = 2 });
    }
    const mesh = try t.mesh(gpa);
    defer mesh.deinit(gpa);
    var last: usize = mesh.triangles.len;
    for ([_]f32{ 0.005, 0.02, 0.08 }) |most| {
        const r = try simplify(gpa, mesh, .{ .triangles = 0, .most_error = most });
        defer r.mesh.deinit(gpa);
        try testing.expect(r.err <= most and r.mesh.triangles.len < last);
        last = r.mesh.triangles.len;
        for (r.mesh.vertices) |v| {
            try testing.expectApproxEqAbs(v.position.x / 8 + 0.5, v.uv[0], 1e-5);
            try testing.expectApproxEqAbs(t.heightAt(v.position.x, v.position.z), v.position.y, 1e-4);
        }
        // Between vertices the distance is an average, so single places can be further off.
        for (r.mesh.triangles) |f| {
            const v = r.mesh.vertices;
            const p = v[f[0]].position.add(v[f[1]].position).add(v[f[2]].position).scale(1.0 / 3.0);
            try testing.expect(@abs(t.heightAt(p.x, p.z) - p.y) < 6 * most);
        }
    }
    try testing.expect(last < mesh.triangles.len / 8);
}
