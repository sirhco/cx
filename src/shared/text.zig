// Ported from vercel-labs/fx src/core/shared/text_utils.zig (Apache-2.0).
const std = @import("std");

/// Returns `text` repeated `count` times as a comptime string literal.
/// (Zig 0.17.1 has no `**` operator; this replaces it.)
pub inline fn repeat(comptime text: []const u8, comptime count: usize) *const [text.len * count:0]u8 {
    return comptime blk: {
        const units: [count][text.len]u8 = @splat(text[0..text.len].*);
        var bytes: [text.len * count:0]u8 = @splat(0);
        @memcpy(bytes[0 .. text.len * count], @as(*const [text.len * count]u8, @ptrCast(&units)));
        const final = bytes;
        break :blk &final;
    };
}

test "repeat builds long comptime strings" {
    try std.testing.expectEqual(@as(usize, 70 * 1024), repeat("y", 70 * 1024).len);
    try std.testing.expectEqualStrings("ababab", repeat("ab", 3));
}
