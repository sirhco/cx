//! What compaction needs of credentials without holding any: whether a model's provider has
//! one (compaction R10, R20), and a text with every credential cx could send replaced (R15).
const std = @import("std");
const shared = @import("../shared/shared.zig");
const auth = @import("../auth/auth.zig");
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

/// `text` with "[REDACTED]" in place of every credential cx holds for the providers of
/// `model_refs` (`Credentials.knownSecrets`: the environment, the config, the auth store and
/// tokens already cached in memory), every `<ID>_API_KEY` in the environment for the built-in
/// providers and the configured ones, and every `apiKey` of the config. Nothing is fetched or
/// refreshed: no network. Values shorter than `stream.min_header_secret_len` are left.
/// Allocated in `arena`; the collected secrets live in wiped memory only.
pub fn redact(gw: *Gateway, arena: std.mem.Allocator, model_refs: []const []const u8, text: []const u8) error{ Canceled, OutOfMemory }![]u8 {
    var wiping: shared.secret.Wiping = .init(gw.gpa);
    var scratch = std.heap.ArenaAllocator.init(wiping.allocator());
    defer scratch.deinit();
    const s = scratch.allocator();
    var all: std.ArrayList([]const u8) = .empty;
    for (model_refs) |r| {
        const ref = models.splitRef(r) catch continue;
        const prov = providers.resolve(ref.provider, ref.model, gw.cfg.provider.map.get(ref.provider)) catch continue;
        try gw.creds.knownSecrets(s, prov.id, &all);
    }
    const builtin_ids = [_][]const u8{ "anthropic", "openai", "google" };
    for (builtin_ids) |id| try gw.creds.knownSecrets(s, id, &all);
    var it = gw.cfg.provider.map.iterator();
    while (it.next()) |e| try gw.creds.knownSecrets(s, e.key_ptr.*, &all);
    var list: std.ArrayList([]const u8) = .empty;
    for (all.items) |v| {
        if (v.len < stream.min_header_secret_len or list.items.len == max_secrets) continue;
        try list.append(s, v);
    }
    return shared.secret.redact(arena, text, list.items);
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
