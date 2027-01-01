const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("zenity", .{
        .root_source_file = b.path("src/zenity.zig"),
        .target = target,
        .optimize = optimize,
    });

    const demo = b.addExecutable(.{
        .name = "zenity-demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/demo.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zenity", .module = mod }},
        }),
    });
    b.installArtifact(demo);

    const command = b.addExecutable(.{
        .name = "zenity",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/zenity.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zenity", .module = mod }},
        }),
    });
    b.installArtifact(command);
    const run_command = b.addRunArtifact(command);
    run_command.addPassthruArgs();
    b.step("model", "Inspect, convert or render models: zig build model -- info chair.glb").dependOn(&run_command.step);

    const run_demo = b.addRunArtifact(demo);
    run_demo.addPassthruArgs();
    b.step("demo", "Render the demo scene: zig build demo -- out.png").dependOn(&run_demo.step);

    const window = b.addExecutable(.{
        .name = "zenity-window",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/window.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zenity", .module = mod }},
        }),
    });
    b.step("window", "Show a scene in a window on Linux: zig build window -Doptimize=ReleaseFast").dependOn(&b.addRunArtifact(window).step);

    const unit_step = b.step("unit", "Run only the tests, without compiling the programs");
    // Several at once, because one after the other takes long.
    const tests = b.addTest(.{ .root_module = mod, .test_runner = .{ .path = b.path("tools/test_runner.zig"), .mode = .server } });
    const parts = 8;
    for (0..parts) |part| {
        const run_part = b.addRunArtifact(tests);
        run_part.addArg(b.fmt("--part={d}/{d}", .{ part, parts }));
        unit_step.dependOn(&run_part.step);
    }
    unit_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = command.root_module })).step);
    const tower = b.addExecutable(.{
        .name = "zenity-tower",
        .root_module = b.createModule(.{
            .root_source_file = b.path("docs/examples/tower.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zenity", .module = mod }},
        }),
    });
    const run_tower = b.addRunArtifact(tower);
    run_tower.addPassthruArgs();
    b.step("tower", "Knock over a tower, and draw it: zig build tower -- tower.png").dependOn(&run_tower.step);

    const gallery = b.addExecutable(.{
        .name = "zenity-gallery",
        .root_module = b.createModule(.{
            .root_source_file = b.path("docs/examples/gallery.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zenity", .module = mod }},
        }),
    });
    const run_gallery = b.addRunArtifact(gallery);
    run_gallery.addPassthruArgs();
    b.step("gallery", "Draw a scene with the path tracer: zig build gallery -Doptimize=ReleaseFast -- room out.png").dependOn(&run_gallery.step);

    const chef_arms = b.addExecutable(.{
        .name = "zenity-chef-arms",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/chef_arms.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zenity", .module = mod }},
        }),
    });
    const run_chef_arms = b.addRunArtifact(chef_arms);
    run_chef_arms.addPassthruArgs();
    b.step("chef-arms", "Pose chef arms at a cutting board, and draw them: zig build chef-arms -- chef_arms.png").dependOn(&run_chef_arms.step);
    unit_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = chef_arms.root_module })).step);

    const fuzz_module = b.createModule(.{
        .root_source_file = b.path("tools/fuzz.zig"),
        .target = target,
        // Fast, but still with checks, which are the point.
        .optimize = if (optimize == .debug) .debug else .safe,
        .imports = &.{.{ .name = "zenity", .module = mod }},
    });
    for ([_][]const u8{ "full.jpg", "gray.jpg", "progressive.jpg", "progressive_restart.jpg", "quarter.jpg", "rgb.jpg" }) |name| {
        fuzz_module.addAnonymousImport(name, .{ .root_source_file = b.path(b.fmt("src/testdata/jpeg/{s}", .{name})) });
    }
    for ([_][]const u8{ "gray16.png", "gray1_interlaced.png", "gray2_key.png", "gray_alpha8.png", "palette1_alpha.png", "palette4.png", "rgb16_interlaced.png", "rgb8.png", "rgba8.png", "rgb_key.png" }) |name| {
        fuzz_module.addAnonymousImport(name, .{ .root_source_file = b.path(b.fmt("src/testdata/png/{s}", .{name})) });
    }
    const fuzz = b.addExecutable(.{ .name = "zenity-fuzz", .root_module = fuzz_module });
    const run_fuzz = b.addRunArtifact(fuzz);
    run_fuzz.addPassthruArgs();
    b.step("fuzz", "Feed damaged files to every decoder: zig build fuzz -Doptimize=ReleaseSafe").dependOn(&run_fuzz.step);
    unit_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = fuzz_module })).step);

    const test_step = b.step("test", "Run tests and check that the core compiles for the web");
    test_step.dependOn(unit_step);
    test_step.dependOn(&demo.step);
    test_step.dependOn(&tower.step);
    test_step.dependOn(&gallery.step);
    test_step.dependOn(&chef_arms.step);
    test_step.dependOn(&command.step);
    // Only systems with X servers have what it needs.
    if (target.result.os.tag == .linux) test_step.dependOn(&window.step);

    const wasm = b.addObject(.{
        .name = "zenity-wasm-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/zenity.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }),
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&wasm.step);

    addWeb(b, optimize, test_step);
}

