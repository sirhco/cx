const std = @import("std");

pub const Model = struct { provider: []const u8, id: []const u8, context_window: u32, max_output: u32, reasoning: bool = false };

/// Built-in table; updated only by releases (spec Global Constraints). Unknown models use `default`.
pub const table = [_]Model{
    .{ .provider = "anthropic", .id = "claude-opus-5-5", .context_window = 200_000, .max_output = 32_000, .reasoning = true },
    .{ .provider = "anthropic", .id = "claude-sonnet-5-5", .context_window = 200_000, .max_output = 64_000, .reasoning = true },
    .{ .provider = "anthropic", .id = "claude-haiku-5-5", .context_window = 200_000, .max_output = 32_000 },
    .{ .provider = "google-cloud", .id = "gemini-2.5-pro", .context_window = 1_048_576, .max_output = 65_536, .reasoning = true },
    .{ .provider = "google-cloud", .id = "gemini-2.5-flash", .context_window = 1_048_576, .max_output = 65_536, .reasoning = true },
};

pub fn lookup(provider: []const u8, id: []const u8) Model {
    for (table) |m| if (std.mem.eql(u8, m.provider, provider) and std.mem.eql(u8, m.id, id)) return m;
    return .{ .provider = provider, .id = id, .context_window = 128_000, .max_output = 8_192 };
}

pub const Ref = struct { provider: []const u8, model: []const u8 };
pub fn splitRef(ref: []const u8) !Ref {
    const slash = std.mem.indexOfScalar(u8, ref, '/') orelse return error.InvalidModelRef;
    if (slash == 0 or slash + 1 == ref.len) return error.InvalidModelRef;
    return .{ .provider = ref[0..slash], .model = ref[slash + 1 ..] };
}

test "lookup known and unknown models; splitRef" {
    try std.testing.expect(lookup("anthropic", "claude-sonnet-5-5").context_window >= 200000);
    try std.testing.expectEqual(@as(u32, 128000), lookup("x", "y").context_window);
    const r = try splitRef("google-cloud/gemini-2.5-pro");
    try std.testing.expectEqualStrings("google-cloud", r.provider);
    try std.testing.expectEqualStrings("gemini-2.5-pro", r.model);
    try std.testing.expectError(error.InvalidModelRef, splitRef("nope"));
}
