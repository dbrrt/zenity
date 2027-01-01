<h1 align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/logo-lockup-dark.svg">
    <img src="docs/logo-lockup.svg" alt="zenity" width="480">
  </picture>
</h1>

<p align="center">
<b>A 3D engine in pure Zig.</b><br>
WebGPU in the browser, a CPU renderer, and a path tracer. No third-party dependencies.
</p>

<p align="center">
  <a href="LICENSE"><img alt="License: Apache-2.0" src="https://img.shields.io/badge/License-Apache--2.0-blue.svg" /></a>
  <a href="https://ziglang.org/download/"><img alt="Zig 0.17.1" src="https://img.shields.io/badge/zig-0.17.1-f7a41d.svg" /></a>
  <a href="https://github.com/dbrrt/zenity/actions/workflows/ci.yml"><img alt="tests" src="https://img.shields.io/github/actions/workflow/status/dbrrt/zenity/ci.yml?branch=main&label=tests" /></a>
</p>

<p align="center">
  <a href="https://dbrrt.github.io/zenity/"><b>Try the demos</b></a> ·
  <a href="https://dbrrt.github.io/zenity/docs/"><b>Docs</b></a> ·
  <a href="#quick-start">Quick start</a> ·
  <a href="docs/guide.md">Guide</a> ·
  <a href="#benchmarks">Benchmarks</a>
</p>

<p align="center">
  <img src="docs/images/still_life.jpg" alt="Three oranges, a turquoise vase with cotton twigs, a glass, and a brass candlestick on two books, on a wooden table by a window" width="900">
</p>

<p align="center"><i>Drawn by the path tracer: window light, glass, brass, glazed clay, and a lens that blurs what is out of focus.</i></p>

zenity draws the same scene three ways. In the browser it uses WebGPU. On the CPU it writes an image or opens a window on Linux. The path tracer follows light from the camera back to its sources, bounce by bounce.

Version 0.1.0. The API still changes until 1.0. Requires Zig 0.17.1.

## See it

<p align="center">
  <img src="docs/images/demo.png" alt="The browser demo: a field of coloured cubes that turn and cast shadows, with a small settings panel" width="900">
</p>

<p align="center"><i>The browser demo, drawn with WebGPU. <a href="https://dbrrt.github.io/zenity/">Open it</a>.</i></p>

| | |
|---|---|
| ![A room with sunlight falling through a window onto a table, a rug and a plant](docs/images/sunlight.jpg) | ![Neon tubes on a brick wall at night, mirrored in a wet street and in balls of chrome and glass](docs/images/neon.jpg) |
| Sun and sky light this room. The rest is what bounces off the floor and walls. | The glowing tubes are the only lights. |

| | |
|---|---|
| ![Two rows of spheres, gold above and red plastic below, from smooth to rough](docs/images/materials.png) | ![A steel ball knocks the upper half off a tower of wooden blocks](docs/images/physics.png) |
| Metal and plastic from smooth to rough, lit by a panoramic sky. | A ball hits a tower. [tower.zig](docs/examples/tower.zig) |

The path-traced pictures come from [gallery.zig](docs/examples/gallery.zig). Code makes every shape and texture.

## Features

| | |
|---|---|
| **One scene, three renderers** | Browser, CPU, and path tracer share the same `Scene`. |
| **Light** | Physically based, matt, toon and unlit materials. Shadows, fog, bloom, reflections, and a sky for every hour. |
| **Physics** | Stacks, joints, meshes, sensors, queries, and a walking character. |
| **Models and images** | glTF, OBJ, STL, PLY. PNG, JPEG, TGA, BMP, QOI, Radiance HDR. |
| **Animation** | Skins, morph targets, blending, and inverse kinematics. |
| **Play** | Keyboard, mouse, touch, gamepads, cameras, picking, path finding, text, widgets, and sound. |

The [guide](docs/guide.md) shows how the parts fit together.

## Quick start

