//! The runner (M3b R15–R22, R25, R27, R34) through real parent and child turns on the fake
//! provider: one script serves both, and a child's steps are chosen by `match` on its prompt.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const agent = @import("../agent/agent.zig");
const tools = @import("../tools/tools.zig");
const permissions = @import("../permissions/permissions.zig");
const session = @import("../session/session.zig");
const defs = @import("defs.zig");
const discover = @import("discover.zig");
const task_tool = @import("task_tool.zig");
const worktree_task = @import("worktree_task.zig");
const vcs = @import("../vcs/vcs.zig");
const Runner = @import("runner.zig").Runner;
const LoopHarness = agent.test_loop.LoopHarness;
const chat = shared.chat;

const gpa = std.testing.allocator;

const small: defs.Agent = .{ .name = "small", .description = "Small jobs", .model = "fake/small" };
const no_edit: defs.Agent = .{ .name = "noedit", .description = "Changes nothing", .mode = .primary, .rules = &.{.{ .tool = .edit, .action = .deny }} };
const agents = defs.builtins ++ [_]defs.Agent{ small, no_edit };

const Rig = struct {
    h: *LoopHarness,
    set: discover.Set,
    runner: Runner = undefined,

    fn init(script: []const u8, max_steps: u32) !*Rig {
        const r = try gpa.create(Rig);
        errdefer gpa.destroy(r);
        r.* = .{ .h = try LoopHarness.init(script, max_steps, &.{}), .set = .{ .arena = .init(gpa), .agents = &agents } };
        const a = r.h.history_arena.allocator();
        const list = try std.mem.concat(a, tools.Tool, &.{ tools.builtin(&.{}), &.{try task_tool.tool(a, &r.set)} });
        r.h.registry = tools.Registry.init(list);
        return r;
    }

    /// After the test has set the surface up: the runner reads it.
    fn attach(r: *Rig, parent: []const u8) !*agent.Turn {
        const t = r.h.turn();
        try r.runner.init(gpa, t, .{ .store = &r.h.store, .agents = &r.set, .parent = r.set.get(parent).?, .max_steps = r.h.cfg.max_steps });
        return t;
    }

    fn deinit(r: *Rig) void {
        r.runner.deinit();
        r.h.deinit();
        r.set.deinit();
        gpa.destroy(r);
    }

    /// The tool results of the parent's history, in order.
    fn results(r: *Rig) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (r.h.history.items) |m| if (m.tool_result) |res| try out.append(r.h.history_arena.allocator(), res.content);
        return out.items;
    }

    /// The task id in a result.
    fn idOf(result: []const u8) []const u8 {
        const start = "task_id: ".len;
        return result[start .. start + 20];
    }

    fn childLog(r: *Rig, id: []const u8) ![]u8 {
        const s = try r.h.store.open(r.h.root, id);
        defer s.close();
        const bytes = try s.logBytes(gpa);
        defer gpa.free(bytes);
        return r.h.history_arena.allocator().dupe(u8, bytes);
    }

    /// The fake log's request lines whose last user message contains `needle`.
    fn requests(r: *Rig, needle: []const u8) ![]const std.json.Value {
        const a = r.h.history_arena.allocator();
        var out: std.ArrayList(std.json.Value) = .empty;
        var lines = std.mem.splitScalar(u8, try r.h.readFakeLog(), '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const v = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
            const last = v.object.get("last_user") orelse continue;
            if (std.mem.indexOf(u8, last.string, needle) != null) try out.append(a, v);
        }
        return out.items;
    }
};

inline fn taskCall(comptime description: []const u8, comptime prompt: []const u8, comptime name: []const u8) []const u8 {
    return "{\"name\":\"task\",\"args\":{\"description\":\"" ++ description ++ "\",\"prompt\":\"" ++ prompt ++ "\",\"agent\":\"" ++ name ++ "\"}}";
}

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

test "M3b R16, R17, R19, R27: a child runs a turn of its own; the parent gets its result and its cost" {
    const r = try Rig.init(
        "{\"tool_calls\":[" ++ taskCall("Find a", "job-a: look", "small") ++ "]}\n" ++
            "{\"match\":\"job-a\",\"text\":\"found a\",\"usage\":{\"input_tokens\":5,\"output_tokens\":2}}\n" ++
            "{\"text\":\"all done\"}\n",
        10,
    );
    defer r.deinit();
    const res = try agent.runTurn(try r.attach("build"), "go");
    try std.testing.expectEqual(agent.TurnResult.Status.done, res.status);
    const got = try r.results();
    try std.testing.expectEqual(@as(usize, 1), got.len);
    const id = Rig.idOf(got[0]);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(r.h.history_arena.allocator(), "task_id: {s}\nagent: small\nstatus: done\n\nfound a", .{id}), got[0]);
    // R17: the child's session, its meta and its own log.
    const meta = (try r.h.store.childMeta(r.h.history_arena.allocator(), r.h.root, id)).?;
    try std.testing.expectEqualStrings(r.h.sess.id, meta.parent);
    try std.testing.expectEqualStrings("small", meta.agent);
    try std.testing.expectEqualStrings("Find a", meta.title);
    const log = try r.childLog(id);
    try std.testing.expect(has(log, "\"turn_start\":{\"model\":\"fake/small\"}") and has(log, "job-a: look") and has(log, "found a") and has(log, "\"turn_end\":{\"status\":\"done\"}"));
    // R19: the child's request uses its model and offers no `task`. The fake log has the model
    // without its provider.
    const reqs = try r.requests("job-a");
    try std.testing.expectEqual(@as(usize, 1), reqs.len);
    try std.testing.expectEqualStrings("small", reqs[0].object.get("model").?.string);
    for (reqs[0].object.get("tools").?.array.items) |n| try std.testing.expect(!std.mem.eql(u8, n.string, "task"));
    // R27: the parent's session has the child's usage with the child's model; the surface counted it.
    const parent_log = try r.h.sessionLog();
    try std.testing.expect(has(parent_log, "\"input_tokens\":5") and has(parent_log, "\"model\":\"fake/small\""));
    try std.testing.expect(r.h.surface_state.compaction_charges >= 1);
    // The parent's history has none of the child's messages.
    for (r.h.history.items) |m| if (m.tool_result == null) try std.testing.expect(!has(m.text, "found a"));
}

