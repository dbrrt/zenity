//! Textured, articulated chef arms for cooking applications.
//!
//! Builds a skinned `Model` with procedural fabric and skin (or food-prep glove) PBR textures,
//! wrapped in an `Actor` with analytical two-bone arm IK, forearm pronation/supination twist,
//! wrist clamping, and multi-joint finger grasp presets.

const std = @import("std");
const Allocator = std.mem.Allocator;
const zenity = @import("zenity");
const Vec3 = zenity.Vec3;
const Mat4 = zenity.Mat4;
const Quat = zenity.Quat;
const Vertex = zenity.Vertex;
const Mesh = zenity.Mesh;
const Material = zenity.Material;
const Transform = zenity.Transform;
const Instance = zenity.Instance;
const Texture = zenity.Texture;
const Framebuffer = zenity.Framebuffer;
const Model = zenity.Model;
const Actor = zenity.Actor;
const skinning = zenity.skinning;
const ik = zenity.ik;
const noise = zenity.noise;

const ChefArms = @This();

pub const Side = enum(u1) { left = 0, right = 1 };

pub const Finger = enum(u3) { thumb = 0, index = 1, middle = 2, ring = 3, little = 4 };

pub const Sleeve = enum { rolled, long, short };

pub const SkinTone = enum {
    light,
    medium_light,
    medium,
    medium_dark,
    dark,

    pub fn color(t: SkinTone) Vec3 {
        return switch (t) {
            .light => .init(0.84, 0.64, 0.52),
            .medium_light => .init(0.75, 0.52, 0.39),
            .medium => .init(0.58, 0.37, 0.25),
            .medium_dark => .init(0.39, 0.23, 0.14),
            .dark => .init(0.22, 0.12, 0.08),
        };
    }
};

pub const Options = struct {
    skin_tone: Vec3 = SkinTone.medium.color(),
    coat_color: Vec3 = .init(0.95, 0.94, 0.91),
    cuff_accent: Vec3 = .init(0.18, 0.22, 0.28),
    sleeve: Sleeve = .rolled,
    /// If set, covers the hands (and forearm for `.short`) in textured food-prep gloves of this colour.
    gloves: ?Vec3 = null,
    /// Pixels per side for generated textures; from 16 to `Texture.max_size`.
    texture_size: u32 = 256,
    /// Distance between the left and right shoulder joints.
    shoulder_width: f32 = 0.40,
    upper_arm_length: f32 = 0.27,
    forearm_length: f32 = 0.25,
};

/// Bend, spread and roll of one articulated finger.
pub const FingerPose = struct {
    /// Flexion in radians for proximal, middle and distal joints (0 is straight, ~1.4 is curled).
    curl: [3]f32 = .{ 0.15, 0.20, 0.15 },
    /// Side-to-side spread in radians; positive moves towards the thumb side.
    splay: f32 = 0,
    /// Roll around the finger axis in radians, mainly for thumb opposition.
    roll: f32 = 0,

    pub fn lerp(a: FingerPose, b: FingerPose, t: f32) FingerPose {
        return .{
            .curl = .{
                std.math.lerp(a.curl[0], b.curl[0], t),
                std.math.lerp(a.curl[1], b.curl[1], t),
                std.math.lerp(a.curl[2], b.curl[2], t),
            },
            .splay = std.math.lerp(a.splay, b.splay, t),
            .roll = std.math.lerp(a.roll, b.roll, t),
        };
    }
};

/// Articulated pose for all five fingers of a hand, with ready-made cooking grips.
pub const HandPose = struct {
    fingers: [5]FingerPose = .{
        .{ .curl = .{ 0.18, 0.22, 0.16 }, .splay = 0.10, .roll = 0.05 },
        .{ .curl = .{ 0.16, 0.22, 0.16 }, .splay = 0.04 },
        .{ .curl = .{ 0.20, 0.26, 0.18 }, .splay = 0.00 },
        .{ .curl = .{ 0.24, 0.30, 0.22 }, .splay = -0.04 },
        .{ .curl = .{ 0.28, 0.34, 0.25 }, .splay = -0.08 },
    },

    pub const relaxed: HandPose = .{};

    pub const open: HandPose = .{ .fingers = .{
        .{ .curl = .{ 0.02, 0.04, 0.02 }, .splay = 0.28, .roll = -0.10 },
        .{ .curl = .{ 0.03, 0.04, 0.02 }, .splay = 0.16 },
        .{ .curl = .{ 0.02, 0.04, 0.02 }, .splay = 0.02 },
        .{ .curl = .{ 0.03, 0.04, 0.02 }, .splay = -0.10 },
        .{ .curl = .{ 0.04, 0.05, 0.03 }, .splay = -0.22 },
    } };

    pub const fist: HandPose = .{ .fingers = .{
        .{ .curl = .{ 0.55, 0.72, 0.65 }, .splay = -0.25, .roll = 0.25 },
        .{ .curl = .{ 1.30, 1.45, 1.05 }, .splay = 0.02 },
        .{ .curl = .{ 1.35, 1.48, 1.10 }, .splay = 0.00 },
        .{ .curl = .{ 1.35, 1.48, 1.10 }, .splay = -0.02 },
        .{ .curl = .{ 1.32, 1.44, 1.05 }, .splay = -0.04 },
    } };

    /// Pinch grip on a chef's knife handle, with fingers wrapped and thumb braced.
    pub const knife: HandPose = .{ .fingers = .{
        .{ .curl = .{ 0.35, 0.32, 0.20 }, .splay = -0.10, .roll = 0.22 },
        .{ .curl = .{ 0.88, 1.05, 0.68 }, .splay = 0.04 },
        .{ .curl = .{ 1.05, 1.22, 0.85 }, .splay = 0.00 },
        .{ .curl = .{ 1.12, 1.26, 0.88 }, .splay = -0.02 },
        .{ .curl = .{ 1.15, 1.28, 0.90 }, .splay = -0.04 },
    } };

    /// Power wrap for a skillet or saucepan handle.
    pub const pan: HandPose = .{ .fingers = .{
        .{ .curl = .{ 0.48, 0.52, 0.35 }, .splay = -0.15, .roll = 0.15 },
        .{ .curl = .{ 1.10, 1.28, 0.88 }, .splay = 0.03 },
        .{ .curl = .{ 1.15, 1.32, 0.92 }, .splay = 0.00 },
        .{ .curl = .{ 1.18, 1.32, 0.92 }, .splay = -0.03 },
        .{ .curl = .{ 1.18, 1.30, 0.90 }, .splay = -0.06 },
    } };

    /// Thumb and index finger pinched together for seasoning, plating or herbs.
    pub const pinch: HandPose = .{ .fingers = .{
        .{ .curl = .{ 0.36, 0.32, 0.24 }, .splay = -0.06, .roll = -0.28 },
        .{ .curl = .{ 0.72, 0.86, 0.62 }, .splay = 0.08 },
        .{ .curl = .{ 0.45, 0.55, 0.38 }, .splay = -0.02 },
        .{ .curl = .{ 0.72, 0.88, 0.62 }, .splay = -0.06 },
        .{ .curl = .{ 0.85, 0.95, 0.70 }, .splay = -0.10 },
    } };

    /// Open cupped palm for carrying bowls, dough or ingredients.
    pub const cup: HandPose = .{ .fingers = .{
        .{ .curl = .{ 0.16, 0.20, 0.16 }, .splay = 0.14, .roll = 0.10 },
        .{ .curl = .{ 0.34, 0.42, 0.28 }, .splay = 0.06 },
        .{ .curl = .{ 0.36, 0.44, 0.30 }, .splay = 0.01 },
        .{ .curl = .{ 0.38, 0.46, 0.32 }, .splay = -0.03 },
        .{ .curl = .{ 0.42, 0.48, 0.34 }, .splay = -0.07 },
    } };

    /// Index extended for pointing or pressing controls.
    pub const point: HandPose = .{ .fingers = .{
        .{ .curl = .{ 0.42, 0.48, 0.35 }, .splay = -0.12, .roll = 0.22 },
        .{ .curl = .{ 0.04, 0.06, 0.04 }, .splay = 0.03 },
        .{ .curl = .{ 1.25, 1.38, 0.98 }, .splay = 0.00 },
        .{ .curl = .{ 1.28, 1.40, 1.00 }, .splay = -0.02 },
        .{ .curl = .{ 1.28, 1.40, 1.00 }, .splay = -0.05 },
    } };

    pub fn lerp(a: HandPose, b: HandPose, t: f32) HandPose {
        var out: HandPose = undefined;
        for (&out.fingers, a.fingers, b.fingers) |*o, fa, fb| o.* = fa.lerp(fb, t);
        return out;
    }
};

