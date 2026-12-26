//! Places the characters of texts, as rectangles over the picture or as meshes in the scene.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Font = @import("Font.zig");
const scene = @import("scene.zig");
const Rect = scene.Rect;
const Vertex = scene.Vertex;
const Mesh = scene.Mesh;

pub const Alignment = enum { left, center, right };

pub const Options = struct {
    font: *const Font = &Font.built_in,
    /// Height of the text in pixels, or in scene units for meshes.
    size: f32 = 20,
    /// Longer lines are broken at spaces, or inside words that are too long.
    max_width: ?f32 = null,
    /// To the left, middle or right of `max_width` if it is set, and else of the position.
    alignment: Alignment = .left,
    /// Multiplies the distance between lines.
    line_spacing: f32 = 1,

    fn scale(o: Options) f32 {
        return o.size / o.font.size;
    }
};

/// Characters of invalid UTF-8 become U+FFFD.
const Characters = struct {
    text: []const u8,
    index: usize = 0,

    fn next(c: *Characters) ?u21 {
        if (c.index == c.text.len) return null;
        const rest = c.text[c.index..];
        const len = std.unicode.utf8ByteSequenceLength(rest[0]) catch rest.len + 1;
        if (len <= rest.len) if (std.unicode.utf8Decode(rest[0..len])) |character| {
            c.index += len;
            return character;
        } else |_| {};
        c.index += 1;
        return std.unicode.replacement_character;
    }
};

/// A line without its line break, and its width.
pub const Line = struct { text: []const u8, width: f32 };

/// Splits text into lines at `\n` and where it gets too wide.
pub const Lines = struct {
    options: Options,
    /// Null after the last line.
    rest: ?[]const u8,

    pub fn init(text: []const u8, options: Options) Lines {
        return .{ .options = options, .rest = text };
    }

    pub fn next(l: *Lines) ?Line {
        const text = l.rest orelse return null;
        const scale = l.options.scale();
        const limit = (l.options.max_width orelse std.math.inf(f32)) / scale;
        const font = l.options.font;
        var characters: Characters = .{ .text = text };
        var width: f32 = 0;
        var previous: ?u21 = null;
        // The last space seen, and the width before it.
        var space: ?struct { index: usize, width: f32 } = null;
        while (true) {
            const at = characters.index;
            const c = characters.next() orelse {
                l.rest = null;
                return .{ .text = text, .width = width * scale };
            };
            if (c == '\n') {
                l.rest = text[characters.index..];
                return .{ .text = text[0..at], .width = width * scale };
            }
            const wider = width + font.glyph(c).advance + if (previous) |p| font.kern(p, c) else 0;
            if (c == ' ') {
                space = .{ .index = at, .width = width };
            } else if (wider > limit and at > 0) {
                if (space) |s| {
                    l.rest = text[s.index + 1 ..];
                    return .{ .text = text[0..s.index], .width = s.width * scale };
                }
                l.rest = text[at..];
                return .{ .text = text[0..at], .width = width * scale };
            }
            width = wider;
            previous = c;
        }
    }
};

/// Width and height of a text.
pub fn measure(text: []const u8, options: Options) [2]f32 {
    var lines: Lines = .init(text, options);
    var out: [2]f32 = .{ 0, 0 };
    while (lines.next()) |line| {
        out[0] = @max(out[0], line.width);
        out[1] += options.font.line_height * options.line_spacing * options.scale();
    }
    return out;
}

/// Goes through the characters that leave a mark, with their place from the top left of the text.
const Placer = struct {
    options: Options,
    lines: Lines,
    characters: Characters = .{ .text = "" },
    pen: [2]f32,
    previous: ?u21 = null,

    fn init(text: []const u8, options: Options) Placer {
        const first = (options.font.ascent - options.font.line_height * options.line_spacing) * options.scale();
        return .{ .options = options, .lines = .init(text, options), .pen = .{ 0, first } };
    }

    fn next(p: *Placer) ?struct { glyph: Font.Glyph, position: [2]f32 } {
        const font = p.options.font;
        const scale = p.options.scale();
        while (true) {
            const c = p.characters.next() orelse {
                const line = p.lines.next() orelse return null;
                p.characters = .{ .text = line.text };
                const room = (p.options.max_width orelse 0) - line.width;
                p.pen[0] = switch (p.options.alignment) {
                    .left => 0,
                    .center => room / 2,
                    .right => room,
                };
                p.pen[1] += font.line_height * p.options.line_spacing * scale;
                p.previous = null;
                continue;
            };
            if (p.previous) |before| p.pen[0] += font.kern(before, c) * scale;
            p.previous = c;
            const g = font.glyph(c);
            const position = p.pen;
            p.pen[0] += g.advance * scale;
            if (g.max[0] > g.min[0] and c != ' ') return .{ .glyph = g, .position = .{ position[0] + g.offset[0] * scale, position[1] + g.offset[1] * scale } };
        }
    }

    fn uv(p: Placer, corner: [2]u16) [2]f32 {
        const t = p.options.font.texture;
        return .{
            @as(f32, @floatFromInt(corner[0])) / @as(f32, @floatFromInt(t.width)),
            @as(f32, @floatFromInt(corner[1])) / @as(f32, @floatFromInt(t.height)),
        };
    }
};

