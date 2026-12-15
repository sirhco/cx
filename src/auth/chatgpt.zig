// Ported from vercel-labs/fx src/core/auth/chatgpt_oauth.zig (Apache-2.0).
//! ChatGPT sign-in: OAuth endpoints of the Codex CLI's public client, and a cache of the
//! access token that refreshes it.
//!
//! OpenAI replaces the refresh token on every refresh and revokes the whole sign-in when
//! an old one is used again. So a refresh holds the credential store's lock, first looks
//! for a token another cx process has already stored, and is never cancelled between
//! sending the old token and saving the new one (it has its own time limit instead).
//! When saving fails, the new token is kept in memory and saved at the next chance.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const oauth = @import("oauth.zig");
const store = @import("store.zig");
const jwt = @import("jwt.zig");
const net = shared.net;
const secret = shared.secret;

pub const store_key = "chatgpt";
pub const auth_endpoint = "https://auth.openai.com/oauth/authorize";
pub const token_endpoint = "https://auth.openai.com/oauth/token";
/// The Codex CLI's public client, as fx uses. OpenAI registers no others for this API.
pub const default_client_id = "app_EMoamEEZ73f0CkXaXp7hrann";
pub const originator = "cx";
pub const scope = "openid profile email offline_access api.connectors.read api.connectors.invoke";
pub const extra_auth = [_][2][]const u8{
    .{ "id_token_add_organizations", "true" },
    .{ "codex_cli_simplified_flow", "true" },
    .{ "originator", originator },
};
/// The only redirects registered for the client.
pub const redirect: oauth.Redirect = .{ .host = "localhost", .path = "/auth/callback", .ports = &.{ 1455, 1457 } };

pub const max_token_bytes = 16 * 1024;
const refresh_margin_ms: i64 = 300_000;
/// Longest lifetime believed from a token reply; also keeps the sum in range.
const max_ttl_s: i64 = 30 * 24 * 3600;
const refresh_limit_ms = 30_000;
const token_reply_cap = 64 * 1024;
/// Scratch memory claimed before the refresh token is sent: enough to parse a token reply
/// and its claims several times over.
const reply_reserve = 256 * 1024;

/// What a request needs. Both strings are safe in an HTTP header.
pub const Access = struct { token: []const u8, account_id: []const u8 };

pub fn plausibleToken(tok: []const u8) bool {
    if (tok.len == 0 or tok.len > max_token_bytes) return false;
    for (tok) |c| if (c <= 0x20 or c >= 0x7f) return false;
    return true;
}

/// The credential to store for a token reply. `previous` is the refresh token to keep when
/// the reply has none or an empty one. Strings borrow from the arguments. Claims are parsed
/// in `arena`: pass one over a `secret.Wiping` allocator.
pub fn credential(arena: std.mem.Allocator, tr: oauth.TokenResponse, previous: ?[]const u8, now_ms: i64) !store.OAuth {
    if (!plausibleToken(tr.access_token)) return error.ImplausibleToken;
    const claims = jwt.parse(arena, tr.access_token) catch |e| switch (e) {
        error.OutOfMemory => return e,
        error.InvalidJwt => return error.ChatgptAccountMissing,
    };
    if (claims.account_id == null) return error.ChatgptAccountMissing;
    const expires_ms = if (tr.expires_in) |s| now_ms + std.math.clamp(s, 0, max_ttl_s) * 1000 else claims.expires_ms orelse now_ms + 3_600_000;
    const replaced = if (tr.refresh_token) |t| t.len > 0 else false;
    return .{
        .refresh_token = if (replaced) tr.refresh_token.? else previous orelse return error.NoRefreshToken,
        .access_token = tr.access_token,
        .expires_ms = expires_ms,
    };
}

pub const Deps = struct {
    ctx: *anyopaque,
    lockFn: *const fn (ctx: *anyopaque) anyerror!void,
    unlockFn: *const fn (ctx: *anyopaque) void,
    loadFn: *const fn (ctx: *anyopaque, arena: std.mem.Allocator) anyerror!?store.OAuth,
    /// Called only between `lockFn` and `unlockFn`.
    saveFn: *const fn (ctx: *anyopaque, cred: store.OAuth) anyerror!void,
    /// Exchanges a refresh token; the reply's strings live in `arena`.
    refreshFn: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, refresh_token: []const u8) anyerror!oauth.TokenResponse,
};

