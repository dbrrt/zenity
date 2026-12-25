//! Reads the material libraries of OBJ files.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Vec3 = @import("math.zig").Vec3;
const Material = @import("scene.zig").Material;
const Texture = @import("Texture.zig");
const Model = @import("Model.zig");
const TextureCache = @import("TextureCache.zig");

pub const Named = struct { name: []const u8, material: Material, color: Vec3 };

/// Appends to `out`. Names borrow `bytes`.
pub fn read(temp: Allocator, bytes: []const u8, textures: *TextureCache, out: *std.ArrayList(Named)) TextureCache.Error!void {
    var current: ?Entry = null;
    var lines = std.mem.tokenizeAny(u8, bytes, "\r\n");
    while (lines.next()) |whole| {
        const line = whole[0 .. std.mem.indexOfScalar(u8, whole, '#') orelse whole.len];
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const kind = std.meta.stringToEnum(Statement, words.next() orelse continue) orelse continue;
        if (kind == .newmtl) {
            if (current) |e| try out.append(temp, try e.finish(textures));
            current = .{ .name = std.mem.trim(u8, words.rest(), " \t") };
            continue;
        }
        const e = if (current) |*e| e else return error.InvalidModel;
        switch (kind) {
            .newmtl => unreachable,
            .Kd => e.color = try readColor(&words),
            .Ks => e.specular = try readColor(&words),
            .Ke => e.emissive = try readColor(&words),
            .Ns => e.shininess = try readNumber(&words),
            .d => e.opacity = try readNumber(&words),
            .Tr => e.opacity = 1 - try readNumber(&words),
            .Pm => e.metallic = try readNumber(&words),
            .Pr => e.roughness = try readNumber(&words),
            .illum => e.unlit = try readNumber(&words) == 0,
            .map_Kd => e.color_map = .parse(&words),
            .map_Ke => e.emissive_map = .parse(&words),
            .map_d => e.opacity_map = .parse(&words),
            .norm => e.normal_map = .parse(&words),
        }
    }
    if (current) |e| try out.append(temp, try e.finish(textures));
}

const Statement = enum { newmtl, Kd, Ks, Ke, Ns, d, Tr, Pm, Pr, illum, map_Kd, map_Ke, map_d, norm };

const Entry = struct {
    name: []const u8,
    color: Vec3 = .one,
    specular: Vec3 = .zero,
    emissive: Vec3 = .zero,
    shininess: ?f32 = null,
    opacity: f32 = 1,
    metallic: ?f32 = null,
    roughness: ?f32 = null,
    unlit: bool = false,
    color_map: ?Map = null,
    emissive_map: ?Map = null,
    opacity_map: ?Map = null,
    normal_map: ?Map = null,

    fn finish(e: Entry, textures: *TextureCache) TextureCache.Error!Named {
        var m: Material = .{
            .emissive = e.emissive,
            .opacity = std.math.clamp(e.opacity, 0, 1),
            .metallic = std.math.clamp(e.metallic orelse 0, 0, 1),
        };
        // How wide a Blinn-Phong highlight is, in terms of the microfacet model.
        const from_shininess = std.math.pow(f32, 2 / (@max(0, e.shininess orelse 0) + 2), 0.25);
        m.roughness = std.math.clamp(e.roughness orelse from_shininess, 0, 1);
        if (e.unlit) {
            m.shading = .unlit;
        } else if (e.metallic != null or e.roughness != null or (e.shininess != null and e.specular.maxAbs() > 0)) {
            m.shading = .physical;
        }
        if (e.color_map) |map| m.color_texture = try map.load(textures, .srgb);
        if (e.emissive_map) |map| {
            m.emissive_texture = try map.load(textures, .srgb);
            if (e.emissive.maxAbs() == 0) m.emissive = .one;
        }
        if (e.normal_map) |map| {
            m.normal_texture = try map.load(textures, .linear);
            m.normal_scale = map.strength;
        }
        if (m.opacity < 1) m.alpha = .blend;
        // Only an opacity that is kept in the colour's own image can be used.
        if (e.opacity_map) |map| if (e.color_map) |color| {
            if (std.mem.eql(u8, map.name, color.name) and m.alpha == .solid) m.alpha = .{ .cutout = 0.5 };
        };
        return .{ .name = e.name, .material = m, .color = e.color };
    }
};

/// A texture with its options.
const Map = struct {
    name: []const u8,
    strength: f32 = 1,
    clamp: bool = false,

    fn parse(words: *std.mem.TokenIterator(u8, .any)) Map {
        var map: Map = .{ .name = "" };
        while (words.peek()) |word| {
            if (word[0] != '-') break;
            _ = words.next();
            if (std.mem.eql(u8, word, "-bm")) {
                map.strength = readNumber(words) catch 1;
            } else if (std.mem.eql(u8, word, "-clamp")) {
                map.clamp = std.mem.eql(u8, words.next() orelse "", "on");
            } else {
                const vector = std.mem.eql(u8, word, "-o") or std.mem.eql(u8, word, "-s") or std.mem.eql(u8, word, "-t");
                const count: usize = if (vector) 3 else if (std.mem.eql(u8, word, "-mm")) 2 else 1;
                for (0..count) |i| {
                    // Later numbers of a vector may be left out.
                    if (vector and i > 0) _ = std.fmt.parseFloat(f32, words.peek() orelse break) catch break;
                    _ = words.next();
                }
            }
        }
        // Names may contain spaces.
        map.name = std.mem.trim(u8, words.rest(), " \t");
        return map;
    }

    fn load(map: Map, textures: *TextureCache, encoding: Texture.Encoding) TextureCache.Error!?*const Texture {
        const wrap: Texture.Wrap = if (map.clamp) .clamp else .repeat;
        return textures.file(map.name, .{ .encoding = encoding, .wrap_u = wrap, .wrap_v = wrap });
    }
};

fn readNumber(words: *std.mem.TokenIterator(u8, .any)) Model.ReadError!f32 {
    const v = std.fmt.parseFloat(f32, words.next() orelse return error.InvalidModel) catch return error.InvalidModel;
    return if (std.math.isFinite(v)) v else error.InvalidModel;
}

/// One number stands for a grey.
fn readColor(words: *std.mem.TokenIterator(u8, .any)) Model.ReadError!Vec3 {
    const r = @max(0, try readNumber(words));
    if (words.peek() == null) return .splat(r);
    return .init(r, @max(0, try readNumber(words)), @max(0, try readNumber(words)));
}
