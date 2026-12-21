//! One language server for one (server, root) (M4a R12–R20): a process in a group of its own,
//! `Content-Length` frames on its stdin and stdout, its stderr discarded. Four tasks: a reader
//! (frames to `handle`), a writer (the reader's queued frames to stdin), an exit waiter, and a
//! watch that ends a server whose `initialize` stays unanswered or whose input stays blocked
//! past a send's deadline.
//!
//! Lock order: `write_mutex`, then `mutex`. The sink is called with neither held.
//!
//! The reader task never writes and never waits for `write_mutex`: a server may block on a full
//! stdout while cx's sender blocks on the server's full stdin (a large `didOpen`), and only a
//! reader that keeps draining stdout lets the server go on reading. What the reader sends
//! (`initialized`, answers to server requests) goes to `outbox` and sets `outbox_ready`. The
//! writer task waits on it, takes `write_mutex` and flushes; a giver also flushes before its own
//! frame (`sendLocked`) and when it lets go (`unlockWrite`), so `initialized` precedes any
//! `didOpen`. The watch never writes, so it stays free to kill a blocked write.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const File = Io.File;
const posix = std.posix;
const shared = @import("../shared/shared.zig");
const build_options = @import("build_options");
const frame = @import("frame.zig");
const report = @import("report.zig");
const docs = @import("docs.zig");

const jsonrpc = shared.jsonrpc;

/// R13: how long a server has to answer `initialize`.
pub const init_timeout_ms: i64 = 30_000;
/// R20: how long `shutdown` waits for the reply to `shutdown`, and then for the exit.
pub const reply_wait_ms: i64 = 500;
pub const exit_wait_ms: i64 = 500;
const watch_ms = 50;
/// The deadline of what the reader task sends (`initialized`, answers): 3 s from the send.
const reader_write_ms: i64 = 3_000;
/// A server's text quoted in a warning.
const max_quoted_bytes = 200;
const initialize_id = 1;
const shutdown_id = 2;
/// Frames the reader may queue before a sender flushes them. A server with more requests
/// waiting for an answer is broken (R17, "sent output cx cannot read").
pub const max_outbox = 32;

pub const State = enum { starting, ready, broken, stopped };

pub const Sink = struct {
    ctx: *anyopaque,
    /// The server is broken (R17); `line` is the warning. At most once, never after `shutdown`
    /// began, and never with a lock of the client held.
    broken: *const fn (ctx: *anyopaque, id: u32, line: []const u8) void,
};

pub const Options = struct {
    /// The manager's name for this client, given back to the sink.
    id: u32,
    name: []const u8,
    /// `argv[0]` is absolute: what `servers.detect` resolved.
    argv: []const []const u8,
    /// The server's root (R12): its folder, and its `rootUri`.
    root: []const u8,
    /// cx's environment; the server gets it and `AI_AGENT=cx`.
    env: *const std.process.Environ.Map,
    /// The manager's push counter: a higher number is a later push (R24).
    seq: *std.atomic.Value(u64),
    sink: Sink,
    init_timeout_ms: i64 = init_timeout_ms,
};

const Kind = enum { start, stopped, output };

