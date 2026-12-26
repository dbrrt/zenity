//! Reads outlines and measures of characters from TrueType fonts (.ttf and .ttc). Measures are in
//! units of the font, with up as positive. OpenType fonts with PostScript outlines (.otf) are not
//! supported.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{
    /// The file is damaged, or is not a font.
    InvalidFont,
    /// The file is valid but uses a feature that is not implemented.
    UnsupportedFont,
} || Allocator.Error;

pub const Point = struct {
    x: f32,
    y: f32,
    /// Others are control points of quadratic curves. Between two of them, the middle is on the
    /// curve.
    on_curve: bool,
};

/// Closed curves. Inner ones go the other way round.
pub const Outline = struct {
    points: std.ArrayList(Point) = .empty,
    /// For each curve, the index after its last point.
    ends: std.ArrayList(u32) = .empty,

    pub fn deinit(o: *Outline, gpa: Allocator) void {
        o.points.deinit(gpa);
        o.ends.deinit(gpa);
    }
};

/// Borrows the bytes of the file.
pub const Face = struct {
    data: Data,
    units_per_em: f32,
    /// Of the whole font, from the line that characters stand on. The second is usually negative.
    ascent: f32,
    descent: f32,
    /// Between lines, in addition.
    line_gap: f32,
    glyph_count: u16,
    long_offsets: bool,
    wide_metrics: u16,
    character_map: usize,
    glyf: Table,
    loca: Table,
    hmtx: Table,
    kern: ?Table,

    const Table = struct { start: usize, len: usize };

    pub fn init(bytes: []const u8) Error!Face {
        const data: Data = .{ .bytes = bytes };
        var start: usize = 0;
        // Of a collection, this is the first font.
        if (std.mem.startsWith(u8, bytes, "ttcf")) start = try data.get(u32, 12);
        switch (try data.get(u32, start)) {
            0x00010000, tag("true") => {},
            tag("OTTO") => return error.UnsupportedFont,
            else => return error.InvalidFont,
        }
        const Tables = struct { head: ?Table = null, hhea: ?Table = null, maxp: ?Table = null, cmap: ?Table = null, glyf: ?Table = null, loca: ?Table = null, hmtx: ?Table = null, kern: ?Table = null };
        var tables: Tables = .{};
        for (0..try data.get(u16, start + 4)) |i| {
            const entry = start + 12 + i * 16;
            const name = try data.get(u32, entry);
            inline for (@typeInfo(Tables).@"struct".field_names) |field_name| if (name == comptime tag(field_name[0..4])) {
                const table: Table = .{ .start = try data.get(u32, entry + 8), .len = try data.get(u32, entry + 12) };
                if (table.start > bytes.len or table.len > bytes.len - table.start) return error.InvalidFont;
                @field(tables, field_name) = table;
            };
        }
        const head = (tables.head orelse return error.InvalidFont).start;
        const hhea = (tables.hhea orelse return error.InvalidFont).start;
        const maxp = (tables.maxp orelse return error.InvalidFont).start;
        const cmap = (tables.cmap orelse return error.InvalidFont).start;
        const units = try data.get(u16, head + 18);
        if (units == 0) return error.InvalidFont;
        return .{
            .data = data,
            .units_per_em = @floatFromInt(units),
            .ascent = @floatFromInt(try data.get(i16, hhea + 4)),
            .descent = @floatFromInt(try data.get(i16, hhea + 6)),
            .line_gap = @floatFromInt(try data.get(i16, hhea + 8)),
            .glyph_count = try data.get(u16, maxp + 4),
            .long_offsets = try data.get(i16, head + 50) != 0,
            .wide_metrics = try data.get(u16, hhea + 34),
            .character_map = try findCharacterMap(data, cmap),
            .glyf = tables.glyf orelse return error.InvalidFont,
            .loca = tables.loca orelse return error.InvalidFont,
            .hmtx = tables.hmtx orelse return error.InvalidFont,
            .kern = tables.kern,
        };
    }

    fn tag(comptime name: *const [4]u8) u32 {
        return std.mem.readInt(u32, name, .big);
    }

    /// The offset of the table that covers the most of Unicode.
    fn findCharacterMap(data: Data, cmap: usize) Error!usize {
        var best: usize = 0;
        var best_format: u16 = 0;
        for (0..try data.get(u16, cmap + 2)) |i| {
            const entry = cmap + 4 + i * 8;
            const platform = try data.get(u16, entry);
            const encoding = try data.get(u16, entry + 2);
            const unicode = platform == 0 or (platform == 3 and (encoding == 1 or encoding == 10));
            const at = cmap + try data.get(u32, entry + 4);
            const format = try data.get(u16, at);
            if (unicode and (format == 4 or format == 12) and format > best_format) {
                best = at;
                best_format = format;
            }
        }
        return if (best == 0) error.UnsupportedFont else best;
    }

    /// Which glyph shows a character. 0 is the one for missing characters.
    pub fn glyphIndex(f: Face, character: u21) Error!u16 {
        const d = f.data;
        const map = f.character_map;
        if (try d.get(u16, map) == 12) {
            var low: usize = 0;
            var high: usize = try d.get(u32, map + 12);
            while (low < high) {
                const middle = (low + high) / 2;
                const group = map + 16 + middle * 12;
                const first = try d.get(u32, group);
                if (character < first) {
                    high = middle;
                } else if (character > try d.get(u32, group + 4)) {
                    low = middle + 1;
                } else {
                    return std.math.cast(u16, (character - first) +| try d.get(u32, group + 8)) orelse error.InvalidFont;
                }
            }
            return 0;
        }
        const c = std.math.cast(u16, character) orelse return 0;
        const segments = try d.get(u16, map + 6) / 2;
        const ends = map + 14;
        var low: usize = 0;
        var high: usize = segments;
        while (low < high) {
            const middle = (low + high) / 2;
            if (try d.get(u16, ends + middle * 2) < c) low = middle + 1 else high = middle;
        }
        if (low == segments) return 0;
        const starts = ends + 2 + @as(usize, segments) * 2;
        const start = try d.get(u16, starts + low * 2);
        if (c < start) return 0;
        const delta = try d.get(u16, starts + (segments + low) * 2);
        const range_at = starts + (2 * @as(usize, segments) + low) * 2;
        const range = try d.get(u16, range_at);
        if (range == 0) return c +% delta;
        const glyph = try d.get(u16, range_at + range + @as(usize, c - start) * 2);
        return if (glyph == 0) 0 else glyph +% delta;
    }

    /// How far to go to the next character.
    pub fn advance(f: Face, glyph: u16) Error!f32 {
        if (f.wide_metrics == 0) return error.InvalidFont;
        const index: usize = @min(glyph, f.wide_metrics - 1);
        return @floatFromInt(try f.data.get(u16, f.hmtx.start + index * 4));
    }

    /// Two glyphs that go closer together, or further apart.
    pub const Pair = struct { first: u16, second: u16, distance: f32 };

    /// Calls `context.add(pair: Pair) !void` for each pair in the font's `kern` table. Fonts that
    /// have only a `GPOS` table for this give none.
    pub fn eachPair(f: Face, context: anytype) !void {
        const d = f.data;
        const table = (f.kern orelse return).start;
        if (try d.get(u16, table) != 0) return;
        var at = table + 4;
        for (0..try d.get(u16, table + 2)) |_| {
            const len = try d.get(u16, at + 2);
            const coverage = try d.get(u16, at + 4);
            // Horizontal distances in the common format.
            if (coverage & 0xff07 == 1) {
                for (0..try d.get(u16, at + 6)) |i| {
                    const pair = at + 14 + i * 6;
                    try context.add(Pair{
                        .first = try d.get(u16, pair),
                        .second = try d.get(u16, pair + 2),
                        .distance = @floatFromInt(try d.get(i16, pair + 4)),
                    });
                }
            }
            at += len;
        }
    }

    /// Appends the curves of a glyph.
    pub fn outline(f: Face, gpa: Allocator, glyph: u16, out: *Outline) Error!void {
        var budget: usize = 256;
        return f.addGlyph(gpa, glyph, out, 0, &budget);
    }

    /// `budget` limits how many parts a glyph can have in all, since parts can have parts.
    fn addGlyph(f: Face, gpa: Allocator, glyph: u16, out: *Outline, depth: usize, budget: *usize) Error!void {
        if (glyph >= f.glyph_count or depth > 8 or budget.* == 0) return error.InvalidFont;
        budget.* -= 1;
        const d = f.data;
        const width: usize = if (f.long_offsets) 4 else 2;
        const entry = f.loca.start + glyph * width;
        const start: usize = if (f.long_offsets) try d.get(u32, entry) else @as(usize, try d.get(u16, entry)) * 2;
        const end: usize = if (f.long_offsets) try d.get(u32, entry + 4) else @as(usize, try d.get(u16, entry + 2)) * 2;
        // Blank, such as a space.
        if (end <= start) return;
        const at = f.glyf.start + start;
        const curves = try d.get(i16, at);
        if (curves < 0) return f.addParts(gpa, at + 10, out, depth, budget);
        return addSimple(d, gpa, at + 10, @intCast(curves), out);
    }

    fn addSimple(d: Data, gpa: Allocator, at: usize, curves: usize, out: *Outline) Error!void {
        if (curves == 0) return;
        const first: u32 = @intCast(out.points.items.len);
        var count: usize = 0;
        for (0..curves) |i| {
            const end = @as(usize, try d.get(u16, at + i * 2)) + 1;
            if (end <= count) return error.InvalidFont;
            count = end;
            try out.ends.append(gpa, @intCast(first + end));
        }
        const flags_at = at + curves * 2;
        var r: Reader = .{ .data = d, .at = flags_at + 2 + try d.get(u16, flags_at) };
        // The points come after their flags, so the flags need memory.
        const flags = try gpa.alloc(Flags, count);
        defer gpa.free(flags);
        var i: usize = 0;
        while (i < count) {
            const flag: Flags = @bitCast(try r.next(u8));
            const repeats: usize = if (flag.repeat) try r.next(u8) else 0;
            if (repeats >= count - i) return error.InvalidFont;
            @memset(flags[i..][0 .. repeats + 1], flag);
            i += repeats + 1;
        }
        const points = try out.points.addManyAsSlice(gpa, count);
        inline for (.{ "x", "y" }) |axis| {
            var value: i32 = 0;
            for (points, flags) |*p, flag| {
                const same_or_positive = @field(flag, axis ++ "_same");
                if (@field(flag, axis ++ "_short")) {
                    const step: i32 = try r.next(u8);
                    value += if (same_or_positive) step else -step;
                } else if (!same_or_positive) {
                    value += try r.next(i16);
                }
                @field(p, axis) = @floatFromInt(value);
            }
        }
        for (points, flags) |*p, flag| p.on_curve = flag.on_curve;
    }

    const Flags = packed struct(u8) { on_curve: bool, x_short: bool, y_short: bool, repeat: bool, x_same: bool, y_same: bool, unused: u2 };

    /// A glyph made of others.
    fn addParts(f: Face, gpa: Allocator, at: usize, out: *Outline, depth: usize, budget: *usize) Error!void {
        const base = out.points.items.len;
        var r: Reader = .{ .data = f.data, .at = at };
        while (true) {
            const flags = try r.next(u16);
            const glyph = try r.next(u16);
            const words = flags & 0x1 != 0;
            const args: [2]u16 = if (words) .{ try r.next(u16), try r.next(u16) } else .{ try r.next(u8), try r.next(u8) };
            var m = [4]f32{ 1, 0, 0, 1 };
            if (flags & 0x8 != 0) {
                m[0] = try r.fraction();
                m[3] = m[0];
            } else if (flags & 0x40 != 0) {
                m[0] = try r.fraction();
                m[3] = try r.fraction();
            } else if (flags & 0x80 != 0) {
                for (&m) |*v| v.* = try r.fraction();
            }
            const first = out.points.items.len;
            try f.addGlyph(gpa, glyph, out, depth + 1, budget);
            const added = out.points.items[first..];
            for (added) |*p| p.* = .{ .x = p.x * m[0] + p.y * m[2], .y = p.x * m[1] + p.y * m[3], .on_curve = p.on_curve };
            var move: [2]f32 = undefined;
            if (flags & 0x2 != 0) {
                for (&move, args) |*to, a| to.* = @floatFromInt(if (words) @as(i16, @bitCast(a)) else @as(i8, @bitCast(@as(u8, @truncate(a)))));
            } else {
                // Puts a point of the new part on a point of those before.
                if (args[0] >= first - base or args[1] >= added.len) return error.InvalidFont;
                const to = out.points.items[base + args[0]];
                const from = added[args[1]];
                move = .{ to.x - from.x, to.y - from.y };
            }
            for (added) |*p| {
                p.x += move[0];
                p.y += move[1];
            }
            if (flags & 0x20 == 0) return;
        }
    }
};

