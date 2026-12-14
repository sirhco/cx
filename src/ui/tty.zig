//! The terminal: raw mode, size, input, signals, and putting everything back.
//!
//! One `Tty` at a time, because signal handlers and the panic hook must find it. A first SIGINT,
//! SIGTERM or SIGHUP only sets `stopRequested`; a SIGINT or SIGTERM after that ends all commands,
//! restores the terminal and exits. A further SIGHUP does not: when a window closes, the terminal
//! and the shell both send one, and the way out that the first began takes a limited time.
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const process = @import("../shared/shared.zig").process;

pub const Size = struct { cols: u16, rows: u16 };
pub const Ready = struct { input: bool = false, closed: bool = false };

const enter_text = "\x1b[?2004h";
/// End of a synchronized update, paste mode off, default style, cursor shown.
const leave_text = "\x1b[?2026l\x1b[?2004l\x1b[0m\x1b[?25h";

/// After output was dropped: ends a piece of a sequence and goes below what was painted.
const recover_text = "\x1b[?2026l\x1b[0m\r\n";

/// How long all output on the way out may take.
const last_output_ms = 300;
/// And after output was dropped: the few bytes that put the terminal back.
const recover_ms = 100;

const stop_signals = [_]posix.SIG{ .INT, .TERM, .HUP };

/// What the handlers need, valid unless `state` is `closed`. Signals can land on any thread, so
/// the terminal is always put back before `state` says so: doing it twice does no harm.
/// `opening`: raw mode may come at any moment, so that a second signal must not exit yet.
const State = enum(u8) { closed, opening, open };
var state: std.atomic.Value(State) = .init(.closed);
var shared_in: posix.fd_t = undefined;
var shared_out: posix.fd_t = undefined;
var shared_wake: posix.fd_t = undefined;
var shared_settings: posix.termios = undefined;
/// The flags of `shared_out` when it was opened, for `emergencyRestore`.
var shared_open_flags: usize = undefined;
/// What `restoreFlags` sets the flags of `shared_out` back to; -1 when they are as they were.
var shared_flags: std.atomic.Value(i64) = .init(-1);
/// Who sets the flags of `shared_out` back at this moment. If `restoreFlags` did it while
/// `emergencyRestore` writes, that write could wait for good.
const Restorer = enum(u8) { none, normal, emergency };
var restorer: std.atomic.Value(Restorer) = .init(.none);
var stop_requested: std.atomic.Value(bool) = .init(false);
var resized: std.atomic.Value(bool) = .init(false);

