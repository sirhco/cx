//! Tests of `compactor.run` with the fake provider, a real session and history (M2b R9–R15).
const std = @import("std");
const shared = @import("../shared/shared.zig");
const session = @import("../session/session.zig");
const compactor = @import("../compactor/compactor.zig");
const test_loop = @import("test_loop.zig");
const chat = shared.chat;
const LoopHarness = test_loop.LoopHarness;
const run = compactor.run;

fn ctxOf(h: *LoopHarness) run.Ctx {
    return .{ .gpa = h.gpa, .io = h.io, .cfg = &h.cfg, .gw = &h.gw, .session = h.sess, .history = &h.history, .history_arena = h.history_arena.allocator(), .gauge = &h.gauge, .cancel = &h.cancel, .model_ref = h.model_ref };
}

/// Puts `msgs` in the history and the log, as turns would have.
fn seed(h: *LoopHarness, msgs: []const chat.Message) !void {
    for (msgs) |m| {
        try h.history.append(h.history_arena.allocator(), m);
        try h.sess.append(.{ .message = m });
    }
}

const three_turns = [_]chat.Message{
    .{ .role = .user, .text = "one" },
    .{ .role = .assistant, .text = "A" },
    .{ .role = .user, .text = "two" },
    .{ .role = .assistant, .text = "B" },
    .{ .role = .user, .text = "three" },
    .{ .role = .assistant, .text = "C" },
};

const big_output = shared.text.repeat("x", 2000);
const with_output = [_]chat.Message{
    .{ .role = .user, .text = "go" },
    .{ .role = .assistant, .tool_calls = &.{.{ .id = "c1", .name = "read", .args_json = "{}" }} },
    .{ .role = .tool, .tool_result = .{ .call_id = "c1", .name = "read", .content = big_output } },
    .{ .role = .assistant, .text = "done" },
    .{ .role = .user, .text = "two" },
    .{ .role = .assistant, .text = "B" },
    .{ .role = .user, .text = "three" },
    .{ .role = .assistant, .text = "C" },
};

const FakeLine = struct { model: []const u8, system_len: usize, tools: []const []const u8, last_user: []const u8 };

fn fakeLines(h: *LoopHarness) ![]FakeLine {
    const a = h.history_arena.allocator();
    var out: std.ArrayList(FakeLine) = .empty;
    var it = std.mem.tokenizeScalar(u8, try h.readFakeLog(), '\n');
    while (it.next()) |l| try out.append(a, try std.json.parseFromSliceLeaky(FakeLine, a, l, .{ .ignore_unknown_fields = true }));
    return out.items;
}

test "R5, R15, R18: a summary replaces the old part; one record, then the usage with its model" {
    const h = try LoopHarness.init("{\"text\":\"S1\",\"usage\":{\"input_tokens\":7,\"output_tokens\":3}}\n", 10, &.{});
    defer h.deinit();
    try seed(h, &three_turns);
    h.gauge.report(5);
    var arena = std.heap.ArenaAllocator.init(h.gpa);
    defer arena.deinit();
    const done = (try run.compact(ctxOf(h), arena.allocator(), "tests")).summarised;
    try std.testing.expectEqualStrings("fake/m", done.model);
    try std.testing.expectEqual(@as(u64, 5), done.before);
    try std.testing.expectEqual(@as(usize, 1), done.charges.len);
    try std.testing.expectEqual(@as(u64, 7), done.charges[0].usage.input_tokens);
    try std.testing.expectEqual(@as(usize, 6), h.history.items.len);
    try std.testing.expectEqualStrings("S1", h.history.items[0].compacted.?.summary);
    try std.testing.expectEqualStrings(session.compact_apply.understood, h.history.items[1].text);
    try std.testing.expectEqualStrings("two", h.history.items[2].text);
    try std.testing.expectEqual(null, h.gauge.reported);
    try std.testing.expectEqual(chat.historyBytes(h.history.items) / 4, done.after);

    const log = try h.sessionLog();
    // The summary message is built from the record on replay; it is never a message record.
    try std.testing.expect(std.mem.indexOf(u8, log, session.compact_apply.header) == null);
    try std.testing.expect(std.mem.indexOf(u8, log, "{\"compaction\":{\"keep_from\":2,\"summary\":\"S1\",\"unquoted_users\":0,\"stubs\":[],\"model\":\"fake/m\",\"quotes_typed\":true}}\n{\"usage\":{\"input_tokens\":7,\"output_tokens\":3,\"cache_read_tokens\":0,\"cache_write_tokens\":0,\"model\":\"fake/m\"}}\n") != null);
    try h.expectReplayable();

    const lines = try fakeLines(h);
    try std.testing.expectEqual(@as(usize, 1), lines.len);
    try std.testing.expectEqual(compactor.prompt.system_prompt.len, lines[0].system_len);
    try std.testing.expectEqual(@as(usize, 0), lines[0].tools.len);
    try std.testing.expect(std.mem.indexOf(u8, lines[0].last_user, "[user]\none") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines[0].last_user, "Focus: tests") != null);
    try std.testing.expect(std.mem.indexOf(u8, lines[0].last_user, "three") == null);
}

