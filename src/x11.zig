//! Windows on Linux and other systems with an X server, spoken to directly over its local socket.
//! They show what the CPU renderer draws, and fill an `Input`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Framebuffer = @import("Framebuffer.zig");
const Input = @import("Input.zig");

pub const Options = struct {
    title: []const u8 = "zenity",
    width: u16 = 1280,
    height: u16 = 720,
};

pub const Error = error{
    /// The variable DISPLAY is not set, or names a server on another computer.
    NoDisplay,
    /// The server did not let the program in.
    DisplayRefused,
    /// The server does not show 24-bit colours in the usual way.
    UnsupportedDisplay,
    /// The server sent something unexpected, or complained about a request.
    DisplayError,
} || Allocator.Error || Io.Reader.Error || Io.Writer.Error;

pub const Window = struct {
    gpa: Allocator,
    /// The current size, which the user can change.
    width: u16,
    height: u16,
    input: Input = .{},
    /// Whether the user wants the window to close.
    closed: bool = false,

    io: Io = undefined,
    stream: ?Io.net.Stream = null,
    stream_reader: Io.net.Stream.Reader = undefined,
    stream_writer: Io.net.Stream.Writer = undefined,
    buffers: [2][64 * 1024]u8 = undefined,
    reader: *Io.Reader,
    writer: *Io.Writer,

    server: Server = undefined,
    next_id: u32 = 0,
    window: u32 = 0,
    context: u32 = 0,
    /// A cursor that shows nothing.
    no_cursor: u32 = 0,
    protocols: u32 = 0,
    delete_window: u32 = 0,
    keysyms: []u32 = &.{},
    keysyms_per_key: usize = 0,
    /// What arrived while waiting for an answer.
    pending: std.ArrayList([32]u8) = .empty,
    /// A key that went up. If it goes down again at the same moment, it is only repeated.
    released: ?struct { code: u8, time: u32 } = null,
    pointer: ?[2]i16 = null,
    wants_pointer: bool = false,
    /// Whether the pointer was put back to the middle, and the news of that is still to come.
    warped: bool = false,

    /// Opens a window on the display that the environment names. Close it with `close`.
    pub fn open(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, options: Options) !*Window {
        const display = Display.parse(env.get("DISPLAY") orelse return error.NoDisplay) orelse return error.NoDisplay;
        var path: [64]u8 = undefined;
        const address = try Io.net.UnixAddress.init(std.fmt.bufPrint(&path, "/tmp/.X11-unix/X{d}", .{display.number}) catch unreachable);
        const cookie = findCookie(gpa, io, env, display.number);

        const w = try gpa.create(Window);
        errdefer gpa.destroy(w);
        const stream = try address.connect(io);
        errdefer stream.close(io);
        w.* = .{ .gpa = gpa, .width = @max(1, options.width), .height = @max(1, options.height), .reader = undefined, .writer = undefined, .io = io, .stream = stream };
        w.stream_reader = stream.reader(io, &w.buffers[0]);
        w.stream_writer = stream.writer(io, &w.buffers[1]);
        w.reader = &w.stream_reader.interface;
        w.writer = &w.stream_writer.interface;
        errdefer w.release();
        try w.start(display.screen, cookie, options.title);
        try w.send(8, 0, .{w.window});
        try w.writer.flush();
        return w;
    }

    pub fn close(w: *Window) void {
        w.release();
        // The server cleans up after programs that leave.
        if (w.stream) |s| s.close(w.io);
        w.gpa.destroy(w);
    }

    fn release(w: *Window) void {
        w.gpa.free(w.keysyms);
        w.pending.deinit(w.gpa);
    }

    /// Everything up to showing the window.
    fn start(w: *Window, screen: usize, cookie: ?[16]u8, title: []const u8) Error!void {
        const name = "MIT-MAGIC-COOKIE-1";
        try w.writer.writeAll(&.{ 'l', 0, 11, 0, 0, 0, if (cookie != null) name.len else 0, 0, if (cookie != null) 16 else 0, 0, 0, 0 });
        if (cookie) |c| try w.writer.writeAll(name ++ "\x00\x00" ++ c);
        try w.writer.flush();
        w.server = try .read(w.gpa, w.reader, screen);

        w.window = w.newId();
        w.context = w.newId();
        const events = 0x1 | 0x2 | 0x4 | 0x8 | 0x40 | 0x8000 | 0x20000 | 0x200000;
        // The corner stays where it is while the size changes, which flickers less.
        try w.send(1, w.server.depth, .{ w.window, w.server.root, @as(u32, 0), w.width, w.height, @as(u16, 0), @as(u16, 1), w.server.visual, @as(u32, 0x810), @as(u32, 1), @as(u32, events) });
        try w.send(55, 0, .{ w.context, w.window, @as(u32, 0) });

        const string = 31;
        try w.setProperty(39, string, title);
        try w.setProperty(67, string, "zenity\x00zenity\x00");
        try w.setProperty(try w.atom("_NET_WM_NAME"), try w.atom("UTF8_STRING"), title);
        w.protocols = try w.atom("WM_PROTOCOLS");
        w.delete_window = try w.atom("WM_DELETE_WINDOW");
        try w.send(18, 0, .{ w.window, w.protocols, @as(u32, 4), @as(u32, 32), @as(u32, 1), w.delete_window });

        const dot = w.newId();
        const dot_context = w.newId();
        w.no_cursor = w.newId();
        try w.send(53, 1, .{ dot, w.window, @as(u16, 1), @as(u16, 1) });
        try w.send(55, 0, .{ dot_context, dot, @as(u32, 0) });
        try w.send(72, 0, .{ dot, dot_context, @as(u16, 1), @as(u16, 1), @as(u32, 0), @as(u8, 0), @as(u8, 1), @as(u16, 0), @as(u32, 0) });
        try w.send(93, 0, .{ w.no_cursor, dot, dot, @as(u64, 0), @as(u32, 0), @as(u32, 0) });
        try w.readKeyboard();
    }

    fn newId(w: *Window) u32 {
        // The server says which bits a program may choose.
        const step = w.server.id_mask & (~w.server.id_mask +% 1);
        w.next_id += step;
        return w.server.id_base | w.next_id;
    }

    /// Sends a request whose content are integers and bytes.
    fn send(w: *Window, opcode: u8, detail: u8, content: anytype) Io.Writer.Error!void {
        var size: usize = 4;
        inline for (content) |c| size += if (@typeInfo(@TypeOf(c)) == .int) @sizeOf(@TypeOf(c)) else c.len;
        try w.writer.writeAll(&.{ opcode, detail });
        try w.writer.writeInt(u16, @intCast(std.mem.alignForward(usize, size, 4) / 4), .little);
        inline for (content) |c| if (@typeInfo(@TypeOf(c)) == .int)
            try w.writer.writeInt(@TypeOf(c), c, .little)
        else
            try w.writer.writeAll(c);
        try w.writer.splatByteAll(0, std.mem.alignForward(usize, size, 4) - size);
    }

    fn setProperty(w: *Window, property: u32, kind: u32, text: []const u8) Io.Writer.Error!void {
        const part = text[0..@min(text.len, 1024)];
        try w.send(18, 0, .{ w.window, property, kind, @as(u32, 8), @as(u32, @intCast(part.len)), part });
    }

    fn atom(w: *Window, name: []const u8) Error!u32 {
        try w.send(16, 0, .{ @as(u16, @intCast(name.len)), @as(u16, 0), name });
        const answer = try w.wait();
        return int(u32, &answer, 8);
    }

    /// Waits for the answer to the last request, and keeps everything else for later. What does not
    /// fit into 32 bytes is left in the reader.
    fn wait(w: *Window) Error![32]u8 {
        try w.writer.flush();
        while (true) {
            const packet = (try w.reader.takeArray(32)).*;
            switch (packet[0]) {
                0 => return error.DisplayError,
                1 => return packet,
                else => {
                    try w.skipRest(packet);
                    try w.pending.append(w.gpa, packet);
                },
            }
        }
    }

    /// Only answers, and events of one kind that nobody asked for, are longer.
    fn skipRest(w: *Window, packet: [32]u8) Io.Reader.Error!void {
        if (packet[0] & 0x7f == 35) try w.reader.discardAll64(4 * @as(u64, int(u32, &packet, 4)));
    }

    fn readKeyboard(w: *Window) Error!void {
        const count = w.server.max_key - w.server.min_key + 1;
        try w.send(101, 0, .{ w.server.min_key, count, @as(u16, 0) });
        const answer = try w.wait();
        const len = int(u32, &answer, 4);
        const per_key: usize = answer[1];
        if (len != per_key * count) return error.DisplayError;
        const keysyms = try w.gpa.alloc(u32, len);
        errdefer w.gpa.free(keysyms);
        for (keysyms) |*k| k.* = try w.reader.takeInt(u32, .little);
        w.gpa.free(w.keysyms);
        w.keysyms = keysyms;
        w.keysyms_per_key = per_key;
    }

    /// Shows a picture from the top left corner of the window. What does not fit is not shown.
    pub fn present(w: *Window, fb: Framebuffer) Error!void {
        if (fb.width > std.math.maxInt(u16) or fb.height > std.math.maxInt(u16)) return;
        const width: u16 = @intCast(@min(fb.width, w.width));
        const height: usize = @min(fb.height, w.height);
        // Requests have a limited size.
        const most = @max(1, (@as(usize, w.server.max_request) * 4 - 24) / (4 * @as(usize, width)));
        var y: usize = 0;
        while (y < height) {
            const rows = @min(most, height - y);
            try w.writer.writeAll(&.{ 72, 2 });
            try w.writer.writeInt(u16, @intCast(6 + rows * width), .little);
            for ([_]u32{ w.window, w.context }) |id| try w.writer.writeInt(u32, id, .little);
            for ([_]u16{ width, @intCast(rows), 0, @intCast(y) }) |v| try w.writer.writeInt(u16, v, .little);
            try w.writer.writeAll(&.{ 0, w.server.depth, 0, 0 });
            for (y..y + rows) |row| for (fb.pixels[row * fb.width ..][0..width]) |p| {
                try w.writer.writeAll(&.{ p[2], p[1], p[0], 255 });
            };
            y += rows;
        }
        try w.writer.flush();
    }

    /// Hides the pointer and lets it move without end from the next click on, until the user presses
    /// Escape or goes to another window. `Input.pointer_captured` tells when it is so.
    pub fn capturePointer(w: *Window, wanted: bool) Error!void {
        w.wants_pointer = wanted;
        if (!wanted) try w.freePointer();
    }

    fn holdPointer(w: *Window) Error!void {
        const events = 0x4 | 0x8 | 0x40;
        try w.send(26, 1, .{ w.window, @as(u16, events), @as(u8, 1), @as(u8, 1), w.window, w.no_cursor, @as(u32, 0) });
        const answer = try w.wait();
        // Another program may have it.
        if (answer[1] != 0) return;
        w.input.handle(.{ .pointer_captured = true });
        try w.centerPointer();
    }

    fn freePointer(w: *Window) Error!void {
        if (!w.input.pointer_captured) return;
        try w.send(27, 0, .{@as(u32, 0)});
        try w.writer.flush();
        w.warped = false;
        w.input.handle(.{ .pointer_captured = false });
    }

    fn center(w: *const Window) [2]i16 {
        return .{ @intCast(@min(w.width / 2, std.math.maxInt(i16))), @intCast(@min(w.height / 2, std.math.maxInt(i16))) };
    }

    fn centerPointer(w: *Window) Error!void {
        const c = w.center();
        if (w.warped or std.meta.eql(w.pointer, c)) return;
        try w.send(41, 0, .{ @as(u32, 0), w.window, @as(u64, 0), c[0], c[1] });
        w.warped = true;
    }

    /// Takes in what has happened since the last call, without waiting. Call it once each frame,
    /// before looking at `input` and the size.
    pub fn poll(w: *Window) (Error || std.posix.PollError)!void {
        w.input.endFrame();
        while (true) {
            // Handling an event can add others.
            while (w.pending.items.len > 0) {
                const packet = w.pending.orderedRemove(0);
                try w.handle(packet);
            }
            if (w.reader.bufferedLen() < 32) {
                if (!try w.ready()) break;
                try w.reader.fillMore();
                continue;
            }
            const packet = (try w.reader.takeArray(32)).*;
            try w.skipRest(packet);
            try w.handle(packet);
        }
        try w.releaseKey();
        if (w.input.pointer_captured) try w.centerPointer();
        try w.writer.flush();
    }

    fn ready(w: *Window) std.posix.PollError!bool {
        const stream = w.stream orelse return false;
        var fds = [_]std.posix.pollfd{.{ .fd = stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        return try std.posix.poll(&fds, 0) > 0;
    }

    fn releaseKey(w: *Window) Error!void {
        const r = w.released orelse return;
        w.released = null;
        if (placeOf(r.code)) |key| w.input.handle(.{ .key = .{ .key = key, .down = false } });
    }

    fn handle(w: *Window, packet: [32]u8) Error!void {
        const time = int(u32, &packet, 4);
        const detail = packet[1];
        const kind = packet[0] & 0x7f;
        if (w.released) |r| {
            const repeated = kind == 2 and r.code == detail and r.time == time;
            if (repeated) w.released = null else try w.releaseKey();
        }
        switch (kind) {
            0 => return error.DisplayError,
            2 => {
                if (placeOf(detail)) |key| {
                    if (key == .Escape) try w.freePointer();
                    w.input.handle(.{ .key = .{ .key = key, .down = true } });
                }
                const state = int(u16, &packet, 28);
                // Shortcuts are not text.
                const shortcut = state & (0x4 | 0x8 | 0x40) != 0;
                if (!shortcut) if (characterOf(w.keysymOf(detail, state))) |c| w.input.handle(.{ .text = c });
            },
            3 => w.released = .{ .code = detail, .time = time },
            4, 5 => {
                try w.movePointer(.{ int(i16, &packet, 24), int(i16, &packet, 26) });
                const down = kind == 4;
                const notch = 100;
                switch (detail) {
                    1, 2, 3, 8, 9 => {
                        const button: Input.Button = switch (detail) {
                            1 => .left,
                            2 => .middle,
                            3 => .right,
                            8 => .back,
                            else => .forward,
                        };
                        w.input.handle(.{ .button = .{ .button = button, .down = down } });
                        if (down and w.wants_pointer and !w.input.pointer_captured) try w.holdPointer();
                    },
                    // The wheel counts as buttons too.
                    4 => if (down) w.input.handle(.{ .wheel = .{ 0, -notch } }),
                    5 => if (down) w.input.handle(.{ .wheel = .{ 0, notch } }),
                    6 => if (down) w.input.handle(.{ .wheel = .{ -notch, 0 } }),
                    7 => if (down) w.input.handle(.{ .wheel = .{ notch, 0 } }),
                    else => {},
                }
            },
            6 => try w.movePointer(.{ int(i16, &packet, 24), int(i16, &packet, 26) }),
            10 => {
                try w.freePointer();
                w.input.handle(.focus_lost);
            },
            17 => w.closed = true,
            22 => if (int(u32, &packet, 8) == w.window) {
                w.width = @max(1, int(u16, &packet, 20));
                w.height = @max(1, int(u16, &packet, 22));
            },
            33 => if (int(u32, &packet, 8) == w.protocols and int(u32, &packet, 12) == w.delete_window) {
                w.closed = true;
            },
            // Another keyboard, or another language.
            34 => if (packet[4] != 2) try w.readKeyboard(),
            else => {},
        }
    }

    fn movePointer(w: *Window, to: [2]i16) Error!void {
        const from = w.pointer orelse to;
        w.pointer = to;
        const back = w.warped and std.meta.eql(to, w.center());
        if (back) w.warped = false;
        const movement: [2]f32 = if (back) .{ 0, 0 } else .{ @floatFromInt(@as(i32, to[0]) - from[0]), @floatFromInt(@as(i32, to[1]) - from[1]) };
        w.input.handle(.{ .pointer = .{ .position = .{ @floatFromInt(to[0]), @floatFromInt(to[1]) }, .movement = movement } });
    }

    /// What a key means with the modifiers that are held.
    fn keysymOf(w: *const Window, code: u8, state: u16) u32 {
        if (code < w.server.min_key or w.keysyms_per_key == 0) return 0;
        const all = w.keysyms[(@as(usize, code) - w.server.min_key) * w.keysyms_per_key ..][0..w.keysyms_per_key];
        // Two levels for each of two layouts, then two more levels for the first one.
        const first: usize = if (state & 0x80 != 0) 4 else if (state & 0x2000 != 0) 2 else 0;
        const pair: [2]u32 = if (first + 1 < all.len and all[first] != 0) all[first..][0..2].* else .{ all[0], if (all.len > 1) all[1] else 0 };
        const upper = if (pair[1] != 0) pair[1] else pair[0];
        const shift = state & 0x1 != 0;
        const caps = state & 0x2 != 0;
        const num = state & 0x10 != 0;
        if (upper >= 0xff80 and upper <= 0xffbd) return if (num != shift) upper else pair[0];
        // Not so for keys such as the German one with ß and a question mark.
        const letter = isLetter(characterOf(pair[0]) orelse 0) and isLetter(characterOf(upper) orelse 0);
        return if (shift != (caps and letter)) upper else pair[0];
    }
};

fn isLetter(c: u21) bool {
    return (c < 128 and std.ascii.isAlphabetic(@intCast(c))) or (c >= 0xc0 and c != 0xd7 and c != 0xf7);
}

/// The character of a key's meaning, if it has one.
fn characterOf(keysym: u32) ?u21 {
    return switch (keysym) {
        0x20...0x7e, 0xa0...0xff => @intCast(keysym),
        0x20ac => 0x20ac,
        0x0100_0100...0x0110_ffff => if (std.unicode.utf8ValidCodepoint(@intCast(keysym - 0x0100_0000))) @intCast(keysym - 0x0100_0000) else null,
        // Keys of the number pad.
        0xffaa...0xffb9 => @intCast(keysym - 0xff80),
        else => null,
    };
}

/// Servers on Linux count keys as the kernel does, plus 8.
fn placeOf(code: u8) ?Input.Key {
    return switch (code) {
        9 => .Escape,
        inline 10...18 => |c| @fromBackingInt(@intCast(@backingInt(Input.Key.Digit1) + c - 10)),
        19 => .Digit0,
        20 => .Minus,
        21 => .Equal,
        22 => .Backspace,
        23 => .Tab,
        24...35, 38...49, 51...61 => std.meta.stringToEnum(Input.Key, switch (code) {
            inline 24...33 => |c| "Key" ++ "QWERTYUIOP"[c - 24 ..][0..1],
            34 => "BracketLeft",
            35 => "BracketRight",
            inline 38...46 => |c| "Key" ++ "ASDFGHJKL"[c - 38 ..][0..1],
            47 => "Semicolon",
            48 => "Quote",
            49 => "Backquote",
            51 => "Backslash",
            inline 52...58 => |c| "Key" ++ "ZXCVBNM"[c - 52 ..][0..1],
            59 => "Comma",
            60 => "Period",
            61 => "Slash",
            else => unreachable,
        }),
        36 => .Enter,
        37 => .ControlLeft,
        50 => .ShiftLeft,
        62 => .ShiftRight,
        63 => .NumpadMultiply,
        64 => .AltLeft,
        65 => .Space,
        66 => .CapsLock,
        inline 67...76 => |c| @fromBackingInt(@intCast(@backingInt(Input.Key.F1) + c - 67)),
        79 => .Numpad7,
        80 => .Numpad8,
        81 => .Numpad9,
        82 => .NumpadSubtract,
        83 => .Numpad4,
        84 => .Numpad5,
        85 => .Numpad6,
        86 => .NumpadAdd,
        87 => .Numpad1,
        88 => .Numpad2,
        89 => .Numpad3,
        90 => .Numpad0,
        91 => .NumpadDecimal,
        94 => .IntlBackslash,
        95 => .F11,
        96 => .F12,
        104 => .NumpadEnter,
        105 => .ControlRight,
        106 => .NumpadDivide,
        108 => .AltRight,
        110 => .Home,
        111 => .ArrowUp,
        112 => .PageUp,
        113 => .ArrowLeft,
        114 => .ArrowRight,
        115 => .End,
        116 => .ArrowDown,
        117 => .PageDown,
        118 => .Insert,
        119 => .Delete,
        133 => .MetaLeft,
        134 => .MetaRight,
        else => null,
    };
}

fn int(comptime T: type, bytes: []const u8, at: usize) T {
    return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .little);
}

const Display = struct {
    number: u16,
    screen: usize = 0,

    /// Such as ":0" or ":1.0", for a server on this computer.
    fn parse(name: []const u8) ?Display {
        const colon = std.mem.lastIndexOfScalar(u8, name, ':') orelse return null;
        if (colon != 0 and !std.mem.eql(u8, name[0..colon], "unix")) return null;
        const rest = name[colon + 1 ..];
        const dot = std.mem.indexOfScalar(u8, rest, '.') orelse rest.len;
        return .{
            .number = std.fmt.parseInt(u16, rest[0..dot], 10) catch return null,
            .screen = if (dot < rest.len) std.fmt.parseInt(u16, rest[dot + 1 ..], 10) catch return null else 0,
        };
    }
};

/// What the server says about itself.
const Server = struct {
    id_base: u32,
    id_mask: u32,
    /// In units of 4 bytes.
    max_request: u16,
    min_key: u8,
    max_key: u8,
    root: u32,
    visual: u32,
    depth: u8,

    fn read(gpa: Allocator, reader: *Io.Reader, screen: usize) Error!Server {
        const head = (try reader.takeArray(8)).*;
        const body = try gpa.alloc(u8, 4 * @as(usize, int(u16, &head, 6)));
        defer gpa.free(body);
        try reader.readSliceAll(body);
        if (head[0] != 1) return error.DisplayRefused;
        return parse(body, screen) orelse error.UnsupportedDisplay;
    }

    /// Null if it is too short, or has no usual colours.
    fn parse(body: []const u8, screen: usize) ?Server {
        if (body.len < 32) return null;
        var s: Server = .{
            .id_base = int(u32, body, 4),
            .id_mask = int(u32, body, 8),
            .max_request = int(u16, body, 18),
            .min_key = body[26],
            .max_key = body[27],
            .root = undefined,
            .visual = undefined,
            .depth = undefined,
        };
        if (s.id_mask == 0 or s.max_request < 4096 or s.max_key < s.min_key or (s.min_key == 0 and s.max_key == 255)) return null;
        // Pictures must be in this computer's order of bytes.
        if (body[22] != 0) return null;
        const formats: usize = body[21];
        var at = 32 + std.mem.alignForward(usize, int(u16, body, 16), 4);
        const formats_at = at;
        at += 8 * formats;
        if (screen >= body[20]) return null;
        for (0..screen + 1) |i| {
            if (at + 40 > body.len) return null;
            s.root = int(u32, body, at);
            s.visual = int(u32, body, at + 32);
            s.depth = body[at + 38];
            const depths = body[at + 39];
            at += 40;
            for (0..depths) |_| {
                if (at + 8 > body.len) return null;
                const visuals: usize = int(u16, body, at + 2);
                at += 8;
                if (at + 24 * visuals > body.len) return null;
                for (0..visuals) |k| {
                    const v = body[at + 24 * k ..][0..24];
                    if (i != screen or int(u32, v, 0) != s.visual) continue;
                    const usual = v[4] == 4 and int(u32, v, 8) == 0xff0000 and int(u32, v, 12) == 0xff00 and int(u32, v, 16) == 0xff;
                    if (!usual) return null;
                    for (0..formats) |f| {
                        const format = body[formats_at + 8 * f ..][0..8];
                        if (format[0] == s.depth and format[1] == 32 and format[2] == 32) return s;
                    }
                    return null;
                }
                at += 24 * visuals;
            }
        }
        return null;
    }
};

/// The secret that lets programs of the same user in. Some servers work without.
fn findCookie(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, number: u16) ?[16]u8 {
    var path_buffer: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = env.get("XAUTHORITY") orelse std.fmt.bufPrint(&path_buffer, "{s}/.Xauthority", .{env.get("HOME") orelse return null}) catch return null;
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1 << 20)) catch return null;
    defer gpa.free(bytes);
    var host: [std.posix.HOST_NAME_MAX]u8 = undefined;
    return readCookie(bytes, number, std.posix.gethostname(&host) catch "");
}

