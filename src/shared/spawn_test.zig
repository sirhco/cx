//! C1 R6: `Command.spawn` with `new_session`, and `run`/`runSplit` with it.
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const process = @import("process.zig");
const spawn = @import("spawn.zig");
const Command = process.Command;
const Child = std.process.Child;

const io = std.testing.io;
const gpa = std.testing.allocator;
const new: Command.Extra = .{ .new_session = true, .gpa = std.testing.allocator };

const darwin = struct {
    extern "c" fn getsid(pid: posix.pid_t) posix.pid_t;
    extern "c" fn getpgid(pid: posix.pid_t) posix.pid_t;
};

fn sessionOf(pid: posix.pid_t) posix.pid_t {
    return if (builtin.os.tag == .linux) @intCast(std.os.linux.getsid(pid)) else darwin.getsid(pid);
}

fn groupOf(pid: posix.pid_t) posix.pid_t {
    return if (builtin.os.tag == .linux) @intCast(std.os.linux.getpgid(pid)) else darwin.getpgid(pid);
}

fn testEnv() !std.process.Environ.Map {
    var env: std.process.Environ.Map = .init(gpa);
    errdefer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    return env;
}

/// Waits up to 2 s for `pid` to be gone; a killed process can stay a zombie for a moment.
fn expectGone(pid: posix.pid_t) !void {
    for (0..100) |_| {
        posix.kill(pid, @fromBackingInt(@intCast(0))) catch |err| switch (err) {
            error.ProcessNotFound => return,
            else => |e| return e,
        };
        try io.sleep(.fromMilliseconds(20), .awake);
    }
    return error.ProcessStillRunning;
}

fn firstLinePid(output: []const u8) !posix.pid_t {
    return std.fmt.parseInt(posix.pid_t, std.mem.sliceTo(output, '\n'), 10);
}

/// The pid in `dir/name`, once a whole line is there.
fn waitPid(dir: std.Io.Dir, name: []const u8) !posix.pid_t {
    var buf: [32]u8 = undefined;
    for (0..250) |_| {
        if (dir.readFile(io, name, &buf)) |got| {
            if (std.mem.indexOfScalar(u8, got, '\n')) |end| return std.fmt.parseInt(posix.pid_t, got[0..end], 10);
        } else |_| {}
        try io.sleep(.fromMilliseconds(20), .awake);
    }
    return error.NoPidFile;
}

fn sleeper(env: *const std.process.Environ.Map) std.process.SpawnOptions {
    return .{ .argv = &.{ "/bin/sleep", "30" }, .environ_map = env, .pgid = 0 };
}

test "C1 R6: with new_session the command leads a session and a group of its own; without, it stays in cx's session" {
    var env = try testEnv();
    defer env.deinit();
    var c = try Command.spawn(io, sleeper(&env), new);
    defer {
        c.signal(.KILL);
        c.reap(io);
    }
    try std.testing.expectEqual(c.pid, sessionOf(c.pid));
    try std.testing.expectEqual(c.pid, groupOf(c.pid));
    var old = try Command.spawn(io, sleeper(&env), .{});
    defer {
        old.signal(.KILL);
        old.reap(io);
    }
    try std.testing.expectEqual(sessionOf(0), sessionOf(old.pid));
    try std.testing.expectEqual(old.pid, groupOf(old.pid));
}

test "C1 R6: run and runSplit pass new_session on; the child has AI_AGENT=cx, the cwd and its exit code" {
    var env = try testEnv();
    defer env.deinit();
    const before = spawn.forks.load(.monotonic);
    const r = try process.run(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", "echo $AI_AGENT; pwd; exit 3" }, .cwd = "/", .env = &env, .new_session = true });
    defer gpa.free(r.output);
    try std.testing.expectEqual(@as(?u8, 3), r.exit_code);
    try std.testing.expectEqualStrings("cx\n/\n", r.output);
    const s = try process.runSplit(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", "echo $AI_AGENT" }, .env = &env, .new_session = true }, .{});
    defer s.deinit(gpa);
    try std.testing.expectEqualStrings("cx\n", s.stdout);
    try std.testing.expectEqual(before + 2, spawn.forks.load(.monotonic));
    // Without the option, std starts the command.
    const plain = try process.run(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", "exit 0" }, .env = &env });
    defer gpa.free(plain.output);
    try std.testing.expectEqual(before + 2, spawn.forks.load(.monotonic));
}

test "C1 R6: signal reaches a grandchild in the new group, and a .dir cwd applies" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try testEnv();
    defer env.deinit();
    var c = try Command.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 30 & echo $! > grandchild; wait" },
        .cwd = .{ .dir = tmp.dir },
        .environ_map = &env,
        .pgid = 0,
    }, new);
    var reaped = false;
    defer if (!reaped) {
        c.signal(.KILL);
        c.reap(io);
    };
    // The file is in the folder given as a handle.
    const grandchild = try waitPid(tmp.dir, "grandchild");
    c.signal(.TERM);
    try std.testing.expectEqual(Child.Term{ .signal = .TERM }, c.waitExit());
    c.reap(io);
    reaped = true;
    try expectGone(grandchild);
}

