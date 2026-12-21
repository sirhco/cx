//! One connection to an MCP server (M3a R10, R11, R18, R19). cx's requests get integer ids from
//! 1; at most 64 wait at once. Each message from the server goes to `deliver`: a response wakes
//! its request, a `ping` is answered, any other request gets -32601, a request whose id is not a
//! string or an integer gets -32600 with a null id (C1 R22), `list_changed` is noted.
//! Answers wait in an outbox (64) until the transport calls `flushOutbox`, so that a task that
//! reads the server never blocks on its own write.
//!
//! Locks. `Client.mutex` guards the waiting table, the outbox, the transport and the reason; it
//! is held only for short steps that never block (no write, no wait) and is never held across a
//! `Transport.send`. The one order between locks is `Stdio.write_mutex` → `Client.mutex`:
//! `Stdio.send` holds its write lock while a cancel in the middle of a message calls
//! `Stdio.fail` → `Sink.closed` → `close`, which takes `Client.mutex`. Nothing takes them the
//! other way round. So `close` (and `on_closed`, which it calls after unlocking) must not take a
//! lock whose holder may call `send`; and the output task's work (`deliver`, `flushOutbox`)
//! takes `Client.mutex` only for those short steps and `Stdio.write_mutex` cancelably, so that
//! `Stdio.shutdown` can always cancel it and get it back.
const std = @import("std");
const Io = std.Io;
const jsonrpc = @import("jsonrpc.zig");
const names = @import("names.zig");
const content = @import("content.zig");
const stdio = @import("stdio.zig");

pub const max_waiting = 64;
pub const max_outbox = 64;
/// R19, R30: an answer whose id is longer is dropped (an MCP id is a string or a number), so
/// the outbox holds at most 64 short answers.
pub const max_id_bytes = 1024;
pub const max_tools = 1000;
pub const max_pages = 100;
pub const max_kept_bytes = 4 << 20;
pub const call_timeout_ms: u64 = 5 * 60 * 1000;
const poll_ms = 50;
const max_reason_bytes = 512;
/// R18: how long the cancel notice may take to write over stdio.
const notice_wait_ms = 1000;

pub const Transport = struct {
    /// `Canceled` only when the calling task's own cancel was consumed (the caller re-arms it).
    pub const Error = error{ Closed, TooLarge, Canceled };
    ctx: *anyopaque,
    send: *const fn (ctx: *anyopaque, bytes: []const u8) Error!void,
    /// HTTP (Task 15): sends a notification later, on the transport's own task. Null: `send`.
    later: ?*const fn (ctx: *anyopaque, bytes: []const u8) void = null,
    /// `send` can block for as long as the other side does not read (stdio): the client then
    /// writes requests and cancel notices through `sendWatched`.
    blocking: bool = false,
};

pub fn stdioTransport(s: *stdio.Stdio) Transport {
    return .{ .ctx = s, .send = stdioSend, .blocking = true };
}

fn stdioSend(ctx: *anyopaque, bytes: []const u8) Transport.Error!void {
    const s: *stdio.Stdio = @ptrCast(@alignCast(ctx));
    return s.send(bytes);
}

pub const Hook = struct { ctx: *anyopaque, f: *const fn (ctx: *anyopaque, reason: []const u8) void };

/// One offered tool (R5, R21).
pub const Entry = struct {
    /// `mcp__<server>__<tool>`.
    name: []const u8,
    /// As the server names it.
    tool: []const u8,
    /// `[MCP <server>] ` and the cleaned description.
    description: []const u8,
    schema_json: []const u8,
};

pub const Catalog = struct {
    version: []const u8,
    /// As the server sent them; "" when none.
    instructions: []const u8,
    entries: []const Entry,
    /// For `/mcp`: what was left out and why (R5, R11, R21).
    notes: []const []const u8,
};

pub const Reply = union(enum) { result: std.json.Value, failure: jsonrpc.Failure };

pub const Wait = struct {
    deadline_ms: u64,
    cancel: ?*const std.atomic.Value(bool) = null,
    /// Sends `notifications/cancelled` when the wait ends without a reply (calls, R18).
    notify: bool = false,
};

pub const RequestError = error{ OutOfMemory, Canceled, Cancelled, Timeout, Closed, TooManyWaiting, TooLarge };
pub const CallError = error{ OutOfMemory, Canceled, Cancelled, Closed, TooManyWaiting };

const Waiter = struct {
    id: i64,
    done: Io.Event = .unset,
    /// The response, owned by the client's `gpa`.
    reply: ?[]u8 = null,
};

pub fn awakeMs(io: Io) u64 {
    return @intCast(Io.Timestamp.now(io, .awake).toMilliseconds());
}