/// Prefers entries for this computer, since the file can have some for others.
fn readCookie(bytes: []const u8, number: u16, host: []const u8) ?[16]u8 {
    var r: Io.Reader = .fixed(bytes);
    var other: ?[16]u8 = null;
    while (true) {
        const family = r.takeInt(u16, .big) catch return other;
        var parts: [4][]const u8 = undefined;
        for (&parts) |*p| p.* = r.take(r.takeInt(u16, .big) catch return other) catch return other;
        const address, const display, const name, const data = parts;
        if (!std.mem.eql(u8, name, "MIT-MAGIC-COOKIE-1") or data.len != 16) continue;
        if (display.len > 0 and (std.fmt.parseInt(u16, display, 10) catch continue) != number) continue;
        const any = 0xffff;
        const local = 0x100;
        if (family == any or (family == local and std.mem.eql(u8, address, host))) return data[0..16].*;
        if (other == null) other = data[0..16].*;
    }
}

const testing = std.testing;

/// Puts together what a server sends.
const Recording = struct {
    out: Io.Writer.Allocating,

    fn init() !Recording {
        var r: Recording = .{ .out = .init(testing.allocator) };
        errdefer r.out.deinit();
        const o = &r.out.writer;
        // Accepted, with 32 + 4 + 8 + 40 + 8 + 24 bytes to come.
        try o.writeAll(&.{ 1, 0, 11, 0, 0, 0, 29, 0 });
        for ([_]u32{ 1, 0x600000, 0x1fffff, 256 }) |v| try o.writeInt(u32, v, .little);
        try o.writeAll(&.{ 3, 0, 0xff, 0xff, 1, 1, 0, 0, 32, 32, 8, 255, 0, 0, 0, 0 });
        try o.writeAll("abc\x00");
        try o.writeAll(&.{ 24, 32, 32, 0, 0, 0, 0, 0 });
        for ([_]u32{ 77, 1, 0, 0, 0, 0, 0, 0, 33 }) |v| try o.writeInt(u32, v, .little);
        try o.writeAll(&.{ 0, 0, 24, 1 });
        try o.writeAll(&.{ 24, 0, 1, 0, 0, 0, 0, 0 });
        for ([_]u32{ 33, 4 | 8 << 8, 0xff0000, 0xff00, 0xff, 0 }) |v| try o.writeInt(u32, v, .little);
        // Names get the numbers 101 to 104.
        for (101..105) |v| try r.answer(0, 0, @intCast(v));
        // German keys: q with @, ß with ?, the number 7 and the one of the pad.
        try r.answer(6, 6 * 248, 0);
        for (8..256) |code| {
            const keysyms: [6]u32 = switch (code) {
                24 => .{ 'q', 'Q', 'q', 'Q', '@', 0x7d9 },
                20 => .{ 0xdf, '?', 0xdf, '?', '\\', 0xbf },
                16 => .{ '7', '/', '7', '/', '{', 0 },
                26 => .{ 'e', 'E', 'e', 'E', 0x20ac, 0 },
                79 => .{ 0xff95, 0xffb7, 0xff95, 0xffb7, 0, 0 },
                else => @splat(0),
            };
            for (keysyms) |k| try o.writeInt(u32, k, .little);
        }
        return r;
    }

    fn answer(r: *Recording, detail: u8, len: u32, value: u32) !void {
        const o = &r.out.writer;
        try o.writeAll(&.{ 1, detail, 0, 0 });
        try o.writeInt(u32, len, .little);
        try o.writeInt(u32, value, .little);
        try o.splatByteAll(0, 20);
    }

    const Event = struct { kind: u8, detail: u8 = 0, time: u32 = 0, at: [2]i16 = .{ 0, 0 }, state: u16 = 0 };

    fn event(r: *Recording, e: Event) !void {
        const o = &r.out.writer;
        try o.writeAll(&.{ e.kind, e.detail, 0, 0 });
        try o.writeInt(u32, e.time, .little);
        try o.splatByteAll(0, 16);
        for (e.at) |v| try o.writeInt(i16, v, .little);
        try o.writeInt(u16, e.state, .little);
        try o.writeAll(&.{ 1, 0 });
    }

    fn other(r: *Recording, kind: u8, values: [7]u32) !void {
        const o = &r.out.writer;
        try o.writeAll(&.{ kind, 0, 0, 0 });
        for (values) |v| try o.writeInt(u32, v, .little);
    }
};

