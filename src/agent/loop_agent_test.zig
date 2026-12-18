//! A turn under an agent (M3b R1, R6–R8): what is sent, what is refused, and what is asked.
//! `agent` never imports `subagent`, so the agent's allowlist is a local predicate here.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const tools = @import("../tools/tools.zig");
const mcp = @import("../mcp/mcp.zig");
const permissions = @import("../permissions/permissions.zig");
const loop = @import("loop.zig");
const test_loop = @import("test_loop.zig");
const chat = shared.chat;
const LoopHarness = test_loop.LoopHarness;

const gpa = std.testing.allocator;

/// Allows the names in `ctx`, a `*const []const []const u8`, and those that start with `mcp__a__`.
fn allowList(ctx: *const anyopaque, name: []const u8) bool {
    const names: *const []const []const u8 = @ptrCast(@alignCast(ctx));
    for (names.*) |n| if (std.mem.eql(u8, n, name)) return true;
    return std.mem.startsWith(u8, name, "mcp__a__");
}

const plan_names: []const []const u8 = &.{ "read", "glob", "grep" };
const plan: tools.Offered = .{ .agent = "plan", .ctx = @ptrCast(&plan_names), .allowsFn = allowList };

fn lastResult(h: *LoopHarness) chat.ToolResult {
    var i = h.history.items.len;
    while (i > 0) : (i -= 1) if (h.history.items[i - 1].tool_result) |r| return r;
    unreachable;
}

const Logged = struct { tools: []const []const u8, system_tail: []const u8 = "" };

/// The first request of the fake log.
fn firstRequest(h: *LoopHarness, a: std.mem.Allocator) !Logged {
    const log = try h.readFakeLog();
    const line = log[0 .. std.mem.indexOfScalar(u8, log, '\n') orelse log.len];
    return std.json.parseFromSliceLeaky(Logged, a, line, .{ .ignore_unknown_fields = true });
}

test "M3b R6: only the agent's tools are sent; a call of another fails without hooks or a question" {
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"x.txt\",\"content\":\"hi\"}}]}\n{\"text\":\"done\"}\n", 10, tools.builtin(&.{}));
    defer h.deinit();
    try h.addHook(.PreToolUse, ".*", "touch hooked\n", false);
    h.surface_state.decision = .allow;
    const t = h.turn();
    t.offered = &plan;
    const r = try loop.runTurn(t, "go");
    try std.testing.expectEqual(loop.TurnResult.Status.done, r.status);
    const res = lastResult(h);
    try std.testing.expectEqual(chat.ToolStatus.failed, res.status);
    try std.testing.expectEqualStrings("tool 'write' is not available to agent plan", res.content);
    try std.testing.expectEqual(@as(u32, 0), h.surface_state.asks);
    try std.testing.expectError(error.FileNotFound, h.repoFile("hooked"));
    try std.testing.expectError(error.FileNotFound, h.repoFile("x.txt"));
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const sent = (try firstRequest(h, arena.allocator())).tools;
    try std.testing.expectEqual(@as(usize, 3), sent.len);
    for (sent, plan_names) |s, n| try std.testing.expectEqualStrings(n, s);
}

/// A server `name` with the tools `t1` … `t<count>`.
fn server(a: std.mem.Allocator, name: []const u8, count: usize) !mcp.manager.ReadyServer {
    const entries = try a.alloc(mcp.client.Entry, count);
    for (entries, 0..) |*e, i| {
        const t = try std.fmt.allocPrint(a, "t{d}", .{i + 1});
        e.* = .{ .name = try std.fmt.allocPrint(a, "mcp__{s}__{s}", .{ name, t }), .tool = t, .description = try std.fmt.allocPrint(a, "[MCP {s}] Tool {s}.", .{ name, t }), .schema_json = "{\"type\":\"object\"}" };
    }
    return .{ .name = name, .instructions = "", .entries = entries };
}

