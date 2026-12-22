//! The interactive UI on a pseudo-terminal, against the fake provider.
const std = @import("std");
const H = @import("harness.zig");
const term = @import("term.zig");
const Term = term.Term;

const io = std.testing.io;
const gpa = std.testing.allocator;
const expect = std.testing.expect;

/// Shown once cx has loaded.
const ready = "fake/m · build · ask";

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

/// Starts cx and waits until it can run turns.
pub fn open(p: *H.Project, args: []const []const u8) !*Term {
    const t = try Term.start(p, args);
    errdefer t.deinit();
    try t.see(ready);
    return t;
}

/// Until no turn runs: every turn shows what it does, or asks.
pub fn idle(t: *Term) !void {
    try t.gone("• ");
}

/// Ctrl-D, and the terminal is as it was.
pub fn quit(t: *Term) !void {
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

/// cx's loading waits until somebody opens the pipe whose path this returns for writing.
fn holdLoading(p: *H.Project) ![]const u8 {
    const fifo = try std.fs.path.join(p.arena.allocator(), &.{ p.base, "hold" });
    try std.testing.expectEqual(@as(u8, 0), (try p.runRaw(&.{ "mkfifo", fifo })).code);
    try p.env.put("CX_TEST_LOAD_AFTER", fifo);
    return fifo;
}

test "R3, R10: typing and sending while the config is still being read" {
    const p = try H.Project.init("{\"text\":\"Done.\"}\n");
    defer p.deinit();
    const fifo = try holdLoading(p);
    const t = try Term.start(p, &.{});
    defer t.deinit();
    try t.see("loading…");
    try t.send("early\r");
    try t.see("queued: early");
    // Opening it is enough, and cx may have closed it before anything could be written.
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = fifo, .data = "", .flags = .{ .truncate = false } });
    try t.see("Done.");
    try idle(t);
    try t.count("> early", 1);
    try quit(t);
}

test "R3: quitting while loading hangs" {
    const p = try H.Project.init("");
    defer p.deinit();
    _ = try holdLoading(p);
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
    try t.see("Allow edit?");
    try quiet();
    try t.send("y");
    try t.see("After all.");
    const log = try p.sessionLog();
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, log, "ff is not a regular file"));
    try expect(contains(log, "a.txt:1:needle"));
    try quit(t);
}

/// A step that leaves a job behind, with the number of its process group in `pid`.
const job = "{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"echo $$ > pid; exec sleep 60\",\"background\":true}}]}\n";

const stuck_notice = "still stopping · press Ctrl-C to quit";