/// Target for placing and posing one arm in actor space.
pub const ArmTarget = struct {
    /// Target position of the wrist joint relative to the chest origin.
    wrist: Vec3,
    /// Target orientation of the hand. At identity, fingers point -Z and the palm faces -Y.
    hand_rotation: Quat = .identity,
    /// Hint position for the elbow. If null, uses a natural downward-outward elbow posture.
    elbow_pole: ?Vec3 = null,
    /// Explicit forearm pronation/supination twist in radians; if null, follows `hand_rotation`.
    forearm_twist: ?f32 = null,
    /// Finger articulation pose.
    hand: HandPose = .relaxed,
    /// Clamps wrist angles and forearm twist to anatomical ranges.
    clamp_joints: bool = true,
};

pub const ArmNodes = struct {
    shoulder: u32,
    elbow: u32,
    forearm_twist: u32,
    wrist: u32,
    /// Socket at the centre of the palm for utensils and pan handles.
    grip: u32,
    /// Socket between thumb and index fingertips.
    pinch: u32,
    /// `[finger][proximal, middle, distal]`.
    fingers: [5][3]u32,
};

options: Options,
model: *Model,
actor: Actor,
joints: [2]ArmNodes,

const nodes_per_arm = 21;
const skin_joints_per_arm = 19;
const rest_along: Vec3 = .init(0, 0, -1);
const rest_pole: Vec3 = .init(0, -1, 0);

const FingerSpec = struct {
    base: Vec3,
    lengths: [3]f32,
    radius: f32,
    rest_rotation: Quat = .identity,
};

pub const Error = error{InvalidOptions} || Allocator.Error;

pub fn init(gpa: Allocator, options: Options) Error!ChefArms {
    if (options.texture_size < 16 or options.texture_size > Texture.max_size) return error.InvalidOptions;
    if (!(options.shoulder_width > 0 and std.math.isFinite(options.shoulder_width))) return error.InvalidOptions;
    if (!(options.upper_arm_length > 0.05 and std.math.isFinite(options.upper_arm_length))) return error.InvalidOptions;
    if (!(options.forearm_length > 0.05 and std.math.isFinite(options.forearm_length))) return error.InvalidOptions;

    const model = try gpa.create(Model);
    errdefer gpa.destroy(model);
    var built = try buildModel(gpa, options);
    errdefer built.model.deinit(gpa);
    model.* = built.model;
    const actor: Actor = try .init(gpa, model);
    var out: ChefArms = .{ .options = options, .model = model, .actor = actor, .joints = built.joints };
    out.rest();
    return out;
}

pub fn deinit(c: *ChefArms, gpa: Allocator) void {
    c.actor.deinit(gpa);
    c.model.deinit(gpa);
    gpa.destroy(c.model);
    c.* = undefined;
}

/// Places both arms in a comfortable ready stance above a counter and updates the meshes.
pub fn rest(c: *ChefArms) void {
    c.actor.rest();
    const reach_z = -(c.options.upper_arm_length * 0.65 + c.options.forearm_length * 0.72);
    const half_w = c.options.shoulder_width * 0.5;
    c.reach(.left, .{
        .wrist = .init(-half_w + 0.04, -0.18, reach_z),
        .hand_rotation = Quat.fromEuler(.init(-0.18, -0.18, -0.22)),
        .hand = .relaxed,
    });
    c.reach(.right, .{
        .wrist = .init(half_w - 0.04, -0.18, reach_z),
        .hand_rotation = Quat.fromEuler(.init(-0.18, 0.18, 0.22)),
        .hand = .relaxed,
    });
    c.update();
}

/// Solves shoulder, elbow, forearm twist, wrist and fingers for one arm. Call `update` (for CPU)
/// or `updateNodes` + `Renderer.poseActor` (for WebGPU) afterwards.
pub fn reach(c: *ChefArms, side: Side, target: ArmTarget) void {
    const n = c.joints[@intFromEnum(side)];
    const side_sign: f32 = if (side == .left) -1 else 1;
    const shoulder = c.actor.pose[n.shoulder].translation;
    const pole = target.elbow_pole orelse shoulder.add(.init(side_sign * 0.28, -0.45, 0.10));

    const arm = ik.solveArm(shoulder, c.options.upper_arm_length, c.options.forearm_length, target.wrist, pole, .{
        .rest_along = rest_along,
        .rest_pole = rest_pole,
        .max_reach = 0.992,
        .forearm_twist = 0,
    });
    const rel = arm.lower_rotation.conjugate().mul(target.hand_rotation);
    const raw_twist = target.forearm_twist orelse ik.twistAngle(rel, rest_along);
    const twist = if (target.clamp_joints) std.math.clamp(raw_twist, -1.57, 1.57) else raw_twist;
    const twist_rot = Quat.fromAxisAngle(rest_along, twist);
    const wrist_raw = arm.lower_rotation.mul(twist_rot).conjugate().mul(target.hand_rotation);
    const wrist_rot = if (target.clamp_joints) ik.clampSwingTwist(wrist_raw, rest_along, 1.22, -0.35, 0.35) else wrist_raw;

    c.actor.pose[n.shoulder].rotation = arm.upper_rotation;
    c.actor.pose[n.elbow].rotation = arm.elbow_local;
    c.actor.pose[n.forearm_twist].rotation = twist_rot;
    c.actor.pose[n.wrist].rotation = wrist_rot;
    c.setHandPose(side, target.hand);
}

/// Poses the five articulated fingers of `side` without changing the arm joints.
pub fn setHandPose(c: *ChefArms, side: Side, hand: HandPose) void {
    const n = c.joints[@intFromEnum(side)];
    const side_sign: f32 = if (side == .left) -1 else 1;
    for (hand.fingers, n.fingers) |pose, chain| {
        for (chain, pose.curl, 0..) |node, curl, j| {
            const base_rot = c.model.nodes[node].transform.rotation;
            const flex = Quat.fromAxisAngle(.init(1, 0, 0), -std.math.clamp(curl, -0.35, 1.75));
            const local = if (j == 0) blk: {
                const splay = Quat.fromAxisAngle(.init(0, 1, 0), side_sign * std.math.clamp(pose.splay, -0.6, 0.8));
                const roll = Quat.fromAxisAngle(.init(0, 0, 1), side_sign * std.math.clamp(pose.roll, -1.0, 1.0));
                break :blk splay.mul(roll).mul(flex);
            } else flex;
            c.actor.pose[node].rotation = base_rot.mul(local);
        }
    }
}

/// Updates joint matrices and deforms meshes on the CPU.
pub fn update(c: *ChefArms) void {
    c.actor.update();
}

/// Updates joint matrices only, for GPU skinning with `web.Renderer.poseActor`.
pub fn updateNodes(c: *ChefArms) void {
    c.actor.updateNodes();
}

/// Appends the arm instances, placed at `transform`.
pub fn collect(c: *const ChefArms, gpa: Allocator, transform: Transform, out: *std.ArrayList(Instance)) Allocator.Error!void {
    try c.actor.collect(gpa, transform, out);
}

/// World-space transform of the palm grip socket, for attaching a knife, spoon or pan handle.
pub fn gripTransform(c: *const ChefArms, side: Side, root: Transform) Transform {
    return c.nodeTransform(c.joints[@intFromEnum(side)].grip, root);
}

/// World-space transform of the thumb-index pinch socket, for seasoning or small ingredients.
pub fn pinchTransform(c: *const ChefArms, side: Side, root: Transform) Transform {
    return c.nodeTransform(c.joints[@intFromEnum(side)].pinch, root);
}

/// World-space transform of any node in `model.nodes`.
pub fn nodeTransform(c: *const ChefArms, node: u32, root: Transform) Transform {
    return Transform.fromMatrix(root.matrix().mul(c.actor.nodes[node])) orelse root;
}