test "M3b R22: five children: results in call order, slots in ticket order" {
    const r = try Rig.init(
        "{\"tool_calls\":[" ++ taskCall("One", "job-1", "small") ++ "," ++ taskCall("Two", "job-2", "small") ++ "," ++ taskCall("Three", "job-3", "small") ++ "," ++ taskCall("Four", "job-4", "small") ++ "," ++ taskCall("Five", "job-5", "small") ++ "]}\n" ++
            "{\"match\":\"job-5\",\"text\":\"r5\"}\n{\"match\":\"job-4\",\"text\":\"r4\"}\n{\"match\":\"job-3\",\"text\":\"r3\"}\n{\"match\":\"job-2\",\"text\":\"r2\"}\n{\"match\":\"job-1\",\"text\":\"r1\"}\n" ++
            "{\"text\":\"all done\"}\n",
        10,
    );
    defer r.deinit();
    _ = try agent.runTurn(try r.attach("build"), "go");
    const got = try r.results();
    try std.testing.expectEqual(@as(usize, 5), got.len);
    for (got, [_][]const u8{ "r1", "r2", "r3", "r4", "r5" }) |text, want| {
        try std.testing.expect(std.mem.endsWith(u8, text, want));
        try std.testing.expect(has(text, "\nstatus: done\n\n"));
    }
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2, 3, 4 }, r.runner.slots.order[0..r.runner.slots.order_len]);
    try std.testing.expectEqual(@as(u32, 0), r.runner.slots.running);
}

test "M3b R15, R34: refused calls are failed results and the turn goes on; the 33rd task is refused" {
    var calls: std.ArrayList(u8) = .empty;
    defer calls.deinit(gpa);
    try calls.appendSlice(gpa, "{\"tool_calls\":[" ++ taskCall("Bad", "x", "plan") ++
        ",{\"name\":\"task\",\"args\":{\"description\":\"Tree\",\"prompt\":\"x\",\"agent\":\"small\",\"worktree\":true}}");
    // `match` is a substring test: `job-n01;` cannot match `job-n10;`.
    for (0..33) |i| try calls.print(gpa, ",{{\"name\":\"task\",\"args\":{{\"description\":\"N{d:0>2}\",\"prompt\":\"job-n{d:0>2};\",\"agent\":\"small\"}}}}", .{ i, i });
    try calls.appendSlice(gpa, "]}\n");
    for (0..32) |i| try calls.print(gpa, "{{\"match\":\"job-n{d:0>2};\",\"text\":\"ok\"}}\n", .{i});
    try calls.appendSlice(gpa, "{\"text\":\"all done\"}\n");
    const r = try Rig.init(calls.items, 10);
    defer r.deinit();
    const res = try agent.runTurn(try r.attach("build"), "go");
    try std.testing.expectEqual(agent.TurnResult.Status.done, res.status);
    const got = try r.results();
    try std.testing.expectEqual(@as(usize, 35), got.len);
    try std.testing.expectEqualStrings("agent \"plan\" cannot run as a task; available: explore, general, small", got[0]);
    // M3b R30: the rig's `.git` is an empty folder, which the safety check refuses.
    try std.testing.expectEqualStrings(vcs.unsafe_text, got[1]);
    for (got[2..34]) |text| try std.testing.expect(has(text, "status: done"));
    try std.testing.expectEqualStrings(task_tool.too_many_text, got[34]);
    try std.testing.expectEqual(@as(usize, 32), r.runner.slots.order_len);
}

test "M3b R18: task_id continues the agent's task; a wrong one lists the valid ids; the same id twice is still running" {
    const turn_one = "{\"tool_calls\":[" ++ taskCall("First", "job-x one", "small") ++ "]}\n" ++
        "{\"match\":\"job-x one\",\"text\":\"first answer\"}\n" ++
        "{\"text\":\"turn one done\"}\n";
    const r = try Rig.init(turn_one, 10);
    defer r.deinit();
    _ = try agent.runTurn(try r.attach("build"), "go");
    const id = try r.h.history_arena.allocator().dupe(u8, Rig.idOf((try r.results())[0]));
    r.runner.deinit();
    // Turn two: the same task twice, a wrong agent and a made-up id.
    const a = r.h.history_arena.allocator();
    const script = try std.fmt.allocPrint(a, "{s}{{\"tool_calls\":[" ++
        "{{\"name\":\"task\",\"args\":{{\"description\":\"Again\",\"prompt\":\"job-x two\",\"agent\":\"small\",\"task_id\":\"{s}\"}}}}," ++
        "{{\"name\":\"task\",\"args\":{{\"description\":\"Again\",\"prompt\":\"job-x three\",\"agent\":\"small\",\"task_id\":\"{s}\"}}}}," ++
        "{{\"name\":\"task\",\"args\":{{\"description\":\"Other\",\"prompt\":\"p\",\"agent\":\"general\",\"task_id\":\"{s}\"}}}}," ++
        "{{\"name\":\"task\",\"args\":{{\"description\":\"Bad\",\"prompt\":\"p\",\"agent\":\"small\",\"task_id\":\"../../x\"}}}}" ++
        "]}}\n{{\"match\":\"job-x two\",\"text\":\"second answer\"}}\n{{\"text\":\"turn two done\"}}\n", .{ turn_one, id, id, id });
    try r.h.tmp.dir.writeFile(r.h.io, .{ .sub_path = "script.jsonl", .data = script });
    // Only turn two's results from here on.
    r.h.history.clearRetainingCapacity();
    _ = try agent.runTurn(try r.attach("build"), "go on");
    const got = try r.results();
    try std.testing.expectEqual(@as(usize, 4), got.len);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "task_id: {s}\nagent: small\nstatus: done\n\nsecond answer", .{id}), got[0]);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "task {s} is still running", .{id}), got[1]);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "task_id {s} is not a task of agent general in this session; valid: none", .{id}), got[2]);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "task_id <invalid id> is not a task of agent small in this session; valid: {s}", .{id}), got[3]);
    // The child's second turn saw its first: its request carries the earlier answer.
    const reqs = try r.requests("job-x two");
    try std.testing.expectEqual(@as(usize, 1), reqs.len);
    const history = reqs[0].object.get("history").?.array.items;
    var saw = false;
    for (history) |m| saw = saw or std.mem.eql(u8, m.object.get("text").?.string, "first answer");
    try std.testing.expect(saw);
    const log = try r.childLog(id);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, log, "\"turn_start\""));
}

