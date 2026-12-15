//! Rebuilds conversation history from a session log, repairing tool calls left open by a kill
//! and applying compaction records (R16).
const std = @import("std");
const shared = @import("../shared/shared.zig");
const chat = shared.chat;
const Record = @import("record.zig").Record;
const compact_apply = @import("compact_apply.zig");

/// `repaired_tail`: how many of the last messages are repairs. Those are the ones to
/// persist; a repair placed before a later message is redone on every load instead.
/// `compacted_last`: a compaction was applied after the last step's usage record, so that
/// record no longer says how full the context is (R18).
pub const History = struct { messages: []chat.Message, usage: chat.Usage, records: []const UsageRecord = &.{}, repaired: usize, repaired_tail: usize = 0, compacted_last: bool = false };

/// One usage record with its model: the record's own (a compaction's), else the turn's; empty if
/// the log says neither. `step`: of a model step, whose counts say how full the context is.
pub const UsageRecord = struct { model: []const u8, usage: chat.Usage, step: bool = true };

pub const interrupted_text = "interrupted: cx has no result of this call; it may have run in part or whole";

/// Parses complete lines of `log_bytes` (a trailing partial line is ignored, unparseable
/// lines are skipped) and gives every assistant tool call with no result in the run of
/// tool messages directly after it an `.interrupted` tool message, appended after that run.
/// At a compaction record the messages so far are repaired first, as the live session had them,
/// and the record is then applied with `compact_apply.apply`; one that does not fit is skipped.
/// Everything returned is allocated in `arena` (strings are copied, never sliced from
/// `log_bytes`), so the caller may free `log_bytes` afterwards.
pub fn load(arena: std.mem.Allocator, log_bytes: []const u8) !History {
    var msgs: std.ArrayList(chat.Message) = .empty;
    var usage: chat.Usage = .{};
    var records: std.ArrayList(UsageRecord) = .empty;
    var model: []const u8 = "";
    var repaired: usize = 0;
    var compacted_last = false;
    const complete_end = if (std.mem.lastIndexOfScalar(u8, log_bytes, '\n')) |i| i + 1 else 0;
    var lines = std.mem.splitScalar(u8, log_bytes[0..complete_end], '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const rec = std.json.parseFromSliceLeaky(Record, arena, line, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => continue,
        };
        switch (rec) {
            .message => |m| try msgs.append(arena, m),
            .usage => |u| {
                const c = u.counts();
                // Saturating: counts come from untrusted bytes.
                usage.input_tokens +|= c.input_tokens;
                usage.output_tokens +|= c.output_tokens;
                usage.cache_read_tokens +|= c.cache_read_tokens;
                usage.cache_write_tokens +|= c.cache_write_tokens;
                try records.append(arena, .{ .model = u.model orelse model, .usage = c, .step = u.model == null });
                if (u.model == null) compacted_last = false;
            },
            .turn_start => |t| model = t.model,
            .turn_end => {},
            .compaction => |c| {
                const fixed = try repair(arena, msgs.items);
                const next = compact_apply.apply(arena, fixed.messages, c) catch |e| switch (e) {
                    error.OutOfMemory => return e,
                    error.BadRecord => continue,
                };
                repaired += fixed.repaired;
                msgs = .fromOwnedSlice(next);
                compacted_last = true;
            },
        }
    }
    const fixed = try repair(arena, msgs.items);
    return .{ .messages = fixed.messages, .usage = usage, .records = records.items, .repaired = repaired + fixed.repaired, .repaired_tail = fixed.tail, .compacted_last = compacted_last };
}

const Repaired = struct { messages: []chat.Message, repaired: usize, tail: usize };

/// Gives every assistant tool call with no result in the run of tool messages directly after it
/// an `.interrupted` tool message, appended after that run.
fn repair(arena: std.mem.Allocator, msgs: []const chat.Message) !Repaired {
    var out: std.ArrayList(chat.Message) = .empty;
    var repaired: usize = 0;
    var tail: usize = 0;
    var i: usize = 0;
    while (i < msgs.len) : (i += 1) {
        const m = msgs[i];
        try out.append(arena, m);
        tail = 0;
        if (m.role != .assistant or m.tool_calls.len == 0) continue;
        // Copy the tool messages that follow, then add the missing results.
        var j = i + 1;
        while (j < msgs.len and msgs[j].role == .tool) : (j += 1) try out.append(arena, msgs[j]);
        for (m.tool_calls) |c| {
            var have = false;
            for (msgs[i + 1 .. j]) |t| if (t.tool_result) |r| {
                if (std.mem.eql(u8, r.call_id, c.id)) have = true;
            };
            if (!have) {
                try out.append(arena, .{ .role = .tool, .tool_result = .{ .call_id = c.id, .name = c.name, .content = interrupted_text, .status = .interrupted } });
                repaired += 1;
                tail += 1;
            }
        }
        i = j - 1;
    }
    return .{ .messages = out.items, .repaired = repaired, .tail = tail };
}

