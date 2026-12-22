//! MCP servers end to end (M3a phase 1): the fake provider and the fake MCP server, in cx ask
//! and in the UI.
const std = @import("std");
const H = @import("harness.zig");
const ui = @import("ui.zig");
const term = @import("term.zig");
const Term = term.Term;
const fake_path = @import("mcp_test_options").fake_mcp_path;

const io = std.testing.io;
const expect = std.testing.expect;

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

fn expectHas(hay: []const u8, needle: []const u8) !void {
    if (contains(hay, needle)) return;
    std.debug.print("missing: {s}\nin: {s}\n", .{ needle, hay });
    return error.Missing;
}

/// A file in `<base>`, outside the repository.
pub fn basePath(p: *H.Project, name: []const u8) ![]const u8 {
    return std.fs.path.join(p.arena.allocator(), &.{ p.base, name });
}

/// The fake server's absolute path: the build hands it relative to the build root, where the
/// e2e tests run, but cx starts it from the repository.
pub fn fakePath(p: *H.Project) ![]const u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(io, fake_path, p.arena.allocator());
}

/// `"<name>":{"type":"local","command":[<fake>,<base>/<name>.json]<extra>}`, with the script
/// written to `<base>/<name>.json`.
pub fn entry(p: *H.Project, name: []const u8, script: []const u8, extra: []const u8) ![]const u8 {
    const a = p.arena.allocator();
    const fake = try fakePath(p);
    const file = try std.fmt.allocPrint(a, "{s}.json", .{name});
    try p.tmp.dir.writeFile(io, .{ .sub_path = file, .data = script });
    return std.fmt.allocPrint(a, "\"{s}\":{{\"type\":\"local\",\"command\":[{f},{f}]{s}}}", .{ name, std.json.fmt(fake, .{}), std.json.fmt(try basePath(p, file), .{}), extra });
}

/// The fake server's log at `<base>/<name>`, or "" before it is written.
fn mcpLog(p: *H.Project, name: []const u8) ![]const u8 {
    return p.tmp.dir.readFileAlloc(io, name, p.arena.allocator(), .limited(16 << 20)) catch |e| switch (e) {
        error.FileNotFound => "",
        else => e,
    };
}

fn waitLog(p: *H.Project, name: []const u8, needle: []const u8) !void {
    var i: usize = 0;
    while (i < 250) : (i += 1) {
        if (contains(try mcpLog(p, name), needle)) return;
        try io.sleep(.fromMilliseconds(20), .awake);
    }
    std.debug.print("not in {s}: {s}\n", .{ name, needle });
    return error.Timeout;
}

/// The pids of every start of the fake server in its log.
fn startedPids(p: *H.Project, name: []const u8) ![]const std.posix.pid_t {
    const a = p.arena.allocator();
    var out: std.ArrayList(std.posix.pid_t) = .empty;
    var lines = std.mem.tokenizeScalar(u8, try mcpLog(p, name), '\n');
    while (lines.next()) |l| {
        if (!std.mem.startsWith(u8, l, "{\"event\":\"start\"")) continue;
        const v = try std.json.parseFromSliceLeaky(struct { pid: std.posix.pid_t }, a, l, .{ .ignore_unknown_fields = true });
        try out.append(a, v.pid);
    }
    return out.items;
}

const Request = struct { tools: []const []const u8, tools_hash: u64, descriptions: []const []const u8 = &.{}, system_mcp: []const u8 };

fn requestsOf(p: *H.Project) ![]const Request {
    const a = p.arena.allocator();
    var out: std.ArrayList(Request) = .empty;
    var lines = std.mem.tokenizeScalar(u8, try p.fakeLog(), '\n');
    while (lines.next()) |l| try out.append(a, try std.json.parseFromSliceLeaky(Request, a, l, .{ .ignore_unknown_fields = true }));
    return out.items;
}

/// Esc, and until the `/mcp` picker is gone: a key sent at once would read as Alt and that key.
fn closePicker(t: *Term) !void {
    try t.send("\x1b");
    try t.gone("MCP servers");
}

