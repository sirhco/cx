//! C1 R6 (D4): starts a command in a session of its own (`setsid`), so it has no controlling
//! terminal: a program in it that opens `/dev/tty` gets ENXIO at once. `std.process.spawn`
//! cannot call `setsid`, so this is cx's own fork and exec, one path for macOS and Linux.
//!
//! Before the fork everything is made: argv, envp, the cwd path, the pipes, `/dev/null` and the
//! error pipe, all close-on-exec. Every signal is blocked on the calling thread across the fork
//! (cx's handlers end every command, `process.endNow`), so the child cannot run one before it
//! has set every catchable signal to its default and emptied its mask. The child then makes only
//! system calls: `setsid`, `chdir` or `fchdir`, `dup2`, `execve` (with its own `PATH` search in
//! a stack buffer). On a failure it writes its errno and step to the error pipe and `_exit(127)`.
//! The parent reads that pipe until its end: bytes mean the start failed (the child is reaped
//! and its errno mapped as `std.process.spawn` maps it); the end means `execve` succeeded.
//! `fork`, not `vfork`: the parent's stack is never shared.
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const linux = std.os.linux;
const Io = std.Io;
const Threaded = Io.Threaded;
const Child = std.process.Child;
const SpawnError = std.process.SpawnError;

/// The child's step that failed, written to the error pipe after its errno.
const Step = enum(u32) { setsid, chdir, fchdir, dup2, execve };

/// What the child does with one of its standard streams.
const Stdio = union(enum) { keep, close, dup: posix.fd_t };

const Cwd = union(enum) { inherit, path: [*:0]const u8, dir: posix.fd_t };

/// Everything the child uses, made before the fork.
const Plan = struct {
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    /// Where a command name without a `/` is looked for.
    path_env: []const u8,
    cwd: Cwd,
    stdio: [3]Stdio,
    default_action: posix.Sigaction,
    no_signals: posix.sigset_t,
    /// The error pipe's write end.
    report: posix.fd_t,
};

/// Tests: how many times `spawn` called `fork`.
pub var forks: std.atomic.Value(usize) = .init(0);

const no_pipe: [2]posix.fd_t = .{ -1, -1 };

/// `std.process.spawn` for `shared.process.Command` with `new_session`: the same `Child`, the
/// same errors. Needs `options.environ_map`; `options.pgid` is not used (`setsid` makes the
/// child the leader of its group and its session). The `PATH` of `environ_map` (else std's
/// default) is searched for a name without a `/`. argv, envp and the cwd path are made in an
/// arena over `gpa` and freed before it returns.
pub fn spawn(gpa: std.mem.Allocator, io: Io, options: std.process.SpawnOptions) SpawnError!Child {
    // Only what `shared.process` uses.
    std.debug.assert(options.exe == .detect and options.expand_arg0 == .no_expand);
    std.debug.assert(options.progress_node.index == .none and !options.start_suspended);
    std.debug.assert(options.inherit_dirs.len == 0 and options.inherit_files.len == 0);
    std.debug.assert(options.uid == null and options.gid == null);
    std.debug.assert(options.argv.len > 0);
    const env = options.environ_map.?;

    // Freed when `spawn` returns; the child uses its copy until `execve`.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const argv = try arena.allocSentinel(?[*:0]const u8, options.argv.len, null);
    for (options.argv, argv) |arg, *out| out.* = (try arena.dupeSentinel(u8, arg, 0)).ptr;
    const envp = try env.createPosixBlock(arena, .{});
    const cwd: Cwd = switch (options.cwd) {
        .inherit => .inherit,
        .path => |path| .{ .path = (try arena.dupeSentinel(u8, path, 0)).ptr },
        // As std's `fchdir`: `Dir.cwd()` is no handle, and means the current folder.
        .dir => |d| if (d.handle == posix.AT.FDCWD) .inherit else .{ .dir = d.handle },
    };

    const kinds = [3]std.process.SpawnOptions.StdIo{ options.stdin, options.stdout, options.stderr };
    // Both ends of each pipe; what is still open when `spawn` returns is closed.
    var pipes: [3][2]posix.fd_t = .{ no_pipe, no_pipe, no_pipe };
    defer for (&pipes) |*p| {
        closeOpen(&p[0]);
        closeOpen(&p[1]);
    };
    for (kinds, &pipes) |k, *p| if (k == .pipe) {
        p.* = try Threaded.pipe2(.{ .CLOEXEC = true });
    };
    const null_file: ?Io.File = for (kinds) |k| {
        if (k == .ignore) break try Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .read_write });
    } else null;
    defer if (null_file) |f| f.close(io);
    var stdio: [3]Stdio = undefined;
    for (kinds, pipes, &stdio, 0..) |k, p, *s, i| s.* = switch (k) {
        .inherit => .keep,
        .close => .close,
        .ignore => .{ .dup = null_file.?.handle },
        .file => |f| .{ .dup = f.handle },
        // The child reads stdin's read end and writes the others' write ends.
        .pipe => .{ .dup = if (i == 0) p[0] else p[1] },
    };
    var report = try Threaded.pipe2(.{ .CLOEXEC = true });
    defer closeOpen(&report[0]);
    defer closeOpen(&report[1]);

    const plan: Plan = .{
        .argv = argv.ptr,
        .envp = envp.slice.ptr,
        .path_env = env.get("PATH") orelse Threaded.default_PATH,
        .cwd = cwd,
        .stdio = stdio,
        .default_action = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 },
        .no_signals = posix.sigemptyset(),
        .report = report[1],
    };

    const all_signals = posix.sigfillset();
    var saved: posix.sigset_t = undefined;
    threadMask(posix.SIG.BLOCK, &all_signals, &saved);
    if (builtin.is_test) _ = forks.fetchAdd(1, .monotonic);
    const rc = posix.system.fork();
    if (rc == 0) child(&plan);
    // The parent, also when `fork` failed.
    var ignored: posix.sigset_t = undefined;
    threadMask(posix.SIG.SETMASK, &saved, &ignored);
    switch (posix.errno(rc)) {
        .SUCCESS => {},
        .AGAIN, .NOMEM => return error.SystemResources,
        .NOSYS => return error.OperationUnsupported,
        else => |e| return posix.unexpectedErrno(e),
    }
    const pid: posix.pid_t = @intCast(rc);
    // Only the child holds the write end now, so its `execve` or `_exit` ends the pipe.
    closeOpen(&report[1]);
    closeOpen(&pipes[0][0]);
    closeOpen(&pipes[1][1]);
    closeOpen(&pipes[2][1]);
    var msg: [8]u8 = undefined;
    const got = readReport(report[0], &msg);
    if (got > 0) {
        reap(pid);
        if (got < msg.len) return error.Unexpected;
        const step = std.mem.readInt(u32, msg[4..8], .little);
        if (step > @backingInt(Step.execve)) return error.Unexpected;
        const e: posix.E = @fromBackingInt(@intCast(std.mem.readInt(u32, msg[0..4], .little)));
        return startError(@fromBackingInt(step), e);
    }
    return .{
        .id = pid,
        .thread_handle = {},
        .stdin = takeEnd(&pipes[0][1]),
        .stdout = takeEnd(&pipes[1][0]),
        .stderr = takeEnd(&pipes[2][0]),
        .request_resource_usage_statistics = false,
    };
}

