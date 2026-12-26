//! Calls into zenity.js, which passes them on to WebGPU.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// Refers to an object held by the page.
pub const Handle = enum(u32) {
    none = 0,
    _,

    /// How zenity.js recognises objects inside descriptions.
    pub fn jsonStringify(handle: Handle, jw: anytype) !void {
        try jw.write(.{ .@"$" = @intFromEnum(handle) });
    }
};

const extern_fns = struct {
    extern "zenity" fn fail(ptr: [*]const u8, len: usize) void;
    extern "zenity" fn canvasIsBgra() bool;
    extern "zenity" fn canvasView() Handle;
    extern "zenity" fn create(method: [*]const u8, method_len: usize, json: [*]const u8, json_len: usize) Handle;
    extern "zenity" fn createView(texture: Handle, json: [*]const u8, json_len: usize) Handle;
    extern "zenity" fn release(handle: Handle) void;
    extern "zenity" fn writeBuffer(buffer: Handle, offset: usize, ptr: [*]const u8, len: usize) void;
    extern "zenity" fn writeTexture(json: [*]const u8, json_len: usize, ptr: [*]const u8, len: usize) void;
    extern "zenity" fn beginPass(json: [*]const u8, json_len: usize) void;
    extern "zenity" fn beginComputePass() void;
    extern "zenity" fn dispatch(groups: u32) void;
    extern "zenity" fn setPipeline(pipeline: Handle) void;
    extern "zenity" fn setBindGroup(index: u32, group: Handle) void;
    extern "zenity" fn setVertexBuffer(slot: u32, buffer: Handle, offset: usize) void;
    extern "zenity" fn setIndexBuffer(buffer: Handle) void;
    extern "zenity" fn draw(vertices: u32, instances: u32, first_instance: u32) void;
    extern "zenity" fn drawIndexed(indices: u32, instances: u32, first_instance: u32) void;
    extern "zenity" fn drawIndexedIndirect(buffer: Handle, offset: usize) void;
    extern "zenity" fn endPass() void;
    extern "zenity" fn submit() void;
    extern "zenity" fn capturePointer(wanted: bool) void;
};

/// Stops the page's frame loop and reports `message`.
pub fn fail(message: []const u8) void {
    extern_fns.fail(message.ptr, message.len);
}

pub const canvasIsBgra = extern_fns.canvasIsBgra;
/// The image to draw this frame to. Release it after `submit`.
pub const canvasView = extern_fns.canvasView;
/// Also frees the memory of buffers and textures.
pub const release = extern_fns.release;
pub const beginComputePass = extern_fns.beginComputePass;
pub const dispatch = extern_fns.dispatch;
pub const setPipeline = extern_fns.setPipeline;
pub const setBindGroup = extern_fns.setBindGroup;
pub fn setVertexBuffer(slot: u32, buffer: Handle) void {
    extern_fns.setVertexBuffer(slot, buffer, 0);
}

/// Starts at `offset`, in bytes.
pub const setVertexBufferAt = extern_fns.setVertexBuffer;
pub const setIndexBuffer = extern_fns.setIndexBuffer;
pub const draw = extern_fns.draw;
pub const drawIndexed = extern_fns.drawIndexed;
pub const drawIndexedIndirect = extern_fns.drawIndexedIndirect;
pub const endPass = extern_fns.endPass;
pub const submit = extern_fns.submit;
pub const capturePointer = extern_fns.capturePointer;

/// Calls `method` of GPUDevice, such as "createBuffer", with `descriptor` as its argument.
pub fn create(gpa: Allocator, method: []const u8, descriptor: anytype) Allocator.Error!Handle {
    const json = try stringify(gpa, descriptor);
    defer gpa.free(json);
    return extern_fns.create(method.ptr, method.len, json.ptr, json.len);
}

pub fn createView(gpa: Allocator, texture: Handle, descriptor: anytype) Allocator.Error!Handle {
    const json = try stringify(gpa, descriptor);
    defer gpa.free(json);
    return extern_fns.createView(texture, json.ptr, json.len);
}

pub fn writeBuffer(buffer: Handle, offset: usize, bytes: []const u8) void {
    if (bytes.len > 0) extern_fns.writeBuffer(buffer, offset, bytes.ptr, bytes.len);
}

/// `target` has the arguments of GPUQueue.writeTexture other than the data: `to`, `layout`, `size`.
pub fn writeTexture(gpa: Allocator, target: anytype, bytes: []const u8) Allocator.Error!void {
    const json = try stringify(gpa, target);
    defer gpa.free(json);
    extern_fns.writeTexture(json.ptr, json.len, bytes.ptr, bytes.len);
}

pub fn beginPass(gpa: Allocator, descriptor: anytype) Allocator.Error!void {
    const json = try stringify(gpa, descriptor);
    defer gpa.free(json);
    extern_fns.beginPass(json.ptr, json.len);
}

fn stringify(gpa: Allocator, value: anytype) Allocator.Error![]u8 {
    return std.json.Stringify.valueAlloc(gpa, value, .{ .emit_null_optional_fields = false });
}

/// Values of GPUBufferUsage.
pub const buffer_usage = struct {
    pub const copy_dst = 0x08;
    pub const index = 0x10;
    pub const vertex = 0x20;
    pub const uniform = 0x40;
    pub const storage = 0x80;
    pub const indirect = 0x100;
};

/// Values of GPUTextureUsage.
pub const texture_usage = struct {
    pub const copy_dst = 0x02;
    pub const texture_binding = 0x04;
    pub const render_attachment = 0x10;
};

/// Values of GPUShaderStage.
pub const stage = struct {
    pub const vertex = 0x1;
    pub const fragment = 0x2;
    pub const compute = 0x4;
};