test "M3b R20, R21: a child gets what both agents allow; its approval is the parent's" {
    const r = try Rig.init(
        "{\"tool_calls\":[" ++ taskCall("Make", "job-m", "general") ++ "]}\n" ++
            "{\"match\":\"job-m\",\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"w.txt\",\"content\":\"x\"}},{\"name\":\"shell\",\"args\":{\"command\":\"touch s.txt\"}}]}\n" ++
            "{\"match\":\"job-m\",\"text\":\"tried\"}\n" ++
            "{\"text\":\"all done\"}\n",
        10,
    );
    defer r.deinit();
    r.h.surface_state.decision = .allow_project;
    _ = try agent.runTurn(try r.attach("noedit"), "go");
    // `write`: closed by the parent's deny without a pattern (R21). `shell`: asked, with the label.
    try std.testing.expectError(error.FileNotFound, r.h.repoFile("w.txt"));
    _ = try r.h.repoFile("s.txt");
    try std.testing.expectEqualStrings("general · Make: ", r.h.surface_state.label());
    try std.testing.expectEqualStrings("shell", r.h.surface_state.askedName());
    const id = Rig.idOf((try r.results())[0]);
    try std.testing.expect(has(try r.childLog(id), "tool 'write' is not available to agent general"));
    // R20: the approval is stored where the parent's would be.
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try std.testing.expectEqual(@as(usize, 1), (try r.h.permissions.policy(arena.allocator())).project_approvals.len);
}

test "M3b R16, R19: the child's step cap gives step limit; its failure gives failed with the reason" {
    const r = try Rig.init(
        "{\"tool_calls\":[" ++ taskCall("Loop", "job-l", "small") ++ "," ++ taskCall("Fail", "job-f", "small") ++ "]}\n" ++
            "{\"match\":\"job-l\",\"tool_calls\":[{\"name\":\"glob\",\"args\":{\"pattern\":\"*\"}}]}\n" ++
            "{\"match\":\"job-l\",\"tool_calls\":[{\"name\":\"glob\",\"args\":{\"pattern\":\"*\"}}]}\n" ++
            "{\"match\":\"job-f\",\"fail\":{\"status\":400,\"body\":\"bad request\"}}\n" ++
            "{\"text\":\"all done\"}\n",
        2,
    );
    defer r.deinit();
    const res = try agent.runTurn(try r.attach("build"), "go");
    try std.testing.expectEqual(agent.TurnResult.Status.done, res.status);
    const got = try r.results();
    try std.testing.expect(has(got[0], "\nstatus: step limit\n\n" ++ task_tool.no_final_text));
    try std.testing.expect(has(got[1], "\nstatus: failed\nerror: ") and (has(got[1], "400") or has(got[1], "bad request")));
    try std.testing.expect(std.mem.endsWith(u8, got[1], "\n\n" ++ task_tool.no_final_text));
    try std.testing.expectEqual(chat.ToolStatus.failed, r.h.history.items[3].tool_result.?.status);
}

/// Set by the test that cancels on a question.
var cancel_on_ask: ?*std.atomic.Value(bool) = null;

fn askThenCancel(_: *anyopaque, _: agent.Ask) agent.Decision {
    cancel_on_ask.?.store(true, .release);
    return .deny;
}

test "M3b R25: a cancel stops the running child; a waiting one never starts and logs a cancelled turn" {
    const r = try Rig.init(
        "{\"tool_calls\":[" ++ taskCall("Ask", "job-c1", "general") ++ "," ++ taskCall("Wait", "job-c2", "general") ++ "]}\n" ++
            "{\"match\":\"job-c1\",\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"touch c.txt\"}}]}\n" ++
            "{\"match\":\"job-c1\",\"text\":\"never\"}\n" ++
            "{\"match\":\"job-c2\",\"text\":\"never\"}\n" ++
            "{\"text\":\"never\"}\n",
        10,
    );
    defer r.deinit();
    const t = try r.attach("build");
    // One slot: the second child waits until the first has ended.
    r.runner.slots.max = 1;
    cancel_on_ask = &r.h.cancel;
    defer cancel_on_ask = null;
    r.runner.shared.parent.askPermissionFn = askThenCancel;
    const res = try agent.runTurn(t, "go");
    try std.testing.expectEqual(agent.TurnResult.Status.cancelled, res.status);
    const got = try r.results();
    try std.testing.expectEqual(@as(usize, 2), got.len);
    for (got) |text| try std.testing.expect(has(text, "\nstatus: cancelled\n"));
    try std.testing.expectEqualSlices(u32, &.{0}, r.runner.slots.order[0..r.runner.slots.order_len]);
    try std.testing.expectEqual(@as(usize, 0), (try r.requests("job-c2")).len);
    for (got) |text| {
        const log = try r.childLog(Rig.idOf(text));
        try std.testing.expect(std.mem.endsWith(u8, log, "{\"turn_end\":{\"status\":\"cancelled\"}}\n"));
    }
    try std.testing.expect(has(try r.childLog(Rig.idOf(got[1])), "job-c2"));
}

