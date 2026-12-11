//! The only file allowed to use std.http / std.Io.net (scripts/check-network-egress.sh).
//!
//! Proxies come from `HTTPS_PROXY`/`HTTP_PROXY`/`ALL_PROXY` (and lowercase forms) through
//! std's `initDefaultProxies`. std ignores `NO_PROXY`, so this file applies it: requests to
//! hosts that match `NO_PROXY` (falling back to `no_proxy`), and to `localhost`, `127.0.0.1`
//! and `::1`, go through a second client that has no proxies.
//! Redirects are never followed (see `Client.open`).
const std = @import("std");
const build_options = @import("build_options");
const secret = @import("secret.zig");

pub const Header = std.http.Header;
const user_agent = "cx/" ++ build_options.version;

pub const Client = struct {
    /// Uses the proxies from the environment.
    http: std.http.Client,
    /// Never uses a proxy: loopback and `NO_PROXY` hosts.
    direct: std.http.Client,
    /// Owns the proxy settings and the copy of `NO_PROXY`.
    arena: std.heap.ArenaAllocator,
    no_proxy: []const u8,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) !Client {
        var self: Client = .{
            .http = .{ .allocator = gpa, .io = io },
            .direct = .{ .allocator = gpa, .io = io },
            .arena = .init(gpa),
            .no_proxy = "",
        };
        errdefer self.arena.deinit();
        try self.http.initDefaultProxies(self.arena.allocator(), env);
        if (env.get("NO_PROXY") orelse env.get("no_proxy")) |list|
            self.no_proxy = try self.arena.allocator().dupe(u8, list);
        return self;
    }

    pub fn deinit(self: *Client) void {
        self.http.deinit();
        self.direct.deinit();
        self.arena.deinit();
    }

    /// The client for `uri`: `direct` for loopback and `NO_PROXY` hosts, else `http`.
    fn pick(self: *Client, uri: std.Uri) *std.http.Client {
        const component = uri.host orelse return &self.http;
        var buf: [std.Io.net.HostName.max_len]u8 = undefined;
        var host = component.toRaw(&buf) catch return &self.http;
        if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') host = host[1 .. host.len - 1];
        host = std.mem.trimEnd(u8, host, ".");
        for ([_][]const u8{ "localhost", "127.0.0.1", "::1" }) |lo| {
            if (std.ascii.eqlIgnoreCase(host, lo)) return &self.direct;
        }
        return if (noProxyMatch(self.no_proxy, host)) &self.direct else &self.http;
    }

    /// Sends the request and waits for the response head. The Stream is heap-allocated
    /// so the Response and its reader can point into stable buffers.
    ///
    /// Redirects are never followed: a 3xx comes back as `Stream.status`. std would
    /// resend `headers` (credentials included) to whatever host the `Location` names,
    /// so a caller that wants a redirect must check the target and follow it itself.
    pub fn open(self: *Client, method: std.http.Method, url: []const u8, headers: []const Header, body: ?[]const u8) !Stream {
        return self.openTyped(method, url, headers, body, "application/json");
    }

    /// `open` with the Content-Type sent for `body` (ignored when there is none).
    fn openTyped(self: *Client, method: std.http.Method, url: []const u8, headers: []const Header, body: ?[]const u8, content_type: []const u8) !Stream {
        const gpa = self.http.allocator;
        const uri = try std.Uri.parse(url);
        const client = self.pick(uri);
        const st = try gpa.create(State);
        errdefer gpa.destroy(st);
        st.gpa = gpa;
        st.req = try client.request(method, uri, .{
            .extra_headers = headers,
            .headers = .{
                .user_agent = .{ .override = user_agent },
                .content_type = if (body != null) .{ .override = content_type } else .default,
            },
            .keep_alive = false,
            .redirect_behavior = .unhandled,
        });
        errdefer st.req.deinit();
        if (body) |b| {
            const owned = try gpa.dupe(u8, b); // sendBodyComplete takes []u8
            defer secret.zeroAndFree(gpa, owned); // a body may hold a credential
            try st.req.sendBodyComplete(owned);
        } else try st.req.sendBodiless();
        st.resp = try st.req.receiveHead(&.{}); // redirects are unhandled, so no buffer
        return .{ .state = st, .status = @backingInt(st.resp.head.status) };
    }

    /// Reads the whole body, up to `limit` bytes. The caller frees `body` with `gpa`.
    pub fn fetchAll(self: *Client, gpa: std.mem.Allocator, method: std.http.Method, url: []const u8, headers: []const Header, body: ?[]const u8, limit: usize) !Fetched {
        var s = try self.open(method, url, headers, body);
        defer s.deinit();
        const bytes = try s.reader().allocRemaining(gpa, .limited(limit));
        return .{ .status = s.status, .body = bytes };
    }
    /// POSTs `form` (already `application/x-www-form-urlencoded`) and reads the whole
    /// response body, up to `limit` bytes. For OAuth token endpoints: the form holds
    /// codes and secrets, and the body holds tokens, so the body is read through
    /// `secret.Wiping` and the caller frees it with `secret.zeroAndFree(gpa, body)`.
    /// A 3xx is returned as its status, never followed.
    pub fn postForm(self: *Client, gpa: std.mem.Allocator, url: []const u8, form: []const u8, limit: usize) !Fetched {
        var s = try self.openTyped(.POST, url, &.{.{ .name = "accept", .value = "application/json" }}, form, "application/x-www-form-urlencoded");
        defer s.deinit();
        const bytes = try secret.allocRemaining(gpa, s.reader(), .limited(limit));
        return .{ .status = s.status, .body = bytes };
    }
};

