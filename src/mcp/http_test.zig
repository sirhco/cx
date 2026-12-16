//! Tests of `http.zig` against the fake MCP server's HTTP modes, on loopback only.
const std = @import("std");
const Io = std.Io;
const shared = @import("../shared/shared.zig");
const config = @import("../config/config.zig");
const client = @import("client.zig");
const http = @import("http.zig");
const manager = @import("manager.zig");
const support = @import("stdio_test.zig");
const fake_path = @import("mcp_test_options").fake_mcp_path;

const io = std.testing.io;
const gpa = std.testing.allocator;

fn expectHas(hay: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, hay, needle) != null) return;
    std.debug.print("missing: {s}\nin: {s}\n", .{ needle, hay });
    return error.Missing;
}

/// The fake server in an HTTP mode: `script` is JSON where `LOG` and `PORT` stand for the log
/// and the port file.
const Served = struct {
    p: support.Place,
    child: std.process.Child,
    url: []const u8,

    fn start(script: []const u8) !*Served {
        const s = try gpa.create(Served);
        errdefer gpa.destroy(s);
        s.p = try support.Place.init();
        errdefer s.p.deinit();
        const pa = s.p.arena.allocator();
        const text = try std.mem.replaceOwned(u8, pa, script, "PORT", try s.p.path("port"));
        s.child = try std.process.spawn(io, .{ .argv = &.{ fake_path, try s.p.script("http.json", text) }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
        errdefer s.child.kill(io);
        const t0 = Io.Timestamp.now(io, .awake).toMilliseconds();
        while (true) {
            if (s.p.tmp.dir.readFileAlloc(io, "port", pa, .limited(16))) |port| {
                if (std.mem.endsWith(u8, port, "\n")) {
                    s.url = try std.fmt.allocPrint(pa, "http://127.0.0.1:{s}/mcp", .{port[0 .. port.len - 1]});
                    return s;
                }
            } else |_| {}
            if (Io.Timestamp.now(io, .awake).toMilliseconds() - t0 > 5000) return error.Timeout;
            try io.sleep(.fromMilliseconds(10), .awake);
        }
    }

    fn a(s: *Served) std.mem.Allocator {
        return s.p.arena.allocator();
    }

    fn deinit(s: *Served) void {
        s.child.kill(io);
        s.p.deinit();
        gpa.destroy(s);
    }
};

/// A client on an HTTP transport, as the manager builds one.
const Link = struct {
    env: std.process.Environ.Map,
    net: shared.net.Client,
    c: client.Client,
    h: *http.Http,

    fn open(url: []const u8, headers: []const config.mcp_rules.Pair, bearer: ?[]const u8, env_pairs: []const [2][]const u8) !*Link {
        const k = try gpa.create(Link);
        errdefer gpa.destroy(k);
        k.env = .init(gpa);
        errdefer k.env.deinit();
        for (env_pairs) |e| try k.env.put(e[0], e[1]);
        k.net = try shared.net.Client.init(gpa, io, &k.env);
        errdefer k.net.deinit();
        k.c = client.Client.init(gpa, io, "web");
        k.h = try http.Http.create(gpa, io, &k.net, &k.c, .{ .url = url, .headers = headers, .bearer = bearer, .timeout_ms = 3000 });
        k.c.attach(k.h.transport());
        return k;
    }

    fn deinit(k: *Link) void {
        k.h.destroy();
        k.c.deinit();
        k.net.deinit();
        k.env.deinit();
        gpa.destroy(k);
    }
};

fn httpLines(log: []const u8) usize {
    return std.mem.count(u8, log, "{\"event\":\"http\"");
}

test "M3a R15: streamable HTTP sends the headers, keeps the session id and the protocol version, and reads JSON and SSE replies" {
    for ([_]bool{ false, true }) |sse_replies| {
        const sv = try Served.start(if (sse_replies)
            "{\"mode\":\"http\",\"port_file\":\"PORT\",\"log\":\"LOG\",\"session_id\":\"sess-1\",\"sse_replies\":true}"
        else
            "{\"mode\":\"http\",\"port_file\":\"PORT\",\"log\":\"LOG\",\"session_id\":\"sess-1\"}");
        defer sv.deinit();
        const k = try Link.open(sv.url, &.{.{ .name = "X-Test", .value = "yes" }}, "tok-123", &.{});
        defer k.deinit();
        var why: []const u8 = "";
        const cat = k.c.connect(sv.a(), 3000, &why) catch |e| {
            std.debug.print("{s}\n", .{why});
            return e;
        };
        try std.testing.expectEqualStrings("mcp__web__echo", cat.entries[0].name);
        const res = try k.c.call(sv.a(), "echo", "{\"x\":1}", null);
        try std.testing.expectEqualStrings("echo {\"x\":1}", res.text);
        const log = try sv.p.log();
        // `initialize` has neither the session id nor the version; every later POST has both.
        try expectHas(log, "{\"event\":\"http\",\"method\":\"POST\",\"path\":\"/mcp\",\"session\":null,\"version\":null,\"authorization\":\"Bearer tok-123\",\"accept\":\"application/json, text/event-stream\",\"x_test\":\"yes\"}");
        try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, log, "\"session\":\"sess-1\",\"version\":\"2025-06-18\",\"authorization\":\"Bearer tok-123\""));
    }
}