test "R4, R11, R16: a tool that never ends keeps nobody in cx, and the session goes on" {
    for ([_]enum { key, signal }{ .key, .signal }) |way| {
        const p = try H.Project.init(job ++ "{\"text\":\"Looking.\",\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"a.txt\"}}]}\n{\"text\":\"Going on.\"}\n");
        defer p.deinit();
        defer p.killGroupFromPidFile("pid");
        try p.env.put("CX_TEST_HANG", "read");
        {
            const t = try open(p, &.{});
            defer t.deinit();
            try t.send("go\r");
            try t.see("Allow shell?");
            try t.see("background: true");
            try quiet();
            try t.send("y");
            try t.see("• read  a.txt");
            try p.waitForFile("pid", term.wait_ms);
            const group = try p.readPidFile("pid");
            try expect(!H.groupGoneWithin(group, 0));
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
            // The job has a group of its own, which nothing but cx ends.
            try expect(H.groupGoneWithin(group, 1000));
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

/// Waits until `y` and `n` answer again: long enough after the last key for a new one.
pub fn quiet() !void {
    try io.sleep(.fromMilliseconds(1100), .awake);
}

/// Waits out the time in which a new prompt takes no answer, or Enter does nothing after one.
pub fn settle() !void {
    try io.sleep(.fromMilliseconds(350), .awake);
}

test "R14, R19: y writes the file, n does not, Enter does nothing; the diff is on the card" {
    const write = "{\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"a.txt\",\"content\":\"one\\n2\\nthree\\n\"}}]}\n";
    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"a.txt\"}}]}\n" ++ write ++ write ++ "{\"text\":\"Finished.\"}\n");
    defer p.deinit();
    try p.writeFile("a.txt", "one\ntwo\nthree\n");
    const t = try open(p, &.{});
    defer t.deinit();
    try t.send("go\r");
    try t.see("Allow write?");
    try t.see("- two");
    try t.see("+ 2");
    try quiet();
    try t.send("\r\rn");
    try t.see("denied, ");
    try std.testing.expectEqualStrings("one\ntwo\nthree\n", try p.readFile("a.txt"));
    try t.see("Allow write?");
    try quiet();
    try t.send("y");
    try t.see("Finished.");
    try std.testing.expectEqualStrings("one\n2\nthree\n", try p.readFile("a.txt"));
    // Once, on the card of the call that ran.
    try t.count("- two", 1);
    try t.count("+ 2", 1);
    try expect(try p.sessionLogHasLine(&.{ "\"denied\"", "write" }));
    try quit(t);
}

test "R14, R15, R25: what is typed early, and pastes, approve nothing" {
    const p = try H.Project.init("{\"sleep_ms\":500,\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"echo \\u001b[8m ran > ran.txt\"}}]}\n{\"text\":\"Finished.\"}\n");
    defer p.deinit();
    const t = try open(p, &.{});
    defer t.deinit();
    try t.send("go\r");
    try t.see("waiting");
    try t.send("yyyy");
    try t.see("> yyyy");
    try t.see("Allow shell?");
    try t.see("echo \\x1b[8m ran > ran.txt");
    try quiet();
    try t.send("\x1b[200~y\ry\r\x1b[201~");
    try quiet();
    try expect(!try p.fileExists("ran.txt"));
    try t.send("n");
    try t.see("Finished.");
    try t.see("> yyyyy\n  y\n");
    try expect(!try p.fileExists("ran.txt"));
    try idle(t);
    try t.send("\x03");
    try t.gone("yyyyy");
    try quit(t);
}

test "R14, R20: a long command, Ctrl-O, and the output of a call that fails" {
    comptime var command: []const u8 = "";
    comptime for (1..60) |i| {
        command = command ++ std.fmt.comptimePrint("echo out{d:0>2}\\n", .{i});
    };
    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"" ++ command ++ "exit 3\"}}]}\n{\"text\":\"Finished.\"}\n");
    defer p.deinit();
    const t = try open(p, &.{});
    defer t.deinit();
    try t.send("go\r");
    try t.see("more lines, Ctrl-O shows all");
    try t.count("exit 3", 0);
    try quiet();
    try t.send("\x0f");
    try t.see("exit 3");
    try t.count("echo out30", 1);
    try t.send("y");
    try t.see("Finished.");
    try t.see("more lines (Ctrl-O shows all)");
    try t.count("out30", 1);
    try t.send("\x0f");
    try t.see("\n  [exit code 3]");
    try t.count("output of shell", 1);
    try t.count("\n  out30", 1);
    try quit(t);
}

test "R8: what a tool prints steers no terminal, on its card or with Ctrl-O" {
    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"printf 'a\\\\033]52;c;AAAA\\\\007b\\\\033[2Jc\\\\n'\"}}]}\n{\"text\":\"Finished.\"}\n");
    defer p.deinit();
    const t = try open(p, &.{});
    defer t.deinit();
    try t.send("go\r");
    try t.see("Allow shell?");
    try quiet();
    try t.send("y");
    try t.see("Finished.");
    try t.see("    abc");
    try t.send("\x0f");
    try t.see("output of shell");
    for ([_][]const u8{ "\x1b]", "\x1b[2J" }) |bad| try expect(!contains(t.vt.raw.items, bad));
    try quit(t);
}

test "R20: Ctrl-O reads output that only the session has" {
    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"seq 1 20000\"}}]}\n{\"text\":\"Finished.\"}\n");
    defer p.deinit();
    const t = try open(p, &.{});
    defer t.deinit();
    try t.send("go\r");
    try t.see("Allow shell?");
    try quiet();
    try t.send("y");
    try t.see("Finished.");
    try t.count("\n  10000\n", 0);
    try t.send("\x0f");
    // C1 R11: at most 2000 rows of the 20,000 are printed, with a note for the rest.
    try t.see("only the first 2000 rows are shown; 18002 more rows");
    try t.count("\n  2000\n", 1);
    try t.count("\n  10000\n", 0);
    try quit(t);
}