test "M3b R6: toolbox is offered to an agent that allows an MCP tool; a call of another fails unhooked" {
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"toolbox\",\"args\":{\"action\":\"call\",\"name\":\"mcp__b__t1\",\"arguments\":{}}}]}\n{\"text\":\"done\"}\n", 10, &.{tools.file_tools.read});
    defer h.deinit();
    const a = h.history_arena.allocator();
    const set = try tools.McpSet.create(gpa, null, &.{tools.file_tools.read}, &.{ try server(a, "a", 25), try server(a, "b", 16) });
    defer set.destroy();
    h.mcp = set;
    try h.addHook(.PreToolUse, ".*", "touch hooked\n", false);
    h.surface_state.decision = .allow;
    const t = h.turn();
    t.offered = &plan;
    _ = try loop.runTurn(t, "go");
    const res = lastResult(h);
    try std.testing.expectEqualStrings("tool 'mcp__b__t1' is not available to agent plan", res.content);
    try std.testing.expectError(error.FileNotFound, h.repoFile("hooked"));
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const sent = (try firstRequest(h, arena.allocator())).tools;
    try std.testing.expectEqualStrings("toolbox", sent[sent.len - 1]);
    // An agent that allows no tool of the set is not offered `toolbox`.
    const none_names: []const []const u8 = &.{"read"};
    const strict: tools.Offered = .{ .agent = "strict", .ctx = @ptrCast(&none_names), .allowsFn = struct {
        fn f(ctx: *const anyopaque, name: []const u8) bool {
            const names: *const []const []const u8 = @ptrCast(@alignCast(ctx));
            for (names.*) |n| if (std.mem.eql(u8, n, name)) return true;
            return false;
        }
    }.f };
    try std.testing.expect(!tools.offered.offers(&strict, set, "toolbox"));
}

test "M3b R7: an agent's deny, its ask without a terminal, and --yes" {
    const deny_edits: permissions.Rule = .{ .tool = .edit, .action = .deny };
    const ask_edits: permissions.Rule = .{ .tool = .edit, .action = .ask };
    const script = "{\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"x.txt\",\"content\":\"hi\"}}]}\n{\"text\":\"done\"}\n";
    {
        const h = try LoopHarness.init(script, 10, tools.builtin(&.{}));
        defer h.deinit();
        h.permissions.setMode(.full_access);
        const t = h.turn();
        const rules = [_]permissions.decide.AgentRules{.{ .agent = "plan", .rules = &.{deny_edits} }};
        t.agent_rules = &rules;
        _ = try loop.runTurn(t, "go");
        try std.testing.expectEqualStrings("permission denied by the rules of agent plan (deny edit: everything): this call did not run", lastResult(h).content);
    }
    {
        const h = try LoopHarness.init(script, 10, tools.builtin(&.{}));
        defer h.deinit();
        h.permissions.setMode(.full_access);
        h.surface_state.decision = .deny_noninteractive;
        const t = h.turn();
        const rules = [_]permissions.decide.AgentRules{.{ .agent = "rev", .rules = &.{ask_edits} }};
        t.agent_rules = &rules;
        const r = try loop.runTurn(t, "go");
        try std.testing.expectEqual(loop.TurnResult.Status.denied_noninteractive, r.status);
        try std.testing.expectEqualStrings("agent rev asks", h.surface_state.reason());
        try std.testing.expect(!h.surface_state.offered);
        try std.testing.expectEqualStrings("permission required: the rules of agent rev ask before this call; rerun with --yes to approve it (denied by policy: no one could approve this call, so it did not run)", lastResult(h).content);
    }
    {
        const h = try LoopHarness.init(script, 10, tools.builtin(&.{}));
        defer h.deinit();
        h.yes = true;
        const t = h.turn();
        const rules = [_]permissions.decide.AgentRules{.{ .agent = "rev", .rules = &.{ask_edits} }};
        t.agent_rules = &rules;
        _ = try loop.runTurn(t, "go");
        try std.testing.expectEqualStrings("hi", try h.repoFile("x.txt"));
    }
}

