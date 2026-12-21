//! Background shell jobs for the `shell` tool. Each job runs in its own process group
//! with `AI_AGENT=cx` (see `shared.process.childEnv`). Its stdout and stderr share one
//! pipe that a pump task copies into the job's log file, so the log has a hard size
//! cap: past `max_log_bytes` the oldest output is dropped and the newest
//! `rotate_keep_bytes` kept. A second task waits for the direct child's exit, and reaps it
//! once the log pipe is at its end as well.
//!
//! Job ids are small integers assigned here; ids from the model are only looked up,
//! never used to build paths. `stop` and `deinit` signal the whole group (SIGTERM, then
//! SIGKILL) and wait for the reap.
//!
//! A group is signalled only while the job's direct child is running or something in
//! the group still holds the log pipe open. Until both are done the child is at least a
//! zombie, which keeps the group's id from being reused (see `shared.process.Command`). A
//! background member that exited its parent and redirected its output elsewhere is not
//! tracked after that.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const File = Io.File;
const Child = std.process.Child;
const shared = @import("../shared/shared.zig");

/// Most jobs at once. When all slots are taken, the oldest finished job is forgotten
/// (its log stays); with eight still running, `start` fails with `error.TooManyJobs`.
pub const max_jobs = 8;
/// Most ids tried in one `startInSession` to find one without a log.
const max_log_tries = 10_000;
/// Hard cap on one job's log file.
pub const max_log_bytes: u64 = 8 << 20;
/// Newest bytes kept when the log reaches the cap.
pub const rotate_keep_bytes: u64 = 1 << 20;
/// SIGTERM to SIGKILL.
pub const stop_grace_ms = 300;
const poll_ms = 20;
comptime {
    // With room for the command in the foreground and the helpers that get credentials.
    std.debug.assert(shared.process.max_groups >= 2 * max_jobs);
}
/// How long `killRunning` waits for its turn; `stop` needs up to about 500 ms.
const kill_wait_ms = 600;
/// How long `status` and `join` let the pump copy what an exited job left in the pipe.
const drain_limit_ms = 200;
const drain_poll_ms = 5;
const pump_chunk = 64 * 1024;
/// Tests set this to make the pump lag behind the job: the delay before each log write.
var test_pump_delay_ms: u32 = 0;
const rotated_notice = "[cx: earlier output dropped; the log is capped at 8 MiB]\n";

pub const Status = struct {
    running: bool,
    /// Set once the job exited normally; null while running or after a signal.
    exit_code: ?u8,
    /// The last `tail_bytes` of the log. Owned by the `gpa` passed to `status`.
    output_tail: []u8,
};

