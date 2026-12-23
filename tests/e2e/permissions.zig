//! Modes, rules and remembered approvals, through `cx ask` and the interactive UI.
const std = @import("std");
const H = @import("harness.zig");
const ui = @import("ui.zig");
const term = @import("term.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const done = "{\"text\":\"Finished.\"}\n";

inline fn call(comptime name: []const u8, comptime args: []const u8) []const u8 {
    return "{\"tool_calls\":[{\"name\":\"" ++ name ++ "\",\"args\":" ++ args ++ "}]}\n";
}

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

test "R1, R3, R23: what runs in cx ask" {
    const ls = call("shell", "{\"command\":\"ls\"}");
    const edit = call("write", "{\"path\":\"new\",\"content\":\"x\"}");
    const hosts = call("read", "{\"path\":\"/etc/hosts\"}");
    const rm = call("shell", "{\"command\":\"rm -rf x\"}");
    const push = call("shell", "{\"command\":\"echo $(git push\"}");
    const deny_push = "{\"permissions\":[{\"tool\":\"shell\",\"pattern\":\"git push *\",\"action\":\"deny\"}]}";
    const Case = struct { script: []const u8, args: []const []const u8 = &.{}, code: u8, config: []const u8 = "{}", project: []const u8 = "{}" };
    for ([_]Case{
        .{ .script = ls, .code = 2 },
        .{ .script = ls, .args = &.{ "--mode", "auto" }, .code = 0 },
        .{ .script = ls, .config = "{\"permission_mode\":\"auto\"}", .code = 0 },
        .{ .script = ls, .config = "{\"permission_mode\":\"auto\"}", .args = &.{ "--mode", "ask" }, .code = 2 },
        .{ .script = ls, .project = "{\"permission_mode\":\"auto\",\"permissions\":[{\"tool\":\"shell\",\"action\":\"allow\"}]}", .code = 2 },
        .{ .script = edit, .args = &.{ "--mode", "accept-edits" }, .code = 0 },
        .{ .script = edit, .code = 2 },
        .{ .script = hosts, .code = 2 },
        .{ .script = hosts, .args = &.{"--yes"}, .code = 0 },
        .{ .script = rm, .args = &.{"--yes"}, .code = 2 },
        .{ .script = call("shell", "{\"command\":\"cat .env*\"}"), .args = &.{"--yes"}, .code = 2 },
        .{ .script = rm, .args = &.{ "--mode", "full-access" }, .code = 0 },
        .{ .script = push, .project = deny_push, .args = &.{"--yes"}, .code = 2 },
        .{ .script = push, .project = deny_push, .args = &.{ "--yes", "--mode", "full-access" }, .code = 2 },
    }, 0..) |c, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const script = try std.mem.concat(std.testing.allocator, u8, &.{ c.script, done });
        defer std.testing.allocator.free(script);
        const p = try H.Project.init(script);
        defer p.deinit();
        try p.tmp.dir.writeFile(p.io, .{ .sub_path = "home/config.jsonc", .data = c.config });
        try p.writeFile("cx.jsonc", c.project);
        try p.writeFile("x", "");
        const args = try std.mem.concat(p.arena.allocator(), []const u8, &.{ &.{"ask"}, c.args, &.{"go"} });
        const r = try p.run(args, null);
        try expectEqual(c.code, r.code);
        if (c.script.ptr == rm.ptr) try expectEqual(c.code == 2, try p.fileExists("x"));
        if (c.script.ptr == edit.ptr) try expectEqual(c.code == 0, try p.fileExists("new"));
    }
}

test "R3: an unknown mode" {
    const p = try H.Project.init(done);
    defer p.deinit();
    const usage = try p.run(&.{ "ask", "--mode", "nope", "x" }, null);
    try expectEqual(@as(u8, 1), usage.code);
    try expect(contains(usage.stderr, "usage: cx ask"));
    try p.tmp.dir.writeFile(p.io, .{ .sub_path = "home/config.jsonc", .data = "{\"permission_mode\":\"nope\"}" });
    const config = try p.run(&.{ "ask", "x" }, null);
    try expectEqual(@as(u8, 1), config.code);
    try expect(contains(config.stderr, "home/config.jsonc"));
}

test "R4, R5: the mode changes in a running turn, and /clear keeps it" {
    const p = try H.Project.init(call("write", "{\"path\":\"a\",\"content\":\"x\"}") ++ call("write", "{\"path\":\"b\",\"content\":\"x\"}") ++ done);
    defer p.deinit();
    const t = try ui.open(p, &.{});
    defer t.deinit();
    try t.send("go\r");
    try t.see("Allow write?");
    try t.send("\x1b[Z"); // not while it asks
    try ui.quiet();
    try t.send("a");
    try t.see("all edits in this project");
    try ui.quiet();
    try t.send("y");
    try t.see("Finished.");
    try ui.settle(); // Enter does nothing right after an answer
    try expect(try p.fileExists("a") and try p.fileExists("b"));
    for ([_][]const u8{ "accept-edits", "auto", "ask", "accept-edits" }) |mode| {
        try t.send("\x1b[Z");
        try t.see(try std.fmt.allocPrint(p.arena.allocator(), "fake/m · build · {s} · ", .{mode}));
    }
    try t.send("/clear\r");
    try t.see("new session");
    try t.see("fake/m · build · accept-edits · ");
    try ui.quit(t);
}

test "R14, R18, R20: a project's approval is stored after its own y, holds for later sessions, and can be removed" {
    const touch = call("shell", "{\"command\":\"touch made\"}");
    const p = try H.Project.init(touch ++ done ++ touch ++ done ++ touch ++ done ++ touch ++ done);
    defer p.deinit();
    const a = p.arena.allocator();
    const store = try std.fs.path.join(a, &.{ p.home, "permissions.json" });
    {
        const t = try ui.open(p, &.{});
        defer t.deinit();
        try t.send("go\r");
        try t.see("y once · a this session · p this project · n no");
        try ui.quiet();
        try t.send("p");
        try t.see("Allow from now on in this project?");
        try t.see("touch …");
        try ui.quiet();
        try t.send("n");
        try t.see("Allow shell?");
        try ui.quiet();
        try t.send("n");
        try t.see("Finished.");
        try expect(!try p.fileExists("made"));
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(p.io, store, .{}));
        try ui.idle(t);
        try ui.quiet();
        try t.send("again\r");
        try t.see("Allow shell?");
        try ui.quiet();
        try t.send("p");
        try t.see("y remember and run · n back");
        try ui.quiet();
        try t.send("y");
        try t.see("✓ shell  touch made");
        try ui.idle(t);
        try ui.quit(t);
    }
    // Another process and session.
    const next = try p.run(&.{ "ask", "x" }, null);
    try expectEqual(@as(u8, 0), next.code);
    const t = try ui.open(p, &.{});
    defer t.deinit();
    try t.send("/permissions\r");
    try t.see("❯ keep all");
    try t.send("\x1b[B");
    try t.see("❯ this project · touch …");
    try t.send("\r");
    try t.see("removed: touch … (this project)");
    try t.send("go\r");
    try t.see("Allow shell?");
    try t.send("\x1b");
    try t.gone("Allow shell?");
    try ui.quit(t);
}

