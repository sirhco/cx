//! OAuth 2.0 authorization-code flow with PKCE (RFC 6749, RFC 7636) for `cx login`.
//!
//! Browser mode listens on a loopback port, opens the authorize URL, and takes
//! one callback within `LoginOptions.callback_limit` (5 minutes). `--no-browser`
//! mode prints the URL and reads the address-bar URL (or the bare code) the user
//! pastes back. Both then exchange the code at the token endpoint.
//!
//! Secrets (the code, the verifier, `client_secret`, tokens) are held only in
//! buffers that are wiped before they are freed, and never reach `out`, argv, or
//! `lastError()`. All randomness comes from `io.randomSecure`.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("../shared/shared.zig");
const net = shared.net;
const secret = shared.secret;

pub const Pkce = struct { verifier: [43]u8, challenge: [43]u8 };

/// The PKCE pair for `seed`: the verifier is base64url (no padding) of the
/// seed, the challenge base64url(SHA-256(verifier)). Deterministic, for tests.
pub fn pkceFrom(seed: [32]u8) Pkce {
    var p: Pkce = undefined;
    _ = std.base64.url_safe_no_pad.Encoder.encode(&p.verifier, &seed);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&p.verifier, &digest, .{});
    _ = std.base64.url_safe_no_pad.Encoder.encode(&p.challenge, &digest);
    return p;
}

/// A fresh PKCE pair from `io.randomSecure`. Fails rather than fall back to a
/// weak seed, so it returns an error union (the brief's `Pkce` could not).
pub fn newPkce(io: std.Io) !Pkce {
    var seed: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &seed);
    try io.randomSecure(&seed);
    return pkceFrom(seed);
}

pub const AuthorizeParams = struct {
    endpoint: []const u8,
    client_id: []const u8,
    redirect_uri: []const u8,
    scope: []const u8,
    state: []const u8,
    challenge: []const u8,
    extra: []const [2][]const u8 = &.{},
};

/// RFC 3986 unreserved characters pass; every other byte is `%XX`.
fn writeEscaped(w: *std.Io.Writer, s: []const u8) !void {
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.' or c == '~') try w.writeByte(c) else try w.print("%{X:0>2}", .{c});
    }
}

/// `k=v&k=v`, percent-encoded. The caller frees the result with `gpa`; pass a
/// `secret.Wiping` allocator when a value is a secret.
pub fn formEncode(gpa: std.mem.Allocator, pairs: []const [2][]const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    for (pairs, 0..) |kv, i| {
        if (i > 0) try out.writer.writeByte('&');
        try writeEscaped(&out.writer, kv[0]);
        try out.writer.writeByte('=');
        try writeEscaped(&out.writer, kv[1]);
    }
    return out.toOwnedSlice();
}

/// The authorize URL: `endpoint?response_type=code&…&code_challenge_method=S256`
/// followed by `p.extra`. The caller frees it with `gpa`.
pub fn authorizeUrl(gpa: std.mem.Allocator, p: AuthorizeParams) ![]u8 {
    var pairs: std.ArrayList([2][]const u8) = .empty;
    defer pairs.deinit(gpa);
    try pairs.appendSlice(gpa, &.{
        .{ "response_type", "code" },         .{ "client_id", p.client_id }, .{ "redirect_uri", p.redirect_uri },
        .{ "scope", p.scope },                .{ "state", p.state },         .{ "code_challenge", p.challenge },
        .{ "code_challenge_method", "S256" },
    });
    try pairs.appendSlice(gpa, p.extra);
    const q = try formEncode(gpa, pairs.items);
    defer gpa.free(q);
    const sep: u8 = if (std.mem.indexOfScalar(u8, p.endpoint, '?') == null) '?' else '&';
    return std.fmt.allocPrint(gpa, "{s}{c}{s}", .{ p.endpoint, sep, q });
}

pub const CallbackError = error{ StateMismatch, AccessDenied, MissingCode } || std.mem.Allocator.Error;

/// The authorization code from what the provider redirected to. `input` is a
/// request target (`/callback?code=…&state=…`), a full URL (what a
/// `--no-browser` user pastes), or a bare code (no `?`, `=`, `/` or `&`).
/// Every form but the bare code must carry exactly one `state`, equal to
/// `expected_state` (compared in constant time); otherwise `StateMismatch`,
/// even when the reply is an `error=`. An `error=` reply with the right state
/// is `AccessDenied`. No single non-empty `code` is `MissingCode`. The query
/// ends at `#`. The code is allocated in `arena`.
pub fn parseCallback(arena: std.mem.Allocator, input: []const u8, expected_state: []const u8) CallbackError![]const u8 {
    const t = std.mem.trim(u8, input, " \t\r\n");
    const qpos = std.mem.indexOfScalar(u8, t, '?') orelse {
        if (t.len == 0 or std.mem.indexOfAny(u8, t, "=/&") != null) return error.MissingCode;
        return arena.dupe(u8, t);
    };
    const end = std.mem.indexOfScalarPos(u8, t, qpos + 1, '#') orelse t.len;
    var code: ?[]const u8 = null;
    var codes: usize = 0;
    var state: ?[]const u8 = null;
    var states: usize = 0;
    var denied = false;
    var it = std.mem.splitScalar(u8, t[qpos + 1 .. end], '&');
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse pair.len;
        const k = pair[0..eq];
        const v = if (eq < pair.len) pair[eq + 1 ..] else "";
        if (std.mem.eql(u8, k, "code")) {
            codes += 1;
            code = v;
        } else if (std.mem.eql(u8, k, "state")) {
            states += 1;
            state = v;
        } else if (std.mem.eql(u8, k, "error")) denied = true;
    }
    if (states != 1) return error.StateMismatch;
    if (!eqlConstantTime(try percentDecode(arena, state.?), expected_state)) return error.StateMismatch;
    if (denied) return error.AccessDenied;
    if (codes != 1) return error.MissingCode;
    const c = try percentDecode(arena, code.?);
    if (c.len == 0) return error.MissingCode;
    return c;
}

/// Equal lengths compare in time independent of the contents. An empty
/// expected value never matches.
fn eqlConstantTime(got: []const u8, want: []const u8) bool {
    if (want.len == 0 or got.len != want.len) return false;
    var diff: u8 = 0;
    for (got, want) |x, y| diff |= x ^ y;
    return diff == 0;
}

/// `%XX` and `+` (space) decoding. A `%` not followed by two hex digits is kept.
fn percentDecode(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out = try arena.alloc(u8, s.len);
    var i: usize = 0;
    var n: usize = 0;
    while (i < s.len) : (n += 1) {
        if (s[i] == '%' and i + 2 < s.len) {
            if (std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16)) |b| {
                out[n] = b;
                i += 3;
                continue;
            } else |_| {}
        }
        out[n] = if (s[i] == '+') ' ' else s[i];
        i += 1;
    }
    return out[0..n];
}