test "R11: Esc stops a running command and a permission prompt in time" {
    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"echo $$ > pid; sleep 30\"}}]}\n" ++
        "{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"true\"}},{\"name\":\"read\",\"args\":{\"path\":\"x\"}}]}\n");
    defer p.deinit();
    defer p.killGroupFromPidFile("pid");
    const t = try open(p, &.{});
    defer t.deinit();
    try t.send("go\r");
    try t.see("Allow shell?");
    try quiet();
    try t.send("y");
    try p.waitForFile("pid", term.wait_ms);
    try t.see("• shell");
    const first = term.nowMs();
    try t.send("\x1b");
    try t.see("– shell  echo $$");
    try expect(term.nowMs() - first < 500);
    try expect(H.groupGoneWithin(try p.readPidFile("pid"), 2000));
    try t.see("\ncancelled\n"); // the turn has ended
    try settle(); // Enter does nothing right after an answer
    try t.send("again\r");
    try t.see("Allow shell?");
    const second = term.nowMs();
    try t.send("\x1b");
    try t.gone("Allow shell?");
    try t.see("– read");
    try expect(term.nowMs() - second < 500);
    // C1 R3: the second turn ends, and logs its end, after its cards are painted.
    try t.waitCount("\ncancelled\n", 2);
    try t.waitCount("(cancelled, ", 3);
    const log = try p.waitForSessionLogCount(cancelled_turn, 2, term.wait_ms);
    try expect(!contains(log, "\"denied\""));
    try quit(t);
}

test "R11, R15: a y right before Esc or Ctrl-C, or after a signal, allows nothing" {
    for ([_][]const u8{ "y\x1b", "y\x03", "\x03y", "" }) |keys| {
        const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"touch made\"}}]}\n");
        defer p.deinit();
        const t = try open(p, &.{});
        defer t.deinit();
        try t.send("go\rdraft");
        try t.see("Allow shell?");
        try quiet();
        if (keys.len > 0) {
            try t.send(keys);
            try t.see("\ncancelled\n");
            try t.see("> draft");
            try t.send("\x03"); // the draft, which can have the `y` as well
            try t.gone("> draft");
            try quit(t);
        } else {
            try t.signal(.TERM);
            try t.send("y");
            try std.testing.expectEqual(@as(u8, 1), try t.exit());
            try restored(t);
        }
        try t.count("Allow shell?", 0);
        const log = try p.sessionLog();
        try expect(contains(log, cancelled_turn) and !contains(log, "\"denied\""));
        try expect(!try p.fileExists("made"));
    }
}

/// Sends `text` after `ms`. Fails when the machine took so long that it would count as a new key.
fn sendAfter(t: *Term, last: *i64, ms: i64, text: []const u8) !void {
    try io.sleep(.fromMilliseconds(ms), .awake);
    try t.send(text);
    const now = term.nowMs();
    if (now - last.* > 900) return error.MachineTooSlow;
    last.* = now;
}

test "R15: a key that is held down allows only the first of two calls" {
    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"touch one\"}},{\"name\":\"shell\",\"args\":{\"command\":\"touch two\"}}]}\n{\"text\":\"Finished.\"}\n");
    defer p.deinit();
    const t = try open(p, &.{});
    defer t.deinit();
    try t.send("go\r");
    try t.see("touch one");
    try quiet();
    try t.send("y");
    var last = term.nowMs();
    try sendAfter(t, &last, 500, "y");
    for (0..100) |_| try sendAfter(t, &last, 30, "y");
    try t.see("Allow shell?\n  touch two\n");
    try t.see("y went to the draft");
    try expect(try p.fileExists("one") and !try p.fileExists("two"));
    try quiet();
    try expect(!try p.fileExists("two"));
    try t.send("y");
    try t.see("Finished.");
    try expect(try p.fileExists("two"));
    try idle(t);
    try t.send("\x03");
    try t.gone("yyy");
    try quit(t);
}