pub const Tty = struct {
    in: posix.fd_t,
    out: posix.fd_t,
    /// Anything written to `wake[1]` ends a `poll`. Both ends are non-blocking.
    wake: [2]posix.fd_t,
    old_actions: [stop_signals.len + 1]posix.Sigaction,
    /// Set by `limitOutput`: when writing gives up.
    deadline: ?i64 = null,
    /// Writing gave up, perhaps in the middle of a sequence.
    cut: bool = false,

    /// Switches the terminal to raw mode and pastes on.
    pub fn open(in: posix.fd_t, out: posix.fd_t) !Tty {
        std.debug.assert(state.load(.acquire) == .closed);
        shared_settings = try posix.tcgetattr(in);
        shared_open_flags = getFlags(out) orelse return error.TerminalGone;
        var t: Tty = .{ .in = in, .out = out, .wake = try wakePipe(), .old_actions = undefined };
        errdefer for (t.wake) |fd| {
            _ = posix.system.close(fd);
        };
        shared_in = in;
        shared_out = out;
        shared_wake = t.wake[1];
        stop_requested.store(false, .monotonic);
        resized.store(false, .monotonic);
        state.store(.opening, .seq_cst);
        errdefer state.store(.closed, .seq_cst);
        const stop: posix.Sigaction = .{ .handler = .{ .handler = onStop }, .mask = posix.sigemptyset(), .flags = 0 };
        for (stop_signals, t.old_actions[0..stop_signals.len]) |sig, *old| posix.sigaction(sig, &stop, old);
        const winch: posix.Sigaction = .{ .handler = .{ .handler = onResize }, .mask = posix.sigemptyset(), .flags = posix.SA.RESTART };
        posix.sigaction(.WINCH, &winch, &t.old_actions[stop_signals.len]);
        errdefer t.restoreSignals();
        try posix.tcsetattr(in, .NOW, raw(shared_settings));
        errdefer {
            restoreFlags();
            restoreSettings();
        }
        // Before a signal may put the terminal back, unless that could block.
        const early = writableNow(out);
        if (early) try t.write(enter_text);
        state.store(.open, .seq_cst);
        if (!early) try t.write(enter_text);
        return t;
    }

    /// Puts the terminal and the signal handlers back. Input that nobody read is dropped, so
    /// that the rest of a paste does not reach the shell.
    pub fn close(t: *Tty) void {
        t.restore();
        for (t.wake) |fd| _ = posix.system.close(fd);
        t.* = undefined;
    }

    /// `close` for a process that ends while other threads may still call `wakeUp`: the files
    /// for that stay open, so that their numbers cannot come to mean something else.
    /// Takes a few hundred milliseconds at most, also when the terminal takes no output.
    pub fn restore(t: *Tty) void {
        t.limitOutput();
        for (0..2) |_| {
            t.recover();
            if (t.write(leave_text)) |_| break else |_| {}
        }
        restoreFlags();
        // Not `.FLUSH`: it waits until the terminal has read all output, which may be never.
        dropInput(t.in);
        restoreSettings();
        state.store(.closed, .seq_cst);
        t.restoreSignals();
    }

    /// For the way out: from now on all writes together wait at most `last_output_ms` for a
    /// terminal that takes nothing. `poll` cannot tell whether a write would block, because one
    /// free byte is enough for it; so the file does not block until `restore`.
    pub fn limitOutput(t: *Tty) void {
        if (t.deadline != null) return;
        t.deadline = nowMs() + last_output_ms;
        stopBlocking(t.out);
    }

    /// `limitOutput` with all of its time, also when a signal set a limit long ago. Not after a
    /// write gave up: that terminal takes nothing.
    pub fn renewLimit(t: *Tty) void {
        if (!t.cut) t.deadline = null;
        t.limitOutput();
    }

    /// After a write gave up: drops what the terminal has not read, so that there is room to
    /// put it back for when it reads again.
    pub fn recover(t: *Tty) void {
        if (!t.cut) return;
        t.cut = false;
        t.deadline = nowMs() + recover_ms;
        dropOutput(t.out);
        t.write(recover_text) catch {};
    }

    fn restoreSignals(t: *Tty) void {
        for (stop_signals, t.old_actions[0..stop_signals.len]) |sig, *old| posix.sigaction(sig, old, null);
        posix.sigaction(.WINCH, &t.old_actions[stop_signals.len], null);
    }

    /// Waits for input, `wakeUp`, a signal, or `timeout_ms` (null: no limit).
    pub fn poll(t: *Tty, timeout_ms: ?u32) !Ready {
        var fds = [_]posix.pollfd{
            .{ .fd = t.in, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = t.wake[0], .events = posix.POLL.IN, .revents = 0 },
        };
        wait(&fds, if (timeout_ms) |ms| std.math.lossyCast(i32, ms) else -1) catch |e| switch (e) {
            error.Interrupted => return .{}, // the next call sees what the signal's handler did
            error.WaitFailed => return error.SystemResources,
        };
        if (fds[1].revents != 0) {
            var buf: [64]u8 = undefined;
            while ((posix.read(t.wake[0], &buf) catch 0) == buf.len) {}
        }
        const r = fds[0].revents;
        const input = r & posix.POLL.IN != 0;
        return .{ .input = input, .closed = !input and r & (posix.POLL.HUP | posix.POLL.ERR | posix.POLL.NVAL) != 0 };
    }

    /// Only after `poll` reported input. 0: the terminal is gone. `WouldBlock`: a non-blocking
    /// terminal has nothing now, for example because another program was faster.
    pub fn read(t: *Tty, buf: []u8) error{WouldBlock}!usize {
        while (true) {
            const rc = posix.system.read(t.in, buf.ptr, buf.len);
            switch (posix.errno(rc)) {
                .SUCCESS => return @intCast(rc),
                .INTR => {},
                .AGAIN => return error.WouldBlock,
                else => return 0,
            }
        }
    }

    /// `TerminalBusy`: the time of `limitOutput` is up, and perhaps only a part is written.
    /// Then nothing more is until `recover`. A signal that asks cx to end sets the limit too,
    /// for a write that a full terminal holds up.
    pub fn write(t: *Tty, bytes: []const u8) error{ TerminalGone, TerminalBusy }!void {
        if (t.cut) return error.TerminalBusy;
        var left = bytes;
        while (left.len > 0) {
            const rc = posix.system.write(t.out, left.ptr, left.len);
            const full = switch (posix.errno(rc)) {
                .SUCCESS => full: {
                    left = left[@intCast(rc)..];
                    break :full false;
                },
                .INTR => false,
                .AGAIN => true,
                else => return error.TerminalGone,
            };
            if (left.len == 0) return;
            if (t.stopRequested()) t.limitOutput();
            const ms = if (t.deadline) |end| end - nowMs() else -1;
            if (t.deadline != null and ms <= 0) {
                t.cut = true;
                return error.TerminalBusy;
            }
            if (!full) continue;
            var fds = [_]posix.pollfd{.{ .fd = t.out, .events = posix.POLL.OUT, .revents = 0 }};
            wait(&fds, @intCast(ms)) catch |e| if (e == error.WaitFailed) return error.TerminalGone;
        }
    }

    /// Whether input waits, or the terminal is gone. Unlike `poll`, leaves a `wakeUp` for later.
    pub fn hasInput(t: *const Tty) bool {
        var fds = [_]posix.pollfd{.{ .fd = t.in, .events = posix.POLL.IN, .revents = 0 }};
        wait(&fds, 0) catch return false;
        return fds[0].revents != 0;
    }

    /// The terminal's size; 80 by 24 when it does not say.
    pub fn size(t: *const Tty) Size {
        var ws: posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
        const rc = if (builtin.os.tag == .linux)
            std.os.linux.ioctl(t.out, std.os.linux.T.IOCGWINSZ, @intFromPtr(&ws))
        else
            std.c.ioctl(t.out, 0x40087468, &ws);
        if (posix.errno(rc) != .SUCCESS or ws.col == 0 or ws.row == 0) return .{ .cols = 80, .rows = 24 };
        return .{ .cols = ws.col, .rows = ws.row };
    }

    /// Ends the current or next `poll`. For any thread.
    pub fn wakeUp(t: *const Tty) void {
        wakeFd(t.wake[1]);
    }

    /// Whether the size may have changed since the last call.
    pub fn takeResized(_: *Tty) bool {
        return resized.swap(false, .acq_rel);
    }

    /// A signal asked cx to end.
    pub fn stopRequested(_: *const Tty) bool {
        return stop_requested.load(.acquire);
    }
};