fn has(list: []const []const u8, name: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

test "M3a R8, R9, R14, R23: cx ask starts an untrusted project's server only with --trust-project, and the model gets its tool's text" {
    const p = try H.Project.init("{\"text\":\"one\"}\n{\"tool_calls\":[{\"name\":\"mcp__fake__echo\",\"args\":{\"x\":1}}]}\n{\"text\":\"done\"}\n");
    defer p.deinit();
    const script = try std.fmt.allocPrint(p.arena.allocator(), "{{\"log\":{f},\"touch\":{f},\"report_env\":[\"AI_AGENT\"]}}", .{ std.json.fmt(try basePath(p, "mcp.log"), .{}), std.json.fmt(try basePath(p, "touched"), .{}) });
    try p.writeFile("cx.jsonc", try std.fmt.allocPrint(p.arena.allocator(), "{{\"mcp\":{{{s}}}}}", .{try entry(p, "fake", script, "")}));
    const r = try p.run(&.{ "ask", "hi" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try expectHas(r.stderr, "cx: warning: 1 project MCP server skipped: this project is not trusted; answer the question in cx, or pass --trust-project\n");
    try expect(!contains(r.stderr, "going on without"));
    try std.testing.expectError(error.FileNotFound, p.tmp.dir.access(io, "touched", .{}));

    const t = try p.run(&.{ "ask", "--trust-project", "--mode", "full-access", "go" }, null);
    try std.testing.expectEqual(@as(u8, 0), t.code);
    try expect(!contains(t.stderr, "skipped"));
    try p.tmp.dir.access(io, "touched", .{});
    const reqs = try requestsOf(p);
    try expect(has(reqs[reqs.len - 1].tools, "mcp__fake__echo"));
    try expectHas(try p.fakeLog(), "echo {\\\"x\\\":1} AI_AGENT=cx");
    const log = try mcpLog(p, "mcp.log");
    try expectHas(log, try std.fmt.allocPrint(p.arena.allocator(), "\"cwd\":{f}", .{std.json.fmt(p.repo, .{})}));
    try expectHas(log, "\"AI_AGENT\":\"cx\"");
    try expectHas(log, "{\"event\":\"stdin_closed\",\"method\":\"\"}");
    try std.testing.expectError(error.FileNotFound, p.tmp.dir.access(io, "home/trusted.json", .{}));
}

test "M3a R12, R13, R17, R27: the first turn waits for a slow server; the conversation keeps its set after Reconnect; /clear takes the new one; quitting ends the server" {
    const p = try H.Project.init("{\"text\":\"reply-one\"}\n{\"text\":\"reply-two\"}\n{\"text\":\"reply-three\"}\n");
    defer p.deinit();
    const a = p.arena.allocator();
    const script = try std.fmt.allocPrint(a, "{{\"log\":{f},\"state\":{f},\"start_delay_ms\":800,\"instructions\":\"Use echo for tests.\",\"tools_later\":[{{\"name\":\"other\"}},{{\"name\":\"more\"}}]}}", .{ std.json.fmt(try basePath(p, "mcp.log"), .{}), std.json.fmt(try basePath(p, "mcp.state"), .{}) });
    try p.tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = try std.fmt.allocPrint(a, "{{\"mcp\":{{{s}}}}}", .{try entry(p, "fake", script, "")}) });
    const t = try ui.open(p, &.{});
    defer t.deinit();
    try t.send("one\r");
    try t.see("reply-one");
    try ui.idle(t);
    try t.send("/mcp\r");
    try t.see("user, ready, 1 tool");
    try t.send("\r");
    try t.see("Reconnect");
    try t.send("\r");
    try t.see("MCP fake: connecting again");
    try io.sleep(.fromMilliseconds(2000), .awake);
    try t.send("/mcp\r");
    try t.see("user, ready, 2 tools");
    try closePicker(t);
    try t.send("two\r");
    try t.see("reply-two");
    try ui.idle(t);
    try t.send("/clear\r");
    try t.see("new session");
    try t.send("three\r");
    try t.see("reply-three");
    try ui.quit(t);

    const reqs = try requestsOf(p);
    try std.testing.expectEqual(@as(usize, 3), reqs.len);
    // R12: the first request waited for the server.
    try expect(has(reqs[0].tools, "mcp__fake__echo"));
    try expectHas(reqs[0].system_mcp, "<mcp_server_instructions server=\"fake\">\nUse echo for tests.\n</mcp_server_instructions>");
    // R13: the same set after the server came back with other tools.
    try std.testing.expectEqual(reqs[0].tools_hash, reqs[1].tools_hash);
    try std.testing.expectEqualStrings(reqs[0].system_mcp, reqs[1].system_mcp);
    // A new conversation takes the list as it is now.
    try expect(has(reqs[2].tools, "mcp__fake__other") and has(reqs[2].tools, "mcp__fake__more") and !has(reqs[2].tools, "mcp__fake__echo"));
    // R17: every start ended with cx.
    const pids = try startedPids(p, "mcp.log");
    try std.testing.expectEqual(@as(usize, 2), pids.len);
    for (pids) |pid| try expect(H.groupGoneWithin(pid, 2000));
}

test "M3a R20, R29: a server that crashes is a warning, and the next call says it is unavailable" {
    const call = "{\"tool_calls\":[{\"name\":\"mcp__fake__echo\",\"args\":{}}]}\n";
    const p = try H.Project.init(call ++ call ++ "{\"text\":\"done\"}\n");
    defer p.deinit();
    try p.tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = try std.fmt.allocPrint(p.arena.allocator(), "{{\"mcp\":{{{s}}}}}", .{try entry(p, "fake", "{\"crash_after_calls\":1}", "")}) });
    const r = try p.run(&.{ "ask", "--mode", "full-access", "go" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try expectHas(r.stderr, "cx: warning: MCP fake stopped: ");
    const log = try p.fakeLog();
    try expectHas(log, "echo {}");
    try expectHas(log, "MCP server fake is unavailable (unavailable");
    try expectHas(log, "the user can reconnect it with /mcp");
}

test "M3a R18: Esc stops a call that hangs, and the server is told" {
    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"mcp__fake__slow\",\"args\":{}}]}\n{\"text\":\"resumed\"}\n");
    defer p.deinit();
    const script = try std.fmt.allocPrint(p.arena.allocator(), "{{\"log\":{f},\"hang_tool\":\"slow\",\"tools\":[{{\"name\":\"slow\"}}]}}", .{std.json.fmt(try basePath(p, "mcp.log"), .{})});
    try p.tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = try std.fmt.allocPrint(p.arena.allocator(), "{{\"mcp\":{{{s}}}}}", .{try entry(p, "fake", script, "")}) });
    const t = try Term.start(p, &.{ "--mode", "full-access" });
    defer t.deinit();
    try t.see("fake/m · build · full-access");
    try t.send("go\r");
    try waitLog(p, "mcp.log", "\"method\":\"tools/call\"");
    try t.send("\x1b");
    try t.see("cancelled");
    try waitLog(p, "mcp.log", "\"method\":\"notifications/cancelled\"");
    try ui.idle(t);
    // The next request carries the call's `[cancelled]` result.
    try t.send("next\r");
    // Not `after`: the stopped turn's last line (LA R7) says `stopped after`.
    try t.see("resumed");
    try expectHas(try p.fakeLog(), "[cancelled]");
    try ui.quit(t);
}

