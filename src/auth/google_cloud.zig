//! Google Cloud access tokens for Vertex AI. Sources, in order:
//!   1. the cx OAuth refresh token in the store (`cx auth login google-cloud`),
//!      used only when cx has an OAuth client id and secret;
//!   2. the gcloud ADC file, `authorized_user` type only;
//!   3. `gcloud auth print-access-token`, assumed to live 55 minutes.
//!
//! `Tokens` caches one access token and refreshes it under a mutex, so callers
//! that need a refresh at the same time cause exactly one. A failed refresh
//! leaves nothing behind: the next call tries again. Every source is reached
//! through `Deps`, so tests never touch a real endpoint, file, or binary.
//! A 401 drops the cached token only when it is the one the server rejected (C1 R15).
const std = @import("std");
const oauth = @import("oauth.zig");
const store = @import("store.zig");
const shared = @import("../shared/shared.zig");
const secret = shared.secret;

pub const Source = enum { cx_oauth, adc_file, gcloud_cli };
pub const scope = "https://www.googleapis.com/auth/cloud-platform";
pub const auth_endpoint = "https://accounts.google.com/o/oauth2/v2/auth";
pub const token_endpoint = "https://oauth2.googleapis.com/token";
pub const store_key = "google-cloud";
pub const no_credentials_message = "no Google Cloud credentials: run `cx auth login google-cloud`, or `gcloud auth application-default login`";
const refresh_margin_ms: i64 = 300_000;
const gcloud_assumed_ttl_ms: i64 = 55 * 60 * 1000;
/// Longest lifetime believed from a token reply; also keeps the sum in range.
const max_ttl_s: i64 = 24 * 3600;
pub const max_token_bytes = 4096;
const adc_file_name = "application_default_credentials.json";
pub const max_adc_bytes = 64 * 1024;
const gcloud_timeout_ms = 20_000;
const gcloud_output_cap = 16 * 1024;
const token_reply_cap = 64 * 1024;

pub const Deps = struct {
    ctx: *anyopaque,
    /// The returned strings must stay valid until the next `refreshFn` call.
    refreshFn: *const fn (ctx: *anyopaque, client_id: []const u8, client_secret: []const u8, refresh_token: []const u8) anyerror!oauth.TokenResponse,
    readAdcFn: *const fn (ctx: *anyopaque, arena: std.mem.Allocator) anyerror!?[]const u8,
    gcloudFn: *const fn (ctx: *anyopaque, arena: std.mem.Allocator) anyerror![]const u8,
    storedFn: *const fn (ctx: *anyopaque, arena: std.mem.Allocator) anyerror!?store.OAuth,
};

/// A token that can go in an HTTP header: 1..4096 bytes, printable ASCII, no
/// whitespace. Rejects gcloud warnings, HTML, and header-splitting bytes.
pub fn plausibleToken(tok: []const u8) bool {
    if (tok.len == 0 or tok.len > max_token_bytes) return false;
    for (tok) |c| if (c <= 0x20 or c >= 0x7f) return false;
    return true;
}

pub const AdcUser = struct { client_id: []const u8, client_secret: []const u8, refresh_token: []const u8 };

/// Parses an ADC file. Returns null for any type but `authorized_user` and for
/// an `authorized_user` with a missing or empty field; `error.AdcCorrupt` for
/// bytes that are not one JSON object. Strings are copied into `arena`.
pub fn parseAdc(arena: std.mem.Allocator, text: []const u8) error{ AdcCorrupt, OutOfMemory }!?AdcUser {
    const Raw = struct {
        type: ?[]const u8 = null,
        client_id: ?[]const u8 = null,
        client_secret: ?[]const u8 = null,
        refresh_token: ?[]const u8 = null,
    };
    const raw = std.json.parseFromSliceLeaky(Raw, arena, text, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.AdcCorrupt,
    };
    if (!std.mem.eql(u8, raw.type orelse "", "authorized_user")) return null;
    const id = raw.client_id orelse return null;
    const sec = raw.client_secret orelse return null;
    const rt = raw.refresh_token orelse return null;
    if (id.len == 0 or sec.len == 0 or rt.len == 0) return null;
    return .{ .client_id = id, .client_secret = sec, .refresh_token = rt };
}

