//! Compaction in turns (M2b R1–R4, R13, R14, R18).
const std = @import("std");
const shared = @import("../shared/shared.zig");
const tools = @import("../tools/tools.zig");
const compactor = @import("../compactor/compactor.zig");
const loop = @import("loop.zig");
const compact = @import("compact.zig");
const session = @import("../session/session.zig");
const test_loop = @import("test_loop.zig");
const chat = shared.chat;
const LoopHarness = test_loop.LoopHarness;
const runTurn = loop.runTurn;

const usage = ",\"usage\":{\"input_tokens\":25000,\"output_tokens\":10}";

fn turns(h: *LoopHarness, texts: []const []const u8) !loop.TurnResult {
    var last: loop.TurnResult = undefined;
    for (texts) |text| last = try runTurn(h.turn(), text);
    return last;
}

fn count(h: *LoopHarness, what: []const u8) !usize {
    return std.mem.count(u8, try h.sessionLog(), what);
}

test "R1: a turn compacts first when the estimate reaches the limit" {
    const h = try LoopHarness.init(
        "{\"text\":\"A\"" ++ usage ++ "}\n" ++
            "{\"text\":\"B\"" ++ usage ++ "}\n" ++
            "{\"text\":\"S\",\"usage\":{\"input_tokens\":100,\"output_tokens\":20}}\n" ++
            "{\"text\":\"C\"}\n",
        10,
        &.{},
    );
    defer h.deinit();
    h.cfg.compaction.max_tokens = 20_000;
    _ = try turns(h, &.{ "one", "two" });
    // Due after "one", but nothing to summarise until there are 3 turns.
    try std.testing.expectEqual(@as(u32, 0), h.surface_state.compactings);
    try std.testing.expectEqual(@as(?u64, 25_010), h.gauge.reported);
    const r = try runTurn(h.turn(), "three");
    try std.testing.expectEqual(loop.TurnResult.Status.done, r.status);
    try std.testing.expectEqual(@as(u32, 1), r.compactions);
    try std.testing.expectEqual(@as(u64, 100), r.usage.input_tokens);
    try std.testing.expectEqual(@as(u32, 1), h.surface_state.compactings);
    try std.testing.expectEqual(@as(u32, 1), h.surface_state.compacted);
    try std.testing.expectEqual(@as(u32, 1), h.surface_state.compaction_charges);
    try std.testing.expectEqualStrings("S", h.history.items[0].compacted.?.summary);
    try std.testing.expectEqualStrings("C", h.history.items[h.history.items.len - 1].text);
    try std.testing.expectEqual(@as(usize, 1), try count(h, "{\"compaction\":"));
    try h.expectReplayable();
}

test "R1: with auto off nothing is compacted" {
    const h = try LoopHarness.init(
        "{\"text\":\"A\"" ++ usage ++ "}\n{\"text\":\"B\"" ++ usage ++ "}\n{\"text\":\"C\"}\n",
        10,
        &.{},
    );
    defer h.deinit();
    h.cfg.compaction.max_tokens = 20_000;
    h.cfg.compaction.auto = false;
    const r = try turns(h, &.{ "one", "two", "three" });
    try std.testing.expectEqual(loop.TurnResult.Status.done, r.status);
    try std.testing.expectEqual(@as(usize, 0), try count(h, "{\"compaction\":"));
    try std.testing.expectEqualStrings("C", h.history.items[h.history.items.len - 1].text);
}

const overflow = "{\"fail\":{\"status\":400,\"body\":\"prompt is too long\"}}\n";

test "R3: an overflow is compacted once and the step sent again, unseen" {
    const h = try LoopHarness.init("{\"text\":\"A\"}\n{\"text\":\"B\"}\n" ++ overflow ++ "{\"text\":\"S\"}\n{\"text\":\"C\"}\n", 10, &.{});
    defer h.deinit();
    h.cfg.compaction.auto = false;
    const r = try turns(h, &.{ "one", "two", "three" });
    try std.testing.expectEqual(loop.TurnResult.Status.done, r.status);
    try std.testing.expectEqual(@as(u32, 1), r.compactions);
    try std.testing.expectEqualStrings("", h.surface_state.failure());
    try std.testing.expectEqualStrings("C", h.history.items[h.history.items.len - 1].text);
    try h.expectReplayable();
}

test "R3: the text streamed before an overflow is cleared like a retry's" {
    const partial = "{\"text\":\"partial\",\"fail\":{\"status\":400,\"body\":\"prompt is too long\"}}\n";
    const h = try LoopHarness.init("{\"text\":\"A\"}\n{\"text\":\"B\"}\n" ++ partial ++ "{\"text\":\"S\"}\n{\"text\":\"C\"}\n", 10, &.{});
    defer h.deinit();
    h.cfg.compaction.auto = false;
    const r = try turns(h, &.{ "one", "two", "three" });
    try std.testing.expectEqual(loop.TurnResult.Status.done, r.status);
    try std.testing.expectEqual(@as(u32, 1), h.surface_state.retries);
    try std.testing.expect(h.surface_state.text_before_retry);
    try std.testing.expectEqualStrings("", h.surface_state.failure());
    try std.testing.expectEqualStrings("C", h.history.items[h.history.items.len - 1].text);
}