test "R16: keep_from counts the repaired history, so a resumed session replays to the live one" {
    const h = try LoopHarness.init("{\"text\":\"S\"}\n", 10, &.{});
    defer h.deinit();
    // A call that a kill left without a result, before later messages: every load repairs it.
    for ([_]chat.Message{
        .{ .role = .user, .text = "one" },
        .{ .role = .assistant, .tool_calls = &.{.{ .id = "c1", .name = "read", .args_json = "{}" }} },
        .{ .role = .user, .text = "two" },
        .{ .role = .assistant, .text = "B" },
        .{ .role = .user, .text = "three" },
        .{ .role = .assistant, .text = "C" },
    }) |m| try h.sess.append(.{ .message = m });
    const loaded = try session.replay.load(h.history_arena.allocator(), try h.sessionLog());
    try std.testing.expectEqual(@as(usize, 1), loaded.repaired);
    try h.history.appendSlice(h.history_arena.allocator(), loaded.messages);
    var arena = std.heap.ArenaAllocator.init(h.gpa);
    defer arena.deinit();
    _ = (try run.compact(ctxOf(h), arena.allocator(), "")).summarised;
    const log = try h.sessionLog();
    // "two" is at 3 of the repaired history, at 2 of the log's messages.
    try std.testing.expect(std.mem.indexOf(u8, log, "{\"compaction\":{\"keep_from\":3,") != null);
    try std.testing.expect(std.mem.indexOf(u8, log, session.compact_apply.header) == null);
    var r = std.heap.ArenaAllocator.init(h.gpa);
    defer r.deinit();
    const again = try session.replay.load(r.allocator(), log);
    try std.testing.expectEqual(h.history.items.len, again.messages.len);
    for (h.history.items, again.messages) |live, resumed| {
        try std.testing.expectEqual(live.role, resumed.role);
        try std.testing.expectEqualStrings(live.text, resumed.text);
        try std.testing.expectEqual(live.tool_calls.len, resumed.tool_calls.len);
        try std.testing.expectEqual(live.tool_result == null, resumed.tool_result == null);
    }
    try std.testing.expectEqualStrings("S", again.messages[0].compacted.?.summary);
    try std.testing.expectEqualStrings("two", again.messages[2].text);
}

test "R7: nothing to summarise sends nothing and writes nothing" {
    const h = try LoopHarness.init("{\"text\":\"never\"}\n", 10, &.{});
    defer h.deinit();
    try seed(h, &.{.{ .role = .user, .text = "one" }});
    var arena = std.heap.ArenaAllocator.init(h.gpa);
    defer arena.deinit();
    try std.testing.expectEqual(run.Outcome.nothing, try run.compact(ctxOf(h), arena.allocator(), ""));
    try std.testing.expectError(error.FileNotFound, h.tmp.dir.access(h.io, "fake.log", .{}));
}

test "R9: an old output without a handle is stored and listed in the request" {
    const h = try LoopHarness.init("{\"text\":\"S\"}\n", 10, &.{});
    defer h.deinit();
    try seed(h, &with_output);
    var arena = std.heap.ArenaAllocator.init(h.gpa);
    defer arena.deinit();
    _ = (try run.compact(ctxOf(h), arena.allocator(), "")).summarised;
    const sent = (try fakeLines(h))[0].last_user;
    const key = "- c1: read_tool_result(handle=\"";
    const at = (std.mem.indexOf(u8, sent, key) orelse return error.NoHandle) + key.len;
    const handle = sent[at .. at + std.mem.indexOfScalar(u8, sent[at..], '"').?];
    const stored = try h.sess.readBlob(h.gpa, handle, 0, 1 << 20);
    defer h.gpa.free(stored);
    try std.testing.expectEqualStrings(big_output, stored);
}

