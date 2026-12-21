//! Turns a provider into its auth header.
//!
//! API keys come from, in order: env `<ID>_API_KEY` (uppercase, `-` → `_`),
//! the store's `api_key`, then `provider.<id>.apiKey` in the merged config,
//! which the loader strips from project layers, so only the user's global
//! config or CX_CONFIG_CONTENT can set it. Keys are read on every call, never
//! cached. Google Cloud and ChatGPT tokens come from `google_cloud.Tokens` and
//! `chatgpt.Tokens`, which cache; a Copilot token is read from the store.
//!
//! `HeaderStyle` and `AuthKind` mirror the gateway's enums tag for tag, so
//! auth does not import the gateway.
const std = @import("std");
const build_options = @import("build_options");
const shared = @import("../shared/shared.zig");
const config = @import("../config/config.zig");
const store = @import("store.zig");
const google_cloud = @import("google_cloud.zig");
const chatgpt = @import("chatgpt.zig");
const github_device = @import("github_device.zig");
const net = shared.net;
const secret = shared.secret;

pub const HeaderStyle = enum { none, bearer, x_api_key, x_goog_api_key };
pub const AuthKind = enum { none, api_key, google_cloud, chatgpt, oauth_token };

pub const max_provider_id_len = 64;
pub const max_api_key_bytes = google_cloud.max_token_bytes;
/// How many Google provider ids `invalidate` can tell apart before it treats
/// every id as Google's.
const max_google_ids = 8;

/// Provider ids name env vars and store entries: 1..64 bytes of `[a-z0-9-]`,
/// not starting or ending with `-`.
pub fn validProviderId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_provider_id_len) return false;
    if (id[0] == '-' or id[id.len - 1] == '-') return false;
    for (id) |c| switch (c) {
        'a'...'z', '0'...'9', '-' => {},
        else => return false,
    };
    return true;
}

pub const env_suffix = "_API_KEY";
pub const max_env_name_len = max_provider_id_len + env_suffix.len;

/// `ANTHROPIC_API_KEY` for `anthropic`, `MY_LLM_API_KEY` for `my-llm`.
pub fn apiKeyEnvName(buf: *[max_env_name_len]u8, id: []const u8) error{InvalidProviderId}![]const u8 {
    if (!validProviderId(id)) return error.InvalidProviderId;
    for (id, buf[0..id.len]) |c, *d| d.* = if (c == '-') '_' else std.ascii.toUpper(c);
    @memcpy(buf[id.len..][0..env_suffix.len], env_suffix);
    return buf[0 .. id.len + env_suffix.len];
}

pub const OAuthClient = struct { id: ?[]const u8, secret: ?[]const u8 };

/// cx's own Google OAuth client: env `CX_GOOGLE_CLOUD_CLIENT_ID` /
/// `CX_GOOGLE_CLOUD_CLIENT_SECRET`, else the build options. Empty means unset.
pub fn googleOAuthClient(env: *const std.process.Environ.Map) OAuthClient {
    return .{
        .id = nonEmpty(env.get("CX_GOOGLE_CLOUD_CLIENT_ID")) orelse nonEmpty(build_options.google_cloud_client_id),
        .secret = nonEmpty(env.get("CX_GOOGLE_CLOUD_CLIENT_SECRET")) orelse nonEmpty(build_options.google_cloud_client_secret),
    };
}

/// The public OAuth client for ChatGPT sign-in: env `CX_CHATGPT_CLIENT_ID`, else the
/// build option, else the Codex CLI's.
pub fn chatgptClientId(env: *const std.process.Environ.Map) []const u8 {
    return nonEmpty(env.get("CX_CHATGPT_CLIENT_ID")) orelse nonEmpty(build_options.chatgpt_client_id) orelse chatgpt.default_client_id;
}

/// The public OAuth client for Copilot sign-in: env `CX_COPILOT_CLIENT_ID`, else the
/// build option, else otto's app.
pub fn copilotClientId(env: *const std.process.Environ.Map) []const u8 {
    return nonEmpty(env.get("CX_COPILOT_CLIENT_ID")) orelse nonEmpty(build_options.copilot_client_id) orelse github_device.default_client_id;
}

fn nonEmpty(s: ?[]const u8) ?[]const u8 {
    const v = s orelse return null;
    return if (v.len == 0) null else v;
}

/// ML R13: what the `google` missing-key message adds: the Gemini API and Gemini on Vertex AI
/// are two providers.
pub const vertex_hint = " (for Gemini on Vertex AI, use google-cloud/<model>)";

