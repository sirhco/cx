//! Tests of `loop.zig`, moved out of it (R24 of M2b).
const std = @import("std");
const shared = @import("../shared/shared.zig");
const config = @import("../config/config.zig");
const gateway = @import("../gateway/gateway.zig");
const tools = @import("../tools/tools.zig");
const session = @import("../session/session.zig");
const permissions = @import("../permissions/permissions.zig");
const prompt = @import("prompt.zig");
const gate = @import("gate.zig");
const surface = @import("surface.zig");
const loop = @import("loop.zig");
const chat = shared.chat;
const Turn = loop.Turn;
const TurnResult = loop.TurnResult;
const runTurn = loop.runTurn;
const Tee = loop.Tee;
const logUsage = loop.logUsage;
const runErrorKind = loop.runErrorKind;
const runErrorMessage = loop.runErrorMessage;
const context = loop.context;
const nowMs = loop.nowMs;
const runBatch = loop.runBatch;
const max_calls_per_step = loop.max_calls_per_step;
const too_many_calls_text = loop.too_many_calls_text;

fn slowRead(ctx: *tools.Context, _: std.json.Value) anyerror!tools.Output {
    try ctx.io.sleep(.fromMilliseconds(200), .awake);
    return .{ .text = "r" };
}
fn slowExec(ctx: *tools.Context, _: std.json.Value) anyerror!tools.Output {
    try ctx.io.sleep(.fromMilliseconds(200), .awake);
    return .{ .text = "e" };
}
const test_tools = [_]tools.Tool{
    .{ .name = "sr", .description = "", .schema_json = "{}", .effect = .read, .run = slowRead },
    .{ .name = "se", .description = "", .schema_json = "{}", .effect = .exec, .run = slowExec },
};

const RecordingSurface = @import("test_loop.zig").RecordingSurface;
const LoopHarness = @import("test_loop.zig").LoopHarness;
const TestMemory = @import("test_loop.zig").TestMemory;

test "R12: stops at the step cap and the final request has no tools" {
    const h = try LoopHarness.init(
        "{\"tool_calls\":[{\"name\":\"sr\"}]}\n{\"tool_calls\":[{\"name\":\"sr\"}]}\n{\"text\":\"summary\",\"finish\":\"stop\"}\n",
        3,
        &test_tools,
    );
    defer h.deinit();
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(@as(u32, 3), r.steps);
    const log = try h.readFakeLog();
    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, log, "\n"), '\n');
    var last: []const u8 = "";
    while (lines.next()) |l| last = l;
    try std.testing.expect(std.mem.indexOf(u8, last, "\"tools\":[]") != null);
}

/// Counts how many calls of a tool run at the same time. No wall-clock limit decides the
/// result, so a slow machine cannot change it.
const Overlap = struct {
    var active: std.atomic.Value(u32) = .init(0);
    var most: std.atomic.Value(u32) = .init(0);

    fn enter() void {
        _ = most.fetchMax(active.fetchAdd(1, .acq_rel) + 1, .acq_rel);
    }
    fn leave() void {
        _ = active.fetchSub(1, .acq_rel);
    }
    /// Returns once three calls have met here; alone it gives up after 10 s.
    fn read(ctx: *tools.Context, _: std.json.Value) anyerror!tools.Output {
        enter();
        defer leave();
        for (0..1000) |_| {
            if (most.load(.acquire) >= 3) break;
            try ctx.io.sleep(.fromMilliseconds(10), .awake);
        }
        return .{ .text = "r" };
    }
    /// Stays long enough for a second call to show up, were it started meanwhile.
    fn exec(ctx: *tools.Context, _: std.json.Value) anyerror!tools.Output {
        enter();
        defer leave();
        try ctx.io.sleep(.fromMilliseconds(100), .awake);
        return .{ .text = "e" };
    }
    const list = [_]tools.Tool{
        .{ .name = "or", .description = "", .schema_json = "{}", .effect = .read, .run = read },
        .{ .name = "oe", .description = "", .schema_json = "{}", .effect = .exec, .run = exec },
    };
};

test "R13: read calls overlap, exec calls do not" {
    const h = try LoopHarness.init(
        "{\"tool_calls\":[{\"name\":\"or\"},{\"name\":\"or\"},{\"name\":\"or\"}]}\n{\"text\":\"ok\"}\n" ++
            "{\"tool_calls\":[{\"name\":\"oe\"},{\"name\":\"oe\"}]}\n{\"text\":\"ok\"}\n",
        10,
        &Overlap.list,
    );
    defer h.deinit();
    h.yes = true;
    Overlap.most.store(0, .release);
    _ = try runTurn(h.turn(), "reads");
    try std.testing.expectEqual(@as(u32, 3), Overlap.most.load(.acquire));
    Overlap.most.store(0, .release);
    _ = try runTurn(h.turn(), "execs");
    try std.testing.expectEqual(@as(u32, 1), Overlap.most.load(.acquire));
}

test "R14: a 429 after tools ran does not re-run them" {
    const h = try LoopHarness.init(
        "{\"tool_calls\":[{\"name\":\"se\"}]}\n{\"fail\":{\"status\":429}}\n{\"text\":\"done\"}\n",
        10,
        &test_tools,
    );
    defer h.deinit();
    h.yes = true;
    h.gw.retry_scale = 0.001;
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(TurnResult.Status.done, r.status);
    try std.testing.expectEqual(@as(u32, 1), h.surface_state.tool_results);
}

test "headless ask without --yes denies writes and reports denied_noninteractive" {
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"se\"}]}\n{\"text\":\"ok\"}\n", 10, &test_tools);
    defer h.deinit();
    h.surface_state.decision = .deny_noninteractive;
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(TurnResult.Status.denied_noninteractive, r.status);
    try std.testing.expect(std.mem.indexOf(u8, try h.sessionLog(), "\"denied\"") != null);
}

test "cancel during a step yields cancelled results for unstarted calls" {
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"se\"},{\"name\":\"se\"}]}\n", 10, &test_tools);
    defer h.deinit();
    h.yes = true;
    h.surface_state.cancel_on_tool_start = &h.cancel;
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(TurnResult.Status.cancelled, r.status);
    try std.testing.expect(std.mem.indexOf(u8, try h.sessionLog(), "cancelled before start") != null);
    try h.expectReplayable();
}

