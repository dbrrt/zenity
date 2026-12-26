//! Reads JPEG images: baseline and progressive, with 8 bits per channel.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Image = @import("Image.zig");

/// The caller owns the result. Orientation tags are followed, so the picture is
/// upright. Colour profiles are ignored.
pub fn decode(gpa: Allocator, bytes: []const u8) Image.DecodeError!Image {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var d: Decoder = .{ .temp = arena.allocator(), .bytes = bytes };
    try d.readMarkers();
    const image = try d.toImage(gpa);
    if (d.orientation == 1) return image;
    defer image.deinit(gpa);
    return turned(gpa, image, d.orientation);
}

/// How a camera was held, from the Exif data of a picture. 1, which is normal, if it does not say.
fn readOrientation(data: []const u8) u8 {
    const tiff = std.mem.cutPrefix(u8, data, "Exif\x00\x00") orelse return 1;
    if (tiff.len < 8) return 1;
    const endian: std.builtin.Endian = if (std.mem.startsWith(u8, tiff, "II*\x00")) .little else if (std.mem.startsWith(u8, tiff, "MM\x00*")) .big else return 1;
    const start = std.mem.readInt(u32, tiff[4..8], endian);
    if (start > tiff.len or tiff.len - start < 2) return 1;
    const count = std.mem.readInt(u16, tiff[start..][0..2], endian);
    var entries = tiff[start + 2 ..];
    for (0..count) |_| {
        if (entries.len < 12) return 1;
        if (std.mem.readInt(u16, entries[0..2], endian) == 0x0112) {
            const value = std.mem.readInt(u16, entries[8..10], endian);
            return if (value >= 1 and value <= 8) @intCast(value) else 1;
        }
        entries = entries[12..];
    }
    return 1;
}

/// A copy of the image, turned upright.
fn turned(gpa: Allocator, image: Image, orientation: u8) Allocator.Error!Image {
    const w, const h = .{ image.width, image.height };
    const sideways = orientation >= 5;
    const out: Image = .{ .width = if (sideways) h else w, .height = if (sideways) w else h, .pixels = try gpa.alloc([4]u8, image.pixels.len) };
    for (out.pixels, 0..) |*p, i| {
        const x, const y = .{ i % out.width, i / out.width };
        const from_x, const from_y = switch (orientation) {
            2 => .{ w - 1 - x, y },
            3 => .{ w - 1 - x, h - 1 - y },
            4 => .{ x, h - 1 - y },
            5 => .{ y, x },
            6 => .{ y, h - 1 - x },
            7 => .{ w - 1 - y, h - 1 - x },
            8 => .{ w - 1 - y, x },
            else => .{ x, y },
        };
        p.* = image.pixels[from_y * w + from_x];
    }
    return out;
}

/// Where each coefficient belongs, in the order in which they are stored.
const zigzag = [64]u8{
    0,  1,  8,  16, 9,  2,  3,  10, 17, 24, 32, 25, 18, 11, 4,  5,
    12, 19, 26, 33, 40, 48, 41, 34, 27, 20, 13, 6,  7,  14, 21, 28,
    35, 42, 49, 56, 57, 50, 43, 36, 29, 22, 15, 23, 30, 37, 44, 51,
    58, 59, 52, 45, 38, 31, 39, 46, 53, 60, 61, 54, 47, 55, 62, 63,
};

