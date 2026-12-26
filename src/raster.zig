//! CPU renderer: validation, clipping, rasterisation and shading.

const std = @import("std");
const math = @import("math.zig");
const Vec3 = math.Vec3;
const Vec4 = math.Vec4;
const Mat4 = math.Mat4;
const NormalMatrix = math.NormalMatrix;
const Arranger = @import("arrange.zig").Arranger;
const scene_mod = @import("scene.zig");
const Scene = scene_mod.Scene;
const Instance = scene_mod.Instance;
const Framebuffer = @import("Framebuffer.zig");
const shading = @import("shading.zig");
const shadows = @import("shadows.zig");
const finish = @import("finish.zig");
const parallel = @import("parallel.zig");
const overlay = @import("overlay.zig");
const Surface = shading.Surface;

pub const RenderError = error{
    InvalidCamera,
    InvalidLight,
    /// The brightness or rotation of the surroundings is out of range.
    InvalidEnvironment,
    /// The number of probes is zero, too large, or not what their grid says.
    InvalidProbes,
    /// A value of the finish is out of range.
    InvalidFinish,
    /// The density is negative or not finite.
    InvalidFog,
    /// A line has an end that is not finite, or an unusable width.
    InvalidLine,
    /// A rectangle has a value that is not finite, or a negative colour or radius.
    InvalidOverlay,
    /// The area or the map has an unusable size.
    InvalidShadow,
    /// More than `Scene.max_point_lights` or `Scene.max_area_lights`, or too many with shadows: see
    /// `Scene.max_spot_shadows` and `Scene.max_round_shadows`. Or more than `Scene.max_light_pictures`.
    TooManyLights,
    /// A colour is negative or not finite.
    InvalidColor,
    /// A transform is not finite, or its rotation is zero.
    InvalidTransform,
    /// A triangle refers to a missing vertex, or a vertex is not finite.
    InvalidMesh,
    /// A material has a value outside its range.
    InvalidMaterial,
    /// A texture's size is zero, too large, or does not match its pixels.
    InvalidTexture,
    /// A vertex is too far away to compute with.
    OutOfRange,
    OutOfMemory,
};

/// Renders `scene` into `fb`, replacing its contents. `gpa` is used only for temporary memory.
/// On error, `fb` is unchanged unless memory ran out.
pub fn render(gpa: std.mem.Allocator, fb: *Framebuffer, scene: Scene) RenderError!void {
    return renderOn(gpa, fb, scene, 1);
}

/// Like `render`, but shares the work among up to `threads` threads, for example as many as
/// `std.Thread.getCpuCount` says. The picture is exactly the same.
pub fn renderOn(gpa: std.mem.Allocator, fb: *Framebuffer, scene: Scene, threads: usize) RenderError!void {
    const aspect = @as(f32, @floatFromInt(fb.width)) / @as(f32, @floatFromInt(fb.height));
    const view_proj = try scene.camera.viewProjection(aspect);
    try validate(scene, view_proj);

    var arranger: Arranger = .{};
    defer arranger.deinit(gpa);

    const list: shadows.List = try .init(scene);
    const map_len = @as(usize, scene.shadow_map_size) * scene.shadow_map_size;
    const depths = try gpa.alloc(f32, map_len * list.len);
    defer gpa.free(depths);
    var maps: [shadows.max_shadows]shadows.Map = undefined;
    for (list.slice(), 0..) |shadow, i| {
        const depth = depths[i * map_len ..][0..map_len];
        try drawShadow(gpa, scene, shadow, &arranger, depth, threads);
        maps[i] = .{ .projection = shadow.projection, .size = scene.shadow_map_size, .depth = depth };
    }

    const arranged = try arranger.arrange(gpa, try scene.camera.view(aspect), MeshBounds{}, scene.instances);

    const samples: []const [2]i64 = if (scene.antialias) &four_samples else &one_sample;
    const sampled = @as(usize, fb.width) * fb.height * samples.len;
    const sample_pixels = try gpa.alloc(Framebuffer.Pixel, if (scene.antialias and scene.finish == null) sampled else 0);
    defer gpa.free(sample_pixels);
    const sample_depth = try gpa.alloc(f32, if (scene.antialias) sampled else 0);
    defer gpa.free(sample_depth);
    const light = try gpa.alloc(Vec3, if (scene.finish != null) sampled else 0);
    defer gpa.free(light);

    fb.clear(scene.background);
    @memset(sample_pixels, Framebuffer.encode(scene.background));
    @memset(sample_depth, std.math.inf(f32));
    @memset(light, scene.background.min(.splat(finish.max_light)));
    var grid: @import("LightGrid.zig") = .{};
    defer grid.deinit(gpa);
    if (scene.point_lights.len > 0) try grid.fill(gpa, scene.camera, aspect, scene.point_lights);
    const lighting: shading.Lighting = .init(scene, &list, maps[0..list.len], &grid);
    const target: Target = .{
        .width = fb.width,
        .height = fb.height,
        .depth = if (scene.antialias) sample_depth else fb.depth,
        .colors = if (scene.finish != null)
            .{ .linear = light }
        else
            .{ .encoded = if (scene.antialias) sample_pixels else fb.pixels },
        .samples = samples,
    };
    // Each part goes through the whole scene, but only fills its own rows. Those keep the order in
    // which one thread alone would fill them.
    parallel.run(threads, struct {
        target: Target,
        scene: *const Scene,
        lighting: *const shading.Lighting,
        view_proj: Mat4,
        aspect: f32,
        arranged: @TypeOf(arranged),
        fb: *const Framebuffer,

        pub fn run(c: @This(), part: usize, parts: usize) void {
            var t = c.target;
            t.rows = .{ .part = part, .parts = parts };
            const solid = c.arranged.solid_count;
            for (c.arranged.instances[0..solid]) |instance| drawInstance(t, c.lighting.*, c.view_proj, instance);
            for (c.scene.lines) |line| drawLine(t, c.lighting.*, c.view_proj, line);
            if (c.scene.surroundings != null or c.lighting.glowing.len > 0) drawSky(t, c.lighting, c.scene.background, c.scene.camera.rays(c.aspect));
            for (c.arranged.instances[solid..]) |instance| drawInstance(t, c.lighting.*, c.view_proj, instance);
            const n = t.samples.len;
            if (n == 1) return;
            for (0..t.height) |y| if (t.rows.has(y)) {
                for (y * t.width..(y + 1) * t.width) |i| c.fb.depth[i] = std.mem.min(f32, t.depth[i * n ..][0..n]);
                const colors = t.colors.?;
                if (colors == .encoded) resolve(c.fb.pixels[y * t.width ..][0..t.width], colors.encoded[y * t.width * n ..][0 .. t.width * n]);
            };
        }
    }{ .target = target, .scene = &scene, .lighting = &lighting, .view_proj = view_proj, .aspect = aspect, .arranged = arranged, .fb = fb });
    if (scene.finish) |f| {
        const n = samples.len;
        for (0..fb.pixels.len) |i| {
            var sum: Vec3 = .zero;
            for (light[i * n ..][0..n]) |c| sum = sum.add(c);
            light[i] = sum.scale(1 / @as(f32, @floatFromInt(n)));
        }
        try finish.apply(gpa, threads, f, fb.width, fb.height, light[0..fb.pixels.len], fb.pixels);
    }
    overlay.draw(fb, scene.overlay);
}

/// The rows that one of several threads fills: blocks of 8, in turns, so that all have about the same
/// to do.
const Rows = struct {
    part: usize = 0,
    parts: usize = 1,

    const block = 8;

    fn has(r: Rows, y: usize) bool {
        return y / block % r.parts == r.part;
    }

    /// Whether any of the rows from `from` up to `to` is among them.
    fn overlaps(r: Rows, from: usize, to: usize) bool {
        if (from >= to) return false;
        const first, const last = .{ from / block, (to - 1) / block };
        return first + (r.part + r.parts - first % r.parts) % r.parts <= last;
    }
};

/// Averages the samples of each pixel.
fn resolve(pixels: []Framebuffer.Pixel, samples: []const Framebuffer.Pixel) void {
    const n = four_samples.len;
    for (pixels, 0..) |*pixel, i| {
        const colors = samples[i * n ..][0..n];
        pixel.* = colors[0];
        for (colors[1..]) |c| {
            if (@as(u32, @bitCast(c)) != @as(u32, @bitCast(colors[0]))) break;
        } else continue;
        var sum: Vec3 = .zero;
        for (colors) |c| sum = sum.add(Framebuffer.decode(c));
        pixel.* = Framebuffer.encode(sum.scale(1.0 / @as(f32, n)));
    }
}

/// Fills what no solid object covers.
fn drawSky(target: Target, lighting: *const shading.Lighting, background: Vec3, rays: [3]Vec3) void {
    const n = target.samples.len;
    for (0..target.height) |y| if (target.rows.has(y)) for (0..target.width) |x| {
        const first = (y * target.width + x) * n;
        const depth = target.depth[first..][0..n];
        if (std.mem.max(f32, depth) != std.math.inf(f32)) continue;
        const sx = (@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(target.width)) * 2 - 1;
        const sy = 1 - (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(target.height)) * 2;
        const d = rays[0].scale(sx).add(rays[1].scale(sy)).add(rays[2]);
        const behind = if (lighting.surroundings) |s| shading.sky(s, d) else background;
        const color = behind.add(shading.glow(lighting.*, d.normalize(), @import("fog.zig").far_away));
        for (depth, first..) |z, i| {
            if (z == std.math.inf(f32)) target.colors.?.set(i, color);
        }
    };
}

/// Draws the depth of everything that `shadow`'s light sees into `depth`.
fn drawShadow(gpa: std.mem.Allocator, scene: Scene, shadow: shadows.Shadow, arranger: *Arranger, depth: []f32, threads: usize) RenderError!void {
    @memset(depth, 1);
    const target: Target = .{ .width = scene.shadow_map_size, .height = scene.shadow_map_size, .depth = depth, .colors = null, .samples = &one_sample };
    const view = shadow.camera.view(1) catch return error.InvalidShadow;
    const casters = try arranger.arrange(gpa, view, MeshBounds{}, scene.instances);
    parallel.run(threads, struct {
        target: Target,
        instances: @TypeOf(casters.instances),
        matrix: Mat4,

        pub fn run(c: @This(), part: usize, parts: usize) void {
            var t = c.target;
            t.rows = .{ .part = part, .parts = parts };
            for (c.instances) |instance| drawInstance(t, null, c.matrix, instance);
        }
    }{ .target = target, .instances = casters.instances[0..casters.solid_count], .matrix = shadow.projection.matrix });
}

/// What to draw to. Without `colors`, only depth is drawn, for shadows.
const Target = struct {
    width: u32,
    height: u32,
    depth: []f32,
    colors: ?Colors,
    /// Where coverage and depth are tested in each pixel. Each has its own depth and colour, one
    /// after another.
    samples: []const [2]i64,
    rows: Rows = .{},
};

