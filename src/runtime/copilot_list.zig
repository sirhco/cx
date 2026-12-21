//! ML R8–R12: Copilot's own model list. Once per runtime, after the first paint (the terminal
//! UI) or once a project's runtime has started (`cx acp`), a background task asks GitHub which
//! models the account can use: `GET <copilot base URL>/models`. Nothing waits for it.
//!
//! Two tasks:
//! - the outer task checks the Copilot credential (on macOS it may run `security`), starts the
//!   inner task, polls it against `deadline_ms`, publishes the result and calls the wake;
//! - the inner task builds the headers in wiped memory, sends the request and parses the reply.
//!
//! Who owns what:
//! - `mutex` guards `state` and `wake`, nothing else. A leaf lock: only `Wake.f` runs under it,
//!   which writes a byte to a pipe and takes no lock.
//! - `started`, `outer`, `gw`: the caller's thread (`start`, `stopEnd`, `deinit`). ACP calls them
//!   from its reader task, the UI from its loop. `std.Io.Future` is not thread-safe.
//! - `inner`: the outer task only. The outer task never returns before the inner one has ended,
//!   so cancelling and awaiting `outer` (in `deinit`) waits for both.
//! - `got`, `reason_buf`: written by the inner task before it sets `inner_done`, read by the
//!   outer task after.
//! - `arena`: the entries of a `ready` list, written by the inner task, never changed once
//!   published, freed by `deinit` after both tasks ended. Readers keep the slices until then.
//! - `stop`, `leaks`: atomics; `done`, `inner_done`: events. No lock.
//!
//! Shutdown (R12): `stopBegin` clears the wake and sets `stop`; the outer task sees it within
//! `poll_ms` and cancels the inner one. `stopEnd` waits for `done` until the shutdown's deadline
//! and sets `leaks` when it has not come (a name lookup cannot always be interrupted); front ends
//! then end the process instead of calling `deinit`. `deinit` cancels the outer task and waits
//! for it with no bound.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const gateway = @import("../gateway/gateway.zig");
const mcp = @import("../mcp/mcp.zig");
const net = shared.net;

pub const Entry = gateway.copilot_models.Entry;

/// R11: how long the request may take, measured by the outer task.
pub const default_deadline_ms: u32 = 10_000;
/// R12: how long `shutdownServers` waits for the tasks.
pub const default_stop_wait_ms: u32 = 250;
/// R9: the most of a reply that is read.
pub const max_reply_bytes: usize = 1 << 20;
const poll_ms: u32 = 20;
/// The headers are those of a Chat Completions request (no `anthropic-version`): R8.
const header_model = "gpt-4.1";
const check_ref = "copilot/" ++ header_model;

/// `net.Client.fetchAll` for a GET without a body; tests put in one that ignores cancel.
pub const FetchFn = *const fn (client: *net.Client, gpa: std.mem.Allocator, url: []const u8, headers: []const net.Header, limit: usize) anyerror!net.Fetched;

/// What the attempt has come to.
pub const View = union(enum) {
    /// Not started; or ended with no request (no Copilot credential) or stopped: nothing to say.
    none,
    /// The attempt runs.
    pending,
    /// R10: Copilot's models, in its order. Valid until `deinit`.
    ready: []const Entry,
    /// R11: why the built-in rows stay: `HTTP <status>`, `timed out`, `no models`,
    /// `reply too large` or an error name. Never the body or the token. Valid until `deinit`.
    failed: []const u8,
};

/// The inner task's result.
const Got = union(enum) { canceled, ready: []const Entry, failed: []const u8 };