const Huffman = struct {
    /// For each code of up to `fast_bits`, padded on the right: its length times 256, plus its value.
    fast: [1 << fast_bits]u16 = @splat(0),
    /// For each length, one more than the largest code, padded to 16 bits.
    end: [17]u32 = @splat(0),
    /// What to add to a code to get its place in `values`.
    offset: [17]i32 = @splat(0),
    values: [256]u8 = @splat(0),
    defined: bool = false,

    const fast_bits = 9;

    fn init(counts: *const [16]u8, values: []const u8) Image.DecodeError!Huffman {
        var h: Huffman = .{ .defined = true };
        @memcpy(h.values[0..values.len], values);
        var code: u32 = 0;
        var index: u32 = 0;
        for (counts, 1..) |count, len| {
            h.offset[len] = @as(i32, @intCast(index)) - @as(i32, @intCast(code));
            if (code + count > @as(u32, 1) << @intCast(len)) return error.InvalidImage;
            for (0..count) |_| {
                if (len <= fast_bits) {
                    const shift: u4 = @intCast(fast_bits - len);
                    const entry: u16 = @intCast(len << 8 | h.values[index]);
                    @memset(h.fast[code << shift ..][0 .. @as(usize, 1) << shift], entry);
                }
                code += 1;
                index += 1;
            }
            h.end[len] = code << @intCast(16 - len);
            code <<= 1;
        }
        return h;
    }
};

const Component = struct {
    id: u8,
    /// How many blocks each unit of the image has, across and down.
    h: u32,
    v: u32,
    quantization: u8,
    /// Size in pixels, and in blocks as stored.
    width: u32 = 0,
    height: u32 = 0,
    columns: u32 = 0,
    rows: u32 = 0,
    coefficients: [][64]i16 = &.{},
    dc_table: u8 = 0,
    ac_table: u8 = 0,
    last_dc: i32 = 0,
};

/// Reads bits until the next marker, after which it returns zeros.
const Bits = struct {
    bytes: []const u8,
    position: usize,
    buffer: u64 = 0,
    count: u32 = 0,
    /// How many of the bits in the buffer are made up.
    made_up: u32 = 0,

    fn fill(b: *Bits) void {
        while (b.count <= 56) {
            var byte: u8 = 0;
            const rest = b.bytes[b.position..];
            if (rest.len > 0 and rest[0] != 0xff) {
                byte = rest[0];
                b.position += 1;
            } else if (rest.len > 1 and rest[1] == 0) {
                byte = 0xff;
                b.position += 2;
            } else b.made_up += 8;
            b.buffer |= @as(u64, byte) << @intCast(56 - b.count);
            b.count += 8;
        }
    }

    fn peek(b: *Bits, n: u5) u32 {
        if (b.count < n) b.fill();
        return @intCast(b.buffer >> 32 >> (31 - n) >> 1);
    }

    fn skip(b: *Bits, n: u32) void {
        b.buffer <<= @intCast(n);
        b.count -= n;
    }

    fn take(b: *Bits, n: u5) u32 {
        const v = b.peek(n);
        b.skip(n);
        return v;
    }

    /// Whether more was read than there is.
    fn ranOut(b: Bits) bool {
        return b.made_up > b.count;
    }

    fn symbol(b: *Bits, h: *const Huffman) Image.DecodeError!u8 {
        const next = b.peek(16);
        const entry = h.fast[next >> (16 - Huffman.fast_bits)];
        if (entry != 0) {
            b.skip(entry >> 8);
            return @truncate(entry);
        }
        for (Huffman.fast_bits + 1..17) |len| {
            if (next >= h.end[len]) continue;
            b.skip(@intCast(len));
            const index = @as(i32, @intCast(next >> @intCast(16 - len))) + h.offset[len];
            return if (index >= 0 and index < 256) h.values[@intCast(index)] else error.InvalidImage;
        }
        return error.InvalidImage;
    }

    /// A number of `n` bits, in which small first bits stand for negative numbers.
    fn signed(b: *Bits, n: u8) Image.DecodeError!i32 {
        if (n == 0) return 0;
        if (n > 15) return error.InvalidImage;
        const v: i32 = @intCast(b.take(@intCast(n)));
        const half = @as(i32, 1) << @intCast(n - 1);
        return if (v < half) v - 2 * half + 1 else v;
    }
};

const Scan = struct {
    /// The first and last coefficient that it holds.
    first: u8,
    last: u8,
    /// Bits that came in earlier scans of the same coefficients, or 0, and the lowest bit so far.
    high: u8,
    low: u4,
    /// How many more blocks have nothing in this scan.
    empty_run: u32 = 0,
};

