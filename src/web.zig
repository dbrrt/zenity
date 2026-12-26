//! Browser output through WebGPU. Only usable when compiling for WebAssembly.

const std = @import("std");
const Allocator = std.mem.Allocator;
const gpu = @import("gpu.zig");
const js = @import("web/js.zig");
const Input = @import("Input.zig");
const Mixer = @import("Mixer.zig");
const Handle = js.Handle;
const geometry = @import("geometry.zig");
const Aabb = geometry.Aabb;
const Gatherer = @import("gather.zig").Gatherer;
const Packed = @import("gather.zig").Packed;
const View = @import("arrange.zig").View;
const shadows = @import("shadows.zig");
const LightGrid = @import("LightGrid.zig");
const Probes = @import("Probes.zig");
const skinning = @import("skinning.zig");
const Actor = @import("Actor.zig");
const Spray = @import("Spray.zig");
const Mat4 = @import("math.zig").Mat4;
const finish_mod = @import("finish.zig");
const Finish = finish_mod.Finish;
const scene_mod = @import("scene.zig");
const Instance = scene_mod.Instance;
const Mesh = scene_mod.Mesh;
const Material = scene_mod.Material;
const Texture = @import("Texture.zig");
const Environment = @import("Environment.zig");
const Scene = scene_mod.Scene;
const Rect = scene_mod.Rect;

pub const RenderError = error{
    /// A rectangle has a value that is not finite, or a negative colour or radius.
    InvalidOverlay,
    InvalidCamera,
    InvalidLight,
    InvalidLine,
    InvalidFinish,
    InvalidFog,
    InvalidShadow,
    TooManyLights,
    InvalidColor,
    InvalidTransform,
    /// An instance uses a mesh that was not passed to `addMesh`.
    UnknownMesh,
    InvalidMaterial,
    InvalidTexture,
    /// A material uses a texture that was not passed to `addTexture`.
    UnknownTexture,
    InvalidEnvironment,
    /// The scene uses an environment that was not passed to `addEnvironment`.
    UnknownEnvironment,
    InvalidProbes,
    /// The scene has probes that were not added.
    UnknownProbes,
    OutOfMemory,
};

/// Instances kept on the GPU. Their meshes and textures must stay added, and their materials must
/// stay where they are, while it is drawn.
pub const Batch = struct {
    runs: []Run,
    instances: Handle,

    /// Room for the instances in view. Missing if no run is large enough to look at each instance.
    visible: Handle = .none,
    draws: Handle = .none,

    const Run = struct {
        run: gpu.Run,
        bounds: Aabb,
        /// For large runs.
        cull: ?struct { settings: Handle, group: Handle, index: u32 } = null,
        /// In the current frame, whether only some of it is drawn.
        partly: bool = false,
    };

    /// Drawing fewer than this costs less than finding out which are in view.
    const large = 64;
};

