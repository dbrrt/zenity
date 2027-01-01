//! Serves a directory on localhost, and optionally opens a page in a browser and waits for the
//! result that web/report.js sends.

const std = @import("std");
const Io = std.Io;

const usage =
    \\Usage: serve <directory> [--port <number>] [--three <directory>] [--run <page> --browser <command>]
    \\
    \\Without --run, serves until interrupted.
    \\
;

const time_limit_s = 300;

const Server = struct {
    io: Io,
    gpa: std.mem.Allocator,
    root: Io.Dir,
    /// Served under /three/ for the benchmark.
    three: ?Io.Dir,
    /// Receives a page's report.
    report: Io.Queue([]u8),
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) fatal("{s}", .{usage});
    var three: ?[]const u8 = null;
    var page: ?[]const u8 = null;
    var browser: []const u8 = "google-chrome";
    var fixed_port: u16 = 8080;
    var i: usize = 2;
    while (i < args.len) : (i += 2) {
        if (i + 1 == args.len) fatal("{s}", .{usage});
        const value = args[i + 1];
        if (std.mem.eql(u8, args[i], "--three")) {
            three = value;
        } else if (std.mem.eql(u8, args[i], "--port")) {
            fixed_port = std.fmt.parseInt(u16, value, 10) catch fatal("error: invalid port '{s}'\n", .{value});
        } else if (std.mem.eql(u8, args[i], "--run")) {
            page = value;
        } else if (std.mem.eql(u8, args[i], "--browser")) {
            browser = value;
        } else fatal("{s}", .{usage});
    }

    var queue_buffer: [1][]u8 = undefined;
    var server: Server = .{
        .io = io,
        .gpa = init.gpa,
        .root = Io.Dir.cwd().openDir(io, args[1], .{}) catch |err| fatal("error: cannot open '{s}': {t}\n", .{ args[1], err }),
        .three = if (three) |path|
            Io.Dir.cwd().openDir(io, path, .{}) catch |err| fatal("error: cannot open '{s}': {t}\n", .{ path, err })
        else
            null,
        .report = .init(&queue_buffer),
    };

    // A fixed port gives a stable address to visit; unattended runs take any free one.
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(if (page == null) fixed_port else 0) };
    var listener = address.listen(io, .{ .reuse_address = true }) catch |err| switch (err) {
        error.AddressInUse => fatal("error: port {d} is in use; choose another with -Dport=<number>\n", .{fixed_port}),
        else => fatal("error: cannot listen: {t}\n", .{err}),
    };
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    var tasks: Io.Group = .init;
    defer tasks.cancel(io);
    if (page == null) {
        std.debug.print("Serving http://localhost:{d}/ (Ctrl+C to stop)\n", .{port});
        return acceptAll(&server, &listener, &tasks);
    }
    try tasks.concurrent(io, acceptAllTask, .{ &server, &listener, &tasks });
    try tasks.concurrent(io, timeOut, .{&server});

    const url = try std.fmt.allocPrint(init.arena.allocator(), "http://localhost:{d}/{s}", .{ port, page.? });
    const ok = try runBrowser(&server, browser, url);
    if (!ok) std.process.exit(1);
}

/// Returns whether the page reported success.
fn runBrowser(server: *Server, browser: []const u8, url: []const u8) !bool {
    const io = server.io;
    const gpa = server.gpa;

    // A throwaway profile keeps the user's own browser out of it.
    var random: [8]u8 = undefined;
    io.random(&random);
    const profile = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/browser-{x}", .{&random});
    defer gpa.free(profile);
    try Io.Dir.cwd().createDirPath(io, profile);
    defer Io.Dir.cwd().deleteTree(io, profile) catch |err|
        std.debug.print("warning: cannot delete {s}: {t}\n", .{ profile, err });
    const profile_path = try Io.Dir.cwd().realPathFileAlloc(io, profile, gpa);
    defer gpa.free(profile_path);
    const profile_flag = try std.fmt.allocPrint(gpa, "--user-data-dir={s}", .{profile_path});
    defer gpa.free(profile_flag);

    var child = std.process.spawn(io, .{
        .argv = &.{
            browser,                    "--headless=new",
            profile_flag,               "--no-first-run",
            "--disable-sync",           "--disable-extensions",
            "--enable-unsafe-webgpu",   "--ignore-gpu-blocklist",
            // What headless Chrome on Linux needs to use the real GPU for WebGPU and WebGL.
            "--enable-features=Vulkan", "--use-angle=gl",
            url,
        },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch |err| fatal("error: cannot start '{s}': {t}\n", .{ browser, err });
    defer child.kill(io);

    const report = try server.report.getOne(io);
    defer gpa.free(report);
    const end = std.mem.indexOfScalar(u8, report, '\n') orelse report.len;
    var buffer: [1024]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &buffer);
    try stdout.interface.writeAll(report[@min(end + 1, report.len)..]);
    try stdout.interface.flush();
    return std.mem.eql(u8, report[0..end], "ok");
}

fn timeOut(server: *Server) Io.Cancelable!void {
    try server.io.sleep(.fromSeconds(time_limit_s), .awake);
    const report = server.gpa.dupe(u8, "fail\nerror: the page did not report in time\n") catch return;
    server.report.putOne(server.io, report) catch server.gpa.free(report);
}

fn acceptAllTask(server: *Server, listener: *Io.net.Server, tasks: *Io.Group) Io.Cancelable!void {
    acceptAll(server, listener, tasks) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => std.debug.print("error: cannot accept connections: {t}\n", .{err}),
    };
}

