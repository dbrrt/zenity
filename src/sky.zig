//! The sky by day and at dusk, worked out from how air scatters sunlight. Gives surroundings and the light
//! of the sun to go with them:
//!
//!     const o: sky.Options = .{ .to_sun = sky.sunDirection(17.5, 200, 47) };
//!     const map = try sky.environment(gpa, o);
//!     scene.surroundings = .{ .map = &map };
//!     scene.light = sky.sunlight(o);
//!
//! After Nishita and others, "Display of The Earth Taking into Account Atmospheric Scattering". Light that is
//! scattered more than once is left out, so nights are black and dusk is a little too dark.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Vec3 = @import("math.zig").Vec3;
const Environment = @import("Environment.zig");
const DirectionalLight = @import("scene.zig").DirectionalLight;

pub const Options = struct {
    /// Towards the sun. It may be below the horizon.
    to_sun: Vec3 = .init(0.5, 0.7, -0.5),
    /// How bright the sun is above the air, as the colour of a white surface that faces it.
    strength: f32 = 4,
    /// Dust and mist: 0 for none, 1 for a clear day, 10 for a hazy one.
    haze: f32 = 1,
    /// The colour of the ground, which fills the lower half.
    ground: Vec3 = .init(0.2, 0.19, 0.17),
    /// The width of the panorama in pixels. It is half as high.
    size: u32 = 256,
};

/// Where the sun is, with -Z to the north and X to the east. The hour is solar time from 0 to 24, `day` counts
/// from the start of the year, and the latitude is in degrees, negative in the south.
pub fn sunDirection(hour: f32, day: f32, latitude: f32) Vec3 {
    const turn = (hour - 12) / 24 * std.math.tau;
    const tilt = std.math.degreesToRadians(23.44) * @sin(std.math.tau * (284 + day) / 365);
    const place = std.math.degreesToRadians(latitude);
    const up = @sin(place) * @sin(tilt) + @cos(place) * @cos(tilt) * @cos(turn);
    const north = @cos(place) * @sin(tilt) - @sin(place) * @cos(tilt) * @cos(turn);
    return Vec3.init(-@cos(tilt) * @sin(turn), up, -north).normalize();
}

/// The light of the sun that gets through the air.
pub fn sunlight(o: Options) DirectionalLight {
    const d = o.to_sun.normalize();
    return .{ .direction = d.negate(), .color = if (reach(viewer, d)) |depth| through(depth, o.haze).scale(o.strength) else .zero };
}

/// The sky without the disc of the sun itself. The caller owns the result.
pub fn environment(gpa: Allocator, o: Options) Environment.Error!Environment {
    if (o.size < 2 or o.size > Environment.max_size) return error.InvalidEnvironment;
    if (!(o.to_sun.isFinite() and o.to_sun.maxAbs() > 0 and o.haze >= 0 and o.strength >= 0)) return error.InvalidEnvironment;
    const w = o.size;
    const h = w / 2;
    const colors = try gpa.alloc(Vec3, @as(usize, w) * h);
    defer gpa.free(colors);
    const to_sun = o.to_sun.normalize();
    var above: Vec3 = .zero;
    var weights: f32 = 0;
    for (0..(h + 1) / 2) |y| for (0..w) |x| {
        const d = Environment.uvToDirection(.{ (@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(w)), (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(h)) });
        const c = look(d, to_sun, o);
        colors[y * w + x] = c;
        const flat = @sqrt(@max(0, 1 - d.y * d.y));
        above = above.add(c.scale(@max(0, d.y) * flat));
        weights += @max(0, d.y) * flat;
    };
    const on_ground = above.scale(1 / weights).add(sunlight(o).color.scale(@max(0, to_sun.y)));
    @memset(colors[(h + 1) / 2 * w ..], o.ground.mul(on_ground));
    return .init(gpa, w, h, colors);
}

// In kilometres, from the middle of the earth.
const earth = 6360;
const top = 6460;
const viewer: Vec3 = .init(0, earth + 0.2, 0);
/// The share scattered in each kilometre at sea level, by air and by haze.
const by_air: Vec3 = .init(5.8e-3, 13.6e-3, 33.1e-3);
const by_haze = 4e-3;
const by_ozone: Vec3 = .init(0.65e-3, 1.88e-3, 0.085e-3);

/// How much air, haze and ozone is in one place, or along a way.
fn density(p: Vec3) Vec3 {
    const height = @max(0, p.length() - earth);
    return .init(@exp(-height / 8), @exp(-height / 1.2), @max(0, 1 - @abs(height - 25) / 15));
}

fn through(depth: Vec3, haze: f32) Vec3 {
    const loss = by_air.scale(depth.x).add(.splat(by_haze * 1.1 * haze * depth.y)).add(by_ozone.scale(depth.z));
    return .init(@exp(-loss.x), @exp(-loss.y), @exp(-loss.z));
}

/// The distance from `p`, inside the sphere, to its surface.
fn toSphere(p: Vec3, d: Vec3, radius: f32) f32 {
    const b = p.dot(d);
    // Written so that little is lost to rounding.
    const height = p.length();
    return -b + @sqrt(@max(0, b * b + (radius - height) * (radius + height)));
}