/// The message for an error from `headers`, or null for errors without one.
/// Never includes a secret; `provider_id` is printed only if valid.
pub fn describe(buf: []u8, err: anyerror, provider_id: []const u8) ?[]const u8 {
    const id = if (validProviderId(provider_id)) provider_id else "<invalid>";
    var name_buf: [max_env_name_len]u8 = undefined;
    const env_name = apiKeyEnvName(&name_buf, id) catch "<ID>_API_KEY";
    return switch (err) {
        error.InvalidProviderId => "invalid provider id: use 1-64 characters of a-z, 0-9 and '-'",
        error.MissingApiKey => std.fmt.bufPrint(buf, "no API key for {s}: set {s}, run `cx auth login {s}`, or set provider.{s}.apiKey in ~/.cx/config.jsonc{s}", .{ id, env_name, id, id, if (std.mem.eql(u8, id, "google")) vertex_hint else "" }) catch null,
        error.InvalidApiKey => std.fmt.bufPrint(buf, "the API key for {s} is empty, too long, or holds whitespace or control characters", .{id}) catch null,
        error.NoGoogleCredentials => google_cloud.no_credentials_message,
        error.NotSignedIn, error.ChatgptNotSignedIn => std.fmt.bufPrint(buf, "not signed in to {s}: run `cx auth login {s}`", .{ id, id }) catch null,
        error.ChatgptSignInExpired => "the ChatGPT sign-in has expired or was revoked: run `cx auth login chatgpt`",
        error.ChatgptAccountChanged => "OpenAI returned a token for another ChatGPT account: run `cx auth login chatgpt`",
        error.ChatgptAccountMissing => "the ChatGPT token names no account: run `cx auth login chatgpt`",
        // The refresh was refused for a reason cx does not know, or its reply was unusable.
        error.OAuthRejected, error.ImplausibleToken => std.fmt.bufPrint(buf, "the sign-in for {s} could not be renewed: run `cx auth login {s}`", .{ id, id }) catch null,
        // Only refreshes are sent from here.
        error.HttpsProxyUnsupported => net.httpsProxyMessage(buf, if (std.mem.eql(u8, id, chatgpt.store_key)) chatgpt.token_endpoint else google_cloud.token_endpoint),
        error.ChatgptRefreshTimedOut => "refreshing the ChatGPT sign-in timed out",
        else => storeErrorMessage(err),
    };
}

/// User-facing text for credential store errors, or null.
pub fn storeErrorMessage(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.KeychainKeyMissing => "the credential file is encrypted but its key is missing from the login Keychain; remove ~/.cx/auth.json and sign in again",
        error.KeychainKeyCorrupt => "the credential key in the login Keychain is damaged; remove the `cx` Keychain item and ~/.cx/auth.json, then sign in again",
        error.KeychainUnavailable => "the login Keychain is unavailable (locked, or no GUI session); unlock it, or set CX_NO_KEYCHAIN=1 to use a plain 0600 file",
        error.AuthFileEncrypted => "the credential file is encrypted but CX_NO_KEYCHAIN is set; unset it to read the file",
        error.AuthFileCorrupt => "the credential file ~/.cx/auth.json is damaged or was encrypted with another key; it was left untouched",
        error.AuthFileTooLarge => "the credential file ~/.cx/auth.json is larger than 1 MiB",
        error.FileLocksUnsupported => "the file system that holds ~/.cx does not support file locks, which cx needs to change credentials safely; set CX_HOME to a directory on one that does",
        error.EntropyUnavailable => "the system random source is unavailable",
        error.NotRegularFile => "~/.cx/auth.lock is not a regular file; remove it",
        else => null,
    };
}

const Google = struct {
    store: store.Store,
    real: google_cloud.RealDeps,
    tokens: google_cloud.Tokens,
    /// Copies of the OAuth client, wiped on deinit.
    client_id: ?[]u8,
    client_secret: ?[]u8,
};

const Chatgpt = struct {
    store: store.Store,
    real: chatgpt.RealDeps,
    tokens: chatgpt.Tokens,
};