pub const TokenResponse = struct {
    access_token: []const u8,
    expires_in: ?i64 = null,
    refresh_token: ?[]const u8 = null,
};

const last_error_cap = 512;
threadlocal var last_error_buf: [last_error_cap]u8 = undefined;
threadlocal var last_error_len: usize = 0;

/// Why the most recent `error.OAuthRejected` on this thread happened, redacted,
/// with control bytes replaced by `?`, at most 512 bytes.
pub fn lastError() []const u8 {
    return last_error_buf[0..last_error_len];
}

/// Redacts `secrets` from the whole `text` first, then truncates, so no cut can
/// leave a secret's prefix behind.
fn setLastError(scratch: std.mem.Allocator, text: []const u8, secrets: []const []const u8) void {
    const clean = secret.redact(scratch, text, secrets) catch "token endpoint rejected the request";
    const n = @min(clean.len, last_error_cap);
    for (clean[0..n], last_error_buf[0..n]) |c, *d| d.* = if (c < 0x20 or c == 0x7f) '?' else c;
    last_error_len = n;
}

pub const TokenError = error{OAuthRejected} || std.mem.Allocator.Error;

/// A token endpoint reply. Anything but a 200 JSON object with a non-empty
/// `access_token` and no `error` is `OAuthRejected`, with `lastError()` set to
/// `"<error>: <error_description>"` or a fixed description. Strings are copied
/// into `arena`.
pub fn parseTokenResponse(arena: std.mem.Allocator, status: u16, body: []const u8) TokenError!TokenResponse {
    return parseTokenResponseRedacting(arena, status, body, &.{});
}

/// `parseTokenResponse` that also redacts `secrets` (the code, verifier and
/// client secret just sent) from `lastError()`.
pub fn parseTokenResponseRedacting(arena: std.mem.Allocator, status: u16, body: []const u8, secrets: []const []const u8) TokenError!TokenResponse {
    const Raw = struct {
        access_token: ?[]const u8 = null,
        expires_in: ?i64 = null,
        refresh_token: ?[]const u8 = null,
        @"error": ?[]const u8 = null,
        error_description: ?[]const u8 = null,
    };
    const raw = std.json.parseFromSliceLeaky(Raw, arena, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            var buf: [64]u8 = undefined;
            const msg = if (status != 200)
                std.fmt.bufPrint(&buf, "token endpoint returned HTTP {d}", .{status}) catch unreachable
            else
                std.fmt.bufPrint(&buf, "token response is not valid JSON (HTTP {d})", .{status}) catch unreachable;
            setLastError(arena, msg, &.{});
            return error.OAuthRejected;
        },
    };
    var all: std.ArrayList([]const u8) = .empty;
    try all.appendSlice(arena, secrets);
    if (raw.access_token) |s| try all.append(arena, s);
    if (raw.refresh_token) |s| try all.append(arena, s);
    if (status != 200 or raw.@"error" != null) {
        const msg = if (raw.@"error") |e|
            (if (raw.error_description) |d| try std.fmt.allocPrint(arena, "{s}: {s}", .{ e, d }) else e)
        else
            try std.fmt.allocPrint(arena, "token endpoint returned HTTP {d}", .{status});
        setLastError(arena, msg, all.items);
        return error.OAuthRejected;
    }
    const access = raw.access_token orelse "";
    if (access.len == 0) {
        setLastError(arena, "token response has no access_token", &.{});
        return error.OAuthRejected;
    }
    return .{ .access_token = access, .expires_in = raw.expires_in, .refresh_token = raw.refresh_token };
}

/// Opens `url` with `open` (macOS) or `xdg-open` (Linux), the URL as its own
/// argument, which no shell parses. Only `http(s)://` URLs are opened, so a URL can
/// never be read as an option. Failures are ignored: the URL is also printed. A cancel
/// that lands here is re-armed, so the caller gets it at its next cancellation point.
///
/// The launcher runs through `process.launchDetached`: its output goes to
/// /dev/null and it is never waited for or killed, because a generic `xdg-open`
/// runs the browser in the foreground as its child.
pub fn openBrowser(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, url: []const u8) void {
    if (!std.mem.startsWith(u8, url, "https://") and !std.mem.startsWith(u8, url, "http://")) return;
    const argv: []const []const u8 = switch (builtin.os.tag) {
        .macos => &.{ "open", url },
        .linux => &.{ "xdg-open", url },
        else => return,
    };
    shared.process.launchDetached(gpa, io, argv, env) catch |err| if (err == error.Canceled) io.recancel();
}

pub const Flow = struct {
    auth_endpoint: []const u8,
    token_endpoint: []const u8,
    client_id: []const u8,
    client_secret: ?[]const u8 = null,
    scope: []const u8,
    extra_auth: []const [2][]const u8 = &.{},
    redirect: Redirect = .{},
};

/// The redirect URI `http://<host>:<port><path>` a provider has registered. The listener
/// always binds 127.0.0.1.
pub const Redirect = struct {
    host: []const u8 = "127.0.0.1",
    path: []const u8 = "/callback",
    /// Tried in order. Empty: any free port, for providers that accept every loopback port.
    ports: []const u16 = &.{},
};

/// One trimmed line, written into `buf`.
pub const LineSource = struct {
    ctx: *anyopaque,
    readLineFn: *const fn (ctx: *anyopaque, buf: []u8) anyerror![]const u8,
};

/// Tokens whose strings live in `arena`. `deinit` wipes them and frees the arena.
pub const OwnedTokens = struct {
    value: TokenResponse,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: OwnedTokens) void {
        std.crypto.secureZero(u8, @constCast(self.value.access_token));
        if (self.value.refresh_token) |r| std.crypto.secureZero(u8, @constCast(r));
        var arena = self.arena;
        arena.deinit();
    }
};

/// How browser mode shows the authorize URL. Tests replace `openBrowser`. It must return
/// promptly: the callback wait is already running, but login reads it only afterwards.
pub const Opener = struct {
    ctx: ?*anyopaque,
    openFn: *const fn (ctx: ?*anyopaque, gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, url: []const u8) void,
};

/// Opens the system browser.
pub const system_opener: Opener = .{ .ctx = null, .openFn = systemOpen };

fn systemOpen(_: ?*anyopaque, gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, url: []const u8) void {
    openBrowser(gpa, io, env, url);
}

pub const LoginOptions = struct {
    /// How long browser mode waits for the callback.
    callback_limit: std.Io.Duration = .fromSeconds(5 * 60),
    opener: Opener = system_opener,
    /// How long the token request may take.
    request_limit_ms: i64 = default_request_limit_ms,
};

