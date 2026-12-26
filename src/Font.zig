//! Shapes of characters, as parts of one image, with where they go in a line. `text.zig` draws
//! with them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Texture = @import("Texture.zig");
const truetype = @import("truetype.zig");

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

/// A font with its image. The font stays valid when this is moved.
pub const Loaded = struct {
    arena: std.heap.ArenaAllocator.State,
    font: Font,

    pub fn deinit(l: Loaded, gpa: Allocator) void {
        l.arena.promote(gpa).deinit();
    }
};

pub const Range = struct { first: u21, last: u21 };

pub const LoadOptions = struct {
    /// Height of the text in pixels. Texts are sharpest at this size.
    size: f32 = 24,
    /// Characters to include, in rising order. The default has ASCII, most western European
    /// letters, and the usual punctuation.
    ranges: []const Range = &.{ .{ .first = ' ', .last = '~' }, .{ .first = 0xa0, .last = 0x17f }, .{ .first = 0x2010, .last = 0x2026 }, .{ .first = 0x20ac, .last = 0x20ac } },
};

pub const LoadError = truetype.Error || error{
    /// The size is not positive, or so large that the characters do not fit into one image.
    InvalidSize,
};

/// Draws the characters of a TrueType font into an image. Those that the font lacks are left out.
pub fn fromTrueType(gpa: Allocator, bytes: []const u8, options: LoadOptions) LoadError!Loaded {
    if (!(options.size > 0 and options.size <= 1000)) return error.InvalidSize;
    const face: truetype.Face = try .init(bytes);
    const scale = options.size / face.units_per_em;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var temporary: std.heap.ArenaAllocator = .init(gpa);
    defer temporary.deinit();
    const temp = temporary.allocator();

    var glyphs: std.ArrayList(Glyph) = .empty;
    var pictures: std.ArrayList(Picture) = .empty;
    var pairs: Pairs = .{ .gpa = temp };
    const missing = [_]Range{.{ .first = std.unicode.replacement_character, .last = std.unicode.replacement_character }};
    for ([_][]const Range{ options.ranges, &missing }) |ranges| for (ranges) |range| {
        for (range.first..@as(usize, range.last) + 1) |c| {
            const character: u21 = @intCast(c);
            const index = try face.glyphIndex(character);
            // Glyph 0 stands for those that are missing.
            if (index == 0 and ranges.ptr != &missing) continue;
            const picture = try drawGlyph(temp, face, index, scale);
            try pictures.append(temp, picture);
            try glyphs.append(a, .{
                .character = character,
                .offset = .{ @floatFromInt(picture.left), @floatFromInt(picture.top) },
                .extent = .{ @floatFromInt(picture.width), @floatFromInt(picture.height) },
                .advance = try face.advance(index) * scale,
            });
            const known = try pairs.characters.getOrPut(temp, index);
            if (!known.found_existing) known.value_ptr.* = character;
        }
    };

    const texture = try a.create(Texture);
    texture.* = try pack(a, temp, glyphs.items, pictures.items);
    try face.eachPair(&pairs);
    for (pairs.found.items) |*k| k.distance *= scale;
    std.mem.sort(Kerning, pairs.found.items, {}, Pairs.lessThan);
    const kerning = try a.dupe(Kerning, pairs.found.items);
    return .{ .arena = arena.state, .font = .{
        .texture = texture,
        .glyphs = glyphs.items,
        .kerning = kerning,
        .size = options.size,
        .ascent = face.ascent * scale,
        .line_height = (face.ascent - face.descent + face.line_gap) * scale,
    } };
}

/// Collects the kerning of glyphs that are included.
const Pairs = struct {
    gpa: Allocator,
    characters: std.AutoHashMapUnmanaged(u16, u21) = .empty,
    found: std.ArrayList(Kerning) = .empty,

    pub fn add(p: *Pairs, pair: truetype.Face.Pair) Allocator.Error!void {
        const first = p.characters.get(pair.first) orelse return;
        const second = p.characters.get(pair.second) orelse return;
        try p.found.append(p.gpa, .{ .first = first, .second = second, .distance = pair.distance });
    }

    fn lessThan(_: void, a: Kerning, b: Kerning) bool {
        return if (a.first == b.first) a.second < b.second else a.first < b.first;
    }
};

