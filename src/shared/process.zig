//! Runs a child process in its own process group with a copy of the caller's
//! environment plus `AI_AGENT=cx`. Output is stdout followed by stderr, capped
//! at `max_output_bytes`. On timeout, cancel, or an over-cap stream the whole
//! group gets SIGTERM, then SIGKILL after `kill_grace_ms`, so no grandchild
//! outlives the run. When the direct child exits but a background member of its
//! group still holds the output open (`sleep 100 & echo hi`), the run waits
//! `linger_ms` for the output to end, then ends the group the same way; the
//! result keeps the direct child's exit code. After every run the group gets a
//! final SIGKILL, so members that redirected their output elsewhere die too.
//! Every wait is bounded by a 50 ms poll; nothing blocks past the timeout or a
//! cancel request.
const std = @import("std");
const Io = std.Io;
const File = Io.File;
const Child = std.process.Child;

pub const RunOptions = struct {
    argv: []const []const u8,
    cwd: ?[]const u8 = null,
    env: *const std.process.Environ.Map,
    timeout_ms: u64 = 120_000,
    cancel: ?*const std.atomic.Value(bool) = null,
    max_output_bytes: usize = 1 << 20,
    kill_grace_ms: u64 = 300,
    /// How long output may stay open after the direct child exits before the
    /// rest of its process group is killed.
    linger_ms: u64 = 200,
    /// Written to the child's stdin, which is then closed. Max 64 KiB.
    stdin_bytes: ?[]const u8 = null,
};

pub const RunResult = struct {
    exit_code: ?u8,
    signaled: bool,
    timed_out: bool,
    cancelled: bool,
    output: []u8,
    truncated: bool,
};

pub const max_stdin_bytes = 64 * 1024;
const poll_ms = 50;

/// Starts `argv` with `AI_AGENT=cx`, stdin/stdout/stderr on /dev/null, outside cx's
/// process group, and returns as soon as it is started. cx never waits for it, reads its
/// output, or kills it: for launchers such as `xdg-open`, which may run a browser in the
/// foreground for as long as it is open.
///
/// `/bin/sh` starts it in the background and exits at once, so the launcher belongs to
/// init, which reaps it, and cx only waits for the shell. The script is fixed and `argv`
/// is passed as positional parameters, so nothing in it is ever parsed by the shell. A
/// program that cannot be started is not reported.
pub fn launchDetached(gpa: std.mem.Allocator, io: Io, argv: []const []const u8, env: *const std.process.Environ.Map) !void {
    var child_env = try childEnv(gpa, env);
    defer child_env.deinit();
    const full = try gpa.alloc([]const u8, argv.len + 4);
    defer gpa.free(full);
    full[0..4].* = .{ "/bin/sh", "-c", "\"$@\" </dev/null >/dev/null 2>&1 &", "sh" };
    @memcpy(full[4..], argv);
    var child = try std.process.spawn(io, .{
        .argv = full,
        .environ_map = &child_env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .pgid = 0,
    });
    // A cancelled wait would leave the shell as a zombie; it exits within milliseconds.
    const old = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(old);
    _ = try child.wait(io);
}

pub fn childEnv(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) !std.process.Environ.Map {
    var out = try env.clone(gpa);
    errdefer out.deinit();
    try out.put("AI_AGENT", "cx");
    return out;
}

/// Reaps the child on its own task, so the poll loop can keep enforcing the
/// timeout even after the child has closed its output.
const Reaper = struct {
    child: *Child,
    done: std.atomic.Value(bool) = .init(false),

    fn go(r: *Reaper, io: Io) Child.WaitError!Child.Term {
        defer r.done.store(true, .release);
        return r.child.wait(io);
    }
};

fn feedStdin(io: Io, file: File, bytes: []const u8) void {
    defer file.close(io);
    // BrokenPipe means the child stopped reading; that is its business.
    file.writeStreamingAll(io, bytes) catch {};
}