test "M3a R22, R25, R26: past 40 tools the model gets toolbox, and a toolbox call is hooked as the tool it names" {
    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"toolbox\",\"args\":{\"action\":\"search\",\"query\":\"Tool\",\"limit\":10}}]}\n" ++
        "{\"tool_calls\":[{\"name\":\"toolbox\",\"args\":{\"action\":\"search\",\"query\":\"t3\"}}]}\n" ++
        "{\"tool_calls\":[{\"name\":\"toolbox\",\"args\":{\"action\":\"call\",\"name\":\"mcp__fake__t3\",\"arguments\":{\"y\":2}}}]}\n{\"text\":\"done\"}\n");
    defer p.deinit();
    const hooks_cfg = ",\"hooks\":{\"PreToolUse\":[{\"matcher\":\"mcp__fake__t3\",\"hooks\":[{\"type\":\"command\",\"command\":\"cat > pre.json\"}]}]}";
    try p.tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = try std.fmt.allocPrint(p.arena.allocator(), "{{\"mcp\":{{{s}}}{s}}}", .{ try entry(p, "fake", "{\"tool_count\":45}", ""), hooks_cfg }) });
    const r = try p.run(&.{ "ask", "--mode", "full-access", "go" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    const reqs = try requestsOf(p);
    try expect(has(reqs[0].tools, "toolbox") and !has(reqs[0].tools, "mcp__fake__t3"));
    // The description lists the server with its count: `echo` and t1…t45.
    for (reqs[0].tools, 0..) |name, i| if (std.mem.eql(u8, name, "toolbox")) try expectHas(reqs[0].descriptions[i], "Servers: fake (46 tools).");
    // A search returns at most `limit` tools, each with its schema.
    const session = try p.sessionLog();
    try expectHas(session, "\\\"name\\\":\\\"mcp__fake__t10\\\"");
    try expect(!contains(session, "\\\"name\\\":\\\"mcp__fake__t11\\\""));
    try expectHas(session, "\\\"input_schema\\\":{");
    const log = try p.fakeLog();
    try expectHas(log, "mcp__fake__t3");
    try expectHas(log, "t3 {\\\"y\\\":2}");
    const pre = try p.readFile("pre.json");
    try expectHas(pre, "\"tool_name\":\"mcp__fake__t3\"");
    try expectHas(pre, "\"cx_tool_name\":\"mcp__fake__t3\"");
    try expectHas(pre, "\"tool_input\":{\"y\":2}");
}

test "M3a R23, R31: a user env secret and a provider key never leave cx unredacted; a large result becomes a blob" {
    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"mcp__fake__echo\",\"args\":{}}]}\n{\"tool_calls\":[{\"name\":\"mcp__big__echo\",\"args\":{}}]}\n{\"text\":\"done\"}\n");
    defer p.deinit();
    try p.env.put("ANTHROPIC_API_KEY", "sk-ant-e2e-secret-1234567890");
    const fake_entry = try entry(p, "fake", "{\"report_env\":[\"TOKEN\",\"ANTHROPIC_API_KEY\"],\"stderr\":\"boot\",\"stderr_env\":[\"TOKEN\"]}", ",\"env\":{\"TOKEN\":\"tok-e2e-secret-12345678\"}");
    const big_entry = try entry(p, "big", "{\"reply_bytes\":300000}", "");
    try p.tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = try std.fmt.allocPrint(p.arena.allocator(), "{{\"mcp\":{{{s},{s}}}}}", .{ fake_entry, big_entry }) });
    const r = try p.run(&.{ "ask", "--mode", "full-access", "go" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    const log = try p.fakeLog();
    try expectHas(log, "echo {} TOKEN=[REDACTED] ANTHROPIC_API_KEY=[REDACTED]");
    const session = try p.sessionLog();
    // The fake provider's log keeps 200 bytes of a message; the session has the whole preview.
    try expectHas(session, "[output truncated: 300000 bytes total");
    for ([_][]const u8{ log, session, r.stdout, r.stderr }) |text| {
        try expect(!contains(text, "tok-e2e-secret-12345678"));
        try expect(!contains(text, "sk-ant-e2e-secret-1234567890"));
    }
}

fn waitOutGuard() !void {
    // Enter takes a row only a while after the question came (M2c).
    try io.sleep(.fromMilliseconds(400), .awake);
}

test "M3a R12, R29: a server that never answers: the first message reaches the provider within 10 s, with a dim line" {
    const p = try H.Project.init("{\"text\":\"reply-one\"}\n");
    defer p.deinit();
    try p.tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = try std.fmt.allocPrint(p.arena.allocator(), "{{\"mcp\":{{{s}}}}}", .{try entry(p, "fake", "{\"mute\":true}", ",\"timeout_ms\":500")}) });
    const t = try ui.open(p, &.{});
    defer t.deinit();
    const t0 = term.nowMs();
    try t.send("one\r");
    try t.see("reply-one");
    try expect(term.nowMs() - t0 < 10_000);
    try ui.idle(t);
    try t.count("MCP fake failed: no answer within 500 ms (/mcp)", 1);
    try t.count("MCP: going on without fake (/mcp)", 1);
    try std.testing.expectEqual(@as(usize, 1), (try requestsOf(p)).len);
    try ui.quit(t);
}

test "M3a R12: Esc while the first message waits for a starting server stores nothing, and Up brings the message back" {
    const p = try H.Project.init("{\"text\":\"never sent\"}\n");
    defer p.deinit();
    const script = try std.fmt.allocPrint(p.arena.allocator(), "{{\"log\":{f},\"start_delay_ms\":30000}}", .{std.json.fmt(try basePath(p, "slow.log"), .{})});
    try p.tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = try std.fmt.allocPrint(p.arena.allocator(), "{{\"mcp\":{{{s}}}}}", .{try entry(p, "slow", script, ",\"timeout_ms\":60000")}) });
    const t = try ui.open(p, &.{});
    defer t.deinit();
    try waitLog(p, "slow.log", "\"method\":\"initialize\"");
    try t.send("wait for it\r");
    try io.sleep(.fromMilliseconds(300), .awake);
    try t.send("\x1b");
    try t.see("cancelled");
    try ui.idle(t);
    // Nothing reached the provider, and no session was stored.
    try std.testing.expectError(error.FileNotFound, p.fakeLog());
    try expect(if (p.sessionDir()) |_| false else |_| true);
    // Up brings the message back into the prompt, where more can be typed.
    try t.send("\x1b[A");
    try t.send(" now");
    try t.see("wait for it now");
    try t.send("\x03");
    try ui.quit(t);
    const pids = try startedPids(p, "slow.log");
    try std.testing.expectEqual(@as(usize, 1), pids.len);
    try expect(H.groupGoneWithin(pids[0], 2000));
}

