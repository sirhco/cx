//! Tests of `run.zig`, moved out of it (R24 of M2b).
const std = @import("std");
const shared = @import("../shared/shared.zig");
const config = @import("../config/config.zig");
const runtime = @import("../runtime/runtime.zig");
const session = @import("../session/session.zig");
const bridge = @import("bridge.zig");
const keys = @import("keys.zig");
const run_mod = @import("run.zig");
const run = run_mod.run;
const Load = run_mod.Load;
const Ui = run_mod.Ui;
const message = run_mod.message;
const grace_ms = run_mod.grace_ms;
const paste_stall_ms = run_mod.paste_stall_ms;

const pty_mod = @import("pty");
const Pty = pty_mod.Pty;
const TestUi = @import("test_ui.zig").TestUi;

test "R8: a message about the config has no control or direction characters" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try message(std.testing.allocator, &out.writer, "provider a\u{9b}31mRED\u{202e}b\x1b[2J:\nbad");
    try std.testing.expectEqualStrings("cx: provider aREDb: bad\n", out.written());
}

test "R3: the first frame is on the terminal before anything is loaded" {
    const Fake = struct {
        var pty: Pty = undefined;
        var seen: bool = false;
        fn load(l: *Load) anyerror!void {
            std.testing.allocator.free(try pty.until(std.testing.allocator, "loading"));
            seen = true;
            l.failure = "stop here";
        }
    };
    const pty = try Pty.open(80, 24);
    defer pty.close();
    Fake.pty = pty;
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    var buf: [200]u8 = undefined;
    var err: std.Io.Writer = .fixed(&buf);
    const code = try run(.{ .gpa = std.testing.allocator, .io = std.testing.io, .env = &env, .in = pty.slave, .out = pty.slave, .load = Fake.load }, &err);
    try std.testing.expectEqual(@as(u8, 1), code);
    try std.testing.expect(Fake.seen);
    try std.testing.expectEqualStrings("cx: stop here\n", err.buffered());
}

test "keys that were held back come out together" {
    const t = try TestUi.init("");
    defer t.deinit();
    try t.typed("\x1b]abc", 0); // Alt-] and three keys, or the start of a reply
    try std.testing.expectEqualStrings("", t.ui.app.editor.text.items);
    try t.ui.flushKeys();
    try std.testing.expectEqualStrings("abc", t.ui.app.editor.text.items);
}

test "input that another program took is not the end of the terminal" {
    const t = try TestUi.init("");
    defer t.deinit();
    const posix = std.posix;
    const flags = posix.system.fcntl(t.pty.slave, posix.F.GETFL, @as(usize, 0));
    _ = posix.system.fcntl(t.pty.slave, posix.F.SETFL, @as(usize, @intCast(flags)) | @as(u32, @bitCast(posix.O{ .NONBLOCK = true })));
    try t.ui.readInput(0, 0);
    try t.typed("x", 1);
    try std.testing.expectEqualStrings("x", t.ui.app.editor.text.items);
}

test "R25: Ctrl-C after a pause ends a paste whose end got lost, and keeps its text" {
    const t = try TestUi.init("");
    defer t.deinit();
    const text = &t.ui.app.editor.text;
    try t.typed("\x1b[200~one", 5000);
    try t.typed("\x03", 5999); // too early: a part of the paste
    try t.typed("\x03\x03", 7000); // more than that key
    try std.testing.expect(t.ui.decoder.pasting());
    try t.typed(" two\x1b[20", 9000);
    try t.typed("\x03", 10_000);
    try std.testing.expect(!t.ui.decoder.pasting());
    try std.testing.expectEqualStrings("one two", text.items);
    // Everything works as before.
    try t.typed("!", 10_001);
    try std.testing.expectEqualStrings("one two!", text.items);
    try t.typed("\x1b[200~ a\rb\x1b[201~", 10_002);
    try std.testing.expectEqualStrings("one two! a\nb", text.items);
    try t.typed("\x03", 20_000);
    try std.testing.expectEqualStrings("", text.items);
}