test "M3b R7: an agent's read deny leaves files out of glob" {
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"glob\",\"args\":{\"pattern\":\"**/*\"}}]}\n{\"text\":\"done\"}\n", 10, tools.builtin(&.{}));
    defer h.deinit();
    try h.tmp.dir.createDirPath(h.io, "repo/secrets");
    try h.tmp.dir.writeFile(h.io, .{ .sub_path = "repo/secrets/k", .data = "key" });
    try h.tmp.dir.writeFile(h.io, .{ .sub_path = "repo/a.txt", .data = "a" });
    const t = h.turn();
    const rules = [_]permissions.decide.AgentRules{.{ .agent = "x", .rules = &.{.{ .tool = .read, .pattern = "secrets/", .action = .deny }} }};
    t.agent_rules = &rules;
    _ = try loop.runTurn(t, "go");
    const res = lastResult(h);
    try std.testing.expect(std.mem.indexOf(u8, res.content, "a.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.content, "secrets") == null);
}

test "M3b R1, R8: the agent's step cap, and its prompt last in the system prompt" {
    const call = "{\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"a.txt\"}}]}\n";
    const h = try LoopHarness.init(call ++ call ++ call ++ "{\"text\":\"done\"}\n", 10, tools.builtin(&.{}));
    defer h.deinit();
    try h.tmp.dir.writeFile(h.io, .{ .sub_path = "repo/a.txt", .data = "a" });
    const t = h.turn();
    t.max_steps = 2;
    t.agent_prompt = .{ .agent = "rev", .text = "REV-PROMPT" };
    const r = try loop.runTurn(t, "go");
    try std.testing.expectEqual(@as(u32, 2), r.steps);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const tail = (try firstRequest(h, arena.allocator())).system_tail;
    try std.testing.expect(std.mem.endsWith(u8, tail, "\n\nAgent instructions (rev):\nREV-PROMPT"));
}

test "M3b R7: an agent's read deny leaves an instruction file out of the system prompt" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const deny = [_]permissions.decide.AgentRules{.{ .agent = "x", .rules = &.{.{ .tool = .read, .pattern = "AGENTS.md", .action = .deny }} }};
    for ([_]bool{ false, true }) |denied| {
        const h = try LoopHarness.init("{\"text\":\"done\"}\n", 10, tools.builtin(&.{}));
        defer h.deinit();
        try h.tmp.dir.writeFile(h.io, .{ .sub_path = "repo/AGENTS.md", .data = "AGENTS-MARKER" });
        const t = h.turn();
        if (denied) t.agent_rules = &deny;
        _ = try loop.runTurn(t, "go");
        const tail = (try firstRequest(h, arena.allocator())).system_tail;
        try std.testing.expectEqual(!denied, std.mem.indexOf(u8, tail, "AGENTS-MARKER") != null);
    }
}

test "M3b R32: a turn with places of its own is judged by them" {
    // `../../main.txt` from the worktree is in the parent's project, outside the worktree.
    const script = "{\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"in.txt\",\"content\":\"x\"}},{\"name\":\"write\",\"args\":{\"path\":\"../../main.txt\",\"content\":\"x\"}}]}\n{\"text\":\"done\"}\n";
    const h = try LoopHarness.init(script, 10, tools.builtin(&.{}));
    defer h.deinit();
    try h.tmp.dir.createDirPath(h.io, "repo/.worktrees/x");
    h.permissions.setMode(.accept_edits);
    h.surface_state.decision = .deny;
    const a = h.history_arena.allocator();
    const wt = try std.fs.path.join(a, &.{ h.root, ".worktrees", "x" });
    const t = h.turn();
    t.root = wt;
    t.cwd = wt;
    t.places = try tools.targets.places(a, h.io, &h.env, wt);
    _ = try loop.runTurn(t, "go");
    // In the worktree: written without a question. In the main folder: asked, and denied.
    try std.testing.expectEqual(@as(u32, 1), h.surface_state.asks);
    try h.tmp.dir.access(h.io, "repo/.worktrees/x/in.txt", .{});
    try std.testing.expectError(error.FileNotFound, h.tmp.dir.access(h.io, "repo/main.txt", .{}));
}
