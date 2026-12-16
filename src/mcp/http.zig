//! A remote MCP server (M3a R15, R16, R17, R18): streamable HTTP, and the 2024-11-05 HTTP+SSE
//! transport when `initialize` gets 404 or 405. Every request goes through `shared/net.zig`.
//!
//! Each message is posted on a task of the transport's own group (`tasks`), so the client's
//! deadline and Esc bound every wait: a request's `send` returns once its task started, and its
//! reply (a JSON body, or the `message` events of an SSE body) reaches the client through
//! `deliver` on that task; a notification or a response waits for its POST, at most the server's
//! `timeout_ms`, and no longer than the client stays open. The POST itself runs on a second task
//! that the job's task cancels when the POST is given up: when the request's cancel notification
//! comes (`later`, after Esc or the call's deadline), when a cancel notification's own second
//! passes, or when `shutdown` cancels the group. Redirects are never followed, a session id is
//! checked before it is kept, and the old transport's endpoint must keep the URL's origin.
//!
//! Locks. `Http.mutex` guards the session, the version, the endpoint, the list of request jobs
//! and the start of every task of the group; it is held only for short steps, never across a
//! wait, a POST or a call into the client.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const shared = @import("../shared/shared.zig");
const config = @import("../config/config.zig");
const client = @import("client.zig");
const jsonrpc = @import("jsonrpc.zig");
const sse = @import("sse.zig");
const content = @import("content.zig");

const net = shared.net;

/// The JSON-RPC error code of the reply cx makes for a non-2xx status (R15).
pub const http_status_code: i64 = -32000;
/// How long `shutdown` waits for the session's DELETE (R17).
const delete_wait_ms = 1000;
/// R17: how long `shutdown` waits for its tasks and the DELETE in all.
const stop_wait_ms = 1400;
/// What `stopTask` keeps of the deadline for itself after the DELETE.
const delete_margin_ms = 100;

const StopState = enum(u8) { ending, deleting, leaked };
/// R18: how long a cancel notification's POST may take, and how many may wait at once.
const later_wait_ms = 1000;
pub const max_later = 8;
/// R30: request POSTs in flight at once. The client lets 64 requests wait; a POST whose request
/// it gave up on ends with the request's cancel notification.
const max_requests = 2 * client.max_waiting;
const poll_ms = 50;
/// R15: what a request gets when the reply to its POST ends without its response.
pub const no_answer_text = "the server ended its reply without an answer";
/// The most of a reply's media type that a reason quotes.
const max_shown_type = 64;

pub const Options = struct {
    url: []const u8,
    headers: []const config.mcp_rules.Pair = &.{},
    /// The bearer token; the caller checked it with `headerSafe`.
    bearer: ?[]const u8 = null,
    timeout_ms: u32,
};

/// R4: a value that may go into a header: no CR, LF or NUL (std asserts the first two).
pub fn headerSafe(value: []const u8) bool {
    return net.headerSafe(value);
}

/// What a POST needs of the shared state, copied under the mutex.
const Snapshot = struct {
    session: ?[]const u8,
    version: ?[]const u8,
    endpoint: ?[]const u8,
    legacy: bool,
};