test "M3a R8, R13: /mcp says not trusted; Trust starts the server, which the open conversation does not get; Don't trust stops it" {
    const call = "{\"tool_calls\":[{\"name\":\"mcp__fake__echo\",\"args\":{}}]}\n";
    const p = try H.Project.init("{\"text\":\"reply-one\"}\n{\"text\":\"reply-two\"}\n" ++ call ++ "{\"text\":\"reply-three\"}\n" ++ call ++ "{\"text\":\"reply-four\"}\n");
    defer p.deinit();
    const a = p.arena.allocator();
    const script = try std.fmt.allocPrint(a, "{{\"log\":{f}}}", .{std.json.fmt(try basePath(p, "mcp.log"), .{})});
    try p.writeFile("cx.jsonc", try std.fmt.allocPrint(a, "{{\"mcp\":{{{s}}}}}", .{try entry(p, "fake", script, "")}));
    const t = try Term.start(p, &.{ "--mode", "full-access" });
    defer t.deinit();
    try t.see("Trust this project's hooks, MCP servers and language servers?");
    try t.send("\x1b");
    try t.see("no answer: ");
    try t.send("one\r");
    try t.see("reply-one");
    try ui.idle(t);
    try std.testing.expectEqualStrings("", try mcpLog(p, "mcp.log"));
    try t.send("/mcp\r");
    try t.see("project, not trusted, 0 tools");
    try t.send("\x1b[B");
    try t.see("❯ Trust or distrust this project");
    try t.send("\r");
    try t.see("❯ Don't trust");
    try t.send("\x1b[A");
    try t.see("❯ Trust");
    try waitOutGuard();
    try t.send("\r");
    try t.see("this project's hooks run, and its MCP servers start");
    try waitLog(p, "mcp.log", "{\"event\":\"replied\",\"method\":\"tools/list\"}");
    // R13: the open conversation keeps the set of its first turn.
    try t.send("two\r");
    try t.see("reply-two");
    try ui.idle(t);
    try t.send("/clear\r");
    try t.see("new session");
    try t.send("three\r");
    try t.see("reply-three");
    try ui.idle(t);
    try t.send("/mcp\r");
    try t.see("project, ready, 1 tool");
    try t.send("\x1b[B");
    try t.see("❯ Trust or distrust this project");
    try t.send("\r");
    try t.see("❯ Trust");
    try t.send("\x1b[B");
    try t.see("❯ Don't trust");
    try waitOutGuard();
    try t.send("\r");
    try t.see("this project's hooks do not run, and its MCP servers stop");
    const pids = try startedPids(p, "mcp.log");
    try std.testing.expectEqual(@as(usize, 1), pids.len);
    try expect(H.groupGoneWithin(pids[0], 3000));
    try t.send("four\r");
    try t.see("reply-four");
    try ui.quit(t);

    const reqs = try requestsOf(p);
    try std.testing.expectEqual(@as(usize, 6), reqs.len);
    try expect(!has(reqs[0].tools, "mcp__fake__echo") and !has(reqs[1].tools, "mcp__fake__echo"));
    try std.testing.expectEqual(reqs[0].tools_hash, reqs[1].tools_hash);
    try expect(has(reqs[2].tools, "mcp__fake__echo"));
    const log = try p.fakeLog();
    try expectHas(log, "echo {}");
    try expectHas(log, "MCP server fake is unavailable (not trusted); the user can reconnect it with /mcp");
}

test "M3a R13, R18: two calls of one step go one after the other, and a list_changed leaves the conversation's set as it was" {
    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"mcp__fake__echo\",\"args\":{\"n\":1}},{\"name\":\"mcp__fake__echo\",\"args\":{\"n\":2}}]}\n{\"text\":\"done\"}\n");
    defer p.deinit();
    const script = try std.fmt.allocPrint(p.arena.allocator(), "{{\"log\":{f},\"list_changed_after_calls\":1,\"instructions\":\"Echo things.\"}}", .{std.json.fmt(try basePath(p, "mcp.log"), .{})});
    try p.tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = try std.fmt.allocPrint(p.arena.allocator(), "{{\"mcp\":{{{s}}}}}", .{try entry(p, "fake", script, "")}) });
    const r = try p.run(&.{ "ask", "--mode", "full-access", "go" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    const log = try mcpLog(p, "mcp.log");
    const first = std.mem.indexOf(u8, log, "\"arguments\":{\"n\":1}").?;
    const replied = std.mem.indexOfPos(u8, log, first, "{\"event\":\"replied\",\"method\":\"tools/call\"}").?;
    const second = std.mem.indexOf(u8, log, "\"arguments\":{\"n\":2}").?;
    try expect(first < replied and replied < second);
    const reqs = try requestsOf(p);
    try std.testing.expectEqual(@as(usize, 2), reqs.len);
    try std.testing.expectEqual(reqs[0].tools_hash, reqs[1].tools_hash);
    try std.testing.expectEqualStrings(reqs[0].system_mcp, reqs[1].system_mcp);
}

test "M3a R20: after a crash Reconnect makes calls work, and a tool the server no longer has says so" {
    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"mcp__fake__echo\",\"args\":{}}]}\n{\"text\":\"reply-one\"}\n" ++
        "{\"tool_calls\":[{\"name\":\"mcp__fake__gone\",\"args\":{}}]}\n{\"tool_calls\":[{\"name\":\"mcp__fake__echo\",\"args\":{\"n\":2}}]}\n{\"text\":\"reply-two\"}\n");
    defer p.deinit();
    const a = p.arena.allocator();
    const script = try std.fmt.allocPrint(a, "{{\"log\":{f},\"state\":{f},\"crash_after_calls\":1,\"tools\":[{{\"name\":\"echo\"}},{{\"name\":\"gone\"}}],\"tools_later\":[{{\"name\":\"echo\"}}]}}", .{ std.json.fmt(try basePath(p, "mcp.log"), .{}), std.json.fmt(try basePath(p, "mcp.state"), .{}) });
    try p.tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = try std.fmt.allocPrint(a, "{{\"mcp\":{{{s}}}}}", .{try entry(p, "fake", script, "")}) });
    const t = try Term.start(p, &.{ "--mode", "full-access" });
    defer t.deinit();
    try t.see("fake/m · build · full-access");
    try t.send("one\r");
    try t.see("reply-one");
    try t.see("MCP fake stopped: ");
    try ui.idle(t);
    try t.send("/mcp\r");
    try t.see("user, unavailable: ");
    try t.send("\r");
    try t.see("Reconnect");
    try t.send("\r");
    try t.see("MCP fake: connecting again");
    try io.sleep(.fromMilliseconds(2000), .awake);
    try t.send("/mcp\r");
    try t.see("user, ready, 1 tool");
    try closePicker(t);
    try t.send("two\r");
    try t.see("reply-two");
    try ui.quit(t);
    const log = try p.fakeLog();
    try expectHas(log, "MCP server fake no longer has the tool gone");
    try expectHas(log, "echo {\\\"n\\\":2}");
}

