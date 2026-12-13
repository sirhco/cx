//! The interactive UI on a pseudo-terminal, against the fake provider.
const std = @import("std");
const H = @import("harness.zig");
const term = @import("term.zig");
const Term = term.Term;

const io = std.testing.io;
const gpa = std.testing.allocator;
const expect = std.testing.expect;

/// Shown once cx has loaded.
const ready = "fake/m · ask";

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

/// Starts cx and waits until it can run turns.
fn open(p: *H.Project, args: []const []const u8) !*Term {
    const t = try Term.start(p, args);
    errdefer t.deinit();
    try t.see(ready);
    return t;
}

/// Until no turn runs: every turn shows what it does, or asks.
fn idle(t: *Term) !void {
    try t.gone("• ");
}

/// Ctrl-D, and the terminal is as it was.
fn quit(t: *Term) !void {
    try idle(t);
    try t.send("\x04");
    try std.testing.expectEqual(@as(u8, 0), try t.exit());
    try restored(t);
}

fn restored(t: *Term) !void {
    try expect(t.vt.cursor_shown and !t.vt.paste_mode and !t.vt.in_update);
    const s = try t.pty.settings();
    try expect(s.lflag.ECHO and s.lflag.ICANON and s.lflag.ISIG and s.oflag.OPOST);
}

test "R1: what cx does without a usable terminal" {
    const p = try H.Project.init("");
    defer p.deinit();
    const piped = try p.run(&.{}, "");
    try std.testing.expectEqual(@as(u8, 0), piped.code);
    try expect(contains(piped.stdout, "Usage:"));
    for ([_][]const []const u8{ &.{"-c"}, &.{ "-r", "x" }, &.{ "--model", "fake/m" } }) |args| {
        const r = try p.run(args, "");
        try std.testing.expectEqual(@as(u8, 1), r.code);
        try std.testing.expectEqualStrings("cx: the interactive UI needs a terminal; use cx ask\n", r.stderr);
    }
    try p.env.put("TERM", "dumb");
    const t = try Term.start(p, &.{});
    defer t.deinit();
    try std.testing.expectEqual(@as(u8, 0), try t.exit());
    const all = try t.all();
    defer gpa.free(all);
    try expect(contains(all, "Usage:"));
}

test "R2, R12, R22: a turn, its cost and context, quitting, and going on with the session" {
    const p = try H.Project.init("{\"text\":\"Hello **you**.\",\"usage\":{\"input_tokens\":12000,\"output_tokens\":800}}\n{\"text\":\"Again.\"}\n{\"text\":\"Third.\"}\n");
    defer p.deinit();
    {
        const t = try open(p, &.{});
        defer t.deinit();
        try quit(t);
    }
    try std.testing.expectError(error.FileNotFound, p.sessionDir());
    {
        const t = try open(p, &.{});
        defer t.deinit();
        try t.see("context –");
        try t.send("first\r");
        try t.see("Hello you.");
        try t.see("context 10% · 12.8k tokens");
        try idle(t); // or Ctrl-C would stop the turn
        try t.send("xyz\x03");
        try t.gone("xyz");
        try t.send("\x03");
        try t.see("press Ctrl-C again to quit");
        try t.send("\x03");
        try std.testing.expectEqual(@as(u8, 0), try t.exit());
        try restored(t);
        try t.see("session: ");
        try t.gone("· ask ·");
    }
    const id = std.fs.path.basename(try p.sessionDir());
    for ([_][]const []const u8{ &.{"-c"}, &.{ "-r", id, "--model", "fake/other" } }, [_][]const u8{ "fake/m", "fake/other" }) |args, model| {
        const t = try Term.start(p, args);
        defer t.deinit();
        try t.see(model);
        try t.send("more\r");
        try t.see(if (model.len == 6) "Again." else "Third.");
        try quit(t);
    }
    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, try p.fakeLog(), "\n"), '\n');
    _ = lines.next();
    const second = lines.next().?;
    try expect(contains(second, "first") and contains(second, "Hello **you**."));
    try expect(contains(lines.next().?, "\"model\":\"other\""));
}

test "R3, R10: typing and sending while the config is still being read" {
    const p = try H.Project.init("{\"text\":\"Done.\"}\n");
    defer p.deinit();
    const fifo = try std.fs.path.join(p.arena.allocator(), &.{ p.home, "config.jsonc" });
    try std.testing.expectEqual(@as(u8, 0), (try p.runRaw(&.{ "mkfifo", fifo })).code);
    const t = try Term.start(p, &.{});
    defer t.deinit();
    try t.see("loading…");
    try t.send("early\r");
    try t.see("queued: early");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = fifo, .data = "{}", .flags = .{ .truncate = false } });
    try t.see("Done.");
    try idle(t);
    try t.count("> early", 1);
    try quit(t);
}

