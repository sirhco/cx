//! `cx acp`'s plumbing (M3c R12–R14): stdout lines under one lock, cx's own requests to the
//! client and their replies, and the line of waiting prompts.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const jsonrpc = shared.jsonrpc;
const wire = @import("wire.zig");

/// Lines to one stream (stdout for JSON-RPC, stderr for diagnostics). Each is written whole and
/// flushed under `mutex`, so lines of different tasks never interleave (R14). After a failed write
/// nothing more is written, and `failed` says so: for stdout that ends `serve` with 1.
pub const Out = struct {
    io: std.Io,
    w: *std.Io.Writer,
    mutex: std.Io.Mutex = .init,
    failed: std.atomic.Value(bool) = .init(false),
    /// Called once, under `mutex`, when a write first fails. It may only touch atomics and
    /// locks other than `mutex` and the server's (R14: stdout gone cancels the turn at once).
    on_fail: ?struct { ctx: *anyopaque, f: *const fn (*anyopaque) void } = null,

    pub fn init(io: std.Io, w: *std.Io.Writer) Out {
        return .{ .io = io, .w = w };
    }

    fn fail(o: *Out) void {
        if (o.failed.swap(true, .seq_cst)) return;
        if (o.on_fail) |h| h.f(h.ctx);
    }

    /// `bytes` and a newline. JSON from `std.json` holds no raw line break.
    pub fn line(o: *Out, bytes: []const u8) void {
        o.mutex.lockUncancelable(o.io);
        defer o.mutex.unlock(o.io);
        if (o.failed.load(.acquire)) return;
        o.w.writeAll(bytes) catch return o.fail();
        o.w.writeByte('\n') catch return o.fail();
        o.w.flush() catch return o.fail();
    }

    /// `bytes` as they are (lines that end in their own newlines).
    pub fn text(o: *Out, bytes: []const u8) void {
        if (bytes.len == 0) return;
        o.mutex.lockUncancelable(o.io);
        defer o.mutex.unlock(o.io);
        if (o.failed.load(.acquire)) return;
        o.w.writeAll(bytes) catch return o.fail();
        o.w.flush() catch return o.fail();
    }

    pub fn result(o: *Out, a: std.mem.Allocator, id_json: []const u8, result_json: []const u8) error{OutOfMemory}!void {
        o.line(try jsonrpc.response(a, id_json, result_json));
    }

    pub fn failure(o: *Out, a: std.mem.Allocator, id_json: []const u8, code: i64, message: []const u8) error{OutOfMemory}!void {
        // R13: a message that is not valid UTF-8 would be written as an array of numbers.
        o.line(try jsonrpc.errorResponse(a, id_json, code, try wire.utf8(a, message)));
    }

    pub fn notify(o: *Out, a: std.mem.Allocator, method: []const u8, params_json: []const u8) error{OutOfMemory}!void {
        o.line(try jsonrpc.notification(a, method, params_json));
    }

    /// `-32603` "out of memory" without allocating. An id longer than 64 bytes is answered as null.
    pub fn failureNoMemory(o: *Out, id_json: []const u8) void {
        var buf: [192]u8 = undefined;
        const id = if (id_json.len <= 64) id_json else "null";
        o.line(std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32603,\"message\":\"out of memory\"}}}}", .{id}) catch unreachable);
    }

    /// `cx: warning: <text>` on one line, cleaned of terminal controls: `text` may quote a repo.
    pub fn warning(o: *Out, gpa: std.mem.Allocator, text_: []const u8) void {
        const safe = shared.sanitize.line(gpa, text_) catch return;
        defer gpa.free(safe);
        const all = std.fmt.allocPrint(gpa, "cx: warning: {s}", .{safe}) catch return;
        defer gpa.free(all);
        o.line(all);
    }
};