/// Plays a recording to a window. `out` gets what the window sends.
fn play(r: *Recording, reader: *Io.Reader, out: *Io.Writer.Allocating) !Window {
    reader.* = .fixed(r.out.written());
    var w: Window = .{ .gpa = testing.allocator, .width = 100, .height = 60, .reader = reader, .writer = &out.writer };
    errdefer w.release();
    try w.start(0, @splat(7), "title");
    return w;
}

test "a window is set up, resized and closed" {
    var r: Recording = try .init();
    defer r.out.deinit();
    try r.other(22, .{ 0, 0x600001, 0, 0, 200 | 150 << 16, 0, 0 });
    try r.other(33 | 0x80, .{ 0x600001, 103, 104, 0, 0, 0, 0 });
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var reader: Io.Reader = undefined;
    var w = try play(&r, &reader, &out);
    defer w.release();
    // Every request must have the length that it says.
    var sent: Io.Reader = .fixed(out.written());
    try sent.discardAll(12 + 20 + 16);
    var first: ?u8 = null;
    while (sent.bufferedLen() > 0) {
        const head = (try sent.takeArray(4)).*;
        first = first orelse head[0];
        try sent.discardAll(4 * @as(usize, int(u16, &head, 2)) - 4);
    }
    try testing.expectEqual(1, first);
    try testing.expectEqual(0x600001, w.window);
    try w.poll();
    try testing.expect(w.width == 200 and w.height == 150 and w.closed);
}