pub const Tokens = struct {
    deps: Deps,
    /// One refresh at a time; the waiters then find the new token.
    mutex: std.Io.Mutex = .init,
    /// Guards the cached token and `stale`, so that `invalidate` compares with a whole token
    /// without waiting for a refresh. Never held during I/O, and taken after `mutex` where
    /// both are. Only a holder of `mutex` changes the token, so it may read it without this.
    cache: std.Io.Mutex = .init,
    /// Set by `invalidate`: the cached token was rejected. Cleared when another replaces it.
    stale: std.atomic.Value(bool) = .init(false),
    token_buf: [max_token_bytes]u8 = undefined,
    token_len: usize = 0,
    account_buf: [jwt.max_account_bytes]u8 = undefined,
    account_len: usize = 0,
    expires_ms: i64 = 0,
    /// A refresh token the store could not save; it belongs to the cached access token.
    unsaved_buf: [max_token_bytes]u8 = undefined,
    unsaved_len: usize = 0,
    /// Digest of the refresh token the store still holds, which is used up. When the store
    /// holds another, someone signed in or out since, and the unsaved one is dropped.
    spent: [32]u8 = undefined,

    pub fn init(deps: Deps) Tokens {
        return .{ .deps = deps };
    }

    /// Reports that the server rejected `token`, e.g. with a 401: it is not used again. When
    /// another has replaced it in the meantime, that one is kept. Does not wait for a refresh.
    pub fn invalidate(self: *Tokens, io: std.Io, token: []const u8) void {
        self.cache.lockUncancelable(io);
        defer self.cache.unlock(io);
        if (std.mem.eql(u8, token, self.token_buf[0..self.token_len])) self.stale.store(true, .release);
    }

    /// Wipes everything held. Not safe while another caller is in `access` or `invalidate`.
    pub fn wipe(self: *Tokens) void {
        self.wipeAccess();
        self.dropUnsaved();
    }

    /// The cached access token, copied into `arena`; empty when there is none. Never refreshes.
    pub fn cached(self: *Tokens, io: std.Io, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
        self.cache.lockUncancelable(io);
        defer self.cache.unlock(io);
        return arena.dupe(u8, self.token_buf[0..self.token_len]);
    }

    fn wipeAccess(self: *Tokens) void {
        std.crypto.secureZero(u8, &self.token_buf);
        self.token_len = 0;
        std.crypto.secureZero(u8, &self.account_buf);
        self.account_len = 0;
        self.expires_ms = 0;
    }

    fn dropUnsaved(self: *Tokens) void {
        std.crypto.secureZero(u8, &self.unsaved_buf);
        self.unsaved_len = 0;
    }

    /// The access token and account, copied into `arena`, refreshed when the token expires
    /// within 300 s or was invalidated. The caller wipes the copy, for example with an arena
    /// over a `secret.Wiping` allocator. Errors: `ChatgptNotSignedIn`, `ChatgptSignInExpired`,
    /// `ChatgptAccountChanged`, and store and network errors.
    pub fn access(self: *Tokens, io: std.Io, arena: std.mem.Allocator, now_ms: i64) !Access {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        if (self.token_len == 0 or self.stale.load(.acquire) or now_ms >= self.expires_ms - refresh_margin_ms) {
            try self.renew(io, arena, now_ms);
        } else if (self.unsaved_len > 0) {
            // The token still works: try again to save what belongs to it, and go on.
            self.renew(io, arena, now_ms) catch |e| if (e == error.Canceled or e == error.OutOfMemory or self.stale.load(.acquire)) return e;
        }
        const token = try arena.dupe(u8, self.token_buf[0..self.token_len]);
        errdefer secret.zeroAndFree(arena, token);
        return .{ .token = token, .account_id = try arena.dupe(u8, self.account_buf[0..self.account_len]) };
    }

    /// Whether the server rejected `token`. Checked again after every wait: a request that
    /// still used the cached token may report its 401 while a refresh is under way.
    fn isRejected(self: *const Tokens, token: []const u8) bool {
        return self.stale.load(.acquire) and std.mem.eql(u8, token, self.token_buf[0..self.token_len]);
    }

    fn renew(self: *Tokens, io: std.Io, arena: std.mem.Allocator, now_ms: i64) !void {
        var wiping: secret.Wiping = .init(arena);
        var scratch = std.heap.ArenaAllocator.init(wiping.allocator());
        defer scratch.deinit();
        const sa = scratch.allocator();

        try self.deps.lockFn(self.deps.ctx);
        defer self.deps.unlockFn(self.deps.ctx);
        var stored = (try self.deps.loadFn(self.deps.ctx, sa)) orelse {
            self.dropUnsaved();
            return error.ChatgptNotSignedIn;
        };
        var in_store = digest(stored.refresh_token);
        if (self.unsaved_len > 0) {
            if (std.mem.eql(u8, &in_store, &self.spent)) {
                stored = .{
                    .refresh_token = try sa.dupe(u8, self.unsaved_buf[0..self.unsaved_len]),
                    .access_token = try sa.dupe(u8, self.token_buf[0..self.token_len]),
                    .expires_ms = self.expires_ms,
                };
                if (self.deps.saveFn(self.deps.ctx, stored)) {
                    in_store = digest(stored.refresh_token);
                    self.dropUnsaved();
                } else |e| if (e == error.Canceled) return e;
            } else self.dropUnsaved();
        }
        // The rejected token itself must not come back from the store, hence `isRejected`.
        const unexpired = stored.access_token.len > 0 and now_ms < stored.expires_ms;
        if (unexpired and now_ms < stored.expires_ms - refresh_margin_ms and !self.isRejected(stored.access_token))
            return self.adopt(io, sa, stored);

        // Whatever can fail for want of memory does so before the old token is used up.
        const account_before = if (jwt.parse(sa, stored.access_token)) |c| c.account_id else |e| switch (e) {
            error.OutOfMemory => return e,
            error.InvalidJwt => null,
        };
        sa.free(try sa.alloc(u8, reply_reserve));

        // A caller already cancelled stops here, not after a refresh nobody waits for.
        try io.checkCancel();
        const old = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(old);
        const tr = self.deps.refreshFn(self.deps.ctx, sa, stored.refresh_token) catch |e| {
            // A token that has not expired yet still beats a network error.
            if (unexpired and !self.isRejected(stored.access_token) and e != error.ChatgptSignInExpired and e != error.OutOfMemory) return self.adopt(io, sa, stored);
            return e;
        };
        const fresh = try credential(sa, tr, stored.refresh_token, now_ms);
        if (account_before) |before| {
            const after = (try jwt.parse(sa, fresh.access_token)).account_id.?;
            if (!std.mem.eql(u8, before, after)) return error.ChatgptAccountChanged;
        }
        try self.adopt(io, sa, fresh);
        self.dropUnsaved();
        self.deps.saveFn(self.deps.ctx, fresh) catch {
            // The old token is used up: losing this one would end the sign-in.
            if (fresh.refresh_token.len > self.unsaved_buf.len) return error.ImplausibleToken;
            @memcpy(self.unsaved_buf[0..fresh.refresh_token.len], fresh.refresh_token);
            self.unsaved_len = fresh.refresh_token.len;
            self.spent = in_store;
        };
    }

    fn digest(refresh_token: []const u8) [32]u8 {
        var out: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(refresh_token, &out, .{});
        return out;
    }

    fn adopt(self: *Tokens, io: std.Io, sa: std.mem.Allocator, cred: store.OAuth) !void {
        if (!plausibleToken(cred.access_token)) return error.ImplausibleToken;
        const claims = jwt.parse(sa, cred.access_token) catch |e| switch (e) {
            error.OutOfMemory => return e,
            error.InvalidJwt => return error.ChatgptAccountMissing,
        };
        const id = claims.account_id orelse return error.ChatgptAccountMissing;
        self.cache.lockUncancelable(io);
        defer self.cache.unlock(io);
        // No caller has the new token yet, so a 401 reported so far was not about it.
        const replaced = !std.mem.eql(u8, cred.access_token, self.token_buf[0..self.token_len]);
        self.wipeAccess();
        @memcpy(self.token_buf[0..cred.access_token.len], cred.access_token);
        self.token_len = cred.access_token.len;
        @memcpy(self.account_buf[0..id.len], id);
        self.account_len = id.len;
        self.expires_ms = cred.expires_ms;
        if (replaced) self.stale.store(false, .release);
    }
};

