const std = @import("std");
const shared = @import("../shared/shared.zig");

const model_table = @import("model_table.zig");

pub const Model = model_table.Model;
/// Built-in table (`model_table.zig`); updated only by releases.
pub const table = model_table.table;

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

/// ML R14: `google-cloud/<m>` (in `a`) for `vertex/<m>`, else `ref` itself (may alias it).
pub const canonicalRef = shared.model_ref.canonicalRef;

test "lookup known and unknown models; splitRef" {
    try std.testing.expect(lookup("anthropic", "claude-sonnet-5-5").context_window >= 200000);
    try std.testing.expectEqual(@as(u32, 128000), lookup("x", "y").context_window);
    const r = try splitRef("google-cloud/gemini-2.5-pro");
    try std.testing.expectEqualStrings("google-cloud", r.provider);
    try std.testing.expectEqualStrings("gemini-2.5-pro", r.model);
    try std.testing.expectError(error.InvalidModelRef, splitRef("nope"));
}
