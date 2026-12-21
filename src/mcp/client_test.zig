//! Tests of `client.zig` against the fake MCP server over stdio.
const std = @import("std");
const Io = std.Io;
const client = @import("client.zig");
const stdio = @import("stdio.zig");
const support = @import("stdio_test.zig");

const io = std.testing.io;
const gpa = std.testing.allocator;

pub const Conn = struct {
    client: client.Client,
    server: *stdio.Stdio,
    env: std.process.Environ.Map,
    arena: std.heap.ArenaAllocator,

    pub fn start(p: *support.Place, script: []const u8) !*Conn {
        const k = try gpa.create(Conn);
        errdefer gpa.destroy(k);
        k.* = .{ .client = .init(gpa, io, "fake"), .server = undefined, .env = .init(gpa), .arena = .init(gpa) };
        errdefer k.env.deinit();
        errdefer k.arena.deinit();
        k.server = try stdio.Stdio.start(gpa, io, .{ .argv = &.{ try support.fakePath(p.arena.allocator()), try p.script("script.json", script) }, .cwd = p.base, .env = &k.env }, k.client.sink());
        k.client.attach(client.stdioTransport(k.server));
        return k;
    }

    pub fn connect(k: *Conn, timeout_ms: u32) !client.Catalog {
        var why: []const u8 = "";
        return k.client.connect(k.arena.allocator(), timeout_ms, &why) catch |e| {
            if (e == error.Failed) std.debug.print("connect failed: {s}\n", .{why});
            return e;
        };
    }

    pub fn failure(k: *Conn, timeout_ms: u32) ![]const u8 {
        var why: []const u8 = "";
        _ = k.client.connect(k.arena.allocator(), timeout_ms, &why) catch |e| {
            try std.testing.expectEqual(error.Failed, e);
            return why;
        };
        return error.TestExpectedFailure;
    }

    pub fn stop(k: *Conn) void {
        k.server.destroy();
        k.client.deinit();
        k.env.deinit();
        k.arena.deinit();
        gpa.destroy(k);
    }
};

fn has(text: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, text, needle) != null;
}

test "R10: each accepted protocol version connects, and the instructions are kept" {
    for ([_][]const u8{ "2025-06-18", "2025-03-26", "2024-11-05" }) |ver| {
        var p = try support.Place.init();
        defer p.deinit();
        const k = try Conn.start(&p, try std.fmt.allocPrint(p.arena.allocator(), "{{\"log\":\"LOG\",\"version\":\"{s}\",\"instructions\":\"Use echo.\"}}", .{ver}));
        defer k.stop();
        const cat = try k.connect(5000);
        try std.testing.expectEqualStrings(ver, cat.version);
        try std.testing.expectEqualStrings("Use echo.", cat.instructions);
        try std.testing.expectEqual(@as(usize, 1), cat.entries.len);
        try std.testing.expectEqualStrings("mcp__fake__echo", cat.entries[0].name);
        try std.testing.expectEqualStrings("echo", cat.entries[0].tool);
        try std.testing.expectEqualStrings("[MCP fake] Echoes its arguments.", cat.entries[0].description);
        const log = try p.waitLog("\"method\":\"tools/list\"", 5000);
        const init_at = std.mem.indexOf(u8, log, "\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"cx\"").?;
        const note_at = std.mem.indexOf(u8, log, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}").?;
        try std.testing.expect(init_at < note_at and note_at < std.mem.indexOf(u8, log, "\"method\":\"tools/list\"").?);
    }
}

test "R10: an unknown version fails the server; one that never answers fails in time" {
    var p = try support.Place.init();
    defer p.deinit();
    const k = try Conn.start(&p, "{\"version\":\"1999-01-01\"}");
    defer k.stop();
    try std.testing.expectEqualStrings("the server's protocol version 1999-01-01 is not supported", try k.failure(5000));
    var q = try support.Place.init();
    defer q.deinit();
    const m = try Conn.start(&q, "{\"mute\":true}");
    defer m.stop();
    const t0 = Io.Timestamp.now(io, .awake).toMilliseconds();
    try std.testing.expectEqualStrings("no answer within 300 ms", try m.failure(300));
    try std.testing.expect(Io.Timestamp.now(io, .awake).toMilliseconds() - t0 < 5000);
}