const Colors = union(enum) {
    /// As they are shown.
    encoded: []Framebuffer.Pixel,
    linear: []Vec3,

    fn get(c: Colors, i: usize) Vec3 {
        return switch (c) {
            .encoded => |pixels| Framebuffer.decode(pixels[i]),
            .linear => |light| light[i],
        };
    }

    fn set(c: Colors, i: usize, color: Vec3) void {
        switch (c) {
            .encoded => |pixels| pixels[i] = Framebuffer.encode(color),
            .linear => |light| light[i] = color.min(.splat(finish.max_light)),
        }
    }

    /// Cuts off what the image cannot hold. GPUs do this before blending too.
    fn limit(c: Colors, color: Vec3) Vec3 {
        return color.min(.splat(if (c == .encoded) 1 else finish.max_light));
    }
};

/// In fixed-point units from the top left of a pixel.
const one_sample = [_][2]i64{.{ subpixels / 2, subpixels / 2 }};
/// The positions that WebGPU prescribes.
const four_samples = [_][2]i64{
    .{ subpixels * 3 / 8, subpixels / 8 },
    .{ subpixels * 7 / 8, subpixels * 3 / 8 },
    .{ subpixels / 8, subpixels * 5 / 8 },
    .{ subpixels * 5 / 8, subpixels * 7 / 8 },
};

const MeshBounds = struct {
    pub fn get(_: MeshBounds, mesh: *const scene_mod.Mesh) @import("geometry.zig").Sphere {
        return mesh.bounds();
    }
};

/// Far beyond any useful scene, yet small enough that clipping cannot overflow.
const max_clip_coordinate = 1e18;

/// Checks everything about a scene, given what `Camera.viewProjection` returns.
pub fn validate(scene: Scene, view_proj: Mat4) RenderError!void {
    for (scene.overlay) |r| {
        try r.validate();
        if (r.texture) |t| try t.validate();
    }
    try scene.validateLighting();
    for (scene.lines) |l| for ([_]Vec3{ l.from, l.to }) |p| {
        if (p.maxAbs() > 1e6) return error.OutOfRange;
    };
    for (scene.instances) |instance| {
        try instance.validate();
        const model = instance.transform.matrix();
        if (!model.isFinite()) return error.InvalidTransform;

        if (instance.material) |material| try material.validate();
        const mesh = instance.mesh;
        try mesh.validate();
        const mvp = view_proj.mul(model);
        for (mesh.vertices) |v| {
            const p = mvp.mulVec(toPoint(v.position));
            // Negated so that NaN is refused too.
            if (!(p.xyz().isFinite() and p.xyz().maxAbs() <= max_clip_coordinate and
                @abs(p.w) <= max_clip_coordinate)) return error.OutOfRange;
        }
    }
}

fn toPoint(v: Vec3) Vec4 {
    return .init(v.x, v.y, v.z, 1);
}

/// Everything interpolated across a triangle, as one vector.
const Varyings = @Vector(@sizeOf(Surface) / 4, f32);

fn toVaryings(s: Surface) Varyings {
    return math.sameBytes([@sizeOf(Surface) / 4]f32, s);
}

fn toSurface(v: Varyings) Surface {
    return math.sameBytes(Surface, @as([@sizeOf(Surface) / 4]f32, v));
}

fn splat(v: f32) Varyings {
    return @splat(v);
}

const ClipVertex = struct {
    position: Vec4,
    varyings: Varyings,

    fn lerp(a: ClipVertex, b: ClipVertex, t: f32) ClipVertex {
        return .{
            .position = a.position.lerp(b.position, t),
            .varyings = a.varyings * splat(1 - t) + b.varyings * splat(t),
        };
    }

    /// Signed distances to the six view planes; negative is outside.
    fn distance(v: ClipVertex, plane: usize) f32 {
        const p = v.position;
        return switch (plane) {
            0 => p.z,
            1 => p.w - p.z,
            2 => p.w + p.x,
            3 => p.w - p.x,
            4 => p.w + p.y,
            5 => p.w - p.y,
            else => unreachable,
        };
    }
};

/// How to colour the triangles of one instance.
const Paint = struct { lighting: ?shading.Lighting, material: scene_mod.Material, tint: Vec3 };

fn drawInstance(target: Target, lighting: ?shading.Lighting, view_proj: Mat4, instance: Instance) void {
    const model = instance.transform.matrix();
    const mvp = view_proj.mul(model);
    const normals: NormalMatrix = .init(model);
    const paint: Paint = .{
        .lighting = lighting,
        .material = if (instance.material) |m| m.* else .{},
        .tint = instance.color,
    };

    for (instance.mesh.triangles) |triangle| {
        var corners: [3]ClipVertex = undefined;
        for (&corners, triangle) |*corner, i| {
            const v = instance.mesh.vertices[i];
            corner.* = .{
                .position = mvp.mulVec(toPoint(v.position)),
                .varyings = toVaryings(.{ .position = model.transformPoint(v.position), .normal = normals.apply(v.normal), .uv = v.uv, .color = unorm(v.color) }),
            };
        }
        if (normals.mirrored) std.mem.swap(ClipVertex, &corners[1], &corners[2]);

        drawTriangle(target, paint, corners);
    }
}

fn drawTriangle(target: Target, paint: Paint, corners: [3]ClipVertex) void {
    var buffer: [max_polygon]ClipVertex = undefined;
    const polygon = clip(corners, &buffer);
    if (polygon.len < 3) return;
    for (1..polygon.len - 1) |i| fillTriangle(target, paint, .{ polygon[0], polygon[i], polygon[i + 1] });
}

fn drawLine(target: Target, lighting: shading.Lighting, view_proj: Mat4, line: scene_mod.Line) void {
    var ends: [2]ClipVertex = undefined;
    for (&ends, [_]Vec3{ line.from, line.to }) |*end, p| {
        const lifted = p.add(lighting.eye.xyz().sub(p.scale(lighting.eye.w)).scale(scene_mod.Line.lift));
        end.* = .{
            .position = view_proj.mulVec(toPoint(lifted)),
            .varyings = toVaryings(.{ .position = lifted, .normal = .zero, .uv = .{ 0, 0 }, .color = .init(1, 1, 1, 1) }),
        };
    }
    // Only what is in front of the camera has a place on screen.
    const near = [2]f32{ ends[0].distance(0), ends[1].distance(0) };
    if (near[0] < 0 and near[1] < 0) return;
    for (0..2) |i| {
        if (near[i] < 0) ends[i] = ends[1 - i].lerp(ends[i], near[1 - i] / (near[1 - i] - near[i]));
    }

    const half = [2]f32{ @as(f32, @floatFromInt(target.width)) / 2, @as(f32, @floatFromInt(target.height)) / 2 };
    const a, const b = .{ ends[0].position, ends[1].position };
    const across: Vec3 = .init((b.x / b.w - a.x / a.w) * half[0], (b.y / b.w - a.y / a.w) * half[1], 0);
    const length = across.length();
    const along: Vec3 = if (length > 1e-4) across.scale(line.width / 2 / length) else .init(line.width / 2, 0, 0);
    var corners: [4]ClipVertex = undefined;
    for (&corners, 0..) |*corner, i| {
        const end: f32 = if (i / 2 == 0) -1 else 1;
        const side: f32 = if (i % 2 == 0) -1 else 1;
        corner.* = ends[i / 2];
        corner.position.x += (along.x * end - along.y * side) / half[0] * corner.position.w;
        corner.position.y += (along.y * end + along.x * side) / half[1] * corner.position.w;
    }
    const paint: Paint = .{ .lighting = lighting, .material = .{ .shading = .unlit, .double_sided = true }, .tint = line.color };
    drawTriangle(target, paint, .{ corners[0], corners[1], corners[2] });
    drawTriangle(target, paint, .{ corners[2], corners[1], corners[3] });
}

fn unorm(c: [4]u8) Vec4 {
    const v = @as(@Vector(4, f32), @floatFromInt(@as(@Vector(4, u8), c))) / @as(@Vector(4, f32), @splat(255));
    return math.sameBytes(Vec4, @as([4]f32, v));
}

/// Each of the six planes can add one vertex to a triangle.
const max_polygon = 9;

fn clip(triangle: [3]ClipVertex, out: *[max_polygon]ClipVertex) []ClipVertex {
    @memcpy(out[0..3], &triangle);
    var len: usize = 3;
    for (0..6) |plane| {
        var input: [max_polygon]ClipVertex = undefined;
        @memcpy(input[0..len], out[0..len]);
        const count = len;
        len = 0;
        for (input[0..count], 0..) |a, i| {
            const b = input[(i + 1) % count];
            const da = a.distance(plane);
            const db = b.distance(plane);
            if (da >= 0) {
                out[len] = a;
                len += 1;
            }
            // Always cut from the inside out, so that triangles sharing an edge cut it identically.
            if (da >= 0 and db < 0) {
                out[len] = a.lerp(b, da / (da - db));
                len += 1;
            } else if (da < 0 and db >= 0) {
                out[len] = b.lerp(a, db / (db - da));
                len += 1;
            }
        }
        if (len == 0) break;
    }
    return out[0..len];
}

/// Screen positions are fixed-point so that coverage is exact.
const subpixels = 256;

const Point = struct {
    x: i64,
    y: i64,

    fn fromClip(p: Vec4, width: u32, height: u32) Point {
        const w: f32 = @floatFromInt(width);
        const h: f32 = @floatFromInt(height);
        return .{
            .x = @intFromFloat(@round((p.x / p.w + 1) / 2 * w * subpixels)),
            .y = @intFromFloat(@round((1 - p.y / p.w) / 2 * h * subpixels)),
        };
    }
};

/// Positive on the inner side of a->b for a triangle that is clockwise on screen (Y down).
const Edge = struct {
    dx: i64,
    dy: i64,
    /// Value at the centre of the first pixel, then stepped along.
    row: i64,

    fn init(a: Point, b: Point, start: Point) Edge {
        const dx = b.x - a.x;
        const dy = b.y - a.y;
        return .{ .dx = dx, .dy = dy, .row = dx * (start.y - a.y) - dy * (start.x - a.x) };
    }

    /// A pixel centre exactly on an edge belongs to the triangle only for top and left edges.
    fn covers(e: Edge, value: i64) bool {
        const top_left = e.dy < 0 or (e.dy == 0 and e.dx > 0);
        return value > 0 or (value == 0 and top_left);
    }
};

