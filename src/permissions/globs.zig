//! Whether a word of a command with glob characters and a pattern of a rule can name the same
//! path. The disk is not asked, so the answer is only "perhaps" or "no".
const std = @import("std");

const max_parts = 64;
const max_tokens = 256;

/// The paths that a word stands for: `tail` has the first glob character in its first part.
pub const Word = struct {
    folder: []const u8,
    tail: []const u8,
    /// The program shows what is in a folder that it gets.
    lists: bool = false,
};

/// What a rule names: `body` has no slash around it.
pub const Pattern = struct {
    base: []const u8,
    body: []const u8,
    /// Else `body` is one name, at any depth below `base`.
    anchored: bool,
    only_folders: bool,
};

const Part = struct { text: []const u8, literal: bool };

/// Whether a path of `w`, or a folder above it, can match `p`. In doubt true.
pub fn mayMatch(w: Word, p: Pattern) bool {
    var g_buf: [max_parts]Part = undefined;
    var p_buf: [max_parts]Part = undefined;
    var g: std.ArrayList(Part) = .initBuffer(&g_buf);
    var q: std.ArrayList(Part) = .initBuffer(&p_buf);
    if (!add(&g, w.folder, true) or !add(&g, w.tail, false) or !add(&q, p.base, true)) return true;
    const depth = q.items.len;
    if (!p.anchored) q.appendBounded(.{ .text = "**", .literal = false }) catch return true;
    if (!add(&q, p.body, false)) return true;
    const n = g.items.len;
    const m = q.items.len;
    var reached: [max_parts + 1][max_parts + 1]bool = @splat(@splat(false));
    reached[0][0] = true;
    for (0..n + 1) |i| for (0..m + 1) |j| {
        if (!reached[i][j]) continue;
        if (j == m) {
            // `*` and `other/*` are for files: that one of them is a folder `gen` does not matter.
            // In the project itself it does for a program that looks into folders. After `g*/` comes
            // a name that is not known.
            if (i == n and !std.mem.endsWith(u8, w.tail, "/") and n > depth + @intFromBool(w.lists) and p.only_folders and !p.anchored and !literal(g.items[n - 1])) continue;
            return true;
        }
        const any_p = stars(q.items[j]);
        if (any_p) reached[i][j + 1] = true;
        if (i == n) continue;
        const any_g = stars(g.items[i]);
        if (any_g) reached[i + 1][j] = true;
        if (any_p) reached[i + 1][j] = true;
        // A shell does not go into folders with a dot at the start.
        if (any_g and q.items[j].text[0] != '.') reached[i][j + 1] = true;
        if (!any_p and !any_g and same(g.items[i], q.items[j])) reached[i + 1][j + 1] = true;
    };
    return false;
}

/// False when there are too many.
fn add(list: *std.ArrayList(Part), text: []const u8, is_literal: bool) bool {
    var it = std.mem.tokenizeScalar(u8, text, '/');
    while (it.next()) |t| {
        if (std.mem.eql(u8, t, ".")) continue;
        if (std.mem.eql(u8, t, "..")) {
            _ = list.pop();
            continue;
        }
        list.appendBounded(.{ .text = t, .literal = is_literal }) catch return false;
    }
    return true;
}

fn literal(p: Part) bool {
    return p.literal or std.mem.indexOfAny(u8, p.text, "*?[\\") == null;
}

/// Any number of folders.
fn stars(p: Part) bool {
    return !p.literal and std.mem.eql(u8, p.text, "**");
}

const Token = union(enum) { char: u8, one, many };

fn tokens(p: Part, buf: *[max_tokens]Token) ?[]const Token {
    var out: std.ArrayList(Token) = .initBuffer(buf);
    var i: usize = 0;
    while (i < p.text.len) : (i += 1) {
        const c = p.text[i];
        var t: Token = .{ .char = c };
        if (!p.literal) switch (c) {
            '*' => t = .many,
            '?' => t = .one,
            '[' => if (std.mem.indexOfScalarPos(u8, p.text, @min(i + 2, p.text.len), ']')) |end| {
                t = .one;
                i = end;
            },
            '\\' => if (i + 1 < p.text.len) {
                i += 1;
                t = .{ .char = p.text[i] };
            },
            else => {},
        };
        out.appendBounded(t) catch return null;
    }
    return out.items;
}

