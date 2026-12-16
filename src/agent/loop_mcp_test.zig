//! MCP tools in turns (M3a R24–R27): what is asked, hooked and sent. The set has no manager,
//! so every call returns the unavailable result; the fake MCP server is not needed here.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const tools = @import("../tools/tools.zig");
const mcp = @import("../mcp/mcp.zig");
const loop = @import("loop.zig");
const test_loop = @import("test_loop.zig");
const chat = shared.chat;
const LoopHarness = test_loop.LoopHarness;

const gpa = std.testing.allocator;

fn expectHas(hay: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, hay, needle) != null) return;
    std.debug.print("missing: {s}\nin: {s}\n", .{ needle, hay });
    return error.Missing;
}

fn lastResult(h: *LoopHarness) chat.ToolResult {
    var i = h.history.items.len;
    while (i > 0) : (i -= 1) if (h.history.items[i - 1].tool_result) |r| return r;
    unreachable;
}

/// A server `name` with the tools `t1` … `t<count>`.
fn server(a: std.mem.Allocator, name: []const u8, count: usize, instructions: []const u8) !mcp.manager.ReadyServer {
    const entries = try a.alloc(mcp.client.Entry, count);
    for (entries, 0..) |*e, i| {
        const t = try std.fmt.allocPrint(a, "t{d}", .{i + 1});
        e.* = .{ .name = try std.fmt.allocPrint(a, "mcp__{s}__{s}", .{ name, t }), .tool = t, .description = try std.fmt.allocPrint(a, "[MCP {s}] Tool {s}.", .{ name, t }), .schema_json = "{\"type\":\"object\"}" };
    }
    return .{ .name = name, .instructions = instructions, .entries = entries };
}

const unavailable = "MCP server s is unavailable (not started); the user can reconnect it with /mcp";

test "M3a R24, R25, R26: a toolbox call is asked about and hooked as the tool it names, with its arguments" {
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"toolbox\",\"args\":{\"action\":\"call\",\"name\":\"mcp__s__t1\",\"arguments\":{\"q\":1}}}]}\n{\"text\":\"done\"}\n", 10, &.{tools.shell_tool.tool});
    defer h.deinit();
    const a = h.history_arena.allocator();
    const set = try tools.McpSet.create(gpa, null, &.{tools.shell_tool.tool}, &.{try server(a, "s", 41, "")});
    defer set.destroy();
    h.mcp = set;
    try h.addHook(.PreToolUse, "mcp__s__.*", "cat > pre.json\n", false);
    try h.addHook(.PostToolUse, "mcp__s__.*", "cat > post.json\n", false);
    try h.addHook(.PreToolUse, "toolbox", "touch wrong\n", false);
    h.surface_state.decision = .allow;
    const r = try loop.runTurn(h.turn(), "go");
    try std.testing.expectEqual(loop.TurnResult.Status.done, r.status);
    try std.testing.expectEqual(@as(u32, 1), h.surface_state.asks);
    try std.testing.expectEqualStrings("mcp__s__t1", h.surface_state.askedName());
    // The card names the tool it calls, not `toolbox`.
    try std.testing.expectEqualStrings("mcp__s__t1", h.surface_state.startedName());
    try std.testing.expect(h.surface_state.offered);
    const pre = try h.repoFile("pre.json");
    try expectHas(pre, "\"tool_name\":\"mcp__s__t1\"");
    try expectHas(pre, "\"cx_tool_name\":\"mcp__s__t1\"");
    try expectHas(pre, "\"tool_input\":{\"q\":1}");
    try expectHas(try h.repoFile("post.json"), "\"tool_name\":\"mcp__s__t1\"");
    try std.testing.expectError(error.FileNotFound, h.repoFile("wrong"));
    const res = lastResult(h);
    try std.testing.expectEqualStrings("toolbox", res.name);
    try std.testing.expectEqual(chat.ToolStatus.failed, res.status);
    try std.testing.expectEqualStrings(unavailable, res.content);
    try expectHas(try h.readFakeLog(), "\"tools\":[\"shell\",\"toolbox\"]");
}