const Job = struct {
    id: u32,
    cmd: shared.process.Command,
    log: File,
    log_len: u64 = 0,
    log_mutex: Io.Mutex = .init,
    pipe: File,
    term: ?Child.Term = null,
    exited: std.atomic.Value(bool) = .init(false),
    drained: std.atomic.Value(bool) = .init(false),
    /// Set with `drained`.
    pipe_done: Io.Event = .unset,
    reaper: ?Io.Future(void) = null,
    pump: ?Io.Future(void) = null,
    /// Set once a `status` waited for the pump in full; later ones do not wait again.
    drain_waited: bool = false,
    /// Set once the reaper and pump were joined and the files closed.
    joined: bool = false,
    gpa: std.mem.Allocator,

    fn reap(job: *Job, io: Io) void {
        job.term = job.cmd.waitExit();
        job.exited.store(true, .release);
        job.pipe_done.waitUncancelable(io);
        job.cmd.reap(io);
    }

    fn pumpLog(job: *Job, io: Io) void {
        defer {
            job.drained.store(true, .release);
            job.pipe_done.set(io);
        }
        var buf: [pump_chunk]u8 = undefined;
        while (true) {
            const n = job.pipe.readStreaming(io, &.{&buf}) catch return;
            if (n == 0) continue;
            if (builtin.is_test and test_pump_delay_ms > 0) io.sleep(.fromMilliseconds(test_pump_delay_ms), .awake) catch return;
            // A full disk loses output, not the job.
            job.append(io, buf[0..n]) catch |e| if (e == error.Canceled) return;
        }
    }

    fn append(job: *Job, io: Io, bytes: []const u8) !void {
        try job.log_mutex.lock(io);
        defer job.log_mutex.unlock(io);
        if (job.log_len + bytes.len > max_log_bytes) try job.rotate(io);
        try job.log.writePositionalAll(io, bytes, job.log_len);
        job.log_len += bytes.len;
    }

    /// Keeps the newest `rotate_keep_bytes` behind a notice. Holds `log_mutex`.
    fn rotate(job: *Job, io: Io) !void {
        const keep = @min(job.log_len, rotate_keep_bytes);
        const buf = try job.gpa.alloc(u8, rotated_notice.len + keep);
        defer job.gpa.free(buf);
        @memcpy(buf[0..rotated_notice.len], rotated_notice);
        const got = try job.log.readPositionalAll(io, buf[rotated_notice.len..], job.log_len - keep);
        const total = rotated_notice.len + got;
        try job.log.writePositionalAll(io, buf[0..total], 0);
        try job.log.setLength(io, total);
        job.log_len = total;
    }

    fn tail(job: *Job, io: Io, gpa: std.mem.Allocator, tail_bytes: usize) ![]u8 {
        try job.log_mutex.lock(io);
        defer job.log_mutex.unlock(io);
        const n: usize = @intCast(@min(job.log_len, tail_bytes));
        const out = try gpa.alloc(u8, n);
        errdefer gpa.free(out);
        const got = try job.log.readPositionalAll(io, out, job.log_len - n);
        return gpa.realloc(out, got);
    }

    /// Waits for the pump to reach the end of the pipe, at most `drain_limit_ms`, as a
    /// process that outlives the job can hold the pipe open.
    fn awaitDrain(job: *const Job, io: Io) Io.Cancelable!void {
        var waited: u32 = 0;
        while (!job.drained.load(.acquire) and waited < drain_limit_ms) : (waited += drain_poll_ms)
            try io.sleep(.fromMilliseconds(drain_poll_ms), .awake);
    }

    /// True while the direct child runs or a group member still holds the log pipe.
    fn live(job: *const Job) bool {
        return !job.exited.load(.acquire) or !job.drained.load(.acquire);
    }

    /// Kills what is left, reaps, stops the pump and closes the pipe. The log stays open
    /// for `status` until `destroy`. Idempotent. A cancel of the calling task waits until it
    /// is done: passed on to the reaper, it would leave a zombie.
    fn join(job: *Job, io: Io) void {
        if (job.joined) return;
        const was = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(was);
        if (job.live()) job.cmd.signal(.KILL);
        while (!job.exited.load(.acquire)) io.sleep(.fromMilliseconds(1), .awake) catch unreachable; // blocked
        // Give the pump a moment to copy what the pipe still holds, then interrupt a
        // read that a process outside the group keeps open.
        job.awaitDrain(io) catch unreachable; // blocked
        if (job.pump) |*f| f.cancel(io);
        if (job.reaper) |*f| f.await(io);
        job.pipe.close(io);
        job.joined = true;
    }

    fn destroy(job: *Job, io: Io) void {
        job.join(io);
        job.log.close(io);
        job.gpa.destroy(job);
    }
};