Open the [browser demos](https://dbrrt.github.io/zenity/). They need a browser with WebGPU.

To run them locally, with Zig 0.17.1:

```bash
git clone https://github.com/dbrrt/zenity.git
cd zenity
zig build serve -Doptimize=ReleaseFast
```

Then open `http://localhost:8080`.

To draw a picture on the CPU:

```bash
zig build demo -Doptimize=ReleaseFast -- out.png
```

## Draw a cube

```zig
const std = @import("std");
const zenity = @import("zenity");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const cube = zenity.meshes.cube;
    const instances = [_]zenity.Instance{.{
        .mesh = &cube,
        .color = .init(0.8, 0.12, 0.08),
        .transform = .{ .translation = .init(0, 0.5, 0) },
    }};

    var fb: zenity.Framebuffer = try .init(gpa, 1280, 720);
    defer fb.deinit(gpa);
    try zenity.render(gpa, &fb, .{
        .camera = .{ .position = .init(2, 2, 4) },
        .light = .{ .direction = .init(-1, -2, -1) },
        .ambient = .init(0.1, 0.1, 0.1),
        .instances = &instances,
    });
    try zenity.png.save(gpa, init.io, .cwd(), "out.png", fb);
}
```

## Install

```bash
zig fetch --save git+https://github.com/dbrrt/zenity.git
```

```zig
const zenity_dep = b.dependency("zenity", .{
    .target = target,
    .optimize = optimize,
});
exe.root_module.addImport("zenity", zenity_dep.module("zenity"));
```

A checkout can use `.zenity = .{ .path = "../zenity" }` instead of a fetch.

## Benchmarks

Each cell is the median milliseconds per frame for turning cubes in headless Chrome. Page thread is time the page cannot do other work. Total includes waiting for the GPU. Lower is better. This run is not a ranking ([method](docs/benchmark.md)). The still zenity cells use a batch.

Against one `Mesh` per object, zenity is far faster. Against `InstancedMesh`, page-thread time is lower once 10,000 objects move, and total time is about level.

Page thread

| Library | 1,000 moving | 10,000 moving | 100,000 moving | 100,000 still |
| --- | ---: | ---: | ---: | ---: |
| **zenity 0.1.0** | **0.12** | **0.65** | **9.2** | **0.08** |
| three.js r188 WebGL InstancedMesh | 0.14 | 1.02 | 11.4 | 0.12 |
| three.js r188 WebGPU InstancedMesh | 0.24 | 1.10 | 12.5 | 0.12 |
| three.js r188 WebGL Mesh | 1.81 | 14.7 | 149 | 111 |
| three.js r188 WebGPU Mesh | 5.40 | 49.6 | 587 | 249 |

Total

| Library | 1,000 moving | 10,000 moving | 100,000 moving | 100,000 still |
| --- | ---: | ---: | ---: | ---: |
| zenity 0.1.0 | 1.16 | **2.29** | **12.3** | 8.0 |
| three.js r188 WebGL InstancedMesh | **0.70** | 2.46 | 18.3 | 8.8 |
| three.js r188 WebGPU InstancedMesh | 1.82 | 2.64 | 14.0 | **7.2** |
| three.js r188 WebGL Mesh | 1.94 | 14.8 | 150 | 112 |
| three.js r188 WebGPU Mesh | 26.8 | 449 | 2969 | 381 |

## Status

The path tracer runs on the CPU and takes seconds to minutes for a picture. Outside the browser, drawing is CPU-only, sound is silent, and windows need an X server. Touch and gamepads work in the browser. Model and image decoders have not been audited.

The [roadmap](ROADMAP.md) records what shipped.

## Build from source

| Task | Description |
| --- | --- |
| `zig build test` | Run the tests and check that the core compiles for the web |
| `zig build demo -- out.png` | Draw the demo scene with the CPU renderer |
| `zig build tower -- tower.png` | Knock over a tower and draw it |
| `zig build gallery -Doptimize=ReleaseFast -- room out.png` | Draw a path-traced picture |
| `zig build window -Doptimize=ReleaseFast` | Show a scene in a window on Linux |
| `zig build serve -Doptimize=ReleaseFast` | Serve the browser demos. `-Dport=<number>` picks another port |
| `zig build web-check` | Compare browser and CPU output in Chrome |
| `zig build model -- info chair.glb` | Inspect, convert, or draw a model |

## License

[Apache-2.0](LICENSE). Contributions submitted for inclusion in zenity are licensed as Apache-2.0, with no additional terms.
