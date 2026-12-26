//! Reads Wavefront OBJ files.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Vec3 = @import("math.zig").Vec3;
const scene = @import("scene.zig");
const Vertex = scene.Vertex;
const Model = @import("Model.zig");
const Files = @import("Files.zig");
const TextureCache = @import("TextureCache.zig");
const mtl = @import("mtl.zig");
const triangulate = @import("triangulate.zig");

pub const Options = struct {
    /// Where material libraries and textures are. Without it there are no materials.
    files: ?Files = null,
    /// What to do about files, and materials, that cannot be found.
    missing: TextureCache.Missing = .ignore,
};

pub const Error = TextureCache.Error;

/// The caller owns the result. Curves and points are left out.
pub fn read(gpa: Allocator, bytes: []const u8, options: Options) Error!Model {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    var temp: std.heap.ArenaAllocator = .init(gpa);
    defer temp.deinit();
    var reader: Reader = .{ .temp = temp.allocator() };
    try reader.readAll(bytes);
    return reader.finish(&arena, options);
}

const Reader = struct {
    temp: Allocator,
    positions: std.ArrayList(Vec3) = .empty,
    colors: std.ArrayList([4]u8) = .empty,
    uvs: std.ArrayList([2]f32) = .empty,
    normals: std.ArrayList(Vec3) = .empty,
    corners: std.ArrayList(Corner) = .empty,
    /// Three corners each.
    triangles: std.ArrayList(Triangle) = .empty,
    /// Names of objects and groups that have faces.
    names: std.ArrayList([]const u8) = .empty,
    libraries: std.ArrayList([]const u8) = .empty,
    material: ?[]const u8 = null,
    part: u32 = 0,
    /// Whether `part` fits `name` and `material`.
    part_known: bool = false,
    parts: std.ArrayList(Part) = .empty,
    name: []const u8 = "",
    /// Whether `name` is the last of `names`.
    name_used: bool = false,
    smooth: u32 = 0,

    const Corner = struct { position: u32, uv: ?u32, normal: ?u32 };
    const Triangle = struct { corners: [3]Corner, smooth: u32, part: u32 };
    const Part = struct { name: u32, material: ?[]const u8 };

    fn readAll(r: *Reader, bytes: []const u8) Model.ReadError!void {
        var text = bytes;
        // A backslash joins a line with the next.
        if (std.mem.indexOfScalar(u8, bytes, '\\') != null) {
            const copy = try r.temp.dupe(u8, bytes);
            for (copy, 0..) |*c, i| {
                if (c.* != '\\') continue;
                var end = i + 1;
                if (end < copy.len and copy[end] == '\r') end += 1;
                if (end < copy.len and copy[end] == '\n') @memset(copy[i .. end + 1], ' ');
            }
            text = copy;
        }
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |line| try r.readLine(line);
    }

    fn readLine(r: *Reader, whole: []const u8) Model.ReadError!void {
        const line = whole[0 .. std.mem.indexOfScalar(u8, whole, '#') orelse whole.len];
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const kind = std.meta.stringToEnum(Statement, words.next() orelse return) orelse return;
        switch (kind) {
            .v => {
                var values: [6]f32 = undefined;
                const n = try readFloats(&words, &values);
                if (n < 3) return error.InvalidModel;
                try r.positions.append(r.temp, .init(values[0], values[1], values[2]));
                var color: [4]u8 = @splat(255);
                if (n == 6) for (color[0..3], values[3..6]) |*c, v| {
                    c.* = @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255));
                };
                try r.colors.append(r.temp, color);
            },
            .vt => {
                var values: [3]f32 = @splat(0);
                if (try readFloats(&words, &values) < 1) return error.InvalidModel;
                // The origin of images is at the bottom in OBJ files.
                try r.uvs.append(r.temp, .{ values[0], 1 - values[1] });
            },
            .vn => {
                var values: [3]f32 = undefined;
                if (try readFloats(&words, &values) != 3) return error.InvalidModel;
                try r.normals.append(r.temp, Vec3.fromArray(values).normalize());
            },
            .o, .g => {
                const name = std.mem.trim(u8, words.rest(), " \t");
                if (!std.mem.eql(u8, name, r.name)) r.name_used = false;
                r.name = name;
            },
            .usemtl => {
                r.material = std.mem.trim(u8, words.rest(), " \t");
                r.part_known = false;
            },
            .mtllib => try r.libraries.append(r.temp, std.mem.trim(u8, words.rest(), " \t")),
            .s => {
                const word = words.next() orelse return error.InvalidModel;
                r.smooth = if (std.mem.eql(u8, word, "off")) 0 else std.fmt.parseInt(u32, word, 10) catch return error.InvalidModel;
            },
            .f => {
                r.corners.clearRetainingCapacity();
                while (words.next()) |word| try r.corners.append(r.temp, try r.readCorner(word));
                const corners = r.corners.items;
                if (corners.len < 3) return error.InvalidModel;
                if (!r.name_used) {
                    try r.names.append(r.temp, r.name);
                    r.name_used = true;
                    r.part_known = false;
                }
                if (!r.part_known) try r.findPart();
                const places = try r.temp.alloc(Vec3, corners.len);
                defer r.temp.free(places);
                for (places, corners) |*p, c| p.* = r.positions.items[c.position];
                const cut = try triangulate.unlessConvex(r.temp, places);
                defer if (cut) |c| r.temp.free(c);
                for (0..corners.len - 2) |i| {
                    const t: [3]u32 = if (cut) |c| c[i] else .{ 0, @intCast(i + 1), @intCast(i + 2) };
                    try r.triangles.append(r.temp, .{
                        .corners = .{ corners[t[0]], corners[t[1]], corners[t[2]] },
                        .smooth = r.smooth,
                        .part = r.part,
                    });
                }
            },
        }
    }

    const Statement = enum { v, vt, vn, o, g, s, f, usemtl, mtllib };

    fn findPart(r: *Reader) Allocator.Error!void {
        const name: u32 = @intCast(r.names.items.len - 1);
        r.part_known = true;
        // Parts of the current name are at the end.
        var i = r.parts.items.len;
        while (i > 0 and r.parts.items[i - 1].name == name) {
            i -= 1;
            r.part = @intCast(i);
            const other = r.parts.items[i].material;
            if (r.material == null and other == null) return;
            if (r.material != null and other != null and std.mem.eql(u8, r.material.?, other.?)) return;
        }
        r.part = @intCast(r.parts.items.len);
        try r.parts.append(r.temp, .{ .name = name, .material = r.material });
    }

    fn readFloats(words: *std.mem.TokenIterator(u8, .any), out: []f32) Model.ReadError!usize {
        var n: usize = 0;
        while (words.next()) |word| {
            if (n == out.len) break;
            out[n] = std.fmt.parseFloat(f32, word) catch return error.InvalidModel;
            if (!std.math.isFinite(out[n])) return error.InvalidModel;
            n += 1;
        }
        return n;
    }

    fn readCorner(r: Reader, word: []const u8) Model.ReadError!Corner {
        var parts = std.mem.splitScalar(u8, word, '/');
        const position = try index(parts.first(), r.positions.items.len) orelse return error.InvalidModel;
        const uv = if (parts.next()) |p| try index(p, r.uvs.items.len) else null;
        const normal = if (parts.next()) |p| try index(p, r.normals.items.len) else null;
        return .{ .position = position, .uv = uv, .normal = normal };
    }

    /// Counts from 1, or backwards from the latest if negative. Null if left out.
    fn index(text: []const u8, len: usize) Model.ReadError!?u32 {
        if (text.len == 0) return null;
        const i = std.fmt.parseInt(i64, text, 10) catch return error.InvalidModel;
        const at = if (i < 0) i + @as(i64, @intCast(len)) else i - 1;
        if (at < 0 or at >= len) return error.InvalidModel;
        return std.math.cast(u32, at) orelse error.InvalidModel;
    }

    fn faceNormal(r: Reader, t: Triangle) Vec3 {
        const p = r.positions.items;
        const a = p[t.corners[0].position];
        return p[t.corners[1].position].sub(a).cross(p[t.corners[2].position].sub(a)).normalize();
    }

    const SmoothKey = struct { position: u32, group: u32 };

    /// The mean direction of the triangles around each point, weighted by their angle there.
    fn smoothNormals(r: Reader) Allocator.Error!std.AutoHashMapUnmanaged(SmoothKey, Vec3) {
        var out: std.AutoHashMapUnmanaged(SmoothKey, Vec3) = .empty;
        const p = r.positions.items;
        for (r.triangles.items) |t| {
            if (t.smooth == 0) continue;
            const normal = r.faceNormal(t);
            for (t.corners, 0..) |c, i| {
                const to_next = p[t.corners[(i + 1) % 3].position].sub(p[c.position]).normalize();
                const to_last = p[t.corners[(i + 2) % 3].position].sub(p[c.position]).normalize();
                const angle = std.math.acos(std.math.clamp(to_next.dot(to_last), -1, 1));
                const entry = try out.getOrPutValue(r.temp, .{ .position = c.position, .group = t.smooth }, .zero);
                entry.value_ptr.* = entry.value_ptr.add(normal.scale(angle));
            }
        }
        return out;
    }

    fn finish(r: *Reader, arena: *std.heap.ArenaAllocator, options: Options) Error!Model {
        const gpa = arena.allocator();
        const smooth = try r.smoothNormals();

        const Key = struct { corner: Corner, normal: enum { given, smooth, flat }, id: u32 };
        const Building = struct {
            vertices: std.ArrayList(Vertex) = .empty,
            triangles: std.ArrayList([3]u32) = .empty,
            known: std.AutoHashMapUnmanaged(Key, u32) = .empty,
        };
        const building = try r.temp.alloc(Building, r.parts.items.len);
        @memset(building, .{});
        for (r.triangles.items, 0..) |t, number| {
            const b = &building[t.part];
            const flat = r.faceNormal(t);
            var out: [3]u32 = undefined;
            for (&out, t.corners) |*o, c| {
                const key: Key = if (c.normal != null)
                    .{ .corner = c, .normal = .given, .id = 0 }
                else if (t.smooth != 0)
                    .{ .corner = c, .normal = .smooth, .id = t.smooth }
                else
                    .{ .corner = c, .normal = .flat, .id = @truncate(number) };
                const entry = try b.known.getOrPut(r.temp, key);
                if (!entry.found_existing) {
                    entry.value_ptr.* = std.math.cast(u32, b.vertices.items.len) orelse return error.InvalidModel;
                    try b.vertices.append(gpa, .{
                        .position = r.positions.items[c.position],
                        .normal = switch (key.normal) {
                            .given => r.normals.items[c.normal.?],
                            .smooth => smooth.get(.{ .position = c.position, .group = t.smooth }).?.normalize(),
                            .flat => flat,
                        },
                        .uv = if (c.uv) |uv| r.uvs.items[uv] else .{ 0, 0 },
                        .color = r.colors.items[c.position],
                    });
                }
                o.* = entry.value_ptr.*;
            }
            try b.triangles.append(gpa, out);
        }

        var textures: TextureCache = .{ .gpa = gpa, .temp = r.temp, .files = options.files, .missing = options.missing };
        var named: std.ArrayList(mtl.Named) = .empty;
        for (r.libraries.items) |library| {
            const bytes = try TextureCache.readFile(r.temp, options.files, options.missing, library) orelse continue;
            try mtl.read(r.temp, bytes, &textures, &named);
        }
        const materials = try gpa.alloc(scene.Material, named.items.len);
        for (materials, named.items) |*to, from| to.* = from.material;

        const meshes = try gpa.alloc(scene.Mesh, building.len);
        const nodes = try gpa.alloc(Model.Node, r.names.items.len);
        for (nodes, r.names.items) |*node, name| node.* = .{ .name = try gpa.dupe(u8, name) };
        const parts = try gpa.alloc(Model.Part, building.len);
        for (building, meshes, parts, r.parts.items) |*b, *mesh, *part, from| {
            mesh.* = .{ .vertices = b.vertices.items, .triangles = b.triangles.items };
            part.* = .{ .node = from.name, .mesh = mesh };
            const name = from.material orelse continue;
            for (named.items, materials) |known, *material| {
                if (!std.mem.eql(u8, known.name, name)) continue;
                part.material = material;
                part.color = known.color;
                break;
            } else if (options.missing == .fail) return error.InvalidModel;
        }
        return .{ .arena = arena.state, .meshes = meshes, .nodes = nodes, .parts = parts, .materials = materials, .textures = try textures.textures() };
    }
};