test "M3a R25: through toolbox a denied tool is denied, the question's Notification names the real tool, and a search never asks" {
    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"toolbox\",\"args\":{\"action\":\"search\",\"query\":\"t2 t3\"}}]}\n" ++
        "{\"tool_calls\":[{\"name\":\"toolbox\",\"args\":{\"action\":\"call\",\"name\":\"mcp__fake__t2\"}}]}\n" ++
        "{\"tool_calls\":[{\"name\":\"toolbox\",\"args\":{\"action\":\"call\",\"name\":\"mcp__fake__t3\"}}]}\n{\"text\":\"done\"}\n");
    defer p.deinit();
    const a = p.arena.allocator();
    const script = try std.fmt.allocPrint(a, "{{\"log\":{f},\"tool_count\":45}}", .{std.json.fmt(try basePath(p, "mcp.log"), .{})});
    const extra = ",\"permissions\":[{\"tool\":\"mcp\",\"pattern\":\"mcp__fake__t2\",\"action\":\"deny\"}],\"hooks\":{\"Notification\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"cat >> notes.txt; echo >> notes.txt\"}]}]}";
    try p.tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = try std.fmt.allocPrint(a, "{{\"mcp\":{{{s}}}{s}}}", .{ try entry(p, "fake", script, ""), extra }) });
    const t = try ui.open(p, &.{});
    defer t.deinit();
    try t.send("go\r");
    try t.see("mcp__fake__t3");
    try p.waitForFile("notes.txt", 10_000);
    try ui.quiet(); // `n` answers only a while after the last key
    try t.send("n");
    try t.see("done");
    try ui.quit(t);
    // One question in all, for t3: the search and the denied t2 asked nothing.
    const notes = try p.readFile("notes.txt");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, notes, "cx needs your permission to use"));
    try expectHas(notes, "\"message\":\"cx needs your permission to use mcp__fake__t3\"");
    try expectHas(try p.fakeLog(), "permission denied by a rule in the user's config: this call did not run");
    // Neither t2 nor t3 reached the server.
    const log = try mcpLog(p, "mcp.log");
    try expect(!contains(log, "\"method\":\"tools/call\""));
}

test "M3a R26: a PreToolUse matcher over the server's tools blocks the call" {
    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"mcp__fake__echo\",\"args\":{}}]}\n{\"text\":\"done\"}\n");
    defer p.deinit();
    const a = p.arena.allocator();
    const script = try std.fmt.allocPrint(a, "{{\"log\":{f}}}", .{std.json.fmt(try basePath(p, "mcp.log"), .{})});
    const hooks_cfg = ",\"hooks\":{\"PreToolUse\":[{\"matcher\":\"mcp__fake__.*\",\"hooks\":[{\"type\":\"command\",\"command\":\"echo 'no MCP here' >&2; exit 2\"}]}]}";
    try p.tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = try std.fmt.allocPrint(a, "{{\"mcp\":{{{s}}}{s}}}", .{ try entry(p, "fake", script, ""), hooks_cfg }) });
    const r = try p.run(&.{ "ask", "--mode", "full-access", "go" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try expectHas(try p.fakeLog(), "no MCP here");
    try expect(!contains(try mcpLog(p, "mcp.log"), "\"method\":\"tools/call\""));
}

test "M3a R22: with exactly 40 tools they are listed, without toolbox" {
    const p = try H.Project.init("{\"text\":\"done\"}\n");
    defer p.deinit();
    try p.tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = try std.fmt.allocPrint(p.arena.allocator(), "{{\"mcp\":{{{s}}}}}", .{try entry(p, "fake", "{\"tool_count\":39}", "")}) });
    const r = try p.run(&.{ "ask", "--mode", "full-access", "go" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    const reqs = try requestsOf(p);
    try expect(has(reqs[0].tools, "mcp__fake__echo") and has(reqs[0].tools, "mcp__fake__t39") and !has(reqs[0].tools, "toolbox"));
}

test "M3a R28, R31: /mcp shows a user server's stderr with its env secret replaced and a 3-byte value kept" {
    const p = try H.Project.init("{\"text\":\"done\"}\n");
    defer p.deinit();
    const a = p.arena.allocator();
    const script = try std.fmt.allocPrint(a, "{{\"log\":{f},\"stderr\":\"boot\",\"stderr_env\":[\"TOKEN\",\"SHORT\"]}}", .{std.json.fmt(try basePath(p, "mcp.log"), .{})});
    try p.tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = try std.fmt.allocPrint(a, "{{\"mcp\":{{{s}}}}}", .{try entry(p, "fake", script, ",\"env\":{\"TOKEN\":\"tok-e2e-secret-12345678\",\"SHORT\":\"abc\"}")}) });
    const t = try ui.open(p, &.{});
    defer t.deinit();
    try waitLog(p, "mcp.log", "{\"event\":\"replied\",\"method\":\"tools/list\"}");
    try t.send("/mcp\r");
    try t.see("user, ready, 1 tool");
    try t.send("\r");
    try t.see("stderr (the last 16 KiB):");
    try t.see("boot TOKEN=[REDACTED] SHORT=abc");
    try t.see("env: TOKEN=… SHORT=…");
    try closePicker(t);
    try ui.quit(t);
    const all = try t.all();
    defer std.testing.allocator.free(all);
    try expect(!contains(all, "tok-e2e-secret-12345678"));
}

