//! Path tracing: follows light from the camera back to where it comes from, bounce by bounce. Slow,
//! but shows what the other renderers leave out: light between objects, soft shadows, true mirror
//! images, and glass that bends and gathers light.
//!
//! Draws the same scenes with the same materials. What is different:
//! - Things that glow light up others, so a bright rectangle is a soft lamp. `unlit` things glow too.
//! - Shadows are always on, and need no settings.
//! - `Scene.ambient` is the light of an even sky around everything, and is blocked by objects.
//! - Occlusion textures and lines are ignored, and `toon` looks matt.

const std = @import("std");
const Allocator = std.mem.Allocator;
const math = @import("math.zig");
const Vec3 = math.Vec3;
const Mat4 = math.Mat4;
const geometry = @import("geometry.zig");
const Ray = geometry.Ray;
const scene_mod = @import("scene.zig");
const Scene = scene_mod.Scene;
const Material = scene_mod.Material;
const Framebuffer = @import("Framebuffer.zig");
const Environment = @import("Environment.zig");
const Bvh = @import("Bvh.zig");
const MeshTree = @import("MeshTree.zig");
const picking = @import("picking.zig");
const shading = @import("shading.zig");
const fogs = @import("fog.zig");
const Probes = @import("Probes.zig");
const raster = @import("raster.zig");
const finish = @import("finish.zig");
const overlay = @import("overlay.zig");
const parallel = @import("parallel.zig");
const denoise = @import("denoise.zig");

pub const Options = struct {
    /// Paths for each pixel. Noise halves with four times as many. Powers of two work best.
    samples: u32 = 64,
    /// How often light may change direction on its way.
    bounces: u32 = 8,
    threads: usize = 1,
    /// Another number gives other noise.
    seed: u32 = 0,
    /// Stands in for `DirectionalLight.angle` if that is 0. The default is that of the sun.
    light_angle: f32 = 0.00465,
    /// Stands in for `PointLight.radius` if that is 0.
    light_radius: f32 = 0,
    /// Of the lens of the camera. More than 0 blurs what is nearer or further than `focus`.
    lens_radius: f32 = 0,
    /// The distance that is sharp. The default is that of `Camera.target`.
    focus: ?f32 = null,
    /// Light that arrives after a bounce is cut off here, for each path. Prevents single bright pixels, at the
    /// price of slightly darker pictures.
    most_light: f32 = 20,
    /// Takes out what noise is left, for clean pictures with few samples. Fine shadows may get smoother.
    denoise: bool = false,
};

pub const Error = raster.RenderError;

/// Renders `scene` into `fb`, replacing its contents. Depths are not filled in.
pub fn render(gpa: Allocator, fb: *Framebuffer, scene: Scene, options: Options) Error!void {
    const colors = try gpa.alloc(Vec3, fb.pixels.len);
    defer gpa.free(colors);
    try light(gpa, fb.width, fb.height, scene, options, colors);
    @memset(fb.depth, std.math.inf(f32));
    if (scene.finish) |f| {
        try finish.apply(gpa, options.threads, f, fb.width, fb.height, colors, fb.pixels);
    } else for (fb.pixels, colors) |*p, c| p.* = Framebuffer.encode(c);
    overlay.draw(fb, scene.overlay);
}

/// The light that arrives at each pixel, row by row from the top left, before `Scene.finish`.
pub fn light(gpa: Allocator, width: u32, height: u32, scene: Scene, options: Options, out: []Vec3) Error!void {
    std.debug.assert(out.len == @as(usize, width) * height);
    const aspect = @as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(height));
    try raster.validate(scene, try scene.camera.viewProjection(aspect));
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const world: World = try .init(arena.allocator(), scene, options);
    const pixels = try gpa.alloc(denoise.Pixel, if (options.denoise) out.len else 0);
    defer gpa.free(pixels);
    var next_row: std.atomic.Value(u32) = .init(0);
    parallel.run(options.threads, struct {
        world: *const World,
        width: u32,
        height: u32,
        out: []Vec3,
        pixels: []denoise.Pixel,
        next_row: *std.atomic.Value(u32),

        pub fn run(c: @This(), _: usize, _: usize) void {
            while (true) {
                const y = c.next_row.fetchAdd(1, .monotonic);
                if (y >= c.height) return;
                for (@as(usize, y) * c.width..(@as(usize, y) + 1) * c.width, 0..) |i, x| {
                    const p = c.world.pixel(@intCast(x), y, c.width, c.height);
                    c.out[i] = p.light;
                    if (c.pixels.len > 0) c.pixels[i] = p;
                }
            }
        }
    }{ .world = &world, .width = width, .height = height, .out = out, .pixels = pixels, .next_row = &next_row });
    if (options.denoise) {
        try denoise.run(gpa, options.threads, width, height, pixels);
        for (out, pixels) |*o, p| o.* = p.light;
    }
}

fn mix(v: u32) u32 {
    const state = v *% 747796405 +% 2891336453;
    const word = ((state >> @intCast((state >> 28) + 4)) ^ state) *% 277803737;
    return (word >> 22) ^ word;
}

/// Numbers from 0 to 1 that cover the range more evenly from path to path than chance would: Sobol points,
/// shuffled and scrambled by hashes, after Brent Burley, "Practical Hash-based Owen Scrambling".
/// Finds the light that arrives at the points of a grid, evenly spread over `area` with `counts` of them along each
/// axis, for `Scene.probes`. Light that comes straight from lamps is left out, because other renderers add it. For
/// indoors, 0.5 to 2 metres between probes work well, and `Options.samples` of 256 or more.
pub fn probes(gpa: Allocator, scene: Scene, area: geometry.Aabb, counts: [3]u32, options: Options) (Error || error{InvalidProbes})!Probes {
    const size = area.max.sub(area.min).toArray();
    var origin = area.min.toArray();
    var spacing: [3]f32 = undefined;
    var total: u64 = 1;
    for (&origin, &spacing, size, counts) |*o, *s, length, count| {
        total *= count;
        if (total == 0 or total > Probes.max_probes) return error.InvalidProbes;
        s.* = if (count == 1) 1 else length / @as(f32, @floatFromInt(count - 1));
        if (count == 1) o.* += length / 2;
    }
    const all = try gpa.alloc(Probes.Probe, @intCast(total));
    errdefer gpa.free(all);
    const out: Probes = .{ .origin = .fromArray(origin), .spacing = .fromArray(spacing), .counts = counts, .probes = all };
    try out.validate();

    // The place of the camera does not matter, and other renderers add fog.
    var lit = scene;
    lit.fog = null;
    try raster.validate(lit, try lit.camera.viewProjection(1));
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const world: World = try .init(arena.allocator(), lit, options);
    var next: std.atomic.Value(usize) = .init(0);
    parallel.run(options.threads, struct {
        world: *const World,
        out: *const Probes,
        all: []Probes.Probe,
        next: *std.atomic.Value(usize),

        pub fn run(c: @This(), _: usize, _: usize) void {
            while (true) {
                const i = c.next.fetchAdd(1, .monotonic);
                if (i >= c.all.len) return;
                c.all[i] = c.world.probe(c.out.position(i), @intCast(i));
            }
        }
    }{ .world = &world, .out = &out, .all = all, .next = &next });
    return out;
}

