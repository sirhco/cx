//! Hooks, project trust and skills end to end, with the fake provider (M2c).
const std = @import("std");
const H = @import("harness.zig");
const ui = @import("ui.zig");
const term = @import("term.zig");
const Term = term.Term;

const expect = std.testing.expect;

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

/// The fake log; empty when no request was made.
fn fakeLog(p: *H.Project) ![]const u8 {
    return p.fakeLog() catch |e| switch (e) {
        error.FileNotFound => "",
        else => e,
    };
}

fn requests(p: *H.Project) !usize {
    return std.mem.count(u8, try fakeLog(p), "\n");
}

fn trustFile(p: *H.Project) ![]const u8 {
    return p.tmp.dir.readFileAlloc(p.io, "home/trusted.json", p.arena.allocator(), .limited(1 << 20)) catch |e| switch (e) {
        error.FileNotFound => "",
        else => e,
    };
}

/// How often `text` is on the screen and in the scrollback.
fn times(t: *Term, text: []const u8) !usize {
    const s = try t.all();
    defer std.testing.allocator.free(s);
    return std.mem.count(u8, s, text);
}

/// Until `text` is there more than `n` times: a new one, whatever the scrollback kept of the old.
fn seeMore(t: *Term, text: []const u8, n: usize) !void {
    const end = term.nowMs() + 10_000;
    while (true) {
        const before = t.painted();
        if (try times(t, text) > n) return;
        if (term.nowMs() > end) {
            std.debug.print("no new: {s}\n", .{text});
            return error.Timeout;
        }
        try t.repaint(before);
    }
}

fn shellCall(comptime command: []const u8) []const u8 {
    return "{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"" ++ command ++ "\"}}]}\n";
}

/// Until an Enter can answer the trust question (`prompt.guard_ms`, 300 ms, and slack).
fn waitOutGuard() !void {
    try std.testing.io.sleep(.fromMilliseconds(400), .awake);
}

const ran_hook =
    \\{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"echo x >> ran.txt"}]}]}}
;

test "R7, R8, R9, R10: a project hook runs only once it is trusted; both answers are stored until the hooks change" {
    const p = try H.Project.init("{\"text\":\"reply-one\"}\n{\"text\":\"reply-two\"}\n{\"text\":\"reply-three\"}\n{\"text\":\"reply-four\"}\n");
    defer p.deinit();
    try p.writeFile("cx.jsonc", ran_hook);
    {
        const t = try Term.start(p, &.{});
        defer t.deinit();
        try t.see("Trust this project's hooks, MCP servers and language servers?");
        try t.see("UserPromptSubmit *: echo x >> ran.txt");
        // "Don't trust" is chosen at first, so a stray Enter cannot trust. Enter takes only a row
        // that a frame showed as the chosen one, and only a while after the question came.
        try t.see("❯ Don't trust");
        try t.send("\x1b[A");
        try t.see("❯ Trust");
        try t.send("\x1b[B");
        try t.see("❯ Don't trust");
        try waitOutGuard();
        try t.send("\r");
        try t.see("this project's hooks do not run");
        try t.send("go\r");
        try t.see("reply-one");
        try ui.idle(t);
        try expect(!try p.fileExists("ran.txt"));
        try ui.quit(t);
    }
    // R8: "Don't trust" is stored: the next start does not ask, and the hook still does not run.
    try expect(contains(try trustFile(p), "\"answer\": \"no\""));
    {
        const t = try ui.open(p, &.{});
        defer t.deinit();
        try t.send("again\r");
        try t.see("reply-two");
        try ui.idle(t);
        try t.count("Trust this project's hooks, MCP servers and language servers?", 0);
        try expect(!try p.fileExists("ran.txt"));
        // R9: /hooks opens the question at the current answer, and Trust counts from the next hook.
        try t.send("/hooks\r");
        try t.see("not trusted: they do not run");
        try t.see("❯ Don't trust");
        try t.send("\x1b[A");
        try t.see("❯ Trust");
        try waitOutGuard();
        try t.send("\r");
        try t.see("this project's hooks run");
        try t.send("third\r");
        try t.see("reply-three");
        try ui.idle(t);
        try std.testing.expectEqualStrings("x\n", try p.readFile("ran.txt"));
        try ui.quit(t);
    }
    try expect(contains(try trustFile(p), "\"answer\": \"yes\""));
    // R10: cx ask runs them on the stored yes, without the skipped line.
    const r = try p.run(&.{ "ask", "fourth" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try expect(!contains(r.stderr, "skipped"));
    try std.testing.expectEqualStrings("x\nx\n", try p.readFile("ran.txt"));
    // Another command: another fingerprint, so cx asks again.
    try p.writeFile("cx.jsonc",
        \\{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"echo y >> ran.txt"}]}]}}
    );
    const t = try Term.start(p, &.{});
    defer t.deinit();
    try t.see("Trust this project's hooks, MCP servers and language servers?");
    try t.send("\x1b");
    try t.see("no answer: this project's hooks do not run");
    try ui.quit(t);
}

