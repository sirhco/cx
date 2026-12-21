//! M3b R5, R9, R10, R13 in the UI: `--agent`, `/agent`, the footer and the restored agent.
const std = @import("std");
const runtime = @import("../runtime/runtime.zig");
const test_ui = @import("test_ui.zig");
const TestUi = test_ui.TestUi;
const Harness = test_ui.Harness;

const gpa = std.testing.allocator;
const expect = std.testing.expect;

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

/// Carries out what was typed and waits until the turn has ended.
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

/// The agent in the open session's meta.
fn metaAgent(t: *TestUi) ![]const u8 {
    const meta = (try runtime.conversation.readMeta(t.arena.allocator(), std.testing.io, t.ui.conv.?.sess)).?;
    return meta.agent;
}

const write_script = "{\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"x.txt\",\"content\":\"x\"}}]}\n{\"text\":\"ok\"}\n";
const rev_config = "{\"model\":\"fake/m\",\"agent\":{\"rev\":{\"description\":\"Reviews\",\"mode\":\"primary\",\"model\":\"fake/other\"}}}";

test "M3b R6, R9, R10: --agent plan: the footer, a refused write, and the meta" {
    const t = try TestUi.initExtra(write_script, "{\"model\":\"fake/m\"}", &.{}, .{ .agent = "plan" });
    defer t.deinit();
    const ui = &t.ui;
    try std.testing.expectEqualStrings("plan", ui.app.agent);
    try t.typed("write it\r", 1);
    try runTurn(t);
    try ui.paint();
    // The agent is in the model's colour, the mode after it in another.
    const out = try t.written();
    try expect(contains(out, "fake/m · plan\x1b[0;90m · ask"));
    try std.testing.expectError(error.FileNotFound, t.tmp.dir.access(std.testing.io, "repo/x.txt", .{}));
    const log = try ui.conv.?.sess.logBytes(gpa);
    defer gpa.free(log);
    try expect(contains(log, "tool 'write' is not available to agent plan"));
    try std.testing.expectEqualStrings("plan", try metaAgent(t));
}

test "M3b R9, R13: /agent lists, refuses in red, and chooses; an agent's model comes with it" {
    const t = try TestUi.initExtra("", rev_config, &.{}, .{});
    defer t.deinit();
    const ui = &t.ui;
    try std.testing.expectEqualStrings("build", ui.app.agent);
    try t.typed("/agent\r", 1);
    try ui.act();
    try expect(ui.app.list.?.of == .agents);
    const items = ui.app.list.?.picker.items;
    try std.testing.expectEqual(@as(usize, 3), items.len);
    for (items, [_][]const u8{ "build", "plan", "rev" }) |it, n| try std.testing.expectEqualStrings(n, it.label);
    try t.typed("\x03", 2); // closes the list
    for ([_][]const u8{ "explore", "compaction", "nope" }) |name| {
        var buf: [64]u8 = undefined;
        try t.typed(try std.fmt.bufPrint(&buf, "/agent {s}\r", .{name}), 3);
        try ui.act();
        try ui.paint();
        try expect(contains(try t.written(), try std.fmt.bufPrint(&buf, "no primary agent named \"{s}\"", .{name})));
        try std.testing.expectEqualStrings("build", ui.app.agent);
    }
    try t.typed("/agent rev\r", 4);
    try ui.act();
    try std.testing.expectEqualStrings("rev", ui.app.agent);
    try std.testing.expectEqualStrings("fake/other", ui.app.model.?);
    // From the list: it opens at rev; one row up is plan, which keeps the model.
    try t.typed("/agent\r", 5);
    try ui.act();
    try std.testing.expectEqual(@as(usize, 2), ui.app.list.?.picker.selected);
    try ui.paint(); // Enter takes only a row that a frame showed
    _ = try t.written();
    try t.typed("\x1b[A", 6);
    try ui.paint(); // a move shows the list again before Enter takes a row
    _ = try t.written();
    try t.typed("\r", 7);
    try ui.act();
    try std.testing.expectEqualStrings("plan", ui.app.agent);
    try std.testing.expectEqualStrings("fake/other", ui.app.model.?);
}

