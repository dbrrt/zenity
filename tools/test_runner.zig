//! Runs a share of the tests, so that `zig build` can run several shares at once: `--part=1/4` runs
//! the tests 1, 5, 9 and so on. Speaks the protocol of `zig build` only.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Status = std.zig.Server.Message.TestResults.Status;

pub const std_options: std.Options = .{ .logFn = log };

var logged_errors: usize = 0;
var part: usize = 0;
var parts: usize = 1;

pub fn main(init: std.process.Init.Minimal) !void {
    var arguments: [8192]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&arguments);
    var listens = false;
    for ((try init.args.toSlice(fixed.allocator()))[1..]) |arg| {
        if (std.mem.eql(u8, arg, "--listen=-")) {
            listens = true;
        } else if (std.mem.cutPrefix(u8, arg, "--seed=")) |seed| {
            testing.random_seed = try std.fmt.parseUnsigned(u32, seed, 0);
        } else if (std.mem.cutPrefix(u8, arg, "--part=")) |share| {
            const slash = std.mem.indexOfScalar(u8, share, '/') orelse return error.InvalidArguments;
            part = try std.fmt.parseUnsigned(usize, share[0..slash], 10);
            parts = try std.fmt.parseUnsigned(usize, share[slash + 1 ..], 10);
            if (part >= parts) return error.InvalidArguments;
        } else if (!std.mem.startsWith(u8, arg, "--cache-dir=")) return error.InvalidArguments;
    }
    if (!listens) return error.OnlyForZigBuild;

    const io = std.Io.Threaded.global_single_threaded.io();
    var in_buffer: [4096]u8 = undefined;
    var out_buffer: [4096]u8 = undefined;
    var in: std.Io.File.Reader = .initStreaming(.stdin(), io, &in_buffer);
    var out: std.Io.File.Writer = .initStreaming(.stdout(), io, &out_buffer);
    var server: std.zig.Server = .{ .in = &in.interface, .out = &out.interface };
    try server.serveStringMessage(.zig_version, builtin.zig_version_string);
    while (true) switch ((try server.receiveMessage()).tag) {
        .exit => std.process.exit(0),
        .query_test_metadata => try sendNames(&server),
        .run_test => {
            const index = try server.receiveBody_u32();
            try server.serveStringMessage(.test_started, &.{});
            const status, const leaks = run(init, builtin.test_functions[index * parts + part]);
            try server.serveTestResults(.{ .index = index, .flags = .{
                .status = status,
                .fuzz = false,
                .log_err_count = std.math.lossyCast(@FieldType(std.zig.Server.Message.TestResults.Flags, "log_err_count"), logged_errors),
                .leak_count = std.math.lossyCast(@FieldType(std.zig.Server.Message.TestResults.Flags, "leak_count"), leaks),
            } });
        },
        else => return error.UnsupportedMessage,
    };
}

fn sendNames(server: *std.zig.Server) !void {
    const gpa = std.heap.page_allocator;
    var strings: std.ArrayList(u8) = .empty;
    defer strings.deinit(gpa);
    // Zero stands for no string.
    try strings.append(gpa, 0);
    var names: std.ArrayList(u32) = .empty;
    defer names.deinit(gpa);
    var i = part;
    while (i < builtin.test_functions.len) : (i += parts) {
        try names.append(gpa, @intCast(strings.items.len));
        try strings.appendSlice(gpa, builtin.test_functions[i].name);
        try strings.append(gpa, 0);
    }
    const panics = try gpa.alloc(u32, names.items.len);
    defer gpa.free(panics);
    @memset(panics, 0);
    try server.serveTestMetadata(.{ .names = names.items, .expected_panic_msgs = panics, .string_bytes = strings.items });
}

fn run(init: std.process.Init.Minimal, one: std.builtin.TestFn) struct { Status, usize } {
    testing.environ = init.environ;
    testing.allocator_instance = .init(std.heap.page_allocator, .{
        .canary = 0xc3a701ba,
        .check_write_after_free = true,
    });
    testing.io_instance = .init(testing.allocator, .{ .argv0 = .init(init.args), .environ = init.environ });
    logged_errors = 0;
    const status: Status = if (one.func()) |_| .pass else |err| switch (err) {
        error.SkipZigTest => .skip,
        else => status: {
            if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
            break :status .fail;
        },
    };
    testing.io_instance.deinit();
    const leaks = testing.allocator_instance.deinit();
    return .{ status, leaks };
}

fn log(comptime level: std.log.Level, comptime scope: @EnumLiteral(), comptime format: []const u8, args: anytype) void {
    if (level == .err) logged_errors +|= 1;
    if (@backingInt(level) <= @backingInt(testing.log_level)) std.debug.print("[" ++ @tagName(scope) ++ "] (" ++ @tagName(level) ++ "): " ++ format ++ "\n", args);
}
