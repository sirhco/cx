//! The only file allowed to use std.http / std.Io.net (scripts/check-network-egress.sh).
//!
//! Proxies come from `HTTPS_PROXY`/`HTTP_PROXY`/`ALL_PROXY` (and lowercase forms) through
//! std's `initDefaultProxies`. std ignores `NO_PROXY`, so this file applies it: requests to
//! hosts that match `NO_PROXY` (falling back to `no_proxy`), and to `localhost`, `127.0.0.1`
//! and `::1`, go through a second client that has no proxies.
//! `https` is refused where a proxy would be used (`Client.pick`): std 0.17.1 asks the proxy for
//! a tunnel, but then sends the request into it, or to the proxy itself, without TLS.
//! Redirects are never followed (see `Client.open`).
//!
//! `Client.fetchWeb` is the `web_fetch` path: no credentials, and unless private
//! addresses are allowed it resolves the host once, refuses any non-public address
//! (`resolvePublic`), and connects to the exact address it checked, so DNS cannot answer
//! with a public address for the check and a private one for the connection. Through a
//! proxy, which only `http` uses, the proxy resolves the name (see `fetchWebFn`).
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

    /// See `fetchWebFn`.
    pub const fetchWeb = fetchWebFn;

    pub fn deinit(self: *Client) void {
        self.http.deinit();
        self.direct.deinit();
        self.arena.deinit();
    }

    /// `error.HttpsProxyUnsupported` when a request to `url` would be refused for that.
    pub fn check(self: *Client, url: []const u8) !void {
        _ = try self.pick(try std.Uri.parse(url));
    }

    /// The client for a request to `uri`. Every request asks here, so that none over `https`
    /// reaches a proxy: it would be readable there and on the way, with the keys in it.
    fn pick(self: *Client, uri: std.Uri) error{HttpsProxyUnsupported}!*std.http.Client {
        const client = self.route(uri);
        if (std.http.Client.Protocol.fromUri(uri) == .tls and client.https_proxy != null) return error.HttpsProxyUnsupported;
        return client;
    }

    /// `direct` for loopback and `NO_PROXY` hosts, else `http`.
    fn route(self: *Client, uri: std.Uri) *std.http.Client {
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
        const client = try self.pick(uri);
        const st = try gpa.create(State);
        errdefer gpa.destroy(st);
        st.gpa = gpa;
        st.req = try client.request(method, uri, .{
            .extra_headers = headers,
            .headers = .{
                .user_agent = .{ .override = user_agent },
                // `Stream.reader` does not decompress, and std would ask for gzip.
                .accept_encoding = .{ .override = "identity" },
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
        return self.postSecret(gpa, url, form, "application/x-www-form-urlencoded", limit);
    }

    /// `postForm` with a JSON body.
    pub fn postJson(self: *Client, gpa: std.mem.Allocator, url: []const u8, json: []const u8, limit: usize) !Fetched {
        return self.postSecret(gpa, url, json, "application/json", limit);
    }

    fn postSecret(self: *Client, gpa: std.mem.Allocator, url: []const u8, body: []const u8, content_type: []const u8, limit: usize) !Fetched {
        var s = try self.openTyped(.POST, url, &.{.{ .name = "accept", .value = "application/json" }}, body, content_type);
        defer s.deinit();
        const bytes = try secret.allocRemaining(gpa, s.reader(), .limited(limit));
        return .{ .status = s.status, .body = bytes };
    }
};

pub const Fetched = struct { status: u16, body: []u8 };

/// What to tell the user about `error.HttpsProxyUnsupported` for a request to `url`. Says
/// nothing of the proxy's address, which can hold a password. 512 bytes of `buf` are enough.
pub fn httpsProxyMessage(buf: []u8, url: []const u8) []const u8 {
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const host = if (std.Uri.parse(url)) |uri| WebTarget.hostOf(uri, &host_buf) catch "the host" else |_| "the host";
    return std.fmt.bufPrint(buf, "https through a proxy is not supported yet; add {s} to NO_PROXY, or unset https_proxy, HTTPS_PROXY, all_proxy and ALL_PROXY", .{host}) catch "https through a proxy is not supported yet";
}

// ---------------------------------------------------------------- web_fetch

pub const WebOptions = struct {
    /// Most body bytes kept; the rest is dropped and `truncated` set.
    limit: usize,
    /// Skip the public-address check (global config `web_fetch.allow_private` only).
    allow_private: bool = false,
};

/// One `fetchWeb` response. Free with `deinit`.
pub const WebResponse = struct {
    status: u16,
    body: []u8,
    /// The Content-Type header, or empty.
    content_type: []u8,
    /// The Location header (raw, maybe relative), or empty.
    location: []u8,
    /// The server sent a Content-Encoding other than identity; `body` is still encoded.
    encoded: bool,
    truncated: bool,

    pub fn deinit(self: *WebResponse, gpa: std.mem.Allocator) void {
        gpa.free(self.body);
        gpa.free(self.content_type);
        gpa.free(self.location);
    }
};

pub const WebError = error{ BlankInUrl, UnsupportedScheme, CredentialsInUrl, PrivateAddress, NonCanonicalAddress };

/// GETs `url` for `web_fetch`. Only http and https. Sends no credentials (a URL with
/// userinfo is refused, `authorization` is omitted, there is no cookie jar) and asks for
/// an identity encoding. A 3xx is returned with its `location`, never followed: the
/// caller re-checks each hop by calling this again.
///
/// Unless `allow_private`:
/// - Direct connections resolve the host once with `resolvePublicAddress`, refuse when
///   any address is not public, and connect to the checked address while TLS (SNI and
///   certificate checks) and the Host header keep the name. Nothing resolves it again.
/// - Through a proxy (`HTTP_PROXY`, host not in `NO_PROXY`, never `https`) the proxy resolves the
///   name, so the check can only be local: literal and numeric hosts are refused as
///   above, and a name this machine resolves to a non-public address is refused. A name
///   this machine cannot resolve is passed to the proxy. What the proxy can reach is
///   the proxy's policy; the user chose to route traffic through it.
pub fn fetchWebFn(self: *Client, gpa: std.mem.Allocator, url: []const u8, opts: WebOptions) !WebResponse {
    const io = self.http.io;
    var host_buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const to = try WebTarget.of(url, &host_buf);
    const uri = to.uri;
    const protocol = to.protocol;
    const host = to.host;
    const port = to.port;
    const client = try self.pick(uri);
    const proxied = protocol == .plain and client.http_proxy != null;
    var pin: ?std.Io.net.IpAddress = null;
    if (!opts.allow_private) {
        if (proxied) {
            _ = resolvePublicAddress(io, host, port) catch |e| switch (e) {
                error.PrivateAddress, error.NonCanonicalAddress, error.Canceled => return e,
                else => {}, // the proxy may resolve names this machine cannot
            };
        } else pin = try resolvePublicAddress(io, host, port);
    }
    return getWeb(client, gpa, uri, protocol, host, port, pin, opts.limit);
}

/// Where a request for `url` goes, as permissions name it: the host in lower case and the port,
/// unless that is the scheme's own. Printable ASCII. Null when `fetchWeb` refuses the address
/// itself; it can still refuse one with a site, because of what the host is or resolves to.
pub fn siteOf(arena: std.mem.Allocator, url: []const u8) std.mem.Allocator.Error!?[]const u8 {
    var buf: [std.Io.net.HostName.max_len]u8 = undefined;
    const to = WebTarget.of(url, &buf) catch return null;
    const host = try std.ascii.allocLowerString(arena, to.host);
    const v6 = std.mem.indexOfScalar(u8, host, ':') != null;
    if (to.port == WebTarget.ownPort(to.protocol)) return if (v6) try std.fmt.allocPrint(arena, "[{s}]", .{host}) else host;
    return try if (v6) std.fmt.allocPrint(arena, "[{s}]:{d}", .{ host, to.port }) else std.fmt.allocPrint(arena, "{s}:{d}", .{ host, to.port });
}

/// What an address says about where to send a request. The one check of the address itself, for
/// `fetchWeb` and `siteOf`, so that a site has a name only when cx would ask it.
pub const WebTarget = struct {
    uri: std.Uri,
    protocol: std.http.Client.Protocol,
    /// Without IPv6 brackets or a trailing dot.
    host: []const u8,
    port: u16,

    pub const max_host = std.Io.net.HostName.max_len;

    /// The host may point into `buf`.
    pub fn of(url: []const u8, buf: *[max_host]u8) !WebTarget {
        // The client writes path and query as they are: a line break in them would end the
        // request line, and a second request could follow, to another site.
        for (url) |c| if (c <= ' ' or c == 0x7f) return error.BlankInUrl;
        var uri = try std.Uri.parse(url);
        const protocol: std.http.Client.Protocol = if (std.ascii.eqlIgnoreCase(uri.scheme, "http")) .plain else if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) .tls else return error.UnsupportedScheme;
        // `std.http.Client` does not know `HTTP`.
        uri.scheme = if (protocol == .tls) "https" else "http";
        if (uri.user != null or uri.password != null) return error.CredentialsInUrl;
        const host = try hostOf(uri, buf);
        const port = uri.port orelse ownPort(protocol);
        if (port == 0) return error.InvalidPort;
        return .{ .uri = uri, .protocol = protocol, .host = host, .port = port };
    }

    fn ownPort(protocol: std.http.Client.Protocol) u16 {
        return if (protocol == .tls) 443 else 80;
    }

    /// A valid name, or an IPv6 address from brackets, maybe with a zone id.
    fn hostOf(uri: std.Uri, buf: *[std.Io.net.HostName.max_len]u8) ![]const u8 {
        const component = uri.host orelse return error.UriMissingHost;
        const host = component.toRaw(buf) catch return error.InvalidHostName;
        if (host.len < 2 or host[0] != '[' or host[host.len - 1] != ']') {
            std.Io.net.HostName.validate(host) catch return error.InvalidHostName;
            return std.mem.trimEnd(u8, host, ".");
        }
        const ip = host[1 .. host.len - 1];
        const zone = std.mem.indexOfScalar(u8, ip, '%') orelse ip.len;
        _ = std.Io.net.Ip6Address.parse(ip[0..zone], 0) catch return error.InvalidHostName;
        if (zone + 1 == ip.len) return error.InvalidHostName;
        for (ip[@min(zone + 1, ip.len)..]) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-._~", c) == null) return error.InvalidHostName;
        return ip;
    }
};

/// Sends the GET, over a connection to `pin` when set (named `host` for TLS and pooling).
fn getWeb(client: *std.http.Client, gpa: std.mem.Allocator, uri: std.Uri, protocol: std.http.Client.Protocol, host: []const u8, port: u16, pin: ?std.Io.net.IpAddress, limit: usize) !WebResponse {
    const io = client.io;
    var conn: ?*std.http.Client.Connection = null;
    if (pin) |addr| {
        if (protocol == .tls) try ensureCaBundle(client);
        var ip_buf: [64]u8 = undefined;
        // An IP literal: connecting resolves nothing.
        const ip = ipText(addr, &ip_buf);
        conn = try client.connectTcpOptions(.{
            .host = .{ .bytes = ip },
            .port = port,
            .protocol = protocol,
            .proxied_host = .{ .bytes = host },
            .proxied_port = port,
        });
    }
    var req = client.request(.GET, uri, .{
        .connection = conn,
        .keep_alive = false,
        .redirect_behavior = .unhandled,
        .headers = .{
            .user_agent = .{ .override = user_agent },
            .accept_encoding = .{ .override = "identity" },
            .authorization = .omit,
        },
        .extra_headers = &.{.{ .name = "accept", .value = "text/html,application/xhtml+xml,text/plain;q=0.9,*/*;q=0.8" }},
    }) catch |e| {
        if (conn) |c| {
            c.closing = true;
            client.connection_pool.release(c, io);
        }
        return e;
    };
    defer req.deinit();
    try req.sendBodiless();
    var resp = try req.receiveHead(&.{});
    const content_type = try gpa.dupe(u8, resp.head.content_type orelse "");
    errdefer gpa.free(content_type);
    const location = try gpa.dupe(u8, resp.head.location orelse "");
    errdefer gpa.free(location);
    const encoded = resp.head.content_encoding != .identity;
    const status: u16 = @backingInt(resp.head.status);
    const transfer = try gpa.alloc(u8, 16 * 1024);
    defer gpa.free(transfer);
    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(gpa);
    var truncated = false;
    resp.reader(transfer).appendRemaining(gpa, &body, .limited(limit)) catch |e| switch (e) {
        error.StreamTooLong => truncated = true,
        else => |x| return x,
    };
    return .{
        .status = status,
        .body = try body.toOwnedSlice(gpa),
        .content_type = content_type,
        .location = location,
        .encoded = encoded,
        .truncated = truncated,
    };
}

/// Loads the system CA bundle into `client` the way `std.http.Client.request` does; a
/// pinned TLS connection is opened before `request` would load it.
fn ensureCaBundle(client: *std.http.Client) !void {
    const io = client.io;
    {
        try client.ca_bundle_lock.lockShared(io);
        defer client.ca_bundle_lock.unlockShared(io);
        if (client.now != null) return;
    }
    var bundle: std.crypto.Certificate.Bundle = .empty;
    defer bundle.deinit(client.allocator);
    const now = std.Io.Clock.real.now(io);
    bundle.rescan(client.allocator, io, now) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return error.CertificateBundleLoadFailure,
    };
    try client.ca_bundle_lock.lock(io);
    defer client.ca_bundle_lock.unlock(io);
    if (client.now != null) return;
    client.now = now;
    std.mem.swap(std.crypto.Certificate.Bundle, &client.ca_bundle, &bundle);
}