/// Big-endian numbers anywhere in the file.
const Data = struct {
    bytes: []const u8,

    fn get(d: Data, comptime T: type, at: usize) error{InvalidFont}!T {
        const n = @sizeOf(T);
        if (at > d.bytes.len or d.bytes.len - at < n) return error.InvalidFont;
        return std.mem.readInt(T, d.bytes[at..][0..n], .big);
    }
};

const Reader = struct {
    data: Data,
    at: usize,

    fn next(r: *Reader, comptime T: type) error{InvalidFont}!T {
        const value = try r.data.get(T, r.at);
        r.at += @sizeOf(T);
        return value;
    }

    /// With 14 bits after the point.
    fn fraction(r: *Reader) error{InvalidFont}!f32 {
        return @as(f32, @floatFromInt(try r.next(i16))) / 16384;
    }
};

const testing = std.testing;

/// A font of 1000 units with a box for missing characters, a round `o`, an `A` made of a box and
/// a smaller `o` on top, and a space.
pub const test_font = struct {
    const Table = struct { name: *const [4]u8, bytes: []const u8 };

    fn be(comptime values: anytype) []const u8 {
        comptime var out: []const u8 = "";
        inline for (values) |v| {
            const T = @TypeOf(v);
            out = out ++ switch (T) {
                comptime_int, usize => &std.mem.toBytes(std.mem.nativeToBig(u16, @truncate(@as(u64, @bitCast(@as(i64, v)))))),
                u8, i8 => &[1]u8{@bitCast(v)},
                else => &std.mem.toBytes(std.mem.nativeToBig(T, v)),
            };
        }
        return out;
    }

    const box = be(.{ 1, 0, 0, 500, 700, 3, 0 }) ++ .{ 1, 1, 1, 1 } ++ be(.{ 0, 500, 0, -500, 0, 0, 700, 0 });
    /// Only control points, so that all points on the curve are implied.
    const round = be(.{ 1, 100, 0, 500, 400, 3, 0 }) ++ .{ 0, 0, 0, 0 } ++ be(.{ 100, 400, 0, -400, 0, 0, 400, 0 });
    const composite = be(.{ -1, 0, 0, 500, 1000, 0x23, 0, 0, 0, 0xa, 1 }) ++ [2]u8{ 0, 100 } ++ be(.{0x2000});

    const tables = [_]Table{
        .{ .name = "cmap", .bytes = be(.{ 0, 1, 3, 1, 0, 12 }) ++ be(.{ 4, 40, 0, 6, 0, 0, 0, 'A', 'o', 0xffff, 0, 'A', 'o', 0xffff, 2 - 'A', 1 - 'o', 1, 0, 0, 0 }) },
        .{ .name = "glyf", .bytes = box ++ round ++ composite },
        .{ .name = "head", .bytes = be(.{ 1, 0, 0, 0, 0, 0, 0, 0, 0, 1000 }) ++ @as([34]u8, @splat(0)) },
        .{ .name = "hhea", .bytes = be(.{ 1, 0, 800, -200, 90 }) ++ @as([24]u8, @splat(0)) ++ be(.{2}) },
        .{ .name = "hmtx", .bytes = be(.{ 500, 0, 600, 0, 0, 0 }) },
        .{ .name = "kern", .bytes = be(.{ 0, 1, 0, 20, 1, 1, 0, 0, 0, 2, 1, -50 }) },
        .{ .name = "loca", .bytes = be(.{ 0, box.len / 2, (box.len + round.len) / 2, (box.len + round.len + composite.len) / 2, (box.len + round.len + composite.len) / 2 }) },
        .{ .name = "maxp", .bytes = be(.{ 1, 0, 4 }) },
    };

    pub const bytes: []const u8 = blk: {
        @setEvalBranchQuota(20_000);
        var directory: []const u8 = be(.{ 1, 0, tables.len, 0, 0, 0 });
        var body: []const u8 = "";
        for (tables) |t| {
            const start: u32 = 12 + tables.len * 16 + body.len;
            directory = directory ++ t.name ++ be(.{ 0, 0, start, @as(u32, t.bytes.len) });
            body = body ++ t.bytes ++ @as([(4 - t.bytes.len % 4) % 4]u8, @splat(0));
        }
        break :blk directory ++ body;
    };
};