const Pump = struct {
    mr: *File.MultiReader,
    reaper: *Reaper,
    max_output_bytes: usize,
    eof: bool = false,

    fn finished(p: *const Pump) bool {
        return p.eof and p.reaper.done.load(.acquire);
    }

    fn overCap(p: *Pump) bool {
        const total = p.mr.reader(0).bufferedLen() + p.mr.reader(1).bufferedLen();
        return total > p.max_output_bytes;
    }

    /// Waits at most `poll_ms` for output (or, once both streams ended, for
    /// the child to exit).
    fn step(p: *Pump, io: Io) !void {
        if (p.eof) return io.sleep(.fromMilliseconds(poll_ms), .awake);
        const slice: Io.Timeout = .{ .duration = .{ .raw = .fromMilliseconds(poll_ms), .clock = .awake } };
        p.mr.fill(4096, slice) catch |err| switch (err) {
            error.EndOfStream => p.eof = true,
            error.Timeout => {},
            else => |e| return e,
        };
        // `fill` reports only batch-level errors. A failed read or buffer
        // growth on one stream stops that stream silently, and the run would
        // otherwise end looking like a clean EOF with output missing.
        try p.mr.checkAnyError();
    }
};

const Stop = enum { none, timed_out, cancelled, truncated, leftovers };

pub fn run(gpa: std.mem.Allocator, io: Io, opts: RunOptions) !RunResult {
    if (opts.stdin_bytes) |b| std.debug.assert(b.len <= max_stdin_bytes);
    var env = try childEnv(gpa, opts.env);
    defer env.deinit();

    var child = try std.process.spawn(io, .{
        .argv = opts.argv,
        .cwd = if (opts.cwd) |c| .{ .path = c } else .inherit,
        .environ_map = &env,
        .stdin = if (opts.stdin_bytes != null) .pipe else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    });
    const pid = child.id.?;
    // Own the pipe ends: `wait` would close them under in-flight reads.
    const stdin_file = child.stdin;
    const stdout_file = child.stdout.?;
    const stderr_file = child.stderr.?;
    child.stdin = null;
    child.stdout = null;
    child.stderr = null;
    defer stdout_file.close(io);
    defer stderr_file.close(io);

    var reaper: Reaper = .{ .child = &child };
    var reaper_fut = io.concurrent(Reaper.go, .{ &reaper, io }) catch |err| {
        if (stdin_file) |f| f.close(io);
        killGroup(pid, .KILL);
        const was = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(was);
        _ = child.wait(io) catch {};
        return err;
    };
    // Any early return must still leave no process behind and no zombie.
    var reaped = false;
    defer if (!reaped) {
        killGroup(pid, .KILL);
        _ = awaitReaper(&reaper_fut, io) catch {};
    };

    var feeder: ?Io.Future(void) = null;
    if (stdin_file) |f| {
        feeder = io.concurrent(feedStdin, .{ io, f, opts.stdin_bytes.? }) catch |err| {
            f.close(io);
            return err;
        };
    }
    // A feeder still blocked means something outside the group holds the
    // pipe; interrupt it rather than wait.
    defer if (feeder) |*f| f.cancel(io);

    var mr_buf: File.MultiReader.Buffer(2) = undefined;
    var mr: File.MultiReader = undefined;
    mr.init(gpa, io, mr_buf.toStreams(), &.{ stdout_file, stderr_file });
    defer mr.deinit();

    var pump: Pump = .{ .mr = &mr, .reaper = &reaper, .max_output_bytes = opts.max_output_bytes };
    const start = nowMs(io);
    var stop: Stop = .none;
    var canceled = false;
    // When the direct child was first seen exited while output stayed open.
    var exited_at: ?u64 = null;
    while (!pump.finished()) {
        try pump.step(io);
        const now = nowMs(io);
        if (pump.overCap()) {
            stop = .truncated;
        } else if (opts.cancel != null and opts.cancel.?.load(.acquire)) {
            stop = .cancelled;
        } else if (now - start >= opts.timeout_ms) {
            stop = .timed_out;
        } else if (reaper.done.load(.acquire)) {
            // Only a background member of the group can still hold the output.
            const t0 = exited_at orelse now;
            exited_at = t0;
            if (now - t0 >= opts.linger_ms) stop = .leftovers;
        }
        if (stop != .none) break;
    }

    if (stop != .none) {
        killGroup(pid, .TERM);
        // Keep draining during the grace period so a child blocked on a full
        // pipe can act on SIGTERM; stop early once everything is gone.
        const grace_end = nowMs(io) + opts.kill_grace_ms;
        while (!pump.finished() and !pump.overCap() and nowMs(io) < grace_end) {
            pump.step(io) catch |e| {
                // Reported below, once the child is reaped.
                canceled = e == error.Canceled;
                break;
            };
        }
        killGroup(pid, .KILL);
    }

    const term = try awaitReaper(&reaper_fut, io);
    reaped = true;
    // Members that closed or redirected their output are still running; the
    // group id stays reserved while any member is alive, so this reaches them.
    killGroup(pid, .KILL);

    if (canceled) return error.Canceled;
    // The grace-period drain ignores errors; surface any it hit.
    try mr.checkAnyError();
    // Interrupt reads still pending after a kill before taking the buffers.
    mr.batch.cancel(io);
    const out_bytes = try mr.toOwnedSlice(0);
    defer gpa.free(out_bytes);
    const err_bytes = try mr.toOwnedSlice(1);
    defer gpa.free(err_bytes);
    var all = try std.mem.concat(gpa, u8, &.{ out_bytes, err_bytes });
    var truncated = stop == .truncated;
    if (all.len > opts.max_output_bytes) {
        truncated = true;
        all = try gpa.realloc(all, opts.max_output_bytes);
    }
    return .{
        .exit_code = switch (term) {
            .exited => |c| c,
            else => null,
        },
        .signaled = term != .exited,
        .timed_out = stop == .timed_out,
        .cancelled = stop == .cancelled,
        .output = all,
        .truncated = truncated,
    };
}

