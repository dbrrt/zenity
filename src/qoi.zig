//! Reads QOI images ("Quite OK Image", qoiformat.org).

const std = @import("std");
const Allocator = std.mem.Allocator;
const Image = @import("Image.zig");

/// The caller owns the result.
pub fn decode(gpa: Allocator, bytes: []const u8) Image.DecodeError!Image {
    if (bytes.len < 14 or !std.mem.startsWith(u8, bytes, "qoif")) return error.InvalidImage;
    const width = std.mem.readInt(u32, bytes[4..8], .big);
    const height = std.mem.readInt(u32, bytes[8..12], .big);
    if (width == 0 or height == 0 or bytes[12] < 3 or bytes[12] > 4 or bytes[13] > 1) return error.InvalidImage;
    if (width > Image.max_size or height > Image.max_size) return error.ImageTooLarge;
    const count = @as(usize, width) * height;
    var in: std.Io.Reader = .fixed(bytes[14..]);
    // A byte stands for at most 62 pixels, so a small file cannot ask for much memory.
    if (count > in.buffer.len *| 62) return error.InvalidImage;
    const pixels = try gpa.alloc([4]u8, count);
    errdefer gpa.free(pixels);

    var seen: [64][4]u8 = @splat(@splat(0));
    var last: [4]u8 = .{ 0, 0, 0, 255 };
    var i: usize = 0;
    while (i < count) {
        const code = in.takeByte() catch return error.InvalidImage;
        var run: usize = 1;
        if (code == 0xfe) {
            last[0..3].* = (in.takeArray(3) catch return error.InvalidImage).*;
        } else if (code == 0xff) {
            last = (in.takeArray(4) catch return error.InvalidImage).*;
        } else switch (code >> 6) {
            0 => last = seen[code],
            1 => {
                last[0] +%= (code >> 4 & 3) -% 2;
                last[1] +%= (code >> 2 & 3) -% 2;
                last[2] +%= (code & 3) -% 2;
            },
            2 => {
                const next = in.takeByte() catch return error.InvalidImage;
                const green = (code & 63) -% 32;
                last[0] +%= green +% (next >> 4) -% 8;
                last[1] +%= green;
                last[2] +%= green +% (next & 15) -% 8;
            },
            else => run = @as(usize, code & 63) + 1,
        }
        seen[(@as(u32, last[0]) * 3 + @as(u32, last[1]) * 5 + @as(u32, last[2]) * 7 + @as(u32, last[3]) * 11) % 64] = last;
        // The last run may say more than fits.
        const end = @min(count, i + run);
        @memset(pixels[i..end], last);
        i = end;
    }
    return .{ .width = width, .height = height, .pixels = pixels };
}

const testing = std.testing;

test "every kind of code" {
    const file = "qoif" ++ "\x00\x00\x00\x05" ++ "\x00\x00\x00\x02" ++ "\x04\x00" ++
        "\xfe\x0a\x14\x1e" ++ // The colour 10, 20, 30.
        "\xc1" ++ // Twice more.
        "\x7b" ++ // Adds 1, 0, 1.
        "\xaa\x9a" ++ // Adds 10 to green, 11 to red and 12 to blue.
        "\xff\x01\x02\x03\x04" ++
        "\x08" ++ // (10 * 3 + 20 * 5 + 30 * 7 + 255 * 11) % 64 is 9; 8 was never seen.
        "\x09" ++ "\xc0" ++ "\xc0" ++ "\x00\x00\x00\x00\x00\x00\x00\x01";
    const image = try Image.decode(testing.allocator, file);
    defer image.deinit(testing.allocator);
    const first: [4]u8 = .{ 10, 20, 30, 255 };
    try testing.expectEqualSlices([4]u8, &.{ first, first, first, .{ 11, 20, 31, 255 }, .{ 22, 30, 43, 255 }, .{ 1, 2, 3, 4 }, @splat(0), first, first, first }, image.pixels);
    for (0..file.len - 9) |n| try testing.expectError(error.InvalidImage, decode(testing.allocator, file[0..n]));
    try testing.expectError(error.ImageTooLarge, decode(testing.allocator, "qoif\x7f\xff\xff\xff\x00\x00\x00\x01\x04\x00"));
}
