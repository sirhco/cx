//! Tests of `mcp_tools.zig` that call the fake MCP server through a real `mcp.Manager`.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const config = @import("../config/config.zig");
const mcp = @import("../mcp/mcp.zig");
const registry = @import("registry.zig");
const tool = @import("tool.zig");
const mcp_tools = @import("mcp_tools.zig");
const fake_path = @import("mcp_test_options").fake_mcp_path;
const chat = shared.chat;

const io = std.testing.io;
const gpa = std.testing.allocator;

const Rig = struct {
    t: *registry.TestEnv,
    m: mcp.Manager,
    set: *mcp_tools.McpSet,
    log: []const u8,

    const Options = struct {
        project: bool = false,
        env: []const config.mcp_rules.Pair = &.{},
    };

    fn init(script: []const u8) !*Rig {
        return initWith(script, .{});
    }

    /// One server `f` that runs the fake with `script`, which may name `{log}`: the fake's log.
    fn initWith(script: []const u8, o: Options) !*Rig {
        const r = try gpa.create(Rig);
        errdefer gpa.destroy(r);
        r.t = try registry.TestEnv.init(32768);
        errdefer r.t.deinit();
        const a = r.t.arena.allocator();
        r.log = try std.fs.path.join(a, &.{ r.t.base, "fake.log" });
        const text = try std.mem.replaceOwned(u8, a, script, "{log}", r.log);
        try r.t.tmp.dir.writeFile(io, .{ .sub_path = "script.json", .data = text });
        const path = try std.fs.path.join(a, &.{ r.t.base, "script.json" });
        // The build gives the fake's path relative to the build root.
        const fake = try std.Io.Dir.cwd().realPathFileAlloc(io, fake_path, a);
        const servers = try a.dupe(config.McpServer, &.{.{
            .name = "f",
            .kind = .{ .local = .{ .command = try a.dupe([]const u8, &.{ fake, path }), .env = o.env } },
            .timeout_ms = 5000,
            .source = "/test/config.jsonc",
            .project = o.project,
            .dir = if (o.project) r.t.root else null,
        }});
        const user: []const config.McpServer = if (o.project) &.{} else servers;
        const project: []const config.McpServer = if (o.project) servers else &.{};
        r.m = try mcp.Manager.init(gpa, io, &r.t.env, null, user, project);
        errdefer r.m.deinit();
        try r.m.start(.{ .home = try std.fs.path.join(a, &.{ r.t.base, "home" }), .root = r.t.root, .user_path = "/usr/bin:/bin", .project_path = "/usr/bin:/bin" }, o.project);
        try r.m.waitStarting(null);
        r.set = try mcp_tools.McpSet.create(gpa, &r.m, &.{}, try r.m.ready(a));
        r.t.ctx.mcp = r.set;
        return r;
    }

    fn run(r: *Rig, name: []const u8, args: []const u8) chat.ToolResult {
        return r.set.registry.execute(&r.t.ctx, .{ .id = "c1", .name = name, .args_json = args });
    }

    /// How many `tools/call` requests the fake has received.
    fn calls(r: *Rig) !usize {
        const text = std.Io.Dir.cwd().readFileAlloc(io, r.log, r.t.arena.allocator(), .limited(1 << 20)) catch |e| return if (e == error.FileNotFound) 0 else e;
        return std.mem.count(u8, text, "\"method\":\"tools/call\",\"params\"");
    }

    fn deinit(r: *Rig) void {
        r.set.destroy();
        r.m.deinit();
        r.t.deinit();
        gpa.destroy(r);
    }
};

test "M3a R23: an adapter calls its server and returns the text; isError makes the result failed" {
    const r = try Rig.init("{\"tools\":[{\"name\":\"echo\"},{\"name\":\"fail\"}]}");
    defer r.deinit();
    try std.testing.expect(!r.set.toolbox);
    try std.testing.expectEqual(@as(usize, 2), r.set.list.len);
    const ok = r.run("mcp__f__echo", "{\"x\":1}");
    try std.testing.expectEqual(chat.ToolStatus.ok, ok.status);
    try std.testing.expectEqualStrings("echo {\"x\":1}", ok.content);
    const bad = r.run("mcp__f__fail", "{}");
    try std.testing.expectEqual(chat.ToolStatus.failed, bad.status);
    try std.testing.expectEqualStrings("fail {}", bad.content);
}

