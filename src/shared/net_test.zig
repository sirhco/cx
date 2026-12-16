//! Loopback tests of `net.zig`, kept apart so that `net.zig` stays well under 1,500 lines.
const std = @import("std");
const net = @import("net.zig");
const secret = @import("secret.zig");
const Client = net.Client;
const Loopback = net.Loopback;
const Request = net.Request;

/// Fails a test that blocks on a socket for longer than 10 s instead of hanging
/// the suite. Run it with `io.concurrent` and cancel it when the test ends.
fn watchdog(io: std.Io) void {
    io.sleep(.fromSeconds(10), .awake) catch return;
    @panic("net test timed out after 10 s");
}

test "open returns the status and Retry-After of a loopback response" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    var lb = try Loopback.listen(io);
    defer lb.deinit(io);
    const Server = struct {
        fn serve(l: *Loopback, i: std.Io) void {
            const target = l.acceptRequestTarget(std.testing.allocator, i) catch return;
            std.testing.allocator.free(target);
            l.respondRaw(i, "HTTP/1.1 429 Too Many Requests\r\nRetry-After: 7\r\nContent-Length: 4\r\nConnection: close\r\n\r\nslow") catch {};
        }
    };
    var fut = try io.concurrent(Server.serve, .{ &lb, io });
    defer fut.cancel(io);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var c = try Client.init(gpa, io, &env);
    defer c.deinit();
    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/x", .{lb.port()});
    defer gpa.free(url);
    var s = try c.open(.GET, url, &.{}, null);
    defer s.deinit();
    try std.testing.expectEqual(@as(u16, 429), s.status);
    try std.testing.expectEqual(@as(?u64, 7000), s.retryAfterMs());
}

test "acceptRequestTarget returns the request target" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    var lb = try Loopback.listen(io);
    defer lb.deinit(io);
    const Client2 = struct {
        fn hit(port: u16, i: std.Io) void {
            var env: std.process.Environ.Map = .init(std.testing.allocator);
            defer env.deinit();
            var c = Client.init(std.testing.allocator, i, &env) catch return;
            defer c.deinit();
            const u = std.fmt.allocPrint(std.testing.allocator, "http://127.0.0.1:{d}/callback?code=abc&state=s1", .{port}) catch return;
            defer std.testing.allocator.free(u);
            const f = c.fetchAll(std.testing.allocator, .GET, u, &.{}, null, 4096) catch return;
            std.testing.allocator.free(f.body);
        }
    };
    var fut = try io.concurrent(Client2.hit, .{ lb.port(), io });
    defer fut.cancel(io);
    const target = try lb.acceptRequestTarget(gpa, io);
    defer gpa.free(target);
    try lb.respondHtml(io, "<p>ok</p>");
    try std.testing.expectEqualStrings("/callback?code=abc&state=s1", target);
}

test "fetchAll reads the body and stops at the limit" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    var lb = try Loopback.listen(io);
    defer lb.deinit(io);
    const Server = struct {
        fn serve(l: *Loopback, i: std.Io) void {
            for (0..2) |_| {
                const target = l.acceptRequestTarget(std.testing.allocator, i) catch return;
                std.testing.allocator.free(target);
                l.respondRaw(i, "HTTP/1.1 200 OK\r\nContent-Length: 11\r\nConnection: close\r\n\r\nhello world") catch {};
            }
        }
    };
    var fut = try io.concurrent(Server.serve, .{ &lb, io });
    defer fut.cancel(io);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var c = try Client.init(gpa, io, &env);
    defer c.deinit();
    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/x", .{lb.port()});
    defer gpa.free(url);
    const f = try c.fetchAll(gpa, .GET, url, &.{}, null, 4096);
    defer gpa.free(f.body);
    try std.testing.expectEqual(@as(u16, 200), f.status);
    try std.testing.expectEqualStrings("hello world", f.body);
    try std.testing.expectError(error.StreamTooLong, c.fetchAll(gpa, .GET, url, &.{}, null, 5));
}