test "M3a R24: a direct MCP call asks in auto and runs in full-access" {
    const script = "{\"tool_calls\":[{\"name\":\"mcp__s__t2\",\"args\":{}}]}\n{\"text\":\"done\"}\n";
    for ([_]struct { @import("../permissions/permissions.zig").Mode, u32 }{ .{ .auto, 1 }, .{ .full_access, 0 } }) |c| {
        const h = try LoopHarness.init(script, 10, &.{});
        defer h.deinit();
        const a = h.history_arena.allocator();
        const set = try tools.McpSet.create(gpa, null, &.{}, &.{try server(a, "s", 2, "")});
        defer set.destroy();
        h.mcp = set;
        h.permissions.setMode(c[0]);
        h.surface_state.decision = .allow;
        _ = try loop.runTurn(h.turn(), "go");
        try std.testing.expectEqual(c[1], h.surface_state.asks);
        try std.testing.expectEqualStrings(unavailable, lastResult(h).content);
    }
}

test "M3a R25: a toolbox search runs without a question, also in ask mode" {
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"toolbox\",\"args\":{\"action\":\"search\",\"query\":\"t3\"}}]}\n{\"text\":\"done\"}\n", 10, &.{});
    defer h.deinit();
    const a = h.history_arena.allocator();
    const set = try tools.McpSet.create(gpa, null, &.{}, &.{try server(a, "s", 41, "")});
    defer set.destroy();
    h.mcp = set;
    h.surface_state.decision = .deny;
    _ = try loop.runTurn(h.turn(), "go");
    try std.testing.expectEqual(@as(u32, 0), h.surface_state.asks);
    const res = lastResult(h);
    try std.testing.expectEqual(chat.ToolStatus.ok, res.status);
    try expectHas(res.content, "\"name\":\"mcp__s__t3\"");
}

test "M3a R13, R27: every request of a conversation has the same tools and the same MCP section" {
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"mcp__a__t1\",\"args\":{}}]}\n{\"text\":\"done\"}\n{\"text\":\"again\"}\n", 10, &.{});
    defer h.deinit();
    const a = h.history_arena.allocator();
    const set = try tools.McpSet.create(gpa, null, &.{}, &.{ try server(a, "a", 1, "Use a."), try server(a, "b", 1, "") });
    defer set.destroy();
    h.mcp = set;
    h.permissions.setMode(.full_access);
    _ = try loop.runTurn(h.turn(), "one");
    _ = try loop.runTurn(h.turn(), "two");
    var lines = std.mem.tokenizeScalar(u8, try h.readFakeLog(), '\n');
    const Line = struct { tools_hash: u64, system_mcp: []const u8 };
    var first: ?Line = null;
    var n: usize = 0;
    while (lines.next()) |l| : (n += 1) {
        const got = try std.json.parseFromSliceLeaky(Line, a, l, .{ .ignore_unknown_fields = true });
        if (first) |f| {
            try std.testing.expectEqual(f.tools_hash, got.tools_hash);
            try std.testing.expectEqualStrings(f.system_mcp, got.system_mcp);
        } else first = got;
    }
    try std.testing.expectEqual(@as(usize, 3), n);
    try std.testing.expectEqualStrings(set.section, first.?.system_mcp);
    try expectHas(first.?.system_mcp, "<mcp_server_instructions server=\"a\">\nUse a.\n</mcp_server_instructions>");
}

/// `{"tool_calls":[{"name":<name>,"args":<prefix><65 levels><suffix>}]}` and a `done` line.
fn deepScript(name: []const u8, prefix: []const u8, suffix: []const u8) !std.ArrayList(u8) {
    var s: std.ArrayList(u8) = .empty;
    errdefer s.deinit(gpa);
    try s.print(gpa, "{{\"tool_calls\":[{{\"name\":\"{s}\",\"args\":{s}", .{ name, prefix });
    for (0..65) |_| try s.appendSlice(gpa, "{\"a\":");
    try s.appendSlice(gpa, "1");
    for (0..65) |_| try s.append(gpa, '}');
    try s.print(gpa, "{s}}}]}}\n{{\"text\":\"done\"}}\n", .{suffix});
    return s;
}

