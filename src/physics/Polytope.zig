//! A convex shape with flat faces, such as a box. Everything is relative to a point inside.

const std = @import("std");
const math = @import("../math.zig");
const Vec3 = math.Vec3;
const Pose = @import("shape.zig").Pose;

const Polytope = @This();

vertices: []const Vec3,
/// One for each face, of length 1, pointing out.
normals: []const Vec3,
/// How far each face is from the origin.
offsets: []const f32,
/// For each face, where its corners start in `corners`, and at the end where the last one ends.
starts: []const u16,
/// Indices of vertices, counter-clockwise from outside.
corners: []const u8,
edges: []const Edge,

pub const max_vertices = 64;
/// If all are triangles.
pub const max_faces = 2 * max_vertices - 4;

/// From one vertex to another, with the faces on both sides.
pub const Edge = struct { from: u8, to: u8, left: u8, right: u8 };

pub fn face(p: Polytope, index: usize) []const u8 {
    return p.corners[p.starts[index]..p.starts[index + 1]];
}

/// Memory for a polytope that is made on the way. Must stay where it is while it is used.
pub const Buffer = struct {
    vertices: [max_vertices]Vec3 = undefined,
    normals: [max_faces]Vec3 = undefined,
    offsets: [max_faces]f32 = undefined,
};

pub fn fromBox(half: Vec3, buffer: *Buffer) Polytope {
    for (buffer.vertices[0..8], 0..) |*v, i| v.* = .init(
        if (i & 1 == 0) -half.x else half.x,
        if (i & 2 == 0) -half.y else half.y,
        if (i & 4 == 0) -half.z else half.z,
    );
    buffer.offsets[0..6].* = .{ half.x, half.x, half.y, half.y, half.z, half.z };
    return .{ .vertices = buffer.vertices[0..8], .normals = &box_normals, .offsets = buffer.offsets[0..6], .starts = &box_starts, .corners = &box_corners, .edges = &box_edges };
}

const box_normals = [6]Vec3{ .init(-1, 0, 0), .init(1, 0, 0), .init(0, -1, 0), .init(0, 1, 0), .init(0, 0, -1), .init(0, 0, 1) };
const box_starts = [7]u16{ 0, 4, 8, 12, 16, 20, 24 };
const box_corners = [24]u8{
    0, 4, 6, 2,
    1, 3, 7, 5,
    0, 1, 5, 4,
    2, 6, 7, 3,
    0, 2, 3, 1,
    4, 5, 7, 6,
};
const box_edges = blk: {
    var buffer: [12]Edge = undefined;
    break :blk findEdges(&box_starts, &box_corners, &buffer).?[0..12].*;
};

/// Null if the faces do not close up, or `buffer` is too small.
pub fn findEdges(starts: []const u16, corners: []const u8, buffer: []Edge) ?[]Edge {
    @setEvalBranchQuota(10_000);
    var count: usize = 0;
    for (starts[0 .. starts.len - 1], starts[1..], 0..) |start, end, f| {
        const loop = corners[start..end];
        for (loop, 0..) |from, i| {
            const to = loop[(i + 1) % loop.len];
            // The neighbour goes along the edge the other way.
            const known: ?*Edge = for (buffer[0..count]) |*e| {
                if (e.from == to and e.to == from) break e;
            } else null;
            if (known) |e| {
                e.right = @intCast(f);
            } else {
                if (count == buffer.len) return null;
                buffer[count] = .{ .from = from, .to = to, .left = @intCast(f), .right = 255 };
                count += 1;
            }
        }
    }
    for (buffer[0..count]) |e| if (e.right == 255) return null;
    return buffer[0..count];
}

/// The same shape as seen from where `pose` is relative to.
pub fn moved(p: Polytope, pose: Pose, buffer: *Buffer) Polytope {
    const r = @import("Mat3.zig").fromQuat(pose.rotation);
    for (buffer.vertices[0..p.vertices.len], p.vertices) |*to, v| to.* = r.apply(v).add(pose.position);
    for (buffer.normals[0..p.normals.len], buffer.offsets[0..p.normals.len], p.normals, p.offsets) |*n, *offset, from, d| {
        n.* = r.apply(from);
        offset.* = d + n.dot(pose.position);
    }
    var out = p;
    out.vertices = buffer.vertices[0..p.vertices.len];
    out.normals = buffer.normals[0..p.normals.len];
    out.offsets = buffer.offsets[0..p.normals.len];
    return out;
}

test "a box has its corners on its faces, and closed edges" {
    const testing = std.testing;
    var buffers: [2]Buffer = undefined;
    const pose: Pose = .{ .position = .init(3, 2, 1), .rotation = .fromAxisAngle(.init(1, 1, 1), 1) };
    const p = fromBox(.init(1, 2, 3), &buffers[0]).moved(pose, &buffers[1]);
    for (p.normals, p.offsets, 0..) |n, d, f| {
        const c = p.face(f);
        for (c) |i| try testing.expectApproxEqAbs(d, n.dot(p.vertices[i]), 1e-5);
        const a, const b, const e = .{ p.vertices[c[0]], p.vertices[c[1]], p.vertices[c[2]] };
        try testing.expect(b.sub(a).cross(e.sub(a)).dot(n) > 0);
    }
    try testing.expectEqual(12, p.edges.len);
}