test "deny_noninteractive continues the batch and outranks a later done" {
    // A denied exec, then a read in the same batch that still runs; the model then stops.
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"se\"},{\"name\":\"sr\"},{\"name\":\"se\"}]}\n{\"text\":\"ok\"}\n", 10, &test_tools);
    defer h.deinit();
    h.surface_state.decision = .deny_noninteractive;
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(TurnResult.Status.denied_noninteractive, r.status);
    try std.testing.expectEqual(@as(u32, 2), r.steps);
    try std.testing.expectEqual(@as(u32, 2), h.surface_state.asks);
    const items = h.history.items;
    // user, assistant, 3 results, assistant
    try std.testing.expectEqual(@as(usize, 6), items.len);
    const rs = [_]chat.ToolResult{ items[2].tool_result.?, items[3].tool_result.?, items[4].tool_result.? };
    try std.testing.expectEqual(chat.ToolStatus.denied, rs[0].status);
    try std.testing.expect(std.mem.indexOf(u8, rs[0].content, "denied by policy") != null);
    try std.testing.expect(std.mem.indexOf(u8, rs[0].content, "rerun with --yes") != null);
    try std.testing.expectEqual(chat.ToolStatus.ok, rs[1].status);
    try std.testing.expectEqualStrings("r", rs[1].content);
    try std.testing.expectEqual(chat.ToolStatus.denied, rs[2].status);
    // Results are in call order and match the assistant's calls.
    for (items[1].tool_calls, rs) |c, res| try std.testing.expectEqualStrings(c.id, res.call_id);
    try h.expectReplayable();
}

test "a user deny says so and the turn still ends done" {
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"se\"}]}\n{\"text\":\"ok\"}\n", 10, &test_tools);
    defer h.deinit();
    h.surface_state.decision = .deny;
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(TurnResult.Status.done, r.status);
    try std.testing.expect(std.mem.indexOf(u8, h.history.items[2].tool_result.?.content, "denied by user") != null);
}

test "cancel before the model answers leaves no tool call in the log" {
    const h = try LoopHarness.init("{\"text\":\"partial\",\"tool_calls\":[{\"name\":\"se\"}],\"sleep_ms\":2000}\n", 10, &test_tools);
    defer h.deinit();
    h.yes = true;
    h.cancelAtRequest(1);
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(TurnResult.Status.cancelled, r.status);
    try std.testing.expectEqual(@as(u32, 0), h.surface_state.tool_results);
    for (h.history.items) |m| try std.testing.expectEqual(@as(usize, 0), m.tool_calls.len);
    const log = try h.sessionLog();
    try std.testing.expect(std.mem.indexOf(u8, log, "\"turn_end\":{\"status\":\"cancelled\"}") != null);
    try h.expectReplayable();
}

test "concurrent todo calls in one batch keep the list whole" {
    const list = [_]tools.Tool{} ++ tools.meta_tools.list;
    const one = "{\"name\":\"todo\",\"args\":{\"todos\":[{\"content\":\"a\",\"status\":\"done\"}]}}";
    const two = "{\"name\":\"todo\",\"args\":{\"todos\":[{\"content\":\"b\",\"status\":\"pending\"},{\"content\":\"c\",\"status\":\"pending\"}]}}";
    const h = try LoopHarness.init("{\"tool_calls\":[" ++ one ++ "," ++ two ++ "," ++ one ++ "," ++ two ++ "]}\n{\"text\":\"ok\"}\n", 10, &list);
    defer h.deinit();
    const r = try runTurn(h.turn(), "plan");
    try std.testing.expectEqual(TurnResult.Status.done, r.status);
    const items = h.history.items;
    try std.testing.expectEqualStrings("- [x] a\n", items[2].tool_result.?.content);
    try std.testing.expectEqualStrings("- [ ] b\n- [ ] c\n", items[3].tool_result.?.content);
    try std.testing.expectEqualStrings("- [x] a\n", items[4].tool_result.?.content);
    try std.testing.expectEqualStrings("- [ ] b\n- [ ] c\n", items[5].tool_result.?.content);
    const n = h.tool_state.todos.items.items.len;
    try std.testing.expect(n == 1 or n == 2);
}

test "tool calls on the final step are refused, not run" {
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"se\"}]}\n", 1, &test_tools);
    defer h.deinit();
    h.yes = true;
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(TurnResult.Status.done, r.status);
    try std.testing.expectEqual(@as(u32, 1), r.steps);
    const res = h.history.items[2].tool_result.?;
    try std.testing.expectEqual(chat.ToolStatus.denied, res.status);
    try std.testing.expect(std.mem.indexOf(u8, res.content, "final step") != null);
    try h.expectReplayable();
}

test "gateway config errors fail the turn with a readable message" {
    const cases = [_]struct { ref: []const u8, want: []const u8 }{
        .{ .ref = "nope", .want = "invalid model \"nope\"" },
        .{ .ref = "ollama/llama", .want = "unknown provider \"ollama\"" },
    };
    for (cases) |c| {
        const h = try LoopHarness.init("", 10, &test_tools);
        defer h.deinit();
        h.model_ref = c.ref;
        const r = try runTurn(h.turn(), "go");
        try std.testing.expectEqual(TurnResult.Status.failed, r.status);
        try std.testing.expect(std.mem.startsWith(u8, h.surface_state.failure(), c.want));
    }
    // An exhausted fake script.
    const h = try LoopHarness.init("", 10, &test_tools);
    defer h.deinit();
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(TurnResult.Status.failed, r.status);
    try std.testing.expectEqualStrings("the fake provider script has no steps left", h.surface_state.failure());
    try std.testing.expect(std.mem.indexOf(u8, try h.sessionLog(), "\"turn_end\":{\"status\":\"failed\"}") != null);
}

test "unknown tools and the per-step call cap give failed results" {
    var script: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer script.deinit();
    try script.writer.writeAll("{\"tool_calls\":[{\"name\":\"nope\"}");
    for (0..max_calls_per_step) |_| try script.writer.writeAll(",{\"name\":\"todo\",\"args\":{\"todos\":[]}}");
    try script.writer.writeAll("]}\n{\"text\":\"ok\"}\n");
    const h = try LoopHarness.init(script.written(), 10, &tools.meta_tools.list);
    defer h.deinit();
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(TurnResult.Status.done, r.status);
    const items = h.history.items;
    try std.testing.expectEqual(chat.ToolStatus.failed, items[2].tool_result.?.status);
    try std.testing.expect(std.mem.indexOf(u8, items[2].tool_result.?.content, "unknown tool") != null);
    try std.testing.expectEqual(chat.ToolStatus.ok, items[3].tool_result.?.status);
    const last = items[2 + max_calls_per_step].tool_result.?;
    try std.testing.expectEqual(chat.ToolStatus.failed, last.status);
    try std.testing.expectEqualStrings(too_many_calls_text, last.content);
    try h.expectReplayable();
}

test "a provider failure fails the turn and reaches the surface" {
    const h = try LoopHarness.init("{\"fail\":{\"status\":400}}\n", 10, &test_tools);
    defer h.deinit();
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(TurnResult.Status.failed, r.status);
    try std.testing.expectEqualStrings("HTTP 400", h.surface_state.failure());
    try std.testing.expectEqual(@as(usize, 1), h.history.items.len);
    try h.expectReplayable();
}