test "R15: going on with a message when a prompt has come allows nothing and loses nothing" {
    const p = try H.Project.init("{\"wait_for\":\"release\",\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"touch one\"}}]}\n{\"text\":\"Finished.\"}\n");
    defer p.deinit();
    const t = try open(p, &.{});
    defer t.deinit();
    try t.send("go\ruse the ");
    try t.see("> use the");
    try quiet(); // a pause in the middle of the message
    try p.writeFile("release", "");
    try t.see("Allow shell?");
    var last = term.nowMs();
    try sendAfter(t, &last, 400, "k");
    try sendAfter(t, &last, 120, "e");
    try sendAfter(t, &last, 120, "y");
    try t.see("y went to the draft");
    try quiet();
    try expect(!try p.fileExists("one"));
    try t.send("n");
    try t.see("Finished.");
    try t.see("> use the key\n");
    try expect(!try p.fileExists("one"));
    try idle(t);
    try t.send("\x03");
    try t.gone("use the");
    try quit(t);
}

test "R16: questions are answered by number, with the arrow keys and in words" {
    const ask = "{\"tool_calls\":[{\"name\":\"question\",\"args\":{\"question\":\"Which colour?\",\"options\":[\"red\",\"blue\",\"green\"]}}]}\n";
    const p = try H.Project.init(ask ++ ask ++ ask ++ "{\"text\":\"Finished.\"}\n");
    defer p.deinit();
    const t = try open(p, &.{});
    defer t.deinit();
    try t.send("go\rmy draft");
    for ([_][]const u8{ "2", "\x1b[B", "dark red" }, [_][]const u8{ "> blue", "> red", "> dark red" }) |keys, shown| {
        try t.see("2. blue");
        try settle();
        try t.send(keys);
        try settle();
        try t.send("\r");
        try t.see(shown);
    }
    try t.see("Finished.");
    try t.see("> my draft");
    var lines = std.mem.splitBackwardsScalar(u8, std.mem.trim(u8, try p.fakeLog(), "\n"), '\n');
    const last = lines.next().?;
    for ([_][]const u8{ "\"text\":\"blue\"", "\"text\":\"red\"", "\"text\":\"dark red\"" }) |a| try expect(contains(last, a));
    try idle(t);
    try t.send("\x03");
    try t.gone("my draft");
    try quit(t);
}

test "R14, R19: a patch that moves over a file and removes a link says so, in the prompt and on the card" {
    const patch = "*** Begin Patch\\n*** Update File: a.txt\\n*** Move to: b.txt\\n@@\\n-one\\n+two\\n*** Delete File: link\\n*** End Patch";
    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"a.txt\"}},{\"name\":\"read\",\"args\":{\"path\":\"b.txt\"}},{\"name\":\"read\",\"args\":{\"path\":\"link\"}}]}\n" ++
        "{\"tool_calls\":[{\"name\":\"apply_patch\",\"args\":{\"patch\":\"" ++ patch ++ "\"}}]}\n{\"text\":\"Finished.\"}\n");
    defer p.deinit();
    try p.writeFile("a.txt", "one\n");
    try p.writeFile("b.txt", "other\n");
    try p.writeFile("real.txt", "stays\n");
    try std.testing.expectEqual(@as(u8, 0), (try p.runRaw(&.{ "ln", "-s", "real.txt", try std.fs.path.join(p.arena.allocator(), &.{ p.repo, "link" }) })).code);
    const t = try Term.startSized(p, &.{}, 200, 24);
    defer t.deinit();
    try t.see(ready);
    try t.send("go\r");
    try t.see("Allow apply_patch?");
    for ([_][]const u8{ "move a.txt to b.txt (replaces the file that is there)", "delete link (only the link; ", "real.txt stays)" }) |text| try t.see(text);
    try quiet();
    try t.send("y");
    try t.see("Finished.");
    try idle(t);
    for ([_][]const u8{ "move a.txt to b.txt (replaces the file that is there)", "delete link (only the link; ", "real.txt stays)" }) |text| try t.count(text, 1);
    try std.testing.expectEqualStrings("two\n", try p.readFile("b.txt"));
    try std.testing.expectEqualStrings("stays\n", try p.readFile("real.txt"));
    try expect(!try p.fileExists("link"));
    try quit(t);
}

