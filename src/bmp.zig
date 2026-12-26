//! Reads Windows bitmaps: with palettes, with run lengths, and with 16, 24 or 32 bits per pixel.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Image = @import("Image.zig");

/// The caller owns the result.
pub fn decode(gpa: Allocator, bytes: []const u8) Image.DecodeError!Image {
    if (bytes.len < 26 or !std.mem.startsWith(u8, bytes, "BM")) return error.InvalidImage;
    const start = int(u32, bytes, 10);
    const header = int(u32, bytes, 14);
    // The oldest kind has 12 bytes and smaller numbers.
    const old = header == 12;
    if (!old and header < 40) return error.UnsupportedImage;
    if (header > bytes.len - 14 or start > bytes.len) return error.InvalidImage;
    const width: i64 = if (old) int(u16, bytes, 18) else int(i32, bytes, 18);
    const signed_height: i64 = if (old) int(u16, bytes, 20) else int(i32, bytes, 22);
    const bits = if (old) int(u16, bytes, 24) else int(u16, bytes, 28);
    const compression: u32 = if (old) 0 else int(u32, bytes, 30);
    const height = @abs(signed_height);
    if (width <= 0 or height == 0) return error.InvalidImage;
    if (width > Image.max_size or height > Image.max_size) return error.ImageTooLarge;

    var masks: [4]u32 = switch (bits) {
        16 => .{ 0x7c00, 0x3e0, 0x1f, 0 },
        else => .{ 0xff0000, 0xff00, 0xff, 0 },
    };
    switch (compression) {
        0 => {},
        1 => if (bits != 8) return error.InvalidImage,
        2 => if (bits != 4) return error.InvalidImage,
        3, 6 => {
            if (bits != 16 and bits != 32) return error.InvalidImage;
            // They come after the smallest header, and are part of the larger ones.
            const n: usize = if (header >= 56 or compression == 6) 4 else 3;
            if (bytes.len < 54 + n * 4) return error.InvalidImage;
            for (masks[0..n], 0..) |*m, i| m.* = int(u32, bytes, 54 + i * 4);
        },
        else => return error.UnsupportedImage,
    }

    var palette: [256][4]u8 = @splat(.{ 0, 0, 0, 255 });
    if (bits <= 8) {
        const entry: usize = if (old) 3 else 4;
        const all = @as(usize, 1) << @intCast(bits);
        const used = if (old) 0 else int(u32, bytes, 46);
        const count = if (used == 0 or used > all) all else used;
        const table = bytes[14 + header ..];
        for (palette[0..@min(count, table.len / entry)], 0..) |*p, i| {
            const c = table[i * entry ..][0..3];
            p.* = .{ c[2], c[1], c[0], 255 };
        }
    }

    const w: usize = @intCast(width);
    const h: usize = @intCast(height);
    const data = bytes[start..];
    const run_lengths = compression == 1 or compression == 2;
    const stride = (w * bits + 31) / 32 * 4;
    if (!run_lengths) switch (bits) {
        1, 4, 8, 16, 24, 32 => if (data.len < stride * h) return error.InvalidImage,
        else => return error.InvalidImage,
    };
    // Even empty rows take two bytes.
    if (run_lengths and data.len < 2) return error.InvalidImage;
    const pixels = try gpa.alloc([4]u8, w * h);
    errdefer gpa.free(pixels);
    if (run_lengths) {
        try unpack(data, bits == 4, palette, w, h, pixels);
    } else for (0..h) |y| {
        const row = data[y * stride ..][0..stride];
        for (pixels[y * w ..][0..w], 0..) |*p, x| p.* = switch (bits) {
            1, 4, 8 => palette[row[x * bits / 8] >> @intCast(8 - bits - x * bits % 8) & ((@as(u9, 1) << @intCast(bits)) - 1)],
            24 => .{ row[x * 3 + 2], row[x * 3 + 1], row[x * 3], 255 },
            else => masked(if (bits == 16) int(u16, row, x * 2) else int(u32, row, x * 4), masks),
        };
    }
    // Rows are usually stored from the bottom.
    if (signed_height > 0) for (0..h / 2) |y| {
        for (pixels[y * w ..][0..w], pixels[(h - 1 - y) * w ..][0..w]) |*a, *b| std.mem.swap([4]u8, a, b);
    };
    return .{ .width = @intCast(w), .height = @intCast(h), .pixels = pixels };
}

fn int(comptime T: type, bytes: []const u8, at: usize) T {
    return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .little);
}

fn masked(v: u32, masks: [4]u32) [4]u8 {
    var out: [4]u8 = .{ 0, 0, 0, 255 };
    for (&out, masks) |*o, mask| {
        if (mask == 0) continue;
        const shift: u5 = @intCast(@ctz(mask));
        o.* = @intCast(@as(u64, (v & mask) >> shift) * 255 / (mask >> shift));
    }
    return out;
}