fn fingerSpecs(side: Side) [5]FingerSpec {
    const medial: f32 = if (side == .left) 1 else -1;
    // Finger bases are children of the wrist node, so z = 0 is the wrist joint.
    // Thumb opposes the fingers by angling radially, slightly down, and rolling inward.
    const thumb_rot = Quat.fromAxisAngle(.init(0, 1, 0), -medial * 0.60)
        .mul(Quat.fromAxisAngle(.init(1, 0, 0), -0.22))
        .mul(Quat.fromAxisAngle(.init(0, 0, 1), -medial * 1.02));
    return .{
        .{ .base = .init(medial * 0.029, -0.011, -0.030), .lengths = .{ 0.033, 0.025, 0.020 }, .radius = 0.0116, .rest_rotation = thumb_rot },
        .{ .base = .init(medial * 0.028, -0.001, -0.082), .lengths = .{ 0.036, 0.023, 0.018 }, .radius = 0.0095 },
        .{ .base = .init(medial * 0.009, 0.001, -0.085), .lengths = .{ 0.041, 0.026, 0.019 }, .radius = 0.0101 },
        .{ .base = .init(-medial * 0.011, 0.000, -0.082), .lengths = .{ 0.037, 0.024, 0.018 }, .radius = 0.0093 },
        .{ .base = .init(-medial * 0.030, -0.003, -0.077), .lengths = .{ 0.029, 0.019, 0.015 }, .radius = 0.0081 },
    };
}

fn buildModel(gpa: Allocator, o: Options) Allocator.Error!struct { model: Model, joints: [2]ArmNodes } {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    const textures = try generateTextures(gpa, a, o);
    const materials = try a.alloc(Material, 2);
    materials[0] = .{
        .shading = .physical,
        .metallic = 0,
        .roughness = 1,
        .color_texture = textures[0],
        .normal_texture = textures[1],
        .normal_scale = 0.75,
        .metallic_roughness_texture = textures[2],
        .occlusion_texture = textures[3],
        .occlusion_strength = 0.7,
    };
    materials[1] = .{
        .shading = .physical,
        .metallic = 0,
        .roughness = 1,
        .color_texture = textures[4],
        .normal_texture = textures[5],
        .normal_scale = if (o.gloves != null) 0.55 else 0.40,
        .metallic_roughness_texture = textures[6],
    };

    const node_count = 1 + 2 * nodes_per_arm;
    const nodes = try a.alloc(Model.Node, node_count);
    nodes[0] = .{ .name = "chest" };
    var arm_nodes: [2]ArmNodes = undefined;

    inline for ([_]Side{ .left, .right }) |side| {
        const s = @intFromEnum(side);
        const base: u32 = 1 + @as(u32, s) * nodes_per_arm;
        const side_sign: f32 = if (side == .left) -1 else 1;
        const medial: f32 = -side_sign;
        const prefix = if (side == .left) "left_" else "right_";
        const an: ArmNodes = .{
            .shoulder = base + 0,
            .elbow = base + 1,
            .forearm_twist = base + 2,
            .wrist = base + 3,
            .grip = base + 4,
            .pinch = base + 5,
            .fingers = .{
                .{ base + 6, base + 7, base + 8 },
                .{ base + 9, base + 10, base + 11 },
                .{ base + 12, base + 13, base + 14 },
                .{ base + 15, base + 16, base + 17 },
                .{ base + 18, base + 19, base + 20 },
            },
        };
        arm_nodes[s] = an;

        nodes[an.shoulder] = .{ .name = prefix ++ "shoulder", .parent = 0, .transform = .{ .translation = .init(side_sign * o.shoulder_width * 0.5, 0, 0) } };
        nodes[an.elbow] = .{ .name = prefix ++ "elbow", .parent = an.shoulder, .transform = .{ .translation = .init(0, 0, -o.upper_arm_length) } };
        nodes[an.forearm_twist] = .{ .name = prefix ++ "forearm_twist", .parent = an.elbow, .transform = .{ .translation = .init(0, 0, -o.forearm_length * 0.5) } };
        nodes[an.wrist] = .{ .name = prefix ++ "wrist", .parent = an.forearm_twist, .transform = .{ .translation = .init(0, 0, -o.forearm_length * 0.5) } };
        nodes[an.grip] = .{ .name = prefix ++ "grip", .parent = an.wrist, .transform = .{ .translation = .init(0, -0.026, -0.068) } };
        nodes[an.pinch] = .{ .name = prefix ++ "pinch", .parent = an.wrist, .transform = .{ .translation = .init(medial * 0.031, -0.057, -0.096) } };

        const specs = fingerSpecs(side);
        const fnames = [_][]const u8{ "thumb", "index", "middle", "ring", "little" };
        for (specs, an.fingers, fnames) |spec, chain, fname| {
            nodes[chain[0]] = .{
                .name = try std.fmt.allocPrint(a, "{s}{s}_0", .{ prefix, fname }),
                .parent = an.wrist,
                .transform = .{ .translation = spec.base, .rotation = spec.rest_rotation },
            };
            nodes[chain[1]] = .{
                .name = try std.fmt.allocPrint(a, "{s}{s}_1", .{ prefix, fname }),
                .parent = chain[0],
                .transform = .{ .translation = .init(0, 0, -spec.lengths[0]) },
            };
            nodes[chain[2]] = .{
                .name = try std.fmt.allocPrint(a, "{s}{s}_2", .{ prefix, fname }),
                .parent = chain[1],
                .transform = .{ .translation = .init(0, 0, -spec.lengths[1]) },
            };
        }
    }

    // World bind matrices in actor space for every node.
    const bind_world = try a.alloc(Mat4, node_count);
    for (nodes, bind_world) |node, *w| {
        const local = node.transform.matrix();
        w.* = if (node.parent) |p| bind_world[p].mul(local) else local;
    }

    const skins = try a.alloc(skinning.Skin, 2);
    const meshes = try a.alloc(Mesh, 4);
    const parts = try a.alloc(Model.Part, 4);

    for (0..2) |s| {
        const side: Side = @enumFromInt(s);
        const an = arm_nodes[s];
        const j_nodes = try a.alloc(u32, skin_joints_per_arm);
        const inv_bind = try a.alloc(Mat4, skin_joints_per_arm);
        j_nodes[0] = an.shoulder;
        j_nodes[1] = an.elbow;
        j_nodes[2] = an.forearm_twist;
        j_nodes[3] = an.wrist;
        var k: usize = 4;
        for (an.fingers) |chain| for (chain) |node| {
            j_nodes[k] = node;
            k += 1;
        };
        for (j_nodes, inv_bind) |node, *inv| inv.* = bind_world[node].inverse().?;
        skins[s] = .{ .joints = j_nodes, .inverse_bind = inv_bind };

        const sleeve_built = try buildSleeveMesh(gpa, a, o, side, bind_world[an.shoulder]);
        const skin_built = try buildSkinMesh(gpa, a, o, side, an, bind_world);
        meshes[s * 2 + 0] = sleeve_built.mesh;
        meshes[s * 2 + 1] = skin_built.mesh;
        parts[s * 2 + 0] = .{ .node = an.shoulder, .mesh = &meshes[s * 2 + 0], .material = &materials[0], .skin = @intCast(s), .influences = sleeve_built.influences };
        parts[s * 2 + 1] = .{ .node = an.shoulder, .mesh = &meshes[s * 2 + 1], .material = &materials[1], .skin = @intCast(s), .influences = skin_built.influences };
    }

    return .{
        .model = .{
            .arena = arena.state,
            .meshes = meshes,
            .materials = materials,
            .textures = textures,
            .nodes = nodes,
            .parts = parts,
            .skins = skins,
        },
        .joints = arm_nodes,
    };
}

const BuiltMesh = struct { mesh: Mesh, influences: []const skinning.Influence };