/// The production `Deps`: the cx store and OpenAI's token endpoint. Must not move after `deps`.
pub const RealDeps = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    net: *net.Client,
    store: *store.Store,
    client_id: []const u8,
    endpoint: []const u8 = token_endpoint,
    limit_ms: i64 = refresh_limit_ms,
    held: ?store.Store.Lock = null,

    pub fn deps(self: *RealDeps) Deps {
        return .{ .ctx = self, .lockFn = lock, .unlockFn = unlock, .loadFn = load, .saveFn = save, .refreshFn = refresh };
    }

    fn lock(ctx: *anyopaque) anyerror!void {
        const self: *RealDeps = @ptrCast(@alignCast(ctx));
        self.held = try self.store.lock();
    }

    fn unlock(ctx: *anyopaque) void {
        const self: *RealDeps = @ptrCast(@alignCast(ctx));
        if (self.held) |l| l.release();
        self.held = null;
    }

    fn load(ctx: *anyopaque, arena: std.mem.Allocator) anyerror!?store.OAuth {
        const self: *RealDeps = @ptrCast(@alignCast(ctx));
        const c = (try self.store.get(arena, store_key)) orelse return null;
        return switch (c) {
            .oauth => |o| o,
            .api_key => null,
        };
    }

    fn save(ctx: *anyopaque, cred: store.OAuth) anyerror!void {
        const self: *RealDeps = @ptrCast(@alignCast(ctx));
        return self.store.putLocked(store_key, .{ .oauth = cred });
    }

    const Race = union(enum) { reply: anyerror!net.Fetched, timer: std.Io.Cancelable!void };

    fn post(self: *RealDeps, json: []const u8) anyerror!net.Fetched {
        return self.net.postJson(self.gpa, self.endpoint, json, token_reply_cap);
    }

    fn sleepFor(io: std.Io, ms: i64) std.Io.Cancelable!void {
        return io.sleep(.fromMilliseconds(ms), .awake);
    }

    fn refresh(ctx: *anyopaque, arena: std.mem.Allocator, refresh_token: []const u8) anyerror!oauth.TokenResponse {
        const self: *RealDeps = @ptrCast(@alignCast(ctx));
        const json = try std.json.Stringify.valueAlloc(arena, .{ .client_id = self.client_id, .grant_type = "refresh_token", .refresh_token = refresh_token }, .{});
        // The caller cannot be cancelled here, so the request is bounded by a timer.
        var buf: [2]Race = undefined;
        var race = std.Io.Select(Race).init(self.io, &buf);
        defer while (race.cancel()) |left| switch (left) {
            .reply => |r| if (r) |f| secret.zeroAndFree(self.gpa, f.body) else |_| {},
            .timer => {},
        };
        // The timer first: once the request is sent, nothing here may fail.
        try race.concurrent(.timer, sleepFor, .{ self.io, self.limit_ms });
        try race.concurrent(.reply, post, .{ self, json });
        const fetched = switch (try race.await()) {
            .reply => |r| try r,
            // A reply that arrived together with the timer holds the new token: use it.
            .timer => late: {
                while (race.cancel()) |left| switch (left) {
                    .reply => |r| if (r) |f| break :late f else |_| {},
                    .timer => {},
                };
                return error.ChatgptRefreshTimedOut;
            },
        };
        defer secret.zeroAndFree(self.gpa, fetched.body);
        // A redirect's body is not the token endpoint's answer.
        if (fetched.status >= 400 and endsSignIn(fetched.body)) return error.ChatgptSignInExpired;
        return oauth.parseTokenResponseRedacting(arena, fetched.status, fetched.body, &.{refresh_token});
    }
};