pub const Credentials = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    home: []const u8,
    cfg: *const config.Config,
    net: *net.Client,
    /// How many times `invalidate` ran. Read by tests.
    invalidations: u32 = 0,
    /// Replaces the production Google token sources. For tests.
    google_deps: ?google_cloud.Deps = null,
    mutex: std.Io.Mutex = .init,
    google: ?*Google = null,
    chatgpt: ?*Chatgpt = null,
    google_ids: [max_google_ids]u64 = undefined,
    google_ids_len: usize = 0,
    google_ids_overflow: bool = false,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, home: []const u8, cfg: *const config.Config, net_client: *net.Client) Credentials {
        return .{ .gpa = gpa, .io = io, .env = env, .home = home, .cfg = cfg, .net = net_client };
    }

    pub fn deinit(self: *Credentials) void {
        if (self.chatgpt) |c| {
            c.tokens.wipe();
            self.gpa.destroy(c);
            self.chatgpt = null;
        }
        if (self.google) |g| {
            g.tokens.wipe();
            g.real.deinit();
            if (g.client_id) |s| secret.zeroAndFree(self.gpa, s);
            if (g.client_secret) |s| secret.zeroAndFree(self.gpa, s);
            self.gpa.destroy(g);
            self.google = null;
        }
    }

    /// Every credential header for `provider_id`, allocated in `arena`: `header`, plus the
    /// account for ChatGPT. Treat each value as a secret.
    pub fn headers(self: *Credentials, arena: std.mem.Allocator, provider_id: []const u8, style: HeaderStyle, auth: AuthKind, now_ms: i64) ![]const net.Header {
        if (auth == .chatgpt) {
            const tokens = try self.chatgptTokens();
            const access = try tokens.access(self.io, arena, now_ms);
            return arena.dupe(net.Header, &.{
                .{ .name = "authorization", .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{access.token}) },
                .{ .name = "chatgpt-account-id", .value = access.account_id },
            });
        }
        const h = (try self.header(arena, provider_id, style, auth, now_ms)) orelse return &.{};
        return arena.dupe(net.Header, &.{h});
    }

    /// Whether `provider_id` has a credential of kind `auth`, without fetching or refreshing a
    /// token: an API key in the environment, the store or the user's config; an OAuth entry in
    /// the store; for Google Cloud also the application default credentials file.
    pub fn available(self: *Credentials, provider_id: []const u8, auth: AuthKind) !bool {
        if (auth == .none) return true;
        if (!validProviderId(provider_id)) return false;
        var wiping: secret.Wiping = .init(self.gpa);
        var scratch = std.heap.ArenaAllocator.init(wiping.allocator());
        defer scratch.deinit();
        const s = scratch.allocator();
        switch (auth) {
            .none => unreachable,
            .api_key => {
                _ = self.apiKey(s, provider_id) catch |e| switch (e) {
                    error.MissingApiKey, error.InvalidApiKey => return false,
                    else => return e,
                };
                return true;
            },
            .oauth_token, .chatgpt, .google_cloud => {
                var st = store.Store.init(self.gpa, self.io, self.env, self.home);
                const key = switch (auth) {
                    .chatgpt => chatgpt.store_key,
                    .google_cloud => google_cloud.store_key,
                    else => provider_id,
                };
                if (try st.get(s, key)) |c| if (c == .oauth) return true;
                if (auth != .google_cloud) return false;
                const path = (try google_cloud.adcPath(s, self.env)) orelse return false;
                std.Io.Dir.cwd().access(self.io, path, .{}) catch |e| switch (e) {
                    error.Canceled => return error.Canceled,
                    else => return false,
                };
                return true;
            },
        }
    }

    /// The most values `knownSecrets` and `knownHeaderValues` leave in one list; the rest are
    /// left out.
    pub const max_known_secrets = 256;

    /// Appends to `out` (in `arena`, which should wipe) every credential value cx holds for
    /// `provider_id` without asking anyone: `<ID>_API_KEY`, the config's `apiKey`, the auth
    /// store's entry (a key, or an access and a refresh token), and a Google or ChatGPT token
    /// cached in memory. No network. Store errors leave that part out. Stops at
    /// `max_known_secrets` values in `out`. Extra header values: `knownHeaderValues`.
    pub fn knownSecrets(self: *Credentials, arena: std.mem.Allocator, provider_id: []const u8, out: *std.ArrayList([]const u8)) error{ Canceled, OutOfMemory }!void {
        return self.collectKnown(arena, provider_id, .read, out);
    }

    /// `knownSecrets` with the store's entries `storedMap` read once for many providers (M3a
    /// R31): the same values in the same order, without reading the store again. `stored` null:
    /// the store could not be read, and that part is left out, as `knownSecrets` does.
    pub fn knownSecretsIn(self: *Credentials, arena: std.mem.Allocator, provider_id: []const u8, stored: ?*const store.Map, out: *std.ArrayList([]const u8)) error{ Canceled, OutOfMemory }!void {
        return self.collectKnown(arena, provider_id, .{ .given = stored }, out);
    }

    /// The auth store's entries, in `arena` (which should wipe), for `knownSecretsIn`. Null when
    /// the store cannot be read.
    pub fn storedMap(self: *Credentials, arena: std.mem.Allocator) error{ Canceled, OutOfMemory }!?store.Map {
        var st = store.Store.init(self.gpa, self.io, self.env, self.home);
        return st.readAll(arena) catch |e| {
            const any: anyerror = e;
            if (any == error.Canceled) return error.Canceled;
            if (any == error.OutOfMemory) return error.OutOfMemory;
            return null;
        };
    }

    const Stored = union(enum) { read, given: ?*const store.Map };

    fn collectKnown(self: *Credentials, arena: std.mem.Allocator, provider_id: []const u8, stored: Stored, out: *std.ArrayList([]const u8)) error{ Canceled, OutOfMemory }!void {
        if (!validProviderId(provider_id)) return;
        var name_buf: [max_env_name_len]u8 = undefined;
        if (apiKeyEnvName(&name_buf, provider_id)) |name| {
            if (nonEmpty(self.env.get(name))) |k| try keep(arena, out, std.mem.trim(u8, k, " \t\r\n"));
        } else |_| {}
        if (self.cfg.provider.map.get(provider_id)) |p| if (nonEmpty(p.apiKey)) |k| try keep(arena, out, std.mem.trim(u8, k, " \t\r\n"));
        const entry: ?store.Credential = switch (stored) {
            .read => read: {
                var st = store.Store.init(self.gpa, self.io, self.env, self.home);
                break :read st.get(arena, provider_id) catch |e| {
                    const any: anyerror = e;
                    if (any == error.Canceled) return error.Canceled;
                    if (any == error.OutOfMemory) return error.OutOfMemory;
                    return;
                };
            },
            .given => |m| if (m) |x| x.map.get(provider_id) else null,
        };
        if (entry) |c| switch (c) {
            .api_key => |k| try keep(arena, out, std.mem.trim(u8, k, " \t\r\n")),
            .oauth => |o| {
                try keep(arena, out, o.access_token);
                try keep(arena, out, o.refresh_token);
            },
        };
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.chatgpt) |c| if (std.mem.eql(u8, provider_id, chatgpt.store_key)) try keep(arena, out, try c.tokens.cached(self.io, arena));
        if (self.google) |g| if (self.isGoogleId(provider_id)) try keep(arena, out, try g.tokens.cached(self.io, arena));
    }

    /// Appends to `out` (in `arena`, which should wipe) the values of the config's extra headers
    /// for `provider_id`, which may hold credentials. Stops at `max_known_secrets` values in `out`.
    pub fn knownHeaderValues(self: *Credentials, arena: std.mem.Allocator, provider_id: []const u8, out: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
        const p = self.cfg.provider.map.get(provider_id) orelse return;
        const extra = p.headers orelse return;
        var it = extra.map.iterator();
        while (it.next()) |e| try keep(arena, out, e.value_ptr.*);
    }

    /// Appends a copy of `v` unless `out` is full.
    fn keep(arena: std.mem.Allocator, out: *std.ArrayList([]const u8), v: []const u8) error{OutOfMemory}!void {
        if (out.items.len >= max_known_secrets) return;
        try out.append(arena, try arena.dupe(u8, v));
    }

    /// The auth header for `provider_id`, allocated in `arena`, or null when
    /// the provider takes none. Errors: `InvalidProviderId`, `MissingApiKey`,
    /// `InvalidApiKey`, `NoGoogleCredentials`, `NotSignedIn`, and store errors
    /// (see `describe`). Not for ChatGPT, which needs two headers: see `headers`.
    fn header(self: *Credentials, arena: std.mem.Allocator, provider_id: []const u8, style: HeaderStyle, auth: AuthKind, now_ms: i64) !?net.Header {
        switch (auth) {
            .none => return null,
            .google_cloud => {
                if (!validProviderId(provider_id)) return error.InvalidProviderId;
                const tokens = try self.googleTokens(provider_id);
                const tok = try tokens.bearer(self.io, arena, now_ms);
                return .{ .name = "authorization", .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{tok}) };
            },
            .chatgpt => unreachable, // `headers` handles it
            .oauth_token => {
                if (!validProviderId(provider_id)) return error.InvalidProviderId;
                var wiping: secret.Wiping = .init(self.gpa);
                var scratch = std.heap.ArenaAllocator.init(wiping.allocator());
                defer scratch.deinit();
                var st = store.Store.init(self.gpa, self.io, self.env, self.home);
                const c = (try st.get(scratch.allocator(), provider_id)) orelse return error.NotSignedIn;
                if (c != .oauth or !google_cloud.plausibleToken(c.oauth.access_token)) return error.NotSignedIn;
                return .{ .name = "authorization", .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{c.oauth.access_token}) };
            },
            .api_key => {
                const key = try self.apiKey(arena, provider_id);
                return switch (style) {
                    .none => null,
                    .x_goog_api_key => .{ .name = "x-goog-api-key", .value = key },
                    .bearer => .{ .name = "authorization", .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{key}) },
                    .x_api_key => .{ .name = "x-api-key", .value = key },
                };
            },
        }
    }

    /// The API key for `provider_id`, copied into `arena`.
    fn apiKey(self: *Credentials, arena: std.mem.Allocator, provider_id: []const u8) ![]const u8 {
        var name_buf: [max_env_name_len]u8 = undefined;
        const env_name = try apiKeyEnvName(&name_buf, provider_id);
        if (nonEmpty(self.env.get(env_name))) |k| return checkedKey(arena, k);

        var wiping: secret.Wiping = .init(self.gpa);
        var scratch = std.heap.ArenaAllocator.init(wiping.allocator());
        defer scratch.deinit();
        var st = store.Store.init(self.gpa, self.io, self.env, self.home);
        if (try st.get(scratch.allocator(), provider_id)) |c| switch (c) {
            .api_key => |k| return checkedKey(arena, k),
            .oauth => {},
        };

        if (self.cfg.provider.map.get(provider_id)) |p| if (nonEmpty(p.apiKey)) |k| return checkedKey(arena, k);
        return error.MissingApiKey;
    }

    /// Forces fresh credentials for `provider_id` after the server rejected `token`, the
    /// bearer token it was sent (empty when there was none). API keys and Copilot tokens are
    /// never cached, so only Google and ChatGPT tokens are dropped, and each only if it is the
    /// rejected one (C1 R15).
    pub fn invalidate(self: *Credentials, provider_id: []const u8, token: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.invalidations += 1;
        if (self.chatgpt) |c| if (std.mem.eql(u8, provider_id, chatgpt.store_key)) c.tokens.invalidate(self.io, token);
        const g = self.google orelse return;
        if (self.google_ids_overflow or self.isGoogleId(provider_id)) g.tokens.invalidate(token);
    }

    fn isGoogleId(self: *const Credentials, provider_id: []const u8) bool {
        const h = std.hash.Wyhash.hash(0, provider_id);
        return std.mem.indexOfScalar(u64, self.google_ids[0..self.google_ids_len], h) != null;
    }

    /// The ChatGPT token cache, created on first use for the reason below.
    fn chatgptTokens(self: *Credentials) !*chatgpt.Tokens {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        if (self.chatgpt) |c| return &c.tokens;
        const c = try self.gpa.create(Chatgpt);
        c.store = .init(self.gpa, self.io, self.env, self.home);
        c.real = .{ .gpa = self.gpa, .io = self.io, .net = self.net, .store = &c.store, .client_id = chatgptClientId(self.env) };
        c.tokens = .init(c.real.deps());
        self.chatgpt = c;
        return &c.tokens;
    }

    /// The shared Google token cache, created on first use so that `self` has
    /// stopped moving by the time `RealDeps` points into it.
    fn googleTokens(self: *Credentials, provider_id: []const u8) !*google_cloud.Tokens {
        try self.mutex.lock(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.isGoogleId(provider_id)) {
            if (self.google_ids_len < max_google_ids) {
                self.google_ids[self.google_ids_len] = std.hash.Wyhash.hash(0, provider_id);
                self.google_ids_len += 1;
            } else self.google_ids_overflow = true;
        }
        if (self.google) |g| return &g.tokens;

        const g = try self.gpa.create(Google);
        errdefer self.gpa.destroy(g);
        const client = googleOAuthClient(self.env);
        const id = if (client.id) |s| try self.gpa.dupe(u8, s) else null;
        errdefer if (id) |s| secret.zeroAndFree(self.gpa, s);
        const sec = if (client.secret) |s| try self.gpa.dupe(u8, s) else null;
        g.* = .{ .store = .init(self.gpa, self.io, self.env, self.home), .real = undefined, .tokens = undefined, .client_id = id, .client_secret = sec };
        g.real.init(self.gpa, self.io, self.env, self.net, &g.store);
        g.tokens = .init(self.google_deps orelse g.real.deps(), id, sec);
        self.google = g;
        return &g.tokens;
    }
};