/// How much of each pixel a glyph covers.
const Picture = struct {
    /// Of the top left pixel, from the pen, with down as positive.
    left: i32 = 0,
    top: i32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    coverage: []const u8 = &.{},
};

fn drawGlyph(temp: Allocator, face: truetype.Face, index: u16, scale: f32) LoadError!Picture {
    var outline: truetype.Outline = .{};
    try face.outline(temp, index, &outline);
    if (outline.points.items.len == 0) return .{};
    var min: [2]f32 = @splat(std.math.inf(f32));
    var max: [2]f32 = @splat(-std.math.inf(f32));
    for (outline.points.items) |*p| {
        p.x *= scale;
        p.y *= -scale;
        // Curves stay between their control points.
        min = .{ @min(min[0], p.x), @min(min[1], p.y) };
        max = .{ @max(max[0], p.x), @max(max[1], p.y) };
    }
    // Only a damaged font has characters many times larger than its size.
    for (min ++ max) |v| if (!(@abs(v) < Texture.max_size)) return error.InvalidFont;
    const left = @floor(min[0]);
    const top = @floor(min[1]);
    var area: Area = .{
        .width = @intFromFloat(@ceil(max[0]) - left),
        .height = @intFromFloat(@ceil(max[1]) - top),
        .cells = undefined,
    };
    if (area.width == 0 or area.height == 0) return .{};
    // A slope reaches one cell further than its pixel.
    area.cells = try temp.alloc(f32, @as(usize, area.width + 2) * area.height);
    @memset(area.cells, 0);
    var first: usize = 0;
    for (outline.ends.items) |end| {
        area.addCurve(outline.points.items[first..end], left, top);
        first = end;
    }
    const coverage = try temp.alloc(u8, @as(usize, area.width) * area.height);
    for (0..area.height) |y| {
        var sum: f32 = 0;
        for (0..area.width) |x| {
            sum += area.cells[y * (area.width + 2) + x];
            coverage[y * area.width + x] = @intFromFloat(@round(@min(1, @abs(sum)) * 255));
        }
    }
    return .{ .left = @intFromFloat(left), .top = @intFromFloat(top), .width = area.width, .height = area.height, .coverage = coverage };
}