/// Both are terminals, and one that understands more than text.
pub fn usable(io: std.Io, env: *const std.process.Environ.Map) bool {
    const term = env.get("TERM") orelse return false;
    if (term.len == 0 or std.mem.eql(u8, term, "dumb")) return false;
    const in = std.Io.File.stdin().isTty(io) catch false;
    return in and (std.Io.File.stdout().isTty(io) catch false);
}

/// For the panic hook and the second signal: never allocates or fails, waits a moment at most,
/// and makes only calls that are allowed in a signal handler.
pub fn emergencyRestore() void {
    if (state.load(.seq_cst) == .closed) return;
    restoreSettings();
    // Not with `stopBlocking` and `restoreFlags`: another thread may be in one of them, and what
    // they share would mix.
    const other = restorer.cmpxchgStrong(.none, .emergency, .seq_cst, .seq_cst) orelse .none;
    // Otherwise `restoreFlags` runs, or the signal interrupted it. `restore` has written
    // `leave_text` by then; an `open` that fails has not, which only a panic can meet.
    if (other != .normal) {
        setFlags(shared_out, shared_open_flags | nonblock);
        writeLast();
    }
    setFlags(shared_out, shared_open_flags);
    if (other == .none) restorer.store(.none, .seq_cst);
    state.store(.closed, .seq_cst);
}

/// Only while `shared_out` does not block. Not asked first whether it is writable: macOS says
/// no while earlier output is unread. Tries for about 50 ms.
fn writeLast() void {
    const text = "\r\n" ++ leave_text;
    for (1..51) |i| {
        const rc = posix.system.write(shared_out, text, text.len);
        const full = switch (posix.errno(rc)) {
            .SUCCESS => if (rc == text.len) return else true,
            .INTR => continue,
            // While another thread writes, Linux says this and "not writable" too. That ends
            // soon, and its output must stay; a full terminal remains so.
            .AGAIN => i % 10 == 5 and !writableNow(shared_out),
            else => return,
        };
        if (full) {
            dropOutput(shared_out); // makes room, as `recover` does
        } else {
            var none: [0]posix.pollfd = .{};
            _ = posix.system.poll(&none, 0, 1);
        }
    }
}

fn restoreSettings() void {
    while (posix.errno(posix.system.tcsetattr(shared_in, .NOW, &shared_settings)) == .INTR) {}
}

const nonblock: usize = @as(u32, @bitCast(posix.O{ .NONBLOCK = true }));

fn getFlags(fd: posix.fd_t) ?usize {
    const rc = posix.system.fcntl(fd, posix.F.GETFL, @as(usize, 0));
    return if (posix.errno(rc) == .SUCCESS) @intCast(rc) else null;
}

fn setFlags(fd: posix.fd_t, flags: usize) void {
    _ = posix.system.fcntl(fd, posix.F.SETFL, flags);
}

fn stopBlocking(fd: posix.fd_t) void {
    const flags = getFlags(fd) orelse return;
    if (flags & nonblock != 0) return;
    shared_flags.store(@intCast(flags), .seq_cst);
    setFlags(fd, flags | nonblock);
}

/// Other programs share them: the shell, above all. Forgets them last, because a second signal
/// may come at any moment and end the process: doing it twice does no harm.
fn restoreFlags() void {
    const flags = shared_flags.load(.seq_cst);
    if (flags < 0) return;
    // Never long: `emergencyRestore` on another thread waits a moment at most.
    while (restorer.cmpxchgWeak(.none, .normal, .seq_cst, .monotonic) != null) std.Thread.yield() catch {};
    defer restorer.store(.none, .seq_cst);
    setFlags(shared_out, @intCast(flags));
    shared_flags.store(-1, .seq_cst);
}

fn nowMs() i64 {
    var ts: posix.timespec = undefined;
    _ = posix.system.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divFloor(@as(i64, ts.nsec), 1_000_000);
}

fn onStop(sig: posix.SIG) callconv(.c) void {
    const saved = process.getErrno();
    defer process.setErrno(saved);
    const again = stop_requested.swap(true, .seq_cst);
    if (again and sig != .HUP and state.load(.seq_cst) != .opening) process.endNow(emergencyRestore);
    wakeFd(shared_wake);
}

fn onResize(_: posix.SIG) callconv(.c) void {
    const saved = process.getErrno();
    defer process.setErrno(saved);
    resized.store(true, .release);
    wakeFd(shared_wake);
}

fn wakeFd(fd: posix.fd_t) void {
    // A full pipe wakes as well.
    _ = posix.system.write(fd, "w", 1);
}

fn raw(settings: posix.termios) posix.termios {
    var r = settings;
    r.iflag.BRKINT = false;
    r.iflag.ICRNL = false;
    r.iflag.INLCR = false;
    r.iflag.IGNCR = false;
    r.iflag.INPCK = false;
    r.iflag.ISTRIP = false;
    r.iflag.IXON = false;
    r.oflag.OPOST = false;
    r.cflag.CSIZE = .CS8;
    r.lflag.ECHO = false;
    r.lflag.ICANON = false;
    r.lflag.IEXTEN = false;
    r.lflag.ISIG = false;
    r.cc[@backingInt(posix.V.MIN)] = 1;
    r.cc[@backingInt(posix.V.TIME)] = 0;
    return r;
}

fn dropInput(fd: posix.fd_t) void {
    drop(fd, 0, 1); // TCIFLUSH, FREAD
}

fn dropOutput(fd: posix.fd_t) void {
    drop(fd, 1, 2); // TCOFLUSH, FWRITE
}