test "M3a R15: a session id that is empty, has a space or is over 1,024 bytes fails the server and is never sent back" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    for ([_][]const u8{ "", "a b", @import("fuzz_seed").repeat("s", 1025) }) |id| {
        const sv = try Served.start(try std.fmt.allocPrint(arena.allocator(), "{{\"mode\":\"http\",\"port_file\":\"PORT\",\"log\":\"LOG\",\"session_id\":{f}}}", .{std.json.fmt(id, .{})}));
        defer sv.deinit();
        const k = try Link.open(sv.url, &.{}, null, &.{});
        defer k.deinit();
        var why: []const u8 = "";
        try std.testing.expectError(error.Failed, k.c.connect(sv.a(), 3000, &why));
        try std.testing.expectEqualStrings("invalid session id", why);
        try std.testing.expectEqual(@as(usize, 1), httpLines(try sv.p.log()));
    }
}

test "M3a R15: a redirect fails the server without a second request" {
    const sv = try Served.start("{\"mode\":\"http\",\"port_file\":\"PORT\",\"log\":\"LOG\",\"redirect\":true}");
    defer sv.deinit();
    const k = try Link.open(sv.url, &.{}, "tok-123", &.{});
    defer k.deinit();
    var why: []const u8 = "";
    try std.testing.expectError(error.Failed, k.c.connect(sv.a(), 3000, &why));
    try std.testing.expectEqualStrings("redirected to another address", why);
    try std.testing.expectEqual(@as(usize, 1), httpLines(try sv.p.log()));
}

test "M3a R15: another status fails connecting with the status in the reason" {
    const sv = try Served.start("{\"mode\":\"http\",\"port_file\":\"PORT\",\"log\":\"LOG\",\"status\":500}");
    defer sv.deinit();
    const k = try Link.open(sv.url, &.{}, null, &.{});
    defer k.deinit();
    var why: []const u8 = "";
    try std.testing.expectError(error.Failed, k.c.connect(sv.a(), 3000, &why));
    try std.testing.expectEqualStrings("initialize failed: MCP error -32000: HTTP status 500", why);
}

test "M3a R15: a 404 to a request with the session id ends the session" {
    const sv = try Served.start("{\"mode\":\"http\",\"port_file\":\"PORT\",\"log\":\"LOG\",\"session_id\":\"sess-1\",\"expire_session_after_calls\":1}");
    defer sv.deinit();
    const k = try Link.open(sv.url, &.{}, null, &.{});
    defer k.deinit();
    var why: []const u8 = "";
    _ = try k.c.connect(sv.a(), 3000, &why);
    _ = try k.c.call(sv.a(), "echo", "{}", null);
    try std.testing.expectError(error.Closed, k.c.call(sv.a(), "echo", "{}", null));
    try std.testing.expectEqualStrings("session ended", (try k.c.closedReason(sv.a())).?);
}

test "M3a R15: https through a proxy fails with the proxy message before anything is sent" {
    const url = "https://mcp.example.com/mcp";
    const k = try Link.open(url, &.{}, "tok-123", &.{.{ "HTTPS_PROXY", "http://127.0.0.1:9" }});
    defer k.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var why: []const u8 = "";
    try std.testing.expectError(error.Failed, k.c.connect(arena.allocator(), 3000, &why));
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings(shared.net.httpsProxyMessage(&buf, url), why);
}