const Decoder = struct {
    temp: Allocator,
    bytes: []const u8,
    width: u32 = 0,
    height: u32 = 0,
    progressive: bool = false,
    components: []Component = &.{},
    max_h: u32 = 1,
    max_v: u32 = 1,
    quantization: [4]?[64]u16 = @splat(null),
    dc: [4]Huffman = @splat(.{}),
    ac: [4]Huffman = @splat(.{}),
    restart_interval: u32 = 0,
    /// Of an Adobe marker.
    color_transform: ?u8 = null,
    scans: u32 = 0,
    /// As in Exif.
    orientation: u8 = 1,

    fn readMarkers(d: *Decoder) Image.DecodeError!void {
        if (!std.mem.startsWith(u8, d.bytes, "\xff\xd8")) return error.InvalidImage;
        var at: usize = 2;
        while (true) {
            // Anything between segments is skipped.
            while (at + 1 < d.bytes.len and !(d.bytes[at] == 0xff and d.bytes[at + 1] != 0 and d.bytes[at + 1] != 0xff)) at += 1;
            if (at + 1 >= d.bytes.len) return error.InvalidImage;
            const marker = d.bytes[at + 1];
            at += 2;
            switch (marker) {
                0xd9 => return if (d.scans > 0) {} else error.InvalidImage,
                0x01, 0xd0...0xd8 => continue,
                else => {},
            }
            if (d.bytes.len - at < 2) return error.InvalidImage;
            const length = std.mem.readInt(u16, d.bytes[at..][0..2], .big);
            if (length < 2 or length > d.bytes.len - at) return error.InvalidImage;
            const data = d.bytes[at + 2 .. at + length];
            at += length;
            switch (marker) {
                0xc0, 0xc1, 0xc2 => try d.readFrame(data, marker == 0xc2),
                0xc3, 0xc5...0xc7, 0xc9...0xcb, 0xcd...0xcf => return error.UnsupportedImage,
                0xc4 => try d.readHuffman(data),
                0xdb => try d.readQuantization(data),
                0xdd => {
                    if (data.len != 2) return error.InvalidImage;
                    d.restart_interval = std.mem.readInt(u16, data[0..2], .big);
                },
                0xe1 => if (d.orientation == 1) {
                    d.orientation = readOrientation(data);
                },
                0xee => if (data.len >= 12 and std.mem.startsWith(u8, data, "Adobe")) {
                    d.color_transform = data[11];
                },
                0xda => at = try d.readScan(data, at),
                else => {},
            }
        }
    }

    fn readQuantization(d: *Decoder, segment: []const u8) Image.DecodeError!void {
        var data = segment;
        while (data.len > 0) {
            const wide = data[0] >> 4;
            const index = data[0] & 15;
            const size: usize = if (wide == 0) 64 else 128;
            if (wide > 1 or index > 3 or data.len < 1 + size) return error.InvalidImage;
            var table: [64]u16 = undefined;
            for (zigzag, 0..) |to, i| {
                table[to] = if (wide == 0) data[1 + i] else std.mem.readInt(u16, data[1 + i * 2 ..][0..2], .big);
            }
            d.quantization[index] = table;
            data = data[1 + size ..];
        }
    }

    fn readHuffman(d: *Decoder, segment: []const u8) Image.DecodeError!void {
        var data = segment;
        while (data.len > 0) {
            if (data.len < 17) return error.InvalidImage;
            const index = data[0] & 15;
            if (data[0] >> 4 > 1 or index > 3) return error.InvalidImage;
            var total: usize = 0;
            for (data[1..17]) |n| total += n;
            if (total > 256 or data.len < 17 + total) return error.InvalidImage;
            const table = if (data[0] >> 4 == 0) &d.dc[index] else &d.ac[index];
            table.* = try .init(data[1..17], data[17..][0..total]);
            data = data[17 + total ..];
        }
    }

    fn readFrame(d: *Decoder, data: []const u8, progressive: bool) Image.DecodeError!void {
        if (d.components.len > 0 or data.len < 6) return error.InvalidImage;
        if (data[0] != 8) return error.UnsupportedImage;
        d.progressive = progressive;
        d.height = std.mem.readInt(u16, data[1..3], .big);
        d.width = std.mem.readInt(u16, data[3..5], .big);
        const count = data[5];
        // The height may also be given later, which hardly any file does.
        if (d.height == 0) return error.UnsupportedImage;
        if (d.width == 0 or data.len != 6 + @as(usize, count) * 3) return error.InvalidImage;
        if (count != 1 and count != 3) return error.UnsupportedImage;
        if (d.width > Image.max_size or d.height > Image.max_size) return error.ImageTooLarge;

        const components = try d.temp.alloc(Component, count);
        for (components, 0..) |*c, i| {
            const entry = data[6 + i * 3 ..][0..3];
            c.* = .{ .id = entry[0], .h = entry[1] >> 4, .v = entry[1] & 15, .quantization = entry[2] };
            if (c.h == 0 or c.h > 4 or c.v == 0 or c.v > 4 or c.quantization > 3) return error.InvalidImage;
            // With one component, the units are single blocks whatever the file says.
            if (count == 1) c.h, c.v = .{ 1, 1 };
            d.max_h = @max(d.max_h, c.h);
            d.max_v = @max(d.max_v, c.v);
        }
        var blocks: usize = 0;
        for (components) |*c| {
            c.width = std.math.divCeil(u32, d.width * c.h, d.max_h) catch unreachable;
            c.height = std.math.divCeil(u32, d.height * c.v, d.max_v) catch unreachable;
            c.columns = d.unitsAcross() * c.h;
            c.rows = d.unitsDown() * c.v;
            blocks += @as(usize, c.columns) * c.rows;
        }
        // Every block takes at least a bit, so a short file cannot ask for much memory.
        if (blocks > d.bytes.len * 8) return error.InvalidImage;
        for (components) |*c| {
            c.coefficients = try d.temp.alloc([64]i16, @as(usize, c.columns) * c.rows);
            @memset(c.coefficients, @splat(0));
        }
        d.components = components;
    }

    fn unitsAcross(d: Decoder) u32 {
        return std.math.divCeil(u32, d.width, 8 * d.max_h) catch unreachable;
    }

    fn unitsDown(d: Decoder) u32 {
        return std.math.divCeil(u32, d.height, 8 * d.max_v) catch unreachable;
    }

    /// Returns where the scan ends.
    fn readScan(d: *Decoder, data: []const u8, start: usize) Image.DecodeError!usize {
        if (data.len < 1 or d.components.len == 0) return error.InvalidImage;
        const count = data[0];
        if (count == 0 or count > d.components.len or data.len != 4 + @as(usize, count) * 2) return error.InvalidImage;
        // Real files have about ten. More would only cost time.
        d.scans += 1;
        if (d.scans > 200) return error.InvalidImage;

        var used: [3]*Component = undefined;
        for (used[0..count], 0..) |*u, i| {
            const id, const tables = data[1 + i * 2 ..][0..2].*;
            u.* = for (d.components) |*c| {
                if (c.id == id) break c;
            } else return error.InvalidImage;
            for (used[0..i]) |other| if (other == u.*) return error.InvalidImage;
            if (tables >> 4 > 3 or tables & 15 > 3) return error.InvalidImage;
            u.*.dc_table = tables >> 4;
            u.*.ac_table = tables & 15;
        }
        const tail = data[1 + @as(usize, count) * 2 ..][0..3];
        var scan: Scan = .{ .first = 0, .last = 63, .high = 0, .low = 0 };
        if (d.progressive) {
            scan = .{ .first = tail[0], .last = tail[1], .high = tail[2] >> 4, .low = @intCast(tail[2] & 15) };
            const bits_ok = scan.low <= 13 and (scan.high == 0 or scan.high == scan.low + 1);
            const range_ok = if (scan.first == 0) scan.last == 0 else scan.first <= scan.last and scan.last <= 63 and count == 1;
            if (!bits_ok or !range_ok) return error.InvalidImage;
        }
        for (used[0..count]) |c| {
            if (scan.first == 0 and scan.high == 0 and !d.dc[c.dc_table].defined) return error.InvalidImage;
            if (scan.last > 0 and !d.ac[c.ac_table].defined) return error.InvalidImage;
        }

        // A component on its own has only the blocks that it needs.
        const alone = count == 1;
        const across = if (alone) std.math.divCeil(u32, used[0].width, 8) catch unreachable else d.unitsAcross();
        const down = if (alone) std.math.divCeil(u32, used[0].height, 8) catch unreachable else d.unitsDown();

        var bits: Bits = .{ .bytes = d.bytes, .position = start };
        for (used[0..count]) |c| c.last_dc = 0;
        var until_restart = d.restart_interval;
        for (0..down) |y| for (0..across) |x| {
            if (d.restart_interval > 0 and until_restart == 0) {
                if (bits.ranOut()) return error.InvalidImage;
                const at = bits.position;
                if (at + 1 >= d.bytes.len or d.bytes[at] != 0xff or d.bytes[at + 1] & 0xf8 != 0xd0) return error.InvalidImage;
                bits = .{ .bytes = d.bytes, .position = at + 2 };
                for (used[0..count]) |c| c.last_dc = 0;
                scan.empty_run = 0;
                until_restart = d.restart_interval;
            }
            until_restart -%= 1;
            if (alone) {
                try d.readBlock(&bits, &scan, used[0], x, y);
            } else for (used[0..count]) |c| {
                for (0..c.v) |j| for (0..c.h) |i| try d.readBlock(&bits, &scan, c, x * c.h + i, y * c.v + j);
            }
        };
        if (bits.ranOut()) return error.InvalidImage;
        return bits.position;
    }

    fn readBlock(d: *Decoder, bits: *Bits, scan: *Scan, c: *Component, x: usize, y: usize) Image.DecodeError!void {
        const block = &c.coefficients[y * c.columns + x];
        if (scan.first == 0) {
            if (scan.high > 0) {
                if (bits.take(1) == 1) block[0] |= @as(i16, 1) << scan.low;
                return;
            }
            c.last_dc +%= try bits.signed(try bits.symbol(&d.dc[c.dc_table]));
            block[0] = @truncate(c.last_dc << scan.low);
        }
        if (scan.last == 0) return;
        const table = &d.ac[c.ac_table];
        if (scan.high > 0) return refine(bits, scan, block, table);
        if (scan.empty_run > 0) {
            scan.empty_run -= 1;
            return;
        }
        var k: usize = @max(1, scan.first);
        while (k <= scan.last) : (k += 1) {
            const symbol = try bits.symbol(table);
            const zeros = symbol >> 4;
            if (symbol & 15 == 0) {
                if (zeros < 15) {
                    if (zeros > 0 and !d.progressive) return error.InvalidImage;
                    // This block and that many after it are empty from here.
                    scan.empty_run = (@as(u32, 1) << @intCast(zeros)) - 1 + if (zeros > 0) bits.take(@intCast(zeros)) else 0;
                    return;
                }
                k += 15;
                continue;
            }
            k += zeros;
            const value = try bits.signed(symbol & 15);
            if (k > scan.last) return error.InvalidImage;
            block[zigzag[k]] = @truncate(value << scan.low);
        }
    }

    /// Adds a bit to coefficients that are known roughly, and finds those that were too small.
    fn refine(bits: *Bits, scan: *Scan, block: *[64]i16, table: *const Huffman) Image.DecodeError!void {
        const bit = @as(i16, 1) << scan.low;
        var k: usize = scan.first;
        if (scan.empty_run == 0) {
            while (k <= scan.last) {
                const symbol = try bits.symbol(table);
                var zeros: u32 = symbol >> 4;
                var new: i16 = 0;
                if (symbol & 15 == 0) {
                    if (zeros < 15) {
                        scan.empty_run = (@as(u32, 1) << @intCast(zeros)) + if (zeros > 0) bits.take(@intCast(zeros)) else 0;
                        break;
                    }
                } else {
                    if (symbol & 15 != 1) return error.InvalidImage;
                    new = if (bits.take(1) == 1) bit else -bit;
                }
                while (k <= scan.last) {
                    const v = &block[zigzag[k]];
                    k += 1;
                    if (v.* != 0) {
                        refineOne(bits, v, bit);
                    } else if (zeros == 0) {
                        v.* = new;
                        break;
                    } else zeros -= 1;
                }
            }
        }
        if (scan.empty_run > 0) {
            scan.empty_run -= 1;
            while (k <= scan.last) : (k += 1) {
                const v = &block[zigzag[k]];
                if (v.* != 0) refineOne(bits, v, bit);
            }
        }
    }

    fn refineOne(bits: *Bits, v: *i16, bit: i16) void {
        if (bits.take(1) == 0 or v.* & bit != 0) return;
        v.* = if (v.* > 0) v.* +% bit else v.* -% bit;
    }

    const Row = @Vector(8, f32);

    /// Entry [u][x] is the height at x of the wave with frequency u.
    const waves: [8]Row = blk: {
        @setEvalBranchQuota(10_000);
        var out: [8]Row = undefined;
        for (0..8) |u| {
            const scale: f64 = if (u == 0) @sqrt(0.125) else 0.5;
            var row: [8]f32 = undefined;
            for (&row, 0..) |*r, x| r.* = @floatCast(scale * @cos(@as(f64, @floatFromInt((2 * x + 1) * u)) * std.math.pi / 16.0));
            out[u] = row;
        }
        break :blk out;
    };

    /// Turns coefficients into pixels.
    fn inverse(coefficients: [64]i16, quantization: [64]u16) [8]Row {
        const q: @Vector(64, f32) = @floatFromInt(@as(@Vector(64, u16), quantization));
        const all: [64]f32 = @as(@Vector(64, f32), @floatFromInt(@as(@Vector(64, i16), coefficients))) * q;
        // Along the rows, and then along the columns.
        var rows: [8]Row = undefined;
        for (&rows, 0..) |*row, v| {
            row.* = @splat(0);
            for (waves, all[v * 8 ..][0..8]) |wave, c| row.* += wave * @as(Row, @splat(c));
        }
        var out: [8]Row = @splat(@as(Row, @splat(128)));
        for (rows, waves) |row, wave| {
            const heights: [8]f32 = wave;
            for (&out, heights) |*o, height| o.* += row * @as(Row, @splat(height));
        }
        return out;
    }

    const Plane = struct {
        pixels: []u8,
        stride: usize,
        width: u32,
        height: u32,
        /// Size relative to the image.
        scale_x: f32,
        scale_y: f32,

        fn at(p: Plane, x: usize, y: usize) f32 {
            if (p.scale_x == 1 and p.scale_y == 1) return @floatFromInt(p.pixels[y * p.stride + x]);
            const px = std.math.clamp((@as(f32, @floatFromInt(x)) + 0.5) * p.scale_x - 0.5, 0, @as(f32, @floatFromInt(p.width - 1)));
            const py = std.math.clamp((@as(f32, @floatFromInt(y)) + 0.5) * p.scale_y - 0.5, 0, @as(f32, @floatFromInt(p.height - 1)));
            const x0: usize = @intFromFloat(px);
            const y0: usize = @intFromFloat(py);
            const x1 = @min(x0 + 1, p.width - 1);
            const y1 = @min(y0 + 1, p.height - 1);
            const fx = px - @floor(px);
            const top = std.math.lerp(p.value(x0, y0), p.value(x1, y0), fx);
            const bottom = std.math.lerp(p.value(x0, y1), p.value(x1, y1), fx);
            return std.math.lerp(top, bottom, py - @floor(py));
        }

        fn value(p: Plane, x: usize, y: usize) f32 {
            return @floatFromInt(p.pixels[y * p.stride + x]);
        }
    };

    fn toPlane(d: Decoder, c: Component) Image.DecodeError!Plane {
        const table = d.quantization[c.quantization] orelse return error.InvalidImage;
        const stride = c.columns * 8;
        const pixels = try d.temp.alloc(u8, @as(usize, stride) * c.rows * 8);
        for (c.coefficients, 0..) |block, i| {
            const start = i / c.columns * 8 * stride + i % c.columns * 8;
            for (inverse(block, table), 0..) |row, y| {
                const rounded: [8]u8 = @as(@Vector(8, u8), @intFromFloat(@min(@max(row + @as(Row, @splat(0.5)), @as(Row, @splat(0))), @as(Row, @splat(255)))));
                pixels[start + y * stride ..][0..8].* = rounded;
            }
        }
        return .{
            .pixels = pixels,
            .stride = stride,
            .width = c.width,
            .height = c.height,
            .scale_x = @as(f32, @floatFromInt(c.h)) / @as(f32, @floatFromInt(d.max_h)),
            .scale_y = @as(f32, @floatFromInt(c.v)) / @as(f32, @floatFromInt(d.max_v)),
        };
    }

    fn toImage(d: Decoder, gpa: Allocator) Image.DecodeError!Image {
        var planes: [3]Plane = undefined;
        for (planes[0..d.components.len], d.components) |*p, c| p.* = try d.toPlane(c);
        const out = try gpa.alloc([4]u8, @as(usize, d.width) * d.height);
        const rgb = d.components.len == 3 and if (d.color_transform) |t| t == 0 else d.components[0].id == 'R' and d.components[1].id == 'G' and d.components[2].id == 'B';
        for (out, 0..) |*o, i| {
            const x, const y = .{ i % d.width, i / d.width };
            const a = planes[0].at(x, y);
            if (d.components.len == 1) {
                const gray = toByte(a);
                o.* = .{ gray, gray, gray, 255 };
                continue;
            }
            const b, const c = .{ planes[1].at(x, y), planes[2].at(x, y) };
            o.* = if (rgb) .{ toByte(a), toByte(b), toByte(c), 255 } else .{
                toByte(a + 1.402 * (c - 128)),
                toByte(a - 0.344136 * (b - 128) - 0.714136 * (c - 128)),
                toByte(a + 1.772 * (b - 128)),
                255,
            };
        }
        return .{ .width = d.width, .height = d.height, .pixels = out };
    }

    fn toByte(v: f32) u8 {
        return @intFromFloat(@round(std.math.clamp(v, 0, 255)));
    }
};

