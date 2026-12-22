//! M3b R23, R24, R27: the `agent.Surface` of a child's turn. Its text, reasoning and retries are
//! not shown, and a failure's message is kept for the result. Its finished calls go to the
//! parent's `onChildFn`. Its usage is logged in the parent's session with the child's model and
//! counted by the parent's surface without the context gauge. Its questions go to the parent's
//! surface one at a time, with its label.
const std = @import("std");
const shared_mod = @import("../shared/shared.zig");
const agent = @import("../agent/agent.zig");
const gateway = @import("../gateway/gateway.zig");
const session = @import("../session/session.zig");
const tools = @import("../tools/tools.zig");
const chat = shared_mod.chat;

/// What every child of one parent turn shares; the runner owns it.
pub const Shared = struct {
    parent: agent.Surface,
    parent_session: *session.Session,
    /// Over the parent's questions: one child's question at a time, in the order asked (R23).
    ask_turns: AskTurns = .{},
    /// Over every other call a child makes on the parent's surface, which is not thread-safe.
    /// Never held together with a turn of `ask_turns`.
    notice_mutex: std.Io.Mutex = .init,
    /// Over appends to the parent's session (R27).
    log_mutex: std.Io.Mutex = .init,
    /// R23: a child's question had nobody to answer it.
    nobody: std.atomic.Value(bool) = .init(false),
};

/// R23: the parent's questions one at a time, in the order asked. A ticket counter under a
/// mutex, as `TaskSlots`: `std.Io.Mutex` wakes any waiter and lets a newcomer go first.
pub const AskTurns = struct {
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    // Under `mutex`:
    next: u64 = 0,
    /// The ticket that holds the turn, or the next one to get it.
    serving: u64 = 0,
    /// Bit i: ticket `serving + i` left while it waited (a cancel); `serving` moves past it.
    gone: u64 = 0,

    /// At most this many questions hold or wait for a turn; more wait for a ticket.
    pub const max_waiting = 64;

    /// Waits for this question's turn; `leave` ends it. `error.Canceled`: the task was
    /// cancelled while it waited, and the question has no turn (later ones go on).
    pub fn enter(a: *AskTurns, io: std.Io) error{Canceled}!void {
        a.mutex.lockUncancelable(io);
        defer a.mutex.unlock(io);
        while (a.next - a.serving >= max_waiting) try a.cond.wait(io, &a.mutex);
        const ticket = a.next;
        a.next += 1;
        a.cond.broadcast(io); // tests wait for tickets
        while (a.serving != ticket) a.cond.wait(io, &a.mutex) catch |e| {
            // Its turn may have come with the cancel: then it is passed on here.
            a.gone |= @as(u64, 1) << @intCast(ticket - a.serving);
            a.skipGone();
            a.cond.broadcast(io);
            return e;
        };
    }

    pub fn leave(a: *AskTurns, io: std.Io) void {
        a.mutex.lockUncancelable(io);
        defer a.mutex.unlock(io);
        a.serving += 1;
        a.gone >>= 1;
        a.skipGone();
        a.cond.broadcast(io);
    }

    fn skipGone(a: *AskTurns) void {
        while (a.gone & 1 != 0) {
            a.serving += 1;
            a.gone >>= 1;
        }
    }
};

/// The most bytes of a failure's message that a child keeps for its result.
pub const max_failure_bytes = 1024;