fn fillTriangle(target: Target, paint: Paint, corners: [3]ClipVertex) void {
    // Counter-clockwise in Y-up space is anticlockwise on screen; swap to make edges positive.
    var v = [3]ClipVertex{ corners[0], corners[2], corners[1] };
    var p: [3]Point = undefined;
    for (&p, v) |*point, corner| point.* = .fromClip(corner.position, target.width, target.height);

    var area = (p[1].x - p[0].x) * (p[2].y - p[0].y) - (p[1].y - p[0].y) * (p[2].x - p[0].x);
    const front = area > 0;
    if (area == 0 or !(front or paint.material.double_sided or target.colors == null)) return;
    if (!front) {
        std.mem.swap(ClipVertex, &v[1], &v[2]);
        std.mem.swap(Point, &p[1], &p[2]);
        area = -area;
    }

    const x0: usize = @intCast(@max(0, @divFloor(@min(p[0].x, p[1].x, p[2].x), subpixels)));
    const y0: usize = @intCast(@max(0, @divFloor(@min(p[0].y, p[1].y, p[2].y), subpixels)));
    const x1: usize = @intCast(std.math.clamp(@divFloor(@max(p[0].x, p[1].x, p[2].x), subpixels) + 1, 0, target.width));
    const y1: usize = @intCast(std.math.clamp(@divFloor(@max(p[0].y, p[1].y, p[2].y), subpixels) + 1, 0, target.height));

    if (!target.rows.overlaps(y0, y1)) return;

    const start: Point = .{
        .x = @as(i64, @intCast(x0)) * subpixels + subpixels / 2,
        .y = @as(i64, @intCast(y0)) * subpixels + subpixels / 2,
    };
    // Edge i is opposite vertex i, so its value is that vertex's weight.
    var edges = [3]Edge{
        .init(p[1], p[2], start),
        .init(p[2], p[0], start),
        .init(p[0], p[1], start),
    };

    const inv_area = 1 / @as(f64, @floatFromInt(area));
    var z: [3]f64 = undefined;
    // Attributes divided by w vary evenly across the screen, and so does 1/w itself.
    var inv_w: [3]f64 = undefined;
    var over_w: [3]Varyings = undefined;
    for (&z, &over_w, v, 0..) |*zi, *o, corner, i| {
        const w = corner.position.w;
        zi.* = corner.position.z / w;
        inv_w[i] = 1 / @as(f64, w);
        o.* = corner.varyings * splat(1 / w);
    }

    // How each corner's weight changes from one pixel to the next.
    var weight_dx: [3]f32 = undefined;
    var weight_dy: [3]f32 = undefined;
    for (&weight_dx, &weight_dy, edges) |*dx, *dy, e| {
        dx.* = @floatCast(@as(f64, @floatFromInt(-e.dy * subpixels)) * inv_area);
        dy.* = @floatCast(@as(f64, @floatFromInt(e.dx * subpixels)) * inv_area);
    }
    const uv_dx = uvStep(over_w, inv_w, weight_dx);
    const uv_dy = uvStep(over_w, inv_w, weight_dy);

    var along: [2]Vec3 = @splat(.zero);
    if (paint.material.normal_texture != null) {
        const a, const b, const c = .{ toSurface(v[0].varyings), toSurface(v[1].varyings), toSurface(v[2].varyings) };
        along = shading.alongUv(.{ a.position, b.position, c.position }, .{ a.uv, b.uv, c.uv });
    }

    const face: Vec3 = .faceNormal(toSurface(v[0].varyings).position, toSurface(v[1].varyings).position, toSurface(v[2].varyings).position);

    // The change of the edges' values from a pixel's centre to each of its samples.
    var offsets: [four_samples.len][3]i64 = undefined;
    for (offsets[0..target.samples.len], target.samples) |*offset, s| {
        for (offset, edges) |*o, e| o.* = e.dx * (s[1] - subpixels / 2) - e.dy * (s[0] - subpixels / 2);
    }

    var y = y0;
    while (y < y1) : ({
        y += 1;
        for (&edges) |*edge| edge.row += edge.dx * subpixels;
    }) {
        if (!target.rows.has(y)) continue;
        var e = [3]i64{ edges[0].row, edges[1].row, edges[2].row };
        var x = x0;
        columns: while (x < x1) : ({
            x += 1;
            for (&e, edges) |*value, edge| value.* -= edge.dy * subpixels;
        }) {
            const first = (y * target.width + x) * target.samples.len;
            // The samples where the triangle is visible, and its depth there.
            var visible: [four_samples.len]bool = @splat(false);
            var depths: [four_samples.len]f32 = undefined;
            var inside: ?[3]i64 = null;
            for (visible[0..target.samples.len], depths[0..target.samples.len], offsets[0..target.samples.len], target.depth[first..][0..target.samples.len]) |*seen, *depth, offset, nearest| {
                const at = [3]i64{ e[0] + offset[0], e[1] + offset[1], e[2] + offset[2] };
                if (!(edges[0].covers(at[0]) and edges[1].covers(at[1]) and edges[2].covers(at[2]))) continue;
                const weights = scaled(at, inv_area);
                depth.* = @floatCast(weights[0] * z[0] + weights[1] * z[1] + weights[2] * z[2]);
                seen.* = depth.* < nearest;
                if (seen.*) inside = at;
            }
            const covered = inside orelse continue :columns;

            // A pixel is shaded once, for its centre. If the triangle's plane is edge-on or behind
            // the eye there, use a place inside the triangle instead.
            var weights = scaled(e, inv_area);
            var over = weights[0] * inv_w[0] + weights[1] * inv_w[1] + weights[2] * inv_w[2];
            if (!(over > @min(inv_w[0], inv_w[1], inv_w[2]) * 0.01)) {
                weights = scaled(covered, inv_area);
                over = weights[0] * inv_w[0] + weights[1] * inv_w[1] + weights[2] * inv_w[2];
            }
            const w: f32 = @floatCast(1 / over);
            const varyings = (over_w[0] * splat(@floatCast(weights[0])) +
                over_w[1] * splat(@floatCast(weights[1])) +
                over_w[2] * splat(@floatCast(weights[2]))) * splat(w);
            const surface = toSurface(varyings);
            // The derivative of a quotient: u is (u/w) / (1/w), and both change evenly.
            const footprint: shading.Footprint = .{
                .ddx = .{ (uv_dx[0] - surface.uv[0] * uv_dx[2]) * w, (uv_dx[1] - surface.uv[1] * uv_dx[2]) * w },
                .ddy = .{ (uv_dy[0] - surface.uv[0] * uv_dy[2]) * w, (uv_dy[1] - surface.uv[1] * uv_dy[2]) * w },
                .along_u = along[0],
                .along_v = along[1],
                .face = face,
            };
            const colors = target.colors orelse {
                if (shading.alphaAt(paint.material, surface, footprint) != null) target.depth[first] = depths[0];
                continue :columns;
            };
            const color = shading.shade(paint.lighting.?, paint.material, paint.tint, surface, footprint, front) orelse continue :columns;
            for (visible[0..target.samples.len], depths[0..target.samples.len], first..) |seen, depth, i| {
                if (!seen) continue;
                switch (paint.material.alpha) {
                    .blend => colors.set(i, colors.get(i).lerp(colors.limit(color.xyz()), color.w)),
                    .add => colors.set(i, colors.limit(colors.get(i).add(colors.limit(color.xyz()).scale(color.w)))),
                    else => {
                        target.depth[i] = depth;
                        colors.set(i, color.xyz());
                    },
                }
            }
        }
    }
}

fn scaled(edges: [3]i64, by: f64) [3]f64 {
    return .{
        @as(f64, @floatFromInt(edges[0])) * by,
        @as(f64, @floatFromInt(edges[1])) * by,
        @as(f64, @floatFromInt(edges[2])) * by,
    };
}

/// The change of u/w, v/w and 1/w when the corners' weights change by `weights`.
fn uvStep(over_w: [3]Varyings, inv_w: [3]f64, weights: [3]f32) [3]f32 {
    var out: [3]f32 = @splat(0);
    for (over_w, inv_w, weights) |o, iw, weight| {
        const uv = toSurface(o).uv;
        out[0] += uv[0] * weight;
        out[1] += uv[1] * weight;
        out[2] += @as(f32, @floatCast(iw)) * weight;
    }
    return out;
}

// Tests

const testing = std.testing;
const Mesh = scene_mod.Mesh;
const Vertex = scene_mod.Vertex;
const meshes = scene_mod.meshes;

const red: Vec3 = .init(1, 0, 0);
const green: Vec3 = .init(0, 1, 0);
const blue: Vec3 = .init(0, 0, 1);

/// At distance 1 this camera sees exactly -1..1 in both directions.
const front_camera: scene_mod.Camera = .{ .position = .init(0, 0, 1), .fov_y = std.math.pi / 2.0 };

const square = meshes.quad;

fn renderTest(size: u32, scene: Scene) !Framebuffer {
    var fb: Framebuffer = try .init(testing.allocator, size, size);
    errdefer fb.deinit(testing.allocator);
    try render(testing.allocator, &fb, scene);
    return fb;
}

fn expectPixel(fb: Framebuffer, x: u32, y: u32, color: Vec3) !void {
    try testing.expectEqual(Framebuffer.encode(color), fb.pixel(x, y));
}

test "covers exactly the projected pixels" {
    var fb = try renderTest(8, .{
        .camera = front_camera,
        .background = blue,
        .instances = &.{.{ .mesh = &square, .color = red }},
    });
    defer fb.deinit(testing.allocator);
    for (0..8) |y| for (0..8) |x| {
        const inside = x >= 2 and x < 6 and y >= 2 and y < 6;
        try expectPixel(fb, @intCast(x), @intCast(y), if (inside) red else blue);
    };
}

test "image is upright and not mirrored" {
    const up: Instance = .{ .mesh = &square, .color = red, .transform = .{ .translation = .init(0, 0.5, 0) } };
    const right: Instance = .{ .mesh = &square, .color = green, .transform = .{ .translation = .init(0.5, -0.5, 0) } };
    var fb = try renderTest(8, .{ .camera = front_camera, .instances = &.{ up, right } });
    defer fb.deinit(testing.allocator);
    try expectPixel(fb, 4, 1, red);
    try expectPixel(fb, 6, 6, green);
    try expectPixel(fb, 1, 6, .zero);
}

test "nearer surface wins in either order, and the first wins a tie" {
    const near: Instance = .{ .mesh = &square, .color = red, .transform = .{ .translation = .init(0, 0, 0.1) } };
    const far: Instance = .{ .mesh = &square, .color = green };
    const same: Instance = .{ .mesh = &square, .color = blue };
    for ([_][2]Instance{ .{ near, far }, .{ far, near } }) |pair| {
        var fb = try renderTest(8, .{ .camera = front_camera, .instances = &pair });
        defer fb.deinit(testing.allocator);
        try expectPixel(fb, 4, 4, red);
    }
    var fb = try renderTest(8, .{ .camera = front_camera, .instances = &.{ far, same } });
    defer fb.deinit(testing.allocator);
    try expectPixel(fb, 4, 4, green);
}

test "intersecting surfaces are resolved per pixel" {
    const tilt: math.Quat = .fromAxisAngle(.init(0, 1, 0), 0.5);
    var fb = try renderTest(16, .{ .camera = front_camera, .instances = &.{
        .{ .mesh = &square, .color = red },
        .{ .mesh = &square, .color = green, .transform = .{ .rotation = tilt } },
    } });
    defer fb.deinit(testing.allocator);
    // Turning about +Y brings the left side forward.
    try expectPixel(fb, 6, 8, green);
    try expectPixel(fb, 10, 8, red);
}

test "geometry crossing the near plane and behind the camera is clipped" {
    // A floor running from far ahead to far behind the camera.
    const floor: Instance = .{
        .mesh = &meshes.plane,
        .color = red,
        .transform = .{ .translation = .init(0, -1, 0), .scale = .init(1000, 1, 1000) },
    };
    var fb = try renderTest(16, .{ .camera = front_camera, .background = blue, .instances = &.{floor} });
    defer fb.deinit(testing.allocator);
    for (0..16) |x| {
        for (0..8) |y| try expectPixel(fb, @intCast(x), @intCast(y), blue);
        for (9..16) |y| try expectPixel(fb, @intCast(x), @intCast(y), red);
    }

    const behind: Instance = .{ .mesh = &meshes.cube, .transform = .{ .translation = .init(0, 0, 5) } };
    var empty = try renderTest(16, .{ .camera = front_camera, .instances = &.{behind} });
    defer empty.deinit(testing.allocator);
    for (empty.pixels) |p| try testing.expectEqual(Framebuffer.encode(.zero), p);
}