const Dice = struct {
    index: u32,
    seed: u32,
    rolls: u32 = 0,

    fn scramble(v: u32, seed: u32) u32 {
        var x = @bitReverse(v) +% seed;
        x ^= x *% 0x6c50b47c;
        x ^= x *% 0xb82f1e52;
        x ^= x *% 0xc7afe638;
        x ^= x *% 0x8d22f6e6;
        return @bitReverse(x);
    }

    fn two(d: *Dice) [2]f32 {
        const seed = mix(d.seed ^ mix(d.rolls));
        d.rolls += 1;
        var i = scramble(d.index, seed);
        const x = @bitReverse(i);
        var y: u32 = 0;
        var v: u32 = 1 << 31;
        while (i != 0) : (i >>= 1) {
            if (i & 1 != 0) y ^= v;
            v ^= v >> 1;
        }
        return .{ toFloat(scramble(x, mix(seed))), toFloat(scramble(y, mix(seed +% 1))) };
    }

    fn one(d: *Dice) f32 {
        return d.two()[0];
    }

    fn toFloat(x: u32) f32 {
        return @as(f32, @floatFromInt(x >> 8)) / (1 << 24);
    }
};

fn brightness(c: Vec3) f32 {
    return c.dot(.init(0.2126, 0.7152, 0.0722));
}

/// Three directions at right angles, the last of which is the one given.
const Frame = struct {
    x: Vec3,
    y: Vec3,
    z: Vec3,

    fn init(z: Vec3) Frame {
        const x = z.perpendicular();
        return .{ .x = x, .y = z.cross(x), .z = z };
    }

    fn out(f: Frame, v: Vec3) Vec3 {
        return f.x.scale(v.x).add(f.y.scale(v.y)).add(f.z.scale(v.z));
    }

    fn in(f: Frame, v: Vec3) Vec3 {
        return .init(v.dot(f.x), v.dot(f.y), v.dot(f.z));
    }
};

fn onDisk(r: [2]f32) [2]f32 {
    const size = @sqrt(r[0]);
    const angle = std.math.tau * r[1];
    return .{ size * @cos(angle), size * @sin(angle) };
}

/// The first index whose running sum exceeds `share` of the whole.
fn pick(sums: []const f32, share: f32) usize {
    const wanted = share * sums[sums.len - 1];
    var low: usize = 0;
    var high = sums.len - 1;
    while (low < high) {
        const middle = (low + high) / 2;
        if (sums[middle] > wanted) high = middle else low = middle + 1;
    }
    return low;
}

/// Weighs a way of finding light against another that could have found the same.
fn weigh(own: f32, other: f32) f32 {
    if (std.math.isInf(own)) return 1;
    const a, const b = .{ own * own, other * other };
    return if (a + b > 0) a / (a + b) else 0;
}

/// Looks more often where a panorama is bright.
const Sky = struct {
    surroundings: scene_mod.Surroundings,
    /// Running sums of brightness along each row, and of the rows.
    pixels: []const f32,
    rows: []const f32,

    fn init(a: Allocator, s: scene_mod.Surroundings) Allocator.Error!Sky {
        const w, const h = .{ s.map.width, s.map.height };
        const pixels = try a.alloc(f32, @as(usize, w) * h);
        const rows = try a.alloc(f32, h);
        var total: f32 = 0;
        for (rows, 0..) |*row, y| {
            // Rows near the poles cover less of the sphere.
            const share = @sin((@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(h)) * std.math.pi);
            var sum: f32 = 0;
            for (pixels[y * w ..][0..w], 0..) |*o, x| {
                // The average over a pixel, which blends with its neighbours.
                var own: f32 = 0;
                for ([_]usize{ y -| 1, y, @min(h - 1, y + 1) }, [_]f32{ 0.125, 0.75, 0.125 }) |j, wy| {
                    for ([_]usize{ (x + w - 1) % w, x, (x + 1) % w }, [_]f32{ 0.125, 0.75, 0.125 }) |i, wx| {
                        const p = s.map.pixels[j * w + i];
                        own += brightness(.init(p[0], p[1], p[2])) * wx * wy;
                    }
                }
                sum += (own + 1e-4) * share;
                o.* = sum;
            }
            total += sum;
            row.* = total;
        }
        return .{ .surroundings = s, .pixels = pixels, .rows = rows };
    }

    fn turned(d: Vec3, angle: f32) Vec3 {
        const sin, const cos = .{ @sin(angle), @cos(angle) };
        return .init(d.x * cos - d.z * sin, d.y, d.x * sin + d.z * cos);
    }

    fn sample(s: Sky, r: [2]f32, within: [2]f32) Vec3 {
        const w, const h = .{ s.surroundings.map.width, s.surroundings.map.height };
        const y = pick(s.rows, r[0]);
        const x = pick(s.pixels[y * w ..][0..w], r[1]);
        const uv = [2]f32{ (@as(f32, @floatFromInt(x)) + within[0]) / @as(f32, @floatFromInt(w)), (@as(f32, @floatFromInt(y)) + within[1]) / @as(f32, @floatFromInt(h)) };
        return turned(Environment.uvToDirection(uv), -s.surroundings.rotation);
    }

    /// How likely `sample` finds this direction, for each unit of solid angle.
    fn density(s: Sky, d: Vec3) f32 {
        const w, const h = .{ s.surroundings.map.width, s.surroundings.map.height };
        const uv = Environment.directionToUv(turned(d, s.surroundings.rotation));
        const x = @min(w - 1, std.math.lossyCast(u32, uv[0] * @as(f32, @floatFromInt(w))));
        const y = @min(h - 1, std.math.lossyCast(u32, uv[1] * @as(f32, @floatFromInt(h))));
        const row = s.pixels[@as(usize, y) * w ..][0..w];
        const share = (row[x] - if (x > 0) row[x - 1] else 0) / s.rows[h - 1];
        const sin = @max(1e-4, @sin(uv[1] * std.math.pi));
        return share * @as(f32, @floatFromInt(w)) * @as(f32, @floatFromInt(h)) / (2 * std.math.pi * std.math.pi * sin);
    }
};

const Placed = struct {
    instance: scene_mod.Instance,
    material: *const Material,
    tree: *const MeshTree,
    matrix: Mat4,
    to_mesh: Mat4,
    normals: math.NormalMatrix,
    /// How likely its triangles are sampled, for each unit of area. 0 if they do not glow.
    glow: f32 = 0,
};

/// Where a ray met something.
const Point = struct {
    placed: *const Placed,
    surface: shading.Surface,
    footprint: shading.Footprint,
    /// Points out of the triangle.
    face: Vec3,
    front: bool,
    distance: f32,

    /// A place just off the surface, on the side of `d`.
    fn beside(p: Point, d: Vec3) Vec3 {
        const gap = 1e-5 + 1e-4 * p.surface.position.maxAbs();
        return p.surface.position.add(p.face.scale(if (p.face.dot(d) > 0) gap else -gap));
    }

    fn texel(p: Point, texture: ?*const @import("Texture.zig")) math.Vec4 {
        const t = texture orelse return .init(1, 1, 1, 1);
        return t.sample(p.surface.uv[0], p.surface.uv[1], 0);
    }

    fn color(p: Point) Vec3 {
        const c = p.placed.instance.color.mul(p.surface.color.xyz());
        return if (p.placed.material.color_texture) |t| c.mul(p.texel(t).xyz()) else c;
    }

    fn emissive(p: Point) Vec3 {
        const m = p.placed.material;
        if (!p.front and !m.double_sided) return .zero;
        return if (m.emissive_texture) |t| m.emissive.mul(p.texel(t).xyz()) else m.emissive;
    }
};

