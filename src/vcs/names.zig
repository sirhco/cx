//! M3b R28: worktree names, made from text that a user or a model gave. Only `a-z`, `0-9` and
//! `-`, at most 40 characters, never starting or ending with `-`.
const std = @import("std");

/// R35: the longest name.
pub const max_len = 40;
/// R35: `<n>`, then `<n>-2` to `<n>-50`.
pub const max_tries = 50;
/// The name of an empty request.
pub const fallback = "task";

/// R28: ASCII letters lowercased, every other character outside `a-z0-9-` turned into `-`, runs
/// of `-` joined, `-` trimmed at both ends, cut to 40 characters and trimmed again; `task` when
/// nothing is left. In `buf`, or static.
pub fn sanitize(buf: *[max_len]u8, requested: []const u8) []const u8 {
    var n: usize = 0;
    var dash = false;
    for (requested) |c| {
        const m: u8 = if (std.ascii.isAlphanumeric(c)) std.ascii.toLower(c) else '-';
        if (m == '-') {
            // Only between two characters: never at the start, and at the end only if one follows.
            dash = n > 0;
            continue;
        }
        if (dash) {
            if (n + 1 >= max_len) break;
            buf[n] = '-';
            n += 1;
            dash = false;
        }
        if (n == max_len) break;
        buf[n] = m;
        n += 1;
    }
    return if (n == 0) fallback else buf[0..n];
}

/// R28: the `i`th name to try for `base` (a `sanitize` result): `base` itself for 1, else
/// `base` cut so that `-<i>` fits within 40 characters, without a `-` before the suffix's.
pub fn candidate(buf: *[max_len]u8, base: []const u8, i: u32) []const u8 {
    if (i <= 1) {
        @memcpy(buf[0..base.len], base);
        return buf[0..base.len];
    }
    var suffix_buf: [12]u8 = undefined;
    const suffix = std.fmt.bufPrint(&suffix_buf, "-{d}", .{i}) catch unreachable;
    const keep = std.mem.trimEnd(u8, base[0..@min(base.len, max_len - suffix.len)], "-");
    @memcpy(buf[0..keep.len], keep);
    @memcpy(buf[keep.len..][0..suffix.len], suffix);
    return buf[0 .. keep.len + suffix.len];
}

/// Whether `name` could be one of R28's: 1 to 40 of `a-z0-9-`, without `-` at either end or two
/// `-` in a row (`sanitize` joins runs, and `candidate` drops a `-` before its suffix's).
pub fn valid(name: []const u8) bool {
    if (name.len == 0 or name.len > max_len or name[0] == '-' or name[name.len - 1] == '-') return false;
    if (std.mem.indexOf(u8, name, "--") != null) return false;
    for (name) |c| switch (c) {
        'a'...'z', '0'...'9', '-' => {},
        else => return false,
    };
    return true;
}

const repeat = @import("fuzz_seed").repeat;

test "M3b R28: names" {
    var buf: [max_len]u8 = undefined;
    for ([_][2][]const u8{
        .{ "Fix Auth!!", "fix-auth" },
        .{ "  --Hello__World--  ", "hello-world" },
        .{ "", "task" },
        .{ "!!!", "task" },
        .{ "Ünïcode", "n-code" },
        .{ "a/../b", "a-b" },
        .{ repeat("a", 41), repeat("a", 40) },
        .{ repeat("a", 39) ++ " b", repeat("a", 39) },
        .{ repeat("a", 38) ++ " b", repeat("a", 38) ++ "-b" },
    }) |c| try std.testing.expectEqualStrings(c[1], sanitize(&buf, c[0]));
}

test "M3b R28, R35: the suffix series stays within 40 characters" {
    var buf: [max_len]u8 = undefined;
    try std.testing.expectEqualStrings("fix-auth", candidate(&buf, "fix-auth", 1));
    try std.testing.expectEqualStrings("fix-auth-2", candidate(&buf, "fix-auth", 2));
    try std.testing.expectEqualStrings("fix-auth-50", candidate(&buf, "fix-auth", max_tries));
    try std.testing.expectEqualStrings(repeat("a", 37) ++ "-50", candidate(&buf, repeat("a", 40), 50));
    // A cut that ends in `-` drops it.
    try std.testing.expectEqualStrings(repeat("a", 36) ++ "-12", candidate(&buf, repeat("a", 36) ++ "-bcd", 12));
    try std.testing.expectEqual(@as(u32, 50), max_tries);
}

test "M3b R28: valid names" {
    for ([_][]const u8{ "x", "fix-auth", "x-50", repeat("a", 40) }) |n| try std.testing.expect(valid(n));
    for ([_][]const u8{ "", "-x", "x-", "X", "a b", "a/b", "..", "a--b", "x--2", repeat("a", 41) }) |n| try std.testing.expect(!valid(n));
}