test "R11: pages are joined; a repeated cursor stops with a note; past 1,000 tools are left out" {
    var p = try support.Place.init();
    defer p.deinit();
    const k = try Conn.start(&p, "{\"tools\":[],\"tool_count\":5,\"page_size\":2}");
    defer k.stop();
    const cat = try k.connect(5000);
    try std.testing.expectEqual(@as(usize, 5), cat.entries.len);
    try std.testing.expectEqualStrings("mcp__fake__t5", cat.entries[4].name);
    try std.testing.expectEqual(@as(usize, 0), cat.notes.len);

    var q = try support.Place.init();
    defer q.deinit();
    const r = try Conn.start(&q, "{\"tools\":[],\"tool_count\":6,\"page_size\":2,\"repeat_cursor\":true}");
    defer r.stop();
    const rep = try r.connect(5000);
    try std.testing.expectEqual(@as(usize, 4), rep.entries.len);
    try std.testing.expectEqualStrings("the tool list stopped at a repeated cursor", rep.notes[0]);

    var s = try support.Place.init();
    defer s.deinit();
    const many = try Conn.start(&s, "{\"tools\":[],\"tool_count\":1001}");
    defer many.stop();
    const lots = try many.connect(10_000);
    try std.testing.expectEqual(@as(usize, client.max_tools), lots.entries.len);
    try std.testing.expectEqualStrings("left out past the first 1,000 tools: 1", lots.notes[0]);
}

test "R11: tool entries past 4 MiB are left out with a note" {
    var p = try support.Place.init();
    defer p.deinit();
    const k = try Conn.start(&p, "{\"tools\":[],\"tool_count\":80,\"schema_pad\":60000,\"page_size\":10}");
    defer k.stop();
    const cat = try k.connect(30_000);
    try std.testing.expect(cat.entries.len < 80 and cat.entries.len > 60);
    var kept: usize = 0;
    for (cat.entries) |e| kept += e.name.len + e.description.len + e.schema_json.len;
    try std.testing.expect(kept <= client.max_kept_bytes);
    const want = try std.fmt.allocPrint(p.arena.allocator(), "left out past 4 MiB of tool entries: {d}", .{80 - cat.entries.len});
    try std.testing.expectEqualStrings(want, cat.notes[0]);
}

test "R5, R21: clashes, bad and too deeply nested schemas and empty names are left out with notes; descriptions are cleaned" {
    var p = try support.Place.init();
    defer p.deinit();
    const k = try Conn.start(&p,
        \\{"tools":[{"name":"a.b"},{"name":"a b"},{"name":"arr","schema":{"type":"array"}},{"name":"deep","schema":{"type":"object","d":[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]}},{"name":""},{"name":"ok","description":"Fine\u001b[31m red"}]}
    );
    defer k.stop();
    const cat = try k.connect(5000);
    try std.testing.expectEqual(@as(usize, 2), cat.entries.len);
    try std.testing.expectEqualStrings("mcp__fake__a_b", cat.entries[0].name);
    try std.testing.expectEqualStrings("[MCP fake] Fine red", cat.entries[1].description);
    try std.testing.expectEqual(@as(usize, 4), cat.notes.len);
    try std.testing.expectEqualStrings("tool a b is left out: its name mcp__fake__a_b is already taken by the tool a.b", cat.notes[0]);
    try std.testing.expectEqualStrings("tool arr is left out: its inputSchema is not an object of type \"object\" of at most 64 KiB", cat.notes[1]);
    try std.testing.expectEqualStrings("tool deep is left out: its inputSchema is too deeply nested (over 64 levels)", cat.notes[2]);
    try std.testing.expectEqualStrings("a tool with no name is left out", cat.notes[3]);
}

test "R19: ping is answered; other server requests get -32601; list_changed is noted" {
    for ([_]struct { []const u8, []const u8 }{
        .{ "ping", "{\"jsonrpc\":\"2.0\",\"id\":\"s-1\",\"result\":{}}" },
        .{ "sampling/createMessage", "{\"jsonrpc\":\"2.0\",\"id\":\"s-1\",\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}" },
    }) |c| {
        var p = try support.Place.init();
        defer p.deinit();
        const k = try Conn.start(&p, try std.fmt.allocPrint(p.arena.allocator(), "{{\"log\":\"LOG\",\"server_request\":\"{s}\",\"list_changed_after_calls\":1}}", .{c[0]}));
        defer k.stop();
        _ = try k.connect(5000);
        _ = try p.waitLog(c[1], 5000);
        try std.testing.expect(!k.client.list_changed.load(.acquire));
        _ = try k.client.call(k.arena.allocator(), "echo", "{}", null);
        const t0 = Io.Timestamp.now(io, .awake).toMilliseconds();
        while (!k.client.list_changed.load(.acquire)) {
            if (Io.Timestamp.now(io, .awake).toMilliseconds() - t0 > 5000) return error.Timeout;
            try io.sleep(.fromMilliseconds(10), .awake);
        }
    }
}