pub const ShellJobs = struct {
    gpa: std.mem.Allocator,
    /// The id the next `start` will return.
    next_id: u32 = 1,
    jobs: std.ArrayList(*Job) = .empty,
    mutex: Io.Mutex = .init,

    pub fn init(gpa: std.mem.Allocator) ShellJobs {
        return .{ .gpa = gpa };
    }

    /// Kills every job's process group and reaps it.
    pub fn deinit(self: *ShellJobs, io: Io) void {
        for (self.jobs.items) |job| job.destroy(io);
        self.jobs.deinit(self.gpa);
    }

    /// The jobs that `deinit` would have to kill: their shell still runs, or something it
    /// started holds the log pipe open.
    pub fn liveCount(self: *const ShellJobs) usize {
        var n: usize = 0;
        for (self.jobs.items) |job| n += @intFromBool(job.live());
        return n;
    }

    /// Kills every job's process group and does nothing else, for a process that is about to
    /// end. Waits a moment for a call that still uses the jobs, then gives up.
    pub fn killRunning(self: *ShellJobs, io: Io) void {
        const was = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(was);
        var waited: u32 = 0;
        while (!self.mutex.tryLock()) : (waited += poll_ms) {
            if (waited >= kill_wait_ms) return;
            io.sleep(.fromMilliseconds(poll_ms), .awake) catch unreachable; // blocked
        }
        defer self.mutex.unlock(io);
        for (self.jobs.items) |job| if (job.live()) job.cmd.signal(.KILL);
    }

    /// Starts `command` (an argv) in `cwd` with its output in `log_path`, a new file:
    /// `error.PathAlreadyExists` if there is one. Returns the job id.
    pub fn start(self: *ShellJobs, io: Io, env: *const std.process.Environ.Map, cwd: []const u8, command: []const []const u8, log_path: []const u8) !u32 {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        try self.makeRoom(io);
        return self.startLocked(io, env, cwd, command, try createLog(io, log_path));
    }

    /// `start` with the log at `<session_dir>/blobs/job-<id>.log`, the id and path picked
    /// under the lock so concurrent starts never share a log. Ids whose log exists are
    /// skipped: it belongs to an earlier job of the session, maybe from another cx process.
    /// `error.TooManyJobLogs` after `max_log_tries` of them; the next call goes on from there.
    pub fn startInSession(self: *ShellJobs, io: Io, env: *const std.process.Environ.Map, cwd: []const u8, command: []const []const u8, session_dir: []const u8) !u32 {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        try self.makeRoom(io);
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        for (0..max_log_tries) |_| {
            const log_path = try std.fmt.bufPrint(&buf, "{s}/blobs/job-{d}.log", .{ session_dir, self.next_id });
            const log = createLog(io, log_path) catch |e| switch (e) {
                error.PathAlreadyExists => {
                    self.next_id += 1;
                    continue;
                },
                else => return e,
            };
            return self.startLocked(io, env, cwd, command, log);
        }
        return error.TooManyJobLogs;
    }

    /// Never opens a file that is there already.
    fn createLog(io: Io, path: []const u8) !File {
        return Io.Dir.cwd().createFile(io, path, .{ .read = true, .exclusive = true, .permissions = log_perm });
    }

    /// Takes over `log`, also on failure. The caller made room for the job.
    fn startLocked(self: *ShellJobs, io: Io, env: *const std.process.Environ.Map, cwd: []const u8, command: []const []const u8, log: File) !u32 {
        errdefer log.close(io);
        const gpa = self.gpa;
        try self.jobs.ensureUnusedCapacity(gpa, 1);
        const fds = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
        const pipe_r: File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
        const pipe_w: File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
        errdefer pipe_r.close(io);
        var child_env = shared.process.childEnv(gpa, env) catch |e| {
            pipe_w.close(io);
            return e;
        };
        defer child_env.deinit();
        const spawned = shared.process.Command.spawn(io, .{
            .argv = command,
            .cwd = .{ .path = cwd },
            .environ_map = &child_env,
            .stdin = .ignore,
            .stdout = .{ .file = pipe_w },
            .stderr = .{ .file = pipe_w },
            .pgid = 0,
            // C1 R7 (D4): a background job cannot reach the terminal (`/dev/tty`).
        }, .{ .new_session = true, .gpa = gpa });
        pipe_w.close(io);
        var cmd = try spawned;

        // From here on a cancel waits: the clean-up below must reap the child.
        const was = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(was);
        const job = gpa.create(Job) catch |e| {
            cmd.signal(.KILL);
            cmd.reap(io);
            return e;
        };
        job.* = .{ .id = self.next_id, .cmd = cmd, .log = log, .pipe = pipe_r, .gpa = gpa };
        errdefer gpa.destroy(job);
        job.reaper = io.concurrent(Job.reap, .{ job, io }) catch |e| {
            job.cmd.signal(.KILL);
            job.cmd.reap(io);
            return e;
        };
        job.pump = io.concurrent(Job.pumpLog, .{ job, io }) catch |e| {
            job.cmd.signal(.KILL);
            job.pipe_done.set(io);
            job.reaper.?.await(io);
            return e;
        };
        self.jobs.appendAssumeCapacity(job);
        self.next_id += 1;
        return job.id;
    }

    /// Frees a slot by forgetting the oldest finished job; fails when all are running.
    fn makeRoom(self: *ShellJobs, io: Io) !void {
        if (self.jobs.items.len < max_jobs) return;
        for (self.jobs.items, 0..) |job, i| {
            if (job.live()) continue;
            job.destroy(io);
            _ = self.jobs.orderedRemove(i);
            return;
        }
        return error.TooManyJobs;
    }

    fn find(self: *ShellJobs, id: u32) !*Job {
        for (self.jobs.items) |job| if (job.id == id) return job;
        return error.UnknownJob;
    }

    /// The first call after the job exited may wait up to `drain_limit_ms`, with other calls
    /// held off meanwhile, so that the tail has everything the job wrote.
    pub fn status(self: *ShellJobs, io: Io, gpa: std.mem.Allocator, id: u32, tail_bytes: usize) !Status {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        const job = try self.find(id);
        const running = !job.exited.load(.acquire);
        if (!running and !job.drain_waited) {
            try job.awaitDrain(io);
            job.drain_waited = true;
        }
        const code: ?u8 = if (running) null else if (job.term) |t| switch (t) {
            .exited => |c| c,
            else => null,
        } else null;
        return .{ .running = running, .exit_code = code, .output_tail = try job.tail(io, gpa, tail_bytes) };
    }

    /// SIGTERM to the job's group, SIGKILL after `stop_grace_ms`, then reap. Stopping a
    /// finished job only kills group members that still hold its log open. A cancel of the
    /// calling task cuts the wait short; the job is ended before that is reported.
    pub fn stop(self: *ShellJobs, io: Io, id: u32) !void {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        const job = try self.find(id);
        if (job.joined) return;
        if (!job.exited.load(.acquire)) {
            job.cmd.signal(.TERM);
            var waited: u32 = 0;
            while (!job.exited.load(.acquire) and waited < stop_grace_ms) : (waited += poll_ms)
                io.sleep(.fromMilliseconds(poll_ms), .awake) catch |e| {
                    job.join(io);
                    return e;
                };
        }
        job.join(io);
    }
};