/// What is on the way from `p` out of the air. Null if the earth is in between.
fn reach(p: Vec3, d: Vec3) ?Vec3 {
    const b = p.dot(d);
    const height = p.length();
    if (b < 0 and b * b > (height - earth) * (height + earth)) return null;
    const steps = 12;
    const length = toSphere(p, d, top);
    var sum: Vec3 = .zero;
    var from: f32 = 0;
    for (0..steps) |i| {
        // Shorter steps near the start, where the air is thickest.
        const share = @as(f32, @floatFromInt(i + 1)) / steps;
        const to = length * share * share;
        sum = sum.add(density(p.add(d.scale((from + to) / 2))).scale(to - from));
        from = to;
    }
    return sum;
}

fn look(d: Vec3, to_sun: Vec3, o: Options) Vec3 {
    const cos = d.dot(to_sun);
    const air_phase = 3.0 / (16.0 * std.math.pi) * (1 + cos * cos);
    const g = 0.76;
    const haze_phase = (1 - g * g) / (4 * std.math.pi * std.math.pow(f32, 1 + g * g - 2 * g * cos, 1.5));
    const steps = 24;
    const length = toSphere(viewer, d, top);
    var depth: Vec3 = .zero;
    var sum: Vec3 = .zero;
    var from: f32 = 0;
    for (0..steps) |i| {
        const share = @as(f32, @floatFromInt(i + 1)) / steps;
        const to = length * share * share;
        const p = viewer.add(d.scale((from + to) / 2));
        const here = density(p).scale(to - from);
        depth = depth.add(here.scale(0.5));
        if (reach(p, to_sun)) |sun| {
            const scattered = by_air.scale(here.x * air_phase).add(.splat(by_haze * o.haze * here.y * haze_phase));
            sum = sum.add(scattered.mul(through(depth.add(sun), o.haze)));
        }
        depth = depth.add(here.scale(0.5));
        from = to;
    }
    // A white surface of colour 1 receives pi times as much light as it sends in each direction.
    return sum.scale(o.strength * std.math.pi);
}

const testing = std.testing;

test "the sun rises in the east, and stands highest at noon" {
    // On the equator at the start of spring it passes straight above.
    try testing.expect(sunDirection(12, 81, 0).distance(.init(0, 1, 0)) < 0.01);
    try testing.expect(sunDirection(6, 81, 0).distance(.init(1, 0, 0)) < 0.01);
    // In Switzerland it is in the south at noon, higher in summer, and gone at midnight.
    const summer = sunDirection(12, 172, 47);
    const winter = sunDirection(12, 355, 47);
    try testing.expect(summer.z > 0 and winter.z > 0 and @abs(summer.x) < 1e-6);
    try testing.expectApproxEqAbs(std.math.degreesToRadians(90 - 47 + 23.44), std.math.asin(summer.y), 0.01);
    try testing.expectApproxEqAbs(std.math.degreesToRadians(90 - 47 - 23.44), std.math.asin(winter.y), 0.01);
    try testing.expect(sunDirection(0, 172, 47).y < 0);
    // And in the north from Australia.
    try testing.expect(sunDirection(12, 355, -34).z < 0);
}

test "the sky is blue by day, red at dusk and black at night" {
    const gpa = testing.allocator;
    const up: Vec3 = .init(0, 1, 0);
    const noon: Options = .{ .to_sun = .init(0.3, 1, 0), .size = 64 };
    var day = try environment(gpa, noon);
    defer day.deinit(gpa);
    const zenith = day.sample(up, 0);
    try testing.expect(zenith.z > 2 * zenith.x and zenith.z > 0.1 and zenith.z < 4);
    // Paler and brighter near the horizon.
    const low = day.sample(Vec3.init(0, 0.08, 1).normalize(), 0);
    try testing.expect(low.x / low.z > 1.5 * zenith.x / zenith.z and low.y > zenith.y);
    const sun = sunlight(noon).color;
    try testing.expect(sun.x > 3 and sun.x < 4 and sun.x > sun.z);
    // Real skies give a level surface a tenth to a fifth of what a high sun does.
    const share = day.irradiance(up).y / (sun.y * noon.to_sun.normalize().y);
    try testing.expect(share > 0.05 and share < 0.25);

    const dusk: Options = .{ .to_sun = .init(1, 0.02, 0), .size = 64 };
    var evening = try environment(gpa, dusk);
    defer evening.deinit(gpa);
    const glow = evening.sample(Vec3.init(1, 0.06, 0).normalize(), 0);
    try testing.expect(glow.x > 1.5 * glow.z);
    const red = sunlight(dusk).color;
    try testing.expect(red.x > 4 * red.z and red.x < 0.8 * sun.x);

    const night: Options = .{ .to_sun = .init(0, -1, 0), .size = 16 };
    var dark = try environment(gpa, night);
    defer dark.deinit(gpa);
    try testing.expectEqual(Vec3.zero, dark.sample(up, 0));
    try testing.expectEqual(Vec3.zero, sunlight(night).color);
    try testing.expectError(error.InvalidEnvironment, environment(gpa, .{ .to_sun = .zero }));
}