/// `addr` without its port, in a form `std.Io.net` parses back.
fn ipText(addr: std.Io.net.IpAddress, buf: *[64]u8) []const u8 {
    return switch (addr) {
        .ip4 => |a| std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}", .{ a.bytes[0], a.bytes[1], a.bytes[2], a.bytes[3] }) catch unreachable,
        .ip6 => |a| blk: {
            var w: std.Io.Writer = .fixed(buf);
            for (0..8) |g| {
                if (g > 0) w.writeByte(':') catch unreachable;
                w.print("{x}", .{std.mem.readInt(u16, a.bytes[g * 2 ..][0..2], .big)}) catch unreachable;
            }
            break :blk w.buffered();
        },
    };
}

/// Fails with `error.PrivateAddress` when `host` (a name, or an IPv4/IPv6 literal with or
/// without brackets) is or resolves to any address that is not public: loopback,
/// unspecified, private (10/8, 172.16/12, 192.168/16, fc00::/7), link-local (169.254/16,
/// fe80::/10), carrier-grade NAT, multicast, reserved or documentation ranges, and IPv6
/// forms that embed such an IPv4 address (`::ffff:127.0.0.1`, `::127.0.0.1`, NAT64,
/// 6to4). A numeric host that is not a canonical dotted quad (`2130706433`, `0x7f.1`,
/// `127.1`, `0177.0.0.1`) fails with `error.NonCanonicalAddress`: resolvers disagree
/// on what those mean.
pub fn resolvePublic(io: std.Io, host: []const u8) !void {
    _ = try resolvePublicAddress(io, host, 0);
}

