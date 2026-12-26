//! Reads Radiance HDR images (.hdr), the usual format for panoramas of real places.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Vec3 = @import("math.zig").Vec3;
const Environment = @import("Environment.zig");

pub const Error = error{
    /// The file is damaged, or not of the expected kind.
    InvalidImage,
    /// The file is valid but uses a feature that is not implemented.
    UnsupportedImage,
    ImageTooLarge,
} || Allocator.Error;

/// The caller owns the result.
pub fn read(gpa: Allocator, bytes: []const u8) Error!Environment {
    var r: Reader = .{ .bytes = bytes };
    const width, const height = try r.readHeader();
    var colors: std.ArrayList(Vec3) = .empty;
    defer colors.deinit(gpa);
    const row = try gpa.alloc([4]u8, width);
    defer gpa.free(row);
    for (0..height) |_| {
        try r.readRow(row);
        try colors.ensureUnusedCapacity(gpa, width);
        for (row) |p| colors.appendAssumeCapacity(toColor(p));
    }
    return Environment.init(gpa, width, height, colors.items) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidEnvironment => error.InvalidImage,
    };
}

/// Three numbers with a common exponent.
fn toColor(p: [4]u8) Vec3 {
    if (p[3] == 0) return .zero;
    const scale = std.math.ldexp(@as(f32, 1), @as(i32, p[3]) - (128 + 8));
    return Vec3.init(@floatFromInt(p[0]), @floatFromInt(p[1]), @floatFromInt(p[2])).scale(scale);
}

const Reader = struct {
    bytes: []const u8,
    position: usize = 0,

    fn line(r: *Reader) Error![]const u8 {
        const rest = r.bytes[r.position..];
        const end = std.mem.indexOfScalar(u8, rest, '\n') orelse return error.InvalidImage;
        r.position += end + 1;
        return std.mem.trimEnd(u8, rest[0..end], "\r");
    }

    fn readHeader(r: *Reader) Error![2]u32 {
        if (!std.mem.startsWith(u8, try r.line(), "#?")) return error.InvalidImage;
        while (true) {
            const text = try r.line();
            if (text.len == 0) break;
            if (std.mem.startsWith(u8, text, "FORMAT=") and !std.mem.eql(u8, text, "FORMAT=32-bit_rle_rgbe")) return error.UnsupportedImage;
        }
        var words = std.mem.tokenizeScalar(u8, try r.line(), ' ');
        var size: [2]u32 = undefined;
        // Rows from top to bottom. Hardly any file does it differently.
        for ([_][]const u8{ "-Y", "+X" }, [_]usize{ 1, 0 }) |direction, i| {
            if (!std.mem.eql(u8, words.next() orelse return error.InvalidImage, direction)) return error.UnsupportedImage;
            size[i] = std.fmt.parseInt(u32, words.next() orelse "", 10) catch return error.InvalidImage;
            if (size[i] == 0) return error.InvalidImage;
            if (size[i] > Environment.max_size) return error.ImageTooLarge;
        }
        return size;
    }

    fn take(r: *Reader, comptime n: usize) Error![n]u8 {
        if (r.bytes.len - r.position < n) return error.InvalidImage;
        defer r.position += n;
        return r.bytes[r.position..][0..n].*;
    }

    fn readRow(r: *Reader, row: [][4]u8) Error!void {
        const start = try r.take(4);
        const length = @as(usize, start[2]) << 8 | start[3];
        if (start[0] == 2 and start[1] == 2 and length == row.len) return r.readChannels(row);
        r.position -= 4;

        // Single pixels, in which (1, 1, 1, n) repeats the one before.
        var x: usize = 0;
        var shift: u5 = 0;
        while (x < row.len) {
            const p = try r.take(4);
            if (p[0] == 1 and p[1] == 1 and p[2] == 1) {
                if (x == 0 or shift > 16) return error.InvalidImage;
                const count = @as(usize, p[3]) << shift;
                if (count > row.len - x) return error.InvalidImage;
                @memset(row[x..][0..count], row[x - 1]);
                x += count;
                // Repeats in a row are the digits of one longer repeat.
                shift += 8;
            } else {
                row[x] = p;
                x += 1;
                shift = 0;
            }
        }
    }

    /// Each channel on its own, in runs.
    fn readChannels(r: *Reader, row: [][4]u8) Error!void {
        for (0..4) |c| {
            var x: usize = 0;
            while (x < row.len) {
                const code = (try r.take(1))[0];
                const count: usize = if (code > 128) code - 128 else code;
                if (count == 0 or count > row.len - x) return error.InvalidImage;
                if (code > 128) {
                    const value = (try r.take(1))[0];
                    for (row[x..][0..count]) |*p| p[c] = value;
                } else for (row[x..][0..count]) |*p| {
                    p[c] = (try r.take(1))[0];
                }
                x += count;
            }
        }
    }
};

const testing = std.testing;

const header = "#?RADIANCE\n# made up\nFORMAT=32-bit_rle_rgbe\n\n";

/// Eight times (1, 0.5, 0), then a row of zeros.
const channels = header ++ "-Y 2 +X 8\n" ++
    "\x02\x02\x00\x08" ++ "\x88\x80" ++ "\x88\x40" ++ "\x03\x00\x00\x00\x85\x00" ++ "\x88\x81" ++
    "\x02\x02\x00\x08" ++ "\x88\x00\x88\x00\x88\x00\x88\x00";

fn readChannelsFile(gpa: Allocator) !void {
    const e = try read(gpa, channels);
    defer e.deinit(gpa);
    try testing.expect(e.width == 8 and e.height == 2);
    try testing.expectEqual([4]f16{ 1, 0.5, 0, 1 }, e.pixels[7]);
    try testing.expectEqual([4]f16{ 0, 0, 0, 1 }, e.pixels[8]);
}

test "files with separate channels" {
    try testing.checkAllAllocationFailures(testing.allocator, readChannelsFile, .{});
}

test "files with single pixels and repeats, and brightness beyond 1" {
    const e = try read(testing.allocator, header ++ "-Y 1 +X 4\n" ++ "\x80\x00\x00\x88" ++ "\x01\x01\x01\x02" ++ "\x00\x00\x80\x80");
    defer e.deinit(testing.allocator);
    try testing.expectEqual(128, e.pixels[2][0]);
    try testing.expectEqual([4]f16{ 0, 0, 0.5, 1 }, e.pixels[3]);
}

test "damaged files are refused" {
    const cases = [_]struct { []const u8, Error }{
        .{ "", error.InvalidImage },
        .{ "PNG\n\n", error.InvalidImage },
        .{ header, error.InvalidImage },
        .{ header ++ "-Y 1 +X 0\n", error.InvalidImage },
        .{ header ++ "+Y 1 +X 1\n\x00\x00\x00\x00", error.UnsupportedImage },
        .{ header ++ "-Y 1 +X 9000\n", error.ImageTooLarge },
        .{ header ++ "-Y 1 +X 2\n\x01\x01\x01\x02", error.InvalidImage },
        .{ header ++ "-Y 1 +X 2\n\x00\x00\x00\x02\x01\x01\x01\x02", error.InvalidImage },
        .{ "#?RADIANCE\nFORMAT=32-bit_rle_xyze\n\n-Y 1 +X 1\n\x00\x00\x00\x00", error.UnsupportedImage },
        .{ channels[0 .. channels.len - 1], error.InvalidImage },
    };
    for (cases) |case| try testing.expectError(case[1], read(testing.allocator, case[0]));
}
