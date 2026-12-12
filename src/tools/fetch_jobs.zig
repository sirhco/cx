//! Runs `web_fetch` requests so that a stopped one never holds up the turn. A request runs on
//! its own task and owns everything it uses but the HTTP client. A stopped one gets
//! `grace_ms` to end; one that does not (a name lookup cannot be interrupted everywhere) is
//! kept here until it ends. At most `max_kept` requests exist at once, running and kept
//! together. The client must outlive `deinit`.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const net = shared.net;

pub const FetchJobs = struct {
    /// Hard cap on requests that run or are kept.
    pub const max_kept = 4;
    const poll_ms = 50;

    pub const FetchFn = *const fn (*net.Client, std.mem.Allocator, []const u8, net.WebOptions) anyerror!net.WebResponse;

    gpa: std.mem.Allocator,
    grace_ms: u32 = 250,
    /// Replaced by tests.
    fetchFn: FetchFn = fetchWeb,
    mutex: std.Io.Mutex = .init,
    /// `running + kept.items.len` is never above `max_kept`. Both are guarded by `mutex`.
    running: usize = 0,
    kept: std.ArrayList(*Job) = .empty,

    pub fn init(gpa: std.mem.Allocator) FetchJobs {
        return .{ .gpa = gpa };
    }

    /// Waits for every kept request, then frees them.
    pub fn deinit(self: *FetchJobs, io: std.Io) void {
        for (self.kept.items) |job| job.finish(io);
        self.kept.deinit(self.gpa);
    }

    /// Whether `deinit` would have to wait.
    pub fn busy(self: *FetchJobs, io: std.Io) bool {
        self.reapEnded(io);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.kept.items.len > 0;
    }

    /// `net.Client.fetchWeb` that returns `error.Cancelled` soon after `cancel` is set,
    /// `error.Canceled` when this task is cancelled, `error.Timeout` after `timeout_ms`, and
    /// `error.TooManyFetches` while `max_kept` others run or are kept. The response
    /// belongs to the caller (`deinit(self.gpa)`).
    pub fn fetch(self: *FetchJobs, io: std.Io, client: *net.Client, url: []const u8, opts: net.WebOptions, cancel: *const std.atomic.Value(bool), timeout_ms: i64) !net.WebResponse {
        if (!self.admit(io)) return error.TooManyFetches;
        var kept = false;
        defer if (!kept) self.leave(io);
        const job = try self.gpa.create(Job);
        job.* = .{ .gpa = self.gpa, .client = client, .url = &.{}, .opts = opts, .fetchFn = self.fetchFn };
        job.url = self.gpa.dupe(u8, url) catch |e| {
            self.gpa.destroy(job);
            return e;
        };
        job.fut = io.concurrent(Job.main, .{ job, io }) catch |e| {
            self.gpa.free(job.url);
            self.gpa.destroy(job);
            return e;
        };
        const start = nowMs(io);
        while (true) {
            job.done.waitTimeout(io, after(poll_ms)) catch |e| switch (e) {
                error.Timeout => {},
                error.Canceled => {
                    kept = self.giveUp(io, job);
                    return error.Canceled;
                },
            };
            if (job.done.isSet()) {
                const result = job.result;
                job.result = error.Taken;
                job.finish(io);
                return result;
            }
            const stop: anyerror = if (cancel.load(.acquire)) error.Cancelled else if (nowMs(io) - start >= timeout_ms) error.Timeout else continue;
            kept = self.giveUp(io, job);
            return stop;
        }
    }

    /// Takes a place for a request that will run; false when there is none.
    fn admit(self: *FetchJobs, io: std.Io) bool {
        self.reapEnded(io);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.running + self.kept.items.len >= max_kept) return false;
        self.running += 1;
        return true;
    }

    /// Gives back the place of a request that ended.
    fn leave(self: *FetchJobs, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.running -= 1;
    }

    fn reapEnded(self: *FetchJobs, io: std.Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var i: usize = 0;
        while (i < self.kept.items.len) {
            if (self.kept.items[i].reaped.isSet()) self.kept.swapRemove(i).finish(io) else i += 1;
        }
    }

    /// Stops `job` and frees it, or keeps it, with its place, when it does not end in time.
    /// Returns whether it was kept.
    fn giveUp(self: *FetchJobs, io: std.Io, job: *Job) bool {
        const was = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(was);
        job.reaper = io.concurrent(Job.reap, .{ job, io }) catch null;
        if (job.reaper != null) {
            job.reaped.waitTimeout(io, after(self.grace_ms)) catch {};
            if (!job.reaped.isSet()) {
                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                if (self.kept.append(self.gpa, job)) |_| {
                    self.running -= 1;
                    return true;
                } else |_| {}
            }
        }
        job.finish(io);
        return false;
    }
};

