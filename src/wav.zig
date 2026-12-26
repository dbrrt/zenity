//! Reads and writes WAV files.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Sound = @import("Sound.zig");

pub const Error = error{
    /// Not a WAV file, or it ends too early.
    InvalidSound,
    /// Compressed, or more than two channels.
    UnsupportedSound,
} || Allocator.Error;

const Format = struct { kind: u16, channels: u16, rate: u32, bits: u16 };

/// The caller owns the result. Files that end in the middle of the sound give what is there.
pub fn read(gpa: Allocator, bytes: []const u8) Error!Sound {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WAVE")) return error.InvalidSound;
    var rest = bytes[12..];
    var format: ?Format = null;
    while (rest.len >= 8) {
        const name = rest[0..4];
        const size = std.mem.readInt(u32, rest[4..8], .little);
        rest = rest[8..];
        const body = rest[0..@min(size, rest.len)];
        if (std.mem.eql(u8, name, "fmt ")) {
            format = try readFormat(body);
        } else if (std.mem.eql(u8, name, "data")) {
            return readSamples(gpa, format orelse return error.InvalidSound, body);
        }
        // Parts start at even places.
        rest = rest[@min(rest.len, @as(u64, size) + size % 2)..];
    }
    return error.InvalidSound;
}

fn readFormat(body: []const u8) Error!Format {
    if (body.len < 16) return error.InvalidSound;
    var f: Format = .{
        .kind = std.mem.readInt(u16, body[0..2], .little),
        .channels = std.mem.readInt(u16, body[2..4], .little),
        .rate = std.mem.readInt(u32, body[4..8], .little),
        .bits = std.mem.readInt(u16, body[14..16], .little),
    };
    // The extensible form has the real kind further back.
    if (f.kind == 0xfffe) f.kind = if (body.len >= 26) std.mem.readInt(u16, body[24..26], .little) else return error.InvalidSound;
    if (f.rate == 0 or f.channels == 0) return error.InvalidSound;
    if (f.rate > 1_000_000 or f.channels > 2) return error.UnsupportedSound;
    const known = switch (f.kind) {
        1 => f.bits == 8 or f.bits == 16 or f.bits == 24 or f.bits == 32,
        3 => f.bits == 32 or f.bits == 64,
        else => false,
    };
    return if (known) f else error.UnsupportedSound;
}

fn readSamples(gpa: Allocator, f: Format, body: []const u8) Error!Sound {
    const size = f.bits / 8;
    const count = body.len / (size * f.channels) * f.channels;
    const samples = try gpa.alloc(f32, count);
    for (samples, 0..) |*s, i| {
        const b = body[i * size ..][0..size];
        const v: f32 = if (f.kind == 3) (if (f.bits == 32)
            @bitCast(std.mem.readInt(u32, b[0..4], .little))
        else
            @floatCast(@as(f64, @bitCast(std.mem.readInt(u64, b[0..8], .little))))) else switch (f.bits) {
            // Only this size has no sign.
            8 => (@as(f32, @floatFromInt(b[0])) - 128) / 128,
            16 => @as(f32, @floatFromInt(std.mem.readInt(i16, b[0..2], .little))) / 0x8000,
            24 => @as(f32, @floatFromInt(std.mem.readInt(i24, b[0..3], .little))) / 0x800000,
            else => @as(f32, @floatFromInt(std.mem.readInt(i32, b[0..4], .little))) / 0x80000000,
        };
        s.* = if (std.math.isFinite(v)) v else 0;
    }
    return .{ .rate = f.rate, .channels = f.channels, .samples = samples };
}

/// With 16 bits for each sample.
pub fn write(writer: *std.Io.Writer, sound: Sound) (std.Io.Writer.Error || error{InvalidSound})!void {
    try sound.validate();
    const size = std.math.cast(u32, 2 * @as(u64, sound.samples.len)) orelse return error.InvalidSound;
    if (size > std.math.maxInt(u32) - 36) return error.InvalidSound;
    try writer.writeAll("RIFF");
    try writer.writeInt(u32, 36 + size, .little);
    try writer.writeAll("WAVEfmt ");
    try writer.writeInt(u32, 16, .little);
    try writer.writeInt(u16, 1, .little);
    try writer.writeInt(u16, @intCast(sound.channels), .little);
    try writer.writeInt(u32, sound.rate, .little);
    try writer.writeInt(u32, sound.rate * sound.channels * 2, .little);
    try writer.writeInt(u16, @intCast(sound.channels * 2), .little);
    try writer.writeInt(u16, 16, .little);
    try writer.writeAll("data");
    try writer.writeInt(u32, size, .little);
    for (sound.samples) |s| try writer.writeInt(i16, @intFromFloat(@round(std.math.clamp(s, -1, 1) * 0x7fff)), .little);
}

const testing = std.testing;

test "written files read back" {
    const gpa = testing.allocator;
    const samples = [_]f32{ 0, 0.5, -0.5, 1, -1, 0.25 };
    for ([_]u32{ 1, 2 }) |channels| {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        try write(&out.writer, .{ .rate = 22050, .channels = channels, .samples = &samples });
        const s = try read(gpa, out.written());
        defer s.deinit(gpa);
        try testing.expectEqual(22050, s.rate);
        try testing.expectEqual(6 / channels, s.frames());
        for (samples, s.samples) |a, b| try testing.expectApproxEqAbs(a, b, 1e-4);
        // Cut off, at every place.
        for (0..out.written().len) |n| if (read(gpa, out.written()[0..n])) |cut| cut.deinit(gpa) else |_| {};
    }
}

fn file(comptime kind: u16, comptime bits: u16, comptime data: []const u8) []const u8 {
    const le = struct {
        fn le(comptime T: type, comptime v: T) [@sizeOf(T)]u8 {
            return @bitCast(std.mem.nativeToLittle(T, v));
        }
    }.le;
    // An unknown part of odd length comes first.
    return comptime "RIFF" ++ le(u32, 0) ++ "WAVE" ++ "LIST" ++ le(u32, 3) ++ "abc\x00" ++ "fmt " ++ le(u32, 16) ++
        le(u16, kind) ++ le(u16, 1) ++ le(u32, 8000) ++ le(u32, 0) ++ le(u16, bits / 8) ++ le(u16, bits) ++
        "data" ++ le(u32, data.len) ++ data;
}

test "all sizes of samples" {
    const gpa = testing.allocator;
    for ([_][]const u8{
        file(1, 8, "\x80\xc0\x00"),
        file(1, 16, "\x00\x00\x00\x40\x00\x80"),
        file(1, 24, "\x00\x00\x00\x00\x00\x40\x00\x00\x80"),
        file(1, 32, "\x00\x00\x00\x00\x00\x00\x00\x40\x00\x00\x00\x80"),
        file(3, 32, "\x00\x00\x00\x00\x00\x00\x00\x3f\x00\x00\x80\xbf"),
        file(3, 64, @as([8]u8, @splat(0)) ++ "\x00\x00\x00\x00\x00\x00\xe0\x3f" ++ "\x00\x00\x00\x00\x00\x00\xf0\xbf"),
    }) |bytes| {
        const s = try read(gpa, bytes);
        defer s.deinit(gpa);
        try testing.expectEqualSlices(f32, &.{ 0, 0.5, -1 }, s.samples);
    }
    try testing.expectError(error.UnsupportedSound, read(gpa, file(2, 4, "")));
    try testing.expectError(error.InvalidSound, read(gpa, "RIFF"));
}