test "R13: a failed summary is asked once more of the current model" {
    const h = try LoopHarness.init("{\"fail\":{\"status\":400}}\n{\"text\":\"S2\"}\n", 10, &.{});
    defer h.deinit();
    h.cfg.compaction.model = "fake/small";
    try seed(h, &three_turns);
    var arena = std.heap.ArenaAllocator.init(h.gpa);
    defer arena.deinit();
    const done = (try run.compact(ctxOf(h), arena.allocator(), "")).summarised;
    try std.testing.expectEqualStrings("fake/m", done.model);
    const lines = try fakeLines(h);
    try std.testing.expectEqual(@as(usize, 2), lines.len);
    try std.testing.expectEqualStrings("small", lines[0].model);
    try std.testing.expectEqualStrings("m", lines[1].model);
    try std.testing.expect(std.mem.indexOf(u8, try h.sessionLog(), "\"model\":\"fake/m\",\"quotes_typed\":true}}") != null);
}

test "R13: when both fail, old outputs are dropped and every message stays" {
    const h = try LoopHarness.init("{\"fail\":{\"status\":400}}\n{\"fail\":{\"status\":400}}\n", 10, &.{});
    defer h.deinit();
    try seed(h, &with_output);
    var arena = std.heap.ArenaAllocator.init(h.gpa);
    defer arena.deinit();
    const done = (try run.compact(ctxOf(h), arena.allocator(), "")).stubbed;
    try std.testing.expectEqualStrings("fake/m answered HTTP 400", done.reason);
    try std.testing.expectEqual(with_output.len, h.history.items.len);
    const stub = h.history.items[2].tool_result.?.content;
    try std.testing.expect(std.mem.startsWith(u8, stub, "[output dropped by compaction; read_tool_result(handle=\""));
    const log = try h.sessionLog();
    try std.testing.expect(std.mem.indexOf(u8, log, "\"summary\":null") != null);
    try h.expectReplayable();
    var r = std.heap.ArenaAllocator.init(h.gpa);
    defer r.deinit();
    const again = try session.replay.load(r.allocator(), log);
    try std.testing.expectEqualStrings(stub, again.messages[2].tool_result.?.content);
}

test "R14: a cancel leaves the history and the log as they were" {
    const h = try LoopHarness.init("{\"sleep_ms\":30000,\"text\":\"late\"}\n", 10, &.{});
    defer h.deinit();
    try seed(h, &three_turns);
    const log_before = try h.sessionLog();
    var arena = std.heap.ArenaAllocator.init(h.gpa);
    defer arena.deinit();
    h.cancelAtRequest(1);
    // The request was cut off before its usage came: no charge.
    try std.testing.expectEqual(@as(usize, 0), (try run.compact(ctxOf(h), arena.allocator(), "")).cancelled.len);
    try std.testing.expectEqual(three_turns.len, h.history.items.len);
    try std.testing.expectEqualStrings(log_before, try h.sessionLog());
    // Cancelled before it starts: no request at all.
    try std.testing.expectEqual(@as(usize, 0), (try run.compact(ctxOf(h), arena.allocator(), "")).cancelled.len);
}

test "R15: credentials in the summary are redacted before the log" {
    const h = try LoopHarness.init("{\"text\":\"the key is sk-test-secret-123456\"}\n", 10, &.{});
    defer h.deinit();
    try h.env.put("OPENAI_API_KEY", "sk-test-secret-123456");
    try seed(h, &three_turns);
    var arena = std.heap.ArenaAllocator.init(h.gpa);
    defer arena.deinit();
    _ = (try run.compact(ctxOf(h), arena.allocator(), "")).summarised;
    const log = try h.sessionLog();
    try std.testing.expect(std.mem.indexOf(u8, log, "sk-test-secret-123456") == null);
    try std.testing.expect(std.mem.indexOf(u8, log, "the key is [REDACTED]") != null);
    try std.testing.expectEqualStrings("the key is [REDACTED]", h.history.items[0].compacted.?.summary);
}

test "R20: a summary model whose provider has no credential is not used, and the user is told" {
    const h = try LoopHarness.init("{\"text\":\"S\"}\n", 10, &.{});
    defer h.deinit();
    h.cfg.compaction.model = "anthropic/claude-haiku-5-5";
    try seed(h, &three_turns);
    const Told = struct {
        buf: [256]u8 = undefined,
        len: usize = 0,
        fn say(ctx: *anyopaque, text: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.len = @min(text.len, self.buf.len);
            @memcpy(self.buf[0..self.len], text[0..self.len]);
        }
    };
    var told: Told = .{};
    var c = ctxOf(h);
    c.notice = .{ .ctx = &told, .sayFn = Told.say };
    var arena = std.heap.ArenaAllocator.init(h.gpa);
    defer arena.deinit();
    const done = (try run.compact(c, arena.allocator(), "")).summarised;
    try std.testing.expectEqualStrings("fake/m", done.model);
    try std.testing.expectEqualStrings("compaction.model anthropic/claude-haiku-5-5 is not used: its provider has no credential", told.buf[0..told.len]);
}

