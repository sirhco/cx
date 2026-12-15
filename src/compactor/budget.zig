//! When to compact (R1): the estimate of context use and the limit. Pure.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const config = @import("../config/config.zig");
const gateway = @import("../gateway/gateway.zig");
const chat = shared.chat;

/// The most of a window kept back for the answer.
pub const max_reserve: u64 = 32_000;

/// min(threshold × (window − min(max_output, 32,000)), max_tokens), at least 1. A reference
/// that names no known model gets `gateway.models.lookup`'s defaults.
pub fn limit(model_ref: []const u8, c: config.Compaction) u64 {
    const ref = gateway.models.splitRef(model_ref) catch gateway.models.Ref{ .provider = "", .model = model_ref };
    const m = gateway.models.lookup(ref.provider, ref.model);
    const reserve = @min(@as(u64, m.max_output), max_reserve);
    const room: f64 = @floatFromInt(@as(u64, m.context_window) -| reserve);
    const share: u64 = @intFromFloat(@floor(std.math.clamp(c.threshold, 0, 1) * room));
    return @max(1, @min(share, c.max_tokens));
}

/// The context figure of the last reported response plus the bytes added since ÷ 4; without
/// one, the history's bytes and the system prompt's ÷ 4.
pub fn estimate(g: chat.Gauge, history: []const chat.Message) u64 {
    if (g.reported) |r| return r +| g.bytes_since / 4;
    return (chat.historyBytes(history) +| g.system_bytes) / 4;
}

pub fn due(g: chat.Gauge, history: []const chat.Message, lim: u64) bool {
    return estimate(g, history) >= lim;
}

test "R1: the limit for the spec's examples and for every known model" {
    const c: config.Compaction = .{};
    try std.testing.expectEqual(@as(u64, 400_000), limit("anthropic/claude-opus-5-5", c));
    try std.testing.expectEqual(@as(u64, 192_000), limit("openai/gpt-5", c));
    try std.testing.expectEqual(@as(u64, 95_846), limit("local/unknown", c));
    try std.testing.expectEqual(@as(u64, 95_846), limit("no-slash", c));
    try std.testing.expectEqual(@as(u64, 20_000), limit("anthropic/claude-opus-5-5", .{ .max_tokens = 20_000 }));
    try std.testing.expectEqual(@as(u64, 72_000), limit("openai/gpt-5", .{ .threshold = 0.30 }));
    for (gateway.models.table) |m| {
        var buf: [128]u8 = undefined;
        const ref = try std.fmt.bufPrint(&buf, "{s}/{s}", .{ m.provider, m.id });
        const l = limit(ref, c);
        try std.testing.expect(l > 0 and l <= c.max_tokens);
    }
}

test "R1: the estimate, from a reported response or from the history" {
    const history = [_]chat.Message{ .{ .role = .user, .text = shared.text.repeat("x", 400) }, .{ .role = .assistant, .text = shared.text.repeat("y", 400) } };
    var g: chat.Gauge = .{ .system_bytes = 200 };
    try std.testing.expectEqual(@as(u64, (800 + 200) / 4), estimate(g, &history));
    g.report(5_000);
    try std.testing.expectEqual(@as(u64, 5_000), estimate(g, &history));
    g.added(history[0]);
    try std.testing.expectEqual(@as(u64, 5_100), estimate(g, &history));
    try std.testing.expect(due(g, &history, 5_100));
    try std.testing.expect(!due(g, &history, 5_101));
    g.reset();
    try std.testing.expectEqual(@as(u64, 250), estimate(g, &history));
}
