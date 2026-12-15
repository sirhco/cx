//! Compaction end to end (M2b): automatic in the UI, `/compact`, Esc, and an overflow headless.
const std = @import("std");
const H = @import("harness.zig");
const ui = @import("ui.zig");
const term = @import("term.zig");

const expect = std.testing.expect;

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

/// Until `text` is in the scrollback and on the screen `n` times; then checks it is not more.
fn seeTimes(t: *term.Term, text: []const u8, n: usize) !void {
    const end = term.nowMs() + 10_000;
    while (true) {
        const before = t.painted();
        const s = try t.all();
        const got = std.mem.count(u8, s, text);
        std.testing.allocator.free(s);
        if (got >= n or term.nowMs() > end) return t.count(text, n);
        try t.repaint(before);
    }
}

/// The fake log's line of the last request whose last user message is `last_user`.
fn requestOf(fake: []const u8, last_user: []const u8) ![]const u8 {
    var buf: [256]u8 = undefined;
    const key = try std.fmt.bufPrint(&buf, "\"last_user\":\"{s}\"", .{last_user});
    var found: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, fake, '\n');
    while (lines.next()) |l| if (contains(l, key)) {
        found = l;
    };
    return found orelse error.NoSuchRequest;
}

fn messagesOf(line: []const u8) !usize {
    const at = std.mem.indexOf(u8, line, "\"messages\":") orelse return error.NoMessages;
    const rest = line[at + "\"messages\":".len ..];
    return std.fmt.parseInt(usize, rest[0..std.mem.indexOfScalar(u8, rest, ',').?], 10);
}

const usage = ",\"usage\":{\"input_tokens\":25000,\"output_tokens\":10}";

test "R1, R18, R21: a turn compacts first, with its spinner and line, and the footer drops" {
    const p = try H.Project.init(
        "{\"text\":\"A\"" ++ usage ++ "}\n" ++
            "{\"text\":\"B\"" ++ usage ++ "}\n" ++
            "{\"sleep_ms\":1500,\"text\":\"S\"}\n" ++
            "{\"text\":\"C\"}\n",
    );
    defer p.deinit();
    try p.env.put("CX_CONFIG_CONTENT", "{\"model\":\"fake/m\",\"compaction\":{\"max_tokens\":20000}}");
    const t = try ui.open(p, &.{});
    defer t.deinit();
    try t.send("one\r");
    try ui.idle(t);
    try t.send("two\r");
    try ui.idle(t);
    try t.see("context 19%");
    try t.send("three\r");
    try t.see("compacting…");
    try t.see("compacted: 25k → ");
    try t.see("(summary by m)");
    try ui.idle(t);
    try t.gone("context 19%");
    try ui.quit(t);
    try expect(contains(try p.sessionLog(), "{\"compaction\":{\"keep_from\":2,\"summary\":\"S\""));
    // What the first step after the compaction sent. The log cuts each message at 200 bytes, so
    // the quote block inside the summary message is out of sight: "one", the only message that is
    // summarised, is seen in the summary request, and "two" and "three" word for word in the step.
    const fake = try p.fakeLog();
    const summary_req = try requestOf(fake, "Summarise the part of a coding session below for the assistant that continues it.\\n\\nConversation:\\n\\n[user]\\none\\n\\n[assistant]\\nA\\n\\n");
    try expect(contains(summary_req, "\"messages\":1"));
    const step = try requestOf(fake, "three");
    try std.testing.expectEqual(@as(usize, 5), try messagesOf(step));
    try expect(contains(step, "\"history\":[{\"role\":\"user\",\"text\":\"[Summary of earlier work in this session"));
    try expect(contains(step, "{\"role\":\"user\",\"text\":\"two\"},{\"role\":\"assistant\",\"text\":\"B\"},{\"role\":\"user\",\"text\":\"three\"}]"));
}

