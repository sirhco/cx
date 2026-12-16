//! Texts and items of `/mcp` (M3a R28).
const std = @import("std");
const shared = @import("../shared/shared.zig");
const runtime = @import("../runtime/runtime.zig");
const picker = @import("picker.zig");

pub const title = "MCP servers";
pub const no_servers_text = "no MCP servers; docs/mcp.md says how to add them";
pub const trust_item = "Trust or distrust this project";
pub const actions = [_]picker.Item{ .{ .label = "Reconnect" }, .{ .label = "Back" } };
pub const list_changed_text = "the server says its tool list changed; open conversations keep the list they started with, and a new one (/clear) gets the new list";

/// R28: one row per server: its name, then its source, state (with the reason when it failed
/// or is unavailable) and tool count; then the trust row when there is a trust choice.
pub fn serverItems(a: std.mem.Allocator, views: []const runtime.McpView, trust_row: bool) error{OutOfMemory}![]const picker.Item {
    const out = try a.alloc(picker.Item, views.len + @intFromBool(trust_row));
    for (views, out[0..views.len]) |v, *it| {
        const why = (v.state == .failed or v.state == .unavailable) and v.reason.len > 0;
        it.* = .{ .label = try shown(a, v.name), .detail = try std.fmt.allocPrint(a, "{s}, {s}{s}{s}, {d} tool{s}", .{
            if (v.project) "project" else "user",
            v.state.text(),
            if (why) ": " else "",
            if (why) try shown(a, v.reason) else "",
            v.tools.len,
            if (v.tools.len == 1) "" else "s",
        }) };
    }
    if (trust_row) out[views.len] = .{ .label = trust_item };
    return out;
}

/// R28: `Reconnect` is not offered for a disabled or not trusted server.
pub fn canReconnect(v: runtime.McpView) bool {
    return v.state != .disabled and v.state != .not_trusted;
}

/// R28: everything about one server. Never a header value or a bearer token: the view has none.
/// A project entry's `env` is shown whole (names and values, controls written out): it is part
/// of what the trust question covers. A user entry's values come as "…" from the manager.
pub fn detailText(a: std.mem.Allocator, v: runtime.McpView) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "MCP {s} ({s}, {s}): {s}", .{ try shown(a, v.name), if (v.project) "project" else "user", try shown(a, v.source), v.state.text() });
    if (v.reason.len > 0) try out.print(a, ": {s}", .{try shown(a, v.reason)});
    if (v.local) {
        try out.appendSlice(a, "\n  command:");
        for (v.command) |c| try out.print(a, " {s}", .{try shown(a, c)});
        if (v.cwd) |c| try out.print(a, "\n  cwd: {s}", .{try shown(a, c)});
        if (v.folder.len > 0) try out.print(a, "\n  folder: {s}", .{try shown(a, v.folder)});
        if (v.path_note.len > 0) try out.print(a, "\n  {s}", .{try shown(a, v.path_note)});
        if (v.env.len > 0) {
            try out.appendSlice(a, "\n  env:");
            for (v.env) |e| try out.print(a, " {s}={s}", .{ try shown(a, e.name), try shown(a, e.value) });
        }
    } else try out.print(a, "\n  url: {s}", .{try shown(a, v.url)});
    if (v.tools.len == 0) try out.appendSlice(a, "\n  tools: none") else {
        try out.print(a, "\n  tools ({d}):", .{v.tools.len});
        for (v.tools) |t| try out.print(a, " {s}", .{try shown(a, t)});
    }
    for (v.notes) |n| try out.print(a, "\n  note: {s}", .{try shown(a, n)});
    if (v.list_changed) try out.appendSlice(a, "\n  note: " ++ list_changed_text);
    if (v.stderr.len > 0) {
        try out.appendSlice(a, "\n  stderr (the last 16 KiB):");
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, v.stderr, "\n"), '\n');
        while (lines.next()) |l| try out.print(a, "\n    {s}", .{try shown(a, l)});
    }
    return out.items;
}