test "pictures are sent in strips" {
    var r: Recording = try .init();
    defer r.out.deinit();
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var reader: Io.Reader = undefined;
    var w = try play(&r, &reader, &out);
    defer w.release();
    w.server.max_request = 4096;
    out.clearRetainingCapacity();
    var fb: Framebuffer = try .init(testing.allocator, 120, 50);
    defer fb.deinit(testing.allocator);
    for (fb.pixels, 0..) |*p, i| p.* = .{ @intCast(i / 120), @intCast(i % 120), 9, 255 };
    try w.present(fb);
    var sent: Io.Reader = .fixed(out.written());
    var y: usize = 0;
    while (sent.bufferedLen() > 0) {
        const head = (try sent.takeArray(24)).*;
        const rows: usize = int(u16, &head, 14);
        try testing.expect(int(u16, &head, 2) == 6 + 100 * rows and int(u16, &head, 2) <= 4096);
        try testing.expect(int(u16, &head, 12) == 100 and int(u16, &head, 18) == y);
        for (y..y + rows) |row| for (0..100) |x| {
            try testing.expectEqual([4]u8{ 9, @intCast(x), @intCast(row), 255 }, (try sent.takeArray(4)).*);
        };
        y += rows;
    }
    try testing.expectEqual(50, y);
}