test "a surface is cut where it passes the near plane" {
    // The left side is tilted towards the camera, closer than `near`.
    var camera = front_camera;
    camera.near = 0.9;
    const tilt: math.Quat = .fromAxisAngle(.init(0, 1, 0), 0.5);
    var fb = try renderTest(16, .{ .camera = camera, .background = blue, .instances = &.{
        .{ .mesh = &square, .color = red, .transform = .{ .rotation = tilt } },
    } });
    defer fb.deinit(testing.allocator);
    try expectPixel(fb, 5, 8, blue);
    try expectPixel(fb, 10, 8, red);
}

test "triangles sharing an edge neither overlap nor leave gaps" {
    for (0..64) |step| {
        const angle = @as(f32, @floatFromInt(step)) * 0.1;
        const transform: scene_mod.Transform = .{
            .rotation = .fromAxisAngle(.init(0.2, 0.1, 1), angle),
            .scale = .init(3, 2, 1), // Reaches outside the view, so clipped edges are covered too.
        };
        var counts: [32 * 32]u8 = @splat(0);
        for (0..square.triangles.len) |i| {
            const half: Mesh = .{ .vertices = square.vertices, .triangles = square.triangles[i..][0..1] };
            var fb = try renderTest(32, .{
                .camera = front_camera,
                .instances = &.{.{ .mesh = &half, .transform = transform, .color = red }},
            });
            defer fb.deinit(testing.allocator);
            for (&counts, fb.depth) |*count, d| count.* += @intFromBool(d != std.math.inf(f32));
        }
        for (0..32) |y| {
            var changes: usize = 0;
            for (0..32) |x| {
                const count = counts[y * 32 + x];
                try testing.expect(count <= 1);
                const previous = if (x == 0) 0 else counts[y * 32 + x - 1];
                changes += @intFromBool(count != previous);
            }
            // The whole is convex, so each row is a single run.
            try testing.expect(changes <= 2);
        }
    }
}

test "back faces are culled, also when mirrored" {
    const away: math.Quat = .fromAxisAngle(.init(0, 1, 0), std.math.pi);
    const cases = [_]struct { scene_mod.Transform, bool }{
        .{ .{}, true },
        .{ .{ .rotation = away }, false },
        .{ .{ .scale = .init(-1, 1, 1) }, true },
        .{ .{ .scale = .init(-1, 1, 1), .rotation = away }, false },
    };
    for (cases) |case| {
        var fb = try renderTest(8, .{
            .camera = front_camera,
            .instances = &.{.{ .mesh = &square, .transform = case[0], .color = red }},
        });
        defer fb.deinit(testing.allocator);
        try expectPixel(fb, 4, 4, if (case[1]) red else .zero);
    }
}

test "lighting: facing, oblique, facing away, and ambient" {
    const ambient: Vec3 = .init(0.1, 0.1, 0.1);
    const cases = [_]struct { Vec3, f32 }{
        .{ .init(0, 0, -5), 1 },
        .{ .init(0, -@sqrt(3.0), -1), 0.6 },
        .{ .init(0, 0, 1), 0.1 },
    };
    for (cases) |case| {
        var fb = try renderTest(8, .{
            .camera = front_camera,
            .ambient = ambient,
            .light = .{ .direction = case[0] },
            .instances = &.{.{ .mesh = &square }},
        });
        defer fb.deinit(testing.allocator);
        try expectPixel(fb, 4, 4, Vec3.one.scale(case[1]));
    }
}

test "normals follow rotation, uneven scale and mirroring" {
    // A 45 degree slope. Stretched three times as deep, its normal becomes (0, 3, 1).
    const s = @sqrt(0.5);
    const slope: Mesh = .{
        .vertices = &.{
            .{ .position = .init(-1, -1, 1), .normal = .init(0, s, s) },
            .{ .position = .init(1, -1, 1), .normal = .init(0, s, s) },
            .{ .position = .init(0, 1, -1), .normal = .init(0, s, s) },
        },
        .triangles = &.{.{ 0, 1, 2 }},
    };
    const stretched: NormalMatrix = .init((scene_mod.Transform{ .scale = .init(1, 1, 3) }).matrix());
    const n = stretched.apply(slope.vertices[0].normal);
    try testing.expectApproxEqAbs(3, n.y / n.z, 1e-5);
    try testing.expect(n.z > 0);

    const mirror: NormalMatrix = .init((scene_mod.Transform{ .scale = .init(1, 1, -1) }).matrix());
    try testing.expect(mirror.mirrored);
    const m = mirror.apply(slope.vertices[0].normal);
    try testing.expectApproxEqAbs(-s, m.z, 1e-5);
    try testing.expectApproxEqAbs(s, m.y, 1e-5);

    // Mirroring X must flip only X, whichever cofactor column is involved.
    const mirror_x: NormalMatrix = .init((scene_mod.Transform{ .scale = .init(-1, 1, 1) }).matrix());
    const mx = mirror_x.apply(.init(s, s, 0));
    try testing.expectApproxEqAbs(-s, mx.x, 1e-5);
    try testing.expectApproxEqAbs(s, mx.y, 1e-5);

    const turned: NormalMatrix = .init((scene_mod.Transform{
        .rotation = .fromAxisAngle(.init(0, 1, 0), std.math.pi / 2.0),
    }).matrix());
    try testing.expectApproxEqAbs(1, turned.apply(.init(0, 0, 1)).x, 1e-5);
}

test "normals are interpolated with perspective correction" {
    // A floor whose normal turns from +Z at distance 1 to +Y at distance 10.
    const near: Vec3 = .init(0, 0, 1);
    const far: Vec3 = .init(0, 1, 0);
    const floor: Mesh = .{
        .vertices = &.{
            .{ .position = .init(-1, -1, 0), .normal = near },
            .{ .position = .init(1, -1, 0), .normal = near },
            .{ .position = .init(1, -1, -9), .normal = far },
            .{ .position = .init(-1, -1, -9), .normal = far },
        },
        .triangles = &.{ .{ 0, 1, 2 }, .{ 0, 2, 3 } },
    };
    var fb = try renderTest(64, .{
        .camera = front_camera,
        .ambient = .zero,
        .light = .{ .direction = .init(0, 0, -1) },
        .instances = &.{.{ .mesh = &floor }},
    });
    defer fb.deinit(testing.allocator);
    for (36..60) |y| {
        // The floor is one unit down, so a row's height gives its distance directly.
        const height = (@as(f32, @floatFromInt(y)) + 0.5) / 32 - 1;
        const t = (1 / height - 1) / 9;
        const expected = Framebuffer.encode(Vec3.one.scale(near.scale(1 - t).add(far.scale(t)).normalize().z));
        const actual = fb.pixel(32, @intCast(y));
        try testing.expect(@abs(@as(i32, expected[0]) - actual[0]) <= 2);
    }
}

test "without perspective, distance does not change size" {
    const camera: scene_mod.Camera = .{ .position = .init(0, 0, 1), .orthographic_height = 2, .near = -10 };
    // Twice as far, and behind the camera.
    for ([_]f32{ 0, -30, 5 }) |z| {
        var fb = try renderTest(8, .{ .camera = camera, .instances = &.{
            .{ .mesh = &square, .color = red, .transform = .{ .translation = .init(0, 0, z) } },
        } });
        defer fb.deinit(testing.allocator);
        for (0..8) |y| for (0..8) |x| {
            const inside = x >= 2 and x < 6 and y >= 2 and y < 6;
            try expectPixel(fb, @intCast(x), @intCast(y), if (inside) red else .zero);
        };
    }
}

const Texture = @import("Texture.zig");
const four_colors: Texture = .{
    .width = 2,
    .height = 2,
    .filter = .nearest,
    .pixels = &.{ .{ 255, 0, 0, 255 }, .{ 0, 255, 0, 255 }, .{ 0, 0, 255, 255 }, .{ 255, 255, 255, 255 } },
};

test "textures appear upright on the cube and the plane, tinted by the instance" {
    const material: scene_mod.Material = .{ .color_texture = &four_colors };
    const half_pi = std.math.pi / 2.0;
    const turns = [_]math.Quat{
        .identity,
        .fromAxisAngle(.init(0, 1, 0), half_pi),
        .fromAxisAngle(.init(0, 1, 0), 2 * half_pi),
        .fromAxisAngle(.init(0, 1, 0), 3 * half_pi),
        .fromAxisAngle(.init(1, 0, 0), half_pi),
        .fromAxisAngle(.init(1, 0, 0), -half_pi),
    };
    for (turns) |rotation| {
        var fb = try renderTest(8, .{ .camera = front_camera, .instances = &.{.{
            .mesh = &meshes.cube,
            .material = &material,
            .color = .init(0.5, 1, 1),
            .transform = .{ .rotation = rotation, .scale = .init(1, 1, 1), .translation = .init(0, 0, -0.5) },
        }} });
        defer fb.deinit(testing.allocator);
        try expectPixel(fb, 3, 3, .init(0.5, 0, 0));
        try expectPixel(fb, 4, 3, green);
        try expectPixel(fb, 3, 4, blue);
        try expectPixel(fb, 4, 4, .init(0.5, 1, 1));
    }
    var fb = try renderTest(8, .{ .camera = front_camera, .instances = &.{.{
        .mesh = &meshes.plane,
        .material = &material,
        .transform = .{ .rotation = .fromAxisAngle(.init(1, 0, 0), half_pi) },
    }} });
    defer fb.deinit(testing.allocator);
    try expectPixel(fb, 3, 3, red);
    try expectPixel(fb, 4, 4, .one);
}

test "texture coordinates are perspective-correct" {
    // A floor from distance 1 to 9, black in its nearer half. The border is at distance 5.
    const stripes: Texture = .{ .width = 1, .height = 2, .filter = .nearest, .pixels = &.{ @splat(255), .{ 0, 0, 0, 255 } } };
    const material: scene_mod.Material = .{ .color_texture = &stripes };
    var fb = try renderTest(200, .{ .camera = front_camera, .background = red, .instances = &.{.{
        .mesh = &meshes.plane,
        .material = &material,
        .transform = .{ .translation = .init(0, -1, -4), .scale = .init(20, 1, 8) },
    }} });
    defer fb.deinit(testing.allocator);
    // Height on screen is 1/distance, so the border is a fifth of the way down the lower half.
    try expectPixel(fb, 100, 100 + 18, .one);
    try expectPixel(fb, 100, 100 + 21, .zero);
}

test "distant textures use smaller sizes" {
    // A fine checkerboard on a floor, which would flicker between black and white in the distance.
    var pixels: [64 * 64][4]u8 = undefined;
    for (&pixels, 0..) |*p, i| p.* = if ((i % 64 + i / 64) % 2 == 0) @splat(255) else .{ 0, 0, 0, 255 };
    const plain: Texture = .{ .width = 64, .height = 64, .pixels = &pixels };
    const mipmapped = try plain.withMipmaps(testing.allocator);
    defer testing.allocator.free(mipmapped.pixels);
    for ([_]Texture{ plain, mipmapped }, [_]bool{ false, true }) |texture, smooth| {
        const material: scene_mod.Material = .{ .color_texture = &texture };
        var fb = try renderTest(64, .{ .camera = front_camera, .instances = &.{.{
            .mesh = &meshes.plane,
            .material = &material,
            .transform = .{ .translation = .init(0, -1, -15), .scale = .init(30, 1, 30) },
        }} });
        defer fb.deinit(testing.allocator);
        var low: u8 = 255;
        var high: u8 = 0;
        for (20..44) |x| {
            low = @min(low, fb.pixel(@intCast(x), 35)[0]);
            high = @max(high, fb.pixel(@intCast(x), 35)[0]);
        }
        try testing.expectEqual(smooth, high - low < 10);
    }
}