const paste_prompt = "After approving, copy the full URL from your browser's address bar (it will fail to load) and paste it here:";
const token_body_limit = 64 * 1024;
/// Longest one sign-in request may take, so that a stalled connection cannot hold it up.
pub const default_request_limit_ms: i64 = 30_000;

/// Signs in with the authorization-code flow and returns the tokens. The
/// caller calls `deinit()`. See the file comment for the two modes. `Timeout` means the
/// token endpoint did not answer, `LoginTimedOut` that no callback came.
pub fn login(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, net_client: *net.Client, flow: Flow, no_browser: bool, out: *std.Io.Writer, in: LineSource) !OwnedTokens {
    return loginWith(gpa, io, env, net_client, flow, no_browser, out, in, .{});
}

/// `login` with injectable time limits and browser opener.
pub fn loginWith(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, net_client: *net.Client, flow: Flow, no_browser: bool, out: *std.Io.Writer, in: LineSource, opts: LoginOptions) !OwnedTokens {
    var pkce = try newPkce(io);
    defer std.crypto.secureZero(u8, &pkce.verifier);
    var state_bytes: [16]u8 = undefined;
    try io.randomSecure(&state_bytes);
    const state = std.fmt.bytesToHex(state_bytes, .lower);

    // `--no-browser` listens on a random port too, so the redirect URI it prints is a real
    // one. With registered ports it needs none, so a busy port cannot stop it.
    const ports = flow.redirect.ports;
    var lb: ?net.Loopback = if (no_browser and ports.len > 0) null else try listenFor(io, ports);
    defer if (lb) |*l| l.deinit(io);
    const port = if (lb) |*l| l.port() else ports[0];
    var redirect_buf: [128]u8 = undefined;
    const redirect_uri = try std.fmt.bufPrint(&redirect_buf, "http://{s}:{d}{s}", .{ flow.redirect.host, port, flow.redirect.path });

    const url = try authorizeUrl(gpa, .{
        .endpoint = flow.auth_endpoint,
        .client_id = flow.client_id,
        .redirect_uri = redirect_uri,
        .scope = flow.scope,
        .state = &state,
        .challenge = &pkce.challenge,
        .extra = flow.extra_auth,
    });
    defer gpa.free(url);
    try out.print("Open this URL to sign in:\n{s}\n", .{url});
    try out.flush();

    // Scratch for the code, the form and the parsed reply; wiped when freed.
    var wiping: secret.Wiping = .init(gpa);
    var scratch = std.heap.ArenaAllocator.init(wiping.allocator());
    defer scratch.deinit();
    const sa = scratch.allocator();

    const code = if (no_browser) blk: {
        try out.writeAll(paste_prompt ++ "\n");
        try out.flush();
        var line_buf: [4096]u8 = undefined;
        defer std.crypto.secureZero(u8, &line_buf);
        const line = try in.readLineFn(in.ctx, &line_buf);
        break :blk try parseCallback(sa, line, &state);
    } else try awaitCallback(gpa, io, env, &lb.?, flow.redirect.path, url, &state, sa, opts);

    var pairs: [6][2][]const u8 = undefined;
    var n: usize = 0;
    for ([_][2][]const u8{
        .{ "grant_type", "authorization_code" }, .{ "code", code },                    .{ "redirect_uri", redirect_uri },
        .{ "client_id", flow.client_id },        .{ "code_verifier", &pkce.verifier },
    }) |kv| {
        pairs[n] = kv;
        n += 1;
    }
    if (flow.client_secret) |s| {
        pairs[n] = .{ "client_secret", s };
        n += 1;
    }
    const form = try formEncode(sa, pairs[0..n]);
    const fetched = try postFormWithin(gpa, io, net_client, flow.token_endpoint, form, opts.request_limit_ms);
    defer secret.zeroAndFree(gpa, fetched.body);
    const tr = try parseTokenResponseRedacting(sa, fetched.status, fetched.body, &.{ code, &pkce.verifier, flow.client_secret orelse "" });

    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const value: TokenResponse = .{
        .access_token = try a.dupe(u8, tr.access_token),
        .expires_in = tr.expires_in,
        .refresh_token = if (tr.refresh_token) |r| try a.dupe(u8, r) else null,
    };
    return .{ .value = value, .arena = arena };
}

/// `postForm`, or `Timeout` after `limit_ms`. The request runs in its own task, so a
/// cancelled caller gets `Canceled` and not the error the broken-off request made of it.
/// The caller frees the body, at most 64 KiB, with `secret.zeroAndFree`.
pub fn postFormWithin(gpa: std.mem.Allocator, io: std.Io, client: *net.Client, url: []const u8, form: []const u8, limit_ms: i64) anyerror!net.Fetched {
    return replyWithin(gpa, io, limit_ms, post, .{ gpa, client, url, form });
}

fn post(gpa: std.mem.Allocator, client: *net.Client, url: []const u8, form: []const u8) anyerror!net.Fetched {
    return client.postForm(gpa, url, form, token_body_limit);
}

const ReplyRace = union(enum) { reply: anyerror!net.Fetched, timer: std.Io.Cancelable!void };

/// `request(args...)`, whose reply body is allocated with `gpa`, or `Timeout` after `limit_ms`.
fn replyWithin(gpa: std.mem.Allocator, io: std.Io, limit_ms: i64, comptime request: anytype, args: anytype) anyerror!net.Fetched {
    var buf: [2]ReplyRace = undefined;
    var race = std.Io.Select(ReplyRace).init(io, &buf);
    defer while (race.cancel()) |left| switch (left) {
        .reply => |r| if (r) |f| secret.zeroAndFree(gpa, f.body) else |_| {},
        .timer => {},
    };
    // The timer first: once the request is sent, nothing here may fail.
    try race.concurrent(.timer, sleepFor, .{ io, std.Io.Duration.fromMilliseconds(limit_ms) });
    try race.concurrent(.reply, request, args);
    switch (try race.await()) {
        .reply => |r| return r,
        .timer => {
            // A code or a token is handed out once: use a reply that arrived together with the timer.
            while (race.cancel()) |left| switch (left) {
                .reply => |r| if (r) |f| return f else |_| {},
                .timer => {},
            };
            return error.Timeout;
        },
    }
}

const Race = union(enum) {
    callback: anyerror![]u8,
    timer: std.Io.Cancelable!void,
};