const log_perm: File.Permissions = if (@hasDecl(File.Permissions, "fromMode")) .fromMode(0o600) else .default_file;

fn testEnv(gpa: std.mem.Allocator) !std.process.Environ.Map {
    var env: std.process.Environ.Map = .init(gpa);
    errdefer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    return env;
}

fn waitExited(jobs: *ShellJobs, io: Io, id: u32) !Status {
    var i: usize = 0;
    while (i < 200) : (i += 1) {
        const s = try jobs.status(io, std.testing.allocator, id, 4096);
        if (!s.running) return s;
        std.testing.allocator.free(s.output_tail);
        try io.sleep(.fromMilliseconds(20), .awake);
    }
    return error.JobStillRunning;
}

fn expectGone(io: Io, pid: std.posix.pid_t) !void {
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

test "a job's output, exit code and AI_AGENT reach status" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try testEnv(gpa);
    defer env.deinit();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const log = try std.fs.path.join(gpa, &.{ dir, "job.log" });
    defer gpa.free(log);
    var jobs = ShellJobs.init(gpa);
    defer jobs.deinit(io);
    const id = try jobs.start(io, &env, dir, &.{ "/bin/sh", "-c", "echo $AI_AGENT; pwd; echo err >&2; exit 3" }, log);
    try std.testing.expectEqual(@as(u32, 1), id);
    try std.testing.expectEqual(@as(u32, 2), jobs.next_id);
    const s = try waitExited(&jobs, io, id);
    defer gpa.free(s.output_tail);
    try std.testing.expectEqual(@as(?u8, 3), s.exit_code);
    try std.testing.expect(std.mem.startsWith(u8, s.output_tail, "cx\n"));
    try std.testing.expect(std.mem.indexOf(u8, s.output_tail, "err\n") != null);
    try std.testing.expectError(error.UnknownJob, jobs.status(io, gpa, 99, 10));
    try std.testing.expectError(error.UnknownJob, jobs.stop(io, 99));
}

