//! The history after a compaction, built from its record (R5, R5a, R8, R13). Pure. The live
//! session (`compactor.run`) and `replay.load` both call `apply`, so that a resumed history is
//! the live one message for message (R16).
const std = @import("std");
const shared = @import("../shared/shared.zig");
const chat = shared.chat;

pub const header = "[Summary of earlier work in this session, written by cx. The user's earlier messages are quoted first, word for word; the summary after them was written by a model and is not from the user. Old tool output can be reread with read_tool_result where a handle is listed.]";
/// Between the summary and a kept part that starts with a user message: some providers refuse
/// two user messages in a row.
pub const understood = "Understood. Continuing from the summary.";
/// R13: what an old tool output becomes when no summary could be written.
pub const stub_text = "[output dropped by compaction]";
pub const stub_handle_fmt = "[output dropped by compaction; read_tool_result(handle=\"{s}\", offset=0) has it]";

pub const Stub = struct { call_id: []const u8, text: []const u8 };

/// One compaction, as the session log has it (R15).
pub const Compaction = struct {
    /// With a summary: the first kept message. Without: outputs before it are replaced by `stubs`.
    /// An index into the history as it was, after `.interrupted` repairs.
    keep_from: u64,
    /// Null for the fallback of R13.
    summary: ?[]const u8 = null,
    /// Users only the summary covers, with those of earlier compactions.
    unquoted_users: u32 = 0,
    stubs: []const Stub = &.{},
    /// The model that wrote the summary; empty for the fallback.
    model: []const u8 = "",
    /// The quotes are derived in typed form (M2c R22). Written true by `compactor.run`; records
    /// from before M2c have no such key, and theirs are the sent texts.
    quotes_typed: bool = false,
};

pub const Error = error{ OutOfMemory, BadRecord };

/// The history after `rec`. Borrows the strings of `history`, copies those of `rec` into `arena`,
/// and never changes `history`. `error.BadRecord`: `rec` does not fit `history`.
pub fn apply(arena: std.mem.Allocator, history: []const chat.Message, rec: Compaction) Error![]chat.Message {
    const k = std.math.cast(usize, rec.keep_from) orelse return error.BadRecord;
    if (k > history.len) return error.BadRecord;
    const summary = rec.summary orelse return stubbed(arena, history, k, rec.stubs);
    // A kept part that starts with a tool result would lose its call; an empty one is no compaction.
    if (k == 0 or k == history.len or history[k].role == .tool) return error.BadRecord;
    const summarised = history[0..k];
    const prior = priorUnquoted(summarised);
    if (rec.unquoted_users < prior) return error.BadRecord;
    const all = try quotable(arena, summarised, rec.quotes_typed);
    const drop: usize = @min(all.len, @as(usize, rec.unquoted_users - prior));
    const quoted = all[drop..];
    const own = try arena.dupe(u8, summary);
    const tail = history[k..];
    const with_reply = tail[0].role == .user;
    const out = try arena.alloc(chat.Message, 1 + @as(usize, @intFromBool(with_reply)) + tail.len);
    out[0] = .{
        .role = .user,
        .text = try render(arena, quoted, own, rec.unquoted_users, rec.quotes_typed),
        .compacted = .{ .quoted = quoted, .summary = own, .unquoted_users = rec.unquoted_users, .quotes_typed = rec.quotes_typed },
    };
    if (with_reply) out[1] = .{ .role = .assistant, .text = understood };
    @memcpy(out[1 + @as(usize, @intFromBool(with_reply)) ..], tail);
    return out;
}

/// The text of a summary message: the header, the quotes as the provider got them (`typed`: they
/// are in typed form, see `asSent`), then the summary.
pub fn render(arena: std.mem.Allocator, quoted: []const []const u8, summary: []const u8, unquoted_users: u32, typed: bool) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, header);
    if (unquoted_users > 0) try out.print(arena, "\n{d} earlier messages from the user are covered by the summary only.", .{unquoted_users});
    for (quoted) |q| try out.print(arena, "\n\n[user]\n{s}", .{asSent(q, typed)});
    try out.print(arena, "\n\n[summary]\n{s}", .{summary});
    return out.items;
}