/// Whether a refused refresh means the user has to sign in again.
fn endsSignIn(body: []const u8) bool {
    for ([_][]const u8{ "\"refresh_token_expired\"", "\"refresh_token_reused\"", "\"refresh_token_invalidated\"", "\"invalid_grant\"" }) |code|
        if (std.mem.indexOf(u8, body, code) != null) return true;
    return false;
}

// ---------------------------------------------------------------- tests

fn tokenFor(buf: []u8, account: []const u8, tag: []const u8) []const u8 {
    var claims: [256]u8 = undefined;
    return jwt.testToken(buf, std.fmt.bufPrint(&claims, "{{\"jti\":\"{s}\",\"https://api.openai.com/auth\":{{\"chatgpt_account_id\":\"{s}\"}}}}", .{ tag, account }) catch unreachable);
}

const Fake = struct {
    stored: ?store.OAuth,
    reply: anyerror!oauth.TokenResponse = error.ConnectionRefused,
    refreshes: std.atomic.Value(u32) = .init(0),
    saves: u32 = 0,
    locked: bool = false,
    save_error: ?anyerror = null,
    /// How long a refresh takes, so that a test can cancel during it.
    refresh_ms: i64 = 0,
    /// Reports a 401 while the refresh is under way, as another request would.
    rejects: ?*Tokens = null,
    sent: [4][8]u8 = undefined,
    saved_refresh: [8]u8 = undefined,

    fn deps(self: *Fake) Deps {
        return .{ .ctx = self, .lockFn = lock, .unlockFn = unlock, .loadFn = load, .saveFn = save, .refreshFn = refresh };
    }
    fn of(ctx: *anyopaque) *Fake {
        return @ptrCast(@alignCast(ctx));
    }
    fn lock(ctx: *anyopaque) anyerror!void {
        of(ctx).locked = true;
    }
    fn unlock(ctx: *anyopaque) void {
        of(ctx).locked = false;
    }
    fn load(ctx: *anyopaque, _: std.mem.Allocator) anyerror!?store.OAuth {
        return of(ctx).stored;
    }
    /// Keeps only what outlives the caller's scratch: the tests' own buffers.
    fn save(ctx: *anyopaque, cred: store.OAuth) anyerror!void {
        const self = of(ctx);
        try std.testing.expect(self.locked);
        if (self.save_error) |e| return e;
        self.saves += 1;
        self.saved_refresh = @splat(0);
        @memcpy(self.saved_refresh[0..cred.refresh_token.len], cred.refresh_token);
        self.stored = cred;
    }
    fn refresh(ctx: *anyopaque, _: std.mem.Allocator, refresh_token: []const u8) anyerror!oauth.TokenResponse {
        const self = of(ctx);
        try std.testing.expect(self.locked);
        const n = self.refreshes.load(.monotonic);
        if (n < self.sent.len) {
            self.sent[n] = @splat(0);
            @memcpy(self.sent[n][0..refresh_token.len], refresh_token);
        }
        self.refreshes.store(n + 1, .release);
        if (self.rejects) |t| t.invalidate(std.testing.io, self.stored.?.access_token);
        if (self.refresh_ms > 0) try std.testing.io.sleep(.fromMilliseconds(self.refresh_ms), .awake);
        return self.reply;
    }
};