/// How a surface sends light on: `Brdf.reflect`, and a way to find directions where that is much.
const Bounce = struct {
    brdf: shading.Brdf,
    frame: Frame,
    eye: Vec3,
    /// How often to mirror rather than scatter.
    mirrors: f32,

    fn init(brdf: shading.Brdf) Bounce {
        const mirrored = if (brdf.physical) brightness(brdf.ambientSpecular()) else 0;
        const scattered = brightness(brdf.diffuse);
        const frame: Frame = .init(brdf.normal);
        var eye = frame.in(brdf.to_eye);
        // As `Brdf` has it.
        eye.z = brdf.n_dot_v;
        return .{
            .brdf = brdf,
            .frame = frame,
            .eye = eye.normalize(),
            .mirrors = if (mirrored == 0) 0 else if (scattered == 0) 1 else std.math.clamp(mirrored / (mirrored + scattered), 0.1, 0.9),
        };
    }

    fn sample(b: Bounce, which: f32, r: [2]f32) Vec3 {
        if (which < b.mirrors) {
            const h = facet(b.eye, b.brdf.a, r);
            return b.frame.out(h.scale(2 * b.eye.dot(h)).sub(b.eye)).normalize();
        }
        const d = onDisk(r);
        return b.frame.out(.init(d[0], d[1], @sqrt(@max(0, 1 - r[0])))).normalize();
    }

    /// How likely `sample` gives `l`, for each unit of solid angle.
    fn density(b: Bounce, l: Vec3) f32 {
        const cos = b.brdf.normal.dot(l);
        if (cos <= 0) return 0;
        var out = (1 - b.mirrors) * cos / std.math.pi;
        if (b.mirrors > 0) {
            const a2 = b.brdf.a * b.brdf.a;
            const n_dot_h = std.math.clamp(b.brdf.normal.dot(l.add(b.brdf.to_eye).normalize()), 0, 1);
            const d = (n_dot_h * a2 - n_dot_h) * n_dot_h + 1;
            out += b.mirrors * a2 / (std.math.pi * d * d) * seen(b.eye.z, a2) / (4 * b.eye.z);
        }
        return out;
    }
};

/// The share of microfacets that are not hidden by others, from an angle with this cosine.
fn seen(cos: f32, a2: f32) f32 {
    return 2 * cos / (cos + @sqrt(a2 + (1 - a2) * cos * cos));
}

/// A direction that a microfacet faces, as often as it is seen from `eye`, after Eric Heitz, "Sampling the
/// GGX Distribution of Visible Normals". +Z is the surface's normal.
fn facet(eye: Vec3, a: f32, r: [2]f32) Vec3 {
    const v = Vec3.init(a * eye.x, a * eye.y, eye.z).normalize();
    const side = v.x * v.x + v.y * v.y;
    const x: Vec3 = if (side > 0) Vec3.init(-v.y, v.x, 0).scale(1 / @sqrt(side)) else .init(1, 0, 0);
    const y = v.cross(x);
    const d = onDisk(r);
    const s = 0.5 * (1 + v.z);
    const e = (1 - s) * @sqrt(@max(0, 1 - d[0] * d[0])) + s * d[1];
    const h = x.scale(d[0]).add(y.scale(e)).add(v.scale(@sqrt(@max(0, 1 - d[0] * d[0] - e * e))));
    return Vec3.init(a * h.x, a * h.y, @max(1e-6, h.z)).normalize();
}

/// The share of light that glass mirrors. `ratio` is the index of refraction on the side of the light over that
/// on the other.
fn mirroredByGlass(cos: f32, ratio: f32) f32 {
    const sin2 = ratio * ratio * (1 - cos * cos);
    if (sin2 >= 1) return 1;
    const inside = @sqrt(1 - sin2);
    const s = (ratio * cos - inside) / (ratio * cos + inside);
    const p = (cos - ratio * inside) / (cos + ratio * inside);
    return (s * s + p * p) / 2;
}