pub const Client = struct {
    gpa: std.mem.Allocator,
    io: Io,
    id: u32,
    name: []const u8,
    root: []const u8,
    root_uri: []const u8,
    cmd: shared.process.Command,
    stdin: File,
    stdout: File,
    sink: Sink,
    seq: *std.atomic.Value(u64),
    init_deadline: i64,
    write_mutex: Io.Mutex = .init,
    /// Under `write_mutex`.
    stdin_open: bool = true,
    /// When the send that holds `write_mutex` must be done (awake ms); 0: no send.
    write_deadline: std.atomic.Value(i64) = .init(0),
    mutex: Io.Mutex = .init,
    /// Under `mutex`, as are `outbox`, `book`, `reads` and `last_push`.
    state: State = .starting,
    /// Framed messages from the reader task, oldest first, at most `max_outbox`; owned (gpa).
    outbox: std.ArrayList([]u8) = .empty,
    /// Set by the reader after it queues; only the writer task waits on it and resets it.
    outbox_ready: Io.Event = .unset,
    book: docs.Book,
    /// Pushes read so far: R22's order.
    reads: u64 = 0,
    last_push: i64 = 0,
    shutdown_replied: std.atomic.Value(bool) = .init(false),
    term: ?std.process.Child.Term = null,
    exited: Io.Event = .unset,
    stopping: std.atomic.Value(bool) = .init(false),
    reported: std.atomic.Value(bool) = .init(false),
    done: bool = false,
    /// Set by `shutdown` when the write lock stayed held past its grace; `destroy` then frees nothing.
    leaked: bool = false,
    /// Tests only (C1 R32): runs in `give` right after the `didClose` that makes room.
    on_evicted: ?*const fn (*Client) void = null,
    wait_task: ?Io.Future(void) = null,
    out_task: ?Io.Future(void) = null,
    watch_task: ?Io.Future(void) = null,
    writer_task: ?Io.Future(void) = null,

    /// R12, R13: spawns the server in `root` and sends `initialize`. The server is ready once
    /// its answer is read; `stateNow` says when.
    pub fn start(gpa: std.mem.Allocator, io: Io, opts: Options) !*Client {
        // A NUL would cut an argument short, and "." or ".." names a folder: neither runs.
        if (opts.argv.len == 0) return error.BadCommand;
        const base = std.fs.path.basename(opts.argv[0]);
        if (base.len == 0 or std.mem.eql(u8, base, ".") or std.mem.eql(u8, base, "..")) return error.BadCommand;
        for (opts.argv) |arg| if (std.mem.indexOfScalar(u8, arg, 0) != null) return error.BadCommand;
        var env = try opts.env.clone(gpa);
        defer env.deinit();
        try env.put("AI_AGENT", "cx");
        // Set by the `shutdown` below when it left the client to a stuck send: nothing is
        // freed then, as in `destroy`.
        var leaked = false;
        const c = try gpa.create(Client);
        errdefer if (!leaked) gpa.destroy(c);
        const name = try gpa.dupe(u8, opts.name);
        errdefer if (!leaked) gpa.free(name);
        const root = try gpa.dupe(u8, opts.root);
        errdefer if (!leaked) gpa.free(root);
        const root_uri = try frame.fileUri(gpa, root);
        errdefer if (!leaked) gpa.free(root_uri);
        const cmd = try shared.process.Command.spawn(io, .{
            .argv = opts.argv,
            .cwd = .{ .path = opts.root },
            .environ_map = &env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
            .pgid = 0,
        }, .{});
        const now = nowMs(io);
        c.* = .{
            .gpa = gpa,
            .io = io,
            .id = opts.id,
            .name = name,
            .root = root,
            .root_uri = root_uri,
            .cmd = cmd,
            .stdin = cmd.child.stdin.?,
            .stdout = cmd.child.stdout.?,
            .sink = opts.sink,
            .seq = opts.seq,
            .init_deadline = now + opts.init_timeout_ms,
            .book = .init(gpa),
        };
        c.cmd.child.stdin = null;
        c.cmd.child.stdout = null;
        // After the `shutdown` below: what the reader may have stored meanwhile.
        errdefer if (!leaked) {
            for (c.outbox.items) |m| gpa.free(m);
            c.outbox.deinit(gpa);
            c.book.deinit();
        };
        // From here on every failure ends the process and reaps it.
        errdefer {
            c.shutdown();
            leaked = c.leaked;
        }
        c.wait_task = try io.concurrent(waitExit, .{c});
        c.out_task = try io.concurrent(readOut, .{c});
        c.watch_task = try io.concurrent(watch, .{c});
        c.writer_task = try io.concurrent(writeOut, .{c});
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        // A failed send shows up as the exit or the watch; a cancel ends the server.
        c.send(try initializeBody(arena.allocator(), c), c.init_deadline) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            error.OutOfMemory, error.TooLarge, error.Closed, error.Late => {},
        };
        return c;
    }

    pub fn pid(c: *const Client) posix.pid_t {
        return c.cmd.pid;
    }

    pub fn stateNow(c: *Client) State {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        return c.state;
    }

    /// R15: `didOpen` (version 1) or `didChange` (the next version, the whole text), then
    /// `didSave`; a `didClose` first for the file that makes room. Null when the text is not
    /// UTF-8, the server is not ready, the message would be over 16 MiB (R14), a send failed
    /// (the server is then broken, or being stopped), or the deadline passed before a send.
    /// The sends must be done by `deadline` (awake ms, R18). C1 R32: when the deadline passes
    /// during the eviction's `didClose`, nothing more is sent and the file is not in the book.
    pub fn give(c: *Client, a: std.mem.Allocator, path: []const u8, text: []const u8, language_id: []const u8, deadline: i64) error{ OutOfMemory, Canceled }!?docs.Sent {
        // `std.json` would write the bytes of invalid UTF-8 as they are: not JSON (Decisions, R15).
        if (!std.unicode.utf8ValidateSlice(text)) return null;
        c.write_mutex.lock(c.io) catch return error.Canceled;
        defer c.unlockWrite();
        // The lock may come free only after the deadline (another call's large send): a send
        // with a deadline that has passed would have the watch end a healthy server. Nothing
        // is sent and the book is left as it was.
        if (nowMs(c.io) >= deadline) return null;
        // R22: the pushes read so far, noted before the write under the lock the reader counts
        // them under. A push read while the write is still returning then counts as fresh.
        const g, const after = given: {
            c.mutex.lockUncancelable(c.io);
            defer c.mutex.unlock(c.io);
            if (c.state != .ready) return null;
            break :given .{ try c.book.give(a, path), c.reads };
        };
        const uri = try frame.fileUri(a, path);
        if (g.closed) |old| {
            // `Late` here (the outbox's flush ran past the deadline): the `didClose` did not go
            // either, and `path` is forgotten as below.
            const late = if (c.sendLocked(try docBody(a, "textDocument/didClose", .{ .textDocument = .{ .uri = try frame.fileUri(a, old) } }), deadline)) |_| false else |e| switch (e) {
                error.Late => true,
                else => return lost(e),
            };
            if (builtin.is_test) if (c.on_evicted) |f| f(c);
            // C1 R32: the deadline passed during the eviction: nothing more is sent, and the
            // book forgets `path`, which it took in `give` above, so the next give opens it.
            if (late or nowMs(c.io) >= deadline) {
                c.mutex.lockUncancelable(c.io);
                _ = c.book.close(path);
                c.mutex.unlock(c.io);
                return null;
            }
        }
        const body = if (g.opened)
            try docBody(a, "textDocument/didOpen", .{ .textDocument = .{ .uri = uri, .languageId = language_id, .version = g.version, .text = text } })
        else
            try docBody(a, "textDocument/didChange", .{ .textDocument = .{ .uri = uri, .version = g.version }, .contentChanges = &[_]struct { text: []const u8 }{.{ .text = text }} });
        c.sendLocked(body, deadline) catch |e| switch (e) {
            error.TooLarge => {
                // Forgotten: the server keeps the text it had (it was open unless `opened`).
                c.mutex.lockUncancelable(c.io);
                _ = c.book.close(path);
                c.mutex.unlock(c.io);
                if (!g.opened) c.sendLocked(try docBody(a, "textDocument/didClose", .{ .textDocument = .{ .uri = uri } }), deadline) catch |e2| return lost(e2);
                return null;
            },
            // C1 R32: too late, nothing went: a file only now opened is forgotten, so that the
            // next give opens it; a changed one keeps its newer version, which only grows.
            error.Late => {
                if (g.opened) {
                    c.mutex.lockUncancelable(c.io);
                    _ = c.book.close(path);
                    c.mutex.unlock(c.io);
                }
                return null;
            },
            else => return lost(e),
        };
        // The text went: the book is right. A `didSave` too late is not sent, and the file
        // gets no diagnostics this time.
        if (nowMs(c.io) >= deadline) return null;
        c.sendLocked(try docBody(a, "textDocument/didSave", .{ .textDocument = .{ .uri = uri } }), deadline) catch |e| return lost(e);
        return .{ .version = g.version, .after = after };
    }

    /// R15: `path` is gone: its errors go, and a `didClose` when it was open.
    pub fn close(c: *Client, a: std.mem.Allocator, path: []const u8, deadline: i64) error{ OutOfMemory, Canceled }!void {
        c.write_mutex.lock(c.io) catch return error.Canceled;
        defer c.unlockWrite();
        // As in `give`: too late, nothing is sent and the book keeps the file.
        if (nowMs(c.io) >= deadline) return;
        const send_it = was: {
            c.mutex.lockUncancelable(c.io);
            defer c.mutex.unlock(c.io);
            break :was c.book.close(path) and c.state == .ready;
        };
        if (!send_it) return;
        c.sendLocked(try docBody(a, "textDocument/didClose", .{ .textDocument = .{ .uri = try frame.fileUri(a, path) } }), deadline) catch |e| {
            _ = try lost(e);
        };
    }

    pub fn fresh(c: *Client, path: []const u8, sent: docs.Sent) bool {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        return c.book.fresh(path, sent);
    }

    /// When the last push was read (awake ms); 0: never.
    pub fn lastPushMs(c: *Client) i64 {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        return c.last_push;
    }

    pub fn copyOf(c: *Client, a: std.mem.Allocator, root: []const u8, path: []const u8) error{OutOfMemory}!?report.Shown {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        return c.book.copyOf(a, root, path);
    }

    pub fn others(c: *Client, a: std.mem.Allocator, root: []const u8, skip: []const []const u8, max: usize) error{OutOfMemory}![]docs.Found {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        return c.book.others(a, root, skip, max);
    }

    /// R20: `shutdown`, up to 500 ms for its reply, `exit`, stdin closed, up to 500 ms for the
    /// exit, then the group is killed; the tasks are awaited. Not interrupted by a cancel; a
    /// second call does nothing. A send in progress is waited for out of the reply's 500 ms.
    /// A server that is not ready, or whose input a send still holds when they are up, is not
    /// asked: its stdin is closed (after the kill, for a held one).
    pub fn shutdown(c: *Client) void {
        const io = c.io;
        if (c.done) return;
        c.done = true;
        const was = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(was);
        c.stopping.store(true, .release);
        const polite = polite: {
            c.mutex.lockUncancelable(io);
            defer c.mutex.unlock(io);
            const ready = c.state == .ready;
            if (c.state != .broken) c.state = .stopped;
            break :polite ready;
        };
        // The reply's budget covers the wait for a send in progress (the writer task's flush,
        // a giver's frame), so the polite path adds no time to R20's limits.
        const until = nowMs(io) + reply_wait_ms;
        if (if (polite) c.lockWithin(reply_wait_ms) else c.write_mutex.tryLock()) {
            defer c.unlockWrite();
            if (polite) c.askToEnd(until);
            c.closeStdinLocked();
        } else {
            // A send holds the lock and may be stuck on a full pipe. Ending the group closes the
            // pipe's other end, so that send fails; then the lock comes free.
            c.cmd.signal(.KILL);
            if (!c.lockWithin(exit_wait_ms)) {
                c.leaked = true;
                return;
            }
            defer c.unlockWrite();
            c.closeStdinLocked();
        }
        if (c.wait_task != null) c.exited.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(exit_wait_ms), .clock = .awake } }) catch {};
        c.cmd.signal(.KILL);
        if (c.wait_task) |*t| t.await(io);
        if (c.watch_task) |*t| t.cancel(io);
        // The group is dead and stdin closed: a write of the writer's fails at once, and its
        // wait or lock ends on the cancel.
        if (c.writer_task) |*t| t.cancel(io);
        if (c.out_task) |*t| t.cancel(io);
        c.cmd.reap(io);
        c.stdout.close(io);
    }

    /// `shutdown` and its reply by `until`, then `exit`. Under `write_mutex`; the watch ends a
    /// server that blocks either send.
    fn askToEnd(c: *Client, until: i64) void {
        var arena = std.heap.ArenaAllocator.init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const ask = jsonrpc.request(a, shutdown_id, "shutdown", null) catch return;
        c.sendLocked(ask, nowMs(c.io) + reply_wait_ms) catch return;
        while (!c.shutdown_replied.load(.acquire) and nowMs(c.io) < until) {
            if (c.exited.isSet()) return;
            c.io.sleep(.fromMilliseconds(5), .awake) catch {};
        }
        const exit = jsonrpc.notification(a, "exit", null) catch return;
        c.sendLocked(exit, nowMs(c.io) + reply_wait_ms) catch {};
    }

    /// Ends the group at once, quietly: no warning, and the name is not marked broken (R11).
    /// `shutdown` or `destroy` still has to run.
    pub fn kill(c: *Client) void {
        c.stopping.store(true, .release);
        c.cmd.signal(.KILL);
    }

    /// Frees the client, unless `shutdown` had to leave it to a stuck sender (`leaked`): its
    /// memory and tasks are then leaked on purpose, as the sender may still touch them; the
    /// group was killed.
    pub fn destroy(c: *Client) void {
        c.shutdown();
        if (c.leaked) return;
        for (c.outbox.items) |m| c.gpa.free(m);
        c.outbox.deinit(c.gpa);
        c.book.deinit();
        c.gpa.free(c.name);
        c.gpa.free(c.root);
        c.gpa.free(c.root_uri);
        c.gpa.destroy(c);
    }

    fn send(c: *Client, body: []const u8, deadline: i64) SendError!void {
        c.write_mutex.lock(c.io) catch return error.Canceled;
        defer c.unlockWrite();
        return c.sendLocked(body, deadline);
    }

    /// `Late`: the deadline had passed before the write (C1 R32): nothing was sent.
    const SendError = error{ OutOfMemory, TooLarge, Closed, Canceled, Late };

    /// One framed message, under `write_mutex`, written under cancel protection: a cancel never
    /// leaves half a frame in the pipe. A blocked write ends at its deadline, when the watch
    /// kills the group (R18). A deadline that has passed never arms the watch (C1 R32).
    fn sendLocked(c: *Client, body: []const u8, deadline: i64) SendError!void {
        // The reader's frames go first: `initialized` before any `didOpen`.
        try c.flushLocked();
        if (!c.stdin_open) return error.Closed;
        if (nowMs(c.io) >= deadline) return error.Late;
        const framed = try frame.encode(c.gpa, body);
        defer c.gpa.free(framed);
        c.write_deadline.store(deadline, .release);
        defer c.write_deadline.store(0, .release);
        const was = c.io.swapCancelProtection(.blocked);
        defer _ = c.io.swapCancelProtection(was);
        c.stdin.writeStreamingAll(c.io, framed) catch return error.Closed;
    }

    /// The reader's side: queues one message and wakes the writer task. Never writes, never
    /// touches `write_mutex`.
    fn queue(c: *Client, body: []const u8) error{ OutOfMemory, TooLarge, Full }!void {
        const framed = try frame.encode(c.gpa, body);
        {
            errdefer c.gpa.free(framed);
            c.mutex.lockUncancelable(c.io);
            defer c.mutex.unlock(c.io);
            if (c.outbox.items.len == max_outbox) return error.Full;
            try c.outbox.append(c.gpa, framed);
        }
        c.outbox_ready.set(c.io);
    }

    /// The writer task: on each wake, takes `write_mutex` and flushes the outbox. The reset
    /// comes before the flush, so a frame queued meanwhile either goes out in this flush or
    /// wakes the next pass. Ends on its cancel (`shutdown`).
    fn writeOut(c: *Client) void {
        while (true) {
            c.outbox_ready.wait(c.io) catch return;
            c.outbox_ready.reset();
            c.write_mutex.lock(c.io) catch return;
            c.unlockWrite();
        }
    }

    /// Writes every queued frame, oldest first. Under `write_mutex`. A failed write drops the
    /// rest: the server is then broken or stopping.
    fn flushLocked(c: *Client) SendError!void {
        while (true) {
            const next = next: {
                c.mutex.lockUncancelable(c.io);
                defer c.mutex.unlock(c.io);
                if (c.outbox.items.len == 0) return;
                break :next c.outbox.orderedRemove(0);
            };
            defer c.gpa.free(next);
            if (!c.stdin_open) continue;
            c.write_deadline.store(nowMs(c.io) + reader_write_ms, .release);
            defer c.write_deadline.store(0, .release);
            const was = c.io.swapCancelProtection(.blocked);
            defer _ = c.io.swapCancelProtection(was);
            c.stdin.writeStreamingAll(c.io, next) catch {
                // The server is gone or its pipe broke: stdin closes, the rest is dropped, and
                // the next `give` finds stdin closed (`error.Closed`: no diagnostics) while the
                // exit waiter and the reader report the server broken (R17).
                c.closeStdinLocked();
            };
        }
    }

    /// Lets go of `write_mutex` after flushing the outbox. A frame queued after this flush has
    /// set `outbox_ready`, so the writer task sends it.
    pub fn unlockWrite(c: *Client) void {
        c.flushLocked() catch {};
        c.write_mutex.unlock(c.io);
    }

    fn closeStdinLocked(c: *Client) void {
        if (!c.stdin_open) return;
        c.stdin_open = false;
        c.stdin.close(c.io);
    }

    /// Takes the write lock within `ms`, polling every 10 ms. Under `shutdown`'s cancel protection.
    fn lockWithin(c: *Client, ms: i64) bool {
        const until = nowMs(c.io) + ms;
        while (!c.write_mutex.tryLock()) {
            if (nowMs(c.io) >= until) return false;
            c.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        return true;
    }

    fn waitExit(c: *Client) void {
        c.term = c.cmd.waitExit();
        c.exited.set(c.io);
    }

    /// R13, R18: every 50 ms, ends a server whose send is blocked past its deadline, or whose
    /// `initialize` is unanswered at the start limit.
    fn watch(c: *Client) void {
        while (true) {
            c.io.sleep(.fromMilliseconds(watch_ms), .awake) catch return;
            const now = nowMs(c.io);
            const w = c.write_deadline.load(.acquire);
            if (w != 0 and now >= w) return c.fail(.stopped, "it did not read its input before the deadline");
            if (c.stateNow() == .starting and now >= c.init_deadline) return c.fail(.start, "it did not answer initialize in time");
        }
    }

    /// R17: broken, one warning (unless `shutdown` began), and the group killed. The warning
    /// goes before the kill, so that the reader, which sees the output end, cannot report the
    /// exit first.
    fn fail(c: *Client, kind: Kind, reason: []const u8) void {
        {
            c.mutex.lockUncancelable(c.io);
            defer c.mutex.unlock(c.io);
            if (c.state != .stopped) c.state = .broken;
        }
        c.warn(kind, reason);
        c.cmd.signal(.KILL);
    }

    fn warn(c: *Client, kind: Kind, reason: []const u8) void {
        if (c.stopping.load(.acquire)) return;
        if (c.reported.swap(true, .acq_rel)) return;
        var buf: [1024]u8 = undefined;
        const what = switch (kind) {
            .start => "could not start: ",
            .stopped => "stopped: ",
            .output => "sent output cx cannot read: ",
        };
        const line = std.fmt.bufPrint(&buf, "language server {s} {s}{s}; edits go on without its diagnostics until cx restarts", .{ c.name, what, reason }) catch
            std.fmt.bufPrint(&buf, "language server {s} {s}(no reason); edits go on without its diagnostics until cx restarts", .{ c.name, what }) catch unreachable;
        c.sink.broken(c.sink.ctx, c.id, line);
    }

    fn readOut(c: *Client) void {
        var buf: [frame.read_buffer_bytes]u8 = undefined;
        var r = c.stdout.readerStreaming(c.io, &buf);
        var fr: frame.Reader = .{ .in = &r.interface };
        while (true) {
            var arena = std.heap.ArenaAllocator.init(c.gpa);
            defer arena.deinit();
            const a = arena.allocator();
            const body = fr.next(a) catch |e| switch (e) {
                error.OutOfMemory => return c.fail(.stopped, "cx ran out of memory"),
                error.Unreadable => return c.fail(.output, fr.why),
                error.EndOfStream, error.ReadFailed => return c.ended(),
            } orelse return c.ended();
            const msg = jsonrpc.parseWithin(a, body, frame.max_body_bytes) catch |e| switch (e) {
                error.OutOfMemory => return c.fail(.stopped, "cx ran out of memory"),
                error.TooLarge, error.Invalid => return c.fail(.output, "a body that is not a JSON-RPC message"),
            };
            c.handle(a, msg);
        }
    }

    /// Its output ended: says how the process ended, when it did within 500 ms.
    fn ended(c: *Client) void {
        if (c.stopping.load(.acquire)) return;
        const kind: Kind = if (c.stateNow() == .starting) .start else .stopped;
        c.exited.waitTimeout(c.io, .{ .duration = .{ .raw = .fromMilliseconds(exit_wait_ms), .clock = .awake } }) catch |e| switch (e) {
            error.Canceled => return,
            error.Timeout => return c.fail(kind, "it closed its output"),
        };
        var buf: [80]u8 = undefined;
        c.fail(kind, switch (c.term.?) {
            .exited => |code| std.fmt.bufPrint(&buf, "it exited with code {d}", .{code}) catch "it ended",
            .signal => |sig| std.fmt.bufPrint(&buf, "it was ended by signal {d}", .{@backingInt(sig)}) catch "it ended",
            else => "it ended",
        });
    }

    /// R13: the answer to `initialize` (then `initialized`, and ready) and to `shutdown`; the
    /// answers to the server's requests; pushes. Everything else is ignored.
    fn handle(c: *Client, a: std.mem.Allocator, msg: jsonrpc.Message) void {
        switch (msg) {
            .result => |r| {
                if (r.id == initialize_id) return c.onInitialized(a);
                if (r.id == shutdown_id) c.shutdown_replied.store(true, .release);
            },
            .failure => |f| {
                if (f.id == shutdown_id) return c.shutdown_replied.store(true, .release);
                if (f.id != initialize_id) return;
                const why = std.fmt.allocPrint(a, "it answered initialize with an error: {s}", .{quoted(a, f.message)}) catch "it answered initialize with an error";
                c.fail(.start, why);
            },
            .request => |q| {
                const reply = frame.replyFor(a, q, c.root_uri, std.fs.path.basename(c.root)) catch return;
                c.queue(reply) catch |e| switch (e) {
                    error.Full => c.fail(.output, "more than 32 requests that cx has not answered yet"),
                    error.OutOfMemory, error.TooLarge => {},
                };
            },
            .notification => |n| {
                if (!std.mem.eql(u8, n.method, "textDocument/publishDiagnostics")) return;
                c.onPush(a, n.params orelse return) catch {};
            },
        }
    }

    fn onInitialized(c: *Client, a: std.mem.Allocator) void {
        if (c.stateNow() != .starting) return;
        const body = jsonrpc.notification(a, "initialized", "{}") catch return c.fail(.start, "cx ran out of memory");
        // Queued, not sent: the reader never writes. The writer task sends it; a giver that
        // sees `ready` flushes it before its own frame.
        c.queue(body) catch |e| return switch (e) {
            error.Full => c.fail(.output, "more than 32 requests that cx has not answered yet"),
            error.OutOfMemory, error.TooLarge => c.fail(.start, "cx ran out of memory"),
        };
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        if (c.state == .starting) c.state = .ready;
    }

    /// R22, R23: a push into the book, numbered by the manager's counter.
    fn onPush(c: *Client, a: std.mem.Allocator, params: std.json.Value) error{OutOfMemory}!void {
        const push = (try report.intake(a, params)) orelse return;
        const path = (try frame.pathOfUri(a, push.uri)) orelse return;
        const seq = c.seq.fetchAdd(1, .acq_rel) + 1;
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        c.reads += 1;
        c.last_push = nowMs(c.io);
        try c.book.push(path, push.version, push.errors, push.count, seq, c.reads);
    }
};