test "partial trailing line is ignored and open tool calls get interrupted results" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const log =
        \\{"message":{"role":"user","text":"go"}}
        \\{"message":{"role":"assistant","tool_calls":[{"id":"c1","name":"read","args_json":"{}"},{"id":"c2","name":"shell","args_json":"{}"}]}}
        \\{"message":{"role":"tool","tool_result":{"call_id":"c1","name":"read","content":"ok"}}}
        \\{"message":{"role":"tool","tool_res
    ;
    const h = try load(arena.allocator(), log);
    try std.testing.expectEqual(@as(usize, 4), h.messages.len);
    try std.testing.expectEqual(@as(usize, 1), h.repaired);
    try std.testing.expectEqual(@as(usize, 1), h.repaired_tail);
    const last = h.messages[3].tool_result.?;
    try std.testing.expectEqualStrings("c2", last.call_id);
    try std.testing.expectEqual(chat.ToolStatus.interrupted, last.status);
}

test "garbage lines are skipped, usage sums saturate, and closed calls are untouched" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const log =
        \\not json
        \\{"usage":{"input_tokens":18446744073709551615,"output_tokens":2}}
        \\{"usage":{"input_tokens":5,"output_tokens":3}}
        \\{"message":{"role":"assistant","tool_calls":[{"id":"c1","name":"read","args_json":"{}"}]}}
        \\{"message":{"role":"tool","tool_result":{"call_id":"c1","name":"read","content":"ok"}}}
        \\{"turn_end":{"status":"ok"}}
        \\{"message":{"role":"assistant","text":"done"}}
        \\
    ;
    const h = try load(arena.allocator(), log);
    try std.testing.expectEqual(@as(usize, 3), h.messages.len);
    try std.testing.expectEqual(@as(usize, 0), h.repaired);
    try std.testing.expectEqual(std.math.maxInt(u64), h.usage.input_tokens);
    try std.testing.expectEqual(@as(u64, 5), h.usage.output_tokens);
    try std.testing.expectEqualStrings("done", h.messages[2].text);
}

test "interrupted result is placed before the next non-tool message" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const log =
        \\{"message":{"role":"assistant","tool_calls":[{"id":"c1","name":"shell","args_json":"{}"}]}}
        \\{"message":{"role":"user","text":"next"}}
        \\
    ;
    const h = try load(arena.allocator(), log);
    try std.testing.expectEqual(@as(usize, 3), h.messages.len);
    try std.testing.expectEqual(@as(usize, 1), h.repaired);
    try std.testing.expectEqual(@as(usize, 0), h.repaired_tail);
    const r = h.messages[1].tool_result.?;
    try std.testing.expectEqualStrings("c1", r.call_id);
    try std.testing.expectEqualStrings("shell", r.name);
    try std.testing.expectEqualStrings(interrupted_text, r.content);
    try std.testing.expectEqual(chat.Role.user, h.messages[2].role);
}

test "returned strings do not alias the caller's log buffer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const src =
        \\{"message":{"role":"assistant","text":"hello","tool_calls":[{"id":"c1","name":"read","args_json":"{}"}]}}
        \\
    ;
    const buf = try std.testing.allocator.dupe(u8, src);
    const h = load(arena.allocator(), buf) catch |err| {
        std.testing.allocator.free(buf);
        return err;
    };
    @memset(buf, 'X');
    std.testing.allocator.free(buf);
    try std.testing.expectEqualStrings("hello", h.messages[0].text);
    try std.testing.expectEqualStrings("c1", h.messages[0].tool_calls[0].id);
    try std.testing.expectEqualStrings("read", h.messages[1].tool_result.?.name);
}