/// The test that fails the parent's second `onToolStart` while the first child asks.
const FailStart = struct {
    var asking: std.Io.Event = .unset;
    var never: std.Io.Event = .unset;
    var starts: u32 = 0;

    fn start(_: *anyopaque, _: chat.ToolCall) anyerror!void {
        starts += 1;
        if (starts == 1) return;
        try asking.wait(std.testing.io);
        return error.TestStop;
    }

    /// Waits until its task is cancelled; then denies, as a cancelled prompt does.
    fn ask(_: *anyopaque, _: agent.Ask) agent.Decision {
        asking.set(std.testing.io);
        never.wait(std.testing.io) catch std.testing.io.recancel();
        return .deny;
    }
};

test "M3b R25: a batch that fails while a child asks cancels the child, not denies its call" {
    const r = try Rig.init(
        "{\"tool_calls\":[" ++ taskCall("Ask", "job-e1", "general") ++ "," ++ taskCall("Two", "job-e2", "general") ++ "]}\n" ++
            "{\"match\":\"job-e1\",\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"touch e.txt\"}}]}\n" ++
            "{\"match\":\"job-e1\",\"text\":\"never\"}\n" ++
            "{\"text\":\"never\"}\n",
        10,
    );
    defer r.deinit();
    FailStart.asking = .unset;
    FailStart.starts = 0;
    const t = try r.attach("build");
    // The turn's own surface: the locked one would hold the lock that the child's reports need.
    t.surface.onToolStartFn = FailStart.start;
    r.runner.shared.parent.askPermissionFn = FailStart.ask;
    try std.testing.expectError(error.TestStop, agent.runTurn(t, "go"));
    try std.testing.expect(r.h.cancel.load(.acquire));
    const a = r.h.history_arena.allocator();
    const ids = try r.h.store.children(a, r.h.root, r.h.sess.id, "general", 8);
    try std.testing.expectEqual(@as(usize, 2), ids.len);
    var asked = false;
    for (ids) |id| {
        // The second call never ran: its session stays open until the runner ends.
        const log = r.childLog(id) catch |e| if (e == error.SessionInUse) continue else return e;
        try std.testing.expect(!has(log, agent.gate.denied_by_user_text));
        asked = asked or has(log, agent.loop.cancelled_text);
    }
    try std.testing.expect(asked);
    try std.testing.expectError(error.FileNotFound, r.h.repoFile("e.txt"));
}

test "M3b R23: nobody to answer a child's question: the parent's turn is denied_noninteractive" {
    const r = try Rig.init(
        "{\"tool_calls\":[" ++ taskCall("Ask", "job-q", "general") ++ "]}\n" ++
            "{\"match\":\"job-q\",\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"touch q.txt\"}}]}\n" ++
            "{\"match\":\"job-q\",\"text\":\"could not\"}\n" ++
            "{\"text\":\"parent done\"}\n",
        10,
    );
    defer r.deinit();
    r.h.surface_state.decision = .deny_noninteractive;
    r.h.surface_state.interactive = false;
    const res = try agent.runTurn(try r.attach("build"), "go");
    try std.testing.expectEqual(agent.TurnResult.Status.denied_noninteractive, res.status);
    try std.testing.expect(has((try r.results())[0], "\nstatus: done\n"));
    try std.testing.expectError(error.FileNotFound, r.h.repoFile("q.txt"));
}

test "M3b R23: --yes refuses a child's dangerous call: the parent's turn is denied_noninteractive" {
    const r = try Rig.init(
        "{\"tool_calls\":[" ++ taskCall("Wipe", "job-y", "general") ++ "]}\n" ++
            "{\"match\":\"job-y\",\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"rm -rf x; touch y.txt\"}}]}\n" ++
            "{\"match\":\"job-y\",\"text\":\"could not\"}\n" ++
            "{\"text\":\"parent done\"}\n",
        10,
    );
    defer r.deinit();
    r.h.yes = true;
    r.h.surface_state.interactive = false;
    const res = try agent.runTurn(try r.attach("build"), "go");
    try std.testing.expectEqual(agent.TurnResult.Status.denied_noninteractive, res.status);
    try std.testing.expect(has((try r.results())[0], "\nstatus: done\n"));
    try std.testing.expectError(error.FileNotFound, r.h.repoFile("y.txt"));
}

test "M3b R22: arguments the registry would refuse take no ticket; a prepared call that never ran gives its ticket back" {
    const r = try Rig.init("{\"match\":\"job-b\",\"text\":\"b done\"}\n", 10);
    defer r.deinit();
    const t = try r.attach("build");
    const s = t.spawner.?;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // Over the registry's cap: refused in `prepare`, before a ticket.
    const big = try a.alloc(u8, tools.max_args_bytes + 1);
    @memset(big, ' ');
    try std.testing.expectEqualStrings("invalid arguments: larger than 8388608 bytes", (try s.prepare(a, .{ .id = "big", .name = "task", .args_json = big })).?);
    try std.testing.expectEqual(@as(u32, 0), r.runner.slots.next_ticket);
    // `a` gets ticket 0 and never runs (as when the registry refuses it); `b` gets ticket 1.
    try std.testing.expectEqual(null, try s.prepare(a, .{ .id = "a", .name = "task", .args_json = "{\"description\":\"A\",\"prompt\":\"job-a\",\"agent\":\"small\"}" }));
    try std.testing.expectEqual(null, try s.prepare(a, .{ .id = "b", .name = "task", .args_json = "{\"description\":\"B\",\"prompt\":\"job-b\",\"agent\":\"small\"}" }));
    r.runner.slots.max = 1;
    s.finished("a");
    // Without `finished("a")`, `b` would wait for ticket 0 forever.
    var ctx = agent.loop.context(t, a);
    ctx.call_id = "b";
    const out = try s.run(&ctx);
    try std.testing.expect(std.mem.endsWith(u8, out.text, "\nstatus: done\n\nb done"));
    s.finished("b"); // ran: nothing more happens
    try std.testing.expectEqualSlices(u32, &.{1}, r.runner.slots.order[0..r.runner.slots.order_len]);
}