test "C1 R6: with new_session a timed-out run and a cancelled runSplit end the whole group" {
    var env = try testEnv();
    defer env.deinit();
    const timed = try process.run(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", "sleep 30 & echo $!; wait" }, .env = &env, .timeout_ms = 300, .new_session = true });
    defer gpa.free(timed.output);
    try std.testing.expect(timed.timed_out and timed.signaled);
    try expectGone(try firstLinePid(timed.output));

    var cancel = std.atomic.Value(bool).init(false);
    const Flip = struct {
        fn go(c: *std.atomic.Value(bool), i: std.Io) void {
            i.sleep(.fromMilliseconds(300), .awake) catch {};
            c.store(true, .release);
        }
    };
    var fut = try io.concurrent(Flip.go, .{ &cancel, io });
    defer fut.cancel(io);
    const start = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    const stopped = try process.runSplit(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", "trap '' TERM; sleep 30 & echo $!; wait" }, .env = &env, .cancel = &cancel, .kill_grace_ms = 100, .new_session = true }, .{});
    defer stopped.deinit(gpa);
    try std.testing.expect(stopped.cancelled and !stopped.timed_out);
    try std.testing.expect(std.Io.Timestamp.now(io, .awake).toMilliseconds() - start < 1500);
    try expectGone(try firstLinePid(stopped.stdout));
}

fn onInt(_: posix.SIG) callconv(.c) void {}

test "C1 R6: the child starts with default signal actions and an empty mask, whatever the parent has" {
    var env = try testEnv();
    defer env.deinit();
    const opts: std.process.SpawnOptions = .{ .argv = &.{ "/bin/sh", "-c", "kill -INT $$; exit 0" }, .environ_map = &env, .pgid = 0 };
    var saved: posix.Sigaction = undefined;
    const handler: posix.Sigaction = .{ .handler = .{ .handler = onInt }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.INT, &handler, &saved);
    defer posix.sigaction(.INT, &saved, null);
    var int_only = posix.sigemptyset();
    posix.sigaddset(&int_only, .INT);
    var old_mask: posix.sigset_t = undefined;
    posix.sigprocmask(posix.SIG.BLOCK, &int_only, &old_mask);
    defer posix.sigprocmask(posix.SIG.SETMASK, &old_mask, null);
    // A handler here, and INT blocked: the shell must still die of its own INT.
    var c = try Command.spawn(io, opts, new);
    try std.testing.expectEqual(Child.Term{ .signal = .INT }, c.waitExit());
    c.reap(io);
    // INT ignored here: a shell that started with it ignored could never take it.
    const ignore: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.INT, &ignore, null);
    var d = try Command.spawn(io, opts, new);
    try std.testing.expectEqual(Child.Term{ .signal = .INT }, d.waitExit());
    d.reap(io);
}

test "C1 R6: a missing program and a file that cannot run give the errors std gives, with or without new_session" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try testEnv();
    defer env.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "plain", .data = "#!/bin/sh\nexit 0\n" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const plain = try std.fs.path.join(gpa, &.{ base, "plain" });
    defer gpa.free(plain);
    for ([_]Command.Extra{ .{}, new }) |extra| {
        const Case = struct { argv0: []const u8, want: anyerror };
        for ([_]Case{
            .{ .argv0 = "/nonexistent-cx-c1/prog", .want = error.FileNotFound },
            .{ .argv0 = "no-such-program-cx-c1", .want = error.FileNotFound },
            .{ .argv0 = plain, .want = error.AccessDenied },
        }) |case| {
            errdefer std.debug.print("{s}, new_session {}\n", .{ case.argv0, extra.new_session });
            try std.testing.expectError(case.want, Command.spawn(io, .{ .argv = &.{case.argv0}, .environ_map = &env, .pgid = 0 }, extra));
        }
    }
}

test "C1 R6: a full table refuses a command before any fork, and a failed start frees its place" {
    var env = try testEnv();
    defer env.deinit();
    process.table_limit = 1;
    defer process.table_limit = process.max_groups;
    try std.testing.expectError(error.FileNotFound, Command.spawn(io, .{ .argv = &.{"/nonexistent-cx-c1/prog"}, .environ_map = &env, .pgid = 0 }, new));
    var c = try Command.spawn(io, sleeper(&env), new);
    defer {
        c.signal(.KILL);
        c.reap(io);
    }
    const before = spawn.forks.load(.monotonic);
    try std.testing.expectError(error.TooManyCommands, Command.spawn(io, sleeper(&env), new));
    try std.testing.expectEqual(before, spawn.forks.load(.monotonic));
}

test "C1 R6: spawn leaves the calling thread's signal mask as it was, after a start and after a failed one" {
    var env = try testEnv();
    defer env.deinit();
    var usr1 = posix.sigemptyset();
    posix.sigaddset(&usr1, .USR1);
    var old_mask: posix.sigset_t = undefined;
    posix.sigprocmask(posix.SIG.BLOCK, &usr1, &old_mask);
    defer posix.sigprocmask(posix.SIG.SETMASK, &old_mask, null);
    var before: posix.sigset_t = undefined;
    posix.sigprocmask(posix.SIG.BLOCK, null, &before);
    var c = try Command.spawn(io, sleeper(&env), new);
    defer {
        c.signal(.KILL);
        c.reap(io);
    }
    try std.testing.expectError(error.FileNotFound, Command.spawn(io, .{ .argv = &.{"/nonexistent-cx-c1/prog"}, .environ_map = &env, .pgid = 0 }, new));
    var after: posix.sigset_t = undefined;
    posix.sigprocmask(posix.SIG.BLOCK, null, &after);
    try std.testing.expect(std.mem.eql(u8, std.mem.asBytes(&before), std.mem.asBytes(&after)));
}