test "R2, R16: all edits of the session, but not those that change what git does" {
    const p = try H.Project.init(call("write", "{\"path\":\"one.txt\",\"content\":\"1\\n\"}") ++
        call("write", "{\"path\":\"sub/two.txt\",\"content\":\"2\\n\"}") ++
        call("write", "{\"path\":\".git/info/attributes\",\"content\":\"3\\n\"}") ++ done);
    defer p.deinit();
    const t = try ui.open(p, &.{});
    defer t.deinit();
    try t.send("go\r");
    try t.see("y once · a this session · n no"); // `p` is not offered for an edit
    try ui.quiet();
    try t.send("a");
    try t.see("Allow from now on in this session?");
    try t.see("all edits in this project");
    try ui.quiet();
    try t.send("y");
    // The second file needs no answer, the third does.
    try t.see("attributes");
    try t.see("y once · n no");
    try expect(try p.fileExists("one.txt") and try p.fileExists("sub/two.txt"));
    try ui.quiet();
    try t.send("n");
    try t.see("Finished.");
    try expect(!try p.fileExists(".git/info/attributes"));
    try ui.quit(t);
}

test "R18: two processes that store at once keep both approvals" {
    const p = try H.Project.init("");
    defer p.deinit();
    const a = p.arena.allocator();
    var terms: [2]*term.Term = undefined;
    for (&terms, [_][]const u8{ "one", "two" }) |*t, name| {
        const script = try std.fmt.allocPrint(a, "{{\"tool_calls\":[{{\"name\":\"shell\",\"args\":{{\"command\":\"mkfifo {s}\"}}}}]}}\n{s}", .{ name, done });
        const file = try std.fmt.allocPrint(a, "script-{s}.jsonl", .{name});
        try p.tmp.dir.writeFile(p.io, .{ .sub_path = file, .data = script });
        try p.env.put("CX_FAKE_SCRIPT", try std.fs.path.join(a, &.{ p.base, file }));
        try p.env.put("CX_FAKE_STATE", try std.fmt.allocPrint(a, "{s}/state-{s}", .{ p.base, name }));
        t.* = try ui.open(p, &.{});
        try t.*.send("go\r");
        try t.*.see("Allow shell?");
    }
    defer for (terms) |t| t.deinit();
    try ui.quiet();
    for (terms) |t| try t.send("p");
    for (terms) |t| try t.see("y remember and run");
    try ui.quiet();
    for (terms) |t| try t.send("y");
    for (terms) |t| try t.see("Finished.");
    const bytes = try p.tmp.dir.readFileAlloc(p.io, "home/permissions.json", a, .limited(1 << 20));
    try expect(contains(bytes, "\"one\"") and contains(bytes, "\"two\""));
    for (terms) |t| try ui.quit(t);
}