/// cx's own requests to the client (R7, R11, R13): at most 64 at once, ids counted from 1 and
/// never reused. A reply is matched by id; one to an id cx never sent, or sent twice, is ignored.
pub const Pending = struct {
    pub const cap = 64;

    pub const Outcome = union(enum) {
        /// The reply's `result`, as JSON text.
        result: []u8,
        /// An error reply.
        failed,
        /// No reply: `session/cancel`, the end of stdin, the cap, or stdout failed.
        cancelled,
    };

    pub const Ticket = struct { index: usize, id: i64 };

    const Slot = struct {
        id: i64 = 0,
        /// Borrowed: the session outlives its turn's requests.
        session: []const u8 = "",
        used: bool = false,
        answered: bool = false,
        done: std.Io.Event = .unset,
        outcome: Outcome = .cancelled,
    };

    gpa: std.mem.Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    slots: [cap]Slot = @splat(.{}),
    next_id: i64 = 1,
    closed: bool = false,

    pub fn init(gpa: std.mem.Allocator, io: std.Io) Pending {
        return .{ .gpa = gpa, .io = io };
    }

    /// A slot for a new request of `session`; null past the cap or after `cancelAll`.
    pub fn open(p: *Pending, session: []const u8) ?Ticket {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        if (p.closed) return null;
        for (&p.slots, 0..) |*s, i| if (!s.used) {
            s.* = .{ .id = p.next_id, .session = session, .used = true };
            p.next_id += 1;
            return .{ .index = i, .id = s.id };
        };
        return null;
    }

    /// The reply to `id`. Takes `outcome`'s bytes: they are freed when nobody waits for them.
    pub fn resolve(p: *Pending, id: i64, outcome: Outcome) void {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        for (&p.slots) |*s| if (s.used and s.id == id and !s.answered) {
            s.answered = true;
            s.outcome = outcome;
            s.done.set(p.io);
            return;
        };
        if (outcome == .result) p.gpa.free(outcome.result);
    }

    fn cancelWhere(p: *Pending, session: ?[]const u8) void {
        for (&p.slots) |*s| {
            if (!s.used or s.answered) continue;
            if (session) |id| if (!std.mem.eql(u8, s.session, id)) continue;
            s.answered = true;
            s.outcome = .cancelled;
            s.done.set(p.io);
        }
    }

    /// R12: the open requests of `session` end as cancelled.
    pub fn cancelSession(p: *Pending, session: []const u8) void {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        p.cancelWhere(session);
    }

    /// R1: every open request ends as cancelled, and no new one opens.
    pub fn cancelAll(p: *Pending) void {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        p.closed = true;
        p.cancelWhere(null);
    }

    /// Waits for the reply to `t`, then frees the slot. A result's bytes are copied to `a`. A
    /// cancel of this task ends the wait as `.cancelled`, and is requested again.
    pub fn wait(p: *Pending, t: Ticket, a: std.mem.Allocator) Outcome {
        const s = &p.slots[t.index];
        s.done.wait(p.io) catch {
            p.io.recancel();
            p.mutex.lockUncancelable(p.io);
            if (!s.answered) {
                s.answered = true;
                s.outcome = .cancelled;
            }
            p.mutex.unlock(p.io);
        };
        p.mutex.lockUncancelable(p.io);
        const got = s.outcome;
        s.* = .{};
        p.mutex.unlock(p.io);
        switch (got) {
            .result => |bytes| {
                defer p.gpa.free(bytes);
                return .{ .result = a.dupe(u8, bytes) catch return .cancelled };
            },
            else => return got,
        }
    }

    /// How many slots are in use.
    pub fn outstanding(p: *Pending) usize {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        var n: usize = 0;
        for (p.slots) |s| n += @intFromBool(s.used);
        return n;
    }

    /// The id of the oldest request not answered yet (tests answer it).
    pub fn firstOpen(p: *Pending) ?i64 {
        p.mutex.lockUncancelable(p.io);
        defer p.mutex.unlock(p.io);
        var best: ?i64 = null;
        for (p.slots) |s| if (s.used and !s.answered and (best == null or s.id < best.?)) {
            best = s.id;
        };
        return best;
    }
};