pub const Client = struct {
    gpa: std.mem.Allocator,
    io: Io,
    /// The server's name, for texts.
    server: []const u8,
    clock: *const fn (io: Io) u64 = awakeMs,
    /// Called once, by the first `close`, outside `mutex`, possibly on a sender that holds
    /// `Stdio.write_mutex`: it must not call `send` nor take a lock whose holder may.
    on_closed: ?Hook = null,
    list_changed: std.atomic.Value(bool) = .init(false),
    mutex: Io.Mutex = .init,
    transport: ?Transport = null,
    next_id: i64 = 1,
    waiting: std.ArrayList(*Waiter) = .empty,
    outbox: std.ArrayList([]u8) = .empty,
    reason_buf: [max_reason_bytes]u8 = undefined,
    reason_len: ?usize = null,

    pub fn init(gpa: std.mem.Allocator, io: Io, server: []const u8) Client {
        return .{ .gpa = gpa, .io = io, .server = server };
    }

    pub fn deinit(c: *Client) void {
        for (c.outbox.items) |b| c.gpa.free(b);
        c.outbox.deinit(c.gpa);
        c.waiting.deinit(c.gpa);
    }

    /// The transport is ready: what waits in the outbox goes out.
    pub fn attach(c: *Client, t: Transport) void {
        c.mutex.lockUncancelable(c.io);
        c.transport = t;
        c.mutex.unlock(c.io);
        c.flushOutbox();
    }

    pub fn sink(c: *Client) stdio.Sink {
        return .{ .ctx = c, .line = sinkLine, .closed = sinkClosed };
    }

    fn sinkLine(ctx: *anyopaque, bytes: []const u8) bool {
        const c: *Client = @ptrCast(@alignCast(ctx));
        const ok = c.deliver(bytes);
        c.flushOutbox();
        return ok;
    }

    fn sinkClosed(ctx: *anyopaque, reason: []const u8) void {
        const c: *Client = @ptrCast(@alignCast(ctx));
        c.close(reason);
    }

    /// The connection is gone: every waiting request ends with `error.Closed`, and so does every
    /// later one. The first call wins; it calls `on_closed`.
    pub fn close(c: *Client, reason: []const u8) void {
        c.mutex.lockUncancelable(c.io);
        const first = c.reason_len == null;
        if (first) {
            const kept = content.cut(reason, max_reason_bytes);
            @memcpy(c.reason_buf[0..kept.len], kept);
            c.reason_len = kept.len;
            for (c.waiting.items) |w| w.done.set(c.io);
            c.waiting.clearRetainingCapacity();
        }
        const hook = c.on_closed;
        c.mutex.unlock(c.io);
        if (first) if (hook) |h| h.f(h.ctx, reason);
    }

    /// Whether `close` ran: the HTTP transport's waits end then too.
    pub fn isClosed(c: *Client) bool {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        return c.reason_len != null;
    }

    pub fn closedReason(c: *Client, a: std.mem.Allocator) error{OutOfMemory}!?[]const u8 {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        const n = c.reason_len orelse return null;
        return try a.dupe(u8, c.reason_buf[0..n]);
    }

    /// One message from the server. False: it is not a JSON-RPC message (or cx ran out of
    /// memory), and the server fails. C1 R22: a request with an id that is not a string or an
    /// integer is answered -32600 with a null id, and the server goes on.
    pub fn deliver(c: *Client, bytes: []const u8) bool {
        var arena = std.heap.ArenaAllocator.init(c.gpa);
        defer arena.deinit();
        const msg = jsonrpc.parse(arena.allocator(), bytes) catch |e| {
            if (e != error.Invalid) return false;
            const id_json = (jsonrpc.badIdRequest(arena.allocator(), bytes) catch return false) orelse return false;
            // Dropped, as an answer with a long id is.
            if (id_json.len > max_id_bytes) return true;
            return c.queue(jsonrpc.errorResponse(c.gpa, "null", jsonrpc.invalid_request, "Invalid Request") catch return false);
        };
        switch (msg) {
            .request => |r| {
                // Malformed for MCP (an id is a string or a number): dropped, not answered.
                if (r.id_json.len > max_id_bytes) return true;
                const answer = (if (std.mem.eql(u8, r.method, "ping"))
                    jsonrpc.response(c.gpa, r.id_json, "{}")
                else
                    jsonrpc.errorResponse(c.gpa, r.id_json, jsonrpc.method_not_found, "Method not found")) catch return false;
                return c.queue(answer);
            },
            .notification => |n| if (std.mem.eql(u8, n.method, "notifications/tools/list_changed")) c.list_changed.store(true, .release),
            .result => |r| c.wake(r.id, bytes),
            .failure => |f| c.wake(f.id, bytes),
        }
        return true;
    }

    /// `answer` (owned, from `c.gpa`) into the outbox, or dropped past `max_outbox`. False when
    /// memory ran out.
    fn queue(c: *Client, answer: []u8) bool {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        if (c.outbox.items.len >= max_outbox) {
            c.gpa.free(answer);
            return true;
        }
        c.outbox.append(c.gpa, answer) catch {
            c.gpa.free(answer);
            return false;
        };
        return true;
    }

    fn wake(c: *Client, id: ?i64, bytes: []const u8) void {
        const want = id orelse return;
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        for (c.waiting.items, 0..) |w, i| if (w.id == want) {
            // Out of memory: the request sees no reply and ends as `Closed`.
            w.reply = c.gpa.dupe(u8, bytes) catch null;
            _ = c.waiting.swapRemove(i);
            w.done.set(c.io);
            return;
        };
    }

    /// Sends the waiting answers, in order. Not under cancel protection: a server that stops
    /// reading its stdin blocks this write, and `Stdio.shutdown` must be able to cancel the
    /// output task that runs it (a cancel in the middle of an answer fails the server).
    pub fn flushOutbox(c: *Client) void {
        while (true) {
            c.mutex.lockUncancelable(c.io);
            const t = c.transport;
            const next: ?[]u8 = if (t != null and c.outbox.items.len > 0) c.outbox.orderedRemove(0) else null;
            c.mutex.unlock(c.io);
            const bytes = next orelse return;
            defer c.gpa.free(bytes);
            t.?.send(t.?.ctx, bytes) catch |e| switch (e) {
                // This answer only: dropped, and the next one goes out.
                error.TooLarge => continue,
                error.Closed => return,
                // The task's own cancel (`Stdio.shutdown` cancelling the output task): re-armed
                // so that the reader that called this ends too, never swallowed.
                error.Canceled => {
                    c.io.recancel();
                    return;
                },
            };
        }
    }

    pub fn request(c: *Client, a: std.mem.Allocator, method: []const u8, params_json: ?[]const u8, wait: Wait) RequestError!Reply {
        const w = try c.gpa.create(Waiter);
        defer c.gpa.destroy(w);
        w.* = .{ .id = 0 };
        defer if (w.reply) |r| c.gpa.free(r);
        const t = blk: {
            c.mutex.lockUncancelable(c.io);
            defer c.mutex.unlock(c.io);
            if (c.reason_len != null) return error.Closed;
            const t = c.transport orelse return error.Closed;
            if (c.waiting.items.len >= max_waiting) return error.TooManyWaiting;
            try c.waiting.ensureUnusedCapacity(c.gpa, 1);
            w.id = c.next_id;
            c.next_id += 1;
            c.waiting.appendAssumeCapacity(w);
            break :blk t;
        };
        defer c.forget(w);
        const msg = try jsonrpc.request(a, w.id, method, params_json);
        if (msg.len > jsonrpc.max_message_bytes) return error.TooLarge;
        // HTTP's `send` returns once its own task started; a stdio write can block on a full
        // pipe, so it runs on a task of its own that Esc and the deadline can end.
        if (!t.blocking) {
            t.send(t.ctx, msg) catch |e| return switch (e) {
                error.Closed => error.Closed,
                error.TooLarge => error.TooLarge,
                error.Canceled => error.Canceled,
            };
        } else try c.sendWatched(t, msg, wait.cancel, wait.deadline_ms -| c.clock(c.io));
        c.awaitReply(w, wait) catch |e| {
            if (wait.notify) switch (e) {
                error.Cancelled => c.cancelled(a, w.id, "cancelled by the user", .now),
                error.Timeout => c.cancelled(a, w.id, "timed out", .now),
                // The task's own cancel: nothing more is written on this task. The notice waits
                // in the outbox (HTTP: `later`) and the cancel is re-armed for the caller.
                error.Canceled => {
                    c.cancelled(a, w.id, "cancelled", .queued);
                    c.io.recancel();
                },
            };
            return e;
        };
        const raw = w.reply orelse return error.Closed;
        const m = jsonrpc.parse(a, raw) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.Closed;
        return switch (m) {
            .result => |r| .{ .result = r.value },
            .failure => |f| .{ .failure = f },
            .request, .notification => error.Closed,
        };
    }

    fn awaitReply(c: *Client, w: *Waiter, wait: Wait) error{ Canceled, Cancelled, Timeout }!void {
        while (!w.done.isSet()) {
            if (wait.cancel) |flag| if (flag.load(.acquire)) return error.Cancelled;
            const now = c.clock(c.io);
            if (now >= wait.deadline_ms) return error.Timeout;
            const slice: i64 = @intCast(@min(poll_ms, wait.deadline_ms - now));
            w.done.waitTimeout(c.io, .{ .duration = .{ .raw = .fromMilliseconds(slice), .clock = .awake } }) catch |e| switch (e) {
                error.Timeout => {},
                error.Canceled => return error.Canceled,
            };
        }
    }

    /// Writes `msg` on a task of its own and waits for it in `poll_ms` slices, so that `cancel`
    /// (Esc) and `limit_ms` (measured on the awake clock, not on the injectable `clock`, whose
    /// test version jumps a minute per reading) bound a write that a server which stopped reading would hold for
    /// ever. A write cut off before it began leaves the server as it was; one cut off in the
    /// middle closes stdin and fails the server (`Stdio.send`). When no task can start, the
    /// server fails: a write on this task would have no bound. A `close` meanwhile (the manager
    /// retiring the server) ends the wait too, so that no request outlives the connection.
    fn sendWatched(c: *Client, t: Transport, msg: []const u8, cancel: ?*const std.atomic.Value(bool), limit_ms: u64) error{ Closed, TooLarge, Canceled, Cancelled, Timeout }!void {
        const deadline_ms = awakeMs(c.io) +| limit_ms;
        var done: Io.Event = .unset;
        var result: Transport.Error!void = {};
        var task = c.io.concurrent(writeTask, .{ c.io, t, msg, &done, &result }) catch {
            c.close("cx could not start a task for the server");
            return error.Closed;
        };
        const stop: ?error{ Canceled, Cancelled, Timeout, Closed } = while (!done.isSet()) {
            if (cancel) |flag| if (flag.load(.acquire)) break error.Cancelled;
            if (c.isClosed()) break error.Closed;
            const now = awakeMs(c.io);
            if (now >= deadline_ms) break error.Timeout;
            const slice: i64 = @intCast(@min(poll_ms, deadline_ms - now));
            done.waitTimeout(c.io, .{ .duration = .{ .raw = .fromMilliseconds(slice), .clock = .awake } }) catch |e| switch (e) {
                error.Timeout => {},
                error.Canceled => break error.Canceled,
            };
        } else null;
        // Ends a write that is still running (a finished one is only awaited).
        task.cancel(c.io);
        if (stop) |e| return e;
        result catch |e| return switch (e) {
            error.Closed => error.Closed,
            error.TooLarge => error.TooLarge,
            // Only `sendWatched` cancels this task, and only when `stop` is set.
            error.Canceled => error.Closed,
        };
    }

    fn writeTask(io: Io, t: Transport, bytes: []const u8, done: *Io.Event, out: *Transport.Error!void) void {
        out.* = t.send(t.ctx, bytes);
        done.set(io);
    }

    fn forget(c: *Client, w: *Waiter) void {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        for (c.waiting.items, 0..) |x, i| if (x == w) {
            _ = c.waiting.swapRemove(i);
            return;
        };
    }

    /// R18: tells the server that cx gave up on `id`. Best effort. `.now`: written on a task of
    /// its own, given up after `notice_wait_ms`. `.queued`: into the outbox (64), never on this
    /// task; over stdio the outbox is flushed only on the output task after the server's next
    /// message, so a server that says nothing more never gets the notice (best effort, as R18
    /// allows). Over HTTP both go to `Transport.later`.
    fn cancelled(c: *Client, a: std.mem.Allocator, id: i64, reason: []const u8, how: enum { now, queued }) void {
        const params = std.fmt.allocPrint(a, "{{\"requestId\":{d},\"reason\":{f}}}", .{ id, std.json.fmt(reason, .{}) }) catch return;
        const msg = jsonrpc.notification(a, "notifications/cancelled", params) catch return;
        c.mutex.lockUncancelable(c.io);
        const t = c.transport;
        c.mutex.unlock(c.io);
        const tr = t orelse return;
        if (tr.later) |later| return later(tr.ctx, msg);
        if (how == .queued) {
            const copy = c.gpa.dupe(u8, msg) catch return;
            c.mutex.lockUncancelable(c.io);
            defer c.mutex.unlock(c.io);
            if (c.outbox.items.len >= max_outbox) return c.gpa.free(copy);
            c.outbox.append(c.gpa, copy) catch c.gpa.free(copy);
            return;
        }
        // A full pipe must not hold the turn: the write is given up after `notice_wait_ms`
        // (which, in the middle of the message, fails the server).
        if (!tr.blocking) {
            tr.send(tr.ctx, msg) catch |e| if (e == error.Canceled) c.io.recancel();
            return;
        }
        c.sendWatched(tr, msg, null, notice_wait_ms) catch |e| {
            // The task's own cancel came meanwhile: re-armed for the caller, never swallowed.
            if (e == error.Canceled) c.io.recancel();
        };
    }

    pub fn notify(c: *Client, a: std.mem.Allocator, method: []const u8, params_json: ?[]const u8) RequestError!void {
        c.mutex.lockUncancelable(c.io);
        const t = if (c.reason_len == null) c.transport else null;
        c.mutex.unlock(c.io);
        const tr = t orelse return error.Closed;
        const msg = try jsonrpc.notification(a, method, params_json);
        tr.send(tr.ctx, msg) catch |e| return switch (e) {
            error.Closed => error.Closed,
            error.TooLarge => error.TooLarge,
            error.Canceled => error.Canceled,
        };
    }

    /// R10, R11: `initialize`, `notifications/initialized` and every `tools/list` page, all
    /// within `timeout_ms`. On `error.Failed`, `why` says why (in `a`).
    pub fn connect(c: *Client, a: std.mem.Allocator, timeout_ms: u32, why: *[]const u8) error{ Failed, OutOfMemory, Canceled }!Catalog {
        const wait: Wait = .{ .deadline_ms = c.clock(c.io) + timeout_ms };
        const init_reply = c.request(a, "initialize", try jsonrpc.initializeParams(a, jsonrpc.protocol_version), wait) catch |e| return c.failed(a, e, timeout_ms, why);
        const init_value = switch (init_reply) {
            .result => |v| v,
            .failure => |f| return give(why, try std.fmt.allocPrint(a, "initialize failed: MCP error {d}: {s}", .{ f.code, content.cut(f.message, 200) })),
        };
        const got = jsonrpc.parseInitialize(init_value) catch |e| return give(why, switch (e) {
            error.Invalid => "protocol error: the initialize result is not valid",
            error.UnsupportedVersion => try std.fmt.allocPrint(a, "the server's protocol version {s} is not supported", .{content.cut(versionText(init_value), 200)}),
        });
        c.notify(a, "notifications/initialized", null) catch |e| return c.failed(a, e, timeout_ms, why);
        var notes: std.ArrayList([]const u8) = .empty;
        var g: Gather = .{ .a = a, .server = c.server, .notes = &notes };
        // R30: one page at a time in a scratch arena; what is kept is copied into `a`. Cursors
        // are remembered by a hash, so 100 pages of long cursors cost nothing.
        var page_arena = std.heap.ArenaAllocator.init(c.gpa);
        defer page_arena.deinit();
        var cursor: std.ArrayList(u8) = .empty;
        defer cursor.deinit(c.gpa);
        var cursors: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer cursors.deinit(c.gpa);
        var pages: usize = 0;
        while (true) {
            _ = page_arena.reset(.retain_capacity);
            const pa = page_arena.allocator();
            const params = if (pages > 0) try std.fmt.allocPrint(pa, "{{\"cursor\":{f}}}", .{std.json.fmt(cursor.items, .{})}) else null;
            const reply = c.request(pa, "tools/list", params, wait) catch |e| return c.failed(a, e, timeout_ms, why);
            const value = switch (reply) {
                .result => |v| v,
                .failure => |f| return give(why, try std.fmt.allocPrint(a, "tools/list failed: MCP error {d}: {s}", .{ f.code, content.cut(f.message, 200) })),
            };
            const page = jsonrpc.parseToolsPage(pa, value) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Invalid => return give(why, "protocol error: the tools/list result is not valid"),
            };
            for (page.tools) |t| try g.add(t);
            pages += 1;
            const next = page.next_cursor orelse break;
            if (g.listed > max_tools) break;
            if (pages == max_pages) {
                try notes.append(a, "the tool list stops after 100 pages");
                break;
            }
            if ((try cursors.getOrPut(c.gpa, std.hash.Wyhash.hash(0, next))).found_existing) {
                try notes.append(a, "the tool list stopped at a repeated cursor");
                break;
            }
            cursor.clearRetainingCapacity();
            try cursor.appendSlice(c.gpa, next);
        }
        const entries = try g.finish();
        return .{ .version = got.version, .instructions = got.instructions, .entries = entries, .notes = notes.items };
    }

    fn failed(c: *Client, a: std.mem.Allocator, e: RequestError, timeout_ms: u32, why: *[]const u8) error{ Failed, OutOfMemory, Canceled } {
        why.* = switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            error.Timeout => std.fmt.allocPrint(a, "no answer within {d} ms", .{timeout_ms}) catch return error.OutOfMemory,
            error.Closed => (c.closedReason(a) catch return error.OutOfMemory) orelse "the connection closed",
            error.TooManyWaiting => "too many requests waiting",
            error.TooLarge => "a message over 4 MiB",
            error.Cancelled => "cancelled",
        };
        return error.Failed;
    }

    /// R18, R23: one `tools/call` with the server's own tool name.
    pub fn call(c: *Client, a: std.mem.Allocator, tool: []const u8, args_json: []const u8, cancel: ?*const std.atomic.Value(bool)) CallError!content.Result {
        const params = try std.fmt.allocPrint(a, "{{\"name\":{f},\"arguments\":{s}}}", .{ std.json.fmt(tool, .{}), args_json });
        const reply = c.request(a, "tools/call", params, .{ .deadline_ms = c.clock(c.io) + call_timeout_ms, .cancel = cancel, .notify = true }) catch |e| return switch (e) {
            error.Timeout => .{ .text = try std.fmt.allocPrint(a, "no result from MCP server {s} in 5 minutes", .{c.server}), .failed = true },
            error.TooLarge => .{ .text = "the call's message is over 4 MiB; it was not sent", .failed = true },
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled => error.Canceled,
            error.Cancelled => error.Cancelled,
            error.Closed => error.Closed,
            error.TooManyWaiting => error.TooManyWaiting,
        };
        return switch (reply) {
            .failure => |f| .{ .text = try std.fmt.allocPrint(a, "MCP error {d}: {s}", .{ f.code, f.message }), .failed = true },
            .result => |v| content.callResult(a, v) catch |e| switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                error.Invalid => .{ .text = "protocol error: the server's tools/call result is not valid", .failed = true },
            },
        };
    }
};

