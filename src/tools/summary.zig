//! LA R1, R2: the short counts a tool's card shows (`+42 −7`, `120 lines`, `exit 0`). Every
//! summary is made here from numbers and fixed words, never from a file, a command's output, a
//! URL or the model's text. It goes to the terminal only: never to the model, never to the
//! session log.
const std = @import("std");
const tool = @import("tool.zig");

/// `1 line`, `<n> lines`.
pub fn lines(arena: std.mem.Allocator, n: usize) error{OutOfMemory}![]const u8 {
    return plural(arena, n, "line", "lines");
}

/// `1 <one>`, else `<n> <many>`. The words are fixed at compile time.
pub fn plural(arena: std.mem.Allocator, n: usize, comptime one: []const u8, comptime many: []const u8) error{OutOfMemory}![]const u8 {
    if (n == 1) return "1 " ++ one;
    return std.fmt.allocPrint(arena, "{d} " ++ many, .{n});
}

/// `+<added> −<removed>`, the minus is U+2212.
pub fn addedRemoved(arena: std.mem.Allocator, added: u32, removed: u32) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "+{d} \u{2212}{d}", .{ added, removed });
}

/// `950 B`; whole kilobytes of 1000 bytes from 1000 B (`34 KB`); megabytes with one decimal
/// from 1,000,000 B (`1.2 MB`).
pub fn size(arena: std.mem.Allocator, bytes: u64) error{OutOfMemory}![]const u8 {
    if (bytes < 1000) return std.fmt.allocPrint(arena, "{d} B", .{bytes});
    if (bytes < 1_000_000) return std.fmt.allocPrint(arena, "{d} KB", .{bytes / 1000});
    const tenths = bytes / 100_000;
    return std.fmt.allocPrint(arena, "{d}.{d} MB", .{ tenths / 10, tenths % 10 });
}

/// `s` cut to at most `tool.max_summary_bytes`, never inside a UTF-8 sequence.
pub fn cut(s: []const u8) []const u8 {
    if (s.len <= tool.max_summary_bytes) return s;
    var n: usize = tool.max_summary_bytes;
    while (n > 0 and s[n] & 0xC0 == 0x80) n -= 1;
    return s[0..n];
}

const T = std.testing;

test "LA R2: the summary helpers write counts, plurals and sizes" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try T.expectEqualStrings("1 line", try lines(a, 1));
    try T.expectEqualStrings("0 lines", try lines(a, 0));
    try T.expectEqualStrings("120 lines", try lines(a, 120));
    try T.expectEqualStrings("1 file", try plural(a, 1, "file", "files"));
    try T.expectEqualStrings("3 files", try plural(a, 3, "file", "files"));
    try T.expectEqualStrings("+42 \u{2212}7", try addedRemoved(a, 42, 7));
    try T.expectEqualStrings("+0 \u{2212}0", try addedRemoved(a, 0, 0));
    for ([_]struct { u64, []const u8 }{
        .{ 0, "0 B" },            .{ 950, "950 B" },        .{ 999, "999 B" },
        .{ 1000, "1 KB" },        .{ 34_500, "34 KB" },     .{ 999_999, "999 KB" },
        .{ 1_000_000, "1.0 MB" }, .{ 1_234_567, "1.2 MB" }, .{ 10_500_000, "10.5 MB" },
    }) |c| try T.expectEqualStrings(c[1], try size(a, c[0]));
}

test "LA R1: a summary is cut to 64 bytes, never inside a character" {
    // 3 bytes, then 30 three-byte characters: 93 bytes.
    var long: [93]u8 = undefined;
    @memcpy(long[0..3], "+1 ");
    for (0..30) |k| @memcpy(long[3 + k * 3 ..][0..3], "\u{2212}");
    const c = cut(&long);
    try T.expect(std.unicode.utf8ValidateSlice(c));
    // 3 + 20 × 3; one more character would make 66.
    try T.expectEqual(@as(usize, 63), c.len);
    try T.expectEqualStrings("short", cut("short"));
    try T.expectEqual(@as(usize, 64), cut(&@as([70]u8, @splat('x'))).len);
}