test "a fresh stored token is used without a refresh; an expiring one is replaced and saved" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b1: [512]u8 = undefined;
    var b2: [512]u8 = undefined;
    const t1 = tokenFor(&b1, "acct", "1");
    const t2 = tokenFor(&b2, "acct", "2");
    var fake: Fake = .{ .stored = .{ .refresh_token = "r1", .access_token = t1, .expires_ms = 1_000_000 }, .reply = .{ .access_token = t2, .expires_in = 3600, .refresh_token = "r2" } };
    var tokens: Tokens = .init(fake.deps());
    const got = try tokens.access(io, a, 0);
    try std.testing.expectEqualStrings(t1, got.token);
    try std.testing.expectEqualStrings("acct", got.account_id);
    try std.testing.expectEqual(@as(u32, 0), fake.refreshes.load(.monotonic));

    try std.testing.expectEqualStrings(t2, (try tokens.access(io, a, 800_000)).token);
    try std.testing.expectEqual(@as(u32, 1), fake.refreshes.load(.monotonic));
    try std.testing.expectEqualStrings("r2", fake.stored.?.refresh_token);
    try std.testing.expectEqual(@as(i64, 800_000 + 3_600_000), fake.stored.?.expires_ms);
    try std.testing.expect(!fake.locked);
}

test "after a 401 the rejected token is never reused, but one stored by another process is" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b1: [512]u8 = undefined;
    var b2: [512]u8 = undefined;
    const t1 = tokenFor(&b1, "acct", "1");
    const t2 = tokenFor(&b2, "acct", "2");
    var fake: Fake = .{ .stored = .{ .refresh_token = "r1", .access_token = t1, .expires_ms = 9_000_000 } };
    var tokens: Tokens = .init(fake.deps());
    _ = try tokens.access(io, a, 0);
    tokens.invalidate(io, t1);
    // The refresh fails and the stored token is the rejected one: an error, not a reuse,
    // and the next call tries again.
    try std.testing.expectError(error.ConnectionRefused, tokens.access(io, a, 0));
    try std.testing.expectError(error.ConnectionRefused, tokens.access(io, a, 0));
    try std.testing.expectEqual(@as(u32, 2), fake.refreshes.load(.monotonic));
    fake.stored = .{ .refresh_token = "r2", .access_token = t2, .expires_ms = 9_000_000 };
    try std.testing.expectEqualStrings(t2, (try tokens.access(io, a, 0)).token);
    try std.testing.expectEqual(@as(u32, 2), fake.refreshes.load(.monotonic));
}

test "a 401 reported while a refresh fails also rules out the token that has not expired" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b1: [512]u8 = undefined;
    const t1 = tokenFor(&b1, "acct", "1");
    var fake: Fake = .{ .stored = .{ .refresh_token = "r1", .access_token = t1, .expires_ms = 1_000_000 } };
    var tokens: Tokens = .init(fake.deps());
    defer tokens.wipe();
    _ = try tokens.access(io, a, 0);
    fake.rejects = &tokens;
    try std.testing.expectError(error.ConnectionRefused, tokens.access(io, a, 900_000));
    // Still ruled out at the next call, even with time left on it.
    fake.rejects = null;
    try std.testing.expectError(error.ConnectionRefused, tokens.access(io, a, 0));
}

test "a late 401 for a replaced token leaves the new one in use" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b1: [512]u8 = undefined;
    var b2: [512]u8 = undefined;
    const t1 = tokenFor(&b1, "acct", "1");
    const t2 = tokenFor(&b2, "acct", "2");
    var fake: Fake = .{ .stored = .{ .refresh_token = "r1", .access_token = t1, .expires_ms = 1_000_000 }, .reply = .{ .access_token = t2, .expires_in = 3600, .refresh_token = "r2" } };
    var tokens: Tokens = .init(fake.deps());
    defer tokens.wipe();
    try std.testing.expectEqualStrings(t1, (try tokens.access(io, a, 0)).token);
    try std.testing.expectEqualStrings(t2, (try tokens.access(io, a, 800_000)).token);
    // Any further refresh fails, so a needless one would be an error here.
    fake.reply = error.ConnectionRefused;
    tokens.invalidate(io, t1);
    try std.testing.expectEqualStrings(t2, (try tokens.access(io, a, 800_000)).token);
    try std.testing.expectEqual(@as(u32, 1), fake.refreshes.load(.monotonic));
    // Its own 401 still rules it out, and a late one for the old token does not undo that.
    tokens.invalidate(io, t2);
    tokens.invalidate(io, t1);
    try std.testing.expectError(error.ConnectionRefused, tokens.access(io, a, 800_000));
}

