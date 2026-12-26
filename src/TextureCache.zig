//! Loads the textures of a model, each once.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Texture = @import("Texture.zig");
const Image = @import("Image.zig");
const Files = @import("Files.zig");
const Model = @import("Model.zig");

const TextureCache = @This();

/// Owns the result.
gpa: Allocator,
/// For what is needed only while loading.
temp: Allocator,
files: ?Files,
missing: Missing,
known: std.AutoArrayHashMapUnmanaged(Key, *Texture) = .empty,
/// Turns names into numbers.
names: std.StringArrayHashMapUnmanaged(void) = .empty,

/// What to do about files that a model refers to but that cannot be found.
pub const Missing = enum { ignore, fail };

pub const Error = Model.ReadError || Files.Error || Image.DecodeError;

pub const Options = struct {
    encoding: Texture.Encoding,
    filter: Texture.Filter = .linear,
    wrap_u: Texture.Wrap = .repeat,
    wrap_v: Texture.Wrap = .repeat,
};

const Key = struct { name: usize, options: Options };

/// Null if the file is missing and that is to be ignored.
pub fn file(c: *TextureCache, name: []const u8, options: Options) Error!?*const Texture {
    const entry = try c.names.getOrPut(c.temp, name);
    if (!entry.found_existing) entry.key_ptr.* = try c.temp.dupe(u8, name);
    const key: Key = .{ .name = entry.index, .options = options };
    if (c.known.get(key)) |t| return t;
    const bytes = try readFile(c.temp, c.files, c.missing, name) orelse return null;
    return try c.add(key, bytes);
}

/// For images inside the model. `name` identifies the image.
pub fn embedded(c: *TextureCache, name: []const u8, bytes: []const u8, options: Options) Error!*const Texture {
    const entry = try c.names.getOrPut(c.temp, name);
    if (!entry.found_existing) entry.key_ptr.* = try c.temp.dupe(u8, name);
    const key: Key = .{ .name = entry.index, .options = options };
    return c.known.get(key) orelse c.add(key, bytes);
}

fn add(c: *TextureCache, key: Key, bytes: []const u8) Error!*const Texture {
    const image = try Image.decode(c.temp, bytes);
    defer image.deinit(c.temp);
    if (@max(image.width, image.height) > Texture.max_size) return error.ImageTooLarge;
    var t = image.texture();
    inline for (@typeInfo(Options).@"struct".field_names) |field_name| @field(t, field_name) = @field(key.options, field_name);
    const out = try c.gpa.create(Texture);
    out.* = try t.withMipmaps(c.gpa);
    try c.known.put(c.temp, key, out);
    return out;
}

/// Copies of everything that was loaded are not made: the materials point to the same textures.
pub fn textures(c: TextureCache) Allocator.Error![]const *const Texture {
    const out = try c.gpa.alloc(*const Texture, c.known.count());
    for (out, c.known.values()) |*o, t| o.* = t;
    return out;
}

/// The contents of a file, or null if it is missing and that is to be ignored.
pub fn readFile(gpa: Allocator, files: ?Files, missing: Missing, name: []const u8) Error!?[]u8 {
    const f = files orelse return if (missing == .fail) error.FileNotFound else null;
    return f.read(gpa, name) catch |err| if (err == error.FileNotFound and missing == .ignore) null else err;
}