test "an empty completed response is not persisted and the next turn encodes cleanly" {
    // A stream with only a stop reason completes with no text and no tool calls.
    const h = try LoopHarness.init("{\"finish\":\"stop\"}\n{\"text\":\"two\"}\n", 10, &test_tools);
    defer h.deinit();
    const r1 = try runTurn(h.turn(), "one");
    try std.testing.expectEqual(TurnResult.Status.done, r1.status);
    const r2 = try runTurn(h.turn(), "again");
    try std.testing.expectEqual(TurnResult.Status.done, r2.status);
    for (h.history.items) |m| try std.testing.expect(chat.sendable(m));
    try std.testing.expectEqual(@as(usize, 3), h.history.items.len); // one, again, two
    try h.expectReplayable();
    const body = try gateway.protocols.anthropic.buildRequest(h.gpa, .{ .model = "claude-sonnet-5-5", .system = "", .messages = h.history.items, .tools = &.{} });
    defer h.gpa.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"content\":[]") == null);
}

test "a log holding an empty assistant message replays and encodes for every protocol" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    // Written by builds before the fix: the assistant message has no content.
    const log =
        "{\"turn_start\":{\"model\":\"anthropic/claude-sonnet-5-5\"}}\n" ++
        "{\"message\":{\"role\":\"user\",\"text\":\"hi\"}}\n" ++
        "{\"message\":{\"role\":\"assistant\",\"text\":\"\",\"reasoning\":\"\",\"tool_calls\":[],\"tool_result\":null}}\n" ++
        "{\"turn_end\":{\"status\":\"done\"}}\n";
    const hist = try session.replay.load(arena.allocator(), log);
    var msgs: std.ArrayList(chat.Message) = .empty;
    try msgs.appendSlice(arena.allocator(), hist.messages);
    try msgs.append(arena.allocator(), .{ .role = .user, .text = "continue" });
    const req: gateway.Request = .{ .model = "m", .system = "", .messages = msgs.items, .tools = &.{} };
    const P = gateway.protocols;
    const bodies = [_][]u8{ try P.anthropic.buildRequest(gpa, req), try P.openai_chat.buildRequest(gpa, req), try P.gemini.buildRequest(gpa, req) };
    defer for (bodies) |b| gpa.free(b);
    for (bodies, [_][]const u8{ "messages", "messages", "contents" }) |b, key| {
        const v = try std.json.parseFromSlice(std.json.Value, gpa, b, .{});
        defer v.deinit();
        const items = v.value.object.get(key).?.array.items;
        try std.testing.expectEqual(@as(usize, 2), items.len); // hi, continue
        for (items) |it| try std.testing.expect(!std.mem.eql(u8, it.object.get("role").?.string, "assistant") and !std.mem.eql(u8, it.object.get("role").?.string, "model"));
    }
}

test "gateway errors are config only when the user can fix them in config" {
    const Kind = gateway.event.ErrorKind;
    for ([_]anyerror{ error.UnknownProvider, error.MissingProject, error.InvalidBaseUrl, error.InvalidModelId }) |e|
        try std.testing.expectEqual(@as(?Kind, .config), runErrorKind(e, "openai/gpt-5.5"));
    try std.testing.expectEqual(@as(?Kind, .internal), runErrorKind(error.ConcurrencyUnavailable, "openai/gpt-5.5"));
    try std.testing.expectEqual(@as(?Kind, .config), runErrorKind(error.FileNotFound, "fake/m"));
    try std.testing.expectEqual(@as(?Kind, null), runErrorKind(error.Canceled, "openai/gpt-5.5"));
    try std.testing.expectEqual(@as(?Kind, null), runErrorKind(error.OutOfMemory, "openai/gpt-5.5"));
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("cx could not run the request to the model (ConcurrencyUnavailable)", runErrorMessage(&buf, error.ConcurrencyUnavailable, "openai/gpt-5.5"));
}

test "cancelling the task that runs the turn ends it as cancelled, not failed" {
    const h = try LoopHarness.init("{\"text\":\"late\",\"sleep_ms\":10000}\n", 10, &test_tools);
    defer h.deinit();
    const Task = struct {
        fn run(t: *Turn) anyerror!TurnResult {
            return runTurn(t, "go");
        }
    };
    var fut = try h.io.concurrent(Task.run, .{h.turn()});
    errdefer _ = fut.cancel(h.io) catch {};
    // The fake provider creates its log first, so from here on the task is in `gw.run`.
    var waited: u32 = 0;
    while (true) : (waited += 1) {
        if (h.tmp.dir.access(h.io, "fake.log", .{})) |_| break else |_| {}
        if (waited == 500) return error.TurnNeverStarted;
        try h.io.sleep(.fromMilliseconds(10), .awake);
    }
    const r = try fut.cancel(h.io);
    try std.testing.expectEqual(TurnResult.Status.cancelled, r.status);
    try std.testing.expectEqualStrings("", h.surface_state.failure());
    try std.testing.expectEqual(@as(usize, 1), h.history.items.len);
    try std.testing.expect(std.mem.indexOf(u8, try h.sessionLog(), "\"turn_end\":{\"status\":\"cancelled\"}") != null);
    try h.expectReplayable();
}

test "calls of a cut-off reply are not run, and the model gets to try again" {
    for ([_]struct { finish: []const u8, want: []const u8 }{
        .{ .finish = "length", .want = "output token limit" },
        .{ .finish = "content_filter", .want = "content filter" },
    }) |c| {
        var buf: [512]u8 = undefined;
        // The second call's arguments were cut off.
        const script = try std.fmt.bufPrint(&buf, "{{\"text\":\"so\",\"tool_calls\":[{{\"name\":\"se\",\"args\":{{\"a\":1}}}},{{\"name\":\"sr\",\"args\":\"{{cut\"}}],\"finish\":\"{s}\"}}\n{{\"text\":\"ok\"}}\n", .{c.finish});
        const h = try LoopHarness.init(script, 10, &test_tools);
        defer h.deinit();
        const r = try runTurn(h.turn(), "go");
        try std.testing.expectEqual(TurnResult.Status.done, r.status);
        try std.testing.expectEqual(@as(u32, 2), r.steps);
        try std.testing.expectEqual(@as(u32, 0), h.surface_state.asks);
        try std.testing.expectEqual(@as(u32, 2), h.surface_state.tool_results);
        const items = h.history.items;
        try std.testing.expectEqual(@as(usize, 5), items.len); // user, assistant, 2 results, assistant
        for (items[1].tool_calls, items[2..4]) |call, m| {
            try std.testing.expectEqualStrings(call.id, m.tool_result.?.call_id);
            try std.testing.expectEqual(chat.ToolStatus.failed, m.tool_result.?.status);
            try std.testing.expect(std.mem.startsWith(u8, m.tool_result.?.content, "not run: "));
            try std.testing.expect(std.mem.indexOf(u8, m.tool_result.?.content, c.want) != null);
        }
        // Some servers refuse a history whose arguments are not JSON.
        try std.testing.expectEqualStrings("{\"a\":1}", items[1].tool_calls[0].args_json);
        try std.testing.expectEqualStrings("{}", items[1].tool_calls[1].args_json);
        try h.expectReplayable();
    }
}