const testing = std.testing;

const two_objects =
    \\# A square and a triangle that share points.
    \\v 0 0 0
    \\v 1 0 0
    \\v 1 1 0 1 0 0
    \\v 0 1 0
    \\vt 0 0
    \\vt 1 0.25
    \\vn 0 0 2
    \\o first
    \\f 1/1/1 2/2/1 3//1 \
    \\  4//1
    \\o second one
    \\f -4 -2 -1
    \\
;

fn readTwo(gpa: Allocator) !void {
    const m = try read(gpa, two_objects, .{});
    defer m.deinit(gpa);
    try testing.expectEqual(2, m.meshes.len);
    try testing.expectEqualStrings("second one", m.nodes[m.parts[1].node].name);
    const mesh = m.meshes[0];
    try testing.expectEqual(4, mesh.vertices.len);
    try testing.expectEqualSlices([3]u32, &.{ .{ 0, 1, 2 }, .{ 0, 2, 3 } }, mesh.triangles);
    try testing.expectEqual(Vec3.init(0, 0, 1), mesh.vertices[0].normal);
    try testing.expectEqual([2]f32{ 1, 0.75 }, mesh.vertices[1].uv);
    try testing.expectEqual([4]u8{ 255, 0, 0, 255 }, mesh.vertices[2].color);
    // Computed.
    try testing.expectEqual(Vec3.init(0, 0, 1), m.meshes[1].vertices[0].normal);
    for (m.meshes) |each| try each.validate();
}