fn checkedKey(arena: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const k = std.mem.trim(u8, raw, " \t\r\n");
    if (!google_cloud.plausibleToken(k)) return error.InvalidApiKey;
    return arena.dupe(u8, k);
}

test "api key precedence: env > store > global config" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("CX_NO_KEYCHAIN", "1");
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg: config.Config = .{};
    try cfg.provider.map.put(a, "anthropic", .{ .apiKey = "cfg-key" });
    var st = store.Store.init(gpa, io, &env, home);
    try st.put("anthropic", .{ .api_key = "store-key" });
    var client = try net.Client.init(gpa, io, &env);
    defer client.deinit();
    var creds = Credentials.init(gpa, io, &env, home, &cfg, &client);
    defer creds.deinit();

    // store beats global config
    const h1 = (try creds.header(a, "anthropic", .x_api_key, .api_key, 0)).?;
    try std.testing.expectEqualStrings("x-api-key", h1.name);
    try std.testing.expectEqualStrings("store-key", h1.value);
    // without a stored key, global config is used
    _ = try st.remove("anthropic");
    const h2 = (try creds.header(a, "anthropic", .x_api_key, .api_key, 0)).?;
    try std.testing.expectEqualStrings("cfg-key", h2.value);
    // env beats everything
    try st.put("anthropic", .{ .api_key = "store-key" });
    try env.put("ANTHROPIC_API_KEY", "env-key");
    const h3 = (try creds.header(a, "anthropic", .x_api_key, .api_key, 0)).?;
    try std.testing.expectEqualStrings("env-key", h3.value);
    // bearer style for a custom provider id with a dash
    try env.put("MY_LLM_API_KEY", "k2");
    const h4 = (try creds.header(a, "my-llm", .bearer, .api_key, 0)).?;
    try std.testing.expectEqualStrings("authorization", h4.name);
    try std.testing.expectEqualStrings("Bearer k2", h4.value);
}

