//! Shapes of characters, as parts of one image, with where they go in a line. `text.zig` draws
//! with them.

const std = @import("std");
const Texture = @import("Texture.zig");

const Font = @This();

/// White, with the shapes in the alpha channel. In a browser, add it to the renderer.
texture: *const Texture,
/// Sorted by character.
glyphs: []const Glyph,
/// Pairs of characters that go closer together or further apart. Sorted by the first, then by the
/// second.
kerning: []const Kerning = &.{},
/// The text size that all measures below are for, in pixels.
size: f32,
/// From the top of a line to the line that characters stand on.
ascent: f32,
/// From one line to the next.
line_height: f32,

pub const Glyph = struct {
    character: u21,
    /// Part of the image, in pixels.
    min: [2]u16 = .{ 0, 0 },
    max: [2]u16 = .{ 0, 0 },
    /// Where the top left of that part goes, from the pen. Down is positive, and the pen is on the
    /// line that characters stand on.
    offset: [2]f32 = .{ 0, 0 },
    /// Size on screen.
    extent: [2]f32 = .{ 0, 0 },
    /// How far the pen moves on.
    advance: f32,
};

pub const Kerning = struct { first: u21, second: u21, distance: f32 };

/// The shape of a character, or that of the character U+FFFD if the font has none, or a blank.
pub fn glyph(f: Font, character: u21) Glyph {
    const i = f.indexOf(character) orelse f.indexOf(std.unicode.replacement_character) orelse
        return .{ .character = character, .advance = f.size / 2 };
    return f.glyphs[i];
}

fn indexOf(f: Font, character: u21) ?usize {
    const order = struct {
        fn order(c: u21, g: Glyph) std.math.Order {
            return std.math.order(c, g.character);
        }
    }.order;
    return std.sort.binarySearch(Glyph, f.glyphs, character, order);
}

/// How much further the pen moves between two characters.
pub fn kern(f: Font, first: u21, second: u21) f32 {
    const order = struct {
        fn order(pair: [2]u21, k: Kerning) std.math.Order {
            return std.math.order(pair[0], k.first).differ() orelse std.math.order(pair[1], k.second);
        }
    }.order;
    const i = std.sort.binarySearch(Kerning, f.kerning, [2]u21{ first, second }, order) orelse return 0;
    return f.kerning[i].distance;
}

/// A small font that is part of the program, with the characters of ASCII. Sharpest at sizes that
/// are multiples of 10.
pub const built_in: Font = .{
    .texture = &built_in_texture,
    .glyphs = &built_in_glyphs,
    .size = 10,
    .ascent = 8,
    .line_height = 11,
};

const cell = [2]usize{ 6, 9 };
const columns = 16;
const rows = 6;