/// Steps for the browser target.
fn addWeb(b: *std.Build, optimize: std.builtin.Optimize, test_step: *std.Build.Step) void {
    const browser = b.option([]const u8, "browser", "Chrome command for web-check and web-bench") orelse "google-chrome";
    const port = b.option(u16, "port", "Port for serve (default: 8080)") orelse 8080;
    const three = b.option([]const u8, "three", "three.js package directory, for web-bench only");

    const target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
        .cpu_features_add = std.Target.wasm.featureSet(&.{ .simd128, .bulk_memory }),
    });
    // Each step gets only the programs it uses, so that none waits for another to compile.
    const site_files = addPages(b, &.{ "index.html", "site.css", "demo.js" });
    _ = site_files.addCopyDirectory(b.path("web/images"), "images", .{});
    _ = site_files.addCopyDirectory(b.path("docs/images"), "images", .{ .include_extensions = &.{".jpg"} });
    const check_files = addPages(b, &.{ "check.html", "report.js" });
    const bench_files = addPages(b, &.{ "bench.html", "report.js" });
    const programs = [_]struct { []const u8, []const *std.Build.Step.WriteFile }{
        .{ "demos/cubes", &.{ site_files, check_files } },
        .{ "demos/tower", &.{site_files} },
        .{ "demos/materials", &.{site_files} },
        .{ "demos/lights", &.{site_files} },
        .{ "check", &.{check_files} },
        .{ "bench", &.{bench_files} },
    };
    for (programs) |program| {
        const path, const users = program;
        const name = std.fs.path.basename(path);
        // Each demo has a page of its own.
        if (name.len < path.len) _ = site_files.addCopyFile(b.path(b.fmt("web/{s}.html", .{path})), b.fmt("{s}.html", .{name}));
        const mod = b.createModule(.{
            .root_source_file = b.path("src/zenity.zig"),
            .target = target,
            .optimize = optimize,
        });
        const exe = b.addExecutable(.{
            .name = name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("web/{s}.zig", .{path})),
                .strip = optimize != .debug,
                .target = target,
                .optimize = optimize,
                .imports = &.{.{ .name = "zenity", .module = mod }},
            }),
        });
        exe.entry = .disabled;
        exe.rdynamic = true;
        for (users) |files| _ = files.addCopyFile(exe.getEmittedBin(), b.fmt("{s}.wasm", .{name}));
        test_step.dependOn(&exe.step);
    }
    const install = b.addInstallDirectory(.{
        .source_dir = site_files.getDirectory(),
        .install_dir = .prefix,
        .install_subdir = "web",
    });
    b.step("web", "Build the site with the browser demos into zig-out/web").dependOn(&install.step);

    const server = b.addExecutable(.{
        .name = "serve",
        .root_module = b.createModule(.{ .root_source_file = b.path("tools/serve.zig"), .target = b.graph.host }),
    });
    test_step.dependOn(&server.step);

    const serve = addServer(b, server, site_files);
    serve.addArgs(&.{ "--port", b.fmt("{d}", .{port}) });
    b.step("serve", "Serve the site with the browser demos on localhost").dependOn(&serve.step);

    const check = addServer(b, server, check_files);
    check.addArgs(&.{ "--run", "check.html", "--browser", browser });
    b.step("web-check", "Compare browser and CPU output in Chrome (needs a browser)").dependOn(&check.step);

    const bench_step = b.step("web-bench", "Benchmark against three.js (needs -Dthree and a GPU)");
    if (three) |path| {
        const bench = addServer(b, server, bench_files);
        bench.addArgs(&.{ "--run", "bench.html", "--browser", browser, "--three", path });
        bench_step.dependOn(&bench.step);
    } else {
        bench_step.dependOn(&b.addFail("web-bench needs -Dthree=<three.js package directory>; see docs/benchmark.md").step);
    }
}

fn addPages(b: *std.Build, names: []const []const u8) *std.Build.Step.WriteFile {
    const files = b.addWriteFiles();
    _ = files.addCopyFile(b.path("src/web/zenity.js"), "zenity.js");
    for (names) |name| _ = files.addCopyFile(b.path(b.fmt("web/{s}", .{name})), name);
    return files;
}

fn addServer(b: *std.Build, server: *std.Build.Step.Compile, files: *std.Build.Step.WriteFile) *std.Build.Step.Run {
    const run = b.addRunArtifact(server);
    run.setCwd(b.path("."));
    run.addDirectoryArg(files.getDirectory());
    run.stdio = .inherit;
    return run;
}