fn nowMs(io: Io) u64 {
    return @intCast(Io.Timestamp.now(io, .awake).toMilliseconds());
}

/// Waits for the child to be reaped. A cancel of this task waits too: `Future.await` would pass
/// it on to the reaper, which would then leave the child a zombie.
fn awaitReaper(fut: *Io.Future(Child.WaitError!Child.Term), io: Io) Child.WaitError!Child.Term {
    const was = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(was);
    return fut.await(io);
}

/// Signals every process in the group led by `pid`. A group that is already
/// gone is not an error.
fn killGroup(pid: Child.Id, sig: std.posix.SIG) void {
    std.posix.kill(-pid, sig) catch {};
}

fn testEnv(gpa: std.mem.Allocator) !std.process.Environ.Map {
    var env: std.process.Environ.Map = .init(gpa);
    errdefer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    return env;
}

/// Waits up to 2 s for `pid` to be gone; a killed process may linger briefly
/// as a zombie until its new parent reaps it.
fn expectGone(io: std.Io, pid: std.posix.pid_t) !void {
    var i: usize = 0;
    while (i < 100) : (i += 1) {
        std.posix.kill(pid, @fromBackingInt(@intCast(0))) catch |err| switch (err) {
            error.ProcessNotFound => return,
            else => |e| return e,
        };
        try io.sleep(.fromMilliseconds(20), .awake);
    }
    return error.ProcessStillRunning;
}

fn firstLinePid(output: []const u8) !std.posix.pid_t {
    const line = std.mem.sliceTo(output, '\n');
    return std.fmt.parseInt(std.posix.pid_t, line, 10);
}

test "run pipes stdin_bytes to the child" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const r = try run(gpa, io, .{ .argv = &.{"/bin/cat"}, .env = &env, .stdin_bytes = "piped\n" });
    defer gpa.free(r.output);
    try std.testing.expectEqual(@as(?u8, 0), r.exit_code);
    try std.testing.expectEqualStrings("piped\n", r.output);
}