test "M3a R16: a 405 to initialize falls back to the HTTP+SSE transport: POSTs to the endpoint, replies on the stream" {
    const sv = try Served.start("{\"mode\":\"sse\",\"port_file\":\"PORT\",\"log\":\"LOG\"}");
    defer sv.deinit();
    const k = try Link.open(sv.url, &.{}, "tok-123", &.{});
    defer k.deinit();
    var why: []const u8 = "";
    _ = k.c.connect(sv.a(), 3000, &why) catch |e| {
        std.debug.print("{s}\n", .{why});
        return e;
    };
    const res = try k.c.call(sv.a(), "echo", "{\"y\":2}", null);
    try std.testing.expectEqualStrings("echo {\"y\":2}", res.text);
    const log = try sv.p.log();
    try expectHas(log, "{\"event\":\"http\",\"method\":\"GET\",\"path\":\"/mcp\",\"session\":null,\"version\":null,\"authorization\":\"Bearer tok-123\",\"accept\":\"text/event-stream\"");
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, log, "\"method\":\"POST\",\"path\":\"/messages?session=1\""));
}

test "M3a R16: an endpoint on another origin fails the server" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    for ([_][]const u8{ "http://127.0.0.1:1/messages", "//evil.example/messages" }) |endpoint| {
        const sv = try Served.start(try std.fmt.allocPrint(arena.allocator(), "{{\"mode\":\"sse\",\"port_file\":\"PORT\",\"log\":\"LOG\",\"endpoint\":{f}}}", .{std.json.fmt(endpoint, .{})}));
        defer sv.deinit();
        const k = try Link.open(sv.url, &.{}, "tok-123", &.{});
        defer k.deinit();
        var why: []const u8 = "";
        try std.testing.expectError(error.Failed, k.c.connect(sv.a(), 3000, &why));
        try std.testing.expectEqualStrings("endpoint on another origin", why);
    }
}

test "M3a R18: Esc during an HTTP call tells the server, on a task of its own" {
    const sv = try Served.start("{\"mode\":\"http\",\"port_file\":\"PORT\",\"log\":\"LOG\",\"hang_tool\":\"echo\"}");
    defer sv.deinit();
    const k = try Link.open(sv.url, &.{}, null, &.{});
    defer k.deinit();
    var why: []const u8 = "";
    _ = try k.c.connect(sv.a(), 3000, &why);
    var cancel: std.atomic.Value(bool) = .init(false);
    const Esc = struct {
        fn later(flag: *std.atomic.Value(bool)) Io.Cancelable!void {
            try io.sleep(.fromMilliseconds(200), .awake);
            flag.store(true, .release);
        }
    };
    var g: Io.Group = .init;
    defer g.cancel(io);
    try g.concurrent(io, Esc.later, .{&cancel});
    try std.testing.expectError(error.Cancelled, k.c.call(sv.a(), "echo", "{}", &cancel));
    _ = try sv.p.waitLog("\"method\":\"notifications/cancelled\"", 3000);
    // The call's own POST, which the server never answers, ended with it.
    try waitNoRequests(k.h, 2000);
}

