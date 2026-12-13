//! What models cost, for the estimates in the footer and `/cost`. From models.dev on
//! `as_of`; like the limits in `models.zig`, changed only by releases. A model that models.dev
//! does not list for its provider has no entry and no cost; subscriptions (`chatgpt`,
//! `copilot`) and custom providers never have one.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const models = @import("models.zig");
const chat = shared.chat;

pub const as_of = "2026-12-12";

/// Micro-dollars per million tokens. Without a separate cache price, the input price.
pub const Price = struct { input: u32, output: u32, cache_read: u32, cache_write: u32 };
/// `price` applies to the whole request when its input has more than `above` tokens.
pub const Tier = struct { above: u32, price: Price };
pub const Entry = struct { provider: []const u8, id: []const u8, price: Price, tier: ?Tier = null };

pub const table = [_]Entry{
    .{ .provider = "anthropic", .id = "claude-opus-5-5", .price = .{ .input = 4_000_000, .output = 20_000_000, .cache_read = 200_000, .cache_write = 5_000_000 } },
    .{ .provider = "anthropic", .id = "claude-sonnet-5-5", .price = .{ .input = 2_000_000, .output = 10_000_000, .cache_read = 100_000, .cache_write = 2_500_000 } },
    .{ .provider = "anthropic", .id = "claude-haiku-5-5", .price = .{ .input = 100_000, .output = 500_000, .cache_read = 10_000, .cache_write = 125_000 }, .tier = .{ .above = 100_000, .price = .{ .input = 500_000, .output = 2_500_000, .cache_read = 50_000, .cache_write = 625_000 } } },
    .{ .provider = "google-cloud", .id = "gemini-3.8-flash", .price = .{ .input = 750_000, .output = 3_750_000, .cache_read = 75_000, .cache_write = 750_000 } },
    .{ .provider = "google", .id = "gemini-3.8-flash", .price = .{ .input = 750_000, .output = 3_750_000, .cache_read = 75_000, .cache_write = 750_000 } },
    .{ .provider = "google", .id = "gemini-3.5-flash", .price = .{ .input = 1_500_000, .output = 9_000_000, .cache_read = 150_000, .cache_write = 1_500_000 } },
    .{ .provider = "google", .id = "gemini-3.1-pro-preview", .price = .{ .input = 2_000_000, .output = 12_000_000, .cache_read = 200_000, .cache_write = 2_000_000 }, .tier = .{ .above = 200_000, .price = .{ .input = 4_000_000, .output = 18_000_000, .cache_read = 400_000, .cache_write = 4_000_000 } } },
    .{ .provider = "google", .id = "gemini-2.5-pro", .price = .{ .input = 750_000, .output = 3_750_000, .cache_read = 75_000, .cache_write = 750_000 } },
    .{ .provider = "google", .id = "gemini-2.5-flash", .price = .{ .input = 300_000, .output = 2_500_000, .cache_read = 30_000, .cache_write = 300_000 } },
    .{ .provider = "openai", .id = "gpt-5.5", .price = .{ .input = 5_000_000, .output = 30_000_000, .cache_read = 500_000, .cache_write = 5_000_000 }, .tier = .{ .above = 272_000, .price = .{ .input = 10_000_000, .output = 45_000_000, .cache_read = 1_000_000, .cache_write = 10_000_000 } } },
    .{ .provider = "openai", .id = "gpt-5.4", .price = .{ .input = 2_500_000, .output = 15_000_000, .cache_read = 250_000, .cache_write = 2_500_000 }, .tier = .{ .above = 272_000, .price = .{ .input = 5_000_000, .output = 22_500_000, .cache_read = 500_000, .cache_write = 5_000_000 } } },
    .{ .provider = "openai", .id = "gpt-5.4-mini", .price = .{ .input = 750_000, .output = 4_500_000, .cache_read = 75_000, .cache_write = 750_000 } },
    .{ .provider = "openai", .id = "gpt-5.3-codex", .price = .{ .input = 1_750_000, .output = 14_000_000, .cache_read = 175_000, .cache_write = 1_750_000 } },
    .{ .provider = "openai", .id = "gpt-5.2", .price = .{ .input = 1_750_000, .output = 14_000_000, .cache_read = 175_000, .cache_write = 1_750_000 } },
    .{ .provider = "openai", .id = "gpt-5.1", .price = .{ .input = 1_250_000, .output = 10_000_000, .cache_read = 125_000, .cache_write = 1_250_000 } },
    .{ .provider = "openai", .id = "gpt-5.5-pro", .price = .{ .input = 30_000_000, .output = 180_000_000, .cache_read = 30_000_000, .cache_write = 30_000_000 }, .tier = .{ .above = 272_000, .price = .{ .input = 60_000_000, .output = 270_000_000, .cache_read = 60_000_000, .cache_write = 60_000_000 } } },
    .{ .provider = "openai", .id = "gpt-5.4-pro", .price = .{ .input = 30_000_000, .output = 180_000_000, .cache_read = 30_000_000, .cache_write = 30_000_000 }, .tier = .{ .above = 272_000, .price = .{ .input = 60_000_000, .output = 270_000_000, .cache_read = 60_000_000, .cache_write = 60_000_000 } } },
    .{ .provider = "openai", .id = "gpt-5.4-nano", .price = .{ .input = 200_000, .output = 1_250_000, .cache_read = 20_000, .cache_write = 200_000 } },
    .{ .provider = "openai", .id = "gpt-5.2-pro", .price = .{ .input = 21_000_000, .output = 168_000_000, .cache_read = 21_000_000, .cache_write = 21_000_000 } },
    .{ .provider = "openai", .id = "gpt-4.1", .price = .{ .input = 2_000_000, .output = 8_000_000, .cache_read = 500_000, .cache_write = 2_000_000 } },
};