test "M3b R22: a second call with the same id is refused: no ticket, no session" {
    const r = try Rig.init("{\"match\":\"job-d1\",\"text\":\"first ran\"}\n", 10);
    defer r.deinit();
    const t = try r.attach("build");
    const s = t.spawner.?;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqual(null, try s.prepare(a, .{ .id = "d", .name = "task", .args_json = "{\"description\":\"One\",\"prompt\":\"job-d1\",\"agent\":\"small\"}" }));
    try std.testing.expectEqualStrings(task_tool.same_id_text, (try s.prepare(a, .{ .id = "d", .name = "task", .args_json = "{\"description\":\"Two\",\"prompt\":\"job-d2\",\"agent\":\"small\"}" })).?);
    try std.testing.expectEqual(@as(u32, 1), r.runner.slots.next_ticket);
    try std.testing.expectEqual(@as(usize, 1), (try r.h.store.children(a, r.h.root, r.h.sess.id, "small", 8)).len);
    // The first call is the one that runs.
    var ctx = agent.loop.context(t, a);
    ctx.call_id = "d";
    const out = try s.run(&ctx);
    try std.testing.expect(std.mem.endsWith(u8, out.text, "\nstatus: done\n\nfirst ran"));
}

test "M3b R16: a 2 MiB final text is capped in the parent's result and stored in the parent's session" {
    var script: std.ArrayList(u8) = .empty;
    defer script.deinit(gpa);
    try script.appendSlice(gpa, "{\"tool_calls\":[" ++ taskCall("Big", "job-big", "small") ++ "]}\n{\"match\":\"job-big\",\"text\":\"");
    try script.appendNTimes(gpa, 'x', 2 << 20);
    try script.appendSlice(gpa, "\"}\n{\"text\":\"all done\"}\n");
    const r = try Rig.init(script.items, 10);
    defer r.deinit();
    _ = try agent.runTurn(try r.attach("build"), "go");
    const got = (try r.results())[0];
    try std.testing.expect(got.len < 64 * 1024);
    try std.testing.expect(std.mem.startsWith(u8, got, "task_id: "));
    const handle = tools.outputHandle(got).?;
    try std.testing.expect((try r.h.sess.blobSize(handle)) > 2 << 20);
}

test "M3b R19: a child's todos and read files are its own" {
    const r = try Rig.init(
        "{\"tool_calls\":[" ++ taskCall("Note", "job-own", "general") ++ "]}\n" ++
            "{\"match\":\"job-own\",\"tool_calls\":[{\"name\":\"todo\",\"args\":{\"todos\":[{\"content\":\"child item\",\"status\":\"pending\"}]}},{\"name\":\"read\",\"args\":{\"path\":\"a.txt\"}}]}\n" ++
            "{\"match\":\"job-own\",\"text\":\"noted\"}\n" ++
            "{\"text\":\"all done\"}\n",
        10,
    );
    defer r.deinit();
    try r.h.tmp.dir.writeFile(r.h.io, .{ .sub_path = "repo/a.txt", .data = "hello\n" });
    _ = try agent.runTurn(try r.attach("build"), "go");
    const log = try r.childLog(Rig.idOf((try r.results())[0]));
    try std.testing.expect(has(log, "child item") and has(log, "hello"));
    try std.testing.expectEqual(@as(usize, 0), r.h.tool_state.todos.items.items.len);
    try std.testing.expectEqual(@as(u32, 0), r.h.tool_state.reads.map.count());
}

test "M3b R19: a child's background shell is stopped when the child ends" {
    const r = try Rig.init(
        "{\"tool_calls\":[" ++ taskCall("Bg", "job-bg", "general") ++ "]}\n" ++
            "{\"match\":\"job-bg\",\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"echo $$ > bg.pid && exec sleep 30\",\"background\":true}}]}\n" ++
            // Waits (10 s at most) until the job has written its pid: then it surely runs.
            "{\"match\":\"job-bg\",\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"i=0; while [ ! -s bg.pid ] && [ $i -lt 1000 ]; do sleep 0.01; i=$((i+1)); done; cat bg.pid\"}}]}\n" ++
            "{\"match\":\"job-bg\",\"text\":\"started\"}\n" ++
            "{\"text\":\"all done\"}\n",
        10,
    );
    defer r.deinit();
    try r.h.env.put("PATH", "/usr/bin:/bin");
    _ = try agent.runTurn(try r.attach("build"), "go");
    const text = try r.h.repoFile("bg.pid");
    const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, text, " \n"), 10);
    // The child's `tools.State.deinit` killed the job's group: it is gone within 2 s.
    // As the e2e harness's `groupGoneWithin`: signal 0 to the group until it is not found.
    var gone = false;
    for (0..200) |_| {
        std.posix.kill(-pid, @fromBackingInt(@intCast(0))) catch |e| switch (e) {
            error.ProcessNotFound => {
                gone = true;
                break;
            },
            else => {},
        };
        try std.testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    try std.testing.expect(gone);
    // The parent's own state never had the job.
    try std.testing.expectEqual(@as(usize, 0), r.h.tool_state.shells.jobs.items.len);
}

test "M3b R14: a parent that may start nothing is not offered task" {
    const r = try Rig.init("{\"text\":\"hi\"}\n", 10);
    defer r.deinit();
    const lone: defs.Agent = .{ .name = "lone", .mode = .primary, .tools = .{ .tasks = .{ .only = &.{"nobody"} } } };
    const t = r.h.turn();
    try r.runner.init(gpa, t, .{ .store = &r.h.store, .agents = &r.set, .parent = &lone, .max_steps = 10 });
    _ = try agent.runTurn(t, "go");
    const reqs = try r.requests("go");
    for (reqs[0].object.get("tools").?.array.items) |n| try std.testing.expect(!std.mem.eql(u8, n.string, "task"));
}