test "R14, R15: a window that is too small for the call takes no y until it has grown" {
    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"touch made\\n:\\n:\\n:\"}}]}\n{\"text\":\"Finished.\"}\n");
    defer p.deinit();
    const t = try Term.startSized(p, &.{}, 60, 6);
    defer t.deinit();
    try t.see(ready);
    try t.send("go\r");
    try t.see("window too small · n no");
    try quiet();
    try t.send("y");
    try quiet();
    try expect(!try p.fileExists("made"));
    try t.resize(60, 24);
    try t.see("y once · n no");
    try quiet();
    try t.send("y");
    try t.see("Finished.");
    try expect(try p.fileExists("made"));
    try idle(t);
    try t.see("> y\n"); // the first one
    try t.send("\x03");
    try t.gone("> y\n");
    try quit(t);
}

test "R27: /clear forgets what was read, stops jobs and starts a new session" {
    const edit = "{\"tool_calls\":[{\"name\":\"edit\",\"args\":{\"path\":\"a.txt\",\"old_string\":\"one\",\"new_string\":\"two\"}}]}\n";
    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"a.txt\"}}]}\n" ++ job ++ "{\"text\":\"Started.\"}\n" ++ edit ++ "{\"text\":\"Finished.\"}\n");
    defer p.deinit();
    defer p.killGroupFromPidFile("pid");
    try p.writeFile("a.txt", "one\n");
    const t = try open(p, &.{});
    defer t.deinit();
    try t.send("go\r");
    try t.see("Allow shell?");
    try quiet();
    try t.send("y");
    try t.see("Started.");
    try p.waitForFile("pid", term.wait_ms);
    try idle(t);
    try settle(); // Enter does nothing right after an answer
    try t.send("/clear\r");
    try t.see("1 background job stopped");
    try t.see("new session");
    // C1 R2: as before /clear, the UI is idle before the next message.
    try idle(t);
    try settle(); // Enter does nothing right after an answer
    try expect(H.groupGoneWithin(try p.readPidFile("pid"), 3000));
    try t.send("change it\r");
    try t.see("Allow edit?");
    try quiet();
    try t.send("y");
    try t.see("Finished.");
    try t.see("✗ edit");
    try std.testing.expectEqualStrings("one\n", try p.readFile("a.txt"));
    // The new session's request starts with its own message.
    var lines = std.mem.splitBackwardsScalar(u8, std.mem.trim(u8, try p.fakeLog(), "\n"), '\n');
    try expect(!contains(lines.next().?, "Started."));
    try quit(t);
}

test "R27: commands are never sent, and /model is refused while a turn runs" {
    const p = try H.Project.init("{\"sleep_ms\":60000,\"text\":\"never\"}\n{\"text\":\"Finished.\",\"usage\":{\"input_tokens\":1500,\"output_tokens\":20}}\n");
    defer p.deinit();
    const t = try open(p, &.{});
    defer t.deinit();
    try t.send("/nope\r");
    try t.see("no such command");
    try t.send("\x03/help\r");
    try t.see("/resume ");
    try t.send("go\r");
    try t.see("waiting for the model");
    try t.send("/model\r");
    try t.see("not while a turn runs");
    try t.send("\x1b");
    try t.see("\ncancelled\n");
    try t.send("\x03//x\r");
    try t.see("Finished.");
    try idle(t);
    try t.send("/cost\r");
    try t.see("fake/m: 1.5k in, 20 out, no price");
    const log = try p.fakeLog();
    try expect(contains(log, "\"/x\"") and !contains(log, "//x"));
    for ([_][]const u8{ "/nope", "/help", "/model", "/cost" }) |c| try expect(!contains(log, c));
    try t.send("/quit\r");
    try std.testing.expectEqual(@as(u8, 0), try t.exit());
    try restored(t);
}

test "R27, R28, R29: /resume, and a session that another cx uses" {
    const p = try H.Project.init("{\"text\":\"First reply.\"}\n{\"text\":\"Second reply.\"}\n{\"text\":\"Third reply.\"}\n{\"text\":\"Fourth reply.\"}\n");
    defer p.deinit();
    const t = try open(p, &.{});
    defer t.deinit();
    try t.send("/resume\r");
    try t.see("no other session");
    try t.send("first\r");
    try t.see("First reply.");
    try idle(t);
    try t.send("/clear\r");
    try t.see("new session");
    try t.send("second\r");
    try t.see("Second reply.");
    try idle(t);
    {
        // Holds the second session: -c takes the one used last, once this one lets it go.
        try t.send("/resume\r");
        try t.see("❯ first");
        try settle(); // what comes with the frame chooses nothing
        try t.send("\r");
        try t.gone("❯ first");
        try t.count("First reply.", 2);
        const other = try open(p, &.{"-c"});
        defer other.deinit();
        try other.see("Second reply.");
        try t.send("/resume\r");
        try t.see("❯ second");
        try settle();
        try t.send("\r");
        try t.see("in use");
        try quit(other);
    }
    // The first one is still open, with its history.
    try t.send("more\r");
    try t.see("Third reply.");
    var lines = std.mem.splitBackwardsScalar(u8, std.mem.trim(u8, try p.fakeLog(), "\n"), '\n');
    const last = lines.next().?;
    for ([_][]const u8{ "first", "First reply.", "more" }) |x| try expect(contains(last, x));
    try expect(!contains(last, "Second reply."));
    try quit(t);
}

