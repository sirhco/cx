//! LA R1, R2: what a tool shows reaches the terminal's card through the agent loop,
//! `LockedSurface` (as the terminal's turns report) and the bridge, and goes nowhere else: not
//! into the session log, not to the provider.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const agent = @import("../agent/agent.zig");
const auth = @import("../auth/auth.zig");
const config = @import("../config/config.zig");
const gateway = @import("../gateway/gateway.zig");
const permissions = @import("../permissions/permissions.zig");
const session = @import("../session/session.zig");
const subagent = @import("../subagent/subagent.zig");
const tools = @import("../tools/tools.zig");
const bridge = @import("bridge.zig");
const chat = shared.chat;

const T = std.testing;

/// A turn of the fake provider in a throwaway project (`repo/`, with `home/` as `CX_HOME`),
/// reporting through `LockedSurface` to a bridge. Heap-allocated: its fields point at each other.
const Rig = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    root: []const u8,
    env: std.process.Environ.Map,
    cfg: config.Config,
    net: shared.net.Client,
    creds: auth.credentials.Credentials,
    gw: gateway.Gateway,
    store: session.Store,
    sess: *session.Session,
    state: tools.State,
    registry: tools.Registry,
    perms: permissions.State,
    history: std.ArrayList(chat.Message),
    gauge: chat.Gauge,
    cancel: std.atomic.Value(bool),
    b: bridge.Bridge,
    shared_: subagent.child_surface.Shared,
    locked: subagent.child_surface.LockedSurface,
    t: agent.Turn,
    got: std.ArrayList(bridge.Item),

    fn init(script: []const u8, list: []const tools.Tool) !*Rig {
        const gpa = T.allocator;
        const io = T.io;
        const r = try gpa.create(Rig);
        errdefer gpa.destroy(r);
        r.arena = .init(gpa);
        errdefer r.arena.deinit();
        const a = r.arena.allocator();
        r.tmp = T.tmpDir(.{});
        errdefer r.tmp.cleanup();
        try r.tmp.dir.createDirPath(io, "repo/.git");
        try r.tmp.dir.createDirPath(io, "home");
        try r.tmp.dir.writeFile(io, .{ .sub_path = "script.jsonl", .data = script });
        const base = try r.tmp.dir.realPathFileAlloc(io, ".", a);
        r.root = try std.fs.path.join(a, &.{ base, "repo" });
        const home = try std.fs.path.join(a, &.{ base, "home" });
        r.env = .init(a);
        try r.env.put("CX_HOME", home);
        try r.env.put("CX_NO_KEYCHAIN", "1");
        try r.env.put("PATH", "/usr/bin:/bin");
        try r.env.put("CX_FAKE_SCRIPT", try std.fs.path.join(a, &.{ base, "script.jsonl" }));
        try r.env.put("CX_FAKE_LOG", try std.fs.path.join(a, &.{ base, "fake.log" }));
        r.cfg = .{ .model = "fake/m" };
        r.net = try shared.net.Client.init(gpa, io, &r.env);
        r.creds = auth.credentials.Credentials.init(gpa, io, &r.env, home, &r.cfg, &r.net);
        r.gw = gateway.Gateway.init(gpa, io, &r.env, &r.cfg, &r.net, &r.creds);
        r.store = session.Store.init(gpa, io, home);
        r.sess = try r.store.create(r.root, "fake/m");
        r.state = tools.State.init(gpa);
        r.registry = tools.Registry.init(list);
        r.perms = .init(gpa, io, .{ .home = home, .places = try tools.targets.places(a, io, &r.env, r.root) });
        r.history = .empty;
        r.gauge = .{};
        r.cancel = .init(false);
        r.got = .empty;
        r.b = .init(gpa, io, .{ .ctx = r, .f = noWake }, &r.cancel);
        r.shared_ = .{ .parent = r.b.surface(), .parent_session = r.sess };
        r.locked = .{ .shared = &r.shared_, .io = io };
        r.t = .{
            .gpa = gpa,
            .io = io,
            .env = &r.env,
            .cfg = &r.cfg,
            .gw = &r.gw,
            .registry = &r.registry,
            .session = r.sess,
            .history = &r.history,
            .history_arena = a,
            .surface = r.locked.surface(),
            .cancel = &r.cancel,
            .model_ref = "fake/m",
            .root = r.root,
            .cwd = r.root,
            .yes = false,
            .tool_state = &r.state,
            .permissions = &r.perms,
            .net = &r.net,
            .gauge = &r.gauge,
        };
        return r;
    }

    fn deinit(r: *Rig) void {
        const io = T.io;
        for (r.got.items) |*i| i.deinit();
        r.got.deinit(T.allocator);
        r.b.deinit();
        r.perms.deinit();
        r.state.deinit(io);
        r.sess.close();
        r.gw.deinit();
        r.creds.deinit();
        r.net.deinit();
        r.tmp.cleanup();
        r.arena.deinit();
        T.allocator.destroy(r);
    }

    fn noWake(_: *anyopaque) void {}

    /// Runs the turn, allowing the first `asks` permission requests, and drains the bridge.
    fn run(r: *Rig, asks: usize) !agent.TurnResult.Status {
        const io = T.io;
        var fut = try io.concurrent(agent.runTurn, .{ &r.t, "go" });
        defer _ = fut.cancel(io) catch {};
        for (0..asks) |_| {
            const seq = asked: for (0..2000) |_| {
                _ = try r.b.drain(&r.got);
                for (r.got.items) |*i| if (i.what == .permission) {
                    const seq = i.what.permission.seq;
                    i.what = .thinking; // seen
                    break :asked seq;
                };
                try io.sleep(.fromMilliseconds(5), .awake);
            } else return error.NothingAsked;
            try T.expect(try r.b.answer(seq, .allow));
        }
        const status = (try fut.await(io)).status;
        _ = try r.b.drain(&r.got);
        return status;
    }

    /// The `tool_end` item of the call of `name`.
    fn toolEnd(r: *Rig, name: []const u8) !bridge.ToolEnd {
        for (r.got.items) |i| if (i.what == .tool_end and std.mem.eql(u8, i.what.tool_end.card.name, name)) return i.what.tool_end;
        return error.NoCard;
    }
};

