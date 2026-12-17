//! Agents (M3b): what an agent is, where definitions come from, the agent of a turn, the text
//! of `cx agent list` and the title agent. `tools`, `agent`, `config` and `session` never
//! import this module.
const std = @import("std");
pub const defs = @import("defs.zig");
pub const frontmatter = @import("frontmatter.zig");
pub const Agent = defs.Agent;
pub const Mode = defs.Mode;

test {
    std.testing.refAllDecls(@This());
    _ = @import("defs.zig");
    _ = @import("frontmatter.zig");
}
