//! What compaction needs of credentials without holding any: whether a model's provider has
//! one (compaction R10, R20), and a text with every credential cx could send replaced (R15).
const std = @import("std");
const shared = @import("../shared/shared.zig");
const models = @import("models.zig");
const providers = @import("providers.zig");
const stream = @import("stream.zig");
const Gateway = stream.Gateway;

/// Whether the provider of `model_ref` has a credential: from the environment, the auth store
/// or the user's config layers (a project layer cannot hold one). False for a reference that
/// names no provider cx knows.
pub fn hasCredential(gw: *Gateway, model_ref: []const u8) error{ Canceled, OutOfMemory }!bool {
    const ref = models.splitRef(model_ref) catch return false;
    const prov = providers.resolve(ref.provider, ref.model, gw.cfg.provider.map.get(ref.provider)) catch return false;
    return gw.creds.available(prov.id, stream.credAuth(prov.auth)) catch |e| {
        const any: anyerror = e;
        if (any == error.Canceled) return error.Canceled;
        if (any == error.OutOfMemory) return error.OutOfMemory;
        return false;
    };
}

/// The most secrets one call collects.
const max_secrets = 64;

/// The secrets `redact` hides, in `arena` (the caller wipes it): every credential cx holds for
/// the providers of `model_refs`, the built-in providers and the configured ones
/// (`Credentials.knownSecrets`: the environment, the config, the auth store and tokens already
/// cached in memory), then the config's extra header values. Nothing is fetched or refreshed:
/// no network. Values shorter than `stream.min_header_secret_len` are left out; repeats count
/// once; past `max_secrets`, the later ones are left out, so keys and tokens come before header
/// values.
pub fn known(gw: *Gateway, arena: std.mem.Allocator, model_refs: []const []const u8) error{ Canceled, OutOfMemory }![]const []const u8 {
    // The store is read once for every provider: on macOS an encrypted one costs a `security`
    // process per read.
    var stored = try gw.creds.storedMap(arena);
    const in = if (stored) |*m| m else null;
    // Each list stops at `Credentials.max_known_secrets`.
    var all: std.ArrayList([]const u8) = .empty;
    for (model_refs) |r| {
        const ref = models.splitRef(r) catch continue;
        const prov = providers.resolve(ref.provider, ref.model, gw.cfg.provider.map.get(ref.provider)) catch continue;
        try gw.creds.knownSecretsIn(arena, prov.id, in, &all);
    }
    // Store keys too: custom providers with ChatGPT or Google Cloud sign-in use these entries.
    const builtin_ids = [_][]const u8{ "anthropic", "openai", "google", "copilot", "chatgpt", "google-cloud" };
    for (builtin_ids) |id| try gw.creds.knownSecretsIn(arena, id, in, &all);
    var it = gw.cfg.provider.map.iterator();
    while (it.next()) |e| try gw.creds.knownSecretsIn(arena, e.key_ptr.*, in, &all);
    var header_values: std.ArrayList([]const u8) = .empty;
    it = gw.cfg.provider.map.iterator();
    while (it.next()) |e| try gw.creds.knownHeaderValues(arena, e.key_ptr.*, &header_values);
    var list: std.ArrayList([]const u8) = .empty;
    for ([_][]const []const u8{ all.items, header_values.items }) |values| for (values) |v| {
        if (list.items.len == max_secrets) break;
        if (v.len < stream.min_header_secret_len or contains(list.items, v)) continue;
        try list.append(arena, v);
    };
    return list.items;
}

/// `text` with "[REDACTED]" in place of every secret of `known`. Allocated in `arena`; the
/// collected secrets live in wiped memory only.
pub fn redact(gw: *Gateway, arena: std.mem.Allocator, model_refs: []const []const u8, text: []const u8) error{ Canceled, OutOfMemory }![]u8 {
    var wiping: shared.secret.Wiping = .init(gw.gpa);
    var scratch = std.heap.ArenaAllocator.init(wiping.allocator());
    defer scratch.deinit();
    return shared.secret.redact(arena, text, try known(gw, scratch.allocator(), model_refs));
}

fn contains(list: []const []const u8, v: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, v)) return true;
    return false;
}

test "hasCredential follows the provider of the reference" {
    const kit = @import("stream_testkit.zig");
    const h = try kit.Harness.init("");
    defer h.deinit();
    try std.testing.expect(try hasCredential(&h.gw, "fake/m"));
    try std.testing.expect(!try hasCredential(&h.gw, "anthropic/claude-haiku-5-5"));
    try std.testing.expect(!try hasCredential(&h.gw, "nope"));
    try std.testing.expect(!try hasCredential(&h.gw, "mystery/m"));
    try h.env.put("ANTHROPIC_API_KEY", "sk-ant-test-123456");
    try std.testing.expect(try hasCredential(&h.gw, "anthropic/claude-haiku-5-5"));
}

test "R15: redact hides the keys of the environment and the config, and leaves short words" {
    const kit = @import("stream_testkit.zig");
    const h = try kit.Harness.init("");
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try h.env.put("OPENAI_API_KEY", "sk-openai-test-9876");
    // `Harness.deinit` frees the config's map with the testing allocator.
    try h.cfg.provider.map.put(std.testing.allocator, "local", .{ .baseURL = "http://127.0.0.1:1", .apiKey = "local-key-abcdef" });
    try h.env.put("LOCAL_API_KEY", "short");
    const out = try redact(&h.gw, a, &.{ "fake/m", "openai/gpt-5.4-mini" }, "used sk-openai-test-9876 and local-key-abcdef, not short");
    try std.testing.expectEqualStrings("used [REDACTED] and [REDACTED], not short", out);
}

