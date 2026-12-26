//! Moves solid bodies as in the real world. Units are metres, kilograms and seconds, unless gravity
//! is changed to suit others.

pub const World = @import("physics/World.zig");
pub const Shape = @import("physics/shape.zig").Shape;
pub const Body = World.Body;
pub const Id = World.Id;

test {
    _ = World;
    _ = @import("physics/Mat3.zig");
    _ = @import("physics/shape.zig");
    _ = @import("physics/gjk.zig");
    _ = @import("physics/Polytope.zig");
    _ = @import("physics/collide.zig");
    _ = @import("physics/solver.zig");
}