/// The `protocolVersion` string of an `initialize` result; "" when there is none (which
/// `parseInitialize` already refused, but server bytes never reach an unwrap).
fn versionText(v: std.json.Value) []const u8 {
    if (v != .object) return "";
    const ver = v.object.get("protocolVersion") orelse return "";
    return if (ver == .string) ver.string else "";
}

fn give(why: *[]const u8, text: []const u8) error{Failed} {
    why.* = text;
    return error.Failed;
}

/// R5, R11, R21, R30: the tools that can be offered, in list order, gathered a page at a time,
/// and a note for each left out. What is kept is copied into `a`.
const Gather = struct {
    a: std.mem.Allocator,
    server: []const u8,
    notes: *std.ArrayList([]const u8),
    out: std.ArrayList(Entry) = .empty,
    taken: std.StringHashMapUnmanaged([]const u8) = .empty,
    kept: usize = 0,
    /// Tools the server listed, kept or not.
    listed: usize = 0,
    /// Left out past 4 MiB of entries (the first 1,000 tools only).
    past_bytes: usize = 0,

    fn add(g: *Gather, t: jsonrpc.RawTool) error{OutOfMemory}!void {
        const a = g.a;
        g.listed += 1;
        if (g.listed > max_tools) return;
        if (g.past_bytes > 0) {
            g.past_bytes += 1;
            return;
        }
        if (t.name.len == 0) return g.notes.append(a, "a tool with no name is left out");
        const shown = content.cut(t.name, 200);
        if (t.schema) |s| if (content.tooDeep(s))
            return g.notes.append(a, try std.fmt.allocPrint(a, "tool {s} is left out: its inputSchema is too deeply nested (over 64 levels)", .{shown}));
        const schema = try content.schemaJson(a, t.schema) orelse
            return g.notes.append(a, try std.fmt.allocPrint(a, "tool {s} is left out: its inputSchema is not an object of type \"object\" of at most 64 KiB", .{shown}));
        const offered = try names.offered(a, g.server, t.name);
        const slot = try g.taken.getOrPut(a, offered);
        if (slot.found_existing)
            return g.notes.append(a, try std.fmt.allocPrint(a, "tool {s} is left out: its name {s} is already taken by the tool {s}", .{ shown, offered, content.cut(slot.value_ptr.*, 200) }));
        const tool = try a.dupe(u8, t.name);
        slot.value_ptr.* = tool;
        const desc = try content.description(a, g.server, t.description);
        const size = offered.len + desc.len + schema.len;
        if (g.kept + size > max_kept_bytes) {
            g.past_bytes = 1;
            return;
        }
        g.kept += size;
        try g.out.append(a, .{ .name = offered, .tool = tool, .description = desc, .schema_json = schema });
    }

    fn finish(g: *Gather) error{OutOfMemory}![]const Entry {
        if (g.past_bytes > 0) try g.notes.append(g.a, try std.fmt.allocPrint(g.a, "left out past 4 MiB of tool entries: {d}", .{g.past_bytes}));
        if (g.listed > max_tools) try g.notes.append(g.a, try std.fmt.allocPrint(g.a, "left out past the first 1,000 tools: {d}", .{g.listed - max_tools}));
        return g.out.items;
    }
};

