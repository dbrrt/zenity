//! Browser output through WebGPU. Only usable when compiling for WebAssembly.

const std = @import("std");
const Allocator = std.mem.Allocator;
const gpu = @import("gpu.zig");
const scene_mod = @import("scene.zig");
const Instance = scene_mod.Instance;
const Mesh = scene_mod.Mesh;
const Scene = scene_mod.Scene;

/// Implemented by zenity.js. Zero is never a valid object.
const js = struct {
    extern "zenity" fn fail(ptr: [*]const u8, len: usize) void;
    extern "zenity" fn createBuffer(size: usize, usage: u32) u32;
    extern "zenity" fn writeBuffer(buffer: u32, ptr: *const anyopaque, len: usize) void;
    extern "zenity" fn destroyBuffer(buffer: u32) void;
    extern "zenity" fn createBindGroup(buffer: u32) u32;
    extern "zenity" fn createPipeline(code: [*]const u8, code_len: usize, json: [*]const u8, json_len: usize) u32;
    extern "zenity" fn beginPass(bind_group: u32, r: f32, g: f32, b: f32) void;
    extern "zenity" fn setPipeline(pipeline: u32) void;
    extern "zenity" fn setVertexBuffer(slot: u32, buffer: u32) void;
    extern "zenity" fn setIndexBuffer(buffer: u32) void;
    extern "zenity" fn drawIndexed(indices: u32, instances: u32, first_instance: u32) void;
    extern "zenity" fn endPass() void;
};

/// Values of WebGPU's GPUBufferUsage.
const usage = struct {
    const copy_dst = 0x08;
    const index = 0x10;
    const vertex = 0x20;
    const uniform = 0x40;
};

pub const RenderError = error{
    InvalidCamera,
    InvalidLight,
    InvalidColor,
    InvalidTransform,
    /// An instance uses a mesh that was not passed to `addMesh`.
    UnknownMesh,
};

/// Instances kept on the GPU. Their meshes must stay added while it is drawn.
pub const Batch = struct {
    runs: []gpu.Run,
    instances: u32,
};

pub const Renderer = struct {
    gpa: Allocator,
    meshes: std.AutoHashMapUnmanaged(*const Mesh, GpuMesh) = .empty,
    /// Indexed by whether the instances are mirrored.
    pipelines: [2]u32,
    uniforms: u32,
    bind_group: u32,
    instances: u32 = 0,
    instance_capacity: usize = 0,

    const GpuMesh = struct { vertices: u32, indices: u32, index_count: u32 };

    /// There is one renderer per page; it lives as long as the page does.
    fn init(gpa: Allocator) Renderer {
        const code = @embedFile("web/shader.wgsl");
        const ccw = comptime gpu.pipelineDescriptor("ccw");
        const cw = comptime gpu.pipelineDescriptor("cw");
        const uniforms = js.createBuffer(@sizeOf(gpu.Uniforms), usage.uniform | usage.copy_dst);
        return .{
            .gpa = gpa,
            .pipelines = .{
                js.createPipeline(code, code.len, ccw.ptr, ccw.len),
                js.createPipeline(code, code.len, cw.ptr, cw.len),
            },
            .uniforms = uniforms,
            .bind_group = js.createBindGroup(uniforms),
        };
    }

    /// Copies a mesh to the GPU so that instances can use it. The mesh is identified by its
    /// address, which must stay valid until `removeMesh`. Later changes to it have no effect.
    pub fn addMesh(r: *Renderer, mesh: *const Mesh) (error{ InvalidMesh, MeshAlreadyAdded } || Allocator.Error)!void {
        try mesh.validate();
        const entry = try r.meshes.getOrPut(r.gpa, mesh);
        if (entry.found_existing) return error.MeshAlreadyAdded;
        entry.value_ptr.* = .{
            .vertices = upload(usage.vertex, std.mem.sliceAsBytes(mesh.vertices)),
            .indices = upload(usage.index, std.mem.sliceAsBytes(mesh.triangles)),
            .index_count = @intCast(mesh.triangles.len * 3),
        };
    }

    /// Releases a mesh's GPU memory. Does nothing if it was not added.
    pub fn removeMesh(r: *Renderer, mesh: *const Mesh) void {
        const entry = r.meshes.fetchRemove(mesh) orelse return;
        js.destroyBuffer(entry.value.vertices);
        js.destroyBuffer(entry.value.indices);
    }

    /// Copies instances that will not change to the GPU, so that drawing them again costs almost
    /// nothing. The result does not refer to `instances`. Release it with `destroyBatch`.
    pub fn createBatch(r: *Renderer, instances: []const Instance) (RenderError || Allocator.Error)!Batch {
        try r.validateInstances(instances);
        var runs: std.ArrayList(gpu.Run) = .empty;
        errdefer runs.deinit(r.gpa);
        var it: gpu.RunIterator = .{ .instances = instances };
        while (it.next()) |run| try runs.append(r.gpa, run);
        return .{
            .runs = try runs.toOwnedSlice(r.gpa),
            .instances = upload(usage.vertex, std.mem.sliceAsBytes(instances)),
        };
    }

    pub fn destroyBatch(r: *Renderer, batch: *Batch) void {
        js.destroyBuffer(batch.instances);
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
            for (batch.runs) |run| if (!r.meshes.contains(run.mesh)) return error.UnknownMesh;
        }

        js.writeBuffer(r.uniforms, &uniforms, @sizeOf(gpu.Uniforms));
        r.uploadInstances(std.mem.sliceAsBytes(scene.instances));

        js.beginPass(r.bind_group, scene.background.x, scene.background.y, scene.background.z);
        for (batches) |batch| {
            js.setVertexBuffer(1, batch.instances);
            for (batch.runs) |run| r.draw(run);
        }
        if (scene.instances.len > 0) js.setVertexBuffer(1, r.instances);
        var runs: gpu.RunIterator = .{ .instances = scene.instances };
        while (runs.next()) |run| r.draw(run);
        js.endPass();
    }

    fn draw(r: *Renderer, run: gpu.Run) void {
        const mesh = r.meshes.get(run.mesh).?;
        js.setPipeline(r.pipelines[@intFromBool(run.mirrored)]);
        js.setVertexBuffer(0, mesh.vertices);
        js.setIndexBuffer(mesh.indices);
        js.drawIndexed(mesh.index_count, run.count, run.first);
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

    fn uploadInstances(r: *Renderer, bytes: []const u8) void {
        if (bytes.len == 0) return;
        if (bytes.len > r.instance_capacity) {
            if (r.instances != 0) js.destroyBuffer(r.instances);
            r.instance_capacity = @max(bytes.len, r.instance_capacity * 2);
            r.instances = js.createBuffer(r.instance_capacity, usage.vertex | usage.copy_dst);
        }
        js.writeBuffer(r.instances, bytes.ptr, bytes.len);
    }

    fn upload(kind: u32, bytes: []const u8) u32 {
        const buffer = js.createBuffer(bytes.len, kind | usage.copy_dst);
        if (bytes.len > 0) js.writeBuffer(buffer, bytes.ptr, bytes.len);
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
            renderer = .init(gpa);
            app.init(gpa, &renderer) catch |err| report(err);
        }

        fn frame(time: f64, width: u32, height: u32) callconv(.c) void {
            app.frame(&renderer, .{ .time = time, .width = width, .height = height }) catch |err| report(err);
        }

        fn report(err: anyerror) void {
            const name = @errorName(err);
            js.fail(name.ptr, name.len);
        }
    };
    @export(&entry.init, .{ .name = "zenity_init" });
    @export(&entry.frame, .{ .name = "zenity_frame" });
}
