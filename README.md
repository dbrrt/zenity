# zenity

A 3D engine in pure Zig, with no third-party dependencies. Requires Zig 0.16.

**Status:** early. It draws lit triangle meshes in the browser with WebGPU, and on the CPU to an image.
There are no textures, shadows, antialiasing, or native windows yet.

With 10,000 or more moving objects it is about twice as fast as three.js's `InstancedMesh`, and far
faster than one `Mesh` per object. See [the benchmark](docs/benchmark.md) for conditions and limits.

What comes next is in the [roadmap](ROADMAP.md).

## Try it

```sh
zig build serve -Doptimize=ReleaseFast           # browser demo on http://localhost:8080
zig build demo -Doptimize=ReleaseFast -- out.png # CPU renderer, to a file
zig build test                                   # needs no display, GPU, or network
zig build web-check                              # compares browser and CPU output in Chrome
```

`serve` takes another port with `-Dport=<number>`. `web-check` and `web-bench` use `google-chrome`; pass `-Dbrowser=<command>` for another Chrome.

## Use it in a browser

Compile a program like this for `wasm32-freestanding` (see `addWeb` in [build.zig](build.zig)):

```zig
const std = @import("std");
const zenity = @import("zenity");

comptime {
    zenity.web.exportApp(App);
}

const cube = zenity.meshes.cube;

const App = struct {
    pub fn init(_: *App, _: std.mem.Allocator, renderer: *zenity.web.Renderer) !void {
        try renderer.addMesh(&cube);
    }

    pub fn frame(_: *App, renderer: *zenity.web.Renderer, f: zenity.web.Frame) !void {
        try renderer.render(.{
            .camera = .{ .position = .init(2, 2, 4) },
            .light = .{ .direction = .init(-1, -2, -1) },
            .ambient = .init(0.1, 0.1, 0.1),
            .instances = &.{.{
                .mesh = &cube,
                .transform = .{ .rotation = .fromAxisAngle(.init(0, 1, 0), @floatCast(f.time)) },
            }},
        }, f);
    }
};
```

Then load it next to [zenity.js](src/web/zenity.js), as [web/index.html](web/index.html) does.

Objects outside the view are skipped. For speed, keep instances that share a mesh next to each other, and put those that never change in a
batch with `createBatch`.

## Use it on the CPU

```zig
var fb: zenity.Framebuffer = try .init(gpa, 1280, 720);
defer fb.deinit(gpa);
try zenity.render(gpa, &fb, scene); // The same Scene type as in the browser.
try zenity.png.save(gpa, io, .cwd(), "out.png", fb);
```

A scene borrows its meshes and instances from you. An invalid scene returns an error, and nothing is
drawn.

## Conventions

- Right-handed, Y up, cameras look along -Z.
- Depth runs from 0 (near) to 1 (far).
- Matrices are column-major and multiply column vectors.
- Front faces are counter-clockwise; back faces are not drawn.
- Colours are linear RGB, encoded to sRGB in the framebuffer.