/// Whether one name can match both. A shell's `*` at the start matches no name with a dot there.
fn same(word: Part, pattern: Part) bool {
    if (literal(word) and literal(pattern)) return std.mem.eql(u8, word.text, pattern.text);
    var a_buf: [max_tokens]Token = undefined;
    var b_buf: [max_tokens]Token = undefined;
    const a = tokens(word, &a_buf) orelse return true;
    const b = tokens(pattern, &b_buf) orelse return true;
    if (a.len > 0 and b.len > 0 and a[0] != .char and b[0] == .char and b[0].char == '.') return false;
    // Which starts of `b` can be what the start of `a` matches.
    var row: [max_tokens + 1]bool = @splat(false);
    row[0] = true;
    for (0..a.len + 1) |i| {
        var next: [max_tokens + 1]bool = @splat(false);
        for (0..b.len + 1) |j| {
            if (!row[j]) continue;
            if (i == a.len and j == b.len) return true;
            if (j < b.len and b[j] == .many) row[j + 1] = true;
            if (i == a.len) continue;
            if (a[i] == .many) {
                next[j] = true;
                if (j < b.len) row[j + 1] = true;
            } else if (j < b.len) switch (b[j]) {
                .many => next[j] = true,
                .one => next[j + 1] = true,
                .char => |c| if (a[i] == .one or a[i].char == c) {
                    next[j + 1] = true;
                },
            };
        }
        row = next;
    }
    return false;
}

test "R21: what a word with glob characters can be" {
    const C = struct { []const u8, []const u8, bool };
    for ([_]C{
        .{ "*", "gen", true },        .{ "*.zig", "gen", false },              .{ "*.zig", ".env", false }, .{ "*", ".env", false },     .{ ".e*", ".env", true }, .{ "?env", ".env", false },
        .{ "g?n", "gen", true },      .{ "g[a-f]n", "gen", true },             .{ "g*x", "gen", false },    .{ "*.key", "a.key", true }, .{ "*", "*.key", true },  .{ "a*", "*.key", true },
        .{ "*.zig", "*.key", false }, .{ "a*b", "*x*", true },                 .{ "gen", "g*", true },      .{ "[", "[", true },         .{ "a[", "a?", true },    .{ "x*", "\\*x", false },
        .{ "**", "a", true },         .{ "*a*a*a*b", "aaaaaaaaaaaac", false }, .{ "", "*", true },          .{ "?", "", false },
    }) |c| {
        errdefer std.debug.print("{s} {s}\n", .{ c[0], c[1] });
        try std.testing.expectEqual(c[2], same(.{ .text = c[0], .literal = false }, .{ .text = c[1], .literal = false }));
    }
    const P = struct { []const u8, []const u8, []const u8, bool };
    for ([_]P{
        .{ "/p", "*", "gen/b", false },       .{ "/p", "*/b", "gen/b", true },         .{ "/p", "*/c", "gen/b", false },    .{ "/p/gen", "*", "gen/b", true },    .{ "/p/src", "*", "gen/b", false },
        .{ "/", "*/gen/b", "gen/b", true },   .{ "/", "*/*", "gen/b", false },         .{ "/p", "*", "a/**/k", false },     .{ "/p/a", "*/x/k", "a/**/k", true }, .{ "/p", "**/k", "a/b/k", true },
        .{ "/p", "**/*.c", ".x/a.c", false }, .{ "/p", "x*/../gen/b", "gen/b", true }, .{ "/p", "*/b/c/d", "gen/b", true },
    }) |c| {
        errdefer std.debug.print("{s} {s} {s}\n", .{ c[0], c[1], c[2] });
        try std.testing.expectEqual(c[3], mayMatch(.{ .folder = c[0], .tail = c[1] }, .{ .base = "/p", .body = c[2], .anchored = true, .only_folders = false }));
    }
    const name: Pattern = .{ .base = "/p", .body = "gen", .anchored = false, .only_folders = true };
    try std.testing.expect(!mayMatch(.{ .folder = "/p", .tail = "*" }, name));
    try std.testing.expect(mayMatch(.{ .folder = "/p", .tail = "*", .lists = true }, name));
    try std.testing.expect(!mayMatch(.{ .folder = "/p/a", .tail = "*", .lists = true }, name));
    try std.testing.expect(mayMatch(.{ .folder = "/p", .tail = "**" }, name));
    for ([_][]const u8{ "/p", "/p/a" }) |f| try std.testing.expect(mayMatch(.{ .folder = f, .tail = "g*/" }, name));
    try std.testing.expect(mayMatch(.{ .folder = "/p/a", .tail = "*/b" }, name));
    try std.testing.expect(!mayMatch(.{ .folder = "/p/a", .tail = "*" }, name));
    try std.testing.expect(!mayMatch(.{ .folder = "/q", .tail = "*/b" }, name));
}