fn drop(fd: posix.fd_t, linux_queue: usize, bsd_queue: c_int) void {
    if (builtin.os.tag == .linux) {
        _ = std.os.linux.ioctl(fd, 0x540b, linux_queue); // TCFLSH
    } else {
        var which = bsd_queue;
        _ = std.c.ioctl(fd, @bitCast(@as(c_uint, 0x80047410)), &which); // TIOCFLUSH
    }
}

fn wakePipe() ![2]posix.fd_t {
    var fds: [2]posix.fd_t = undefined;
    if (posix.errno(posix.system.pipe(&fds)) != .SUCCESS) return error.SystemResources;
    for (fds) |fd| {
        _ = posix.system.fcntl(fd, posix.F.SETFD, @as(usize, posix.FD_CLOEXEC));
        _ = posix.system.fcntl(fd, posix.F.SETFL, @as(usize, @as(u32, @bitCast(posix.O{ .NONBLOCK = true }))));
    }
    return fds;
}

fn writableNow(fd: posix.fd_t) bool {
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
    wait(&fds, 0) catch return false;
    return fds[0].revents & posix.POLL.OUT != 0;
}

/// `poll`, also for `/dev/tty` on macOS, where `poll` calls it invalid and only `select` works.
/// Makes only calls that are allowed in a signal handler.
fn wait(fds: []posix.pollfd, timeout_ms: i32) error{ Interrupted, WaitFailed }!void {
    switch (posix.errno(posix.system.poll(fds.ptr, @intCast(fds.len), timeout_ms))) {
        .SUCCESS => {},
        .INTR => return error.Interrupted,
        else => return error.WaitFailed,
    }
    if (!builtin.os.tag.isDarwin()) return;
    for (fds) |f| {
        if (f.revents & posix.POLL.NVAL != 0) return selectWait(fds, timeout_ms);
    }
}

/// Files with a higher number stay invalid.
const max_select_files = 1 << 16;
const FileSet = [max_select_files / 32]u32;
/// The variant of `select` that is not limited to 1,024 files.
const select = @extern(*const fn (c_int, ?*FileSet, ?*FileSet, ?*FileSet, ?*posix.timeval) callconv(.c) c_int, .{ .name = "select$DARWIN_EXTSN" });

fn selectWait(fds: []posix.pollfd, timeout_ms: i32) error{ Interrupted, WaitFailed }!void {
    var readable: FileSet = @splat(0);
    var writable: FileSet = @splat(0);
    var count: c_int = 0;
    for (fds) |f| {
        if (f.fd < 0 or f.fd >= max_select_files) return;
        const bit = @as(u32, 1) << @intCast(@mod(f.fd, 32));
        const word: usize = @intCast(@divFloor(f.fd, 32));
        if (f.events & posix.POLL.IN != 0) readable[word] |= bit;
        if (f.events & posix.POLL.OUT != 0) writable[word] |= bit;
        count = @max(count, f.fd + 1);
    }
    var limit: posix.timeval = .{ .sec = @divFloor(timeout_ms, 1000), .usec = @mod(timeout_ms, 1000) * 1000 };
    switch (posix.errno(select(count, &readable, &writable, null, if (timeout_ms < 0) null else &limit))) {
        .SUCCESS => {},
        .INTR => return error.Interrupted,
        .BADF => return, // really invalid, as `poll` said
        else => return error.WaitFailed,
    }
    for (fds) |*f| {
        const bit = @as(u32, 1) << @intCast(@mod(f.fd, 32));
        const word: usize = @intCast(@divFloor(f.fd, 32));
        f.revents = 0;
        if (readable[word] & bit != 0) f.revents |= posix.POLL.IN;
        if (writable[word] & bit != 0) f.revents |= posix.POLL.OUT;
    }
}

// ---------------------------------------------------------------- tests

const pty = @import("pty");
const Pty = pty.Pty;

test "R4: raw mode, size, wake-ups and signals; close puts everything back" {
    const p = try Pty.open(100, 30);
    defer p.close();
    const before = try p.settings();
    var handlers: [2]posix.Sigaction = undefined;
    posix.sigaction(.TERM, null, &handlers[0]);

    var t = try Tty.open(p.slave, p.slave);
    const during = try p.settings();
    try std.testing.expect(!during.lflag.ICANON and !during.lflag.ECHO and !during.lflag.ISIG);
    try std.testing.expectEqual(Size{ .cols = 100, .rows = 30 }, t.size());

    try std.testing.expect(!(try t.poll(0)).input);
    try p.write("\x03x");
    try std.testing.expect((try t.poll(10_000)).input);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("\x03x", buf[0..try t.read(&buf)]);

    t.wakeUp();
    try std.testing.expect(!(try t.poll(null)).input);
    try posix.raise(.WINCH);
    _ = try t.poll(null);
    try std.testing.expect(t.takeResized() and !t.takeResized());
    try std.testing.expect(!t.stopRequested());
    try posix.raise(.TERM);
    _ = try t.poll(null);
    try std.testing.expect(t.stopRequested());

    t.close();
    var screen: [128]u8 = undefined;
    const want = enter_text ++ leave_text;
    try std.testing.expectEqualStrings(want, try readScreen(p, &screen, want.len));
    try std.testing.expectEqual(before, try p.settings());
    posix.sigaction(.TERM, null, &handlers[1]);
    try std.testing.expectEqual(handlers[0].handler.handler, handlers[1].handler.handler);
}