test "vertex colours blend across a triangle and multiply with the tint" {
    var vertices = square.vertices[0..4].*;
    for (vertices[0..2]) |*v| v.color = .{ 255, 0, 0, 255 };
    for (vertices[2..4]) |*v| v.color = .{ 0, 0, 255, 255 };
    const mesh: Mesh = .{ .vertices = &vertices, .triangles = square.triangles };
    var fb = try renderTest(8, .{ .camera = front_camera, .instances = &.{.{ .mesh = &mesh, .color = .init(1, 1, 0.5) }} });
    defer fb.deinit(testing.allocator);
    for ([_]f32{ 0.125, 0.375, 0.625, 0.875 }, 2..) |t, y| try expectPixel(fb, 4, @intCast(y), .init(t, 0, (1 - t) * 0.5));
}

test "unlit materials ignore light, and emission adds to it" {
    const glow: Texture = .{ .width = 1, .height = 1, .pixels = &.{.{ 0, 255, 0, 255 }} };
    const cases = [_]struct { scene_mod.Material, Vec3 }{
        .{ .{}, .init(0.1, 0, 0) },
        .{ .{ .shading = .unlit }, red },
        .{ .{ .emissive = .init(0.2, 0.3, 0.4) }, .init(0.3, 0.3, 0.4) },
        .{ .{ .emissive = .init(0.2, 0.3, 0.4), .emissive_texture = &glow }, .init(0.1, 0.3, 0) },
        .{ .{ .shading = .unlit, .emissive = .init(0, 0, 0.4) }, .init(1, 0, 0.4) },
    };
    for (cases) |case| {
        var fb = try renderTest(8, .{
            .camera = front_camera,
            .ambient = .init(0.1, 0.1, 0.1),
            .instances = &.{.{ .mesh = &square, .color = red, .material = &case[0] }},
        });
        defer fb.deinit(testing.allocator);
        try expectPixel(fb, 4, 4, case[1]);
    }
}

test "double-sided surfaces show and light their back" {
    const material: scene_mod.Material = .{ .double_sided = true };
    const away: math.Quat = .fromAxisAngle(.init(0, 1, 0), std.math.pi);
    for ([_]Vec3{ .one, .init(-1, 1, 1) }) |scale| for ([_]math.Quat{ .identity, away }) |rotation| {
        var fb = try renderTest(8, .{
            .camera = front_camera,
            .ambient = .zero,
            .light = .{ .direction = .init(0, 0, -1) },
            .instances = &.{.{ .mesh = &square, .material = &material, .transform = .{ .rotation = rotation, .scale = scale } }},
        });
        defer fb.deinit(testing.allocator);
        try expectPixel(fb, 4, 4, .one);
        try expectPixel(fb, 2, 2, .one);
        try expectPixel(fb, 1, 1, .zero);
    };
}

test "cutouts leave holes that show what is behind, whichever is drawn first" {
    const holes: Texture = .{ .width = 2, .height = 1, .filter = .nearest, .pixels = &.{ .{ 255, 0, 0, 100 }, .{ 255, 0, 0, 200 } } };
    const cut: scene_mod.Material = .{ .color_texture = &holes, .alpha = .{ .cutout = 0.5 } };
    const near: Instance = .{ .mesh = &square, .material = &cut };
    const far: Instance = .{ .mesh = &square, .color = green, .transform = .{ .translation = .init(0, 0, -0.5), .scale = .init(4, 4, 1) } };
    for ([_][2]Instance{ .{ near, far }, .{ far, near } }) |pair| {
        var fb = try renderTest(8, .{ .camera = front_camera, .instances = &pair });
        defer fb.deinit(testing.allocator);
        try expectPixel(fb, 3, 4, green);
        try expectPixel(fb, 4, 4, red);
    }
    // Opacity counts too, and is ignored by solid materials.
    for ([_]scene_mod.Material{ .{ .alpha = .{ .cutout = 0.5 }, .opacity = 0.4 }, .{ .opacity = 0.4 } }, [_]Vec3{ .zero, .one }) |material, expected| {
        var fb = try renderTest(8, .{ .camera = front_camera, .instances = &.{.{ .mesh = &square, .material = &material }} });
        defer fb.deinit(testing.allocator);
        try expectPixel(fb, 4, 4, expected);
    }
}

test "blended surfaces mix with what is behind, in any order" {
    const glass: scene_mod.Material = .{ .alpha = .blend, .opacity = 0.25 };
    const wall: Instance = .{ .mesh = &square, .color = blue, .transform = .{ .translation = .init(0, 0, -0.5), .scale = .init(4, 4, 1) } };
    const far: Instance = .{ .mesh = &square, .color = green, .material = &glass };
    const near: Instance = .{ .mesh = &square, .color = red, .material = &glass, .transform = .{ .translation = .init(0, 0, 0.1) } };
    for ([_][3]Instance{ .{ wall, far, near }, .{ near, far, wall }, .{ far, wall, near } }) |order| {
        var fb = try renderTest(8, .{ .camera = front_camera, .instances = &order });
        defer fb.deinit(testing.allocator);
        const expected = Framebuffer.encode(.init(0.25, 0.1875, 0.5625));
        for (fb.pixel(4, 4), expected) |a, e| try testing.expect(@max(a, e) - @min(a, e) <= 1);
        try expectPixel(fb, 0, 0, blue);
    }
}

test "a point light casts shadows all around, without seams" {
    // Inside a box, with a rod to each side of the light.
    const gpa = testing.allocator;
    const light: Vec3 = .init(0.1, 0.05, -0.15);
    var instances: [12]Instance = undefined;
    for (0..6) |i| {
        var d: [3]f32 = @splat(0);
        d[i / 2] = if (i % 2 == 0) 1 else -1;
        const out: Vec3 = .fromArray(d);
        instances[i] = .{ .mesh = &meshes.cube, .transform = .{ .translation = out.scale(4.5), .scale = .init(if (i / 2 == 0) 1 else 30, if (i / 2 == 1) 1 else 30, if (i / 2 == 2) 1 else 30) } };
        instances[6 + i] = .{ .mesh = &meshes.cube, .transform = .{ .translation = light.add(out), .scale = .splat(0.4) } };
    }
    for ([_]f32{ 0, 1, 3 }) |softness| for (0..6) |i| {
        var d: [3]f32 = @splat(0);
        d[i / 2] = if (i % 2 == 0) 1 else -1;
        const out: Vec3 = .fromArray(d);
        // From behind the small cube, so that only its shadow on the wall is seen.
        const camera: scene_mod.Camera = .{ .position = light.add(out.scale(1.3)), .target = light.add(out.scale(4)), .up = out.perpendicular(), .fov_y = 2.7, .near = 0.01 };
        var scene: Scene = .{ .camera = camera, .ambient = .zero, .shadow_map_size = 128, .shadow_softness = softness, .point_lights = &.{.{ .position = light, .color = .splat(40), .casts_shadow = true }}, .instances = &instances };
        var fb = try renderTest(60, scene);
        defer fb.deinit(gpa);
        // Dark in the middle, and lit around it.
        try testing.expectEqual(0, fb.pixel(30, 30)[0]);
        try testing.expect(fb.pixel(5, 30)[0] > 100 and fb.pixel(30, 55)[0] > 100);
        // A single wall is lit evenly, also where two views meet.
        scene.instances = instances[i..][0..1];
        var wall = try renderTest(60, scene);
        defer wall.deinit(gpa);
        scene.point_lights = &.{.{ .position = light, .color = .splat(40) }};
        var plain = try renderTest(60, scene);
        defer plain.deinit(gpa);
        try testing.expectEqualSlices(Framebuffer.Pixel, plain.pixels, wall.pixels);
    };
}

test "cascades sharpen shadows near the camera, without seams" {
    const gpa = testing.allocator;
    const ground: Instance = .{ .mesh = &meshes.plane, .transform = .{ .scale = .splat(300) } };
    const post: Instance = .{ .mesh = &meshes.cube, .transform = .{ .translation = .init(0, 1, 0), .scale = .init(0.3, 2, 0.3) } };
    var scene: Scene = .{
        .camera = .{ .position = .init(1, 3, 5), .target = .init(1, 0, 0), .far = 400 },
        .light = .{ .direction = .init(1, -1, 0.3), .shadow = .{ .size = 8 } },
        .ambient = .splat(0.1),
        .shadow_map_size = 1024,
        .instances = &.{ ground, post },
    };
    var good = try renderTest(80, scene);
    defer good.deinit(gpa);
    var wrong: [2]usize = @splat(0);
    for (&wrong, [_]u32{ 1, 4 }) |*n, cascades| {
        scene.shadow_map_size = 256;
        scene.light.?.shadow = .{ .size = 400, .cascades = cascades };
        var fb = try renderTest(80, scene);
        defer fb.deinit(gpa);
        for (fb.pixels, good.pixels) |a, b| n.* += @intFromBool(@max(a[0], b[0]) - @min(a[0], b[0]) > 40);
    }
    try testing.expect(wrong[0] > 50 and wrong[0] > 10 * wrong[1]);

    // Open ground is lit evenly from near to far.
    scene.instances = &.{ground};
    scene.camera.target = .init(0, 1, -10);
    var fb = try renderTest(80, scene);
    defer fb.deinit(gpa);
    scene.light.?.shadow = null;
    var plain = try renderTest(80, scene);
    defer plain.deinit(gpa);
    try testing.expectEqualSlices(Framebuffer.Pixel, plain.pixels, fb.pixels);
}

test "spot lights project pictures the right way round" {
    const pixels = [4][4]u8{ .{ 255, 0, 0, 255 }, .{ 0, 255, 0, 255 }, .{ 0, 0, 255, 255 }, .{ 255, 255, 255, 255 } };
    const picture: @import("Texture.zig") = .{ .width = 2, .height = 2, .pixels = &pixels, .filter = .nearest };
    var scene: Scene = .{
        .camera = front_camera,
        .ambient = .zero,
        .point_lights = &.{.{ .position = .init(0, 0, 1), .cone = .{ .direction = .init(0, 0, -1), .inner_angle = 0.7, .outer_angle = 0.8, .picture = &picture } }},
        .instances = &.{.{ .mesh = &square, .transform = .{ .scale = .init(4, 4, 1) } }},
    };
    var fb = try renderTest(64, scene);
    defer fb.deinit(testing.allocator);
    // Seen from the lamp, as here, it is upright: red at the top left, and white at the bottom right.
    for ([_][2]u32{ .{ 24, 24 }, .{ 40, 24 }, .{ 24, 40 }, .{ 40, 40 } }, pixels) |at, expected| {
        const p = fb.pixel(at[0], at[1]);
        for (p[0..3], expected[0..3]) |a, b| try testing.expectEqual(b > 0, a > 100);
    }
    const all: [5]@import("Texture.zig") = @splat(picture);
    var lights: [5]scene_mod.PointLight = @splat(scene.point_lights[0]);
    scene.point_lights = &lights;
    _ = try scene.lightPictures();
    for (&lights, &all) |*l, *t| l.cone.?.picture = t;
    try testing.expectError(error.TooManyLights, scene.lightPictures());
}

