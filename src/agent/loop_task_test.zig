//! The loop's side of `task` (M3b R14, R15, R19, R22, R23): groups, `prepare`, what is sent, and
//! the turn's status. The spawner is a local fake: `agent` never imports `subagent`.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const tools = @import("../tools/tools.zig");
const loop = @import("loop.zig");
const test_loop = @import("test_loop.zig");
const chat = shared.chat;
const LoopHarness = test_loop.LoopHarness;

const gpa = std.testing.allocator;

/// Starts nothing: records what the loop asks of it.
const FakeSpawner = struct {
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    /// Under `mutex`: what ran, in order. "p0"/"p1": a probe call; "t+"/"t-": a task starts, ends.
    log: [16][]const u8 = undefined,
    log_len: usize = 0,
    started: u32 = 0,
    /// Runs wait (10 s at most) until this many have started: they run at once.
    together: u32 = 2,
    prepared: u32 = 0,
    /// `finished` calls; under `mutex`.
    finished: u32 = 0,
    /// C1 R27: `beginReply` calls, and the count each `prepare` saw (in prepare order).
    begun: u32 = 0,
    begun_at: [8]u32 = undefined,
    nobody: bool = false,

    fn of(ctx: *anyopaque) *FakeSpawner {
        return @ptrCast(@alignCast(ctx));
    }

    fn note(self: *FakeSpawner, what: []const u8) void {
        self.log[self.log_len] = what;
        self.log_len += 1;
    }

    fn prepare(ctx: *anyopaque, arena: std.mem.Allocator, call: chat.ToolCall) error{OutOfMemory}!?[]const u8 {
        const self = of(ctx);
        if (self.prepared < self.begun_at.len) self.begun_at[self.prepared] = self.begun;
        self.prepared += 1;
        if (std.mem.indexOf(u8, call.args_json, "\"nope\"") != null) return try arena.dupe(u8, "no agent named \"nope\"; available: explore");
        return null;
    }

    fn beginReply(ctx: *anyopaque) void {
        of(ctx).begun += 1;
    }

    fn run(ctx: *anyopaque, tctx: *tools.Context) anyerror!tools.Output {
        const self = of(ctx);
        const io = tctx.io;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.started += 1;
        self.note("t+");
        self.cond.broadcast(io);
        while (self.started < self.together) {
            self.cond.waitTimeout(io, &self.mutex, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } }) catch break;
        }
        self.note("t-");
        return .{ .text = "task_id: x\nagent: explore\nstatus: done\n\nok" };
    }

    fn nobodyAnswered(ctx: *anyopaque) bool {
        return of(ctx).nobody;
    }

    fn finish(ctx: *anyopaque, _: []const u8) void {
        const self = of(ctx);
        self.mutex.lockUncancelable(std.testing.io);
        defer self.mutex.unlock(std.testing.io);
        self.finished += 1;
    }

    fn spawner(self: *FakeSpawner, startable: []const []const u8) tools.Spawner {
        return .{ .ctx = self, .prepareFn = prepare, .runFn = run, .nobodyAnsweredFn = nobodyAnswered, .finishedFn = finish, .beginReplyFn = beginReply, .startable = startable };
    }
};

fn runTask(ctx: *tools.Context, _: std.json.Value) anyerror!tools.Output {
    const s = ctx.spawner orelse return .{ .text = "no task can start here", .status = .failed };
    return s.run(ctx);
}

/// A meta tool that notes `p<n>` in the turn's fake spawner.
fn runProbe(ctx: *tools.Context, args: std.json.Value) anyerror!tools.Output {
    const fs = FakeSpawner.of(ctx.spawner.?.ctx);
    fs.mutex.lockUncancelable(ctx.io);
    defer fs.mutex.unlock(ctx.io);
    fs.note(if (args.object.get("n").?.integer == 0) "p0" else "p1");
    return .{ .text = "probed" };
}

