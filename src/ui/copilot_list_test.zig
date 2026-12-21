//! ML R8, R10, R11: the terminal UI with Copilot's model list, against a loopback stand-in for
//! Copilot's base URL. The made-up token is in the temp home's plain `auth.json`.
const std = @import("std");
const runtime = @import("../runtime/runtime.zig");
const copilot_list_ui = @import("copilot_list_ui.zig");
const picker = @import("picker.zig");
const App = @import("app.zig").App;
const TestUi = @import("test_ui.zig").TestUi;
const cl = runtime.copilot_list;
const T = std.testing;

const signed_in = [_][2][]const u8{.{ "home/auth.json", cl.test_auth_json }};

fn item(items: []const picker.Item, label: []const u8) ?picker.Item {
    for (items) |i| if (std.mem.eql(u8, i.label, label)) return i;
    return null;
}

fn listed(refs: []const []const u8, ref: []const u8) bool {
    for (refs) |r| if (std.mem.eql(u8, r, ref)) return true;
    return false;
}

/// Finished rows that start like the R11 line; each must be dim. The start fits any width, so a
/// line that wraps counts once.
fn noteRows(app: *const App) !usize {
    var n: usize = 0;
    for (app.finished.items) |r| {
        if (r.spans.len == 0 or !std.mem.startsWith(u8, r.spans[0].text, "could not get your Copilot")) continue;
        try T.expect(r.spans[0].style.fg == .gray);
        n += 1;
    }
    return n;
}

/// The text of every finished row, rows joined by a space and runs of spaces made one, so a
/// wrapped line reads as it was written.
fn finishedText(a: std.mem.Allocator, app: *const App) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (app.finished.items) |r| {
        // A wrapped row may already end in its space.
        if (out.items.len == 0 or out.items[out.items.len - 1] != ' ') try out.append(a, ' ');
        for (r.spans) |s| for (s.text) |c| {
            if (c == ' ' and out.items[out.items.len - 1] == ' ') continue;
            try out.append(a, c);
        };
    }
    return out.items;
}

test "ML R10: once Copilot's list is in, /model lists its models in place of the built-in Copilot rows" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const server = try cl.TestServer.start(T.allocator, T.io, try cl.response(a, "200 OK", cl.test_reply_body), false);
    defer server.deinit();
    const t = try TestUi.initExtra("", try server.config(a), &signed_in, .{});
    defer t.deinit();
    // Loading listed the built-in rows: Copilot has a credential.
    try T.expect(listed(t.ui.app.catalog.?, "copilot/claude-sonnet-5"));
    try t.waitCopilotList(5000);
    try t.typed("/model\r", 1);
    const items = t.ui.app.list.?.picker.items;
    try T.expectEqual(@as(usize, 3), items.len);
    try T.expectEqualStrings("fake/m", items[0].label);
    try T.expectEqualStrings("copilot/gpt-4.1", items[1].label);
    try T.expectEqualStrings("64.0k context", items[1].detail);
    try T.expectEqualStrings("copilot/o9-copilot-only", items[2].label);
    try T.expectEqualStrings("from Copilot", items[2].detail);
    try T.expect(item(items, "copilot/claude-sonnet-5") == null);
    try T.expectEqual(@as(u32, 1), server.requests.load(.acquire));
    try T.expectEqual(@as(usize, 0), try noteRows(&t.ui.app));
}

test "ML R10: a /model list that is open when Copilot's list comes is rebuilt, with its filter and chosen row" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const server = try cl.TestServer.start(T.allocator, T.io, try cl.response(a, "200 OK", cl.test_reply_body), true);
    defer server.deinit();
    const t = try TestUi.initExtra("", try server.config(a), &signed_in, .{ .settle_copilot = false });
    defer t.deinit();
    try t.typed("/model\r", 1);
    try t.typed("4.1", 1);
    {
        const p = &t.ui.app.list.?.picker;
        try T.expect(item(p.items, "copilot/claude-sonnet-5") != null);
        try T.expectEqualStrings("copilot/gpt-4.1", p.selectedLabel().?);
    }
    server.open();
    try t.waitCopilotList(5000);
    const l = &t.ui.app.list.?;
    try T.expect(l.of == .models);
    try T.expectEqualStrings("4.1", l.picker.filter.items);
    try T.expect(item(l.picker.items, "copilot/o9-copilot-only") != null);
    try T.expect(item(l.picker.items, "copilot/claude-sonnet-5") == null);
    try T.expectEqualStrings("copilot/gpt-4.1", l.picker.selectedLabel().?);
    try T.expectEqualStrings("64.0k context", item(l.picker.items, "copilot/gpt-4.1").?.detail);
    // Another row may be the chosen one now: Enter waits for a frame that shows it.
    try T.expect(!l.seen);
}

test "ML R11: HTTP 403, an empty list and no answer each print one dim line and keep the built-in Copilot rows" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { reply: ?[]const u8, deadline_ms: ?u32, reason: []const u8 };
    const cases = [_]Case{
        .{ .reply = try cl.response(a, "403 Forbidden", "{\"message\":\"not for this account\"}"), .deadline_ms = null, .reason = "HTTP 403" },
        .{ .reply = try cl.response(a, "200 OK", "{\"data\":[]}"), .deadline_ms = null, .reason = "no models" },
        .{ .reply = null, .deadline_ms = 200, .reason = "timed out" },
    };
    for (cases) |c| {
        const server = try cl.TestServer.start(T.allocator, T.io, c.reply, false);
        defer server.deinit();
        const t = try TestUi.initExtra("", try server.config(a), &signed_in, .{ .copilot_deadline_ms = c.deadline_ms });
        defer t.deinit();
        try t.waitCopilotList(5000);
        // Once only, however often the loop looks.
        try copilot_list_ui.pollCopilotList(&t.ui);
        try copilot_list_ui.pollCopilotList(&t.ui);
        const line = try std.fmt.allocPrint(a, copilot_list_ui.note_fmt, .{c.reason});
        try T.expectEqual(@as(usize, 1), try noteRows(&t.ui.app));
        try T.expect(std.mem.indexOf(u8, try finishedText(a, &t.ui.app), line) != null);
        try t.typed("/model\r", 1);
        try T.expect(item(t.ui.app.list.?.picker.items, "copilot/claude-sonnet-5") != null);
    }
}

test "ML R8: without a Copilot credential no request is sent and no line is printed" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const server = try cl.TestServer.start(T.allocator, T.io, try cl.response(a, "200 OK", cl.test_reply_body), false);
    defer server.deinit();
    const t = try TestUi.initExtra("", try server.config(a), &.{}, .{});
    defer t.deinit();
    try t.waitCopilotList(5000);
    try T.expect(t.ui.rt.?.copilotList() == .none);
    try T.expectEqual(@as(u32, 0), server.requests.load(.acquire));
    try T.expectEqual(@as(usize, 0), try noteRows(&t.ui.app));
}