fn acceptAll(server: *Server, listener: *Io.net.Server, tasks: *Io.Group) !void {
    while (true) {
        const stream = try listener.accept(server.io);
        // Browsers open spare connections, so each needs its own task.
        tasks.concurrent(server.io, serveConnection, .{ server, stream }) catch stream.close(server.io);
    }
}

fn serveConnection(server: *Server, stream: Io.net.Stream) Io.Cancelable!void {
    defer stream.close(server.io);
    var in_buffer: [16 * 1024]u8 = undefined;
    var out_buffer: [16 * 1024]u8 = undefined;
    var reader = stream.reader(server.io, &in_buffer);
    var writer = stream.writer(server.io, &out_buffer);
    var http: std.http.Server = .init(&reader.interface, &writer.interface);
    while (true) {
        var request = http.receiveHead() catch return;
        respond(server, &request) catch return;
        if (!request.head.keep_alive) return;
    }
}

fn respond(server: *Server, request: *std.http.Server.Request) !void {
    const gpa = server.gpa;
    const query = std.mem.indexOfScalar(u8, request.head.target, '?') orelse request.head.target.len;
    const raw_path = std.mem.trimStart(u8, request.head.target[0..query], "/");
    var path = raw_path;

    if (request.head.method == .POST and std.mem.eql(u8, path, "report")) {
        var buffer: [1024]u8 = undefined;
        const body = try (try request.readerExpectContinue(&buffer)).allocRemaining(gpa, .limited(1 << 20));
        server.report.putOne(server.io, body) catch |err| {
            gpa.free(body);
            return err;
        };
        return request.respond("", .{});
    }

    if (path.len == 0) path = "index.html";
    var dir = server.root;
    if (std.mem.startsWith(u8, path, "three/")) if (server.three) |three| {
        dir = three;
        path = path["three/".len..];
    };
    // Checked before use so that a request cannot leave the directory.
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return request.respond("", .{ .status = .not_found });

    const index_path = if (std.mem.endsWith(u8, path, "/"))
        try std.fmt.allocPrint(gpa, "{s}index.html", .{path})
    else
        null;
    defer if (index_path) |p| gpa.free(p);
    const file_path = index_path orelse path;

    const data = dir.readFileAlloc(server.io, file_path, gpa, .limited(64 << 20)) catch |err| switch (err) {
        error.IsDir => if (index_path == null) {
            const location = try std.fmt.allocPrint(gpa, "/{s}/", .{raw_path});
            defer gpa.free(location);
            return request.respond("", .{
                .status = .moved_permanently,
                .extra_headers = &.{.{ .name = "location", .value = location }},
            });
        } else return request.respond("not found\n", .{ .status = .not_found }),
        else => return request.respond("not found\n", .{ .status = .not_found }),
    };
    defer gpa.free(data);
    try request.respond(data, .{
        .extra_headers = &.{
            .{ .name = "content-type", .value = contentType(file_path) },
            .{ .name = "cache-control", .value = "no-store" },
            // Isolation gives pages precise timers.
            .{ .name = "cross-origin-opener-policy", .value = "same-origin" },
            .{ .name = "cross-origin-embedder-policy", .value = "require-corp" },
        },
    });
}

fn contentType(path: []const u8) []const u8 {
    const types = [_][2][]const u8{
        .{ ".html", "text/html; charset=utf-8" },
        .{ ".js", "text/javascript; charset=utf-8" },
        .{ ".css", "text/css; charset=utf-8" },
        .{ ".wasm", "application/wasm" },
        .{ ".jpg", "image/jpeg" },
        .{ ".png", "image/png" },
        .{ ".svg", "image/svg+xml" },
        .{ ".json", "application/json; charset=utf-8" },
        .{ ".xml", "application/xml; charset=utf-8" },
        .{ ".txt", "text/plain; charset=utf-8" },
        .{ ".md", "text/markdown; charset=utf-8" },
        .{ ".webp", "image/webp" },
        .{ ".woff2", "font/woff2" },
    };
    for (types) |t| if (std.mem.endsWith(u8, path, t[0])) return t[1];
    return "application/octet-stream";
}

fn fatal(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print(format, args);
    std.process.exit(1);
}
