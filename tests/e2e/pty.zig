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

/// About this many milliseconds, `until` and `output` wait.
const wait_ms = 10_000;
pub const nonblock: u32 = @bitCast(posix.O{ .NONBLOCK = true });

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

    const end_mark = "[end of output]";

    /// All that the program wrote and nobody read yet. For when it writes nothing now. Linux
    /// hands output over a moment after it was written, so this writes a mark after it and
    /// reads until that has come. `gpa` owns the result.
    pub fn output(p: Pty, gpa: std.mem.Allocator) ![]u8 {
        var all: std.ArrayList(u8) = .empty;
        errdefer all.deinit(gpa);
        var mark: []const u8 = end_mark;
        for (0..wait_ms) |_| {
            // Byte by byte, because a full terminal gets room only by the reading below.
            var fds = [_]posix.pollfd{.{ .fd = p.slave, .events = posix.POLL.OUT, .revents = 0 }};
            while (mark.len > 0 and try posix.poll(&fds, 0) > 0) {
                if (posix.system.write(p.slave, mark.ptr, 1) == 1) mark = mark[1..];
            }
            try p.readAll(gpa, &all);
            if (std.mem.endsWith(u8, all.items, end_mark)) {
                all.shrinkRetainingCapacity(all.items.len - end_mark.len);
                return all.toOwnedSlice(gpa);
            }
            pause();
        }
        return error.OutputMissing;
    }

    /// What the program wrote, once `text` has come. `gpa` owns the result.
    pub fn until(p: Pty, gpa: std.mem.Allocator, text: []const u8) ![]u8 {
        var all: std.ArrayList(u8) = .empty;
        errdefer all.deinit(gpa);
        for (0..wait_ms) |_| {
            try p.readAll(gpa, &all);
            if (std.mem.indexOf(u8, all.items, text) != null) return all.toOwnedSlice(gpa);
            pause();
        }
        std.debug.print("never written: {s}\n", .{text});
        return error.OutputMissing;
    }

    fn readAll(p: Pty, gpa: std.mem.Allocator, all: *std.ArrayList(u8)) !void {
        while (true) {
            const got = try p.read(try all.addManyAsSlice(gpa, 4096));
            all.shrinkRetainingCapacity(all.items.len - 4096 + got.len);
            if (got.len == 0) return;
        }
    }

    /// Writes until the terminal has had no room for a while: Linux makes some a moment later.
    /// In raw mode, which Linux lets write a little more after a program in line mode has found
    /// the terminal full.
    pub fn fill(p: Pty) !void {
        const was = try posix.tcgetattr(p.slave);
        var raw = was;
        raw.oflag.OPOST = false;
        try posix.tcsetattr(p.slave, .NOW, raw);
        defer posix.tcsetattr(p.slave, .NOW, was) catch {};
        const before = p.slaveFlags();
        _ = posix.system.fcntl(p.slave, posix.F.SETFL, before | nonblock);
        defer _ = posix.system.fcntl(p.slave, posix.F.SETFL, before);
        const x: [1024]u8 = @splat('x');
        var full: usize = 0;
        for (0..100_000) |_| {
            if (posix.errno(posix.system.write(p.slave, &x, x.len)) == .SUCCESS or posix.errno(posix.system.write(p.slave, &x, 1)) == .SUCCESS) {
                full = 0;
                continue;
            }
            full += 1;
            if (full == 30) return;
            pause();
        }
        return error.NeverFull;
    }

    /// Whether the program's end blocks, which everyone who has it open shares. (Not all flags:
    /// macOS also says there whether anything was written.)
    pub fn blocking(p: Pty) bool {
        return p.slaveFlags() & nonblock == 0;
    }

    pub fn slaveFlags(p: Pty) usize {
        return @intCast(posix.system.fcntl(p.slave, posix.F.GETFL, @as(usize, 0)));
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

/// For a child that opens a terminal without room: sends `sig` once it waits in its first write.
/// If it never gets there, the caller's `wait` still ends it.
pub fn signalHeldUp(p: Pty, pid: posix.pid_t, sig: posix.SIG) !void {
    for (0..10_000) |_| {
        // The handlers are there before raw mode, and nothing but that write comes after it.
        if (!(try p.settings()).lflag.ICANON) break;
        pause();
    } else return error.NeverRaw;
    for (0..100) |_| pause();
    try posix.kill(pid, sig);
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
