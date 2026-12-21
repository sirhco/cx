//! Runs a child process in its own process group with a copy of the caller's
//! environment plus `AI_AGENT=cx`. Output is stdout followed by stderr, capped
//! at `max_output_bytes` (`runSplit`: each stream apart, cut at its own cap, which ends
//! nothing). With `keep = .tail`, `run` keeps the last `max_output_bytes` instead and output
//! ends nothing (M4b-1 R13). On timeout, cancel, or an over-cap stream the whole
//! group gets SIGTERM, then SIGKILL after `kill_grace_ms`, so no grandchild
//! outlives the run. When the direct child exits but a background member of its
//! group still holds the output open (`sleep 100 & echo hi`), the run waits
//! `linger_ms` for the output to end, then ends the group the same way; the
//! result keeps the direct child's exit code. After every run the group gets a
//! final SIGKILL, so members that redirected their output elsewhere die too.
//! Every wait is bounded by a 50 ms poll; nothing blocks past the timeout or a
//! cancel request.
//!
//! `Command` starts every process whose group cx must end, here and in the background jobs of
//! the `shell` tool, and keeps the group in a table that a signal handler can read: `endNow` and
//! `killAll` end all of them when cx ends without cleaning up.
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const Io = std.Io;
const File = Io.File;
const Child = std.process.Child;
const Tail = @import("tail.zig").Tail;
const session = @import("spawn.zig");

/// Which bytes `run` keeps of an output longer than `max_output_bytes` (M4b-1 R13).
pub const Keep = enum {
    /// The first bytes; past the cap the group is ended.
    head,
    /// The last bytes of stdout, then of stderr; output never ends the group.
    tail,
};