pub const Fetched = struct { status: u16, body: []u8 };

/// One request read by `Loopback.acceptRequest`. Free it with `deinit`.
pub const Request = struct {
    method: []u8,
    target: []u8,
    /// The last Content-Type header, or empty.
    content_type: []u8,
    content_type_count: usize,
    body: []u8,
    /// The header lines, each ending in `\n`, without the request line. Headers
    /// may carry credentials, so `deinit` wipes them.
    head: []u8,

    pub fn deinit(self: *Request, gpa: std.mem.Allocator) void {
        gpa.free(self.method);
        gpa.free(self.target);
        gpa.free(self.content_type);
        secret.zeroAndFree(gpa, self.body);
        secret.zeroAndFree(gpa, self.head);
    }
};

const State = struct {
    gpa: std.mem.Allocator,
    req: std.http.Client.Request,
    resp: std.http.Client.Response,
    transfer_buf: [64 * 1024]u8,
};

pub const Stream = struct {
    state: *State,
    status: u16,

    /// The response body. Call once per Stream.
    pub fn reader(self: *Stream) *std.Io.Reader {
        return self.state.resp.reader(&self.state.transfer_buf);
    }

    /// The `retry-after` header in milliseconds, when it holds whole seconds.
    pub fn retryAfterMs(self: *const Stream) ?u64 {
        var it = self.state.resp.head.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "retry-after")) {
                const secs = std.fmt.parseInt(u64, std.mem.trim(u8, h.value, " "), 10) catch return null;
                return std.math.mul(u64, secs, 1000) catch null;
            }
        }
        return null;
    }

    pub fn deinit(self: *Stream) void {
        const gpa = self.state.gpa;
        self.state.req.deinit();
        gpa.destroy(self.state);
    }
};

