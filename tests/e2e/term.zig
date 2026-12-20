//! Runs cx on a pseudo-terminal and shows its output in the emulator.
const std = @import("std");
const H = @import("harness.zig");
const Pty = @import("pty").Pty;
const vt = @import("vt");
const Vt = vt.Vt;
const width = @import("width");

const io = std.testing.io;
const gpa = std.testing.allocator;

pub const wait_ms = 10_000;

pub fn nowMs() i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

fn unitAt(text: []const u8, i: usize) vt.Unit {
    const u = width.unitAt(text, i);
    return .{ .len = u.len, .cols = u.cols };
}

pub const Term = struct {
    pty: Pty,
    vt: Vt,
    child: std.process.Child,
    /// Fail on a sequence that cx does not write. Off where others write too: Zig's panic trace.
    strict: bool = true,

    pub fn start(p: *H.Project, args: []const []const u8) !*Term {
        return startSized(p, args, 80, 24);
    }

    pub fn startSized(p: *H.Project, args: []const []const u8, cols: u16, rows: u16) !*Term {
        if (p.env.get("TERM") == null) try p.env.put("TERM", "xterm-256color");
        const argv = try p.arena.allocator().alloc([]const u8, args.len + 1);
        argv[0] = p.bin;
        @memcpy(argv[1..], args);
        const t = try gpa.create(Term);
        errdefer gpa.destroy(t);
        const pty = try Pty.open(cols, rows);
        errdefer pty.close();
        const slave: std.Io.File = .{ .handle = pty.slave, .flags = .{ .nonblocking = false } };
        t.* = .{ .pty = pty, .vt = try .init(gpa, cols, rows, unitAt), .child = undefined };
        errdefer t.vt.deinit();
        t.child = try std.process.spawn(io, .{
            .argv = argv,
            .cwd = .{ .path = p.repo },
            .environ_map = &p.env,
            .stdin = .{ .file = slave },
            .stdout = .{ .file = slave },
            .stderr = .{ .file = slave },
        });
        return t;
    }

    pub fn deinit(t: *Term) void {
        // Not `kill`, which waits for good when cx is stuck. Does nothing after `exit`.
        H.stopBounded(&t.child, 2000);
        t.vt.deinit();
        t.pty.close();
        gpa.destroy(t);
    }

    /// Reads what there is, waiting a moment when there is nothing. Whether there was something.
    fn pump(t: *Term) !bool {
        var buf: [16 << 10]u8 = undefined;
        const got = try t.pty.read(&buf);
        if (got.len == 0) {
            try io.sleep(.fromMilliseconds(5), .awake);
            return false;
        }
        try t.vt.feed(got);
        if (t.strict and t.vt.unexpected > 0) return error.UnexpectedSequence;
        return true;
    }

    pub fn send(t: *Term, bytes: []const u8) !void {
        try t.pty.write(bytes);
    }

    /// Until the screen has `text`.
    pub fn see(t: *Term, text: []const u8) !void {
        return t.until(text, true);
    }

    /// Until cx paints again. Call `painted` before what should cause it.
    pub fn repaint(t: *Term, before: usize) !void {
        const end = nowMs() + wait_ms;
        while (t.painted() == before) {
            if (nowMs() > end) return error.NothingPainted;
            _ = try t.pump();
        }
    }

    /// How many frames came so far.
    pub fn painted(t: *const Term) usize {
        return std.mem.count(u8, t.vt.raw.items, "\x1b[?2026h");
    }

    /// Until the screen no longer has `text`.
    pub fn gone(t: *Term, text: []const u8) !void {
        return t.until(text, false);
    }

    fn until(t: *Term, text: []const u8, want: bool) !void {
        const end = nowMs() + wait_ms;
        while (true) {
            const s = try t.vt.screen(gpa);
            defer gpa.free(s);
            if (!t.vt.in_update and (std.mem.indexOf(u8, s, text) != null) == want) return;
            if (nowMs() > end) {
                std.debug.print("{s} on screen: {s}\n----\n{s}----\n", .{ if (want) "not" else "still", text, s });
                return error.Timeout;
            }
            _ = try t.pump();
        }
    }

    /// The exit code. Reads what cx writes until it ends.
    pub fn exit(t: *Term) !u8 {
        // cx blocks when nobody reads, so a thread waits for its end while this one reads.
        const Waiter = struct {
            child: *std.process.Child,
            term: anyerror!std.process.Child.Term = undefined,
            done: std.atomic.Value(bool) = .init(false),

            fn run(w: *@This()) void {
                w.term = H.waitBounded(w.child, wait_ms);
                w.done.store(true, .release);
            }
        };
        var waiter: Waiter = .{ .child = &t.child };
        const thread = try std.Thread.spawn(.{}, Waiter.run, .{&waiter});
        // The thread uses the child and `waiter`, so an error has to wait until it has ended.
        var failed: ?anyerror = null;
        while (!waiter.done.load(.acquire)) _ = t.pump() catch |e| {
            failed = failed orelse e;
        };
        thread.join();
        if (failed) |e| return e;
        // The last output can come a little later than the end.
        var empty: usize = 0;
        while (empty < 5) empty = if (try t.pump()) 0 else empty + 1;
        return switch (try waiter.term) {
            .exited => |c| c,
            else => error.KilledBySignal,
        };
    }

    pub fn signal(t: *Term, sig: std.posix.SIG) !void {
        try std.posix.kill(t.child.id.?, sig);
    }

    /// As a terminal window does: the emulator first, then the program hears of it.
    pub fn resize(t: *Term, cols: u16, rows: u16) !void {
        try t.vt.resize(cols, rows);
        try t.pty.resize(cols, rows);
        try t.signal(.WINCH);
    }

    /// Everything above and on the screen. Caller owns it.
    pub fn all(t: *const Term) ![]u8 {
        return t.vt.all(gpa);
    }

    /// `text` appears exactly `n` times in scrollback and screen.
    pub fn count(t: *const Term, text: []const u8, n: usize) !void {
        const s = try t.all();
        defer gpa.free(s);
        if (std.mem.count(u8, s, text) == n) return;
        std.debug.print("want {d} times: {s}\n----\n{s}\n----\n", .{ n, text, s });
        return error.WrongCount;
    }

    /// Until `text` appears exactly `n` times in scrollback and screen, up to `wait_ms` (C1 R3).
    pub fn waitCount(t: *Term, text: []const u8, n: usize) !void {
        return t.waitCountWithin(text, n, wait_ms);
    }

    /// `waitCount` with its own limit in milliseconds.
    pub fn waitCountWithin(t: *Term, text: []const u8, n: usize, ms: i64) !void {
        const end = nowMs() + ms;
        while (true) {
            const s = try t.all();
            defer gpa.free(s);
            if (!t.vt.in_update and std.mem.count(u8, s, text) == n) return;
            if (nowMs() > end) {
                std.debug.print("want {d} times: {s}\n----\n{s}\n----\n", .{ n, text, s });
                return error.WrongCount;
            }
            _ = try t.pump();
        }
    }
};

test "C1 R3: waitCount returns once the count is reached, and fails with a dump after its time" {
    const p = try H.Project.init("{\"text\":\"Finished.\"}\n");
    defer p.deinit();
    const t = try Term.start(p, &.{});
    defer t.deinit();
    // Keys sent before cx is in raw mode would be echoed and turned into a line.
    try t.see("fake/m · build · ask");
    try t.send("go\r");
    try t.waitCount("Finished.", 1);
    // Never twice: the wait ends after its own limit, not `wait_ms`.
    const began = nowMs();
    try std.testing.expectError(error.WrongCount, t.waitCountWithin("Finished.", 2, 300));
    try std.testing.expect(nowMs() - began < 2000);
    // The session log: once the turn has ended there, and never twice.
    _ = try p.waitForSessionLogCount("{\"turn_end\":", 1, wait_ms);
    try std.testing.expectError(error.Timeout, p.waitForSessionLogCount("{\"turn_end\":", 2, 300));
}