/// Browser mode: opens the URL, then waits for the callback or the limit,
/// whichever comes first, and answers the browser tab.
fn awaitCallback(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, lb: *net.Loopback, path: []const u8, url: []const u8, state: []const u8, sa: std.mem.Allocator, opts: LoginOptions) ![]const u8 {
    var buf: [2]Race = undefined;
    var race = std.Io.Select(Race).init(io, &buf);
    defer while (race.cancel()) |left| switch (left) {
        .callback => |r| if (r) |t| secret.zeroAndFree(gpa, t) else |_| {},
        .timer => {},
    };
    try race.concurrent(.callback, acceptCallback, .{ lb, path, gpa, io });
    try race.concurrent(.timer, sleepFor, .{ io, opts.callback_limit });
    // The listener is already accepting. The opener only starts the launcher.
    opts.opener.openFn(opts.opener.ctx, gpa, io, env, url);
    const target = switch (try race.await()) {
        .timer => |r| {
            try r;
            return error.LoginTimedOut;
        },
        .callback => |r| try r,
    };
    defer secret.zeroAndFree(gpa, target);
    const code = parseCallback(sa, target, state) catch |err| {
        lb.respondHtml(io, "<p>cx: sign-in failed. Return to the terminal for details.</p>") catch {};
        return err;
    };
    lb.respondHtml(io, "<p>cx: signed in. You can close this tab.</p>") catch {};
    return code;
}

/// The first free port of `ports`, or any port when there are none to choose from.
fn listenFor(io: std.Io, ports: []const u16) !net.Loopback {
    if (ports.len == 0) return net.Loopback.listen(io);
    for (ports) |p| return net.Loopback.listenPort(io, p) catch |err| switch (err) {
        error.AddressInUse => continue,
        else => return err,
    };
    return error.CallbackPortsBusy;
}

fn sleepFor(io: std.Io, d: std.Io.Duration) std.Io.Cancelable!void {
    return io.sleep(d, .awake);
}

/// Connections a stray local client may make before the callback arrives.
const max_strays = 32;

/// The first request to `path`. Other paths (a favicon, a probe) get a 404
/// and the wait goes on.
fn acceptCallback(lb: *net.Loopback, path: []const u8, gpa: std.mem.Allocator, io: std.Io) anyerror![]u8 {
    var strays: usize = 0;
    while (true) : (strays += 1) {
        const target = lb.acceptRequestTarget(gpa, io) catch |err| {
            if (err == error.Canceled or strays >= max_strays) return err;
            continue;
        };
        const rest = if (std.mem.startsWith(u8, target, path)) target[path.len..] else "x";
        if (rest.len == 0 or rest[0] == '?') return target;
        secret.zeroAndFree(gpa, target);
        lb.respondRaw(io, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n") catch {};
        if (strays >= max_strays) return error.LoginCallbackInvalid;
    }
}

test "pkce matches RFC 7636 shape" {
    const p = pkceFrom(@as([32]u8, @splat(0)));
    for (p.verifier) |c| try std.testing.expect(std.ascii.isAlphanumeric(c) or c == '-' or c == '_');
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&p.verifier, &digest, .{});
    var want: [43]u8 = undefined;
    _ = std.base64.url_safe_no_pad.Encoder.encode(&want, &digest);
    try std.testing.expectEqualSlices(u8, &want, &p.challenge);
}

test "pkce matches the RFC 7636 appendix B example" {
    const seed = [32]u8{ 116, 24, 223, 180, 151, 153, 224, 37, 79, 250, 96, 125, 216, 173, 187, 186, 22, 212, 37, 77, 105, 214, 191, 240, 91, 88, 5, 88, 83, 132, 141, 121 };
    const p = pkceFrom(seed);
    try std.testing.expectEqualStrings("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", &p.verifier);
    try std.testing.expectEqualStrings("E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", &p.challenge);
}

test "newPkce draws a fresh verifier each call" {
    const a = try newPkce(std.testing.io);
    const b = try newPkce(std.testing.io);
    try std.testing.expect(!std.mem.eql(u8, &a.verifier, &b.verifier));
}

test "authorizeUrl encodes parameters" {
    const gpa = std.testing.allocator;
    const u = try authorizeUrl(gpa, .{ .endpoint = "https://accounts.google.com/o/oauth2/v2/auth", .client_id = "id", .redirect_uri = "http://127.0.0.1:5/callback", .scope = "a b", .state = "s", .challenge = "c", .extra = &.{.{ "access_type", "offline" }} });
    defer gpa.free(u);
    try std.testing.expect(std.mem.indexOf(u8, u, "redirect_uri=http%3A%2F%2F127.0.0.1%3A5%2Fcallback") != null);
    try std.testing.expect(std.mem.indexOf(u8, u, "scope=a%20b") != null);
    try std.testing.expect(std.mem.indexOf(u8, u, "code_challenge_method=S256") != null);
    try std.testing.expect(std.mem.indexOf(u8, u, "access_type=offline") != null);
    try std.testing.expect(std.mem.startsWith(u8, u, "https://accounts.google.com/o/oauth2/v2/auth?response_type=code&"));
}

test "parseCallback handles target, pasted URL, bare code, errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("4/abc", try parseCallback(a, "/callback?code=4%2Fabc&state=s1", "s1"));
    try std.testing.expectEqualStrings("xyz", try parseCallback(a, "http://127.0.0.1:9/callback?state=s1&code=xyz&scope=q", "s1"));
    try std.testing.expectEqualStrings("rawcode", try parseCallback(a, "  rawcode \n", "s1"));
    try std.testing.expectError(error.StateMismatch, parseCallback(a, "/cb?code=x&state=evil", "s1"));
    try std.testing.expectError(error.AccessDenied, parseCallback(a, "/cb?error=access_denied&state=s1", "s1"));
    try std.testing.expectError(error.MissingCode, parseCallback(a, "/cb?state=s1", "s1"));
}

test "parseCallback requires the state on every form but the bare code" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.StateMismatch, parseCallback(a, "/callback?code=x", "s1"));
    try std.testing.expectError(error.StateMismatch, parseCallback(a, "http://127.0.0.1:9/callback?code=x", "s1"));
    try std.testing.expectError(error.StateMismatch, parseCallback(a, "/callback?code=x&state=", "s1"));
    try std.testing.expectError(error.StateMismatch, parseCallback(a, "/callback?code=x&state=s1x", "s1"));
    try std.testing.expectError(error.StateMismatch, parseCallback(a, "/callback?code=x&state=s1&state=s1", "s1"));
    // An error reply without the state is not trusted either.
    try std.testing.expectError(error.StateMismatch, parseCallback(a, "/callback?error=access_denied", "s1"));
    try std.testing.expectError(error.MissingCode, parseCallback(a, "/callback?code=a&code=b&state=s1", "s1"));
    try std.testing.expectError(error.MissingCode, parseCallback(a, "/callback?code=&state=s1", "s1"));
    try std.testing.expectError(error.MissingCode, parseCallback(a, "", "s1"));
    try std.testing.expectError(error.MissingCode, parseCallback(a, "a/b", "s1"));
    // The fragment is not part of the query.
    try std.testing.expectEqualStrings("q", try parseCallback(a, "/callback?code=q&state=s1#state=evil", "s1"));
    try std.testing.expectEqualStrings("a b", try parseCallback(a, "/callback?code=a+b&state=s1", "s1"));
    try std.testing.expectEqualStrings("%zz%", try parseCallback(a, "/callback?code=%zz%&state=s1", "s1"));
}