test "run captures output and exit code, and sets AI_AGENT" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    const r = try run(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", "echo $AI_AGENT; exit 3" }, .env = &env });
    defer gpa.free(r.output);
    try std.testing.expectEqual(@as(?u8, 3), r.exit_code);
    try std.testing.expectEqualStrings("cx\n", r.output);
}

test "timeout kills the whole process group" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    const start = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    const r = try run(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", "sleep 30 & sleep 30" }, .env = &env, .timeout_ms = 200 });
    defer gpa.free(r.output);
    const took = std.Io.Timestamp.now(io, .awake).toMilliseconds() - start;
    try std.testing.expect(r.timed_out);
    try std.testing.expect(took < 1500);
}

test "cancel flag stops the child within 500 ms" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    var cancel = std.atomic.Value(bool).init(false);
    const Flip = struct {
        fn go(c: *std.atomic.Value(bool), i: std.Io) void {
            i.sleep(.fromMilliseconds(100), .awake) catch {};
            c.store(true, .release);
        }
    };
    var fut = try io.concurrent(Flip.go, .{ &cancel, io });
    defer fut.cancel(io);
    const start = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    const r = try run(gpa, io, .{ .argv = &.{ "/bin/sleep", "30" }, .env = &env, .cancel = &cancel });
    defer gpa.free(r.output);
    try std.testing.expect(r.cancelled);
    try std.testing.expect(std.Io.Timestamp.now(io, .awake).toMilliseconds() - start < 600);
}

test "output is capped and flagged" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    const r = try run(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", "head -c 5000 /dev/zero" }, .env = &env, .max_output_bytes = 1000 });
    defer gpa.free(r.output);
    try std.testing.expectEqual(@as(usize, 1000), r.output.len);
    try std.testing.expect(r.truncated);
}

test "timeout leaves no grandchild behind" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(gpa);
    defer env.deinit();
    const r = try run(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", "sleep 30 & echo $!; wait" }, .env = &env, .timeout_ms = 300 });
    defer gpa.free(r.output);
    try std.testing.expect(r.timed_out);
    try std.testing.expect(r.signaled);
    try std.testing.expectEqual(@as(?u8, null), r.exit_code);
    try expectGone(io, try firstLinePid(r.output));
}

test "cancel leaves no grandchild behind, even one ignoring SIGTERM" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(gpa);
    defer env.deinit();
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
    const r = try run(gpa, io, .{
        .argv = &.{ "/bin/sh", "-c", "trap '' TERM; sleep 30 & echo $!; wait" },
        .env = &env,
        .cancel = &cancel,
        .kill_grace_ms = 100,
    });
    defer gpa.free(r.output);
    try std.testing.expect(r.cancelled);
    try std.testing.expect(!r.timed_out);
    try std.testing.expect(std.Io.Timestamp.now(io, .awake).toMilliseconds() - start < 1500);
    try expectGone(io, try firstLinePid(r.output));
}

test "timeout applies after the child closes its output" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(gpa);
    defer env.deinit();
    const start = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    const r = try run(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", "exec >/dev/null 2>&1; sleep 30" }, .env = &env, .timeout_ms = 200 });
    defer gpa.free(r.output);
    try std.testing.expect(r.timed_out);
    try std.testing.expect(std.Io.Timestamp.now(io, .awake).toMilliseconds() - start < 1500);
}

test "stdout comes before stderr; cwd is honored" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(gpa);
    defer env.deinit();
    const r = try run(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", "echo err >&2; sleep 0.05; pwd" }, .cwd = "/", .env = &env });
    defer gpa.free(r.output);
    try std.testing.expectEqual(@as(?u8, 0), r.exit_code);
    try std.testing.expect(!r.signaled and !r.timed_out and !r.cancelled and !r.truncated);
    try std.testing.expectEqualStrings("/\nerr\n", r.output);
}

