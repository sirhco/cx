//! `session/load`'s replay (M3c R4): the stored history as the `session/update`s a live turn sent.
//! Ids are `<turn>-<call id>`, turns counted as `sessions.userTurns` counts them.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const wire = @import("wire.zig");
const kinds = @import("kinds.zig");
const server = @import("server.zig");
const surface = @import("surface.zig");
const chat = shared.chat;

fn notify(out: *server.Out, a: std.mem.Allocator, session_id: []const u8, u: anytype) error{OutOfMemory}!void {
    try out.notify(a, "session/update", try wire.update(a, session_id, u));
}

/// R4: user text (`shown` where it is set) as `user_message_chunk`, reasoning and text as chunks,
/// each call as `tool_call` and its result as the final `tool_call_update`, output capped as live.
/// Left out: compaction summaries, and user messages whose `shown` is `""`.
pub fn send(out: *server.Out, a: std.mem.Allocator, session_id: []const u8, history: []const chat.Message, cwd: []const u8) error{OutOfMemory}!void {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    var turn: u32 = 0;
    for (history) |m| {
        _ = scratch.reset(.retain_capacity);
        const s = scratch.allocator();
        switch (m.role) {
            .user => {
                if (m.compacted != null) continue;
                turn += 1;
                const shown = m.shown orelse m.text;
                if (shown.len > 0) try notify(out, s, session_id, wire.chunk(.user_message_chunk, shown));
            },
            .assistant => {
                if (m.reasoning.len > 0) try notify(out, s, session_id, wire.chunk(.agent_thought_chunk, m.reasoning));
                if (m.text.len > 0) try notify(out, s, session_id, wire.chunk(.agent_message_chunk, m.text));
                for (m.tool_calls) |c| try notify(out, s, session_id, wire.ToolCall{
                    .toolCallId = try std.fmt.allocPrint(s, "{d}-{s}", .{ turn, c.id }),
                    .title = try kinds.title(s, c.name, c.args_json),
                    .kind = kinds.kind(c.name),
                    .locations = try kinds.locations(s, c.name, c.args_json, cwd),
                });
            },
            .tool => if (m.tool_result) |r| try notify(out, s, session_id, wire.ToolUpdate{
                .toolCallId = try std.fmt.allocPrint(s, "{d}-{s}", .{ turn, r.call_id }),
                .status = if (r.status == .ok) .completed else .failed,
                .content = &.{.text(kinds.cut(r.content, surface.max_output_bytes))},
            }),
        }
    }
}

const T = std.testing;

test "M3c R4: replay sends user, thought, text, calls and results; summaries and hidden feedback are left out" {
    var w: std.Io.Writer.Allocating = .init(T.allocator);
    defer w.deinit();
    var out: server.Out = .init(T.io, &w.writer);
    const history = [_]chat.Message{
        .{ .role = .user, .text = "<skill name=\"pdf\">…</skill>\n\nfill", .shown = "/pdf fill" },
        .{ .role = .assistant, .reasoning = "think", .text = "ok", .tool_calls = &.{.{ .id = "c", .name = "read", .args_json = "{\"path\":\"a\"}" }} },
        .{ .role = .tool, .tool_result = .{ .call_id = "c", .name = "read", .content = "A", .status = .ok } },
        .{ .role = .user, .text = "summary", .compacted = .{} },
        .{ .role = .user, .text = "stop hook said", .shown = "" },
        .{ .role = .user, .text = "again" },
        .{ .role = .assistant, .tool_calls = &.{.{ .id = "d", .name = "shell", .args_json = "{}" }} },
        .{ .role = .tool, .tool_result = .{ .call_id = "d", .name = "shell", .content = "no", .status = .denied } },
    };
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try send(&out, a, "s", &history, "/p");
    var kinds_seen: std.ArrayList([]const u8) = .empty;
    var ids: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, w.written(), "\n"), '\n');
    while (lines.next()) |l| {
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, l, .{});
        const u = v.object.get("params").?.object.get("update").?.object;
        try kinds_seen.append(a, u.get("sessionUpdate").?.string);
        if (u.get("toolCallId")) |id| try ids.append(a, id.string);
        if (std.mem.eql(u8, u.get("sessionUpdate").?.string, "user_message_chunk")) {
            const t = u.get("content").?.object.get("text").?.string;
            try T.expect(std.mem.eql(u8, t, "/pdf fill") or std.mem.eql(u8, t, "again"));
        }
    }
    const want = [_][]const u8{ "user_message_chunk", "agent_thought_chunk", "agent_message_chunk", "tool_call", "tool_call_update", "user_message_chunk", "tool_call", "tool_call_update" };
    try T.expectEqual(want.len, kinds_seen.items.len);
    for (want, kinds_seen.items) |x, y| try T.expectEqualStrings(x, y);
    try T.expectEqualStrings("1-c", ids.items[0]);
    try T.expectEqualStrings("1-c", ids.items[1]);
    // The summary is not a turn; the hidden feedback is (as live `turn_no` counts it).
    try T.expectEqualStrings("3-d", ids.items[2]);
    try T.expect(std.mem.indexOf(u8, w.written(), "\"status\":\"failed\"") != null);
}