test "objects, polygons, relative indices, colours and joined lines" {
    try testing.checkAllAllocationFailures(testing.allocator, readTwo, .{});
}

test "smoothing groups" {
    // Two sides of a roof.
    const points = "v 0 0 1\nv 0 0 -1\nv 1 -1 0\nv -1 -1 0\n";
    const faces = "f 1 3 2\nf 1 2 4\n";
    const flat = try read(testing.allocator, points ++ faces, .{});
    defer flat.deinit(testing.allocator);
    try testing.expectEqual(6, flat.meshes[0].vertices.len);
    const smooth = try read(testing.allocator, points ++ "s 1\n" ++ faces, .{});
    defer smooth.deinit(testing.allocator);
    try testing.expectEqual(4, smooth.meshes[0].vertices.len);
    try testing.expect(smooth.meshes[0].vertices[0].normal.distance(.init(0, 1, 0)) < 1e-6);
}

test "damaged files are refused" {
    for ([_][]const u8{ "v 1 2", "v 1 2 x", "v nan 0 0", "f 1 2 3", "v 0 0 0\nf 1 1", "v 0 0 0\nf 0 1 1", "v 0 0 0\nf 1/1 1 1", "vn 1 0", "s x" }) |text| {
        try testing.expectError(error.InvalidModel, read(testing.allocator, text, .{}));
    }
    const empty = try read(testing.allocator, "", .{});
    defer empty.deinit(testing.allocator);
    try testing.expectEqual(0, empty.parts.len);
}