const list = [_]tools.Tool{
    .{ .name = "probe", .description = "Probes.", .schema_json = "{\"type\":\"object\"}", .effect = .meta, .run = runProbe },
    .{ .name = "task", .description = "Starts a child.", .schema_json = "{\"type\":\"object\"}", .effect = .meta, .run = runTask },
};

const explore: []const []const u8 = &.{"explore"};

fn results(h: *LoopHarness) ![]const chat.ToolResult {
    var out: std.ArrayList(chat.ToolResult) = .empty;
    for (h.history.items) |m| if (m.tool_result) |r| try out.append(h.history_arena.allocator(), r);
    return out.items;
}

test "M3b R22: [probe, task, task, probe] runs the probe, then both tasks at once, then the probe" {
    const h = try LoopHarness.init(
        "{\"tool_calls\":[{\"name\":\"probe\",\"args\":{\"n\":0}},{\"name\":\"task\",\"args\":{\"description\":\"a\",\"prompt\":\"x\",\"agent\":\"explore\"}},{\"name\":\"task\",\"args\":{\"description\":\"b\",\"prompt\":\"y\",\"agent\":\"explore\"}},{\"name\":\"probe\",\"args\":{\"n\":1}}]}\n{\"text\":\"done\"}\n",
        10,
        &list,
    );
    defer h.deinit();
    var fs: FakeSpawner = .{};
    const t = h.turn();
    t.spawner = fs.spawner(explore);
    const r = try loop.runTurn(t, "go");
    try std.testing.expectEqual(loop.TurnResult.Status.done, r.status);
    try std.testing.expectEqual(@as(u32, 2), fs.prepared);
    // R22: every prepared call that reached the registry is reported finished.
    try std.testing.expectEqual(@as(u32, 2), fs.finished);
    const want = [_][]const u8{ "p0", "t+", "t+", "t-", "t-", "p1" };
    try std.testing.expectEqual(want.len, fs.log_len);
    for (want, fs.log[0..fs.log_len]) |w, got| try std.testing.expectEqualStrings(w, got);
    // Results in call order.
    const rs = try results(h);
    try std.testing.expectEqual(@as(usize, 4), rs.len);
    for (rs, [_][]const u8{ "probe", "task", "task", "probe" }) |res, name| try std.testing.expectEqualStrings(name, res.name);
}

test "M3b R15, R34: a task that prepare refuses fails with its text, never runs, and the turn goes on" {
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"task\",\"args\":{\"description\":\"a\",\"prompt\":\"x\",\"agent\":\"nope\"}}]}\n{\"text\":\"done\"}\n", 10, &list);
    defer h.deinit();
    var fs: FakeSpawner = .{};
    const t = h.turn();
    t.spawner = fs.spawner(explore);
    const r = try loop.runTurn(t, "go");
    try std.testing.expectEqual(loop.TurnResult.Status.done, r.status);
    try std.testing.expectEqual(@as(u32, 2), r.steps);
    const rs = try results(h);
    try std.testing.expectEqual(chat.ToolStatus.failed, rs[0].status);
    try std.testing.expectEqualStrings("no agent named \"nope\"; available: explore", rs[0].content);
    try std.testing.expectEqual(@as(u32, 0), fs.started);
    // A refused call holds no ticket, so nothing is reported finished.
    try std.testing.expectEqual(@as(u32, 0), fs.finished);
}

test "M3b R14: task is sent only when the turn has a spawner that can start an agent" {
    const Logged = struct { tools: []const []const u8 };
    const cases = [_]struct { spawner: bool, startable: []const []const u8, sent: bool }{
        .{ .spawner = false, .startable = &.{}, .sent = false },
        .{ .spawner = true, .startable = &.{}, .sent = false },
        .{ .spawner = true, .startable = explore, .sent = true },
    };
    for (cases) |c| {
        const h = try LoopHarness.init("{\"text\":\"hi\"}\n", 10, &list);
        defer h.deinit();
        var fs: FakeSpawner = .{};
        const t = h.turn();
        if (c.spawner) t.spawner = fs.spawner(c.startable);
        _ = try loop.runTurn(t, "go");
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const log = try h.readFakeLog();
        const line = log[0 .. std.mem.indexOfScalar(u8, log, '\n') orelse log.len];
        const sent = (try std.json.parseFromSliceLeaky(Logged, arena.allocator(), line, .{ .ignore_unknown_fields = true })).tools;
        var has = false;
        for (sent) |name| has = has or std.mem.eql(u8, name, "task");
        try std.testing.expectEqual(c.sent, has);
    }
}