test "missing, invalid, and none" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("CX_NO_KEYCHAIN", "1");
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var cfg: config.Config = .{};
    var client = try net.Client.init(gpa, io, &env);
    defer client.deinit();
    var creds = Credentials.init(gpa, io, &env, home, &cfg, &client);
    defer creds.deinit();
    try std.testing.expect((try creds.header(a, "fake", .none, .none, 0)) == null);
    try std.testing.expectError(error.MissingApiKey, creds.header(a, "anthropic", .x_api_key, .api_key, 0));
    for ([_][]const u8{ "", "Anthropic", "a_b", "a/b", "-a", "a-", &@as([65]u8, @splat('a')), "a\x00" }) |bad| {
        try std.testing.expectError(error.InvalidProviderId, creds.header(a, bad, .bearer, .api_key, 0));
    }
    try env.put("ANTHROPIC_API_KEY", "sk\r\nx-evil: 1");
    try std.testing.expectError(error.InvalidApiKey, creds.header(a, "anthropic", .x_api_key, .api_key, 0));
    try env.put("ANTHROPIC_API_KEY", "  sk-trim \n");
    try std.testing.expectEqualStrings("sk-trim", (try creds.header(a, "anthropic", .x_api_key, .api_key, 0)).?.value);
    var buf: [256]u8 = undefined;
    const msg = describe(&buf, error.MissingApiKey, "my-llm").?;
    try std.testing.expect(std.mem.indexOf(u8, msg, "MY_LLM_API_KEY") != null);
    try std.testing.expect(std.mem.indexOf(u8, msg, "cx auth login my-llm") != null);
    for ([_]anyerror{ error.OAuthRejected, error.ImplausibleToken }) |e| {
        try std.testing.expect(std.mem.indexOf(u8, describe(&buf, e, "chatgpt").?, "cx auth login chatgpt") != null);
    }
    const gmsg = describe(&buf, error.NoGoogleCredentials, "google-cloud").?;
    try std.testing.expect(std.mem.indexOf(u8, gmsg, "cx auth login google-cloud") != null);
    try std.testing.expect(std.mem.indexOf(u8, gmsg, "gcloud auth application-default login") != null);
}