/// `resolvePublic`, returning the first address (with `port`) to connect to.
fn resolvePublicAddress(io: std.Io, host_in: []const u8, port: u16) !std.Io.net.IpAddress {
    var host = host_in;
    if (host.len >= 2 and host[0] == '[' and host[host.len - 1] == ']') host = host[1 .. host.len - 1];
    host = std.mem.trimEnd(u8, host, ".");
    if (host.len == 0) return error.InvalidHostName;
    if (std.mem.indexOfScalar(u8, host, ':') != null) {
        // Only an IPv6 literal has a colon; a zone id (`fe80::1%en0`) is link-local.
        const addr = std.Io.net.IpAddress.parse(host, port) catch
            return if (std.mem.indexOfScalar(u8, host, '%') != null) error.PrivateAddress else error.InvalidHostName;
        if (!isPublic(addr)) return error.PrivateAddress;
        return addr;
    }
    if (numericLastLabel(host)) {
        if (!canonicalIp4(host)) return error.NonCanonicalAddress;
        const addr = std.Io.net.IpAddress.parse(host, port) catch return error.NonCanonicalAddress;
        if (!isPublic(addr)) return error.PrivateAddress;
        return addr;
    }
    try std.Io.net.HostName.validate(host);
    const name: std.Io.net.HostName = .{ .bytes = host };
    var buf: [64]std.Io.net.HostName.LookupResult = undefined;
    var queue: std.Io.Queue(std.Io.net.HostName.LookupResult) = .init(&buf);
    var lookup = io.async(std.Io.net.HostName.lookup, .{ name, io, &queue, .{ .port = port } });
    defer lookup.cancel(io) catch {};
    var first: ?std.Io.net.IpAddress = null;
    var private = false;
    while (queue.getOne(io)) |res| switch (res) {
        .address => |a| {
            if (!isPublic(a)) private = true;
            if (first == null) first = a;
        },
        .canonical_name => {},
    } else |err| switch (err) {
        error.Canceled => |e| return e,
        error.Closed => try lookup.await(io),
    }
    if (private) return error.PrivateAddress;
    return first orelse error.UnknownHostName;
}