pub const ChildSurface = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    shared: *Shared,
    /// The parent's `task` call.
    task_id: []const u8,
    /// `<agent> · <description>: `.
    label: []const u8,
    /// The child's model: its usage records carry it.
    model: []const u8,
    failure_buf: [max_failure_bytes]u8 = undefined,
    failure_len: usize = 0,
    calls: std.atomic.Value(u32) = .init(0),
    /// The last answer to a `question` of this child; owned.
    answer: []u8 = &.{},

    pub fn deinit(c: *ChildSurface) void {
        c.gpa.free(c.answer);
        c.answer = &.{};
    }

    /// The last failure's message, not redacted yet.
    pub fn failure(c: *const ChildSurface) []const u8 {
        return c.failure_buf[0..c.failure_len];
    }

    /// The child's calls that have a result.
    pub fn callCount(c: *const ChildSurface) u32 {
        return c.calls.load(.monotonic);
    }

    pub fn surface(c: *ChildSurface) agent.Surface {
        const p = c.shared.parent;
        return .{
            .ctx = c,
            .onEventFn = onEvent,
            .onToolStartFn = onToolStart,
            .onToolResultFn = onToolResult,
            .onToolFinishFn = onToolFinish,
            .onUsageFn = onUsage,
            .askPermissionFn = askPermission,
            .onNoticeFn = onNotice,
            .onHookNoticeFn = onHookNotice,
            .onHookWarningFn = onHookWarning,
            .onCompactionUsageFn = onCompactionUsage,
            .wants_previews = p.wants_previews,
            .interactive = p.interactive,
            // M3c R11: an asker that takes no typed answer stays one for the child.
            .asker = if (p.asker) |pa| .{ .ctx = c, .askFn = askQuestion, .free_text = pa.free_text } else null,
        };
    }

    fn of(ctx: *anyopaque) *ChildSurface {
        return @ptrCast(@alignCast(ctx));
    }

    fn onEvent(ctx: *anyopaque, ev: gateway.Event) anyerror!void {
        const c = of(ctx);
        if (ev != .failure) return; // R24: no text, reasoning or retry of a child
        const m = ev.failure.message;
        var n = @min(m.len, c.failure_buf.len);
        while (n > 0 and n < m.len and m[n] & 0xC0 == 0x80) n -= 1;
        @memcpy(c.failure_buf[0..n], m[0..n]);
        c.failure_len = n;
    }

    fn onToolStart(_: *anyopaque, _: chat.ToolCall) anyerror!void {}
    fn onToolResult(_: *anyopaque, _: chat.ToolResult) anyerror!void {}

    fn onToolFinish(ctx: *anyopaque, call: chat.ToolCall, result: chat.ToolResult, _: u64, _: tools.Shown) void {
        const c = of(ctx);
        _ = c.calls.fetchAdd(1, .monotonic);
        c.shared.notice_mutex.lockUncancelable(c.io);
        defer c.shared.notice_mutex.unlock(c.io);
        c.shared.parent.onChild(c.task_id, call, result.status);
    }

    fn onUsage(ctx: *anyopaque, record: chat.Usage, _: u64) void {
        const c = of(ctx);
        c.logUsage(c.model, record);
    }

    fn onCompactionUsage(ctx: *anyopaque, model: []const u8, record: chat.Usage) void {
        of(ctx).logUsage(model, record);
    }

    /// R27: the child's session has the record already (the loop wrote it); the parent's gets it
    /// with the model, and the parent's surface counts it without the context gauge.
    fn logUsage(c: *ChildSurface, model: []const u8, record: chat.Usage) void {
        {
            c.shared.log_mutex.lockUncancelable(c.io);
            defer c.shared.log_mutex.unlock(c.io);
            // A record that cannot be written is left out of `/cost` after a resume; the turn goes
            // on. A cancel is not swallowed: it is requested again for the next cancel point.
            c.shared.parent_session.append(.{ .usage = .of(record, model) }) catch |e| {
                if (e == error.Canceled) c.io.recancel();
            };
        }
        c.shared.notice_mutex.lockUncancelable(c.io);
        defer c.shared.notice_mutex.unlock(c.io);
        c.shared.parent.onCompactionUsage(model, record);
    }

    fn askPermission(ctx: *anyopaque, q: agent.Ask) agent.Decision {
        const c = of(ctx);
        var with_label = q;
        with_label.label = c.label;
        with_label.task_id = c.task_id;
        const d = d: {
            // A cancel while it waits for its turn denies, as the surface's contract asks of a
            // cancelled wait; the cancel is requested again for the child's next cancel point.
            c.shared.ask_turns.enter(c.io) catch {
                c.io.recancel();
                return .deny;
            };
            defer c.shared.ask_turns.leave(c.io);
            break :d c.shared.parent.askPermission(with_label);
        };
        if (d == .deny_noninteractive) c.shared.nobody.store(true, .release);
        return d;
    }

    /// R23: the question with the label first; the answer copied before another child may ask.
    fn askQuestion(ctx: *anyopaque, question: []const u8, options: []const []const u8) anyerror![]const u8 {
        const c = of(ctx);
        const text = try std.mem.concat(c.gpa, u8, &.{ c.label, question });
        defer c.gpa.free(text);
        try c.shared.ask_turns.enter(c.io);
        defer c.shared.ask_turns.leave(c.io);
        const got = try c.shared.parent.asker.?.ask(text, options);
        const own = try c.gpa.dupe(u8, got);
        c.gpa.free(c.answer);
        c.answer = own;
        return own;
    }

    const Line = enum { notice, hook_notice, hook_warning };

    /// The line with the label in front (the bare line when there is no memory for it), under
    /// `notice_mutex`.
    fn forward(c: *ChildSurface, line: Line, text: []const u8) void {
        const own = std.mem.concat(c.gpa, u8, &.{ c.label, text }) catch null;
        defer if (own) |o| c.gpa.free(o);
        const t = own orelse text;
        c.shared.notice_mutex.lockUncancelable(c.io);
        defer c.shared.notice_mutex.unlock(c.io);
        switch (line) {
            .notice => c.shared.parent.onNotice(t),
            .hook_notice => c.shared.parent.onHookNotice(t),
            .hook_warning => c.shared.parent.onHookWarning(t),
        }
    }

    fn onNotice(ctx: *anyopaque, text: []const u8) void {
        of(ctx).forward(.notice, text);
    }

    fn onHookNotice(ctx: *anyopaque, text: []const u8) void {
        of(ctx).forward(.hook_notice, text);
    }

    fn onHookWarning(ctx: *anyopaque, text: []const u8) void {
        of(ctx).forward(.hook_warning, text);
    }
};