test "R3: a second overflow fails the turn with the fixed text" {
    const h = try LoopHarness.init("{\"text\":\"A\"}\n{\"text\":\"B\"}\n" ++ overflow ++ "{\"text\":\"S\"}\n" ++ overflow, 10, &.{});
    defer h.deinit();
    const r = try turns(h, &.{ "one", "two", "three" });
    try std.testing.expectEqual(loop.TurnResult.Status.failed, r.status);
    try std.testing.expectEqualStrings("the conversation is too long for fake/m even after compacting; use /compact with a focus, or start a new session", h.surface_state.failure());
}

test "R3: with nothing to compact the provider's failure is shown" {
    const h = try LoopHarness.init(overflow, 10, &.{});
    defer h.deinit();
    const r = try runTurn(h.turn(), "one");
    try std.testing.expectEqual(loop.TurnResult.Status.failed, r.status);
    try std.testing.expectEqualStrings("HTTP 400: prompt is too long", h.surface_state.failure());
    try std.testing.expectEqual(@as(u32, 0), h.surface_state.compactings);
}

fn bigTool(_: *tools.Context, _: std.json.Value) anyerror!tools.Output {
    return .{ .text = shared.text.repeat("x", 30_000) };
}
const big_tools = [_]tools.Tool{.{ .name = "big", .description = "", .schema_json = "{}", .effect = .read, .run = bigTool }};

test "R4: the fourth compaction of a turn fails it with the cap" {
    const call = "{\"tool_calls\":[{\"name\":\"big\"}]" ++ usage ++ "}\n";
    const h = try LoopHarness.init(call ++ call ++ "{\"text\":\"S1\"}\n" ++ call ++ "{\"text\":\"S2\"}\n" ++ call ++ "{\"text\":\"S3\"}\n" ++ call, 10, &big_tools);
    defer h.deinit();
    h.cfg.compaction.max_tokens = 20_000;
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(loop.TurnResult.Status.failed, r.status);
    try std.testing.expectEqual(@as(u32, compact.max_per_turn), r.compactions);
    try std.testing.expectEqualStrings(compact.cap_text, h.surface_state.failure());
    try std.testing.expect(std.mem.indexOf(u8, compact.cap_text, "3 times") != null);
    try h.expectReplayable();
}

test "R14: Esc during a turn's compaction ends the turn cancelled and changes nothing" {
    const h = try LoopHarness.init(
        "{\"text\":\"A\"" ++ usage ++ "}\n{\"text\":\"B\"" ++ usage ++ "}\n{\"sleep_ms\":30000,\"text\":\"S\"}\n",
        10,
        &.{},
    );
    defer h.deinit();
    h.cfg.compaction.max_tokens = 20_000;
    _ = try turns(h, &.{ "one", "two" });
    h.cancelAtRequest(3); // two turns, the summary
    const r = try runTurn(h.turn(), "three");
    try std.testing.expectEqual(loop.TurnResult.Status.cancelled, r.status);
    try std.testing.expectEqual(@as(usize, 5), h.history.items.len);
    try std.testing.expectEqual(@as(usize, 0), try count(h, "{\"compaction\":"));
    try std.testing.expectEqual(@as(usize, 1), try count(h, "\"status\":\"cancelled\""));
}

test "R2: /compact without a conversation to summarise says so" {
    const h = try LoopHarness.init("{\"text\":\"A\"}\n", 10, &.{});
    defer h.deinit();
    const r = try compact.compactNow(h.turn(), "");
    try std.testing.expectEqual(loop.TurnResult.Status.done, r.status);
    try std.testing.expectEqualStrings(compact.nothing_text, h.surface_state.notice());
}

test "R2: /compact runs with auto off, takes the focus, and writes no turn records" {
    const h = try LoopHarness.init("{\"text\":\"A\"}\n{\"text\":\"B\"}\n{\"text\":\"C\"}\n{\"text\":\"S\"}\n", 10, &.{});
    defer h.deinit();
    h.cfg.compaction.auto = false;
    _ = try turns(h, &.{ "one", "two", "three" });
    const r = try compact.compactNow(h.turn(), "the parser" ++ shared.text.repeat("!", 3000));
    try std.testing.expectEqual(loop.TurnResult.Status.done, r.status);
    try std.testing.expectEqual(@as(u32, 1), r.compactions);
    try std.testing.expectEqual(@as(usize, 3), try count(h, "{\"turn_start\":"));
    const fake = try h.readFakeLog();
    try std.testing.expect(std.mem.indexOf(u8, fake, "Focus: the parser!!!") != null);
    try std.testing.expect(std.mem.indexOf(u8, fake, shared.text.repeat("!", 2000)) == null);
    try h.expectReplayable();
}