/// True when the last label is all digits or `0x` hex: WHATWG URL parsing (and most
/// resolvers) then read the whole host as an IPv4 number.
fn numericLastLabel(host: []const u8) bool {
    const label = host[(if (std.mem.lastIndexOfScalar(u8, host, '.')) |d| d + 1 else 0)..];
    if (label.len == 0) return false;
    if (label.len >= 2 and label[0] == '0' and (label[1] == 'x' or label[1] == 'X')) {
        for (label[2..]) |b| if (!std.ascii.isHex(b)) return false;
        return true;
    }
    for (label) |b| if (!std.ascii.isDigit(b)) return false;
    return true;
}

/// Four decimal octets 0-255 without leading zeros.
fn canonicalIp4(host: []const u8) bool {
    var it = std.mem.splitScalar(u8, host, '.');
    var n: usize = 0;
    while (it.next()) |part| : (n += 1) {
        if (n == 4 or part.len == 0 or part.len > 3) return false;
        if (part.len > 1 and part[0] == '0') return false;
        const v = std.fmt.parseInt(u16, part, 10) catch return false;
        if (v > 255) return false;
    }
    return n == 4;
}

fn isPublic(addr: std.Io.net.IpAddress) bool {
    return switch (addr) {
        .ip4 => |a| publicIp4(a.bytes),
        .ip6 => |a| publicIp6(a.bytes),
    };
}

fn publicIp4(b: [4]u8) bool {
    return !(b[0] == 0 or // "this network", 0.0.0.0
        b[0] == 10 or
        (b[0] == 100 and b[1] & 0xc0 == 64) or // 100.64/10 carrier-grade NAT
        b[0] == 127 or
        (b[0] == 169 and b[1] == 254) or
        (b[0] == 172 and b[1] & 0xf0 == 16) or
        (b[0] == 192 and b[1] == 0 and (b[2] == 0 or b[2] == 2)) or
        (b[0] == 192 and b[1] == 168) or
        (b[0] == 198 and b[1] & 0xfe == 18) or // 198.18/15 benchmarking
        (b[0] == 198 and b[1] == 51 and b[2] == 100) or
        (b[0] == 203 and b[1] == 0 and b[2] == 113) or
        b[0] >= 224); // multicast, reserved, broadcast
}