test "compact frees everything when memory runs out, and leaves the history as it was" {
    const F = struct {
        fn compactOnce(gpa: std.mem.Allocator) !void {
            // A fresh harness each time: the fake's script and the log start over. Only the
            // compaction's own allocator fails; the harness, gateway and history arena don't.
            const h = try LoopHarness.init("{\"text\":\"S\"}\n", 10, &.{});
            defer h.deinit();
            try seed(h, &with_output);
            var c = ctxOf(h);
            c.gpa = gpa;
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            _ = run.compact(c, arena.allocator(), "focus") catch |e| {
                // R14 and the Errors section: a failure leaves the history as it was.
                try std.testing.expectEqual(with_output.len, h.history.items.len);
                try std.testing.expect(h.history.items[0].compacted == null);
                return e;
            };
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, F.compactOnce, .{});
}

test "R13: when no summary is written and no output can be dropped, it failed and the log keeps only the charge" {
    const h = try LoopHarness.init("{\"usage\":{\"input_tokens\":7,\"output_tokens\":3}}\n{\"fail\":{\"status\":400}}\n", 10, &.{});
    defer h.deinit();
    h.cfg.compaction.model = "fake/small";
    try seed(h, &three_turns);
    var arena = std.heap.ArenaAllocator.init(h.gpa);
    defer arena.deinit();
    const failed = (try run.compact(ctxOf(h), arena.allocator(), "")).failed;
    try std.testing.expectEqualStrings("fake/m answered HTTP 400", failed.reason);
    try std.testing.expectEqual(@as(usize, 1), failed.charges.len);
    try std.testing.expectEqual(three_turns.len, h.history.items.len);
    const log = try h.sessionLog();
    try std.testing.expect(std.mem.indexOf(u8, log, "{\"compaction\":") == null);
    try std.testing.expect(std.mem.indexOf(u8, log, "\"model\":\"fake/small\"}}") != null);
}

test "R14: a cancel after a failed attempt logs that attempt's charge, and nothing else changes" {
    const h = try LoopHarness.init("{\"usage\":{\"input_tokens\":7,\"output_tokens\":3}}\n{\"sleep_ms\":30000,\"text\":\"late\"}\n", 10, &.{});
    defer h.deinit();
    h.cfg.compaction.model = "fake/small";
    try seed(h, &three_turns);
    const log_before = try h.sessionLog();
    var arena = std.heap.ArenaAllocator.init(h.gpa);
    defer arena.deinit();
    h.cancelAtRequest(2);
    const charges = (try run.compact(ctxOf(h), arena.allocator(), "")).cancelled;
    try std.testing.expectEqual(@as(usize, 1), charges.len);
    try std.testing.expectEqualStrings("fake/small", charges[0].model);
    try std.testing.expectEqual(three_turns.len, h.history.items.len);
    const log = try h.sessionLog();
    try std.testing.expect(std.mem.startsWith(u8, log, log_before));
    try std.testing.expectEqualStrings("{\"usage\":{\"input_tokens\":7,\"output_tokens\":3,\"cache_read_tokens\":0,\"cache_write_tokens\":0,\"model\":\"fake/small\"}}\n", log[log_before.len..]);
}

test "R15: credentials in the summarised history are redacted from the summary request" {
    const h = try LoopHarness.init("{\"text\":\"S\"}\n", 10, &.{});
    defer h.deinit();
    try h.env.put("OPENAI_API_KEY", "sk-test-secret-123456");
    try seed(h, &.{
        .{ .role = .user, .text = "one sk-test-secret-123456" },
        .{ .role = .assistant, .text = "A" },
        .{ .role = .user, .text = "two" },
        .{ .role = .assistant, .text = "B" },
        .{ .role = .user, .text = "three" },
        .{ .role = .assistant, .text = "C" },
    });
    var arena = std.heap.ArenaAllocator.init(h.gpa);
    defer arena.deinit();
    _ = (try run.compact(ctxOf(h), arena.allocator(), "")).summarised;
    const fake = try h.readFakeLog();
    try std.testing.expect(std.mem.indexOf(u8, fake, "sk-test-secret-123456") == null);
    try std.testing.expect(std.mem.indexOf(u8, (try fakeLines(h))[0].last_user, "one [REDACTED]") != null);
}