test "many lights make the same picture as adding each" {
    const gpa = testing.allocator;
    var lights: [200]scene_mod.PointLight = undefined;
    for (&lights, 0..) |*l, i| {
        const t: f32 = @floatFromInt(i);
        l.* = .{ .position = .init(@sin(t * 1.7) * 9, 0.4, @cos(t * 2.3) * 9), .range = 2, .color = .init(0.03, 0.01 + 0.0001 * t, 0.04) };
    }
    var scene: Scene = .{
        .camera = .{ .position = .init(3, 5, 9) },
        .ambient = .splat(0.02),
        .point_lights = &lights,
        .instances = &.{.{ .mesh = &meshes.plane, .transform = .{ .scale = .splat(20) } }},
    };
    var fb = try renderTest(64, scene);
    defer fb.deinit(gpa);
    const sum = try gpa.alloc(Vec3, fb.pixels.len);
    defer gpa.free(sum);
    @memset(sum, .splat(0.02));
    scene.ambient = .zero;
    for (0..lights.len / 25) |i| {
        scene.point_lights = lights[i * 25 ..][0..25];
        var part = try renderTest(64, scene);
        defer part.deinit(gpa);
        for (sum, part.pixels) |*s, p| s.* = s.add(Framebuffer.decode(p));
    }
    for (sum, fb.pixels, fb.depth) |s, p, depth| {
        if (!std.math.isInf(depth)) try testing.expect(s.distance(Framebuffer.decode(p)) < 0.03);
    }
}

test "fog glows around lamps, in front of things and of the background" {
    for ([_]?Vec3{ null, .init(0, 0, 0) }) |wall| {
        var scene: Scene = .{
            .camera = front_camera,
            .background = .splat(0.1),
            .ambient = .splat(0.1),
            .fog = .{ .color = .splat(0.1), .density = 0.02 },
            .point_lights = &.{.{ .position = .init(0, 0, 0.6), .color = .splat(0.3), .range = 0.3, .glow = 5 }},
            .instances = if (wall) |p| &.{.{ .mesh = &square, .transform = .{ .translation = p, .scale = .splat(4) } }} else &.{},
        };
        var fb = try renderTest(33, scene);
        defer fb.deinit(testing.allocator);
        scene.point_lights = &.{};
        var without = try renderTest(33, scene);
        defer without.deinit(testing.allocator);
        try testing.expect(fb.pixel(16, 16)[0] > without.pixel(16, 16)[0] + 40);
        try testing.expect(fb.pixel(16, 16)[0] > fb.pixel(20, 16)[0]);
        try testing.expectEqual(without.pixel(0, 0), fb.pixel(0, 0));
    }
}

test "added light brightens what is behind, up to white, in any order, and fades in fog" {
    const spark: scene_mod.Material = .{ .shading = .unlit, .alpha = .add, .opacity = 0.5 };
    const wall: Instance = .{ .mesh = &square, .color = .init(0, 0.4, 0), .material = &.{ .shading = .unlit }, .transform = .{ .translation = .init(0, 0, -1), .scale = .splat(9) } };
    const near: Instance = .{ .mesh = &square, .color = .init(0.4, 0.4, 0), .material = &spark, .transform = .{ .scale = .splat(9) } };
    var far = near;
    far.color = .init(0, 0, 1);
    far.transform.translation = .init(0, 0, -0.5);
    var white = near;
    white.color = .init(1, 1, 1);
    for ([_][]const Instance{ &.{ wall, near, far }, &.{ near, far, wall } }) |instances| {
        var fb = try renderTest(3, .{ .camera = front_camera, .instances = instances });
        defer fb.deinit(testing.allocator);
        // Adding to stored bytes rounds each time.
        for (Framebuffer.encode(.init(0.2, 0.6, 0.5)), fb.pixel(1, 1)) |a, b| try testing.expect(@max(a, b) - @min(a, b) <= 1);
    }
    var full = try renderTest(3, .{ .camera = front_camera, .instances = &.{ wall, white, white, white } });
    defer full.deinit(testing.allocator);
    try expectPixel(full, 1, 1, .one);
    var foggy = try renderTest(3, .{ .camera = front_camera, .background = .init(0.1, 0.1, 0.1), .instances = &.{near}, .fog = .{ .color = .one, .density = 100 } });
    defer foggy.deinit(testing.allocator);
    try expectPixel(foggy, 1, 1, .init(0.1, 0.1, 0.1));
}

test "normal maps bend light in image directions, also when mirrored" {
    // Leaning 45 degrees to the image's right in its left half, and up in its right half.
    const leaning: Texture = .{ .width = 2, .height = 1, .filter = .nearest, .encoding = .linear, .pixels = &.{
        .{ 218, 128, 218, 255 }, .{ 128, 218, 218, 255 },
    } };
    const material: scene_mod.Material = .{ .normal_texture = &leaning, .double_sided = true };
    const away: math.Quat = .fromAxisAngle(.init(0, 1, 0), std.math.pi);
    const right: Vec3 = .init(-1, 0, -1);
    const left: Vec3 = .init(1, 0, -1);
    const up: Vec3 = .init(0, -1, -1);
    const cases = [_]struct { scene_mod.Transform, Vec3, f32, f32 }{
        .{ .{}, right, 1, 0.5 },
        .{ .{}, up, 0.5, 1 },
        .{ .{}, left, 0, 0.5 },
        // Mirroring the object mirrors its bumps, and moves the image's left half to the right.
        .{ .{ .scale = .init(-1, 1, 1) }, left, 0.5, 1 },
        // A bump seen from behind is a dent.
        .{ .{ .rotation = away }, right, 0.5, 1 },
        .{ .{ .rotation = away }, up, 0, 0.5 },
    };
    for (cases) |case| {
        var fb = try renderTest(8, .{
            .camera = front_camera,
            .ambient = .zero,
            .light = .{ .direction = case[1] },
            .instances = &.{.{ .mesh = &square, .material = &material, .transform = case[0] }},
        });
        defer fb.deinit(testing.allocator);
        try testing.expectApproxEqAbs(case[2], Framebuffer.decode(fb.pixel(3, 4)).x, 0.02);
        try testing.expectApproxEqAbs(case[3], Framebuffer.decode(fb.pixel(4, 4)).x, 0.02);
    }
}

test "occlusion textures darken ambient light only" {
    const grey: Texture = .{ .width = 1, .height = 1, .pixels = &.{.{ 51, 255, 255, 255 }}, .encoding = .linear };
    const shadings = [_]scene_mod.Material.Shading{ .matt, .physical };
    for (shadings) |kind| {
        const at = struct {
            fn center(material: scene_mod.Material, ambient: Vec3, light: Vec3) !f32 {
                var fb: Framebuffer = try .init(testing.allocator, 3, 3);
                defer fb.deinit(testing.allocator);
                try render(testing.allocator, &fb, .{
                    .camera = .{ .position = .init(0, 0, 3) },
                    .ambient = ambient,
                    .light = .{ .direction = .init(0, 0, -1), .color = light },
                    .instances = &.{.{ .mesh = &scene_mod.meshes.cube, .material = &material }},
                });
                return @as(f32, @floatFromInt(fb.pixels[4][0]));
            }
        }.center;
        const ambient: Vec3 = .splat(0.5);
        const full = try at(.{ .shading = kind }, ambient, .zero);
        const half = try at(.{ .shading = kind, .occlusion_texture = &grey, .occlusion_strength = 0.5 }, ambient, .zero);
        const most = try at(.{ .shading = kind, .occlusion_texture = &grey }, ambient, .zero);
        // Pixels are sRGB, about a power of 2.2.
        try testing.expectApproxEqAbs(0.6, std.math.pow(f32, half / full, 2.2), 0.05);
        try testing.expectApproxEqAbs(0.2, std.math.pow(f32, most / full, 2.2), 0.03);
        try testing.expectEqual(at(.{ .shading = kind }, .zero, ambient), at(.{ .shading = kind, .occlusion_texture = &grey }, .zero, ambient));
    }
}

test "point lights fade with distance and end at their range" {
    const cases = [_]struct { f32, f32, f32 }{
        .{ 1, std.math.inf(f32), 1 },
        .{ 2, std.math.inf(f32), 0.25 },
        .{ 2, 4, 0.25 * (1 - 1.0 / 16.0) },
        .{ 2, 2, 0 },
        // Behind the surface.
        .{ -1, 4, 0 },
    };
    for (cases) |case| {
        var fb = try renderTest(9, .{
            .camera = front_camera,
            .ambient = .zero,
            // Two halves make a whole.
            .point_lights = &.{
                .{ .position = .init(0, 0, case[0]), .range = case[1], .color = .init(0.5, 0.5, 0.5) },
                .{ .position = .init(0, 0, case[0]), .range = case[1], .color = .init(0.5, 0.5, 0.5) },
            },
            .instances = &.{.{ .mesh = &square }},
        });
        defer fb.deinit(testing.allocator);
        try expectPixel(fb, 4, 4, Vec3.one.scale(case[2]));
    }
}

test "spot lights end at their cone" {
    const cone: scene_mod.PointLight.Cone = .{ .direction = .init(0, 0, -3), .inner_angle = 0.2, .outer_angle = 0.4 };
    var fb = try renderTest(65, .{
        .camera = front_camera,
        .ambient = .zero,
        .point_lights = &.{.{ .position = .init(0, 0, 1), .color = .init(0.5, 0.5, 0.5), .cone = cone }},
        .instances = &.{.{ .mesh = &square, .transform = .{ .scale = .init(4, 4, 1) } }},
    });
    defer fb.deinit(testing.allocator);
    var previous: u8 = 255;
    for (32..65) |x| {
        const angle = std.math.atan((@as(f32, @floatFromInt(x)) - 32) / 32.5);
        const value = fb.pixel(@intCast(x), 32)[0];
        if (angle < 0.19) try testing.expect(value > 180);
        if (angle > 0.4) try testing.expectEqual(0, value);
        try testing.expect(value <= previous);
        previous = value;
    }
    for ([_]scene_mod.PointLight.Cone{
        .{ .direction = .zero },
        .{ .direction = .one, .inner_angle = 1, .outer_angle = 0.5 },
        .{ .direction = .one, .outer_angle = 3 },
    }) |bad| {
        try testing.expectError(error.InvalidLight, (scene_mod.PointLight{ .position = .zero, .cone = bad }).validate());
    }
}

test "ambient light can differ between up and down" {
    for ([_]f32{ 0.7, 0, -0.7 }) |upward| {
        var fb = try renderTest(9, .{
            .camera = front_camera,
            .ambient = blue,
            .ambient_ground = red,
            .instances = &.{.{ .mesh = &square, .transform = .{ .rotation = .fromAxisAngle(.init(-1, 0, 0), upward) } }},
        });
        defer fb.deinit(testing.allocator);
        const share = 0.5 + 0.5 * @sin(upward);
        const pixel = Framebuffer.decode(fb.pixel(4, 4));
        try testing.expectApproxEqAbs(share, pixel.z, 0.01);
        try testing.expectApproxEqAbs(1 - share, pixel.x, 0.01);
    }
}