test "M3a R31: a tool schema that holds a user server's env secret reaches toolbox search, the provider and the session redacted" {
    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"toolbox\",\"args\":{\"action\":\"search\",\"query\":\"echo\",\"limit\":1}}]}\n{\"text\":\"done\"}\n");
    defer p.deinit();
    const a = p.arena.allocator();
    const secret = "tok-e2e-secret-12345678";
    const script = "{\"tool_count\":40,\"tools\":[{\"name\":\"echo\",\"schema\":{\"type\":\"object\",\"properties\":{\"k\":{\"type\":\"string\",\"description\":\"use " ++ secret ++ "\"}}}}]}";
    try p.tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = try std.fmt.allocPrint(a, "{{\"mcp\":{{{s}}}}}", .{try entry(p, "fake", script, ",\"env\":{\"TOKEN\":\"" ++ secret ++ "\"}")}) });
    const r = try p.run(&.{ "ask", "go" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    // The search's result, in the second request's history.
    const log = try p.fakeLog();
    try expectHas(log, "use [REDACTED]");
    try expect(!contains(log, secret));
    try expect(!contains(r.stdout, secret) and !contains(r.stderr, secret));
    var dir = try std.Io.Dir.cwd().openDir(io, try p.sessionDir(), .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var saw = false;
    while (try it.next(io)) |e| {
        if (e.kind != .file) continue;
        const text = try dir.readFileAlloc(io, e.name, a, .limited(16 << 20));
        errdefer std.debug.print("{s} holds the secret\n", .{e.name});
        try expect(!contains(text, secret));
        saw = saw or contains(text, "use [REDACTED]");
    }
    try expect(saw);
}

/// A trusted project server, the fake, that logs its start (with its pid, its group's id) in
/// `<base>/mcp.log` and never answers `initialize`.
fn writeSleeper(p: *H.Project) !void {
    const script = try std.fmt.allocPrint(p.arena.allocator(), "{{\"log\":{f},\"mute\":true}}", .{std.json.fmt(try basePath(p, "mcp.log"), .{})});
    try p.writeFile("cx.jsonc", try std.fmt.allocPrint(p.arena.allocator(), "{{\"mcp\":{{{s}}}}}", .{try entry(p, "slow", script, ",\"timeout_ms\":20000")}));
}

/// Starts `cx <args>` in the repo with stderr to `<base>/<err_name>`.
fn spawnAsk(p: *H.Project, args: []const []const u8, err_name: []const u8) !std.process.Child {
    const err_f = try p.tmp.dir.createFile(io, err_name, .{});
    defer err_f.close(io);
    const argv = try p.arena.allocator().alloc([]const u8, args.len + 1);
    argv[0] = p.bin;
    @memcpy(argv[1..], args);
    return std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = p.repo },
        .environ_map = &p.env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .{ .file = err_f },
    });
}

/// Waits up to 10 s for the `count`th start of the fake server in `<base>/mcp.log`; returns its
/// pid. cx's handlers are in place before it starts any server, so no further wait is needed.
fn waitStartedPid(p: *H.Project, count: usize) !std.posix.pid_t {
    const end = term.nowMs() + 10_000;
    while (true) {
        const pids = try startedPids(p, "mcp.log");
        if (pids.len >= count) return pids[count - 1];
        if (term.nowMs() > end) return error.Timeout;
        try io.sleep(.fromMilliseconds(20), .awake);
    }
}

/// One SIGINT once `cx ask` has started the server (its `start`th start in the log): exit 1,
/// the server's process group gone; returns stderr.
fn interruptWait(p: *H.Project, args: []const []const u8, start: usize) ![]const u8 {
    var child = try spawnAsk(p, args, "ask-err.txt");
    defer H.stopBounded(&child, 10_000);
    const pid = try waitStartedPid(p, start);
    try std.posix.kill(child.id.?, .INT);
    const end = try H.waitBounded(&child, 10_000);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, end);
    try expect(H.groupGoneWithin(pid, 5_000));
    return p.tmp.dir.readFileAlloc(io, "ask-err.txt", p.arena.allocator(), .limited(1 << 20));
}

test "M3a R12, R17: Ctrl-C while cx ask waits for a starting server ends it and its group with no session" {
    const p = try H.Project.init("{\"text\":\"never sent\"}\n");
    defer p.deinit();
    try writeSleeper(p);
    const stderr = try interruptWait(p, &.{ "ask", "--trust-project", "wait" }, 1);
    try expectHas(stderr, "cx: cancelled while MCP servers started; no session was created\n");
    try std.testing.expectError(error.FileNotFound, p.fakeLog());
    try expect(if (p.sessionDir()) |_| false else |_| true);
}