/// The calling thread's signal mask: `rt_sigprocmask` on Linux (per thread, no libc),
/// `pthread_sigmask` with libc (macOS), where `sigprocmask` in a threaded process is unspecified.
fn threadMask(comptime how: comptime_int, set: *const posix.sigset_t, old: *posix.sigset_t) void {
    if (builtin.link_libc) _ = std.c.pthread_sigmask(how, set, old) else _ = linux.sigprocmask(how, set, old);
}

/// The child, from `fork` to `execve`: system calls only, nothing allocated, no lock taken.
fn child(plan: *const Plan) noreturn {
    // Every signal is blocked (the parent blocked them for the fork), so no cx handler runs
    // before every catchable one is back to its default.
    var sig: u32 = 1;
    while (sig < posix.NSIG) : (sig += 1) {
        if (sig == @backingInt(posix.SIG.KILL) or sig == @backingInt(posix.SIG.STOP)) continue;
        _ = posix.system.sigaction(@fromBackingInt(sig), &plan.default_action, null);
    }
    var ignored: posix.sigset_t = undefined;
    threadMask(posix.SIG.SETMASK, &plan.no_signals, &ignored);
    check(plan.report, .setsid, posix.system.setsid());
    // Before the `dup2`s: a `.dir` handle can be 0, 1 or 2.
    switch (plan.cwd) {
        .inherit => {},
        .path => |path| check(plan.report, .chdir, posix.system.chdir(path)),
        .dir => |fd| check(plan.report, .fchdir, posix.system.fchdir(fd)),
    }
    for (plan.stdio, 0..) |s, i| {
        const to: posix.fd_t = @intCast(i);
        switch (s) {
            .keep => {},
            .close => _ = posix.system.close(to),
            .dup => |from| while (true) {
                const e = posix.errno(posix.system.dup2(from, to));
                switch (e) {
                    .SUCCESS => break,
                    .BUSY, .INTR => {},
                    else => fail(plan.report, .dup2, e),
                }
            },
        }
    }
    exec(plan);
}

fn check(report: posix.fd_t, step: Step, rc: anytype) void {
    const e = posix.errno(rc);
    if (e != .SUCCESS) fail(report, step, e);
}