inline fn treeCall(comptime description: []const u8, comptime prompt: []const u8, comptime name: []const u8) []const u8 {
    return "{\"name\":\"task\",\"args\":{\"description\":\"" ++ description ++ "\",\"prompt\":\"" ++ prompt ++ "\",\"agent\":\"" ++ name ++ "\",\"worktree\":true}}";
}

/// `/bin/sh -c line` in the rig's project; its output, in the history arena.
fn sh(r: *Rig, line: []const u8) ![]const u8 {
    const out = try shared.process.run(gpa, r.h.io, .{ .argv = &.{ "/bin/sh", "-c", line }, .cwd = r.h.root, .env = &r.h.env, .timeout_ms = 60_000, .max_output_bytes = 1 << 16 });
    defer gpa.free(out.output);
    if (out.exit_code != 0) {
        std.debug.print("{s}\n{s}\n", .{ line, out.output });
        return error.CommandFailed;
    }
    return r.h.history_arena.allocator().dupe(u8, out.output);
}

/// Makes the rig's project a git repository with one commit (M3b Global Constraints).
fn gitRepo(r: *Rig) !void {
    for ([_][2][]const u8{ .{ "PATH", "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin" }, .{ "HOME", r.h.base }, .{ "GIT_CONFIG_GLOBAL", "/dev/null" }, .{ "GIT_CONFIG_NOSYSTEM", "1" } }) |v| try r.h.env.put(v[0], v[1]);
    try r.h.tmp.dir.deleteTree(r.h.io, "repo/.git");
    _ = try sh(r, "git -c init.defaultBranch=main init -q && echo one > a && git add a && " ++ vcs.testing.commit ++ " -m one");
}

test "M3b R32: a worktree that the child left empty goes, with its branch; the meta names it" {
    const r = try Rig.init("{\"tool_calls\":[" ++ treeCall("Look", "job-l", "small") ++ "]}\n" ++
        "{\"match\":\"job-l\",\"text\":\"nothing to change\"}\n" ++
        "{\"text\":\"all done\"}\n", 10);
    defer r.deinit();
    try gitRepo(r);
    const res = try agent.runTurn(try r.attach("build"), "go");
    try std.testing.expectEqual(agent.TurnResult.Status.done, res.status);
    const a = r.h.history_arena.allocator();
    const got = try r.results();
    const id = Rig.idOf(got[0]);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "task_id: {s}\nagent: small\nstatus: done\n\nnothing to change", .{id}), got[0]);
    const meta = (try r.h.store.childMeta(a, r.h.root, id)).?;
    try std.testing.expectEqualStrings("look", meta.worktree);
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ r.h.root, ".worktrees", "look" }), meta.worktree_path);
    try std.testing.expectEqual(@as(usize, 32), meta.worktree_id.len);
    try std.testing.expectError(error.FileNotFound, r.h.tmp.dir.access(r.h.io, "repo/.worktrees/look", .{}));
    try std.testing.expectEqualStrings("", try sh(r, "git branch --list cx/look"));
}

test "M3b R32: a worktree that the child wrote to stays, with the result lines; changes of the project are warned about" {
    const r = try Rig.init("{\"tool_calls\":[" ++ treeCall("Write it", "job-w", "small") ++ "]}\n" ++
        "{\"match\":\"job-w\",\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"w.txt\",\"content\":\"x\"}}]}\n" ++
        "{\"match\":\"job-w\",\"text\":\"wrote\"}\n" ++
        "{\"text\":\"all done\"}\n", 10);
    defer r.deinit();
    try gitRepo(r);
    _ = try sh(r, "echo two > a");
    _ = try agent.runTurn(try r.attach("build"), "go");
    const a = r.h.history_arena.allocator();
    const got = try r.results();
    const id = Rig.idOf(got[0]);
    const path = try std.fs.path.join(a, &.{ r.h.root, ".worktrees", "write-it" });
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "task_id: {s}\nagent: small\nstatus: done\n" ++
        "warning: the task started from the last commit; the uncommitted changes of {s} are not in its worktree\n" ++
        "worktree: {s}\nbranch: cx/write-it\ncommits: 0\nchanged files:\n  ?? w.txt\n\nwrote", .{ id, r.h.root, path }), got[0]);
    // The child's root was its worktree, made from the last commit.
    try r.h.tmp.dir.access(r.h.io, "repo/.worktrees/write-it/w.txt", .{});
    try std.testing.expectError(error.FileNotFound, r.h.tmp.dir.access(r.h.io, "repo/w.txt", .{}));
    try std.testing.expectEqualStrings("one\n", try r.h.tmp.dir.readFileAlloc(r.h.io, "repo/.worktrees/write-it/a", a, .limited(64)));
    try std.testing.expectEqualStrings("two\n", try r.h.tmp.dir.readFileAlloc(r.h.io, "repo/a", a, .limited(64)));
}

/// A diagnoser that keeps the roots it was given and appends a marker.
const Recorder = struct {
    roots: std.ArrayList([]const u8) = .empty,
    a: std.mem.Allocator,

    fn afterWrite(ctx: *anyopaque, _: std.mem.Allocator, w: tools.Written) error{ OutOfMemory, Canceled }![]const u8 {
        const r: *Recorder = @ptrCast(@alignCast(ctx));
        try r.roots.append(r.a, try r.a.dupe(u8, w.root));
        return "\n\nLSP marker";
    }
};

test "M4a R26: a child's writes reach its parent's diagnoser, rooted in its worktree" {
    const r = try Rig.init("{\"tool_calls\":[" ++ treeCall("Write it", "job-w", "small") ++ "]}\n" ++
        "{\"match\":\"job-w\",\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"w.zig\",\"content\":\"x\"}}]}\n" ++
        "{\"match\":\"job-w\",\"text\":\"wrote\"}\n" ++
        "{\"text\":\"all done\"}\n", 10);
    defer r.deinit();
    try gitRepo(r);
    const a = r.h.history_arena.allocator();
    var rec: Recorder = .{ .a = a };
    const t = try r.attach("build");
    t.diagnoser = .{ .ctx = &rec, .afterWriteFn = Recorder.afterWrite };
    _ = try agent.runTurn(t, "go");
    try std.testing.expectEqual(@as(usize, 1), rec.roots.items.len);
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ r.h.root, ".worktrees", "write-it" }), rec.roots.items[0]);
    const log = try r.childLog(Rig.idOf((try r.results())[0]));
    try std.testing.expect(has(log, "wrote 1 bytes to w.zig\\n\\nLSP marker"));
}