test "R14: keys that are fast, held down or pasted remember nothing and run nothing" {
    // A run in which the two pieces of a paste came too far apart shows nothing.
    for (0..20) |_| if (try keysThatAnswerNothing()) return;
    return error.MachineTooSlow;
}

/// False when this process was held up between the two pieces: then cx may take the first one for
/// an answer, and rightly so.
fn keysThatAnswerNothing() !bool {
    const p = try H.Project.init(call("shell", "{\"command\":\"touch made\"}") ++ done);
    defer p.deinit();
    const store = try std.fs.path.join(p.arena.allocator(), &.{ p.home, "permissions.json" });
    const t = try ui.open(p, &.{});
    defer t.deinit();
    try t.send("go\r");
    for ([_][]const u8{ "Allow shell?", "Allow from now on in this project?" }) |question| {
        try t.see(question);
        // In one piece, and as a paste. The notice says that they were read.
        try ui.quiet();
        try t.send("pay");
        try t.see("y went to the draft");
        try ui.quiet();
        try t.send("\x1b[200~y\x1b[201~");
        try t.see("the paste went to your draft");
        // A paste without marks that comes in pieces.
        try ui.quiet();
        // cx waits 50 ms after it has read the `y`, which is not before `sent_at`. The rest is for
        // the system to pass the second piece on.
        const sent_at = term.nowMs();
        try t.send("y");
        try t.send("es");
        if (term.nowMs() - sent_at >= 40) return false;
        // Only then has cx read it: the question was on the screen all the time.
        try t.see("y went to the draft");
        try t.see(question);
        // Held down: a pause, then 30 times a second. In the question it opens the second step.
        try ui.quiet();
        try t.send("p");
        try t.see("Allow from now on in this project?");
        // So that the notice below is the one about the last `y`.
        try t.gone("y went to the draft");
        try std.testing.io.sleep(.fromMilliseconds(400), .awake);
        for (0..40) |_| {
            try t.send("p");
            try std.testing.io.sleep(.fromMilliseconds(30), .awake);
        }
        try t.send("y");
        // cx has read the last key: the pause before the next one starts no sooner than here.
        try t.see("y went to the draft");
        try t.see("y remember and run · n back");
        try expect(!try p.fileExists("made"));
        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(p.io, store, .{}));
    }
    try ui.quiet();
    try t.send("y");
    try t.see("Finished.");
    try expect(try p.fileExists("made"));
    try std.Io.Dir.cwd().access(p.io, store, .{});
    try ui.idle(t);
    try t.see("> payyyes");
    try t.send("\x03");
    try t.gone("> payy");
    try ui.quit(t);
    return true;
}