test "stdin_bytes to a child that never reads does not hang" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(gpa);
    defer env.deinit();
    const big = try gpa.alloc(u8, 64 * 1024);
    defer gpa.free(big);
    @memset(big, 'x');
    const r = try run(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", "exit 0" }, .env = &env, .stdin_bytes = big, .timeout_ms = 2000 });
    defer gpa.free(r.output);
    try std.testing.expectEqual(@as(?u8, 0), r.exit_code);
    try std.testing.expect(!r.timed_out);
}

test "stdin is /dev/null without stdin_bytes" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(gpa);
    defer env.deinit();
    const r = try run(gpa, io, .{ .argv = &.{"/bin/cat"}, .env = &env, .timeout_ms = 2000 });
    defer gpa.free(r.output);
    try std.testing.expectEqual(@as(?u8, 0), r.exit_code);
    try std.testing.expectEqualStrings("", r.output);
}

test "childEnv copies env and adds AI_AGENT" {
    const gpa = std.testing.allocator;
    var env = try testEnv(gpa);
    defer env.deinit();
    var child_env = try childEnv(gpa, &env);
    defer child_env.deinit();
    try std.testing.expectEqualStrings("cx", child_env.get("AI_AGENT").?);
    try std.testing.expectEqualStrings("/usr/bin:/bin", child_env.get("PATH").?);
    try std.testing.expect(env.get("AI_AGENT") == null);
}

test "a read error on one stream fails the run instead of losing output" {
    const io = std.testing.io;
    var env = try testEnv(std.testing.allocator);
    defer env.deinit();
    // Count the allocations made before the output buffers, so the first
    // buffer allocation (stdout's) is the one that fails.
    var probe: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    var probe_env = try childEnv(probe.allocator(), &env);
    probe_env.deinit();
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{ .fail_index = probe.alloc_index });
    const start = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    const result = run(failing.allocator(), io, .{ .argv = &.{ "/bin/sh", "-c", "echo hi; sleep 30" }, .env = &env, .timeout_ms = 5000 });
    if (result) |r| {
        failing.allocator().free(r.output);
        return error.TestExpectedError;
    } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
    try std.testing.expect(std.Io.Timestamp.now(io, .awake).toMilliseconds() - start < 1500);
}

/// Waits up to 2 s for `dir/name` to hold "<pid>\n<AI_AGENT>\n", written by a
/// child of `launchDetached`.
fn waitForPidFile(io: std.Io, dir: std.Io.Dir, name: []const u8, buf: []u8) !struct { pid: std.posix.pid_t, agent: []const u8 } {
    var i: usize = 0;
    while (i < 100) : (i += 1) {
        const bytes = dir.readFile(io, name, buf) catch |err| switch (err) {
            error.FileNotFound => {
                try io.sleep(.fromMilliseconds(20), .awake);
                continue;
            },
            else => |e| return e,
        };
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        const pid_line = lines.next() orelse "";
        const agent = lines.next() orelse "";
        if (lines.next() == null or agent.len == 0) {
            try io.sleep(.fromMilliseconds(20), .awake);
            continue;
        }
        return .{ .pid = try std.fmt.parseInt(std.posix.pid_t, pid_line, 10), .agent = agent };
    }
    return error.PidFileMissing;
}

test "launchDetached returns at once, and the process outlives it unreaped by cx" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(gpa);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/pid", .{tmp.sub_path});
    // 64 KiB of output (far past run's cap), then it stays up like a browser.
    const script = "printf '%s\\n%s\\n' $$ \"$AI_AGENT\" > \"$1.part\"; mv \"$1.part\" \"$1\"; head -c 65536 /dev/zero; head -c 65536 /dev/zero >&2; exec sleep 30";
    const start = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    try launchDetached(gpa, io, &.{ "/bin/sh", "-c", script, "sh", path }, &env);
    try std.testing.expect(std.Io.Timestamp.now(io, .awake).toMilliseconds() - start < 5000);
    var buf: [64]u8 = undefined;
    const got = try waitForPidFile(io, tmp.dir, "pid", &buf);
    defer std.posix.kill(got.pid, .KILL) catch {};
    try std.testing.expectEqualStrings("cx", got.agent);
    try io.sleep(.fromMilliseconds(300), .awake);
    try std.posix.kill(got.pid, @fromBackingInt(@intCast(0))); // still alive after its output
    // Not a child of this process, so it can never be left as its zombie. `$PPID` is this process.
    const check = "p=$(ps -o ppid= -p \"$1\") && [ -n \"$p\" ] && [ \"$p\" -ne \"$PPID\" ]";
    var pid_buf: [16]u8 = undefined;
    const r = try std.process.run(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", check, "sh", try std.fmt.bufPrint(&pid_buf, "{d}", .{got.pid}) } });
    defer gpa.free(r.stdout);
    defer gpa.free(r.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, r.term);
}

