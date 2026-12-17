//! What a turn's agent offers (M3b R6): a predicate over tool names. `subagent` makes it;
//! `agent` reads it for the tools it sends and the calls it refuses, and `toolbox` for what
//! `search` lists and `call` runs.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const mcp_tools = @import("mcp_tools.zig");

pub const Offered = struct {
    /// The agent's name, for R6's text.
    agent: []const u8,
    ctx: *const anyopaque,
    allowsFn: *const fn (ctx: *const anyopaque, name: []const u8) bool,

    pub fn allows(o: *const Offered, name: []const u8) bool {
        return o.allowsFn(o.ctx, name);
    }
};

/// Whether the model is offered `name`. `o` null: every tool. `toolbox`: when the set uses it
/// and the agent allows one of its tools; whether the agent allows the name `toolbox` itself
/// does not count (a `toolbox` entry by itself allows nothing).
pub fn offers(o: ?*const Offered, set: ?*const mcp_tools.McpSet, name: []const u8) bool {
    const x = o orelse return true;
    if (!std.mem.eql(u8, name, mcp_tools.toolbox_name)) return x.allows(name);
    const s = set orelse return false;
    if (!s.toolbox) return false;
    for (s.items) |it| if (x.allows(it.entry.name)) return true;
    return false;
}

/// R6's failed result. `name` comes from the model: cleaned, at most 64 bytes.
pub fn notAvailable(arena: std.mem.Allocator, name: []const u8, agent: []const u8) error{OutOfMemory}![]const u8 {
    const clean = try shared.sanitize.line(arena, name);
    var n = @min(clean.len, 64);
    while (n > 0 and n < clean.len and clean[n] & 0xC0 == 0x80) n -= 1;
    return std.fmt.allocPrint(arena, "tool '{s}' is not available to agent {s}", .{ clean[0..n], agent });
}