test "M3b R32, R34: a resumed task runs in its worktree; when that is gone, the call fails and the turn goes on" {
    const turn_one = "{\"tool_calls\":[" ++ treeCall("Again", "job-a one", "small") ++ "]}\n" ++
        "{\"match\":\"job-a one\",\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"w.txt\",\"content\":\"x\"}}]}\n" ++
        "{\"match\":\"job-a one\",\"text\":\"first\"}\n" ++
        "{\"text\":\"turn one done\"}\n";
    const r = try Rig.init(turn_one, 10);
    defer r.deinit();
    try gitRepo(r);
    _ = try agent.runTurn(try r.attach("build"), "go");
    const a = r.h.history_arena.allocator();
    const id = try a.dupe(u8, Rig.idOf((try r.results())[0]));
    const path = try std.fs.path.join(a, &.{ r.h.root, ".worktrees", "again" });
    r.runner.deinit();
    // Turn two: the same task, without `worktree`, goes on in its worktree.
    const turn_two = try std.fmt.allocPrint(a, "{{\"tool_calls\":[{{\"name\":\"task\",\"args\":{{\"description\":\"Again\",\"prompt\":\"job-a two\",\"agent\":\"small\",\"task_id\":\"{s}\"}}}}]}}\n" ++
        "{{\"match\":\"job-a two\",\"tool_calls\":[{{\"name\":\"write\",\"args\":{{\"path\":\"v.txt\",\"content\":\"y\"}}}}]}}\n" ++
        "{{\"match\":\"job-a two\",\"text\":\"second\"}}\n" ++
        "{{\"text\":\"turn two done\"}}\n", .{id});
    try r.h.tmp.dir.writeFile(r.h.io, .{ .sub_path = "script.jsonl", .data = try std.mem.concat(a, u8, &.{ turn_one, turn_two }) });
    r.h.history.clearRetainingCapacity();
    _ = try agent.runTurn(try r.attach("build"), "go on");
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "task_id: {s}\nagent: small\nstatus: done\n" ++
        "worktree: {s}\nbranch: cx/again\ncommits: 0\nchanged files:\n  ?? v.txt\n  ?? w.txt\n\nsecond", .{ id, path }), (try r.results())[0]);
    try r.h.tmp.dir.access(r.h.io, "repo/.worktrees/again/v.txt", .{});
    r.runner.deinit();
    // Turn three: the worktree was removed.
    _ = try sh(r, "git worktree remove --force .worktrees/again && git branch -D cx/again");
    const turn_three = try std.fmt.allocPrint(a, "{{\"tool_calls\":[{{\"name\":\"task\",\"args\":{{\"description\":\"Again\",\"prompt\":\"job-a three\",\"agent\":\"small\",\"task_id\":\"{s}\"}}}}]}}\n" ++
        "{{\"text\":\"turn three done\"}}\n", .{id});
    try r.h.tmp.dir.writeFile(r.h.io, .{ .sub_path = "script.jsonl", .data = try std.mem.concat(a, u8, &.{ turn_one, turn_two, turn_three }) });
    r.h.history.clearRetainingCapacity();
    const res = try agent.runTurn(try r.attach("build"), "and on");
    try std.testing.expectEqual(agent.TurnResult.Status.done, res.status);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "the worktree of task {s} was removed; start a new task", .{id}), (try r.results())[0]);
}

test "M3b R32: a removal that fails keeps the worktree and says why" {
    const r = try Rig.init("{\"tool_calls\":[" ++ treeCall("Lock", "job-k", "small") ++ "]}\n" ++
        "{\"match\":\"job-k\",\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"git worktree lock .\"}}]}\n" ++
        "{\"match\":\"job-k\",\"text\":\"locked\"}\n" ++
        "{\"text\":\"all done\"}\n", 10);
    defer r.deinit();
    try gitRepo(r);
    _ = try agent.runTurn(try r.attach("build"), "go");
    const a = r.h.history_arena.allocator();
    const path = try std.fs.path.join(a, &.{ r.h.root, ".worktrees", "lock" });
    const got = (try r.results())[0];
    errdefer std.debug.print("{s}\n", .{got});
    try std.testing.expect(has(got, try std.fmt.allocPrint(a, "\nworktree: {s} (not removed: git worktree failed: fatal: cannot remove a locked working tree", .{path})));
    try r.h.tmp.dir.access(r.h.io, "repo/.worktrees/lock", .{});
}

test "M3b R32, R34: worktree: true needs a git repository, and the turn goes on" {
    const r = try Rig.init("{\"tool_calls\":[" ++ treeCall("Tree", "job-t", "small") ++ "]}\n" ++
        "{\"text\":\"all done\"}\n", 10);
    defer r.deinit();
    try r.h.tmp.dir.deleteTree(r.h.io, "repo/.git");
    const res = try agent.runTurn(try r.attach("build"), "go");
    try std.testing.expectEqual(agent.TurnResult.Status.done, res.status);
    try std.testing.expectEqualStrings(worktree_task.needs_repo_text, (try r.results())[0]);
    // Refused before it had a session or a slot.
    try std.testing.expectEqual(@as(usize, 0), r.runner.slots.order_len);
}

