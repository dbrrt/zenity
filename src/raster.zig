//! CPU renderer: validation, clipping, rasterisation and shading.

const std = @import("std");
const math = @import("math.zig");
const Vec3 = math.Vec3;
const Vec4 = math.Vec4;
const Mat4 = math.Mat4;
const Frustum = @import("geometry.zig").Frustum;
const scene_mod = @import("scene.zig");
const Scene = scene_mod.Scene;
const Instance = scene_mod.Instance;
const Framebuffer = @import("Framebuffer.zig");

pub const RenderError = error{
    InvalidCamera,
    InvalidLight,
    /// A colour is negative or not finite.
    InvalidColor,
    /// A transform is not finite, or its rotation is zero.
    InvalidTransform,
    /// A triangle refers to a missing vertex, or a vertex is not finite.
    InvalidMesh,
    /// A vertex is too far away to compute with.
    OutOfRange,
};

/// Renders `scene` into `fb`, replacing its contents. Allocates nothing.
/// On error `fb` is unchanged.
pub fn render(fb: *Framebuffer, scene: Scene) RenderError!void {
    const aspect = @as(f32, @floatFromInt(fb.width)) / @as(f32, @floatFromInt(fb.height));
    const view_proj = try scene.camera.viewProjection(aspect);
    try validate(scene, view_proj);

    fb.clear(scene.background);
    const frustum: Frustum = .fromViewProjection(view_proj);
    for (scene.instances) |instance| {
        if (frustum.overlapsSphere(instance.transform.applySphere(instance.mesh.bounds())))
            drawInstance(fb, scene, view_proj, instance);
    }
}

/// Far beyond any useful scene, yet small enough that clipping cannot overflow.
const max_clip_coordinate = 1e18;