test "R16: a log with compaction records gives the history the live session had" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const log =
        \\{"turn_start":{"model":"fake/m"}}
        \\{"message":{"role":"user","text":"one"}}
        \\{"message":{"role":"assistant","text":"A"}}
        \\{"message":{"role":"user","text":"two"}}
        \\{"message":{"role":"assistant","text":"B"}}
        \\{"message":{"role":"user","text":"three"}}
        \\{"compaction":{"keep_from":2,"summary":"S1","unquoted_users":0,"stubs":[],"model":"fake/m"}}
        \\{"message":{"role":"assistant","text":"C"}}
        \\{"message":{"role":"user","text":"four"}}
        \\{"compaction":{"keep_from":4,"summary":"S2","unquoted_users":0,"stubs":[],"model":"fake/m"}}
        \\
    ;
    const h = try load(a, log);
    // What the live session did: the same function on the same history.
    const first = try compact_apply.apply(a, &.{ .{ .role = .user, .text = "one" }, .{ .role = .assistant, .text = "A" }, .{ .role = .user, .text = "two" }, .{ .role = .assistant, .text = "B" }, .{ .role = .user, .text = "three" } }, .{ .keep_from = 2, .summary = "S1" });
    var live: std.ArrayList(chat.Message) = .empty;
    try live.appendSlice(a, first);
    try live.appendSlice(a, &.{ .{ .role = .assistant, .text = "C" }, .{ .role = .user, .text = "four" } });
    const want = try compact_apply.apply(a, live.items, .{ .keep_from = 4, .summary = "S2" });
    try std.testing.expectEqual(want.len, h.messages.len);
    for (want, h.messages) |w, g| {
        try std.testing.expectEqual(w.role, g.role);
        try std.testing.expectEqualStrings(w.text, g.text);
    }
    try std.testing.expectEqualStrings("S2", h.messages[0].compacted.?.summary);
    try std.testing.expectEqual(@as(usize, 2), h.messages[0].compacted.?.quoted.len);
    try std.testing.expectEqualStrings("three", h.messages[2].text);
}

test "M2c R22: replay keeps what the user typed, so a resumed session shows and quotes it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const log =
        \\{"turn_start":{"model":"fake/m"}}
        \\{"message":{"role":"user","text":"<skill name=\"r\">\nB\n</skill>\n\nfix","shown":"/r fix"}}
        \\{"message":{"role":"assistant","text":"A"}}
        \\{"message":{"role":"user","text":"<hook_output event=\"Stop\">more</hook_output>","shown":""}}
        \\{"message":{"role":"assistant","text":"B"}}
        \\{"message":{"role":"user","text":"plain"}}
        \\{"compaction":{"keep_from":4,"summary":"S","unquoted_users":0,"stubs":[],"model":"fake/m","quotes_typed":true}}
        \\
    ;
    const h = try load(a, log);
    // The summary quotes the typed text only, and leaves the Stop feedback out.
    try std.testing.expect(h.messages[0].compacted.?.quotes_typed);
    try std.testing.expectEqual(@as(usize, 1), h.messages[0].compacted.?.quoted.len);
    try std.testing.expectEqualStrings("/r fix", h.messages[0].compacted.?.quoted[0]);
    try std.testing.expect(std.mem.indexOf(u8, h.messages[0].text, "<skill") == null);
    try std.testing.expect(std.mem.indexOf(u8, h.messages[0].text, "more") == null);
    try std.testing.expectEqualStrings("plain", h.messages[2].text);
    try std.testing.expectEqual(null, h.messages[2].shown);
    // Without a compaction the field comes back as it was written.
    const plain = try load(a, "{\"message\":{\"role\":\"user\",\"text\":\"x\",\"shown\":\"/r\"}}\n");
    try std.testing.expectEqualStrings("/r", plain.messages[0].shown.?);
}

test "M2c R22: a compaction from before M2c replays to the same summary text, and a new one sends a typed // as it was sent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const body =
        \\{"message":{"role":"user","text":"/x"}}
        \\{"message":{"role":"assistant","text":"A"}}
        \\{"message":{"role":"user","text":"last"}}
        \\
    ;
    const old = try load(a, body ++ "{\"compaction\":{\"keep_from\":2,\"summary\":\"S\",\"unquoted_users\":0,\"stubs\":[],\"model\":\"fake/m\"}}\n");
    const new = try load(a, body ++ "{\"compaction\":{\"keep_from\":2,\"summary\":\"S\",\"unquoted_users\":0,\"stubs\":[],\"model\":\"fake/m\",\"quotes_typed\":true}}\n");
    // Old records keep the sent text; new ones the typed one (`//x` was typed, `/x` sent).
    try std.testing.expect(!old.messages[0].compacted.?.quotes_typed);
    try std.testing.expectEqualStrings("/x", old.messages[0].compacted.?.quoted[0]);
    try std.testing.expectEqualStrings("//x", new.messages[0].compacted.?.quoted[0]);
    // Either way the provider gets the same summary text, with the text as it was sent.
    try std.testing.expectEqualStrings(old.messages[0].text, new.messages[0].text);
    try std.testing.expect(std.mem.indexOf(u8, new.messages[0].text, "\n\n[user]\n/x\n\n[summary]\nS") != null);
}

