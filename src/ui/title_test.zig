//! M3b R12 in the UI: the title agent names a new session after its first turn.
const std = @import("std");
const runtime = @import("../runtime/runtime.zig");
const TestUi = @import("test_ui.zig").TestUi;

const gpa = std.testing.allocator;
const expect = std.testing.expect;

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

fn runTurn(t: *TestUi) !void {
    const ui = &t.ui;
    try ui.act();
    for (0..10_000) |_| {
        try ui.drain();
        if (ui.turn == null) return;
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.TurnNeverEnded;
}

fn title(t: *TestUi) ![]const u8 {
    return (try runtime.conversation.readMeta(t.arena.allocator(), std.testing.io, t.ui.conv.?.sess)).?.title;
}

fn fakeLog(t: *TestUi) ![]const u8 {
    return t.tmp.dir.readFileAlloc(std.testing.io, "fake.log", t.arena.allocator(), .limited(1 << 20));
}

const two_turns = "{\"text\":\"Done.\"}\n{\"text\":\"Again.\"}\n";
const config = "{\"model\":\"fake/m\"}";

test "M3b R12: the cleaned reply names the session once; its usage is logged and counted" {
    const t = try TestUi.initExtra(two_turns, config, &.{}, .{ .log = true, .title_script = "{\"text\":\"\\\"## Fix the login bug\\\"\\nmore\",\"usage\":{\"input_tokens\":7,\"output_tokens\":3}}\n" });
    defer t.deinit();
    try t.typed("please fix the login\r", 1);
    try runTurn(t);
    try std.testing.expectEqualStrings("Fix the login bug", try title(t));
    const log = try t.ui.conv.?.sess.logBytes(gpa);
    defer gpa.free(log);
    try expect(contains(log, "\"input_tokens\":7"));
    // The second turn of the session asks for no title.
    try t.typed("more\r", 2);
    try runTurn(t);
    const fake = try fakeLog(t);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, fake, "\"purpose\":\"title\""));
    try std.testing.expectEqualStrings("Fix the login bug", try title(t));
}

test "M3b R12, R34: an empty reply, a failure and a timeout keep the first message's title" {
    for ([_]?[]const u8{ "{\"text\":\"  \\n\"}\n", null, "{\"text\":\"Late\",\"sleep_ms\":3000}\n" }) |script| {
        const t = try TestUi.initExtra("{\"text\":\"Done.\"}\n", config, &.{}, .{ .title_script = script });
        defer t.deinit();
        t.ui.title_timeout_ms = 100;
        try t.typed("please fix the login\r", 1);
        try runTurn(t);
        try std.testing.expectEqualStrings("please fix the login", try title(t));
    }
}

test "M3b R12: \"disable\": true sends no title request" {
    const t = try TestUi.initExtra("{\"text\":\"Done.\"}\n", "{\"model\":\"fake/m\",\"agent\":{\"title\":{\"disable\":true}}}", &.{}, .{ .log = true, .title_script = "{\"text\":\"Named\"}\n" });
    defer t.deinit();
    try t.typed("please fix the login\r", 1);
    try runTurn(t);
    try std.testing.expectEqualStrings("please fix the login", try title(t));
    try expect(!contains(try fakeLog(t), "\"purpose\":\"title\""));
}