test "R10: the UI tells that the project's AGENTS.md leads to a secret file" {
    const p = try H.Project.init(done);
    defer p.deinit();
    try p.writeFile(".env", "KEY=SECRET-VALUE");
    try std.Io.Dir.cwd().symLink(p.io, ".env", try std.fs.path.join(p.arena.allocator(), &.{ p.repo, "AGENTS.md" }), .{});
    const t = try ui.open(p, &.{});
    defer t.deinit();
    try t.send("go\r");
    try t.see("instruction file AGENTS.md: it");
    try t.see("Finished.");
    try ui.quit(t);
}

/// C1 R7: prints `opened` when `/dev/tty` opens, else `no-tty`. The quotes keep both words out
/// of the command's own text on the card. A failed redirection ends only the subshell, so it
/// prints one word in dash too (`exec 3</dev/tty` would end dash).
const tty_probe = "( : </dev/tty ) 2>/dev/null && echo op''ened || echo no''-tty";

/// A user hook that runs the probe into `hook-tty.txt` before each message.
const hook_probe =
    \\{"model":"fake/m","hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"( : </dev/tty ) 2>/dev/null && echo opened > hook-tty.txt || echo no-tty > hook-tty.txt"}]}]}}
;

/// Until the log of background job 1 holds `want`.
fn waitJobLog(p: *H.Project, want: []const u8) !void {
    const path = try std.fs.path.join(p.arena.allocator(), &.{ try p.sessionDir(), "blobs", "job-1.log" });
    const end = term.nowMs() + term.wait_ms;
    var text: []const u8 = "";
    while (term.nowMs() < end) {
        if (std.Io.Dir.cwd().readFileAlloc(p.io, path, p.arena.allocator(), .limited(1 << 16))) |got| {
            text = got;
            if (contains(text, want)) return;
        } else |_| {}
        try p.io.sleep(.fromMilliseconds(50), .awake);
    }
    std.debug.print("job log lacks {s}: {s}\n", .{ want, text });
    return error.Timeout;
}

test "C1 R7: the shell tool and background jobs have no terminal; a hook still has cx's" {
    const p = try H.Project.init(call("shell", "{\"command\":\"" ++ tty_probe ++ "\"}") ++ done ++
        call("shell", "{\"command\":\"" ++ tty_probe ++ "\",\"background\":true}") ++ "{\"text\":\"Started.\"}\n");
    defer p.deinit();
    try p.env.put("CX_CONFIG_CONTENT", hook_probe);
    const t = try term.Term.startControlling(p, &.{});
    defer t.deinit();
    try t.see("fake/m · build · ask");
    try t.send("go\r");
    try t.see("Allow shell?");
    try ui.quiet();
    try t.send("y");
    try t.see("Finished.");
    try t.see("no-tty");
    try t.count("opened", 0);
    // The hook ran before the turn, in cx's session: the terminal opens for it.
    try std.testing.expectEqualStrings("opened\n", try p.readFile("hook-tty.txt"));
    try ui.idle(t);
    try ui.settle();
    try t.send("again\r");
    try t.see("Allow shell?");
    try ui.quiet();
    try t.send("y");
    try t.see("Started.");
    try waitJobLog(p, "no-tty");
    // `ui.quit` without its look at the terminal's settings: the terminal is revoked when cx,
    // its session's leader, ends (macOS), so they cannot be read after.
    try ui.idle(t);
    try t.send("\x04");
    try expectEqual(@as(u8, 0), try t.exit());
    try expect(t.vt.cursor_shown and !t.vt.paste_mode and !t.vt.in_update);
}

test "C1 R7: the docs say the model's commands have no terminal, and what to do instead" {
    const text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "docs/permissions.md", std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(text);
    for ([_][]const u8{ "## Commands have no terminal", "`shell` tool", "background jobs", "/dev/tty", "`sudo`", "`ssh-agent`", "`sudo -A`", "credential helper", "Hooks and workflow checks" }) |w| {
        errdefer std.debug.print("docs/permissions.md lacks {s}\n", .{w});
        try expect(contains(text, w));
    }
}