const Job = struct {
    gpa: std.mem.Allocator,
    client: *net.Client,
    url: []const u8,
    opts: net.WebOptions,
    fetchFn: FetchJobs.FetchFn,
    result: anyerror!net.WebResponse = error.Taken,
    done: std.Io.Event = .unset,
    fut: std.Io.Future(void) = undefined,
    reaper: ?std.Io.Future(void) = null,
    reaped: std.Io.Event = .unset,

    fn main(job: *Job, io: std.Io) void {
        job.result = job.fetchFn(job.client, job.gpa, job.url, job.opts);
        job.done.set(io);
    }

    fn reap(job: *Job, io: std.Io) void {
        job.fut.cancel(io);
        job.reaped.set(io);
    }

    /// Waits for the task to end and frees the job with a response nobody took.
    fn finish(job: *Job, io: std.Io) void {
        if (job.reaper) |*r| r.await(io) else job.fut.cancel(io);
        if (job.result) |r| {
            var res = r;
            res.deinit(job.gpa);
        } else |_| {}
        job.gpa.free(job.url);
        job.gpa.destroy(job);
    }
};

fn fetchWeb(client: *net.Client, gpa: std.mem.Allocator, url: []const u8, opts: net.WebOptions) anyerror!net.WebResponse {
    return client.fetchWeb(gpa, url, opts);
}

fn after(ms: u32) std.Io.Timeout {
    return .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } };
}

fn nowMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

// ---------------------------------------------------------------- tests

/// Like a name lookup that cannot be interrupted.
fn stubborn(_: *net.Client, _: std.mem.Allocator, _: []const u8, _: net.WebOptions) anyerror!net.WebResponse {
    const io = std.testing.io;
    _ = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(.unblocked);
    io.sleep(.fromMilliseconds(1500), .awake) catch {};
    return error.Late;
}

test "R11: a fetch that cannot be interrupted is left behind within 400 ms, and a fifth is refused" {
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    var client = try net.Client.init(std.testing.allocator, io, &env);
    defer client.deinit();
    var jobs = FetchJobs.init(std.testing.allocator);
    defer jobs.deinit(io);
    jobs.fetchFn = stubborn;
    jobs.grace_ms = 20;
    const cancel = std.atomic.Value(bool).init(true);
    for (0..FetchJobs.max_kept) |_| {
        const t0 = nowMs(io);
        try std.testing.expectError(error.Cancelled, jobs.fetch(io, &client, "http://x/", .{ .limit = 1 }, &cancel, 60_000));
        try std.testing.expect(nowMs(io) - t0 < 400);
    }
    try std.testing.expect(jobs.busy(io));
    try std.testing.expectError(error.TooManyFetches, jobs.fetch(io, &client, "http://x/", .{ .limit = 1 }, &cancel, 60_000));
}

test "fetches that run at the same time never get past the cap" {
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    var client = try net.Client.init(std.testing.allocator, io, &env);
    defer client.deinit();
    var jobs = FetchJobs.init(std.testing.allocator);
    defer jobs.deinit(io);
    jobs.fetchFn = stubborn;
    jobs.grace_ms = 20;
    const S = struct {
        fn go(j: *FetchJobs, c: *net.Client, cancel: *const std.atomic.Value(bool)) anyerror {
            if (j.fetch(std.testing.io, c, "http://x/", .{ .limit = 1 }, cancel, 60_000)) |_| unreachable else |e| return e;
        }
    };
    const cancel = std.atomic.Value(bool).init(true);
    var futs: [2 * FetchJobs.max_kept]std.Io.Future(anyerror) = undefined;
    for (&futs) |*f| f.* = try io.concurrent(S.go, .{ &jobs, &client, &cancel });
    var refused: usize = 0;
    for (&futs) |*f| if (f.await(io) == error.TooManyFetches) {
        refused += 1;
    };
    try std.testing.expectEqual(futs.len - FetchJobs.max_kept, refused);
    try std.testing.expectEqual(FetchJobs.max_kept, jobs.kept.items.len);
}
