<!--
1.0.0 -> 1.1.0: added the web target and the three.js performance goal, with the JavaScript loader
and benchmark exceptions they require.
1.1.0 -> 1.2.0: allowed WGSL shaders and page scripts, which the WebGPU target requires.
-->

# Zenity Constitution

Zenity is a 3D engine written in pure Zig. It targets native platforms and the web, where its goal is
to outperform three.js.

## Core Principles

### I. Pure Zig

All engine code MUST be written in Zig. The repository MUST NOT contain or compile C, C++, or other
foreign-language source, and MUST NOT use `@cImport` or translated third-party headers. Bindings to
operating system and GPU driver interfaces MUST be declared in Zig in this repository or in a
permitted dependency.

The browser boundary is an exception: WebAssembly cannot start itself or call browser APIs, so
the web target MAY include a small first-party JavaScript loader. It MUST only forward calls and
events. Engine logic MUST stay in Zig. Shaders for the web MUST be written in WGSL, the only language
WebGPU accepts. Pages for demos, checks, and benchmarks MAY contain JavaScript.

### II. No Third-Party Dependencies (NON-NEGOTIABLE)

The engine MUST depend only on the Zig standard library and packages owned by `dbrrt`
(`github.com/dbrrt/*`). This covers build, test, and tooling dependencies as well as runtime ones,
and it applies transitively: a `dbrrt` package that pulls in a third-party package is not permitted.
Functionality that would normally come from a library, such as windowing, maths, asset decoding, or
physics, MUST be implemented here or in a `dbrrt` package.

Interfaces supplied by the operating system or the installed GPU driver are the platform, not
dependencies. They MUST be isolated behind a platform or graphics backend module.

### III. Explicit Resources

Allocating functions MUST accept an allocator. CPU and GPU resources MUST have a documented owner and
an explicit release path, including on error paths. Hidden global mutable state is forbidden.

### IV. Testable Without a Display

`zig build test` MUST pass with no window, GPU, or network. Logic such as maths, scene handling,
culling, and asset decoding MUST be separable from the graphics backend so it can be tested this way.
Behaviour that needs a real GPU MUST state how it was verified.

### V. Simplicity

Build only what a current, specified feature needs. Abstractions, configuration, and additional
backends MUST be justified by a concrete use.

## Technical Constraints

- The minimum compiler is Zig 0.16.0, to be recorded in `build.zig.zon`.
- `dbrrt` packages MUST be pinned by commit and content hash in committed manifests.
- The core MUST compile for `wasm32-freestanding`; `zig build test` enforces this.
- Performance claims MUST be backed by a reproducible benchmark in the repository. Claims against
  three.js MUST name its version and use the same scene, resolution, browser, and hardware. three.js
  MAY be fetched for that comparison only, and MUST NOT be needed to build, test, or use the engine.

## Development Workflow

- Work follows Spec Kit: specify, plan, tasks, implement. Files in `spec/` and `specs/` are local and
  not committed, so lasting decisions MUST also be recorded in committed documentation.
- A change is complete only when `zig fmt --check` and the full test suite pass.
- Every plan that touches `build.zig.zon` MUST show compliance with Principle II.

## Governance

This constitution takes precedence over other project practices. Amendments are made by editing this
file with a stated reason and a version bump: MAJOR for removing or redefining a principle, MINOR for
adding or materially expanding one, PATCH for clarifications. Every plan MUST include a constitution
check. Violations MUST be justified in the plan's Complexity Tracking section or removed; Principle II
admits no exceptions without an amendment.

**Version**: 1.2.0 | **Ratified**: 2026-12-25 | **Last Amended**: 2026-12-25
