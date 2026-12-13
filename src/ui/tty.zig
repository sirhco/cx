//! The terminal: raw mode, size, input, signals, and putting everything back.
//!
//! One `Tty` at a time, because signal handlers and the panic hook must find it. A first SIGINT,
//! SIGTERM or SIGHUP only sets `stopRequested`; a second one restores the terminal and exits.
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

pub const Size = struct { cols: u16, rows: u16 };
pub const Ready = struct { input: bool = false, closed: bool = false };

const enter_text = "\x1b[?2004h";
/// End of a synchronized update, paste mode off, default style, cursor shown.
const leave_text = "\x1b[?2026l\x1b[?2004l\x1b[0m\x1b[?25h";

const stop_signals = [_]posix.SIG{ .INT, .TERM, .HUP };

/// What the handlers need. `active` is set last and cleared first.
var active: std.atomic.Value(bool) = .init(false);
var shared_in: posix.fd_t = undefined;
var shared_out: posix.fd_t = undefined;
var shared_wake: posix.fd_t = undefined;
var shared_settings: posix.termios = undefined;
var stop_count: std.atomic.Value(u8) = .init(0);
var resized: std.atomic.Value(bool) = .init(false);

pub const Tty = struct {
    in: posix.fd_t,
    out: posix.fd_t,
    /// Anything written to `wake[1]` ends a `poll`. Both ends are non-blocking.
    wake: [2]posix.fd_t,
    old_actions: [stop_signals.len + 1]posix.Sigaction,

    /// Switches the terminal to raw mode and pastes on.
    pub fn open(in: posix.fd_t, out: posix.fd_t) !Tty {
        std.debug.assert(!active.load(.acquire));
        shared_settings = try posix.tcgetattr(in);
        var t: Tty = .{ .in = in, .out = out, .wake = try wakePipe(), .old_actions = undefined };
        errdefer for (t.wake) |fd| {
            _ = posix.system.close(fd);
        };
        shared_in = in;
        shared_out = out;
        shared_wake = t.wake[1];
        stop_count.store(0, .monotonic);
        resized.store(false, .monotonic);
        active.store(true, .release);
        errdefer active.store(false, .release);
        const stop: posix.Sigaction = .{ .handler = .{ .handler = onStop }, .mask = posix.sigemptyset(), .flags = 0 };
        for (stop_signals, t.old_actions[0..stop_signals.len]) |sig, *old| posix.sigaction(sig, &stop, old);
        const winch: posix.Sigaction = .{ .handler = .{ .handler = onResize }, .mask = posix.sigemptyset(), .flags = posix.SA.RESTART };
        posix.sigaction(.WINCH, &winch, &t.old_actions[stop_signals.len]);
        errdefer t.restoreSignals();
        try posix.tcsetattr(in, .NOW, raw(shared_settings));
        errdefer posix.tcsetattr(in, .NOW, shared_settings) catch {};
        try t.write(enter_text);
        return t;
    }

    /// Puts the terminal and the signal handlers back. Input that nobody read is dropped, so
    /// that the rest of a paste does not reach the shell.
    pub fn close(t: *Tty) void {
        t.write(leave_text) catch {};
        active.store(false, .release);
        // Not `.FLUSH`: it waits until the terminal has read all output, which may be never.
        dropInput(t.in);
        posix.tcsetattr(t.in, .NOW, shared_settings) catch {};
        t.restoreSignals();
        for (t.wake) |fd| _ = posix.system.close(fd);
        t.* = undefined;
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
        _ = try posix.poll(&fds, if (timeout_ms) |ms| std.math.lossyCast(i32, ms) else -1);
        if (fds[1].revents != 0) {
            var buf: [64]u8 = undefined;
            while ((posix.read(t.wake[0], &buf) catch 0) == buf.len) {}
        }
        const r = fds[0].revents;
        const input = r & posix.POLL.IN != 0;
        return .{ .input = input, .closed = !input and r & (posix.POLL.HUP | posix.POLL.ERR | posix.POLL.NVAL) != 0 };
    }

    /// Only after `poll` reported input. 0: the terminal is gone.
    pub fn read(t: *Tty, buf: []u8) usize {
        return posix.read(t.in, buf) catch 0;
    }

    pub fn write(t: *Tty, bytes: []const u8) error{TerminalGone}!void {
        return writeAll(t.out, bytes);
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
        return stop_count.load(.acquire) > 0;
    }
};

/// Both are terminals, and one that understands more than text.
pub fn usable(io: std.Io, env: *const std.process.Environ.Map) bool {
    const term = env.get("TERM") orelse return false;
    if (term.len == 0 or std.mem.eql(u8, term, "dumb")) return false;
    const in = std.Io.File.stdin().isTty(io) catch false;
    return in and (std.Io.File.stdout().isTty(io) catch false);
}

/// For the panic hook and the second signal: never blocks, allocates or fails.
pub fn emergencyRestore() void {
    if (!active.swap(false, .acq_rel)) return;
    _ = posix.system.tcsetattr(shared_in, .NOW, &shared_settings);
    var fds = [_]posix.pollfd{.{ .fd = shared_out, .events = posix.POLL.OUT, .revents = 0 }};
    if (posix.errno(posix.system.poll(&fds, fds.len, 0)) == .SUCCESS and fds[0].revents & posix.POLL.OUT != 0)
        _ = posix.system.write(shared_out, "\r\n" ++ leave_text, leave_text.len + 2);
}

fn onStop(_: posix.SIG) callconv(.c) void {
    if (stop_count.fetchAdd(1, .acq_rel) > 0) {
        emergencyRestore();
        if (builtin.link_libc) std.c._exit(1);
        std.process.exit(1);
    }
    wakeFd(shared_wake);
}

fn onResize(_: posix.SIG) callconv(.c) void {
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
    const in_queue = 0; // TCIFLUSH on Linux
    if (builtin.os.tag == .linux) {
        _ = std.os.linux.ioctl(fd, 0x540b, in_queue); // TCFLSH
    } else {
        var which: c_int = 1; // FREAD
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

fn writeAll(fd: posix.fd_t, bytes: []const u8) error{TerminalGone}!void {
    var left = bytes;
    while (left.len > 0) {
        const rc = posix.system.write(fd, left.ptr, left.len);
        switch (posix.errno(rc)) {
            .SUCCESS => left = left[@intCast(rc)..],
            .INTR => {},
            .AGAIN => {
                var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.OUT, .revents = 0 }};
                _ = posix.poll(&fds, -1) catch return error.TerminalGone;
            },
            else => return error.TerminalGone,
        }
    }
}

// ---------------------------------------------------------------- tests

const Pty = @import("pty").Pty;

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
    try std.testing.expectEqualStrings("\x03x", buf[0..t.read(&buf)]);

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
    var n: usize = 0;
    while (n < want.len) { // Linux may give one write at a time
        var fds = [_]posix.pollfd{.{ .fd = p.master, .events = posix.POLL.IN, .revents = 0 }};
        if (try posix.poll(&fds, 10_000) == 0) break;
        n += (try p.read(screen[n..])).len;
    }
    try std.testing.expectEqualStrings(want, screen[0..n]);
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
    t.restoreSignals();
    for (t.wake) |fd| _ = posix.system.close(fd);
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