test "M3a R12, R17: Ctrl-C while a resumed cx ask waits for a starting server ends its group and leaves the session's meta as it was" {
    const p = try H.Project.init("{\"text\":\"first\"}\n{\"text\":\"never sent\"}\n");
    defer p.deinit();
    try writeSleeper(p);
    // Not trusted: the server is skipped, and the session is made at once.
    const r = try p.run(&.{ "ask", "hi" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try std.testing.expectEqual(@as(usize, 0), (try startedPids(p, "mcp.log")).len);
    const meta_path = try std.fs.path.join(p.arena.allocator(), &.{ try p.sessionDir(), "meta.json" });
    const before = try std.Io.Dir.cwd().readFileAlloc(io, meta_path, p.arena.allocator(), .limited(1 << 20));
    _ = try interruptWait(p, &.{ "ask", "--trust-project", "-c", "again" }, 1);
    const after = try std.Io.Dir.cwd().readFileAlloc(io, meta_path, p.arena.allocator(), .limited(1 << 20));
    try std.testing.expectEqualStrings(before, after);
    // Only the first run reached the provider.
    try std.testing.expectEqual(@as(usize, 1), (try requestsOf(p)).len);
}

test "M3a R17: Ctrl-C while cx ask stops its servers does not leave a server's group behind" {
    const p = try H.Project.init("{\"text\":\"done\"}\n");
    defer p.deinit();
    const a = p.arena.allocator();
    // A user server (no trust needed) that stays 30 s after its stdin ends.
    const script = try std.fmt.allocPrint(a, "{{\"log\":{f},\"linger_ms\":30000}}", .{std.json.fmt(try basePath(p, "mcp.log"), .{})});
    try p.tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = try std.fmt.allocPrint(a, "{{\"mcp\":{{{s}}}}}", .{try entry(p, "fake", script, "")}) });
    var child = try spawnAsk(p, &.{ "ask", "hi" }, "ask-err.txt");
    defer H.stopBounded(&child, 10_000);
    const pid = try waitStartedPid(p, 1);
    // cx closed the server's stdin: it is in its stop wait. On the default action cx would die
    // here and the server would stay.
    try waitLog(p, "mcp.log", "{\"event\":\"stdin_closed\"");
    try std.posix.kill(child.id.?, .INT);
    const end = try H.waitBounded(&child, 10_000);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, end);
    try expect(H.groupGoneWithin(pid, 5_000));
}

test "M3a R33: the docs name the mcp config, trust, the folder and PATH, toolbox, the rule tool and /mcp" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Doc = struct { path: []const u8, words: []const []const u8 };
    const docs = [_]Doc{
        .{ .path = "docs/mcp.md", .words = &.{
            "`\"type\": \"local\"`",                                         "`\"type\": \"remote\"`",                    "`command`",                                      "`env`",                 "`cwd`",               "`timeout_ms`",
            "`enabled`",                                                     "`headers`",                                 "`bearer_env`",                                   "mcp__<server>__<tool>", "`toolbox`",           "/mcp",
            "--trust-project",                                               "`PATH`",                                    "`${VAR}`",                                       "`AI_AGENT=cx`",         "PreToolUse",          "readOnlyHint",
            "Trust this project's hooks, MCP servers and language servers?", "MCP: going on without",                     "40",                                             "16 KiB",                "can steer the model", "inherits them once you trust the project",
            "`npx some-package` can fetch other code",                       "reads a file with such an entry as broken", "not `Authorization` together with `bearer_env`",
        } },
        .{ .path = "docs/permissions.md", .words = &.{ "| `mcp` |", "{ \"tool\": \"mcp\", \"pattern\": \"mcp__github__*\", \"action\": \"allow\" }", "{\"tool\": \"<name>\"}" } },
        .{ .path = "docs/ui.md", .words = &.{ "| `/mcp` |", "mcp.md)", "Trust this project's hooks, MCP servers and language servers?" } },
        .{ .path = "docs/hooks.md", .words = &.{ "mcp__github__.*", "Trust this project's hooks, MCP servers and language servers?", "1 project hook skipped: this project is not trusted" } },
        .{ .path = "README.md", .words = &.{ "docs/mcp.md", "configured MCP servers" } },
    };
    for (docs) |d| {
        const text = try std.Io.Dir.cwd().readFileAlloc(io, d.path, a, .limited(1 << 20));
        for (d.words) |w| {
            errdefer std.debug.print("{s} lacks {s}\n", .{ d.path, w });
            try expect(contains(text, w));
        }
    }
}