test "emergencyRestore works once, and does nothing without a terminal" {
    emergencyRestore();
    const p = try Pty.open(80, 24);
    defer p.close();
    const before = try p.settings();
    var t = try Tty.open(p.slave, p.slave);
    emergencyRestore();
    try std.testing.expectEqual(before, try p.settings());
    var screen: [128]u8 = undefined;
    const want = enter_text ++ "\r\r\n" ++ leave_text; // line mode adds a \r
    try std.testing.expectEqualStrings(want, try readScreen(p, &screen, want.len));
    emergencyRestore();
    var fds = [_]posix.pollfd{.{ .fd = p.master, .events = posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(0, try posix.poll(&fds, 20));
    // What `close` does after it has put the terminal back.
    t.restoreSignals();
    for (t.wake) |fd| _ = posix.system.close(fd);
}

test "R4: emergencyRestore reaches a terminal that reads late" {
    const gpa = std.testing.allocator;
    const p = try Pty.open(80, 24);
    defer p.close();
    var t = try Tty.open(p.slave, p.slave);
    defer t.close();
    // macOS calls the terminal not writable as long as this is unread. It has room all the same.
    const frame: [512]u8 = @splat('x');
    try t.write(&frame);
    if (builtin.os.tag.isDarwin()) try std.testing.expect(!writableNow(p.slave));
    emergencyRestore();
    const out = try p.output(gpa);
    defer gpa.free(out);
    try std.testing.expectEqualStrings(enter_text ++ frame ++ "\r\r\n" ++ leave_text, out); // line mode adds a \r
}

test "R4: emergencyRestore does not wait for a terminal that never reads" {
    const child = struct {
        fn run(p: Pty) !void {
            _ = try Tty.open(p.slave, p.slave);
            try p.fill();
            emergencyRestore(); // must not hang here
        }
    };
    const gpa = std.testing.allocator;
    const p = try Pty.open(80, 24);
    defer p.close();
    const before = try p.settings();
    try std.testing.expectEqual(pty.End{ .exit = 0 }, try pty.wait(try pty.fork(child.run, .{p})));
    try std.testing.expectEqual(before, try p.settings());
    try std.testing.expect(p.blocking());
    // It finds its settings when it reads after all.
    const out = try p.output(gpa);
    defer gpa.free(out);
    try std.testing.expect(std.mem.endsWith(u8, out, leave_text));
}

/// At least `want` bytes of what was written to the terminal, when they come.
fn readScreen(p: Pty, buf: []u8, want: usize) ![]u8 {
    var n: usize = 0;
    while (n < want) {
        var fds = [_]posix.pollfd{.{ .fd = p.master, .events = posix.POLL.IN, .revents = 0 }};
        if (try posix.poll(&fds, 10_000) == 0) break;
        n += (try p.read(buf[n..])).len;
    }
    return buf[0..n];
}

test "every stop signal is a request to stop, and gets its old handler back" {
    const p = try Pty.open(0, 0);
    defer p.close();
    for (stop_signals) |sig| {
        var old: posix.Sigaction = undefined;
        posix.sigaction(sig, null, &old);
        var t = try Tty.open(p.slave, p.slave);
        // The terminal does not say its size.
        try std.testing.expectEqual(Size{ .cols = 80, .rows = 24 }, t.size());
        try std.testing.expect(!t.stopRequested());
        try posix.raise(sig);
        _ = try t.poll(null);
        try std.testing.expect(t.stopRequested());
        t.close();
        var now: posix.Sigaction = undefined;
        posix.sigaction(sig, null, &now);
        try std.testing.expectEqual(old.handler.handler, now.handler.handler);
    }
}

test "a closed terminal is gone for poll, read and write" {
    const p = try Pty.open(80, 24);
    var t = try Tty.open(p.slave, p.slave);
    _ = posix.system.close(p.master);
    const r = try t.poll(10_000);
    var buf: [8]u8 = undefined;
    try std.testing.expect(r.closed or (r.input and try t.read(&buf) == 0));
    try std.testing.expectError(error.TerminalGone, t.write("x"));
    t.close();
    _ = posix.system.close(p.slave);
}

test "read tells nothing to read now from a terminal that is gone" {
    const p = try Pty.open(80, 24);
    defer p.close();
    const fl = posix.system.fcntl(p.slave, posix.F.GETFL, @as(usize, 0));
    _ = posix.system.fcntl(p.slave, posix.F.SETFL, @as(usize, @intCast(fl)) | @as(u32, @bitCast(posix.O{ .NONBLOCK = true })));
    var t = try Tty.open(p.slave, p.slave);
    defer t.close();
    var buf: [8]u8 = undefined;
    try std.testing.expectError(error.WouldBlock, t.read(&buf));
    try p.write("x");
    try std.testing.expect((try t.poll(10_000)).input);
    try std.testing.expectEqualStrings("x", buf[0..try t.read(&buf)]);
}

test "signal handlers leave errno alone" {
    if (!builtin.link_libc) return; // no errno
    const p = try Pty.open(80, 24);
    defer p.close();
    var t = try Tty.open(p.slave, p.slave);
    defer t.close();
    // A full pipe makes the handlers' write fail.
    while (posix.errno(posix.system.write(t.wake[1], "w", 1)) == .SUCCESS) {}
    for ([_]posix.SIG{ .WINCH, .TERM }) |sig| {
        std.c._errno().* = @backingInt(posix.E.DOM);
        _ = std.c.raise(sig);
        try std.testing.expectEqual(@backingInt(posix.E.DOM), std.c._errno().*);
    }
}

/// Runs `child` many times on one terminal, sends it stop signals at a slightly later moment
/// each time, and counts the runs that left the terminal's settings changed.
fn spoiled(runs: usize, spins: usize, signals: []const posix.SIG, comptime child: anytype) !usize {
    const p = try Pty.open(80, 24);
    defer p.close();
    const flag = try pty.Flag.init();
    defer flag.deinit();
    const before = try p.settings();
    const flags = posix.system.fcntl(p.slave, posix.F.GETFL, @as(usize, 0));
    var bad: usize = 0;
    for (0..runs) |i| {
        flag.set(0);
        const pid = try pty.fork(child, .{ p, flag });
        flag.waitFor(1) catch |e| {
            _ = pty.wait(pid) catch {};
            return e;
        };
        for (0..i % 100 * spins) |_| std.atomic.spinLoopHint();
        for (signals) |sig| try posix.kill(pid, sig);
        try expectStopped(try pty.wait(pid), signals);
        if (!std.meta.eql(before, try p.settings()) or !p.blocking()) bad += 1;
        try posix.tcsetattr(p.slave, .NOW, before);
        _ = posix.system.fcntl(p.slave, posix.F.SETFL, @as(usize, @intCast(flags)));
        var buf: [256]u8 = undefined;
        while ((try p.read(&buf)).len > 0) {}
    }
    return bad;
}

/// The child closed its terminal, exited because of a second signal, or got one of `signals` when
/// its handlers were not there: before `open` or after `close`.
fn expectStopped(end: pty.End, signals: []const posix.SIG) !void {
    switch (end) {
        .exit => |code| if (code <= 1) return,
        .signal => |n| for (signals) |sig| if (n == @backingInt(sig)) return,
    }
    std.debug.print("the child ended with {any}\n", .{end});
    return error.ChildFailed;
}

test "R4: a second signal during close leaves the terminal as it was" {
    const child = struct {
        fn run(p: Pty, flag: pty.Flag) !void {
            var t = try Tty.open(p.slave, p.slave);
            try posix.raise(.TERM);
            flag.set(1);
            t.close();
        }
    };
    try std.testing.expectEqual(0, try spoiled(400, 20, &.{.TERM}, child.run));
    // A third one while the second restores.
    try std.testing.expectEqual(0, try spoiled(400, 20, &.{ .TERM, .INT, .HUP }, child.run));
}

test "R4: the terminal is put back before anything says it is" {
    // Another thread looks at the first moment when a signal would find nothing to restore.
    const Look = struct {
        p: Pty,
        ready: std.atomic.Value(bool) = .init(false),
        raw_mode: bool = false,

        fn run(l: *@This()) void {
            l.ready.store(true, .release);
            while (state.load(.acquire) != .closed) std.atomic.spinLoopHint();
            const now = l.p.settings() catch return;
            l.raw_mode = !now.lflag.ICANON;
        }
    };
    const p = try Pty.open(80, 24);
    defer p.close();
    var bad: usize = 0;
    for (0..400) |i| {
        var t = try Tty.open(p.slave, p.slave);
        var look: Look = .{ .p = p };
        const thread = try std.Thread.spawn(.{}, Look.run, .{&look});
        while (!look.ready.load(.acquire)) std.atomic.spinLoopHint();
        if (i % 2 == 0) emergencyRestore();
        t.close();
        thread.join();
        if (look.raw_mode) bad += 1;
        var buf: [256]u8 = undefined;
        while ((try p.read(&buf)).len > 0) {}
    }
    try std.testing.expectEqual(0, bad);
}

test "R4: the terminal blocks again before the flags to set back are forgotten" {
    // At that moment a second signal may end the process.
    const Look = struct {
        p: Pty,
        ready: std.atomic.Value(bool) = .init(false),
        too_soon: bool = false,

        fn run(l: *@This()) void {
            l.ready.store(true, .release);
            while (shared_flags.load(.acquire) >= 0) std.atomic.spinLoopHint();
            l.too_soon = !l.p.blocking();
        }
    };
    const p = try Pty.open(80, 24);
    defer p.close();
    var bad: usize = 0;
    for (0..400) |_| {
        stopBlocking(p.slave);
        shared_out = p.slave;
        var look: Look = .{ .p = p };
        const thread = try std.Thread.spawn(.{}, Look.run, .{&look});
        while (!look.ready.load(.acquire)) std.atomic.spinLoopHint();
        restoreFlags();
        thread.join();
        if (look.too_soon) bad += 1;
        try std.testing.expect(p.blocking());
    }
    try std.testing.expectEqual(0, bad);
}

test "R4: two signals on another thread during open leave the terminal as it was" {
    const child = struct {
        fn run(p: Pty, flag: pty.Flag) !void {
            const delay = flag.load();
            // Jobs of a script start with INT ignored. macOS then can drop one that comes at the
            // very moment when `open` sets its handler.
            posix.sigaction(.INT, &.{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 }, null);
            var ready: std.atomic.Value(bool) = .init(false);
            (try std.Thread.spawn(.{}, sendSignals, .{ &ready, delay })).detach();
            while (!ready.load(.acquire)) pty.pause();
            var t = try Tty.open(p.slave, p.slave);
            // The signals must not be lost either.
            for (0..10_000) |_| {
                // `raise` signals the thread that calls it, so this one goes on.
                if (t.stopRequested()) break;
                pty.pause();
            } else return error.SignalLost;
            t.close();
        }
        fn sendSignals(ready: *std.atomic.Value(bool), delay: u32) void {
            ready.store(true, .release);
            // As soon as `open` has begun and the handlers are there.
            while (state.load(.acquire) == .closed) std.atomic.spinLoopHint();
            var now: posix.Sigaction = undefined;
            while (true) {
                posix.sigaction(.INT, null, &now);
                if (now.handler.handler == onStop) break;
            }
            for (0..delay) |_| std.atomic.spinLoopHint();
            for ([_]posix.SIG{ .INT, .INT }) |sig| posix.raise(sig) catch {};
            while (true) pty.pause();
        }
    };
    const p = try Pty.open(80, 24);
    defer p.close();
    const flag = try pty.Flag.init();
    defer flag.deinit();
    const before = try p.settings();
    var bad: usize = 0;
    for (0..400) |i| {
        flag.set(@intCast(i));
        try expectStopped(try pty.wait(try pty.fork(child.run, .{ p, flag })), &.{.INT});
        if (!std.meta.eql(before, try p.settings())) bad += 1;
        try posix.tcsetattr(p.slave, .NOW, before);
        var buf: [256]u8 = undefined;
        while ((try p.read(&buf)).len > 0) {}
    }
    try std.testing.expectEqual(0, bad);
}

test "R1: /dev/tty works as the terminal" {
    const child = struct {
        fn run(p: Pty, flag: pty.Flag) !void {
            const low = try pty.takeTerminal(p);
            // A file number that does not fit into a standard `fd_set`.
            var limit = try posix.getrlimit(.NOFILE);
            limit.cur = @max(limit.cur, @min(limit.max, 4096));
            try posix.setrlimit(.NOFILE, limit);
            const rc = posix.system.fcntl(low, posix.F.DUPFD, @as(usize, 1500));
            if (posix.errno(rc) != .SUCCESS) return error.NoHighFile;
            const high: posix.fd_t = @intCast(rc);
            var buf: [128]u8 = undefined;
            for ([_]posix.fd_t{ low, high }) |fd| {
                var t = try Tty.open(fd, fd);
                try expect(std.meta.eql(t.size(), Size{ .cols = 100, .rows = 30 }), error.Size);
                for ([_]?u32{ 0, 20 }) |ms| try expect(std.meta.eql(try t.poll(ms), Ready{}), error.IdlePoll);
                try p.write("x");
                try expect(std.meta.eql(try t.poll(10_000), Ready{ .input = true }), error.InputPoll);
                try expect(try t.read(&buf) == 1 and buf[0] == 'x', error.Input);
                t.wakeUp();
                try expect(std.meta.eql(try t.poll(null), Ready{}), error.WakePoll);
                try expect(std.meta.eql(try t.poll(0), Ready{}), error.WakeTwice);
                try posix.raise(.WINCH);
                _ = try t.poll(null);
                try expect(t.takeResized(), error.Resize);
                emergencyRestore();
                const want = enter_text ++ "\r\r\n" ++ leave_text; // line mode adds a \r
                try expect(std.mem.eql(u8, want, try readScreen(p, &buf, want.len)), error.EmergencyText);
                t.close();
                _ = try readScreen(p, &buf, leave_text.len);
            }
            // The terminal goes away: SIGHUP, and nothing more to read.
            var t = try Tty.open(low, low);
            _ = posix.system.close(p.master);
            _ = posix.system.close(p.slave);
            flag.set(1);
            for (0..100) |_| {
                const r = try t.poll(10_000);
                if (r.closed or (r.input and try t.read(&buf) == 0)) break;
            } else return error.HangUpUnseen;
            // The signal can come a little after the end of the input.
            for (0..10_000) |_| {
                if (t.stopRequested()) break;
                pty.pause();
            } else return error.NoHangUpSignal;
            t.close();
        }
        fn expect(ok: bool, e: anyerror) !void {
            if (!ok) return e;
        }
    };
    const p = try Pty.open(100, 30);
    const flag = try pty.Flag.init();
    defer flag.deinit();
    const pid = try pty.fork(child.run, .{ p, flag });
    flag.waitFor(1) catch {};
    p.close();
    try std.testing.expectEqual(pty.End{ .exit = 0 }, try pty.wait(pid));
}

test "R4: close does not wait for the terminal to read, and drops input nobody read" {
    const p = try Pty.open(80, 24);
    defer p.close();
    var t = try Tty.open(p.slave, p.slave);
    try t.write("nobody reads this");
    try p.write("rest of a paste\n");
    try std.testing.expect((try t.poll(1000)).input);
    t.close();
    var fds = [_]posix.pollfd{.{ .fd = p.slave, .events = posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(usize, 0), try posix.poll(&fds, 0));
}

test "a process that ends can still be woken after the terminal is put back" {
    const p = try Pty.open(80, 24);
    defer p.close();
    const before = try p.settings();
    var t = try Tty.open(p.slave, p.slave);
    t.restore();
    try std.testing.expectEqual(before, try p.settings());
    t.wakeUp(); // a pipe that is still this one
    var buf: [8]u8 = undefined;
    try std.testing.expectEqualStrings("w", buf[0..try posix.read(t.wake[0], &buf)]);
    for (t.wake) |fd| _ = posix.system.close(fd);
}

test "R4: output that was cut off ends its sequence and says so to later writes" {
    const p = try Pty.open(80, 24);
    defer p.close();
    var t = try Tty.open(p.slave, p.slave);
    t.limitOutput();
    const much: [1 << 20]u8 = @splat('x');
    try std.testing.expectError(error.TerminalBusy, t.write(&much));
    var some: [512]u8 = undefined;
    while ((try p.read(&some)).len == some.len) {}
    try std.testing.expectError(error.TerminalBusy, t.write("more")); // also when there is room again
    t.recover();
    try t.write("session\r\n");
    t.close();
    const out = try p.output(std.testing.allocator);
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.endsWith(u8, out, recover_text ++ "session\r\n" ++ leave_text));
}

test "R4: close alone does not wait for a full terminal" {
    const p = try Pty.open(80, 24);
    defer p.close();
    const before = try p.settings();
    var t = try Tty.open(p.slave, p.slave);
    try p.fill();
    const began = nowMs();
    t.close(); // would hang here
    try std.testing.expect(nowMs() - began < 1500);
    try std.testing.expectEqual(before, try p.settings());
}

test "R4: a signal ends an open that a full terminal holds up, and everything is put back" {
    // In a process of its own, so that a failure leaves no open terminal to the other tests.
    const child = struct {
        fn run(p: Pty) !void {
            _ = Tty.open(p.slave, p.slave) catch |e| return if (e == error.TerminalBusy) {} else e;
            return error.NotHeldUp;
        }
    };
    const p = try Pty.open(80, 24);
    defer p.close();
    const before = try p.settings();
    try p.fill();
    const pid = try pty.fork(child.run, .{p});
    const sent = pty.signalHeldUp(p, pid, .TERM);
    try std.testing.expectEqual(pty.End{ .exit = 0 }, try pty.wait(pid));
    try sent;
    try std.testing.expectEqual(before, try p.settings());
    try std.testing.expect(p.blocking());
}

test "R4: the terminal blocks again when two threads put it back at once" {
    // As when a second signal lands on another thread while cx closes the terminal.
    const Other = struct {
        round: std.atomic.Value(u32) = .init(0),
        done: std.atomic.Value(u32) = .init(0),

        fn run(o: *@This(), rounds: u32) void {
            for (1..rounds + 1) |i| {
                while (o.round.load(.acquire) != i) std.atomic.spinLoopHint();
                emergencyRestore();
                o.done.store(@intCast(i), .release);
            }
        }
    };
    const p = try Pty.open(80, 24);
    defer p.close();
    var t = try Tty.open(p.slave, p.slave);
    defer t.close();
    const rounds = 20_000;
    var other: Other = .{};
    const thread = try std.Thread.spawn(.{}, Other.run, .{ &other, rounds });
    defer thread.join();
    var bad: usize = 0;
    var buf: [4096]u8 = undefined;
    for (1..rounds + 1) |i| {
        state.store(.open, .seq_cst);
        stopBlocking(p.slave);
        other.round.store(@intCast(i), .release);
        // Both begin at about the same time, at a slightly different one in each round.
        for (0..i % 200 * 10) |_| std.atomic.spinLoopHint();
        restoreFlags();
        while (other.done.load(.acquire) != i) std.atomic.spinLoopHint();
        if (!p.blocking()) bad += 1;
        _ = posix.system.fcntl(p.slave, posix.F.SETFL, p.slaveFlags() & ~@as(usize, pty.nonblock));
        while ((try p.read(&buf)).len > 0) {}
    }
    state.store(.open, .seq_cst); // for `close`
    try std.testing.expectEqual(0, bad);
}

test "R4: emergencyRestore does not hang when another thread makes a full terminal block" {
    // In a process of its own, which can be stopped when it hangs.
    const child = struct {
        var round: std.atomic.Value(u32) = .init(0);
        var done: std.atomic.Value(u32) = .init(0);

        fn run(p: Pty) !void {
            _ = try Tty.open(p.slave, p.slave);
            (try std.Thread.spawn(.{}, other, .{})).detach();
            const x: [1024]u8 = @splat('x');
            // Fewer rounds on a slow machine. One that hangs never ends.
            const end = nowMs() + 3000;
            for (1..5001) |i| {
                if (nowMs() > end) break;
                state.store(.open, .seq_cst);
                stopBlocking(p.slave);
                for ([_]usize{ x.len, 1 }) |n| while (posix.errno(posix.system.write(p.slave, &x, n)) == .SUCCESS) {};
                round.store(@intCast(i), .release);
                // Both begin at about the same time, at a slightly different one in each round.
                for (0..i % 200 * 10) |_| std.atomic.spinLoopHint();
                restoreFlags();
                while (done.load(.acquire) != i) std.atomic.spinLoopHint();
            }
        }
        fn other() void {
            for (1..5001) |i| {
                while (round.load(.acquire) != i) std.atomic.spinLoopHint();
                emergencyRestore();
                done.store(@intCast(i), .release);
            }
        }
    };
    const p = try Pty.open(80, 24);
    defer p.close();
    try std.testing.expectEqual(pty.End{ .exit = 0 }, try pty.wait(try pty.fork(child.run, .{p})));
    try std.testing.expect(p.blocking());
}

test "tests wait for output that comes late" {
    const gpa = std.testing.allocator;
    const p = try Pty.open(80, 24);
    defer p.close();
    const late = struct {
        fn run(fd: posix.fd_t, pieces: []const []const u8) void {
            for (pieces) |piece| {
                for (0..20) |_| pty.pause();
                _ = posix.system.write(fd, piece.ptr, piece.len);
            }
        }
    }.run;
    for ([_][]const []const u8{ &.{ "one, tw", "o" }, &.{ "one, two[end of", " output]" } }, 0..) |pieces, i| {
        const thread = try std.Thread.spawn(.{}, late, .{ p.slave, pieces });
        defer thread.join();
        const got = try p.until(gpa, if (i == 0) "two" else "output]");
        defer gpa.free(got);
        try std.testing.expect(std.mem.startsWith(u8, got, "one, two"));
    }
    // All of it and nothing else, also more than the terminal holds at once.
    try p.fill();
    const full = try p.output(gpa);
    defer gpa.free(full);
    try std.testing.expect(full.len > 100 and std.mem.allEqual(u8, full, 'x'));
    const nothing = try p.output(gpa);
    defer gpa.free(nothing);
    try std.testing.expectEqualStrings("", nothing);
}