fn publicIp6(b: [16]u8) bool {
    const zero10 = std.mem.allEqual(u8, b[0..10], 0);
    // ::ffff:a.b.c.d (mapped) and ::a.b.c.d (compatible, also :: and ::1).
    if (zero10 and ((b[10] == 0xff and b[11] == 0xff) or (b[10] == 0 and b[11] == 0)))
        return publicIp4(b[12..16].*);
    // 64:ff9b::/96 NAT64 embeds an IPv4 address; 64:ff9b:1::/48 is local use.
    if (b[0] == 0 and b[1] == 0x64 and b[2] == 0xff and b[3] == 0x9b) {
        if (std.mem.allEqual(u8, b[4..12], 0)) return publicIp4(b[12..16].*);
        return false;
    }
    if (b[0] == 0x20 and b[1] == 0x02) return publicIp4(b[2..6].*); // 6to4
    if (b[0] & 0xfe == 0xfc) return false; // fc00::/7 unique local
    if (b[0] == 0xfe and b[1] & 0x80 == 0x80) return false; // fe80::/10 link-local, fec0::/10 site-local
    if (b[0] == 0xff) return false; // multicast
    if (b[0] == 0x20 and b[1] == 0x01 and b[2] == 0x0d and b[3] == 0xb8) return false; // documentation
    if (b[0] == 0x01 and b[1] == 0x00 and std.mem.allEqual(u8, b[2..8], 0)) return false; // 100::/64 discard
    return true;
}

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
        std.crypto.secureZero(u8, &self.state.transfer_buf); // a body may hold a token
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

    /// Listens on a fixed port. `error.AddressInUse` when something else listens on it.
    ///
    /// std's `reuse_address` also sets SO_REUSEPORT, which would let two listeners share the
    /// port, so two sign-ins could swap callbacks. But without any reuse a port that served
    /// a callback stays busy for a minute or so (TIME_WAIT). So the first try binds without
    /// reuse, and a retry with it happens only when nothing answers on the port.
    ///
    /// Linux lets that retry past TIME_WAIT only if the earlier listener had SO_REUSEADDR
    /// too, so it is set here once the port is ours. Alone it never lets a second listener in.
    /// Two calls at the same instant can still both get the port; the sign-in's `state`
    /// check then refuses a callback meant for the other.
    pub fn listenPort(io: std.Io, fixed: u16) !Loopback {
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", fixed);
        if (addr.listen(io, .{ .reuse_address = false })) |listening| {
            var server = listening;
            errdefer server.deinit(io);
            try std.posix.setsockopt(server.socket.handle, std.posix.SOL.SOCKET, std.posix.SO.REUSEADDR, &std.mem.toBytes(@as(c_int, 1)));
            return .{ .server = server };
        } else |err| if (err != error.AddressInUse) return err;
        if (addr.connect(io, .{ .mode = .stream })) |stream| {
            stream.close(io);
            return error.AddressInUse;
        } else |err| switch (err) {
            error.ConnectionRefused => return .{ .server = try addr.listen(io, .{ .reuse_address = true }) },
            error.Canceled => return err,
            else => return error.AddressInUse,
        }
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

/// Answers every request, as a proxy that allows every tunnel, and keeps what it got.
const ProxyLog = struct {
    lb: Loopback,
    buf: [4096]u8 = undefined,
    len: usize = 0,

    fn serve(self: *ProxyLog, io: std.Io) void {
        while (true) {
            const s = self.lb.server.accept(io) catch return;
            defer s.close(io);
            var buf: [2048]u8 = undefined;
            var r = s.reader(io, &buf);
            var w = s.writer(io, &.{});
            while (true) {
                while (std.mem.indexOf(u8, r.interface.buffered(), "\r\n\r\n") == null) r.interface.fillMore() catch break;
                const got = r.interface.buffered();
                const n = @min(got.len, self.buf.len - self.len);
                @memcpy(self.buf[self.len..][0..n], got[0..n]);
                self.len += n;
                const tunnel = std.mem.startsWith(u8, got, "CONNECT ");
                r.interface.tossBuffered();
                w.interface.writeAll(if (tunnel) "HTTP/1.1 200 OK\r\n\r\n" else "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n") catch break;
                if (!tunnel) break;
            }
        }
    }
};

test "https is refused where a proxy would get it, before anything is sent" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    for ([_][]const u8{ "HTTPS_PROXY", "https_proxy", "ALL_PROXY" }) |name| {
        var proxy: ProxyLog = .{ .lb = try Loopback.listen(io) };
        defer proxy.lb.deinit(io);
        var fut = try io.concurrent(ProxyLog.serve, .{ &proxy, io });
        defer fut.cancel(io);
        var env: std.process.Environ.Map = .init(gpa);
        defer env.deinit();
        var url_buf: [64]u8 = undefined;
        const proxy_url = try std.fmt.bufPrint(&url_buf, "http://user:hunter2@127.0.0.1:{d}", .{proxy.lb.port()});
        try env.put(name, proxy_url);
        try env.put("HTTP_PROXY", proxy_url);
        try env.put("NO_PROXY", "direct.test");
        var c = try Client.init(gpa, io, &env);
        defer c.deinit();

        const key: []const Header = &.{.{ .name = "x-api-key", .value = "dummy-key" }};
        if (c.open(.POST, "https://a.test/v1", key, "{}")) |opened| {
            var s = opened;
            s.deinit();
            return error.TestExpectedError;
        } else |e| try std.testing.expectEqual(error.HttpsProxyUnsupported, e);
        try std.testing.expectError(error.HttpsProxyUnsupported, c.postForm(gpa, "https://a.test/token", "code=dummy", 64));
        for ([_]bool{ false, true }) |private|
            try std.testing.expectError(error.HttpsProxyUnsupported, c.fetchWeb(gpa, if (private) "https://a.test/" else "HTTPS://a.test/", .{ .limit = 64, .allow_private = private }));
        try std.testing.expectError(error.HttpsProxyUnsupported, c.check("https://a.test/"));
        // Hosts in NO_PROXY and loopback do not use it.
        for ([_][]const u8{ "https://direct.test/", "https://127.0.0.1/", "https://[::1]/", "https://LOCALHOST./" }) |u|
            try std.testing.expectEqual(&c.direct, try c.pick(try std.Uri.parse(u)));

        // The first that the proxy hears of is a request over http, which still goes there.
        var s = try c.open(.GET, "http://a.test/plain", &.{}, null);
        defer s.deinit();
        try std.testing.expectEqual(@as(u16, 204), s.status);
        const got = proxy.buf[0..proxy.len];
        try std.testing.expectStringStartsWith(got, "CONNECT a.test:80 ");
        try std.testing.expect(std.mem.indexOf(u8, got, "GET /plain ") != null and std.mem.indexOf(u8, got, "dummy") == null);
    }
}

