//! ML R8, R11, R12: Copilot's model list against a loopback stand-in for Copilot's base URL
//! (`provider.copilot.baseURL` in `CX_CONFIG_CONTENT`, which user config may set). No test
//! reaches GitHub, the Keychain or `~/.cx`.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const runtime = @import("runtime.zig");
const copilot_list = @import("copilot_list.zig");
const TestServer = copilot_list.TestServer;
const T = std.testing;

/// A runtime in a temp project, signed in to Copilot (a plain `auth.json`) or not.
const Rig = struct {
    tmp: std.testing.TmpDir,
    env: std.process.Environ.Map,
    rt: *runtime.Runtime = undefined,

    fn init(config: []const u8, signed_in: bool) !*Rig {
        const gpa = T.allocator;
        const io = T.io;
        const r = try gpa.create(Rig);
        errdefer gpa.destroy(r);
        r.* = .{ .tmp = std.testing.tmpDir(.{}), .env = .init(gpa) };
        errdefer {
            r.env.deinit();
            r.tmp.cleanup();
        }
        try r.tmp.dir.createDirPath(io, "repo/.git");
        try r.tmp.dir.createDirPath(io, "home");
        if (signed_in) try r.tmp.dir.writeFile(io, .{ .sub_path = "home/auth.json", .data = copilot_list.test_auth_json });
        const base = try r.tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(base);
        var buf: [4096]u8 = undefined;
        try r.env.put("HOME", base);
        try r.env.put("CX_HOME", try std.fmt.bufPrint(&buf, "{s}/home", .{base}));
        try r.env.put("CX_NO_KEYCHAIN", "1");
        try r.env.put("CX_CONFIG_CONTENT", config);
        var warn_buf: [2048]u8 = undefined;
        var warn: std.Io.Writer = .fixed(&warn_buf);
        r.rt = try runtime.Runtime.initWith(gpa, io, &r.env, try std.fmt.bufPrint(&buf, "{s}/repo", .{base}), &warn);
        return r;
    }

    fn deinit(r: *Rig) void {
        r.rt.deinit();
        r.env.deinit();
        r.tmp.cleanup();
        T.allocator.destroy(r);
    }
};

fn nowMs() i64 {
    return std.Io.Timestamp.now(T.io, .awake).toMilliseconds();
}

/// The list once it is no longer `pending`.
fn settle(rt: *runtime.Runtime, ms: i64) !runtime.CopilotView {
    const until = nowMs() + ms;
    while (true) {
        const v = rt.copilotList();
        if (v != .pending) return v;
        if (nowMs() >= until) return error.StillPending;
        try T.io.sleep(.fromMilliseconds(5), .awake);
    }
}

fn untilRequests(s: *TestServer, n: u32, ms: i64) !void {
    const until = nowMs() + ms;
    while (s.requests.load(.acquire) < n) {
        if (nowMs() >= until) return error.NoRequest;
        try T.io.sleep(.fromMilliseconds(5), .awake);
    }
}

fn countWake(ctx: *anyopaque) void {
    const n: *std.atomic.Value(u32) = @ptrCast(@alignCast(ctx));
    _ = n.fetchAdd(1, .acq_rel);
}

test "ML R8, R9: one GET /models with the bearer and Copilot's headers, once per runtime; its models are kept" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const server = try TestServer.start(T.allocator, T.io, try copilot_list.response(a, "200 OK", copilot_list.test_reply_body), false);
    defer server.deinit();
    const r = try Rig.init(try server.config(a), true);
    defer r.deinit();
    try T.expect(r.rt.copilotList() == .none);
    var wakes: std.atomic.Value(u32) = .init(0);
    r.rt.startCopilotList(.{ .ctx = &wakes, .f = countWake });
    r.rt.startCopilotList(null); // at most one attempt per runtime
    const v = try settle(r.rt, 5000);
    try T.expect(v == .ready);
    try T.expectEqual(@as(usize, 2), v.ready.len);
    try T.expectEqualStrings("gpt-4.1", v.ready[0].id);
    try T.expectEqual(@as(?u64, 64_000), v.ready[0].context_window);
    try T.expectEqualStrings("o9-copilot-only", v.ready[1].id);
    try T.expectEqual(@as(?u64, null), v.ready[1].context_window);
    try T.expectEqual(@as(u32, 1), server.requests.load(.acquire));
    const head = server.first.?;
    try T.expect(std.mem.startsWith(u8, head, "GET /models\n"));
    for ([_][]const u8{ "authorization: Bearer copilot-access-fake-ml\n", "x-github-api-version: 2026-06-01\n", "openai-intent: conversation-edits\n", "x-initiator: user\n" }) |h| {
        if (std.mem.indexOf(u8, head, h) == null) {
            std.debug.print("no \"{s}\" in:\n{s}", .{ h, head });
            return error.HeaderMissing;
        }
    }
    try T.expect(std.mem.indexOf(u8, head, "anthropic-version") == null);
    // The wake ran under the same lock that published the list.
    try T.expect(wakes.load(.acquire) >= 1);
    try T.expect(!r.rt.leaked());
}