test "parseTokenResponse success and error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ok = try parseTokenResponse(arena.allocator(), 200, "{\"access_token\":\"ya29\",\"expires_in\":3599,\"refresh_token\":\"1//r\",\"token_type\":\"Bearer\"}");
    try std.testing.expectEqualStrings("ya29", ok.access_token);
    try std.testing.expectEqual(@as(?i64, 3599), ok.expires_in);
    try std.testing.expectError(error.OAuthRejected, parseTokenResponse(arena.allocator(), 400, "{\"error\":\"invalid_grant\",\"error_description\":\"Bad Request\"}"));
    try std.testing.expect(std.mem.indexOf(u8, lastError(), "invalid_grant") != null);
}

test "parseTokenResponse rejects redirects, missing tokens, and bad JSON, and redacts lastError" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectError(error.OAuthRejected, parseTokenResponse(a, 302, "{\"access_token\":\"ya29\"}"));
    try std.testing.expectEqualStrings("token endpoint returned HTTP 302", lastError());
    try std.testing.expectError(error.OAuthRejected, parseTokenResponse(a, 200, "{\"token_type\":\"Bearer\"}"));
    try std.testing.expectEqualStrings("token response has no access_token", lastError());
    try std.testing.expectError(error.OAuthRejected, parseTokenResponse(a, 200, "<html>"));
    try std.testing.expectEqualStrings("token response is not valid JSON (HTTP 200)", lastError());
    try std.testing.expectError(error.OAuthRejected, parseTokenResponse(a, 200, "{\"access_token\":\"tok-123\",\"error\":\"x\",\"error_description\":\"saw tok-123\\u001b[2J\"}"));
    try std.testing.expectEqualStrings("x: saw [REDACTED]?[2J", lastError());
    try std.testing.expectError(error.OAuthRejected, parseTokenResponseRedacting(a, 400, "{\"error\":\"invalid_client\",\"error_description\":\"bad secret hunter2 for code C0DE\"}", &.{ "hunter2", "C0DE" }));
    try std.testing.expectEqualStrings("invalid_client: bad secret [REDACTED] for code [REDACTED]", lastError());
    const long = "{\"error\":\"e\",\"error_description\":\"" ++ shared.text.repeat("y", 2000) ++ "\"}";
    try std.testing.expectError(error.OAuthRejected, parseTokenResponse(a, 400, long));
    try std.testing.expectEqual(@as(usize, last_error_cap), lastError().len);
}

test "formEncode percent-encodes keys and values" {
    const gpa = std.testing.allocator;
    const f = try formEncode(gpa, &.{ .{ "a b", "x&y=z" }, .{ "k", "~-._" }, .{ "e", "" } });
    defer gpa.free(f);
    try std.testing.expectEqualStrings("a%20b=x%26y%3Dz&k=~-._&e=", f);
}

test "fuzz: oauth_callback_query" {
    const Probe = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [512]u8 = undefined;
            const n = smith.slice(&buf);
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            _ = parseCallback(arena.allocator(), buf[0..n], "state") catch return;
        }
    };
    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{ "/cb?code=a&state=state", "%zz", "?&&==" }) ++ @import("fuzz_corpus").oauth_callback_query.*) });
}

test "fuzz: oauth_token_response" {
    const Probe = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [512]u8 = undefined;
            const n = smith.slice(&buf);
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            _ = parseTokenResponse(arena.allocator(), 200, buf[0..n]) catch return;
        }
    };
    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{ "{\"access_token\":\"a\"}", "{\"error\":1}" }) ++ @import("fuzz_corpus").oauth_token_response.*) });
}

/// Fails a test that blocks for longer than 60 s instead of hanging the suite. Generous:
/// it must only catch a hang, never a loaded machine.
fn watchdog(io: std.Io) void {
    io.sleep(.fromSeconds(60), .awake) catch return;
    @panic("oauth test timed out after 60 s");
}

/// A mock token endpoint: reads one request, keeps it for the test, and answers `reply`.
/// An empty `reply` is never sent: the connection stays open until `deinit`.
const MockToken = struct {
    lb: net.Loopback,
    reply: []const u8,
    got: ?net.Request = null,
    /// Set when the request has arrived.
    arrived: std.Io.Event = .unset,

    fn serve(self: *MockToken, io: std.Io) void {
        self.got = self.lb.acceptRequest(std.testing.allocator, io, 64 * 1024) catch return;
        self.arrived.set(io);
        if (self.reply.len == 0) return;
        self.lb.respondRaw(io, self.reply) catch {};
    }

    fn deinit(self: *MockToken, io: std.Io) void {
        if (self.got) |*r| r.deinit(std.testing.allocator);
        self.lb.deinit(io);
    }

    fn url(self: *const MockToken, buf: []u8) ![]const u8 {
        return std.fmt.bufPrint(buf, "http://127.0.0.1:{d}/token", .{self.lb.port()});
    }

    fn formValue(self: *const MockToken, key: []const u8) ?[]const u8 {
        const body = (self.got orelse return null).body;
        var it = std.mem.splitScalar(u8, body, '&');
        while (it.next()) |pair| {
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
            if (std.mem.eql(u8, pair[0..eq], key)) return pair[eq + 1 ..];
        }
        return null;
    }
};

const ok_reply = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 75\r\nConnection: close\r\n\r\n" ++
    "{\"access_token\":\"ya29.mock\",\"expires_in\":3600,\"refresh_token\":\"1//mock\"}";

