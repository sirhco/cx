//! What a compaction summarises and what it keeps (R5–R8, R5a). Pure.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const session = @import("../session/session.zig");
const chat = shared.chat;
const compact_apply = session.compact_apply;

pub const Some = struct {
    /// The first kept message; history[0..keep_from] is summarised.
    keep_from: usize,
    /// What the summary message quotes, oldest first, after R8, as the user typed it (M2c R22).
    quoted: []const []const u8,
    /// Users only the summary covers, with those of earlier summaries.
    unquoted_users: u32,
    /// The summary of the latest earlier compaction in the summarised part, or "".
    previous: []const u8,
};

pub const Plan = union(enum) { nothing, some: Some };

/// What to summarise of `history` for a limit of `lim` tokens. Allocates in `arena`; the
/// result borrows the strings of `history`.
pub fn plan(arena: std.mem.Allocator, history: []const chat.Message, lim: u64) error{OutOfMemory}!Plan {
    if (history.len == 0) return .nothing;
    const quarter = lim / 4;
    // suffix[i]: bytes of history[i..].
    const suffix = try arena.alloc(u64, history.len + 1);
    suffix[history.len] = 0;
    var i = history.len;
    while (i > 0) {
        i -= 1;
        suffix[i] = suffix[i + 1] +| chat.messageBytes(history[i]);
    }
    const k = keepFrom(history, suffix, quarter);
    if (k == 0) return .nothing;
    const summarised = history[0..k];
    if (!hasWork(summarised)) return .nothing;

    // In the form the record says (`quotes_typed`, written by `run`), so `apply` drops the same.
    const all = try compact_apply.quotable(arena, summarised, true);
    var quoted_bytes: u64 = 0;
    for (all) |q| quoted_bytes +|= q.len;
    var drop: usize = 0;
    while (drop < all.len and quoted_bytes / 4 > quarter) : (drop += 1) quoted_bytes -= all[drop].len;
    var previous: []const u8 = "";
    for (summarised) |m| if (m.compacted) |c| {
        previous = c.summary;
    };
    return .{ .some = .{
        .keep_from = k,
        .quoted = all[drop..],
        .unquoted_users = compact_apply.priorUnquoted(summarised) +| @as(u32, @intCast(@min(drop, std.math.maxInt(u32)))),
        .previous = previous,
    } };
}

/// R6. A turn starts at a user message; a step boundary is just before an assistant message.
fn keepFrom(history: []const chat.Message, suffix: []const u64, quarter: u64) usize {
    const fits = struct {
        fn f(s: []const u64, at: usize, q: u64) bool {
            return s[at] / 4 <= q;
        }
    }.f;
    var last_user: ?usize = null;
    var second_user: ?usize = null;
    for (history, 0..) |m, idx| if (m.role == .user) {
        second_user = last_user;
        last_user = idx;
    };
    if (second_user) |s2| if (fits(suffix, s2, quarter)) return s2;
    const s1 = last_user orelse 0;
    if (fits(suffix, s1, quarter)) return s1;
    var last_step: ?usize = null;
    var j = s1 + 1;
    while (j < history.len) : (j += 1) {
        if (history[j].role != .assistant) continue;
        if (fits(suffix, j, quarter)) return j;
        last_step = j;
    }
    return last_step orelse s1;
}

/// R7: whether `summarised` holds a model's message or a tool output other than the reply after
/// an earlier summary.
fn hasWork(summarised: []const chat.Message) bool {
    for (summarised) |m| switch (m.role) {
        .tool => return true,
        .assistant => if (m.tool_calls.len > 0 or !std.mem.eql(u8, m.text, compact_apply.understood)) return true,
        else => {},
    };
    return false;
}

fn user(text: []const u8) chat.Message {
    return .{ .role = .user, .text = text };
}
fn reply(text: []const u8) chat.Message {
    return .{ .role = .assistant, .text = text };
}
fn call(comptime id: []const u8) chat.Message {
    return .{ .role = .assistant, .tool_calls = &.{.{ .id = id, .name = "read", .args_json = "{}" }} };
}
fn result(id: []const u8, content: []const u8) chat.Message {
    return .{ .role = .tool, .tool_result = .{ .call_id = id, .name = "read", .content = content } };
}

fn some(p: Plan) !Some {
    return switch (p) {
        .some => |s| s,
        .nothing => error.TestExpectedSome,
    };
}

// A limit of 400 tokens: the tail and the quotes may hold 100 tokens, 400 bytes.
const tlim = 400;