test "calls of a reply with an unknown finish reason run" {
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"sr\"}],\"finish\":\"other\"}\n{\"text\":\"ok\"}\n", 10, &test_tools);
    defer h.deinit();
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(TurnResult.Status.done, r.status);
    try std.testing.expectEqual(chat.ToolStatus.ok, h.history.items[2].tool_result.?.status);
}

test "three cut-off replies with calls in a row fail the turn" {
    const cut = "{\"tool_calls\":[{\"name\":\"sr\"}],\"finish\":\"length\"}\n";
    const good = "{\"tool_calls\":[{\"name\":\"sr\"}]}\n";
    {
        const h = try LoopHarness.init(cut ++ cut ++ cut ++ "{\"text\":\"never\"}\n", 10, &test_tools);
        defer h.deinit();
        const r = try runTurn(h.turn(), "go");
        try std.testing.expectEqual(TurnResult.Status.failed, r.status);
        try std.testing.expectEqual(@as(u32, 3), r.steps);
        try std.testing.expect(std.mem.indexOf(u8, h.surface_state.failure(), "3 replies in a row") != null);
        try std.testing.expect(std.mem.indexOf(u8, h.surface_state.failure(), "output token limit") != null);
        try std.testing.expectEqual(@as(usize, 1 + 3 * 2), h.history.items.len);
        try h.expectReplayable();
    }
    {
        const h = try LoopHarness.init(cut ++ cut ++ good ++ cut ++ cut ++ "{\"text\":\"ok\"}\n", 10, &test_tools);
        defer h.deinit();
        const r = try runTurn(h.turn(), "go");
        try std.testing.expectEqual(TurnResult.Status.done, r.status);
        try std.testing.expectEqual(@as(u32, 6), r.steps);
    }
}

test "a cut-off reply without calls: text is kept, none fails the turn" {
    for ([_]struct { script: []const u8, want: []const u8 }{
        .{ .script = "{\"reasoning\":\"hm\",\"finish\":\"length\"}\n", .want = "output token limit" },
        .{ .script = "{\"text\":\" \\n\",\"finish\":\"length\"}\n", .want = "output token limit" },
        .{ .script = "{\"finish\":\"content_filter\"}\n", .want = "content filter" },
        .{ .script = "{\"finish\":\"other\"}\n", .want = "no answer" },
    }) |c| {
        const h = try LoopHarness.init(c.script, 10, &test_tools);
        defer h.deinit();
        const r = try runTurn(h.turn(), "go");
        try std.testing.expectEqual(TurnResult.Status.failed, r.status);
        try std.testing.expect(std.mem.indexOf(u8, h.surface_state.failure(), c.want) != null);
        try std.testing.expect(std.mem.indexOf(u8, try h.sessionLog(), "\"turn_end\":{\"status\":\"failed\"}") != null);
        try h.expectReplayable();
    }
    for ([_][]const u8{ "length", "content_filter", "other" }) |finish| {
        var buf: [64]u8 = undefined;
        const h = try LoopHarness.init(try std.fmt.bufPrint(&buf, "{{\"text\":\"half an\",\"finish\":\"{s}\"}}\n", .{finish}), 10, &test_tools);
        defer h.deinit();
        const r = try runTurn(h.turn(), "go");
        try std.testing.expectEqual(TurnResult.Status.done, r.status);
        try std.testing.expectEqualStrings("", h.surface_state.failure());
        try std.testing.expectEqualStrings("half an", h.history.items[1].text);
    }
}

test "a cut-off final step still ends the turn with its summary" {
    for ([_][]const u8{
        "{\"text\":\"did half\",\"finish\":\"length\"}\n",
        "{\"text\":\"did half\",\"tool_calls\":[{\"name\":\"se\"}],\"finish\":\"length\"}\n",
    }) |last| {
        var buf: [256]u8 = undefined;
        const script = try std.fmt.bufPrint(&buf, "{{\"tool_calls\":[{{\"name\":\"sr\"}}]}}\n{s}", .{last});
        const h = try LoopHarness.init(script, 2, &test_tools);
        defer h.deinit();
        const r = try runTurn(h.turn(), "go");
        try std.testing.expectEqual(TurnResult.Status.done, r.status);
        try std.testing.expectEqual(@as(u32, 2), r.steps);
        try std.testing.expectEqual(@as(u32, 0), h.surface_state.asks);
        try std.testing.expectEqualStrings("did half", h.history.items[3].text);
        try h.expectReplayable();
    }
}