test "keys, text and repeated keys" {
    var r: Recording = try .init();
    defer r.out.deinit();
    try r.event(.{ .kind = 2, .detail = 24, .time = 1 });
    // Held down: up and down at the same moment.
    try r.event(.{ .kind = 3, .detail = 24, .time = 5 });
    try r.event(.{ .kind = 2, .detail = 24, .time = 5 });
    for ([_][2]u16{ .{ 24, 0x1 }, .{ 24, 0x2 }, .{ 24, 0x3 }, .{ 24, 0x80 }, .{ 20, 0x2 }, .{ 20, 0x1 }, .{ 26, 0x80 }, .{ 16, 0x2 }, .{ 79, 0x10 }, .{ 79, 0 }, .{ 24, 0x4 } }) |k| {
        try r.event(.{ .kind = 2, .detail = @intCast(k[0]), .state = k[1] });
    }
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var reader: Io.Reader = undefined;
    var w = try play(&r, &reader, &out);
    defer w.release();
    try w.poll();
    try testing.expectEqualSlices(u21, &.{ 'q', 'q', 'Q', 'Q', 'q', '@', 0xdf, '?', 0x20ac, '7', '7' }, w.input.text());
    try testing.expect(w.input.keys.contains(.KeyQ) and w.input.keys.contains(.Numpad7) and w.input.keys.contains(.Digit7));
    try testing.expectEqual(0, w.input.keys_released.count());
    try w.handle(.{ 3, 24 } ++ @as([30]u8, @splat(0)));
    try w.poll();
    try testing.expect(!w.input.keys.contains(.KeyQ));
    try w.handle(.{10} ++ @as([31]u8, @splat(0)));
    try testing.expectEqual(0, w.input.keys.count());
}

