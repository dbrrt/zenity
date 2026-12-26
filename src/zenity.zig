//! Zenity: a 3D engine in pure Zig.
//!
//! Conventions: right-handed, Y up, cameras look along -Z, depth is 0 (near) to 1 (far),
//! matrices are column-major and multiply column vectors, front faces are counter-clockwise,
//! and colours are linear RGB until they are written to a framebuffer.

const builtin = @import("builtin");

pub const math = @import("math.zig");
pub const Vec3 = math.Vec3;
pub const Vec4 = math.Vec4;
pub const Mat4 = math.Mat4;
pub const Quat = math.Quat;

pub const geometry = @import("geometry.zig");
pub const Aabb = geometry.Aabb;
pub const Sphere = geometry.Sphere;
pub const Plane = geometry.Plane;
pub const Ray = geometry.Ray;
pub const Frustum = geometry.Frustum;

const scene = @import("scene.zig");
pub const Vertex = scene.Vertex;
pub const Mesh = scene.Mesh;
pub const Material = scene.Material;
pub const Texture = @import("Texture.zig");
pub const Environment = @import("Environment.zig");
pub const Surroundings = scene.Surroundings;
pub const Line = scene.Line;
pub const LineList = @import("LineList.zig");
pub const Finish = @import("finish.zig").Finish;
pub const Transform = scene.Transform;
pub const Instance = scene.Instance;
pub const Camera = scene.Camera;
pub const DirectionalLight = scene.DirectionalLight;
pub const PointLight = scene.PointLight;
pub const AreaLight = scene.AreaLight;
pub const Fog = scene.Fog;
pub const Scene = scene.Scene;
pub const meshes = scene.meshes;
pub const Graph = @import("Graph.zig");
pub const shapes = @import("shapes.zig");
pub const mesh_tools = @import("mesh_tools.zig");

pub const Framebuffer = @import("Framebuffer.zig");
pub const Image = @import("Image.zig");
pub const png = @import("png.zig");
pub const jpeg = @import("jpeg.zig");
pub const qoi = @import("qoi.zig");
pub const bmp = @import("bmp.zig");
pub const tga = @import("tga.zig");
pub const Files = @import("Files.zig");
pub const Model = @import("Model.zig");
pub const obj = @import("obj.zig");
pub const animation = @import("animation.zig");
pub const skinning = @import("skinning.zig");
pub const Actor = @import("Actor.zig");
pub const morphing = @import("morphing.zig");
pub const easing = @import("easing.zig");
pub const ik = @import("ik.zig");
pub const Input = @import("Input.zig");
pub const controls = @import("controls.zig");
pub const picking = @import("picking.zig");
pub const Bvh = @import("Bvh.zig");
pub const MeshTree = @import("MeshTree.zig");
pub const Picker = @import("Picker.zig");
pub const Rect = scene.Rect;
pub const Font = @import("Font.zig");
pub const text = @import("text.zig");
pub const truetype = @import("truetype.zig");
pub const Ui = @import("Ui.zig");
pub const physics = @import("physics.zig");
pub const noise = @import("noise.zig");
pub const Terrain = @import("Terrain.zig");
pub const Particles = @import("Particles.zig");
pub const parallel = @import("parallel.zig");
pub const sky = @import("sky.zig");
pub const trace = @import("trace.zig");
pub const Probes = @import("Probes.zig");
pub const Spray = @import("Spray.zig");
pub const curves = @import("curves.zig");
pub const triangulate = @import("triangulate.zig");
pub const sdf = @import("sdf.zig");
pub const path = @import("path.zig");
pub const NavMesh = @import("NavMesh.zig");
pub const simplify = @import("simplify.zig");
pub const lod = @import("lod.zig");
pub const Sound = @import("Sound.zig");
pub const wav = @import("wav.zig");
pub const Mixer = @import("Mixer.zig");
pub const x11 = @import("x11.zig");
pub const load = @import("load.zig");
pub const scene_file = @import("scene_file.zig");
pub const hdr = @import("hdr.zig");
pub const stl = @import("stl.zig");
pub const ply = @import("ply.zig");
pub const glb = @import("glb.zig");
pub const gltf = @import("gltf.zig");

const raster = @import("raster.zig");
pub const render = raster.render;
pub const renderOn = raster.renderOn;
pub const RenderError = raster.RenderError;

/// Browser output. Available only when compiling for WebAssembly.
pub const web = if (builtin.target.cpu.arch.isWasm()) @import("web.zig") else @compileError("zenity.web needs a WebAssembly target");
const gpu = @import("gpu.zig");

comptime {
    // Analysis is lazy, so name what must keep compiling where there is no operating system.
    if (builtin.target.os.tag == .freestanding) {
        _ = &render;
        _ = &Framebuffer.init;
        _ = &Framebuffer.deinit;
        _ = &png.write;
        _ = &png.decode;
        _ = &web.Renderer.render;
        _ = &web.Renderer.addMesh;
        _ = &web.Renderer.removeMesh;
        _ = &web.Renderer.addTexture;
        _ = &web.Renderer.removeTexture;
        _ = &web.Renderer.updateMesh;
        _ = &web.Renderer.addActor;
        _ = &web.Renderer.removeActor;
        _ = &web.Renderer.poseActor;
        _ = &web.Renderer.addSpray;
        _ = &web.Renderer.removeSpray;
        _ = &web.Renderer.updateSpray;
        _ = &web.capturePointer;
        _ = &web.Renderer.addEnvironment;
        _ = &web.Renderer.removeEnvironment;
        _ = &web.Renderer.createBatch;
        _ = &web.Renderer.destroyBatch;
    }
}

test {
    _ = math;
    _ = geometry;
    _ = scene;
    _ = @import("arrange.zig");
    _ = @import("gather.zig");
    _ = Texture;
    _ = Environment;
    _ = LineList;
    _ = Model;
    _ = jpeg;
    _ = qoi;
    _ = bmp;
    _ = tga;
    _ = Files;
    _ = obj;
    _ = gltf;
    _ = load;
    _ = scene_file;
    _ = x11;
    _ = Sound;
    _ = wav;
    _ = Mixer;
    _ = @import("parallel.zig");
    _ = simplify;
    _ = lod;
    _ = sdf;
    _ = path;
    _ = NavMesh;
    _ = curves;
    _ = triangulate;
    _ = noise;
    _ = Terrain;
    _ = Particles;
    _ = sky;
    _ = trace;
    _ = Probes;
    _ = @import("area.zig");
    _ = @import("fog.zig");
    _ = @import("LightGrid.zig");
    _ = @import("denoise.zig");
    _ = Spray;
    _ = physics;
    _ = Ui;
    _ = truetype;
    _ = Font;
    _ = text;
    _ = @import("overlay.zig");
    _ = Picker;
    _ = MeshTree;
    _ = Bvh;
    _ = picking;
    _ = controls;
    _ = Input;
    _ = ik;
    _ = easing;
    _ = morphing;
    _ = Actor;
    _ = skinning;
    _ = animation;
    _ = hdr;
    _ = glb;
    _ = ply;
    _ = stl;
    _ = @import("finish.zig");
    _ = Graph;
    _ = shapes;
    _ = mesh_tools;
    _ = Framebuffer;
    _ = png;
    _ = raster;
    _ = @import("shading.zig");
    _ = @import("shadows.zig");
    _ = gpu;
}