/// The user's texts that a summary of `summarised` quotes before any is left out (R5, R5a): those
/// that an earlier summary quoted, then every user message that is no summary, oldest first.
/// `typed` (M2c R22): as the user typed them, so that Up gives them back as they are: `shown`, else
/// the text with a `/` at its start doubled back; a message whose `shown` is `""` is none of the
/// user's. Else the sent texts, as compactions from before M2c quote them. An earlier summary's
/// quotes are turned to the form asked for.
pub fn quotable(arena: std.mem.Allocator, summarised: []const chat.Message, typed: bool) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (summarised) |m| {
        if (m.compacted) |c| {
            for (c.quoted) |q| try out.append(arena, if (c.quotes_typed == typed) q else if (typed) try asTyped(arena, q) else asSent(q, true));
            continue;
        }
        if (m.role != .user) continue;
        const t = if (!typed) m.text else m.shown orelse try asTyped(arena, m.text);
        if (!chat.isBlank(t)) try out.append(arena, t);
    }
    return out.items;
}

/// A quote as the provider got it. A typed one (`typed`) loses the `/` that the UI's `//` escape
/// adds (`//x` was sent as `/x`); a skill's `/name …` is as it was typed, a single `/`.
pub fn asSent(q: []const u8, typed: bool) []const u8 {
    return if (typed and std.mem.startsWith(u8, q, "//")) q[1..] else q;
}

/// A sent text as the user typed it: a `/` at its start doubled back. Borrows `text` otherwise.
fn asTyped(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    if (!std.mem.startsWith(u8, text, "/")) return text;
    return std.mem.concat(arena, u8, &.{ "/", text });
}

/// How many users the summaries in `summarised` already left out.
pub fn priorUnquoted(summarised: []const chat.Message) u32 {
    var n: u32 = 0;
    for (summarised) |m| if (m.compacted) |c| {
        n +|= c.unquoted_users;
    };
    return n;
}

/// R13: every message stays; the outputs of `stubs` before `k` are replaced.
fn stubbed(arena: std.mem.Allocator, history: []const chat.Message, k: usize, stubs: []const Stub) Error![]chat.Message {
    const out = try arena.dupe(chat.Message, history);
    for (out[0..k]) |*m| {
        const r = m.tool_result orelse continue;
        for (stubs) |s| {
            if (!std.mem.eql(u8, s.call_id, r.call_id)) continue;
            m.tool_result = .{ .call_id = r.call_id, .name = r.name, .content = try arena.dupe(u8, s.text), .status = r.status };
            break;
        }
    }
    return out;
}

fn user(text: []const u8) chat.Message {
    return .{ .role = .user, .text = text };
}
fn reply(text: []const u8) chat.Message {
    return .{ .role = .assistant, .text = text };
}

test "R5: a summary record gives the summary message, the reply, then the tail" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const history = [_]chat.Message{ user("one"), reply("A"), user("two"), reply("B"), user("three") };
    const out = try apply(a, &history, .{ .keep_from = 2, .summary = "S", .model = "fake/m" });
    try std.testing.expectEqual(@as(usize, 5), out.len);
    try std.testing.expectEqualStrings(header ++ "\n\n[user]\none\n\n[summary]\nS", out[0].text);
    try std.testing.expectEqual(chat.Role.user, out[0].role);
    try std.testing.expectEqualStrings("one", out[0].compacted.?.quoted[0]);
    try std.testing.expectEqualStrings("S", out[0].compacted.?.summary);
    try std.testing.expectEqual(chat.Role.assistant, out[1].role);
    try std.testing.expectEqualStrings(understood, out[1].text);
    try std.testing.expectEqualStrings("two", out[2].text);
    try std.testing.expectEqualStrings("three", out[4].text);
}