test "a reply without a usable refresh token keeps the one that was sent" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var b1: [512]u8 = undefined;
    const t1 = tokenFor(&b1, "acct", "1");
    for ([_]?[]const u8{ null, "" }) |rt| {
        const c = try credential(arena.allocator(), .{ .access_token = t1, .refresh_token = rt }, "r1", 0);
        try std.testing.expectEqualStrings("r1", c.refresh_token);
        try std.testing.expectError(error.NoRefreshToken, credential(arena.allocator(), .{ .access_token = t1, .refresh_token = rt }, null, 0));
    }
}

test "running out of memory never loses a new refresh token or skips the account check" {
    const io = std.testing.io;
    var b1: [512]u8 = undefined;
    var b2: [512]u8 = undefined;
    const t1 = tokenFor(&b1, "acct", "1");
    for ([_][]const u8{ "acct", "other" }) |account| {
        const same = std.mem.eql(u8, account, "acct");
        var finished = false;
        for (0..64) |n| {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var failing = std.testing.FailingAllocator.init(arena.allocator(), .{ .fail_index = n });
            var fake: Fake = .{
                .stored = .{ .refresh_token = "r1", .access_token = t1, .expires_ms = 0 },
                .reply = .{ .access_token = tokenFor(&b2, account, "2"), .expires_in = 3600, .refresh_token = "r2" },
            };
            var tokens: Tokens = .init(fake.deps());
            defer tokens.wipe();
            const got = tokens.access(io, failing.allocator(), 0);
            // Once the old token was sent, the new one is saved unless it is another account's.
            try std.testing.expectEqual(if (same) fake.refreshes.load(.monotonic) else 0, fake.saves);
            try std.testing.expect(!fake.locked);
            if (got) |_| try std.testing.expect(same) else |e| if (e == error.OutOfMemory) continue else {
                try std.testing.expect(!same);
                try std.testing.expectEqual(error.ChatgptAccountChanged, e);
            }
            finished = true;
            break;
        }
        try std.testing.expect(finished);
    }
}

test "wipe leaves no token and no account id behind" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var b1: [512]u8 = undefined;
    var fake: Fake = .{ .stored = .{ .refresh_token = "r1" }, .save_error = error.NoSpaceLeft, .reply = .{ .access_token = tokenFor(&b1, "acct", "1"), .expires_in = 3600, .refresh_token = "r2" } };
    var tokens: Tokens = .init(fake.deps());
    _ = try tokens.access(std.testing.io, arena.allocator(), 0);
    try std.testing.expect(tokens.unsaved_len > 0);
    tokens.wipe();
    for ([_][]const u8{ &tokens.token_buf, &tokens.account_buf, &tokens.unsaved_buf }) |b| try std.testing.expect(std.mem.allEqual(u8, b, 0));
}

test "refresh failures: an unexpired token survives a network error; other ends are reported" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b1: [512]u8 = undefined;
    var b2: [512]u8 = undefined;
    const t1 = tokenFor(&b1, "acct", "1");
    const cred: store.OAuth = .{ .refresh_token = "r1", .access_token = t1, .expires_ms = 1_000_000 };
    const cases = [_]struct { reply: anyerror!oauth.TokenResponse, now: i64, want: ?anyerror }{
        .{ .reply = error.ConnectionRefused, .now = 900_000, .want = null },
        .{ .reply = error.ConnectionRefused, .now = 1_000_000, .want = error.ConnectionRefused },
        .{ .reply = error.ChatgptSignInExpired, .now = 900_000, .want = error.ChatgptSignInExpired },
        .{ .reply = .{ .access_token = tokenFor(&b2, "other", "2"), .refresh_token = "r2" }, .now = 900_000, .want = error.ChatgptAccountChanged },
        .{ .reply = .{ .access_token = "not-a-jwt", .refresh_token = "r2" }, .now = 900_000, .want = error.ChatgptAccountMissing },
    };
    for (cases) |c| {
        var fake: Fake = .{ .stored = cred, .reply = c.reply };
        var tokens: Tokens = .init(fake.deps());
        if (c.want) |e| try std.testing.expectError(e, tokens.access(io, a, c.now)) else try std.testing.expectEqualStrings(t1, (try tokens.access(io, a, c.now)).token);
        try std.testing.expectEqual(@as(u32, 0), fake.saves);
        try std.testing.expect(!fake.locked);
    }
    var none: Fake = .{ .stored = null };
    var tokens: Tokens = .init(none.deps());
    try std.testing.expectError(error.ChatgptNotSignedIn, tokens.access(io, a, 0));
}

