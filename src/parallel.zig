//! Shares work among threads.

const std = @import("std");
const builtin = @import("builtin");

/// Calls `work.run(part, parts)` for each part, on up to `threads` threads, and waits until all are
/// done. Without threads, such as in a browser, all is done here.
pub fn run(threads: usize, work: anytype) void {
    const most = 64;
    const parts = std.math.clamp(threads, 1, most);
    if (builtin.single_threaded or parts == 1) return work.run(0, 1);
    var others: [most]?std.Thread = @splat(null);
    for (others[1..parts], 1..) |*t, part| t.* = std.Thread.spawn(.{}, @TypeOf(work).run, .{ work, part, parts }) catch null;
    work.run(0, parts);
    // What got no thread of its own is done here.
    for (others[1..parts], 1..) |t, part| if (t) |thread| thread.join() else work.run(part, parts);
}

/// Sets every item of `out` to `context.at(index)`.
pub fn fill(threads: usize, comptime T: type, out: []T, context: anytype) void {
    // Starting threads takes longer than this.
    run(if (out.len < 4096) 1 else threads, struct {
        out: []T,
        context: @TypeOf(context),

        pub fn run(w: @This(), part: usize, parts: usize) void {
            const from, const to = .{ w.out.len * part / parts, w.out.len * (part + 1) / parts };
            for (w.out[from..to], from..) |*o, i| o.* = w.context.at(i);
        }
    }{ .out = out, .context = context });
}

test "every item is filled once" {
    var out: [10_000]usize = @splat(0);
    const Context = struct {
        pub fn at(_: @This(), i: usize) usize {
            return i * 3;
        }
    };
    for ([_]usize{ 0, 1, 3, 500 }) |threads| {
        @memset(&out, 1);
        fill(threads, usize, &out, Context{});
        for (out, 0..) |v, i| try std.testing.expectEqual(3 * i, v);
    }
}