const test_library =
    \\newmtl shiny red
    \\Kd 0.8 0.1 0
    \\Ks 0.5 0.5 0.5
    \\Ns 98
    \\map_Kd -s 2 2 -clamp on textures/pic one.png
    \\map_d textures/pic one.png
    \\newmtl glass
    \\d 0.25
    \\Ke 0 2 0
    \\newmtl metal
    \\Pm 1
    \\Pr 0.3
    \\norm -bm 0.5 textures\pic one.png
;
const with_materials =
    \\mtllib a.mtl
    \\v 0 0 0
    \\v 1 0 0
    \\v 1 1 0
    \\usemtl shiny red
    \\f 1 2 3
    \\usemtl glass
    \\f 1 2 3
    \\usemtl shiny red
    \\f 1 2 3
    \\usemtl metal
    \\f 1 2 3
;
const material_files: Files.Memory = .{ .entries = &.{
    .{ .name = "a.mtl", .bytes = test_library },
    .{ .name = "textures/pic one.png", .bytes = @embedFile("testdata/png/rgb8.png") },
} };

fn readMaterials(gpa: Allocator) !void {
    const m = try read(gpa, with_materials, .{ .files = material_files.files(), .missing = .fail });
    defer m.deinit(gpa);
    try testing.expectEqual(1, m.nodes.len);
    try testing.expectEqual(3, m.parts.len);
    try testing.expectEqual(2, m.parts[0].mesh.triangles.len);
    try testing.expectEqual(Vec3.init(0.8, 0.1, 0), m.parts[0].color);
    const red = m.parts[0].material.?;
    try testing.expectEqual(.physical, red.shading);
    try testing.expectApproxEqAbs(0.376, red.roughness, 0.001);
    try testing.expectEqual(.clamp, red.color_texture.?.wrap_u);
    try testing.expect(red.color_texture.?.levels > 1);
    try testing.expect(red.alpha == .cutout);
    const glass = m.parts[1].material.?;
    try testing.expect(glass.alpha == .blend and glass.opacity == 0.25 and glass.shading == .matt and glass.emissive.y == 2);
    const metal = m.parts[2].material.?;
    try testing.expect(metal.metallic == 1 and metal.roughness == 0.3 and metal.normal_scale == 0.5);
    try testing.expectEqual(.linear, metal.normal_texture.?.encoding);
    // One image, used in two ways.
    try testing.expectEqual(2, m.textures.len);
    for (m.materials) |each| try each.validate();
}