test "M3a R25: arguments nested too deeply fail with the same message whether called directly or through toolbox; no server is reached" {
    const too_deep = "arguments must be nested at most 64 levels deep";
    // Direct: the server has 2 tools, so each is offered by its own name.
    {
        var script = try deepScript("mcp__s__t1", "", "");
        defer script.deinit(gpa);
        const h = try LoopHarness.init(script.items, 10, &.{});
        defer h.deinit();
        const a = h.history_arena.allocator();
        const set = try tools.McpSet.create(gpa, null, &.{}, &.{try server(a, "s", 2, "")});
        defer set.destroy();
        h.mcp = set;
        h.surface_state.decision = .allow;
        _ = try loop.runTurn(h.turn(), "go");
        const res = lastResult(h);
        try std.testing.expectEqual(chat.ToolStatus.failed, res.status);
        try std.testing.expectEqualStrings(too_deep, res.content);
    }
    // Through `toolbox` (41 tools): `realCall` cannot read it (too deep), so the decision has no
    // target and says `.refused`, which the loop hands to the tool without a question.
    {
        var script = try deepScript("toolbox", "{\"action\":\"call\",\"name\":\"mcp__s__t1\",\"arguments\":", "}");
        defer script.deinit(gpa);
        const h = try LoopHarness.init(script.items, 10, &.{});
        defer h.deinit();
        const a = h.history_arena.allocator();
        const set = try tools.McpSet.create(gpa, null, &.{}, &.{try server(a, "s", 41, "")});
        defer set.destroy();
        h.mcp = set;
        h.surface_state.decision = .allow;
        _ = try loop.runTurn(h.turn(), "go");
        try std.testing.expectEqual(@as(u32, 0), h.surface_state.asks);
        const res = lastResult(h);
        try std.testing.expectEqualStrings("toolbox", res.name);
        try std.testing.expectEqual(chat.ToolStatus.failed, res.status);
        try std.testing.expectEqualStrings(too_deep, res.content);
    }
}

test "M3a R25: a toolbox call that cx cannot read runs refused, without a question; it never reaches a server" {
    // `arguments` is not an object: `realCall` cannot read it, so the decision has no target and
    // says `.refused`; the tool itself then says what is wrong.
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"toolbox\",\"args\":{\"action\":\"call\",\"name\":\"mcp__s__t1\",\"arguments\":[]}}]}\n{\"text\":\"done\"}\n", 10, &.{});
    defer h.deinit();
    const a = h.history_arena.allocator();
    const set = try tools.McpSet.create(gpa, null, &.{}, &.{try server(a, "s", 41, "")});
    defer set.destroy();
    h.mcp = set;
    h.surface_state.decision = .allow;
    _ = try loop.runTurn(h.turn(), "go");
    try std.testing.expectEqual(@as(u32, 0), h.surface_state.asks);
    const res = lastResult(h);
    try std.testing.expectEqualStrings("toolbox", res.name);
    try std.testing.expectEqual(chat.ToolStatus.failed, res.status);
    try std.testing.expectEqualStrings("arguments must be a JSON object", res.content);
}

test "M3a R25: past 40 tools an MCP tool called by its own name is unknown, and nobody is asked" {
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"mcp__s__t2\",\"args\":{}}]}\n{\"text\":\"done\"}\n", 10, &.{});
    defer h.deinit();
    const a = h.history_arena.allocator();
    const set = try tools.McpSet.create(gpa, null, &.{}, &.{try server(a, "s", 41, "")});
    defer set.destroy();
    h.mcp = set;
    h.surface_state.decision = .allow;
    _ = try loop.runTurn(h.turn(), "go");
    try std.testing.expectEqual(@as(u32, 0), h.surface_state.asks);
    const res = lastResult(h);
    try std.testing.expectEqual(chat.ToolStatus.failed, res.status);
    try expectHas(res.content, "unknown tool 'mcp__s__t2'");
}