const Memory = struct {
    /// Requests are sent from many tasks at once (the R30 test runs 64).
    mutex: Io.Mutex = .init,
    sent: std.ArrayList([]u8) = .empty,

    fn send(ctx: *anyopaque, bytes: []const u8) Transport.Error!void {
        const m: *Memory = @ptrCast(@alignCast(ctx));
        m.mutex.lockUncancelable(std.testing.io);
        defer m.mutex.unlock(std.testing.io);
        const copy = std.testing.allocator.dupe(u8, bytes) catch return error.Closed;
        m.sent.append(std.testing.allocator, copy) catch {
            std.testing.allocator.free(copy);
            return error.Closed;
        };
    }

    fn transport(m: *Memory) Transport {
        return .{ .ctx = m, .send = send };
    }

    fn deinit(m: *Memory) void {
        for (m.sent.items) |s| std.testing.allocator.free(s);
        m.sent.deinit(std.testing.allocator);
    }
};

test "R30: the 65th waiting request is refused; closing wakes the others" {
    const io = std.testing.io;
    var m: Memory = .{};
    defer m.deinit();
    var c: Client = .init(std.testing.allocator, io, "s");
    defer c.deinit();
    c.attach(m.transport());
    const Wait64 = struct {
        fn one(cl: *Client) Io.Cancelable!void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            _ = cl.request(arena.allocator(), "slow", null, .{ .deadline_ms = std.math.maxInt(u64) }) catch |e| switch (e) {
                error.Canceled => return error.Canceled,
                else => {},
            };
        }
    };
    var g: Io.Group = .init;
    defer g.cancel(io);
    for (0..max_waiting) |_| try g.concurrent(io, Wait64.one, .{&c});
    while (true) {
        c.mutex.lockUncancelable(io);
        const n = c.waiting.items.len;
        c.mutex.unlock(io);
        if (n == max_waiting) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.TooManyWaiting, c.request(arena.allocator(), "one more", null, .{ .deadline_ms = std.math.maxInt(u64) }));
    c.close("bye");
    try g.await(io);
    try std.testing.expectEqualStrings("bye", (try c.closedReason(arena.allocator())).?);
    try std.testing.expectError(error.Closed, c.request(arena.allocator(), "after", null, .{ .deadline_ms = std.math.maxInt(u64) }));
}