test "M3b R9: with --model, an agent's model does not replace it" {
    const t = try TestUi.initExtra("", rev_config, &.{}, .{ .model = "fake/m" });
    defer t.deinit();
    try t.typed("/agent rev\r", 1);
    try t.ui.act();
    try std.testing.expectEqualStrings("rev", t.ui.app.agent);
    try std.testing.expectEqualStrings("fake/m", t.ui.app.model.?);
}

test "M3b R10: /resume brings back the session's agent" {
    const t = try TestUi.initExtra("{\"text\":\"Done.\"}\n", "{\"model\":\"fake/m\"}", &.{}, .{ .agent = "plan" });
    defer t.deinit();
    const ui = &t.ui;
    try t.typed("hi\r", 1);
    try runTurn(t);
    const id = try gpa.dupe(u8, ui.conv.?.sess.id);
    defer gpa.free(id);
    try t.typed("/agent build\r", 2);
    try ui.act();
    try t.typed("/clear\r", 3);
    try ui.act();
    try std.testing.expectEqualStrings("build", ui.app.agent);
    try ui.app.actions.append(gpa, .{ .open_session = try gpa.dupe(u8, id) });
    try ui.act();
    try std.testing.expectEqualStrings(id, ui.conv.?.sess.id);
    try std.testing.expectEqualStrings("plan", ui.app.agent);
}

test "M3b R5, R9: skipped files and a default_agent that cannot be used are said at start" {
    const t = try TestUi.initExtra("", "{\"model\":\"fake/m\",\"default_agent\":\"general\"}", &.{.{ "home/agents/bad.md", "---\ndescription: Bad\nmode: boss\n---\n" }}, .{});
    defer t.deinit();
    try t.ui.paint();
    const out = try t.written();
    try expect(contains(out, "agent bad in ~/.cx/agents/bad.md skipped: "));
    try expect(contains(out, "agent \"general\" is not available; using build"));
    try std.testing.expectEqualStrings("build", t.ui.app.agent);
}

test "M3b R9: an --agent that cannot be the primary one is refused in red; build runs" {
    const t = try TestUi.initExtra("", "{\"model\":\"fake/m\"}", &.{}, .{ .agent = "explore" });
    defer t.deinit();
    try t.ui.paint();
    try expect(contains(try t.written(), "no primary agent named \"explore\"; /agent lists them"));
    try std.testing.expectEqualStrings("build", t.ui.app.agent);
}

test "M3b R9: /agent waits for loading and for the turn" {
    var h = Harness.init();
    defer h.deinit();
    try h.typed("/agent plan\r");
    try h.has("cx is still loading");
    try h.typed("\x15"); // the refused line stays in the editor
    try h.app.loaded("fake/m", h.now);
    try h.typed("go\r");
    try h.sent("go");
    try h.typed("/agent plan\r");
    try h.has("not while a turn runs");
    try std.testing.expectEqual(null, h.action());
}

/// C1 R10: `rev` with model `fake/m2` (the file's `rev_config` gives it `fake/other`).
const rev_m2_config = "{\"model\":\"fake/m\",\"agent\":{\"rev\":{\"description\":\"Reviews\",\"mode\":\"primary\",\"model\":\"fake/m2\"}}}";

test "C1 R10: cx -c --agent starts on the agent's model unless --model; without --agent, or a refused one, on the session's" {
    const Case = struct { agent: ?[]const u8, model: ?[]const u8, want: []const u8 };
    for ([_]Case{
        .{ .agent = "rev", .model = null, .want = "fake/m2" },
        .{ .agent = "rev", .model = "fake/m3", .want = "fake/m3" },
        .{ .agent = null, .model = null, .want = "fake/m1" },
        .{ .agent = "explore", .model = null, .want = "fake/m1" },
    }) |c| {
        const t = try TestUi.initExtra("", rev_m2_config, &.{}, .{ .agent = c.agent, .model = c.model, .cont = true, .session_model = "fake/m1" });
        defer t.deinit();
        try expect(t.ui.conv != null);
        try std.testing.expectEqualStrings(c.want, t.ui.app.model.?);
    }
}