const World = struct {
    scene: Scene,
    /// Those that glow in fog.
    lamps: Scene.Glowing,
    options: Options,
    placed: []Placed,
    top: Bvh,
    sky: ?Sky,
    glowing: []const Glowing,
    /// Running sums of brightness times area.
    glow_sums: []const f32,

    const Glowing = struct { placed: u32, triangle: u32 };

    /// Allocates from an arena.
    fn init(a: Allocator, scene: Scene, options: Options) Allocator.Error!World {
        var trees: std.AutoHashMapUnmanaged(*const scene_mod.Mesh, *const MeshTree) = .empty;
        var placed: std.ArrayList(Placed) = .empty;
        var boxes: std.ArrayList(geometry.Aabb) = .empty;
        for (scene.instances) |instance| {
            const matrix = instance.transform.matrix();
            const to_mesh = matrix.inverse() orelse continue;
            if (instance.mesh.triangles.len == 0) continue;
            const entry = try trees.getOrPut(a, instance.mesh);
            if (!entry.found_existing) {
                const tree = try a.create(MeshTree);
                tree.* = try .init(a, instance.mesh.*);
                entry.value_ptr.* = tree;
            }
            const tree = entry.value_ptr.*;
            try boxes.append(a, tree.bvh.nodes[0].box.transform(matrix));
            try placed.append(a, .{
                .instance = instance,
                .material = instance.material orelse &.{},
                .tree = tree,
                .matrix = matrix,
                .to_mesh = to_mesh,
                .normals = .init(matrix),
            });
        }

        var glowing: std.ArrayList(Glowing) = .empty;
        var sums: std.ArrayList(f32) = .empty;
        var total: f32 = 0;
        for (placed.items, 0..) |p, i| {
            const power = brightness(p.material.emissive);
            if (power == 0 or p.material.shading == .unlit or p.material.alpha != .solid) continue;
            for (0..p.instance.mesh.triangles.len) |t| {
                const c = corners(p, t);
                const area = c[1].sub(c[0]).cross(c[2].sub(c[0])).length() / 2;
                if (!(area > 0)) continue;
                total += area * power;
                try glowing.append(a, .{ .placed = @intCast(i), .triangle = @intCast(t) });
                try sums.append(a, total);
            }
        }
        if (total > 0) for (glowing.items) |g| {
            const p = &placed.items[g.placed];
            p.glow = brightness(p.material.emissive) / total;
        };
        return .{
            .scene = scene,
            // Checked before.
            .lamps = scene.glowingLights() catch unreachable,
            .options = options,
            .placed = placed.items,
            .top = try .init(a, boxes.items),
            .sky = if (scene.surroundings) |s| (if (s.lights) try Sky.init(a, s) else null) else null,
            .glowing = glowing.items,
            .glow_sums = sums.items,
        };
    }

    fn corners(p: Placed, triangle: usize) [3]Vec3 {
        const t = p.instance.mesh.triangles[triangle];
        const v = p.instance.mesh.vertices;
        return .{ p.matrix.transformPoint(v[t[0]].position), p.matrix.transformPoint(v[t[1]].position), p.matrix.transformPoint(v[t[2]].position) };
    }

    fn pixel(w: *const World, x: u32, y: u32, width: u32, height: u32) denoise.Pixel {
        const camera = w.scene.camera;
        const count = @max(1, w.options.samples);
        const seed = mix(x ^ mix(y ^ mix(w.options.seed)));
        const lens: Frame = .init(camera.target.sub(camera.position).normalize());
        const focus = w.options.focus orelse camera.target.distance(camera.position);
        var out: denoise.Pixel = .{ .light = .zero, .color = .zero, .variance = 0 };
        var squares: f32 = 0;
        for (0..count) |i| {
            var dice: Dice = .{ .index = @intCast(i), .seed = seed };
            const at = dice.two();
            // Two pixels wide, and falling off to the sides, which gives the smoothest edges.
            const px = @as(f32, @floatFromInt(x)) + 0.5 + tent(at[0]);
            const py = @as(f32, @floatFromInt(y)) + 0.5 + tent(at[1]);
            var ray = camera.ray(px, py, width, height);
            const on_lens = dice.two();
            if (w.options.lens_radius > 0) {
                const sharp = ray.at(focus / ray.direction.dot(lens.z));
                const d = onDisk(on_lens);
                ray.origin = ray.origin.add(lens.x.scale(d[0] * w.options.lens_radius)).add(lens.y.scale(d[1] * w.options.lens_radius));
                ray.direction = sharp.sub(ray.origin).normalize();
            }
            const found = w.follow(ray, &dice, &out, true);
            out.light = out.light.add(found);
            squares += brightness(found) * brightness(found);
        }
        const n: f32 = @floatFromInt(count);
        out.light = out.light.scale(1 / n).min(.splat(finish.max_light));
        out.color = out.color.scale(1 / n);
        out.normal = out.normal.scale(1 / n);
        // Of the average. One sample alone tells nothing about its noise.
        const b = brightness(out.light);
        out.variance = if (count == 1) b * b else @max(0, squares / n - b * b) / (n - 1);
        return out;
    }

    fn tent(r: f32) f32 {
        return if (r < 0.5) @sqrt(2 * r) - 1 else 1 - @sqrt(2 - 2 * r);
    }

    fn probe(w: *const World, origin: Vec3, index: u32) Probes.Probe {
        const count = @max(1, w.options.samples);
        var sums: [9]Vec3 = @splat(.zero);
        var inside: f32 = 0;
        var unused: denoise.Pixel = .{ .light = .zero, .color = .zero, .variance = 0 };
        for (0..count) |i| {
            var dice: Dice = .{ .index = @intCast(i), .seed = mix(index ^ mix(w.options.seed)) };
            const r = dice.two();
            const z = 1 - 2 * r[0];
            const side = @sqrt(@max(0, 1 - z * z));
            const d: Vec3 = .init(side * @cos(std.math.tau * r[1]), side * @sin(std.math.tau * r[1]), z);
            const ray: Ray = .{ .origin = origin, .direction = d };
            if (w.nearest(ray)) |p| if (!p.front and !p.placed.material.double_sided) {
                inside += 1;
                continue;
            };
            const light_ = w.follow(ray, &dice, &unused, false);
            for (&sums, Environment.basis(d)) |*s, b| s.* = s.add(light_.scale(b));
        }
        const n: f32 = @floatFromInt(count);
        var out: Probes.Probe = undefined;
        for (&out, sums, Environment.factors) |*o, s, f| {
            const h = s.scale(@as(f32, @floatCast(f)) / n);
            o.* = .init(h.x, h.y, h.z, 0);
        }
        out[0].w = if (inside > 0.25 * n) 0 else 1;
        return out;
    }

    /// The light that comes along one path, against the direction of `first`.
    /// Adds the first colour and normal that are not only seen in a mirror or through clear glass to `shown`.
    /// `by_camera` is whether a camera looks, which sees the background and not the ambient light.
    fn follow(w: *const World, first: Ray, dice: *Dice, shown: *denoise.Pixel, by_camera: bool) Vec3 {
        var ray = first;
        var sum: Vec3 = .zero;
        // The share of light that gets from here to the camera.
        var share: Vec3 = .one;
        // How likely the last direction was. Infinite if lights could not have been sampled instead.
        var density = std.math.inf(f32);
        var bounces: u32 = 0;
        var passes: u32 = 0;
        // How far things were passed through since the last bounce.
        var before: f32 = 0;
        // Whether the camera looks here, if need be through things.
        var direct = by_camera;
        var fogged = false;
        var noted = false;
        while (true) {
            const p = w.nearest(ray) orelse {
                var c = w.beyond(ray.direction, direct);
                if (!noted) shown.color = shown.color.add(share.min(.one));
                if (w.sky) |s| c = c.scale(weigh(density, s.density(ray.direction)));
                if (!fogged) c = c.add(w.scattered(ray.direction, fogs.far_away));
                return sum.add(w.limited(share.mul(c), bounces));
            };
            const material = p.placed.material;
            const passed = blk: {
                // The others do not draw the backs of things either, but light does not get through.
                if (!p.front and bounces == 0 and !material.double_sided and material.transmission == 0) break :blk true;
                const alpha = shading.alphaAt(material.*, p.surface, p.footprint) orelse break :blk true;
                if (material.alpha == .add) {
                    sum = sum.add(w.limited(share.mul(p.color().add(p.emissive())).scale(alpha), bounces));
                    break :blk true;
                }
                break :blk material.alpha == .blend and dice.one() >= alpha;
            };
            if (passed) {
                passes += 1;
                if (passes > 256) return sum;
                ray.origin = p.beside(ray.direction);
                before += p.distance;
                continue;
            }
            if (w.scene.fog) |fog| if (!fogged) {
                const clarity = fogs.clarity(fog, w.scene.camera.position, p.surface.position);
                sum = sum.add(share.mul(fog.color.scale(1 - clarity).add(w.scattered(ray.direction, before + p.distance))));
                share = share.scale(clarity);
            };
            fogged = true;
            if (material.shading == .unlit and !noted) shown.color = shown.color.add(share.min(.one));
            if (material.shading == .unlit) return sum.add(w.limited(share.mul(p.color().add(p.emissive())), bounces));
            const glow = p.emissive();
            if (glow.maxAbs() > 0) {
                if (!noted) shown.color = shown.color.add(share.min(.one));
                noted = true;
                const distance = before + p.distance;
                const other = p.placed.glow * distance * distance / @max(1e-6, @abs(p.face.dot(ray.direction)));
                sum = sum.add(w.limited(share.mul(glow).scale(if (p.placed.glow > 0) weigh(density, other) else 1), bounces));
            }
            if (bounces >= w.options.bounces) return sum;
            bounces += 1;
            before = 0;

            const to_eye = ray.direction.negate();
            const out: f32 = if (p.front) 1 else -1;
            var normal = shading.bendNormal(material.*, p.surface.normal.normalize(), p.surface, p.footprint).scale(out);
            // Interpolated and bent normals may point away from what sees them.
            if (normal.dot(to_eye) < 1e-3) normal = p.face.scale(out);
            const mr = p.texel(material.metallic_roughness_texture);
            const metallic = material.metallic * mr.z;
            const roughness = material.roughness * mr.y;
            const color = p.color();
            const transmission = if (material.shading == .physical) material.transmission * (1 - metallic) else 0;
            const clear_view = roughness < 0.1 and (transmission > 0.5 or (material.shading == .physical and metallic > 0.9));
            if (!noted and !clear_view) {
                shown.color = shown.color.add(share.mul(color).min(.one));
                shown.normal = shown.normal.add(normal);
                noted = true;
            }
            if (transmission > 0 and dice.one() < transmission) {
                if (p.front) {
                    // Paths never hit these lights by chance.
                    const b: Bounce = .init(.init(material.*, .zero, 0, roughness, normal, to_eye));
                    sum = sum.add(w.limited(share.mul(w.fromLamps(p, b, dice)), bounces - 1));
                }
                const frame: Frame = .init(normal);
                const eye = frame.in(to_eye);
                const a = roughness * roughness;
                const r = dice.two();
                const h: Vec3 = if (roughness < 0.03) .init(0, 0, 1) else facet(eye, a, r);
                const cos = std.math.clamp(eye.dot(h), 0, 1);
                const ratio = if (p.front) 1 / material.ior else material.ior;
                const mirrored = mirroredByGlass(cos, ratio);
                var l: Vec3 = undefined;
                if (dice.one() < mirrored) {
                    l = h.scale(2 * cos).sub(eye);
                    if (l.z <= 0) return sum;
                    direct = false;
                } else {
                    l = h.scale(ratio * cos - @sqrt(@max(0, 1 - ratio * ratio * (1 - cos * cos)))).sub(eye.scale(ratio));
                    if (l.z >= 0) return sum;
                    // Going in and out again colours light once.
                    share = share.mul(.init(@sqrt(color.x), @sqrt(color.y), @sqrt(color.z)));
                }
                if (roughness >= 0.03) share = share.scale(seen(@abs(l.z), a * a));
                const d = frame.out(l).normalize();
                ray = .{ .origin = p.beside(d), .direction = d };
                density = std.math.inf(f32);
            } else {
                direct = false;
                const b: Bounce = .init(.init(material.*, color, metallic, roughness, normal, to_eye));
                const found = w.fromLamps(p, b, dice).add(w.fromGlowing(p, b, dice)).add(w.fromSky(p, b, dice));
                sum = sum.add(w.limited(share.mul(found), bounces - 1));
                const which = dice.one();
                const d = b.sample(which, dice.two());
                density = b.density(d);
                if (!(density > 0) or !leaves(p, d)) return sum;
                share = share.mul(b.brdf.reflect(d)).scale(1 / (std.math.pi * density));
                ray = .{ .origin = p.beside(d), .direction = d };
            }
            const strongest = share.maxAbs();
            if (!(strongest > 0)) return sum;
            // Ends paths that matter little, and counts the others for more in return.
            if (bounces > 3 and strongest < 1) {
                const keep = @max(0.05, strongest);
                if (dice.one() >= keep) return sum;
                share = share.scale(1 / keep);
            }
        }
    }

    fn limited(w: *const World, c: Vec3, bounces: u32) Vec3 {
        const most = c.maxAbs();
        if (bounces == 0 or most <= w.options.most_light) return c;
        return if (std.math.isFinite(most)) c.scale(w.options.most_light / most) else .zero;
    }

    /// Whether `d` leaves the surface on the side it was hit from.
    fn leaves(p: Point, d: Vec3) bool {
        return (p.face.dot(d) > 0) == p.front;
    }

    fn beyond(w: *const World, d: Vec3, direct: bool) Vec3 {
        if (w.scene.surroundings) |s| if (s.lights or direct) return shading.sky(s, d);
        if (direct) return w.scene.background;
        return (w.scene.ambient_ground orelse w.scene.ambient).lerp(w.scene.ambient, d.y * 0.5 + 0.5);
    }

    /// The light of `Scene.light`, `Scene.point_lights` and `Scene.area_lights` that `b` sends on.
    fn fromLamps(w: *const World, p: Point, b: Bounce, dice: *Dice) Vec3 {
        var sum: Vec3 = .zero;
        if (w.scene.light) |l| {
            const r = onDisk(dice.two());
            const frame: Frame = .init(l.direction.normalize().negate());
            const wide = @tan(@min(1.5, if (l.angle > 0) l.angle else w.options.light_angle));
            const d = frame.out(.init(r[0] * wide, r[1] * wide, 1)).normalize();
            sum = sum.add(w.arriving(p, b, d, std.math.inf(f32), true, l.color));
        }
        const count = w.scene.point_lights.len;
        if (count > 0) {
            const l = w.scene.point_lights[@min(count - 1, @as(usize, @intFromFloat(dice.one() * @as(f32, @floatFromInt(count)))))];
            const r = onDisk(dice.two());
            const offset = l.position.sub(p.surface.position);
            const frame: Frame = .init(offset.normalize());
            const radius = if (l.radius > 0) l.radius else w.options.light_radius;
            const to = offset.add(frame.x.scale(r[0] * radius)).add(frame.y.scale(r[1] * radius));
            const cone = if (l.cone) |c| c.tint(frame.z.negate()) else Vec3.one;
            const strength = shading.falloff(l, offset.length()) * @as(f32, @floatFromInt(count));
            sum = sum.add(w.arriving(p, b, to.normalize(), to.length(), true, l.color.mul(cone).scale(strength)));
        }
        const areas = w.scene.area_lights;
        if (areas.len > 0) {
            const l = areas[@min(areas.len - 1, @as(usize, @intFromFloat(dice.one() * @as(f32, @floatFromInt(areas.len)))))];
            const r = dice.two();
            const c = l.corners();
            const offset = c[0].add(c[1].sub(c[0]).scale(r[0])).add(c[3].sub(c[0]).scale(r[1])).sub(p.surface.position);
            const distance = offset.length();
            const d = offset.normalize();
            const cos = -l.normal().dot(d);
            const share = l.size[0] * l.size[1] * cos * @as(f32, @floatFromInt(areas.len)) / (std.math.pi * @max(1e-6, distance * distance));
            if (cos > 0) sum = sum.add(w.arriving(p, b, d, distance, true, l.color.scale(share)));
        }
        return sum;
    }

    /// The light that fog scatters towards the camera.
    fn scattered(w: *const World, d: Vec3, distance: f32) Vec3 {
        var sum: Vec3 = .zero;
        for (w.lamps.slice()) |i| sum = sum.add(fogs.glow(w.scene.fog.?, w.scene.point_lights[i], w.scene.camera.position, d, distance));
        return sum;
    }

    fn fromGlowing(w: *const World, p: Point, b: Bounce, dice: *Dice) Vec3 {
        if (w.glowing.len == 0) return .zero;
        const g = w.glowing[pick(w.glow_sums, dice.one())];
        const r = dice.two();
        const placed = &w.placed[g.placed];
        // Evenly over the triangle.
        const root = @sqrt(r[0]);
        const where: Ray.TriangleHit = .{ .t = 0, .u = root * (1 - r[1]), .v = root * r[1], .front = true };
        const c = corners(placed.*, g.triangle);
        const at = c[0].add(c[1].sub(c[0]).scale(where.u)).add(c[2].sub(c[0]).scale(where.v));
        const offset = at.sub(p.surface.position);
        const distance = offset.length();
        if (!(distance > 0)) return .zero;
        const d = offset.scale(1 / distance);
        const lamp = pointAt(placed, .{ .triangle = g.triangle, .where = where }, .{ .origin = at, .direction = d });
        const cos = @abs(lamp.face.dot(d));
        if (cos < 1e-6) return .zero;
        const density = placed.glow * distance * distance / cos;
        return w.arriving(p, b, d, distance, false, lamp.emissive().scale(weigh(density, b.density(d)) / (std.math.pi * density)));
    }

    fn fromSky(w: *const World, p: Point, b: Bounce, dice: *Dice) Vec3 {
        const s = w.sky orelse return .zero;
        const d = s.sample(.{ dice.one(), dice.one() }, dice.two());
        const density = s.density(d);
        return w.arriving(p, b, d, std.math.inf(f32), false, shading.sky(s.surroundings, d).scale(weigh(density, b.density(d)) / (std.math.pi * density)));
    }

    /// `strength` as `b` sends it on if it comes from direction `d`, and nothing is in the way.
    fn arriving(w: *const World, p: Point, b: Bounce, d: Vec3, distance: f32, through_glass: bool, strength: Vec3) Vec3 {
        if (!leaves(p, d)) return .zero;
        const c = b.brdf.reflect(d).mul(strength);
        if (!(c.maxAbs() > 0)) return .zero;
        return c.mul(w.clear(.{ .origin = p.beside(d), .direction = d }, distance * (1 - 1e-3), through_glass));
    }

    /// The share of light that nothing blocks up to `limit`. Glass blocks it, unless `through_glass`: then it
    /// lets light through in a straight line, as no path would find the bent one.
    fn clear(w: *const World, ray: Ray, limit: f32, through_glass: bool) Vec3 {
        var blocker: Blocker = .{ .world = w, .ray = ray, .through_glass = through_glass };
        _ = w.top.castRay(ray, limit, &blocker);
        if (blocker.blocked) return .zero;
        var share: Vec3 = .one;
        if (!blocker.look_closer) return share;
        var rest = ray;
        var left = limit;
        for (0..256) |_| {
            const p = w.nearestWithin(rest, left) orelse return share;
            const m = p.placed.material;
            const alpha = shading.alphaAt(m.*, p.surface, p.footprint);
            if (alpha) |a| switch (m.alpha) {
                .add => {},
                .blend => share = share.scale(1 - a),
                else => {
                    if (!(through_glass and m.transmission > 0)) return .zero;
                    const c = p.color();
                    share = share.mul(.init(@sqrt(c.x), @sqrt(c.y), @sqrt(c.z))).scale(m.transmission);
                },
            };
            if (share.maxAbs() < 1e-3) return .zero;
            rest.origin = p.beside(ray.direction);
            left -= p.distance;
        }
        return .zero;
    }

    const Blocker = struct {
        world: *const World,
        ray: Ray,
        through_glass: bool,
        blocked: bool = false,
        look_closer: bool = false,

        pub fn visit(s: *Blocker, item: u32, limit: f32) f32 {
            const p = &s.world.placed[item];
            if (p.tree.hit(s.ray.transform(p.to_mesh), limit) == null) return limit;
            const lets_through = p.material.alpha != .solid or (s.through_glass and p.material.transmission > 0 and p.material.shading == .physical);
            if (lets_through) {
                s.look_closer = true;
                return limit;
            }
            s.blocked = true;
            return 0;
        }
    };

    const Nearest = struct {
        world: *const World,
        ray: Ray,
        item: u32 = 0,
        best: ?picking.MeshHit = null,

        pub fn visit(s: *Nearest, item: u32, limit: f32) f32 {
            const p = &s.world.placed[item];
            const h = p.tree.hit(s.ray.transform(p.to_mesh), limit) orelse return limit;
            s.best = h;
            s.item = item;
            return h.where.t;
        }
    };

    fn nearest(w: *const World, ray: Ray) ?Point {
        return w.nearestWithin(ray, std.math.inf(f32));
    }

    fn nearestWithin(w: *const World, ray: Ray, limit: f32) ?Point {
        var search: Nearest = .{ .world = w, .ray = ray };
        _ = w.top.castRay(ray, limit, &search);
        const best = search.best orelse return null;
        return pointAt(&w.placed[search.item], best, ray);
    }

    fn pointAt(placed: *const Placed, h: picking.MeshHit, ray: Ray) Point {
        const t = placed.instance.mesh.triangles[h.triangle];
        const v = placed.instance.mesh.vertices;
        const a, const b, const c = .{ v[t[0]], v[t[1]], v[t[2]] };
        const weights = [3]f32{ 1 - h.where.u - h.where.v, h.where.u, h.where.v };
        var normal: Vec3 = .zero;
        var uv: [2]f32 = @splat(0);
        var color: [4]f32 = @splat(0);
        for ([_]scene_mod.Vertex{ a, b, c }, weights) |one, weight| {
            normal = normal.add(one.normal.scale(weight));
            for (&uv, one.uv) |*o, x| o.* += x * weight;
            for (&color, one.color) |*o, x| o.* += @as(f32, @floatFromInt(x)) / 255 * weight;
        }
        const p = corners(placed.*, h.triangle);
        const outward = p[1].sub(p[0]).cross(p[2].sub(p[0])).normalize();
        const face = if (placed.normals.mirrored) outward.negate() else outward;
        const along = if (placed.material.normal_texture != null) shading.alongUv(p, .{ a.uv, b.uv, c.uv }) else [2]Vec3{ .zero, .zero };
        return .{
            .placed = placed,
            .surface = .{ .position = p[0].add(p[1].sub(p[0]).scale(h.where.u)).add(p[2].sub(p[0]).scale(h.where.v)), .normal = placed.normals.apply(normal), .uv = uv, .color = .init(color[0], color[1], color[2], color[3]) },
            // No size, for the sharpest texture. Many paths smooth it.
            .footprint = .{ .ddx = @splat(0), .ddy = @splat(0), .along_u = along[0], .along_v = along[1] },
            .face = face,
            .front = face.dot(ray.direction) < 0,
            .distance = h.where.t,
        };
    }
};