test "R16: an interrupted call before a compaction is repaired before the record is applied" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // Live: the load repaired c1 at index 2, so "two" was at index 3 when the record was written.
    const log =
        \\{"message":{"role":"user","text":"one"}}
        \\{"message":{"role":"assistant","tool_calls":[{"id":"c1","name":"shell","args_json":"{}"}]}}
        \\{"message":{"role":"user","text":"two"}}
        \\{"message":{"role":"assistant","text":"B"}}
        \\{"message":{"role":"user","text":"three"}}
        \\{"compaction":{"keep_from":3,"summary":"S","unquoted_users":0,"stubs":[],"model":"fake/m"}}
        \\
    ;
    const h = try load(arena.allocator(), log);
    try std.testing.expectEqual(@as(usize, 5), h.messages.len);
    try std.testing.expectEqualStrings("two", h.messages[2].text);
    try std.testing.expectEqualStrings("one", h.messages[0].compacted.?.quoted[0]);
    try std.testing.expectEqual(@as(usize, 1), h.repaired);
    try std.testing.expectEqual(@as(usize, 0), h.repaired_tail);
}

test "R16: a compaction record that does not fit is skipped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const log =
        \\{"message":{"role":"user","text":"one"}}
        \\{"message":{"role":"assistant","text":"A"}}
        \\{"compaction":{"keep_from":99,"summary":"S"}}
        \\{"compaction":{"keep_from":"x"}}
        \\{"message":{"role":"user","text":"two"}}
        \\
    ;
    const h = try load(arena.allocator(), log);
    try std.testing.expectEqual(@as(usize, 3), h.messages.len);
    try std.testing.expectEqual(null, h.messages[0].compacted);
}

test "R18: a usage record's own model counts over the turn's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const log =
        \\{"turn_start":{"model":"fake/m"}}
        \\{"usage":{"input_tokens":5,"output_tokens":1}}
        \\{"usage":{"input_tokens":7,"output_tokens":2,"model":"anthropic/claude-haiku-5-5"}}
        \\
    ;
    const h = try load(arena.allocator(), log);
    try std.testing.expectEqual(@as(usize, 2), h.records.len);
    try std.testing.expectEqualStrings("fake/m", h.records[0].model);
    try std.testing.expect(h.records[0].step);
    try std.testing.expectEqualStrings("anthropic/claude-haiku-5-5", h.records[1].model);
    try std.testing.expect(!h.records[1].step);
    try std.testing.expectEqual(@as(u64, 12), h.usage.input_tokens);
}

test "fuzz: session_replay" {
    const Probe = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [1024]u8 = undefined;
            const n = smith.slice(&buf);
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const h = load(arena.allocator(), buf[0..n]) catch return;
            // Property: after repair every assistant tool call has a later result.
            // (Repair only applies to assistant messages; tool_calls on other roles are ignored.)
            for (h.messages, 0..) |m, i| if (m.role == .assistant) for (m.tool_calls) |c| {
                var found: usize = 0;
                for (h.messages[i + 1 ..]) |later| if (later.tool_result) |r| {
                    if (std.mem.eql(u8, r.call_id, c.id)) found += 1;
                };
                try std.testing.expect(found >= 1);
            };
        }
    };
    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{
        "{\"message\":{\"role\":\"assistant\",\"tool_calls\":[{\"id\":\"a\",\"name\":\"x\",\"args_json\":\"{}\"}]}}\n",
        "{\"message\":{\"role\":\"user\",\"text\":\"a\"}}\n{\"message\":{\"role\":\"assistant\",\"text\":\"b\"}}\n{\"message\":{\"role\":\"user\",\"text\":\"c\"}}\n{\"compaction\":{\"keep_from\":2,\"summary\":\"s\",\"unquoted_users\":0,\"stubs\":[],\"model\":\"m\"}}\n",
        "{\"message\":{\"role\":\"assistant\",\"tool_calls\":[{\"id\":\"a\",\"name\":\"x\",\"args_json\":\"{}\"}]}}\n{\"message\":{\"role\":\"tool\",\"tool_result\":{\"call_id\":\"a\",\"name\":\"x\",\"content\":\"long\"}}}\n{\"compaction\":{\"keep_from\":2,\"summary\":null,\"stubs\":[{\"call_id\":\"a\",\"text\":\"[output dropped by compaction]\"}]}}\n",
        "{\"message\":{\"role\":\"user\",\"text\":\"s\",\"compacted\":{\"quoted\":[\"q\"],\"summary\":\"o\",\"unquoted_users\":4}}}\n{\"message\":{\"role\":\"assistant\",\"text\":\"b\"}}\n{\"message\":{\"role\":\"user\",\"text\":\"c\"}}\n{\"compaction\":{\"keep_from\":2,\"summary\":\"t\",\"unquoted_users\":4}}\n",
    }) ++ @import("fuzz_corpus").session_replay.*) });
}