/// Sends cx's requests to the editor and waits for their replies (R7, R11).
pub const Client = struct {
    out: *Out,
    pending: *Pending,

    /// `.cancelled` past the cap, when `cancel` is set (before or while it waits: `session/cancel`
    /// sets it, then completes the session's requests), at EOF, or when stdout failed.
    pub fn call(c: Client, a: std.mem.Allocator, method: []const u8, params_json: []const u8, session: []const u8, cancel: *const std.atomic.Value(bool)) Pending.Outcome {
        const t = c.pending.open(session) orelse return .cancelled;
        // After `open`: a cancel before it is seen here, one after it completes the slot.
        if (cancel.load(.acquire)) {
            c.pending.resolve(t.id, .cancelled);
            return c.pending.wait(t, a);
        }
        const text = jsonrpc.request(a, t.id, method, params_json) catch {
            c.pending.resolve(t.id, .cancelled);
            return c.pending.wait(t, a);
        };
        c.out.line(text);
        if (c.out.failed.load(.acquire)) c.pending.resolve(t.id, .cancelled);
        return c.pending.wait(t, a);
    }
};

/// R14: the most prompts that wait for their turn.
pub const line_cap = 16;

/// The prompts that wait, first in first out. Not locked: the server's mutex guards it.
pub fn Line(comptime Job: type) type {
    return struct {
        const Self = @This();
        items: [line_cap]Job = undefined,
        len: usize = 0,

        pub fn push(l: *Self, job: Job) error{Full}!void {
            if (l.len == line_cap) return error.Full;
            l.items[l.len] = job;
            l.len += 1;
        }

        pub fn pop(l: *Self) ?Job {
            if (l.len == 0) return null;
            return l.removeAt(0);
        }

        /// R12: the first job for which `pred(ctx, job)` holds, taken out of the line.
        pub fn take(l: *Self, ctx: anytype, comptime pred: fn (@TypeOf(ctx), Job) bool) ?Job {
            for (l.items[0..l.len], 0..) |j, i| if (pred(ctx, j)) return l.removeAt(i);
            return null;
        }

        fn removeAt(l: *Self, i: usize) Job {
            const job = l.items[i];
            std.mem.copyForwards(Job, l.items[i .. l.len - 1], l.items[i + 1 .. l.len]);
            l.len -= 1;
            return job;
        }
    };
}

const testing = std.testing;
const T = testing;

fn writeMany(out: *Out, tag: u8) void {
    var buf: [64]u8 = undefined;
    for (0..200) |i| out.line(std.fmt.bufPrint(&buf, "{{\"t\":\"{c}\",\"i\":{d}}}", .{ tag, i }) catch unreachable);
}

test "M3c R14: lines of two tasks never interleave; after a failed write nothing more is written" {
    var w: std.Io.Writer.Allocating = .init(T.allocator);
    defer w.deinit();
    var out: Out = .init(T.io, &w.writer);
    var other = try T.io.concurrent(writeMany, .{ &out, 'b' });
    writeMany(&out, 'a');
    other.await(T.io);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, w.written(), "\n"), '\n');
    var n: usize = 0;
    while (lines.next()) |l| : (n += 1) {
        const v = try std.json.parseFromSlice(std.json.Value, T.allocator, l, .{});
        v.deinit();
    }
    try T.expectEqual(@as(usize, 400), n);

    var tiny: [8]u8 = undefined;
    var fixed: std.Io.Writer = .fixed(&tiny);
    var bad: Out = .init(T.io, &fixed);
    var calls: u32 = 0;
    bad.on_fail = .{ .ctx = &calls, .f = struct {
        fn f(ctx: *anyopaque) void {
            const count: *u32 = @ptrCast(@alignCast(ctx));
            count.* += 1;
        }
    }.f };
    bad.line("{\"longer\":\"than eight bytes\"}");
    bad.line("{\"again\":\"and longer still\"}");
    try T.expect(bad.failed.load(.acquire));
    // R14: the hook runs once, at the first failure.
    try T.expectEqual(@as(u32, 1), calls);
}

test "M3c R13: an error message that is not valid UTF-8 goes out as a string with U+FFFD" {
    var w: std.Io.Writer.Allocating = .init(T.allocator);
    defer w.deinit();
    var out: Out = .init(T.io, &w.writer);
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    try out.failure(arena.allocator(), "7", -32603, "bad \xff end \xe2\x82");
    const got = std.mem.trimEnd(u8, w.written(), "\n");
    try T.expect(std.unicode.utf8ValidateSlice(got));
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), got, .{});
    try T.expectEqualStrings("bad \u{fffd} end \u{fffd}\u{fffd}", v.object.get("error").?.object.get("message").?.string);
}