pub const RunOptions = struct {
    argv: []const []const u8,
    cwd: ?[]const u8 = null,
    env: *const std.process.Environ.Map,
    timeout_ms: u64 = 120_000,
    cancel: ?*const std.atomic.Value(bool) = null,
    max_output_bytes: usize = 1 << 20,
    /// `run` only; `runSplit` keeps heads.
    keep: Keep = .head,
    kill_grace_ms: u64 = 300,
    /// How long output may stay open after the direct child exits before the
    /// rest of its process group is killed.
    linger_ms: u64 = 200,
    /// Written to the child's stdin, which is then closed. Max 64 KiB.
    stdin_bytes: ?[]const u8 = null,
    /// C1 R6: start the command in a session of its own, with no controlling terminal
    /// (`Command.Extra.new_session`). For the commands the model runs.
    new_session: bool = false,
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
/// Most bytes of `stdin_bytes` for `runSplit`.
pub const max_split_stdin_bytes = 1 << 20;

/// The caps of `runSplit`, one per stream.
pub const SplitCaps = struct { stdout_bytes: usize = 64 * 1024, stderr_bytes: usize = 64 * 1024 };

pub const SplitResult = struct {
    exit_code: ?u8,
    signaled: bool,
    timed_out: bool,
    cancelled: bool,
    /// Owned by the caller (gpa). At most the cap each.
    stdout: []u8,
    stderr: []u8,
    /// More came than the cap; the rest was read and dropped, the group was not killed for it.
    stdout_cut: bool,
    stderr_cut: bool,

    pub fn deinit(r: SplitResult, gpa: std.mem.Allocator) void {
        gpa.free(r.stdout);
        gpa.free(r.stderr);
    }
};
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

/// Most commands at once; with more, `Command.spawn` fails. Room for the shell's foreground
/// command and background jobs and a wave of hooks, of the parent turn and 4 children (M3b R35),
/// and the hooks and 32 MCP servers of each of `cx acp`'s 4 runtimes (M3c R14; `runtime`
/// asserts it).
pub const max_groups = 512;
/// The places of `groups` that `Command.spawn` uses. Tests lower it to fill the table quickly.
pub var table_limit: usize = max_groups;

/// The groups of the commands that run, by their leader's process id. An id is here only while
/// its leader runs or is a zombie, so that it cannot belong to another process by now.
var groups: [max_groups]std.atomic.Value(posix.pid_t) = @splat(.init(free));
const free: posix.pid_t = 0;
const reserved: posix.pid_t = -1;
/// Commands that are being started, so that their group is not in `groups` yet.
var starting: std.atomic.Value(u32) = .init(0);
/// Calls that are about to signal a group they took from `groups`.
var signalling: std.atomic.Value(u32) = .init(0);
/// cx ends: no command may start any more, and one that is being started is ended.
var closing: std.atomic.Value(bool) = .init(false);
/// What `endNow` left to the thread that is starting a command, and since when.
var end_last: std.atomic.Value(?*const fn () void) = .init(null);
var end_since: std.atomic.Value(i64) = .init(0);
/// How long a command that is being started can hold up `endNow`, when it is asked again.
const end_wait_ms = 500;

/// Tests: runs between the start of a command and the entry in `groups`.
var test_started: ?*const fn (posix.pid_t) void = null;

/// A child process that leads a process group of its own.
pub const Command = struct {
    child: Child,
    /// Also the id of its group.
    pid: posix.pid_t,
    group: *std.atomic.Value(posix.pid_t),

    /// C1 R6: how a command starts, beyond `std.process.SpawnOptions`.
    pub const Extra = struct {
        /// In a session of its own (`setsid`, `spawn.zig`): it has no controlling terminal, and
        /// its pid is its group's and its session's id. Else `std.process.spawn` starts it.
        new_session: bool = false,
        /// For what `spawn.zig` makes before the fork (argv, envp, the cwd path); freed before
        /// `spawn` returns. Required with `new_session`.
        gpa: ?std.mem.Allocator = null,
    };

    /// `options.pgid` must be 0.
    pub fn spawn(io: Io, options: std.process.SpawnOptions, extra: Extra) !Command {
        std.debug.assert(options.pgid.? == 0);
        const group = for (groups[0..@min(table_limit, max_groups)]) |*g| {
            if (g.cmpxchgStrong(free, reserved, .seq_cst, .monotonic) == null) break g;
        } else return error.TooManyCommands;
        errdefer group.store(free, .seq_cst);
        _ = starting.fetchAdd(1, .seq_cst);
        defer started();
        if (closing.load(.seq_cst)) return error.Closing;
        const child = if (extra.new_session) try session.spawn(extra.gpa.?, io, options) else try std.process.spawn(io, options);
        if (builtin.is_test) if (test_started) |f| f(child.id.?);
        group.store(child.id.?, .seq_cst);
        return .{ .child = child, .pid = child.id.?, .group = group };
    }

    /// Signals every process of the group. Does nothing after `reap`.
    pub fn signal(c: *const Command, sig: posix.SIG) void {
        _ = signalling.fetchAdd(1, .seq_cst);
        defer _ = signalling.fetchSub(1, .seq_cst);
        if (c.group.load(.seq_cst) == c.pid) killGroup(c.pid, sig);
    }

    /// Waits until the child has exited, and leaves it a zombie: its id, which is the group's
    /// too, stays taken until `reap`. Blocks the thread, and takes no notice of a cancel.
    pub fn waitExit(c: *const Command) Child.Term {
        const linux = std.os.linux;
        const on_linux = builtin.os.tag == .linux;
        var info: if (on_linux) linux.siginfo_t else std.c.siginfo_t = undefined;
        while (true) {
            const e = if (on_linux)
                linux.errno(linux.waitid(.PID, c.pid, &info, linux.W.EXITED | linux.W.NOWAIT, null))
            else
                posix.errno(darwin.waitid(darwin.P_PID, @intCast(c.pid), &info, darwin.WEXITED | darwin.WNOWAIT));
            switch (e) {
                .SUCCESS => break,
                .INTR => {},
                else => return .{ .unknown = 0 },
            }
        }
        const status: u32 = @bitCast(if (on_linux) info.fields.common.second.sigchld.status else info.status);
        return switch (info.code) {
            1 => .{ .exited = @truncate(status) }, // CLD_EXITED
            2, 3 => .{ .signal = @fromBackingInt(@intCast(status)) }, // CLD_KILLED, CLD_DUMPED
            else => .{ .unknown = status },
        };
    }

    /// Waits for the child's exit and forgets its group, whatever still runs in it. Not
    /// interrupted by a cancel, which would leave a zombie.
    pub fn reap(c: *Command, io: Io) void {
        _ = c.waitExit();
        c.group.store(free, .seq_cst);
        // Whoever took the id before that still means this group.
        while (signalling.load(.seq_cst) > 0) std.atomic.spinLoopHint();
        const was = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(was);
        _ = c.child.wait(io) catch {};
    }
};

const darwin = struct {
    extern "c" fn waitid(idtype: c_int, id: c_uint, info: *std.c.siginfo_t, options: c_int) c_int;
    const P_PID = 1;
    const WEXITED = 4;
    const WNOWAIT = 0x20;
};

/// A command has been started, or not. If cx ends meanwhile, its group could not be ended then.
fn started() void {
    const others = starting.fetchSub(1, .seq_cst) - 1;
    if (!closing.load(.seq_cst)) return;
    killGroups();
    if (others == 0) if (end_last.load(.seq_cst)) |last| end(last);
}

/// Only for signal handlers: ends all commands, calls `last` and ends the process with code 1.
/// Makes only calls that are allowed there, if `last` does, and leaves `errno` as it was.
///
/// Returns when a command is being started at this moment, perhaps by the thread that the
/// signal interrupted: its group is not known yet, so that thread does the rest as soon as it
/// is. Should that take long, the next call does not wait for it.
pub fn endNow(last: *const fn () void) void {
    const saved = getErrno();
    defer setErrno(saved);
    closing.store(true, .seq_cst);
    const asked = end_last.swap(last, .seq_cst) != null;
    if (!asked) end_since.store(monotonicMs(), .seq_cst);
    // First this, and then the groups: one that began before is in the table by now.
    const all_known = starting.load(.seq_cst) == 0;
    killGroups();
    if (all_known or (asked and monotonicMs() - end_since.load(.seq_cst) >= end_wait_ms)) end(last);
}

fn end(last: *const fn () void) noreturn {
    last();
    if (builtin.link_libc) std.c._exit(1);
    std.process.exit(1);
}

/// Ends all commands, for a process that ends right after this call; none can start any more.
/// Waits a moment for one that is being started.
pub fn killAll() void {
    closing.store(true, .seq_cst);
    const until = monotonicMs() + end_wait_ms;
    while (starting.load(.seq_cst) > 0 and monotonicMs() < until) nap();
    killGroups();
}

/// For any thread and for signal handlers.
fn killGroups() void {
    _ = signalling.fetchAdd(1, .seq_cst);
    defer _ = signalling.fetchSub(1, .seq_cst);
    for (&groups) |*g| {
        const pid = g.load(.seq_cst);
        if (pid > 0) killGroup(pid, .KILL);
    }
}

fn monotonicMs() i64 {
    var ts: posix.timespec = undefined;
    _ = posix.system.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divFloor(@as(i64, ts.nsec), 1_000_000);
}

/// Without libc there is no `errno` that a signal handler could spoil.
pub fn getErrno() c_int {
    return if (builtin.link_libc) std.c._errno().* else 0;
}
pub fn setErrno(v: c_int) void {
    if (builtin.link_libc) std.c._errno().* = v;
}

/// Waits for the child's exit on its own task, so the poll loop can keep enforcing the
/// timeout even after the child has closed its output.
const Waiter = struct {
    cmd: *const Command,
    done: std.atomic.Value(bool) = .init(false),

    fn go(w: *Waiter) Child.Term {
        defer w.done.store(true, .release);
        return w.cmd.waitExit();
    }
};

fn feedStdin(io: Io, file: File, bytes: []const u8) void {
    defer file.close(io);
    // BrokenPipe means the child stopped reading; that is its business.
    file.writeStreamingAll(io, bytes) catch {};
}

/// What `run` and `runSplit` limit the output by.
const Limits = union(enum) {
    /// stdout and stderr together; past it the group is ended.
    combined: usize,
    /// Each stream on its own; past it the stream is cut and the rest read and dropped.
    split: SplitCaps,
    /// Each stream's last bytes, in a `Tail`; nothing is ended for output.
    tail: usize,

    fn of(l: Limits, stream: usize) usize {
        return switch (l) {
            .combined, .tail => |n| n,
            .split => |c| if (stream == 0) c.stdout_bytes else c.stderr_bytes,
        };
    }
};

const Pump = struct {
    gpa: std.mem.Allocator,
    mr: *File.MultiReader,
    waiter: *Waiter,
    limits: Limits,
    eof: bool = false,
    /// `split`: the first bytes of a stream that passed its cap, owned. What comes after is dropped.
    kept: [2]?[]u8 = .{ null, null },
    /// `tail`: the last bytes of each stream, owned by `runLimited`.
    tails: [2]?Tail = .{ null, null },

    fn finished(p: *const Pump) bool {
        return p.eof and p.waiter.done.load(.acquire);
    }

    fn overCap(p: *Pump) bool {
        if (p.limits != .combined) return false;
        const total = p.mr.reader(0).bufferedLen() + p.mr.reader(1).bufferedLen();
        return total > p.limits.combined;
    }

    /// `split`: keeps the first bytes of a stream that passed its cap and drops what it holds
    /// beyond, so that its buffer stays small and the child never waits for a full pipe.
    /// `tail`: moves what each stream holds into its `Tail`.
    fn cut(p: *Pump) error{OutOfMemory}!void {
        switch (p.limits) {
            .combined => return,
            .split => for (0..2) |i| {
                const r = p.mr.reader(i);
                if (p.kept[i] == null) {
                    const cap = p.limits.of(i);
                    if (r.bufferedLen() <= cap) continue;
                    p.kept[i] = try p.gpa.dupe(u8, r.buffered()[0..cap]);
                }
                r.tossBuffered();
            },
            .tail => for (0..2) |i| {
                const r = p.mr.reader(i);
                if (r.bufferedLen() == 0) continue;
                p.tails[i].?.write(r.buffered());
                r.tossBuffered();
            },
        }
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
        try p.cut();
    }
};

const Stop = enum { none, timed_out, cancelled, truncated, leftovers };

/// What `runLimited` gives `run` and `runSplit`.
const Raw = struct {
    term: Child.Term,
    stop: Stop,
    /// stdout and stderr, owned; under `split` at most the cap each.
    streams: [2][]u8,
    cut: [2]bool,
};

pub fn run(gpa: std.mem.Allocator, io: Io, opts: RunOptions) !RunResult {
    if (opts.stdin_bytes) |b| std.debug.assert(b.len <= max_stdin_bytes);
    const limits: Limits = switch (opts.keep) {
        .head => .{ .combined = opts.max_output_bytes },
        .tail => .{ .tail = opts.max_output_bytes },
    };
    const raw = try runLimited(gpa, io, opts, limits);
    defer gpa.free(raw.streams[0]);
    defer gpa.free(raw.streams[1]);
    var all = try std.mem.concat(gpa, u8, &raw.streams);
    var truncated = raw.stop == .truncated or raw.cut[0] or raw.cut[1];
    if (all.len > opts.max_output_bytes) {
        truncated = true;
        if (opts.keep == .tail) {
            const from = all.len - opts.max_output_bytes;
            std.mem.copyForwards(u8, all[0..opts.max_output_bytes], all[from..]);
        }
        all = try gpa.realloc(all, opts.max_output_bytes);
    }
    return .{
        .exit_code = exitCode(raw.term),
        .signaled = raw.term != .exited,
        .timed_out = raw.stop == .timed_out,
        .cancelled = raw.stop == .cancelled,
        .output = all,
        .truncated = truncated,
    };
}

/// `run` with stdout and stderr apart, each cut at its cap without ending the group (what comes
/// past the cap is read and dropped, so the child never waits on a full pipe), and a stdin of
/// at most `max_split_stdin_bytes` (more: `error.PayloadTooLarge`, nothing starts).
/// `opts.max_output_bytes` is not used.
pub fn runSplit(gpa: std.mem.Allocator, io: Io, opts: RunOptions, caps: SplitCaps) !SplitResult {
    if (opts.stdin_bytes) |b| if (b.len > max_split_stdin_bytes) return error.PayloadTooLarge;
    const raw = try runLimited(gpa, io, opts, .{ .split = caps });
    return .{
        .exit_code = exitCode(raw.term),
        .signaled = raw.term != .exited,
        .timed_out = raw.stop == .timed_out,
        .cancelled = raw.stop == .cancelled,
        .stdout = raw.streams[0],
        .stderr = raw.streams[1],
        .stdout_cut = raw.cut[0],
        .stderr_cut = raw.cut[1],
    };
}

fn exitCode(term: Child.Term) ?u8 {
    return switch (term) {
        .exited => |c| c,
        else => null,
    };
}

fn runLimited(gpa: std.mem.Allocator, io: Io, opts: RunOptions, limits: Limits) !Raw {
    var env = try childEnv(gpa, opts.env);
    defer env.deinit();

    var cmd = try Command.spawn(io, .{
        .argv = opts.argv,
        .cwd = if (opts.cwd) |c| .{ .path = c } else .inherit,
        .environ_map = &env,
        .stdin = if (opts.stdin_bytes != null) .pipe else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    }, .{ .new_session = opts.new_session, .gpa = gpa });
    const child = &cmd.child;
    // Own the pipe ends: `wait` would close them under in-flight reads.
    const stdin_file = child.stdin;
    const stdout_file = child.stdout.?;
    const stderr_file = child.stderr.?;
    child.stdin = null;
    child.stdout = null;
    child.stderr = null;
    defer stdout_file.close(io);
    defer stderr_file.close(io);

    // On every way out no process is left behind, and no zombie. Members that closed or
    // redirected their output can still run when the child has exited; this reaches them too.
    var reaped = false;
    defer if (!reaped) {
        cmd.signal(.KILL);
        cmd.reap(io);
    };

    var waiter: Waiter = .{ .cmd = &cmd };
    var waiter_fut = io.concurrent(Waiter.go, .{&waiter}) catch |err| {
        if (stdin_file) |f| f.close(io);
        return err;
    };
    var exited = false;
    defer if (!exited) {
        cmd.signal(.KILL);
        _ = awaitExit(&waiter_fut, io);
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

    var pump: Pump = .{ .gpa = gpa, .mr = &mr, .waiter = &waiter, .limits = limits };
    defer for (pump.kept) |k| if (k) |b| gpa.free(b);
    // Before the inits: a failed second init frees the first (the unset one is null).
    defer for (&pump.tails) |*t| if (t.*) |*x| x.deinit(gpa);
    if (limits == .tail) for (&pump.tails) |*t| {
        t.* = try Tail.init(gpa, limits.tail);
    };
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
        } else if (waiter.done.load(.acquire)) {
            // Only a background member of the group can still hold the output.
            const t0 = exited_at orelse now;
            exited_at = t0;
            if (now - t0 >= opts.linger_ms) stop = .leftovers;
        }
        if (stop != .none) break;
    }

    if (stop != .none) {
        cmd.signal(.TERM);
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
        cmd.signal(.KILL);
    }

    const term = awaitExit(&waiter_fut, io);
    exited = true;
    cmd.signal(.KILL);
    cmd.reap(io);
    reaped = true;

    if (canceled) return error.Canceled;
    // The grace-period drain ignores errors; surface any it hit.
    try mr.checkAnyError();
    // Interrupt reads still pending after a kill before taking the buffers.
    mr.batch.cancel(io);
    try pump.cut();
    var raw: Raw = .{ .term = term, .stop = stop, .streams = undefined, .cut = .{ pump.kept[0] != null, pump.kept[1] != null } };
    for (0..2) |i| {
        if (pump.tails[i]) |*t| {
            raw.cut[i] = t.dropped > 0;
            raw.streams[i] = t.toOwned(gpa) catch |e| {
                if (i == 1) gpa.free(raw.streams[0]);
                return e;
            };
        } else if (pump.kept[i]) |k| {
            raw.streams[i] = k;
            pump.kept[i] = null;
        } else raw.streams[i] = mr.toOwnedSlice(i) catch |e| {
            if (i == 1) gpa.free(raw.streams[0]);
            return e;
        };
    }
    return raw;
}