const Pairs = struct {
    list: [4]Face.Pair = undefined,
    len: usize = 0,

    pub fn add(p: *Pairs, pair: Face.Pair) !void {
        if (p.len == p.list.len) return error.InvalidFont;
        p.list[p.len] = pair;
        p.len += 1;
    }
};

fn readFont(gpa: Allocator) !void {
    const f: Face = try .init(test_font.bytes);
    try testing.expectEqual(1000, f.units_per_em);
    try testing.expectEqual(800, f.ascent);
    try testing.expectEqual(1, try f.glyphIndex('o'));
    try testing.expectEqual(2, try f.glyphIndex('A'));
    for ([_]u21{ 'B', ' ', 0xfffe, 0x1f600 }) |c| try testing.expectEqual(0, try f.glyphIndex(c));
    try testing.expectEqual(500, try f.advance(0));
    try testing.expectEqual(600, try f.advance(2));

    var o: Outline = .{};
    defer o.deinit(gpa);
    try f.outline(gpa, try f.glyphIndex('A'), &o);
    try testing.expectEqualSlices(u32, &.{ 4, 8 }, o.ends.items);
    try testing.expectEqual(Point{ .x = 500, .y = 700, .on_curve = true }, o.points.items[2]);
    // At half size, and moved by 100.
    try testing.expectEqual(Point{ .x = 250, .y = 300, .on_curve = false }, o.points.items[6]);
    var pairs: Pairs = .{};
    try f.eachPair(&pairs);
    try testing.expectEqualDeep(&[_]Face.Pair{.{ .first = 2, .second = 1, .distance = -50 }}, pairs.list[0..pairs.len]);
}

