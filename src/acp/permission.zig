//! `session/request_permission` (M3c R7, R11): cx's permission questions, and the `question`
//! tool's choices, as the editor's buttons.
const std = @import("std");
const agent = @import("../agent/agent.zig");
const wire = @import("wire.zig");
const server = @import("server.zig");

pub const method = "session/request_permission";
/// R11: the `question` tool's answer when the user chose no choice.
pub const skipped_text = "the user skipped this question";

/// R7: "Allow", then the scopes that `q` offers to remember, then "Deny".
pub fn options(buf: *[4]wire.Option, q: agent.Ask) []const wire.Option {
    var n: usize = 0;
    buf[n] = .{ .optionId = "allow", .name = "Allow", .kind = .allow_once };
    n += 1;
    if (q.session != null) {
        buf[n] = .{ .optionId = "allow_session", .name = "Allow for this session", .kind = .allow_always };
        n += 1;
    }
    if (q.project != null) {
        buf[n] = .{ .optionId = "allow_project", .name = "Always allow in this project", .kind = .allow_always };
        n += 1;
    }
    buf[n] = .{ .optionId = "deny", .name = "Deny", .kind = .reject_once };
    n += 1;
    return buf[0..n];
}

/// R7: the editor's answer as a decision. Anything but an offered "allow" option denies.
pub fn decision(a: std.mem.Allocator, got: server.Pending.Outcome, offered: []const wire.Option) agent.Decision {
    const id = chosen(a, got) orelse return .deny;
    for (offered) |o| if (std.mem.eql(u8, o.optionId, id)) {
        if (std.mem.eql(u8, id, "allow")) return .allow;
        if (std.mem.eql(u8, id, "allow_session")) return .allow_session;
        if (std.mem.eql(u8, id, "allow_project")) return .allow_project;
        return .deny;
    };
    return .deny;
}

/// The chosen option's id; null for `cancelled`, an error reply, no reply, or a malformed one.
fn chosen(a: std.mem.Allocator, got: server.Pending.Outcome) ?[]const u8 {
    const bytes = switch (got) {
        .result => |b| b,
        else => return null,
    };
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{}) catch return null;
    return switch (wire.decodePermissionReply(v) catch return null) {
        .selected => |id| id,
        .cancelled => null,
    };
}

pub const Asked = struct {
    session_id: []const u8,
    /// The card the question is about (R7: its id, title, kind, and a diff when there is one).
    call: wire.AskedCall,
    /// The session's flag: set, the question is not sent, or its wait ends (R12).
    cancel: *const std.atomic.Value(bool),
};

/// R7: asks the editor and waits for the answer.
pub fn ask(client: server.Client, a: std.mem.Allocator, x: Asked, q: agent.Ask) error{OutOfMemory}!agent.Decision {
    var buf: [4]wire.Option = undefined;
    const offered = options(&buf, q);
    const params = try wire.permissionParams(a, x.session_id, x.call, offered);
    return decision(a, client.call(a, method, params, x.session_id, x.cancel), offered);
}

/// R11: a question with choices: one "allow once" button per choice (`choice-<i>`), then "Skip".
/// Returns the chosen choice's text, or `skipped_text`.
pub fn question(client: server.Client, a: std.mem.Allocator, x: Asked, choices: []const []const u8) error{OutOfMemory}![]const u8 {
    const offered = try a.alloc(wire.Option, choices.len + 1);
    for (choices, 0..) |c, i| offered[i] = .{ .optionId = try std.fmt.allocPrint(a, "choice-{d}", .{i}), .name = c, .kind = .allow_once };
    offered[choices.len] = .{ .optionId = "skip", .name = "Skip", .kind = .reject_once };
    const params = try wire.permissionParams(a, x.session_id, x.call, offered);
    const id = chosen(a, client.call(a, method, params, x.session_id, x.cancel)) orelse return skipped_text;
    for (offered[0..choices.len], choices) |o, c| if (std.mem.eql(u8, o.optionId, id)) return c;
    return skipped_text;
}

const T = std.testing;

test "M3c R7: Allow, the offered scopes, then Deny" {
    var buf: [4]wire.Option = undefined;
    const call: @import("../shared/shared.zig").chat.ToolCall = .{ .id = "1", .name = "shell", .args_json = "{}" };
    const none = options(&buf, .{ .call = call });
    try T.expectEqual(@as(usize, 2), none.len);
    try T.expectEqualStrings("allow", none[0].optionId);
    try T.expectEqual(wire.OptionKind.allow_once, none[0].kind);
    try T.expectEqualStrings("deny", none[1].optionId);
    try T.expectEqual(wire.OptionKind.reject_once, none[1].kind);
    const both = options(&buf, .{ .call = call, .session = "ls", .project = "ls" });
    try T.expectEqual(@as(usize, 4), both.len);
    try T.expectEqualStrings("allow_session", both[1].optionId);
    try T.expectEqualStrings("Allow for this session", both[1].name);
    try T.expectEqual(wire.OptionKind.allow_always, both[1].kind);
    try T.expectEqualStrings("allow_project", both[2].optionId);
    try T.expectEqualStrings("Always allow in this project", both[2].name);
    const session_only = options(&buf, .{ .call = call, .session = "all edits in this project" });
    try T.expectEqual(@as(usize, 3), session_only.len);
    try T.expectEqualStrings("deny", session_only[2].optionId);
}

