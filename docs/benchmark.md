# Benchmark against three.js

Turning cubes, each with its own position, rotation and colour, drawn by zenity and by three.js.

## Results

Measured 2026-12-25 with three.js r188 in headless Chrome 150 on Linux, Intel Arc (Meteor Lake)
integrated graphics, 1280x720, no antialiasing. Median milliseconds per frame; lower is better.
*Page thread* is time the page cannot do anything else. *Total* also includes waiting for the GPU.

| Scene | | zenity | three.js WebGL InstancedMesh | three.js WebGPU InstancedMesh | three.js WebGL Mesh | three.js WebGPU Mesh |
|---|---|---|---|---|---|---|
| 1,000 moving | page thread | **0.07** | 0.12 | 0.28 | 1.83 | 4.29 |
| | total | 0.65 | **0.63** | 1.11 | 1.93 | 20.4 |
| 10,000 moving | page thread | **0.42** | 1.05 | 1.08 | 14.8 | 46.3 |
| | total | **1.35** | 2.45 | 2.52 | 15.4 | 410 |
| 100,000 moving | page thread | **4.6** | 8.7 | 9.1 | 112 | 508 |
| | total | **7.5** | 15.1 | 13.4 | 114 | 2354 |
| 100,000 still | page thread | 0.014 (batch) | **0.009** | 0.069 | 93 | 217 |
| | total | **1.95** (batch) | 3.15 | 4.84 | 94 | 300 |

Without a batch, zenity uploads still objects every frame: 3.2 ms page thread, 3.5 ms total.

## Reading them

- Against one `Mesh` per object, the usual way to write three.js, zenity is far faster.
- Against `InstancedMesh`, its fast path, zenity is about twice as fast with 10,000 or more moving
  objects, and level at 1,000 and for page-thread time when nothing moves.
- The machine was busy with other work, and single samples varied by up to several times. Treat
  small differences as ties and rerun on a quiet machine before quoting numbers.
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