const testing = std.testing;

const samples = .{ "full", "quarter", "progressive", "progressive_restart", "gray", "rgb" };

test "pictures look like those of the reference decoder" {
    const gpa = testing.allocator;
    inline for (samples) |name| {
        const image = try Image.decode(gpa, @embedFile("testdata/jpeg/" ++ name ++ ".jpg"));
        defer image.deinit(gpa);
        const expected = @embedFile("testdata/jpeg/" ++ name ++ ".rgb");
        try testing.expectEqual(expected.len, image.pixels.len * 3);
        var worst: u32 = 0;
        var sum: u32 = 0;
        for (image.pixels, 0..) |p, i| for (0..3) |c| {
            const difference = @abs(@as(i32, p[c]) - expected[i * 3 + c]);
            worst = @max(worst, difference);
            sum += difference;
        };
        // The reference rounds between steps, and grows small colour planes slightly differently.
        errdefer std.debug.print("{s}: worst {d}, mean {d}\n", .{ name, worst, @as(f32, @floatFromInt(sum)) / @as(f32, @floatFromInt(expected.len)) });
        try testing.expect(worst <= 3 and sum < expected.len / 2);
    }
}

fn decodeOnce(gpa: Allocator, bytes: []const u8) !void {
    (try decode(gpa, bytes)).deinit(gpa);
}