const testing = std.testing;
const meshes = scene_mod.meshes;
const Instance = scene_mod.Instance;

/// The average light of a small picture.
fn average(scene: Scene, options: Options) !Vec3 {
    var colors: [64]Vec3 = undefined;
    var o = options;
    o.threads = 4;
    try light(testing.allocator, 8, 8, scene, o, &colors);
    var sum: Vec3 = .zero;
    for (colors) |c| sum = sum.add(c);
    return sum.scale(1.0 / 64.0);
}

fn expectClose(expected: Vec3, found: Vec3, tolerance: f32) !void {
    if (expected.distance(found) <= tolerance) return;
    std.debug.print("expected {any}, found {any}\n", .{ expected, found });
    return error.TestExpectedEqual;
}

/// Looks straight down at a small part of a floor.
const down: scene_mod.Camera = .{ .position = .init(0, 0.5, 0), .up = .init(0, 0, 1), .fov_y = 0.02, .near = 0.01 };
const floor: Instance = .{ .mesh = &meshes.plane, .transform = .{ .scale = .splat(10) } };

test "a white thing in even light cannot be told from it, whatever it is made of" {
    const gpa = testing.allocator;
    const ball = try @import("shapes.zig").sphere(gpa, .{ .segments = 64, .rings = 32 });
    defer ball.deinit(gpa);
    const camera: scene_mod.Camera = .{ .position = .init(0, 0, 3), .fov_y = 0.2 };
    for ([_]Material{
        .{},
        .{ .shading = .physical, .metallic = 1, .roughness = 0 },
        .{ .shading = .physical, .transmission = 1, .roughness = 0 },
        .{ .alpha = .blend, .opacity = 0.3 },
        .{ .alpha = .{ .cutout = 0.5 }, .opacity = 0.3 },
    }) |m| {
        const found = try average(.{ .camera = camera, .background = .one, .instances = &.{.{ .mesh = &ball, .material = &m }} }, .{ .samples = 64, .bounces = 64 });
        try expectClose(.one, found, 0.02);
    }
    // Rough things lose the light that would bounce between microfacets, but never add any.
    for ([_]f32{ 0, 1 }) |transmission| for ([_]f32{ 0.2, 0.5, 1 }) |roughness| {
        const m: Material = .{ .shading = .physical, .metallic = 1 - transmission, .transmission = transmission, .roughness = roughness };
        const found = try average(.{ .camera = camera, .background = .one, .instances = &.{.{ .mesh = &ball, .material = &m }} }, .{ .samples = 64 });
        if (!(found.x < 1.01 and found.x > 0.3)) {
            std.debug.print("{any}: {d}\n", .{ m, found.x });
            return error.TestUnexpectedResult;
        }
    };
}