/// Until no request's POST is in flight.
fn waitNoRequests(h: *http.Http, ms: i64) !void {
    const t0 = Io.Timestamp.now(io, .awake).toMilliseconds();
    while (true) {
        h.mutex.lockUncancelable(io);
        const n = h.requests.items.len;
        h.mutex.unlock(io);
        if (n == 0) return;
        if (Io.Timestamp.now(io, .awake).toMilliseconds() - t0 > ms) return error.Timeout;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
}

/// `notifications/cancelled` through `send`, which waits for its POST: the fake server set to
/// `hang_notifications` never answers it.
const hung_notice = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":99}}";

test "M3a R17: a notification waiting for its POST ends when the client closes" {
    const sv = try Served.start("{\"mode\":\"http\",\"port_file\":\"PORT\",\"log\":\"LOG\",\"hang_notifications\":true}");
    defer sv.deinit();
    const k = try Link.open(sv.url, &.{}, null, &.{});
    defer k.deinit();
    var why: []const u8 = "";
    _ = try k.c.connect(sv.a(), 3000, &why);
    const Close = struct {
        fn later(c: *client.Client) Io.Cancelable!void {
            try io.sleep(.fromMilliseconds(200), .awake);
            c.close("the server was shut down");
        }
    };
    var g: Io.Group = .init;
    defer g.cancel(io);
    try g.concurrent(io, Close.later, .{&k.c});
    const t = k.h.transport();
    const t0 = Io.Timestamp.now(io, .awake).toMilliseconds();
    try std.testing.expectError(error.Closed, t.send(t.ctx, hung_notice));
    // Well before the server's 3 s timeout.
    try std.testing.expect(Io.Timestamp.now(io, .awake).toMilliseconds() - t0 < 2000);
}

test "M3a R18: a send waiting for its POST returns Canceled when its own task is cancelled" {
    const sv = try Served.start("{\"mode\":\"http\",\"port_file\":\"PORT\",\"log\":\"LOG\",\"hang_notifications\":true}");
    defer sv.deinit();
    const k = try Link.open(sv.url, &.{}, null, &.{});
    defer k.deinit();
    var why: []const u8 = "";
    _ = try k.c.connect(sv.a(), 3000, &why);
    const Send = struct {
        fn one(t: client.Transport) client.Transport.Error!void {
            return t.send(t.ctx, hung_notice);
        }
    };
    var f = try io.concurrent(Send.one, .{k.h.transport()});
    _ = try sv.p.waitLog("\"requestId\":99", 3000);
    try std.testing.expectError(error.Canceled, f.cancel(io));
    // The transport stays usable: the cancel was the caller's, not the server's failure.
    try std.testing.expectEqualStrings("echo {}", (try k.c.call(sv.a(), "echo", "{}", null)).text);
}

test "M3a R31: a server that cannot be reached fails with cx's error, never the URL or its key" {
    const k = try Link.open("http://127.0.0.1:1/mcp?key=secret-key-123", &.{.{ .name = "X-Key", .value = "header-secret-1" }}, "tok-secret-1", &.{});
    defer k.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var why: []const u8 = "";
    try std.testing.expectError(error.Failed, k.c.connect(arena.allocator(), 3000, &why));
    try std.testing.expectEqualStrings("could not reach the server: ConnectionRefused", why);
}

test "M3a R17: shutdown sends DELETE with the session id" {
    const sv = try Served.start("{\"mode\":\"http\",\"port_file\":\"PORT\",\"log\":\"LOG\",\"session_id\":\"sess-1\"}");
    defer sv.deinit();
    const k = try Link.open(sv.url, &.{}, null, &.{});
    defer k.deinit();
    var why: []const u8 = "";
    _ = try k.c.connect(sv.a(), 3000, &why);
    k.h.shutdown();
    try expectHas(try sv.p.log(), "{\"event\":\"http\",\"method\":\"DELETE\",\"path\":\"/mcp\",\"session\":\"sess-1\"");
}

test "M3a R17: a server that never answers DELETE, with a call hanging, leaves shutdown within 5 s" {
    const sv = try Served.start("{\"mode\":\"http\",\"port_file\":\"PORT\",\"log\":\"LOG\",\"session_id\":\"sess-1\",\"hang_tool\":\"echo\",\"hang_delete\":true}");
    defer sv.deinit();
    const k = try Link.open(sv.url, &.{}, null, &.{});
    defer k.deinit();
    var why: []const u8 = "";
    _ = try k.c.connect(sv.a(), 3000, &why);
    var cancel: std.atomic.Value(bool) = .init(false);
    const Call = struct {
        fn run(link: *Link, flag: *std.atomic.Value(bool)) void {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            _ = link.c.call(arena.allocator(), "echo", "{}", flag) catch {};
        }
    };
    var g: Io.Group = .init;
    defer g.cancel(io);
    try g.concurrent(io, Call.run, .{ k, &cancel });
    _ = try sv.p.waitLog("\"method\":\"tools/call\"", 3000);
    const t0 = Io.Timestamp.now(io, .awake).toMilliseconds();
    k.h.shutdown();
    const took = Io.Timestamp.now(io, .awake).toMilliseconds() - t0;
    // The call waits on the client, which only its cancel ends here.
    cancel.store(true, .release);
    try g.await(io);
    try std.testing.expect(took < 5000);
    _ = try sv.p.waitLog("{\"event\":\"http\",\"method\":\"DELETE\",\"path\":\"/mcp\",\"session\":\"sess-1\"", 3000);
}

test "M3a R18, R30: cancel notifications are given up after 1 s, and at most 8 wait at once" {
    const sv = try Served.start("{\"mode\":\"http\",\"port_file\":\"PORT\",\"log\":\"LOG\",\"hang_notifications\":true}");
    defer sv.deinit();
    const k = try Link.open(sv.url, &.{}, null, &.{});
    defer k.deinit();
    var why: []const u8 = "";
    _ = try k.c.connect(sv.a(), 3000, &why);
    const before = std.mem.count(u8, try sv.p.log(), "\"method\":\"notifications/cancelled\"");
    const t = k.h.transport();
    const later = t.later.?;
    for (0..20) |i| {
        var buf: [128]u8 = undefined;
        later(t.ctx, try std.fmt.bufPrint(&buf, "{{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{{\"requestId\":{d},\"reason\":\"cancelled\"}}}}", .{i + 100}));
    }
    try std.testing.expect(k.h.later_jobs.load(.acquire) <= http.max_later);
    // The 8th POST arrives.
    const t0 = Io.Timestamp.now(io, .awake).toMilliseconds();
    while (std.mem.count(u8, try sv.p.log(), "\"method\":\"notifications/cancelled\"") < before + http.max_later) {
        if (Io.Timestamp.now(io, .awake).toMilliseconds() - t0 > 3000) return error.Timeout;
        try io.sleep(.fromMilliseconds(20), .awake);
    }
    // Each POST is given up after 1 s, though the server never answers.
    const t1 = Io.Timestamp.now(io, .awake).toMilliseconds();
    while (k.h.later_jobs.load(.acquire) != 0) {
        if (Io.Timestamp.now(io, .awake).toMilliseconds() - t1 > 2000) return error.TestUnexpectedResult;
        try io.sleep(.fromMilliseconds(20), .awake);
    }
    // Every job has ended and the other 12 were dropped: no 9th can come now.
    try std.testing.expectEqual(@as(usize, before + http.max_later), std.mem.count(u8, try sv.p.log(), "\"method\":\"notifications/cancelled\""));
    // Giving them up is cx's doing: the server stays usable.
    try std.testing.expect(!k.c.isClosed());
}

test "M3a R15, R20: through the manager a remote server is ready with its bearer token, and a 404 of its session makes it unavailable" {
    const sv = try Served.start("{\"mode\":\"http\",\"port_file\":\"PORT\",\"log\":\"LOG\",\"session_id\":\"sess-1\",\"expire_session_after_calls\":1}");
    defer sv.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("CX_TEST_MCP_TOKEN", "tok-manager-12345");
    var net_client = try shared.net.Client.init(gpa, io, &env);
    defer net_client.deinit();
    const remote: config.McpServer = .{ .name = "web", .kind = .{ .remote = .{ .url = sv.url, .bearer_env = "CX_TEST_MCP_TOKEN" } }, .timeout_ms = 3000, .source = "/test/config.jsonc" };
    var m = try manager.Manager.init(gpa, io, &env, &net_client, &.{remote}, &.{});
    defer m.deinit();
    try m.start(.{ .home = sv.p.base, .root = sv.p.base, .user_path = "/usr/bin:/bin", .project_path = null }, false);
    try m.waitStarting(null);
    const a = sv.a();
    try std.testing.expectEqualStrings("echo {}", (try m.call(a, "web", "echo", "{}", null)).text);
    try std.testing.expect((try m.call(a, "web", "echo", "{}", null)).failed);
    // The client wakes the call before its close hook marks the server: wait for the mark.
    const t0 = Io.Timestamp.now(io, .awake).toMilliseconds();
    const v = while (true) {
        const views = try m.views(a);
        if (views[0].state != .ready) break views[0];
        if (Io.Timestamp.now(io, .awake).toMilliseconds() - t0 > 2000) return error.Timeout;
        try io.sleep(.fromMilliseconds(10), .awake);
    };
    try std.testing.expectEqual(manager.State.unavailable, v.state);
    try std.testing.expectEqualStrings("session ended", v.reason);
    try expectHas(try sv.p.log(), "\"authorization\":\"Bearer tok-manager-12345\"");
}

test "M3a R15: a reply that ends without the call's response fails the call at once; the server stays usable" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    for ([_][]const u8{ "sse", "json" }) |how| {
        const sv = try Served.start(try std.fmt.allocPrint(arena.allocator(), "{{\"mode\":\"http\",\"port_file\":\"PORT\",\"log\":\"LOG\",\"unanswered_calls\":\"{s}\"}}", .{how}));
        defer sv.deinit();
        const k = try Link.open(sv.url, &.{}, null, &.{});
        defer k.deinit();
        var why: []const u8 = "";
        _ = try k.c.connect(sv.a(), 3000, &why);
        const t0 = Io.Timestamp.now(io, .awake).toMilliseconds();
        const r = try k.c.call(sv.a(), "echo", "{}", null);
        try std.testing.expect(Io.Timestamp.now(io, .awake).toMilliseconds() - t0 < 2000);
        try std.testing.expect(r.failed);
        try std.testing.expectEqualStrings("MCP error -32000: " ++ http.no_answer_text, r.text);
        try std.testing.expect(!k.c.isClosed());
        const ping = try k.c.request(sv.a(), "ping", null, .{ .deadline_ms = client.awakeMs(io) + 3000 });
        try std.testing.expect(ping == .result);
    }
}