test "R6: the last 2 turns are kept when they fit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const s = try some(try plan(arena.allocator(), &.{ user("one"), reply("A"), user("two"), reply("B"), user("three"), reply("C") }, tlim));
    try std.testing.expectEqual(@as(usize, 2), s.keep_from);
    try std.testing.expectEqual(@as(usize, 1), s.quoted.len);
    try std.testing.expectEqualStrings("one", s.quoted[0]);
    try std.testing.expectEqual(@as(u32, 0), s.unquoted_users);
    try std.testing.expectEqualStrings("", s.previous);
}

test "R6: else the last turn" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const s = try some(try plan(arena.allocator(), &.{ user("one"), reply("A"), user("two"), reply(shared.text.repeat("x", 500)), user("three"), reply("C") }, tlim));
    try std.testing.expectEqual(@as(usize, 4), s.keep_from);
    try std.testing.expectEqual(@as(usize, 2), s.quoted.len);
}

test "R6: else the earliest step boundary of the last turn that fits, never between a call and its result" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const s = try some(try plan(arena.allocator(), &.{ user("go"), call("c1"), result("c1", shared.text.repeat("x", 600)), call("c2"), result("c2", shared.text.repeat("y", 40)), reply("done") }, tlim));
    try std.testing.expectEqual(@as(usize, 3), s.keep_from);
    try std.testing.expectEqualStrings("go", s.quoted[0]);
}

test "R6: else the last step" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const s = try some(try plan(arena.allocator(), &.{ user("go"), call("c1"), result("c1", shared.text.repeat("x", 600)), reply(shared.text.repeat("z", 500)) }, tlim));
    try std.testing.expectEqual(@as(usize, 3), s.keep_from);
}

test "R7: nothing to summarise" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const summary: chat.Message = .{ .role = .user, .text = shared.text.repeat("s", 2000), .compacted = .{ .quoted = &.{"q"}, .summary = "old" } };
    for ([_][]const chat.Message{
        &.{},
        &.{user("one")},
        &.{ user("one"), reply("A"), user("two"), reply("B") }, // both turns are kept
        &.{ user(shared.text.repeat("u", 2000)), user("two"), reply("B") },
        &.{ summary, reply(compact_apply.understood), user("two"), reply("B") },
    }) |h| try std.testing.expectEqual(Plan.nothing, try plan(a, h, tlim));
}

test "R8: the oldest quotes are left out when they are over a quarter of the limit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const s = try some(try plan(arena.allocator(), &.{ user(shared.text.repeat("a", 300)), reply("A"), user(shared.text.repeat("b", 300)), reply(shared.text.repeat("B", 200)), user("three"), reply("C") }, tlim));
    try std.testing.expectEqual(@as(usize, 4), s.keep_from);
    try std.testing.expectEqual(@as(usize, 1), s.quoted.len);
    try std.testing.expectEqual(@as(u8, 'b'), s.quoted[0][0]);
    try std.testing.expectEqual(@as(u32, 1), s.unquoted_users);
}

test "R5a: an earlier summary's quotes come first, its summary is the previous one, and the counts add up" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const earlier: chat.Message = .{ .role = .user, .text = "rendered", .compacted = .{ .quoted = &.{"q"}, .summary = "old", .unquoted_users = 2 } };
    const s = try some(try plan(arena.allocator(), &.{ earlier, reply(compact_apply.understood), user("two"), reply("B"), user("three"), reply("C"), user("four"), reply("D") }, tlim));
    try std.testing.expectEqual(@as(usize, 4), s.keep_from);
    try std.testing.expectEqual(@as(usize, 2), s.quoted.len);
    try std.testing.expectEqualStrings("q", s.quoted[0]);
    try std.testing.expectEqualStrings("two", s.quoted[1]);
    try std.testing.expectEqual(@as(u32, 2), s.unquoted_users);
    try std.testing.expectEqualStrings("old", s.previous);
}

test "M2c R22: the quotes a plan counts are what the user typed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const skill: chat.Message = .{ .role = .user, .text = "<skill name=\"review\">\nBODY\n</skill>\n\nfix it", .shown = "/review fix it" };
    const s = try some(try plan(arena.allocator(), &.{ skill, reply("A"), user("/x"), reply("B"), user("three"), reply("C"), user("four"), reply("D") }, tlim));
    // The last two turns are kept; the first two are summarised.
    try std.testing.expectEqual(@as(usize, 4), s.keep_from);
    try std.testing.expectEqual(@as(usize, 2), s.quoted.len);
    try std.testing.expectEqualStrings("/review fix it", s.quoted[0]);
    try std.testing.expectEqualStrings("//x", s.quoted[1]);
}

test "plan frees everything when memory runs out" {
    const F = struct {
        fn run(gpa: std.mem.Allocator) !void {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            _ = try plan(arena.allocator(), &.{ user("one"), reply("A"), user("two"), reply("B"), user("three"), reply("C") }, tlim);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, F.run, .{});
}