fn validate(scene: Scene, view_proj: Mat4) RenderError!void {
    try scene.validateLighting();
    for (scene.instances) |instance| {
        try instance.validate();
        const model = instance.transform.matrix();
        if (!model.isFinite()) return error.InvalidTransform;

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

/// Transforms normals. Built from cofactors rather than an inverse, so flattened objects work.
const NormalMatrix = struct {
    cols: [3]Vec3,
    /// The transform turns the object inside out, which reverses its winding.
    mirrored: bool,

    fn init(model: Mat4) NormalMatrix {
        // One common factor keeps the products in range without changing any direction.
        const raw = [3]Vec3{ model.cols[0].xyz(), model.cols[1].xyz(), model.cols[2].xyz() };
        const largest = @max(raw[0].maxAbs(), raw[1].maxAbs(), raw[2].maxAbs());
        if (largest == 0) return .{ .cols = @splat(.zero), .mirrored = false };
        var axes: [3]Vec3 = undefined;
        for (&axes, raw) |*axis, r| axis.* = .init(r.x / largest, r.y / largest, r.z / largest);
        const x = axes[1].cross(axes[2]);
        const y = axes[2].cross(axes[0]);
        const z = axes[0].cross(axes[1]);
        const mirrored = axes[0].normalize().dot(axes[1].normalize().cross(axes[2].normalize())) < 0;
        const sign: f32 = if (mirrored) -1 else 1;
        return .{ .cols = .{ x.scale(sign), y.scale(sign), z.scale(sign) }, .mirrored = mirrored };
    }

    fn apply(m: NormalMatrix, n: Vec3) Vec3 {
        return m.cols[0].scale(n.x).add(m.cols[1].scale(n.y)).add(m.cols[2].scale(n.z)).normalize();
    }
};

const Shader = struct {
    ambient: Vec3,
    /// Points towards the light.
    to_light: Vec3,
    light: Vec3,

    fn init(scene: Scene, color: Vec3) Shader {
        const light = scene.light orelse
            return .{ .ambient = scene.ambient.mul(color), .to_light = .zero, .light = .zero };
        return .{
            .ambient = scene.ambient.mul(color),
            .to_light = light.direction.normalize().scale(-1),
            .light = light.color.mul(color),
        };
    }

    fn shade(s: Shader, normal: Vec3) Vec3 {
        const amount = @max(0, normal.normalize().dot(s.to_light));
        return s.ambient.add(s.light.scale(amount));
    }
};

const ClipVertex = struct {
    position: Vec4,
    normal: Vec3,

    fn lerp(a: ClipVertex, b: ClipVertex, t: f32) ClipVertex {
        return .{
            .position = a.position.lerp(b.position, t),
            .normal = a.normal.scale(1 - t).add(b.normal.scale(t)),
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

fn drawInstance(fb: *Framebuffer, scene: Scene, view_proj: Mat4, instance: Instance) void {
    const model = instance.transform.matrix();
    const mvp = view_proj.mul(model);
    const normals: NormalMatrix = .init(model);
    const shader: Shader = .init(scene, instance.color);

    for (instance.mesh.triangles) |triangle| {
        var corners: [3]ClipVertex = undefined;
        for (&corners, triangle) |*corner, i| {
            const v = instance.mesh.vertices[i];
            corner.* = .{
                .position = mvp.mulVec(toPoint(v.position)),
                .normal = normals.apply(v.normal),
            };
        }
        if (normals.mirrored) std.mem.swap(ClipVertex, &corners[1], &corners[2]);

        var buffer: [max_polygon]ClipVertex = undefined;
        const polygon = clip(corners, &buffer);
        if (polygon.len < 3) continue;
        for (1..polygon.len - 1) |i| {
            fillTriangle(fb, shader, .{ polygon[0], polygon[i], polygon[i + 1] });
        }
    }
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

fn fillTriangle(fb: *Framebuffer, shader: Shader, corners: [3]ClipVertex) void {
    // Counter-clockwise in Y-up space is anticlockwise on screen; swap to make edges positive.
    const v = [3]ClipVertex{ corners[0], corners[2], corners[1] };
    var p: [3]Point = undefined;
    for (&p, v) |*point, corner| point.* = .fromClip(corner.position, fb.width, fb.height);

    const area = (p[1].x - p[0].x) * (p[2].y - p[0].y) - (p[1].y - p[0].y) * (p[2].x - p[0].x);
    if (area <= 0) return; // Back-facing or degenerate.

    const x0: usize = @intCast(@max(0, @divFloor(@min(p[0].x, p[1].x, p[2].x), subpixels)));
    const y0: usize = @intCast(@max(0, @divFloor(@min(p[0].y, p[1].y, p[2].y), subpixels)));
    const x1: usize = @intCast(std.math.clamp(@divFloor(@max(p[0].x, p[1].x, p[2].x), subpixels) + 1, 0, fb.width));
    const y1: usize = @intCast(std.math.clamp(@divFloor(@max(p[0].y, p[1].y, p[2].y), subpixels) + 1, 0, fb.height));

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
    // Weighting by 1/w makes interpolation perspective-correct. The remaining common factor
    // does not matter because the shader normalises.
    var n: [3]Vec3 = undefined;
    for (&z, &n, v) |*zi, *ni, corner| {
        zi.* = corner.position.z / corner.position.w;
        ni.* = corner.normal.scale(1 / corner.position.w);
    }

    var y = y0;
    while (y < y1) : (y += 1) {
        var e = [3]i64{ edges[0].row, edges[1].row, edges[2].row };
        var x = x0;
        while (x < x1) : (x += 1) {
            if (edges[0].covers(e[0]) and edges[1].covers(e[1]) and edges[2].covers(e[2])) {
                const a = @as(f64, @floatFromInt(e[0])) * inv_area;
                const b = @as(f64, @floatFromInt(e[1])) * inv_area;
                const c = @as(f64, @floatFromInt(e[2])) * inv_area;
                const depth: f32 = @floatCast(a * z[0] + b * z[1] + c * z[2]);
                const i = y * fb.width + x;
                if (depth < fb.depth[i]) {
                    fb.depth[i] = depth;
                    const normal = n[0].scale(@floatCast(a))
                        .add(n[1].scale(@floatCast(b)))
                        .add(n[2].scale(@floatCast(c)));
                    fb.pixels[i] = Framebuffer.encode(shader.shade(normal));
                }
            }
            for (&e, edges) |*value, edge| value.* -= edge.dy * subpixels;
        }
        for (&edges) |*edge| edge.row += edge.dx * subpixels;
    }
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

/// The unit square in the XY plane, facing +Z.
const square: Mesh = .{
    .vertices = &.{
        .{ .position = .init(-0.5, -0.5, 0), .normal = .init(0, 0, 1) },
        .{ .position = .init(0.5, -0.5, 0), .normal = .init(0, 0, 1) },
        .{ .position = .init(0.5, 0.5, 0), .normal = .init(0, 0, 1) },
        .{ .position = .init(-0.5, 0.5, 0), .normal = .init(0, 0, 1) },
    },
    .triangles = &.{ .{ 0, 1, 2 }, .{ 0, 2, 3 } },
};

fn renderTest(size: u32, scene: Scene) !Framebuffer {
    var fb: Framebuffer = try .init(testing.allocator, size, size);
    errdefer fb.deinit(testing.allocator);
    try render(&fb, scene);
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

    var cases: [14]struct { Scene, RenderError } = @splat(.{ ok, error.InvalidCamera });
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

    var fb: Framebuffer = try .init(testing.allocator, 4, 4);
    defer fb.deinit(testing.allocator);
    fb.clear(blue);
    for (cases) |case| {
        try testing.expectError(case[1], render(&fb, case[0]));
        for (fb.pixels) |p| try testing.expectEqual(Framebuffer.encode(blue), p);
    }
}