/// Pairs of a count and a colour, and codes for ends of rows, jumps and plain pixels.
fn unpack(data: []const u8, half: bool, palette: [256][4]u8, w: usize, h: usize, pixels: [][4]u8) Image.DecodeError!void {
    @memset(pixels, palette[0]);
    var in: std.Io.Reader = .fixed(data);
    var x: usize = 0;
    var y: usize = 0;
    while (y < h) {
        const pair = (in.takeArray(2) catch return error.InvalidImage).*;
        const n = pair[1];
        if (pair[0] > 0) {
            for (0..pair[0]) |i| {
                put(palette[if (half) nibble(n, i) else n], x + i, y, w, pixels);
            }
            x += pair[0];
        } else switch (n) {
            0 => {
                x = 0;
                y += 1;
            },
            1 => return,
            2 => {
                const jump = (in.takeArray(2) catch return error.InvalidImage).*;
                x += jump[0];
                y += jump[1];
            },
            else => {
                const size: usize = if (half) (@as(usize, n) + 1) / 2 else n;
                const plain = in.take(size) catch return error.InvalidImage;
                // Always an even number of bytes.
                if (size % 2 == 1) in.toss(@min(1, in.bufferedLen()));
                for (0..n) |i| put(palette[if (half) nibble(plain[i / 2], i) else plain[i]], x + i, y, w, pixels);
                x += n;
            },
        }
        if (x > w + 255) return error.InvalidImage;
    }
}

fn nibble(byte: u8, i: usize) u8 {
    return if (i % 2 == 0) byte >> 4 else byte & 15;
}

fn put(color: [4]u8, x: usize, y: usize, w: usize, pixels: [][4]u8) void {
    if (x < w) pixels[y * w + x] = color;
}

const testing = std.testing;

fn build(gpa: Allocator, width: i32, height: i32, bits: u16, compression: u32, extra: []const u8, data: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    const o = &out.writer;
    try o.writeAll("BM");
    try o.writeInt(u32, 0, .little);
    try o.writeInt(u32, 0, .little);
    try o.writeInt(u32, @intCast(54 + extra.len), .little);
    for ([_]i32{ 40, width, height }) |v| try o.writeInt(i32, v, .little);
    try o.writeInt(u16, 1, .little);
    try o.writeInt(u16, bits, .little);
    for ([_]u32{ compression, 0, 0, 0, 0, 0 }) |v| try o.writeInt(u32, v, .little);
    try o.writeAll(extra);
    try o.writeAll(data);
    return out.toOwnedSlice();
}

fn expectPixels(file: []const u8, expected: []const [4]u8) !void {
    const image = try Image.decode(testing.allocator, file);
    defer image.deinit(testing.allocator);
    try testing.expectEqualSlices([4]u8, expected, image.pixels);
    for (0..file.len) |n| if (decode(testing.allocator, file[0..n])) |cut| cut.deinit(testing.allocator) else |_| {};
}

const red: [4]u8 = .{ 255, 0, 0, 255 };
const green: [4]u8 = .{ 0, 255, 0, 255 };
const black: [4]u8 = .{ 0, 0, 0, 255 };
const colors = "\x00\x00\x00\x00" ++ "\x00\x00\xff\x00" ++ "\x00\xff\x00\x00";

test "pictures in each form" {
    const gpa = testing.allocator;
    const cases = [_]struct { i32, u16, u32, []const u8, []const u8, []const [4]u8 }{
        // From the bottom, with rows of a multiple of four bytes.
        .{ 2, 24, 0, "", "\x00\x00\xff\x00\x00\x00\x00\x00" ++ "\x00\xff\x00\x00\x00\xff\x00\x00", &.{ green, red, red, black } },
        .{ -2, 24, 0, "", "\x00\x00\xff\x00\x00\x00\x00\x00" ++ "\x00\xff\x00\x00\x00\xff\x00\x00", &.{ red, black, green, red } },
        .{ -2, 8, 0, colors ++ @as([253 * 4]u8, @splat(0)), "\x01\x02\x00\x00" ++ "\x00\x01\x00\x00", &.{ red, green, black, red } },
        .{ -2, 4, 0, colors ++ @as([13 * 4]u8, @splat(0)), "\x12\x00\x00\x00" ++ "\x01\x00\x00\x00", &.{ red, green, black, red } },
        .{ -2, 1, 0, colors[0..8], "\x40\x00\x00\x00" ++ "\x80\x00\x00\x00", &.{ black, red, red, black } },
        .{ -1, 16, 0, "", "\x00\x7c\xe0\x03", &.{ red, green } },
        .{ -1, 16, 3, "\x00\xf8\x00\x00" ++ "\xe0\x07\x00\x00" ++ "\x1f\x00\x00\x00", "\x00\xf8\xe0\x07", &.{ red, green } },
        .{ -1, 32, 0, "", "\x00\x00\xff\x07" ++ "\x00\xff\x00\x00", &.{ red, green } },
        // Two pixels of a run, the end of the row, then plain ones.
        .{ 2, 8, 1, colors ++ @as([253 * 4]u8, @splat(0)), "\x02\x01\x00\x00" ++ "\x01\x02\x01\x01" ++ "\x00\x01", &.{ green, red, red, red } },
        .{ 1, 4, 2, colors ++ @as([13 * 4]u8, @splat(0)), "\x02\x12\x00\x01", &.{ red, green } },
    };
    for (cases) |c| {
        const file = try build(gpa, 2, c[0], c[1], c[2], c[3], c[4]);
        defer gpa.free(file);
        try expectPixels(file, c[5]);
    }
    const jump = try build(gpa, 4, 1, 8, 1, colors ++ @as([253 * 4]u8, @splat(0)), "\x00\x03\x01\x02\x01\x00" ++ "\x00\x02\x05\x00" ++ "\x00\x01");
    defer gpa.free(jump);
    try expectPixels(jump, &.{ red, green, red, black });
}