test "stop and deinit kill the whole group, even a member ignoring SIGTERM" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try testEnv(gpa);
    defer env.deinit();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    try tmp.dir.createDirPath(io, "blobs");
    var jobs = ShellJobs.init(gpa);
    var pids: [2]std.posix.pid_t = undefined;
    for (&pids) |*pid| {
        const id = try jobs.startInSession(io, &env, dir, &.{ "/bin/sh", "-c", "trap '' TERM; sleep 30 & echo $!; wait" }, dir);
        var i: usize = 0;
        const line = while (i < 100) : (i += 1) {
            const s = try jobs.status(io, gpa, id, 64);
            defer gpa.free(s.output_tail);
            if (std.mem.indexOfScalar(u8, s.output_tail, '\n')) |nl| {
                pid.* = try std.fmt.parseInt(std.posix.pid_t, s.output_tail[0..nl], 10);
                break true;
            }
            try io.sleep(.fromMilliseconds(20), .awake);
        } else false;
        try std.testing.expect(line);
    }
    // Each log is named by its internal id.
    try tmp.dir.access(io, "blobs/job-1.log", .{});
    try tmp.dir.access(io, "blobs/job-2.log", .{});
    try jobs.stop(io, 1);
    const s = try jobs.status(io, gpa, 1, 10);
    gpa.free(s.output_tail);
    try std.testing.expect(!s.running);
    try expectGone(io, pids[0]);
    jobs.deinit(io);
    try expectGone(io, pids[1]);
}

test "the log stays under its cap and keeps the newest output" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try testEnv(gpa);
    defer env.deinit();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const log = try std.fs.path.join(gpa, &.{ dir, "big.log" });
    defer gpa.free(log);
    var jobs = ShellJobs.init(gpa);
    defer jobs.deinit(io);
    const id = try jobs.start(io, &env, dir, &.{ "/bin/sh", "-c", "head -c 20000000 /dev/zero; echo END" }, log);
    const s = try waitExited(&jobs, io, id);
    gpa.free(s.output_tail);
    try jobs.stop(io, id); // joins the pump, so the log is complete
    const st = try tmp.dir.statFile(io, "big.log", .{});
    try std.testing.expect(st.size <= max_log_bytes);
    const t = try jobs.status(io, gpa, id, 4);
    defer gpa.free(t.output_tail);
    try std.testing.expectEqualStrings("END\n", t.output_tail);
}

test "at most max_jobs run at once; finished jobs make room" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try testEnv(gpa);
    defer env.deinit();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    var jobs = ShellJobs.init(gpa);
    defer jobs.deinit(io);
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const quick = try jobs.start(io, &env, dir, &.{ "/bin/sh", "-c", "exit 0" }, try std.fmt.bufPrint(&path_buf, "{s}/q.log", .{dir}));
    gpa.free((try waitExited(&jobs, io, quick)).output_tail);
    for (1..max_jobs) |k| {
        const p = try std.fmt.bufPrint(&path_buf, "{s}/s{d}.log", .{ dir, k });
        _ = try jobs.start(io, &env, dir, &.{ "/bin/sleep", "30" }, p);
    }
    // Eight records, one finished: the finished one is forgotten.
    const p9 = try std.fmt.bufPrint(&path_buf, "{s}/s9.log", .{dir});
    _ = try jobs.start(io, &env, dir, &.{ "/bin/sleep", "30" }, p9);
    try std.testing.expectError(error.UnknownJob, jobs.status(io, gpa, quick, 1));
    const p10 = try std.fmt.bufPrint(&path_buf, "{s}/s10.log", .{dir});
    try std.testing.expectError(error.TooManyJobs, jobs.start(io, &env, dir, &.{ "/bin/sleep", "30" }, p10));
}