test "characters, widths, outlines and kerning" {
    try testing.checkAllAllocationFailures(testing.allocator, readFont, .{});
}

test "other kinds of files" {
    try testing.expectError(error.InvalidFont, Face.init(""));
    try testing.expectError(error.InvalidFont, Face.init("hello world, not a font"));
    try testing.expectError(error.UnsupportedFont, Face.init("OTTO\x00\x00"));
}

test "damaged fonts do not crash" {
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(3);
    const random = prng.random();
    var o: Outline = .{};
    defer o.deinit(gpa);
    for (0..3000) |_| {
        var copy = test_font.bytes[0..test_font.bytes.len].*;
        for (0..random.intRangeAtMost(usize, 1, 6)) |_| copy[random.uintLessThan(usize, copy.len)] = random.int(u8);
        const f = Face.init(copy[0..random.intRangeAtMost(usize, copy.len / 2, copy.len)]) catch continue;
        for ([_]u21{ 'o', 'A', 'x' }) |c| {
            const glyph = f.glyphIndex(c) catch continue;
            _ = f.advance(glyph) catch {};
            o.points.clearRetainingCapacity();
            o.ends.clearRetainingCapacity();
            f.outline(gpa, glyph, &o) catch {};
        }
        var pairs: Pairs = .{};
        f.eachPair(&pairs) catch {};
    }
}