const MeshBuilder = struct {
    gpa: Allocator,
    vertices: std.ArrayList(Vertex) = .empty,
    triangles: std.ArrayList([3]u32) = .empty,
    influences: std.ArrayList(skinning.Influence) = .empty,

    fn deinit(b: *MeshBuilder) void {
        b.vertices.deinit(b.gpa);
        b.triangles.deinit(b.gpa);
        b.influences.deinit(b.gpa);
    }

    fn finish(b: *MeshBuilder, a: Allocator) Allocator.Error!BuiltMesh {
        const verts = try a.dupe(Vertex, b.vertices.items);
        const tris = try a.dupe([3]u32, b.triangles.items);
        const infs = try a.dupe(skinning.Influence, b.influences.items);
        computeSmoothNormals(verts, tris);
        return .{ .mesh = .{ .vertices = verts, .triangles = tris }, .influences = infs };
    }

    fn addRing(b: *MeshBuilder, center: Vec3, rx: f32, ry: f32, right: Vec3, up: Vec3, v_coord: f32, u_shift: f32, inf: skinning.Influence, segs: usize) Allocator.Error!u32 {
        const start: u32 = @intCast(b.vertices.items.len);
        for (0..segs + 1) |i| {
            const u = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(segs));
            const angle = (u + u_shift) * std.math.tau;
            const c, const s = .{ @cos(angle), @sin(angle) };
            const pos = center.add(right.scale(rx * c)).add(up.scale(ry * s));
            const nrm = right.scale(c / @max(rx, 1e-4)).add(up.scale(s / @max(ry, 1e-4))).normalize();
            try b.vertices.append(b.gpa, .{ .position = pos, .normal = nrm, .uv = .{ u, v_coord } });
            try b.influences.append(b.gpa, inf);
        }
        return start;
    }

    fn bridge(b: *MeshBuilder, r0: u32, r1: u32, segs: usize) Allocator.Error!void {
        const stride: u32 = @intCast(segs + 1);
        for (0..segs) |i| {
            const k: u32 = @intCast(i);
            try b.triangles.append(b.gpa, .{ r0 + k, r1 + k, r0 + k + 1 });
            try b.triangles.append(b.gpa, .{ r1 + k, r1 + k + 1, r0 + k + 1 });
            _ = stride;
        }
    }

    fn capRing(b: *MeshBuilder, ring: u32, center: Vec3, normal: Vec3, v_coord: f32, inf: skinning.Influence, segs: usize, forward_face: bool) Allocator.Error!void {
        const center_idx: u32 = @intCast(b.vertices.items.len);
        try b.vertices.append(b.gpa, .{ .position = center, .normal = normal, .uv = .{ 0.5, v_coord } });
        try b.influences.append(b.gpa, inf);
        for (0..segs) |i| {
            const k: u32 = @intCast(i);
            if (forward_face) {
                try b.triangles.append(b.gpa, .{ ring + k, center_idx, ring + k + 1 });
            } else {
                try b.triangles.append(b.gpa, .{ ring + k, ring + k + 1, center_idx });
            }
        }
    }
};

fn computeSmoothNormals(vertices: []Vertex, triangles: []const [3]u32) void {
    for (vertices) |*v| v.normal = .zero;
    for (triangles) |t| {
        const p = [3]Vec3{ vertices[t[0]].position, vertices[t[1]].position, vertices[t[2]].position };
        const area_vec = p[1].sub(p[0]).cross(p[2].sub(p[0]));
        for (t) |idx| vertices[idx].normal = vertices[idx].normal.add(area_vec);
    }
    for (vertices) |*v| {
        v.normal = if (v.normal.maxAbs() > 1e-12) v.normal.normalize() else .init(0, 1, 0);
    }
}

fn armInfluence(z_local: f32, upper_len: f32, forearm_len: f32) skinning.Influence {
    const elbow_z = -upper_len;
    const twist_z = -(upper_len + forearm_len * 0.5);
    const wrist_z = -(upper_len + forearm_len);
    const blend = 0.045;
    if (z_local >= elbow_z + blend) return .{ .joints = .{ 0, 0, 0, 0 }, .weights = .{ 1, 0, 0, 0 } };
    if (z_local > elbow_z - blend) {
        const t = smoothstep((elbow_z + blend - z_local) / (2 * blend));
        return .{ .joints = .{ 0, 1, 0, 0 }, .weights = .{ 1 - t, t, 0, 0 } };
    }
    if (z_local >= twist_z) {
        const t = smoothstep((elbow_z - blend - z_local) / @max(1e-4, elbow_z - blend - twist_z));
        return .{ .joints = .{ 1, 2, 0, 0 }, .weights = .{ 1 - t, t, 0, 0 } };
    }
    if (z_local > wrist_z) {
        const t = smoothstep((twist_z - z_local) / @max(1e-4, twist_z - wrist_z));
        return .{ .joints = .{ 2, 3, 0, 0 }, .weights = .{ 1 - t, t, 0, 0 } };
    }
    return .{ .joints = .{ 3, 0, 0, 0 }, .weights = .{ 1, 0, 0, 0 } };
}

fn buildSleeveMesh(gpa: Allocator, a: Allocator, o: Options, side: Side, shoulder_world: Mat4) Allocator.Error!BuiltMesh {
    _ = side;
    var b: MeshBuilder = .{ .gpa = gpa };
    defer b.deinit();
    const segs: usize = 18;
    const origin = shoulder_world.cols[3].xyz();
    const right: Vec3 = .init(1, 0, 0);
    const up: Vec3 = .init(0, 1, 0);
    const u_shift: f32 = -0.25; // Put UV seam on the underside (-Y).

    const Spec = struct { z: f32, rx: f32, ry: f32, v: f32 };
    var rings_buf: [20]Spec = undefined;
    var count: usize = 0;

    const u = o.upper_arm_length;
    const f = o.forearm_length;
    switch (o.sleeve) {
        .rolled => {
            const cuff = -(u + f * 0.34);
            const items = [_]Spec{
                .{ .z = 0.028, .rx = 0.015, .ry = 0.018, .v = 0.00 },
                .{ .z = 0.016, .rx = 0.056, .ry = 0.062, .v = 0.05 },
                .{ .z = -0.02, .rx = 0.064, .ry = 0.068, .v = 0.12 },
                .{ .z = -u * 0.38, .rx = 0.060, .ry = 0.062, .v = 0.32 },
                .{ .z = -u * 0.72, .rx = 0.057, .ry = 0.058, .v = 0.50 },
                .{ .z = -u, .rx = 0.058, .ry = 0.058, .v = 0.65 },
                .{ .z = cuff + 0.030, .rx = 0.055, .ry = 0.052, .v = 0.78 },
                .{ .z = cuff + 0.014, .rx = 0.054, .ry = 0.050, .v = 0.82 },
                // Rolled cuff lip: flares out, rolls forward, tucks inside.
                .{ .z = cuff + 0.012, .rx = 0.060, .ry = 0.056, .v = 0.84 },
                .{ .z = cuff - 0.004, .rx = 0.061, .ry = 0.057, .v = 0.90 },
                .{ .z = cuff - 0.010, .rx = 0.056, .ry = 0.052, .v = 0.94 },
                .{ .z = cuff - 0.003, .rx = 0.044, .ry = 0.040, .v = 0.97 },
                .{ .z = cuff + 0.024, .rx = 0.040, .ry = 0.036, .v = 1.00 },
            };
            @memcpy(rings_buf[0..items.len], &items);
            count = items.len;
        },
        .long => {
            const cuff = -(u + f - 0.020);
            const items = [_]Spec{
                .{ .z = 0.028, .rx = 0.015, .ry = 0.018, .v = 0.00 },
                .{ .z = 0.016, .rx = 0.056, .ry = 0.062, .v = 0.04 },
                .{ .z = -0.02, .rx = 0.064, .ry = 0.068, .v = 0.10 },
                .{ .z = -u * 0.50, .rx = 0.059, .ry = 0.060, .v = 0.30 },
                .{ .z = -u, .rx = 0.058, .ry = 0.057, .v = 0.50 },
                .{ .z = -(u + f * 0.45), .rx = 0.050, .ry = 0.045, .v = 0.68 },
                .{ .z = cuff + 0.045, .rx = 0.043, .ry = 0.034, .v = 0.80 },
                .{ .z = cuff + 0.043, .rx = 0.046, .ry = 0.037, .v = 0.83 },
                .{ .z = cuff, .rx = 0.044, .ry = 0.034, .v = 0.94 },
                .{ .z = cuff - 0.002, .rx = 0.036, .ry = 0.026, .v = 0.97 },
                .{ .z = cuff + 0.022, .rx = 0.031, .ry = 0.021, .v = 1.00 },
            };
            @memcpy(rings_buf[0..items.len], &items);
            count = items.len;
        },
        .short => {
            const cuff = -u * 0.68;
            const items = [_]Spec{
                .{ .z = 0.028, .rx = 0.015, .ry = 0.018, .v = 0.00 },
                .{ .z = 0.016, .rx = 0.056, .ry = 0.062, .v = 0.08 },
                .{ .z = -0.02, .rx = 0.064, .ry = 0.068, .v = 0.20 },
                .{ .z = cuff * 0.55, .rx = 0.060, .ry = 0.062, .v = 0.52 },
                .{ .z = cuff + 0.015, .rx = 0.058, .ry = 0.059, .v = 0.80 },
                .{ .z = cuff, .rx = 0.060, .ry = 0.061, .v = 0.90 },
                .{ .z = cuff - 0.003, .rx = 0.053, .ry = 0.054, .v = 0.95 },
                .{ .z = cuff + 0.020, .rx = 0.043, .ry = 0.043, .v = 1.00 },
            };
            @memcpy(rings_buf[0..items.len], &items);
            count = items.len;
        },
    }

    var prev: u32 = 0;
    for (rings_buf[0..count], 0..) |spec, i| {
        const ring = try b.addRing(
            origin.add(.init(0, 0, spec.z)),
            spec.rx,
            spec.ry,
            right,
            up,
            spec.v,
            u_shift,
            armInfluence(spec.z, u, f),
            segs,
        );
        if (i == 0) {
            try b.capRing(ring, origin.add(.init(0, 0, spec.z + 0.004)), .init(0, 0, 1), 0.0, armInfluence(spec.z, u, f), segs, false);
        } else {
            try b.bridge(prev, ring, segs);
        }
        prev = ring;
    }
    return b.finish(a);
}