test "M3c R13: ids are never reused; past 64 open requests none opens; a reply to an unknown id is ignored" {
    var p: Pending = .init(T.allocator, T.io);
    var tickets: [Pending.cap]Pending.Ticket = undefined;
    for (&tickets, 0..) |*t, i| {
        t.* = p.open("s1").?;
        try T.expectEqual(@as(i64, @intCast(i + 1)), t.id);
    }
    try T.expectEqual(@as(?Pending.Ticket, null), p.open("s1"));
    // Unknown: freed and ignored (the testing allocator finds a leak otherwise).
    p.resolve(999, .{ .result = try T.allocator.dupe(u8, "{}") });
    p.resolve(tickets[0].id, .{ .result = try T.allocator.dupe(u8, "{\"a\":1}") });
    // A second answer to the same id is ignored too.
    p.resolve(tickets[0].id, .{ .result = try T.allocator.dupe(u8, "{\"a\":2}") });
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    try T.expectEqualStrings("{\"a\":1}", p.wait(tickets[0], arena.allocator()).result);
    const again = p.open("s1").?;
    try T.expectEqual(@as(i64, Pending.cap + 1), again.id);
    p.cancelAll();
    for (tickets[1..]) |t| try T.expect(p.wait(t, arena.allocator()) == .cancelled);
    try T.expect(p.wait(again, arena.allocator()) == .cancelled);
    try T.expectEqual(@as(?Pending.Ticket, null), p.open("s1"));
    try T.expectEqual(@as(usize, 0), p.outstanding());
}

test "M3c R12: cancelSession completes only that session's requests" {
    var p: Pending = .init(T.allocator, T.io);
    const a1 = p.open("a").?;
    const b1 = p.open("b").?;
    p.cancelSession("a");
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    try T.expect(p.wait(a1, arena.allocator()) == .cancelled);
    try T.expectEqual(@as(?i64, b1.id), p.firstOpen());
    p.resolve(b1.id, .failed);
    try T.expect(p.wait(b1, arena.allocator()) == .failed);
}

fn answerFirst(p: *Pending, reply: []const u8) void {
    for (0..10_000) |_| {
        if (p.firstOpen()) |id| {
            p.resolve(id, .{ .result = p.gpa.dupe(u8, reply) catch return });
            return;
        }
        T.io.sleep(.fromMilliseconds(1), .awake) catch return;
    }
}

test "M3c R7, R12: Client.call writes the request and waits for its reply; a set cancel flag never waits" {
    var w: std.Io.Writer.Allocating = .init(T.allocator);
    defer w.deinit();
    var out: Out = .init(T.io, &w.writer);
    var p: Pending = .init(T.allocator, T.io);
    const client: Client = .{ .out = &out, .pending = &p };
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    var flag: std.atomic.Value(bool) = .init(false);
    var answer = try T.io.concurrent(answerFirst, .{ &p, "{\"ok\":true}" });
    const got = client.call(arena.allocator(), "session/request_permission", "{\"x\":1}", "s", &flag);
    answer.await(T.io);
    try T.expectEqualStrings("{\"ok\":true}", got.result);
    try T.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/request_permission\",\"params\":{\"x\":1}}\n", w.written());
    flag.store(true, .release);
    try T.expect(client.call(arena.allocator(), "session/request_permission", "{}", "s", &flag) == .cancelled);
    try T.expectEqual(@as(usize, 0), p.outstanding());
}

fn isOdd(_: void, x: u32) bool {
    return x % 2 == 1;
}

test "M3c R14, R12: the line keeps 16 prompts in order, and gives up one for a cancel" {
    var l: Line(u32) = .{};
    for (0..line_cap) |i| try l.push(@intCast(i));
    try T.expectError(error.Full, l.push(99));
    try T.expectEqual(@as(?u32, 1), l.take({}, isOdd));
    try T.expectEqual(@as(usize, line_cap - 1), l.len);
    try T.expectEqual(@as(?u32, 0), l.pop());
    try T.expectEqual(@as(?u32, 2), l.pop());
    try l.push(100);
    while (l.pop()) |x| try T.expect(x != 1);
    try T.expectEqual(@as(?u32, null), l.pop());
}
