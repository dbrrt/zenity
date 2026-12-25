//! An image loaded from a file. Owns its pixels.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Texture = @import("Texture.zig");

const Image = @This();

/// Limits the memory that a small malicious file can demand.
pub const max_size = 16384;

width: u32,
height: u32,
/// Row by row from the top left, with alpha that has not been multiplied into the colour.
pixels: [][4]u8,

pub const DecodeError = error{
    /// The file is damaged, or not of the expected kind.
    InvalidImage,
    /// The file is valid but uses a feature that is not implemented.
    UnsupportedImage,
    ImageTooLarge,
} || Allocator.Error;

pub fn deinit(image: Image, gpa: Allocator) void {
    gpa.free(image.pixels);
}

/// Borrows the pixels, so the image must outlive the texture.
pub fn texture(image: Image) Texture {
    return .{ .width = image.width, .height = image.height, .pixels = image.pixels };
}