test "M3b R28, R32: four worktree tasks of one step get their own names and all go when they end together" {
    const r = try Rig.init("{\"tool_calls\":[" ++ treeCall("Same", "job-s1", "small") ++ "," ++ treeCall("Same", "job-s2", "small") ++ "," ++
        treeCall("Same", "job-s3", "small") ++ "," ++ treeCall("Same", "job-s4", "small") ++ "]}\n" ++
        "{\"match\":\"job-s1\",\"text\":\"one\"}\n" ++
        "{\"match\":\"job-s2\",\"text\":\"two\"}\n" ++
        "{\"match\":\"job-s3\",\"text\":\"three\"}\n" ++
        "{\"match\":\"job-s4\",\"text\":\"four\"}\n" ++
        "{\"text\":\"all done\"}\n", 10);
    defer r.deinit();
    try gitRepo(r);
    _ = try agent.runTurn(try r.attach("build"), "go");
    const a = r.h.history_arena.allocator();
    const got = try r.results();
    try std.testing.expectEqual(@as(usize, 4), got.len);
    // A child that ends early frees its name, so a later call may reuse `same`
    // (R28 asks only that names be unique among worktrees that exist). The
    // test therefore checks shape and cleanup, not which call got which name.
    var seen: [4][]const u8 = undefined;
    for (got, 0..) |res, i| {
        errdefer std.debug.print("{s}\n", .{res});
        // Each was removed: no `worktree:` line, no `not removed`.
        try std.testing.expect(has(res, "\nstatus: done\n\n") and !has(res, "worktree:"));
        const meta = (try r.h.store.childMeta(a, r.h.root, Rig.idOf(res))).?;
        const n = meta.worktree;
        try std.testing.expect(std.mem.eql(u8, n, "same") or
            (std.mem.startsWith(u8, n, "same-") and n.len > "same-".len and
                std.mem.indexOfNone(u8, n["same-".len..], "0123456789") == null));
        seen[i] = n;
    }
    // While all four existed together their names were distinct: at least the
    // first call's name is `same`.
    try std.testing.expectEqualStrings("same", seen[0]);
    try std.testing.expectEqualStrings("", try sh(r, "git branch --list 'cx/*'"));
    try std.testing.expectEqualStrings("", try sh(r, "ls .worktrees"));
}

test "C1 R27: a task id is a duplicate only within one reply; a later reply may use it again" {
    const r = try Rig.init("{\"match\":\"job-1\",\"text\":\"one ran\"}\n{\"match\":\"job-2\",\"text\":\"two ran\"}\n", 10);
    defer r.deinit();
    const t = try r.attach("build");
    const s = t.spawner.?;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = agent.loop.context(t, a);
    ctx.call_id = "t1";
    // Reply 1: `t1` runs; a second `t1` in the same reply is refused.
    s.beginReply();
    try std.testing.expectEqual(null, try s.prepare(a, .{ .id = "t1", .name = "task", .args_json = "{\"description\":\"One\",\"prompt\":\"job-1\",\"agent\":\"small\"}" }));
    try std.testing.expectEqualStrings(task_tool.same_id_text, (try s.prepare(a, .{ .id = "t1", .name = "task", .args_json = "{\"description\":\"Dup\",\"prompt\":\"job-1 again\",\"agent\":\"small\"}" })).?);
    try std.testing.expect(std.mem.endsWith(u8, (try s.run(&ctx)).text, "\nstatus: done\n\none ran"));
    s.finished("t1");
    // Reply 2: `t1` again runs its own child.
    s.beginReply();
    try std.testing.expectEqual(null, try s.prepare(a, .{ .id = "t1", .name = "task", .args_json = "{\"description\":\"Two\",\"prompt\":\"job-2\",\"agent\":\"small\"}" }));
    try std.testing.expect(std.mem.endsWith(u8, (try s.run(&ctx)).text, "\nstatus: done\n\ntwo ran"));
    s.finished("t1");
}

test "C1 R27: a call of an earlier reply that never ran is not taken by a later call with its id" {
    const r = try Rig.init("{\"match\":\"job-1\",\"text\":\"one ran\"}\n{\"match\":\"job-2\",\"text\":\"two ran\"}\n", 10);
    defer r.deinit();
    const t = try r.attach("build");
    const s = t.spawner.?;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // Reply 1 prepares `t1` (ticket 0), which never runs and is never reported finished.
    s.beginReply();
    try std.testing.expectEqual(null, try s.prepare(a, .{ .id = "t1", .name = "task", .args_json = "{\"description\":\"One\",\"prompt\":\"job-1\",\"agent\":\"small\"}" }));
    s.beginReply();
    try std.testing.expectEqual(null, try s.prepare(a, .{ .id = "t1", .name = "task", .args_json = "{\"description\":\"Two\",\"prompt\":\"job-2\",\"agent\":\"small\"}" }));
    // Ticket 0 will never ask for its slot: ticket 1 must not wait for it.
    r.runner.slots.forget(r.h.io, 0);
    var ctx = agent.loop.context(t, a);
    ctx.call_id = "t1";
    try std.testing.expect(std.mem.endsWith(u8, (try s.run(&ctx)).text, "\nstatus: done\n\ntwo ran"));
    s.finished("t1");
    // `deinit` closes reply 1's session, which nothing took.
}

test "C1 R28: a child whose final step's reply is cut off while it calls tools reports step limit" {
    const r = try Rig.init(
        "{\"tool_calls\":[" ++ taskCall("Cut", "job-c", "small") ++ "]}\n" ++
            "{\"match\":\"job-c\",\"tool_calls\":[{\"name\":\"glob\",\"args\":{\"pattern\":\"*\"}}]}\n" ++
            "{\"match\":\"job-c\",\"tool_calls\":[{\"name\":\"glob\",\"args\":{\"pattern\":\"*\"}}],\"finish\":\"length\"}\n" ++
            "{\"text\":\"all done\"}\n",
        2,
    );
    defer r.deinit();
    const res = try agent.runTurn(try r.attach("build"), "go");
    try std.testing.expectEqual(agent.TurnResult.Status.done, res.status);
    const got = try r.results();
    try std.testing.expect(has(got[0], "\nstatus: step limit\n\n" ++ task_tool.no_final_text));
}