test "R18: a call ended by the task's own cancel leaves notifications/cancelled in the outbox" {
    const io = std.testing.io;
    var m: Memory = .{};
    defer m.deinit();
    var c: Client = .init(std.testing.allocator, io, "s");
    defer c.deinit();
    c.attach(m.transport());
    const Call = struct {
        fn one(cl: *Client) CallError!void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            _ = try cl.call(arena.allocator(), "slow", "{}", null);
        }
    };
    var f = try io.concurrent(Call.one, .{&c});
    while (true) {
        c.mutex.lockUncancelable(io);
        const n = c.waiting.items.len;
        c.mutex.unlock(io);
        if (n == 1) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try std.testing.expectError(error.Canceled, f.cancel(io));
    c.mutex.lockUncancelable(io);
    defer c.mutex.unlock(io);
    try std.testing.expectEqual(@as(usize, 1), c.outbox.items.len);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":1,\"reason\":\"cancelled\"}}", c.outbox.items[0]);
}

test "R30: a call whose message would pass 4 MiB is a failed result and is not sent" {
    var m: Memory = .{};
    defer m.deinit();
    var c: Client = .init(std.testing.allocator, std.testing.io, "s");
    defer c.deinit();
    c.attach(m.transport());
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const big = try a.alloc(u8, jsonrpc.max_message_bytes);
    @memset(big, ' ');
    big[0] = '{';
    big[big.len - 1] = '}';
    const r = try c.call(a, "t", big, null);
    try std.testing.expectEqualStrings("the call's message is over 4 MiB; it was not sent", r.text);
    try std.testing.expect(r.failed);
    try std.testing.expectEqual(@as(usize, 0), m.sent.items.len);
}