test "every place has one key" {
    var seen: std.EnumSet(Input.Key) = .empty;
    for (0..256) |code| if (placeOf(@intCast(code))) |key| {
        try testing.expect(!seen.contains(key));
        seen.insert(key);
    };
    try testing.expectEqual(std.enums.values(Input.Key).len, seen.count());
    try testing.expectEqual(.KeyW, placeOf(25).?);
    try testing.expectEqual(.F10, placeOf(76).?);
    try testing.expectEqual(.Digit9, placeOf(18).?);
}

test "the mouse, and a captured pointer" {
    var r: Recording = try .init();
    defer r.out.deinit();
    try r.event(.{ .kind = 6, .at = .{ 10, 20 } });
    try r.event(.{ .kind = 6, .at = .{ 13, 18 } });
    try r.event(.{ .kind = 4, .detail = 5, .at = .{ 13, 18 } });
    try r.event(.{ .kind = 4, .detail = 3, .at = .{ 13, 18 } });
    // The answer to holding the pointer comes after an event that was on its way.
    try r.event(.{ .kind = 6, .at = .{ 14, 18 } });
    try r.answer(0, 0, 0);
    // Back in the middle, and on from there.
    try r.event(.{ .kind = 6, .at = .{ 50, 30 } });
    try r.event(.{ .kind = 6, .at = .{ 45, 32 } });
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var reader: Io.Reader = undefined;
    var w = try play(&r, &reader, &out);
    defer w.release();
    try w.capturePointer(true);
    try w.poll();
    try testing.expect(w.input.pointer_captured and w.input.buttons.contains(.right));
    try testing.expectEqual([2]f32{ 0, 100 }, w.input.wheel);
    try testing.expectEqual([2]f32{ 3 + 1 - 5, -2 + 2 }, w.input.movement);
    // Escape lets it go.
    try w.handle(.{ 2, 9 } ++ @as([30]u8, @splat(0)));
    try testing.expect(!w.input.pointer_captured);
}

