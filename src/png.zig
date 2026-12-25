//! PNG output: 8-bit RGBA, sRGB.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const flate = std.compress.flate;
const Framebuffer = @import("Framebuffer.zig");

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