test "R3: quitting while loading hangs" {
    const p = try H.Project.init("");
    defer p.deinit();
    const fifo = try std.fs.path.join(p.arena.allocator(), &.{ p.home, "config.jsonc" });
    try std.testing.expectEqual(@as(u8, 0), (try p.runRaw(&.{ "mkfifo", fifo })).code);
    const t = try Term.start(p, &.{});
    defer t.deinit();
    try t.see("loading…");
    try quit(t);
}

test "R4, R29: the terminal is put back after errors, signals and a panic" {
    const p = try H.Project.init("{\"sleep_ms\":20000,\"text\":\"late\"}\n");
    defer p.deinit();
    {
        const t = try Term.start(p, &.{"-c"});
        defer t.deinit();
        try std.testing.expectEqual(@as(u8, 1), try t.exit());
        try restored(t);
        try t.see("cx: no session to continue in this project");
    }
    for ([_]std.posix.SIG{ .TERM, .HUP, .INT }) |sig| {
        const t = try open(p, &.{});
        defer t.deinit();
        try t.signal(sig);
        try std.testing.expectEqual(@as(u8, 1), try t.exit());
        try restored(t);
    }
    {
        const t = try open(p, &.{});
        defer t.deinit();
        try t.send("go\r");
        try t.see("waiting for the model");
        try t.signal(.TERM);
        try std.testing.expectEqual(@as(u8, 1), try t.exit());
        try restored(t);
        try expect(contains(try p.sessionLog(), cancelled_turn));
        try t.count("> go", 1);
        try t.count("cancelled", 1);
    }
    try p.env.put("CX_CONFIG_CONTENT", "{\"max_steps\":\"many\"}");
    {
        const t = try Term.start(p, &.{});
        defer t.deinit();
        try std.testing.expectEqual(@as(u8, 1), try t.exit());
        try restored(t);
        try t.see("max_steps");
    }
    // The project's config is not trusted: its text may steer no terminal.
    try p.env.put("CX_CONFIG_CONTENT", "{\"model\":\"fake/m\"}");
    try p.writeFile("cx.jsonc", "{\"provider\":{\"a\u{9b}31mRED\u{202e}b\":{\"location\":\"no/pe\"}}}");
    {
        const t = try Term.start(p, &.{});
        defer t.deinit();
        try std.testing.expectEqual(@as(u8, 1), try t.exit());
        try restored(t);
        try t.see("aREDb");
        for ([_][]const u8{ "\u{9b}", "\u{202e}" }) |bad| try expect(!contains(t.vt.raw.items, bad));
    }
    try p.writeFile("cx.jsonc", "{}");
    try p.env.put("CX_TEST_PANIC", "1");
    const t = try Term.start(p, &.{});
    defer t.deinit();
    t.strict = false;
    try std.testing.expectError(error.KilledBySignal, t.exit());
    try restored(t);
    // Below what cx painted, and readable: the hook ran before the message.
    const raw = t.vt.raw.items;
    const hook = std.mem.lastIndexOf(u8, raw, "\x1b[?2004l").?;
    try expect(std.mem.indexOf(u8, raw, "panic: test").? > hook);
}

test "the test driver waits for its child once, also when the output is not as expected" {
    const p = try H.Project.init("");
    defer p.deinit();
    try p.env.put("CX_TEST_PANIC", "1");
    const t = try Term.start(p, &.{});
    defer t.deinit();
    try std.testing.expectError(error.UnexpectedSequence, t.exit()); // of Zig's panic trace
    try std.testing.expectEqual(null, t.child.id);
}

test "R7: every resize paints the region, also one that ends at the same size" {
    const p = try H.Project.init("");
    defer p.deinit();
    const t = try open(p, &.{});
    defer t.deinit();
    for (0..3) |_| {
        const before = t.painted();
        try t.signal(.WINCH);
        try t.repaint(before);
    }
    try t.count(ready, 1);
    try quit(t);
}

const stalled_paste = "the paste has not ended · press Ctrl-C to end it";

test "R25: Ctrl-C gets out of a paste that never ends" {
    const p = try H.Project.init("{\"text\":\"Got it.\"}\n");
    defer p.deinit();
    const t = try open(p, &.{});
    defer t.deinit();
    try t.send("\x1b[200~half a paste");
    try t.see(stalled_paste);
    // Meanwhile the rest goes on.
    const before = t.painted();
    try t.signal(.WINCH);
    try t.repaint(before);
    try t.gone("half");
    try t.send(" that goes on");
    try t.gone(stalled_paste);
    try t.see(stalled_paste);
    try t.send("\x03");
    try t.see("> half a paste that goes on");
    try t.gone(stalled_paste);
    try t.send(", more\r");
    try t.see("Got it.");
    try t.see("> half a paste that goes on, more");
    try quit(t);
}