test "login --no-browser exchanges a pasted URL against a mock token endpoint" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    var mock: MockToken = .{ .lb = try net.Loopback.listen(io), .reply = ok_reply };
    defer mock.deinit(io);
    var fut = try io.concurrent(MockToken.serve, .{ &mock, io });
    defer fut.cancel(io);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var client = try net.Client.init(gpa, io, &env);
    defer client.deinit();
    var url_buf: [64]u8 = undefined;
    const token_url = try mock.url(&url_buf);
    var out_buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    // The state is generated inside login; the test reads it from the printed URL and builds the paste.
    var paste: PasteFromPrintedUrl = .{ .out = &out };
    const tr = try login(gpa, io, &env, &client, .{ .auth_endpoint = "https://example.invalid/auth", .token_endpoint = token_url, .client_id = "cid", .client_secret = "sec", .scope = "s" }, true, &out, paste.source());
    defer tr.deinit();
    try std.testing.expectEqualStrings("1//mock", tr.value.refresh_token.?);
    try std.testing.expectEqualStrings("ya29.mock", tr.value.access_token);
    try std.testing.expectEqual(@as(?i64, 3600), tr.value.expires_in);
    fut.await(io);
    const printed = out.buffered();
    try std.testing.expect(std.mem.indexOf(u8, printed, "Open this URL to sign in:\nhttps://example.invalid/auth?response_type=code&") != null);
    try std.testing.expect(std.mem.indexOf(u8, printed, "After approving, copy the full URL from your browser's address bar (it will fail to load) and paste it here:") != null);
    try std.testing.expectEqualStrings("application/x-www-form-urlencoded", mock.got.?.content_type);
    try std.testing.expectEqualStrings("authorization_code", mock.formValue("grant_type").?);
    try std.testing.expectEqualStrings("C", mock.formValue("code").?);
    try std.testing.expectEqualStrings("cid", mock.formValue("client_id").?);
    try std.testing.expectEqualStrings("sec", mock.formValue("client_secret").?);
    try std.testing.expectEqual(@as(usize, 43), mock.formValue("code_verifier").?.len);
    try std.testing.expect(std.mem.startsWith(u8, mock.formValue("redirect_uri").?, "http%3A%2F%2F127.0.0.1%3A"));
    // The verifier hashes to the challenge in the printed URL.
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(mock.formValue("code_verifier").?, &digest, .{});
    var challenge: [43]u8 = undefined;
    _ = std.base64.url_safe_no_pad.Encoder.encode(&challenge, &digest);
    var want_buf: [80]u8 = undefined;
    try std.testing.expect(std.mem.indexOf(u8, printed, try std.fmt.bufPrint(&want_buf, "code_challenge={s}&", .{challenge})) != null);
}

test "login --no-browser rejects a paste with the wrong state before any token request" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var client = try net.Client.init(gpa, io, &env);
    defer client.deinit();
    var out_buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var paste: FixedLine = .{ .line = "http://127.0.0.1:1/callback?code=C&state=0000" };
    // The token endpoint is a closed port: reaching it would fail differently.
    try std.testing.expectError(error.StateMismatch, login(gpa, io, &env, &client, .{ .auth_endpoint = "https://example.invalid/auth", .token_endpoint = "http://127.0.0.1:1/token", .client_id = "cid", .scope = "s" }, true, &out, paste.source()));
}

test "login --no-browser reports a rejected exchange without echoing secrets" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    const body = "{\"error\":\"invalid_client\",\"error_description\":\"secret sec-XYZ rejected\"}";
    var mock: MockToken = .{ .lb = try net.Loopback.listen(io), .reply = "HTTP/1.1 401 Unauthorized\r\nContent-Type: application/json\r\nContent-Length: " ++ std.fmt.comptimePrint("{d}", .{body.len}) ++ "\r\nConnection: close\r\n\r\n" ++ body };
    defer mock.deinit(io);
    var fut = try io.concurrent(MockToken.serve, .{ &mock, io });
    defer fut.cancel(io);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var client = try net.Client.init(gpa, io, &env);
    defer client.deinit();
    var url_buf: [64]u8 = undefined;
    var out_buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var paste: PasteFromPrintedUrl = .{ .out = &out };
    try std.testing.expectError(error.OAuthRejected, login(gpa, io, &env, &client, .{ .auth_endpoint = "https://example.invalid/auth", .token_endpoint = try mock.url(&url_buf), .client_id = "cid", .client_secret = "sec-XYZ", .scope = "s" }, true, &out, paste.source()));
    try std.testing.expectEqualStrings("invalid_client: secret [REDACTED] rejected", lastError());
}

/// Test opener: instead of a browser, plays the provider redirecting back to the
/// loopback listener with `code=C` and the state from the URL (or `state_override`).
const FakeBrowser = struct {
    io: std.Io,
    state_override: ?[]const u8 = null,
    target: [512]u8 = undefined,
    target_len: usize = 0,
    hit: ?std.Io.Future(void) = null,
    page: [512]u8 = undefined,
    page_len: usize = 0,

    fn open(ctx: ?*anyopaque, _: std.mem.Allocator, _: std.Io, _: *const std.process.Environ.Map, url: []const u8) void {
        const self: *FakeBrowser = @ptrCast(@alignCast(ctx.?));
        const redirect = valueOf(url, "redirect_uri=") orelse return;
        const state = self.state_override orelse (valueOf(url, "state=") orelse return);
        // redirect_uri is percent-encoded: http%3A%2F%2F127.0.0.1%3A<port>%2Fcallback
        const p0 = (std.mem.lastIndexOf(u8, redirect, "%3A") orelse return) + 3;
        const p1 = std.mem.indexOfPos(u8, redirect, p0, "%2F") orelse return;
        var path_buf: [64]u8 = undefined;
        const path = path_buf[0..std.mem.replacementSize(u8, redirect[p1..], "%2F", "/")];
        _ = std.mem.replace(u8, redirect[p1..], "%2F", "/", path);
        const t = std.fmt.bufPrint(&self.target, "http://127.0.0.1:{s}{s}?code=C&state={s}", .{ redirect[p0..p1], path, state }) catch return;
        self.target_len = t.len;
        self.hit = self.io.concurrent(get, .{self}) catch null;
    }

    fn get(self: *FakeBrowser) void {
        var env: std.process.Environ.Map = .init(std.testing.allocator);
        defer env.deinit();
        var c = net.Client.init(std.testing.allocator, self.io, &env) catch return;
        defer c.deinit();
        const f = c.fetchAll(std.testing.allocator, .GET, self.target[0..self.target_len], &.{}, null, 4096) catch return;
        defer std.testing.allocator.free(f.body);
        const n = @min(f.body.len, self.page.len);
        @memcpy(self.page[0..n], f.body[0..n]);
        self.page_len = n;
    }

    fn valueOf(url: []const u8, key: []const u8) ?[]const u8 {
        const i = (std.mem.indexOf(u8, url, key) orelse return null) + key.len;
        const j = std.mem.indexOfScalarPos(u8, url, i, '&') orelse url.len;
        return url[i..j];
    }

    fn opener(self: *FakeBrowser) Opener {
        return .{ .ctx = self, .openFn = open };
    }
};

test "login in browser mode accepts the loopback callback and answers the tab" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    var mock: MockToken = .{ .lb = try net.Loopback.listen(io), .reply = ok_reply };
    defer mock.deinit(io);
    var fut = try io.concurrent(MockToken.serve, .{ &mock, io });
    defer fut.cancel(io);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var client = try net.Client.init(gpa, io, &env);
    defer client.deinit();
    var url_buf: [64]u8 = undefined;
    var out_buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var paste: FixedLine = .{ .line = "unused" };
    var browser: FakeBrowser = .{ .io = io };
    const tr = try loginWith(gpa, io, &env, &client, .{ .auth_endpoint = "https://example.invalid/auth", .token_endpoint = try mock.url(&url_buf), .client_id = "cid", .scope = "s" }, false, &out, paste.source(), .{ .opener = browser.opener() });
    defer tr.deinit();
    if (browser.hit) |*h| h.await(io);
    try std.testing.expectEqualStrings("ya29.mock", tr.value.access_token);
    try std.testing.expect(std.mem.indexOf(u8, browser.page[0..browser.page_len], "You can close this tab") != null);
    try std.testing.expect(mock.formValue("client_secret") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "paste it here") == null);
}

