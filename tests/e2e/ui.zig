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
        try expect(contains(try p.sessionLog(), "{\"turn_end\":{\"status\":\"cancelled\"}}"));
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

test "R25: Ctrl-C gets out of a paste that never ends" {
    const p = try H.Project.init("{\"text\":\"Got it.\"}\n");
    defer p.deinit();
    const t = try open(p, &.{});
    defer t.deinit();
    try t.send("\x1b[200~half a paste");
    try io.sleep(.fromMilliseconds(1500), .awake);
    // Meanwhile the rest goes on.
    const before = t.painted();
    try t.signal(.WINCH);
    try t.repaint(before);
    try t.gone("half");
    try t.send("\x03");
    try t.see("> half a paste");
    try t.send(", more\r");
    try t.see("Got it.");
    try t.see("> half a paste, more");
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

test "R10, R11: a queued message, and Esc while the model does not answer" {
    const p = try H.Project.init("{\"sleep_ms\":700,\"text\":\"One.\"}\n{\"sleep_ms\":20000,\"text\":\"never\"}\n{\"text\":\"Three.\"}\n");
    defer p.deinit();
    const t = try open(p, &.{});
    defer t.deinit();
    try t.send("first\r");
    try t.see("waiting for the model");
    try t.send("second\r");
    try t.see("queued: second");
    try t.see("One.");
    try t.gone("queued: second");
    try t.see("waiting for the model");
    try t.send("third\r");
    try t.see("queued: third");
    const pressed = term.nowMs();
    try t.send("\x1b");
    try t.see("cancelled");
    try expect(term.nowMs() - pressed < 500);
    try t.see("> third");
    try t.send("\r");
    try t.see("Three.");
    try idle(t);
    try expect(contains(try p.fakeLog(), "\"last_user\":\"third\""));
    try quit(t);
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