pub const CopilotList = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    /// Tests set these before `start` (`stop_wait_ms`: before `shutdownServers`).
    deadline_ms: u32 = default_deadline_ms,
    stop_wait_ms: u32 = default_stop_wait_ms,
    fetch_fn: FetchFn = fetchAll,

    mutex: std.Io.Mutex = .init,
    state: View = .none,
    wake: ?mcp.manager.Wake = null,

    stop: std.atomic.Value(bool) = .init(false),
    /// R12: set by `stopEnd` when the outer task had not ended in time; never cleared, so a late
    /// end of the task cannot hide it.
    leaks: std.atomic.Value(bool) = .init(false),
    /// Set by the outer task as its last step (or by `start` when it could not spawn it).
    done: std.Io.Event = .unset,

    started: bool = false,
    outer: ?std.Io.Future(void) = null,
    gw: *gateway.Gateway = undefined,

    inner: ?std.Io.Future(void) = null,
    inner_done: std.Io.Event = .unset,
    got: Got = .canceled,
    reason_buf: [16]u8 = undefined,

    pub fn init(gpa: std.mem.Allocator, io: std.Io) CopilotList {
        return .{ .gpa = gpa, .io = io, .arena = .init(gpa) };
    }

    /// R8: starts the outer task and returns at once; no I/O, so the UI loop and ACP's server
    /// mutex may call it. Later calls do nothing. `gw` must outlive `deinit`.
    pub fn start(l: *CopilotList, gw: *gateway.Gateway, wake: ?mcp.manager.Wake) void {
        if (l.started) return;
        l.started = true;
        l.gw = gw;
        l.mutex.lockUncancelable(l.io);
        l.wake = wake;
        l.state = .pending;
        l.mutex.unlock(l.io);
        l.outer = l.io.concurrent(outerMain, .{l}) catch {
            // R8: before the credential is known, so no note (a user without a Copilot sign-in
            // must not see one); the built-in rows stay.
            l.finish(.none);
            return;
        };
    }

    /// The state, read under the lock.
    pub fn view(l: *CopilotList) View {
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        return l.state;
    }

    /// R12 steps 1 and 2: the wake goes, so it never runs after a front end closed what it
    /// writes to; the outer task stops at its next poll. No wait.
    pub fn stopBegin(l: *CopilotList) void {
        l.mutex.lockUncancelable(l.io);
        l.wake = null;
        l.mutex.unlock(l.io);
        l.stop.store(true, .release);
    }

    /// R12 steps 3 and 4: waits for the outer task until `until_ms` (awake clock) at most, and
    /// marks it leaked when it has not ended by then.
    pub fn stopEnd(l: *CopilotList, until_ms: i64) void {
        if (l.outer == null) return; // never started, or it could not be spawned
        const was = l.io.swapCancelProtection(.blocked);
        defer _ = l.io.swapCancelProtection(was);
        const left = until_ms - nowMs(l.io);
        if (left > 0) l.done.waitTimeout(l.io, after(@intCast(left))) catch |e| switch (e) {
            error.Timeout => {},
            error.Canceled => unreachable, // under cancel protection
        };
        if (!l.done.isSet()) l.leaks.store(true, .release);
    }

    /// R12: cancels a request that still runs and waits for both tasks with no bound, then frees
    /// the entries. Front ends never get here with a leaked task (`Runtime.leaked`).
    pub fn deinit(l: *CopilotList) void {
        if (l.outer) |*f| f.cancel(l.io);
        l.outer = null;
        l.arena.deinit();
    }

    /// Sets the state and calls the wake, under the lock.
    fn publish(l: *CopilotList, v: View) void {
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        l.state = v;
        if (l.wake) |w| w.f(w.ctx);
    }

    /// The outer task's last step.
    fn finish(l: *CopilotList, v: ?View) void {
        if (v) |x| l.publish(x);
        l.done.set(l.io);
    }

    fn outerMain(l: *CopilotList) void {
        const io = l.io;
        // R8: the first step, inside the task. Without a credential: no request, no note.
        const signed_in = gateway.secrets.hasCredential(l.gw, check_ref) catch |e| switch (e) {
            error.Canceled => {
                io.recancel();
                return l.finish(.none);
            },
            // R8: the credential is not known, so no note, as without one.
            error.OutOfMemory => return l.finish(.none),
        };
        if (!signed_in or l.stop.load(.acquire)) return l.finish(.none);
        // R11: after a credential was found a failure gets the note, with its error name.
        l.inner = io.concurrent(innerMain, .{l}) catch |e| return l.finish(.{ .failed = @errorName(e) });
        const t0 = nowMs(io);
        while (true) {
            l.inner_done.waitTimeout(io, after(poll_ms)) catch |e| switch (e) {
                error.Timeout => {},
                // `deinit`: never reported as a failure.
                error.Canceled => {
                    l.endInner();
                    io.recancel();
                    return l.finish(.none);
                },
            };
            if (l.inner_done.isSet()) {
                l.endInner();
                return l.finish(switch (l.got) {
                    .canceled => .none,
                    .ready => |entries| .{ .ready = entries },
                    .failed => |reason| .{ .failed = reason },
                });
            }
            if (l.stop.load(.acquire)) {
                l.endInner();
                return l.finish(.none);
            }
            if (nowMs(io) - t0 >= l.deadline_ms) {
                // Before the cancel: a lookup that cannot be interrupted must not hold the note.
                l.publish(.{ .failed = "timed out" });
                l.endInner();
                return l.finish(null);
            }
        }
    }

    /// Cancels the inner task and waits for it; for one that has ended, only collects it.
    fn endInner(l: *CopilotList) void {
        if (l.inner) |*f| f.cancel(l.io);
        l.inner = null;
    }

    fn innerMain(l: *CopilotList) void {
        l.got = l.request() catch |e| blk: {
            if (e == error.Canceled) {
                // The rule: a cancel is never swallowed. This task ends right after.
                l.io.recancel();
                break :blk .canceled;
            }
            break :blk .{ .failed = @errorName(e) };
        };
        l.inner_done.set(l.io);
    }

    /// R8, R9: the request and its reply.
    fn request(l: *CopilotList) anyerror!Got {
        const gw = l.gw;
        const p = try gateway.providers.resolve("copilot", header_model, gw.cfg.provider.map.get("copilot"));
        // The token and the headers live only in wiped memory, wiped when the request ends.
        var wiping: shared.secret.Wiping = .init(l.gpa);
        var arena = std.heap.ArenaAllocator.init(wiping.allocator());
        defer arena.deinit();
        const a = arena.allocator();
        const now_ms = std.Io.Timestamp.now(l.io, .real).toMilliseconds();
        const auth_headers = try gw.creds.headers(a, "copilot", .bearer, .oauth_token, now_ms);
        var fixed_buf: [6]net.Header = undefined;
        const headers = try std.mem.concat(a, net.Header, &.{ auth_headers, gateway.providers.fixedHeaders(p, .user, &fixed_buf) });
        const url = try std.fmt.allocPrint(a, "{s}/models", .{std.mem.trimEnd(u8, p.base_url, "/")});
        const reply = l.fetch_fn(gw.net, l.gpa, url, headers, max_reply_bytes) catch |e| {
            if (e == error.StreamTooLong) return .{ .failed = "reply too large" };
            return e;
        };
        defer l.gpa.free(reply.body);
        // R11: the status only, never the body.
        if (reply.status != 200) return .{ .failed = std.fmt.bufPrint(&l.reason_buf, "HTTP {d}", .{reply.status}) catch unreachable };
        // The parse tree goes with `scratch`; only the entries are kept.
        var scratch = std.heap.ArenaAllocator.init(l.gpa);
        defer scratch.deinit();
        const parsed = try gateway.copilot_models.parse(scratch.allocator(), reply.body);
        if (parsed.len == 0) return .{ .failed = "no models" };
        const keep = l.arena.allocator();
        const entries = try keep.alloc(Entry, parsed.len);
        for (parsed, entries) |e, *o| o.* = .{ .id = try keep.dupe(u8, e.id), .context_window = e.context_window };
        return .{ .ready = entries };
    }
};