/// Sixteen characters in a row, starting with the space. The last one stands for those missing.
const art =
    \\...   #     #.#   .#.#. ..#.. ##..# .##.. #     ..#   #..   ..... ..... ..    ....  .     ....#
    \\...   #     #.#   .#.#. .#### ##..# #..#. #     .#.   .#.   ..#.. ..#.. ..    ....  .     ....#
    \\...   #     ...   ##### #.#.. ...#. #.#.. .     #..   ..#   #.#.# ..#.. ..    ....  .     ...#.
    \\...   #     ...   .#.#. .###. ..#.. .#... .     #..   ..#   .###. ##### ..    ####  .     ..#..
    \\...   #     ...   ##### ..#.# .#... #.#.# .     #..   ..#   #.#.# ..#.. ..    ....  .     .#...
    \\...   .     ...   .#.#. ####. #..## #..#. .     .#.   .#.   ..#.. ..#.. .#    ....  .     #....
    \\...   #     ...   .#.#. ..#.. #..## .##.# .     ..#   #..   ..... ..... .#    ....  #     #....
    \\...   .     ...   ..... ..... ..... ..... .     ...   ...   ..... ..... #.    ....  .     .....
    \\...   .     ...   ..... ..... ..... ..... .     ...   ...   ..... ..... ..    ....  .     .....
    \\.###. .#.   .###. ##### ...#. ##### ..##. ##### .###. .###. .     ..    ...#  ....  #...  .###.
    \\#...# ##.   #...# ...#. ..##. #.... .#... ....# #...# #...# .     ..    ..#.  ....  .#..  #...#
    \\#..## .#.   ....# ..#.. .#.#. ####. #.... ...#. #...# #...# #     .#    .#..  ####  ..#.  ....#
    \\#.#.# .#.   ...#. ...#. #..#. ....# ####. ..#.. .###. .#### .     ..    #...  ....  ...#  ...#.
    \\##..# .#.   ..#.. ....# ##### ....# #...# .#... #...# ....# .     ..    .#..  ####  ..#.  ..#..
    \\#...# .#.   .#... #...# ...#. #...# #...# .#... #...# ...#. #     .#    ..#.  ....  .#..  .....
    \\.###. ###   ##### .###. ...#. .###. .###. .#... .###. .##.. .     .#    ...#  ....  #...  ..#..
    \\..... ...   ..... ..... ..... ..... ..... ..... ..... ..... .     #.    ....  ....  ....  .....
    \\..... ...   ..... ..... ..... ..... ..... ..... ..... ..... .     ..    ....  ....  ....  .....
    \\.###. .###. ####. .###. ####. ##### ##### .###. #...# ###   ....# #...# #.... #...# #...# .###.
    \\#...# #...# #...# #...# #...# #.... #.... #...# #...# .#.   ....# #..#. #.... ##.## #...# #...#
    \\#.### #...# #...# #.... #...# #.... #.... #.... #...# .#.   ....# #.#.. #.... #.#.# ##..# #...#
    \\#.#.# ##### ####. #.... #...# ####. ####. #.### ##### .#.   ....# ##... #.... #.#.# #.#.# #...#
    \\#.### #...# #...# #.... #...# #.... #.... #...# #...# .#.   ....# #.#.. #.... #...# #..## #...#
    \\#.... #...# #...# #...# #...# #.... #.... #...# #...# .#.   #...# #..#. #.... #...# #...# #...#
    \\.###. #...# ####. .###. ####. ##### #.... .#### #...# ###   .###. #...# ##### #...# #...# .###.
    \\..... ..... ..... ..... ..... ..... ..... ..... ..... ...   ..... ..... ..... ..... ..... .....
    \\..... ..... ..... ..... ..... ..... ..... ..... ..... ...   ..... ..... ..... ..... ..... .....
    \\####. .###. ####. .#### ##### #...# #...# #...# #...# #...# ##### ###   #.... ###   ..#.. .....
    \\#...# #...# #...# #.... ..#.. #...# #...# #...# #...# #...# ....# #..   #.... ..#   .#.#. .....
    \\#...# #...# #...# #.... ..#.. #...# #...# #...# .#.#. .#.#. ...#. #..   .#... ..#   #...# .....
    \\####. #...# ####. .###. ..#.. #...# #...# #.#.# ..#.. ..#.. ..#.. #..   ..#.. ..#   ..... .....
    \\#.... #.#.# #.#.. ....# ..#.. #...# #...# #.#.# .#.#. ..#.. .#... #..   ...#. ..#   ..... .....
    \\#.... #..#. #..#. ....# ..#.. #...# .#.#. ##.## #...# ..#.. #.... #..   ....# ..#   ..... .....
    \\#.... .##.# #...# ####. ..#.. .###. ..#.. #...# #...# ..#.. ##### ###   ....# ###   ..... .....
    \\..... ..... ..... ..... ..... ..... ..... ..... ..... ..... ..... ...   ..... ...   ..... #####
    \\..... ..... ..... ..... ..... ..... ..... ..... ..... ..... ..... ...   ..... ...   ..... .....
    \\#.    ..... #.... ..... ....# ..... ..##  ..... #.... #     ..#   #...  #.    ..... ..... .....
    \\.#    ..... #.... ..... ....# ..... .#..  ..... #.... .     ...   #...  #.    ..... ..... .....
    \\..    .###. #.##. .###. .##.# .###. ####  .#### #.##. #     ..#   #..#  #.    ##.#. #.##. .###.
    \\..    ....# ##..# #...# #..## #...# .#..  #...# ##..# #     ..#   #.#.  #.    #.#.# ##..# #...#
    \\..    .#### #...# #.... #...# ##### .#..  #...# #...# #     ..#   ##..  #.    #.#.# #...# #...#
    \\..    #...# #...# #...# #...# #.... .#..  #...# #...# #     ..#   #.#.  #.    #.#.# #...# #...#
    \\..    .#### ####. .###. .#### .###. .#..  .#### #...# #     ..#   #..#  .#    #...# #...# .###.
    \\..    ..... ..... ..... ..... ..... ....  ....# ..... .     #.#   ....  ..    ..... ..... .....
    \\..    ..... ..... ..... ..... ..... ....  .###. ..... .     .#.   ....  ..    ..... ..... .....
    \\..... ..... ....  ..... .#..  ..... ..... ..... ..... ..... ..... ..#   #     #..   ..... #####
    \\..... ..... ....  ..... .#..  ..... ..... ..... ..... ..... ..... .#.   #     .#.   ..... #...#
    \\####. .#### #.##  .#### ####  #...# #...# #...# #...# #...# ##### .#.   #     .#.   .#..# #...#
    \\#...# #...# ##..  #.... .#..  #...# #...# #...# .#.#. #...# ...#. #..   #     ..#   #.#.# #...#
    \\#...# #...# #...  .###. .#..  #...# #...# #.#.# ..#.. #...# ..#.. .#.   #     .#.   #..#. #...#
    \\#...# #...# #...  ....# .#..  #..## .#.#. #.#.# .#.#. #...# .#... .#.   #     .#.   ..... #...#
    \\####. .#### #...  ####. ..##  .##.# ..#.. .#.#. #...# .#### ##### ..#   #     #..   ..... #####
    \\#.... ....# ....  ..... ....  ..... ..... ..... ..... ....# ..... ...   .     ...   ..... .....
    \\#.... ....# ....  ..... ....  ..... ..... ..... ..... .###. ..... ...   .     ...   ..... .....
