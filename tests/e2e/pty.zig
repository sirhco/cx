//! A pseudo-terminal for tests. Needs no libc on Linux; macOS programs always have it.
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;

const darwin = struct {
    extern "c" fn posix_openpt(flags: c_int) c_int;
    extern "c" fn grantpt(fd: c_int) c_int;
    extern "c" fn unlockpt(fd: c_int) c_int;
    extern "c" fn ptsname(fd: c_int) ?[*:0]u8;
};
const set_size: c_ulong = if (builtin.os.tag == .linux) 0x5414 else 0x80087467;

pub const Pty = struct {
    /// The test's end. Non-blocking.
    master: posix.fd_t,
    /// The program's end.
    slave: posix.fd_t,

    pub fn open(cols: u16, rows: u16) !Pty {
        const flags: posix.O = .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true };
        var name_buf: [32]u8 = undefined;
        var master: posix.fd_t = undefined;
        const name: [*:0]const u8 = if (builtin.os.tag == .linux) name: {
            master = try posix.openatZ(posix.AT.FDCWD, "/dev/ptmx", flags, 0);
            var unlock: c_int = 0;
            var n: c_uint = 0;
            if (posix.errno(std.os.linux.ioctl(master, std.os.linux.T.IOCSPTLCK, @intFromPtr(&unlock))) != .SUCCESS) return error.PtyUnavailable;
            if (posix.errno(std.os.linux.ioctl(master, std.os.linux.T.IOCGPTN, @intFromPtr(&n))) != .SUCCESS) return error.PtyUnavailable;
            break :name try std.fmt.bufPrintSentinel(&name_buf, "/dev/pts/{d}", .{n}, 0);
        } else name: {
            master = darwin.posix_openpt(@bitCast(flags));
            if (master < 0 or darwin.grantpt(master) != 0 or darwin.unlockpt(master) != 0) return error.PtyUnavailable;
            break :name darwin.ptsname(master) orelse return error.PtyUnavailable;
        };
        const p: Pty = .{ .master = master, .slave = try posix.openatZ(posix.AT.FDCWD, name, flags, 0) };
        const fl = posix.system.fcntl(master, posix.F.GETFL, @as(usize, 0));
        if (posix.errno(posix.system.fcntl(master, posix.F.SETFL, @as(usize, @intCast(fl)) | @as(u32, @bitCast(posix.O{ .NONBLOCK = true })))) != .SUCCESS) return error.PtyUnavailable;
        try p.resize(cols, rows);
        return p;
    }

    pub fn close(p: Pty) void {
        _ = posix.system.close(p.master);
        _ = posix.system.close(p.slave);
    }

    /// Does not signal anyone: the program is not in the terminal's session.
    pub fn resize(p: Pty, cols: u16, rows: u16) !void {
        var ws: posix.winsize = .{ .row = rows, .col = cols, .xpixel = 0, .ypixel = 0 };
        const rc = if (builtin.os.tag == .linux) std.os.linux.ioctl(p.master, set_size, @intFromPtr(&ws)) else std.c.ioctl(p.master, @bitCast(@as(c_uint, set_size)), &ws);
        if (posix.errno(rc) != .SUCCESS) return error.PtyUnavailable;
    }

    /// What the program wrote; empty when there is nothing now.
    pub fn read(p: Pty, buf: []u8) ![]u8 {
        // After the program has ended, Linux reports an error instead of the end.
        const n = posix.read(p.master, buf) catch |e| switch (e) {
            error.WouldBlock, error.InputOutput => return buf[0..0],
            else => return e,
        };
        return buf[0..n];
    }

    /// Types `bytes`.
    pub fn write(p: Pty, bytes: []const u8) !void {
        var left = bytes;
        while (left.len > 0) {
            const rc = posix.system.write(p.master, left.ptr, left.len);
            switch (posix.errno(rc)) {
                .SUCCESS => left = left[@intCast(rc)..],
                .INTR => {},
                .AGAIN => {
                    var fds = [_]posix.pollfd{.{ .fd = p.master, .events = posix.POLL.OUT, .revents = 0 }};
                    if (try posix.poll(&fds, 10_000) == 0) return error.PtyFull;
                },
                else => return error.PtyClosed,
            }
        }
    }

    /// The terminal's settings, without the bit that the macOS driver sets by itself when it
    /// goes back to reading lines.
    pub fn settings(p: Pty) !posix.termios {
        var t = try posix.tcgetattr(p.slave);
        t.lflag.PENDIN = false;
        return t;
    }
};

