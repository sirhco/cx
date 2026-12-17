//! Tool names and argument names as Claude Code's hooks know them (M2c R12, R4).
const std = @import("std");
const shared = @import("../shared/shared.zig");
const config = @import("../config/config.zig");

const Mapped = struct { cx: []const u8, claude: []const u8, fields: []const [2][]const u8 = &.{} };

const table = [_]Mapped{
    .{ .cx = "shell", .claude = "Bash", .fields = &.{ .{ "timeout_ms", "timeout" }, .{ "background", "run_in_background" } } },
    .{ .cx = "read", .claude = "Read", .fields = &.{.{ "path", "file_path" }} },
    .{ .cx = "write", .claude = "Write", .fields = &.{.{ "path", "file_path" }} },
    .{ .cx = "edit", .claude = "Edit", .fields = &.{.{ "path", "file_path" }} },
    .{ .cx = "glob", .claude = "Glob" },
    .{ .cx = "grep", .claude = "Grep", .fields = &.{ .{ "include", "glob" }, .{ "case_insensitive", "-i" } } },
    .{ .cx = "web_fetch", .claude = "WebFetch" },
    .{ .cx = "web_search", .claude = "WebSearch" },
    .{ .cx = "todo", .claude = "TodoWrite" },
    .{ .cx = "skill", .claude = "Skill", .fields = &.{.{ "name", "skill" }} },
    // M3b R26.
    .{ .cx = "task", .claude = "Task", .fields = &.{.{ "agent", "subagent_type" }} },
};

fn find(cx_name: []const u8) ?Mapped {
    for (table) |m| if (std.mem.eql(u8, m.cx, cx_name)) return m;
    return null;
}

/// Claude Code's name of a cx tool (R12), or null.
pub fn claudeName(cx_name: []const u8) ?[]const u8 {
    return if (find(cx_name)) |m| m.claude else null;
}

/// What payloads call the tool: Claude Code's name, else cx's.
pub fn shownName(cx_name: []const u8) []const u8 {
    return claudeName(cx_name) orelse cx_name;
}

/// `args_json` with Claude Code's field names for the mapped tools (R12); other tools' args as
/// they are. Arguments that are not a JSON object become `{}`.
pub fn toolInput(a: std.mem.Allocator, cx_name: []const u8, args_json: []const u8) error{OutOfMemory}![]const u8 {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, args_json, .{}) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else "{}";
    if (v != .object) return "{}";
    const m = find(cx_name) orelse return args_json;
    if (m.fields.len == 0) return args_json;
    var out: std.json.ObjectMap = .empty;
    var it = v.object.iterator();
    while (it.next()) |e| {
        const key = for (m.fields) |f| {
            if (std.mem.eql(u8, f[0], e.key_ptr.*)) break f[1];
        } else e.key_ptr.*;
        try out.put(a, key, e.value_ptr.*);
    }
    return std.json.Stringify.valueAlloc(a, std.json.Value{ .object = out }, .{});
}

/// R4: absent, "" or "*" match all; otherwise the regex must match a whole name, Claude Code's or
/// cx's. An invalid regex matches nothing (config refused it already).
pub fn matches(a: std.mem.Allocator, matcher: []const u8, cx_name: []const u8) error{OutOfMemory}!bool {
    const pattern = try config.hook_rules.anchored(a, matcher) orelse return true;
    defer a.free(pattern);
    var re = shared.regex.compile(a, pattern) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else false;
    defer re.deinit(a);
    if (re.matches(cx_name)) return true;
    return if (claudeName(cx_name)) |c| re.matches(c) else false;
}

