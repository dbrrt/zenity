//! Reads Targa images: grey, with palettes, or with 16 to 32 bits per pixel, plain or with run
//! lengths.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Image = @import("Image.zig");

/// The caller owns the result. The format has no signature, so other files may by accident pass
/// for one.
pub fn decode(gpa: Allocator, bytes: []const u8) Image.DecodeError!Image {
    if (bytes.len < 18) return error.InvalidImage;
    const kind = bytes[2] & 7;
    const packed_rows = bytes[2] & 8 != 0;
    const has_palette = bytes[1] == 1;
    const width = std.mem.readInt(u16, bytes[12..14], .little);
    const height = std.mem.readInt(u16, bytes[14..16], .little);
    const bits = bytes[16];
    if (bytes[1] > 1 or bytes[2] & 0xf0 != 0 or kind == 0 or kind > 3 or width == 0 or height == 0 or bytes[17] >> 6 != 0) return error.InvalidImage;
    const ok = switch (kind) {
        1 => has_palette and bits == 8,
        2 => bits == 15 or bits == 16 or bits == 24 or bits == 32,
        else => bits == 8 or bits == 16,
    };
    if (!ok) return error.InvalidImage;
    if (width > Image.max_size or height > Image.max_size) return error.ImageTooLarge;

    var in: std.Io.Reader = .fixed(bytes[18..]);
    _ = in.take(bytes[0]) catch return error.InvalidImage;
    const first = std.mem.readInt(u16, bytes[3..5], .little);
    const palette_bits = bytes[7];
    var palette: []const u8 = "";
    if (has_palette) {
        if (palette_bits != 15 and palette_bits != 16 and palette_bits != 24 and palette_bits != 32) return error.InvalidImage;
        palette = in.take(@as(usize, std.mem.readInt(u16, bytes[5..7], .little)) * ((palette_bits + 7) / 8)) catch return error.InvalidImage;
    }

    const size = (bits + 7) / 8;
    const count = @as(usize, width) * height;
    // A small file cannot ask for much memory.
    if ((if (packed_rows) in.bufferedLen() / (1 + @as(usize, size)) *| 128 else in.bufferedLen() / size) < count) return error.InvalidImage;
    const pixels = try gpa.alloc([4]u8, count);
    errdefer gpa.free(pixels);
    // In 32 bits, or in the last of 16, there may be opacity.
    const has_alpha = bytes[17] & 15 != 0;
    var i: usize = 0;
    while (i < count) {
        const head: u8 = if (packed_rows) in.takeByte() catch return error.InvalidImage else 127;
        const n = @min(count - i, @as(usize, head & 127) + 1);
        const same = packed_rows and head & 128 != 0;
        var color: [4]u8 = undefined;
        for (pixels[i..][0..n], 0..) |*p, k| {
            if (k == 0 or !same) {
                const raw = in.take(size) catch return error.InvalidImage;
                color = switch (kind) {
                    1 => entry: {
                        const width_of_entry = (palette_bits + 7) / 8;
                        const at = @as(usize, raw[0] -| first) * width_of_entry;
                        if (raw[0] < first or at + width_of_entry > palette.len) return error.InvalidImage;
                        break :entry fromBytes(palette[at..][0..width_of_entry], palette_bits == 32);
                    },
                    2 => fromBytes(raw, has_alpha),
                    else => .{ raw[0], raw[0], raw[0], if (size == 2) raw[1] else 255 },
                };
            }
            p.* = color;
        }
        i += n;
    }
    // Rows are usually stored from the bottom.
    if (bytes[17] & 0x20 == 0) for (0..height / 2) |y| {
        for (pixels[y * width ..][0..width], pixels[(height - 1 - y) * width ..][0..width]) |*a, *b| std.mem.swap([4]u8, a, b);
    };
    if (bytes[17] & 0x10 != 0) for (0..height) |y| std.mem.reverse([4]u8, pixels[y * width ..][0..width]);
    return .{ .width = width, .height = height, .pixels = pixels };
}