test "R19: answers wait in the outbox until flushed; past 64 they are dropped; late replies are dropped" {
    var m: Memory = .{};
    defer m.deinit();
    var c: Client = .init(std.testing.allocator, std.testing.io, "s");
    defer c.deinit();
    for (0..max_outbox + 5) |_| try std.testing.expect(c.deliver("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}"));
    try std.testing.expect(c.deliver("{\"jsonrpc\":\"2.0\",\"id\":99,\"result\":{}}"));
    try std.testing.expect(c.deliver("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}"));
    try std.testing.expect(!c.deliver("not json"));
    try std.testing.expectEqual(@as(usize, 0), m.sent.items.len);
    c.attach(m.transport());
    try std.testing.expectEqual(@as(usize, max_outbox), m.sent.items.len);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}", m.sent.items[0]);
}

test "R30: a request with no deadline to speak of does not overflow the write's deadline" {
    var m: Memory = .{};
    defer m.deinit();
    var c: Client = .init(std.testing.allocator, std.testing.io, "s");
    defer c.deinit();
    var t = m.transport();
    t.blocking = true;
    try c.sendWatched(t, "{}", null, std.math.maxInt(u64));
    try std.testing.expectEqual(@as(usize, 1), m.sent.items.len);
}

test "R19, R30: an answer whose id is over 1 KiB is not queued" {
    var m: Memory = .{};
    defer m.deinit();
    var c: Client = .init(std.testing.allocator, std.testing.io, "s");
    defer c.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long = try a.alloc(u8, max_id_bytes + 1);
    @memset(long, 'i');
    try std.testing.expect(c.deliver(try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":\"{s}\",\"method\":\"ping\"}}", .{long})));
    const fits = long[0 .. max_id_bytes - 2];
    try std.testing.expect(c.deliver(try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":\"{s}\",\"method\":\"ping\"}}", .{fits})));
    c.mutex.lockUncancelable(std.testing.io);
    defer c.mutex.unlock(std.testing.io);
    try std.testing.expectEqual(@as(usize, 1), c.outbox.items.len);
}

