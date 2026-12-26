//! Reads models of any known kind, told by the end of their names.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Files = @import("Files.zig");
const Model = @import("Model.zig");
const Mesh = @import("scene.zig").Mesh;
const TextureCache = @import("TextureCache.zig");
const mesh_tools = @import("mesh_tools.zig");

pub const Kind = enum { gltf, glb, obj, stl, ply };

pub fn kindOf(name: []const u8) ?Kind {
    const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return null;
    var lower: [4]u8 = undefined;
    if (name.len - dot - 1 > lower.len) return null;
    return std.meta.stringToEnum(Kind, std.ascii.lowerString(&lower, name[dot + 1 ..]));
}

/// The caller owns the result. What the model refers to is looked for next to it. Fails with
/// `UnsupportedModel` if the name does not tell the kind.
pub fn model(gpa: Allocator, files: Files, name: []const u8) TextureCache.Error!Model {
    const kind = kindOf(name) orelse return error.UnsupportedModel;
    const bytes = try files.read(gpa, name);
    defer gpa.free(bytes);
    const beside: Beside = .{ .files = files, .directory = std.fs.path.dirnamePosix(name) orelse "" };
    return switch (kind) {
        .gltf, .glb => @import("gltf.zig").read(gpa, bytes, .{ .files = beside.all() }),
        .obj => @import("obj.zig").read(gpa, bytes, .{ .files = beside.all() }),
        .stl, .ply => {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            errdefer arena.deinit();
            const a = arena.allocator();
            const meshes = try a.alloc(Mesh, 1);
            if (kind == .ply) {
                meshes[0] = try @import("ply.zig").read(a, bytes);
            } else {
                // These files repeat the corners of each triangle, and say nothing about what is
                // meant to be round.
                const loose = try @import("stl.zig").read(gpa, bytes);
                defer loose.deinit(gpa);
                // Corners can be a little apart from rounding.
                const joined = try mesh_tools.weld(gpa, loose, .{ .distance = @max(1e-30, loose.bounds().radius * 1e-6), .positions_only = true });
                defer joined.deinit(gpa);
                meshes[0] = try mesh_tools.creaseNormals(a, joined, 0.6);
            }
            const nodes = try a.dupe(Model.Node, &.{.{ .name = try a.dupe(u8, std.fs.path.basenamePosix(name)) }});
            const parts = try a.dupe(Model.Part, &.{.{ .node = 0, .mesh = &meshes[0] }});
            return .{ .arena = arena.state, .meshes = meshes, .nodes = nodes, .parts = parts };
        },
    };
}

/// The files in one of the directories of others.
const Beside = struct {
    files: Files,
    directory: []const u8,

    fn all(b: *const Beside) Files {
        return .{ .context = b, .readFn = readFile };
    }

    fn readFile(context: *const anyopaque, gpa: Allocator, name: []const u8) Files.Error![]u8 {
        const b: *const Beside = @ptrCast(@alignCast(context));
        if (b.directory.len == 0) return b.files.readFn(b.files.context, gpa, name);
        const path = try std.mem.concat(gpa, u8, &.{ b.directory, "/", name });
        defer gpa.free(path);
        return b.files.readFn(b.files.context, gpa, path);
    }
};

const testing = std.testing;

test "kinds, and files next to the model" {
    try testing.expectEqual(.gltf, kindOf("a/b.c.GLTF").?);
    for ([_][]const u8{ "", "obj", "a.", "a.objx", "a.png" }) |name| try testing.expectEqual(null, kindOf(name));
    const gpa = testing.allocator;
    const memory: Files.Memory = .{ .entries = &.{
        .{ .name = "models/a.obj", .bytes = "mtllib a.mtl\nv 0 0 0\nv 1 0 0\nv 0 1 0\nusemtl red\nf 1 2 3\n" },
        .{ .name = "models/a.mtl", .bytes = "newmtl red\nKd 1 0 0\n" },
        .{ .name = "b.stl", .bytes = "solid\nfacet normal 0 0 1\nouter loop\nvertex 0 0 0\nvertex 1 0 0\nvertex 0 1 0\nendloop\nendfacet\nendsolid\n" },
    } };
    const a = try model(gpa, memory.files(), "models/a.obj");
    defer a.deinit(gpa);
    try testing.expect(a.parts.len == 1 and a.parts[0].material != null);
    const b = try model(gpa, memory.files(), "b.stl");
    defer b.deinit(gpa);
    try testing.expectEqual(3, b.parts[0].mesh.vertices.len);
    try testing.expectError(error.FileNotFound, model(gpa, memory.files(), "a.obj"));
}