const marker = "summary-marker";
const marked_path = "src/marked-path.zig";

fn shownTool(_: *tools.Context, _: std.json.Value) anyerror!tools.Output {
    return .{ .text = "ran", .shown = .{ .summary = marker, .change = .{ .added = 3, .removed = 1, .paths = &.{marked_path} } } };
}

test "LA R1: a tool's Shown reaches the card through the loop, LockedSurface and the bridge, and neither the session nor the provider" {
    const list = [_]tools.Tool{.{ .name = "probe", .description = "", .schema_json = "{}", .effect = .read, .run = shownTool }};
    const r = try Rig.init(
        \\{"tool_calls":[{"name":"probe","args":{}}]}
        \\{"text":"done"}
        \\
    , &list);
    defer r.deinit();
    try T.expectEqual(agent.TurnResult.Status.done, try r.run(0));

    const end = try r.toolEnd("probe");
    try T.expectEqual(chat.ToolStatus.ok, end.card.status);
    try T.expectEqualStrings(marker, end.card.summary);
    const change = end.card.change.?;
    try T.expectEqual(@as(u32, 3), change.added);
    try T.expectEqual(@as(u32, 1), change.removed);
    try T.expectEqual(@as(usize, 1), change.paths.len);
    try T.expectEqualStrings(marked_path, change.paths[0]);

    // The model got the tool's text, and only that.
    var results: usize = 0;
    for (r.history.items) |m| if (m.tool_result) |res| {
        try T.expectEqualStrings("ran", res.content);
        results += 1;
    };
    try T.expectEqual(@as(usize, 1), results);
    const log = try r.sess.logBytes(T.allocator);
    defer T.allocator.free(log);
    try T.expect(std.mem.indexOf(u8, log, "\"ran\"") != null);
    try T.expect(std.mem.indexOf(u8, log, marker) == null);
    try T.expect(std.mem.indexOf(u8, log, "marked-path") == null);
    const sent = try r.tmp.dir.readFileAlloc(T.io, "fake.log", r.arena.allocator(), .limited(1 << 20));
    try T.expect(sent.len > 0);
    try T.expect(std.mem.indexOf(u8, sent, marker) == null);
    try T.expect(std.mem.indexOf(u8, sent, "marked-path") == null);

    // `chat.ToolResult`, which the session writes by reflection, has no new field.
    const names = std.meta.fieldNames(chat.ToolResult);
    try T.expectEqual(@as(usize, 4), names.len);
    inline for (names, [_][]const u8{ "call_id", "name", "content", "status" }) |n, want| try T.expectEqualStrings(want, n);
}

test "LA R2: an edit that asked shows the same added and removed lines in its diff as in its summary" {
    const r = try Rig.init(
        \\{"tool_calls":[{"name":"read","args":{"path":"f.txt"}}]}
        \\{"tool_calls":[{"name":"edit","args":{"path":"f.txt","old_string":"b\nc\n","new_string":"B\nC\nD\n"}}]}
        \\{"text":"done"}
        \\
    , &tools.file_tools.list);
    defer r.deinit();
    try r.tmp.dir.writeFile(T.io, .{ .sub_path = "repo/f.txt", .data = "a\nb\nc\nd\n" });
    // The read runs without a question; the edit asks once.
    try T.expectEqual(agent.TurnResult.Status.done, try r.run(1));
    const end = try r.toolEnd("edit");
    try T.expectEqual(chat.ToolStatus.ok, end.card.status);
    var added: u32 = 0;
    var removed: u32 = 0;
    for (end.card.changes.?.files) |f| for (f.lines) |l| switch (l.kind) {
        .added => added += 1,
        .removed => removed += 1,
        .same, .gap => {},
    };
    try T.expectEqual(@as(u32, 3), added);
    try T.expectEqual(@as(u32, 2), removed);
    try T.expectEqual(added, end.card.change.?.added);
    try T.expectEqual(removed, end.card.change.?.removed);
    try T.expectEqualStrings("+3 \u{2212}2", end.card.summary);
    try T.expectEqualStrings("f.txt", end.card.change.?.paths[0]);
}