test "R18, R23: a call gives its text; an error reply and isError are failed results" {
    var p = try support.Place.init();
    defer p.deinit();
    const k = try Conn.start(&p, "{\"tools\":[{\"name\":\"echo\"},{\"name\":\"fail\"}]}");
    defer k.stop();
    _ = try k.connect(5000);
    const a = k.arena.allocator();
    const ok = try k.client.call(a, "echo", "{\"x\":1}", null);
    try std.testing.expectEqualStrings("echo {\"x\":1}", ok.text);
    try std.testing.expect(!ok.failed);
    const bad = try k.client.call(a, "fail", "{}", null);
    try std.testing.expect(bad.failed);
    var q = try support.Place.init();
    defer q.deinit();
    const e = try Conn.start(&q, "{\"error_reply\":true}");
    defer e.stop();
    _ = try e.connect(5000);
    const err = try e.client.call(e.arena.allocator(), "echo", "{}", null);
    try std.testing.expectEqualStrings("MCP error -32000: boom echo {}", err.text);
    try std.testing.expect(err.failed);
}

test "R18: Esc ends a call that never answers at once and sends notifications/cancelled" {
    var p = try support.Place.init();
    defer p.deinit();
    const k = try Conn.start(&p, "{\"log\":\"LOG\",\"hang_tool\":\"echo\"}");
    defer k.stop();
    _ = try k.connect(5000);
    var cancel: std.atomic.Value(bool) = .init(false);
    const Esc = struct {
        fn later(flag: *std.atomic.Value(bool)) Io.Cancelable!void {
            try io.sleep(.fromMilliseconds(200), .awake);
            flag.store(true, .release);
        }
    };
    var g: Io.Group = .init;
    try g.concurrent(io, Esc.later, .{&cancel});
    defer g.cancel(io);
    try std.testing.expectError(error.Cancelled, k.client.call(k.arena.allocator(), "echo", "{}", &cancel));
    _ = try p.waitLog("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":3,\"reason\":\"cancelled by the user\"}}", 5000);
}

var fake_now: std.atomic.Value(u64) = .init(0);
fn fastClock(_: Io) u64 {
    return fake_now.fetchAdd(60_000, .monotonic);
}

test "R18: a call with no result in 5 minutes fails with the server's name" {
    var p = try support.Place.init();
    defer p.deinit();
    const k = try Conn.start(&p, "{\"log\":\"LOG\",\"hang_tool\":\"echo\"}");
    defer k.stop();
    _ = try k.connect(5000);
    k.client.clock = fastClock;
    const r = try k.client.call(k.arena.allocator(), "echo", "{}", null);
    try std.testing.expectEqualStrings("no result from MCP server fake in 5 minutes", r.text);
    try std.testing.expect(r.failed);
    _ = try p.waitLog("\"reason\":\"timed out\"", 5000);
}

fn stopAndSet(k: *Conn, done: *Io.Event) void {
    k.stop();
    done.set(io);
}

test "R17: a server that floods pings and never reads its stdin still shuts down within 5 s" {
    var p = try support.Place.init();
    defer p.deinit();
    const k = try Conn.start(&p, "{\"log\":\"LOG\",\"never_read\":true,\"flood_pings\":20000,\"linger_ms\":30000}");
    _ = try p.waitLog("\"event\":\"flood_started\"", 5000);
    // 20,000 answers of ~40 bytes are far past a pipe's 16–64 KiB: by now the output task is
    // stuck writing one, holding the write lock.
    try io.sleep(.fromMilliseconds(1000), .awake);
    const pid = k.server.pid();
    var done: Io.Event = .unset;
    var task = try io.concurrent(stopAndSet, .{ k, &done });
    done.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(5000), .clock = .awake } }) catch |e| {
        // Without the fix `shutdown` waits on the lock for ever: end the server so that the
        // test can finish, and fail.
        std.posix.kill(pid, .KILL) catch {};
        task.await(io);
        return e;
    };
    task.await(io);
}