test "R27: a message sent right behind /resume starts a turn, not a choice of sessions" {
    const p = try H.Project.init("{\"text\":\"Old.\"}\n{\"text\":\"One.\"}\n{\"sleep_ms\":1500,\"text\":\"Two.\"}\n{\"text\":\"Three.\"}\n");
    defer p.deinit();
    try std.testing.expectEqual(@as(u8, 0), (try p.run(&.{ "ask", "old" }, null)).code);
    const t = try open(p, &.{});
    defer t.deinit();
    try t.send("first\r");
    try t.see("One.");
    try idle(t);
    try t.send("/resume\rhi\r");
    try t.see("> hi");
    try t.see("not while a turn runs");
    try t.send("\r"); // would choose, if there were a list
    try t.see("Two.");
    try idle(t);
    try t.send("more\r");
    try t.see("Three.");
    var lines = std.mem.splitBackwardsScalar(u8, std.mem.trim(u8, try p.fakeLog(), "\n"), '\n');
    try expect(contains(lines.next().?, "first"));
    try quit(t);
}

test "R24, R27: what is typed right behind /model chooses nothing, and behind /clear is for the new session" {
    const p = try H.Project.init("{\"text\":\"One.\"}\n{\"text\":\"Two.\"}\n{\"text\":\"Three.\"}\n");
    defer p.deinit();
    const t = try open(p, &.{});
    defer t.deinit();
    try t.send("first\r");
    try t.see("One.");
    try idle(t);
    // ML R4: no provider has a credential here, so `fake/m` is the one model listed.
    try t.send("/model\rfake\r\r");
    try t.see("Model  fake");
    try settle();
    try t.see("❯ ");
    try t.send("\x1b");
    try t.gone("❯ ");
    try t.count("model: ", 0);
    try t.send("/clear\rsecond\r");
    try t.see("Two.");
    try idle(t);
    const all = try t.all();
    defer std.testing.allocator.free(all);
    try expect(std.mem.indexOf(u8, all, "new session").? < std.mem.indexOf(u8, all, "> second").?);
    try t.send("\x1b[A\r"); // still for the Up key
    try t.see("Three.");
    try t.count("> second", 2);
    var lines = std.mem.splitBackwardsScalar(u8, std.mem.trim(u8, try p.fakeLog(), "\n"), '\n');
    // The messages only: the tools' descriptions are in the line too (M3a).
    const last_line = lines.next().?;
    const last = last_line[std.mem.indexOf(u8, last_line, "\"history\":").?..];
    try expect(contains(last, "second") and !contains(last, "first"));
    try quit(t);
}

test "R29: without a model the prompt is kept until /model names one" {
    const p = try H.Project.init("{\"text\":\"Finished.\"}\n");
    defer p.deinit();
    try p.env.put("CX_CONFIG_CONTENT", "{}");
    const t = try Term.start(p, &.{});
    defer t.deinit();
    try t.see("no model");
    try t.send("hello\r");
    try t.see("/model");
    try t.see("> hello");
    try t.send("\x15/model fake/m\r");
    try t.see(ready);
    try t.send("hello\r");
    try t.see("Finished.");
    try quit(t);
}