test "httpsProxyMessage names the host and nothing else of the address" {
    var buf: [512]u8 = undefined;
    for ([_][2][]const u8{
        .{ "https://user:pw@a.test:81/secret", "add a.test to NO_PROXY" },
        .{ "https://[2606:4700::1111]/", "add 2606:4700::1111 to NO_PROXY" },
        .{ "https://a%0Ab/", "add the host to NO_PROXY" },
        .{ "nothing", "add the host to NO_PROXY" },
    }) |c| {
        const m = httpsProxyMessage(&buf, c[0]);
        try std.testing.expect(std.mem.indexOf(u8, m, c[1]) != null);
        try std.testing.expect(std.mem.indexOf(u8, m, "pw") == null and std.mem.indexOf(u8, m, "secret") == null);
        // Every variable that gives https a proxy.
        for ([_][]const u8{ "https_proxy", "HTTPS_PROXY", "all_proxy", "ALL_PROXY" }) |name| try std.testing.expect(std.mem.indexOf(u8, m, name) != null);
    }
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

test "resolvePublic refuses non-public literals, embedded IPv4 and localhost" {
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    for ([_][]const u8{
        "127.0.0.1",       "0.0.0.0",         "10.1.2.3",       "172.16.0.1",       "172.31.255.255",
        "192.168.1.1",     "169.254.169.254", "100.64.0.1",     "224.0.0.1",        "255.255.255.255",
        "::1",             "[::1]",           "::",             "::ffff:127.0.0.1", "[::ffff:7f00:1]",
        "::ffff:10.0.0.1", "::127.0.0.1",     "64:ff9b::a00:1", "2002:c0a8:101::1", "fc00::1",
        "fd12:3456::1",    "fe80::1",         "fe80::1%lo0",    "ff02::1",          "localhost",
        "localhost.",      "LOCALHOST",
    }) |host| {
        resolvePublic(io, host) catch |e| {
            std.testing.expectEqual(error.PrivateAddress, e) catch |x| {
                std.debug.print("host={s}\n", .{host});
                return x;
            };
            continue;
        };
        std.debug.print("host={s} was accepted\n", .{host});
        return error.TestExpectedError;
    }
}

test "resolvePublic refuses non-canonical numeric hosts" {
    const io = std.testing.io;
    for ([_][]const u8{ "2130706433", "0x7f.1", "127.1", "0177.0.0.1", "017700000001", "0x7f000001", "1.2.3.4.5", "8.8.8.256", "example.0x10" }) |host| {
        std.testing.expectError(error.NonCanonicalAddress, resolvePublic(io, host)) catch |x| {
            std.debug.print("host={s}\n", .{host});
            return x;
        };
    }
}

test "resolvePublic accepts public literals without a lookup" {
    const io = std.testing.io;
    for ([_][]const u8{ "8.8.8.8", "1.1.1.1", "172.32.0.1", "100.128.0.1", "2606:4700::1111", "[2606:4700::1111]", "::ffff:8.8.8.8", "2002:808:808::1" }) |host| {
        resolvePublic(io, host) catch |x| {
            std.debug.print("host={s}\n", .{host});
            return x;
        };
    }
}

test "fetchWeb refuses private hosts, other schemes and userinfo before connecting" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    var proxy = try Loopback.listen(io);
    defer proxy.deinit(io);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const proxy_url = try std.fmt.allocPrint(gpa, "http://127.0.0.1:{d}", .{proxy.port()});
    defer gpa.free(proxy_url);
    try env.put("HTTP_PROXY", proxy_url);
    var c = try Client.init(gpa, io, &env);
    defer c.deinit();
    const opts: WebOptions = .{ .limit = 1024 };
    try std.testing.expectError(error.PrivateAddress, c.fetchWeb(gpa, "http://127.0.0.1:1/", opts));
    try std.testing.expectError(error.PrivateAddress, c.fetchWeb(gpa, "http://localhost:1/", opts));
    // Proxied (not loopback, not NO_PROXY): the literal is still checked locally.
    try std.testing.expectError(error.PrivateAddress, c.fetchWeb(gpa, "http://10.0.0.1/", opts));
    try std.testing.expectError(error.PrivateAddress, c.fetchWeb(gpa, "http://[::ffff:192.168.0.1]/", opts));
    try std.testing.expectError(error.NonCanonicalAddress, c.fetchWeb(gpa, "http://2130706433/", opts));
    try std.testing.expectError(error.UnsupportedScheme, c.fetchWeb(gpa, "file:///etc/passwd", opts));
    try std.testing.expectError(error.UnsupportedScheme, c.fetchWeb(gpa, "ftp://example.com/", opts));
    try std.testing.expectError(error.CredentialsInUrl, c.fetchWeb(gpa, "http://user:pw@example.com/", opts));
}