/// Runs `child(args)` in a forked process, which then exits with 0, or 99 when it failed. The
/// child may take signals and terminals that the test program itself must not.
pub fn fork(comptime child: anytype, args: anytype) !posix.pid_t {
    const rc = if (builtin.os.tag == .linux) std.os.linux.fork() else std.c.fork();
    if (posix.errno(rc) != .SUCCESS) return error.ForkFailed;
    if (rc != 0) return @intCast(rc);
    @call(.auto, child, args) catch |e| {
        std.debug.print("child process: {t}\n", .{e});
        exit(99);
    };
    exit(0);
}

fn exit(code: u8) noreturn {
    if (builtin.link_libc) std.c._exit(code);
    std.process.exit(code);
}

pub const End = union(enum) { exit: u8, signal: u32 };

/// How the child ended. One that still runs after 20 seconds is stopped, and an error.
pub fn wait(pid: posix.pid_t) !End {
    for (0..20_000) |_| {
        var status: if (builtin.os.tag == .linux) i32 else c_int = 0;
        const rc = posix.system.waitpid(pid, &status, posix.W.NOHANG);
        if (posix.errno(rc) != .SUCCESS) return error.WaitFailed;
        if (rc != 0) {
            const s: u32 = @bitCast(status);
            return if (s & 0x7f == 0) .{ .exit = @truncate(s >> 8) } else .{ .signal = s & 0x7f };
        }
        pause();
    }
    _ = posix.system.kill(pid, .KILL);
    var status: if (builtin.os.tag == .linux) i32 else c_int = 0;
    _ = posix.system.waitpid(pid, &status, 0);
    return error.ChildHangs;
}

/// A millisecond.
pub fn pause() void {
    var none: [0]posix.pollfd = .{};
    _ = posix.system.poll(&none, 0, 1);
}

/// A number that a test and its child processes share.
pub const Flag = struct {
    page: []align(std.heap.page_size_min) u8,

    pub fn init() !Flag {
        return .{ .page = try posix.mmap(null, std.heap.page_size_min, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .ANONYMOUS = true }, -1, 0) };
    }
    pub fn deinit(f: Flag) void {
        posix.munmap(f.page);
    }
    pub fn set(f: Flag, v: u32) void {
        f.value().store(v, .release);
    }
    pub fn load(f: Flag) u32 {
        return f.value().load(.acquire);
    }
    /// Spins at first, so that the caller goes on within a microsecond.
    pub fn waitFor(f: Flag, v: u32) !void {
        for (0..1_000_000) |_| {
            if (f.load() == v) return;
            std.atomic.spinLoopHint();
        }
        for (0..10_000) |_| {
            if (f.load() == v) return;
            pause();
        }
        return error.FlagNeverSet;
    }
    fn value(f: Flag) *std.atomic.Value(u32) {
        return @ptrCast(f.page.ptr);
    }
};

/// For a child process: makes `p` its controlling terminal and returns a new `/dev/tty`.
pub fn takeTerminal(p: Pty) !posix.fd_t {
    if (posix.errno(posix.system.setsid()) != .SUCCESS) return error.PtyUnavailable;
    const rc = if (builtin.os.tag == .linux)
        std.os.linux.ioctl(p.slave, std.os.linux.T.IOCSCTTY, 0)
    else
        std.c.ioctl(p.slave, 0x20007461, @as(c_int, 0));
    if (posix.errno(rc) != .SUCCESS) return error.PtyUnavailable;
    return posix.openatZ(posix.AT.FDCWD, "/dev/tty", .{ .ACCMODE = .RDWR }, 0);
}