/// Cancels the task running a turn at a chosen moment and checks what R13 promises.
const TaskCancel = struct {
    /// Set by the tool, the surface or the script when the moment has come.
    var reached: std.Io.Event = .unset;

    fn run(t: *Turn) anyerror!TurnResult {
        return runTurn(t, "go");
    }
    fn block(ctx: *tools.Context, _: std.json.Value) anyerror!tools.Output {
        reached.set(ctx.io);
        try ctx.io.sleep(.fromSeconds(20), .awake);
        return .{ .text = "late" };
    }
    /// Ends by itself just after the cancel, without a wait that could notice it.
    fn spin(ctx: *tools.Context, _: std.json.Value) anyerror!tools.Output {
        reached.set(ctx.io);
        const was = ctx.io.swapCancelProtection(.blocked);
        defer _ = ctx.io.swapCancelProtection(was);
        ctx.io.sleep(.fromMilliseconds(150), .awake) catch {};
        return .{ .text = "ok" };
    }
    fn fetchBlock(_: *shared.net.Client, _: std.mem.Allocator, _: []const u8, _: shared.net.WebOptions) anyerror!shared.net.WebResponse {
        reached.set(std.testing.io);
        try std.testing.io.sleep(.fromSeconds(20), .awake);
        return error.Late;
    }
    /// Waits like the UI does: a cancel of the task sets the flag and denies.
    fn askBlock(ctx: *anyopaque, _: surface.Ask) surface.Decision {
        const h: *LoopHarness = @ptrCast(@alignCast(ctx));
        reached.set(h.io);
        h.io.sleep(.fromSeconds(20), .awake) catch h.cancel.store(true, .release);
        return .deny;
    }
    /// The last event of a reply, on the turn's own task with the fake provider.
    fn finishSeen(_: *anyopaque, ev: gateway.Event) anyerror!void {
        if (ev != .finish) return;
        const io = std.testing.io;
        reached.set(io);
        const was = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(was);
        io.sleep(.fromMilliseconds(150), .awake) catch {};
    }

    /// The cancel is pending before the tool starts.
    fn startSeen(_: *anyopaque, _: chat.ToolCall) anyerror!void {
        const io = std.testing.io;
        reached.set(io);
        io.sleep(.fromMilliseconds(150), .awake) catch {}; // the loop blocks cancels here
    }
    /// Holds the read tracker, so that a patch stays in its first operation until the cancel is pending.
    fn holdFirstWrite(h: *LoopHarness) void {
        while (true) {
            if (h.tmp.dir.access(h.io, "repo/p0.txt", .{})) |_| break else |_| {}
            h.io.sleep(.fromMilliseconds(1), .awake) catch break;
        }
        reached.set(h.io);
        h.io.sleep(.fromMilliseconds(150), .awake) catch {};
        h.tool_state.reads.mutex.unlock(h.io);
    }
    /// Holds the rules and the mode until the judge of a call waits for them and the cancel is pending.
    fn holdJudge(h: *LoopHarness) void {
        hold(h, &h.permissions.mutex);
    }
    var first: *LoopHarness = undefined;
    /// `holdJudge` for the call after the first.
    fn holdSecond(_: *anyopaque, _: chat.ToolCall) anyerror!void {
        first.permissions.mutex.lockUncancelable(first.io);
    }
    /// The same for what stores an approval.
    fn holdStore(h: *LoopHarness) void {
        hold(h, &h.permissions.changing);
    }
    fn hold(h: *LoopHarness, mutex: *std.Io.Mutex) void {
        while (mutex.state.load(.acquire) != .contended) h.io.sleep(.fromMilliseconds(1), .awake) catch break;
        reached.set(h.io);
        h.io.sleep(.fromMilliseconds(150), .awake) catch {};
        mutex.unlock(h.io);
    }
    fn askProject(_: *anyopaque, q: surface.Ask) surface.Decision {
        return if (q.project != null) .allow_project else .deny;
    }
    /// Holds the read tracker until the preview of an edit waits for it and the cancel is pending.
    fn holdPreview(h: *LoopHarness) void {
        const reads = &h.tool_state.reads;
        while (reads.mutex.state.load(.acquire) != .contended) h.io.sleep(.fromMilliseconds(1), .awake) catch break;
        reached.set(h.io);
        h.io.sleep(.fromMilliseconds(150), .awake) catch {};
        reads.mutex.unlock(h.io);
    }

    const list = [_]tools.Tool{
        .{ .name = "block_read", .description = "", .schema_json = "{}", .effect = .read, .run = block },
        .{ .name = "block_exec", .description = "", .schema_json = "{}", .effect = .exec, .run = block },
        .{ .name = "spin_exec", .description = "", .schema_json = "{}", .effect = .exec, .run = spin },
        .{ .name = "spin_read", .description = "", .schema_json = "{}", .effect = .read, .run = spin },
        tools.web_tools.web_fetch,
        tools.shell_tool.tool,
    } ++ tools.file_tools.list;

    const Case = struct {
        script: []const u8,
        calls: usize = 0,
        cancelled: usize = 0,
        hook: enum { none, permission, finish, fetch, start, patch, preview, judge, second, store } = .none,
        /// Part of the one result.
        text: []const u8 = "",
        /// A file in the project that must not be there afterwards.
        absent: []const u8 = "never",
    };

    fn check(c: Case) !void {
        const h = try LoopHarness.init(c.script, 10, &list);
        defer h.deinit();
        reached = .unset;
        h.yes = switch (c.hook) {
            .permission, .preview, .judge, .store => false,
            else => true,
        };
        _ = h.turn();
        switch (c.hook) {
            .none => {},
            .permission => h.t.surface = .{ .ctx = h, .onEventFn = quietEvent, .onToolStartFn = RecordingSurface.onToolStart, .onToolResultFn = quietResult, .askPermissionFn = askBlock, .asker = null },
            .finish => h.t.surface.onEventFn = finishSeen,
            .fetch => h.tool_state.fetches.fetchFn = fetchBlock,
            .start => h.t.surface.onToolStartFn = startSeen,
            .patch => h.tool_state.reads.mutex.lockUncancelable(h.io),
            .preview => {
                try h.tmp.dir.writeFile(h.io, .{ .sub_path = "repo/f.txt", .data = "a" });
                const abs = try std.fs.path.join(h.history_arena.allocator(), &.{ h.root, "f.txt" });
                try h.tool_state.reads.record(h.io, abs, "a");
                h.tool_state.reads.mutex.lockUncancelable(h.io);
            },
            .judge => h.permissions.mutex.lockUncancelable(h.io),
            .second => {
                first = h;
                h.t.surface.onToolStartFn = holdSecond;
            },
            .store => {
                h.t.surface.askPermissionFn = askProject;
                h.permissions.changing.lockUncancelable(h.io);
            },
        }
        var holder = switch (c.hook) {
            .patch => try h.io.concurrent(holdFirstWrite, .{h}),
            .preview => try h.io.concurrent(holdPreview, .{h}),
            .judge, .second => try h.io.concurrent(holdJudge, .{h}),
            .store => try h.io.concurrent(holdStore, .{h}),
            else => null,
        };
        defer if (holder) |*f| f.cancel(h.io);
        var fut = try h.io.concurrent(run, .{&h.t});
        reached.waitTimeout(h.io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } }) catch |e| {
            _ = fut.cancel(h.io) catch {};
            return e;
        };
        const t0 = nowMs(h.io);
        const r = try fut.cancel(h.io);
        try std.testing.expect(nowMs(h.io) - t0 < 5_000);
        try std.testing.expectEqual(TurnResult.Status.cancelled, r.status);
        var results: usize = 0;
        var cancelled: usize = 0;
        for (h.history.items) |m| if (m.tool_result) |res| {
            results += 1;
            if (res.status == .cancelled) cancelled += 1;
            try std.testing.expect(res.status != .denied);
            try std.testing.expect(std.mem.indexOf(u8, res.content, c.text) != null);
        };
        const absent = try std.fs.path.join(h.history_arena.allocator(), &.{ "repo", c.absent });
        try std.testing.expectError(error.FileNotFound, h.tmp.dir.access(h.io, absent, .{}));
        try std.testing.expectEqual(c.calls, results);
        try std.testing.expectEqual(c.cancelled, cancelled);
        try std.testing.expectEqual(@as(u32, 0), h.surface_state.asks);
        try std.testing.expectError(error.FileNotFound, h.tmp.dir.access(h.io, "home/permissions.json", .{}));
        try std.testing.expect(std.mem.endsWith(u8, try h.sessionLog(), "{\"turn_end\":{\"status\":\"cancelled\"}}\n"));
        try h.expectReplayable();
    }
    fn quietEvent(_: *anyopaque, _: gateway.Event) anyerror!void {}
    fn quietResult(_: *anyopaque, _: chat.ToolResult) anyerror!void {}
};