fn fetchAll(client: *net.Client, gpa: std.mem.Allocator, url: []const u8, headers: []const net.Header, limit: usize) anyerror!net.Fetched {
    return client.fetchAll(gpa, .GET, url, headers, null, limit);
}

fn after(ms: u32) std.Io.Timeout {
    return .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } };
}

fn nowMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

// ------------------------------------------------- for tests (runtime, UI and ACP)

/// Tests: a `home/auth.json` (plain, as with `CX_NO_KEYCHAIN=1`) with a made-up Copilot token.
pub const test_auth_json = "{\"copilot\":{\"oauth\":{\"refresh_token\":\"\",\"access_token\":\"copilot-access-fake-ml\"}}}";

/// Tests: a reply that keeps `gpt-4.1` (64,000 context) and `o9-copilot-only` (none), and drops
/// an embeddings model.
pub const test_reply_body = "{\"data\":[{\"id\":\"gpt-4.1\",\"capabilities\":{\"type\":\"chat\",\"limits\":{\"max_context_window_tokens\":64000}}},{\"id\":\"o9-copilot-only\"},{\"id\":\"text-embedding-3-small\",\"capabilities\":{\"type\":\"embeddings\"}}]}";

/// Tests: a whole HTTP response, e.g. `response(a, "403 Forbidden", "{}")`.
pub fn response(a: std.mem.Allocator, status_line: []const u8, body: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ status_line, body.len, body });
}

