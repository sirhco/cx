//! Encodes inline fuzz seeds the way std.testing.Smith reads a first `slice`:
//! a little-endian u32 length followed by the bytes.
const std = @import("std");

pub fn slice(comptime bytes: []const u8) []const u8 {
    return comptime blk: {
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, bytes.len, .little);
        const out = len ++ bytes[0..bytes.len].*;
        break :blk &out;
    };
}

pub fn slices(comptime seeds: anytype) [seeds.len][]const u8 {
    return comptime blk: {
        var out: [seeds.len][]const u8 = undefined;
        for (&out, 0..) |*o, i| o.* = slice(seeds[i]);
        break :blk out;
    };
}

/// `text` `n` times, for seeds and tests that need long input.
pub fn repeat(comptime text: []const u8, comptime n: usize) *const [text.len * n]u8 {
    return comptime blk: {
        const all: [n][text.len]u8 = @splat(text[0..text.len].*);
        break :blk @ptrCast(&all);
    };
}

test "repeat" {
    try std.testing.expectEqualStrings("ababab", repeat("ab", 3));
}

test "slice prefixes the little-endian length" {
    const s = slice("abc");
    try std.testing.expectEqualSlices(u8, &.{ 3, 0, 0, 0, 'a', 'b', 'c' }, s);
}