pub const Tokens = struct {
    deps: Deps,
    client_id: ?[]const u8,
    client_secret: ?[]const u8,
    mutex: std.Io.Mutex = .init,
    /// C1 R15: the Wyhash of the token a server rejected, 0 for none. Set by `invalidate`
    /// (which has no `io` to lock with); `bearer` takes it under the mutex and drops the cached
    /// token only if that is the rejected one.
    rejected: std.atomic.Value(u64) = .init(0),
    token_buf: [max_token_bytes]u8 = undefined,
    token_len: usize = 0,
    expires_ms: i64 = 0,
    lastSource: ?Source = null,

    pub fn init(deps: Deps, client_id: ?[]const u8, client_secret: ?[]const u8) Tokens {
        return .{ .deps = deps, .client_id = client_id, .client_secret = client_secret };
    }

    /// After a 401 for `token`: the next `bearer` refreshes if `token` is still the cached one.
    /// A token that a refresh has already replaced leaves the fresh one; an empty token does
    /// nothing. Lock-free.
    pub fn invalidate(self: *Tokens, token: []const u8) void {
        if (token.len == 0) return;
        self.rejected.store(tokenHash(token), .release);
    }

    /// Wipes the cached token. Not safe while another caller is in `bearer`.
    pub fn wipe(self: *Tokens) void {
        std.crypto.secureZero(u8, &self.token_buf);
        self.token_len = 0;
        self.expires_ms = 0;
    }

    /// The cached access token, copied into `arena`; empty when there is none, or while a
    /// refresh holds the lock (the token is being replaced; this never waits on the network).
    pub fn cached(self: *Tokens, io: std.Io, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        if (!self.mutex.tryLock()) return "";
        defer self.mutex.unlock(io);
        return arena.dupe(u8, self.token_buf[0..self.token_len]);
    }

    /// The current access token, refreshed when there is none or it expires
    /// within 300 s. Copied into `arena`, since the cache may change once the
    /// lock is released.
    pub fn bearer(self: *Tokens, io: std.Io, arena: std.mem.Allocator, now_ms: i64) ![]const u8 {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        const rejected = self.rejected.swap(0, .acq_rel);
        if (rejected != 0 and self.token_len > 0 and rejected == tokenHash(self.token_buf[0..self.token_len])) self.wipe();
        if (self.token_len == 0 or now_ms >= self.expires_ms - refresh_margin_ms) {
            self.refresh(arena, now_ms) catch |e| {
                if (e == error.Canceled or e == error.OutOfMemory) return e;
                // A token that has not expired yet still beats an error.
                if (self.token_len == 0 or now_ms >= self.expires_ms) return e;
            };
        }
        return arena.dupe(u8, self.token_buf[0..self.token_len]);
    }

    fn set(self: *Tokens, tok: []const u8, expires_ms: i64, src: Source) !void {
        if (!plausibleToken(tok)) return error.ImplausibleToken;
        self.wipe();
        @memcpy(self.token_buf[0..tok.len], tok);
        self.token_len = tok.len;
        self.expires_ms = expires_ms;
        self.lastSource = src;
    }

    fn setReply(self: *Tokens, tr: oauth.TokenResponse, now_ms: i64, src: Source) !void {
        const ttl = std.math.clamp(tr.expires_in orelse 3600, 0, max_ttl_s);
        return self.set(tr.access_token, now_ms + ttl * 1000, src);
    }

    fn refresh(self: *Tokens, arena: std.mem.Allocator, now_ms: i64) !void {
        // Refresh tokens, ADC text and gcloud output pass through here: every
        // block is wiped when the scratch arena is freed.
        var wiping: secret.Wiping = .init(arena);
        var scratch = std.heap.ArenaAllocator.init(wiping.allocator());
        defer scratch.deinit();
        const sa = scratch.allocator();
        // There are credentials, but they cannot be used.
        var reason: error{ NoGoogleCredentials, HttpsProxyUnsupported } = error.NoGoogleCredentials;

        if (self.client_id) |id| if (self.client_secret) |sec| {
            const stored = self.deps.storedFn(self.deps.ctx, sa) catch |e| blk: {
                try stop(e);
                break :blk null;
            };
            if (stored) |st| {
                if (self.deps.refreshFn(self.deps.ctx, id, sec, st.refresh_token)) |tr| {
                    if (self.setReply(tr, now_ms, .cx_oauth)) return else |_| {}
                } else |e| {
                    try stop(e);
                    if (e == error.HttpsProxyUnsupported) reason = error.HttpsProxyUnsupported;
                }
            }
        };
        const adc_text = self.deps.readAdcFn(self.deps.ctx, sa) catch |e| blk: {
            try stop(e);
            break :blk null;
        };
        if (adc_text) |text| {
            const adc = parseAdc(sa, text) catch |e| blk: {
                try stop(e);
                break :blk null;
            };
            if (adc) |u| {
                if (self.deps.refreshFn(self.deps.ctx, u.client_id, u.client_secret, u.refresh_token)) |tr| {
                    if (self.setReply(tr, now_ms, .adc_file)) return else |_| {}
                } else |e| {
                    try stop(e);
                    if (e == error.HttpsProxyUnsupported) reason = error.HttpsProxyUnsupported;
                }
            }
        }
        if (self.deps.gcloudFn(self.deps.ctx, sa)) |out| {
            if (self.set(firstLine(out), now_ms + gcloud_assumed_ttl_ms, .gcloud_cli)) return else |_| {}
        } else |e| try stop(e);
        return reason;
    }
};

