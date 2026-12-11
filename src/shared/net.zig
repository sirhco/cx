//! The only file allowed to use std.http / std.Io.net (scripts/check-network-egress.sh).
const std = @import("std");
const build_options = @import("build_options");

pub const Header = std.http.Header;
const user_agent = "cx/" ++ build_options.version;

pub const Client = struct {
    http: std.http.Client,
    arena: std.heap.ArenaAllocator,

    /// Proxies come from `HTTPS_PROXY`/`HTTP_PROXY`/`ALL_PROXY` (and lowercase forms) in `env`.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) !Client {
        var self: Client = .{ .http = .{ .allocator = gpa, .io = io }, .arena = .init(gpa) };
        errdefer self.arena.deinit();
        try self.http.initDefaultProxies(self.arena.allocator(), env);
        return self;
    }

    pub fn deinit(self: *Client) void {
        self.http.deinit();
        self.arena.deinit();
    }

    /// Sends the request and waits for the response head. The Stream is heap-allocated
    /// so the Response and its reader can point into stable buffers.
    pub fn open(self: *Client, method: std.http.Method, url: []const u8, headers: []const Header, body: ?[]const u8) !Stream {
        const gpa = self.http.allocator;
        const uri = try std.Uri.parse(url);
        const st = try gpa.create(State);
        errdefer gpa.destroy(st);
        st.gpa = gpa;
        st.req = try self.http.request(method, uri, .{
            .extra_headers = headers,
            .headers = .{
                .user_agent = .{ .override = user_agent },
                .content_type = if (body != null) .{ .override = "application/json" } else .default,
            },
            .keep_alive = false,
        });
        errdefer st.req.deinit();
        if (body) |b| {
            const owned = try gpa.dupe(u8, b); // sendBodyComplete takes []u8
            defer gpa.free(owned);
            try st.req.sendBodyComplete(owned);
        } else try st.req.sendBodiless();
        st.resp = try st.req.receiveHead(&st.redirect_buf);
        return .{ .state = st, .status = @backingInt(st.resp.head.status) };
    }

    /// Reads the whole body, up to `limit` bytes. The caller frees `body` with `gpa`.
    pub fn fetchAll(self: *Client, gpa: std.mem.Allocator, method: std.http.Method, url: []const u8, headers: []const Header, body: ?[]const u8, limit: usize) !Fetched {
        var s = try self.open(method, url, headers, body);
        defer s.deinit();
        const bytes = try s.reader().allocRemaining(gpa, .limited(limit));
        return .{ .status = s.status, .body = bytes };
    }
};

pub const Fetched = struct { status: u16, body: []u8 };

const State = struct {
    gpa: std.mem.Allocator,
    req: std.http.Client.Request,
    resp: std.http.Client.Response,
    redirect_buf: [8 * 1024]u8,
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

    /// Writes `bytes` as the whole response and closes the connection.
    pub fn respondRaw(self: *Loopback, io: std.Io, bytes: []const u8) !void {
        const s = self.conn orelse return error.NoConnection;
        defer self.closeConn(io);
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

/// Fails a test that blocks on a socket for longer than 10 s instead of hanging
/// the suite. Run it with `io.concurrent` and cancel it when the test ends.
fn watchdog(io: std.Io) void {
    io.sleep(.fromSeconds(10), .awake) catch return;
    @panic("net test timed out after 10 s");
}

test "fetchAll reads a loopback response and Retry-After" {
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