test "a project-config apiKey is ignored" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.createDirPath(io, "repo/.git");
    try tmp.dir.createDirPath(io, "repo/.cx");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/cx.jsonc", .data = "{\"provider\":{\"anthropic\":{\"apiKey\":\"sk-project\"}}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.cx/config.jsonc", .data = "{\"provider\":{\"my-llm\":{\"apiKey\":\"sk-project2\",\"baseURL\":\"http://x\"}}}" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const home = try std.fs.path.join(gpa, &.{ base, "home" });
    defer gpa.free(home);
    const cwd = try std.fs.path.join(gpa, &.{ base, "repo" });
    defer gpa.free(cwd);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("CX_NO_KEYCHAIN", "1");
    try env.put("CX_HOME", home);
    var loaded = try config.load(gpa, io, &env, cwd);
    defer loaded.deinit();
    var client = try net.Client.init(gpa, io, &env);
    defer client.deinit();
    var creds = Credentials.init(gpa, io, &env, home, &loaded.value, &client);
    defer creds.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try std.testing.expectError(error.MissingApiKey, creds.header(arena.allocator(), "anthropic", .x_api_key, .api_key, 0));
    try std.testing.expectError(error.MissingApiKey, creds.header(arena.allocator(), "my-llm", .bearer, .api_key, 0));

    // The same key in the global config is used.
    try tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = "{\"provider\":{\"anthropic\":{\"apiKey\":\"sk-global\"}}}" });
    var loaded2 = try config.load(gpa, io, &env, cwd);
    defer loaded2.deinit();
    var creds2 = Credentials.init(gpa, io, &env, home, &loaded2.value, &client);
    defer creds2.deinit();
    try std.testing.expectEqualStrings("sk-global", (try creds2.header(arena.allocator(), "anthropic", .x_api_key, .api_key, 0)).?.value);
}