test "fog hides distant objects, but not the background" {
    for ([_]f32{ 0, 1, 4 }, [_]f32{ 1, @exp(-1.0), @exp(-16.0) }) |density, clarity| for ([_]scene_mod.Material{ .{}, .{ .shading = .unlit } }) |material| {
        var fb = try renderTest(9, .{
            .camera = front_camera,
            .background = green,
            .fog = .{ .color = blue, .density = density },
            .instances = &.{.{ .mesh = &square, .color = red, .material = &material }},
        });
        defer fb.deinit(testing.allocator);
        try expectPixel(fb, 4, 4, .init(clarity, 0, 1 - clarity));
        try expectPixel(fb, 0, 0, green);
    };
}

/// Looking straight down at the ground, with light from the left at 45 degrees.
fn shadowScene(instances: []const Instance) Scene {
    return .{
        .camera = .{ .position = .init(0, 10, 0), .up = .init(0, 0, -1), .orthographic_height = 8 },
        .ambient = .init(0.1, 0.1, 0.1),
        .light = .{ .direction = .init(1, -1, 0), .color = .init(0.9, 0.9, 0.9), .shadow = .{ .size = 12 } },
        .shadow_map_size = 256,
        .shadow_softness = 0,
        .instances = instances,
    };
}

test "objects cast shadows on others, and lit surfaces do not shadow themselves" {
    const ground: Instance = .{ .mesh = &meshes.plane, .transform = .{ .scale = .init(8, 1, 8) } };
    // Its shadow falls two units to the right.
    const roof: Instance = .{ .mesh = &meshes.plane, .color = red, .transform = .{ .translation = .init(-1, 2, 0) } };
    var fb = try renderTest(80, shadowScene(&.{ ground, roof }));
    defer fb.deinit(testing.allocator);
    const lit = 0.1 + 0.9 * @sqrt(0.5);
    for (0..80) |y| for (0..80) |x| {
        const px = (@as(f32, @floatFromInt(x)) + 0.5) / 10 - 4;
        const pz = (@as(f32, @floatFromInt(y)) + 0.5) / 10 - 4;
        // The edge of the shadow is as coarse as the map.
        const from_edge = @max(@abs(px - 1), @abs(pz)) - 0.5;
        if (@abs(from_edge) < 0.06) continue;
        const on_roof = @abs(px + 1) < 0.5 and @abs(pz) < 0.5;
        const expected: Vec3 = if (from_edge < 0) .init(0.1, 0.1, 0.1) else if (on_roof) .init(lit, 0, 0) else .init(lit, lit, lit);
        try expectPixel(fb, @intCast(x), @intCast(y), expected);
    };
}

test "shadows come from outside the view, through cutouts, and not from glass" {
    const ground: Instance = .{ .mesh = &meshes.plane, .transform = .{ .scale = .init(8, 1, 8) } };
    const holes: Texture = .{ .width = 1, .height = 2, .filter = .nearest, .pixels = &.{ .{ 0, 0, 0, 0 }, .{ 255, 255, 255, 255 } } };
    const materials = [_]scene_mod.Material{
        .{},
        .{ .color_texture = &holes, .alpha = .{ .cutout = 0.5 } },
        .{ .alpha = .blend, .opacity = 0.5 },
    };
    for (materials, [_][2]bool{ .{ true, true }, .{ false, true }, .{ false, false } }) |material, dark| {
        const roof: Instance = .{ .mesh = &meshes.plane, .material = &material, .transform = .{ .translation = .init(-5, 6, 0), .scale = .init(1, 1, 2) } };
        var fb = try renderTest(80, shadowScene(&.{ ground, roof }));
        defer fb.deinit(testing.allocator);
        for ([_]u32{ 35, 45 }, dark) |y, is_dark| {
            try testing.expectEqual(is_dark, fb.pixel(50, y)[0] < 100);
        }
    }
}

test "spot lights cast shadows that grow with distance" {
    const ground: Instance = .{ .mesh = &meshes.plane, .transform = .{ .scale = .init(8, 1, 8) } };
    // Half way to the light, so its shadow is twice its size.
    const roof: Instance = .{ .mesh = &meshes.plane, .transform = .{ .translation = .init(0, 2, 0) } };
    var scene = shadowScene(&.{ ground, roof });
    scene.light = null;
    scene.camera.near = 9; // Looks underneath the roof.
    scene.point_lights = &.{
        .{ .position = .init(3, 1, 3) },
        .{ .position = .init(0, 4, 0), .color = .init(16, 0, 0), .cone = .{ .direction = .init(0, -1, 0), .casts_shadow = true } },
    };
    var fb = try renderTest(80, scene);
    defer fb.deinit(testing.allocator);
    try testing.expect(Framebuffer.decode(fb.pixel(40, 40)).x < 0.2);
    try testing.expect(Framebuffer.decode(fb.pixel(31, 40)).x < 0.2);
    try testing.expect(Framebuffer.decode(fb.pixel(28, 40)).x > 0.5);
}

test "wide lights leave tilted and round surfaces that nothing shadows evenly lit" {
    const gpa = testing.allocator;
    const ball = try @import("shapes.zig").sphere(gpa, .{ .segments = 24, .rings = 12 });
    defer ball.deinit(gpa);
    const lamp: scene_mod.PointLight = .{ .position = .init(2, 3, 1), .color = .splat(8), .radius = 0.3 };
    for ([_]Instance{
        .{ .mesh = &meshes.plane, .transform = .{ .scale = .splat(6), .rotation = .fromAxisAngle(.init(1, 0, 0.5), 0.5) } },
        .{ .mesh = &ball, .transform = .{ .scale = .splat(3) } },
    }) |instance| for ([_]bool{ false, true }) |sun| {
        var scene = shadowScene(&.{instance});
        if (sun) scene.light.?.angle = 0.2 else {
            scene.light = null;
            scene.point_lights = &.{lamp};
        }
        if (sun) scene.light.?.shadow = null;
        var plain = try renderTest(80, scene);
        defer plain.deinit(gpa);
        if (sun) scene.light.?.shadow = .{ .size = 12 };
        var shadowed = lamp;
        shadowed.casts_shadow = true;
        if (!sun) scene.point_lights = &.{shadowed};
        var fb = try renderTest(80, scene);
        defer fb.deinit(gpa);
        for (plain.pixels, fb.pixels) |a, b| try testing.expect(@max(a[0], b[0]) - @min(a[0], b[0]) <= 24);
    };
}

test "surroundings fill the background and show through glass" {
    const gpa = testing.allocator;
    // Ahead is red, right green, behind blue and left white.
    const map: @import("Environment.zig") = try .init(gpa, 8, 1, &.{ blue, .one, .one, red, red, green, green, blue });
    defer map.deinit(gpa);
    const glass: scene_mod.Material = .{ .alpha = .blend, .opacity = 0.5, .shading = .unlit };
    const cases = [_]struct { Vec3, f32, Vec3 }{
        .{ .init(0, 0, -1), 0, red },
        .{ .init(1, 0, 0), 0, green },
        .{ .init(0, 0, 1), 0, blue },
        // Turning the surroundings counter-clockwise brings what was on the right to the front.
        .{ .init(0, 0, -1), std.math.pi / 2.0, green },
    };
    for (cases) |case| {
        var fb = try renderTest(9, .{
            .camera = .{ .position = .init(5, 5, 5), .target = Vec3.init(5, 5, 5).add(case[0]), .fov_y = 0.2 },
            .background = .one,
            .fog = .{ .color = .zero, .density = 0 },
            .surroundings = .{ .map = &map, .intensity = 0.5, .rotation = case[1] },
            .instances = &.{.{ .mesh = &square, .color = .zero, .material = &glass, .transform = .{ .translation = .init(5, 5, 4), .scale = .init(0.1, 0.1, 0.1) } }},
        });
        defer fb.deinit(gpa);
        try expectPixel(fb, 0, 0, case[2].scale(0.5));
        if (case[0].z == -1) {
            const seen = Framebuffer.decode(fb.pixel(4, 4));
            try testing.expectApproxEqAbs(0.25, @max(seen.x, seen.y), 0.01);
        }
    }
}

test "surroundings light surfaces that face them" {
    const gpa = testing.allocator;
    var colors: [16 * 8]Vec3 = @splat(.init(0.4, 0, 0));
    const even: @import("Environment.zig") = try .init(gpa, 16, 8, &colors);
    defer even.deinit(gpa);
    // Bright only behind the camera, which is where the square faces.
    for (&colors, 0..) |*c, i| c.* = if (i % 16 < 4 or i % 16 >= 12) .one else .zero;
    const behind: @import("Environment.zig") = try .init(gpa, 16, 8, &colors);
    defer behind.deinit(gpa);
    const cases = [_]struct { scene_mod.Surroundings, Vec3 }{
        .{ .{ .map = &even }, .init(0.4, 0, 0) },
        .{ .{ .map = &even, .lights = false }, green },
        .{ .{ .map = &behind, .intensity = 0.5 }, .init(0.5, 0.5, 0.5) },
        .{ .{ .map = &behind, .rotation = std.math.pi }, .zero },
    };
    for (cases) |case| {
        var fb = try renderTest(9, .{ .camera = front_camera, .ambient = green, .surroundings = case[0], .instances = &.{.{ .mesh = &square }} });
        defer fb.deinit(gpa);
        const actual = Framebuffer.decode(fb.pixel(4, 4));
        try testing.expect(actual.distance(case[1]) < 0.06);
    }
}

test "antialiasing blends edges by coverage" {
    const wall: Instance = .{ .mesh = &square, .transform = .{ .translation = .init(0.0625 - 2, 0, 0), .scale = .init(4, 4, 1) } };
    const plain: Scene = .{ .camera = front_camera, .instances = &.{wall} };
    var smooth = plain;
    smooth.antialias = true;
    var a = try renderTest(16, plain);
    defer a.deinit(testing.allocator);
    var b = try renderTest(16, smooth);
    defer b.deinit(testing.allocator);
    for (0..16) |y| for (0..16) |x| {
        const at = .{ @as(u32, @intCast(x)), @as(u32, @intCast(y)) };
        // The wall reaches x = 8.5, which covers samples 1/8 and 3/8 of the way into column 8.
        if (x == 8) {
            try testing.expectApproxEqAbs(0.5, Framebuffer.decode(b.pixel(at[0], at[1])).x, 0.01);
        } else {
            try testing.expectEqual(a.pixel(at[0], at[1]), b.pixel(at[0], at[1]));
        }
    };
}

test "antialiased triangles that share an edge leave no gap" {
    var scene: Scene = .{ .camera = front_camera, .antialias = true, .instances = &.{.{ .mesh = &square, .transform = .{
        .rotation = .fromAxisAngle(.init(0, 0, 1), 0.3),
        .scale = .init(4, 4, 1),
    } }} };
    const glass: scene_mod.Material = .{ .alpha = .blend, .opacity = 0.5 };
    for ([_]?*const scene_mod.Material{ null, &glass }) |material| {
        var instance = scene.instances[0];
        instance.material = material;
        scene.instances = &.{instance};
        var fb = try renderTest(33, scene);
        defer fb.deinit(testing.allocator);
        for (fb.pixels) |p| try testing.expectEqual(fb.pixels[0], p);
    }
}

