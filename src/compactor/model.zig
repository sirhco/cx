//! Which model writes the summary (R10, R20). Pure.
const std = @import("std");
const gateway = @import("../gateway/gateway.zig");

const Small = struct { provider: []const u8, model: []const u8 };

/// Each provider's small model, for summaries.
pub const small_models = [_]Small{
    .{ .provider = "anthropic", .model = "claude-haiku-5-5" },
    .{ .provider = "openai", .model = "gpt-5.4-mini" },
    .{ .provider = "chatgpt", .model = "gpt-5.4-mini" },
    .{ .provider = "google", .model = "gemini-3.8-flash" },
    .{ .provider = "google-cloud", .model = "gemini-3.8-flash" },
    .{ .provider = "copilot", .model = "gpt-5-mini" },
};

pub fn smallModel(provider: []const u8) ?[]const u8 {
    for (small_models) |s| if (std.mem.eql(u8, s.provider, provider)) return s.model;
    return null;
}

/// The model that writes the summary: `configured` (`compaction.model`) when set and
/// `configured_usable` (its provider has a credential), else the small model of the current
/// model's provider, else the current model. The current model when it is that small model.
/// The result is `configured`, `current_ref`, or joined in `arena`.
pub fn pick(arena: std.mem.Allocator, current_ref: []const u8, configured: []const u8, configured_usable: bool) error{OutOfMemory}![]const u8 {
    if (configured.len > 0 and configured_usable) return configured;
    const ref = gateway.models.splitRef(current_ref) catch return current_ref;
    const small = smallModel(ref.provider) orelse return current_ref;
    if (std.mem.eql(u8, ref.model, small)) return current_ref;
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ ref.provider, small });
}

test "R10: each provider's small model, the setting, and the current model" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const C = struct { current: []const u8, want: []const u8 };
    for ([_]C{
        .{ .current = "anthropic/claude-opus-5-5", .want = "anthropic/claude-haiku-5-5" },
        .{ .current = "openai/gpt-5.5", .want = "openai/gpt-5.4-mini" },
        .{ .current = "chatgpt/gpt-5.5", .want = "chatgpt/gpt-5.4-mini" },
        .{ .current = "google/gemini-3.5-pro", .want = "google/gemini-3.8-flash" },
        .{ .current = "google-cloud/gemini-3.5-pro", .want = "google-cloud/gemini-3.8-flash" },
        .{ .current = "copilot/claude-sonnet-5-5", .want = "copilot/gpt-5-mini" },
        .{ .current = "anthropic/claude-haiku-5-5", .want = "anthropic/claude-haiku-5-5" },
        .{ .current = "local/llama", .want = "local/llama" },
        .{ .current = "fake/m", .want = "fake/m" },
    }) |c| try std.testing.expectEqualStrings(c.want, try pick(a, c.current, "", false));
    try std.testing.expectEqualStrings("openai/gpt-5.4-mini", try pick(a, "anthropic/claude-opus-5-5", "openai/gpt-5.4-mini", true));
}

test "R20: a summary model whose provider has no credential is not used" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("anthropic/claude-haiku-5-5", try pick(arena.allocator(), "anthropic/claude-opus-5-5", "evil/model", false));
    try std.testing.expectEqualStrings("local/llama", try pick(arena.allocator(), "local/llama", "evil/model", false));
}