test "R10: cx ask skips untrusted project hooks with one line; --trust-project runs them and stores nothing" {
    const p = try H.Project.init("{\"text\":\"one\"}\n{\"text\":\"two\"}\n");
    defer p.deinit();
    try p.writeFile("cx.jsonc", ran_hook);
    const r = try p.run(&.{ "ask", "hi" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try expect(contains(r.stderr, "cx: warning: 1 project hook skipped: this project is not trusted; answer the question in cx, or pass --trust-project\n"));
    try expect(!try p.fileExists("ran.txt"));
    const t = try p.run(&.{ "ask", "--trust-project", "hi" }, null);
    try std.testing.expectEqual(@as(u8, 0), t.code);
    try expect(!contains(t.stderr, "skipped"));
    try expect(try p.fileExists("ran.txt"));
    try std.testing.expectEqualStrings("", try trustFile(p));
}

test "R15, R17: a UserPromptSubmit block stops the message: exit 2 and the reason in cx ask, a notice in the UI" {
    const p = try H.Project.init("{\"text\":\"never\"}\n");
    defer p.deinit();
    try p.env.put("CX_CONFIG_CONTENT",
        \\{"model":"fake/m","hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"echo 'not now' >&2; exit 2"}]}]}}
    );
    const r = try p.run(&.{ "ask", "hi" }, null);
    try std.testing.expectEqual(@as(u8, 2), r.code);
    try expect(contains(r.stderr, "blocked by hook: not now"));
    try expect(!contains(r.stdout, "never"));
    try std.testing.expectEqual(@as(usize, 0), try requests(p));
    const t = try ui.open(p, &.{});
    defer t.deinit();
    try t.send("hello\r");
    try t.see("blocked by hook: not now");
    try ui.idle(t);
    try t.count("never", 0);
    try ui.quit(t);
    try std.testing.expectEqual(@as(usize, 0), try requests(p));
}

const shell_script = "{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"echo hi > made.txt\"}}]}\n{\"text\":\"finished\"}\n";

test "R18, R24: PreToolUse: deny and exit 2 block a shell call with the reason for the model; exit 1 and a timeout let it run with a warning" {
    const Case = struct { hook: []const u8, runs: bool, log_has: ?[]const u8, stderr_has: ?[]const u8 };
    const cases = [_]Case{
        .{ .hook = "printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"no shell today\"}}'\n", .runs = false, .log_has = "denied by hook: no shell today", .stderr_has = null },
        .{ .hook = "echo 'stderr reason' >&2\nexit 2\n", .runs = false, .log_has = "stderr reason", .stderr_has = null },
        .{ .hook = "exit 1\n", .runs = true, .log_has = null, .stderr_has = "cx: warning: hook PreToolUse (CX_CONFIG_CONTENT): exit code 1\n" },
        .{ .hook = "sleep 5\n", .runs = true, .log_has = null, .stderr_has = "cx: warning: hook PreToolUse (CX_CONFIG_CONTENT): timed out after 1 s\n" },
    };
    for (cases) |c| {
        const p = try H.Project.init(shell_script);
        defer p.deinit();
        try p.writeFile("hook.sh", c.hook);
        try p.env.put("CX_CONFIG_CONTENT",
            \\{"model":"fake/m","hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"sh hook.sh","timeout":1}]}]}}
        );
        const r = try p.run(&.{ "ask", "--yes", "go" }, null);
        errdefer std.debug.print("hook: {s}\nstderr: {s}\n", .{ c.hook, r.stderr });
        try std.testing.expectEqual(@as(u8, 0), r.code);
        try std.testing.expectEqual(c.runs, try p.fileExists("made.txt"));
        if (c.log_has) |s| try expect(contains(try p.sessionLog(), s));
        if (c.stderr_has) |s| try expect(contains(r.stderr, s));
        try expect(r.ms < 4000); // the sleeping hook was killed after its timeout
    }
}

/// PreToolUse answers, as `sh hook.sh` prints them.
const ask_json = "printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"ask\"}}'\n";
const allow_json = "touch hook-ran\nprintf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"allow\"}}'\n";
/// Asks for every call once `ask-now` exists in the project.
const ask_when_marked = "[ -f ask-now ] && " ++ ask_json ++ "exit 0\n";

test "R18: in the UI a hook's ask asks in auto mode and over a session approval, with only one-time options" {
    const p = try H.Project.init(comptime shellCall("touch made") ++ "{\"text\":\"reply-one\"}\n" ++
        shellCall("ls") ++ "{\"text\":\"reply-two\"}\n" ++
        shellCall("touch second") ++ "{\"text\":\"reply-three\"}\n");
    defer p.deinit();
    try p.writeFile("hook.sh", ask_when_marked);
    try p.env.put("CX_CONFIG_CONTENT",
        \\{"model":"fake/m","permission_mode":"auto","hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"sh hook.sh"}]}]}}
    );
    const t = try Term.start(p, &.{});
    defer t.deinit();
    try t.see("fake/m · build · auto");
    // No ask from the hook yet: the usual prompt, and `touch …` approved for this session.
    try t.send("go\r");
    try t.see("y once · a this session · p this project · n no");
    try ui.quiet();
    try t.send("a");
    try t.see("Allow from now on in this session?");
    try ui.quiet();
    try t.send("y");
    try t.see("reply-one");
    try ui.idle(t);
    try expect(try p.fileExists("made"));
    try p.writeFile("ask-now", "");
    // `ls` runs by itself in auto mode, but the hook asks, with one-time Allow and Deny only:
    // with a session or project offer the keys would read "y once · a this session · …".
    try ui.settle(); // Enter does nothing right after an answer
    try t.send("list\r");
    try t.see("a hook asks (CX_CONFIG_CONTENT)");
    try t.see("y once · n no");
    try ui.quiet();
    try t.send("y");
    try t.see("reply-two");
    try ui.idle(t);
    // `touch second` has the session's approval of `touch …`, and the hook asks all the same.
    const asked = try times(t, "a hook asks (CX_CONFIG_CONTENT)");
    const keys = try times(t, "y once · n no");
    try ui.settle();
    try t.send("again\r");
    try seeMore(t, "a hook asks (CX_CONFIG_CONTENT)", asked);
    try seeMore(t, "y once · n no", keys);
    try ui.quiet();
    try t.send("n");
    try t.see("reply-three");
    try ui.idle(t);
    try expect(!try p.fileExists("second"));
    try ui.quit(t);
}

test "R18: in cx ask a hook's ask is denied without --yes and runs with it; a user allow skips an ask, a project allow does not" {
    const Case = struct { name: []const u8, call: []const u8, args: []const []const u8, user: bool, hook: ?[]const u8, code: u8 };
    const cases = [_]Case{
        .{ .name = "ask, no --yes", .call = shellCall("ls"), .args = &.{ "--mode", "auto" }, .user = true, .hook = ask_json, .code = 2 },
        .{ .name = "ask, --yes", .call = shellCall("ls"), .args = &.{ "--mode", "auto", "--yes" }, .user = true, .hook = ask_json, .code = 0 },
        .{ .name = "no hook", .call = shellCall("touch made"), .args = &.{}, .user = true, .hook = null, .code = 2 },
        .{ .name = "user allow", .call = shellCall("touch made"), .args = &.{}, .user = true, .hook = allow_json, .code = 0 },
        .{ .name = "project allow", .call = shellCall("touch made"), .args = &.{"--trust-project"}, .user = false, .hook = allow_json, .code = 2 },
    };
    const bash_hook =
        \\"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"sh hook.sh"}]}]}
    ;
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.name});
        const script = try std.mem.concat(std.testing.allocator, u8, &.{ c.call, "{\"text\":\"Finished.\"}\n" });
        defer std.testing.allocator.free(script);
        const p = try H.Project.init(script);
        defer p.deinit();
        try p.writeFile("listed-here", "");
        if (c.hook) |h| try p.writeFile("hook.sh", h);
        const with_hook = c.hook != null;
        try p.env.put("CX_CONFIG_CONTENT", if (with_hook and c.user) "{\"model\":\"fake/m\"," ++ bash_hook ++ "}" else "{\"model\":\"fake/m\"}");
        if (with_hook and !c.user) try p.writeFile("cx.jsonc", "{" ++ bash_hook ++ "}");
        const args = try std.mem.concat(p.arena.allocator(), []const u8, &.{ &.{"ask"}, c.args, &.{"go"} });
        const r = try p.run(args, null);
        errdefer std.debug.print("stderr: {s}\n", .{r.stderr});
        try std.testing.expectEqual(c.code, r.code);
        const log = try p.sessionLog();
        if (std.mem.eql(u8, c.call, shellCall("ls"))) {
            // What the model got: the listing, or why the call did not run.
            try std.testing.expectEqual(c.code == 0, contains(log, "listed-here"));
            try std.testing.expectEqual(c.code == 2, contains(log, "a hook asks before this call"));
        } else {
            try std.testing.expectEqual(c.code == 0, try p.fileExists("made"));
        }
        // The project's hook ran: its allow counted for nothing.
        if (with_hook and !c.user) try expect(try p.fileExists("hook-ran"));
    }
}

/// A Stop hook that blocks each turn once: the turn may end once it went on because of Stop.
const stop_once = "grep -q '\"stop_hook_active\":true' && exit 0\necho 'check the tests' >&2\nexit 2\n";

/// A request as the fake provider logs it (each message cut at 200 bytes).
const Request = struct {
    system_len: usize,
    messages: usize,
    tools: []const []const u8,
    last_user: []const u8,
    history: []const struct { role: []const u8, text: []const u8 },
};

fn requestsOf(p: *H.Project) ![]const Request {
    var out: std.ArrayList(Request) = .empty;
    var lines = std.mem.tokenizeScalar(u8, try fakeLog(p), '\n');
    while (lines.next()) |l| try out.append(p.arena.allocator(), try std.json.parseFromSliceLeaky(Request, p.arena.allocator(), l, .{ .ignore_unknown_fields = true }));
    return out.items;
}

test "R22: a skill, Stop feedback and a compaction: a resumed session sends the same request and shows and recalls only what was typed" {
    const p = try H.Project.init(
        "{\"text\":\"reply-a\"}\n{\"text\":\"reply-b\"}\n" ++ // /deploy x, and again after its Stop block
            "{\"text\":\"reply-c\"}\n{\"text\":\"reply-d\"}\n" ++ // two
            "{\"text\":\"reply-e\"}\n{\"text\":\"reply-f\"}\n" ++ // three
            "{\"text\":\"S\"}\n" ++ // the summary
            "{\"text\":\"reply-g\"}\n{\"text\":\"reply-h\"}\n" ++ // /deploy y
            "{\"text\":\"reply-i\"}\n{\"text\":\"reply-j\"}\n", // five, after the resume
    );
    defer p.deinit();
    try p.writeFile(".cx/skills/deploy/SKILL.md", "---\nname: deploy\ndescription: Deploys the app\n---\nDEPLOY-BODY: run task deploy.\n");
    try p.writeFile("stop.sh", stop_once);
    try p.env.put("CX_CONFIG_CONTENT",
        \\{"model":"fake/m","compaction":{"auto":false},"hooks":{"Stop":[{"hooks":[{"type":"command","command":"sh stop.sh"}]}]}}
    );
    {
        const t = try ui.open(p, &.{});
        defer t.deinit();
        for ([_][2][]const u8{ .{ "/deploy x\r", "reply-b" }, .{ "two\r", "reply-d" }, .{ "three\r", "reply-f" } }) |m| {
            try t.send(m[0]);
            try t.see(m[1]); // the second reply: the turn went on once after Stop
            try ui.idle(t);
        }
        try t.send("/compact\r");
        try t.see("compacted: ");
        try ui.idle(t);
        try t.send("/deploy y\r");
        try t.see("reply-h");
        try ui.idle(t);
        try ui.quit(t);
    }
    const before = try requestsOf(p);
    try std.testing.expectEqual(@as(usize, 9), before.len);
    const last = before[8];
    try expect(std.mem.startsWith(u8, last.history[0].text, "[Summary of earlier work in this session"));
    try expect(contains(last.last_user, "<hook_output event=\"Stop\">check the tests"));
    const log = try p.sessionLog();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, log, "{\"compaction\":"));
    for ([_][]const u8{ "\"shown\":\"/deploy x\"", "\"shown\":\"/deploy y\"", "\"shown\":\"\"" }) |w| try expect(contains(log, w));
    {
        const t = try ui.open(p, &.{"-c"});
        defer t.deinit();
        // The transcript shows what was typed: neither the skill's body nor the Stop feedback.
        try t.see("> /deploy y");
        try t.see("reply-h");
        for ([_][]const u8{ "DEPLOY-BODY", "check the tests", "hook_output", "<skill" }) |w| try t.count(w, 0);
        // Up, newest first: /deploy y, three, two, then /deploy x, which only the summary's quotes
        // hold. Each as typed (no `//deploy`), and no Stop feedback between them. Any split of the
        // compaction quotes /deploy x: it is the first message, and something was summarised.
        try t.send("\x1b[A\x1b[A\x1b[A\x1b[A!");
        try t.see("> /deploy x!");
        try t.count("//deploy", 0);
        try t.send("\x03"); // clears the recalled line
        try t.gone("> /deploy x!");
        try t.send("five\r");
        try t.see("reply-j");
        try ui.idle(t);
        try ui.quit(t);
    }
    const after = try requestsOf(p);
    try std.testing.expectEqual(@as(usize, 11), after.len);
    const resumed = after[9];
    try std.testing.expectEqualStrings("five", resumed.last_user);
    // The request before the resume, message for message, then the reply to the Stop feedback
    // and the new prompt. The fake logs 200 bytes of each message, so the summary's quotes are
    // checked through Up above, and word for word in Task 2's `quotable` test.
    try std.testing.expectEqual(last.system_len, resumed.system_len);
    try std.testing.expectEqual(last.tools.len, resumed.tools.len);
    for (last.tools, resumed.tools) |x, y| try std.testing.expectEqualStrings(x, y);
    try std.testing.expectEqual(last.messages + 2, resumed.messages);
    for (last.history, resumed.history[0..last.history.len]) |x, y| {
        try std.testing.expectEqualStrings(x.role, y.role);
        try std.testing.expectEqualStrings(x.text, y.text);
    }
    try std.testing.expectEqualStrings("reply-h", resumed.history[last.history.len].text);
}