const FakeGoogle = struct {
    calls: u32 = 0,
    fn refresh(ctx: *anyopaque, _: []const u8, _: []const u8, _: []const u8) anyerror!@import("oauth.zig").TokenResponse {
        const self: *FakeGoogle = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        return .{ .access_token = "ya29.t", .expires_in = 3600 };
    }
    fn stored(_: *anyopaque, _: std.mem.Allocator) anyerror!?store.OAuth {
        return null;
    }
    fn readAdc(_: *anyopaque, _: std.mem.Allocator) anyerror!?[]const u8 {
        return "{\"type\":\"authorized_user\",\"client_id\":\"c\",\"client_secret\":\"s\",\"refresh_token\":\"r\"}";
    }
    fn gcloud(_: *anyopaque, _: std.mem.Allocator) anyerror![]const u8 {
        return error.GcloudFailed;
    }
};

test "google_cloud: bearer header from Tokens; invalidate drops only Google's cache" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("CX_NO_KEYCHAIN", "1");
    var cfg: config.Config = .{};
    var client = try net.Client.init(gpa, io, &env);
    defer client.deinit();
    var creds = Credentials.init(gpa, io, &env, "/nonexistent-cx-home", &cfg, &client);
    defer creds.deinit();
    var fg: FakeGoogle = .{};
    creds.google_deps = .{ .ctx = &fg, .refreshFn = FakeGoogle.refresh, .readAdcFn = FakeGoogle.readAdc, .gcloudFn = FakeGoogle.gcloud, .storedFn = FakeGoogle.stored };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const h = (try creds.header(a, "google-cloud", .bearer, .google_cloud, 0)).?;
    try std.testing.expectEqualStrings("authorization", h.name);
    try std.testing.expectEqualStrings("Bearer ya29.t", h.value);
    _ = try creds.header(a, "google-cloud", .bearer, .google_cloud, 1000);
    try std.testing.expectEqual(@as(u32, 1), fg.calls);
    creds.invalidate("anthropic", "");
    _ = try creds.header(a, "google-cloud", .bearer, .google_cloud, 1000);
    try std.testing.expectEqual(@as(u32, 1), fg.calls);
    creds.invalidate("google-cloud", "ya29.t");
    _ = try creds.header(a, "google-cloud", .bearer, .google_cloud, 1000);
    try std.testing.expectEqual(@as(u32, 2), fg.calls);
    try std.testing.expectEqual(@as(u32, 2), creds.invalidations);
}

test "C1 R15: Credentials.invalidate passes the rejected token to Google's cache" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("CX_NO_KEYCHAIN", "1");
    var cfg: config.Config = .{};
    var client = try net.Client.init(gpa, io, &env);
    defer client.deinit();
    var creds = Credentials.init(gpa, io, &env, "/nonexistent-cx-home", &cfg, &client);
    defer creds.deinit();
    var fg: FakeGoogle = .{};
    creds.google_deps = .{ .ctx = &fg, .refreshFn = FakeGoogle.refresh, .readAdcFn = FakeGoogle.readAdc, .gcloudFn = FakeGoogle.gcloud, .storedFn = FakeGoogle.stored };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try creds.header(a, "google-cloud", .bearer, .google_cloud, 0);
    try std.testing.expectEqual(@as(u32, 1), fg.calls);
    // A 401 for a token that is no longer cached keeps the cached one.
    creds.invalidate("google-cloud", "ya29.old");
    _ = try creds.header(a, "google-cloud", .bearer, .google_cloud, 1000);
    try std.testing.expectEqual(@as(u32, 1), fg.calls);
    creds.invalidate("google-cloud", "ya29.t");
    _ = try creds.header(a, "google-cloud", .bearer, .google_cloud, 1000);
    try std.testing.expectEqual(@as(u32, 2), fg.calls);
}