test "R13: when no summary is written and no output can be dropped, /compact says so and claims no drop" {
    const fail = "{\"fail\":{\"status\":400}}\n";
    const h = try LoopHarness.init("{\"text\":\"A\"}\n{\"text\":\"B\"}\n{\"text\":\"C\"}\n" ++ fail ++ fail, 10, &.{});
    defer h.deinit();
    _ = try turns(h, &.{ "one", "two", "three" });
    const r = try compact.compactNow(h.turn(), "");
    try std.testing.expectEqual(loop.TurnResult.Status.done, r.status);
    try std.testing.expectEqual(@as(u32, 0), r.compactions);
    try std.testing.expectEqual(@as(u32, 0), h.surface_state.compacted);
    try std.testing.expect(!h.surface_state.fallback);
    try std.testing.expectEqualStrings("couldn't summarise: fake/m answered HTTP 400", h.surface_state.notice());
    try std.testing.expectEqual(@as(usize, 0), try count(h, "{\"compaction\":"));
}

test "R13: when no summary is written, old tool output is dropped and the fallback is reported" {
    const fail = "{\"fail\":{\"status\":400}}\n";
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"big\"}]}\n{\"text\":\"A\"}\n{\"text\":\"B\"}\n{\"text\":\"C\"}\n" ++ fail ++ fail, 10, &big_tools);
    defer h.deinit();
    h.cfg.compaction.auto = false;
    _ = try turns(h, &.{ "one", "two", "three" });
    const r = try compact.compactNow(h.turn(), "");
    try std.testing.expectEqual(loop.TurnResult.Status.done, r.status);
    try std.testing.expectEqual(@as(u32, 1), r.compactions);
    try std.testing.expectEqual(@as(u32, 1), h.surface_state.compacted);
    try std.testing.expect(h.surface_state.fallback);
    try std.testing.expectEqual(@as(usize, 1), try count(h, "\"summary\":null"));
    try h.expectReplayable();
}

test "R3, R13: an overflow that can be neither summarised nor stubbed fails the turn, uncounted" {
    const fail = "{\"fail\":{\"status\":400}}\n";
    const h = try LoopHarness.init("{\"text\":\"A\"}\n{\"text\":\"B\"}\n" ++ overflow ++ fail ++ fail, 10, &.{});
    defer h.deinit();
    h.cfg.compaction.auto = false;
    const r = try turns(h, &.{ "one", "two", "three" });
    try std.testing.expectEqual(loop.TurnResult.Status.failed, r.status);
    try std.testing.expectEqual(@as(u32, 0), r.compactions);
    try std.testing.expectEqual(@as(u32, 0), h.surface_state.compacted);
    try std.testing.expectEqualStrings("couldn't summarise: fake/m answered HTTP 400", h.surface_state.notice());
    try std.testing.expectEqualStrings("the conversation is too long for fake/m even after compacting; use /compact with a focus, or start a new session", h.surface_state.failure());
    try std.testing.expectEqual(@as(usize, 0), try count(h, "{\"compaction\":"));
}

test "C1 R18: a compaction cancelled after a request charges it to the turn and the ledger, and a replay counts it once" {
    // The summary model answers with usage and no text ("the answer was empty"); the current
    // model's retry then waits until the cancel.
    const h = try LoopHarness.init(
        "{\"text\":\"A\"}\n{\"text\":\"B\"}\n{\"text\":\"C\"}\n" ++
            "{\"usage\":{\"input_tokens\":7,\"output_tokens\":3}}\n" ++
            "{\"sleep_ms\":30000,\"text\":\"late\"}\n",
        10,
        &.{},
    );
    defer h.deinit();
    h.cfg.compaction.auto = false;
    h.cfg.compaction.model = "fake/small";
    _ = try turns(h, &.{ "one", "two", "three" });
    h.cancelAtRequest(5); // three turns, the summary model, the retry
    const r = try compact.compactNow(h.turn(), "");
    try std.testing.expectEqual(loop.TurnResult.Status.cancelled, r.status);
    // In the turn's usage and on the surface (the UI's ledger, so `/cost` shows it at once).
    try std.testing.expectEqual(@as(u64, 7), r.usage.input_tokens);
    try std.testing.expectEqual(@as(u64, 3), r.usage.output_tokens);
    try std.testing.expectEqual(@as(u32, 1), h.surface_state.compaction_charges);
    // The log holds the one usage record; a resume replays it once.
    const log = try h.sessionLog();
    try std.testing.expectEqual(@as(usize, 0), try count(h, "{\"compaction\":"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, log, "\"model\":\"fake/small\"}}"));
    var arena = std.heap.ArenaAllocator.init(h.gpa);
    defer arena.deinit();
    const replayed = try session.replay.load(arena.allocator(), log);
    var small: usize = 0;
    for (replayed.records) |rec| if (std.mem.eql(u8, rec.model, "fake/small")) {
        small += 1;
        try std.testing.expectEqual(@as(u64, 7), rec.usage.input_tokens);
    };
    try std.testing.expectEqual(@as(usize, 1), small);
}