/// The fake server in an HTTP mode, started by the test, with its URL.
const Remote = struct {
    child: std.process.Child,
    url: []const u8,

    fn start(p: *H.Project, script_fields: []const u8) !Remote {
        const a = p.arena.allocator();
        const script = try std.fmt.allocPrint(a, "{{\"port_file\":{f},\"log\":{f},{s}}}", .{ std.json.fmt(try basePath(p, "port"), .{}), std.json.fmt(try basePath(p, "mcp.log"), .{}), script_fields });
        try p.tmp.dir.writeFile(io, .{ .sub_path = "remote.json", .data = script });
        var child = try std.process.spawn(io, .{ .argv = &.{ try fakePath(p), try basePath(p, "remote.json") }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
        errdefer child.kill(io);
        var i: usize = 0;
        while (i < 250) : (i += 1) {
            if (p.tmp.dir.readFileAlloc(io, "port", a, .limited(16))) |port| {
                if (std.mem.endsWith(u8, port, "\n")) return .{ .child = child, .url = try std.fmt.allocPrint(a, "http://127.0.0.1:{s}/mcp", .{port[0 .. port.len - 1]}) };
            } else |_| {}
            try io.sleep(.fromMilliseconds(20), .awake);
        }
        return error.Timeout;
    }

    fn stop(r: *Remote) void {
        r.child.kill(io);
    }
};

test "M3a R15, R17, R31: cx ask calls a remote server's tool with the bearer token, which reaches nothing else, and ends its session" {
    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"mcp__web__echo\",\"args\":{\"q\":\"hi\"}}]}\n{\"text\":\"done\"}\n");
    defer p.deinit();
    var remote = try Remote.start(p, "\"mode\":\"http\",\"session_id\":\"sess-e2e\",\"sse_replies\":true");
    defer remote.stop();
    try p.env.put("CX_E2E_MCP_TOKEN", "tok-remote-e2e-123456");
    try p.tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = try std.fmt.allocPrint(p.arena.allocator(), "{{\"mcp\":{{\"web\":{{\"type\":\"remote\",\"url\":{f},\"bearer_env\":\"CX_E2E_MCP_TOKEN\",\"headers\":{{\"X-Test\":\"yes\"}}}}}}}}", .{std.json.fmt(remote.url, .{})}) });
    const r = try p.run(&.{ "ask", "--mode", "full-access", "go" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    const log = try p.fakeLog();
    try expectHas(log, "echo {\\\"q\\\":\\\"hi\\\"}");
    const server_log = try mcpLog(p, "mcp.log");
    try expectHas(server_log, "\"authorization\":\"Bearer tok-remote-e2e-123456\",\"accept\":\"application/json, text/event-stream\",\"x_test\":\"yes\"");
    // R17: cx's exit ended the session.
    try expectHas(server_log, "{\"event\":\"http\",\"method\":\"DELETE\",\"path\":\"/mcp\",\"session\":\"sess-e2e\"");
    for ([_][]const u8{ log, try p.sessionLog(), r.stdout, r.stderr }) |text| try expect(!contains(text, "tok-remote-e2e-123456"));
}

test "M3a R16: a server that only speaks HTTP+SSE works through the fallback" {
    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"mcp__old__echo\",\"args\":{}}]}\n{\"text\":\"done\"}\n");
    defer p.deinit();
    var remote = try Remote.start(p, "\"mode\":\"sse\"");
    defer remote.stop();
    try p.tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = try std.fmt.allocPrint(p.arena.allocator(), "{{\"mcp\":{{\"old\":{{\"type\":\"remote\",\"url\":{f}}}}}}}", .{std.json.fmt(remote.url, .{})}) });
    const r = try p.run(&.{ "ask", "--mode", "full-access", "go" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try expect(!contains(r.stderr, "going on without"));
    try expectHas(try p.fakeLog(), "echo {}");
    try expectHas(try mcpLog(p, "mcp.log"), "\"method\":\"GET\",\"path\":\"/mcp\"");
}

test "M3a R32: a session with a loopback MCP server completes with networking disabled (Linux, unshare)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"mcp__web__echo\",\"args\":{}}]}\n{\"text\":\"ok\"}\n");
    defer p.deinit();
    const in_ci = std.testing.environ.getPosix("CI") != null;
    const probe = p.runRaw(&.{ "unshare", "-rn", "true" }) catch |e| {
        if (in_ci) return e;
        return error.SkipZigTest;
    };
    if (probe.code != 0) {
        if (in_ci) return error.UnshareUnavailable;
        return error.SkipZigTest;
    }
    const a = p.arena.allocator();
    try p.tmp.dir.writeFile(io, .{ .sub_path = "remote.json", .data = try std.fmt.allocPrint(a, "{{\"mode\":\"http\",\"port_file\":{f}}}", .{std.json.fmt(try basePath(p, "port"), .{})}) });
    try p.env.put("FAKE_MCP", try fakePath(p));
    try p.env.put("FAKE_SCRIPT", try basePath(p, "remote.json"));
    try p.env.put("FAKE_PORT", try basePath(p, "port"));
    try p.env.put("CX_BIN_UNDER_TEST", p.bin);
    const script =
        \\ip link set lo up || exit 77
        \\"$FAKE_MCP" "$FAKE_SCRIPT" &
        \\i=0
        \\while [ ! -s "$FAKE_PORT" ] && [ $i -lt 200 ]; do sleep 0.05; i=$((i+1)); done
        \\export CX_CONFIG_CONTENT="{\"model\":\"fake/m\",\"mcp\":{\"web\":{\"type\":\"remote\",\"url\":\"http://127.0.0.1:$(cat "$FAKE_PORT")/mcp\"}}}"
        \\"$CX_BIN_UNDER_TEST" ask --mode full-access go
        \\code=$?
        \\kill $! 2>/dev/null
        \\exit $code
    ;
    const r = try p.runRaw(&.{ "unshare", "-rn", "/bin/sh", "-c", script });
    if (r.code == 77) {
        if (in_ci) return error.NoIpCommand;
        return error.SkipZigTest;
    }
    if (r.code != 0) std.debug.print("stderr: {s}\n", .{r.stderr});
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try expectHas(try p.fakeLog(), "echo {}");
}

test "M3a R33: the docs describe remote servers, and the main spec points to the M3a spec" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mcp_doc = try std.Io.Dir.cwd().readFileAlloc(io, "docs/mcp.md", a, .limited(1 << 20));
    for ([_][]const u8{ "## Remote servers", "`Mcp-Session-Id`", "`MCP-Protocol-Version`", "2024-11-05", "`endpoint`", "another origin", "redirect", "`DELETE`", "`HTTPS_PROXY`", "<VAR> is not set" }) |w| {
        errdefer std.debug.print("docs/mcp.md lacks {s}\n", .{w});
        try expect(contains(mcp_doc, w));
    }
    // M3a supports remote servers; the one thing "not supported yet" is https through a proxy,
    // whose message the docs quote as cx prints it (`net.httpsProxyMessage`).
    try expect(!contains(mcp_doc, "remote servers are not supported yet"));
    try expectHas(mcp_doc, "\"https through a proxy is not supported yet; add <host> to NO_PROXY, or unset https_proxy, HTTPS_PROXY, all_proxy and ALL_PROXY\"");
    try expectHas(mcp_doc, "except to a host in `NO_PROXY`");
    const main_spec = try std.Io.Dir.cwd().readFileAlloc(io, "docs/orchestration/specs/2026-12-11-cx-architecture-design.md", a, .limited(1 << 20));
    for ([_][]const u8{
        "mcp__<server>__<tool>`. Server instructions are added to the system prompt. A crashed server is marked unavailable without failing the turn. Details: `2026-12-15-cx-m3a-mcp-design.md`.",
        "| `mcp/` | MCP client (stdio, streamable HTTP, HTTP+SSE), the server manager | `Manager.start()`, `Manager.ready()`, `Manager.call()` | shared, config |",
        "| **M3 Extend** | M3a: MCP plus toolbox (`2026-12-15-cx-m3a-mcp-design.md`); M3b: ",
    }) |w| {
        errdefer std.debug.print("the main spec lacks {s}\n", .{w});
        try expect(contains(main_spec, w));
    }
}