fn callsScript(names: []const []const u8) []const u8 {
    {
        var s: []const u8 = "{\"tool_calls\":[";
        for (names, 0..) |n, i| s = s ++ (if (i == 0) "" else ",") ++ "{\"name\":\"" ++ n ++ "\"}";
        return s ++ "]}\n{\"text\":\"must not be asked for\"}\n";
    }
}

test "R13: a task cancelled during a concurrent batch" {
    try TaskCancel.check(.{ .script = comptime callsScript(&.{ "block_read", "block_read", "block_exec" }), .calls = 3, .cancelled = 3 });
}
test "R13: a task cancelled during a tool that runs alone" {
    try TaskCancel.check(.{ .script = comptime callsScript(&.{ "block_exec", "block_exec" }), .calls = 2, .cancelled = 2 });
}
test "R13: a task cancelled during web_fetch" {
    try TaskCancel.check(.{ .script = "{\"tool_calls\":[{\"name\":\"web_fetch\",\"args\":{\"url\":\"http://x.invalid/\"}}]}\n{\"text\":\"no\"}\n", .calls = 1, .cancelled = 1, .hook = .fetch });
}
test "R13: a task cancelled at a permission prompt" {
    try TaskCancel.check(.{ .script = comptime callsScript(&.{ "block_exec", "block_read" }), .calls = 2, .cancelled = 2, .hook = .permission });
}
test "R13: a task cancelled while the preview of a change is worked out" {
    try TaskCancel.check(.{ .script = "{\"tool_calls\":[{\"name\":\"edit\",\"args\":{\"path\":\"f.txt\",\"old_string\":\"a\",\"new_string\":\"b\"}}]}\n{\"text\":\"no\"}\n", .calls = 1, .cancelled = 1, .hook = .preview });
}
test "a task cancelled while a call is judged: the call does not run" {
    try TaskCancel.check(.{ .script = "{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"touch new.txt\"}}]}\n{\"text\":\"no\"}\n", .calls = 1, .cancelled = 1, .hook = .judge, .absent = "new.txt" });
    // One before it still runs, and only a cancel of its task ends it.
    for ([_][]const u8{ comptime callsScript(&.{ "block_read", "spin_read" }), "{\"tool_calls\":[{\"name\":\"block_read\"},{\"name\":\"read\",\"args\":{\"path\":\"a\"}}]}\n{\"text\":\"no\"}\n" }) |script|
        try TaskCancel.check(.{ .script = script, .calls = 2, .cancelled = 2, .hook = .second });
    // Nothing that is found out about this one waits for anything.
    try TaskCancel.check(.{ .script = comptime callsScript(&.{"spin_read"}), .calls = 1, .cancelled = 1, .hook = .judge });
}
test "R18: a task cancelled while an approval is stored: nothing is stored, and the call does not run" {
    try TaskCancel.check(.{ .script = "{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"touch new.txt\"}}]}\n{\"text\":\"no\"}\n", .calls = 1, .cancelled = 1, .hook = .store, .absent = "new.txt" });
}
test "R13: a task cancelled where no wait notices it, between steps" {
    try TaskCancel.check(.{ .script = comptime callsScript(&.{"spin_exec"}), .calls = 1, .cancelled = 0 });
    try TaskCancel.check(.{ .script = comptime callsScript(&.{"spin_read"}), .calls = 1, .cancelled = 0 });
}
test "R13: a task cancelled just before a file tool starts" {
    try TaskCancel.check(.{ .script = "{\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"new.txt\",\"content\":\"x\"}}]}\n{\"text\":\"no\"}\n", .calls = 1, .cancelled = 1, .hook = .start, .absent = "new.txt" });
    try TaskCancel.check(.{ .script = "{\"tool_calls\":[{\"name\":\"apply_patch\",\"args\":{\"patch\":\"*** Begin Patch\\n*** Add File: new.txt\\n+x\\n*** End Patch\"}}]}\n{\"text\":\"no\"}\n", .calls = 1, .cancelled = 1, .hook = .start, .absent = "new.txt" });
}
test "R13: a task cancelled in the middle of a patch says what was applied" {
    try TaskCancel.check(.{ .script = "{\"tool_calls\":[{\"name\":\"apply_patch\",\"args\":{\"patch\":\"*** Begin Patch\\n*** Add File: p0.txt\\n+x\\n*** Add File: p1.txt\\n+x\\n*** End Patch\"}}]}\n{\"text\":\"no\"}\n", .calls = 1, .cancelled = 1, .hook = .patch, .text = "applied:\nA p0.txt\nnot applied:\nA p1.txt", .absent = "p1.txt" });
}
test "R13: a task cancelled after the last step" {
    try TaskCancel.check(.{ .script = "{\"text\":\"all\"}\n", .hook = .finish });
}

test "R20: a call reports its end while a slower one of the same step still runs" {
    const Seen = struct {
        var order: [4][]const u8 = undefined;
        var n: std.atomic.Value(u32) = .init(0);
        fn finish(_: *anyopaque, call: chat.ToolCall, r: chat.ToolResult, _: u64, _: tools.Shown) void {
            std.debug.assert(std.mem.eql(u8, call.id, r.call_id));
            order[n.fetchAdd(1, .acq_rel)] = switch (r.status) {
                .ok => if (std.mem.eql(u8, r.name, "slow")) "slow" else "fast",
                .failed => "unknown",
                else => "other",
            };
        }
        fn slow(ctx: *tools.Context, _: std.json.Value) anyerror!tools.Output {
            for (0..1000) |_| {
                if (n.load(.acquire) >= 2) return .{ .text = "s" };
                try ctx.io.sleep(.fromMilliseconds(10), .awake);
            }
            return error.FastNeverReported;
        }
        fn fast(_: *tools.Context, _: std.json.Value) anyerror!tools.Output {
            return .{ .text = "f" };
        }
        const list = [_]tools.Tool{
            .{ .name = "slow", .description = "", .schema_json = "{}", .effect = .read, .run = slow },
            .{ .name = "fast", .description = "", .schema_json = "{}", .effect = .read, .run = fast },
        };
    };
    const h = try LoopHarness.init(comptime callsScript(&.{ "slow", "fast", "nope" }), 10, &Seen.list);
    defer h.deinit();
    Seen.n.store(0, .release);
    _ = h.turn();
    h.t.surface.onToolFinishFn = Seen.finish;
    _ = try runTurn(&h.t, "go");
    try std.testing.expectEqual(@as(u32, 3), Seen.n.load(.acquire));
    try std.testing.expectEqualStrings("slow", Seen.order[2]);
}

