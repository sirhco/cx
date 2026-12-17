//! The primary agent of a turn, as `agent.Turn` takes it (M3b R6–R8).
const std = @import("std");
const agent = @import("../agent/agent.zig");
const tools = @import("../tools/tools.zig");
const permissions = @import("../permissions/permissions.zig");
const defs = @import("defs.zig");

/// What a turn points at; it must not move while the turn runs.
pub const Running = struct {
    agent: *const defs.Agent,
    offered: tools.Offered,
    rules: [1]permissions.decide.AgentRules,

    pub fn init(self: *Running, x: *const defs.Agent) void {
        self.* = .{
            .agent = x,
            .offered = .{ .agent = x.name, .ctx = x, .allowsFn = allows },
            .rules = .{.{ .agent = x.name, .rules = x.rules }},
        };
    }

    /// Sets the turn's tools, rules, prompt and step cap. `max_steps`: the config's.
    pub fn apply(self: *const Running, turn: *agent.Turn, max_steps: u32) void {
        const x = self.agent;
        turn.offered = if (x.tools.all) null else &self.offered;
        turn.agent_rules = if (x.rules.len > 0) &self.rules else &.{};
        turn.agent_prompt = if (x.prompt.len == 0) null else .{
            .agent = x.name,
            .text = x.prompt,
            .project_source = if (x.prompt_source == .project) x.prompt_path else null,
        };
        turn.max_steps = if (x.steps) |s| @min(s, max_steps) else null;
    }
};

fn allows(ctx: *const anyopaque, name: []const u8) bool {
    const x: *const defs.Agent = @ptrCast(@alignCast(ctx));
    return x.tools.offers(name);
}

test "M3b R1, R6–R8: an agent set into a turn" {
    var turn: agent.Turn = undefined;
    var r: Running = undefined;
    r.init(&defs.builtins[1]); // plan
    r.apply(&turn, 200);
    try std.testing.expect(turn.offered.?.allows("read") and !turn.offered.?.allows("write"));
    try std.testing.expectEqualStrings("plan", turn.offered.?.agent);
    try std.testing.expectEqualStrings("plan", turn.agent_rules[0].agent);
    try std.testing.expectEqual(@as(usize, 3), turn.agent_rules[0].rules.len);
    try std.testing.expectEqualStrings(defs.plan_prompt, turn.agent_prompt.?.text);
    try std.testing.expectEqual(null, turn.agent_prompt.?.project_source);
    try std.testing.expectEqual(null, turn.max_steps);
    r.init(&defs.builtins[2]); // explore: 100 steps
    r.apply(&turn, 50);
    try std.testing.expectEqual(@as(?u32, 50), turn.max_steps);
    r.apply(&turn, 200);
    try std.testing.expectEqual(@as(?u32, 100), turn.max_steps);
    r.init(&defs.builtins[0]); // build: everything, nothing more
    r.apply(&turn, 200);
    try std.testing.expect(turn.offered == null and turn.agent_rules.len == 0 and turn.agent_prompt == null);
    const foo: defs.Agent = .{ .name = "foo", .prompt = "P", .prompt_source = .project, .prompt_path = ".cx/agents/foo.md" };
    r.init(&foo);
    r.apply(&turn, 200);
    try std.testing.expectEqualStrings(".cx/agents/foo.md", turn.agent_prompt.?.project_source.?);
}
