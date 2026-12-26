//! A mesh that bodies can stand on, such as the ground or a building. Only the front of each
//! triangle is solid, and it does not move by itself.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Vec3 = @import("../math.zig").Vec3;
const Mesh = @import("../scene.zig").Mesh;
const MeshTree = @import("../MeshTree.zig");
const Triangle = @import("collide.zig").Triangle;

const Surface = @This();

tree: MeshTree,
/// For each triangle, one bit for each edge that sticks out.
sharp: []const u3,

/// Edges that stick out by less than this, in radians, count as smooth.
const smooth_angle = 0.09;

/// The mesh is borrowed and must stay as it is.
pub fn init(gpa: Allocator, mesh: Mesh) (Allocator.Error || error{InvalidMesh})!Surface {
    mesh.validate() catch return error.InvalidMesh;
    const sharp = try gpa.alloc(u3, mesh.triangles.len);
    errdefer gpa.free(sharp);
    // Vertices are often split where colours or normals change, so edges are matched by place.
    const Edge = [2][3]u32;
    var edges: std.AutoHashMapUnmanaged(Edge, u32) = .empty;
    defer edges.deinit(gpa);
    try edges.ensureTotalCapacity(gpa, @intCast(3 * mesh.triangles.len));
    const place = struct {
        fn of(m: Mesh, index: u32) [3]u32 {
            // Adding zero turns -0 into 0.
            const p = m.vertices[index].position;
            return .{ @bitCast(p.x + 0), @bitCast(p.y + 0), @bitCast(p.z + 0) };
        }
    }.of;
    for (mesh.triangles, 0..) |t, i| for (0..3) |k| {
        edges.putAssumeCapacity(.{ place(mesh, t[k]), place(mesh, t[(k + 1) % 3]) }, @intCast(i));
    };
    for (sharp, mesh.triangles) |*s, t| {
        s.* = 0;
        const n = normalOf(mesh, t);
        for (0..3) |k| {
            const from, const to = .{ t[k], t[(k + 1) % 3] };
            const out = if (edges.get(.{ place(mesh, to), place(mesh, from) })) |other| blk: {
                const across = normalOf(mesh, mesh.triangles[other]);
                const along = mesh.vertices[to].position.sub(mesh.vertices[from].position).normalize();
                break :blk std.math.atan2(n.cross(across).dot(along), n.dot(across)) > smooth_angle;
            } else true;
            if (out) s.* |= @as(u3, 1) << @intCast(k);
        }
    }
    return .{ .tree = try .init(gpa, mesh), .sharp = sharp };
}

pub fn deinit(s: Surface, gpa: Allocator) void {
    s.tree.deinit(gpa);
    gpa.free(s.sharp);
}

fn normalOf(mesh: Mesh, t: [3]u32) Vec3 {
    const p, const q, const r = .{ mesh.vertices[t[0]].position, mesh.vertices[t[1]].position, mesh.vertices[t[2]].position };
    return q.sub(p).cross(r.sub(p)).normalize();
}

/// Null if it has no area.
pub fn triangle(s: Surface, index: u32) ?Triangle {
    const mesh = s.tree.mesh;
    const t = mesh.triangles[index];
    const n = normalOf(mesh, t);
    if (!(n.dot(n) > 0.5)) return null;
    return .{ .corners = .{ mesh.vertices[t[0]].position, mesh.vertices[t[1]].position, mesh.vertices[t[2]].position }, .normal = n, .sharp = s.sharp[index] };
}

test "only edges that stick out are sharp" {
    const testing = std.testing;
    const gpa = testing.allocator;
    // Each side of the cube has a diagonal, which is smooth.
    const cube: Surface = try .init(gpa, @import("../zenity.zig").meshes.cube);
    defer cube.deinit(gpa);
    for (cube.sharp) |s| try testing.expectEqual(2, @popCount(s));

    // Seen from the inside, no edge sticks out.
    const mesh = @import("../zenity.zig").meshes.cube;
    const triangles = try gpa.dupe([3]u32, mesh.triangles);
    defer gpa.free(triangles);
    for (triangles) |*t| std.mem.swap(u32, &t[0], &t[1]);
    const room: Surface = try .init(gpa, .{ .vertices = mesh.vertices, .triangles = triangles });
    defer room.deinit(gpa);
    for (room.sharp) |s| try testing.expectEqual(0, s);
}