test "R20: calls of a reply that was cut off report their end" {
    const Seen = struct {
        var n: usize = 0;
        fn finish(_: *anyopaque, _: chat.ToolCall, r: chat.ToolResult, _: u64, _: tools.Shown) void {
            if (r.status == .failed) n += 1;
        }
    };
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"a\"},{\"name\":\"b\"}],\"finish\":\"length\"}\n{\"text\":\"ok\"}\n", 10, &test_tools);
    defer h.deinit();
    Seen.n = 0;
    _ = h.turn();
    h.t.surface.onToolFinishFn = Seen.finish;
    _ = try runTurn(&h.t, "go");
    try std.testing.expectEqual(@as(usize, 2), Seen.n);
}

test "a failed step that reported no usage logs none" {
    const h = try LoopHarness.init("{\"fail\":{\"status\":400}}\n", 10, &test_tools);
    defer h.deinit();
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(TurnResult.Status.failed, r.status);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, try h.sessionLog(), "\"usage\""));
}

test "R22: usage is reported per step, with the context of its last attempt" {
    const h = try LoopHarness.init("", 10, &test_tools);
    defer h.deinit();
    const Seen = struct {
        var step_context: u64 = 0;
        fn usage(_: *anyopaque, _: chat.Usage, tokens: u64) void {
            step_context = tokens;
        }
    };
    _ = h.turn();
    h.t.surface.onUsageFn = Seen.usage;
    var acc = gateway.Accumulator.init(h.gpa);
    defer acc.deinit();
    var tee: Tee = .{ .acc = &acc, .surface = h.t.surface };
    try tee.sink().emit(.{ .usage = .{ .input_tokens = 100, .output_tokens = 1 } });
    try tee.sink().emit(.{ .retry = .{ .attempt = 1, .delay_ms = 0, .reason = "x" } });
    try tee.sink().emit(.{ .usage = .{ .input_tokens = 100, .output_tokens = 7 } });
    var r: TurnResult = .{ .status = .failed, .steps = 1, .usage = .{} };
    try logUsage(&h.t, &r, &tee, false);
    try std.testing.expectEqual(@as(u64, 0), Seen.step_context);
    r.usage = .{};
    try logUsage(&h.t, &r, &tee, true);
    try std.testing.expectEqual(@as(u64, 107), Seen.step_context);
    try std.testing.expectEqual(@as(u64, 200), r.usage.input_tokens);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, try h.sessionLog(), "\"usage\""));
}

test "R14: an edit of a file read in the same step is asked with its diff" {
    const script = "{\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"a.txt\"}},{\"name\":\"edit\",\"args\":{\"path\":\"a.txt\",\"old_string\":\"1\",\"new_string\":\"2\"}}]}\n{\"text\":\"ok\"}\n";
    for (0..20) |_| {
        const h = try LoopHarness.init(script, 10, &tools.file_tools.list);
        defer h.deinit();
        try h.tmp.dir.writeFile(h.io, .{ .sub_path = "repo/a.txt", .data = "1\n" });
        _ = try runTurn(h.turn(), "go");
        try std.testing.expectEqual(@as(u32, 1), h.surface_state.previews);
        try std.testing.expectEqual(chat.ToolStatus.ok, h.history.items[3].tool_result.?.status);
    }
}

test "a surface that wants no previews gets none" {
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"new.txt\",\"content\":\"x\"}}]}\n{\"text\":\"ok\"}\n", 10, &tools.file_tools.list);
    defer h.deinit();
    const t = h.turn();
    t.surface.wants_previews = false;
    _ = try runTurn(t, "go");
    try std.testing.expectEqual(@as(u32, 1), h.surface_state.asks);
    try std.testing.expectEqual(@as(u32, 0), h.surface_state.previews);
}

test "R21: the files that a command reads are looked up only when a rule is about reading" {
    const h = try LoopHarness.init("", 10, &test_tools);
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(h.gpa);
    defer arena.deinit();
    const rule = [_]permissions.Rule{.{ .tool = .read, .pattern = "other", .action = .deny }};
    for ([_][]const permissions.Rule{ &.{}, &rule }) |rules| {
        h.permissions.user_rules = rules;
        var ctx = context(h.turn(), arena.allocator());
        const j = try gate.judge(&h.permissions, &ctx, tools.shell_tool.tool, .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"cat a\"}" }, .{});
        try std.testing.expectEqual(rules.len, j.facts.targets[0].subject.command.reads.len);
    }
}

test "R5: a mode that changes while the facts are collected counts" {
    const h = try LoopHarness.init("", 10, &test_tools);
    defer h.deinit();
    // Changes the mode at its second use: `collect` is the first to need more than the policy.
    const Alloc = struct {
        arena: std.heap.ArenaAllocator,
        state: *permissions.State,
        n: usize = 0,

        fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.n += 1;
            if (self.n == 2) self.state.setMode(.accept_edits);
            return self.arena.allocator().rawAlloc(len, a, ra);
        }
    };
    var own: Alloc = .{ .arena = .init(h.gpa), .state = &h.permissions };
    defer own.arena.deinit();
    var ctx = context(h.turn(), .{ .ptr = &own, .vtable = &.{ .alloc = Alloc.alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = std.mem.Allocator.noFree } });
    const j = try gate.judge(&h.permissions, &ctx, tools.file_tools.write, .{ .id = "1", .name = "write", .args_json = "{\"path\":\"a\",\"content\":\"\"}" }, .{});
    try std.testing.expectEqual(permissions.Decision.allow, j.verdict.decision);
    try std.testing.expectEqual(permissions.Mode.accept_edits, j.policy.mode);
}