test "lamps shine as in the other renderers" {
    const gpa = testing.allocator;
    for ([_]Material{ .{}, .{ .shading = .physical, .roughness = 0.4 }, .{ .shading = .physical, .roughness = 0.6, .metallic = 0.7 } }) |m| {
        var tilted = floor;
        tilted.transform.rotation = .fromAxisAngle(.init(1, 0, 0), 0.4);
        tilted.material = &m;
        tilted.color = .init(0.5, 0.4, 0.3);
        const scene: Scene = .{
            .camera = .{ .position = .init(0, 2, 0.4), .fov_y = 0.4 },
            .light = .{ .direction = .init(-1, -2, -1), .color = .init(0.5, 0.4, 0.3) },
            .point_lights = &.{ .{ .position = .init(1, 2, 0), .color = .init(1, 1, 0.5) }, .{ .position = .init(0, 2, -1), .cone = .{ .direction = .init(0, -1, 0.4) } } },
            .area_lights = &.{.{ .position = .init(-1, 1.5, 0.5), .rotation = .lookRotation(.init(-1, 1.5, 0.5), .init(0, 1, 0)), .size = .{ 1, 0.6 }, .color = if (m.shading == .matt) .splat(3) else .zero }},
            .ambient = .zero,
            .instances = &.{tilted},
        };
        var drawn: Framebuffer = try .init(gpa, 16, 16);
        defer drawn.deinit(gpa);
        try raster.render(gpa, &drawn, scene);
        var traced: Framebuffer = try .init(gpa, 16, 16);
        defer traced.deinit(gpa);
        try render(gpa, &traced, scene, .{ .samples = 256, .light_angle = 0, .threads = 4 });
        for (drawn.pixels, traced.pixels) |a, b| for (a, b) |x, y| try testing.expect(@max(x, y) - @min(x, y) <= 4);
    }
}