test "postForm sends one form Content-Type and the form body" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    var lb = try Loopback.listen(io);
    defer lb.deinit(io);
    const Server = struct {
        fn serve(l: *Loopback, i: std.Io, got: *?Request) void {
            const req = l.acceptRequest(std.testing.allocator, i, 4096) catch return;
            got.* = req;
            l.respondRaw(i, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok") catch {};
        }
    };
    var got: ?Request = null;
    defer if (got) |*r| r.deinit(gpa);
    var fut = try io.concurrent(Server.serve, .{ &lb, io, &got });
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var c = try Client.init(gpa, io, &env);
    defer c.deinit();
    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/token", .{lb.port()});
    defer gpa.free(url);
    const f = try c.postForm(gpa, url, "a=1&b=x%20y", 4096);
    defer secret.zeroAndFree(gpa, f.body);
    fut.await(io);
    try std.testing.expectEqual(@as(u16, 200), f.status);
    try std.testing.expectEqualStrings("ok", f.body);
    const req = got orelse return error.NoRequest;
    try std.testing.expectEqualStrings("POST", req.method);
    try std.testing.expectEqualStrings("/token", req.target);
    try std.testing.expectEqual(@as(usize, 1), req.content_type_count);
    try std.testing.expectEqualStrings("application/x-www-form-urlencoded", req.content_type);
    try std.testing.expectEqualStrings("a=1&b=x%20y", req.body);
    // The body is read as it comes, so no encoding may be asked for.
    try std.testing.expect(std.mem.indexOf(u8, req.head, "accept-encoding: identity\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, req.head, "gzip") == null);
}

test "postJson sends one JSON Content-Type and the body, and returns an error status" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    var lb = try Loopback.listen(io);
    defer lb.deinit(io);
    const Server = struct {
        fn serve(l: *Loopback, i: std.Io, got: *?Request) void {
            const req = l.acceptRequest(std.testing.allocator, i, 4096) catch return;
            got.* = req;
            l.respondRaw(i, "HTTP/1.1 403 Forbidden\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}") catch {};
        }
    };
    var got: ?Request = null;
    defer if (got) |*r| r.deinit(gpa);
    var fut = try io.concurrent(Server.serve, .{ &lb, io, &got });
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var c = try Client.init(gpa, io, &env);
    defer c.deinit();
    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/token", .{lb.port()});
    defer gpa.free(url);
    const f = try c.postJson(gpa, url, "{\"a\":1}", 4096);
    defer secret.zeroAndFree(gpa, f.body);
    fut.await(io);
    try std.testing.expectEqual(@as(u16, 403), f.status);
    try std.testing.expectEqualStrings("{}", f.body);
    const req = got orelse return error.NoRequest;
    try std.testing.expectEqualStrings("POST", req.method);
    try std.testing.expectEqualStrings("/token", req.target);
    try std.testing.expectEqual(@as(usize, 1), req.content_type_count);
    try std.testing.expectEqualStrings("application/json", req.content_type);
    try std.testing.expectEqualStrings("{\"a\":1}", req.body);
}

test "M3a R15: open keeps the Content-Type and the Mcp-Session-Id, also after the body is read" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    var lb = try Loopback.listen(io);
    defer lb.deinit(io);
    const Server = struct {
        fn serve(l: *Loopback, i: std.Io) void {
            const replies = [_][]const u8{
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\nMcp-Session-Id: sess-1\r\nContent-Length: 6\r\nConnection: close\r\n\r\ndata:\n",
                "HTTP/1.1 200 OK\r\nmcp-session-id: " ++ @as([1100]u8, @splat('s')) ++ "\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
                "HTTP/1.1 202 Accepted\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            };
            for (replies) |r| {
                const target = l.acceptRequestTarget(std.testing.allocator, i) catch return;
                std.testing.allocator.free(target);
                l.respondRaw(i, r) catch {};
            }
        }
    };
    var fut = try io.concurrent(Server.serve, .{ &lb, io });
    defer fut.cancel(io);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var c = try Client.init(gpa, io, &env);
    defer c.deinit();
    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/mcp", .{lb.port()});
    defer gpa.free(url);
    {
        var s = try c.open(.POST, url, &.{}, "{}");
        defer s.deinit();
        const body = try s.reader().allocRemaining(gpa, .limited(64));
        defer gpa.free(body);
        try std.testing.expectEqualStrings("data:\n", body);
        try std.testing.expectEqualStrings("text/event-stream; charset=utf-8", s.content_type);
        try std.testing.expectEqualStrings("sess-1", s.session_id.?);
    }
    {
        var s = try c.open(.POST, url, &.{}, "{}");
        defer s.deinit();
        try std.testing.expectEqual(@as(usize, net.max_session_id_bytes + 1), s.session_id.?.len);
        try std.testing.expectEqualStrings("", s.content_type);
    }
    {
        var s = try c.open(.POST, url, &.{}, "{}");
        defer s.deinit();
        try std.testing.expectEqual(@as(u16, 202), s.status);
        try std.testing.expect(s.session_id == null);
    }
}

test "M3a R4: open refuses a header name or value with a CR, LF or NUL before anything is sent" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var c = try Client.init(gpa, io, &env);
    defer c.deinit();
    // Port 1: nothing listens there, so only a refusal before connecting gives this error.
    for ([_]net.Header{
        .{ .name = "x-test", .value = "a\x00b" },
        .{ .name = "x-test", .value = "a\rb" },
        .{ .name = "x-test", .value = "a\nX-Evil: 1" },
        .{ .name = "x-te\nst", .value = "v" },
        .{ .name = "x-te\x00st", .value = "v" },
    }) |h| {
        try std.testing.expectError(error.InvalidHeader, c.open(.POST, "http://127.0.0.1:1/mcp", &.{h}, "{}"));
        try std.testing.expectError(error.InvalidHeader, c.open(.DELETE, "http://127.0.0.1:1/mcp", &.{ .{ .name = "accept", .value = "*/*" }, h }, null));
    }
}