/// One message to post. Its task holds one reference; a notification's or a response's `send`
/// holds another while it waits.
const Job = struct {
    h: *Http,
    bytes: []u8,
    /// A request's id, when it is an integer (cx's are): its cancel notification ends its POST.
    id: ?i64,
    /// In `Http.requests` while its task runs.
    listed: bool,
    /// A cancel notification's: its POST is given up after this long.
    limit_ms: ?u32,
    /// Counted in `Http.later_jobs`.
    later: bool,
    refs: std.atomic.Value(u8),
    /// The job's task ended: the POST finished or was given up.
    done: Io.Event = .unset,
    /// The POST finished, or is to be given up.
    stop: Io.Event = .unset,
    /// Given up by cx (its request's cancel notification, a cancel notification's second, the
    /// group's cancel): what the POST then fails with is not the server's doing, and nothing is
    /// reported. std reports a read cut off by a cancel as `error.ReadFailed`, not `Canceled`, so
    /// without this a POST that cx gave up would fail a server that works.
    aborted: std.atomic.Value(bool) = .init(false),
    /// The POST ended by itself: set by `postTask` before `stop`.
    posted: std.atomic.Value(bool) = .init(false),
    /// R15: a reply to the request was delivered (only the job's own task touches it).
    answered: bool = false,

    /// The job's task: the POST on a second task, which this one cancels once `stop` is set, the
    /// limit passed, or the group was cancelled.
    fn run(j: *Job) Io.Cancelable!void {
        const h = j.h;
        defer {
            h.unlist(j);
            if (j.later) _ = h.later_jobs.fetchSub(1, .acq_rel);
            j.done.set(h.io);
            j.release();
        }
        // Without a second task the POST runs here: `shutdown` still ends it, a cancel
        // notification does not (best effort, as R18 allows).
        var inner = h.io.concurrent(postTask, .{j}) catch return h.post(j);
        // The POST task's own result: it ends here, cancelled or done.
        defer inner.cancel(h.io) catch {};
        // Runs before that cancel: a POST that did not end by itself is given up by cx.
        defer if (!j.posted.load(.acquire)) j.aborted.store(true, .release);
        if (j.limit_ms) |ms| {
            j.stop.waitTimeout(h.io, .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } }) catch |e| switch (e) {
                error.Timeout => {},
                error.Canceled => return error.Canceled,
            };
        } else try j.stop.wait(h.io);
    }

    fn postTask(j: *Job) Io.Cancelable!void {
        defer j.stop.set(j.h.io);
        try j.h.post(j);
        j.posted.store(true, .release);
    }

    fn release(j: *Job) void {
        if (j.refs.fetchSub(1, .acq_rel) != 1) return;
        const gpa = j.h.gpa;
        gpa.free(j.bytes);
        gpa.destroy(j);
    }
};

/// Where a POST's failures go: nowhere once its job was given up. A POST that cx gave up ends
/// with whatever error the cut-off read gives (std: `ReadFailed`), which says nothing about the
/// server; reporting it would make a working server unavailable.
const Post = struct {
    h: *Http,
    /// Null for the event stream.
    j: ?*Job,

    fn fail(p: Post, reason: []const u8) void {
        if (p.j) |j| if (j.aborted.load(.acquire)) return;
        p.h.fail(reason);
    }
};