/// `argv[0]` by std's `.detect` rule: with a `/` it is a path; else each folder of `PATH` in
/// turn, keeping EACCES over ENOENT and ENOTDIR as std's `posixExec` does; any other error
/// ends the search.
fn exec(plan: *const Plan) noreturn {
    const name = std.mem.span(plan.argv[0].?);
    if (std.mem.indexOfScalar(u8, name, '/') != null)
        fail(plan.report, .execve, posix.errno(posix.system.execve(plan.argv[0].?, plan.argv, plan.envp)));
    var buf: [posix.PATH_MAX]u8 = undefined;
    var kept: posix.E = .NOENT;
    var it = std.mem.tokenizeScalar(u8, plan.path_env, ':');
    while (it.next()) |dir| {
        const len = dir.len + 1 + name.len;
        if (len + 1 > buf.len) fail(plan.report, .execve, .NAMETOOLONG);
        @memcpy(buf[0..dir.len], dir);
        buf[dir.len] = '/';
        @memcpy(buf[dir.len + 1 ..][0..name.len], name);
        buf[len] = 0;
        const e = posix.errno(posix.system.execve(buf[0..len :0].ptr, plan.argv, plan.envp));
        switch (e) {
            .ACCES => kept = .ACCES,
            .NOENT, .NOTDIR => if (kept != .ACCES) {
                kept = e;
            },
            else => fail(plan.report, .execve, e),
        }
    }
    fail(plan.report, .execve, kept);
}

/// Writes the errno and the step to the error pipe and ends the child with 127.
fn fail(report: posix.fd_t, step: Step, e: posix.E) noreturn {
    var msg: [8]u8 = undefined;
    std.mem.writeInt(u32, msg[0..4], @backingInt(e), .little);
    std.mem.writeInt(u32, msg[4..8], @backingInt(step), .little);
    _ = posix.system.write(report, &msg, msg.len);
    if (builtin.link_libc) std.c._exit(127) else linux.exit_group(127);
}

/// Reads the child's report until it is whole or the pipe ends; the bytes read. A read error
/// counts as the end: as std, the child is then taken to be running.
fn readReport(fd: posix.fd_t, buf: *[8]u8) usize {
    var n: usize = 0;
    while (n < buf.len) {
        const rc = posix.system.read(fd, buf[n..].ptr, buf.len - n);
        switch (posix.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) break;
                n += @intCast(rc);
            },
            .INTR => {},
            else => break,
        }
    }
    return n;
}

/// Waits for a child that failed to start, so it is no zombie.
fn reap(pid: posix.pid_t) void {
    while (true) {
        var status: if (builtin.os.tag == .linux) i32 else c_int = 0;
        if (posix.errno(posix.system.waitpid(pid, &status, 0)) != .INTR) return;
    }
}

/// The errors `std.process.spawn` gives for the same errno at the same step.
fn startError(step: Step, e: posix.E) SpawnError {
    return switch (step) {
        .setsid => switch (e) {
            .PERM => error.PermissionDenied,
            else => error.Unexpected,
        },
        .chdir => switch (e) {
            .ACCES => error.AccessDenied,
            .IO => error.FileSystem,
            .LOOP => error.SymLinkLoop,
            .NAMETOOLONG => error.NameTooLong,
            .NOENT => error.FileNotFound,
            .NOMEM => error.SystemResources,
            .NOTDIR => error.NotDir,
            .ILSEQ => error.BadPathName,
            else => error.Unexpected,
        },
        .fchdir => switch (e) {
            .ACCES => error.AccessDenied,
            .NOTDIR => error.NotDir,
            .IO => error.FileSystem,
            else => error.Unexpected,
        },
        .dup2 => switch (e) {
            .MFILE => error.ProcessFdQuotaExceeded,
            .NOMEM => error.SystemResources,
            else => error.Unexpected,
        },
        .execve => execveError(e),
    };
}

/// std's `posixExecveat` switch (`Io/Threaded.zig`).
fn execveError(e: posix.E) SpawnError {
    return switch (e) {
        .@"2BIG", .NOMEM => error.SystemResources,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NAMETOOLONG => error.NameTooLong,
        .NFILE => error.SystemFdQuotaExceeded,
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .INVAL, .NOEXEC => error.InvalidExe,
        .IO, .LOOP => error.FileSystem,
        .ISDIR => error.IsDir,
        .NOENT => error.FileNotFound,
        .NOTDIR => error.NotDir,
        .TXTBSY => error.FileBusy,
        else => switch (builtin.os.tag) {
            .linux => switch (e) {
                .LIBBAD => error.InvalidExe,
                else => error.Unexpected,
            },
            .macos => switch (e) {
                .BADEXEC, .BADARCH => error.InvalidExe,
                else => error.Unexpected,
            },
            else => error.Unexpected,
        },
    };
}

fn closeOpen(fd: *posix.fd_t) void {
    if (fd.* < 0) return;
    Threaded.closeFd(fd.*);
    fd.* = -1;
}

/// The parent's end of a pipe, for the `Child`; the pipe is no longer closed by `spawn`.
fn takeEnd(fd: *posix.fd_t) ?Io.File {
    if (fd.* < 0) return null;
    defer fd.* = -1;
    return .{ .handle = fd.*, .flags = .{ .nonblocking = false } };
}