test "pictures taken sideways are turned upright" {
    const gpa = testing.allocator;
    const good = @embedFile("testdata/jpeg/rgb.jpg");
    const plain = try decode(gpa, good);
    defer plain.deinit(gpa);
    const w, const h = .{ plain.width, plain.height };
    try testing.expect(w != h);
    // Where the top left corner of the upright picture is in the file.
    const corners = [_][2]u32{ .{ 0, 0 }, .{ w - 1, 0 }, .{ w - 1, h - 1 }, .{ 0, h - 1 }, .{ 0, 0 }, .{ 0, h - 1 }, .{ w - 1, h - 1 }, .{ w - 1, 0 } };
    // And the pixel to the right of it.
    const next = [_][2]i32{ .{ 1, 0 }, .{ -1, 0 }, .{ -1, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ 0, -1 }, .{ 0, -1 }, .{ 0, 1 } };
    for (corners, next, 1..) |corner, step, orientation| for ([_]std.builtin.Endian{ .little, .big }) |endian| {
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        const o = &out.writer;
        try o.writeAll("\xff\xd8\xff\xe1");
        try o.writeInt(u16, 2 + 6 + 8 + 2 + 24, .big);
        try o.writeAll("Exif\x00\x00");
        try o.writeAll(if (endian == .little) "II*\x00" else "MM\x00*");
        try o.writeInt(u32, 8, endian);
        try o.writeInt(u16, 2, endian);
        for ([_][2]u16{ .{ 0x0100, 7 }, .{ 0x0112, @intCast(orientation) } }) |entry| {
            try o.writeInt(u16, entry[0], endian);
            try o.writeInt(u16, 3, endian);
            try o.writeInt(u32, 1, endian);
            try o.writeInt(u16, entry[1], endian);
            try o.writeInt(u16, 0, endian);
        }
        try o.writeAll(good[2..]);
        const image = try decode(gpa, out.written());
        defer image.deinit(gpa);
        try testing.expectEqual(if (orientation >= 5) .{ h, w } else .{ w, h }, .{ image.width, image.height });
        try testing.expectEqual(plain.pixels[corner[1] * w + corner[0]], image.pixels[0]);
        const x: usize = @intCast(@as(i32, @intCast(corner[0])) + step[0]);
        const y: usize = @intCast(@as(i32, @intCast(corner[1])) + step[1]);
        try testing.expectEqual(plain.pixels[y * w + x], image.pixels[1]);
    };
    // Nonsense is ignored.
    for ([_][]const u8{ "", "Exif\x00\x00", "Exif\x00\x00II*\x00\xff\xff\xff\xff", "Exif\x00\x00II*\x00\x08\x00\x00\x00\xff\xff", "Exif\x00\x00MM\x00*\x00\x00\x00\x08\x00\x01\x01\x12\x00\x03\x00\x00\x00\x01\x00\x09\x00\x00" }) |data| {
        try testing.expectEqual(1, readOrientation(data));
    }
}

test "damaged pictures never crash or leak" {
    const gpa = testing.allocator;
    try testing.checkAllAllocationFailures(gpa, decodeOnce, .{@embedFile("testdata/jpeg/progressive.jpg")});
    var prng: std.Random.DefaultPrng = .init(1);
    const random = prng.random();
    inline for (samples) |name| {
        const good = @embedFile("testdata/jpeg/" ++ name ++ ".jpg");
        var bytes = good.*;
        for (0..150) |_| {
            for (0..3) |_| bytes[random.uintLessThan(usize, bytes.len)] = random.int(u8);
            decodeOnce(gpa, &bytes) catch {};
            bytes = good.*;
        }
        for (0..good.len / 50) |i| try testing.expectError(error.InvalidImage, decode(gpa, good[0 .. i * 50]));
    }
}