test "materials and their textures" {
    try testing.checkAllAllocationFailures(testing.allocator, readMaterials, .{});
}

test "missing files are ignored unless the caller objects" {
    const m = try read(testing.allocator, with_materials, .{});
    defer m.deinit(testing.allocator);
    try testing.expectEqual(null, m.parts[0].material);
    try testing.expectError(error.FileNotFound, read(testing.allocator, with_materials, .{ .missing = .fail }));
    const only_library: Files.Memory = .{ .entries = material_files.entries[0..1] };
    try testing.expectError(error.FileNotFound, read(testing.allocator, with_materials, .{ .files = only_library.files(), .missing = .fail }));
}

test "faces that are not convex" {
    const file =
        \\v 0 0 0
        \\v 2 1 0
        \\v 0 2 0
        \\v 0.5 1 0
        \\f 4 1 2 3
        \\f 1 2 3 4
    ;
    var model = try read(testing.allocator, file, .{});
    defer model.deinit(testing.allocator);
    var sum: f32 = 0;
    const mesh = model.parts[0].mesh;
    for (mesh.triangles) |t| {
        const a = mesh.vertices[t[0]].position;
        const n = mesh.vertices[t[1]].position.sub(a).cross(mesh.vertices[t[2]].position.sub(a));
        try testing.expect(n.z > 0);
        sum += n.z / 2;
    }
    try testing.expectApproxEqAbs(3, sum, 1e-6);
}