/// C1 R15: what `Tokens.rejected` holds for `token`; never 0, which means none.
fn tokenHash(token: []const u8) u64 {
    const h = std.hash.Wyhash.hash(0, token);
    return if (h == 0) 1 else h;
}

/// A source failed: cancellation and OOM stop the chain (cancellation is
/// signalled once, so dropping it would let a cancelled turn run on);
/// anything else falls through to the next source as "nothing here".
fn stop(e: anyerror) error{ Canceled, OutOfMemory }!void {
    return switch (e) {
        error.Canceled => error.Canceled,
        error.OutOfMemory => error.OutOfMemory,
        else => {},
    };
}

/// The first line of `out`, trimmed: the token, ahead of any stderr text.
fn firstLine(out: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, out, '\n') orelse out.len;
    return std.mem.trim(u8, out[0..end], " \t\r");
}

/// The production `Deps`: the Google token endpoint, the ADC file, gcloud, and
/// the cx store. Must not move after `init`.
pub const RealDeps = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    net: *shared.net.Client,
    store: *store.Store,
    wiping: secret.Wiping,
    /// Holds the last token reply; wiped and reset by each `refreshFn` call.
    reply: std.heap.ArenaAllocator,

    pub fn init(self: *RealDeps, gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, net: *shared.net.Client, st: *store.Store) void {
        self.* = .{ .gpa = gpa, .io = io, .env = env, .net = net, .store = st, .wiping = .init(gpa), .reply = undefined };
        self.reply = .init(self.wiping.allocator());
    }

    pub fn deinit(self: *RealDeps) void {
        self.reply.deinit();
    }

    pub fn deps(self: *RealDeps) Deps {
        return .{ .ctx = self, .refreshFn = refresh, .readAdcFn = readAdc, .gcloudFn = gcloud, .storedFn = stored };
    }

    fn refresh(ctx: *anyopaque, client_id: []const u8, client_secret: []const u8, refresh_token: []const u8) anyerror!oauth.TokenResponse {
        const self: *RealDeps = @ptrCast(@alignCast(ctx));
        _ = self.reply.reset(.free_all);
        const a = self.reply.allocator();
        const form = try oauth.formEncode(a, &.{
            .{ "grant_type", "refresh_token" },
            .{ "client_id", client_id },
            .{ "client_secret", client_secret },
            .{ "refresh_token", refresh_token },
        });
        const fetched = try self.net.postForm(self.gpa, token_endpoint, form, token_reply_cap);
        defer secret.zeroAndFree(self.gpa, fetched.body);
        return oauth.parseTokenResponseRedacting(a, fetched.status, fetched.body, &.{ client_secret, refresh_token });
    }

    fn readAdc(ctx: *anyopaque, arena: std.mem.Allocator) anyerror!?[]const u8 {
        const self: *RealDeps = @ptrCast(@alignCast(ctx));
        const path = (try adcPath(arena, self.env)) orelse return null;
        return std.Io.Dir.cwd().readFileAlloc(self.io, path, arena, .limited(max_adc_bytes)) catch |e| switch (e) {
            error.FileNotFound => null,
            else => e,
        };
    }

    fn gcloud(ctx: *anyopaque, arena: std.mem.Allocator) anyerror![]const u8 {
        const self: *RealDeps = @ptrCast(@alignCast(ctx));
        const r = try shared.process.run(self.gpa, self.io, .{
            .argv = &.{ "gcloud", "auth", "print-access-token" },
            .env = self.env,
            .timeout_ms = gcloud_timeout_ms,
            .max_output_bytes = gcloud_output_cap,
        });
        defer secret.zeroAndFree(self.gpa, r.output);
        if (r.exit_code != 0 or r.timed_out or r.truncated) return error.GcloudFailed;
        const tok = firstLine(r.output);
        if (!plausibleToken(tok)) return error.GcloudFailed;
        return arena.dupe(u8, tok);
    }

    fn stored(ctx: *anyopaque, arena: std.mem.Allocator) anyerror!?store.OAuth {
        const self: *RealDeps = @ptrCast(@alignCast(ctx));
        const c = (try self.store.get(arena, store_key)) orelse return null;
        return switch (c) {
            .oauth => |o| o,
            .api_key => null,
        };
    }
};

