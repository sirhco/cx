//! Rebuilds conversation history from a session log, repairing tool calls left open by a kill.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const chat = shared.chat;
const Record = @import("record.zig").Record;

/// `repaired_tail`: how many of the last messages are repairs. Those are the ones to
/// persist; a repair placed before a later message is redone on every load instead.
pub const History = struct { messages: []chat.Message, usage: chat.Usage, records: []const UsageRecord = &.{}, repaired: usize, repaired_tail: usize = 0 };

/// One usage record with the model of the turn it belongs to; empty if the log does not say.
pub const UsageRecord = struct { model: []const u8, usage: chat.Usage };

pub const interrupted_text = "interrupted: cx has no result of this call; it may have run in part or whole";

/// Parses complete lines of `log_bytes` (a trailing partial line is ignored, unparseable
/// lines are skipped) and gives every assistant tool call with no result in the run of
/// tool messages directly after it an `.interrupted` tool message, appended after that run.
/// Everything returned is allocated in `arena` (strings are copied, never sliced from
/// `log_bytes`), so the caller may free `log_bytes` afterwards.
pub fn load(arena: std.mem.Allocator, log_bytes: []const u8) !History {
    var msgs: std.ArrayList(chat.Message) = .empty;
    var usage: chat.Usage = .{};
    var records: std.ArrayList(UsageRecord) = .empty;
    var model: []const u8 = "";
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
                // Saturating: counts come from untrusted bytes.
                usage.input_tokens +|= u.input_tokens;
                usage.output_tokens +|= u.output_tokens;
                usage.cache_read_tokens +|= u.cache_read_tokens;
                usage.cache_write_tokens +|= u.cache_write_tokens;
                try records.append(arena, .{ .model = model, .usage = u });
            },
            .turn_start => |t| model = t.model,
            else => {},
        }
    }
    var out: std.ArrayList(chat.Message) = .empty;
    var repaired: usize = 0;
    var tail: usize = 0;
    var i: usize = 0;
    while (i < msgs.items.len) : (i += 1) {
        const m = msgs.items[i];
        try out.append(arena, m);
        tail = 0;
        if (m.role != .assistant or m.tool_calls.len == 0) continue;
        // Copy the tool messages that follow, then add the missing results.
        var j = i + 1;
        while (j < msgs.items.len and msgs.items[j].role == .tool) : (j += 1) try out.append(arena, msgs.items[j]);
        for (m.tool_calls) |c| {
            var have = false;
            for (msgs.items[i + 1 .. j]) |t| if (t.tool_result) |r| {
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
    return .{ .messages = out.items, .usage = usage, .records = records.items, .repaired = repaired, .repaired_tail = tail };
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
    }) ++ @import("fuzz_corpus").session_replay.*) });
}