test "M3a R18: Esc against a server slow to take the cancel notice leaves the server ready" {
    const sv = try Served.start("{\"mode\":\"http\",\"port_file\":\"PORT\",\"log\":\"LOG\",\"hang_tool\":\"echo\",\"hang_notifications\":true}");
    defer sv.deinit();
    const k = try Link.open(sv.url, &.{}, null, &.{});
    defer k.deinit();
    var why: []const u8 = "";
    _ = try k.c.connect(sv.a(), 3000, &why);
    var cancel: std.atomic.Value(bool) = .init(false);
    const Esc = struct {
        fn later(flag: *std.atomic.Value(bool)) Io.Cancelable!void {
            try io.sleep(.fromMilliseconds(200), .awake);
            flag.store(true, .release);
        }
    };
    var g: Io.Group = .init;
    defer g.cancel(io);
    try g.concurrent(io, Esc.later, .{&cancel});
    try std.testing.expectError(error.Cancelled, k.c.call(sv.a(), "echo", "{}", &cancel));
    _ = try sv.p.waitLog("\"method\":\"notifications/cancelled\"", 3000);
    // The notice's POST is given up after 1 s, and the call's own POST ended with Esc.
    const t0 = Io.Timestamp.now(io, .awake).toMilliseconds();
    while (k.h.later_jobs.load(.acquire) != 0) {
        if (Io.Timestamp.now(io, .awake).toMilliseconds() - t0 > 3000) return error.Timeout;
        try io.sleep(.fromMilliseconds(20), .awake);
    }
    try waitNoRequests(k.h, 2000);
    try std.testing.expect(!k.c.isClosed());
    const ping = try k.c.request(sv.a(), "ping", null, .{ .deadline_ms = client.awakeMs(io) + 3000 });
    try std.testing.expect(ping == .result);
}

