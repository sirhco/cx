//! Agent front door: the turn loop (`loop.runTurn`), system prompt assembly
//! (`prompt.build`), and the interface a UI implements (`surface.Surface`).
const std = @import("std");
pub const loop = @import("loop.zig");
pub const gate = @import("gate.zig");
pub const prompt = @import("prompt.zig");
pub const surface = @import("surface.zig");
pub const Child = loop.Child;
/// The loop's test harness, for the tests of `subagent` (M3b). Not used outside tests.
pub const test_loop = @import("test_loop.zig");
pub const compact = @import("compact.zig");
pub const hooks_glue = @import("hooks_glue.zig");
pub const compactNow = compact.compactNow;

pub const Turn = loop.Turn;
pub const TurnResult = loop.TurnResult;
pub const runTurn = loop.runTurn;
pub const runTurnShown = loop.runTurnShown;
pub const Surface = surface.Surface;
pub const Decision = surface.Decision;
pub const Ask = surface.Ask;
pub const storeErrorText = gate.storeErrorText;
/// M4b-1 R25: the framing rules of prompt blocks, for `workflow`'s prompts.
pub const writeAttr = prompt.writeAttr;
pub const writeDefused = prompt.writeDefused;

test {
    std.testing.refAllDecls(@This());
    _ = @import("gate.zig");
    _ = @import("loop.zig");
    _ = @import("loop_test.zig");
    _ = @import("compactor_run_test.zig");
    _ = @import("compact.zig");
    _ = @import("loop_compact_test.zig");
    _ = @import("hooks_glue.zig");
    _ = @import("loop_hooks_test.zig");
    _ = @import("loop_mcp_test.zig");
    _ = @import("loop_agent_test.zig");
    _ = @import("loop_task_test.zig");
    _ = @import("prompt.zig");
    _ = @import("surface.zig");
}