/// On one line with every control written out, so that `App.note` has nothing to remove.
fn shown(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    const out = try shared.sanitize.visible(a, text);
    std.mem.replaceScalar(u8, out, '\n', ' ');
    std.mem.replaceScalar(u8, out, '\t', ' ');
    return out;
}

test "M3a R28: the list names each server's source, state, reason and tool count, then the trust row" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const views = [_]runtime.McpView{
        .{ .name = "gh", .project = false, .source = "/h/.cx/config.jsonc", .state = .ready, .reason = "", .local = true, .tools = &.{ "mcp__gh__a", "mcp__gh__b" } },
        .{ .name = "p", .project = true, .source = "/r/cx.jsonc", .state = .failed, .reason = "no answer within 300 ms", .local = true },
        .{ .name = "q", .project = true, .source = "/r/cx.jsonc", .state = .not_trusted, .reason = "", .local = true, .tools = &.{"mcp__q__x"} },
    };
    const items = try serverItems(a, &views, true);
    try std.testing.expectEqual(@as(usize, 4), items.len);
    try std.testing.expectEqualStrings("gh", items[0].label);
    try std.testing.expectEqualStrings("user, ready, 2 tools", items[0].detail);
    try std.testing.expectEqualStrings("project, failed: no answer within 300 ms, 0 tools", items[1].detail);
    try std.testing.expectEqualStrings("project, not trusted, 1 tool", items[2].detail);
    try std.testing.expectEqualStrings(trust_item, items[3].label);
    try std.testing.expectEqual(@as(usize, 3), (try serverItems(a, &views, false)).len);
    try std.testing.expect(canReconnect(views[0]) and canReconnect(views[1]) and !canReconnect(views[2]));
}

test "M3a R28: a server's detail writes out what its config and stderr hold, and hides a user env's values" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const local: runtime.McpView = .{
        .name = "gh",
        .project = false,
        .source = "/h/c.jsonc",
        .state = .ready,
        .reason = "",
        .local = true,
        .command = &.{ "npx", "-y", "x\x1b[31m" },
        .env = &.{.{ .name = "TOKEN", .value = "…" }},
        .folder = "/h",
        .path_note = "PATH: cx's PATH without the project's folders",
        .tools = &.{"mcp__gh__a"},
        .notes = &.{"a tool with no name is left out"},
        .stderr = "line one\nlast\x07\n",
        .list_changed = true,
    };
    try std.testing.expectEqualStrings("MCP gh (user, /h/c.jsonc): ready" ++
        "\n  command: npx -y x\\x1b[31m" ++
        "\n  folder: /h" ++
        "\n  PATH: cx's PATH without the project's folders" ++
        "\n  env: TOKEN=…" ++
        "\n  tools (1): mcp__gh__a" ++
        "\n  note: a tool with no name is left out" ++
        "\n  note: " ++ list_changed_text ++
        "\n  stderr (the last 16 KiB):\n    line one\n    last\\x07", try detailText(a, local));
    const remote: runtime.McpView = .{ .name = "r", .project = false, .source = "/h/c.jsonc", .state = .failed, .reason = "https through a proxy is not supported yet; add x.example to NO_PROXY, or unset https_proxy, HTTPS_PROXY, all_proxy and ALL_PROXY", .local = false, .url = "https://x.example/mcp?k=[REDACTED]" };
    try std.testing.expectEqualStrings("MCP r (user, /h/c.jsonc): failed: https through a proxy is not supported yet; add x.example to NO_PROXY, or unset https_proxy, HTTPS_PROXY, all_proxy and ALL_PROXY\n  url: https://x.example/mcp?k=[REDACTED]\n  tools: none", try detailText(a, remote));
    const project: runtime.McpView = .{ .name = "p", .project = true, .source = "/r/cx.jsonc", .state = .not_trusted, .reason = "", .local = true, .command = &.{"./srv"}, .cwd = "tools", .env = &.{.{ .name = "MODE", .value = "a\tb" }} };
    try std.testing.expectEqualStrings("MCP p (project, /r/cx.jsonc): not trusted\n  command: ./srv\n  cwd: tools\n  env: MODE=a b\n  tools: none", try detailText(a, project));
}