/// The parent turn's surface while its children may run (M3b R23, R24): each report takes
/// `notice_mutex` for its one call, so it never writes beside a child's forwarded report.
/// `askPermission` and the asker pass straight through (the loop drains the group before the
/// parent asks), and so does `onToolFinishFn` (thread-safe by contract). Optional callbacks
/// stay null when the parent's are. Must not move while a turn uses its `surface()`.
pub const LockedSurface = struct {
    shared: *Shared,
    io: std.Io,

    pub fn surface(l: *LockedSurface) agent.Surface {
        const p = l.shared.parent;
        return .{
            .ctx = l,
            .onEventFn = onEvent,
            .onToolStartFn = onToolStart,
            .onToolResultFn = onToolResult,
            .onToolFinishFn = if (p.onToolFinishFn != null) onToolFinish else null,
            .onUsageFn = if (p.onUsageFn != null) onUsage else null,
            .askPermissionFn = askPermission,
            .onNoticeFn = if (p.onNoticeFn != null) onNotice else null,
            .onHookNoticeFn = if (p.onHookNoticeFn != null) onHookNotice else null,
            .onHookWarningFn = if (p.onHookWarningFn != null) onHookWarning else null,
            .onCompactingFn = if (p.onCompactingFn != null) onCompacting else null,
            .onCompactedFn = if (p.onCompactedFn != null) onCompacted else null,
            .onCompactionUsageFn = if (p.onCompactionUsageFn != null) onCompactionUsage else null,
            .onChildFn = if (p.onChildFn != null) onChild else null,
            .wants_previews = p.wants_previews,
            .interactive = p.interactive,
            .asker = p.asker,
        };
    }

    /// Takes the lock; the caller unlocks with `l.done()`.
    fn hold(ctx: *anyopaque) *LockedSurface {
        const l: *LockedSurface = @ptrCast(@alignCast(ctx));
        l.shared.notice_mutex.lockUncancelable(l.io);
        return l;
    }

    fn done(l: *LockedSurface) void {
        l.shared.notice_mutex.unlock(l.io);
    }

    fn onEvent(ctx: *anyopaque, ev: gateway.Event) anyerror!void {
        const l = hold(ctx);
        defer l.done();
        return l.shared.parent.onEvent(ev);
    }
    fn onToolStart(ctx: *anyopaque, call: chat.ToolCall) anyerror!void {
        const l = hold(ctx);
        defer l.done();
        return l.shared.parent.onToolStart(call);
    }
    fn onToolResult(ctx: *anyopaque, r: chat.ToolResult) anyerror!void {
        const l = hold(ctx);
        defer l.done();
        return l.shared.parent.onToolResult(r);
    }
    fn onToolFinish(ctx: *anyopaque, call: chat.ToolCall, r: chat.ToolResult, elapsed_ms: u64, shown: tools.Shown) void {
        const l: *LockedSurface = @ptrCast(@alignCast(ctx));
        // LA R1: the terminal's turns report through here; `shown` goes on as it is.
        l.shared.parent.onToolFinish(call, r, elapsed_ms, shown);
    }
    fn onUsage(ctx: *anyopaque, record: chat.Usage, context_tokens: u64) void {
        const l = hold(ctx);
        defer l.done();
        l.shared.parent.onUsage(record, context_tokens);
    }
    fn askPermission(ctx: *anyopaque, q: agent.Ask) agent.Decision {
        const l: *LockedSurface = @ptrCast(@alignCast(ctx));
        return l.shared.parent.askPermission(q);
    }
    fn onNotice(ctx: *anyopaque, text: []const u8) void {
        const l = hold(ctx);
        defer l.done();
        l.shared.parent.onNotice(text);
    }
    fn onHookNotice(ctx: *anyopaque, text: []const u8) void {
        const l = hold(ctx);
        defer l.done();
        l.shared.parent.onHookNotice(text);
    }
    fn onHookWarning(ctx: *anyopaque, text: []const u8) void {
        const l = hold(ctx);
        defer l.done();
        l.shared.parent.onHookWarning(text);
    }
    fn onCompacting(ctx: *anyopaque) void {
        const l = hold(ctx);
        defer l.done();
        l.shared.parent.onCompacting();
    }
    fn onCompacted(ctx: *anyopaque, c: agent.surface.Compacted) void {
        const l = hold(ctx);
        defer l.done();
        l.shared.parent.onCompacted(c);
    }
    fn onCompactionUsage(ctx: *anyopaque, model: []const u8, record: chat.Usage) void {
        const l = hold(ctx);
        defer l.done();
        l.shared.parent.onCompactionUsage(model, record);
    }
    fn onChild(ctx: *anyopaque, task_id: []const u8, call: chat.ToolCall, status: chat.ToolStatus) void {
        const l = hold(ctx);
        defer l.done();
        l.shared.parent.onChild(task_id, call, status);
    }
};