/// `$CLOUDSDK_CONFIG/<file>`, else `$HOME/.config/gcloud/<file>`, else null.
pub fn adcPath(arena: std.mem.Allocator, env: *const std.process.Environ.Map) !?[]const u8 {
    if (env.get("CLOUDSDK_CONFIG")) |d| if (d.len > 0) return try std.fs.path.join(arena, &.{ d, adc_file_name });
    const home = env.get("HOME") orelse return null;
    if (home.len == 0) return null;
    return try std.fs.path.join(arena, &.{ home, ".config", "gcloud", adc_file_name });
}

const Fake = struct {
    refresh_calls: u32 = 0,
    stored: ?store.OAuth = null,
    adc: ?[]const u8 = null,
    gcloud_ok: bool = false,
    refuse: ?anyerror = null,
    fn refresh(ctx: *anyopaque, _: []const u8, _: []const u8, rt: []const u8) anyerror!oauth.TokenResponse {
        const self: *Fake = @ptrCast(@alignCast(ctx));
        self.refresh_calls += 1;
        if (self.refuse) |e| return e;
        return .{ .access_token = if (std.mem.eql(u8, rt, "adc-rt")) "tok-adc" else "tok-cx", .expires_in = 3600 };
    }
    fn readAdc(ctx: *anyopaque, _: std.mem.Allocator) anyerror!?[]const u8 {
        return @as(*Fake, @ptrCast(@alignCast(ctx))).adc;
    }
    fn gcloud(ctx: *anyopaque, _: std.mem.Allocator) anyerror![]const u8 {
        if (!@as(*Fake, @ptrCast(@alignCast(ctx))).gcloud_ok) return error.GcloudFailed;
        return "tok-gcloud";
    }
    fn getStored(ctx: *anyopaque, _: std.mem.Allocator) anyerror!?store.OAuth {
        return @as(*Fake, @ptrCast(@alignCast(ctx))).stored;
    }
    fn deps(self: *Fake) Deps {
        return .{ .ctx = self, .refreshFn = refresh, .readAdcFn = readAdc, .gcloudFn = gcloud, .storedFn = getStored };
    }
};

test "source order: cx oauth, then ADC authorized_user, then gcloud" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    var f: Fake = .{ .stored = .{ .refresh_token = "cx-rt" }, .adc = "{\"type\":\"authorized_user\",\"client_id\":\"c\",\"client_secret\":\"s\",\"refresh_token\":\"adc-rt\"}", .gcloud_ok = true };
    var t = Tokens.init(f.deps(), "cid", "csec");
    try std.testing.expectEqualStrings("tok-cx", try t.bearer(io, arena.allocator(), 0));
    try std.testing.expectEqual(Source.cx_oauth, t.lastSource.?);
    f.stored = null;
    t.invalidate("tok-cx");
    try std.testing.expectEqualStrings("tok-adc", try t.bearer(io, arena.allocator(), 0));
    try std.testing.expectEqual(Source.adc_file, t.lastSource.?);
    f.adc = null;
    t.invalidate("tok-adc");
    try std.testing.expectEqualStrings("tok-gcloud", try t.bearer(io, arena.allocator(), 0));
    try std.testing.expectEqual(Source.gcloud_cli, t.lastSource.?);
    f.gcloud_ok = false;
    t.invalidate("tok-gcloud");
    try std.testing.expectError(error.NoGoogleCredentials, t.bearer(io, arena.allocator(), 0));
}

test "a refresh that a proxy would get is named as the reason, unless gcloud has a token" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var f: Fake = .{ .stored = .{ .refresh_token = "cx-rt" }, .refuse = error.HttpsProxyUnsupported };
    var t = Tokens.init(f.deps(), "cid", "csec");
    try std.testing.expectError(error.HttpsProxyUnsupported, t.bearer(std.testing.io, arena.allocator(), 0));
    f.stored = null;
    f.adc = "{\"type\":\"authorized_user\",\"client_id\":\"c\",\"client_secret\":\"s\",\"refresh_token\":\"adc-rt\"}";
    try std.testing.expectError(error.HttpsProxyUnsupported, t.bearer(std.testing.io, arena.allocator(), 0));
    f.gcloud_ok = true;
    try std.testing.expectEqualStrings("tok-gcloud", try t.bearer(std.testing.io, arena.allocator(), 0));
}

