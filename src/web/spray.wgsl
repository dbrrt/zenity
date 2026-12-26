// Works out where the particles of a Spray are. Matches Spray.zig.

struct Spray {
    position: vec3f,
    radius: f32,
    velocity: vec3f,
    spread: f32,
    pull: vec3f,
    drag: f32,
    color_from: vec3f,
    opacity_from: f32,
    color_to: vec3f,
    opacity_to: f32,
    right: vec3f,
    spin: f32,
    up: vec3f,
    time: f32,
    normal: vec3f,
    count: u32,
    life: vec2f,
    size: vec2f,
    seed: u32,
}

@group(0) @binding(0) var<uniform> spray: Spray;
@group(0) @binding(1) var<storage, read_write> out: array<u32>;

fn mix_bits(v: u32) -> u32 {
    let state = v * 747796405u + 2891336453u;
    let word = ((state >> ((state >> 28u) + 4u)) ^ state) * 277803737u;
    return (word >> 22u) ^ word;
}

struct Chance {
    state: u32,
}

fn chance(c: ptr<function, Chance>) -> f32 {
    (*c).state = mix_bits((*c).state);
    return f32((*c).state >> 8u) / 16777216.0;
}

fn in_ball(c: ptr<function, Chance>) -> vec3f {
    let z = chance(c) * 2.0 - 1.0;
    let angle = chance(c) * 6.283185307;
    let size = pow(chance(c), 1.0 / 3.0);
    let flat_size = sqrt(max(0.0, 1.0 - z * z));
    return vec3f(flat_size * cos(angle), flat_size * sin(angle), z) * size;
}

@compute @workgroup_size(64)
fn update(@builtin(global_invocation_id) id: vec3u) {
    let i = id.x;
    if (i >= spray.count) {
        return;
    }
    var steady = Chance(mix_bits(i ^ mix_bits(spray.seed)));
    let life = max(1e-3, mix(spray.life.x, spray.life.y, chance(&steady)));
    let turns = spray.time / life - chance(&steady);
    let alive = turns >= 0.0;
    let share = fract(max(turns, 0.0));
    let age = share * life;
    // Every life is different.
    var c = Chance(steady.state ^ mix_bits(u32(max(floor(turns), 0.0))));

    let start = spray.position + in_ball(&c) * spray.radius;
    let velocity = spray.velocity + in_ball(&c) * spray.spread;
    let angle = chance(&c) * 6.283185307 * sign(abs(spray.spin)) + (chance(&c) * 2.0 - 1.0) * spray.spin * age;
    var way = velocity * age + spray.pull * (age * age / 2.0);
    if (spray.drag > 1e-3) {
        let last = spray.pull / spray.drag;
        way = last * age + (velocity - last) * ((1.0 - exp(-spray.drag * age)) / spray.drag);
    }
    let place = start + way;

    let half = select(0.0, max(0.0, mix(spray.size.x, spray.size.y, share)) / 2.0, alive);
    let x = spray.right * (cos(angle) * half) + spray.up * (sin(angle) * half);
    let y = spray.up * (cos(angle) * half) - spray.right * (sin(angle) * half);
    let color = pack4x8unorm(vec4f(mix(spray.color_from, spray.color_to, share), mix(spray.opacity_from, spray.opacity_to, share)));
    var corners = array<vec3f, 4>(-x - y, x - y, x + y, y - x);
    for (var k = 0u; k < 4u; k++) {
        let p = place + corners[k];
        // Position, normal, texture coordinates, which stay, and colour.
        let at = (i * 4u + k) * 9u;
        out[at] = bitcast<u32>(p.x);
        out[at + 1u] = bitcast<u32>(p.y);
        out[at + 2u] = bitcast<u32>(p.z);
        out[at + 3u] = bitcast<u32>(spray.normal.x);
        out[at + 4u] = bitcast<u32>(spray.normal.y);
        out[at + 5u] = bitcast<u32>(spray.normal.z);
        out[at + 8u] = color;
    }
}