const T = std.testing;
const RecordingSurface = agent.test_loop.RecordingSurface;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    home: [:0]u8,
    store: session.Store,
    sess: *session.Session,
    rec: RecordingSurface = .{},
    shared: Shared = undefined,

    fn init() !*Fixture {
        const f = try T.allocator.create(Fixture);
        f.* = .{ .tmp = std.testing.tmpDir(.{}), .home = undefined, .store = undefined, .sess = undefined };
        f.home = try f.tmp.dir.realPathFileAlloc(T.io, ".", T.allocator);
        f.store = session.Store.init(T.allocator, T.io, f.home);
        f.sess = try f.store.create("/p", "fake/m");
        f.shared = .{ .parent = f.rec.get(), .parent_session = f.sess };
        return f;
    }

    fn deinit(f: *Fixture) void {
        f.sess.close();
        T.allocator.free(f.home);
        f.tmp.cleanup();
        T.allocator.destroy(f);
    }

    fn child(f: *Fixture) ChildSurface {
        return .{ .gpa = T.allocator, .io = T.io, .shared = &f.shared, .task_id = "call_1", .label = "explore · Find x: ", .model = "fake/small" };
    }
};

test "M3b R24: a child's text is not shown; its failure is kept; its finished calls reach onChildFn" {
    const f = try Fixture.init();
    defer f.deinit();
    var c = f.child();
    defer c.deinit();
    const s = c.surface();
    try s.onEvent(.{ .text_delta = "hidden" });
    try s.onEvent(.{ .reasoning_delta = "hidden" });
    try s.onEvent(.{ .failure = .{ .kind = .http_status, .message = "HTTP 500: down" } });
    try T.expectEqual(@as(u32, 0), f.rec.events);
    try T.expectEqualStrings("HTTP 500: down", c.failure());
    try s.onToolStart(.{ .id = "x", .name = "read", .args_json = "{}" });
    s.onToolFinish(.{ .id = "x", .name = "read", .args_json = "{}" }, .{ .call_id = "x", .name = "read", .content = "", .status = .ok }, 3, .{});
    try T.expectEqual(@as(u32, 1), f.rec.children.load(.monotonic));
    try T.expectEqual(@as(u32, 1), c.callCount());
    try T.expectEqual(@as(usize, 0), f.rec.started_name_len);
}