/// A port nothing listens on right now.
fn freePort(io: std.Io) !u16 {
    var lb = try net.Loopback.listen(io);
    defer lb.deinit(io);
    return lb.port();
}

test "a registered redirect uses its host, path, and first free port" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    var mock: MockToken = .{ .lb = try net.Loopback.listen(io), .reply = ok_reply };
    defer mock.deinit(io);
    var fut = try io.concurrent(MockToken.serve, .{ &mock, io });
    defer fut.cancel(io);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var client = try net.Client.init(gpa, io, &env);
    defer client.deinit();
    var busy = try net.Loopback.listenPort(io, try freePort(io));
    defer busy.deinit(io);
    // Picked while `busy` is held, so the two differ.
    const free = try freePort(io);
    const ports = [_]u16{ busy.port(), free };
    var url_buf: [64]u8 = undefined;
    const flow: Flow = .{ .auth_endpoint = "https://example.invalid/auth", .token_endpoint = try mock.url(&url_buf), .client_id = "cid", .scope = "s", .redirect = .{ .host = "localhost", .path = "/auth/callback", .ports = &ports } };
    var out_buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var paste: FixedLine = .{ .line = "unused" };
    var browser: FakeBrowser = .{ .io = io };
    const tr = try loginWith(gpa, io, &env, &client, flow, false, &out, paste.source(), .{ .opener = browser.opener() });
    defer tr.deinit();
    if (browser.hit) |*h| h.await(io);
    fut.await(io);
    var want_buf: [96]u8 = undefined;
    const want = try std.fmt.bufPrint(&want_buf, "http%3A%2F%2Flocalhost%3A{d}%2Fauth%2Fcallback", .{free});
    try std.testing.expectEqualStrings(want, mock.formValue("redirect_uri").?);
}

test "busy registered ports stop browser mode but not --no-browser" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var client = try net.Client.init(gpa, io, &env);
    defer client.deinit();
    var busy = try net.Loopback.listenPort(io, try freePort(io));
    defer busy.deinit(io);
    const ports = [_]u16{busy.port()};
    const flow: Flow = .{ .auth_endpoint = "https://example.invalid/auth", .token_endpoint = "http://127.0.0.1:1/token", .client_id = "cid", .scope = "s", .redirect = .{ .host = "localhost", .path = "/auth/callback", .ports = &ports } };
    var out_buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var paste: FixedLine = .{ .line = "http://localhost:1/auth/callback?code=C&state=bad" };
    var browser: FakeBrowser = .{ .io = io };
    defer if (browser.hit) |*h| h.await(io);
    const opts: LoginOptions = .{ .opener = browser.opener() };
    try std.testing.expectError(error.CallbackPortsBusy, loginWith(gpa, io, &env, &client, flow, false, &out, paste.source(), opts));
    // It gets as far as checking the pasted state.
    try std.testing.expectError(error.StateMismatch, loginWith(gpa, io, &env, &client, flow, true, &out, paste.source(), opts));
    try std.testing.expect(browser.hit == null);
}

test "login in browser mode rejects a callback with the wrong state" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var client = try net.Client.init(gpa, io, &env);
    defer client.deinit();
    var out_buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var paste: FixedLine = .{ .line = "unused" };
    var browser: FakeBrowser = .{ .io = io, .state_override = "evil" };
    try std.testing.expectError(error.StateMismatch, loginWith(gpa, io, &env, &client, .{ .auth_endpoint = "https://example.invalid/auth", .token_endpoint = "http://127.0.0.1:1/token", .client_id = "cid", .scope = "s" }, false, &out, paste.source(), .{ .opener = browser.opener() }));
    if (browser.hit) |*h| h.await(io);
    try std.testing.expect(std.mem.indexOf(u8, browser.page[0..browser.page_len], "sign-in failed") != null);
}

test "login in browser mode times out when no callback arrives" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var client = try net.Client.init(gpa, io, &env);
    defer client.deinit();
    var out_buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var paste: FixedLine = .{ .line = "unused" };
    const Silent = struct {
        fn open(_: ?*anyopaque, _: std.mem.Allocator, _: std.Io, _: *const std.process.Environ.Map, _: []const u8) void {}
    };
    try std.testing.expectError(error.LoginTimedOut, loginWith(gpa, io, &env, &client, .{ .auth_endpoint = "https://example.invalid/auth", .token_endpoint = "http://127.0.0.1:1/token", .client_id = "cid", .scope = "s" }, false, &out, paste.source(), .{ .opener = .{ .ctx = null, .openFn = Silent.open }, .callback_limit = .fromMilliseconds(50) }));
}

/// Test opener for a sign-in that is cancelled while the browser starts: it waits for the
/// cancel, re-arms it, and then runs the real `openBrowser`. That cannot open anything: no
/// launcher is on the `PATH` it passes.
pub const CancelledOpener = struct {
    /// Set when the opener waits for the cancel.
    waiting: std.Io.Event = .unset,

    fn open(ctx: ?*anyopaque, gpa: std.mem.Allocator, io: std.Io, _: *const std.process.Environ.Map, _: []const u8) void {
        const self: *CancelledOpener = @ptrCast(@alignCast(ctx.?));
        var env: std.process.Environ.Map = .init(gpa);
        defer env.deinit();
        env.put("PATH", "/nonexistent") catch return;
        self.waiting.set(io);
        io.sleep(.fromSeconds(120), .awake) catch io.recancel();
        openBrowser(gpa, io, &env, "http://127.0.0.1:1/");
    }

    pub fn opener(self: *CancelledOpener) Opener {
        return .{ .ctx = self, .openFn = open };
    }
};

test "a cancel while the browser starts ends the login" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var client = try net.Client.init(gpa, io, &env);
    defer client.deinit();
    var out_buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var paste: FixedLine = .{ .line = "unused" };
    var browser: CancelledOpener = .{};
    const flow: Flow = .{ .auth_endpoint = "https://example.invalid/auth", .token_endpoint = "http://127.0.0.1:1/token", .client_id = "cid", .scope = "s" };
    // The limit only ends the test soon when the cancel is lost.
    var fut = try io.concurrent(loginWith, .{ gpa, io, &env, &client, flow, false, &out, paste.source(), LoginOptions{ .opener = browser.opener(), .callback_limit = .fromSeconds(5) } });
    try browser.waiting.wait(io);
    try std.testing.expectError(error.Canceled, fut.cancel(io));
}