test "a glowing ball lights a floor as much as theory says, for every way of finding it" {
    const gpa = testing.allocator;
    const ball = try @import("shapes.zig").sphere(gpa, .{ .radius = 1, .segments = 96, .rings = 48 });
    defer ball.deinit(gpa);
    const lamp: Material = .{ .emissive = .init(10, 5, 0) };
    const small: Instance = .{ .mesh = &ball, .material = &lamp, .color = .zero, .transform = .{ .translation = .init(0, 2, 0), .scale = .splat(0.4) } };
    // The share of the sky that it covers, weighted by height.
    const expected = lamp.emissive.scale(0.04);
    try expectClose(expected, try average(.{ .camera = down, .ambient = .zero, .instances = &.{ floor, small } }, .{ .samples = 256 }), 0.006);
    // Mirrored by smooth metal, where only chance hits count.
    const mirror: Material = .{ .shading = .physical, .metallic = 1, .roughness = 0 };
    var steel = floor;
    steel.material = &mirror;
    const side: scene_mod.Camera = .{ .position = .init(0, 1, 0.8), .target = .init(0, 0, 0.8 * 2.0 / 3.0), .fov_y = 0.02 };
    try expectClose(.init(10, 5, 0), try average(.{ .camera = side, .ambient = .zero, .instances = &.{ steel, small } }, .{ .samples = 64 }), 0.5);
    // Nothing gets through a lid, but half through a half clear one.
    var lid = floor;
    lid.transform.translation = .init(0, 1, 0);
    try expectClose(.zero, try average(.{ .camera = down, .ambient = .zero, .instances = &.{ floor, small, lid } }, .{ .samples = 64 }), 1e-6);
    lid.material = &.{ .alpha = .blend, .opacity = 0.5 };
    lid.color = .zero;
    try expectClose(expected.scale(0.5), try average(.{ .camera = down, .ambient = .zero, .instances = &.{ floor, small, lid } }, .{ .samples = 1024 }), 0.01);
}

test "a panorama lights a floor by the sum of its pixels" {
    const gpa = testing.allocator;
    var colors: [32 * 16]Vec3 = @splat(.init(0.2, 0.3, 0.4));
    // A small sun.
    colors[4 * 32 + 9] = .init(300, 200, 100);
    var sky: Environment = try .init(gpa, 32, 16, &colors);
    defer sky.deinit(gpa);
    const surroundings: scene_mod.Surroundings = .{ .map = &sky, .rotation = 1, .intensity = 2 };
    var expected: Vec3 = .zero;
    const steps = 256;
    for (0..steps) |j| for (0..2 * steps) |i| {
        const v = (@as(f32, @floatFromInt(j)) + 0.5) / (2 * steps);
        const d = Environment.uvToDirection(.{ (@as(f32, @floatFromInt(i)) + 0.5) / (2 * steps), v });
        expected = expected.add(shading.sky(surroundings, d).scale(d.y * @sin(v * std.math.pi)));
    };
    expected = expected.scale(std.math.pi / @as(f32, 2 * steps * steps));
    const found = try average(.{ .camera = down, .surroundings = surroundings, .instances = &.{floor} }, .{ .samples = 1024 });
    try expectClose(expected, found, 0.03 * expected.length());
}