test "an allocation that fails once never makes a call run that asks or is denied" {
    const h = try LoopHarness.init("", 10, &test_tools);
    defer h.deinit();
    for ([_][]const u8{ "repo/.env", "repo/a" }) |p| try h.tmp.dir.writeFile(h.io, .{ .sub_path = p, .data = "x" });
    const deny = [_]permissions.Rule{ .{ .tool = .shell, .pattern = "touch *", .action = .deny }, .{ .tool = .read, .pattern = "a", .action = .deny }, .{ .tool = .web, .pattern = "a.com", .action = .deny } };
    const C = struct { []const u8, []const u8, permissions.Decision };
    for ([_]C{
        .{ "shell", "{\"command\":\"rm -rf x\"}", .ask },
        .{ "shell", "{\"command\":\"echo \\\"$(git status)\\\" && make -C d\"}", .ask },
        .{ "shell", "{\"command\":\"git status\"}", .ask },
        .{ "shell", "{\"command\":\"make\",\"background\":true}", .ask },
        .{ "read", "{\"path\":\".env\"}", .ask },
        .{ "read", "{\"path\":\"../home/../b\"}", .ask },
        .{ "grep", "{\"path\":\"/etc\",\"pattern\":\"x\"}", .ask },
        .{ "glob", "{\"path\":\"/etc\",\"pattern\":\"x\"}", .ask },
        .{ "write", "{\"path\":\"../out\",\"content\":\"x\"}", .ask },
        .{ "edit", "{\"path\":\"a\",\"old_string\":\"x\",\"new_string\":\"y\"}", .ask },
        .{ "web_fetch", "{\"url\":\"https://a.com/x\"}", .ask },
        .{ "apply_patch", "{\"patch\":\"*** Begin Patch\\n*** Update File: a\\n*** Move to: ../b\\n@@\\n-x\\n+y\\n*** End Patch\"}", .ask },
        .{ "shell", "{\"command\":\"A=1 touch x; ls\"}", .deny },
        .{ "shell", "{\"command\":\"cat a\"}", .deny },
        .{ "read", "{\"path\":\"a\"}", .deny },
        .{ "grep", "{\"path\":\"a\",\"pattern\":\"x\"}", .deny },
        .{ "web_fetch", "{\"url\":\"https://a.com/x\"}", .deny },
    }) |c| {
        h.permissions.user_rules = if (c[2] == .deny) &deny else &.{};
        h.permissions.setMode(if (c[2] == .deny) .full_access else .ask);
        const tool = for (tools.builtin(&h.cfg)) |x| {
            if (std.mem.eql(u8, x.name, c[0])) break x;
        } else unreachable;
        var n: usize = 0;
        while (true) : (n += 1) {
            errdefer std.debug.print("{s} {s}: allocation {d}\n", .{ c[0], c[1], n });
            var arena = std.heap.ArenaAllocator.init(h.gpa);
            defer arena.deinit();
            var mem: TestMemory = .{ .child = arena.allocator(), .left = n };
            var ctx = context(h.turn(), mem.allocator());
            const j = gate.judge(&h.permissions, &ctx, tool, .{ .id = "1", .name = c[0], .args_json = c[1] }, .{}) catch |e| {
                try std.testing.expectEqual(error.OutOfMemory, e);
                continue;
            };
            try std.testing.expectEqual(c[2], j.verdict.decision);
            if (!mem.failed) break;
        }
        try std.testing.expect(n > 5);
    }
}

test "an allocation that fails once during a turn makes no command run that the user denies" {
    // An arena asks for more memory only when it is full. What another argument takes decides how
    // much room is left for the second copy of the command, which is what `decodeArgs` makes.
    for ([_]usize{ 0, 1000, 2000, 3000, 3500, 4000, 4500, 5000, 8000 }) |pad| {
        const xs: [8000]u8 = @splat('x');
        const script = try std.fmt.allocPrint(std.testing.allocator, "{{\"tool_calls\":[{{\"name\":\"shell\",\"args\":{{\"command\":\"touch ran #{s}\",\"unused\":\"{s}\"}}}}]}}\n{{\"text\":\"ok\"}}\n", .{ xs[0..4000], xs[0..pad] });
        defer std.testing.allocator.free(script);
        var n: usize = 0;
        while (true) : (n += 1) {
            errdefer std.debug.print("{d} bytes unused, allocation {d}\n", .{ pad, n });
            const h = try LoopHarness.init(script, 10, tools.builtin(&.{}));
            defer h.deinit();
            h.surface_state.decision = .deny;
            var mem: TestMemory = .{ .child = h.gpa, .left = n };
            const t = h.turn();
            t.gpa = mem.allocator();
            const ended = runTurn(t, "go");
            try std.testing.expectError(error.FileNotFound, h.tmp.dir.access(h.io, "repo/ran", .{}));
            if (!mem.failed) {
                try std.testing.expectEqual(TurnResult.Status.done, (try ended).status);
                try std.testing.expectEqual(@as(u32, 1), h.surface_state.asks);
                break;
            }
        }
    }
}

test "what was found out about a call is freed when it has its result" {
    const line = "{\"command\":\"" ++ shared.text.repeat("x y;", 1000) ++ "\"}";
    const S = struct {
        fn run(_: *tools.Context, _: std.json.Value) anyerror!tools.Output {
            return .{ .text = "ran" };
        }
        fn fail(_: *tools.Context, _: std.json.Value) anyerror!tools.Output {
            return error.Broken;
        }
    };
    const rules = [_]permissions.Rule{.{ .tool = .shell, .pattern = "x *", .action = .deny }};
    const C = struct { surface.Decision, []const permissions.Rule, *const fn (*tools.Context, std.json.Value) anyerror!tools.Output, []const u8 };
    for ([_]C{
        .{ .deny, &.{}, S.run, gate.denied_by_user_text },
        .{ .deny_noninteractive, &.{}, S.run, gate.denied_noninteractive_text },
        .{ .allow, &rules, S.run, "permission denied by a rule in this project's config (deny shell: x *): this call did not run" },
        .{ .allow, &.{}, S.run, "ran" },
        .{ .allow, &.{}, S.fail, "shell failed: Broken" },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[3]});
        const h = try LoopHarness.init("", 10, &.{.{ .name = "shell", .description = "", .schema_json = "{}", .effect = .exec, .run = c[2] }});
        defer h.deinit();
        h.surface_state.decision = c[0];
        h.permissions.project_rules = c[1];
        const t = h.turn();
        var peaks: [2]usize = undefined;
        for (&peaks, [_]usize{ 2, 12 }) |*peak, n| {
            var mem: TestMemory = .{ .child = h.gpa };
            t.gpa = mem.allocator();
            const calls: [12]chat.ToolCall = @splat(.{ .id = "1", .name = "shell", .args_json = line });
            var result: TurnResult = .{ .status = .done, .steps = 0, .usage = .{} };
            for (try runBatch(t, calls[0..n], &result)) |r| try std.testing.expectEqualStrings(c[3], r.content);
            try std.testing.expectEqual(@as(usize, 0), mem.held);
            peak.* = mem.peak;
        }
        errdefer std.debug.print("{d} bytes with 2 calls, {d} with 12\n", .{ peaks[0], peaks[1] });
        try std.testing.expect(peaks[0] > 300_000);
        try std.testing.expect(peaks[1] < peaks[0] + peaks[0] / 2);
    }
}