fn buildSkinMesh(gpa: Allocator, a: Allocator, o: Options, side: Side, an: ArmNodes, bind_world: []const Mat4) Allocator.Error!BuiltMesh {
    var b: MeshBuilder = .{ .gpa = gpa };
    defer b.deinit();

    const origin = bind_world[an.shoulder].cols[3].xyz();
    const right: Vec3 = .init(1, 0, 0);
    const up: Vec3 = .init(0, 1, 0);
    const medial: f32 = if (side == .left) 1 else -1;
    const u = o.upper_arm_length;
    const f = o.forearm_length;
    const wrist_z = -(u + f);

    const arm_segs: usize = 20;
    const RingSpec = struct { z: f32, cx: f32 = 0, cy: f32 = 0, rx: f32, ry: f32, v: f32 };
    var rings_buf: [14]RingSpec = undefined;
    var count: usize = 0;

    // Forearm start depends on sleeve length so skin tucks cleanly inside the cuff.
    switch (o.sleeve) {
        .short => {
            const items = [_]RingSpec{
                .{ .z = -(u * 0.56), .rx = 0.044, .ry = 0.044, .v = 0.02 },
                .{ .z = -(u * 0.80), .rx = 0.043, .ry = 0.042, .v = 0.09 },
                .{ .z = -u, .rx = 0.042, .ry = 0.040, .v = 0.16 },
                .{ .z = -(u + f * 0.25), .rx = 0.043, .ry = 0.040, .v = 0.24 },
                .{ .z = -(u + f * 0.55), .rx = 0.037, .ry = 0.031, .v = 0.34 },
                .{ .z = wrist_z + 0.030, .rx = 0.031, .ry = 0.022, .v = 0.41 },
                .{ .z = wrist_z, .rx = 0.029, .ry = 0.019, .v = 0.44 },
            };
            @memcpy(rings_buf[0..items.len], &items);
            count = items.len;
        },
        .rolled => {
            const items = [_]RingSpec{
                .{ .z = -(u + f * 0.22), .rx = 0.042, .ry = 0.040, .v = 0.16 },
                .{ .z = -(u + f * 0.36), .rx = 0.042, .ry = 0.038, .v = 0.25 },
                .{ .z = -(u + f * 0.62), .rx = 0.036, .ry = 0.029, .v = 0.34 },
                .{ .z = wrist_z + 0.030, .rx = 0.031, .ry = 0.022, .v = 0.41 },
                .{ .z = wrist_z, .rx = 0.029, .ry = 0.019, .v = 0.44 },
            };
            @memcpy(rings_buf[0..items.len], &items);
            count = items.len;
        },
        .long => {
            const items = [_]RingSpec{
                .{ .z = wrist_z + 0.065, .rx = 0.031, .ry = 0.022, .v = 0.38 },
                .{ .z = wrist_z + 0.030, .rx = 0.030, .ry = 0.020, .v = 0.41 },
                .{ .z = wrist_z, .rx = 0.029, .ry = 0.019, .v = 0.44 },
            };
            @memcpy(rings_buf[0..items.len], &items);
            count = items.len;
        },
    }

    // Palm continues seamlessly from wrist (v in [0.46, 0.70]).
    const palm_items = [_]RingSpec{
        .{ .z = wrist_z - 0.022, .cx = medial * 0.004, .cy = -0.001, .rx = 0.036, .ry = 0.018, .v = 0.51 },
        .{ .z = wrist_z - 0.052, .cx = medial * 0.003, .cy = -0.001, .rx = 0.041, .ry = 0.016, .v = 0.60 },
        .{ .z = wrist_z - 0.078, .cx = medial * 0.000, .cy = -0.001, .rx = 0.040, .ry = 0.0135, .v = 0.68 },
        .{ .z = wrist_z - 0.088, .cx = medial * 0.000, .cy = -0.001, .rx = 0.034, .ry = 0.009, .v = 0.71 },
    };
    @memcpy(rings_buf[count..][0..palm_items.len], &palm_items);
    count += palm_items.len;

    var prev: u32 = 0;
    for (rings_buf[0..count], 0..) |spec, i| {
        const ring = try b.addRing(
            origin.add(.init(spec.cx, spec.cy, spec.z)),
            spec.rx,
            spec.ry,
            right,
            up,
            spec.v,
            0.0,
            armInfluence(spec.z, u, f),
            arm_segs,
        );
        if (i == 0) {
            try b.capRing(ring, origin.add(.init(spec.cx, spec.cy, spec.z + 0.004)), .init(0, 0, 1), spec.v, armInfluence(spec.z, u, f), arm_segs, false);
        } else {
            try b.bridge(prev, ring, arm_segs);
        }
        prev = ring;
    }
    const last_palm = rings_buf[count - 1];
    try b.capRing(prev, origin.add(.init(last_palm.cx, last_palm.cy, last_palm.z - 0.004)), .init(0, 0, -1), 0.71, .{ .joints = .{ 3, 0, 0, 0 }, .weights = .{ 1, 0, 0, 0 } }, arm_segs, true);

    // 5 articulated fingers: thumb (joints 4..6), index (7..9), middle (10..12), ring (13..15), little (16..18).
    const finger_segs: usize = 10;
    const specs = fingerSpecs(side);
    for (specs, 0..) |spec, fi| {
        const j0: u16 = @intCast(4 + fi * 3);
        const j1: u16 = j0 + 1;
        const j2: u16 = j0 + 2;
        const base_world = bind_world[an.fingers[fi][0]];
        const f_right = base_world.transformDirection(.init(1, 0, 0)).normalize();
        const f_up = base_world.transformDirection(.init(0, 1, 0)).normalize();
        const f_fwd = base_world.transformDirection(.init(0, 0, -1)).normalize();
        const f_origin = base_world.cols[3].xyz();

        const l0, const l1, const l2 = spec.lengths;
        const total = l0 + l1 + l2;

        // Cross-section stations along the finger from knuckle socket to fingertip.
        const Station = struct { dist: f32, scale: f32, v: f32, inf: skinning.Influence };
        const stations = [_]Station{
            .{ .dist = -0.008, .scale = 1.06, .v = 0.72, .inf = .{ .joints = .{ 3, j0, 0, 0 }, .weights = .{ 0.65, 0.35, 0, 0 } } },
            .{ .dist = 0.002, .scale = 0.98, .v = 0.74, .inf = .{ .joints = .{ 3, j0, 0, 0 }, .weights = .{ 0.25, 0.75, 0, 0 } } },
            .{ .dist = l0 * 0.55, .scale = 0.90, .v = 0.78, .inf = .{ .joints = .{ j0, 0, 0, 0 }, .weights = .{ 1, 0, 0, 0 } } },
            .{ .dist = l0 - 0.004, .scale = 0.92, .v = 0.81, .inf = .{ .joints = .{ j0, j1, 0, 0 }, .weights = .{ 0.65, 0.35, 0, 0 } } },
            .{ .dist = l0 + 0.004, .scale = 0.88, .v = 0.83, .inf = .{ .joints = .{ j0, j1, 0, 0 }, .weights = .{ 0.25, 0.75, 0, 0 } } },
            .{ .dist = l0 + l1 * 0.55, .scale = 0.81, .v = 0.86, .inf = .{ .joints = .{ j1, 0, 0, 0 }, .weights = .{ 1, 0, 0, 0 } } },
            .{ .dist = l0 + l1 - 0.003, .scale = 0.83, .v = 0.89, .inf = .{ .joints = .{ j1, j2, 0, 0 }, .weights = .{ 0.65, 0.35, 0, 0 } } },
            .{ .dist = l0 + l1 + 0.003, .scale = 0.79, .v = 0.91, .inf = .{ .joints = .{ j1, j2, 0, 0 }, .weights = .{ 0.25, 0.75, 0, 0 } } },
            .{ .dist = total - 0.007, .scale = 0.72, .v = 0.96, .inf = .{ .joints = .{ j2, 0, 0, 0 }, .weights = .{ 1, 0, 0, 0 } } },
            .{ .dist = total - 0.002, .scale = 0.44, .v = 0.99, .inf = .{ .joints = .{ j2, 0, 0, 0 }, .weights = .{ 1, 0, 0, 0 } } },
        };

        var f_prev: u32 = 0;
        for (stations, 0..) |st, si| {
            const rx = spec.radius * st.scale;
            const ry = spec.radius * st.scale * 0.86;
            // u_shift = -0.25 puts u = 0.5 at +f_up (dorsal fingernail side) and u = 0/1 at palmar pad.
            const ring = try b.addRing(
                f_origin.add(f_fwd.scale(st.dist)),
                rx,
                ry,
                f_right,
                f_up,
                st.v,
                -0.25,
                st.inf,
                finger_segs,
            );
            if (si == 0) {
                try b.capRing(ring, f_origin.add(f_fwd.scale(st.dist - 0.003)), f_fwd.negate(), st.v, st.inf, finger_segs, false);
            } else {
                try b.bridge(f_prev, ring, finger_segs);
            }
            f_prev = ring;
        }
        try b.capRing(f_prev, f_origin.add(f_fwd.scale(total)), f_fwd, 1.0, .{ .joints = .{ j2, 0, 0, 0 }, .weights = .{ 1, 0, 0, 0 } }, finger_segs, true);
    }

    return b.finish(a);
}

