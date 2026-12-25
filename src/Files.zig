//! Finds the files that a model refers to, wherever they are kept.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const Files = @This();

context: *const anyopaque,
/// Returns the contents, allocated with `gpa`. Names use forward slashes, are relative to the model,
/// and have been checked by `read`.
readFn: *const fn (context: *const anyopaque, gpa: Allocator, name: []const u8) Error![]u8,

pub const Error = error{ FileNotFound, FileUnreadable } || Allocator.Error;

/// The caller owns the result. Since names come from the model, which may not be trustworthy, those
/// that lead out of its directory are treated as missing.
pub fn read(f: Files, gpa: Allocator, name: []const u8) Error![]u8 {
    const clean = try gpa.dupe(u8, name);
    defer gpa.free(clean);
    std.mem.replaceScalar(u8, clean, '\\', '/');
    if (clean.len == 0 or clean[0] == '/' or std.mem.indexOfAny(u8, clean, ":\x00") != null) return error.FileNotFound;
    var depth: usize = 0;
    var steps = std.mem.tokenizeScalar(u8, clean, '/');
    while (steps.next()) |step| {
        if (std.mem.eql(u8, step, ".")) continue;
        if (std.mem.eql(u8, step, "..")) {
            if (depth == 0) return error.FileNotFound;
            depth -= 1;
        } else depth += 1;
    }
    return f.readFn(f.context, gpa, clean);
}

/// Files in a directory on disk.
pub const Directory = struct {
    io: Io,
    dir: Io.Dir,

    /// Borrows `d`.
    pub fn files(d: *const Directory) Files {
        return .{ .context = d, .readFn = readFile };
    }

    fn readFile(context: *const anyopaque, gpa: Allocator, name: []const u8) Error![]u8 {
        const d: *const Directory = @ptrCast(@alignCast(context));
        return d.dir.readFileAlloc(d.io, name, gpa, .limited(1 << 30)) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.FileNotFound => error.FileNotFound,
            else => error.FileUnreadable,
        };
    }
};

/// Files in memory, for example made with `@embedFile`.
pub const Memory = struct {
    entries: []const Entry,

    pub const Entry = struct { name: []const u8, bytes: []const u8 };

    /// Borrows `m`.
    pub fn files(m: *const Memory) Files {
        return .{ .context = m, .readFn = readFile };
    }

    fn readFile(context: *const anyopaque, gpa: Allocator, name: []const u8) Error![]u8 {
        const m: *const Memory = @ptrCast(@alignCast(context));
        for (m.entries) |e| if (std.mem.eql(u8, e.name, name)) return gpa.dupe(u8, e.bytes);
        return error.FileNotFound;
    }
};

const testing = std.testing;

test "reads from disk, but not from outside the directory" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "sub");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "secret", .data = "s" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sub/a", .data = "text" });
    var sub = try tmp.dir.openDir(testing.io, "sub", .{});
    defer sub.close(testing.io);
    const directory: Directory = .{ .io = testing.io, .dir = sub };
    const files = directory.files();
    for ([_][]const u8{ "a", "./a" }) |name| {
        const bytes = try files.read(gpa, name);
        defer gpa.free(bytes);
        try testing.expectEqualStrings("text", bytes);
    }
    for ([_][]const u8{ "", "b", "../secret", "x/../../secret", "..\\secret", "/etc/hostname", "C:\\x" }) |name| {
        try testing.expectError(error.FileNotFound, files.read(gpa, name));
    }
}
