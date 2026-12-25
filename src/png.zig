//! PNG files. Writes 8-bit RGBA, and reads every kind that the standard defines, as 8-bit RGBA.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;
const Framebuffer = @import("Framebuffer.zig");
const Image = @import("Image.zig");

const signature = "\x89PNG\r\n\x1a\n";

pub const WriteError = Io.Writer.Error || Allocator.Error;

/// Encodes the pixels of `fb` to `out`. `gpa` is used only for temporary memory.
/// Does not flush `out`.
pub fn write(gpa: Allocator, out: *Io.Writer, fb: Framebuffer) WriteError!void {
    const data = try compress(gpa, fb);
    defer gpa.free(data);

    var header: [13]u8 = undefined;
    std.mem.writeInt(u32, header[0..4], fb.width, .big);
    std.mem.writeInt(u32, header[4..8], fb.height, .big);
    // 8 bits per channel, RGBA, then the only defined compression, filtering, and no interlacing.
    header[8..13].* = .{ 8, 6, 0, 0, 0 };

    try out.writeAll(signature);
    try writeChunk(out, "IHDR", &header);
    try writeChunk(out, "sRGB", &.{0});
    // A chunk length is limited to 31 bits, so large images need several.
    var rest: []const u8 = data;
    while (rest.len > 0) {
        const n = @min(rest.len, 1 << 30);
        try writeChunk(out, "IDAT", rest[0..n]);
        rest = rest[n..];
    }
    try writeChunk(out, "IEND", "");
}

/// Writes `fb` to a file, replacing an existing file only once everything has been written.
pub fn save(gpa: Allocator, io: Io, dir: Io.Dir, sub_path: []const u8, fb: Framebuffer) !void {
    var atomic = try dir.createFileAtomic(io, sub_path, .{ .replace = true });
    defer atomic.deinit(io);
    var buffer: [4096]u8 = undefined;
    var file_writer = atomic.file.writer(io, &buffer);
    const result = write(gpa, &file_writer.interface, fb);
    result catch |err| return if (err == error.WriteFailed) file_writer.err.? else err;
    file_writer.interface.flush() catch return file_writer.err.?;
    try atomic.replace(io);
}