test "refreshes only within 300 s of expiry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    var f: Fake = .{ .stored = .{ .refresh_token = "cx-rt" } };
    var t = Tokens.init(f.deps(), "cid", "csec");
    _ = try t.bearer(io, arena.allocator(), 0); // expires at 3_600_000
    _ = try t.bearer(io, arena.allocator(), 3_299_999);
    try std.testing.expectEqual(@as(u32, 1), f.refresh_calls);
    _ = try t.bearer(io, arena.allocator(), 3_300_000);
    try std.testing.expectEqual(@as(u32, 2), f.refresh_calls);
}

test "stored cx token is skipped without a client id" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var f: Fake = .{ .stored = .{ .refresh_token = "cx-rt" }, .gcloud_ok = true };
    var t = Tokens.init(f.deps(), null, null);
    try std.testing.expectEqualStrings("tok-gcloud", try t.bearer(std.testing.io, arena.allocator(), 0));
    try std.testing.expectEqual(@as(u32, 0), f.refresh_calls);
}

/// Slow, failable refresh for the concurrency and recovery tests.
const Slow = struct {
    io: std.Io,
    calls: std.atomic.Value(u32) = .init(0),
    fail: bool = false,
    reply: []const u8 = "tok-slow",
    fn refresh(ctx: *anyopaque, _: []const u8, _: []const u8, _: []const u8) anyerror!oauth.TokenResponse {
        const self: *Slow = @ptrCast(@alignCast(ctx));
        _ = self.calls.fetchAdd(1, .acq_rel);
        try self.io.sleep(.fromMilliseconds(30), .awake);
        if (self.fail) return error.OAuthRejected;
        return .{ .access_token = self.reply, .expires_in = 3600 };
    }
    fn readAdc(_: *anyopaque, _: std.mem.Allocator) anyerror!?[]const u8 {
        return null;
    }
    fn gcloud(_: *anyopaque, _: std.mem.Allocator) anyerror![]const u8 {
        return error.GcloudFailed;
    }
    fn stored(_: *anyopaque, _: std.mem.Allocator) anyerror!?store.OAuth {
        return .{ .refresh_token = "rt" };
    }
    fn deps(self: *Slow) Deps {
        return .{ .ctx = self, .refreshFn = refresh, .readAdcFn = readAdc, .gcloudFn = gcloud, .storedFn = stored };
    }
};

test "concurrent callers that need a refresh cause exactly one" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var s: Slow = .{ .io = io };
    var t = Tokens.init(s.deps(), "cid", "csec");
    const n = 8;
    const Caller = struct {
        arena: std.heap.ArenaAllocator,
        got: ?[]const u8 = null,
        fn go(c: *@This(), tokens: *Tokens, i: std.Io) void {
            c.got = tokens.bearer(i, c.arena.allocator(), 0) catch null;
        }
    };
    var callers: [n]Caller = undefined;
    for (&callers) |*c| c.* = .{ .arena = .init(gpa) };
    defer for (&callers) |*c| c.arena.deinit();
    var g: std.Io.Group = .init;
    for (&callers) |*c| try g.concurrent(io, Caller.go, .{ c, &t, io });
    try g.await(io);
    try std.testing.expectEqual(@as(u32, 1), s.calls.load(.acquire));
    for (callers) |c| try std.testing.expectEqualStrings("tok-slow", c.got.?);
}

