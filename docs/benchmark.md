# Benchmark against three.js

Turning cubes, each with its own position, rotation and colour, drawn by zenity and by three.js.

## Results

Measured 2026-12-26 at version 0.1.0 with three.js r188 in headless Chrome 150 on Linux, Intel Arc
(Meteor Lake) integrated graphics, 1280x720, no antialiasing. Median milliseconds per frame; lower is
better. *Page thread* is time the page cannot do anything else. *Total* also includes waiting for the
GPU.

| Scene | | zenity | three.js WebGL InstancedMesh | three.js WebGPU InstancedMesh | three.js WebGL Mesh | three.js WebGPU Mesh |
|---|---|---|---|---|---|---|
| 1,000 moving | page thread | **0.12** | 0.14 | 0.24 | 1.81 | 5.40 |
| | total | 1.16 | **0.70** | 1.82 | 1.94 | 26.8 |
| 10,000 moving | page thread | **0.65** | 1.02 | 1.10 | 14.7 | 49.6 |
| | total | **2.29** | 2.46 | 2.64 | 14.8 | 449 |
| 100,000 moving | page thread | **9.2** | 11.4 | 12.5 | 149 | 587 |
| | total | **12.3** | 18.3 | 14.0 | 150 | 2969 |
| 100,000 still | page thread | **0.08** (batch) | 0.12 | 0.12 | 111 | 249 |
| | total | 8.0 (batch) | 8.8 | **7.2** | 112 | 381 |

Without a batch, zenity uploads still objects every frame: 6.3 ms page thread, 10.1 ms total.

## Reading them

- Against one `Mesh` per object, the usual way to write three.js, zenity is far faster.
- Against `InstancedMesh`, its fast path, zenity needs less of the page's time when 10,000 or more
  objects move: about a fifth to a third less here. In total time the two are about level, and
  with 1,000 objects three.js with WebGL is ahead.
- An earlier version of this page had zenity twice as fast in total. That was measured at the start,
  when it could draw nothing but plain cubes. Shaders have become heavier with every feature since.
- The machine was busy with other work, and the GPU changes its speed by itself: the same scene
  varied by up to several times between runs. Treat small differences as ties, compare only numbers
  from one run, and rerun on a quiet machine before quoting any.
- This covers one GPU, one mesh, and simple lighting. three.js supports far more than zenity does. A
  scene limited by the GPU, such as one large mesh, should show little difference; it was not measured.

## Method

- Every engine draws the same scene, and the benchmark fails if the images differ noticeably.
- three.js is set up in its favour: no sorting or culling (everything is in view), shared materials,
  and no matrix updates for objects that do not move.
- Engines take turns in batches of up to 40 frames, for 7 rounds, starting with a different one each
  round. Very slow engines get 3 rounds.

## Run it

three.js is needed only here, so it is not a dependency. Fetch it outside the repository:

```sh
curl -O https://registry.npmjs.org/three/-/three-0.188.0.tgz
openssl dgst -sha512 -binary three-0.188.0.tgz | base64 -w0
# GaivmqgAanchd5Jcw3qV2BY6HwWjkJsYDIuG7MHFNAiVFqrJJjgUtZR+wfCNNIfoWb7pFGcI5nywzfeyvCamYg==
tar xzf three-0.188.0.tgz
```

Then, in this repository, which takes about a minute:

```sh
zig build web-bench -Doptimize=ReleaseFast -Dthree=/path/to/package
```