test "C1 R22: a server request whose id is not a string or an integer gets -32600 with a null id; the server is not failed" {
    var m: Memory = .{};
    defer m.deinit();
    var c: Client = .init(std.testing.allocator, std.testing.io, "s");
    defer c.deinit();
    try std.testing.expect(c.deliver("{\"jsonrpc\":\"2.0\",\"id\":1.5,\"method\":\"sampling/createMessage\"}"));
    try std.testing.expect(c.deliver("{\"jsonrpc\":\"2.0\",\"id\":true,\"method\":\"ping\"}"));
    // An odd id over 1 KiB is dropped, as an answer with a long id is.
    try std.testing.expect(c.deliver("{\"jsonrpc\":\"2.0\",\"id\":[" ++ @import("fuzz_seed").repeat("1,", 600) ++ "1],\"method\":\"ping\"}"));
    // Not JSON-RPC at all: the server fails, as before.
    try std.testing.expect(!c.deliver("not json"));
    try std.testing.expect(!c.deliver("{\"jsonrpc\":\"2.0\",\"id\":1.5}"));
    c.attach(m.transport());
    try std.testing.expectEqual(@as(usize, 2), m.sent.items.len);
    for (m.sent.items) |sent| try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"Invalid Request\"}}", sent);
    try std.testing.expect(!c.isClosed());
}