test "a failed refresh is retried on the next call, and invalidate forces a refresh" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    var s: Slow = .{ .io = io, .fail = true };
    var t = Tokens.init(s.deps(), "cid", "csec");
    try std.testing.expectError(error.NoGoogleCredentials, t.bearer(io, arena.allocator(), 0));
    try std.testing.expectError(error.NoGoogleCredentials, t.bearer(io, arena.allocator(), 0));
    try std.testing.expectEqual(@as(u32, 2), s.calls.load(.acquire));
    s.fail = false;
    try std.testing.expectEqualStrings("tok-slow", try t.bearer(io, arena.allocator(), 0));
    try std.testing.expectEqual(@as(u32, 3), s.calls.load(.acquire));
    // Cached: no refresh.
    _ = try t.bearer(io, arena.allocator(), 1000);
    try std.testing.expectEqual(@as(u32, 3), s.calls.load(.acquire));
    // After a 401.
    s.reply = "tok-new";
    t.invalidate("tok-slow");
    try std.testing.expectEqualStrings("tok-new", try t.bearer(io, arena.allocator(), 1000));
    try std.testing.expectEqual(@as(u32, 4), s.calls.load(.acquire));
    // A failed early refresh keeps serving the unexpired token; an expired one is an error.
    s.fail = true;
    try std.testing.expectEqualStrings("tok-new", try t.bearer(io, arena.allocator(), 1000 + 3_400_000));
    try std.testing.expectError(error.NoGoogleCredentials, t.bearer(io, arena.allocator(), 1000 + 3_600_000));
    // An invalidated token is never served, even when the refresh fails.
    s.fail = false;
    _ = try t.bearer(io, arena.allocator(), 0);
    s.fail = true;
    t.invalidate("tok-new");
    try std.testing.expectError(error.NoGoogleCredentials, t.bearer(io, arena.allocator(), 0));
}

test "C1 R15: invalidate drops the cached token only when it is the rejected one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var s: Slow = .{ .io = io, .reply = "tok-a" };
    var t = Tokens.init(s.deps(), "cid", "csec");
    try std.testing.expectEqualStrings("tok-a", try t.bearer(io, a, 0));
    // A 401 for another token: the cached one stays, with no refresh.
    t.invalidate("tok-b");
    try std.testing.expectEqualStrings("tok-a", try t.bearer(io, a, 1000));
    try std.testing.expectEqual(@as(u32, 1), s.calls.load(.acquire));
    // A 401 without a token changes nothing.
    t.invalidate("");
    try std.testing.expectEqualStrings("tok-a", try t.bearer(io, a, 1000));
    try std.testing.expectEqual(@as(u32, 1), s.calls.load(.acquire));
    // A 401 for the cached token: refreshed.
    s.reply = "tok-c";
    t.invalidate("tok-a");
    try std.testing.expectEqualStrings("tok-c", try t.bearer(io, a, 1000));
    try std.testing.expectEqual(@as(u32, 2), s.calls.load(.acquire));
    // A late 401 for the token that the refresh has replaced leaves the fresh one in place.
    t.invalidate("tok-a");
    try std.testing.expectEqualStrings("tok-c", try t.bearer(io, a, 2000));
    try std.testing.expectEqual(@as(u32, 2), s.calls.load(.acquire));
}

test "C1 R15: a rejected token that is also due for a refresh costs one refresh" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var s: Slow = .{ .io = io, .reply = "tok-a" };
    var t = Tokens.init(s.deps(), "cid", "csec");
    try std.testing.expectEqualStrings("tok-a", try t.bearer(io, a, 0)); // expires at 3_600_000
    t.invalidate("tok-a");
    s.reply = "tok-c";
    // Inside the 300 s margin as well: one refresh for both reasons.
    try std.testing.expectEqualStrings("tok-c", try t.bearer(io, a, 3_300_000));
    try std.testing.expectEqual(@as(u32, 2), s.calls.load(.acquire));
    try std.testing.expectEqualStrings("tok-c", try t.bearer(io, a, 3_300_001));
    try std.testing.expectEqual(@as(u32, 2), s.calls.load(.acquire));
}

/// Records which sources ran; any one of them can fail with a chosen error.
const Failing = struct {
    stored_err: ?anyerror = null,
    refresh_err: ?anyerror = null,
    adc_err: ?anyerror = null,
    stored_calls: u32 = 0,
    refresh_calls: u32 = 0,
    adc_calls: u32 = 0,
    gcloud_calls: u32 = 0,
    fn self_(ctx: *anyopaque) *Failing {
        return @ptrCast(@alignCast(ctx));
    }
    fn refresh(ctx: *anyopaque, _: []const u8, _: []const u8, _: []const u8) anyerror!oauth.TokenResponse {
        const f = self_(ctx);
        f.refresh_calls += 1;
        if (f.refresh_err) |e| return e;
        return .{ .access_token = "tok", .expires_in = 3600 };
    }
    fn readAdc(ctx: *anyopaque, _: std.mem.Allocator) anyerror!?[]const u8 {
        const f = self_(ctx);
        f.adc_calls += 1;
        if (f.adc_err) |e| return e;
        return "{\"type\":\"authorized_user\",\"client_id\":\"c\",\"client_secret\":\"s\",\"refresh_token\":\"r\"}";
    }
    fn gcloud(ctx: *anyopaque, _: std.mem.Allocator) anyerror![]const u8 {
        self_(ctx).gcloud_calls += 1;
        return "tok-gcloud";
    }
    fn stored(ctx: *anyopaque, _: std.mem.Allocator) anyerror!?store.OAuth {
        const f = self_(ctx);
        f.stored_calls += 1;
        if (f.stored_err) |e| return e;
        return .{ .refresh_token = "rt" };
    }
    fn deps(f: *Failing) Deps {
        return .{ .ctx = f, .refreshFn = refresh, .readAdcFn = readAdc, .gcloudFn = gcloud, .storedFn = Failing.stored };
    }
};