test "until there are prompts, a call is denied, a question gets an empty answer, and the turn goes on" {
    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"touch made\"}},{\"name\":\"question\",\"args\":{\"question\":\"Which?\"}}]}\n{\"text\":\"After both.\"}\n");
    defer p.deinit();
    const t = try open(p, &.{});
    defer t.deinit();
    try t.send("go\r");
    try t.see("After both.");
    try t.see("permission denied by user");
    try t.see("✓ question  Which?");
    try expect(!try p.fileExists("made"));
    try quit(t);
}

/// 60 numbered paragraphs.
const long_reply = blk: {
    @setEvalBranchQuota(10_000);
    var s: []const u8 = "{\"text\":\"";
    for (0..60) |i| s = s ++ std.fmt.comptimePrint("line {d:0>2} of the long reply\\n\\n", .{i});
    break :blk s ++ "\"}\n";
};

test "R5, R7, R9: long replies are in the scrollback once, also after resizes" {
    const p = try H.Project.init(long_reply ++ "{\"text\":\"Second.\"}\n");
    defer p.deinit();
    try p.env.put("NO_COLOR", "1");
    const t = try Term.startSized(p, &.{}, 100, 24);
    defer t.deinit();
    try t.see(ready);
    try t.send("go\r");
    try t.see("line 59");
    try idle(t);
    for ([_]u16{ 40, 120 }) |cols| {
        try t.resize(cols, 24);
        try t.send("x");
        try t.see("> x");
        try t.send("\x7f");
        try t.gone("> x");
        try t.count("· ask ·", 1);
    }
    try t.resize(15, 24);
    try t.see("too small");
    try t.resize(100, 24);
    try t.see(ready);
    try t.count("· ask ·", 1);
    const all = try t.all();
    defer gpa.free(all);
    var at: usize = 0;
    for (0..60) |i| {
        var buf: [40]u8 = undefined;
        const line = try std.fmt.bufPrint(&buf, "line {d:0>2} of the long reply", .{i});
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, all, line));
        at = std.mem.indexOfPos(u8, all, at, line) orelse return error.OutOfOrder;
    }
    try t.send("again\r");
    try t.see("Second.");
    for ([_][]const u8{ "\x1b[?1049h", "\x1b[?47h", "r\x1b", "\x1b[38", "\x1b[48" }) |never| try expect(!contains(t.vt.raw.items, never));
    // SGR with a colour: `ESC [ 0 ; … 3x m`.
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, t.vt.raw.items, i, "\x1b[0;")) |sgr| {
        const end = std.mem.indexOfScalarPos(u8, t.vt.raw.items, sgr, 'm').?;
        var params = std.mem.splitScalar(u8, t.vt.raw.items[sgr + 2 .. end], ';');
        while (params.next()) |n| try expect(try std.fmt.parseInt(u8, n, 10) < 30);
        i = end;
    }
    try quit(t);
}

const cancelled_turn = "{\"turn_end\":{\"status\":\"cancelled\"}}";

test "R10, R11: a queued message, and Esc or Ctrl-C while the model does not answer" {
    for ([_][]const u8{ "\x1b", "\x03" }) |stop| {
        const p = try H.Project.init("{\"wait_for\":\"release\",\"text\":\"One.\"}\n{\"sleep_ms\":60000,\"text\":\"never\"}\n{\"text\":\"Three.\"}\n");
        defer p.deinit();
        const t = try open(p, &.{});
        defer t.deinit();
        try t.send("first\r");
        try t.see("waiting for the model");
        try t.send("second\r");
        try t.see("queued: second");
        try p.writeFile("release", "");
        try t.see("One.");
        try t.gone("queued: second");
        try t.see("waiting for the model");
        try t.send("third\r");
        try t.see("queued: third");
        try expect(!contains(try p.sessionLog(), cancelled_turn));
        const pressed = term.nowMs();
        try t.send(stop);
        try p.waitForSessionLogContaining(cancelled_turn, term.wait_ms);
        // R11 says 500 ms. As for R15, 1 s leaves room for a busy machine.
        try expect(term.nowMs() - pressed < 1000);
        try t.see("cancelled");
        try t.see("> third");
        try t.send("\r");
        try t.see("Three.");
        try idle(t);
        try expect(contains(try p.fakeLog(), "\"last_user\":\"third\""));
        try quit(t);
    }
}