test "R5: a frame that could not be built is painted again" {
    const t = try TestUi.init("");
    defer t.deinit();
    try t.ui.paint();
    try std.testing.expect(std.mem.indexOf(u8, try t.written(), "fake/m") != null);
    try t.ui.paint();
    try std.testing.expectEqualStrings("", try t.written()); // nothing changed
    const good = t.ui.frame_arena;
    t.ui.frame_arena = .init(std.testing.failing_allocator);
    const failed = t.ui.paint();
    t.ui.frame_arena = good;
    try std.testing.expectError(error.OutOfMemory, failed);
    try t.ui.paint();
    try std.testing.expect(std.mem.indexOf(u8, try t.written(), "fake/m") != null);
}

/// Runs `f` on a task whose next wait says that it was cancelled.
fn cancelled(comptime f: anytype, args: anytype) !void {
    const Task = struct {
        fn run(a: @TypeOf(args)) void {
            std.testing.io.sleep(.fromSeconds(60), .awake) catch std.testing.io.recancel();
            @call(.auto, f, a);
        }
    };
    var future = try std.testing.io.concurrent(Task.run, .{args});
    future.cancel(std.testing.io);
}

test "R13: a turn whose task is cancelled before its session exists is cancelled, not failed" {
    const gpa = std.testing.allocator;
    const t = try TestUi.init("{\"text\":\"never\"}\n");
    defer t.deinit();
    try cancelled(Ui.turnTask, .{ &t.ui, try gpa.dupe(u8, "go"), try gpa.dupe(u8, "fake/m") });
    var items: std.ArrayList(bridge.Item) = .empty;
    defer items.deinit(gpa);
    defer for (items.items) |*i| i.deinit();
    try std.testing.expectEqual(bridge.Outcome{ .status = .cancelled }, try t.end(&items));
    try std.testing.expectEqual(null, t.ui.conv);
    try std.testing.expectEqual(@as(usize, 0), items.items.len); // no message about it
}

test "R13: a cancel while the session's title is written is passed on" {
    const t = try TestUi.init("");
    defer t.deinit();
    const ui = &t.ui;
    var diag: runtime.conversation.Diag = .{};
    ui.conv = try runtime.Conversation.start(&ui.rt.?.store, ui.rt.?.root, .{ .new = "fake/m" }, &diag);
    const Task = struct {
        var got: anyerror!void = {};
        fn run(u: *Ui) void {
            got = Ui.updateMeta(u.conv.?, u.bridge.?.surface(), "fake/m", "build", "go");
        }
    };
    try cancelled(Task.run, .{ui});
    try std.testing.expectError(error.Canceled, Task.got);
    var items: std.ArrayList(bridge.Item) = .empty;
    defer items.deinit(std.testing.allocator);
    try std.testing.expectEqual(null, try ui.bridge.?.drain(&items));
    try std.testing.expectEqual(@as(usize, 0), items.items.len);
}