const hung_request = "{\"jsonrpc\":\"2.0\",\"id\":77,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\",\"arguments\":{}}}";

test "M3a R17: shutdown stops waiting for a POST that no cancel reaches; when it comes back it touches nothing and no DELETE is sent" {
    const sv = try Served.start("{\"mode\":\"http\",\"port_file\":\"PORT\",\"log\":\"LOG\",\"session_id\":\"sess-1\"}");
    defer sv.deinit();
    // By hand, not `Link`: the transport outlives `destroy` here, and the client and the
    // `net.Client` are freed while its stuck task still waits, as on cx's exit.
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var net_client = try shared.net.Client.init(gpa, io, &env);
    var c = client.Client.init(gpa, io, "web");
    const h = try http.Http.create(gpa, io, &net_client, &c, .{ .url = sv.url, .bearer = "tok-123", .timeout_ms = 3000 });
    c.attach(h.transport());
    var why: []const u8 = "";
    _ = try c.connect(sv.a(), 3000, &why);
    // As a host lookup does: no cancel reaches it for 2.5 s.
    h.test_stall_ms = 2500;
    const t = h.transport();
    try t.send(t.ctx, hung_request);
    try io.sleep(.fromMilliseconds(100), .awake);
    const t0 = Io.Timestamp.now(io, .awake).toMilliseconds();
    h.shutdown();
    const took = Io.Timestamp.now(io, .awake).toMilliseconds() - t0;
    try std.testing.expect(took < 1500);
    try std.testing.expect(h.isLeaked());
    // Its secrets are wiped at once, though its memory stays.
    h.destroy();
    try std.testing.expect(std.mem.allEqual(u8, h.auth.?, 0));
    try std.testing.expect(std.mem.allEqual(u8, h.session.?, 0));
    // What the caller frees after `destroy`, freed while the task is stuck.
    c.deinit();
    net_client.deinit();
    // The stuck POST came back and stopped at the `shut` check: not at a header check (the
    // wiped token), not at the server. And `stopTask` sent no DELETE.
    const got = h.reclaimForTest();
    try std.testing.expectEqual(@as(u32, 1), got.turned_back);
    try std.testing.expectEqual(@as(u32, 0), got.deletes);
    const log = try sv.p.log();
    try std.testing.expect(std.mem.indexOf(u8, log, "\"id\":77") == null);
    try std.testing.expect(std.mem.indexOf(u8, log, "\"method\":\"DELETE\"") == null);
}