test "displays and secrets" {
    try testing.expectEqual(Display{ .number = 1 }, Display.parse(":1").?);
    try testing.expectEqual(Display{ .number = 12, .screen = 3 }, Display.parse("unix:12.3").?);
    for ([_][]const u8{ "", "far:0", ":", ":x", ":1.y" }) |name| try testing.expectEqual(null, Display.parse(name));

    const entry = struct {
        fn entry(comptime family: u8, comptime address: []const u8, comptime number: []const u8, comptime byte: u8) []const u8 {
            return .{ if (family == 255) 255 else 1, if (family == 255) 255 else 0, 0, address.len } ++ address ++ .{ 0, number.len } ++ number ++ .{ 0, 18 } ++ "MIT-MAGIC-COOKIE-1" ++ .{ 0, 16 } ++ @as([16]u8, @splat(byte));
        }
    }.entry;
    const bytes = comptime entry(1, "there", "1", 1) ++ entry(1, "here", "0", 2) ++ entry(1, "here", "1", 3);
    try testing.expectEqual(3, readCookie(bytes, 1, "here").?[0]);
    try testing.expectEqual(2, readCookie(bytes, 0, "here").?[0]);
    try testing.expectEqual(1, readCookie(bytes, 1, "elsewhere").?[0]);
    try testing.expectEqual(null, readCookie(bytes, 5, "here"));
    try testing.expectEqual(9, readCookie(comptime entry(255, "", "", 9), 5, "here").?[0]);
    for (0..bytes.len) |n| _ = readCookie(bytes[0..n], 1, "here");
}
