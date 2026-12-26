# Guide

How the parts fit together. Every public declaration also has a comment in the source; start with
[src/zenity.zig](../src/zenity.zig).

## Add it to a project

```sh
zig fetch --save git+https://github.com/dbrrt/zenity
```

```zig
// build.zig
const zenity = b.dependency("zenity", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("zenity", zenity.module("zenity"));
```

## The idea

A `Scene` is plain data: a camera, lights and a list of `Instance`s, each a mesh, a material, a colour
and a `Transform`. It borrows everything and owns nothing. You make one each frame and hand it to a
renderer:

| Where | How |
|---|---|
| In memory, or to a PNG file | `zenity.render`, or `zenity.renderOn` with several threads |
| In a window on Linux | the same, then `zenity.x11.Window.present` |
| In a browser, on the GPU | `zenity.web.Renderer.render` |
| Like a photo, in seconds to minutes | `zenity.trace.render`, which follows light; see [gallery.zig](examples/gallery.zig) |

Functions that allocate take an allocator first. What they return has a `deinit`.

[docs/examples/tower.zig](examples/tower.zig) is a whole program: it lets a ball knock over a tower and
draws the moment. [src/window.zig](../src/window.zig) does the same in a window, with input, and
[web/demos](../web/demos) has programs for the browser, which
[run on the site](https://dbrrt.github.io/zenity/).

## Where to find things

| To | Use |
|---|---|
| make meshes | `shapes`, `curves`, `sdf`, `Terrain`, `triangulate`, `noise` |
| change them | `mesh_tools`, `simplify`, `lod` |
| read models | `load.model` for any kind, or `gltf`, `obj`, `stl`, `ply` |
| write them | `glb`, `stl` |
| write scenes by hand | `scene_file`; see [table.zon](examples/table.zon) |
| place and animate models | `Model.place`, or `Actor` for one that moves; `animation`, `ik`, `easing` |
| keep a tree of objects | `Graph` |
| light a scene with a panorama | `hdr`, `Environment`, `Scene.surroundings` |
| light it by windows and lamps with an area | `Scene.area_lights` |
| project a picture with a spot light | `PointLight.Cone.picture` |
| let fog lie low, or glow around lamps | `Fog.falloff`, `PointLight.glow` |
| show light that bounces in real time | `trace.probes`, `Scene.probes` |
| light it by the sun and sky at some time of day | `sky` |
| make shadows softer further from what casts them | `DirectionalLight.angle`, `PointLight.radius` |
| make it look like a photo | `Scene.finish`, `trace` |
| read keyboard, mouse, touch and gamepads | `Input`, `controls` for ready-made cameras |
| find what is under the pointer | `Picker`, `picking` |
| move solid things | `physics.World`, `physics.Character` |
| find ways | `path` for grids and graphs, `NavMesh` for ground |
| show text and buttons | `Font`, `text`, `Ui` |
| play sounds | `wav`, `Mixer`; in browsers through `web.Frame.audio` |
| draw smoke, sparks and lines | `Particles`, `Spray` for very many, `LineList` |

## What it cannot do

- The path tracer runs on the CPU, and is far from real time. Only it shows `Material.transmission`; the other
  renderers draw such glass solid.
- Outside of browsers it draws on the CPU only, plays no sound, and has windows only on systems with an
  X server.
- Touch and gamepads work in browsers only.
- Text is laid out from left to right without joining letters, as Arabic would need. Fonts must be
  TrueType, not `.otf` with PostScript outlines.
- The X11 keyboard does not know dead keys, or layouts such as Cyrillic whose letters have old-style
  codes.
- Files are damaged on purpose to test the decoders (`zig build fuzz`), but no one outside has audited
  them.