pub const Http = struct {
    gpa: std.mem.Allocator,
    io: Io,
    net: *net.Client,
    client: *client.Client,
    arena: std.heap.ArenaAllocator,
    url: []const u8,
    user_headers: []const net.Header,
    /// `Bearer <token>`; wiped by `destroy`.
    auth: ?[]u8 = null,
    timeout_ms: u32,
    tasks: Io.Group = .init,
    mutex: Io.Mutex = .init,
    /// Under `mutex`; owned by `gpa`. The session id is wiped when it is freed.
    session: ?[]u8 = null,
    version: ?[]u8 = null,
    endpoint: ?[]u8 = null,
    legacy: bool = false,
    /// Under `mutex`: the request jobs whose tasks run, at most `max_requests`.
    requests: std.ArrayList(*Job) = .empty,
    endpoint_ready: Io.Event = .unset,
    /// No task starts once set; set under `mutex`.
    closed: std.atomic.Value(bool) = .init(false),
    shut: std.atomic.Value(bool) = .init(false),
    /// R18: cancel notifications in flight, at most `max_later`.
    later_jobs: std.atomic.Value(u8) = .init(0),
    /// R17: the task that ends the others (`shutdown`), and its end.
    stopper: ?Io.Future(void) = null,
    stopped: Io.Event = .unset,
    /// `shutdown` stopped waiting for a stuck task: `destroy` frees nothing.
    leaked: std.atomic.Value(bool) = .init(false),
    /// Whether `stopTask` may still begin the DELETE (`ending`), began it, or must not.
    stop_state: std.atomic.Value(StopState) = .init(.ending),
    /// Awake clock, ms: when `shutdown` stops waiting. Set before `stopTask` starts.
    stop_deadline_ms: u64 = 0,
    /// `destroy` ran on a leaked transport (tests: `reclaimForTest` frees it).
    destroyed: bool = false,
    /// Tests: tasks that came back after `shutdown` and stopped at the `shut` check.
    test_turned_back: std.atomic.Value(u32) = .init(0),
    /// Tests: DELETEs begun (before any header check).
    test_deletes: std.atomic.Value(u32) = .init(0),
    /// Tests: each POST first waits this long where no cancel reaches it, as a stuck host
    /// lookup does.
    test_stall_ms: u32 = 0,

    pub fn create(gpa: std.mem.Allocator, io: Io, net_client: *net.Client, c: *client.Client, opts: Options) error{OutOfMemory}!*Http {
        const h = try gpa.create(Http);
        errdefer gpa.destroy(h);
        h.* = .{ .gpa = gpa, .io = io, .net = net_client, .client = c, .arena = .init(gpa), .url = "", .user_headers = &.{}, .timeout_ms = opts.timeout_ms };
        errdefer h.arena.deinit();
        const a = h.arena.allocator();
        h.url = try a.dupe(u8, opts.url);
        const headers = try a.alloc(net.Header, opts.headers.len);
        for (headers, opts.headers) |*x, p| x.* = .{ .name = try a.dupe(u8, p.name), .value = try a.dupe(u8, p.value) };
        h.user_headers = headers;
        try h.requests.ensureTotalCapacity(gpa, max_requests);
        errdefer h.requests.deinit(gpa);
        if (opts.bearer) |b| h.auth = try shared.secret.allocPrint(gpa, "Bearer {s}", .{b});
        return h;
    }

    pub fn transport(h: *Http) client.Transport {
        return .{ .ctx = h, .send = send, .later = later };
    }

    /// R17: the POSTs, the cancel notifications and the event stream end; a streamable session
    /// gets a DELETE with its id, given up by the deadline. Idempotent; not cancellable.
    ///
    /// The ending runs on a task of its own (`stopTask`), and this waits for it at most
    /// `stop_wait_ms`: a cancel cannot cut off a host lookup (std 0.17.1 calls the system's
    /// blocking `getaddrinfo` on macOS and glibc), so a task stuck in one would hold a plain
    /// `Group.cancel` for as long as the lookup takes. Past the wait the transport is `leaked`,
    /// as `Stdio` does with a stuck writer: `destroy` then frees nothing, so the stuck task finds
    /// its memory when it comes back, and the process must end through `std.process.exit`
    /// (`Manager.leaked`), as std's exit would join that task's thread.
    ///
    /// What a stuck task does when it comes back: inside std, the next step after the lookup is
    /// a cancellation point (`error.Canceled`); in cx's code, every task checks `shut` before it
    /// touches the snapshot, a header, `net` or the client (`post`, `stream`, `take`, `fail`),
    /// and `stopTask` makes no DELETE once the leak is declared (`stop_state`). So nothing
    /// reaches a `net.Client` or a client that the caller frees after `destroy`.
    pub fn shutdown(h: *Http) void {
        const was = h.io.swapCancelProtection(.blocked);
        defer _ = h.io.swapCancelProtection(was);
        if (h.shut.swap(true, .acq_rel)) return;
        h.mutex.lockUncancelable(h.io);
        h.closed.store(true, .release);
        h.mutex.unlock(h.io);
        h.endpoint_ready.set(h.io);
        h.stop_deadline_ms = client.awakeMs(h.io) + stop_wait_ms;
        h.stopper = h.io.concurrent(stopTask, .{h}) catch {
            // No task: the ending runs here, unbounded only by a stuck lookup (rare twice over).
            stopTask(h);
            return;
        };
        h.stopped.waitTimeout(h.io, .{ .duration = .{ .raw = .fromMilliseconds(stop_wait_ms), .clock = .awake } }) catch {};
        if (!h.stopped.isSet()) {
            // Before `leaked`: a `stopTask` that has not begun its DELETE now never does.
            _ = h.stop_state.cmpxchgStrong(.ending, .leaked, .acq_rel, .acquire);
            h.leaked.store(true, .release);
            return;
        }
        // Done: only awaited.
        h.stopper.?.await(h.io);
        h.stopper = null;
    }

    /// The group's tasks end, then the DELETE, given up at the deadline less a margin.
    fn stopTask(h: *Http) void {
        defer h.stopped.set(h.io);
        h.tasks.cancel(h.io);
        // `shutdown` gave up on this task: it touches nothing more (the caller may have freed
        // the `net.Client` meanwhile).
        if (h.stop_state.cmpxchgStrong(.ending, .deleting, .acq_rel, .acquire) != null) return;
        const left = h.stop_deadline_ms -| client.awakeMs(h.io) -| delete_margin_ms;
        const wait_ms = @min(delete_wait_ms, left);
        if (wait_ms == 0) return;
        // The snapshot holds the session id: its memory is wiped when it is freed.
        var wiping: shared.secret.Wiping = .init(h.gpa);
        var arena = std.heap.ArenaAllocator.init(wiping.allocator());
        defer arena.deinit();
        const st = h.snapshot(arena.allocator()) catch return;
        if (st.legacy or st.session == null) return;
        var done: Io.Event = .unset;
        // On a task of its own, so that a server that does not answer is given up.
        var task = h.io.concurrent(deleteSession, .{ h, arena.allocator(), st, &done }) catch return;
        done.waitTimeout(h.io, .{ .duration = .{ .raw = .fromMilliseconds(@intCast(wait_ms)), .clock = .awake } }) catch {};
        // The DELETE task's own result.
        task.cancel(h.io) catch {};
    }

    /// Whether `shutdown` had to leave a task that no cancel reached.
    pub fn isLeaked(h: *const Http) bool {
        return h.leaked.load(.acquire);
    }

    /// Frees the transport, unless `shutdown` had to leave it to a stuck task (`leaked`): then
    /// its secrets are wiped in place and its memory is left to that task.
    pub fn destroy(h: *Http) void {
        h.shutdown();
        h.wipeSecrets();
        if (h.leaked.load(.acquire)) {
            h.destroyed = true;
            return;
        }
        h.free();
    }

    fn free(h: *Http) void {
        const gpa = h.gpa;
        if (h.auth) |x| gpa.free(x);
        if (h.session) |x| gpa.free(x);
        if (h.version) |x| gpa.free(x);
        if (h.endpoint) |x| gpa.free(x);
        h.requests.deinit(gpa);
        h.arena.deinit();
        gpa.destroy(h);
    }

    /// The bearer token, the header values and the session id, overwritten in place. Under
    /// `mutex`: a leaked task may still read them (it sends nothing with them: see `shutdown`).
    fn wipeSecrets(h: *Http) void {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        if (h.auth) |x| std.crypto.secureZero(u8, x);
        for (h.user_headers) |x| std.crypto.secureZero(u8, @constCast(x.value));
        if (h.session) |x| std.crypto.secureZero(u8, x);
    }

    /// Tests: waits for a leaked transport's stuck task, then frees what `destroy` left.
    /// Returns what the test counters say.
    pub fn reclaimForTest(h: *Http) Reclaimed {
        if (!builtin.is_test) @compileError("tests only");
        h.stopped.waitUncancelable(h.io);
        if (h.stopper) |*f| f.await(h.io);
        h.stopper = null;
        const n: Reclaimed = .{ .turned_back = h.test_turned_back.load(.acquire), .deletes = h.test_deletes.load(.acquire) };
        if (h.destroyed) h.free();
        return n;
    }

    pub const Reclaimed = struct { turned_back: u32, deletes: u32 };

    fn send(ctx: *anyopaque, bytes: []const u8) client.Transport.Error!void {
        const h: *Http = @ptrCast(@alignCast(ctx));
        if (bytes.len > jsonrpc.max_message_bytes) return error.TooLarge;
        const kind = classify(h.gpa, bytes) orelse {
            h.fail("cx ran out of memory");
            return error.Closed;
        };
        const j = h.start(bytes, .{ .refs = if (kind.request) 1 else 2, .id = kind.id, .listed = kind.request }) catch |e| {
            switch (e) {
                error.Closed => {},
                error.NoTask => h.fail("cx could not start a task for the server"),
                error.TooMany => h.fail("too many requests in flight"),
                error.OutOfMemory => h.fail("cx ran out of memory"),
            }
            return error.Closed;
        };
        if (kind.request) return;
        defer j.release();
        return h.waitPosted(j);
    }

    /// A notification's or a response's POST: at most `timeout_ms`, and no longer than the
    /// transport and the client are open. `Canceled` only for this task's own cancel.
    fn waitPosted(h: *Http, j: *Job) client.Transport.Error!void {
        const deadline = client.awakeMs(h.io) +| h.timeout_ms;
        while (!j.done.isSet()) {
            if (h.closed.load(.acquire) or h.client.isClosed()) return error.Closed;
            const now = client.awakeMs(h.io);
            if (now >= deadline) {
                var buf: [64]u8 = undefined;
                h.fail(std.fmt.bufPrint(&buf, "no answer within {d} ms", .{h.timeout_ms}) catch "no answer");
                return error.Closed;
            }
            const slice: i64 = @intCast(@min(poll_ms, deadline - now));
            j.done.waitTimeout(h.io, .{ .duration = .{ .raw = .fromMilliseconds(slice), .clock = .awake } }) catch |e| switch (e) {
                error.Timeout => {},
                error.Canceled => return error.Canceled,
            };
        }
        if (h.closed.load(.acquire)) return error.Closed;
    }

    /// R18: `notifications/cancelled`. The POST of the request it names is given up; the
    /// notification is posted on a task of its own and given up after 1 s; the caller does not
    /// wait. Past `max_later` in flight, or without a task, it is dropped.
    fn later(ctx: *anyopaque, bytes: []const u8) void {
        const h: *Http = @ptrCast(@alignCast(ctx));
        h.abort(bytes);
        if (h.later_jobs.fetchAdd(1, .acq_rel) >= max_later) {
            _ = h.later_jobs.fetchSub(1, .acq_rel);
            return;
        }
        _ = h.start(bytes, .{ .refs = 1, .limit_ms = later_wait_ms, .later = true }) catch {
            _ = h.later_jobs.fetchSub(1, .acq_rel);
        };
    }

    /// Ends the POST of the request that the cancel notification `bytes` names.
    fn abort(h: *Http, bytes: []const u8) void {
        var arena = std.heap.ArenaAllocator.init(h.gpa);
        defer arena.deinit();
        const m = jsonrpc.parse(arena.allocator(), bytes) catch return;
        const n = switch (m) {
            .notification => |n| n,
            else => return,
        };
        const p = n.params orelse return;
        if (p != .object) return;
        const id = p.object.get("requestId") orelse return;
        if (id != .integer) return;
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        for (h.requests.items) |j| if (j.id == id.integer) {
            j.aborted.store(true, .release);
            j.stop.set(h.io);
        };
    }

    const Start = struct {
        refs: u8,
        id: ?i64 = null,
        listed: bool = false,
        limit_ms: ?u32 = null,
        later: bool = false,
    };

    /// Posts `bytes` on a task of the group; never on the calling task. `Closed` when the
    /// transport is closed, `NoTask` when no task could start.
    fn start(h: *Http, bytes: []const u8, o: Start) error{ Closed, NoTask, TooMany, OutOfMemory }!*Job {
        const own = try h.gpa.dupe(u8, bytes);
        errdefer h.gpa.free(own);
        const j = try h.gpa.create(Job);
        errdefer h.gpa.destroy(j);
        j.* = .{ .h = h, .bytes = own, .id = o.id, .listed = o.listed, .limit_ms = o.limit_ms, .later = o.later, .refs = .init(o.refs) };
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        if (h.closed.load(.acquire)) return error.Closed;
        if (o.listed) {
            if (h.requests.items.len >= max_requests) return error.TooMany;
            h.requests.appendAssumeCapacity(j);
        }
        h.tasks.concurrent(h.io, Job.run, .{j}) catch {
            if (o.listed) _ = h.requests.pop();
            return error.NoTask;
        };
        return j;
    }

    fn unlist(h: *Http, j: *Job) void {
        if (!j.listed) return;
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        for (h.requests.items, 0..) |x, i| if (x == j) {
            _ = h.requests.swapRemove(i);
            return;
        };
    }

    fn post(h: *Http, j: *Job) Io.Cancelable!void {
        if (builtin.is_test and h.test_stall_ms > 0) {
            const was = h.io.swapCancelProtection(.blocked);
            h.io.sleep(.fromMilliseconds(h.test_stall_ms), .awake) catch {};
            _ = h.io.swapCancelProtection(was);
        }
        // A task that comes back after `shutdown` (a stuck lookup's) touches nothing more.
        if (h.shut.load(.acquire)) {
            if (builtin.is_test) _ = h.test_turned_back.fetchAdd(1, .monotonic);
            return error.Canceled;
        }
        // The snapshot and the headers hold the session id and the bearer token: wiped when freed.
        var wiping: shared.secret.Wiping = .init(h.gpa);
        var arena = std.heap.ArenaAllocator.init(wiping.allocator());
        defer arena.deinit();
        const a = arena.allocator();
        const p: Post = .{ .h = h, .j = j };
        const req: ?jsonrpc.Request = if (jsonrpc.parse(a, j.bytes)) |m| switch (m) {
            .request => |r| r,
            else => null,
        } else |_| null;
        h.exchange(a, p, j.bytes, req) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            error.OutOfMemory => p.fail("cx ran out of memory"),
        };
    }

    /// R15, R16: one POST and what its reply says.
    fn exchange(h: *Http, a: std.mem.Allocator, p: Post, bytes: []const u8, req: ?jsonrpc.Request) error{ Canceled, OutOfMemory }!void {
        const st = try h.snapshot(a);
        const headers = try h.headersFor(a, st, "application/json, text/event-stream");
        var s = h.net.open(.POST, st.endpoint orelse h.url, headers, bytes) catch |e| return netError(p, e);
        defer s.deinit();
        const initializing = if (req) |r| std.mem.eql(u8, r.method, "initialize") else false;
        if (s.status >= 300 and s.status < 400) return p.fail("redirected to another address");
        if (!st.legacy and initializing and st.session == null and (s.status == 404 or s.status == 405))
            return h.fallBack(a, p, bytes, req.?);
        if (s.status == 404 and st.session != null) return p.fail("session ended");
        if (s.status < 200 or s.status >= 300) {
            const r = req orelse return; // nothing waits for a notification or a response
            const msg = try jsonrpc.errorResponse(a, r.id_json, http_status_code, try std.fmt.allocPrint(a, "HTTP status {d}", .{s.status}));
            return h.take(a, p, msg, false);
        }
        if (st.legacy or req == null) return; // the reply comes on the event stream, or none is due
        if (initializing) if (s.session_id) |id| {
            // Checked before it is kept, so a bad one never reaches a header (R15).
            if (!jsonrpc.checkSessionId(id)) return p.fail("invalid session id");
            try h.keepSession(id);
        };
        switch (jsonrpc.replyKind(s.content_type)) {
            .json => {
                const body = s.reader().allocRemaining(a, .limited(jsonrpc.max_message_bytes)) catch |e| return switch (e) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.StreamTooLong => p.fail("protocol error: a message is larger than 4 MiB"),
                    error.ReadFailed => p.fail("the connection to the server broke"),
                };
                try h.take(a, p, body, initializing);
            },
            .sse => if (!try h.readEvents(a, p, s.reader(), initializing)) return,
            .other => return p.fail(try std.fmt.allocPrint(a, "protocol error: a reply of Content-Type \"{s}\"", .{try shownType(a, s.content_type)})),
        }
        // The whole reply was read: a request it did not answer would otherwise wait for its
        // deadline (5 minutes for a call) with nothing said.
        const j = p.j orelse return;
        if (j.answered or j.aborted.load(.acquire) or h.closed.load(.acquire)) return;
        const msg = try jsonrpc.errorResponse(a, req.?.id_json, http_status_code, no_answer_text);
        if (h.client.deliver(msg)) h.client.flushOutbox();
    }

    /// R16: the event stream, its endpoint, then `initialize` again, to the endpoint.
    fn fallBack(h: *Http, a: std.mem.Allocator, p: Post, bytes: []const u8, req: jsonrpc.Request) error{ Canceled, OutOfMemory }!void {
        h.mutex.lockUncancelable(h.io);
        h.legacy = true;
        const started = !h.closed.load(.acquire) and (if (h.tasks.concurrent(h.io, streamTask, .{h})) |_| true else |_| false);
        h.mutex.unlock(h.io);
        if (!started) return p.fail("cx could not start a task for the server's event stream");
        h.endpoint_ready.waitTimeout(h.io, .{ .duration = .{ .raw = .fromMilliseconds(h.timeout_ms), .clock = .awake } }) catch |e| switch (e) {
            error.Timeout => return p.fail(try std.fmt.allocPrint(a, "no endpoint event within {d} ms", .{h.timeout_ms})),
            error.Canceled => return error.Canceled,
        };
        if (h.closed.load(.acquire)) return;
        return h.exchange(a, p, bytes, req);
    }

    fn streamTask(h: *Http) Io.Cancelable!void {
        var wiping: shared.secret.Wiping = .init(h.gpa);
        var arena = std.heap.ArenaAllocator.init(wiping.allocator());
        defer arena.deinit();
        defer h.endpoint_ready.set(h.io); // a waiter then sees `closed`
        const p: Post = .{ .h = h, .j = null };
        h.stream(arena.allocator(), p) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            error.OutOfMemory => p.fail("cx ran out of memory"),
        };
    }

    fn stream(h: *Http, a: std.mem.Allocator, p: Post) error{ Canceled, OutOfMemory }!void {
        if (h.shut.load(.acquire)) return error.Canceled;
        const st = try h.snapshot(a);
        var s = h.net.open(.GET, h.url, try h.headersFor(a, st, "text/event-stream"), null) catch |e| return netError(p, e);
        defer s.deinit();
        if (s.status >= 300 and s.status < 400) return p.fail("redirected to another address");
        if (s.status < 200 or s.status >= 300) return p.fail(try std.fmt.allocPrint(a, "the event stream answered with HTTP status {d}", .{s.status}));
        if (jsonrpc.replyKind(s.content_type) != .sse) return p.fail(try std.fmt.allocPrint(a, "protocol error: an event stream of Content-Type \"{s}\"", .{try shownType(a, s.content_type)}));
        _ = try h.readEvents(a, p, s.reader(), false);
        if (!h.closed.load(.acquire)) p.fail("the server closed its event stream");
    }

    /// The events of an SSE body (a reply) or of the event stream (`p.j` null). What one event
    /// needs is allocated in a scratch arena that is reset after it, so a long stream holds no
    /// more than its largest event. True: the body ended; false: it failed or cx closed.
    fn readEvents(h: *Http, a: std.mem.Allocator, p: Post, r: *std.Io.Reader, initializing: bool) error{ Canceled, OutOfMemory }!bool {
        const stream_task = p.j == null;
        var wiping: shared.secret.Wiping = .init(h.gpa);
        var scratch = std.heap.ArenaAllocator.init(wiping.allocator());
        defer scratch.deinit();
        var parser: sse.Parser = .{};
        var buf: std.ArrayList(u8) = .empty;
        while (!h.closed.load(.acquire)) {
            const got = sse.readLine(r, a, &buf) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.TooLarge => return failed(p, "protocol error: an event is larger than 4 MiB"),
                error.ReadFailed => return failed(p, if (stream_task) "the server's event stream broke" else "the connection to the server broke"),
            };
            const mark = got orelse return true;
            const maybe = parser.line(a, &buf, mark) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.TooLarge => return failed(p, "protocol error: an event is larger than 4 MiB"),
            };
            const ev = maybe orelse continue;
            defer {
                std.crypto.secureZero(u8, buf.items);
                buf.clearRetainingCapacity();
                _ = scratch.reset(.retain_capacity);
            }
            const data = ev.data orelse continue;
            if (std.mem.eql(u8, ev.name, "endpoint")) {
                if (stream_task) try h.keepEndpoint(scratch.allocator(), p, data);
            } else if (std.mem.eql(u8, ev.name, "message") and data.len > 0) {
                try h.take(scratch.allocator(), p, data, initializing);
            }
        }
        return false;
    }

    /// One message from the server. The version of an `initialize` reply is kept before the
    /// client sees the reply, so `notifications/initialized` already carries it.
    fn take(h: *Http, a: std.mem.Allocator, p: Post, msg: []const u8, initializing: bool) error{OutOfMemory}!void {
        if (h.shut.load(.acquire)) return; // the client may be gone
        if (initializing) try h.keepVersion(a, msg);
        if (p.j) |j| if (!j.answered) if (j.id) |id| {
            j.answered = try answers(a, msg, id);
        };
        if (!h.client.deliver(msg)) return p.fail("protocol error: the server sent something that is not a JSON-RPC message");
        h.client.flushOutbox();
    }

    fn keepVersion(h: *Http, a: std.mem.Allocator, msg: []const u8) error{OutOfMemory}!void {
        const m = jsonrpc.parse(a, msg) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        const value = switch (m) {
            .result => |r| r.value,
            else => return,
        };
        // One of cx's own constants: never server text in a header.
        const got = jsonrpc.parseInitialize(value) catch return;
        const own = try h.gpa.dupe(u8, got.version);
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        if (h.version) |old| h.gpa.free(old);
        h.version = own;
    }

    fn keepSession(h: *Http, id: []const u8) error{OutOfMemory}!void {
        const own = try h.gpa.dupe(u8, id);
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        if (h.session) |old| shared.secret.zeroAndFree(h.gpa, old);
        h.session = own;
    }

    fn keepEndpoint(h: *Http, a: std.mem.Allocator, p: Post, data: []const u8) error{OutOfMemory}!void {
        const url = sse.endpointUrl(a, h.url, data) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            error.OtherOrigin => p.fail("endpoint on another origin"),
            error.Invalid => p.fail("protocol error: the endpoint event does not hold a URL"),
        };
        const own = try h.gpa.dupe(u8, url);
        h.mutex.lockUncancelable(h.io);
        const first = h.endpoint == null;
        if (first) h.endpoint = own;
        h.mutex.unlock(h.io);
        if (first) h.endpoint_ready.set(h.io) else h.gpa.free(own);
    }

    fn snapshot(h: *Http, a: std.mem.Allocator) error{OutOfMemory}!Snapshot {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        return .{
            .session = if (h.session) |x| try a.dupe(u8, x) else null,
            .version = if (h.version) |x| try a.dupe(u8, x) else null,
            .endpoint = if (h.endpoint) |x| try a.dupe(u8, x) else null,
            .legacy = h.legacy,
        };
    }

    /// R15: `Accept`, the user's headers, the bearer token, and for streamable HTTP the session
    /// id and the protocol version once they are known. `net.open` sets `Content-Type`.
    fn headersFor(h: *Http, a: std.mem.Allocator, st: Snapshot, accept: []const u8) error{OutOfMemory}![]const net.Header {
        var list: std.ArrayList(net.Header) = .empty;
        try list.append(a, .{ .name = "accept", .value = accept });
        try list.appendSlice(a, h.user_headers);
        if (h.auth) |x| try list.append(a, .{ .name = "authorization", .value = x });
        if (!st.legacy) {
            if (st.session) |x| try list.append(a, .{ .name = "mcp-session-id", .value = x });
            if (st.version) |x| try list.append(a, .{ .name = "mcp-protocol-version", .value = x });
        }
        return list.items;
    }

    /// The connection is gone: the client fails what waits, and a waiter for the endpoint wakes.
    /// Nothing once `shutdown` began: what then fails is cx's own doing.
    fn fail(h: *Http, reason: []const u8) void {
        if (h.shut.load(.acquire)) return;
        h.closed.store(true, .release);
        h.client.close(reason);
        h.endpoint_ready.set(h.io);
    }
};

