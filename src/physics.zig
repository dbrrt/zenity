//! Moves solid bodies as in the real world. Units are metres, kilograms and seconds, unless gravity
//! is changed to suit others.

pub const World = @import("physics/World.zig");
pub const Shape = @import("physics/shape.zig").Shape;
pub const Hull = @import("physics/Hull.zig");
pub const Surface = @import("physics/Surface.zig");
pub const Character = @import("physics/Character.zig");
pub const Body = World.Body;
pub const Id = World.Id;
pub const Filter = @import("physics/query.zig").Filter;
pub const Joint = @import("physics/joint.zig").Joint;

test {
    _ = World;
    _ = Character;
    _ = Hull;
    _ = Surface;
    _ = @import("physics/Mat3.zig");
    _ = @import("physics/shape.zig");
    _ = @import("physics/gjk.zig");
    _ = @import("physics/Polytope.zig");
    _ = @import("physics/collide.zig");
    _ = @import("physics/solver.zig");
    _ = @import("physics/joint.zig");
    _ = @import("physics/query.zig");
}