/// A failed send in `give` or `close`: the cancel goes on; anything else means no diagnostics.
fn lost(e: Client.SendError) error{ OutOfMemory, Canceled }!?docs.Sent {
    return switch (e) {
        error.Canceled => error.Canceled,
        error.OutOfMemory => error.OutOfMemory,
        error.TooLarge, error.Closed, error.Late => null,
    };
}

/// A server's text in a warning: one line, without controls, at most 200 bytes, cut on a
/// character.
fn quoted(a: std.mem.Allocator, text: []const u8) []const u8 {
    const s = std.mem.trim(u8, shared.sanitize.line(a, text) catch return "?", " ");
    if (s.len <= max_quoted_bytes) return s;
    var end: usize = max_quoted_bytes;
    while (end > 0 and s[end] & 0xC0 == 0x80) end -= 1;
    return s[0..end];
}

fn docBody(a: std.mem.Allocator, method: []const u8, params: anytype) error{OutOfMemory}![]u8 {
    return jsonrpc.notification(a, method, try std.json.Stringify.valueAlloc(a, params, .{}));
}

fn nowMs(io: Io) i64 {
    return Io.Timestamp.now(io, .awake).toMilliseconds();
}

/// R13's `initialize`.
fn initializeBody(a: std.mem.Allocator, c: *const Client) error{OutOfMemory}![]u8 {
    const folders = [_]frame.Folder{.{ .uri = c.root_uri, .name = std.fs.path.basename(c.root) }};
    const params = .{
        .processId = @as(i64, posix.system.getpid()),
        .clientInfo = .{ .name = "cx", .version = build_options.version },
        .rootUri = c.root_uri,
        .rootPath = c.root,
        .workspaceFolders = &folders,
        .capabilities = .{
            .textDocument = .{ .synchronization = .{ .didSave = true }, .publishDiagnostics = .{ .versionSupport = true } },
            .workspace = .{ .configuration = true, .workspaceFolders = true },
            .window = .{ .workDoneProgress = false },
        },
    };
    return jsonrpc.request(a, initialize_id, "initialize", try std.json.Stringify.valueAlloc(a, params, .{}));
}