test "colours spread to what is near, and glass casts light" {
    const gpa = testing.allocator;
    // A red wall next to the floor.
    const wall: Instance = .{ .mesh = &meshes.cube, .color = .init(1, 0, 0), .transform = .{ .translation = .init(1, 0, 0), .scale = .init(1, 4, 8) } };
    const lamp: scene_mod.PointLight = .{ .position = .init(-2, 2, 0) };
    const tinted = try average(.{ .camera = down, .ambient = .zero, .point_lights = &.{lamp}, .instances = &.{ floor, wall } }, .{ .samples = 256 });
    const plain = try average(.{ .camera = down, .ambient = .zero, .point_lights = &.{lamp}, .instances = &.{floor} }, .{ .samples = 256 });
    try testing.expect(tinted.x > plain.x * 1.1);
    try testing.expectApproxEqAbs(plain.y, tinted.y, 1e-3);

    // A ball of glass gathers the light of a lamp above it.
    const ball = try @import("shapes.zig").sphere(gpa, .{ .segments = 96, .rings = 48 });
    defer ball.deinit(gpa);
    const glowing: Instance = .{ .mesh = &ball, .material = &.{ .emissive = .splat(20) }, .transform = .{ .translation = .init(0, 6, 0) } };
    const glass: Instance = .{ .mesh = &ball, .material = &.{ .shading = .physical, .transmission = 1, .roughness = 0 }, .transform = .{ .translation = .init(0, 0.8, 0) } };
    const under: scene_mod.Camera = .{ .position = .init(0, 0.15, 0), .up = .init(0, 0, 1), .fov_y = 0.02, .near = 0.01 };
    const with = try average(.{ .camera = under, .ambient = .zero, .instances = &.{ floor, glowing, glass } }, .{ .samples = 1024, .most_light = 1000 });
    const without = try average(.{ .camera = under, .ambient = .zero, .instances = &.{ floor, glowing } }, .{ .samples = 256 });
    try testing.expect(with.x > 3 * without.x);
}

test "probes show other renderers the light that bounces" {
    const gpa = testing.allocator;
    // A floor next to a red wall, both lit from above by the sun, seen away from it.
    const instances = [_]scene_mod.Instance{
        .{ .mesh = &scene_mod.meshes.plane, .color = .splat(0.6), .transform = .{ .scale = .splat(8) } },
        .{ .mesh = &scene_mod.meshes.cube, .color = .init(0.8, 0.1, 0.1), .transform = .{ .translation = .init(-2.5, 2, 0), .scale = .init(1, 4, 8) } },
    };
    var scene: Scene = .{
        .camera = .{ .position = .init(1, 4, 5), .target = .init(-0.5, 0.5, 0) },
        .light = .{ .direction = .init(-1, -1, 0), .color = .splat(0.5) },
        .ambient = .splat(0.1),
        .instances = &instances,
    };
    const baked = try probes(gpa, scene, .{ .min = .init(-3.5, 0.25, -3.5), .max = .init(3.5, 4.25, 3.5) }, .{ 8, 5, 8 }, .{ .samples = 256, .threads = 4 });
    defer baked.deinit(gpa);
    // The wall covers the second column, at x = -2.5.
    try testing.expectEqual(0, baked.probes[1][0].w);
    try testing.expectEqual(1, baked.probes[3][0].w);

    var expected: [2]Framebuffer = undefined;
    for (&expected) |*fb| fb.* = try .init(gpa, 32, 32);
    defer for (&expected) |*fb| fb.deinit(gpa);
    try render(gpa, &expected[0], scene, .{ .samples = 128, .threads = 4 });
    var off: [2]f32 = @splat(0);
    for (&off, [_]?*const Probes{ null, &baked }) |*o, p| {
        scene.probes = p;
        try raster.render(gpa, &expected[1], scene);
        for (expected[0].pixels, expected[1].pixels) |a, b| o.* += Framebuffer.decode(a).distance(Framebuffer.decode(b)) / (32 * 32);
    }
    try testing.expect(off[1] < 0.4 * off[0]);
    try testing.expectError(error.InvalidProbes, probes(gpa, scene, .{ .min = .zero, .max = .one }, .{ 0, 1, 1 }, .{}));
}

test "denoising brings a picture closer to one with many samples" {
    const gpa = testing.allocator;
    const scene: Scene = .{ .camera = .{ .position = .init(1, 1.2, 2) }, .ambient = .splat(0.1), .instances = &.{
        floor,
        .{ .mesh = &meshes.cube, .color = .init(0.8, 0.3, 0.1) },
        .{ .mesh = &meshes.cube, .material = &.{ .emissive = .splat(8) }, .transform = .{ .translation = .init(-2, 2, 1) } },
    } };
    const size = 32;
    var good: [size * size]Vec3 = undefined;
    try light(gpa, size, size, scene, .{ .samples = 512, .bounces = 2, .threads = 4 }, &good);
    var errors: [2]f32 = undefined;
    for (&errors, [_]bool{ false, true }) |*e, clean| {
        var colors: [size * size]Vec3 = undefined;
        try light(gpa, size, size, scene, .{ .samples = 8, .bounces = 2, .denoise = clean, .threads = 4 }, &colors);
        e.* = 0;
        for (colors, good) |c, g| e.* += c.min(.one).distance(g.min(.one));
    }
    try testing.expect(errors[1] < errors[0] * 0.65);
}

test "threads do not change the picture, and mistakes are told" {
    const gpa = testing.allocator;
    const scene: Scene = .{ .camera = .{ .position = .init(2, 2, 3) }, .instances = &.{ .{ .mesh = &meshes.cube }, floor }, .finish = .{} };
    var pictures: [2]Framebuffer = undefined;
    for (&pictures, [_]usize{ 1, 5 }) |*p, threads| {
        p.* = try .init(gpa, 20, 15);
        try render(gpa, p, scene, .{ .samples = 4, .threads = threads, .lens_radius = 0.1 });
    }
    defer for (&pictures) |*p| p.deinit(gpa);
    try testing.expectEqualSlices(Framebuffer.Pixel, pictures[0].pixels, pictures[1].pixels);
    var wrong = scene;
    wrong.camera.fov_y = 0;
    try testing.expectError(error.InvalidCamera, render(gpa, &pictures[0], wrong, .{}));
    // An empty scene is only its background.
    try render(gpa, &pictures[0], .{ .camera = scene.camera, .background = .one }, .{ .samples = 1 });
    try testing.expectEqual([4]u8{ 255, 255, 255, 255 }, pictures[0].pixel(3, 3));
}

fn renderSmall(gpa: Allocator) !void {
    var fb: Framebuffer = try .init(gpa, 2, 2);
    defer fb.deinit(gpa);
    try render(gpa, &fb, .{ .camera = down, .instances = &.{ floor, .{ .mesh = &meshes.cube, .material = &.{ .emissive = .one } } } }, .{ .samples = 1 });
}

test "running out of memory is told" {
    try testing.checkAllAllocationFailures(testing.allocator, renderSmall, .{});
}