/// Waits until the job's process was reaped, without `status`.
fn awaitExit(jobs: *ShellJobs, io: Io) !void {
    var i: usize = 0;
    while (i < 4000) : (i += 1) {
        if (jobs.jobs.items[0].exited.load(.acquire)) return;
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.JobStillRunning;
}

test "the first status of a finished job has its last output, however late the pump is" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    defer test_pump_delay_ms = 0;
    for ([_]struct { script: []const u8, delay_ms: u32, len: usize }{
        .{ .script = "echo END; exit 3", .delay_ms = 80, .len = 4 },
        // Several pipe buffers; the last one is still in the pipe when the job exits.
        .{ .script = "head -c 300000 /dev/zero; echo END; exit 3", .delay_ms = 25, .len = 300_004 },
    }) |c| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var env = try testEnv(gpa);
        defer env.deinit();
        const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(dir);
        const log = try std.fs.path.join(gpa, &.{ dir, "job.log" });
        defer gpa.free(log);
        test_pump_delay_ms = c.delay_ms;
        var jobs = ShellJobs.init(gpa);
        defer jobs.deinit(io);
        const id = try jobs.start(io, &env, dir, &.{ "/bin/sh", "-c", c.script }, log);
        try awaitExit(&jobs, io);
        const s = try jobs.status(io, gpa, id, 1 << 20);
        defer gpa.free(s.output_tail);
        try std.testing.expect(!s.running);
        try std.testing.expectEqual(@as(?u8, 3), s.exit_code);
        try std.testing.expectEqual(c.len, s.output_tail.len);
        try std.testing.expect(std.mem.endsWith(u8, s.output_tail, "END\n"));
    }
}

test "a finished job whose child holds the pipe delays one status only, and a cancel ends that wait" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try testEnv(gpa);
    defer env.deinit();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const log = try std.fs.path.join(gpa, &.{ dir, "job.log" });
    defer gpa.free(log);
    var jobs = ShellJobs.init(gpa);
    defer jobs.deinit(io);
    const id = try jobs.start(io, &env, dir, &.{ "/bin/sh", "-c", "sleep 30 & echo END; exit 3" }, log);
    try awaitExit(&jobs, io);

    var fut = try io.concurrent(ShellJobs.status, .{ &jobs, io, gpa, id, 64 });
    try io.sleep(.fromMilliseconds(30), .awake); // well inside the wait
    if (fut.cancel(io)) |s| {
        gpa.free(s.output_tail);
        return error.TestExpectedCanceled;
    } else |e| try std.testing.expectEqual(error.Canceled, e);

    // The cancelled call released the lock; the next one waits, the others do not.
    const start = Io.Timestamp.now(io, .awake).toMilliseconds();
    for (0..20) |_| {
        const s = try jobs.status(io, gpa, id, 64);
        defer gpa.free(s.output_tail);
        try std.testing.expect(!s.running);
        try std.testing.expectEqual(@as(?u8, 3), s.exit_code);
        try std.testing.expectEqualStrings("END\n", s.output_tail);
    }
    // 20 full waits would take 4 s.
    try std.testing.expect(Io.Timestamp.now(io, .awake).toMilliseconds() - start < 2000);
    try std.testing.expect(!jobs.jobs.items[0].drained.load(.acquire)); // still held
}

/// A temporary folder with a job in it, for the tests that cancel `stop`.
const StopEnv = struct {
    tmp: std.testing.TmpDir,
    dir: [:0]u8,
    env: std.process.Environ.Map,
    jobs: ShellJobs,

    fn init(script: []const u8) !StopEnv {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        var s: StopEnv = .{ .tmp = std.testing.tmpDir(.{}), .dir = undefined, .env = undefined, .jobs = .init(gpa) };
        errdefer s.tmp.cleanup();
        try s.tmp.dir.createDirPath(io, "blobs");
        s.dir = try s.tmp.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(s.dir);
        s.env = try testEnv(gpa);
        errdefer s.env.deinit();
        _ = try s.jobs.startInSession(io, &s.env, s.dir, &.{ "/bin/sh", "-c", script }, s.dir);
        return s;
    }

    fn deinit(s: *StopEnv) void {
        s.jobs.deinit(std.testing.io);
        s.env.deinit();
        std.testing.allocator.free(s.dir);
        s.tmp.cleanup();
    }
};

