//! Blends meshes towards other shapes, as for faces.

const std = @import("std");
const Vec3 = @import("math.zig").Vec3;
const Vertex = @import("scene.zig").Vertex;

/// The difference between another shape and the mesh at rest, for each vertex.
pub const Shape = struct {
    positions: []const Vec3,
    /// Empty if normals stay.
    normals: []const Vec3 = &.{},
};

/// Fills `out` with `rest` moved by the share of each shape in `weights`, which are usually from 0
/// to 1.
pub fn deform(rest: []const Vertex, shapes: []const Shape, weights: []const f32, out: []Vertex) void {
    @memcpy(out, rest);
    for (shapes, weights) |shape, weight| {
        if (weight == 0) continue;
        for (out, shape.positions) |*o, d| o.position = o.position.add(d.scale(weight));
        if (shape.normals.len > 0) for (out, shape.normals) |*o, d| {
            o.normal = o.normal.add(d.scale(weight));
        };
    }
    for (out) |*o| o.normal = o.normal.normalize();
}

test "shapes add up by weight" {
    const testing = std.testing;
    const rest = [_]Vertex{.{ .position = .init(1, 0, 0), .normal = .init(0, 0, 1), .uv = .{ 0.5, 0 } }};
    const shapes = [_]Shape{
        .{ .positions = &.{.init(0, 2, 0)}, .normals = &.{.init(1, 0, 0)} },
        .{ .positions = &.{.init(0, 0, 4)} },
    };
    var out: [1]Vertex = undefined;
    deform(&rest, &shapes, &.{ 1, 0.25 }, &out);
    try testing.expectEqual(Vec3.init(1, 2, 1), out[0].position);
    try testing.expect(out[0].normal.distance(Vec3.init(1, 0, 1).normalize()) < 1e-6);
    try testing.expectEqual(0.5, out[0].uv[0]);
}