;

const art_pixels: [rows * cell[1]][columns * cell[0]]u8 = blk: {
    @setEvalBranchQuota(200_000);
    var out: [rows * cell[1]][columns * cell[0]]u8 = @splat(@splat(' '));
    var lines = std.mem.splitScalar(u8, art, '\n');
    for (&out) |*row| {
        const line = lines.next().?;
        @memcpy(row[0..line.len], line);
    }
    break :blk out;
};

const built_in_glyphs: [columns * rows]Glyph = blk: {
    @setEvalBranchQuota(200_000);
    var out: [columns * rows]Glyph = undefined;
    for (&out, 0..) |*g, i| {
        const x = i % columns * cell[0];
        const y = i / columns * cell[1];
        // Drawn dots and hashes, unlike spaces, belong to the character.
        var width = 0;
        for (0..cell[1]) |r| {
            for (0..cell[0]) |c| if (art_pixels[y + r][x + c] != ' ') {
                width = @max(width, c + 1);
            };
        }
        g.* = .{
            .character = if (i == out.len - 1) std.unicode.replacement_character else ' ' + i,
            .min = .{ x, y },
            .max = .{ x + width, y + cell[1] },
            .offset = .{ 0, -7 },
            .extent = .{ width, cell[1] },
            .advance = width + 1,
        };
    }
    break :blk out;
};

const built_in_texture: Texture = .{
    .width = columns * cell[0],
    .height = rows * cell[1],
    .pixels = &pixels,
    .filter = .nearest,
    .wrap_u = .clamp,
    .wrap_v = .clamp,
};

const pixels: [columns * cell[0] * rows * cell[1]][4]u8 = blk: {
    @setEvalBranchQuota(200_000);
    var out: [columns * cell[0] * rows * cell[1]][4]u8 = undefined;
    for (art_pixels, 0..) |row, y| for (row, 0..) |c, x| {
        out[y * row.len + x] = .{ 255, 255, 255, if (c == '#') 255 else 0 };
    };
    break :blk out;
};

const testing = std.testing;

test "the built-in font has all of ASCII" {
    try built_in.texture.validate();
    for (' '..127) |c| try testing.expectEqual(c, built_in.glyph(@intCast(c)).character);
    try testing.expectEqual(2, built_in.glyph('i').advance);
    try testing.expectEqual(6, built_in.glyph('M').advance);
    try testing.expectEqual(std.unicode.replacement_character, built_in.glyph('é').character);
}

test "kerning" {
    var f = built_in;
    f.kerning = &.{ .{ .first = 'A', .second = 'V', .distance = -2 }, .{ .first = 'A', .second = 'W', .distance = -1 }, .{ .first = 'T', .second = 'o', .distance = -3 } };
    try testing.expectEqual(-1, f.kern('A', 'W'));
    try testing.expectEqual(-3, f.kern('T', 'o'));
    try testing.expectEqual(0, f.kern('o', 'T'));
}