test "a refresh token that cannot be saved is kept, never replaced by the used one" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bufs: [3][512]u8 = undefined;
    const t1 = tokenFor(&bufs[0], "acct", "1");
    const t2 = tokenFor(&bufs[1], "acct", "2");
    const t3 = tokenFor(&bufs[2], "acct", "3");
    var fake: Fake = .{
        .stored = .{ .refresh_token = "r1", .access_token = t1, .expires_ms = 0 },
        .reply = .{ .access_token = t2, .expires_in = 3600, .refresh_token = "r2" },
        .save_error = error.NoSpaceLeft,
    };
    var tokens: Tokens = .init(fake.deps());
    defer tokens.wipe();
    try std.testing.expectEqualStrings(t2, (try tokens.access(io, a, 0)).token);
    // Still unsaved after a 401: the next refresh sends r2, not the used r1 of the store.
    tokens.invalidate(io, t2);
    fake.reply = .{ .access_token = t3, .expires_in = 3600, .refresh_token = "r3" };
    try std.testing.expectEqualStrings(t3, (try tokens.access(io, a, 0)).token);
    try std.testing.expectEqualStrings("r1", fake.sent[0][0..2]);
    try std.testing.expectEqualStrings("r2", fake.sent[1][0..2]);
    try std.testing.expectEqualStrings("r1", fake.stored.?.refresh_token);

    // Another sign-in in the meantime wins over the unsaved token.
    var other = tokens;
    var theirs: Fake = .{ .stored = .{ .refresh_token = "new", .access_token = t1, .expires_ms = 9_000_000 } };
    other.deps = theirs.deps();
    try std.testing.expectEqualStrings(t1, (try other.access(io, a, 0)).token);
    try std.testing.expectEqual(@as(u32, 0), theirs.saves);
    other.wipe();

    // Once saving works again, the next request saves it, without a refresh.
    fake.save_error = null;
    try std.testing.expectEqualStrings(t3, (try tokens.access(io, a, 0)).token);
    try std.testing.expectEqualStrings("r3", fake.saved_refresh[0..2]);
    try std.testing.expectEqual(@as(u32, 1), fake.saves);
    try std.testing.expectEqual(@as(u32, 2), fake.refreshes.load(.monotonic));
    _ = try tokens.access(io, a, 0);
    try std.testing.expectEqual(@as(u32, 1), fake.saves);
}

test "a cancel during a refresh still saves the new token" {
    const io = std.testing.io;
    var b1: [512]u8 = undefined;
    var fake: Fake = .{ .stored = .{ .refresh_token = "r1" }, .refresh_ms = 100, .reply = .{ .access_token = tokenFor(&b1, "acct", "1"), .expires_in = 3600, .refresh_token = "r2" } };
    var tokens: Tokens = .init(fake.deps());
    const Caller = struct {
        fn go(i: std.Io, t: *Tokens) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            _ = try t.access(i, arena.allocator(), 0);
        }
    };
    var fut = try io.concurrent(Caller.go, .{ io, &tokens });
    while (fake.refreshes.load(.acquire) == 0) try io.sleep(.fromMilliseconds(1), .awake);
    fut.cancel(io) catch {};
    try std.testing.expectEqual(@as(u32, 1), fake.saves);
    try std.testing.expect(!fake.locked);
}

test "callers that need a refresh at the same time cause exactly one" {
    const io = std.testing.io;
    var b1: [512]u8 = undefined;
    var fake: Fake = .{ .stored = .{ .refresh_token = "r1" }, .reply = .{ .access_token = tokenFor(&b1, "acct", "1"), .expires_in = 3600, .refresh_token = "r2" } };
    var tokens: Tokens = .init(fake.deps());
    const Caller = struct {
        fn go(i: std.Io, t: *Tokens) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            _ = try t.access(i, arena.allocator(), 0);
        }
    };
    var futs: [6]std.Io.Future(anyerror!void) = undefined;
    for (&futs) |*f| f.* = try io.concurrent(Caller.go, .{ io, &tokens });
    var first_err: ?anyerror = null;
    for (&futs) |*f| f.await(io) catch |e| {
        first_err = e;
    };
    if (first_err) |e| return e;
    try std.testing.expectEqual(@as(u32, 1), fake.refreshes.load(.monotonic));
}

/// Answers one request with `reply` after `delay_ms`, or never when it is empty.
const Endpoint = struct {
    lb: net.Loopback,
    reply: []const u8,
    delay_ms: i64 = 0,
    arrived: std.atomic.Value(bool) = .init(false),
    got: ?net.Request = null,
    fn serve(self: *Endpoint, io: std.Io) void {
        self.got = self.lb.acceptRequest(std.testing.allocator, io, 1 << 16) catch return;
        self.arrived.store(true, .release);
        if (self.delay_ms > 0) io.sleep(.fromMilliseconds(self.delay_ms), .awake) catch return;
        if (self.reply.len > 0) return self.lb.respondRaw(io, self.reply) catch {};
        io.sleep(.fromSeconds(30), .awake) catch {};
    }
};