test "a named pipe in the project is refused and holds up no turn" {
    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"ff\"}},{\"name\":\"grep\",\"args\":{\"pattern\":\"x\",\"path\":\"ff\"}},{\"name\":\"grep\",\"args\":{\"pattern\":\"needle\"}},{\"name\":\"edit\",\"args\":{\"path\":\"ff\",\"old_string\":\"a\",\"new_string\":\"b\"}}]}\n{\"text\":\"After all.\"}\n");
    defer p.deinit();
    try p.writeFile("a.txt", "needle\n");
    try std.testing.expectEqual(@as(u8, 0), (try p.runRaw(&.{ "mkfifo", try std.fs.path.join(p.arena.allocator(), &.{ p.repo, "ff" }) })).code);
    const t = try open(p, &.{});
    defer t.deinit();
    try t.send("go\r");
    try t.see("After all.");
    const log = try p.sessionLog();
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, log, "ff is not a regular file"));
    try expect(contains(log, "a.txt:1:needle"));
    try quit(t);
}

const stuck_notice = "still stopping · press Ctrl-C to quit";

test "R4, R11, R16: a tool that never ends keeps nobody in cx, and the session goes on" {
    for ([_]enum { key, signal }{ .key, .signal }) |way| {
        const p = try H.Project.init("{\"text\":\"Looking.\",\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"a.txt\"}}]}\n{\"text\":\"Going on.\"}\n");
        defer p.deinit();
        try p.env.put("CX_TEST_HANG", "read");
        {
            const t = try open(p, &.{});
            defer t.deinit();
            try t.send("go\r");
            try t.see("• read  a.txt");
            const began = term.nowMs();
            switch (way) {
                .key => {
                    try t.send("\x03\x03"); // twice only stops the turn
                    try t.see(stuck_notice);
                    try expect(term.nowMs() - began >= 1500);
                    try t.send("\x03");
                },
                .signal => try t.signal(.TERM),
            }
            try std.testing.expectEqual(@as(u8, if (way == .key) 0 else 1), try t.exit());
            try expect(term.nowMs() - began < 5000);
            try restored(t);
            try t.see("session: ");
            try t.see("Looking.");
            try t.count("cancelled", 1);
            try t.count("· ask ·", 0);
        }
        try expect(!contains(try p.sessionLog(), "interrupted"));
        _ = p.env.swapRemove("CX_TEST_HANG");
        const t = try Term.start(p, &.{"-c"});
        defer t.deinit();
        try t.see("> go");
        try t.send("more\r");
        try t.see("Going on.");
        try expect(try p.sessionLogHasLine(&.{ "\"role\":\"tool\"", "\"status\":\"interrupted\"" }));
        try quit(t);
    }
}

test "R8, R21: a reply that starts over, a failed turn, and escape sequences in replies" {
    const p = try H.Project.init("{\"text\":\"Half done.\\n\\nMore \",\"fail\":{\"status\":503,\"retry_after_ms\":10}}\n" ++
        "{\"text\":\"Whole \\u001b]52;c;AAAA\\u0007\\u001b[2Jreply.\"}\n{\"fail\":{\"status\":400}}\n");
    defer p.deinit();
    const t = try open(p, &.{});
    defer t.deinit();
    try t.send("go\r");
    try t.see("Whole reply.");
    try t.see("Half done.");
    try t.see("the reply starts over");
    try expect(!contains(t.vt.raw.items, "\x1b]52") and !contains(t.vt.raw.items, "\x1b[2J"));
    try idle(t);
    try t.send("bad\r");
    try t.see("error: ");
    try quit(t);
}

test "R28: going on with a session shows its last exchange" {
    const p = try H.Project.init("{\"text\":\"Old reply.\"}\n{\"text\":\"Newest reply.\"}\n{\"text\":\"Now.\"}\n");
    defer p.deinit();
    for ([_][]const []const u8{ &.{ "ask", "old" }, &.{ "ask", "-c", "newest" } }) |args| try std.testing.expectEqual(@as(u8, 0), (try p.run(args, null)).code);
    const t = try open(p, &.{"-c"});
    defer t.deinit();
    try t.see("2 earlier messages");
    try t.see("> newest");
    try t.see("Newest reply.");
    try t.count("Old reply.", 0);
    try t.send("\x1b[A\x1b[A");
    try t.see("> old");
    try t.send("\x03go\r");
    try t.see("Now.");
    var lines = std.mem.splitBackwardsScalar(u8, std.mem.trim(u8, try p.fakeLog(), "\n"), '\n');
    const last = lines.next().?;
    for ([_][]const u8{ "old", "Old reply.", "newest", "Newest reply.", "go" }) |text| try expect(contains(last, text));
    try quit(t);
}