/// One-connection-at-a-time loopback HTTP listener for OAuth redirects.
pub const Loopback = struct {
    server: std.Io.net.Server,
    conn: ?std.Io.net.Stream = null,

    pub fn listen(io: std.Io) !Loopback {
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        return .{ .server = try addr.listen(io, .{ .reuse_address = true }) };
    }

    pub fn port(self: *const Loopback) u16 {
        return self.server.socket.address.getPort();
    }

    /// Accepts one connection and returns the target of its request line. The
    /// connection stays open for `respondRaw`/`respondHtml`; on error it is closed.
    /// It has no timeout: it waits until a request arrives. A caller that needs a
    /// bound cancels it, for example by racing it against `io.sleep`.
    pub fn acceptRequestTarget(self: *Loopback, gpa: std.mem.Allocator, io: std.Io) ![]u8 {
        self.closeConn(io);
        const stream = try self.server.accept(io);
        self.conn = stream;
        errdefer self.closeConn(io);
        var buf: [8 * 1024]u8 = undefined;
        var r = stream.reader(io, &buf);
        const line = (try r.interface.takeDelimiter('\n')) orelse return error.BadRequest;
        var parts = std.mem.tokenizeScalar(u8, std.mem.trimEnd(u8, line, "\r"), ' ');
        _ = parts.next() orelse return error.BadRequest; // method
        const target = parts.next() orelse return error.BadRequest;
        return gpa.dupe(u8, target);
    }

    /// Accepts one connection and reads its whole request: method, target,
    /// Content-Type and a `Content-Length` body of at most `limit` bytes. For local
    /// test servers (a mock token endpoint). The connection stays open for
    /// `respondRaw`/`respondHtml`; on error it is closed. No timeout, as above.
    pub fn acceptRequest(self: *Loopback, gpa: std.mem.Allocator, io: std.Io, limit: usize) !Request {
        self.closeConn(io);
        const stream = try self.server.accept(io);
        self.conn = stream;
        errdefer self.closeConn(io);
        var buf: [8 * 1024]u8 = undefined;
        var r = stream.reader(io, &buf);
        const line = (try r.interface.takeDelimiter('\n')) orelse return error.BadRequest;
        var parts = std.mem.tokenizeScalar(u8, std.mem.trimEnd(u8, line, "\r"), ' ');
        const method = try gpa.dupe(u8, parts.next() orelse return error.BadRequest);
        errdefer gpa.free(method);
        const target = try gpa.dupe(u8, parts.next() orelse return error.BadRequest);
        errdefer gpa.free(target);
        var content_type: []u8 = try gpa.alloc(u8, 0);
        errdefer gpa.free(content_type);
        var wiping: secret.Wiping = .init(gpa);
        var head: std.ArrayList(u8) = .empty;
        errdefer head.deinit(wiping.allocator());
        var count: usize = 0;
        var length: usize = 0;
        while (try r.interface.takeDelimiter('\n')) |raw| {
            const h = std.mem.trimEnd(u8, raw, "\r");
            if (h.len == 0) break;
            if (head.items.len + h.len + 1 > buf.len) return error.BadRequest;
            try head.appendSlice(wiping.allocator(), h);
            try head.append(wiping.allocator(), '\n');
            const colon = std.mem.indexOfScalar(u8, h, ':') orelse return error.BadRequest;
            const name = h[0..colon];
            const value = std.mem.trim(u8, h[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(name, "content-type")) {
                count += 1;
                gpa.free(content_type);
                content_type = try gpa.dupe(u8, value);
            } else if (std.ascii.eqlIgnoreCase(name, "content-length")) {
                length = std.fmt.parseInt(usize, value, 10) catch return error.BadRequest;
            }
        }
        if (length > limit) return error.StreamTooLong;
        const body = try r.interface.readAllocAll(gpa, length);
        errdefer secret.zeroAndFree(gpa, body);
        const head_owned = try gpa.alloc(u8, head.items.len);
        @memcpy(head_owned, head.items);
        head.deinit(wiping.allocator());
        return .{ .method = method, .target = target, .content_type = content_type, .content_type_count = count, .body = body, .head = head_owned };
    }

    /// Writes `bytes` as the whole response and closes the connection.
    pub fn respondRaw(self: *Loopback, io: std.Io, bytes: []const u8) !void {
        const s = self.conn orelse return error.NoConnection;
        defer self.closeConn(io);
        var buf: [1024]u8 = undefined;
        var w = s.writer(io, &buf);
        try w.interface.writeAll(bytes);
        try w.interface.flush();
    }

    /// Writes `bytes` and keeps the connection open, so a test server can send
    /// a response in parts or stall mid-stream. `respondRaw` or `deinit` closes it.
    pub fn send(self: *Loopback, io: std.Io, bytes: []const u8) !void {
        const s = self.conn orelse return error.NoConnection;
        var buf: [1024]u8 = undefined;
        var w = s.writer(io, &buf);
        try w.interface.writeAll(bytes);
        try w.interface.flush();
    }

    /// Sends `html` as a 200 text/html response and closes the connection.
    pub fn respondHtml(self: *Loopback, io: std.Io, html: []const u8) !void {
        const s = self.conn orelse return error.NoConnection;
        defer self.closeConn(io);
        var head: [160]u8 = undefined;
        const h = try std.fmt.bufPrint(&head, "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{html.len});
        var buf: [1024]u8 = undefined;
        var w = s.writer(io, &buf);
        try w.interface.writeAll(h);
        try w.interface.writeAll(html);
        try w.interface.flush();
    }

    pub fn deinit(self: *Loopback, io: std.Io) void {
        self.closeConn(io);
        self.server.deinit(io);
    }

    fn closeConn(self: *Loopback, io: std.Io) void {
        if (self.conn) |c| c.close(io);
        self.conn = null;
    }
};

/// True when `host` matches an entry of `no_proxy`, a comma-separated `NO_PROXY` list.
/// An entry matches when it is `*`, equals the host, or is a domain suffix of it:
/// `.example.com` and `example.com` both match `api.example.com`, but not
/// `badexample.com`. Comparison ignores case; an entry's `:port` is ignored.
fn noProxyMatch(no_proxy: []const u8, host: []const u8) bool {
    var entries = std.mem.splitScalar(u8, no_proxy, ',');
    while (entries.next()) |raw| {
        const entry = stripPort(std.mem.trim(u8, raw, " \t"));
        if (entry.len == 0) continue;
        if (std.mem.eql(u8, entry, "*")) return true;
        if (std.ascii.eqlIgnoreCase(host, entry)) return true;
        if (entry[0] == '.') {
            if (std.ascii.endsWithIgnoreCase(host, entry)) return true;
        } else if (host.len > entry.len and host[host.len - entry.len - 1] == '.' and
            std.ascii.endsWithIgnoreCase(host, entry)) return true;
    }
    return false;
}

/// `host:port` -> `host`, `[v6]:port` and `[v6]` -> `v6`. A bare IPv6 address is kept.
fn stripPort(entry: []const u8) []const u8 {
    if (entry.len > 0 and entry[0] == '[') {
        const close = std.mem.indexOfScalar(u8, entry, ']') orelse return entry;
        return entry[1..close];
    }
    const colon = std.mem.indexOfScalar(u8, entry, ':') orelse return entry;
    if (std.mem.indexOfScalarPos(u8, entry, colon + 1, ':') != null) return entry;
    return entry[0..colon];
}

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

test "open returns a redirect instead of following it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    var a = try Loopback.listen(io);
    defer a.deinit(io);
    var b = try Loopback.listen(io);
    defer b.deinit(io);
    const Servers = struct {
        fn redirect(l: *Loopback, i: std.Io, to_port: u16) void {
            const target = l.acceptRequestTarget(std.testing.allocator, i) catch return;
            std.testing.allocator.free(target);
            var buf: [160]u8 = undefined;
            const resp = std.fmt.bufPrint(&buf, "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:{d}/\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{to_port}) catch return;
            l.respondRaw(i, resp) catch {};
        }
        fn record(l: *Loopback, i: std.Io, contacted: *std.atomic.Value(bool)) void {
            const target = l.acceptRequestTarget(std.testing.allocator, i) catch return;
            std.testing.allocator.free(target);
            contacted.store(true, .seq_cst);
            l.closeConn(i);
        }
    };
    var contacted: std.atomic.Value(bool) = .init(false);
    var fa = try io.concurrent(Servers.redirect, .{ &a, io, b.port() });
    defer fa.cancel(io);
    var fb = try io.concurrent(Servers.record, .{ &b, io, &contacted });
    defer fb.cancel(io);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var c = try Client.init(gpa, io, &env);
    defer c.deinit();
    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/start", .{a.port()});
    defer gpa.free(url);
    var s = try c.open(.POST, url, &.{.{ .name = "authorization", .value = "Bearer sk-test" }}, "{}");
    defer s.deinit();
    try std.testing.expectEqual(@as(u16, 302), s.status);
    try std.testing.expect(!contacted.load(.seq_cst));
}

test "loopback hosts bypass a configured proxy" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    var lb = try Loopback.listen(io);
    defer lb.deinit(io);
    var proxy = try Loopback.listen(io);
    defer proxy.deinit(io);
    const Servers = struct {
        fn serve(l: *Loopback, i: std.Io) void {
            const target = l.acceptRequestTarget(std.testing.allocator, i) catch return;
            std.testing.allocator.free(target);
            l.respondRaw(i, "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n") catch {};
        }
        fn refuse(l: *Loopback, i: std.Io) void {
            const target = l.acceptRequestTarget(std.testing.allocator, i) catch return;
            std.testing.allocator.free(target);
            l.respondRaw(i, "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n") catch {};
        }
    };
    var fs = try io.concurrent(Servers.serve, .{ &lb, io });
    defer fs.cancel(io);
    var fp = try io.concurrent(Servers.refuse, .{ &proxy, io });
    defer fp.cancel(io);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const proxy_url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}", .{proxy.port()});
    defer gpa.free(proxy_url);
    try env.put("HTTP_PROXY", proxy_url);
    var c = try Client.init(gpa, io, &env);
    defer c.deinit();
    const url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}/x", .{lb.port()});
    defer gpa.free(url);
    var s = try c.open(.GET, url, &.{}, null);
    defer s.deinit();
    try std.testing.expectEqual(@as(u16, 204), s.status);
}