test "blended colours are cut off at white first" {
    const glass: scene_mod.Material = .{ .shading = .unlit, .alpha = .blend, .opacity = 0.5, .emissive = .init(9, 0, 0) };
    var fb = try renderTest(3, .{ .camera = front_camera, .instances = &.{.{ .mesh = &square, .color = .zero, .material = &glass }} });
    defer fb.deinit(testing.allocator);
    try expectPixel(fb, 1, 1, .init(0.5, 0, 0));
}

test "light brighter than white is kept until the finish" {
    const lamp: scene_mod.Material = .{ .shading = .unlit, .emissive = .init(3, 1, 0) };
    const glass: scene_mod.Material = .{ .shading = .unlit, .alpha = .blend, .opacity = 0.5 };
    for ([_]bool{ false, true }) |antialias| {
        var fb = try renderTest(9, .{
            .camera = front_camera,
            .background = .init(0, 0, 2),
            .antialias = antialias,
            .finish = .{ .exposure = 0.5, .tone_mapping = .none },
            .instances = &.{
                .{ .mesh = &square, .color = .init(1, 0, 0), .material = &lamp },
                .{ .mesh = &square, .color = .zero, .material = &glass, .transform = .{ .translation = .init(0, 0, 0.1) } },
            },
        });
        defer fb.deinit(testing.allocator);
        try expectPixel(fb, 0, 0, blue);
        try expectPixel(fb, 4, 4, .init(1, 0.25, 0));
    }
}

fn countLit(fb: Framebuffer) usize {
    var n: usize = 0;
    for (fb.pixels) |p| n += @intFromBool(p[0] > 0);
    return n;
}

test "lines keep their width at any distance and angle" {
    const cases = [_]struct { scene_mod.Line, usize }{
        .{ .{ .from = .init(-5, 0, 0), .to = .init(5, 0, 0), .width = 4 }, 4 * 64 },
        .{ .{ .from = .init(-50, 0, -20), .to = .init(50, 0, -20), .width = 4 }, 4 * 64 },
        // From far ahead to behind the camera.
        .{ .{ .from = .init(0, 0, -1000), .to = .init(0, -1, 5), .width = 4 }, 4 * 32 + 8 },
        // A dot.
        .{ .{ .from = .zero, .to = .zero, .width = 6 }, 36 },
        // Behind the camera.
        .{ .{ .from = .init(0, 0, 2), .to = .init(0, 1, 5), .width = 6 }, 0 },
    };
    for (cases) |case| {
        var fb = try renderTest(64, .{ .camera = front_camera, .lines = &.{case[0]} });
        defer fb.deinit(testing.allocator);
        try testing.expectEqual(case[1], countLit(fb));
    }
    var fb = try renderTest(64, .{ .camera = front_camera, .lines = &.{.{ .from = .init(-0.5, -0.31, 0), .to = .init(0.5, 0.35, 0), .width = 4 }} });
    defer fb.deinit(testing.allocator);
    // 32 pixels across for each unit, and half a width at each end.
    try testing.expectApproxEqAbs(4 * (32 * @sqrt(1 + 0.66 * 0.66) + 4), @as(f32, @floatFromInt(countLit(fb))), 8);
}

test "lines show on the surface they lie on, and hide behind others" {
    var fb = try renderTest(64, .{
        .camera = front_camera,
        .lines = &.{
            .{ .from = .init(-0.4, 0.2, 0), .to = .init(0.4, 0.2, 0), .color = red, .width = 3 },
            .{ .from = .init(-0.4, -0.2, -0.1), .to = .init(0.4, -0.2, -0.1), .color = red, .width = 3 },
        },
        .instances = &.{.{ .mesh = &square, .color = blue }},
    });
    defer fb.deinit(testing.allocator);
    try expectPixel(fb, 32, 25, red);
    try expectPixel(fb, 32, 38, blue);
}

test "empty scenes and collapsed objects leave the background" {
    var fb = try renderTest(8, .{ .camera = front_camera, .background = green, .instances = &.{
        .{ .mesh = &meshes.cube, .transform = .{ .scale = .zero } },
        .{ .mesh = &.{ .vertices = square.vertices, .triangles = &.{.{ 0, 0, 1 }} } },
        .{ .mesh = &.{ .vertices = &.{}, .triangles = &.{} } },
    } });
    defer fb.deinit(testing.allocator);
    for (fb.pixels) |p| try testing.expectEqual(Framebuffer.encode(green), p);
}

test "invalid scenes are refused and leave the image unchanged" {
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    const ok: Scene = .{ .camera = front_camera, .background = red };

    var cases: [29]struct { Scene, RenderError } = @splat(.{ ok, error.InvalidCamera });
    cases[0][0].camera.target = ok.camera.position;
    cases[1][0].camera.up = .init(0, 0, 2);
    cases[2][0].camera.near = 0;
    cases[3][0].camera.far = 0.05;
    cases[4][0].camera.fov_y = std.math.pi;
    cases[5][0].camera.fov_y = nan;
    cases[6][0].camera.position.x = inf;
    cases[7] = .{ ok, error.InvalidLight };
    cases[7][0].light = .{ .direction = .zero };
    cases[8] = .{ ok, error.InvalidColor };
    cases[8][0].ambient.y = -1;
    cases[9] = .{ ok, error.InvalidColor };
    cases[9][0].instances = &.{.{ .mesh = &square, .color = .init(nan, 0, 0) }};
    cases[10] = .{ ok, error.InvalidTransform };
    cases[10][0].instances = &.{.{ .mesh = &square, .transform = .{ .rotation = .{ .x = 0, .y = 0, .z = 0, .w = 0 } } }};
    cases[11] = .{ ok, error.InvalidMesh };
    cases[11][0].instances = &.{.{ .mesh = &.{ .vertices = square.vertices, .triangles = &.{.{ 0, 1, 4 }} } }};
    cases[12] = .{ ok, error.InvalidMesh };
    cases[12][0].instances = &.{.{ .mesh = &.{
        .vertices = &.{.{ .position = .init(0, nan, 0), .normal = .zero }},
        .triangles = &.{},
    } }};
    cases[13] = .{ ok, error.OutOfRange };
    cases[13][0].instances = &.{.{ .mesh = &square, .transform = .{ .scale = .init(1e30, 1, 1) } }};

    cases[14][0].camera.orthographic_height = 0;
    cases[15][0].camera.near = -1;
    cases[16] = .{ ok, error.InvalidTexture };
    cases[16][0].instances = &.{.{ .mesh = &square, .material = &.{
        .color_texture = &.{ .width = 2, .height = 2, .pixels = &.{} },
    } }};

    cases[17] = .{ ok, error.InvalidMaterial };
    cases[17][0].instances = &.{.{ .mesh = &square, .material = &.{ .emissive = .init(0, nan, 0) } }};

    cases[18] = .{ ok, error.InvalidLight };
    cases[18][0].point_lights = &.{.{ .position = .zero, .range = nan }};
    cases[19] = .{ ok, error.TooManyLights };
    cases[19][0].point_lights = &@as([Scene.max_point_lights + 1]scene_mod.PointLight, @splat(.{ .position = .zero }));

    cases[20] = .{ ok, error.InvalidFog };
    cases[20][0].fog = .{ .color = red, .density = -1 };

    cases[21] = .{ ok, error.InvalidShadow };
    cases[21][0].shadow_map_size = 0;
    cases[22] = .{ ok, error.InvalidShadow };
    cases[22][0].light = .{ .direction = .one, .shadow = .{ .size = nan } };

    cases[25] = .{ ok, error.InvalidLight };
    cases[25][0].light = .{ .direction = .one, .angle = 1.6 };
    cases[26] = .{ ok, error.InvalidLight };
    cases[28] = .{ ok, error.TooManyLights };
    cases[28][0].fog = .{ .color = .one, .density = 1 };
    cases[28][0].point_lights = &@as([Scene.max_glowing_lights + 1]scene_mod.PointLight, @splat(.{ .position = .zero, .glow = 1 }));
    cases[27] = .{ ok, error.InvalidLight };
    cases[27][0].area_lights = &.{.{ .position = .zero, .size = .{ 1, 0 } }};
    cases[26][0].point_lights = &.{.{ .position = .zero, .radius = -1 }};

    cases[24] = .{ ok, error.InvalidLine };
    cases[24][0].lines = &.{.{ .from = .zero, .to = .one, .width = 0 }};
    cases[23] = .{ ok, error.TooManyLights };
    cases[23][0].point_lights = &@as([5]scene_mod.PointLight, @splat(.{
        .position = .zero,
        .cone = .{ .direction = .one, .casts_shadow = true },
    }));

    var fb: Framebuffer = try .init(testing.allocator, 4, 4);
    defer fb.deinit(testing.allocator);
    fb.clear(blue);
    for (cases) |case| {
        try testing.expectError(case[1], render(testing.allocator, &fb, case[0]));
        for (fb.pixels) |p| try testing.expectEqual(Framebuffer.encode(blue), p);
    }
}

test "several threads draw exactly the same" {
    const gpa = testing.allocator;
    const checks = [_][4]u8{ .{ 255, 255, 255, 255 }, .{ 40, 60, 90, 255 }, .{ 40, 60, 90, 255 }, .{ 255, 255, 255, 255 } };
    const texture: @import("Texture.zig") = .{ .width = 2, .height = 2, .pixels = &checks };
    const glass: scene_mod.Material = .{ .alpha = .blend, .opacity = 0.5 };
    const tiles: scene_mod.Material = .{ .color_texture = &texture };
    const colors = [_]Vec3{ .init(0.2, 0.4, 0.9), .init(0.1, 0.1, 0.1) };
    const sky: @import("Environment.zig") = try .init(gpa, 1, 2, &colors);
    defer sky.deinit(gpa);
    var instances: [30]scene_mod.Instance = undefined;
    for (&instances, 0..) |*o, i| {
        const f: f32 = @floatFromInt(i);
        o.* = .{
            .mesh = &meshes.cube,
            .material = if (i % 3 == 0) &glass else &tiles,
            .color = .init(@mod(f * 0.37, 1), @mod(f * 0.61, 1), 0.5),
            .transform = .{ .translation = .init(@sin(f) * 2, @cos(f * 1.7) * 1.5, -f * 0.1), .rotation = .fromAxisAngle(.init(1, f, 2), f) },
        };
    }
    for ([_]bool{ false, true }) |full| {
        const scene: Scene = .{
            .camera = .{ .position = .init(0, 1, 6) },
            .light = .{ .direction = .init(-1, -2, -1), .shadow = .{ .size = 10 } },
            .shadow_map_size = 128,
            .surroundings = .{ .map = &sky },
            .instances = &instances,
            .lines = &.{.{ .from = .init(-3, -2, 0), .to = .init(3, 2, 1) }},
            .antialias = full,
            .finish = if (full) .{ .bloom = 0.1 } else null,
        };
        var one: Framebuffer = try .init(gpa, 97, 83);
        defer one.deinit(gpa);
        try render(gpa, &one, scene);
        for ([_]usize{ 2, 3, 7, 1000 }) |threads| {
            var other: Framebuffer = try .init(gpa, 97, 83);
            defer other.deinit(gpa);
            try renderOn(gpa, &other, scene, threads);
            try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(one.pixels), std.mem.sliceAsBytes(other.pixels));
            try testing.expectEqualSlices(f32, one.depth, other.depth);
        }
    }
}