test "R17: siteOf names the host that is connected to, whatever the address makes of it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{
        .{ "http://b.com?@a.com/", "b.com" },                   .{ "http://b.com#@a.com/", "b.com" }, .{ "http://%41%2Ecom%2e/", "a.com" },
        .{ "https://[2606:4700::ABCD]/", "[2606:4700::abcd]" }, .{ "HTTPS://a.com:80/", "a.com:80" }, .{ "Http://a.com:80/", "a.com" },
    }) |c| try std.testing.expectEqualStrings(c[1], (try siteOf(arena.allocator(), c[0])).?);
}

test "R17: an address that fetchWeb refuses for itself has no site" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    var proxy = try Loopback.listen(io);
    defer proxy.deinit(io);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    // A proxy, so that an address that is let through is not looked up.
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const proxy_url = try std.fmt.allocPrint(arena.allocator(), "http://127.0.0.1:{d}", .{proxy.port()});
    try env.put("HTTP_PROXY", proxy_url);
    try env.put("HTTPS_PROXY", proxy_url);
    var c = try Client.init(gpa, io, &env);
    defer c.deinit();
    for ([_]struct { []const u8, anyerror }{
        .{ "http://a.com@b.com/", error.CredentialsInUrl },
        .{ "http://u:p@b.com/", error.CredentialsInUrl },
        .{ "http://@b.com/", error.CredentialsInUrl },
        .{ "http://a.com:0/", error.InvalidPort },
        .{ "http://a.com:65536/", error.InvalidPort },
        .{ "http:a.com", error.UriMissingHost },
        .{ "http:///a.com", error.UriMissingHost },
        .{ "http://./", error.InvalidHostName },
        .{ "http://[]/", error.InvalidHostName },
        .{ "http://a.com../", error.InvalidHostName },
        .{ "http://a_b.com/", error.InvalidHostName },
        .{ "http://b\u{fc}cher.de/", error.InvalidHostName },
        .{ "http://a.com /", error.BlankInUrl },
        .{ " http://a.com/", error.BlankInUrl },
        .{ "http://a.com/a b", error.BlankInUrl },
        .{ "http://a.com/?a\tb", error.BlankInUrl },
        .{ "http://a.com/\nx", error.BlankInUrl },
        .{ "http://a.com/#\x00", error.BlankInUrl },
        .{ "http://a.com/\x7f", error.BlankInUrl },
        .{ "http://u@a.com/ HTTP/1.1\r\nHost: b.com\r\n\r\nGET http://b.com/", error.BlankInUrl },
        .{ "http://a%20b.com/", error.InvalidHostName },
        .{ "http://a%0Ab.com/", error.InvalidHostName },
        .{ "http://a.com%00/", error.InvalidHostName },
        .{ "http://a.com%2Fb.com/", error.InvalidHostName },
        .{ "http://a.com%3A81/", error.InvalidHostName },
        .{ "http://[a.com]/", error.InvalidHostName },
        .{ "http://::1:80/", error.InvalidHostName },
        .{ "http://[::1%0A]/", error.InvalidHostName },
        .{ "http://[fe80::1%25]/", error.InvalidHostName },
        .{ "http://[fe80::1%25e%0An]/", error.InvalidHostName },
        .{ "http://[fe80::1%25e%20n]/", error.InvalidHostName },
        .{ "http://[fe80::1%25\u{e9}]/", error.InvalidHostName },
        .{ "FTP://a.com/", error.UnsupportedScheme },
        .{ "ftp://a.com/", error.UnsupportedScheme },
    }) |t| {
        errdefer std.debug.print("{s}\n", .{t[0]});
        try std.testing.expectEqual(null, try siteOf(arena.allocator(), t[0]));
        for ([_]bool{ false, true }) |private| try std.testing.expectError(t[1], c.fetchWeb(gpa, t[0], .{ .limit = 1, .allow_private = private }));
    }
    // What needs a lookup or the config to be refused has one.
    for ([_][2][]const u8{ .{ "http://127.1/", "127.1" }, .{ "http://[fe80::1%25en0]:81/", "[fe80::1%en0]:81" } }) |t|
        try std.testing.expectEqualStrings(t[1], (try siteOf(arena.allocator(), t[0])).?);
    try std.testing.expectError(error.PrivateAddress, c.fetchWeb(gpa, "http://[fe80::1%25en0]:81/", .{ .limit = 1 }));
}