/// Works out the exact area of pixels that lies inside closed curves. Each cell holds by how much
/// the covered area changes from the pixel to its left.
const Area = struct {
    width: u32,
    height: u32,
    cells: []f32,

    fn addCurve(area: Area, points: []const truetype.Point, left: f32, top: f32) void {
        if (points.len < 2) return;
        const n = points.len;
        const last = points[n - 1];
        // Starts at a point on the curve, which may be between two control points.
        var from: [2]f32 = if (points[0].on_curve) .{ points[0].x, points[0].y } else if (last.on_curve) .{ last.x, last.y } else .{ (points[0].x + last.x) / 2, (points[0].y + last.y) / 2 };
        from = .{ from[0] - left, from[1] - top };
        const start = from;
        var control: ?[2]f32 = null;
        for (0..n) |i| {
            const p = points[i];
            const at = [2]f32{ p.x - left, p.y - top };
            if (p.on_curve) {
                if (control) |c| area.addBend(from, c, at) else area.addLine(from, at);
                control = null;
                from = at;
            } else {
                if (control) |c| {
                    const middle = [2]f32{ (c[0] + at[0]) / 2, (c[1] + at[1]) / 2 };
                    area.addBend(from, c, middle);
                    from = middle;
                }
                control = at;
            }
        }
        if (control) |c| area.addBend(from, c, start) else area.addLine(from, start);
    }

    /// A quadratic curve, as lines short enough not to show.
    fn addBend(area: Area, a: [2]f32, b: [2]f32, c: [2]f32) void {
        const bend = @abs(a[0] - 2 * b[0] + c[0]) + @abs(a[1] - 2 * b[1] + c[1]);
        const steps = std.math.clamp(@ceil(@sqrt(bend * 4)) + 1, 1, 64);
        var from = a;
        for (1..@as(usize, @intFromFloat(steps)) + 1) |i| {
            const t = @as(f32, @floatFromInt(i)) / steps;
            const s = 1 - t;
            const to = [2]f32{ s * s * a[0] + 2 * s * t * b[0] + t * t * c[0], s * s * a[1] + 2 * s * t * b[1] + t * t * c[1] };
            area.addLine(from, to);
            from = to;
        }
    }

    fn addLine(area: Area, a: [2]f32, b: [2]f32) void {
        if (a[1] == b[1]) return;
        const direction: f32 = if (a[1] < b[1]) 1 else -1;
        const upper, const lower = if (a[1] < b[1]) .{ a, b } else .{ b, a };
        const slope = (lower[0] - upper[0]) / (lower[1] - upper[1]);
        const w: f32 = @floatFromInt(area.width);
        const first: usize = @intFromFloat(@max(0, upper[1]));
        for (first..@min(area.height, @as(usize, @intFromFloat(@ceil(@max(0, lower[1])))))) |row| {
            const y: f32 = @floatFromInt(row);
            const y0 = @max(y, upper[1]);
            const y1 = @min(y + 1, lower[1]);
            if (y1 <= y0) continue;
            // Rounding may put the ends slightly outside.
            const x0 = std.math.clamp(upper[0] + (y0 - upper[1]) * slope, 0, w);
            const x1 = std.math.clamp(upper[0] + (y1 - upper[1]) * slope, 0, w);
            area.addRow(row, @min(x0, x1), @max(x0, x1), (y1 - y0) * direction);
        }
    }

    /// Everything to the right of a line between `x0` and `x1` is covered to the height `d`.
    fn addRow(area: Area, row: usize, x0: f32, x1: f32, d: f32) void {
        const cells = area.cells[row * (area.width + 2) ..][0 .. area.width + 2];
        const first = @floor(x0);
        var i: usize = @intFromFloat(first);
        // The share of each pixel right of the line, summed over the line, is the area so far.
        var before: f32 = 0;
        var left = first;
        while (true) : (i += 1) {
            const right = left + 1;
            const from = @max(x0, left);
            const to = @min(x1, right);
            // The part of the line before this pixel covers all of it.
            const covered = if (x1 == x0) right - x0 else (from - x0 + (to - from) * (right - (from + to) / 2)) / (x1 - x0);
            cells[i] += d * (covered - before);
            before = covered;
            left = right;
            if (x1 <= right) break;
        }
        cells[i + 1] += d * (1 - before);
    }
};