fn generateTextures(gpa: Allocator, a: Allocator, o: Options) Allocator.Error![]const *const Texture {
    const size = o.texture_size;
    const raw = try gpa.alloc([4]u8, @as(usize, size) * size);
    defer gpa.free(raw);

    const out = try a.alloc(*const Texture, 7);
    const n: f32 = @floatFromInt(size);

    // 0: Chef coat albedo
    for (0..size) |y| for (0..size) |x| {
        const u = (@as(f32, @floatFromInt(x)) + 0.5) / n;
        const v = (@as(f32, @floatFromInt(y)) + 0.5) / n;
        raw[y * size + x] = Framebuffer.encode(coatAlbedo(u, v, o));
    };
    out[0] = try bakeMipmapped(a, size, .srgb, raw);

    // 1: Chef coat normal map
    for (0..size) |y| for (0..size) |x| {
        const u = (@as(f32, @floatFromInt(x)) + 0.5) / n;
        const v = (@as(f32, @floatFromInt(y)) + 0.5) / n;
        raw[y * size + x] = normalFromHeight(coatHeight, o, u, v, 1.0 / n, 1.8);
    };
    out[1] = try bakeMipmapped(a, size, .linear, raw);

    // 2: Chef coat metallic-roughness (G = roughness, B = metallic)
    for (0..size) |y| for (0..size) |x| {
        const u = (@as(f32, @floatFromInt(x)) + 0.5) / n;
        const v = (@as(f32, @floatFromInt(y)) + 0.5) / n;
        const h = coatHeight(u, v, o);
        const rough = std.math.clamp(0.88 - h * 0.06, 0.72, 0.96);
        raw[y * size + x] = .{ 255, unormByte(rough), 0, 255 };
    };
    out[2] = try bakeMipmapped(a, size, .linear, raw);

    // 3: Chef coat ambient occlusion (R = AO)
    for (0..size) |y| for (0..size) |x| {
        const u = (@as(f32, @floatFromInt(x)) + 0.5) / n;
        const v = (@as(f32, @floatFromInt(y)) + 0.5) / n;
        const ao = coatOcclusion(u, v);
        raw[y * size + x] = .{ unormByte(ao), 255, 255, 255 };
    };
    out[3] = try bakeMipmapped(a, size, .linear, raw);

    // 4: Skin / glove albedo
    for (0..size) |y| for (0..size) |x| {
        const u = (@as(f32, @floatFromInt(x)) + 0.5) / n;
        const v = (@as(f32, @floatFromInt(y)) + 0.5) / n;
        raw[y * size + x] = Framebuffer.encode(skinAlbedo(u, v, o));
    };
    out[4] = try bakeMipmapped(a, size, .srgb, raw);

    // 5: Skin / glove normal map
    for (0..size) |y| for (0..size) |x| {
        const u = (@as(f32, @floatFromInt(x)) + 0.5) / n;
        const v = (@as(f32, @floatFromInt(y)) + 0.5) / n;
        raw[y * size + x] = normalFromHeight(skinHeight, o, u, v, 1.0 / n, if (o.gloves != null) 2.2 else 1.5);
    };
    out[5] = try bakeMipmapped(a, size, .linear, raw);

    // 6: Skin / glove metallic-roughness
    for (0..size) |y| for (0..size) |x| {
        const u = (@as(f32, @floatFromInt(x)) + 0.5) / n;
        const v = (@as(f32, @floatFromInt(y)) + 0.5) / n;
        const rough = skinRoughness(u, v, o);
        raw[y * size + x] = .{ 255, unormByte(rough), 0, 255 };
    };
    out[6] = try bakeMipmapped(a, size, .linear, raw);

    return out;
}

fn bakeMipmapped(a: Allocator, size: u32, encoding: Texture.Encoding, raw: []const [4]u8) Allocator.Error!*const Texture {
    const base: Texture = .{
        .width = size,
        .height = size,
        .pixels = raw,
        .encoding = encoding,
        .wrap_u = .repeat,
        .wrap_v = .clamp,
    };
    const out = try a.create(Texture);
    out.* = try base.withMipmaps(a);
    return out;
}

fn normalFromHeight(comptime heightFn: fn (f32, f32, Options) f32, o: Options, u: f32, v: f32, step: f32, strength: f32) [4]u8 {
    const hx0 = heightFn(u - step, v, o);
    const hx1 = heightFn(u + step, v, o);
    const hy0 = heightFn(u, v - step, o);
    const hy1 = heightFn(u, v + step, o);
    // +U is right, and -V is up in zenity tangent space.
    const dx = (hx0 - hx1) / (2 * step) * strength * step * 64.0;
    const dy = (hy1 - hy0) / (2 * step) * strength * step * 64.0;
    const n = Vec3.init(dx, dy, 1).normalize();
    return .{
        unormByte(n.x * 0.5 + 0.5),
        unormByte(n.y * 0.5 + 0.5),
        unormByte(n.z * 0.5 + 0.5),
        255,
    };
}