test "M3c R7: answers map to decisions; cancelled, unknown, unoffered, malformed and error answers deny" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [4]wire.Option = undefined;
    const call: @import("../shared/shared.zig").chat.ToolCall = .{ .id = "1", .name = "shell", .args_json = "{}" };
    const offered = options(&buf, .{ .call = call, .session = "ls" });
    const sel = "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"";
    try T.expectEqual(agent.Decision.allow, decision(a, .{ .result = @constCast(sel ++ "allow\"}}") }, offered));
    try T.expectEqual(agent.Decision.allow_session, decision(a, .{ .result = @constCast(sel ++ "allow_session\"}}") }, offered));
    try T.expectEqual(agent.Decision.deny, decision(a, .{ .result = @constCast(sel ++ "deny\"}}") }, offered));
    try T.expectEqual(agent.Decision.deny, decision(a, .{ .result = @constCast(sel ++ "allow_project\"}}") }, offered));
    try T.expectEqual(agent.Decision.deny, decision(a, .{ .result = @constCast(sel ++ "nope\"}}") }, offered));
    try T.expectEqual(agent.Decision.deny, decision(a, .{ .result = @constCast("{\"outcome\":{\"outcome\":\"cancelled\"}}") }, offered));
    try T.expectEqual(agent.Decision.deny, decision(a, .{ .result = @constCast("{\"outcome\":") }, offered));
    try T.expectEqual(agent.Decision.deny, decision(a, .{ .result = @constCast("[]") }, offered));
    try T.expectEqual(agent.Decision.deny, decision(a, .failed, offered));
    try T.expectEqual(agent.Decision.deny, decision(a, .cancelled, offered));
}

/// The editor: answers the first open request with `reply` (an error reply when null).
fn answerFirst(p: *server.Pending, reply: ?[]const u8) void {
    for (0..10_000) |_| {
        if (p.firstOpen()) |id| {
            p.resolve(id, if (reply) |r| .{ .result = p.gpa.dupe(u8, r) catch return } else .failed);
            return;
        }
        T.io.sleep(.fromMilliseconds(1), .awake) catch return;
    }
}

const Rig = struct {
    w: std.Io.Writer.Allocating,
    out: server.Out = undefined,
    pending: server.Pending,
    flag: std.atomic.Value(bool) = .init(false),
    arena: std.heap.ArenaAllocator,

    fn init(r: *Rig) void {
        r.* = .{ .w = .init(T.allocator), .pending = .init(T.allocator, T.io), .arena = .init(T.allocator) };
        r.out = .init(T.io, &r.w.writer);
    }
    fn deinit(r: *Rig) void {
        r.w.deinit();
        r.arena.deinit();
    }
    fn client(r: *Rig) server.Client {
        return .{ .out = &r.out, .pending = &r.pending };
    }
    fn asked(r: *Rig, title: []const u8) Asked {
        return .{ .session_id = "s", .call = .{ .toolCallId = "1-q", .title = title, .kind = .other }, .cancel = &r.flag };
    }
};

test "M3c R7: ask sends the request with the card and waits for the answer" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    var editor = try T.io.concurrent(answerFirst, .{ &r.pending, "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"allow_project\"}}" });
    const call: @import("../shared/shared.zig").chat.ToolCall = .{ .id = "c", .name = "shell", .args_json = "{\"command\":\"ls\"}" };
    const d = try ask(r.client(), r.arena.allocator(), r.asked("shell ls"), .{ .call = call, .session = "ls", .project = "ls" });
    editor.await(T.io);
    try T.expectEqual(agent.Decision.allow_project, d);
    const sent = r.w.written();
    try T.expect(std.mem.indexOf(u8, sent, "\"method\":\"session/request_permission\"") != null);
    try T.expect(std.mem.indexOf(u8, sent, "\"toolCall\":{\"toolCallId\":\"1-q\",\"title\":\"shell ls\"") != null);
    try T.expect(std.mem.indexOf(u8, sent, "\"optionId\":\"allow_project\",\"name\":\"Always allow in this project\",\"kind\":\"allow_always\"") != null);
}

test "M3c R7, R12: a cancel of the turn denies without waiting" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    r.flag.store(true, .release);
    const call: @import("../shared/shared.zig").chat.ToolCall = .{ .id = "c", .name = "shell", .args_json = "{}" };
    try T.expectEqual(agent.Decision.deny, try ask(r.client(), r.arena.allocator(), r.asked("shell"), .{ .call = call }));
}

test "M3c R11: choices are buttons, then Skip; the chosen text is the answer; Skip, cancel and errors skip" {
    var r: Rig = undefined;
    r.init();
    defer r.deinit();
    const choices = [_][]const u8{ "one", "two" };
    var editor = try T.io.concurrent(answerFirst, .{ &r.pending, "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"choice-1\"}}" });
    try T.expectEqualStrings("two", try question(r.client(), r.arena.allocator(), r.asked("Which one?"), &choices));
    editor.await(T.io);
    const sent = r.w.written();
    try T.expect(std.mem.indexOf(u8, sent, "\"options\":[{\"optionId\":\"choice-0\",\"name\":\"one\",\"kind\":\"allow_once\"},{\"optionId\":\"choice-1\",\"name\":\"two\",\"kind\":\"allow_once\"},{\"optionId\":\"skip\",\"name\":\"Skip\",\"kind\":\"reject_once\"}]") != null);
    for ([_]?[]const u8{ "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"skip\"}}", "{\"outcome\":{\"outcome\":\"cancelled\"}}", "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"choice-9\"}}", null }) |reply| {
        var e = try T.io.concurrent(answerFirst, .{ &r.pending, reply });
        try T.expectEqualStrings(skipped_text, try question(r.client(), r.arena.allocator(), r.asked("Which one?"), &choices));
        e.await(T.io);
    }
    r.flag.store(true, .release);
    try T.expectEqualStrings(skipped_text, try question(r.client(), r.arena.allocator(), r.asked("Which one?"), &choices));
}
