//! Browser output through WebGPU. Only usable when compiling for WebAssembly.

const std = @import("std");
const Allocator = std.mem.Allocator;
const gpu = @import("gpu.zig");
const js = @import("web/js.zig");
const Handle = js.Handle;
const geometry = @import("geometry.zig");
const Aabb = geometry.Aabb;
const Frustum = geometry.Frustum;
const scene_mod = @import("scene.zig");
const Instance = scene_mod.Instance;
const Mesh = scene_mod.Mesh;
const Scene = scene_mod.Scene;

pub const RenderError = error{
    InvalidCamera,
    InvalidLight,
    InvalidColor,
    InvalidTransform,
    /// An instance uses a mesh that was not passed to `addMesh`.
    UnknownMesh,
    OutOfMemory,
};

/// Instances kept on the GPU. Their meshes must stay added while it is drawn.
pub const Batch = struct {
    runs: []Run,
    instances: Handle,

    const Run = struct { run: gpu.Run, bounds: Aabb };
};

pub const Renderer = struct {
    gpa: Allocator,
    meshes: std.AutoHashMapUnmanaged(*const Mesh, GpuMesh) = .empty,
    /// Indexed by whether the instances are mirrored.
    pipelines: [2]Handle,
    uniforms: Handle,
    bind_group: Handle,
    /// Recreated when the canvas changes size.
    depth: struct { width: u32 = 0, height: u32 = 0, texture: Handle = .none, view: Handle = .none } = .{},
    instances: Handle = .none,
    instance_capacity: usize = 0,
    /// Holds the visible instances when some are not.
    visible: std.ArrayList(Instance) = .empty,
    /// What the last frame drew.
    stats: Stats = .{},

    pub const Stats = struct { instances: usize = 0, draw_calls: usize = 0 };

    const GpuMesh = struct { vertices: Handle, indices: Handle, index_count: u32, bounds: geometry.Sphere };

    const Bounds = struct {
        meshes: *const std.AutoHashMapUnmanaged(*const Mesh, GpuMesh),

        pub fn get(b: Bounds, mesh: *const Mesh) geometry.Sphere {
            return b.meshes.getPtr(mesh).?.bounds;
        }
    };

    /// There is one renderer per page; it lives as long as the page does.
    fn init(gpa: Allocator) Allocator.Error!Renderer {
        const uniforms = try js.create(gpa, "createBuffer", .{
            .size = @sizeOf(gpu.Uniforms),
            .usage = js.buffer_usage.uniform | js.buffer_usage.copy_dst,
        });
        const group_layout = try js.create(gpa, "createBindGroupLayout", .{ .entries = .{
            .{ .binding = 0, .visibility = js.stage.vertex | js.stage.fragment, .buffer = .{ .type = "uniform" } },
        } });
        const layout = try js.create(gpa, "createPipelineLayout", .{ .bindGroupLayouts = .{group_layout} });
        const module = try js.create(gpa, "createShaderModule", .{ .code = @as([]const u8, @embedFile("web/shader.wgsl")) });
        var pipelines: [2]Handle = undefined;
        for (&pipelines, [_][]const u8{ "ccw", "cw" }) |*pipeline, front_face| {
            pipeline.* = try js.create(gpa, "createRenderPipeline", .{
                .layout = layout,
                .vertex = .{ .module = module, .buffers = gpu.vertex_buffers },
                .fragment = .{ .module = module, .targets = .{
                    .{ .format = if (js.canvasIsBgra()) "bgra8unorm-srgb" else "rgba8unorm-srgb" },
                } },
                .primitive = .{ .topology = "triangle-list", .cullMode = "back", .frontFace = front_face },
                .depthStencil = .{ .format = depth_format, .depthWriteEnabled = true, .depthCompare = "less" },
            });
        }
        return .{
            .gpa = gpa,
            .pipelines = pipelines,
            .uniforms = uniforms,
            .bind_group = try js.create(gpa, "createBindGroup", .{ .layout = group_layout, .entries = .{
                .{ .binding = 0, .resource = .{ .buffer = uniforms } },
            } }),
        };
    }

    const depth_format = "depth32float";

    /// Copies a mesh to the GPU so that instances can use it. The mesh is identified by its
    /// address, which must stay valid until `removeMesh`. Later changes to it have no effect.
    pub fn addMesh(r: *Renderer, mesh: *const Mesh) (error{ InvalidMesh, MeshAlreadyAdded } || Allocator.Error)!void {
        try mesh.validate();
        if (r.meshes.contains(mesh)) return error.MeshAlreadyAdded;
        try r.meshes.ensureUnusedCapacity(r.gpa, 1);
        const vertices = try r.upload(js.buffer_usage.vertex, std.mem.sliceAsBytes(mesh.vertices));
        errdefer js.release(vertices);
        r.meshes.putAssumeCapacity(mesh, .{
            .vertices = vertices,
            .indices = try r.upload(js.buffer_usage.index, std.mem.sliceAsBytes(mesh.triangles)),
            .index_count = @intCast(mesh.triangles.len * 3),
            .bounds = mesh.bounds(),
        });
    }

    /// Releases a mesh's GPU memory. Does nothing if it was not added.
    pub fn removeMesh(r: *Renderer, mesh: *const Mesh) void {
        const entry = r.meshes.fetchRemove(mesh) orelse return;
        js.release(entry.value.vertices);
        js.release(entry.value.indices);
    }

    /// Copies instances that will not change to the GPU, so that drawing them again costs almost
    /// nothing. The result does not refer to `instances`. Release it with `destroyBatch`.
    pub fn createBatch(r: *Renderer, instances: []const Instance) RenderError!Batch {
        try r.validateInstances(instances);
        var runs: std.ArrayList(Batch.Run) = .empty;
        errdefer runs.deinit(r.gpa);
        var it: gpu.RunIterator = .{ .instances = instances };
        while (it.next()) |run| {
            const sphere = r.meshes.getPtr(run.mesh).?.bounds;
            var bounds: Aabb = .empty;
            for (instances[run.first..][0..run.count]) |instance| {
                const s = instance.transform.applySphere(sphere);
                bounds = bounds.merge(.fromCenter(s.center, .init(s.radius, s.radius, s.radius)));
            }
            try runs.append(r.gpa, .{ .run = run, .bounds = bounds });
        }
        const buffer = try r.upload(js.buffer_usage.vertex, std.mem.sliceAsBytes(instances));
        errdefer js.release(buffer);
        return .{ .runs = try runs.toOwnedSlice(r.gpa), .instances = buffer };
    }

    pub fn destroyBatch(r: *Renderer, batch: *Batch) void {
        js.release(batch.instances);
        r.gpa.free(batch.runs);
        batch.* = undefined;
    }

    /// Draws `scene` to the canvas. On error nothing is drawn.
    ///
    /// Neighbouring instances with the same mesh share a draw call, so keep them together.
    pub fn render(r: *Renderer, scene: Scene, frame: Frame) RenderError!void {
        return r.renderWithBatches(scene, &.{}, frame);
    }

    /// Like `render`, but draws `batches` first, in addition to the scene's own instances.
    pub fn renderWithBatches(r: *Renderer, scene: Scene, batches: []const Batch, frame: Frame) RenderError!void {
        const aspect = @as(f32, @floatFromInt(frame.width)) / @as(f32, @floatFromInt(frame.height));
        const uniforms: gpu.Uniforms = try .init(scene, aspect);
        try scene.validateLighting();
        try r.validateInstances(scene.instances);
        for (batches) |batch| {
            for (batch.runs) |b| if (!r.meshes.contains(b.run.mesh)) return error.UnknownMesh;
        }

        try r.visible.ensureTotalCapacity(r.gpa, scene.instances.len);
        const frustum: Frustum = .fromViewProjection(uniforms.view_proj);
        const instances = gpu.cull(frustum, Bounds{ .meshes = &r.meshes }, scene.instances, r.visible.allocatedSlice());

        try r.resize(frame.width, frame.height);

        r.stats = .{};
        js.writeBuffer(r.uniforms, 0, std.mem.asBytes(&uniforms));
        try r.uploadInstances(std.mem.sliceAsBytes(instances));

        const target = js.canvasView();
        defer js.release(target);
        const background = scene.background;
        try js.beginPass(r.gpa, .{
            .colorAttachments = .{.{
                .view = target,
                .clearValue = .{ background.x, background.y, background.z, 1 },
                .loadOp = "clear",
                .storeOp = "store",
            }},
            .depthStencilAttachment = .{
                .view = r.depth.view,
                .depthClearValue = 1,
                .depthLoadOp = "clear",
                .depthStoreOp = "discard",
            },
        });
        js.setBindGroup(0, r.bind_group);
        for (batches) |batch| {
            js.setVertexBuffer(1, batch.instances);
            for (batch.runs) |b| if (frustum.overlapsBox(b.bounds)) r.draw(b.run);
        }
        if (instances.len > 0) js.setVertexBuffer(1, r.instances);
        var runs: gpu.RunIterator = .{ .instances = instances };
        while (runs.next()) |run| r.draw(run);
        js.endPass();
        js.submit();
    }

    fn resize(r: *Renderer, width: u32, height: u32) Allocator.Error!void {
        if (r.depth.width == width and r.depth.height == height) return;
        const texture = try js.create(r.gpa, "createTexture", .{
            .size = .{ width, height },
            .format = depth_format,
            .usage = js.texture_usage.render_attachment,
        });
        errdefer js.release(texture);
        const view = try js.createView(r.gpa, texture, .{});
        if (r.depth.texture != .none) {
            js.release(r.depth.view);
            js.release(r.depth.texture);
        }
        r.depth = .{ .width = width, .height = height, .texture = texture, .view = view };
    }

    fn draw(r: *Renderer, run: gpu.Run) void {
        const mesh = r.meshes.get(run.mesh).?;
        js.setPipeline(r.pipelines[@intFromBool(run.mirrored)]);
        js.setVertexBuffer(0, mesh.vertices);
        js.setIndexBuffer(mesh.indices);
        js.drawIndexed(mesh.index_count, run.count, run.first);
        r.stats.instances += run.count;
        r.stats.draw_calls += 1;
    }

    fn validateInstances(r: *Renderer, instances: []const Instance) RenderError!void {
        var known: ?*const Mesh = null;
        for (instances) |*instance| {
            try instance.validate();
            if (instance.mesh != known) {
                if (!r.meshes.contains(instance.mesh)) return error.UnknownMesh;
                known = instance.mesh;
            }
        }
    }

    fn uploadInstances(r: *Renderer, bytes: []const u8) Allocator.Error!void {
        if (bytes.len > r.instance_capacity) {
            const capacity = @max(bytes.len, r.instance_capacity * 2);
            const buffer = try js.create(r.gpa, "createBuffer", .{
                .size = capacity,
                .usage = js.buffer_usage.vertex | js.buffer_usage.copy_dst,
            });
            if (r.instances != .none) js.release(r.instances);
            r.instances = buffer;
            r.instance_capacity = capacity;
        }
        js.writeBuffer(r.instances, 0, bytes);
    }

    fn upload(r: *Renderer, usage: u32, bytes: []const u8) Allocator.Error!Handle {
        const buffer = try js.create(r.gpa, "createBuffer", .{ .size = bytes.len, .usage = usage | js.buffer_usage.copy_dst });
        js.writeBuffer(buffer, 0, bytes);
        return buffer;
    }
};

pub const Frame = struct {
    /// Seconds since the page loaded.
    time: f64,
    /// Canvas size in pixels.
    width: u32,
    height: u32,
};

/// Makes `App` the program that zenity.js runs. Call it in a `comptime` block of the root file.
///
/// `App` needs `init(app: *App, gpa: Allocator, renderer: *Renderer) !void` and
/// `frame(app: *App, renderer: *Renderer, frame: Frame) !void`.
pub fn exportApp(comptime App: type) void {
    const entry = struct {
        var app: App = undefined;
        var renderer: Renderer = undefined;

        fn init() callconv(.c) void {
            const gpa = std.heap.wasm_allocator;
            renderer = Renderer.init(gpa) catch |err| return report(err);
            app.init(gpa, &renderer) catch |err| report(err);
        }

        fn frame(time: f64, width: u32, height: u32) callconv(.c) void {
            app.frame(&renderer, .{ .time = time, .width = width, .height = height }) catch |err| report(err);
        }

        fn report(err: anyerror) void {
            js.fail(@errorName(err));
        }
    };
    @export(&entry.init, .{ .name = "zenity_init" });
    @export(&entry.frame, .{ .name = "zenity_frame" });
}