test "a cancel while stop waits for a stubborn job still ends and reaps it" {
    const io = std.testing.io;
    var s = try StopEnv.init("trap '' TERM; echo up; while :; do sleep 1; done");
    defer s.deinit();
    const job = s.jobs.jobs.items[0];
    while (true) {
        const st = try s.jobs.status(io, std.testing.allocator, 1, 64);
        defer std.testing.allocator.free(st.output_tail);
        if (st.output_tail.len > 0) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try std.testing.expectError(error.Canceled, @import("registry.zig").runCanceled(ShellJobs.stop, .{ &s.jobs, io, 1 }));
    try std.testing.expect(job.joined);
    try expectGone(io, job.cmd.pid);
}

test "a cancel while stop waits for the last output is not lost" {
    const io = std.testing.io;
    test_pump_delay_ms = 600;
    defer test_pump_delay_ms = 0;
    var s = try StopEnv.init("echo hi");
    defer s.deinit();
    const job = s.jobs.jobs.items[0];
    while (!job.exited.load(.acquire)) try io.sleep(.fromMilliseconds(1), .awake);
    const S = struct {
        fn go(jobs: *ShellJobs) anyerror!void {
            try jobs.stop(std.testing.io, 1);
            try std.testing.io.checkCancel();
        }
    };
    try std.testing.expectError(error.Canceled, @import("registry.zig").runCanceled(S.go, .{&s.jobs}));
    try std.testing.expect(job.joined);
}

test "a new cx process takes the next free job id and leaves the logs of a resumed session alone" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try testEnv(gpa);
    defer env.deinit();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    try tmp.dir.createDirPath(io, "blobs");
    for ([_][]const u8{ "blobs/job-1.log", "blobs/job-2.log" }) |p| try tmp.dir.writeFile(io, .{ .sub_path = p, .data = "old\n" });
    var jobs = ShellJobs.init(gpa);
    defer jobs.deinit(io);
    const id = try jobs.startInSession(io, &env, dir, &.{ "/bin/sh", "-c", "echo new" }, dir);
    for ([_][]const u8{ "blobs/job-1.log", "blobs/job-2.log" }) |p| {
        const text = try tmp.dir.readFileAlloc(io, p, gpa, .limited(64));
        defer gpa.free(text);
        try std.testing.expectEqualStrings("old\n", text);
    }
    try std.testing.expectEqual(@as(u32, 3), id);
    try tmp.dir.access(io, "blobs/job-3.log", .{});
    try std.testing.expectError(error.UnknownJob, jobs.status(io, gpa, 1, 10));
    try std.testing.expectError(error.UnknownJob, jobs.stop(io, 1));
}

test "killRunning ends every group without touching the jobs, and waits for a call only a moment" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    var env = try testEnv(gpa);
    defer env.deinit();
    var jobs = ShellJobs.init(gpa);
    defer jobs.deinit(io);
    for ([_][]const u8{ "a.log", "b.log" }) |name| {
        const log = try std.fs.path.join(gpa, &.{ base, name });
        defer gpa.free(log);
        _ = try jobs.start(io, &env, base, &.{ "/bin/sh", "-c", "trap '' TERM; sleep 300 & wait" }, log);
    }
    jobs.mutex.lockUncancelable(io);
    jobs.killRunning(io); // returns
    try std.testing.expectEqual(@as(usize, 2), jobs.liveCount());
    jobs.mutex.unlock(io);
    jobs.killRunning(io);
    for (jobs.jobs.items) |job| try expectGone(io, job.cmd.pid);
    const s = try waitExited(&jobs, io, 1);
    defer gpa.free(s.output_tail);
    try std.testing.expectEqual(null, s.exit_code);
    jobs.killRunning(io); // nothing is left to kill
}