fn compress(gpa: Allocator, fb: Framebuffer) Allocator.Error![]u8 {
    var out: Io.Writer.Allocating = try .initCapacity(gpa, 4096);
    defer out.deinit();
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    // The compressor holds large tables, too large for a small stack such as WebAssembly's.
    const compressor = try gpa.create(flate.Compress);
    defer gpa.destroy(compressor);

    writeRows(compressor, &out.writer, window, fb) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

fn writeRows(c: *flate.Compress, out: *Io.Writer, window: []u8, fb: Framebuffer) Io.Writer.Error!void {
    c.* = try .init(out, window, .zlib, .fastest);
    var rows = std.mem.window(Framebuffer.Pixel, fb.pixels, fb.width, fb.width);
    while (rows.next()) |row| {
        // Filter 1 stores the difference from the pixel to the left.
        try c.writer.writeByte(1);
        var left: @Vector(4, u8) = @splat(0);
        for (row) |p| {
            const current: @Vector(4, u8) = p;
            const difference: [4]u8 = current -% left;
            try c.writer.writeAll(&difference);
            left = current;
        }
    }
    try c.finish();
}

fn writeChunk(out: *Io.Writer, kind: *const [4]u8, data: []const u8) Io.Writer.Error!void {
    try out.writeInt(u32, @intCast(data.len), .big);
    try out.writeAll(kind);
    try out.writeAll(data);
    var crc: std.hash.Crc32 = .init();
    crc.update(kind);
    crc.update(data);
    try out.writeInt(u32, crc.final(), .big);
}

/// The caller owns the result. Colour profiles and gamma are ignored: colours are taken as sRGB.
pub fn decode(gpa: Allocator, bytes: []const u8) Image.DecodeError!Image {
    if (!std.mem.startsWith(u8, bytes, signature)) return error.InvalidImage;
    var in: Io.Reader = .fixed(bytes[signature.len..]);
    var maybe_header: ?Header = null;
    var palette: [256][4]u8 = @splat(.{ 0, 0, 0, 255 });
    var palette_len: usize = 0;
    var key: ?[3]u16 = null;
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(gpa);
    while (true) {
        const chunk = readChunk(&in) catch return error.InvalidImage;
        if (std.mem.eql(u8, chunk.kind, "IHDR")) {
            if (maybe_header != null) return error.InvalidImage;
            maybe_header = try .parse(chunk.data);
            continue;
        }
        const header = maybe_header orelse return error.InvalidImage;
        if (std.mem.eql(u8, chunk.kind, "PLTE")) {
            palette_len = chunk.data.len / 3;
            if (chunk.data.len % 3 != 0 or palette_len == 0 or palette_len > 256) return error.InvalidImage;
            for (palette[0..palette_len], 0..) |*p, i| p[0..3].* = chunk.data[i * 3 ..][0..3].*;
        } else if (std.mem.eql(u8, chunk.kind, "tRNS")) switch (header.color) {
            .palette => {
                if (chunk.data.len > palette_len) return error.InvalidImage;
                for (palette[0..chunk.data.len], chunk.data) |*p, a| p[3] = a;
            },
            .gray, .rgb => {
                const n: usize = if (header.color == .gray) 1 else 3;
                if (chunk.data.len != n * 2) return error.InvalidImage;
                key = @splat(0);
                for (key.?[0..n], 0..) |*k, i| k.* = std.mem.readInt(u16, chunk.data[i * 2 ..][0..2], .big);
            },
            .gray_alpha, .rgba => return error.InvalidImage,
        } else if (std.mem.eql(u8, chunk.kind, "IDAT")) {
            try idat.appendSlice(gpa, chunk.data);
        } else if (std.mem.eql(u8, chunk.kind, "IEND")) {
            break;
        } else if (std.ascii.isUpper(chunk.kind[0])) {
            return error.UnsupportedImage; // Marked as necessary to understand.
        }
    }
    const header = maybe_header.?;
    if (header.color == .palette and palette_len == 0) return error.InvalidImage;

    var compressed: Io.Reader = .fixed(idat.items);
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    // Too large for a small stack such as WebAssembly's.
    const decompress = try gpa.create(flate.Decompress);
    defer gpa.destroy(decompress);
    decompress.* = .init(&compressed, .zlib, window);

    const pixels = try gpa.alloc([4]u8, @as(usize, header.width) * header.height);
    errdefer gpa.free(pixels);
    const rows = try gpa.alloc(u8, 2 * header.rowBytes(header.width));
    defer gpa.free(rows);
    for (header.passes()) |pass| {
        const width = pass.count(header.width, pass.x, pass.dx);
        const height = pass.count(header.height, pass.y, pass.dy);
        if (width == 0) continue;
        const len = header.rowBytes(width);
        var previous = rows[0..len];
        var row = rows[rows.len / 2 ..][0..len];
        @memset(previous, 0);
        for (0..height) |y| {
            const filter = decompress.reader.takeByte() catch return error.InvalidImage;
            decompress.reader.readSliceAll(row) catch return error.InvalidImage;
            try unfilter(filter, row, previous, @max(1, header.bitsPerPixel() / 8));
            const start = (pass.y + y * pass.dy) * header.width;
            for (0..width) |x| pixels[start + pass.x + x * pass.dx] = header.pixel(row, x, &palette, palette_len, key) orelse
                return error.InvalidImage;
            std.mem.swap([]u8, &row, &previous);
        }
    }
    return .{ .width = header.width, .height = header.height, .pixels = pixels };
}

const Chunk = struct { kind: *const [4]u8, data: []const u8 };

fn readChunk(in: *Io.Reader) !Chunk {
    const len = try in.takeInt(u32, .big);
    // Checked first because `take` requires that the data fits its buffer.
    if (in.bufferedLen() < 8 or len > in.bufferedLen() - 8) return error.EndOfStream;
    const body = try in.take(@as(usize, 4) + len);
    if (try in.takeInt(u32, .big) != std.hash.Crc32.hash(body)) return error.InvalidChecksum;
    return .{ .kind = body[0..4], .data = body[4..] };
}

const Header = struct {
    width: u32,
    height: u32,
    depth: u8,
    color: Color,
    interlaced: bool,

    const Color = enum(u8) { gray = 0, rgb = 2, palette = 3, gray_alpha = 4, rgba = 6 };

    /// Part of an interlaced image: every `dx`th column from `x` and every `dy`th row from `y`.
    const Pass = struct {
        x: u32,
        y: u32,
        dx: u32,
        dy: u32,

        fn count(_: Pass, size: u32, start: u32, step: u32) u32 {
            return if (size <= start) 0 else (size - start - 1) / step + 1;
        }
    };

    fn parse(data: []const u8) Image.DecodeError!Header {
        if (data.len != 13) return error.InvalidImage;
        const h: Header = .{
            .width = std.mem.readInt(u32, data[0..4], .big),
            .height = std.mem.readInt(u32, data[4..8], .big),
            .depth = data[8],
            .color = std.enums.fromInt(Color, data[9]) orelse return error.InvalidImage,
            .interlaced = data[12] == 1,
        };
        const depth_ok = switch (h.depth) {
            1, 2, 4 => h.color == .gray or h.color == .palette,
            8 => true,
            16 => h.color != .palette,
            else => false,
        };
        if (h.width == 0 or h.height == 0 or !depth_ok) return error.InvalidImage;
        if (data[10] != 0 or data[11] != 0 or data[12] > 1) return error.InvalidImage;
        if (h.width > Image.max_size or h.height > Image.max_size) return error.ImageTooLarge;
        return h;
    }

    fn passes(h: Header) []const Pass {
        const whole = [1]Pass{.{ .x = 0, .y = 0, .dx = 1, .dy = 1 }};
        const adam7 = [7]Pass{
            .{ .x = 0, .y = 0, .dx = 8, .dy = 8 }, .{ .x = 4, .y = 0, .dx = 8, .dy = 8 },
            .{ .x = 0, .y = 4, .dx = 4, .dy = 8 }, .{ .x = 2, .y = 0, .dx = 4, .dy = 4 },
            .{ .x = 0, .y = 2, .dx = 2, .dy = 4 }, .{ .x = 1, .y = 0, .dx = 2, .dy = 2 },
            .{ .x = 0, .y = 1, .dx = 1, .dy = 2 },
        };
        return if (h.interlaced) &adam7 else &whole;
    }

    fn bitsPerPixel(h: Header) usize {
        const channels: usize = switch (h.color) {
            .gray, .palette => 1,
            .gray_alpha => 2,
            .rgb => 3,
            .rgba => 4,
        };
        return channels * h.depth;
    }

    fn rowBytes(h: Header, width: usize) usize {
        return (width * h.bitsPerPixel() + 7) / 8;
    }

    /// Null if it refers to a missing palette entry.
    fn pixel(h: Header, row: []const u8, x: usize, palette: *const [256][4]u8, palette_len: usize, key: ?[3]u16) ?[4]u8 {
        if (h.color == .palette) {
            const i = h.sample(row, x);
            return if (i < palette_len) palette[i] else null;
        }
        const n = h.bitsPerPixel() / h.depth;
        var raw: [4]u16 = undefined;
        for (raw[0..n], 0..) |*r, i| r.* = h.sample(row, x * n + i);
        var out: [4]u8 = .{ 0, 0, 0, 255 };
        switch (h.color) {
            .gray, .gray_alpha => {
                out[0..3].* = @splat(h.to8(raw[0]));
                if (h.color == .gray_alpha) out[3] = h.to8(raw[1]) else if (key) |k| {
                    if (k[0] == raw[0]) out[3] = 0;
                }
            },
            .rgb, .rgba => {
                for (out[0..n], raw[0..n]) |*o, r| o.* = h.to8(r);
                if (h.color == .rgb) if (key) |k| {
                    if (std.mem.eql(u16, &k, raw[0..3])) out[3] = 0;
                };
            },
            .palette => unreachable,
        }
        return out;
    }

    fn sample(h: Header, row: []const u8, i: usize) u16 {
        return switch (h.depth) {
            8 => row[i],
            16 => std.mem.readInt(u16, row[i * 2 ..][0..2], .big),
            else => blk: {
                const bit = i * h.depth;
                const shift: u3 = @intCast(8 - h.depth - bit % 8);
                break :blk (row[bit / 8] >> shift) & ((@as(u8, 1) << @intCast(h.depth)) - 1);
            },
        };
    }

    fn to8(h: Header, v: u16) u8 {
        const max = (@as(u32, 1) << @intCast(h.depth)) - 1;
        return @intCast((@as(u32, v) * 255 + max / 2) / max);
    }
};

/// Undoes the prediction of each byte from its neighbours. `step` is the distance to the left one.
fn unfilter(filter: u8, row: []u8, above: []const u8, step: usize) error{InvalidImage}!void {
    switch (filter) {
        0 => {},
        1 => for (step..row.len) |i| {
            row[i] +%= row[i - step];
        },
        2 => for (row, above) |*r, a| {
            r.* +%= a;
        },
        3 => for (row, above, 0..) |*r, a, i| {
            const left: u16 = if (i >= step) row[i - step] else 0;
            r.* +%= @intCast((left + a) / 2);
        },
        4 => for (row, above, 0..) |*r, a, i| {
            const left: i16 = if (i >= step) row[i - step] else 0;
            const corner: i16 = if (i >= step) above[i - step] else 0;
            const estimate = left + a - corner;
            const dl = @abs(estimate - left);
            const da = @abs(estimate - a);
            const dc = @abs(estimate - corner);
            r.* +%= if (dl <= da and dl <= dc) @intCast(left) else if (da <= dc) a else @intCast(corner);
        },
        else => return error.InvalidImage,
    }
}

const testing = std.testing;

fn testImage(gpa: Allocator, width: u32, height: u32) !Framebuffer {
    var fb: Framebuffer = try .init(gpa, width, height);
    var prng: std.Random.DefaultPrng = .init(1);
    // Half noise, half flat, so that both literal and repeated data are covered.
    prng.random().bytes(std.mem.sliceAsBytes(fb.pixels[0 .. fb.pixels.len / 2]));
    return fb;
}

/// Checks the file structure and every pixel.
fn expectDecodes(bytes: []const u8, fb: Framebuffer) !void {
    const gpa = testing.allocator;
    var in: Io.Reader = .fixed(bytes);
    try testing.expectEqualStrings(signature, try in.take(8));
    var idat: std.ArrayList(u8) = .empty;
    defer idat.deinit(gpa);
    while (true) {
        const len = try in.takeInt(u32, .big);
        const body = try in.take(len + 4);
        try testing.expectEqual(std.hash.Crc32.hash(body), try in.takeInt(u32, .big));
        const kind = body[0..4];
        const data = body[4..];
        if (std.mem.eql(u8, kind, "IHDR")) {
            try testing.expectEqual(fb.width, std.mem.readInt(u32, data[0..4], .big));
            try testing.expectEqual(fb.height, std.mem.readInt(u32, data[4..8], .big));
        } else if (std.mem.eql(u8, kind, "IDAT")) {
            try idat.appendSlice(gpa, data);
        } else if (std.mem.eql(u8, kind, "IEND")) break;
    }
    try testing.expectEqual(0, in.bufferedLen());

    var compressed: Io.Reader = .fixed(idat.items);
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var decompress: flate.Decompress = .init(&compressed, .zlib, window);
    for (0..fb.height) |y| {
        try testing.expectEqual(1, try decompress.reader.takeByte());
        var left: @Vector(4, u8) = @splat(0);
        for (0..fb.width) |x| {
            const difference: @Vector(4, u8) = (try decompress.reader.takeArray(4)).*;
            left +%= difference;
            try testing.expectEqual(fb.pixel(@intCast(x), @intCast(y)), @as([4]u8, left));
        }
    }
    try testing.expectError(error.EndOfStream, decompress.reader.takeByte());
}

test "encoded images decode to the same pixels" {
    const gpa = testing.allocator;
    for ([_][2]u32{ .{ 1, 1 }, .{ 7, 3 }, .{ 301, 200 } }) |size| {
        var fb = try testImage(gpa, size[0], size[1]);
        defer fb.deinit(gpa);
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try write(gpa, &out.writer, fb);
        try expectDecodes(out.written(), fb);
    }
}

fn writeDiscarding(gpa: Allocator, fb: Framebuffer) !void {
    var buffer: [64]u8 = undefined;
    var out: Io.Writer.Discarding = .init(&buffer);
    try write(gpa, &out.writer, fb);
}

test "encoding frees everything when allocation fails" {
    var fb = try testImage(testing.allocator, 64, 64);
    defer fb.deinit(testing.allocator);
    try testing.checkAllAllocationFailures(testing.allocator, writeDiscarding, .{fb});
}

test "a failed save keeps the existing file and leaves nothing behind" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var fb = try testImage(gpa, 16, 16);
    defer fb.deinit(gpa);

    try tmp.dir.writeFile(io, .{ .sub_path = "a.png", .data = "old" });
    try testing.expectError(error.OutOfMemory, save(testing.failing_allocator, io, tmp.dir, "a.png", fb));
    const old = try tmp.dir.readFileAlloc(io, "a.png", gpa, .unlimited);
    defer gpa.free(old);
    try testing.expectEqualStrings("old", old);

    try save(gpa, io, tmp.dir, "a.png", fb);
    const new = try tmp.dir.readFileAlloc(io, "a.png", gpa, .unlimited);
    defer gpa.free(new);
    try expectDecodes(new, fb);

    var entries = tmp.dir.iterate();
    var count: usize = 0;
    while (try entries.next(io)) |_| count += 1;
    try testing.expectEqual(1, count);
}