fn nowMs(io: Io) u64 {
    return @intCast(Io.Timestamp.now(io, .awake).toMilliseconds());
}

/// Waits for the child's exit, also when this task is cancelled: the waiter uses `run`'s frame.
fn awaitExit(fut: *Io.Future(Child.Term), io: Io) Child.Term {
    const was = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(was);
    return fut.await(io);
}

/// Signals every process in the group led by `pid`. A group that is already
/// gone is not an error. For signal handlers too.
///
/// On macOS a member that is in `fork` when SIGKILL goes out can still bring forth a child
/// that the signal missed and that outlives the group's end (Linux restarts such a fork), as
/// `sh -c 'echo; sleep 60'` does when it is killed early. So SIGKILL goes out again until
/// only zombies (EPERM) or nothing (ESRCH) are left, for at most `kill_repeat_ms`.
fn killGroup(pid: Child.Id, sig: std.posix.SIG) void {
    const repeat = builtin.os.tag.isDarwin() and sig == .KILL;
    if (!repeat) return std.posix.kill(-pid, sig) catch {};
    const until = monotonicMs() + kill_repeat_ms;
    while (posix.errno(posix.system.kill(-pid, .KILL)) == .SUCCESS and monotonicMs() < until) nap();
}

const kill_repeat_ms = 100;