pub fn find(provider: []const u8, id: []const u8) ?Entry {
    for (table) |e| if (std.mem.eql(u8, e.provider, provider) and std.mem.eql(u8, e.id, id)) return e;
    return null;
}

/// Cost of one usage record in millionths of a micro-dollar (10^12 to the dollar), or null
/// when the model has no price. Saturates instead of overflowing.
pub fn cost(model_ref: []const u8, u: chat.Usage) ?u64 {
    const ref = models.splitRef(model_ref) catch return null;
    return costOf(find(ref.provider, ref.model) orelse return null, u);
}

fn costOf(e: Entry, u: chat.Usage) u64 {
    const p = if (e.tier) |t| (if (u.input_tokens > t.above) t.price else e.price) else e.price;
    // `input_tokens` includes the cached ones.
    const uncached = u.input_tokens -| u.cache_read_tokens -| u.cache_write_tokens;
    return (uncached *| p.input) +| (u.cache_read_tokens *| p.cache_read) +|
        (u.cache_write_tokens *| p.cache_write) +| (u.output_tokens *| p.output);
}

test "R23: cached input, cache writes, the higher tier and saturation" {
    const e: Entry = .{ .provider = "p", .id = "m", .price = .{ .input = 10, .output = 100, .cache_read = 1, .cache_write = 20 }, .tier = .{ .above = 1000, .price = .{ .input = 11, .output = 101, .cache_read = 2, .cache_write = 21 } } };
    try std.testing.expectEqual(@as(u64, 0), costOf(e, .{}));
    try std.testing.expectEqual(@as(u64, 700 * 10 + 200 * 1 + 100 * 20 + 5 * 100), costOf(e, .{ .input_tokens = 1000, .cache_read_tokens = 200, .cache_write_tokens = 100, .output_tokens = 5 }));
    try std.testing.expectEqual(@as(u64, 1001 * 11 + 101), costOf(e, .{ .input_tokens = 1001, .output_tokens = 1 }));
    // Counts come from providers: more cached than input must not wrap.
    try std.testing.expectEqual(@as(u64, 9), costOf(e, .{ .input_tokens = 1, .cache_read_tokens = 9 }));
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), costOf(e, .{ .output_tokens = std.math.maxInt(u64) }));
}

test "R23: priced and unpriced references" {
    // 1M input and 1M output tokens of Sonnet 5.5, above no tier: $2 + $10.
    try std.testing.expectEqual(@as(u64, 12_000_000_000_000), cost("anthropic/claude-sonnet-5-5", .{ .input_tokens = 1_000_000, .output_tokens = 1_000_000 }).?);
    for ([_][]const u8{ "chatgpt/gpt-5.5", "copilot/gpt-5.5", "fake/m", "local/llama", "nope", "" }) |ref| try std.testing.expect(cost(ref, .{ .input_tokens = 1 }) == null);
}

test "every price belongs to a model in the table" {
    for (table) |e| {
        const known = for (models.table) |m| {
            if (std.mem.eql(u8, m.provider, e.provider) and std.mem.eql(u8, m.id, e.id)) break true;
        } else false;
        try std.testing.expect(known);
    }
}