test "decodes every colour type, depth, filter and interlacing" {
    const gpa = testing.allocator;
    // Made with ImageMagick, which also produced the expected pixels.
    const names = [_][]const u8{
        "gray1",    "gray1_interlaced", "gray2",            "gray2_key", "gray4",
        "gray8",    "gray16",           "gray_alpha8",      "palette2",  "palette1_alpha",
        "palette4", "palette8",         "rgb8",             "rgb_key",   "rgb16_interlaced",
        "rgba8",    "rgba16",           "rgba8_interlaced",
    };
    inline for (names) |name| {
        const image = try decode(gpa, @embedFile("testdata/png/" ++ name ++ ".png"));
        defer image.deinit(gpa);
        const expected = @embedFile("testdata/png/" ++ name ++ ".rgba");
        try testing.expectEqual(expected.len, image.pixels.len * 4);
        for (std.mem.sliceAsBytes(image.pixels), expected, 0..) |a, e, i| {
            // Colour under full transparency does not matter, and rounding from 16 bits may differ.
            if (expected[i | 3] == 0 and i % 4 != 3) continue;
            if (@max(a, e) - @min(a, e) > 1) {
                std.debug.print("{s}: byte {d} is {d}, not {d}\n", .{ name, i, a, e });
                return error.WrongPixel;
            }
        }
    }
}