test "R18: Esc ends a request that a server which never reads holds in a full pipe" {
    var p = try support.Place.init();
    defer p.deinit();
    const k = try Conn.start(&p, "{\"log\":\"LOG\",\"never_read\":true,\"linger_ms\":30000}");
    defer k.stop();
    _ = try p.waitLog("\"event\":\"flood_started\"", 5000);
    const a = k.arena.allocator();
    const big = try a.alloc(u8, 1 << 20);
    @memset(big, 'x');
    // 1 MiB is far past a pipe's 16–64 KiB: the write blocks.
    const params = try std.fmt.allocPrint(a, "{{\"name\":\"echo\",\"arguments\":{{\"x\":\"{s}\"}}}}", .{big});
    const Req = struct {
        fn run(kk: *Conn, body: []const u8, flag: *std.atomic.Value(bool), got: *?anyerror, done: *Io.Event) void {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            const now: u64 = @intCast(Io.Timestamp.now(io, .awake).toMilliseconds());
            got.* = if (kk.client.request(arena.allocator(), "tools/call", body, .{ .deadline_ms = now + 60_000, .cancel = flag, .notify = true })) |_| null else |e| e;
            done.set(io);
        }
    };
    var cancel: std.atomic.Value(bool) = .init(false);
    var got: ?anyerror = null;
    var done: Io.Event = .unset;
    var task = try io.concurrent(Req.run, .{ k, params, &cancel, &got, &done });
    try io.sleep(.fromMilliseconds(300), .awake);
    cancel.store(true, .release);
    const pid = k.server.pid();
    done.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(3000), .clock = .awake } }) catch |e| {
        // Without `sendWatched` the turn waits on the pipe for ever: end the server and fail.
        std.posix.kill(pid, .KILL) catch {};
        task.await(io);
        return e;
    };
    task.await(io);
    try std.testing.expectEqual(@as(?anyerror, error.Cancelled), got);
    try std.testing.expectEqualStrings("cx stopped in the middle of a message", (try k.client.closedReason(a)).?);
}

test "R20: a server that exits fails its waiting requests with the reason" {
    var p = try support.Place.init();
    defer p.deinit();
    const k = try Conn.start(&p, "{\"crash_after_calls\":1}");
    defer k.stop();
    _ = try k.connect(5000);
    _ = try k.client.call(k.arena.allocator(), "echo", "{}", null);
    const t0 = Io.Timestamp.now(io, .awake).toMilliseconds();
    while ((try k.client.closedReason(k.arena.allocator())) == null) {
        if (Io.Timestamp.now(io, .awake).toMilliseconds() - t0 > 5000) return error.Timeout;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try std.testing.expectEqualStrings("the server exited with code 3", (try k.client.closedReason(k.arena.allocator())).?);
    try std.testing.expectError(error.Closed, k.client.call(k.arena.allocator(), "echo", "{}", null));
}

test "C1 R22: over stdio, a request with an id of 1.5 or true is answered -32600 and the server stays ready; a line that is not JSON still fails it" {
    for ([_][]const u8{ "1.5", "true" }) |id| {
        var p = try support.Place.init();
        defer p.deinit();
        const a = p.arena.allocator();
        const line = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"method\":\"sampling/createMessage\"}}", .{id});
        const k = try Conn.start(&p, try std.fmt.allocPrint(a, "{{\"log\":\"LOG\",\"raw_line\":{f}}}", .{std.json.fmt(line, .{})}));
        defer k.stop();
        _ = try k.connect(5000);
        _ = try p.waitLog("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"Invalid Request\"}}", 5000);
        try std.testing.expect(!k.client.isClosed());
        const res = try k.client.call(k.arena.allocator(), "echo", "{}", null);
        try std.testing.expect(!res.failed);
    }
    var p = try support.Place.init();
    defer p.deinit();
    const k = try Conn.start(&p, "{\"raw_line\":\"not json\",\"linger_ms\":30000}");
    defer k.stop();
    _ = try k.failure(5000);
    try std.testing.expectEqualStrings("protocol error: the server sent a line that is not a JSON-RPC message", (try k.client.closedReason(k.arena.allocator())).?);
}