test "apiKeyEnvName and googleOAuthClient" {
    var buf: [max_env_name_len]u8 = undefined;
    try std.testing.expectEqualStrings("MY_LLM_API_KEY", try apiKeyEnvName(&buf, "my-llm"));
    try std.testing.expectEqualStrings(&@as([64]u8, @splat('A')) ++ "_API_KEY", try apiKeyEnvName(&buf, &@as([64]u8, @splat('a'))));
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("CX_GOOGLE_CLOUD_CLIENT_ID", "id-from-env");
    try env.put("CX_GOOGLE_CLOUD_CLIENT_SECRET", "");
    const c = googleOAuthClient(&env);
    try std.testing.expectEqualStrings("id-from-env", c.id.?);
    try std.testing.expectEqual(nonEmpty(build_options.google_cloud_client_secret), c.secret);
}

test "available and knownSecrets: what is held, from the environment, the store and the config, offline" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("CX_NO_KEYCHAIN", "1");
    try env.put("HOME", home);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var cfg: config.Config = .{};
    try cfg.provider.map.put(arena.allocator(), "google", .{ .apiKey = "cfg-key-12345" });
    var client = try net.Client.init(gpa, io, &env);
    defer client.deinit();
    var creds = Credentials.init(gpa, io, &env, home, &cfg, &client);
    defer creds.deinit();

    try std.testing.expect(try creds.available("local", .none));
    try std.testing.expect(!try creds.available("anthropic", .api_key));
    try env.put("ANTHROPIC_API_KEY", "env-key-12345");
    try std.testing.expect(try creds.available("anthropic", .api_key));
    try std.testing.expect(try creds.available("google", .api_key));
    try std.testing.expect(!try creds.available("openai", .api_key));
    var st = store.Store.init(gpa, io, &env, home);
    try st.put("openai", .{ .api_key = "store-key-12345" });
    try std.testing.expect(try creds.available("openai", .api_key));
    try std.testing.expect(!try creds.available("chatgpt", .chatgpt));
    try std.testing.expect(!try creds.available("copilot", .oauth_token));
    try st.put("copilot", .{ .oauth = .{ .refresh_token = "r", .access_token = "tok-12345678" } });
    try std.testing.expect(try creds.available("copilot", .oauth_token));
    try std.testing.expect(!try creds.available("google-cloud", .google_cloud));
    try tmp.dir.createDirPath(io, ".config/gcloud");
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/gcloud/application_default_credentials.json", .data = "{}" });
    try std.testing.expect(try creds.available("google-cloud", .google_cloud));

    // What redaction gets, without a request: the environment, the store, the config.
    var out: std.ArrayList([]const u8) = .empty;
    const a = arena.allocator();
    try creds.knownSecrets(a, "anthropic", &out);
    try creds.knownSecrets(a, "openai", &out);
    try creds.knownSecrets(a, "google", &out);
    try creds.knownSecrets(a, "copilot", &out);
    for ([_][]const u8{ "env-key-12345", "store-key-12345", "cfg-key-12345", "tok-12345678" }) |want| {
        for (out.items) |v| {
            if (std.mem.eql(u8, v, want)) break;
        } else return error.NotCollected;
    }
}

test "C1 R17: a lock that is not a regular file is named" {
    try std.testing.expectEqualStrings("~/.cx/auth.lock is not a regular file; remove it", storeErrorMessage(error.NotRegularFile).?);
}

test "ML R13: google's missing-key message points at google-cloud; other providers' do not" {
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings("no API key for google: set GOOGLE_API_KEY, run `cx auth login google`, or set provider.google.apiKey in ~/.cx/config.jsonc (for Gemini on Vertex AI, use google-cloud/<model>)", describe(&buf, error.MissingApiKey, "google").?);
    var other: [512]u8 = undefined;
    const m = describe(&other, error.MissingApiKey, "my-llm").?;
    try std.testing.expect(std.mem.endsWith(u8, m, "or set provider.my-llm.apiKey in ~/.cx/config.jsonc"));
    try std.testing.expect(std.mem.indexOf(u8, m, "Vertex") == null);
}