/// Puts the pictures into rows of one image, the tallest first.
fn pack(gpa: Allocator, temp: Allocator, glyphs: []Glyph, pictures: []const Picture) LoadError!Texture {
    const order = try temp.alloc(u32, pictures.len);
    var pixels_needed: usize = 1;
    var widest: u32 = 1;
    for (order, pictures, 0..) |*o, p, i| {
        o.* = @intCast(i);
        pixels_needed += @as(usize, p.width + 1) * (p.height + 1);
        widest = @max(widest, p.width);
    }
    const taller = struct {
        fn taller(all: []const Picture, a: u32, b: u32) bool {
            return all[a].height > all[b].height;
        }
    }.taller;
    std.mem.sort(u32, order, pictures, taller);
    const side: u32 = @intFromFloat(@ceil(@sqrt(@as(f64, @floatFromInt(pixels_needed)))));
    const width = @max(widest, side) + 1;
    var x: u32 = 0;
    var y: u32 = 0;
    var row_height: u32 = 0;
    for (order) |i| {
        const p = pictures[i];
        // One pixel between pictures keeps them from bleeding into each other.
        if (x + p.width + 1 > width) {
            x = 0;
            y += row_height + 1;
            row_height = 0;
        }
        if (width > Texture.max_size or y + p.height > Texture.max_size) return error.InvalidSize;
        glyphs[i].min = .{ @intCast(x), @intCast(y) };
        glyphs[i].max = .{ @intCast(x + p.width), @intCast(y + p.height) };
        x += p.width + 1;
        row_height = @max(row_height, p.height);
    }
    const height = @max(1, y + row_height);
    const image = try gpa.alloc([4]u8, @as(usize, width) * height);
    @memset(image, .{ 255, 255, 255, 0 });
    for (glyphs, pictures) |g, p| for (0..p.height) |row| for (0..p.width) |column| {
        image[(g.min[1] + row) * width + g.min[0] + column][3] = p.coverage[row * p.width + column];
    };
    return .{ .width = width, .height = height, .pixels = image, .wrap_u = .clamp, .wrap_v = .clamp };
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

fn loadTestFont(gpa: Allocator) !void {
    const loaded = try fromTrueType(gpa, truetype.test_font.bytes, .{ .size = 20 });
    defer loaded.deinit(gpa);
    const f = loaded.font;
    try f.texture.validate();
    // The space, like everything else, is missing.
    try testing.expectEqual(3, f.glyphs.len);
    try testing.expectApproxEqAbs(16, f.ascent, 1e-4);
    try testing.expectApproxEqAbs(21.8, f.line_height, 1e-4);
    try testing.expectApproxEqAbs(-1, f.kern('A', 'o'), 1e-5);
    const box = f.glyph('?');
    try testing.expectEqual([2]f32{ 0, -14 }, box.offset);
    try testing.expectEqual([2]f32{ 10, 14 }, box.extent);
    try testing.expectApproxEqAbs(10, box.advance, 1e-5);
    try testing.expectEqual(255, f.texture.pixels[@as(usize, box.min[1] + 13) * f.texture.width + box.min[0] + 9][3]);
    // Four parabolas cover 5/6 of the square. Seven lines for each lose 0.44 of that.
    const o = f.glyph('o');
    var covered: f32 = 0;
    for (o.min[1]..o.max[1]) |y| for (o.min[0]..o.max[0]) |x| {
        covered += @as(f32, @floatFromInt(f.texture.pixels[y * f.texture.width + x][3])) / 255;
    };
    try testing.expectApproxEqAbs(8.0 * 8.0 * 5.0 / 6.0 - 0.44, covered, 0.05);
}

test "characters from a TrueType font" {
    try testing.checkAllAllocationFailures(testing.allocator, loadTestFont, .{});
    try testing.expectError(error.InvalidSize, fromTrueType(testing.allocator, truetype.test_font.bytes, .{ .size = 0 }));
}

test "slopes cover the exact area" {
    var cells: [6 * 3]f32 = @splat(0);
    const area: Area = .{ .width = 4, .height = 3, .cells = &cells };
    const corners = [_]truetype.Point{ .{ .x = 0.5, .y = 0.2, .on_curve = true }, .{ .x = 3.7, .y = 1.1, .on_curve = true }, .{ .x = 1.3, .y = 2.9, .on_curve = true } };
    area.addCurve(&corners, 0, 0);
    var total: f32 = 0;
    for (0..3) |y| {
        var sum: f32 = 0;
        for (cells[y * 6 ..][0..6]) |c| {
            sum += c;
            try testing.expect(@abs(sum) < 1 + 1e-5);
            total += sum;
        }
        try testing.expectApproxEqAbs(0, sum, 1e-5);
    }
    try testing.expectApproxEqAbs(@abs((3.2 * 2.7 - 0.8 * 0.9) / 2.0), @abs(total), 1e-4);
}