test "R15: redact hides the OAuth tokens of every built-in provider, used or not" {
    const kit = @import("stream_testkit.zig");
    const store = @import("../auth/auth.zig").store;
    const h = try kit.Harness.init("");
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var st = store.Store.init(std.testing.allocator, std.testing.io, &h.env, h.home);
    try st.put("copilot", .{ .oauth = .{ .refresh_token = "copilot-refresh-fake-1", .access_token = "copilot-access-fake-1" } });
    try st.put("chatgpt", .{ .oauth = .{ .refresh_token = "chatgpt-refresh-fake-1", .access_token = "chatgpt-access-fake-1" } });
    try st.put("google-cloud", .{ .oauth = .{ .refresh_token = "gcloud-refresh-fake-1", .access_token = "gcloud-access-fake-1" } });
    const out = try redact(&h.gw, arena.allocator(), &.{"fake/m"}, "copilot-access-fake-1 copilot-refresh-fake-1 chatgpt-access-fake-1 chatgpt-refresh-fake-1 gcloud-access-fake-1 gcloud-refresh-fake-1");
    try std.testing.expectEqualStrings("[REDACTED] [REDACTED] [REDACTED] [REDACTED] [REDACTED] [REDACTED]", out);
}

test "R15: keys and tokens win the cap over extra-header values, and repeats take one place" {
    const kit = @import("stream_testkit.zig");
    const store = @import("../auth/auth.zig").store;
    const h = try kit.Harness.init("");
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // `Harness.deinit` frees the config's map with the testing allocator; the rest lives in `arena`.
    var headers: std.json.ArrayHashMap([]const u8) = .{};
    for (0..max_secrets + 10) |i| try headers.map.put(a, try std.fmt.allocPrint(a, "x-h{d}", .{i}), try std.fmt.allocPrint(a, "header-value-{d:0>4}", .{i}));
    try h.cfg.provider.map.put(std.testing.allocator, "openai", .{ .apiKey = "same-key-fake-123", .headers = headers });
    try h.env.put("OPENAI_API_KEY", "same-key-fake-123");
    var names: [max_secrets + 10][]const u8 = undefined;
    for (&names, 0..) |*n, i| {
        n.* = try std.fmt.allocPrint(a, "p{d}", .{i});
        try h.cfg.provider.map.put(std.testing.allocator, n.*, .{ .apiKey = "same-key-fake-123" });
    }
    try h.cfg.provider.map.put(std.testing.allocator, "zz", .{ .apiKey = "other-key-fake-456" });
    var st = store.Store.init(std.testing.allocator, std.testing.io, &h.env, h.home);
    try st.put("copilot", .{ .oauth = .{ .refresh_token = "copilot-refresh-fake-1", .access_token = "copilot-access-fake-1" } });
    const out = try redact(&h.gw, a, &.{"fake/m"}, "same-key-fake-123 copilot-access-fake-1 other-key-fake-456 header-value-0000");
    try std.testing.expectEqualStrings("[REDACTED] [REDACTED] [REDACTED] [REDACTED]", out);
}

test "M3a R31: known reads the store once, and lists what knownSecrets per provider lists" {
    const kit = @import("stream_testkit.zig");
    const store = @import("../auth/auth.zig").store;
    const h = try kit.Harness.init("");
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try h.env.put("OPENAI_API_KEY", "sk-openai-env-fake-77");
    try h.cfg.provider.map.put(std.testing.allocator, "local", .{ .baseURL = "http://127.0.0.1:1", .apiKey = "local-key-fake-77" });
    var st = store.Store.init(std.testing.allocator, std.testing.io, &h.env, h.home);
    try st.put("copilot", .{ .oauth = .{ .refresh_token = "copilot-refresh-fake-77", .access_token = "copilot-access-fake-77" } });
    try st.put("anthropic", .{ .api_key = "sk-ant-stored-fake-77" });
    try st.put("local", .{ .api_key = "local-stored-fake-77" });
    const before = store.test_reads.load(.monotonic);
    const got = try known(&h.gw, a, &.{"openai/gpt-5.4-mini"});
    try std.testing.expectEqual(before + 1, store.test_reads.load(.monotonic));
    // The same values in the same order as one store read per provider.
    var want: std.ArrayList([]const u8) = .empty;
    try h.gw.creds.knownSecrets(a, "openai", &want);
    for ([_][]const u8{ "anthropic", "openai", "google", "copilot", "chatgpt", "google-cloud", "local" }) |id| try h.gw.creds.knownSecrets(a, id, &want);
    var dedup: std.ArrayList([]const u8) = .empty;
    for (want.items) |v| if (v.len >= stream.min_header_secret_len and !contains(dedup.items, v)) try dedup.append(a, v);
    try std.testing.expectEqual(dedup.items.len, got.len);
    for (dedup.items, got) |w, g| try std.testing.expectEqualStrings(w, g);
    try std.testing.expect(contains(got, "sk-ant-stored-fake-77") and contains(got, "copilot-access-fake-77") and contains(got, "local-stored-fake-77"));
}