test "a cancelled cx-oauth refresh stops the chain: no ADC, no gcloud" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var f: Failing = .{ .refresh_err = error.Canceled };
    var t = Tokens.init(f.deps(), "cid", "csec");
    try std.testing.expectError(error.Canceled, t.bearer(std.testing.io, arena.allocator(), 0));
    try std.testing.expectEqual(@as(u32, 1), f.refresh_calls);
    try std.testing.expectEqual(@as(u32, 0), f.adc_calls);
    try std.testing.expectEqual(@as(u32, 0), f.gcloud_calls);
    // Nothing was cached: once the cancel is over, the next call refreshes.
    f.refresh_err = null;
    try std.testing.expectEqualStrings("tok", try t.bearer(std.testing.io, arena.allocator(), 0));
    // Cancelled while a still-valid token is cached: Canceled, not the old token.
    f.refresh_err = error.Canceled;
    try std.testing.expectError(error.Canceled, t.bearer(std.testing.io, arena.allocator(), 3_400_000));
}

test "a cancelled store read stops the chain" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var f: Failing = .{ .stored_err = error.Canceled };
    var t = Tokens.init(f.deps(), "cid", "csec");
    try std.testing.expectError(error.Canceled, t.bearer(std.testing.io, arena.allocator(), 0));
    try std.testing.expectEqual(@as(u32, 1), f.stored_calls);
    try std.testing.expectEqual(@as(u32, 0), f.refresh_calls);
    try std.testing.expectEqual(@as(u32, 0), f.adc_calls);
    try std.testing.expectEqual(@as(u32, 0), f.gcloud_calls);
}

test "cancel and OOM from the ADC source and the ADC refresh stop the chain; other errors fall through" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]anyerror{ error.Canceled, error.OutOfMemory }) |want| {
        var f: Failing = .{ .adc_err = want };
        var t = Tokens.init(f.deps(), null, null);
        try std.testing.expectError(want, t.bearer(std.testing.io, arena.allocator(), 0));
        try std.testing.expectEqual(@as(u32, 0), f.gcloud_calls);
        var g: Failing = .{ .refresh_err = want };
        var t2 = Tokens.init(g.deps(), null, null);
        try std.testing.expectError(want, t2.bearer(std.testing.io, arena.allocator(), 0));
        try std.testing.expectEqual(@as(u32, 1), g.refresh_calls);
        try std.testing.expectEqual(@as(u32, 0), g.gcloud_calls);
    }
    // An ordinary failure in every earlier source still reaches gcloud.
    var f: Failing = .{ .stored_err = error.AuthFileCorrupt, .adc_err = error.AccessDenied };
    var t = Tokens.init(f.deps(), "cid", "csec");
    try std.testing.expectEqualStrings("tok-gcloud", try t.bearer(std.testing.io, arena.allocator(), 0));
    try std.testing.expectEqual(@as(u32, 1), f.gcloud_calls);
}

const GcloudOut = struct {
    out: []const u8,
    fn none(_: *anyopaque, _: std.mem.Allocator) anyerror!?store.OAuth {
        return null;
    }
    fn noAdc(_: *anyopaque, _: std.mem.Allocator) anyerror!?[]const u8 {
        return null;
    }
    fn refresh(_: *anyopaque, _: []const u8, _: []const u8, _: []const u8) anyerror!oauth.TokenResponse {
        return error.Unexpected;
    }
    fn gcloud(ctx: *anyopaque, _: std.mem.Allocator) anyerror![]const u8 {
        return @as(*GcloudOut, @ptrCast(@alignCast(ctx))).out;
    }
};