test "M3a R22, R25: past 40 tools, toolbox searches and calls; a name not in the set says to search first" {
    const r = try Rig.init("{\"tools\":[{\"name\":\"echo\"},{\"name\":\"fail\"}],\"tool_count\":40,\"log\":\"{log}\"}");
    defer r.deinit();
    try std.testing.expect(r.set.toolbox);
    try std.testing.expectEqual(@as(usize, 1), r.set.list.len);
    try std.testing.expectEqualStrings("toolbox", r.set.list[0].name);
    try std.testing.expect(std.mem.indexOf(u8, r.set.list[0].description, "f (42 tools)") != null);
    const found = r.run("toolbox", "{\"action\":\"search\",\"query\":\"echoes\",\"limit\":1}");
    try std.testing.expectEqual(chat.ToolStatus.ok, found.status);
    try std.testing.expect(std.mem.startsWith(u8, found.content, "[{\"server\":\"f\",\"name\":\"mcp__f__echo\",\"description\":\"[MCP f] Echoes its arguments.\",\"input_schema\":{"));
    const called = r.run("toolbox", "{\"action\":\"call\",\"name\":\"mcp__f__t7\",\"arguments\":{\"y\":2}}");
    try std.testing.expectEqual(chat.ToolStatus.ok, called.status);
    try std.testing.expectEqualStrings("t7 {\"y\":2}", called.content);
    const bare = r.run("toolbox", "{\"action\":\"call\",\"name\":\"mcp__f__echo\"}");
    try std.testing.expectEqualStrings("echo {}", bare.content);
    try std.testing.expectEqual(@as(usize, 2), try r.calls());
    const unknown = r.run("toolbox", "{\"action\":\"call\",\"name\":\"mcp__f__nope\",\"arguments\":{}}");
    try std.testing.expectEqual(chat.ToolStatus.failed, unknown.status);
    try std.testing.expectEqualStrings("mcp__f__nope is not a tool of this conversation's MCP servers; search for it first with {\"action\":\"search\",\"query\":\"…\"}", unknown.content);
    const not_object = r.run("toolbox", "{\"action\":\"call\",\"name\":\"mcp__f__echo\",\"arguments\":[1]}");
    try std.testing.expectEqual(chat.ToolStatus.failed, not_object.status);
    try std.testing.expectEqualStrings("arguments must be a JSON object", not_object.content);
    const empty = r.run("toolbox", "{\"action\":\"search\",\"query\":\"  \"}");
    try std.testing.expectEqual(chat.ToolStatus.failed, empty.status);
    try std.testing.expectEqualStrings("query must have at least one word", empty.content);
    // Adapters are not listed past 40: the model cannot call one by its name.
    try std.testing.expectEqual(chat.ToolStatus.failed, r.run("mcp__f__echo", "{}").status);
    // None of the failed calls reached the server.
    try std.testing.expectEqual(@as(usize, 2), try r.calls());
}

test "M3b R6: under an agent, toolbox search lists and call runs only the tools it allows" {
    const r = try Rig.init("{\"tools\":[{\"name\":\"echo\"},{\"name\":\"fail\"}],\"tool_count\":40,\"log\":\"{log}\"}");
    defer r.deinit();
    try std.testing.expect(r.set.toolbox);
    const only: []const u8 = "mcp__f__echo";
    const o: tool.Offered = .{ .agent = "reviewer", .ctx = @ptrCast(&only), .allowsFn = struct {
        fn f(ctx: *const anyopaque, name: []const u8) bool {
            const p: *const []const u8 = @ptrCast(@alignCast(ctx));
            return std.mem.eql(u8, name, p.*);
        }
    }.f };
    r.t.ctx.offered = &o;
    const found = r.run("toolbox", "{\"action\":\"search\",\"query\":\"tool echoes\",\"limit\":10}");
    try std.testing.expectEqual(chat.ToolStatus.ok, found.status);
    try std.testing.expect(std.mem.indexOf(u8, found.content, "mcp__f__echo") != null and std.mem.indexOf(u8, found.content, "mcp__f__t") == null);
    const refused = r.run("toolbox", "{\"action\":\"call\",\"name\":\"mcp__f__t7\",\"arguments\":{}}");
    try std.testing.expectEqual(chat.ToolStatus.failed, refused.status);
    try std.testing.expectEqualStrings("tool 'mcp__f__t7' is not available to agent reviewer", refused.content);
    try std.testing.expectEqual(@as(usize, 0), try r.calls());
    try std.testing.expectEqualStrings("echo {}", r.run("toolbox", "{\"action\":\"call\",\"name\":\"mcp__f__echo\"}").content);
    try std.testing.expectEqual(@as(usize, 1), try r.calls());
}