test "R12: names both ways, and the fields of each mapped tool" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const C = struct { []const u8, []const u8, []const u8, []const u8 };
    for ([_]C{
        .{ "shell", "Bash", "{\"command\":\"ls\",\"timeout_ms\":5000,\"background\":true}", "{\"command\":\"ls\",\"timeout\":5000,\"run_in_background\":true}" },
        .{ "read", "Read", "{\"path\":\"a.zig\",\"offset\":2,\"limit\":3}", "{\"file_path\":\"a.zig\",\"offset\":2,\"limit\":3}" },
        .{ "write", "Write", "{\"path\":\"a\",\"content\":\"x\"}", "{\"file_path\":\"a\",\"content\":\"x\"}" },
        .{ "edit", "Edit", "{\"path\":\"a\",\"old_string\":\"x\",\"new_string\":\"y\",\"replace_all\":false}", "{\"file_path\":\"a\",\"old_string\":\"x\",\"new_string\":\"y\",\"replace_all\":false}" },
        .{ "glob", "Glob", "{\"pattern\":\"*.zig\",\"path\":\"src\"}", "{\"pattern\":\"*.zig\",\"path\":\"src\"}" },
        .{ "grep", "Grep", "{\"pattern\":\"x\",\"include\":\"*.zig\",\"case_insensitive\":true,\"max_results\":5}", "{\"pattern\":\"x\",\"glob\":\"*.zig\",\"-i\":true,\"max_results\":5}" },
        .{ "web_fetch", "WebFetch", "{\"url\":\"https://a.b\"}", "{\"url\":\"https://a.b\"}" },
        .{ "web_search", "WebSearch", "{\"query\":\"q\"}", "{\"query\":\"q\"}" },
        .{ "todo", "TodoWrite", "{\"todos\":[]}", "{\"todos\":[]}" },
        .{ "skill", "Skill", "{\"name\":\"pdf\"}", "{\"skill\":\"pdf\"}" },
        .{ "apply_patch", "apply_patch", "{\"patch\":\"p\"}", "{\"patch\":\"p\"}" },
        .{ "question", "question", "{\"question\":\"q\",\"options\":[]}", "{\"question\":\"q\",\"options\":[]}" },
        .{ "read_tool_result", "read_tool_result", "{\"handle\":\"h\"}", "{\"handle\":\"h\"}" },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        try std.testing.expectEqualStrings(c[1], shownName(c[0]));
        try std.testing.expectEqualStrings(c[3], try toolInput(a, c[0], c[2]));
    }
    try std.testing.expectEqual(null, claudeName("apply_patch"));
    for ([_][]const u8{ "", "[1]", "nope", "\"s\"" }) |bad| try std.testing.expectEqualStrings("{}", try toolInput(a, "shell", bad));
}

test "R4: a matcher against both names of a tool" {
    const a = std.testing.allocator;
    const C = struct { []const u8, []const u8, bool };
    for ([_]C{
        .{ "Bash", "shell", true },
        .{ "shell", "shell", true },
        .{ "Bash", "read", false },
        .{ "Edit|Write", "edit", true },
        .{ "Edit|Write", "write", true },
        .{ "Edit|Write", "read", false },
        .{ ".*", "apply_patch", true },
        .{ "", "shell", true },
        .{ "*", "question", true },
        .{ "Bas", "shell", false },
        .{ "ash", "shell", false },
        .{ "(", "shell", false },
        .{ "mcp__.*", "apply_patch", false },
    }) |c| {
        errdefer std.debug.print("{s} {s}\n", .{ c[0], c[1] });
        try std.testing.expectEqual(c[2], try matches(a, c[0], c[1]));
    }
}

test "M3b R26: task is Task, with agent as subagent_type; both names match" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("Task", shownName("task"));
    try std.testing.expectEqualStrings("{\"description\":\"d\",\"subagent_type\":\"explore\"}", try toolInput(a, "task", "{\"description\":\"d\",\"agent\":\"explore\"}"));
    try std.testing.expect(try matches(a, "Task", "task"));
    try std.testing.expect(try matches(a, "task", "task"));
    try std.testing.expect(!try matches(a, "Bash", "task"));
}