test "M3a R17: shutdown ends a POST to a listener that never accepts, without leaking" {
    var lb = try shared.net.Loopback.listen(io);
    defer lb.deinit(io);
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/mcp", .{lb.port()});
    const k = try Link.open(url, &.{}, null, &.{});
    defer k.deinit();
    const t = k.h.transport();
    try t.send(t.ctx, hung_request);
    try io.sleep(.fromMilliseconds(200), .awake);
    const t0 = Io.Timestamp.now(io, .awake).toMilliseconds();
    k.h.shutdown();
    try std.testing.expect(Io.Timestamp.now(io, .awake).toMilliseconds() - t0 < 1000);
    try std.testing.expect(!k.h.isLeaked());
    try std.testing.expect(!k.c.isClosed());
}

test "M3a R17: the manager reports a transport that had to leave a stuck task, and not one that ended" {
    const sv = try Served.start("{\"mode\":\"http\",\"port_file\":\"PORT\",\"log\":\"LOG\",\"session_id\":\"sess-1\"}");
    defer sv.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var net_client = try shared.net.Client.init(gpa, io, &env);
    defer net_client.deinit();
    const remote: config.McpServer = .{ .name = "web", .kind = .{ .remote = .{ .url = sv.url } }, .timeout_ms = 3000, .source = "/test/config.jsonc" };
    for ([_]bool{ false, true }) |stuck| {
        var m = try manager.Manager.init(gpa, io, &env, &net_client, &.{remote}, &.{});
        defer m.deinit();
        try m.start(.{ .home = sv.p.base, .root = sv.p.base, .user_path = "/usr/bin:/bin", .project_path = null }, false);
        try m.waitStarting(null);
        const h = m.servers[0].conn.?.http.?;
        const Call = struct {
            fn run(mm: *manager.Manager) void {
                var arena = std.heap.ArenaAllocator.init(gpa);
                defer arena.deinit();
                _ = mm.call(arena.allocator(), "web", "echo", "{}", null) catch {};
            }
        };
        var g: Io.Group = .init;
        defer g.cancel(io);
        if (stuck) {
            // As a host lookup does: no cancel reaches the call's POST for 2.5 s.
            h.test_stall_ms = 2500;
            try g.concurrent(io, Call.run, .{&m});
            try io.sleep(.fromMilliseconds(150), .awake);
        }
        const t0 = Io.Timestamp.now(io, .awake).toMilliseconds();
        m.shutdown();
        try std.testing.expect(Io.Timestamp.now(io, .awake).toMilliseconds() - t0 < 2000);
        try std.testing.expectEqual(stuck, m.leaked());
        try g.await(io);
        // The transport kept its memory for the stuck task: freed here once it came back.
        if (stuck) try std.testing.expectEqual(@as(u32, 1), h.reclaimForTest().turned_back);
    }
}
