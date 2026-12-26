# zenity

A 3D engine in pure Zig, with no third-party dependencies. Requires Zig 0.17.1.

**[Try the demos in your browser](https://dbrrt.github.io/zenity/)**

![Three oranges, a turquoise vase with cotton twigs, a glass, and a brass candlestick on two books, on a wooden table by a window](docs/images/still_life.jpg)

*Drawn by the path tracer: soft light from a window, glass, brass, glazed clay and a lens that blurs what is
out of focus.*

## Light that behaves like light

The path tracer follows light from the camera back to its sources, bounce by bounce. It draws the same scenes
as the real-time renderers. These pictures come from
[docs/examples/gallery.zig](docs/examples/gallery.zig), which makes every shape and texture in code.

![A room with sunlight falling through a window onto a table, a rug and a plant](docs/images/sunlight.jpg)

*Only the sun and the sky light this room. Everything the sun does not reach is lit by what bounces off the
floor, the walls and the ceiling.*

| | |
|---|---|
| ![A closed room with an orange and a teal wall, a mirror block and a glass ball](docs/images/room.jpg) | ![Neon tubes on a brick wall at night, mirrored in a wet street and in balls of chrome and glass](docs/images/neon.jpg) |
| One lamp: walls tint what is near them, and the glass ball gathers light on the floor | Glowing tubes are the only lights, with reflections in wet asphalt, chrome and glass |

![A circle of standing stones on grass in low evening sun](docs/images/stones.jpg)

*A quarter past six on an evening in July: the colours of the sky and the sun follow from the hour, the day and
the latitude.*

## In real time

![The browser demo: a field of 576 coloured cubes that turn and cast shadows, with a small settings panel](docs/images/demo.png)

*The browser demo, drawn with WebGPU.*

| | |
|---|---|
| ![Two rows of spheres, gold above and red plastic below, from smooth to rough](docs/images/materials.png) | ![Glowing shapes and cubes at night, lit by spot lights that cast shadows](docs/images/lights.png) |
| Metal and plastic from smooth to rough, lit by a panoramic sky | Spot lights with shadows, and bloom around things that glow |

![A steel ball knocks the upper half off a tower of wooden blocks](docs/images/physics.png)

*A ball hits a tower: [docs/examples/tower.zig](docs/examples/tower.zig). This and the two above are
drawn by the CPU version of the same renderer.*

**Status:** version 0.1.0. It is young, and the API still changes. It draws in the browser with WebGPU, and on the CPU to
an image or a window on Linux; a check compares the two. The path tracer runs on the CPU, and takes seconds to
minutes for a picture. Sound plays in the browser only, and the GPU
is not used outside of it yet.

It has:

- physically based, matt, toon and unlit materials, with textures and transparency
- directional, point and spot lights, shadows, fog, and light and reflections from panoramic images
- a sky and a sun for every time of day
- antialiasing, tone mapping and bloom
- a path tracer on the CPU, with light that bounces, soft shadows, glass, depth of field and noise removal
- models from glTF, OBJ, STL and PLY files, and images from PNG, JPEG, TGA, BMP, QOI and Radiance HDR
  files
- animation with skins, morph targets, blending and inverse kinematics
- keyboard, mouse, touch and gamepad input, orbit and fly cameras, and picking
- physics with stacks, joints, meshes, sensors, queries and a walking character
- curves, tubes, lathes, extrusions, triangulation, surfaces from distance fields, noise, terrain and
  particles
- path finding over graphs, grids and ground
- mesh simplification, levels of detail and vertex cache optimisation
- scenes written by hand in ZON, and a command that inspects, converts, simplifies and draws models
- sound: WAV files, a mixer, and places that sounds come from
- windows on Linux, with keyboard and mouse, for the CPU renderer
- text, also from TrueType fonts, and widgets such as buttons and sliders

In browsers it is far faster than three.js with one `Mesh` per object, and about level with its
`InstancedMesh`, while taking less of the page's time when many objects move. See
[the benchmark](docs/benchmark.md) for conditions and limits.

The [guide](docs/guide.md) shows how the parts fit together and what is missing, and the
[roadmap](ROADMAP.md) what was done when.

## Try it

```sh
zig build serve -Doptimize=ReleaseFast           # site with the browser demos on http://localhost:8080
zig build demo -Doptimize=ReleaseFast -- out.png # CPU renderer, to a file
zig build tower -Doptimize=ReleaseFast -- t.png  # physics, to a file
zig build gallery -Doptimize=ReleaseFast -- still_life s.png 64 # path tracer; also sunlight, stones, room, neon
zig build window -Doptimize=ReleaseFast          # CPU renderer, in a window on Linux
zig build test                                   # needs no display, GPU, or network
zig build web-check                              # compares browser and CPU output in Chrome
zig build fuzz -Doptimize=ReleaseSafe            # feeds damaged files to every decoder
```

`serve` takes another port with `-Dport=<number>`. `web-check` and `web-bench` use `google-chrome`; pass `-Dbrowser=<command>` for another Chrome.

## Look at models

`zig build -Doptimize=ReleaseFast` makes a command, `zig-out/bin/zenity`:

```sh
zenity info chair.glb
zenity render chair.glb chair.png --turn 45 --sky studio.hdr
zenity render chair.glb photo.png --trace 128
zenity convert scan.stl small.glb --simplify 0.1 --optimize
zenity render docs/examples/table.zon table.png
```

`--trace` follows light with that many paths for each pixel. The last one draws [a scene written by hand](docs/examples/table.zon).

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

Then load it next to [zenity.js](src/web/zenity.js), as [web/demo.js](web/demo.js) does.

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

## License

[Apache License 2.0](LICENSE)