test "M3b R23: a child's question carries its label; nobody answering sets the flag" {
    const f = try Fixture.init();
    defer f.deinit();
    var c = f.child();
    defer c.deinit();
    const s = c.surface();
    const call: chat.ToolCall = .{ .id = "x", .name = "shell", .args_json = "{\"command\":\"ls\"}" };
    try T.expectEqual(agent.Decision.allow, s.askPermission(.{ .call = call }));
    try T.expectEqualStrings("explore · Find x: ", f.rec.label());
    try T.expect(!f.shared.nobody.load(.acquire));
    f.rec.decision = .deny_noninteractive;
    try T.expectEqual(agent.Decision.deny_noninteractive, s.askPermission(.{ .call = call }));
    try T.expect(f.shared.nobody.load(.acquire));
    s.onNotice("left out");
    try T.expectEqualStrings("explore · Find x: left out", f.rec.notice());
}

test "M3b R27: a child's usage goes to the parent's session with the child's model, and to the parent's ledger" {
    const f = try Fixture.init();
    defer f.deinit();
    var c = f.child();
    defer c.deinit();
    const s = c.surface();
    s.onUsage(.{ .input_tokens = 7, .output_tokens = 3 }, 10);
    s.onCompactionUsage("fake/tiny", .{ .input_tokens = 1 });
    try T.expectEqual(@as(u32, 2), f.rec.compaction_charges);
    const log = try f.sess.logBytes(T.allocator);
    defer T.allocator.free(log);
    try T.expect(std.mem.indexOf(u8, log, "\"input_tokens\":7") != null);
    try T.expect(std.mem.indexOf(u8, log, "\"model\":\"fake/small\"") != null);
    try T.expect(std.mem.indexOf(u8, log, "\"model\":\"fake/tiny\"") != null);
}

test "M3b R23, R24: LockedSurface passes reports on under notice_mutex, questions straight through" {
    const f = try Fixture.init();
    defer f.deinit();
    var l: LockedSurface = .{ .shared = &f.shared, .io = T.io };
    const s = l.surface();
    // Nullness follows the parent's surface; questions keep the parent's asker.
    try T.expect(s.onUsageFn == null and s.onCompactionUsageFn != null and s.onChildFn != null);
    s.onHookNotice("parent line");
    try T.expectEqualStrings("parent line\n", f.rec.hookLines());
    // While a child holds the lock, a report of the parent waits for it.
    f.shared.notice_mutex.lockUncancelable(T.io);
    var later = try T.io.concurrent(agent.Surface.onNotice, .{ s, "after the child" });
    // A question does not take the lock: this returns although the lock is held.
    try T.expectEqual(agent.Decision.allow, s.askPermission(.{ .call = .{ .id = "1", .name = "shell", .args_json = "{}" } }));
    try T.expectEqual(@as(usize, 0), f.rec.last_notice_len);
    f.shared.notice_mutex.unlock(T.io);
    later.await(T.io);
    try T.expectEqualStrings("after the child", f.rec.notice());
}

/// Waits until `n` questions have taken a ticket (10 s at most: only against a hang).
fn waitTickets(a: *AskTurns, n: u64) void {
    a.mutex.lockUncancelable(T.io);
    defer a.mutex.unlock(T.io);
    while (a.next < n) a.cond.waitTimeout(T.io, &a.mutex, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } }) catch return;
}