/// A transport that refuses messages holding "big" as too large and keeps the rest.
const Picky = struct {
    inner: Memory = .{},

    fn send(ctx: *anyopaque, bytes: []const u8) Transport.Error!void {
        const p: *Picky = @ptrCast(@alignCast(ctx));
        if (std.mem.indexOf(u8, bytes, "big") != null) return error.TooLarge;
        return Memory.send(&p.inner, bytes);
    }
};

test "R19: an answer the transport refuses as too large is dropped; the rest still go out" {
    var p: Picky = .{};
    defer p.inner.deinit();
    var c: Client = .init(std.testing.allocator, std.testing.io, "s");
    defer c.deinit();
    try std.testing.expect(c.deliver("{\"jsonrpc\":\"2.0\",\"id\":\"big\",\"method\":\"ping\"}"));
    try std.testing.expect(c.deliver("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}"));
    c.attach(.{ .ctx = &p, .send = Picky.send });
    try std.testing.expectEqual(@as(usize, 1), p.inner.sent.items.len);
    try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}", p.inner.sent.items[0]);
    c.mutex.lockUncancelable(std.testing.io);
    defer c.mutex.unlock(std.testing.io);
    try std.testing.expectEqual(@as(usize, 0), c.outbox.items.len);
}

/// A blocking transport whose writes never end until cancelled: a server that stopped reading.
const Stuck = struct {
    fn send(_: *anyopaque, _: []const u8) Transport.Error!void {
        var ev: Io.Event = .unset;
        ev.wait(std.testing.io) catch return error.Canceled;
        unreachable;
    }
};

test "R17: closing the client ends a request whose write is stuck, without waiting for its deadline" {
    const io = std.testing.io;
    var c: Client = .init(std.testing.allocator, io, "s");
    defer c.deinit();
    var dummy: u8 = 0;
    c.attach(.{ .ctx = &dummy, .send = Stuck.send, .blocking = true });
    const Req = struct {
        fn one(cl: *Client) RequestError!void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            _ = try cl.request(arena.allocator(), "slow", null, .{ .deadline_ms = std.math.maxInt(u64) });
        }
    };
    var f = try io.concurrent(Req.one, .{&c});
    while (true) {
        c.mutex.lockUncancelable(io);
        const n = c.waiting.items.len;
        c.mutex.unlock(io);
        if (n == 1) break;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    const t0 = awakeMs(io);
    c.close("bye");
    try std.testing.expectError(error.Closed, f.await(io));
    // Well inside any deadline: the request saw the close within a poll or two.
    try std.testing.expect(awakeMs(io) - t0 < 2000);
}