pub const Renderer = struct {
    gpa: Allocator,
    meshes: std.AutoHashMapUnmanaged(*const Mesh, GpuMesh) = .empty,
    /// For meshes of actors.
    bendings: std.AutoHashMapUnmanaged(*const Mesh, Bending) = .empty,
    sprays: std.AutoHashMapUnmanaged(*const Mesh, struct { uniforms: Handle, group: Handle }) = .empty,
    spray_layout: Handle = .none,
    spray_pipeline: Handle = .none,
    /// For large batches.
    cull_layout: Handle = .none,
    cull_pipeline: Handle = .none,
    cull_view: Handle = .none,
    deform_layout: Handle = .none,
    deform_pipeline: Handle = .none,
    textures: std.AutoHashMapUnmanaged(*const Texture, GpuTexture) = .empty,
    environments: std.AutoHashMapUnmanaged(*const Environment, GpuTexture) = .empty,
    /// What `bind_group` refers to; null for a blank one.
    bound_environment: ?*const Environment = null,
    probes: std.AutoHashMapUnmanaged(*const Probes, Handle) = .empty,
    bound_probes: ?*const Probes = null,
    light_grid: LightGrid = .{},
    /// `gpu.Uniforms.PointLight`s, and the words of `light_grid`.
    point_lights: GrowingBuffer = .{},
    light_words: GrowingBuffer = .{},
    /// `Scene.lightPictures` in `bind_group`.
    bound_pictures: [Scene.max_light_pictures]?*const Texture = @splat(null),
    blank_environment: GpuTexture,
    environment_sampler: Handle,
    materials: std.AutoHashMapUnmanaged(?*const Material, GpuMaterial) = .empty,
    samplers: std.AutoHashMapUnmanaged(SamplerKey, Handle) = .empty,
    material_layout: Handle,
    /// Stands in for textures that a material does not have.
    blank: GpuTexture,
    frame: u64 = 0,
    pipelines: std.AutoHashMapUnmanaged(PipelineKey, Handle) = .empty,
    /// Of the scene that is being drawn.
    traits: gpu.Traits = .{},
    pipeline_layout: Handle,
    shader: Handle,
    uniforms: Handle,
    /// Layout and content of the bindings shared by everything in a frame.
    frame_layout: Handle,
    bind_group: Handle,
    shadow_maps: ShadowMaps,
    /// Layout of `ShadowMaps.Layer.group`.
    shadow_layout: Handle,
    shadow_pipeline_layout: Handle,
    /// Recreated when the canvas changes size.
    depth: Target = .{},
    /// Holds the samples of an antialiased image.
    color: Target = .{},
    /// Holds the light of a scene that has a finish.
    light: Target = .{},
    finish_shader: Handle,
    finish_layout: Handle,
    finish_uniforms: Handle,
    /// Reads `light`.
    finish_group: Handle = .none,
    finish_pipeline: Handle = .none,
    shrink_pipeline: Handle = .none,
    grow_pipeline: Handle = .none,
    edge_sampler: Handle,
    bloom: Bloom = .{},
    lines: GrowingBuffer = .{},
    rects: GrowingBuffer = .{},
    /// A sampler and a texture, for `Scene.overlay`.
    rect_layout: Handle,
    rect_pipeline: Handle = .none,
    /// One for each texture that rectangles have used. Null is for those without.
    rect_groups: std.AutoHashMapUnmanaged(?*const Texture, Handle) = .empty,
    seen: Gathered = .{},
    /// What casts each shadow.
    casters: [shadows.max_shadows]Gathered = @splat(.{}),
    /// What the last frame drew. Instances of large batches count even if the GPU leaves them out.
    stats: Stats = .{},

    pub const Stats = struct { instances: usize = 0, draw_calls: usize = 0 };

    const GpuMesh = struct { vertices: Handle, indices: Handle, vertex_count: usize, index_count: u32, bounds: geometry.Sphere };

    /// What the GPU needs to bend a mesh of an actor.
    const Bending = struct {
        reach: ?skinning.Reach,
        /// The longest way that each shape moves a vertex.
        shape_reach: []const f32,
        rest_bounds: geometry.Sphere,
        settings: Handle,
        rest: Handle,
        influences: Handle,
        shapes: Handle,
        shares: Handle,
        group: Handle,

        fn release(b: Bending, gpa: Allocator) void {
            for ([_]Handle{ b.group, b.shares, b.shapes, b.influences, b.rest, b.settings }) |h| if (h != .none) js.release(h);
            gpa.free(b.shape_reach);
            if (b.reach) |reach| gpa.free(reach.spheres);
        }
    };

    const GpuTexture = struct { texture: Handle, view: Handle };

    /// Tracks a caller's material. `value` is what the GPU has.
    const GpuMaterial = struct { value: Material, uniforms: Handle, group: Handle, last_used: u64 };

    /// Settings that need a pipeline of their own.
    const PipelineKey = struct {
        mirrored: bool = false,
        double_sided: bool = false,
        blend: enum { none, over, add } = .none,
        pass: enum { main, shadow, shadow_cutout, sky, line } = .main,
        /// Per pixel.
        samples: u32 = 1,
        /// Whether to write linear light instead of what is shown.
        linear: bool = false,
        traits: gpu.Traits = .{},
    };

    const SamplerKey = struct {
        filter: Texture.Filter = .linear,
        wrap_u: Texture.Wrap = .repeat,
        wrap_v: Texture.Wrap = .repeat,
    };

    /// The images that bloom goes through. See `spread` in finish.zig.
    const Bloom = struct {
        len: usize = 0,
        levels: [finish_mod.max_bloom_levels]Level = undefined,

        const Level = struct {
            down: Target,
            /// What makes `down`.
            down_group: Handle,
            /// Missing for the smallest.
            up: Target = .{},
            up_group: Handle = .none,

            fn glow(l: Level) Handle {
                return if (l.up.view != .none) l.up.view else l.down.view;
            }
        };

        fn release(b: *Bloom) void {
            for (b.levels[0..b.len]) |l| {
                js.release(l.down_group);
                l.down.release();
                if (l.up_group != .none) js.release(l.up_group);
                l.up.release();
            }
            b.len = 0;
        }
    };

    /// Vertices or other data that is written anew every frame.
    const GrowingBuffer = struct {
        handle: Handle = .none,
        capacity: usize = 0,

        /// Whether the buffer is new, and empty.
        fn reserve(b: *GrowingBuffer, gpa: Allocator, size: usize) Allocator.Error!bool {
            if (size <= b.capacity) return false;
            const capacity = @max(size, b.capacity * 2);
            const handle = try js.create(gpa, "createBuffer", .{
                .size = capacity,
                .usage = js.buffer_usage.vertex | js.buffer_usage.storage | js.buffer_usage.copy_dst,
            });
            if (b.handle != .none) js.release(b.handle);
            b.* = .{ .handle = handle, .capacity = capacity };
            return true;
        }
    };

    /// Instances for one view, and the GPU's copy of them.
    const Gathered = struct {
        list: Gatherer = .{},
        buffer: GrowingBuffer = .{},

        fn send(g: *Gathered, gpa: Allocator) Allocator.Error!void {
            if (try g.buffer.reserve(gpa, g.list.instances.items.len * @sizeOf(Packed))) g.list.forgetCopy();
            while (g.list.nextChange()) |change| js.writeBuffer(g.buffer.handle, change[0] * @sizeOf(Packed), std.mem.sliceAsBytes(change[1]));
        }
    };

    const Target = struct {
        width: u32 = 0,
        height: u32 = 0,
        samples: u32 = 1,
        texture: Handle = .none,
        view: Handle = .none,

        fn release(t: Target) void {
            if (t.texture == .none) return;
            js.release(t.view);
            js.release(t.texture);
        }
    };

    /// Depth images as seen from lights, as layers of one texture.
    const ShadowMaps = struct {
        size: u32 = 0,
        count: usize = 0,
        texture: Handle = .none,
        /// All layers.
        view: Handle = .none,
        layers: [shadows.max_shadows]Layer = undefined,

        const Layer = struct { view: Handle, uniforms: Handle, group: Handle };
    };

    /// What gathering needs to know.
    const Known = struct {
        renderer: *Renderer,

        pub fn mesh(k: Known, m: *const Mesh) RenderError!geometry.Sphere {
            return (k.renderer.meshes.getPtr(m) orelse return error.UnknownMesh).bounds;
        }

        pub fn material(k: Known, m: ?*const Material) RenderError!void {
            return k.renderer.validateMaterial(m);
        }
    };

    /// There is one renderer per page; it lives as long as the page does.
    fn init(gpa: Allocator) Allocator.Error!Renderer {
        const uniforms = try js.create(gpa, "createBuffer", .{
            .size = @sizeOf(gpu.Uniforms),
            .usage = js.buffer_usage.uniform | js.buffer_usage.copy_dst,
        });
        const picture = .{ .visibility = js.stage.fragment, .texture = .{ .sampleType = "float" } };
        const picture_sampler = .{ .visibility = js.stage.fragment, .sampler = .{ .type = "filtering" } };
        const group_layout = try js.create(gpa, "createBindGroupLayout", .{ .entries = .{
            .{ .binding = 0, .visibility = js.stage.vertex | js.stage.fragment, .buffer = .{ .type = "uniform" } },
            .{ .binding = 1, .visibility = js.stage.fragment, .texture = .{ .sampleType = "depth", .viewDimension = "2d-array" } },
            .{ .binding = 2, .visibility = js.stage.fragment, .sampler = .{ .type = "filtering" } },
            .{ .binding = 3, .visibility = js.stage.fragment, .texture = .{ .sampleType = "float" } },
            .{ .binding = 4, .visibility = picture_sampler.visibility, .sampler = picture_sampler.sampler },
            .{ .binding = 5, .visibility = picture.visibility, .texture = picture.texture },
            .{ .binding = 6, .visibility = picture_sampler.visibility, .sampler = picture_sampler.sampler },
            .{ .binding = 7, .visibility = picture.visibility, .texture = picture.texture },
            .{ .binding = 8, .visibility = picture_sampler.visibility, .sampler = picture_sampler.sampler },
            .{ .binding = 9, .visibility = picture.visibility, .texture = picture.texture },
            .{ .binding = 10, .visibility = picture_sampler.visibility, .sampler = picture_sampler.sampler },
            .{ .binding = 11, .visibility = picture.visibility, .texture = picture.texture },
            .{ .binding = 12, .visibility = js.stage.fragment, .buffer = .{ .type = "read-only-storage" } },
            .{ .binding = 13, .visibility = js.stage.fragment, .buffer = .{ .type = "read-only-storage" } },
            .{ .binding = 14, .visibility = js.stage.fragment, .buffer = .{ .type = "read-only-storage" } },
        } });
        const shadow_layout = try js.create(gpa, "createBindGroupLayout", .{ .entries = .{
            .{ .binding = 0, .visibility = js.stage.vertex, .buffer = .{ .type = "uniform" } },
        } });
        const slots = gpu.MaterialUniforms.slots;
        const LayoutEntry = struct {
            binding: u32,
            visibility: u32 = js.stage.vertex | js.stage.fragment,
            buffer: ?struct { type: []const u8 = "uniform" } = null,
            sampler: ?struct { type: []const u8 = "filtering" } = null,
            texture: ?struct { sampleType: []const u8 = "float" } = null,
        };
        var material_entries: [1 + 2 * slots.len]LayoutEntry = undefined;
        material_entries[0] = .{ .binding = 0, .buffer = .{} };
        for (0..slots.len) |i| {
            material_entries[1 + 2 * i] = .{ .binding = 1 + 2 * i, .sampler = .{} };
            material_entries[2 + 2 * i] = .{ .binding = 2 + 2 * i, .texture = .{} };
        }
        const material_layout = try js.create(gpa, "createBindGroupLayout", .{ .entries = material_entries });
        const layout = try js.create(gpa, "createPipelineLayout", .{ .bindGroupLayouts = .{ group_layout, material_layout } });
        const module = try js.create(gpa, "createShaderModule", .{ .code = @as([]const u8, @embedFile("web/shader.wgsl")) });
        var r: Renderer = .{
            .gpa = gpa,
            .pipeline_layout = layout,
            .shader = module,
            .material_layout = material_layout,
            .blank = try createTexture(gpa, .{ .width = 1, .height = 1, .pixels = &.{@splat(255)} }),
            .blank_environment = try createEnvironment(gpa, .{ .width = 1, .height = 1, .pixels = &.{.{ 0, 0, 0, 1 }} }),
            .environment_sampler = try js.create(gpa, "createSampler", .{
                .magFilter = "linear",
                .minFilter = "linear",
                .mipmapFilter = "linear",
                .addressModeU = "repeat",
                .addressModeV = "clamp-to-edge",
            }),
            .uniforms = uniforms,
            .frame_layout = group_layout,
            .bind_group = .none,
            .shadow_maps = .{},
            .finish_shader = try js.create(gpa, "createShaderModule", .{ .code = @as([]const u8, @embedFile("web/finish.wgsl")) }),
            .finish_layout = try js.create(gpa, "createBindGroupLayout", .{ .entries = .{
                .{ .binding = 0, .visibility = js.stage.fragment, .buffer = .{ .type = "uniform" } },
                .{ .binding = 1, .visibility = js.stage.fragment, .texture = .{ .sampleType = "float" } },
                .{ .binding = 2, .visibility = js.stage.fragment, .texture = .{ .sampleType = "float" } },
                .{ .binding = 3, .visibility = js.stage.fragment, .sampler = .{ .type = "filtering" } },
            } }),
            .edge_sampler = try js.create(gpa, "createSampler", .{ .magFilter = "linear", .minFilter = "linear" }),
            .finish_uniforms = try js.create(gpa, "createBuffer", .{
                .size = @sizeOf(gpu.FinishUniforms),
                .usage = js.buffer_usage.uniform | js.buffer_usage.copy_dst,
            }),
            .rect_layout = try js.create(gpa, "createBindGroupLayout", .{ .entries = .{
                .{ .binding = 1, .visibility = js.stage.fragment, .sampler = .{ .type = "filtering" } },
                .{ .binding = 2, .visibility = js.stage.fragment, .texture = .{ .sampleType = "float" } },
            } }),
            .shadow_layout = shadow_layout,
            .shadow_pipeline_layout = try js.create(gpa, "createPipelineLayout", .{
                .bindGroupLayouts = .{ shadow_layout, material_layout },
            }),
        };
        try r.resizeShadowMaps(1, 1);
        r.rect_pipeline = try js.create(gpa, "createRenderPipeline", .{
            .layout = try js.create(gpa, "createPipelineLayout", .{ .bindGroupLayouts = .{ group_layout, r.rect_layout } }),
            .vertex = .{ .module = module, .entryPoint = "rect_vertex", .buffers = gpu.rect_buffers },
            .fragment = .{ .module = module, .entryPoint = "rect_fragment", .targets = .{.{ .format = colorFormat(), .blend = over }} },
            .primitive = .{ .topology = "triangle-list" },
        });
        const finish_pipeline_layout = try js.create(gpa, "createPipelineLayout", .{ .bindGroupLayouts = .{r.finish_layout} });
        for (
            [_]*Handle{ &r.finish_pipeline, &r.shrink_pipeline, &r.grow_pipeline },
            [_][]const u8{ "finish", "shrink", "grow" },
            [_][]const u8{ colorFormat(), light_format, light_format },
        ) |pipeline, name, format| {
            pipeline.* = try js.create(gpa, "createRenderPipeline", .{
                .layout = finish_pipeline_layout,
                .vertex = .{ .module = r.finish_shader, .entryPoint = "cover" },
                .fragment = .{ .module = r.finish_shader, .entryPoint = name, .targets = .{.{ .format = format }} },
                .primitive = .{ .topology = "triangle-list" },
            });
        }
        return r;
    }

    /// Makes room for `count` shadows of `size` by `size` pixels. The bindings always need at least
    /// one.
    fn resizeShadowMaps(r: *Renderer, size: u32, count: usize) Allocator.Error!void {
        if (r.shadow_maps.size == size and r.shadow_maps.count >= count) return;
        const old = r.shadow_maps;
        if (old.count > 0) {
            for (old.layers[0..old.count]) |layer| {
                js.release(layer.group);
                js.release(layer.uniforms);
                js.release(layer.view);
            }
            js.release(old.view);
            js.release(old.texture);
            r.shadow_maps = .{};
        }
        const texture = try js.create(r.gpa, "createTexture", .{
            .size = .{ size, size, count },
            .format = depth_format,
            .usage = js.texture_usage.render_attachment | js.texture_usage.texture_binding,
        });
        var maps: ShadowMaps = .{ .size = size, .count = count, .texture = texture };
        maps.view = try js.createView(r.gpa, texture, .{ .dimension = "2d-array" });
        for (maps.layers[0..count], 0..) |*layer, i| {
            const buffer = try js.create(r.gpa, "createBuffer", .{
                .size = @sizeOf(shadows.Projection),
                .usage = js.buffer_usage.uniform | js.buffer_usage.copy_dst,
            });
            layer.* = .{
                .view = try js.createView(r.gpa, texture, .{ .dimension = "2d", .baseArrayLayer = i, .arrayLayerCount = 1 }),
                .uniforms = buffer,
                .group = try js.create(r.gpa, "createBindGroup", .{ .layout = r.shadow_layout, .entries = .{
                    .{ .binding = 0, .resource = .{ .buffer = buffer } },
                } }),
            };
        }
        r.shadow_maps = maps;
        try r.bindFrame();
    }

    /// Makes the bindings that everything in a frame shares, after something they refer to changed.
    fn bindFrame(r: *Renderer) Allocator.Error!void {
        const environment = if (r.bound_environment) |e| r.environments.get(e).? else r.blank_environment;
        // Bindings cannot be empty.
        _ = try r.point_lights.reserve(r.gpa, @sizeOf(gpu.Uniforms.PointLight));
        // As long as nothing reads probes, any buffer will do.
        _ = try r.light_words.reserve(r.gpa, @sizeOf([4]f32));
        var samplers: [Scene.max_light_pictures]Handle = undefined;
        var views: [Scene.max_light_pictures]Handle = undefined;
        for (r.bound_pictures, &samplers, &views) |picture, *s, *view| {
            s.* = try r.sampler(if (picture) |t| .{ .filter = t.filter, .wrap_u = t.wrap_u, .wrap_v = t.wrap_v } else .{});
            view.* = if (picture) |t| r.textures.getPtr(t).?.view else r.blank.view;
        }
        const group = try js.create(r.gpa, "createBindGroup", .{ .layout = r.frame_layout, .entries = .{
            .{ .binding = 0, .resource = .{ .buffer = r.uniforms } },
            .{ .binding = 1, .resource = r.shadow_maps.view },
            .{ .binding = 2, .resource = r.environment_sampler },
            .{ .binding = 3, .resource = environment.view },
            .{ .binding = 4, .resource = samplers[0] },
            .{ .binding = 5, .resource = views[0] },
            .{ .binding = 6, .resource = samplers[1] },
            .{ .binding = 7, .resource = views[1] },
            .{ .binding = 8, .resource = samplers[2] },
            .{ .binding = 9, .resource = views[2] },
            .{ .binding = 10, .resource = samplers[3] },
            .{ .binding = 11, .resource = views[3] },
            .{ .binding = 12, .resource = .{ .buffer = r.point_lights.handle } },
            .{ .binding = 13, .resource = .{ .buffer = r.light_words.handle } },
            .{ .binding = 14, .resource = .{ .buffer = if (r.bound_probes) |p| r.probes.get(p).? else r.light_words.handle } },
        } });
        if (r.bind_group != .none) js.release(r.bind_group);
        r.bind_group = group;
    }

    const depth_format = "depth32float";

    /// Copies a mesh to the GPU so that instances can use it. The mesh is identified by its
    /// address, which must stay valid until `removeMesh`. Later changes to it have no effect until
    /// `updateMesh`.
    pub fn addMesh(r: *Renderer, mesh: *const Mesh) (error{ InvalidMesh, MeshAlreadyAdded } || Allocator.Error)!void {
        try mesh.validate();
        if (r.meshes.contains(mesh)) return error.MeshAlreadyAdded;
        try r.meshes.ensureUnusedCapacity(r.gpa, 1);
        const vertices = try r.upload(js.buffer_usage.vertex | js.buffer_usage.storage, std.mem.sliceAsBytes(mesh.vertices));
        errdefer js.release(vertices);
        r.meshes.putAssumeCapacity(mesh, .{
            .vertices = vertices,
            .indices = try r.upload(js.buffer_usage.index, std.mem.sliceAsBytes(mesh.triangles)),
            .vertex_count = mesh.vertices.len,
            .index_count = @intCast(mesh.triangles.len * 3),
            .bounds = mesh.bounds(),
        });
    }

    /// Copies the vertices of an added mesh again after they changed. Their number, and the
    /// triangles, must be the same as before. Batches keep the bounds they were made with.
    pub fn updateMesh(r: *Renderer, mesh: *const Mesh) error{ InvalidMesh, UnknownMesh }!void {
        const known = r.meshes.getPtr(mesh) orelse return error.UnknownMesh;
        if (mesh.vertices.len != known.vertex_count or mesh.triangles.len * 3 != known.index_count) return error.InvalidMesh;
        try mesh.validate();
        js.writeBuffer(known.vertices, 0, std.mem.sliceAsBytes(mesh.vertices));
        known.bounds = mesh.bounds();
    }

    /// Adds the meshes of an actor that change shape, for `poseActor`. The other meshes are those of its
    /// model, which `addMesh` takes. The actor must not move in memory until `removeActor`.
    pub fn addActor(r: *Renderer, actor: *const Actor) (error{ InvalidMesh, MeshAlreadyAdded } || Allocator.Error)!void {
        if (r.deform_pipeline == .none) try r.initDeform();
        for (actor.meshes, actor.moving) |*mesh, moving| {
            const part = actor.model.parts[moving.part];
            if (part.skin != null and part.influences.len != mesh.vertices.len) return error.InvalidMesh;
            for (part.shapes) |s| if (s.positions.len != mesh.vertices.len or (s.normals.len != 0 and s.normals.len != mesh.vertices.len)) return error.InvalidMesh;
            try r.addMesh(mesh);
            errdefer r.removeMesh(mesh);
            try r.bendings.ensureUnusedCapacity(r.gpa, 1);
            r.bendings.putAssumeCapacity(mesh, try r.makeBending(actor, part, r.meshes.get(mesh).?.vertices));
        }
    }

    /// Releases what `addActor` added.
    pub fn removeActor(r: *Renderer, actor: *const Actor) void {
        for (actor.meshes) |*mesh| {
            if (r.bendings.fetchRemove(mesh)) |b| b.value.release(r.gpa);
            r.removeMesh(mesh);
        }
    }

    /// Bends the meshes of an added actor on the GPU. Call `Actor.updateNodes` before; `Actor.update` is
    /// not needed. Batches keep the bounds they were made with.
    pub fn poseActor(r: *Renderer, actor: *const Actor) (error{UnknownMesh} || Allocator.Error)!void {
        var numbers: std.ArrayList(f32) = .empty;
        defer numbers.deinit(r.gpa);
        for (actor.meshes, actor.moving) |*mesh, moving| {
            const known = r.meshes.getPtr(mesh) orelse return error.UnknownMesh;
            const bending = r.bendings.getPtr(mesh) orelse return error.UnknownMesh;
            const part = actor.model.parts[moving.part];
            numbers.clearRetainingCapacity();
            var extra: f32 = 0;
            if (part.shapes.len > 0) {
                const weights = actor.weights[part.node];
                try numbers.appendSlice(r.gpa, weights);
                for (weights, bending.shape_reach) |w, reach| extra += @abs(w) * reach;
            }
            try numbers.appendNTimes(r.gpa, 0, std.mem.alignForward(usize, numbers.items.len, 4) - numbers.items.len);
            known.bounds = .{ .center = bending.rest_bounds.center, .radius = bending.rest_bounds.radius + extra };
            if (bending.reach) |reach| {
                const joints = actor.jointsOf(part);
                try numbers.appendSlice(r.gpa, @ptrCast(joints));
                known.bounds = reach.bounds(joints, extra);
            }
            js.writeBuffer(bending.shares, 0, std.mem.sliceAsBytes(numbers.items));
            js.beginComputePass();
            js.setPipeline(r.deform_pipeline);
            js.setBindGroup(0, bending.group);
            js.dispatch(@intCast(std.math.divCeil(usize, mesh.vertices.len, 64) catch unreachable));
            js.endPass();
        }
    }

    /// Adds the mesh of a spray, for `updateSpray`. The spray must not move in memory until `removeSpray`.
    pub fn addSpray(r: *Renderer, spray: *const Spray) (error{ InvalidMesh, MeshAlreadyAdded } || Allocator.Error)!void {
        if (r.spray_pipeline == .none) {
            r.spray_layout = try r.computeLayout(&.{ "uniform", "storage" });
            r.spray_pipeline = try r.computePipeline(r.spray_layout, @embedFile("web/spray.wgsl"), "update");
        }
        try r.addMesh(&spray.mesh);
        errdefer r.removeMesh(&spray.mesh);
        try r.sprays.ensureUnusedCapacity(r.gpa, 1);
        const uniforms = try js.create(r.gpa, "createBuffer", .{ .size = @sizeOf(Spray.Uniforms), .usage = js.buffer_usage.uniform | js.buffer_usage.copy_dst });
        errdefer js.release(uniforms);
        const entries = [_]BufferEntry{
            .{ .binding = 0, .resource = .{ .buffer = uniforms } },
            .{ .binding = 1, .resource = .{ .buffer = r.meshes.getPtr(&spray.mesh).?.vertices } },
        };
        const group = try js.create(r.gpa, "createBindGroup", .{ .layout = r.spray_layout, .entries = entries });
        r.sprays.putAssumeCapacity(&spray.mesh, .{ .uniforms = uniforms, .group = group });
    }

    /// Releases what `addSpray` added.
    pub fn removeSpray(r: *Renderer, spray: *const Spray) void {
        if (r.sprays.fetchRemove(&spray.mesh)) |s| {
            js.release(s.value.group);
            js.release(s.value.uniforms);
        }
        r.removeMesh(&spray.mesh);
    }

    /// Does what `Spray.update` does, on the GPU.
    pub fn updateSpray(r: *Renderer, spray: *const Spray, time: f32, camera: scene_mod.Camera) error{UnknownMesh}!void {
        const known = r.sprays.get(&spray.mesh) orelse return error.UnknownMesh;
        r.meshes.getPtr(&spray.mesh).?.bounds = spray.bounds();
        const uniforms: Spray.Uniforms = .init(spray.*, time, camera);
        js.writeBuffer(known.uniforms, 0, std.mem.asBytes(&uniforms));
        js.beginComputePass();
        js.setPipeline(r.spray_pipeline);
        js.setBindGroup(0, known.group);
        js.dispatch(std.math.divCeil(u32, uniforms.count, 64) catch unreachable);
        js.endPass();
    }

    fn initDeform(r: *Renderer) Allocator.Error!void {
        r.deform_layout = try r.computeLayout(&.{ "uniform", "read-only-storage", "read-only-storage", "read-only-storage", "read-only-storage", "storage" });
        r.deform_pipeline = try r.computePipeline(r.deform_layout, @embedFile("web/deform.wgsl"), "deform");
    }

    fn makeBending(r: *Renderer, actor: *const Actor, part: @import("Model.zig").Part, vertices: Handle) Allocator.Error!Bending {
        const rest = part.mesh.vertices;
        const joint_count = if (part.skin) |s| actor.model.skins[s].joints.len else 0;
        const shape_reach = try r.gpa.alloc(f32, part.shapes.len);
        var b: Bending = .{ .reach = null, .shape_reach = shape_reach, .rest_bounds = part.mesh.bounds(), .settings = .none, .rest = .none, .influences = .none, .shapes = .none, .shares = .none, .group = .none };
        errdefer b.release(r.gpa);
        if (part.skin != null) b.reach = try .init(r.gpa, rest, part.influences, joint_count);

        const settings = [4]u32{ @intCast(rest.len), @intCast(part.shapes.len), @intFromBool(part.skin != null), 0 };
        b.settings = try r.upload(js.buffer_usage.uniform, std.mem.asBytes(&settings));
        b.rest = try r.upload(js.buffer_usage.storage, std.mem.sliceAsBytes(rest));
        const none = [4]u32{ 0, 0, 0, 0 };
        b.influences = try r.upload(js.buffer_usage.storage, if (part.skin != null) std.mem.sliceAsBytes(part.influences) else std.mem.asBytes(&none));
        const changes = try r.gpa.alloc([6]f32, @max(1, part.shapes.len * rest.len));
        defer r.gpa.free(changes);
        for (part.shapes, shape_reach, 0..) |shape, *farthest, i| {
            farthest.* = 0;
            for (changes[i * rest.len ..][0..rest.len], shape.positions, 0..) |*to, p, k| {
                const n = if (shape.normals.len > 0) shape.normals[k] else @import("math.zig").Vec3.zero;
                to.* = p.toArray() ++ n.toArray();
                farthest.* = @max(farthest.*, p.length());
            }
        }
        b.shapes = try r.upload(js.buffer_usage.storage, std.mem.sliceAsBytes(changes));
        const share_size = std.mem.alignForward(usize, part.shapes.len, 4) * @sizeOf(f32) + joint_count * @sizeOf(Mat4);
        b.shares = try js.create(r.gpa, "createBuffer", .{ .size = share_size, .usage = js.buffer_usage.storage | js.buffer_usage.copy_dst });
        var entries: [6]BufferEntry = undefined;
        for (&entries, [_]Handle{ b.settings, b.rest, b.influences, b.shapes, b.shares, vertices }, 0..) |*e, buffer, i| e.* = .{ .binding = i, .resource = .{ .buffer = buffer } };
        b.group = try js.create(r.gpa, "createBindGroup", .{ .layout = r.deform_layout, .entries = entries });
        return b;
    }

    /// Releases a mesh's GPU memory. Does nothing if it was not added.
    pub fn removeMesh(r: *Renderer, mesh: *const Mesh) void {
        const entry = r.meshes.fetchRemove(mesh) orelse return;
        js.release(entry.value.vertices);
        js.release(entry.value.indices);
    }

    /// Copies a texture to the GPU so that materials can use it. The texture is identified by its
    /// address, which must stay valid until `removeTexture`. Later changes to it have no effect.
    pub fn addTexture(r: *Renderer, texture: *const Texture) (error{ InvalidTexture, TextureAlreadyAdded } || Allocator.Error)!void {
        try texture.validate();
        if (r.textures.contains(texture)) return error.TextureAlreadyAdded;
        try r.textures.ensureUnusedCapacity(r.gpa, 1);
        r.textures.putAssumeCapacity(texture, try createTexture(r.gpa, texture.*));
    }

    /// Releases a texture's GPU memory. Does nothing if it was not added.
    pub fn removeTexture(r: *Renderer, texture: *const Texture) Allocator.Error!void {
        if (!r.textures.contains(texture)) return;
        if (std.mem.indexOfScalar(?*const Texture, &r.bound_pictures, texture) != null) {
            r.bound_pictures = @splat(null);
            try r.bindFrame();
        }
        const entry = r.textures.fetchRemove(texture).?;
        // Materials would otherwise keep referring to it.
        var it = r.materials.iterator();
        while (it.next()) |material| inline for (gpu.MaterialUniforms.slots) |name| {
            if (@field(material.value_ptr.value, name) == texture) {
                releaseMaterial(material.value_ptr.*);
                r.materials.removeByPtr(material.key_ptr);
                break;
            }
        };
        if (r.rect_groups.fetchRemove(texture)) |group| js.release(group.value);
        js.release(entry.value.view);
        js.release(entry.value.texture);
    }

    /// Copies an environment to the GPU so that scenes can use it. It is identified by its address,
    /// which must stay valid until `removeEnvironment`. Later changes to it have no effect.
    pub fn addEnvironment(r: *Renderer, environment: *const Environment) (error{EnvironmentAlreadyAdded} || Allocator.Error)!void {
        if (r.environments.contains(environment)) return error.EnvironmentAlreadyAdded;
        try r.environments.ensureUnusedCapacity(r.gpa, 1);
        r.environments.putAssumeCapacity(environment, try createEnvironment(r.gpa, environment.*));
    }

    /// Releases an environment's GPU memory. Does nothing if it was not added.
    pub fn removeEnvironment(r: *Renderer, environment: *const Environment) Allocator.Error!void {
        if (!r.environments.contains(environment)) return;
        if (r.bound_environment == environment) {
            r.bound_environment = null;
            try r.bindFrame();
        }
        const entry = r.environments.fetchRemove(environment).?;
        js.release(entry.value.view);
        js.release(entry.value.texture);
    }

    /// Copies probes to the GPU so that scenes can use them. They are identified by their address, which must
    /// stay valid until `removeProbes`. Later changes to them have no effect.
    pub fn addProbes(r: *Renderer, probes: *const Probes) (error{ InvalidProbes, ProbesAlreadyAdded } || Allocator.Error)!void {
        try probes.validate();
        if (r.probes.contains(probes)) return error.ProbesAlreadyAdded;
        try r.probes.ensureUnusedCapacity(r.gpa, 1);
        r.probes.putAssumeCapacity(probes, try r.upload(js.buffer_usage.storage, std.mem.sliceAsBytes(probes.probes)));
    }

    /// Releases the GPU memory of probes. Does nothing if they were not added.
    pub fn removeProbes(r: *Renderer, probes: *const Probes) Allocator.Error!void {
        if (!r.probes.contains(probes)) return;
        if (r.bound_probes == probes) {
            r.bound_probes = null;
            try r.bindFrame();
        }
        js.release(r.probes.fetchRemove(probes).?.value);
    }

    fn createEnvironment(gpa: Allocator, e: Environment) Allocator.Error!GpuTexture {
        const handle = try js.create(gpa, "createTexture", .{
            .size = .{ e.width, e.height },
            .mipLevelCount = e.levels,
            .format = "rgba16float",
            .usage = js.texture_usage.texture_binding | js.texture_usage.copy_dst,
        });
        errdefer js.release(handle);
        for (0..e.levels) |i| {
            const level = e.level(@intCast(i));
            try js.writeTexture(gpa, .{
                .to = .{ .texture = handle, .mipLevel = i },
                .layout = .{ .bytesPerRow = level.width * @sizeOf([4]f16) },
                .size = .{ level.width, level.height },
            }, std.mem.sliceAsBytes(e.pixels[level.start..][0 .. @as(usize, level.width) * level.height]));
        }
        return .{ .texture = handle, .view = try js.createView(gpa, handle, .{}) };
    }

    fn createTexture(gpa: Allocator, texture: Texture) Allocator.Error!GpuTexture {
        const size = [2]u32{ texture.width, texture.height };
        const handle = try js.create(gpa, "createTexture", .{
            .size = size,
            .mipLevelCount = texture.levels,
            .format = switch (texture.encoding) {
                .srgb => "rgba8unorm-srgb",
                .linear => "rgba8unorm",
            },
            .usage = js.texture_usage.texture_binding | js.texture_usage.copy_dst,
        });
        errdefer js.release(handle);
        for (0..texture.levels) |i| {
            const level = texture.level(@intCast(i));
            const pixels = texture.pixels[level.start..][0 .. @as(usize, level.width) * level.height];
            try js.writeTexture(gpa, .{
                .to = .{ .texture = handle, .mipLevel = i },
                .layout = .{ .bytesPerRow = level.width * 4 },
                .size = .{ level.width, level.height },
            }, std.mem.sliceAsBytes(pixels));
        }
        return .{ .texture = handle, .view = try js.createView(gpa, handle, .{}) };
    }

    fn sampler(r: *Renderer, key: SamplerKey) Allocator.Error!Handle {
        const entry = try r.samplers.getOrPut(r.gpa, key);
        errdefer r.samplers.removeByPtr(entry.key_ptr);
        if (!entry.found_existing) {
            const modes = [_][]const u8{ "repeat", "mirror-repeat", "clamp-to-edge" };
            entry.value_ptr.* = try js.create(r.gpa, "createSampler", .{
                .magFilter = @tagName(key.filter),
                .minFilter = @tagName(key.filter),
                .mipmapFilter = @tagName(key.filter),
                .addressModeU = modes[@intFromEnum(key.wrap_u)],
                .addressModeV = modes[@intFromEnum(key.wrap_v)],
            });
        }
        return entry.value_ptr.*;
    }

    fn pipelineKey(r: Renderer, mirrored: bool, material: Material) PipelineKey {
        return .{ .mirrored = mirrored, .double_sided = material.double_sided, .blend = switch (material.alpha) {
            .blend => .over,
            .add => .add,
            else => .none,
        }, .samples = r.depth.samples, .linear = r.light.texture != .none, .traits = r.traits.with(material) };
    }

    /// For drawing something that is not an instance.
    fn specialPipelineKey(r: Renderer, pass: @FieldType(PipelineKey, "pass")) PipelineKey {
        return .{ .pass = pass, .samples = r.depth.samples, .linear = r.light.texture != .none, .traits = .{ .GLOW = r.traits.GLOW, .LIGHT_PICTURES = r.traits.GLOW and r.traits.LIGHT_PICTURES } };
    }

    const Factors = struct { operation: []const u8 = "add", srcFactor: []const u8, dstFactor: []const u8 };
    const Blend = struct { color: Factors, alpha: Factors };
    const over: Blend = .{
        .color = .{ .srcFactor = "src-alpha", .dstFactor = "one-minus-src-alpha" },
        .alpha = .{ .srcFactor = "one", .dstFactor = "one-minus-src-alpha" },
    };

    const adding: Blend = .{
        .color = .{ .srcFactor = "src-alpha", .dstFactor = "one" },
        .alpha = .{ .srcFactor = "zero", .dstFactor = "one" },
    };

    const light_format = "rgba16float";

    fn colorFormat() []const u8 {
        return if (js.canvasIsBgra()) "bgra8unorm-srgb" else "rgba8unorm-srgb";
    }

    fn shadowPipelineKey(material: Material) PipelineKey {
        return .{ .pass = if (material.alpha == .cutout) .shadow_cutout else .shadow };
    }

    fn preparePipeline(r: *Renderer, key: PipelineKey) Allocator.Error!void {
        const entry = try r.pipelines.getOrPut(r.gpa, key);
        if (entry.found_existing) return;
        errdefer r.pipelines.removeByPtr(entry.key_ptr);
        if (key.pass == .sky) {
            entry.value_ptr.* = try js.create(r.gpa, "createRenderPipeline", .{
                .layout = r.pipeline_layout,
                .vertex = .{ .module = r.shader, .entryPoint = "sky_vertex" },
                .fragment = .{ .module = r.shader, .entryPoint = "sky_fragment", .targets = .{.{ .format = if (key.linear) light_format else colorFormat() }} },
                .primitive = .{ .topology = "triangle-list" },
                .depthStencil = .{ .format = depth_format, .depthWriteEnabled = false, .depthCompare = "less-equal" },
                .multisample = .{ .count = key.samples },
            });
            return;
        }
        if (key.pass == .line) {
            entry.value_ptr.* = try js.create(r.gpa, "createRenderPipeline", .{
                .layout = r.pipeline_layout,
                .vertex = .{ .module = r.shader, .entryPoint = "line_vertex", .buffers = gpu.line_buffers },
                .fragment = .{ .module = r.shader, .entryPoint = "line_fragment", .targets = .{.{ .format = if (key.linear) light_format else colorFormat() }} },
                .primitive = .{ .topology = "triangle-list" },
                .depthStencil = .{ .format = depth_format, .depthWriteEnabled = true, .depthCompare = "less" },
                .multisample = .{ .count = key.samples },
            });
            return;
        }
        if (key.pass != .main) {
            const Fragment = struct { module: Handle, entryPoint: []const u8 = "shadow_fragment", targets: [0]u32 = .{} };
            entry.value_ptr.* = try js.create(r.gpa, "createRenderPipeline", .{
                .layout = r.shadow_pipeline_layout,
                .vertex = .{ .module = r.shader, .entryPoint = "shadow_vertex", .buffers = gpu.vertex_buffers },
                .fragment = if (key.pass == .shadow_cutout) @as(?Fragment, .{ .module = r.shader }) else null,
                .primitive = .{ .topology = "triangle-list" },
                .depthStencil = .{ .format = depth_format, .depthWriteEnabled = true, .depthCompare = "less" },
            });
            return;
        }
        entry.value_ptr.* = try js.create(r.gpa, "createRenderPipeline", .{
            .layout = r.pipeline_layout,
            .vertex = .{ .module = r.shader, .entryPoint = "vertex", .buffers = gpu.vertex_buffers },
            .fragment = .{ .module = r.shader, .entryPoint = "fragment", .constants = key.traits, .targets = .{.{
                .format = if (key.linear) light_format else colorFormat(),
                .blend = @as(?Blend, switch (key.blend) {
                    .none => null,
                    .over => over,
                    .add => adding,
                }),
            }} },
            .primitive = .{
                .topology = "triangle-list",
                .cullMode = if (key.double_sided) "none" else "back",
                .frontFace = if (key.mirrored) "cw" else "ccw",
            },
            .depthStencil = .{ .format = depth_format, .depthWriteEnabled = key.blend == .none, .depthCompare = "less" },
            .multisample = .{ .count = key.samples },
        });
    }

    /// Brings the GPU's copy of a material up to date.
    fn prepare(r: *Renderer, run: gpu.Run) Allocator.Error!void {
        const source = run.material;
        const value: Material = if (source) |m| m.* else .{};
        try r.preparePipeline(r.pipelineKey(run.mirrored, value));
        if (!value.alpha.mixes()) try r.preparePipeline(shadowPipelineKey(value));
        if (r.materials.getPtr(source)) |known| {
            known.last_used = r.frame;
            if (std.meta.eql(known.value, value)) return;
            releaseMaterial(known.*);
            _ = r.materials.remove(source);
        }
        try r.materials.ensureUnusedCapacity(r.gpa, 1);
        const uniforms: gpu.MaterialUniforms = .init(value);
        const buffer = try js.create(r.gpa, "createBuffer", .{
            .size = @sizeOf(gpu.MaterialUniforms),
            .usage = js.buffer_usage.uniform | js.buffer_usage.copy_dst,
        });
        errdefer js.release(buffer);
        js.writeBuffer(buffer, 0, std.mem.asBytes(&uniforms));

        const slots = gpu.MaterialUniforms.slots;
        const Resource = union(enum) {
            buffer: Handle,
            object: Handle,

            pub fn jsonStringify(resource: @This(), jw: anytype) !void {
                switch (resource) {
                    .buffer => |b| try jw.write(.{ .buffer = b }),
                    .object => |o| try jw.write(o),
                }
            }
        };
        var entries: [1 + 2 * slots.len]struct { binding: u32, resource: Resource } = undefined;
        entries[0] = .{ .binding = 0, .resource = .{ .buffer = buffer } };
        inline for (slots, 0..) |name, i| {
            const texture = @field(value, name);
            const key: SamplerKey = if (texture) |t| .{ .filter = t.filter, .wrap_u = t.wrap_u, .wrap_v = t.wrap_v } else .{};
            const view = if (texture) |t| r.textures.getPtr(t).?.view else r.blank.view;
            entries[1 + 2 * i] = .{ .binding = 1 + 2 * i, .resource = .{ .object = try r.sampler(key) } };
            entries[2 + 2 * i] = .{ .binding = 2 + 2 * i, .resource = .{ .object = view } };
        }
        const group = try js.create(r.gpa, "createBindGroup", .{ .layout = r.material_layout, .entries = entries });
        r.materials.putAssumeCapacity(source, .{ .value = value, .uniforms = buffer, .group = group, .last_used = r.frame });
    }

    fn releaseMaterial(material: GpuMaterial) void {
        js.release(material.group);
        js.release(material.uniforms);
    }

    /// Forgets materials that have not been used for a while; the caller may have freed them.
    fn dropUnusedMaterials(r: *Renderer) void {
        const patience = 256;
        if (r.frame % patience != 0) return;
        var it = r.materials.iterator();
        while (it.next()) |entry| if (entry.value_ptr.last_used + patience < r.frame) {
            releaseMaterial(entry.value_ptr.*);
            r.materials.removeByPtr(entry.key_ptr);
        };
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
        const small = try r.gpa.alloc(Packed, instances.len);
        defer r.gpa.free(small);
        for (small, instances) |*to, *from| to.* = .init(from);
        const buffer = try r.upload(js.buffer_usage.vertex | js.buffer_usage.storage, std.mem.sliceAsBytes(small));
        errdefer js.release(buffer);
        var batch: Batch = .{ .runs = try runs.toOwnedSlice(r.gpa), .instances = buffer };
        errdefer r.gpa.free(batch.runs);
        try r.prepareCulling(&batch, small.len);
        return batch;
    }

    fn prepareCulling(r: *Renderer, batch: *Batch, count: usize) Allocator.Error!void {
        var larges: u32 = 0;
        for (batch.runs) |b| larges += @intFromBool(isCulled(b.run));
        if (larges == 0) return;
        if (r.cull_pipeline == .none) try r.initCulling();
        const visible = try js.create(r.gpa, "createBuffer", .{ .size = count * @sizeOf(Packed), .usage = js.buffer_usage.vertex | js.buffer_usage.storage });
        errdefer js.release(visible);
        const draws = try js.create(r.gpa, "createBuffer", .{ .size = larges * @sizeOf(IndirectDraw), .usage = js.buffer_usage.indirect | js.buffer_usage.storage | js.buffer_usage.copy_dst });
        errdefer js.release(draws);
        errdefer releaseCulling(batch.runs);
        var index: u32 = 0;
        for (batch.runs) |*b| {
            if (!isCulled(b.run)) continue;
            const sphere = r.meshes.getPtr(b.run.mesh).?.bounds;
            const Settings = extern struct { center: [3]f32, radius: f32, first: u32, count: u32, index: u32, padding: u32 = 0 };
            const settings = try r.upload(js.buffer_usage.uniform, std.mem.asBytes(&Settings{ .center = sphere.center.toArray(), .radius = sphere.radius, .first = b.run.first, .count = b.run.count, .index = index }));
            errdefer js.release(settings);
            var entries: [5]BufferEntry = undefined;
            for (&entries, [_]Handle{ r.cull_view, settings, batch.instances, visible, draws }, 0..) |*e, handle, i| e.* = .{ .binding = i, .resource = .{ .buffer = handle } };
            b.cull = .{ .settings = settings, .group = try js.create(r.gpa, "createBindGroup", .{ .layout = r.cull_layout, .entries = entries }), .index = index };
            index += 1;
        }
        batch.visible = visible;
        batch.draws = draws;
    }

    const IndirectDraw = extern struct { index_count: u32, instance_count: u32 = 0, first_index: u32 = 0, base_vertex: u32 = 0, first_instance: u32 = 0 };
    const BufferEntry = struct { binding: usize, resource: struct { buffer: Handle } };

    /// The order of blended instances matters, and culling does not keep it.
    fn isCulled(run: gpu.Run) bool {
        const blends = if (run.material) |m| m.alpha.mixes() else false;
        return !blends and run.count >= Batch.large;
    }

    fn releaseCulling(runs: []Batch.Run) void {
        for (runs) |b| if (b.cull) |c| {
            js.release(c.group);
            js.release(c.settings);
        };
    }

    fn initCulling(r: *Renderer) Allocator.Error!void {
        r.cull_view = try js.create(r.gpa, "createBuffer", .{ .size = 6 * 16, .usage = js.buffer_usage.uniform | js.buffer_usage.copy_dst });
        r.cull_layout = try r.computeLayout(&.{ "uniform", "uniform", "read-only-storage", "storage", "storage" });
        r.cull_pipeline = try r.computePipeline(r.cull_layout, @embedFile("web/cull.wgsl"), "cull");
    }

    fn computeLayout(r: *Renderer, comptime kinds: []const []const u8) Allocator.Error!Handle {
        var entries: [kinds.len]struct { binding: usize, visibility: u32 = js.stage.compute, buffer: struct { type: []const u8 } } = undefined;
        for (&entries, kinds, 0..) |*e, kind, i| e.* = .{ .binding = i, .buffer = .{ .type = kind } };
        return js.create(r.gpa, "createBindGroupLayout", .{ .entries = entries });
    }

    fn computePipeline(r: *Renderer, group_layout: Handle, code: []const u8, name: []const u8) Allocator.Error!Handle {
        const layout = try js.create(r.gpa, "createPipelineLayout", .{ .bindGroupLayouts = .{group_layout} });
        defer js.release(layout);
        const module = try js.create(r.gpa, "createShaderModule", .{ .code = code });
        defer js.release(module);
        return js.create(r.gpa, "createComputePipeline", .{ .layout = layout, .compute = .{ .module = module, .entryPoint = name } });
    }

    /// Finds the instances of large runs that are in view, unless all or none are.
    fn cull(r: *Renderer, batches: []const Batch, frustum: geometry.Frustum) void {
        var passing = false;
        for (batches) |batch| for (batch.runs) |*b| {
            const c = b.cull orelse continue;
            b.partly = frustum.overlapsBox(b.bounds) and !frustum.containsBox(b.bounds);
            if (!b.partly) continue;
            js.writeBuffer(batch.draws, c.index * @sizeOf(IndirectDraw), std.mem.asBytes(&IndirectDraw{ .index_count = r.meshes.getPtr(b.run.mesh).?.index_count }));
            if (!passing) {
                var planes: [6][4]f32 = undefined;
                for (&planes, frustum.planes) |*to, p| to.* = p.normal.toArray() ++ .{p.distance};
                js.writeBuffer(r.cull_view, 0, std.mem.asBytes(&planes));
                js.beginComputePass();
                js.setPipeline(r.cull_pipeline);
                passing = true;
            }
            js.setBindGroup(0, c.group);
            js.dispatch(std.math.divCeil(u32, b.run.count, 64) catch unreachable);
        };
        if (passing) js.endPass();
    }

    pub fn destroyBatch(r: *Renderer, batch: *Batch) void {
        js.release(batch.instances);
        releaseCulling(batch.runs);
        if (batch.visible != .none) {
            js.release(batch.visible);
            js.release(batch.draws);
        }
        r.gpa.free(batch.runs);
        batch.* = undefined;
    }

    /// Draws `scene` to the canvas. On error nothing is drawn.
    ///
    /// Neighbouring instances with the same mesh share a draw call, so keep them together.
    pub fn render(r: *Renderer, scene: Scene, frame: Frame) RenderError!void {
        return r.renderWithBatches(scene, &.{}, frame);
    }

    /// Like `render`, but draws `batches` first, in addition to the scene's own instances. Blended
    /// instances in batches are not sorted by distance.
    pub fn renderWithBatches(r: *Renderer, scene: Scene, batches: []const Batch, frame: Frame) RenderError!void {
        const aspect = @as(f32, @floatFromInt(frame.width)) / @as(f32, @floatFromInt(frame.height));
        try scene.validateLighting();
        const list: shadows.List = try .init(scene);
        var uniforms: gpu.Uniforms = try .init(scene, aspect, &list);
        uniforms.viewport = .{ @floatFromInt(frame.width), @floatFromInt(frame.height) };
        for (scene.overlay) |rect| {
            try rect.validate();
            if (rect.texture) |t| if (!r.textures.contains(t)) return error.UnknownTexture;
        }
        const pictures = try scene.lightPictures();
        for (pictures) |picture| if (picture) |t| if (!r.textures.contains(t)) return error.UnknownTexture;
        if (scene.probes) |p| if (!r.probes.contains(p)) return error.UnknownProbes;
        if (scene.surroundings) |s| if (!r.environments.contains(s.map)) return error.UnknownEnvironment;
        for (batches) |batch| {
            for (batch.runs) |b| {
                if (!r.meshes.contains(b.run.mesh)) return error.UnknownMesh;
                try r.validateMaterial(b.run.material);
            }
        }

        const view = try scene.camera.view(aspect);
        const seen = &r.seen.list;
        try seen.gather(r.gpa, view, Known{ .renderer = r }, scene.instances, true);
        const casters = r.casters[0..list.len];
        var shadow_views: [shadows.max_shadows]View = undefined;
        for (list.slice(), 0..) |shadow, i| {
            shadow_views[i] = shadow.camera.view(1) catch return error.InvalidShadow;
            try casters[i].list.gather(r.gpa, shadow_views[i], Known{ .renderer = r }, scene.instances, false);
        }

        try r.resize(frame.width, frame.height, if (scene.antialias) 4 else 1, scene.finish);
        if (list.len > 0) try r.resizeShadowMaps(scene.shadow_map_size, list.len);

        if (scene.point_lights.len > 0) {
            try r.light_grid.fill(r.gpa, scene.camera, aspect, scene.point_lights);
            uniforms.grid_scale = r.light_grid.scale;
            uniforms.grid_offset = r.light_grid.offset;
            const lights = try gpu.Uniforms.pointLights(r.gpa, scene, &list);
            defer r.gpa.free(lights);
            const words = r.light_grid.words.items;
            const new = [_]bool{ try r.point_lights.reserve(r.gpa, std.mem.sliceAsBytes(lights).len), try r.light_words.reserve(r.gpa, std.mem.sliceAsBytes(words).len) };
            if (new[0] or new[1]) try r.bindFrame();
            js.writeBuffer(r.point_lights.handle, 0, std.mem.sliceAsBytes(lights));
            js.writeBuffer(r.light_words.handle, 0, std.mem.sliceAsBytes(words));
        }
        if (scene.probes) |p| if (r.bound_probes != p) {
            r.bound_probes = p;
            try r.bindFrame();
        };
        if (!std.meta.eql(pictures, r.bound_pictures)) {
            r.bound_pictures = pictures;
            try r.bindFrame();
        }
        if (scene.surroundings) |s| {
            if (r.bound_environment != s.map) {
                r.bound_environment = s.map;
                try r.bindFrame();
            }
        }
        r.traits = .ofScene(scene);
        const draws_sky = scene.surroundings != null or uniforms.glow_count > 0;
        if (draws_sky) try r.preparePipeline(r.specialPipelineKey(.sky));

        if (scene.lines.len > 0) {
            try r.preparePipeline(r.specialPipelineKey(.line));
            _ = try r.lines.reserve(r.gpa, scene.lines.len * @sizeOf(scene_mod.Line));
            js.writeBuffer(r.lines.handle, 0, std.mem.sliceAsBytes(scene.lines));
        }

        if (scene.overlay.len > 0) {
            for (scene.overlay) |rect| try r.prepareRectGroup(rect.texture);
            _ = try r.rects.reserve(r.gpa, scene.overlay.len * @sizeOf(Rect));
            js.writeBuffer(r.rects.handle, 0, std.mem.sliceAsBytes(scene.overlay));
        }

        r.frame += 1;
        for (batches) |batch| {
            for (batch.runs) |b| try r.prepare(b.run);
        }
        for (seen.runs.items) |run| try r.prepare(run);
        for (casters) |c| for (c.list.runs.items) |run| try r.prepare(run);
        // The sky and lines borrow the default material's bindings.
        if (draws_sky or scene.lines.len > 0) try r.prepare(.{ .mesh = undefined, .material = null, .mirrored = false, .first = 0, .count = 0 });
        r.dropUnusedMaterials();

        r.stats = .{};
        js.writeBuffer(r.uniforms, 0, std.mem.asBytes(&uniforms));
        try r.seen.send(r.gpa);
        for (casters) |*c| try c.send(r.gpa);
        for (list.slice(), 0..) |shadow, i| {
            const layer = r.shadow_maps.layers[i];
            js.writeBuffer(layer.uniforms, 0, std.mem.asBytes(&shadow.projection));
            try js.beginPass(r.gpa, .{ .colorAttachments = [0]u32{}, .depthStencilAttachment = .{
                .view = layer.view,
                .depthClearValue = 1,
                .depthLoadOp = "clear",
                .depthStoreOp = "store",
            } });
            js.setBindGroup(0, layer.group);
            for (batches) |batch| {
                js.setVertexBuffer(1, batch.instances);
                for (batch.runs) |b| {
                    const material: Material = if (b.run.material) |m| m.* else .{};
                    if (material.alpha.mixes() or !shadow_views[i].frustum.overlapsBox(b.bounds)) continue;
                    r.draw(b.run, shadowPipelineKey(material));
                }
            }
            const cast = casters[i].list.runs.items;
            if (cast.len > 0) js.setVertexBuffer(1, casters[i].buffer.handle);
            for (cast) |run| r.draw(run, shadowPipelineKey(if (run.material) |m| m.* else .{}));
            js.endPass();
        }
        r.stats = .{};

        r.cull(batches, view.frustum);
        const canvas = js.canvasView();
        defer js.release(canvas);
        const target = if (scene.finish != null) r.light.view else canvas;
        const background = scene.background;
        try js.beginPass(r.gpa, .{
            .colorAttachments = .{.{
                .view = if (scene.antialias) r.color.view else target,
                .resolveTarget = if (scene.antialias) @as(?Handle, target) else null,
                .clearValue = .{ background.x, background.y, background.z, 1 },
                .loadOp = "clear",
                .storeOp = if (scene.antialias) "discard" else "store",
            }},
            .depthStencilAttachment = .{
                .view = r.depth.view,
                .depthClearValue = 1,
                .depthLoadOp = "clear",
                .depthStoreOp = "discard",
            },
        });
        js.setBindGroup(0, r.bind_group);
        for ([_]bool{ false, true }) |blend| {
            if (blend and scene.lines.len > 0) {
                js.setPipeline(r.pipelines.get(r.specialPipelineKey(.line)).?);
                js.setBindGroup(1, r.materials.getPtr(null).?.group);
                js.setVertexBuffer(0, r.lines.handle);
                js.draw(6, @intCast(scene.lines.len), 0);
            }
            if (blend and draws_sky) {
                js.setPipeline(r.pipelines.get(r.specialPipelineKey(.sky)).?);
                // Unused, but every binding of the layout must be set.
                js.setBindGroup(1, r.materials.getPtr(null).?.group);
                js.draw(3, 1, 0);
            }
            for (batches) |batch| {
                js.setVertexBuffer(1, batch.instances);
                for (batch.runs) |b| {
                    const run_blends = if (b.run.material) |m| m.alpha.mixes() else false;
                    if (run_blends != blend or !view.frustum.overlapsBox(b.bounds)) continue;
                    if (b.partly) {
                        r.bindForDraw(b.run, r.pipelineKey(b.run.mirrored, if (b.run.material) |m| m.* else .{}));
                        js.setVertexBufferAt(1, batch.visible, b.run.first * @sizeOf(Packed));
                        js.drawIndexedIndirect(batch.draws, b.cull.?.index * @sizeOf(IndirectDraw));
                        js.setVertexBuffer(1, batch.instances);
                    } else r.drawVisible(b.run);
                }
            }
            const runs = if (blend) seen.runs.items[seen.solid_runs..] else seen.runs.items[0..seen.solid_runs];
            if (runs.len > 0) js.setVertexBuffer(1, r.seen.buffer.handle);
            for (runs) |run| r.drawVisible(run);
        }
        js.endPass();
        if (scene.finish) |f| try r.finish(f, canvas);
        if (scene.overlay.len > 0) try r.drawOverlay(scene.overlay, canvas);
        js.submit();
    }

    fn prepareRectGroup(r: *Renderer, texture: ?*const Texture) Allocator.Error!void {
        const entry = try r.rect_groups.getOrPut(r.gpa, texture);
        if (entry.found_existing) return;
        errdefer r.rect_groups.removeByPtr(entry.key_ptr);
        const key: SamplerKey = if (texture) |t| .{ .filter = t.filter, .wrap_u = t.wrap_u, .wrap_v = t.wrap_v } else .{};
        entry.value_ptr.* = try js.create(r.gpa, "createBindGroup", .{ .layout = r.rect_layout, .entries = .{
            .{ .binding = 1, .resource = try r.sampler(key) },
            .{ .binding = 2, .resource = if (texture) |t| r.textures.getPtr(t).?.view else r.blank.view },
        } });
    }

    fn drawOverlay(r: *Renderer, rects: []const Rect, canvas: Handle) Allocator.Error!void {
        try js.beginPass(r.gpa, .{ .colorAttachments = .{.{ .view = canvas, .loadOp = "load", .storeOp = "store" }} });
        js.setPipeline(r.rect_pipeline);
        js.setBindGroup(0, r.bind_group);
        js.setVertexBuffer(0, r.rects.handle);
        // Neighbours with the same texture share a draw call.
        var start: usize = 0;
        for (rects, 1..) |rect, end| {
            if (end < rects.len and rects[end].texture == rect.texture) continue;
            js.setBindGroup(1, r.rect_groups.get(rect.texture).?);
            js.draw(6, @intCast(end - start), @intCast(start));
            r.stats.draw_calls += 1;
            start = end;
        }
        js.endPass();
    }

    /// Draws the picture from `light`.
    fn finish(r: *Renderer, f: Finish, canvas: Handle) Allocator.Error!void {
        js.writeBuffer(r.finish_uniforms, 0, std.mem.asBytes(&gpu.FinishUniforms.init(f)));
        const levels = r.bloom.levels[0..r.bloom.len];
        for (levels) |l| try r.cover(l.down.view, r.shrink_pipeline, l.down_group);
        for (0..levels.len) |i| {
            const l = levels[levels.len - 1 - i];
            if (l.up_group != .none) try r.cover(l.up.view, r.grow_pipeline, l.up_group);
        }
        try r.cover(canvas, r.finish_pipeline, r.finish_group);
    }

    /// Fills all of an image.
    fn cover(r: *Renderer, image: Handle, pipeline: Handle, group: Handle) Allocator.Error!void {
        try js.beginPass(r.gpa, .{ .colorAttachments = .{.{ .view = image, .loadOp = "clear", .storeOp = "store" }} });
        js.setPipeline(pipeline);
        js.setBindGroup(0, group);
        js.draw(3, 1, 0);
        js.endPass();
    }

    /// Makes the images that are drawn to besides the canvas.
    fn resize(r: *Renderer, width: u32, height: u32, samples: u32, finish_used: ?Finish) Allocator.Error!void {
        const linear = finish_used != null;
        const blooms = if (finish_used) |f| f.bloom > 0 else false;
        if (r.depth.width == width and r.depth.height == height and r.depth.samples == samples and
            (r.light.texture != .none) == linear and (r.bloom.len > 0) == blooms) return;
        const depth = try createTarget(r.gpa, width, height, samples, depth_format);
        errdefer depth.release();
        const format = if (linear) light_format else colorFormat();
        const color: Target = if (samples > 1) try createTarget(r.gpa, width, height, samples, format) else .{};
        errdefer color.release();
        const light: Target = if (linear) try createTarget(r.gpa, width, height, 1, light_format) else .{};
        errdefer light.release();
        if (linear) {
            r.bloom.release();
            if (blooms) try r.makeBloom(light);
            const group = try r.finishGroup(light.view, if (blooms) r.bloom.levels[0].glow() else r.blank_environment.view);
            if (r.finish_group != .none) js.release(r.finish_group);
            r.finish_group = group;
        }
        r.light.release();
        r.light = light;
        r.depth.release();
        r.color.release();
        r.depth = depth;
        r.color = color;
    }

    fn finishGroup(r: *Renderer, image: Handle, smaller: Handle) Allocator.Error!Handle {
        return js.create(r.gpa, "createBindGroup", .{ .layout = r.finish_layout, .entries = .{
            .{ .binding = 0, .resource = .{ .buffer = r.finish_uniforms } },
            .{ .binding = 1, .resource = image },
            .{ .binding = 2, .resource = smaller },
            .{ .binding = 3, .resource = r.edge_sampler },
        } });
    }

    fn makeBloom(r: *Renderer, light: Target) Allocator.Error!void {
        const b = &r.bloom;
        errdefer b.release();
        var buffer: [finish_mod.max_bloom_levels][2]u32 = undefined;
        var from = light.view;
        for (finish_mod.bloomSizes(light.width, light.height, &buffer)) |size| {
            const down = try createTarget(r.gpa, size[0], size[1], 1, light_format);
            errdefer down.release();
            b.levels[b.len] = .{ .down = down, .down_group = try r.finishGroup(from, r.blank_environment.view) };
            b.len += 1;
            from = down.view;
        }
        var i = b.len - 1;
        while (i > 0) {
            i -= 1;
            const level = &b.levels[i];
            level.up = try createTarget(r.gpa, level.down.width, level.down.height, 1, light_format);
            level.up_group = try r.finishGroup(level.down.view, b.levels[i + 1].glow());
        }
    }

    fn createTarget(gpa: Allocator, width: u32, height: u32, samples: u32, format: []const u8) Allocator.Error!Target {
        const texture = try js.create(gpa, "createTexture", .{
            .size = .{ width, height },
            .sampleCount = samples,
            .format = format,
            .usage = @as(u32, js.texture_usage.render_attachment) | @as(u32, if (samples == 1) js.texture_usage.texture_binding else 0),
        });
        errdefer js.release(texture);
        return .{
            .width = width,
            .height = height,
            .samples = samples,
            .texture = texture,
            .view = try js.createView(gpa, texture, .{}),
        };
    }

    fn drawVisible(r: *Renderer, run: gpu.Run) void {
        r.draw(run, r.pipelineKey(run.mirrored, if (run.material) |m| m.* else .{}));
    }

    fn draw(r: *Renderer, run: gpu.Run, pipeline: PipelineKey) void {
        r.bindForDraw(run, pipeline);
        js.drawIndexed(r.meshes.getPtr(run.mesh).?.index_count, run.count, run.first);
    }

    fn bindForDraw(r: *Renderer, run: gpu.Run, pipeline: PipelineKey) void {
        const mesh = r.meshes.getPtr(run.mesh).?;
        js.setPipeline(r.pipelines.get(pipeline).?);
        js.setBindGroup(1, r.materials.getPtr(run.material).?.group);
        js.setVertexBuffer(0, mesh.vertices);
        js.setIndexBuffer(mesh.indices);
        r.stats.instances += run.count;
        r.stats.draw_calls += 1;
    }

    fn validateInstances(r: *Renderer, instances: []const Instance) RenderError!void {
        var known: ?*const Mesh = null;
        var known_material: ?*const Material = null;
        for (instances) |*instance| {
            try instance.validate();
            if (instance.mesh != known) {
                if (!r.meshes.contains(instance.mesh)) return error.UnknownMesh;
                known = instance.mesh;
            }
            if (instance.material != known_material) {
                try r.validateMaterial(instance.material);
                known_material = instance.material;
            }
        }
    }

    fn validateMaterial(r: *Renderer, source: ?*const Material) RenderError!void {
        const material = source orelse return;
        try material.validate();
        inline for (gpu.MaterialUniforms.slots) |name| {
            if (@field(material, name)) |texture| if (!r.textures.contains(texture)) return error.UnknownTexture;
        }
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
    /// How many canvas pixels there are to a pixel of the page, for the size of texts and widgets.
    scale: f32 = 1,
    /// Positions are in canvas pixels.
    input: *const Input,
    /// Plays sounds. Browsers keep quiet until the user clicks or presses a key; until then, sounds
    /// go by unheard.
    audio: *Mixer,
};

/// Hides the pointer and lets it move without end from the next click on, until the user presses
/// Escape. `Input.pointer_captured` tells when it is so.
pub const capturePointer = js.capturePointer;

/// Makes `App` the program that zenity.js runs. Call it in a `comptime` block of the root file.
///
/// `App` needs `init(app: *App, gpa: Allocator, renderer: *Renderer) !void` and
/// `frame(app: *App, renderer: *Renderer, frame: Frame) !void`.
pub fn exportApp(comptime App: type) void {
    const entry = struct {
        var app: App = undefined;
        var renderer: Renderer = undefined;
        var input: Input = .{};
        var audio: Mixer = .{};
        var piece: [512][2]f32 = undefined;
        /// For the names of keys.
        var name: [32]u8 = undefined;

        fn init() callconv(.c) void {
            const gpa = std.heap.wasm_allocator;
            renderer = Renderer.init(gpa) catch |err| return report(err);
            app.init(gpa, &renderer) catch |err| report(err);
        }

        fn frame(time: f64, width: u32, height: u32, scale: f32) callconv(.c) void {
            app.frame(&renderer, .{ .time = time, .width = width, .height = height, .scale = scale, .input = &input, .audio = &audio }) catch |err| report(err);
            input.endFrame();
        }

        /// Whether the page needs to open an output for sound.
        fn audioUsed() callconv(.c) bool {
            return audio.used;
        }

        /// Works out the next `count` frames of sound, at most 512, and returns where they are.
        fn mix(count: usize, rate: u32) callconv(.c) *const [512][2]f32 {
            audio.mix(piece[0..@min(count, piece.len)], rate);
            return &piece;
        }

        fn nameBuffer() callconv(.c) [*]u8 {
            return &name;
        }

        /// The page has put the key's name into the buffer.
        fn key(len: usize, down: bool) callconv(.c) void {
            const known = std.meta.stringToEnum(Input.Key, name[0..@min(len, name.len)]) orelse return;
            input.handle(.{ .key = .{ .key = known, .down = down } });
        }

        fn text(character: u32) callconv(.c) void {
            input.handle(.{ .text = std.math.cast(u21, character) orelse return });
        }

        /// Browsers count the buttons in the same order.
        fn button(index: u32, down: bool) callconv(.c) void {
            input.handle(.{ .button = .{ .button = std.enums.fromInt(Input.Button, index) orelse return, .down = down } });
        }

        fn pointer(x: f32, y: f32, dx: f32, dy: f32) callconv(.c) void {
            input.handle(.{ .pointer = .{ .position = .{ x, y }, .movement = .{ dx, dy } } });
        }

        fn pointerCaptured(captured: bool) callconv(.c) void {
            input.handle(.{ .pointer_captured = captured });
        }

        fn wheel(dx: f32, dy: f32) callconv(.c) void {
            input.handle(.{ .wheel = .{ dx, dy } });
        }

        fn touch(id: u32, phase: u32, x: f32, y: f32) callconv(.c) void {
            input.handle(.{ .touch = .{ .id = id, .phase = switch (phase) {
                0 => .down,
                1 => .move,
                else => .up,
            }, .position = .{ x, y } } });
        }

        /// Browsers have down as positive.
        fn gamepad(index: u32, connected: bool, buttons: u32, lx: f32, ly: f32, rx: f32, ry: f32, lt: f32, rt: f32) callconv(.c) void {
            const state: Input.PadState = .{ .buttons = buttons, .left = .{ lx, -ly }, .right = .{ rx, -ry }, .left_trigger = lt, .right_trigger = rt };
            input.handle(.{ .gamepad = .{ .index = index, .state = if (connected) state else null } });
        }

        fn focusLost() callconv(.c) void {
            input.handle(.focus_lost);
        }

        fn report(err: anyerror) void {
            js.fail(@errorName(err));
        }
    };
    @export(&entry.init, .{ .name = "zenity_init" });
    @export(&entry.frame, .{ .name = "zenity_frame" });
    @export(&entry.audioUsed, .{ .name = "zenity_audio_used" });
    @export(&entry.mix, .{ .name = "zenity_mix" });
    @export(&entry.nameBuffer, .{ .name = "zenity_name_buffer" });
    @export(&entry.key, .{ .name = "zenity_key" });
    @export(&entry.text, .{ .name = "zenity_text" });
    @export(&entry.button, .{ .name = "zenity_button" });
    @export(&entry.pointer, .{ .name = "zenity_pointer" });
    @export(&entry.pointerCaptured, .{ .name = "zenity_pointer_captured" });
    @export(&entry.wheel, .{ .name = "zenity_wheel" });
    @export(&entry.touch, .{ .name = "zenity_touch" });
    @export(&entry.gamepad, .{ .name = "zenity_gamepad" });
    @export(&entry.focusLost, .{ .name = "zenity_focus_lost" });
}