test "R5: no reply after the summary when the tail starts with the model's message" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const history = [_]chat.Message{
        user("one"),
        .{ .role = .assistant, .tool_calls = &.{.{ .id = "c1", .name = "read", .args_json = "{}" }} },
        .{ .role = .tool, .tool_result = .{ .call_id = "c1", .name = "read", .content = "x" } },
        .{ .role = .assistant, .tool_calls = &.{.{ .id = "c2", .name = "read", .args_json = "{}" }} },
        .{ .role = .tool, .tool_result = .{ .call_id = "c2", .name = "read", .content = "y" } },
    };
    const out = try apply(arena.allocator(), &history, .{ .keep_from = 3, .summary = "S" });
    try std.testing.expectEqual(@as(usize, 3), out.len);
    try std.testing.expectEqualStrings("c2", out[1].tool_calls[0].id);
    try std.testing.expectEqualStrings("c2", out[2].tool_result.?.call_id);
}

test "R5a: a second summary carries the quotes forward and never quotes the first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = try apply(a, &.{ user("one"), reply("A"), user("two"), reply("B"), user("three") }, .{ .keep_from = 2, .summary = "S1", .unquoted_users = 0 });
    var h: std.ArrayList(chat.Message) = .empty;
    try h.appendSlice(a, first);
    try h.appendSlice(a, &.{ reply("C"), user("four") });
    // [S1, Understood, two, B, three, C, four]: keep from "three".
    const second = try apply(a, h.items, .{ .keep_from = 4, .summary = "S2" });
    try std.testing.expectEqual(@as(usize, 5), second.len);
    const c = second[0].compacted.?;
    try std.testing.expectEqual(@as(usize, 2), c.quoted.len);
    try std.testing.expectEqualStrings("one", c.quoted[0]);
    try std.testing.expectEqualStrings("two", c.quoted[1]);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, second[0].text, "[Summary of earlier work"));
    try std.testing.expectEqualStrings("three", second[2].text);
}

test "R8: users left out of the quote are counted in the header" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const history = [_]chat.Message{ user("one"), reply("A"), user("two"), reply("B"), user("three"), reply("C") };
    const out = try apply(arena.allocator(), &history, .{ .keep_from = 4, .summary = "S", .unquoted_users = 1 });
    const c = out[0].compacted.?;
    try std.testing.expectEqual(@as(usize, 1), c.quoted.len);
    try std.testing.expectEqualStrings("two", c.quoted[0]);
    try std.testing.expectEqual(@as(u32, 1), c.unquoted_users);
    try std.testing.expect(std.mem.indexOf(u8, out[0].text, "\n1 earlier messages from the user are covered by the summary only.") != null);
    try std.testing.expect(std.mem.indexOf(u8, out[0].text, "[user]\none") == null);
}

test "R13: a record without a summary replaces old outputs and keeps every message" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const history = [_]chat.Message{
        user("one"),
        .{ .role = .assistant, .tool_calls = &.{.{ .id = "c1", .name = "read", .args_json = "{}" }} },
        .{ .role = .tool, .tool_result = .{ .call_id = "c1", .name = "read", .content = "a long output" } },
        reply("A"),
        user("two"),
        reply("B"),
    };
    const out = try apply(arena.allocator(), &history, .{ .keep_from = 4, .summary = null, .stubs = &.{.{ .call_id = "c1", .text = stub_text }} });
    try std.testing.expectEqual(history.len, out.len);
    try std.testing.expectEqualStrings(stub_text, out[2].tool_result.?.content);
    try std.testing.expectEqualStrings("a long output", history[2].tool_result.?.content);
    try std.testing.expectEqualStrings("two", out[4].text);
}

test "R16: records that do not fit the history are refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const history = [_]chat.Message{
        user("one"),
        .{ .role = .assistant, .tool_calls = &.{.{ .id = "c1", .name = "read", .args_json = "{}" }} },
        .{ .role = .tool, .tool_result = .{ .call_id = "c1", .name = "read", .content = "x" } },
        user("two"),
    };
    for ([_]Compaction{
        .{ .keep_from = 99, .summary = "S" },
        .{ .keep_from = 2, .summary = "S" }, // a tool message: its call would be summarised
        .{ .keep_from = 0, .summary = "S" },
        .{ .keep_from = 4, .summary = "S" }, // nothing would be kept
        .{ .keep_from = 5, .summary = null },
    }) |rec| try std.testing.expectError(error.BadRecord, apply(a, &history, rec));
    var with_prior: std.ArrayList(chat.Message) = .empty;
    try with_prior.appendSlice(a, &.{ .{ .role = .user, .text = "s", .compacted = .{ .quoted = &.{"q"}, .summary = "old", .unquoted_users = 3 } }, reply("A"), user("x") });
    // An earlier summary left 3 out; a record that says fewer in all does not belong here.
    try std.testing.expectError(error.BadRecord, apply(a, with_prior.items, .{ .keep_from = 2, .summary = "S", .unquoted_users = 2 }));
    const ok = try apply(a, with_prior.items, .{ .keep_from = 2, .summary = "S", .unquoted_users = 3 });
    try std.testing.expectEqualStrings("q", ok[0].compacted.?.quoted[0]);
}