/// A failed `net.open`. Names only cx's own error, never the URL (its query may hold a key).
fn netError(p: Post, e: anyerror) error{Canceled}!void {
    if (e == error.Canceled) return error.Canceled;
    if (e == error.HttpsProxyUnsupported) {
        var buf: [512]u8 = undefined;
        return p.fail(net.httpsProxyMessage(&buf, p.h.url));
    }
    // The request went out and the answer broke off: the server was reached.
    if (e == error.ReadFailed or e == error.EndOfStream or e == error.HttpConnectionClosing)
        return p.fail("the connection to the server broke");
    var buf: [160]u8 = undefined;
    p.fail(std.fmt.bufPrint(&buf, "could not reach the server: {s}", .{@errorName(e)}) catch "could not reach the server");
}

/// The media type of a server's `Content-Type`, cut and on one line, for a reason.
fn shownType(a: std.mem.Allocator, content_type: []const u8) error{OutOfMemory}![]const u8 {
    const media = std.mem.trim(u8, content_type[0 .. std.mem.indexOfScalar(u8, content_type, ';') orelse content_type.len], " \t");
    const cut = content.cut(media, max_shown_type);
    return shared.sanitize.line(a, cut) catch return error.OutOfMemory;
}

/// Whether `msg` is the response (a result or an error) to request `id`.
fn answers(a: std.mem.Allocator, msg: []const u8, id: i64) error{OutOfMemory}!bool {
    const m = jsonrpc.parse(a, msg) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else false;
    return switch (m) {
        .result => |r| r.id == id,
        .failure => |f| f.id == id,
        else => false,
    };
}