fn coatHeight(u: f32, v: f32, _: Options) f32 {
    // 2x2 diagonal cotton twill weave + soft elbow/cuff cloth folds.
    const twill = @sin((u * 72 + v * 72) * std.math.tau) * 0.35 + @sin((u * 72 - v * 72) * std.math.tau) * 0.15;
    const fold = noise.smooth(.init(u * 6, v * 14, 0.7), 11) * 0.35;
    const seam_band = @exp(-std.math.pow(f32, (v - 0.81) * 55.0, 2));
    const stitch = if (seam_band > 0.25) @cos(u * 48 * std.math.tau) * seam_band * 0.4 else 0;
    const cuff_ridge = @exp(-std.math.pow(f32, (v - 0.835) * 65.0, 2)) * 0.65;
    return twill * 0.35 + fold + cuff_ridge - stitch;
}

fn coatAlbedo(u: f32, v: f32, o: Options) Vec3 {
    const twill = 0.5 + 0.5 * @sin((u * 72 + v * 72) * std.math.tau);
    const grain = noise.smooth(.init(u * 10, v * 18, 1.3), 17) * 0.03;
    var color = o.coat_color.scale(0.94 + twill * 0.05 + grain);
    // Tailored accent piping / seam above the cuff.
    const piping = @exp(-std.math.pow(f32, (v - 0.815) * 85.0, 2));
    color = color.lerp(o.cuff_accent, piping * 0.85);
    // Subtle shading in the rolled/folded cuff crease and inside the cuff opening.
    const fold_shadow = @exp(-std.math.pow(f32, (v - 0.83) * 55.0, 2)) * 0.12;
    const inner = smoothstep((v - 0.94) / 0.06) * 0.42;
    return color.scale(1 - fold_shadow - inner);
}

fn coatOcclusion(u: f32, v: f32) f32 {
    _ = u;
    const fold = @exp(-std.math.pow(f32, (v - 0.83) * 50.0, 2)) * 0.18;
    const inner = smoothstep((v - 0.93) / 0.07) * 0.55;
    return std.math.clamp(1.0 - fold - inner, 0.25, 1.0);
}

fn nailMask(u: f32, v: f32) struct { plate: f32, rim: f32, lunula: f32 } {
    if (v < 0.89 or @abs(u - 0.5) > 0.26) return .{ .plate = 0, .rim = 0, .lunula = 0 };
    const du = (u - 0.5) / 0.155;
    const dv = (v - 0.944) / 0.034;
    // Rounded rectangle / oval nail plate.
    const d = @sqrt(du * du * du * du + dv * dv * dv * dv);
    const plate = 1.0 - smoothstep((d - 0.88) / 0.16);
    const rim = @exp(-std.math.pow(f32, (d - 0.94) * 14.0, 2));
    const lunula = plate * (1.0 - smoothstep((v - 0.922) / 0.012));
    return .{ .plate = plate, .rim = rim, .lunula = lunula };
}

fn skinAlbedo(u: f32, v: f32, o: Options) Vec3 {
    if (o.gloves) |glove_color| {
        const grip = gloveGrip(u, v);
        const cuff = smoothstep((0.06 - v) / 0.05) * 0.12;
        return glove_color.scale(0.95 + grip * 0.08 - cuff);
    }
    const base = o.skin_tone;
    const mottle = noise.smooth(.init(u * 14, v * 22, 0.4), 23) * 0.055;
    const pores = noise.smooth(.init(u * 48, v * 64, 2.1), 31) * 0.02;
    // Slightly warmer/lighter on inner forearm & palm (u > 0.5 for forearm/palm, u near 0/1 for fingers).
    const palm_side = if (v < 0.72) smoothstep((u - 0.45) / 0.15) * (1 - smoothstep((u - 0.90) / 0.10)) else @max(1 - smoothstep(u / 0.25), smoothstep((u - 0.75) / 0.25));
    const palm_tint = base.lerp(.init(0.86, 0.65, 0.56), 0.28);
    var color = base.lerp(palm_tint, palm_side * 0.65).scale(1.0 + mottle + pores);

    // Wrist & palm crease shading.
    const wrist_crease = @exp(-std.math.pow(f32, (v - 0.435) * 90.0, 2)) * palm_side * 0.16;
    const palm_crease = palmCrease(u, v) * 0.16;
    const knuckle_blush = @exp(-std.math.pow(f32, (v - 0.69) * 32.0, 2)) * (1 - palm_side) * 0.14;
    const finger_crease = fingerCrease(u, v) * 0.13;
    color = color.lerp(base.mul(.init(1.05, 0.65, 0.58)), knuckle_blush);
    color = color.scale(1.0 - wrist_crease - palm_crease - finger_crease);

    // Fingernails on dorsal fingertips.
    const nail = nailMask(u, v);
    if (nail.plate > 0.001) {
        const nail_bed = base.lerp(.init(0.92, 0.72, 0.68), 0.62);
        const nail_tip = Vec3.init(0.94, 0.89, 0.82);
        const free_edge = smoothstep((v - 0.962) / 0.015);
        var nail_col = nail_bed.lerp(nail_tip, free_edge * 0.75);
        nail_col = nail_col.lerp(.init(0.93, 0.87, 0.82), nail.lunula * 0.48);
        color = color.lerp(nail_col, nail.plate);
        color = color.scale(1.0 - nail.rim * 0.14);
    }
    return color;
}

fn skinHeight(u: f32, v: f32, o: Options) f32 {
    if (o.gloves != null) {
        const cuff = @exp(-std.math.pow(f32, (v - 0.03) * 70.0, 2)) * 0.4;
        return gloveGrip(u, v) * 0.45 + cuff;
    }
    const pores = noise.smooth(.init(u * 56, v * 72, 3.3), 41) * 0.18;
    const wrist_crease = @exp(-std.math.pow(f32, (v - 0.435) * 90.0, 2)) * 0.25;
    const palm_crease = palmCrease(u, v) * 0.45;
    const finger_crease = fingerCrease(u, v) * 0.38;
    const nail = nailMask(u, v);
    return pores - wrist_crease - palm_crease - finger_crease + nail.plate * 0.35 - nail.rim * 0.45;
}

fn skinRoughness(u: f32, v: f32, o: Options) f32 {
    if (o.gloves != null) {
        return std.math.clamp(0.42 - gloveGrip(u, v) * 0.08, 0.28, 0.55);
    }
    const base_rough = 0.56 + noise.smooth(.init(u * 24, v * 32, 0.9), 53) * 0.06;
    const nail = nailMask(u, v);
    return std.math.lerp(base_rough, 0.26, nail.plate);
}

fn gloveGrip(u: f32, v: f32) f32 {
    // Textured micro-dots on palm and fingertips.
    const on_palm = v > 0.46 and v < 0.70 and u > 0.52 and u < 0.98;
    const on_tip = v > 0.88 and (u < 0.26 or u > 0.74);
    if (!on_palm and !on_tip) return 0;
    const dx = @sin(u * 120 * std.math.tau);
    const dy = @sin(v * 120 * std.math.tau);
    return @max(0, dx * dy);
}

fn palmCrease(u: f32, v: f32) f32 {
    if (v < 0.46 or v > 0.70 or u < 0.52 or u > 0.96) return 0;
    const transverse = @exp(-std.math.pow(f32, (v - (0.61 + (u - 0.74) * 0.08)) * 95.0, 2));
    const thenar = @exp(-std.math.pow(f32, (u - (0.66 + (v - 0.50) * 0.55)) * 45.0, 2)) * @exp(-std.math.pow(f32, (v - 0.54) * 14.0, 2));
    return @max(transverse, thenar);
}

fn fingerCrease(u: f32, v: f32) f32 {
    if (v < 0.74 or v > 0.91) return 0;
    const dorsal = @exp(-std.math.pow(f32, (u - 0.5) * 4.5, 2));
    const j1 = @exp(-std.math.pow(f32, (v - 0.815) * 105.0, 2));
    const j2 = @exp(-std.math.pow(f32, (v - 0.895) * 105.0, 2));
    return dorsal * @max(j1, j2);
}

fn smoothstep(t: f32) f32 {
    const x = std.math.clamp(t, 0, 1);
    return x * x * (3 - 2 * x);
}

fn unormByte(v: f32) u8 {
    return @intFromFloat(@round(std.math.clamp(v, 0, 1) * 255.0));
}

const testing = std.testing;