test "RealDeps refreshes with JSON, stores the rotated token, and maps refusals" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("CX_NO_KEYCHAIN", "1");
    var client = try net.Client.init(gpa, io, &env);
    defer client.deinit();
    var st = store.Store.init(gpa, io, &env, home);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var b1: [512]u8 = undefined;
    const t1 = tokenFor(&b1, "acct", "1");
    const ok_body = try std.fmt.allocPrint(a, "{{\"access_token\":\"{s}\",\"refresh_token\":\"r2\",\"expires_in\":600}}", .{t1});
    const cases = [_]struct { status: []const u8, body: []const u8, limit_ms: i64 = 10_000, want: ?anyerror }{
        .{ .status = "200 OK", .body = ok_body, .want = null },
        .{ .status = "401 Unauthorized", .body = "{\"error\":{\"code\":\"refresh_token_reused\"}}", .want = error.ChatgptSignInExpired },
        .{ .status = "302 Found", .body = "{\"error\":\"invalid_grant\"}", .want = error.OAuthRejected },
        .{ .status = "", .body = "", .limit_ms = 50, .want = error.ChatgptRefreshTimedOut },
    };
    for (cases) |c| {
        try st.put(store_key, .{ .oauth = .{ .refresh_token = "r1" } });
        var ep: Endpoint = .{
            .lb = try net.Loopback.listen(io),
            .reply = if (c.status.len == 0) "" else try std.fmt.allocPrint(a, "HTTP/1.1 {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ c.status, c.body.len, c.body }),
        };
        defer ep.lb.deinit(io);
        defer if (ep.got) |*r| r.deinit(gpa);
        var fut = try io.concurrent(Endpoint.serve, .{ &ep, io });
        defer fut.cancel(io);
        var url_buf: [64]u8 = undefined;
        var real: RealDeps = .{ .gpa = gpa, .io = io, .net = &client, .store = &st, .client_id = "cid", .limit_ms = c.limit_ms, .endpoint = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/oauth/token", .{ep.lb.port()}) };
        var tokens: Tokens = .init(real.deps());
        const r = tokens.access(io, a, 0);
        if (c.want) |e| {
            try std.testing.expectError(e, r);
            try std.testing.expectEqualStrings("r1", (try st.get(a, store_key)).?.oauth.refresh_token);
            continue;
        }
        try std.testing.expectEqualStrings(t1, (try r).token);
        const saved = (try st.get(a, store_key)).?.oauth;
        try std.testing.expectEqualStrings("r2", saved.refresh_token);
        try std.testing.expectEqual(@as(i64, 600_000), saved.expires_ms);
        fut.await(io);
        try std.testing.expectEqualStrings("application/json", ep.got.?.content_type);
        try std.testing.expectEqualStrings("{\"client_id\":\"cid\",\"grant_type\":\"refresh_token\",\"refresh_token\":\"r1\"}", ep.got.?.body);
    }
}

test "a cancel while OpenAI is answering still stores the new token" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("CX_NO_KEYCHAIN", "1");
    var client = try net.Client.init(gpa, io, &env);
    defer client.deinit();
    var st = store.Store.init(gpa, io, &env, home);
    try st.put(store_key, .{ .oauth = .{ .refresh_token = "r1" } });
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var b1: [512]u8 = undefined;
    const body = try std.fmt.allocPrint(a, "{{\"access_token\":\"{s}\",\"refresh_token\":\"r2\",\"expires_in\":600}}", .{tokenFor(&b1, "acct", "1")});
    var ep: Endpoint = .{
        .lb = try net.Loopback.listen(io),
        .delay_ms = 100,
        .reply = try std.fmt.allocPrint(a, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body }),
    };
    defer ep.lb.deinit(io);
    defer if (ep.got) |*r| r.deinit(gpa);
    var server = try io.concurrent(Endpoint.serve, .{ &ep, io });
    defer server.cancel(io);
    var real: RealDeps = .{ .gpa = gpa, .io = io, .net = &client, .store = &st, .client_id = "cid", .limit_ms = 10_000, .endpoint = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/oauth/token", .{ep.lb.port()}) };
    var tokens: Tokens = .init(real.deps());
    defer tokens.wipe();
    const Caller = struct {
        fn go(i: std.Io, t: *Tokens) anyerror!void {
            var own = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer own.deinit();
            _ = try t.access(i, own.allocator(), 0);
        }
    };
    var fut = try io.concurrent(Caller.go, .{ io, &tokens });
    var waited: usize = 0;
    while (!ep.arrived.load(.acquire) and waited < 5_000) : (waited += 1) io.sleep(.fromMilliseconds(1), .awake) catch break;
    fut.cancel(io) catch {};
    try std.testing.expect(ep.arrived.load(.acquire));
    try std.testing.expectEqualStrings("r2", (try st.get(a, store_key)).?.oauth.refresh_token);
    // The store's lock is free again.
    try std.testing.expect(try st.remove(store_key));
}