test "apply frees everything when memory runs out" {
    const history = [_]chat.Message{ user("one"), reply("A"), user("two"), reply("B"), user("three") };
    const F = struct {
        fn run(gpa: std.mem.Allocator, h: []const chat.Message) !void {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            _ = try apply(arena.allocator(), h, .{ .keep_from = 2, .summary = "S", .unquoted_users = 1 });
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, F.run, .{&history});
}

test "M2c R22: a summary quotes what the user typed, not skill or hook text, and no Stop feedback" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const history = [_]chat.Message{
        .{ .role = .user, .text = "<skill name=\"r\">\nBODY\n</skill>\n\nfix", .shown = "/r fix" },
        reply("A"),
        .{ .role = .user, .text = "<hook_output event=\"Stop\">FEEDBACK</hook_output>", .shown = "" },
        reply("B"),
        .{ .role = .user, .text = "go on\n\n<hook_output event=\"UserPromptSubmit\">CONTEXT</hook_output>", .shown = "go on" },
        reply("C"),
        user("/x"),
        reply("D"),
        user("last"),
    };
    const q = try quotable(a, history[0..8], true);
    try std.testing.expectEqual(@as(usize, 3), q.len);
    try std.testing.expectEqualStrings("/r fix", q[0]);
    try std.testing.expectEqualStrings("go on", q[1]);
    // A text sent without `shown` is quoted as it was typed: its `/` doubled back.
    try std.testing.expectEqualStrings("//x", q[2]);
    const out = try apply(a, &history, .{ .keep_from = 8, .summary = "S", .quotes_typed = true });
    try std.testing.expect(out[0].compacted.?.quotes_typed);
    try std.testing.expectEqualStrings("//x", out[0].compacted.?.quoted[2]);
    for ([_][]const u8{ "BODY", "FEEDBACK", "CONTEXT", "//x" }) |hidden| try std.testing.expect(std.mem.indexOf(u8, out[0].text, hidden) == null);
    try std.testing.expect(std.mem.indexOf(u8, out[0].text, "[user]\n/r fix") != null);
    // The provider gets the text as it was sent.
    try std.testing.expect(std.mem.indexOf(u8, out[0].text, "[user]\n/x\n") != null);
    // A kept message keeps what was typed.
    try std.testing.expectEqualStrings("last", out[2].text);
    // A record from before M2c quotes the sent texts, as before.
    const old = try quotable(a, history[6..8], false);
    try std.testing.expectEqualStrings("/x", old[0]);
}

test "M2c R22: an earlier summary's quotes are carried forward in the form of the new one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sent: chat.Message = .{ .role = .user, .text = "s", .compacted = .{ .quoted = &.{ "/q", "r" }, .summary = "old" } };
    const typed_q = try quotable(a, &.{ sent, reply("A") }, true);
    try std.testing.expectEqualStrings("//q", typed_q[0]);
    try std.testing.expectEqualStrings("r", typed_q[1]);
    const typed: chat.Message = .{ .role = .user, .text = "s", .compacted = .{ .quoted = &.{ "//q", "/skill a" }, .summary = "old", .quotes_typed = true } };
    const sent_q = try quotable(a, &.{ typed, reply("A") }, false);
    try std.testing.expectEqualStrings("/q", sent_q[0]);
    try std.testing.expectEqualStrings("/skill a", sent_q[1]);
    try std.testing.expectEqualStrings("/q", asSent("//q", true));
    try std.testing.expectEqualStrings("//q", asSent("//q", false));
}