test "after a record that could not be written, the session goes on from what its log has" {
    const script = "{\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"a\"}},{\"name\":\"read\",\"args\":{\"path\":\"b\"}}]}\n" ++
        "{\"text\":\"Done.\"}\n{\"text\":\"More.\"}\n";
    const Case = struct {
        /// Runs a turn while the log takes `room` bytes.
        fn turn(t: *TestUi, prompt: []const u8, room: ?u64) !void {
            const sess = t.ui.conv.?.sess;
            sess.max_log_bytes = if (room) |r| r else session.max_log_bytes;
            try t.typed(prompt, 0);
            try t.ui.act();
            try std.testing.expect(t.ui.turn != null);
            for (0..4000) |_| {
                try t.ui.drain();
                if (t.ui.turn == null) return;
                try std.testing.io.sleep(.fromMilliseconds(5), .awake);
            }
            return error.TurnNeverEnded;
        }
        fn open() !*TestUi {
            const t = try TestUi.init(script);
            errdefer t.deinit();
            for ([_][]const u8{ "repo/a", "repo/b" }) |f| try t.tmp.dir.writeFile(std.testing.io, .{ .sub_path = f, .data = "text\n" });
            var diag: runtime.conversation.Diag = .{};
            t.ui.conv = try runtime.Conversation.start(&t.ui.rt.?.store, t.ui.rt.?.root, .{ .new = "fake/m" }, &diag);
            return t;
        }
    };
    var ends: std.ArrayList(u64) = .empty;
    defer ends.deinit(std.testing.allocator);
    {
        const t = try Case.open();
        defer t.deinit();
        try Case.turn(t, "first\r", null);
        const log = try t.ui.conv.?.sess.logBytes(std.testing.allocator);
        defer std.testing.allocator.free(log);
        for (log, 0..) |c, i| if (c == '\n') try ends.append(std.testing.allocator, i);
        try std.testing.expectEqual(@as(usize, 9), ends.items.len); // two results among them
    }
    // The log is full at each record in turn.
    for (ends.items, 0..) |room, record| {
        errdefer std.debug.print("record {d} is not written\n", .{record});
        const t = try Case.open();
        defer t.deinit();
        try Case.turn(t, "first\r", room);
        try t.ui.paint();
        const said = try t.written();
        try std.testing.expect(std.mem.indexOf(u8, said, "the turn stopped: SessionFull") != null);
        const unseen = std.mem.indexOf(u8, said, "your message was not saved") != null;
        try std.testing.expectEqual(record < 2, unseen);
        try std.testing.expectEqual(!unseen, std.mem.indexOf(u8, said, "goes on from what was saved") != null);

        try Case.turn(t, "second\r", null);
        const sent = t.ui.conv.?.history.items;
        try std.testing.expectEqualStrings(if (unseen) "second" else "first", sent[0].text);
        // Every call has its result, which every provider asks for.
        for (sent, 0..) |m, i| for (m.tool_calls, 1..) |call, n| {
            try std.testing.expect(i + n < sent.len and sent[i + n].role == .tool);
            try std.testing.expectEqualStrings(call.id, sent[i + n].tool_result.?.call_id);
        };
        // And the log has the same.
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const logged = try session.replay.load(arena.allocator(), try t.ui.conv.?.sess.logBytes(arena.allocator()));
        try std.testing.expectEqualDeep(@as([]const shared.chat.Message, sent), @as([]const shared.chat.Message, logged.messages));
    }
    // A log that cannot be read any more: the next message starts a new session.
    const t = try Case.open();
    defer t.deinit();
    try Case.turn(t, "first\r", null);
    try t.ui.conv.?.sess.log.setLength(std.testing.io, 1);
    try t.ui.reloadSession();
    try std.testing.expectEqual(null, t.ui.conv);
    try t.ui.paint();
    try std.testing.expect(std.mem.indexOf(u8, try t.written(), "the session was closed") != null);
    try t.typed("second\r", 0);
    try t.ui.act();
    while (t.ui.turn != null) {
        try t.ui.drain();
        try std.testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    try std.testing.expectEqualStrings("second", t.ui.conv.?.history.items[0].text);
}

test "the turn's task has ended before the bridge and the terminal go" {
    const Slow = struct {
        var started: std.atomic.Value(u32) = .init(0);
        var ended: std.atomic.Value(u32) = .init(0);
        fn wake(_: *anyopaque) void {
            _ = started.fetchAdd(1, .acq_rel);
            std.testing.io.sleep(.fromMilliseconds(50), .awake) catch {};
            _ = ended.fetchAdd(1, .acq_rel);
        }
    };
    // Left while the turn runs, and after it ended.
    for ([_]bool{ true, false }) |early| {
        const t = try TestUi.init(if (early) "{\"sleep_ms\":60000}\n" else "{\"text\":\"Done.\"}\n");
        defer t.deinit();
        const ui = &t.ui;
        ui.bridge.?.wake.f = Slow.wake;
        const before = Slow.started.load(.acquire);
        try t.typed("go\r", 0);
        try ui.act();
        try std.testing.expect(ui.turn != null);
        if (early) {
            _ = t.leave();
        } else while (ui.turn != null) {
            try ui.drain();
            try std.testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        const n = Slow.started.load(.acquire);
        try std.testing.expect(n > before);
        try std.testing.expectEqual(n, Slow.ended.load(.acquire));
        try std.testing.io.sleep(.fromMilliseconds(100), .awake);
        try std.testing.expectEqual(n, Slow.started.load(.acquire));
    }
}

test "what ended since the last frame is in the scrollback on every way out, and the queued message is not sent" {
    for ([_]enum { runs, ended, note }{ .runs, .ended, .note }) |case| {
        const t = try TestUi.init(if (case == .runs) "{\"sleep_ms\":60000}\n" else "{\"text\":\"All done.\"}\n");
        defer t.deinit();
        const ui = &t.ui;
        if (case == .note) try ui.app.note("by itself", .{}) else {
            try t.typed("go\rsecond\r", 0);
            try ui.act();
        }
        if (case == .ended) { // and the loop has not noticed
            const b = &ui.bridge.?;
            for (0..2000) |_| {
                b.mutex.lockUncancelable(b.io);
                const ended = b.ended != null;
                b.mutex.unlock(b.io);
                if (ended) break;
                try std.testing.io.sleep(.fromMilliseconds(5), .awake);
            }
        }
        _ = try t.written();
        _ = t.leave();
        const out = try t.written();
        const want = switch (case) {
            .runs => "cancelled",
            .ended => "All done.",
            .note => "by itself",
        };
        try std.testing.expect(std.mem.indexOf(u8, out, want) != null);
        // As sent, it would be bold after its prompt; back in the composer it is plain.
        try std.testing.expectEqual(@as(usize, @intFromBool(case != .note)), std.mem.count(u8, out, "second"));
        try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[0;1msecond") == null);
    }
}

test "R11: leaving a stuck turn does not wait for it" {
    const t = try TestUi.init("{\"sleep_ms\":60000}\n");
    defer t.deinit();
    const ui = &t.ui;
    try t.typed("go\r", 0);
    try ui.act();
    try ui.app.actions.append(std.testing.allocator, .abandon);
    try ui.act();
    try std.testing.expect(ui.quitting);
    // Both with a limit that is never reached here.
    const began = ui.now();
    ui.cancelled_at = began;
    try std.testing.expect(!ui.waitForTurn());
    try std.testing.expect(ui.now() - began < ui.turn_grace_ms);
    ui.abandoned = false;
    ui.cancelled_at = began - ui.turn_grace_ms;
    try std.testing.expect(!ui.waitForTurn());
    ui.cancelled_at = null;
}

test "R4: a terminal that takes no output, or only a little, does not hold up the exit and is put back" {
    for ([_]enum { none, few_bytes, part }{ .none, .few_bytes, .part }) |room| {
        const t = try TestUi.init("");
        defer t.deinit();
        const ui = &t.ui;
        // Far more than any terminal buffers.
        for (0..4000) |_| try ui.app.note("a row of the last frame, which is long", .{ .fg = .red });
        if (room != .part) try t.pty.fill();
        if (room == .few_bytes) {
            var few: [40]u8 = undefined;
            while ((try t.pty.read(&few)).len == 0) try std.testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        const began = ui.now();
        _ = t.leave(); // nobody reads
        try std.testing.expect(ui.now() - began < 1500);
        const s = try t.pty.settings();
        try std.testing.expect(s.lflag.ICANON and s.lflag.ECHO and s.oflag.OPOST);
        try std.testing.expect(t.pty.blocking());
        // When the terminal reads again, it is put back as well.
        try std.testing.expect(std.mem.endsWith(u8, try t.written(), "\x1b[?2026l\x1b[?2004l\x1b[0m\x1b[?25h"));
    }
}

test "R4: the loop ends within a short time while the terminal takes nothing, whatever ends it" {
    const io = std.testing.io;
    const Case = struct {
        t: *TestUi,
        bytes_free: bool,
        way: enum { quit, signal, failure },
        began: std.atomic.Value(i64) = .init(0),
        ended: std.atomic.Value(bool) = .init(false),
        failed: ?anyerror = null,

        /// More than fits, also after output was dropped.
        const too_long: [5000]u8 = @splat('w');
        var fail_now: std.atomic.Value(bool) = .init(false);
        fn loadFails(l: *Load) anyerror!void {
            while (!fail_now.load(.acquire)) try l.o.io.sleep(.fromMilliseconds(1), .awake);
            l.failure = &too_long;
        }
        /// The user, the terminal, and who sends the signal.
        fn act(c: *@This()) void {
            c.steps() catch |e| {
                c.failed = e;
                c.t.pty.write("\x03\x03") catch {};
            };
            fail_now.store(true, .release);
            // A loop that hangs fails the test instead of holding it up.
            for (0..5000) |_| {
                if (c.ended.load(.acquire)) return;
                io.sleep(.fromMilliseconds(1), .awake) catch {};
            }
            var buf: [4096]u8 = undefined;
            while (!c.ended.load(.acquire)) _ = c.t.pty.read(&buf) catch {};
        }
        fn steps(c: *@This()) !void {
            const p = c.t.pty;
            _ = try p.until(c.t.arena.allocator(), if (c.way == .failure) "loading" else "ask");
            try io.sleep(.fromMilliseconds(100), .awake); // the loop waits for input now
            try p.fill();
            if (c.bytes_free) {
                var left: [100]u8 = undefined;
                while ((try p.read(&left)).len == 0) try io.sleep(.fromMilliseconds(1), .awake);
            }
            c.began.store(std.Io.Timestamp.now(io, .awake).toMilliseconds(), .release);
            switch (c.way) {
                .quit => try p.write("\x03\x03"),
                .signal => {
                    try p.write("x"); // a frame that the terminal does not take
                    try io.sleep(.fromMilliseconds(100), .awake);
                    // The main thread gets it, which runs the loop here as in cx.
                    try std.posix.kill(std.posix.system.getpid(), .TERM);
                },
                .failure => {},
            }
        }
    };
    for ([_]bool{ false, true }) |bytes_free| for ([_]@FieldType(Case, "way"){ .quit, .signal, .failure }) |way| {
        const t = try TestUi.init("");
        defer t.deinit();
        _ = t.leave(); // only its project and terminal are used
        _ = try t.written();
        var o = t.ui.o;
        o.err_is_terminal = true; // and without a walk, as `t`: one that is slow ends the process
        Case.fail_now.store(false, .release);
        if (way == .failure) o.load = Case.loadFails;
        var err_buf: [256]u8 = undefined;
        // As when cx starts in a terminal.
        var err = (std.Io.File{ .handle = t.pty.slave, .flags = .{ .nonblocking = false } }).writerStreaming(io, &err_buf);
        var c: Case = .{ .t = t, .bytes_free = bytes_free, .way = way };
        var other = try io.concurrent(Case.act, .{&c});
        const code = run(o, &err.interface);
        const ended = std.Io.Timestamp.now(io, .awake).toMilliseconds();
        c.ended.store(true, .release);
        other.await(io);
        if (c.failed) |e| return e;
        try std.testing.expectEqual(@as(u8, if (way == .quit) 0 else 1), try code);
        try std.testing.expect(ended - c.began.load(.acquire) < 1500);
        const s = try t.pty.settings();
        try std.testing.expect(s.lflag.ICANON and s.lflag.ECHO and s.oflag.OPOST);
        try std.testing.expect(t.pty.blocking());
        const out = try t.written();
        try std.testing.expect(std.mem.indexOf(u8, out, "the UI stopped") == null);
        try std.testing.expect(std.mem.endsWith(u8, out, "\x1b[?2026l\x1b[?2004l\x1b[0m\x1b[?25h"));
    };
}

test "R4: a signal while the terminal is set up and takes nothing ends cx without a message" {
    const cx = run;
    const child = struct {
        fn start(p: Pty) !void {
            var env: std.process.Environ.Map = .init(std.testing.allocator);
            var buf: [200]u8 = undefined;
            var err: std.Io.Writer = .fixed(&buf);
            const code = try cx(.{ .gpa = std.testing.allocator, .io = std.testing.io, .env = &env, .in = p.slave, .out = p.slave }, &err);
            if (code != 1) return error.WrongCode;
            if (err.end > 0) return error.Message; // the same terminal would hold it up
        }
    };
    const pty = try Pty.open(80, 24);
    defer pty.close();
    try pty.fill();
    const pid = try pty_mod.fork(child.start, .{pty});
    const sent = pty_mod.signalHeldUp(pty, pid, .TERM);
    try std.testing.expectEqual(pty_mod.End{ .exit = 0 }, try pty_mod.wait(pid));
    try sent;
}

test "R4: what finished while cx waited for the turn is written, also when a signal hit a write before" {
    const Reader = struct {
        pty: Pty,
        got: std.ArrayList(u8) = .empty,
        stop: std.atomic.Value(bool) = .init(false),

        /// The signal, and shortly after it the terminal reads again.
        fn start(r: *@This()) void {
            for (0..100) |_| pty_mod.pause();
            // For the main thread, which then waits in `paint`.
            std.posix.kill(std.posix.system.getpid(), .TERM) catch return;
            for (0..50) |_| pty_mod.pause();
            var buf: [4096]u8 = undefined;
            while (!r.stop.load(.acquire)) {
                var fds = [_]std.posix.pollfd{.{ .fd = r.pty.master, .events = std.posix.POLL.IN, .revents = 0 }};
                _ = std.posix.poll(&fds, 10) catch return;
                r.got.appendSlice(std.testing.allocator, r.pty.read(&buf) catch return) catch return;
            }
        }
    };
    const rows = 1500; // more than a terminal holds at once
    const t = try TestUi.init("");
    defer t.deinit();
    const ui = &t.ui;
    try t.pty.fill();
    var reader: Reader = .{ .pty = t.pty };
    defer reader.got.deinit(std.testing.allocator);
    {
        const thread = try std.Thread.spawn(.{}, Reader.start, .{&reader});
        defer thread.join();
        defer reader.stop.store(true, .release);
        try ui.paint(); // held up, but not for long
        try std.testing.expect(ui.tty.deadline != null and !ui.tty.cut);
        for (0..rows) |_| try ui.app.note("a finished row, which is long enough to fill the terminal", .{});
        try std.testing.io.sleep(.fromMilliseconds(400), .awake); // as for a turn that ends slowly
        _ = t.leave();
    }
    try reader.got.appendSlice(std.testing.allocator, try t.written());
    try std.testing.expectEqual(@as(usize, rows), std.mem.count(u8, reader.got.items, "a finished row"));
}

test "why the UI stopped is said also when loading hangs" {
    const child = struct {
        fn start(p: Pty, err_pty: Pty) !void {
            const gpa = std.testing.allocator;
            var env: std.process.Environ.Map = .init(gpa);
            const ui = try gpa.create(Ui);
            try ui.init(.{ .gpa = gpa, .io = std.testing.io, .env = &env, .in = p.slave, .out = p.slave });
            ui.load.tty = &ui.tty; // loading has begun, and never ends
            ui.code = 1;
            ui.failed = error.OutOfMemory;
            var buf: [200]u8 = undefined;
            var err = (std.Io.File{ .handle = err_pty.slave, .flags = .{ .nonblocking = false } }).writerStreaming(std.testing.io, &buf);
            _ = ui.leave(&err.interface);
            return error.StillRuns;
        }
    };
    const pty = try Pty.open(80, 24);
    defer pty.close();
    const err = try Pty.open(80, 24); // stands for a file: not the UI's terminal
    defer err.close();
    const pid = try pty_mod.fork(child.start, .{ pty, err });
    try std.testing.expectEqual(pty_mod.End{ .exit = 1 }, try pty_mod.wait(pid));
    const out = try err.output(std.testing.allocator);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("cx: the UI stopped: OutOfMemory\r\n", out);
}

test "R11: Ctrl-C that was pressed before the notice was on screen does not leave" {
    const t = try TestUi.init("{\"sleep_ms\":60000}\n");
    defer t.deinit();
    const ui = &t.ui;
    try t.typed("go\r", 0);
    try ui.act();
    try t.typed("\x1b", 0);
    try ui.flushKeys();
    try ui.act();
    ui.app.stopping = ui.now() - 60_000;
    defer ui.abandoned = false; // or `deinit` would end the test program
    // While the frame with the notice is on its way.
    try t.pty.write("\x03");
    for (0..1000) |_| {
        if ((try ui.tty.poll(10)).input) break;
    }
    try ui.paint();
    try std.testing.expect(std.mem.indexOf(u8, try t.written(), "press Ctrl-C to quit") != null);
    try ui.readInput(ui.now(), ui.now());
    try ui.act();
    try std.testing.expect(!ui.quitting);
    try ui.paint(); // nothing new to write, but now the user could see it
    try t.typed("\x03", ui.now());
    try ui.act();
    try std.testing.expect(ui.quitting and ui.abandoned);
}

test "R25: the loop says that Ctrl-C ends a paste that has stalled" {
    const t = try TestUi.init("");
    defer t.deinit();
    try t.typed("\x1b[200~half", 5000);
    t.ui.notePaste(5000 + paste_stall_ms - 1);
    try std.testing.expect(!t.ui.app.paste_stalled);
    t.ui.notePaste(5000 + paste_stall_ms);
    try std.testing.expect(t.ui.app.paste_stalled);
    try t.typed(" more", 7000);
    t.ui.notePaste(7000);
    try std.testing.expect(!t.ui.app.paste_stalled);
    try t.typed("\x1b[201~", 7001);
    t.ui.notePaste(9000);
    try std.testing.expect(!t.ui.app.paste_stalled);
}

test "waiting for loading to end does not spin, whatever the terminal has" {
    const t = try TestUi.init("");
    defer t.deinit();
    const ui = &t.ui;
    ui.loaded = false;
    ui.load.done.store(false, .release);
    defer {
        ui.loaded = true;
        ui.load.done.store(true, .release);
    }
    try t.pty.write("nobody reads this");
    const cpu = struct {
        fn ms() i64 {
            return std.Io.Timestamp.now(std.testing.io, .cpu_thread).toMilliseconds();
        }
    }.ms;
    const before = cpu();
    const began = ui.now();
    try std.testing.expect(!ui.waitForLoad());
    try std.testing.expect(ui.now() - began >= grace_ms);
    try std.testing.expect(cpu() - before < grace_ms / 4);
}

test "C1 R11: a stored output is read up to 256 KiB, with its whole size" {
    const gpa = std.testing.allocator;
    const t = try TestUi.init("");
    defer t.deinit();
    const ui = &t.ui;
    var diag: runtime.conversation.Diag = .{};
    ui.conv = try runtime.Conversation.start(&ui.rt.?.store, ui.rt.?.root, .{ .new = "fake/m" }, &diag);
    const blob = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(blob);
    @memset(blob, 'a');
    const handle = try ui.conv.?.sess.putBlob(blob);
    const got = try run_mod.readStored(gpa, ui.conv.?.sess, handle);
    defer gpa.free(got.bytes);
    try std.testing.expectEqual(@as(usize, 256 * 1024), got.bytes.len);
    try std.testing.expectEqual(@as(u64, 1 << 20), got.size);
}