/// `p.fail(reason)` for a function that says whether a body ended.
fn failed(p: Post, reason: []const u8) bool {
    p.fail(reason);
    return false;
}

fn deleteSession(h: *Http, a: std.mem.Allocator, st: Snapshot, done: *Io.Event) Io.Cancelable!void {
    defer done.set(h.io);
    if (builtin.is_test) _ = h.test_deletes.fetchAdd(1, .monotonic);
    const headers = h.headersFor(a, st, "application/json, text/event-stream") catch return;
    var s = h.net.open(.DELETE, h.url, headers, null) catch |e| {
        if (e == error.Canceled) return error.Canceled;
        return;
    };
    s.deinit();
}

const Kind = struct { request: bool, id: ?i64 };

/// Whether `bytes` is a request, and its id when that is an integer. Null: out of memory.
fn classify(gpa: std.mem.Allocator, bytes: []const u8) ?Kind {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const m = jsonrpc.parse(arena.allocator(), bytes) catch |e| return if (e == error.OutOfMemory) null else .{ .request = false, .id = null };
    return switch (m) {
        .request => |r| .{ .request = true, .id = std.fmt.parseInt(i64, r.id_json, 10) catch null },
        else => .{ .request = false, .id = null },
    };
}

test "M3a R4: headerSafe refuses CR, LF and NUL" {
    try std.testing.expect(headerSafe("tok-123 with spaces"));
    for ([_][]const u8{ "a\rb", "a\nb", "a\x00b" }) |v| try std.testing.expect(!headerSafe(v));
}

test "M3a R15: a reason quotes only the media type of a Content-Type, cut and on one line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("text/html", try shownType(a, "text/html; charset=\x1b[31mred"));
    const shown = try shownType(a, "text/\x1b]0;title\x07x\nX-Evil: 1");
    try std.testing.expect(std.mem.indexOfAny(u8, shown, "\x1b\x07\n\r") == null);
    try std.testing.expect((try shownType(a, @import("fuzz_seed").repeat("y", 300))).len <= max_shown_type);
}