test "R2, R7, R14: /compact between turns, refused during one, nothing twice, and Esc" {
    const p = try H.Project.init(
        "{\"text\":\"reply-a\"}\n{\"text\":\"reply-b\"}\n{\"text\":\"reply-c\"}\n" ++
            "{\"sleep_ms\":2000,\"text\":\"reply-d\"}\n" ++
            "{\"text\":\"S\"}\n" ++
            "{\"text\":\"reply-e\"}\n" ++
            "{\"sleep_ms\":30000,\"text\":\"never\"}\n" ++
            "{\"text\":\"reply-f\"}\n",
    );
    defer p.deinit();
    try p.env.put("CX_CONFIG_CONTENT", "{\"model\":\"fake/m\",\"compaction\":{\"auto\":false}}");
    const t = try ui.open(p, &.{});
    defer t.deinit();
    try t.send("/compact\r");
    try t.see("nothing to compact yet");
    for ([_][2][]const u8{ .{ "one\r", "reply-a" }, .{ "two\r", "reply-b" }, .{ "three\r", "reply-c" } }) |m| {
        try t.send(m[0]);
        try t.see(m[1]); // the reply is on the screen: the turn has run
        try ui.idle(t);
    }
    try t.send("four\r");
    try t.send("/compact\r");
    try t.see("not while a turn runs; Esc stops it");
    try t.see("reply-d");
    try ui.idle(t);
    try t.send("\x03"); // clears the refused command
    try t.send("/compact the parser\r");
    try t.see("compacted: ");
    try ui.idle(t);
    try expect(contains(try p.fakeLog(), "Focus: the parser"));
    try t.send("/compact\r");
    // The first note is still in the scrollback, so `see` would pass at once: wait for a second.
    try seeTimes(t, "nothing to compact yet", 2);
    try t.send("five\r");
    try t.see("reply-e"); // the reply is on the screen: the turn has run
    try ui.idle(t);
    try t.send("/compact\r");
    try t.see("compacting…");
    try t.send("\x1b");
    try t.see("cancelled");
    // The history is as it was: the next request has the two messages (reply, prompt) more than "five" had.
    try t.send("six\r");
    try t.see("reply-f");
    try ui.idle(t);
    try ui.quit(t);
    const fake = try p.fakeLog();
    try std.testing.expectEqual(try messagesOf(try requestOf(fake, "five")) + 2, try messagesOf(try requestOf(fake, "six")));
    const log = try p.sessionLog();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, log, "{\"compaction\":"));
    try std.testing.expectEqual(@as(usize, 6), std.mem.count(u8, log, "{\"turn_start\":"));
}

test "R3, R16: headless, an overflow is compacted and the step sent again; a resumed session goes on from the summary" {
    const p = try H.Project.init(
        "{\"text\":\"A\"}\n{\"text\":\"B\"}\n" ++
            "{\"fail\":{\"status\":400,\"body\":\"prompt is too long\"}}\n" ++
            "{\"text\":\"S\"}\n{\"text\":\"C\"}\n{\"text\":\"D\"}\n",
    );
    defer p.deinit();
    try std.testing.expectEqual(@as(u8, 0), (try p.run(&.{ "ask", "one" }, null)).code);
    try std.testing.expectEqual(@as(u8, 0), (try p.run(&.{ "ask", "-c", "two" }, null)).code);
    const r = try p.run(&.{ "ask", "-c", "three" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try expect(contains(r.stdout, "C"));
    try expect(!contains(r.stderr, "too long"));
    try expect(contains(try p.sessionLog(), "{\"compaction\":"));
    try std.testing.expectEqual(@as(u8, 0), (try p.run(&.{ "ask", "-c", "four" }, null)).code);
    // The last request: the summary, the reply after it, two, B, three, C, four.
    const fake = try p.fakeLog();
    const last_line = fake[(std.mem.lastIndexOfScalar(u8, std.mem.trimEnd(u8, fake, "\n"), '\n') orelse 0)..];
    try expect(contains(last_line, "\"messages\":7"));
    try expect(contains(last_line, "\"history\":[{\"role\":\"user\",\"text\":\"[Summary of earlier work in this session"));
    // The live session's request right after the compaction (the step sent again) is a prefix of
    // the resumed one, message for message: the resumed session rebuilds the same history.
    var live: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, fake, '\n');
    while (lines.next()) |l| {
        if (contains(l, "\"last_user\":\"three\"") and contains(l, "[Summary of earlier work")) live = l;
    }
    const hist = "\"history\":[";
    const live_hist = live.?[std.mem.indexOf(u8, live.?, hist).?..];
    const resumed_hist = last_line[std.mem.indexOf(u8, last_line, hist).?..];
    const live_prefix = std.mem.trimEnd(u8, live_hist, "]}");
    try expect(live_prefix.len > hist.len);
    try expect(std.mem.startsWith(u8, resumed_hist, live_prefix));
    try std.testing.expectEqual(@as(usize, 5), try messagesOf(live.?));
    try expect(contains(last_line, "{\"role\":\"user\",\"text\":\"two\"}"));
}