test "reads back what it writes" {
    const gpa = testing.allocator;
    var fb = try testImage(gpa, 33, 20);
    defer fb.deinit(gpa);
    var out: Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try write(gpa, &out.writer, fb);
    const image = try decode(gpa, out.written());
    defer image.deinit(gpa);
    try testing.expectEqualSlices([4]u8, fb.pixels, image.pixels);
}

fn decodeAndFree(gpa: Allocator, bytes: []const u8) !void {
    (try decode(gpa, bytes)).deinit(gpa);
}

test "damaged files are refused without leaks or crashes" {
    const gpa = testing.allocator;
    const good = @embedFile("testdata/png/rgba8_interlaced.png");
    try testing.checkAllAllocationFailures(gpa, decodeAndFree, .{good});
    for (0..good.len) |len| try testing.expectError(error.InvalidImage, decode(gpa, good[0..len]));
    var bad = good.*;
    for (&bad, good) |*b, original| {
        b.* ^= 0x55;
        if (decode(gpa, &bad)) |image| image.deinit(gpa) else |_| {}
        b.* = original;
    }
    // A header that asks for far more than the file holds.
    var huge = good.*;
    std.mem.writeInt(u32, huge[16..20], 1 << 30, .big);
    std.mem.writeInt(u32, huge[29..33], std.hash.Crc32.hash(huge[12..29]), .big);
    try testing.expectError(error.ImageTooLarge, decode(gpa, &huge));
}