test "ML R8: without a Copilot credential no request is sent and nothing is reported" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const server = try TestServer.start(T.allocator, T.io, try copilot_list.response(a, "200 OK", copilot_list.test_reply_body), false);
    defer server.deinit();
    const r = try Rig.init(try server.config(a), false);
    defer r.deinit();
    r.rt.startCopilotList(null);
    try T.expect((try settle(r.rt, 5000)) == .none);
    try T.expectEqual(@as(u32, 0), server.requests.load(.acquire));
}

test "ML R8, R11: a reply over 1 MiB is not read: reply too large" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const big = try a.alloc(u8, copilot_list.max_reply_bytes + 1);
    @memset(big, ' ');
    const server = try TestServer.start(T.allocator, T.io, try copilot_list.response(a, "200 OK", big), false);
    defer server.deinit();
    const r = try Rig.init(try server.config(a), true);
    defer r.deinit();
    r.rt.startCopilotList(null);
    const v = try settle(r.rt, 5000);
    try T.expect(v == .failed);
    try T.expectEqualStrings("reply too large", v.failed);
}

test "ML R11: a failure names the HTTP status, an empty or unreadable list, or the deadline" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { reply: ?[]const u8, deadline_ms: u32, reason: []const u8 };
    const cases = [_]Case{
        .{ .reply = try copilot_list.response(a, "403 Forbidden", "{\"message\":\"not for this account\"}"), .deadline_ms = copilot_list.default_deadline_ms, .reason = "HTTP 403" },
        .{ .reply = try copilot_list.response(a, "200 OK", "{\"data\":[]}"), .deadline_ms = copilot_list.default_deadline_ms, .reason = "no models" },
        .{ .reply = try copilot_list.response(a, "200 OK", "<html>maintenance</html>"), .deadline_ms = copilot_list.default_deadline_ms, .reason = "no models" },
        // Never answered: the outer task's deadline.
        .{ .reply = null, .deadline_ms = 100, .reason = "timed out" },
    };
    for (cases) |c| {
        const server = try TestServer.start(T.allocator, T.io, c.reply, false);
        defer server.deinit();
        const r = try Rig.init(try server.config(a), true);
        defer r.deinit();
        r.rt.copilot.deadline_ms = c.deadline_ms;
        r.rt.startCopilotList(null);
        const v = try settle(r.rt, 5000);
        try T.expect(v == .failed);
        try T.expectEqualStrings(c.reason, v.failed);
    }
}

test "ML R12: shutdownServers ends a request that waits for its reply, within the bound, with no leak and no failure" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const server = try TestServer.start(T.allocator, T.io, null, false);
    defer server.deinit();
    const r = try Rig.init(try server.config(a), true);
    defer r.deinit();
    r.rt.startCopilotList(null);
    try untilRequests(server, 1, 5000);
    const t0 = nowMs();
    r.rt.shutdownServers();
    // 250 ms is the bound; the rest is room for a loaded machine.
    try T.expect(nowMs() - t0 < 750);
    try T.expect(!r.rt.leaked());
    // Cancellation is never reported as a failure.
    try T.expect(r.rt.copilotList() == .none);
    // `r.deinit` frees everything under the testing allocator.
}

var stuck_entered: std.Io.Event = .unset;
var stuck_release: std.Io.Event = .unset;

/// Like a name lookup that cannot be interrupted: ignores cancel until the test releases it.
fn stuckFetch(_: *shared.net.Client, _: std.mem.Allocator, _: []const u8, _: []const shared.net.Header, _: usize) anyerror!shared.net.Fetched {
    const io = T.io;
    const was = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(was);
    stuck_entered.set(io);
    stuck_release.waitUncancelable(io);
    return error.Late;
}

test "ML R12: a request that ignores cancel is left behind: shutdownServers returns within 250 ms and leaked() is true" {
    stuck_entered = .unset;
    stuck_release = .unset;
    const r = try Rig.init("{\"model\":\"fake/m\"}", true);
    defer r.deinit();
    // Runs before `r.deinit` (defers run in reverse): a failed check must not leave `deinit`
    // waiting for the stuck fetch.
    defer stuck_release.set(T.io);
    r.rt.copilot.fetch_fn = stuckFetch;
    r.rt.startCopilotList(null);
    try stuck_entered.wait(T.io);
    const t0 = nowMs();
    r.rt.shutdownServers();
    try T.expect(nowMs() - t0 < 250 + 350);
    try T.expect(r.rt.leaked());
    // A front end would end the process here. The deferred `stuck_release.set` lets the fetch
    // end first, so that `deinit`, which waits for both tasks with no bound, returns.
}

test "ML R10: model_list.catalog takes Copilot's list in once it is ready" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const server = try TestServer.start(T.allocator, T.io, try copilot_list.response(a, "200 OK", copilot_list.test_reply_body), false);
    defer server.deinit();
    const r = try Rig.init(try server.config(a), true);
    defer r.deinit();
    // Before: the built-in Copilot rows (only Copilot has a credential here).
    const before = try runtime.model_list.catalog(a, r.rt);
    try T.expect(before.len > 2);
    try T.expectEqualStrings("copilot/claude-sonnet-5", before[0]);
    r.rt.startCopilotList(null);
    try T.expect((try settle(r.rt, 5000)) == .ready);
    const got = try runtime.model_list.catalog(a, r.rt);
    try T.expectEqual(@as(usize, 2), got.len);
    try T.expectEqualStrings("copilot/gpt-4.1", got[0]);
    try T.expectEqualStrings("copilot/o9-copilot-only", got[1]);
}