/// Appends a text to draw with `Scene.overlay`. `position` is the top left in pixels, unless aligned
/// otherwise. Every character starts at a whole pixel, which keeps it sharp.
pub fn draw(gpa: Allocator, out: *std.ArrayList(Rect), text: []const u8, position: [2]f32, color: [4]f32, clip: [4]f32, options: Options) Allocator.Error!void {
    var placer: Placer = .init(text, options);
    while (placer.next()) |item| {
        const min = [2]f32{ @round(position[0] + item.position[0]), @round(position[1] + item.position[1]) };
        const scale = options.scale();
        try out.append(gpa, .{
            .min = min,
            .max = .{ min[0] + item.glyph.extent[0] * scale, min[1] + item.glyph.extent[1] * scale },
            .uv_min = placer.uv(item.glyph.min),
            .uv_max = placer.uv(item.glyph.max),
            .color = color,
            .clip = clip,
            .texture = options.font.texture,
        });
    }
}

/// A text as a flat mesh that faces +Z, with its top left at the origin unless aligned otherwise.
/// Give it a material with the font's texture as `color_texture`, and `alpha` as `.blend`.
pub fn mesh(gpa: Allocator, text: []const u8, options: Options) Allocator.Error!Mesh {
    var vertices: std.ArrayList(Vertex) = .empty;
    defer vertices.deinit(gpa);
    var triangles: std.ArrayList([3]u32) = .empty;
    defer triangles.deinit(gpa);
    var placer: Placer = .init(text, options);
    while (placer.next()) |item| {
        const scale = options.scale();
        const x0, const y0 = item.position;
        const x1 = x0 + item.glyph.extent[0] * scale;
        const y1 = y0 + item.glyph.extent[1] * scale;
        const uv0 = placer.uv(item.glyph.min);
        const uv1 = placer.uv(item.glyph.max);
        const first: u32 = @intCast(vertices.items.len);
        for ([4][4]f32{ .{ x0, y1, uv0[0], uv1[1] }, .{ x1, y1, uv1[0], uv1[1] }, .{ x1, y0, uv1[0], uv0[1] }, .{ x0, y0, uv0[0], uv0[1] } }) |c| {
            try vertices.append(gpa, .{ .position = .init(c[0], -c[1], 0), .normal = .init(0, 0, 1), .uv = .{ c[2], c[3] } });
        }
        try triangles.appendSlice(gpa, &.{ .{ first, first + 1, first + 2 }, .{ first, first + 2, first + 3 } });
    }
    const owned = try vertices.toOwnedSlice(gpa);
    errdefer gpa.free(owned);
    return .{ .vertices = owned, .triangles = try triangles.toOwnedSlice(gpa) };
}

const testing = std.testing;

fn expectLines(expected: []const []const u8, text: []const u8, max_width: ?f32) !void {
    var lines: Lines = .init(text, .{ .size = 10, .max_width = max_width });
    for (expected) |e| try testing.expectEqualStrings(e, lines.next().?.text);
    try testing.expectEqual(null, lines.next());
}

test "lines break where they should" {
    try expectLines(&.{""}, "", null);
    try expectLines(&.{ "one", "", "two" }, "one\n\ntwo", null);
    // Each of these letters is 6 wide.
    try expectLines(&.{ "aa aa", "aa" }, "aa aa aa", 28);
    try expectLines(&.{ "aaaa", "aaaa", "a" }, "aaaaaaaaa", 24);
    try expectLines(&.{ "a", "b", "é" }, "abé", 1);
}

test "size and alignment" {
    try testing.expectEqual([2]f32{ 48, 44 }, measure("aaaa\na", .{ .size = 20 }));
    var out: std.ArrayList(Rect) = .empty;
    defer out.deinit(testing.allocator);
    try draw(testing.allocator, &out, "a a\na", .{ 100, 50 }, @splat(1), Rect.everywhere, .{ .size = 20, .max_width = 100, .alignment = .right });
    try testing.expectEqual(3, out.items.len);
    try testing.expectEqual([2]f32{ 188, 52 + 22 }, out.items[2].min);
    try testing.expectEqual([2]f32{ 198, 52 + 22 + 18 }, out.items[2].max);
}

test "broken text is shown as such" {
    var characters: Characters = .{ .text = "a\xffé\xc3" };
    for ([_]?u21{ 'a', 0xfffd, 'é', 0xfffd, null }) |c| try testing.expectEqual(c, characters.next());
}

fn makeMesh(gpa: Allocator) !void {
    const m = try mesh(gpa, "Hi", .{ .size = 1 });
    defer m.deinit(gpa);
    try m.validate();
    try testing.expectEqual(4, m.triangles.len);
    // The feet of the H are 0.8 below the top, and it is counter-clockwise from the front.
    try testing.expectApproxEqAbs(-1, m.vertices[0].position.y, 1e-6);
    const t = m.triangles[0];
    const a, const b, const c = .{ m.vertices[t[0]].position, m.vertices[t[1]].position, m.vertices[t[2]].position };
    try testing.expect(b.sub(a).cross(c.sub(a)).z > 0);
}

test "text as a mesh" {
    try testing.checkAllAllocationFailures(testing.allocator, makeMesh, .{});
}