/// Tests: a loopback stand-in for Copilot's base URL. Each request gets `reply`; with `reply`
/// null the first request is held open, silent, until `deinit`. With `gated`, nothing is
/// answered before `open`.
pub const TestServer = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    lb: net.Loopback,
    reply: ?[]const u8,
    gated: bool,
    gate: std.Io.Event = .unset,
    /// Requests read so far.
    requests: std.atomic.Value(u32) = .init(0),
    /// The first request's `<METHOD> <target>` line and its header lines; set before
    /// `requests` becomes 1.
    first: ?[]u8 = null,
    task: std.Io.Future(void) = undefined,

    pub fn start(gpa: std.mem.Allocator, io: std.Io, reply: ?[]const u8, gated: bool) !*TestServer {
        const s = try gpa.create(TestServer);
        errdefer gpa.destroy(s);
        s.* = .{ .gpa = gpa, .io = io, .lb = try net.Loopback.listen(io), .reply = reply, .gated = gated };
        errdefer s.lb.deinit(io);
        s.task = try io.concurrent(serve, .{s});
        return s;
    }

    fn serve(s: *TestServer) void {
        while (true) {
            var req = s.lb.acceptRequest(s.gpa, s.io, 1 << 10) catch return;
            if (s.first == null) s.first = std.fmt.allocPrint(s.gpa, "{s} {s}\n{s}", .{ req.method, req.target, req.head }) catch null;
            req.deinit(s.gpa);
            _ = s.requests.fetchAdd(1, .release);
            if (s.gated) s.gate.wait(s.io) catch return;
            const bytes = s.reply orelse {
                s.io.sleep(.fromSeconds(60), .awake) catch {};
                return;
            };
            s.lb.respondRaw(s.io, bytes) catch {};
        }
    }

    /// Lets a gated server answer.
    pub fn open(s: *TestServer) void {
        s.gate.set(s.io);
    }

    /// A config with `fake/m` as the model and this server as Copilot's base URL.
    pub fn config(s: *const TestServer, a: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(a, "{{\"model\":\"fake/m\",\"provider\":{{\"copilot\":{{\"baseURL\":\"http://127.0.0.1:{d}\"}}}}}}", .{s.lb.port()});
    }

    pub fn deinit(s: *TestServer) void {
        s.task.cancel(s.io);
        s.lb.deinit(s.io);
        if (s.first) |f| s.gpa.free(f);
        s.gpa.destroy(s);
    }
};