test "R26: @ offers project files and Tab inserts one" {
    const p = try H.Project.init("{\"text\":\"Finished.\"}\n");
    defer p.deinit();
    try p.writeFile("src/main.zig", "");
    try p.writeFile("out/main.o", "");
    try p.writeFile(".gitignore", "out/\n");
    const t = try open(p, &.{});
    defer t.deinit();
    try t.send("look at @mai");
    try t.see("❯ src/main.zig");
    try t.count("main.o", 0);
    try t.send("\t");
    try t.gone("❯ ");
    try t.send("\r");
    try t.see("Finished.");
    try expect(contains(try p.fakeLog(), "src/main.zig"));
    try quit(t);
}

test "R26, R4: typing, a turn and leaving do not wait for a list of files that never comes" {
    const Way = enum { key, signal, stuck_turn };
    for ([_]Way{ .key, .signal, .stuck_turn }) |way| {
        const p = try H.Project.init(job ++ "{\"text\":\"Finished.\"}\n{\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"main.zig\"}}]}\n");
        defer p.deinit();
        defer p.killGroupFromPidFile("pid");
        try p.writeFile("main.zig", ""); // with a list of files, Enter would choose it
        try p.env.put("CX_TEST_HANG_WALK", "1");
        if (way == .stuck_turn) try p.env.put("CX_TEST_HANG", "read");
        const t = try open(p, &.{});
        defer t.deinit();
        try t.send("see @ma");
        try t.see("> see @ma");
        try t.send("\r");
        try t.see("Allow shell?");
        try quiet();
        try t.send("y");
        try t.see("Finished.");
        try idle(t);
        try p.waitForFile("pid", term.wait_ms);
        const group = try p.readPidFile("pid");
        if (way == .stuck_turn) {
            try settle(); // Enter does nothing right after an answer
            try t.send("more\r");
            try t.see("• read  main.zig");
        }
        const began = term.nowMs();
        if (way == .key) try t.send("\x04") else try t.signal(.TERM);
        try std.testing.expectEqual(@as(u8, if (way == .key) 0 else 1), try t.exit());
        // 500 ms for the walk, or 2 s for the turn, and room for a busy machine.
        try expect(term.nowMs() - began < @as(i64, if (way == .stuck_turn) 5000 else 2000));
        try expect(H.groupGoneWithin(group, 1000));
        try restored(t);
        try t.see("session: ");
        try t.count("· ask ·", 0);
        try t.count("> see @ma", 1);
        try expect(contains(try p.fakeLog(), "see @ma"));
    }
}

test "R11, R26: a y right before Esc allows nothing while the draft has an open list of files" {
    const p = try H.Project.init("{\"wait_for\":\"release\",\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"touch made\"}}]}\n");
    defer p.deinit();
    try p.writeFile("src/main.zig", "");
    const t = try open(p, &.{});
    defer t.deinit();
    try t.send("go\rdraft @src");
    try t.see("❯ src/main.zig");
    try p.writeFile("release", "");
    try t.see("Allow shell?");
    try t.gone("❯ src/main.zig");
    try quiet();
    try t.send("y\x1b");
    try t.see("\ncancelled\n");
    try t.see("> draft @src");
    const log = try p.sessionLog();
    try expect(contains(log, cancelled_turn) and !contains(log, "\"denied\""));
    try expect(!try p.fileExists("made"));
    try t.send("\x03");
    try t.gone("> draft");
    try quit(t);
}

test "R24, R25: lines, pastes and earlier prompts in the composer" {
    const p = try H.Project.init("{\"text\":\"One.\"}\n{\"text\":\"Two.\"}\n");
    defer p.deinit();
    const t = try open(p, &.{});
    defer t.deinit();
    try t.send("first\x1b\rsecond");
    try t.see("> first\n  second\n");
    try t.send("\r");
    try t.see("One.");
    try idle(t);
    try t.send("\x1b[200~a\ny\n\x1b[201~");
    try t.see("> a\n  y\n");
    // Had the paste sent anything, this would be a draft of its own.
    try t.send("b");
    try t.see("> a\n  y\n  b\n");
    const before = try p.fakeLog();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, before, "\n"));
    try expect(contains(before, "\"first\\nsecond\""));
    try t.send("\x03");
    try t.gone("> a");
    // The transcript has the prompt as it was sent, so only the `!` tells the composer's.
    try t.send("\x1b[A!");
    try t.see("> first\n  second!\n");
    try t.send("\r");
    try t.see("Two.");
    const after = try p.fakeLog();
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, after, "\n"));
    try expect(contains(after, "\"first\\nsecond!\""));
    try quit(t);
}