test "login gives up on a token endpoint that does not answer, and can be cancelled while it waits" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    for ([_]struct { opts: LoginOptions, want: anyerror }{
        .{ .opts = .{ .request_limit_ms = 100 }, .want = error.Timeout },
        // Long enough that only the cancel can end it before the watchdog does.
        .{ .opts = .{ .request_limit_ms = 120_000 }, .want = error.Canceled },
    }) |c| {
        var mock: MockToken = .{ .lb = try net.Loopback.listen(io), .reply = "" };
        defer mock.deinit(io);
        var fut = try io.concurrent(MockToken.serve, .{ &mock, io });
        defer fut.cancel(io);
        var client = try net.Client.init(gpa, io, &env);
        defer client.deinit();
        var url_buf: [64]u8 = undefined;
        const flow: Flow = .{ .auth_endpoint = "https://example.invalid/auth", .token_endpoint = try mock.url(&url_buf), .client_id = "cid", .scope = "s" };
        var out_buf: [4096]u8 = undefined;
        var out: std.Io.Writer = .fixed(&out_buf);
        var paste: PasteFromPrintedUrl = .{ .out = &out };
        var signing_in = try io.concurrent(loginWith, .{ gpa, io, &env, &client, flow, true, &out, paste.source(), c.opts });
        if (c.want == error.Canceled) {
            try mock.arrived.wait(io);
            // Let the client get from sending to reading.
            io.sleep(.fromMilliseconds(20), .awake) catch {};
            try std.testing.expectError(error.Canceled, signing_in.cancel(io));
        } else try std.testing.expectError(c.want, signing_in.await(io));
    }
}

test "a reply that arrives together with the timer is used" {
    const Late = struct {
        /// Finishes after the limit and, like a reply already read, despite the cancel.
        fn reply(gpa: std.mem.Allocator, io: std.Io) anyerror!net.Fetched {
            const old = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(old);
            try io.sleep(.fromMilliseconds(100), .awake);
            return .{ .status = 200, .body = try gpa.dupe(u8, "late") };
        }
    };
    const gpa = std.testing.allocator;
    const f = try replyWithin(gpa, std.testing.io, 1, Late.reply, .{ gpa, std.testing.io });
    defer secret.zeroAndFree(gpa, f.body);
    try std.testing.expectEqualStrings("late", f.body);
}

/// Test-only LineSource: reads `state=` from the URL login printed and returns the callback URL a user would paste.
const PasteFromPrintedUrl = struct {
    out: *std.Io.Writer,
    fn readLine(ctx: *anyopaque, buf: []u8) anyerror![]const u8 {
        const self: *PasteFromPrintedUrl = @ptrCast(@alignCast(ctx));
        const printed = self.out.buffered();
        const i = (std.mem.indexOf(u8, printed, "state=") orelse return error.NoState) + "state=".len;
        var j = i;
        while (j < printed.len and std.ascii.isHex(printed[j])) j += 1;
        return std.fmt.bufPrint(buf, "http://127.0.0.1:1/callback?code=C&state={s}", .{printed[i..j]});
    }
    fn source(self: *PasteFromPrintedUrl) LineSource {
        return .{ .ctx = self, .readLineFn = readLine };
    }
};

/// Test-only LineSource that returns one fixed line.
const FixedLine = struct {
    line: []const u8,
    fn readLine(ctx: *anyopaque, buf: []u8) anyerror![]const u8 {
        const self: *FixedLine = @ptrCast(@alignCast(ctx));
        @memcpy(buf[0..self.line.len], self.line);
        return buf[0..self.line.len];
    }
    fn source(self: *FixedLine) LineSource {
        return .{ .ctx = self, .readLineFn = readLine };
    }
};

/// Test opener: plays the provider redirect like `FakeBrowser`, then, like an
/// `xdg-open` that runs the browser in the foreground, launches a process that
/// writes 128 KiB and stays up, through `process.launchDetached`.
const LingeringBrowser = struct {
    fake: FakeBrowser,
    pid_path: []const u8,

    fn open(ctx: ?*anyopaque, gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, url: []const u8) void {
        const self: *LingeringBrowser = @ptrCast(@alignCast(ctx.?));
        FakeBrowser.open(&self.fake, gpa, io, env, url);
        const script = "echo $$ > \"$1.part\"; mv \"$1.part\" \"$1\"; head -c 65536 /dev/zero; head -c 65536 /dev/zero >&2; exec sleep 30";
        shared.process.launchDetached(gpa, io, &.{ "/bin/sh", "-c", script, "sh", self.pid_path }, env) catch {};
    }

    fn opener(self: *LingeringBrowser) Opener {
        return .{ .ctx = self, .openFn = open };
    }
};

test "login completes while the browser launcher is still running" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    var mock: MockToken = .{ .lb = try net.Loopback.listen(io), .reply = ok_reply };
    defer mock.deinit(io);
    var fut = try io.concurrent(MockToken.serve, .{ &mock, io });
    defer fut.cancel(io);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    var client = try net.Client.init(gpa, io, &env);
    defer client.deinit();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [128]u8 = undefined;
    var browser: LingeringBrowser = .{ .fake = .{ .io = io }, .pid_path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/pid", .{tmp.sub_path}) };
    var url_buf: [64]u8 = undefined;
    var out_buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var paste: FixedLine = .{ .line = "unused" };
    const start = std.Io.Timestamp.now(io, .awake);
    const tr = try loginWith(gpa, io, &env, &client, .{ .auth_endpoint = "https://example.invalid/auth", .token_endpoint = try mock.url(&url_buf), .client_id = "cid", .scope = "s" }, false, &out, paste.source(), .{ .opener = browser.opener() });
    defer tr.deinit();
    const took_ms = start.durationTo(std.Io.Timestamp.now(io, .awake)).toMilliseconds();
    if (browser.fake.hit) |*h| h.await(io);
    try std.testing.expectEqualStrings("ya29.mock", tr.value.access_token);
    try std.testing.expect(std.mem.indexOf(u8, browser.fake.page[0..browser.fake.page_len], "You can close this tab") != null);
    try std.testing.expect(took_ms < 5_000);
    // The launcher outlived login and was not killed.
    var pid_buf: [32]u8 = undefined;
    var tries: usize = 0;
    const pid = while (tries < 100) : (tries += 1) {
        const bytes = tmp.dir.readFile(io, "pid", &pid_buf) catch {
            try io.sleep(.fromMilliseconds(20), .awake);
            continue;
        };
        break try std.fmt.parseInt(std.posix.pid_t, std.mem.trimEnd(u8, bytes, "\n"), 10);
    } else return error.PidFileMissing;
    defer std.posix.kill(pid, .KILL) catch {};
    try io.sleep(.fromMilliseconds(300), .awake);
    try std.posix.kill(pid, @fromBackingInt(@intCast(0)));
}