test "M3b R23: three children ask one at a time, in the order asked, each with its own answer" {
    const f = try Fixture.init();
    defer f.deinit();
    const Asker = struct {
        mutex: std.Io.Mutex = .init,
        inside: u32 = 0,
        most: u32 = 0,
        /// The questions in the order they reached the parent.
        seen: [3][64]u8 = undefined,
        seen_len: [3]usize = .{ 0, 0, 0 },
        n: usize = 0,
        /// The first question is in; it answers once `release` is set.
        first_in: std.Io.Event = .unset,
        release: std.Io.Event = .unset,
        buf: [64]u8 = undefined,
        fn ask(ctx: *anyopaque, q: []const u8, _: []const []const u8) anyerror![]const u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.mutex.lockUncancelable(T.io);
            self.inside += 1;
            self.most = @max(self.most, self.inside);
            const k = self.n;
            self.n += 1;
            const len = @min(q.len, 64);
            @memcpy(self.seen[k][0..len], q[0..len]);
            self.seen_len[k] = len;
            self.mutex.unlock(T.io);
            if (k == 0) {
                self.first_in.set(T.io);
                try self.release.wait(T.io);
            }
            // The answer lives here until the next question, as the UI's does.
            const n = @min(q.len, self.buf.len);
            @memcpy(self.buf[0..n], q[0..n]);
            self.mutex.lockUncancelable(T.io);
            self.inside -= 1;
            self.mutex.unlock(T.io);
            return self.buf[0..n];
        }
    };
    var asker: Asker = .{};
    f.rec.asker = .{ .ctx = &asker, .askFn = Asker.ask };
    f.shared.parent = f.rec.get();
    var cs: [3]ChildSurface = .{ f.child(), f.child(), f.child() };
    cs[1].label = "general · Fix y: ";
    cs[2].label = "plan · Plan z: ";
    defer for (&cs) |*c| c.deinit();
    const One = struct {
        fn run(c: *ChildSurface, out: *[64]u8, len: *usize) void {
            const got = c.surface().asker.?.ask("Which?", &.{}) catch return;
            @memcpy(out[0..got.len], got);
            len.* = got.len;
        }
    };
    var outs: [3][64]u8 = undefined;
    var lens: [3]usize = .{ 0, 0, 0 };
    var group: std.Io.Group = .init;
    defer group.cancel(T.io);
    // The first holds the turn while the other two ask, in this order.
    try group.concurrent(T.io, One.run, .{ &cs[0], &outs[0], &lens[0] });
    try asker.first_in.wait(T.io);
    try group.concurrent(T.io, One.run, .{ &cs[1], &outs[1], &lens[1] });
    waitTickets(&f.shared.ask_turns, 2);
    try group.concurrent(T.io, One.run, .{ &cs[2], &outs[2], &lens[2] });
    waitTickets(&f.shared.ask_turns, 3);
    asker.release.set(T.io);
    try group.await(T.io);
    try T.expectEqual(@as(u32, 1), asker.most);
    const want = [_][]const u8{ "explore · Find x: Which?", "general · Fix y: Which?", "plan · Plan z: Which?" };
    try T.expectEqual(@as(usize, 3), asker.n);
    for (want, 0..) |w, k| {
        try T.expectEqualStrings(w, asker.seen[k][0..asker.seen_len[k]]);
        try T.expectEqualStrings(w, outs[k][0..lens[k]]);
    }
}

const Enter = struct {
    fn one(a: *AskTurns) error{Canceled}!void {
        try a.enter(T.io);
        a.leave(T.io);
    }
};

test "M3b R23: a question cancelled while it waits leaves its place, and the next one goes on" {
    var a: AskTurns = .{};
    try a.enter(T.io);
    var f1 = try T.io.concurrent(Enter.one, .{&a});
    waitTickets(&a, 2);
    var f2 = try T.io.concurrent(Enter.one, .{&a});
    waitTickets(&a, 3);
    try T.expectError(error.Canceled, f1.cancel(T.io));
    a.leave(T.io);
    try f2.await(T.io);
    try T.expectEqual(a.next, a.serving);
    try T.expectEqual(@as(u64, 0), a.gone);
}

test "M3b R23: a cancel that comes with a question's turn passes the turn on" {
    var a: AskTurns = .{};
    try a.enter(T.io);
    var f1 = try T.io.concurrent(Enter.one, .{&a});
    waitTickets(&a, 2);
    // The turn and the cancel race: either way nobody is left holding the turn.
    a.leave(T.io);
    f1.cancel(T.io) catch {};
    try T.expectEqual(a.next, a.serving);
    try T.expectEqual(@as(u64, 0), a.gone);
    try a.enter(T.io);
    a.leave(T.io);
}

fn noAnswer(_: *anyopaque, _: []const u8, _: []const []const u8) anyerror![]const u8 {
    return "";
}

test "M3c R6, R11: a child's question names its task call; its asker keeps the parent's free_text" {
    const f = try Fixture.init();
    defer f.deinit();
    var parent_asker: u8 = 0;
    f.shared.parent.asker = .{ .ctx = &parent_asker, .askFn = noAnswer, .free_text = false };
    var c = f.child();
    defer c.deinit();
    const s = c.surface();
    _ = s.askPermission(.{ .call = .{ .id = "x", .name = "shell", .args_json = "{\"command\":\"ls\"}" } });
    try T.expectEqualStrings("call_1", f.rec.taskId());
    try T.expectEqualStrings("explore · Find x: ", f.rec.label());
    try T.expect(!s.asker.?.free_text);
}