test "R17: an address cannot hold a second request" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    var lb = try Loopback.listen(io);
    defer lb.deinit(io);
    const Server = struct {
        /// Keeps the first bytes of the first connection.
        fn serve(l: *Loopback, i: std.Io, into: []u8, got: *[]u8) void {
            const s = l.server.accept(i) catch return;
            defer s.close(i);
            var r = s.reader(i, into);
            while (std.mem.indexOf(u8, r.interface.buffered(), "\r\n\r\n") == null) r.interface.fillMore() catch return;
            got.* = r.interface.buffered();
            var w = s.writer(i, &.{});
            w.interface.writeAll("HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n") catch {};
        }
    };
    var buf: [2048]u8 = undefined;
    var got: []u8 = &.{};
    var f = try io.concurrent(Server.serve, .{ &lb, io, &buf, &got });
    defer f.cancel(io);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var c = try Client.init(gpa, io, &env);
    defer c.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const opts: WebOptions = .{ .limit = 64, .allow_private = true };
    const two = try std.fmt.allocPrint(arena.allocator(), "http://127.0.0.1:{d}/ HTTP/1.1\r\nHost: b.com\r\n\r\nGET http://b.com/x", .{lb.port()});
    try std.testing.expectError(error.BlankInUrl, c.fetchWeb(gpa, two, opts));
    try std.testing.expectEqual(null, try siteOf(arena.allocator(), two));
    // The listener still waits for its first connection. Escapes reach it as they are written.
    const escaped = try std.fmt.allocPrint(arena.allocator(), "HTTP://127%2E0.0.1:{d}/a%0d%0aX:%20y?b%0D%0A\u{e9}", .{lb.port()});
    var res = try c.fetchWeb(gpa, escaped, opts);
    defer res.deinit(gpa);
    f.await(io);
    const head = try std.fmt.allocPrint(arena.allocator(), "GET /a%0d%0aX:%20y?b%0D%0A\u{e9} HTTP/1.1\r\nhost: 127%2E0.0.1:{d}\r\n", .{lb.port()});
    try std.testing.expectStringStartsWith(got, head);
}

test "a pinned connection goes to the checked address and keeps the host name" {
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
            l.respondRaw(i, "HTTP/1.1 302 Found\r\nLocation: /next\r\nContent-Type: text/plain\r\nContent-Length: 10\r\nConnection: close\r\n\r\n0123456789") catch {};
        }
    };
    var got: ?Request = null;
    defer if (got) |*r| r.deinit(gpa);
    var fut = try io.concurrent(Server.serve, .{ &lb, io, &got });
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var c = try Client.init(gpa, io, &env);
    defer c.deinit();
    // No resolver knows this name; only the pin can reach the server.
    const url = try std.fmt.allocPrint(gpa, "http://pinned.invalid:{d}/x", .{lb.port()});
    defer gpa.free(url);
    const pin = try std.Io.net.IpAddress.parse("127.0.0.1", lb.port());
    var r = try getWeb(&c.direct, gpa, try std.Uri.parse(url), .plain, "pinned.invalid", lb.port(), pin, 4);
    defer r.deinit(gpa);
    fut.await(io);
    try std.testing.expectEqual(@as(u16, 302), r.status);
    try std.testing.expectEqualStrings("/next", r.location);
    try std.testing.expectEqualStrings("text/plain", r.content_type);
    try std.testing.expectEqualStrings("0123", r.body);
    try std.testing.expect(r.truncated);
    const req = got orelse return error.NoRequest;
    try std.testing.expectEqualStrings("/x", req.target);
    const host_line = try std.fmt.allocPrint(gpa, "host: pinned.invalid:{d}\n", .{lb.port()});
    defer gpa.free(host_line);
    try std.testing.expect(std.ascii.findIgnoreCase(req.head, host_line) != null);
    try std.testing.expect(std.ascii.findIgnoreCase(req.head, "authorization") == null);
    try std.testing.expect(std.ascii.findIgnoreCase(req.head, "cookie") == null);
}

test "ipText round-trips through IpAddress.parse" {
    var buf: [64]u8 = undefined;
    for ([_][]const u8{ "8.8.8.8", "2606:4700::1111", "::ffff:1.2.3.4" }) |text| {
        const a = try std.Io.net.IpAddress.parse(text, 0);
        const b = try std.Io.net.IpAddress.parse(ipText(a, &buf), 0);
        try std.testing.expect(a.eql(&b));
    }
}

test "a fixed port that just served a callback can be used again at once" {
    const io = std.testing.io;
    const port = free: {
        var lb = try Loopback.listen(io);
        defer lb.deinit(io);
        break :free lb.port();
    };
    for (0..3) |_| {
        var lb = try Loopback.listenPort(io, port);
        defer lb.deinit(io);
        // Taken while it is open, and free again after it has served a request.
        try std.testing.expectError(error.AddressInUse, Loopback.listenPort(io, port));
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", port);
        const conn = try addr.connect(io, .{ .mode = .stream });
        defer conn.close(io);
        var buf: [64]u8 = undefined;
        var w = conn.writer(io, &buf);
        try w.interface.writeAll("GET /x HTTP/1.1\r\n\r\n");
        try w.interface.flush();
        // The probe above is the first connection: it closed without sending a request.
        const target = while (true) break lb.acceptRequestTarget(std.testing.allocator, io) catch |err| switch (err) {
            error.Canceled => return err,
            else => continue,
        };
        defer std.testing.allocator.free(target);
        try std.testing.expectEqualStrings("/x", target);
        try lb.respondRaw(io, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
        // Read to the end as a browser does. Closing with the response unread would reset
        // the connection, and the port would never be in TIME_WAIT.
        var r = conn.reader(io, &buf);
        _ = try r.interface.discardRemaining();
    }
}