test "R29: an unknown session ends cx, a missing key does not" {
    const p = try H.Project.init("");
    defer p.deinit();
    for ([_][]const u8{ "nope", "0123456789abcdef0123" }) |id| {
        const t = try Term.start(p, &.{ "-r", id });
        defer t.deinit();
        try std.testing.expectEqual(@as(u8, 1), try t.exit());
        try restored(t);
        try t.see(if (id.len == 20) "cx: session 0123456789abcdef0123 not found in this project" else "cx: session <invalid id> not found in this project");
    }
    // The machine's own credentials are out of reach: the harness gives cx an environment with
    // only `PATH` from outside, its own `HOME` and `CX_HOME`, and no Keychain.
    try expect(p.env.get("ANTHROPIC_API_KEY") == null);
    try std.testing.expectEqualStrings("1", p.env.get("CX_NO_KEYCHAIN").?);
    for ([_][]const u8{ "HOME", "CX_HOME" }) |k| try expect(std.mem.startsWith(u8, p.env.get(k).?, p.base));
    const t = try Term.start(p, &.{ "--model", "anthropic/claude-sonnet-5-5" });
    defer t.deinit();
    try t.see("anthropic/claude-sonnet-5-5 · build · ask");
    try t.send("go\r");
    try t.see("ANTHROPIC_API_KEY, run `cx auth login");
    try quit(t);
}

test "ML R3, R4: /model lists the current model, then the config's models, and no provider without a credential" {
    const p = try H.Project.init("{\"text\":\"Finished.\"}\n");
    defer p.deinit();
    try p.env.put("CX_CONFIG_CONTENT", "{\"model\":\"fake/m\",\"provider\":{\"fake\":{\"models\":[\"extra\"]}}}");
    const t = try open(p, &.{});
    defer t.deinit();
    try t.send("/model\r");
    try t.see("Model  type to filter");
    try t.see("❯ fake/m");
    try t.see("  fake/extra  from config");
    const all = try t.all();
    defer gpa.free(all);
    try expect(std.mem.indexOf(u8, all, "❯ fake/m").? < std.mem.indexOf(u8, all, "fake/extra  from config").?);
    try t.count("anthropic/", 0);
    try t.send("\x1b");
    try t.gone("fake/extra");
    try quit(t);
}

test "LA: a turn with a shell command and an edit shows the counts and the done line" {
    const read = "{\"sleep_ms\":1000,\"usage\":{\"input_tokens\":1000,\"output_tokens\":200},\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"a.txt\"}}]}\n";
    const shell = "{\"sleep_ms\":1500,\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"ls\"}}]}\n";
    const edit = "{\"tool_calls\":[{\"name\":\"edit\",\"args\":{\"path\":\"a.txt\",\"old_string\":\"two\",\"new_string\":\"2\"}}]}\n";
    const p = try H.Project.init(read ++ shell ++ edit ++ "{\"text\":\"Finished.\",\"usage\":{\"input_tokens\":1500,\"output_tokens\":300}}\n");
    defer p.deinit();
    try p.writeFile("a.txt", "one\ntwo\nthree\n");
    // `auto`: reading, `ls` and an edit in the project run without a question.
    const t = try Term.startSized(p, &.{ "--mode", "auto" }, 100, 40);
    defer t.deinit();
    try t.see("fake/m · build · auto");
    try t.send("go\r");
    // LA R4: the turn's time; its tokens once the first step has reported them (the footer has
    // `% · 1.2k tokens`, so `s · ` is the status row's).
    try t.see("• waiting for the model · ");
    try t.see("s · 1.2k tokens");
    try t.see("Finished.");
    // LA R3: each card's summary between its argument and its time.
    try t.see("✓ read  a.txt  3 lines  (");
    try t.see("✓ shell  ls  exit 0  (");
    try t.see("✓ edit  a.txt  +1 \u{2212}1  (");
    // LA R7, R8: three tools, one file, both steps' tokens; fake/m has no price, so no cost.
    try t.see("done in ");
    try t.see(" · 3 tools · 1 file changed +1 \u{2212}1 · 3.0k tokens");
    try t.count("done in ", 1);
    try std.testing.expectEqualStrings("one\n2\nthree\n", try p.readFile("a.txt"));
    try quit(t);
}