fn initAndPose(gpa: Allocator) !void {
    var arms = try ChefArms.init(gpa, .{ .texture_size = 32 });
    defer arms.deinit(gpa);
    for (arms.model.textures) |t| try t.validate();
    for (arms.model.meshes) |m| try m.validate();
    for (arms.model.materials) |mat| try mat.validate();

    arms.reach(.right, .{
        .wrist = .init(0.14, -0.15, -0.38),
        .hand_rotation = Quat.fromEuler(.init(-0.1, 0.2, 0.4)),
        .hand = .knife,
    });
    arms.update();

    var out: std.ArrayList(Instance) = .empty;
    defer out.deinit(gpa);
    try arms.collect(gpa, .{}, &out);
    try testing.expectEqual(4, out.items.len);
    for (out.items) |inst| {
        try inst.validate();
        try inst.mesh.validate();
    }
}

test "chef arms build valid textured meshes and survive allocation failures" {
    try testing.checkAllAllocationFailures(testing.allocator, initAndPose, .{});
}

test "every sleeve style and glove option builds valid textures and meshes" {
    const gpa = testing.allocator;
    for ([_]Sleeve{ .rolled, .long, .short }) |sleeve| {
        for ([_]?Vec3{ null, .init(0.08, 0.08, 0.09) }) |gloves| {
            var arms = try ChefArms.init(gpa, .{
                .sleeve = sleeve,
                .gloves = gloves,
                .skin_tone = SkinTone.dark.color(),
                .texture_size = 64,
            });
            defer arms.deinit(gpa);
            for (arms.model.textures) |t| try t.validate();
            for (arms.model.meshes) |m| try m.validate();
            for (arms.model.materials) |mat| try mat.validate();
        }
    }
}

test "articulated wrist reaches target and forearm twist absorbs pronation" {
    const gpa = testing.allocator;
    var arms = try ChefArms.init(gpa, .{ .texture_size = 32 });
    defer arms.deinit(gpa);

    const target_wrist: Vec3 = .init(0.16, -0.18, -0.36);
    // Pronate / supinate palm sideways by 70 degrees around forearm axis.
    const hand_rot = Quat.fromAxisAngle(.init(0, 0, -1), 1.2);
    arms.reach(.right, .{
        .wrist = target_wrist,
        .hand_rotation = hand_rot,
        .hand = .pan,
    });
    arms.update();

    const wrist_node = arms.joints[1].wrist;
    const actual_wrist = arms.actor.nodes[wrist_node].cols[3].xyz();
    try testing.expect(actual_wrist.distance(target_wrist) < 1e-3);

    // Forearm twist bone took the axial pronation, keeping wrist roll small.
    const twist_angle = ik.twistAngle(arms.actor.pose[arms.joints[1].forearm_twist].rotation, rest_along);
    try testing.expect(@abs(twist_angle) > 0.8);

    // Grip socket stays slightly below/in front of the wrist inside the palm.
    const grip = arms.gripTransform(.right, .{});
    try testing.expect(grip.translation.distance(actual_wrist) > 0.04 and grip.translation.distance(actual_wrist) < 0.11);
}

test "pinch grip brings thumb and index tips close together" {
    const gpa = testing.allocator;
    var arms = try ChefArms.init(gpa, .{ .texture_size = 32 });
    defer arms.deinit(gpa);
    const specs = fingerSpecs(.left);

    arms.reach(.left, .{ .wrist = .init(-0.15, -0.15, -0.36), .hand = .open });
    arms.update();
    const open_thumb = arms.actor.nodes[arms.joints[0].fingers[0][2]].transformPoint(.init(0, 0, -specs[0].lengths[2]));
    const open_index = arms.actor.nodes[arms.joints[0].fingers[1][2]].transformPoint(.init(0, 0, -specs[1].lengths[2]));
    const open_gap = open_thumb.distance(open_index);

    arms.reach(.left, .{ .wrist = .init(-0.15, -0.15, -0.36), .hand = .pinch });
    arms.update();
    const pinch_thumb = arms.actor.nodes[arms.joints[0].fingers[0][2]].transformPoint(.init(0, 0, -specs[0].lengths[2]));
    const pinch_index = arms.actor.nodes[arms.joints[0].fingers[1][2]].transformPoint(.init(0, 0, -specs[1].lengths[2]));
    const pinch_gap = pinch_thumb.distance(pinch_index);

    const pinch_pos = arms.pinchTransform(.left, .{}).translation;
    const pinch_mid = pinch_thumb.add(pinch_index).scale(0.5);
    try testing.expect(pinch_gap < open_gap * 0.55);
    try testing.expect(pinch_gap < 0.02);
    try testing.expect(pinch_pos.distance(pinch_mid) < 0.02);
}

test "hand poses are mirror symmetric and finger bases attach to palm" {
    const gpa = testing.allocator;
    var arms = try ChefArms.init(gpa, .{ .texture_size = 32 });
    defer arms.deinit(gpa);

    arms.actor.rest();
    arms.actor.updateNodes();

    // Knuckles sit within ~9 cm of the wrist at the distal palm rather than detached in front.
    const left_wrist = arms.actor.nodes[arms.joints[0].wrist].cols[3].xyz();
    for (arms.joints[0].fingers) |chain| {
        const knuckle = arms.actor.nodes[chain[0]].cols[3].xyz();
        try testing.expect(knuckle.distance(left_wrist) < 0.09);
    }

    const left_specs = fingerSpecs(.left);
    const right_specs = fingerSpecs(.right);
    for ([_]HandPose{ .open, .relaxed, .pinch, .knife, .pan, .fist, .cup, .point }) |pose| {
        arms.setHandPose(.left, pose);
        arms.setHandPose(.right, pose);
        arms.actor.updateNodes();

        const lw_inv = arms.actor.nodes[arms.joints[0].wrist].inverse().?;
        const rw_inv = arms.actor.nodes[arms.joints[1].wrist].inverse().?;
        for (0..5) |fi| {
            const l_tip = lw_inv.mul(arms.actor.nodes[arms.joints[0].fingers[fi][2]]).transformPoint(.init(0, 0, -left_specs[fi].lengths[2]));
            const r_tip = rw_inv.mul(arms.actor.nodes[arms.joints[1].fingers[fi][2]]).transformPoint(.init(0, 0, -right_specs[fi].lengths[2]));
            try testing.expectApproxEqAbs(-l_tip.x, r_tip.x, 1e-4);
            try testing.expectApproxEqAbs(l_tip.y, r_tip.y, 1e-4);
            try testing.expectApproxEqAbs(l_tip.z, r_tip.z, 1e-4);
        }
    }
}

test "chef arms render cleanly on the CPU" {
    const gpa = testing.allocator;
    var arms = try ChefArms.init(gpa, .{ .texture_size = 64 });
    defer arms.deinit(gpa);
    arms.reach(.left, .{
        .wrist = .init(-0.14, -0.12, -0.36),
        .hand_rotation = Quat.fromEuler(.init(-0.2, -0.25, 0.3)),
        .hand = .cup,
    });
    arms.reach(.right, .{
        .wrist = .init(0.14, -0.10, -0.38),
        .hand_rotation = Quat.fromEuler(.init(-0.25, 0.2, -0.5)),
        .hand = .knife,
    });
    arms.update();

    var instances: std.ArrayList(Instance) = .empty;
    defer instances.deinit(gpa);
    try arms.collect(gpa, .{}, &instances);

    var fb: Framebuffer = try .init(gpa, 160, 120);
    defer fb.deinit(gpa);
    try zenity.render(gpa, &fb, .{
        .camera = .{ .position = .init(0, 0.12, 0.15), .target = .init(0, -0.12, -0.40) },
        .light = .{ .direction = .init(-0.4, -1, -0.6), .color = .splat(1.1) },
        .ambient = .splat(0.25),
        .instances = instances.items,
    });

    // Verify both coat and skin pixels rendered visibly against the dark background.
    var lit_pixels: usize = 0;
    var warm_skin_pixels: usize = 0;
    for (fb.pixels) |p| {
        if (p[0] > 20 or p[1] > 20 or p[2] > 20) lit_pixels += 1;
        if (p[0] > p[2] and p[0] - p[2] > 15 and p[0] > 40) warm_skin_pixels += 1;
    }
    try testing.expect(lit_pixels > 500);
    try testing.expect(warm_skin_pixels > 100);
}
