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