test "noProxyMatch" {
    const cases = [_]struct { list: []const u8, host: []const u8, want: bool }{
        .{ .list = "example.com", .host = "example.com", .want = true },
        .{ .list = "example.com", .host = "api.example.com", .want = true },
        .{ .list = "example.com", .host = "badexample.com", .want = false },
        .{ .list = ".example.com", .host = "api.example.com", .want = true },
        .{ .list = ".example.com", .host = "badexample.com", .want = false },
        .{ .list = "*", .host = "anything.dev", .want = true },
        .{ .list = "example.com:8443", .host = "example.com", .want = true },
        .{ .list = "[fd00::1]:8443", .host = "fd00::1", .want = true },
        .{ .list = "EXAMPLE.com", .host = "Api.Example.COM", .want = true },
        .{ .list = " other.org , ,example.com ", .host = "example.com", .want = true },
        .{ .list = "other.org,example.net", .host = "example.com", .want = false },
        .{ .list = "", .host = "example.com", .want = false },
        .{ .list = ",,", .host = "example.com", .want = false },
        .{ .list = "10.0.0.1", .host = "10.0.0.1", .want = true },
    };
    for (cases) |tc| {
        std.testing.expectEqual(tc.want, noProxyMatch(tc.list, tc.host)) catch |err| {
            std.debug.print("list=\"{s}\" host=\"{s}\"\n", .{ tc.list, tc.host });
            return err;
        };
    }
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
}