/// About a millisecond. For signal handlers too.
fn nap() void {
    var none: [0]posix.pollfd = .{};
    _ = posix.system.poll(&none, 0, 1);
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

test "M4b-1 R13: keep = .tail keeps the last bytes, ends nothing for output, and keeps the exit code" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    // 3 MiB of output, then the last line, then a clean exit.
    const r = try run(gpa, io, .{
        .argv = &.{ "/bin/sh", "-c", "head -c 3145728 /dev/zero | tr '\\0' x; echo; echo last-line" },
        .env = &env,
        .max_output_bytes = 64 * 1024,
        .keep = .tail,
        .timeout_ms = 60_000,
    });
    defer gpa.free(r.output);
    try std.testing.expectEqual(@as(?u8, 0), r.exit_code);
    try std.testing.expect(!r.signaled and !r.timed_out and !r.cancelled);
    try std.testing.expect(r.truncated);
    try std.testing.expectEqual(@as(usize, 64 * 1024), r.output.len);
    try std.testing.expect(std.mem.endsWith(u8, r.output, "xxx\nlast-line\n"));
    // Short output: all of it, nothing dropped.
    const s = try run(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", "echo one; echo two >&2; exit 3" }, .env = &env, .keep = .tail, .max_output_bytes = 1024 });
    defer gpa.free(s.output);
    try std.testing.expectEqual(@as(?u8, 3), s.exit_code);
    try std.testing.expectEqualStrings("one\ntwo\n", s.output);
    try std.testing.expect(!s.truncated);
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

test "runSplit keeps stdout and stderr apart, with cwd, AI_AGENT and the exit code" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(gpa);
    defer env.deinit();
    try env.put("X_HOOK", "v");
    const r = try runSplit(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", "echo err >&2; pwd; echo $AI_AGENT $X_HOOK; exit 2" }, .cwd = "/", .env = &env }, .{});
    defer r.deinit(gpa);
    try std.testing.expectEqual(@as(?u8, 2), r.exit_code);
    try std.testing.expect(!r.signaled and !r.timed_out and !r.cancelled and !r.stdout_cut and !r.stderr_cut);
    try std.testing.expectEqualStrings("/\ncx v\n", r.stdout);
    try std.testing.expectEqualStrings("err\n", r.stderr);
}

test "runSplit cuts each stream at its cap and lets the child end by itself" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(gpa);
    defer env.deinit();
    // 1 MiB on stdout, then 100 KiB on stderr, then a line on stdout: the child must get to
    // its end, so nothing may wait on a full pipe and nothing may be killed.
    const r = try runSplit(gpa, io, .{
        .argv = &.{ "/bin/sh", "-c", "head -c 1048576 /dev/zero | tr '\\0' a; head -c 102400 /dev/zero | tr '\\0' b >&2; echo; echo end >/dev/null; exit 0" },
        .cwd = null,
        .env = &env,
        .timeout_ms = 10_000,
    }, .{});
    defer r.deinit(gpa);
    try std.testing.expectEqual(@as(?u8, 0), r.exit_code);
    try std.testing.expect(!r.signaled and !r.timed_out);
    try std.testing.expect(r.stdout_cut and r.stderr_cut);
    try std.testing.expectEqual(@as(usize, 64 * 1024), r.stdout.len);
    try std.testing.expectEqual(@as(usize, 64 * 1024), r.stderr.len);
    for (r.stdout) |c| try std.testing.expectEqual(@as(u8, 'a'), c);
    for (r.stderr) |c| try std.testing.expectEqual(@as(u8, 'b'), c);
    // Under the cap nothing is cut, also with another cap.
    const small = try runSplit(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", "printf 12345; printf 678 >&2" }, .env = &env }, .{ .stdout_bytes = 5, .stderr_bytes = 2 });
    defer small.deinit(gpa);
    try std.testing.expect(!small.stdout_cut and small.stderr_cut);
    try std.testing.expectEqualStrings("12345", small.stdout);
    try std.testing.expectEqualStrings("67", small.stderr);
}

test "runSplit writes 1 MiB of stdin while the child writes first" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(gpa);
    defer env.deinit();
    const big = try gpa.alloc(u8, max_split_stdin_bytes);
    defer gpa.free(big);
    @memset(big, 'x');
    const r = try runSplit(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", "echo start; wc -c | tr -d ' '; echo done" }, .env = &env, .stdin_bytes = big, .timeout_ms = 10_000 }, .{});
    defer r.deinit(gpa);
    try std.testing.expectEqual(@as(?u8, 0), r.exit_code);
    try std.testing.expectEqualStrings("start\n1048576\ndone\n", r.stdout);
}

test "runSplit: a timeout and a cancel end the whole group" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(gpa);
    defer env.deinit();
    const timed = try runSplit(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", "sleep 30 & echo $!; wait" }, .env = &env, .timeout_ms = 300 }, .{});
    defer timed.deinit(gpa);
    try std.testing.expect(timed.timed_out and timed.signaled);
    try std.testing.expectEqual(@as(?u8, null), timed.exit_code);
    try expectGone(io, try firstLinePid(timed.stdout));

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
    const stopped = try runSplit(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", "trap '' TERM; sleep 30 & echo $!; wait" }, .env = &env, .cancel = &cancel, .kill_grace_ms = 100 }, .{});
    defer stopped.deinit(gpa);
    try std.testing.expect(stopped.cancelled and !stopped.timed_out);
    try std.testing.expect(std.Io.Timestamp.now(io, .awake).toMilliseconds() - start < 1500);
    try expectGone(io, try firstLinePid(stopped.stdout));
}

test "runSplit: a member left running after the child exits is killed after linger_ms" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env = try testEnv(gpa);
    defer env.deinit();
    const start = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    const r = try runSplit(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", "sleep 30 & echo $!" }, .env = &env, .timeout_ms = 10_000 }, .{});
    defer r.deinit(gpa);
    try std.testing.expectEqual(@as(?u8, 0), r.exit_code);
    try std.testing.expect(!r.timed_out);
    try std.testing.expect(std.Io.Timestamp.now(io, .awake).toMilliseconds() - start < 1500);
    try expectGone(io, try firstLinePid(r.stdout));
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

const pty = @import("pty");

/// Whether no process is left in the group. Its last members can be zombies for a moment.
fn groupGone(pid: posix.pid_t) !bool {
    if (pid <= 1) return error.NoGroup; // `kill` would mean others
    for (0..2000) |_| {
        if (posix.errno(posix.system.kill(-pid, @fromBackingInt(@intCast(0)))) == .SRCH) return true;
        pty.pause();
    }
    _ = posix.system.kill(-pid, .KILL);
    return false;
}

/// In processes of their own, because cx ends there.
const EndTest = struct {
    /// The group of the command, and what `last` saw.
    var group: pty.Flag = undefined;
    var ended: pty.Flag = undefined;

    fn last() void {
        ended.set(ended.load() + 1);
    }
    fn begin(io: Io) !Command {
        const c = try Command.spawn(io, .{ .argv = &.{ "/bin/sh", "-c", "trap '' TERM HUP INT; sleep 30 & wait" }, .pgid = 0 }, .{});
        group.set(@intCast(c.pid));
        return c;
    }
    fn running() !void {
        var threaded: Io.Threaded = .init(std.heap.page_allocator, .{});
        _ = try begin(threaded.io());
        errnoKept();
        return error.StillRuns;
    }
    fn errnoKept() void {
        if (builtin.link_libc) std.c._errno().* = @backingInt(posix.E.DOM);
        endNow(last);
    }
    /// What a signal does that comes between the start of a command and its entry in the table.
    fn interrupted(pid: posix.pid_t) void {
        group.set(@intCast(pid));
        if (builtin.link_libc) std.c._errno().* = @backingInt(posix.E.DOM);
        endNow(last); // returns, because this is the thread that starts it
        if (ended.load() != 0) ended.set(100);
        if (builtin.link_libc and std.c._errno().* != @backingInt(posix.E.DOM)) ended.set(200);
    }
    fn whileStarting() !void {
        test_started = interrupted;
        var threaded: Io.Threaded = .init(std.heap.page_allocator, .{});
        _ = try begin(threaded.io());
        return error.StillRuns;
    }
    /// The start takes too long for whoever asks again.
    fn slowStart(pid: posix.pid_t) void {
        group.set(@intCast(pid));
        endNow(last);
        endNow(last);
        if (ended.load() != 0) ended.set(100);
        for (0..end_wait_ms + 20) |_| pty.pause();
        endNow(last);
    }
    fn whileHanging() !void {
        test_started = slowStart;
        var threaded: Io.Threaded = .init(std.heap.page_allocator, .{});
        _ = try begin(threaded.io());
        return error.StillRuns;
    }
    /// Another thread starts commands all the time while this one ends the process.
    fn race() !void {
        const S = struct {
            fn go(io: Io) void {
                while (true) {
                    const c = Command.spawn(io, .{ .argv = &.{ "/bin/sleep", "30" }, .pgid = 0 }, .{}) catch continue;
                    group.set(@intCast(c.pid));
                }
            }
        };
        const delay = ended.load();
        ended.set(0);
        var threaded: Io.Threaded = .init(std.heap.page_allocator, .{});
        (try std.Thread.spawn(.{}, S.go, .{threaded.io()})).detach();
        while (group.load() == 0) std.atomic.spinLoopHint();
        for (0..delay * 2000) |_| std.atomic.spinLoopHint();
        if (delay % 2 == 0) {
            endNow(last);
            while (true) pty.pause(); // the other thread ends the process
        }
        killAll();
        if (builtin.link_libc) std.c._exit(1);
        std.process.exit(1);
    }
};

test "R4: endNow ends every command and the process, also one that is just being started" {
    EndTest.group = try .init();
    defer EndTest.group.deinit();
    EndTest.ended = try .init();
    defer EndTest.ended.deinit();
    inline for (.{ EndTest.running, EndTest.whileStarting, EndTest.whileHanging }) |child| {
        EndTest.group.set(0);
        EndTest.ended.set(0);
        try std.testing.expectEqual(pty.End{ .exit = 1 }, try pty.wait(try pty.fork(child, .{})));
        try std.testing.expectEqual(@as(u32, 1), EndTest.ended.load());
        const gone = try groupGone(@intCast(EndTest.group.load()));
        // Only a start that hangs is given up.
        try std.testing.expectEqual(child != EndTest.whileHanging, gone);
    }
}

test "R4: no command outlives endNow or killAll, whatever moment of its start they hit" {
    EndTest.group = try .init();
    defer EndTest.group.deinit();
    EndTest.ended = try .init();
    defer EndTest.ended.deinit();
    for (0..40) |i| {
        EndTest.group.set(0);
        EndTest.ended.set(@intCast(i));
        const pid = try pty.fork(EndTest.race, .{});
        try std.testing.expectEqual(pty.End{ .exit = 1 }, try pty.wait(pid));
        // The command that began last is the only one that can have been missed.
        try std.testing.expect(try groupGone(@intCast(EndTest.group.load())));
    }
}

test "SIGKILL to a group that forks all the time leaves none of its processes behind" {
    const io = std.testing.io;
    // On macOS one SIGKILL missed a child now and then that was being forked at that moment.
    for (0..60) |_| {
        var c = try Command.spawn(io, .{ .argv = &.{ "/bin/sh", "-c", "while :; do sleep 60 & done" }, .pgid = 0 }, .{});
        try io.sleep(.fromMilliseconds(5), .awake);
        c.signal(.KILL);
        try std.testing.expectEqual(Child.Term{ .signal = .KILL }, c.waitExit());
        c.reap(io);
        try std.testing.expect(try groupGone(c.pid));
    }
}

test "a full table refuses a command, and a reaped one leaves it without its group being hit" {
    const io = std.testing.io;
    // M3b R35: the real table is too large to fill in a test.
    const limit = 8;
    table_limit = limit;
    defer table_limit = max_groups;
    var cmds: [limit]Command = undefined;
    var n: usize = 0;
    defer for (cmds[0..n]) |*c| {
        c.signal(.KILL);
        c.reap(io);
    };
    while (n < limit) : (n += 1) cmds[n] = try Command.spawn(io, .{ .argv = &.{ "/bin/sleep", "30" }, .pgid = 0 }, .{});
    const more: std.process.SpawnOptions = .{ .argv = &.{ "/bin/sh", "-c", "exit 7" }, .pgid = 0 };
    try std.testing.expectError(error.TooManyCommands, Command.spawn(io, more, .{}));
    n -= 1;
    cmds[n].signal(.KILL);
    try std.testing.expectEqual(Child.Term{ .signal = .KILL }, cmds[n].waitExit());
    cmds[n].reap(io);
    var c = try Command.spawn(io, more, .{});
    try std.testing.expectEqual(Child.Term{ .exited = 7 }, c.waitExit());
    // It has exited, but its id is not free yet.
    try posix.kill(c.pid, @fromBackingInt(@intCast(0)));
    c.reap(io);
    try std.testing.expectError(error.ProcessNotFound, posix.kill(c.pid, @fromBackingInt(@intCast(0))));
    // Its place in the table may have another group by now.
    var next = try Command.spawn(io, .{ .argv = &.{ "/bin/sleep", "30" }, .pgid = 0 }, .{});
    c.signal(.KILL);
    try io.sleep(.fromMilliseconds(50), .awake);
    try posix.kill(next.pid, @fromBackingInt(@intCast(0)));
    next.signal(.TERM);
    try std.testing.expectEqual(Child.Term{ .signal = .TERM }, next.waitExit());
    next.reap(io);
}

test "M3b R35: the table holds the parent's and 4 children's commands" {
    try std.testing.expectEqual(@as(usize, 512), max_groups);
    try std.testing.expectEqual(max_groups, table_limit);
}
