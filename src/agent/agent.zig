//! Agent front door: the turn loop (`loop.runTurn`), system prompt assembly
//! (`prompt.build`), and the interface a UI implements (`surface.Surface`).
const std = @import("std");
pub const loop = @import("loop.zig");
pub const prompt = @import("prompt.zig");
pub const surface = @import("surface.zig");

pub const Turn = loop.Turn;
pub const TurnResult = loop.TurnResult;
pub const runTurn = loop.runTurn;
pub const Surface = surface.Surface;
pub const Decision = surface.Decision;

test {
    std.testing.refAllDecls(@This());
    _ = @import("loop.zig");
    _ = @import("prompt.zig");
    _ = @import("surface.zig");
}