test "launchDetached never lets the shell parse an argument" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(gpa);
    defer env.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/out", .{tmp.sub_path});
    const url = "https://x.invalid/?a=1&b=$(touch pwned);`id` 'q' \"r\"";
    try launchDetached(gpa, io, &.{ "/bin/sh", "-c", "printf %s \"$2\" > \"$1.part\"; mv \"$1.part\" \"$1\"", "sh", path, url }, &env);
    var tries: usize = 0;
    var buf: [256]u8 = undefined;
    const got = while (tries < 250) : (tries += 1) {
        break tmp.dir.readFile(io, "out", &buf) catch {
            try io.sleep(.fromMilliseconds(20), .awake);
            continue;
        };
    } else return error.OutputMissing;
    try std.testing.expectEqualStrings(url, got);
}

test "a background child holding stdout neither holds the run open nor outlives it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(gpa);
    defer env.deinit();
    const start = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    const r = try run(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", "sleep 30 & echo $!; echo hi" }, .env = &env, .timeout_ms = 5000 });
    defer gpa.free(r.output);
    try std.testing.expect(std.Io.Timestamp.now(io, .awake).toMilliseconds() - start < 1500);
    try std.testing.expect(!r.timed_out);
    try std.testing.expect(!r.signaled);
    try std.testing.expectEqual(@as(?u8, 0), r.exit_code);
    try std.testing.expect(std.mem.endsWith(u8, r.output, "\nhi\n"));
    try expectGone(io, try firstLinePid(r.output));
}

test "a background child with its output redirected is killed when the run ends" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(gpa);
    defer env.deinit();
    const r = try run(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", "sleep 30 >/dev/null 2>&1 & echo $!" }, .env = &env, .timeout_ms = 5000 });
    defer gpa.free(r.output);
    try std.testing.expect(!r.timed_out);
    try std.testing.expectEqual(@as(?u8, 0), r.exit_code);
    try expectGone(io, try firstLinePid(r.output));
}

test "a cancel of the task during the grace period leaves no zombie" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    var env = try testEnv(gpa);
    defer env.deinit();
    const S = struct {
        fn go(cwd: []const u8, e: *const std.process.Environ.Map) anyerror!void {
            const r = try run(std.testing.allocator, std.testing.io, .{
                .argv = &.{ "/bin/sh", "-c", "trap 'echo > termed' TERM; echo $$ > pid; while :; do sleep 0.05; done" },
                .cwd = cwd,
                .env = e,
                .timeout_ms = 300,
                .kill_grace_ms = 10_000,
            });
            std.testing.allocator.free(r.output);
        }
    };
    var fut = try io.concurrent(S.go, .{ dir, &env });
    // The trap shows that the grace period has begun.
    var waited: u32 = 0;
    while (waited < 5_000) : (waited += 10) {
        if (tmp.dir.access(io, "termed", .{})) |_| break else |_| {}
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try std.testing.expectError(error.Canceled, fut.cancel(io));
    try std.testing.expect(waited < 5_000);
    var buf: [32]u8 = undefined;
    // A zombie of ours would stay: nobody else reaps it.
    try expectGone(io, try firstLinePid(try tmp.dir.readFile(io, "pid", &buf)));
}