test "M3b R23: a child's question that nobody answered makes a done turn denied_noninteractive" {
    const h = try LoopHarness.init("{\"text\":\"hi\"}\n", 10, &list);
    defer h.deinit();
    var fs: FakeSpawner = .{ .nobody = true };
    const t = h.turn();
    t.spawner = fs.spawner(explore);
    const r = try loop.runTurn(t, "go");
    try std.testing.expectEqual(loop.TurnResult.Status.denied_noninteractive, r.status);
}

test "M3b R23: a cancelled turn stays cancelled when nobody answered a child" {
    const h = try LoopHarness.init("{\"text\":\"hi\"}\n", 10, &list);
    defer h.deinit();
    var fs: FakeSpawner = .{ .nobody = true };
    const t = h.turn();
    t.spawner = fs.spawner(explore);
    h.cancel.store(true, .release);
    const r = try loop.runTurn(t, "go");
    try std.testing.expectEqual(loop.TurnResult.Status.cancelled, r.status);
}

test "M3b R19: the last step that still calls tools is capped; one that answers is not" {
    {
        const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"probe\",\"args\":{\"n\":0}}]}\n", 1, &list);
        defer h.deinit();
        const r = try loop.runTurn(h.turn(), "go");
        try std.testing.expect(r.capped);
        try std.testing.expectEqual(loop.TurnResult.Status.done, r.status);
    }
    {
        const h = try LoopHarness.init("{\"text\":\"fine\"}\n", 1, &list);
        defer h.deinit();
        const r = try loop.runTurn(h.turn(), "go");
        try std.testing.expect(!r.capped);
    }
}

test "C1 R27: runBatch begins a reply once, before it prepares that reply's task calls" {
    const h = try LoopHarness.init(
        "{\"tool_calls\":[{\"name\":\"task\",\"args\":{\"description\":\"a\",\"prompt\":\"x\",\"agent\":\"explore\"}},{\"name\":\"task\",\"args\":{\"description\":\"b\",\"prompt\":\"y\",\"agent\":\"explore\"}}]}\n" ++
            "{\"tool_calls\":[{\"name\":\"task\",\"args\":{\"description\":\"c\",\"prompt\":\"z\",\"agent\":\"explore\"}}]}\n" ++
            "{\"text\":\"done\"}\n",
        10,
        &list,
    );
    defer h.deinit();
    var fs: FakeSpawner = .{};
    const t = h.turn();
    t.spawner = fs.spawner(explore);
    const r = try loop.runTurn(t, "go");
    try std.testing.expectEqual(loop.TurnResult.Status.done, r.status);
    try std.testing.expectEqual(@as(u32, 2), fs.begun);
    try std.testing.expectEqual(@as(u32, 3), fs.prepared);
    // Both calls of the first reply were prepared after the first `beginReply`, the third after
    // the second.
    try std.testing.expectEqualSlices(u32, &.{ 1, 1, 2 }, fs.begun_at[0..3]);
}

test "C1 R28: a final step whose reply is cut off while it calls tools is capped" {
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"probe\",\"args\":{\"n\":0}}],\"finish\":\"length\"}\n", 1, &list);
    defer h.deinit();
    const r = try loop.runTurn(h.turn(), "go");
    try std.testing.expect(r.capped);
    try std.testing.expectEqual(loop.TurnResult.Status.done, r.status);
    const rs = try results(h);
    try std.testing.expectEqual(@as(usize, 1), rs.len);
    try std.testing.expectEqual(chat.ToolStatus.failed, rs[0].status);
    try std.testing.expect(std.mem.startsWith(u8, rs[0].content, "not run: the reply was cut off before its end"));
}