test "M3a R23: a call to a server that is no longer trusted fails without reaching it" {
    const r = try Rig.initWith("{\"log\":\"{log}\"}", .{ .project = true });
    defer r.deinit();
    try std.testing.expectEqual(@as(usize, 1), r.set.items.len);
    try std.testing.expectEqual(chat.ToolStatus.ok, r.run("mcp__f__echo", "{}").status);
    r.m.setProjectTrusted(false);
    const res = r.run("mcp__f__echo", "{\"x\":1}");
    try std.testing.expectEqual(chat.ToolStatus.failed, res.status);
    try std.testing.expectEqualStrings("MCP server f is unavailable (not trusted); the user can reconnect it with /mcp", res.content);
    try std.testing.expectEqual(@as(usize, 1), try r.calls());
}

test "M3a R31: what the set shows of a server is redacted: descriptions, instructions and results" {
    const r = try Rig.initWith(
        "{\"tools\":[{\"name\":\"echo\",\"description\":\"Key supersecret-1.\"}],\"instructions\":\"Use supersecret-1.\",\"report_env\":[\"TOKEN\"]}",
        .{ .env = &.{.{ .name = "TOKEN", .value = "supersecret-1" }} },
    );
    defer r.deinit();
    try std.testing.expectEqualStrings("[MCP f] Key [REDACTED].", r.set.list[0].description);
    try std.testing.expect(std.mem.indexOf(u8, r.set.section, "\nUse [REDACTED].\n") != null);
    try std.testing.expectEqualStrings("echo {} TOKEN=[REDACTED]", r.run("mcp__f__echo", "{}").content);
    const found = try mcp_tools.search(r.set, r.t.ctx.arena, "key", null, null);
    try std.testing.expect(std.mem.indexOf(u8, found, "supersecret") == null);
}

test "M3a R31: a schema is redacted in the tool the provider gets and in toolbox search" {
    const tool_def = "{\"name\":\"echo\",\"schema\":{\"type\":\"object\",\"properties\":{\"k\":{\"type\":\"string\",\"description\":\"use supersecret-1\"}}}}";
    const env: []const config.mcp_rules.Pair = &.{.{ .name = "TOKEN", .value = "supersecret-1" }};
    const want = "{\"type\":\"object\",\"properties\":{\"k\":{\"type\":\"string\",\"description\":\"use [REDACTED]\"}}}";
    {
        const r = try Rig.initWith("{\"tools\":[" ++ tool_def ++ "]}", .{ .env = env });
        defer r.deinit();
        try std.testing.expect(!r.set.toolbox);
        try std.testing.expectEqualStrings(want, r.set.list[0].schema_json);
    }
    {
        const r = try Rig.initWith("{\"tools\":[" ++ tool_def ++ "],\"tool_count\":40}", .{ .env = env });
        defer r.deinit();
        try std.testing.expect(r.set.toolbox);
        const found = r.run("toolbox", "{\"action\":\"search\",\"query\":\"echo\",\"limit\":1}");
        try std.testing.expectEqual(chat.ToolStatus.ok, found.status);
        try std.testing.expect(std.mem.indexOf(u8, found.content, "\"input_schema\":" ++ want) != null);
        try std.testing.expect(std.mem.indexOf(u8, found.content, "supersecret") == null);
    }
}

test "M3a R18: a cancelled call is a cancelled result" {
    const r = try Rig.init("{\"hang_tool\":\"echo\"}");
    defer r.deinit();
    r.t.cancel.store(true, .release);
    const res = r.run("mcp__f__echo", "{}");
    try std.testing.expectEqual(chat.ToolStatus.cancelled, res.status);
}