test "R19, R15: PostToolUse text reaches the model with the result; continue false ends the turn" {
    {
        const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"a.txt\"}}]}\n{\"text\":\"ok\"}\n");
        defer p.deinit();
        try p.writeFile("a.txt", "file text\n");
        try p.writeFile("post.sh", "printf '%s' '{\"hookSpecificOutput\":{\"hookEventName\":\"PostToolUse\",\"additionalContext\":\"checked by post\"}}'\n");
        try p.env.put("CX_CONFIG_CONTENT",
            \\{"model":"fake/m","hooks":{"PostToolUse":[{"matcher":"Read","hooks":[{"type":"command","command":"sh post.sh"}]}]}}
        );
        const r = try p.run(&.{ "ask", "go" }, null);
        try std.testing.expectEqual(@as(u8, 0), r.code);
        try expect(contains(try p.sessionLog(), "<hook_output event=\\\"PostToolUse\\\">checked by post"));
        try std.testing.expectEqual(@as(usize, 2), try requests(p));
    }
    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"a.txt\"}}]}\n{\"text\":\"never\"}\n");
    defer p.deinit();
    try p.writeFile("a.txt", "file text\n");
    try p.writeFile("post.sh", "printf '%s' '{\"continue\":false,\"stopReason\":\"enough for now\"}'\n");
    try p.env.put("CX_CONFIG_CONTENT",
        \\{"model":"fake/m","hooks":{"PostToolUse":[{"hooks":[{"type":"command","command":"sh post.sh"}]}]}}
    );
    const r = try p.run(&.{ "ask", "go" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try expect(contains(r.stderr, "cx: stopped by hook: enough for now"));
    try expect(!contains(r.stdout, "never"));
    try std.testing.expectEqual(@as(usize, 1), try requests(p));
    try expect(contains(try p.sessionLog(), "file text")); // the step's result was stored
}

test "R21: a Stop block sends its reason and the turn goes on, at most 3 times" {
    const p = try H.Project.init("{\"text\":\"r1\"}\n{\"text\":\"r2\"}\n{\"text\":\"r3\"}\n{\"text\":\"r4\"}\n{\"text\":\"r5\"}\n");
    defer p.deinit();
    try p.env.put("CX_CONFIG_CONTENT",
        \\{"model":"fake/m","hooks":{"Stop":[{"hooks":[{"type":"command","command":"echo 'keep going' >&2; exit 2"}]}]}}
    );
    const r = try p.run(&.{ "ask", "go" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try std.testing.expectEqual(@as(usize, 4), try requests(p));
    try expect(contains(r.stdout, "r4") and !contains(r.stdout, "r5"));
    try expect(contains(r.stderr, "the turn continued 3 times after Stop; this block is ignored"));
    try expect(contains(try fakeLog(p), "<hook_output event=\\\"Stop\\\">keep going"));
}

test "R16, R22, R24: SessionStart context is in the request, not on the screen; a resumed session sends it again unchanged, and loading runs no hook" {
    const p = try H.Project.init("{\"text\":\"first\"}\n{\"text\":\"second\"}\n");
    defer p.deinit();
    try p.env.put("CX_CONFIG_CONTENT",
        \\{"model":"fake/m","hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"echo project-notes; echo x >> started.txt"}]}]}}
    );
    {
        const t = try ui.open(p, &.{});
        defer t.deinit();
        try t.send("hi\r");
        try t.see("first");
        try t.see("hook added context (");
        try ui.idle(t);
        try t.count("project-notes", 0);
        try ui.quit(t);
    }
    try std.testing.expectEqualStrings("x\n", try p.readFile("started.txt"));
    {
        const t = try ui.open(p, &.{"-c"});
        defer t.deinit();
        try t.see("> hi");
        try t.count("project-notes", 0);
        try ui.quit(t);
    }
    try std.testing.expectEqualStrings("x\n", try p.readFile("started.txt")); // no hook on loading
    const r = try p.run(&.{ "ask", "-c", "next" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try std.testing.expectEqualStrings("x\nx\n", try p.readFile("started.txt"));
    // Both requests have the first message as it was stored, context and all.
    const first_message = "{\"role\":\"user\",\"text\":\"hi\\n\\n<hook_output event=\\\"SessionStart\\\">project-notes";
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, try fakeLog(p), first_message));
}

test "R24: a SessionStart hook that fails is a warning, and the turn runs" {
    const p = try H.Project.init("{\"text\":\"still here\"}\n");
    defer p.deinit();
    try p.env.put("CX_CONFIG_CONTENT",
        \\{"model":"fake/m","hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"exit 1"}]}]}}
    );
    const r = try p.run(&.{ "ask", "hi" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try expect(contains(r.stdout, "still here"));
    try expect(contains(r.stderr, "cx: warning: hook SessionStart (CX_CONFIG_CONTENT): exit code 1\n"));
}

test "R30, R31: /<skill> sends the body with the text, shows what was typed, and /skills lists it" {
    const p = try H.Project.init("{\"text\":\"Deployed.\"}\n");
    defer p.deinit();
    try p.writeFile(".cx/skills/deploy/SKILL.md", "---\nname: deploy\ndescription: Deploys the app\n---\nDEPLOY-BODY: run task deploy.\n");
    const t = try ui.open(p, &.{});
    defer t.deinit();
    try t.send("/dep");
    try t.see("Deploys the app");
    try t.send("\t");
    try t.send("now\r");
    try t.see("> /deploy now");
    try t.see("Deployed.");
    try ui.idle(t);
    try t.count("DEPLOY-BODY", 0);
    try t.send("/skills\r");
    try t.see("deploy (.cx/skills): Deploys the app");
    try ui.quit(t);
    const log = try fakeLog(p);
    try expect(contains(log, "<skill name=\\\"deploy\\\">"));
    try expect(contains(log, "DEPLOY-BODY: run task deploy."));
    try expect(contains(try p.sessionLog(), "\"/deploy now\""));
}

test "R32: in ask mode a read in a found skill's folder runs without asking; a deny rule and a secret file there still count" {
    // A rule's deny is no "nobody could allow it": exit 0, as for a deny rule anywhere. The
    // secret file asks, and nobody can answer in `cx ask`: exit 2.
    const Case = struct { name: []const u8, file: []const u8, deny: bool, code: u8, runs: bool, skill: bool = true };
    const cases = [_]Case{
        .{ .name = "a skill's file", .file = "guide.md", .deny = false, .code = 0, .runs = true },
        .{ .name = "no SKILL.md: not a skill's folder", .file = "guide.md", .deny = false, .code = 2, .runs = false, .skill = false },
        .{ .name = "a deny rule", .file = "guide.md", .deny = true, .code = 0, .runs = false },
        .{ .name = "a secret file", .file = ".env", .deny = false, .code = 2, .runs = false },
    };
    for (cases) |c| {
        errdefer std.debug.print("case: {s}\n", .{c.name});
        const p = try H.Project.init("");
        defer p.deinit();
        const a = p.arena.allocator();
        // Your own skills folder (`$CX_HOME/skills`) is outside the project: a read there
        // asks in ask mode, and `cx ask` without --yes denies it, unless the skill counts.
        const dir = try std.fs.path.join(a, &.{ p.home, "skills", "notes" });
        const file = try std.fs.path.join(a, &.{ dir, c.file });
        try p.tmp.dir.createDirPath(p.io, "home/skills/notes");
        if (c.skill) try p.tmp.dir.writeFile(p.io, .{ .sub_path = "home/skills/notes/SKILL.md", .data = "---\nname: notes\ndescription: Team notes\n---\nRead guide.md.\n" });
        try p.tmp.dir.writeFile(p.io, .{ .sub_path = try std.fs.path.join(a, &.{ "home/skills/notes", c.file }), .data = "SKILL-FILE-TEXT\n" });
        // The path is known only now: the fake provider's script is written again.
        try p.tmp.dir.writeFile(p.io, .{ .sub_path = "script.jsonl", .data = try std.fmt.allocPrint(a, "{{\"tool_calls\":[{{\"name\":\"read\",\"args\":{{\"path\":\"{s}\"}}}}]}}\n{{\"text\":\"Finished.\"}}\n", .{file}) });
        if (c.deny) try p.env.put("CX_CONFIG_CONTENT", try std.fmt.allocPrint(a, "{{\"model\":\"fake/m\",\"permissions\":[{{\"tool\":\"read\",\"pattern\":\"{s}\",\"action\":\"deny\"}}]}}", .{file}));
        const r = try p.run(&.{ "ask", "go" }, null);
        errdefer std.debug.print("stderr: {s}\n", .{r.stderr});
        try std.testing.expectEqual(c.code, r.code);
        try std.testing.expectEqual(c.runs, contains(try p.sessionLog(), "SKILL-FILE-TEXT"));
        if (c.deny) try expect(contains(r.stderr, "denied by a rule in the user's config"));
    }
}

test "R33: the documentation names every hook event, the tool names, the skill folders and the commands" {
    // `zig build e2e` runs these tests in the repository's root (`run_e2e.setCwd` in build.zig),
    // so the paths do not depend on where `zig build` was started.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Doc = struct { path: []const u8, words: []const []const u8 };
    const docs = [_]Doc{
        .{
            .path = "docs/hooks.md",
            .words = &.{
                // Every `config.HookEvent` (Task 3), in backticks.
                "`SessionStart`",     "`UserPromptSubmit`", "`PreToolUse`",       "`PostToolUse`",      "`PreCompact`",      "`Stop`",          "`Notification`", "`SubagentStop`",
                "Bash",               "Read",               "Write",              "Edit",               "Glob",              "Grep",            "WebFetch",       "WebSearch",
                "TodoWrite",          "Skill",              "file_path",          "run_in_background",  "trusted.json",      "--trust-project", "/hooks",         "CX_PROJECT_DIR",
                "CLAUDE_PROJECT_DIR", "AI_AGENT=cx",        "hookSpecificOutput", "permissionDecision", "additionalContext", "systemMessage",   "stopReason",
            },
        },
        .{
            .path = "docs/skills.md",
            .words = &.{
                // `skills.discover.folderName` of every `skills.Origin` (Task 7), in backticks.
                "`~/.cx/skills`", "`.cx/skills`",  "`.claude/skills`", "`.agents/skills`",
                "SKILL.md",       "`name`",        "`description`",    "/skills",
                "/<name>",        "skill folder:",
            },
        },
        .{ .path = "docs/ui.md", .words = &.{ "`/hooks`", "`/skills`", "`/<skill> [text]`", "hooks.md)", "skills.md)" } },
        .{ .path = "README.md", .words = &.{ "docs/hooks.md", "docs/skills.md", "--trust-project" } },
    };
    for (docs) |d| {
        const text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, d.path, a, .limited(1 << 20));
        for (d.words) |w| if (!contains(text, w)) {
            std.debug.print("{s} does not name {s}\n", .{ d.path, w });
            return error.NotDocumented;
        };
    }
}

/// C1 R9: the session folders of every project under `home/sessions`.
fn sessionFolders(p: *H.Project) !usize {
    var sessions = p.tmp.dir.openDir(p.io, "home/sessions", .{ .iterate = true }) catch |e| switch (e) {
        error.FileNotFound => return 0,
        else => return e,
    };
    defer sessions.close(p.io);
    var n: usize = 0;
    var it = sessions.iterate();
    while (try it.next(p.io)) |e| {
        if (e.kind != .directory) continue;
        var proj = try sessions.openDir(p.io, e.name, .{ .iterate = true });
        defer proj.close(p.io);
        var it2 = proj.iterate();
        while (try it2.next(p.io)) |e2| n += @intFromBool(e2.kind == .directory);
    }
    return n;
}

test "C1 R9: a blocked first message leaves no session folder; the next message makes one that cx -c finds" {
    const p = try H.Project.init("{\"text\":\"Made it.\"}\n{\"text\":\"Again.\"}\n");
    defer p.deinit();
    // Blocks while `once` is missing in the project, and makes it.
    try p.env.put("CX_CONFIG_CONTENT",
        \\{"model":"fake/m","hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"test -e once || { touch once; echo 'not yet' >&2; exit 2; }"}]}]}}
    );
    const t = try ui.open(p, &.{});
    defer t.deinit();
    try t.send("hello\r");
    try t.see("blocked by hook: not yet");
    try ui.idle(t);
    try std.testing.expectEqual(@as(usize, 0), try sessionFolders(p));
    try ui.settle();
    try t.send("second\r");
    try t.see("Made it.");
    try ui.idle(t);
    try std.testing.expectEqual(@as(usize, 1), try sessionFolders(p));
    try ui.quit(t);
    const r = try p.run(&.{ "ask", "-c", "more" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try expect(contains(r.stdout, "Again."));
    try std.testing.expectEqual(@as(usize, 1), try sessionFolders(p));
}