fn fromBytes(raw: []const u8, alpha: bool) [4]u8 {
    if (raw.len >= 3) return .{ raw[2], raw[1], raw[0], if (raw.len == 4 and alpha) raw[3] else 255 };
    const v = std.mem.readInt(u16, raw[0..2], .little);
    var out: [4]u8 = undefined;
    for (out[0..3], [_]u4{ 10, 5, 0 }) |*o, shift| o.* = @intCast(@as(u32, v >> shift & 31) * 255 / 31);
    out[3] = if (alpha and v & 0x8000 == 0) 0 else 255;
    return out;
}

const testing = std.testing;

fn file(comptime kind: u8, comptime palette: []const u8, comptime bits: u8, comptime flags: u8, comptime data: []const u8) []const u8 {
    const count = palette.len / 3;
    return .{ 2, @intFromBool(count > 0), kind, 0, 0, count, 0, 24, 0, 0, 0, 0, 2, 0, 2, 0, bits, flags } ++ "id" ++ palette ++ data;
}

test "pictures in each form" {
    const red: [4]u8 = .{ 255, 0, 0, 255 };
    const green: [4]u8 = .{ 0, 255, 0, 255 };
    const blue: [4]u8 = .{ 0, 0, 255, 255 };
    const cases = [_]struct { []const u8, [4][4]u8 }{
        // From the top left, the bottom left, and the bottom right.
        .{ comptime file(2, "", 24, 0x20, "\x00\x00\xff" ++ "\x00\xff\x00" ++ "\xff\x00\x00" ++ "\x00\x00\xff"), .{ red, green, blue, red } },
        .{ comptime file(2, "", 24, 0, "\x00\x00\xff" ++ "\x00\xff\x00" ++ "\xff\x00\x00" ++ "\x00\x00\xff"), .{ blue, red, red, green } },
        .{ comptime file(2, "", 24, 0x10, "\x00\x00\xff" ++ "\x00\xff\x00" ++ "\xff\x00\x00" ++ "\x00\x00\xff"), .{ red, blue, green, red } },
        .{ comptime file(2, "", 32, 0x28, "\x00\x00\xff\x07" ++ "\x00\xff\x00\xff" ++ "\xff\x00\x00\xff" ++ "\x00\x00\xff\xff"), .{ .{ 255, 0, 0, 7 }, green, blue, red } },
        .{ comptime file(2, "", 16, 0x20, "\x00\x7c" ++ "\xe0\x03" ++ "\x1f\x00" ++ "\x00\x7c"), .{ red, green, blue, red } },
        .{ comptime file(1, "\x00\x00\xff" ++ "\x00\xff\x00", 8, 0x20, "\x00\x01\x01\x00"), .{ red, green, green, red } },
        .{ comptime file(3, "", 8, 0x20, "\x00\x01\x02\x03"), .{ .{ 0, 0, 0, 255 }, .{ 1, 1, 1, 255 }, .{ 2, 2, 2, 255 }, .{ 3, 3, 3, 255 } } },
        // Three the same, and one by itself.
        .{ comptime file(10, "", 24, 0x20, "\x82\x00\x00\xff" ++ "\x00\xff\x00\x00"), .{ red, red, red, blue } },
    };
    for (cases, 0..) |c, n| {
        errdefer std.debug.print("case {d}\n", .{n});
        const image = try Image.decode(testing.allocator, c[0]);
        defer image.deinit(testing.allocator);
        try testing.expectEqualSlices([4]u8, &c[1], image.pixels);
        for (0..c[0].len) |len| try testing.expectError(error.InvalidImage, decode(testing.allocator, c[0][0..len]));
    }
    try testing.expectError(error.InvalidImage, decode(testing.allocator, comptime file(1, "\x00\x00\xff", 8, 0x20, "\x00\x01\x01\x00")));
}