test "gcloud output is trimmed and must look like a token" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const io = std.testing.io;
    var g: GcloudOut = .{ .out = "  ya29.abc-_.~\r\nWARNING: something on stderr\n" };
    var t = Tokens.init(.{ .ctx = &g, .refreshFn = GcloudOut.refresh, .readAdcFn = GcloudOut.noAdc, .gcloudFn = GcloudOut.gcloud, .storedFn = GcloudOut.none }, null, null);
    try std.testing.expectEqualStrings("ya29.abc-_.~", try t.bearer(io, arena.allocator(), 0));
    for ([_][]const u8{ "", "\n", "two words\n", "tok\x1b[31m\n", "tok\x00x" }) |bad| {
        g.out = bad;
        t.invalidate("ya29.abc-_.~");
        try std.testing.expectError(error.NoGoogleCredentials, t.bearer(io, arena.allocator(), 0));
    }
}

test "ADC: only a complete authorized_user is used" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const u = (try parseAdc(a, "{\"type\":\"authorized_user\",\"client_id\":\"c\",\"client_secret\":\"s\",\"refresh_token\":\"r\",\"quota_project_id\":\"p\"}")).?;
    try std.testing.expectEqualStrings("c", u.client_id);
    try std.testing.expectEqualStrings("s", u.client_secret);
    try std.testing.expectEqualStrings("r", u.refresh_token);
    try std.testing.expect((try parseAdc(a, "{\"type\":\"service_account\",\"private_key\":\"k\"}")) == null);
    try std.testing.expect((try parseAdc(a, "{\"type\":\"authorized_user\",\"client_id\":\"c\",\"client_secret\":\"s\"}")) == null);
    try std.testing.expect((try parseAdc(a, "{\"type\":\"authorized_user\",\"client_id\":\"\",\"client_secret\":\"s\",\"refresh_token\":\"r\"}")) == null);
    try std.testing.expectError(error.AdcCorrupt, parseAdc(a, "{\"type\":"));
    try std.testing.expectError(error.AdcCorrupt, parseAdc(a, "[]"));
    try std.testing.expectError(error.AdcCorrupt, parseAdc(a, "{\"type\":1}"));
}

test "adcPath prefers CLOUDSDK_CONFIG, then HOME" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expect((try adcPath(arena.allocator(), &env)) == null);
    try env.put("HOME", "/h");
    try std.testing.expectEqualStrings("/h/.config/gcloud/application_default_credentials.json", (try adcPath(arena.allocator(), &env)).?);
    try env.put("CLOUDSDK_CONFIG", "/g");
    try std.testing.expectEqualStrings("/g/application_default_credentials.json", (try adcPath(arena.allocator(), &env)).?);
}

test "RealDeps reads the ADC file from CLOUDSDK_CONFIG and the stored oauth credential" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("CX_NO_KEYCHAIN", "1");
    try env.put("CLOUDSDK_CONFIG", root);
    var client = try shared.net.Client.init(gpa, io, &env);
    defer client.deinit();
    var st = store.Store.init(gpa, io, &env, root);
    var rd: RealDeps = undefined;
    rd.init(gpa, io, &env, &client, &st);
    defer rd.deinit();
    const d = rd.deps();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect((try d.readAdcFn(d.ctx, a)) == null);
    try std.testing.expect((try d.storedFn(d.ctx, a)) == null);
    try tmp.dir.writeFile(io, .{ .sub_path = adc_file_name, .data = "{\"type\":\"authorized_user\"}" });
    try std.testing.expectEqualStrings("{\"type\":\"authorized_user\"}", (try d.readAdcFn(d.ctx, a)).?);
    try st.put(store_key, .{ .api_key = "not-oauth" });
    try std.testing.expect((try d.storedFn(d.ctx, a)) == null);
    try st.put(store_key, .{ .oauth = .{ .refresh_token = "1//r" } });
    try std.testing.expectEqualStrings("1//r", (try d.storedFn(d.ctx, a)).?.refresh_token);
}

test "fuzz: gcloud_adc_parse" {
    const Probe = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [4096]u8 = undefined;
            const n = smith.slice(&buf);
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const got = parseAdc(arena.allocator(), buf[0..n]) catch |e| {
                try std.testing.expect(e == error.AdcCorrupt);
                return;
            };
            if (got) |u| {
                try std.testing.expect(u.client_id.len > 0 and u.client_secret.len > 0 and u.refresh_token.len > 0);
            }
        }
    };
    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{
        "{\"type\":\"authorized_user\",\"client_id\":\"c\",\"client_secret\":\"s\",\"refresh_token\":\"r\"}",
        "{\"type\":\"service_account\"}",
        "{\"type\":",
    }) ++ @import("fuzz_corpus").gcloud_adc_parse.*) });
}
