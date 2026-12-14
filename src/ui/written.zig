//! Text for a decision of the user: what a terminal would not show is written out (`\x1b`,
//! `\u{200b}`), and names are told apart from cx's own words.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const width = @import("width.zig");

/// `bytes` as `shared.sanitize.visible` gives them, and with every character written out that
/// shows as nothing or as a blank but is not U+0020: format characters, fillers, blanks, and
/// marks with no character before them. Joiners and variation selectors stay where they make an
/// emoji. Line breaks and tabs stay.
/// The result is `bytes` itself when nothing is written out: copy it to keep it longer.
pub fn text(arena: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    if (isPlain(bytes)) return bytes;
    const v = if (shared.sanitize.visibleLen(bytes) == bytes.len) bytes else try shared.sanitize.visible(arena, bytes);
    if (isPlain(v)) return v;
    // Measured first: the text can be large, and grow a lot.
    const len = write(v, null);
    if (len == v.len) return v;
    const out = try arena.alloc(u8, len);
    _ = write(v, out);
    return out;
}

/// Writes `v`, valid UTF-8, to `out` if there is one. Returns the length.
fn write(v: []const u8, out: ?[]u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    // Where the unit that `i` is in ends, and the character before `i` in it.
    var end: usize = 0;
    var before: u21 = 0;
    while (i < v.len) {
        // Plain text in one go, but for its last character, which may have marks.
        var plain = i;
        while (plain < v.len and v[plain] < 0x80) plain += 1;
        if (plain > i + 1) {
            if (out) |o| @memcpy(o[n..][0 .. plain - 1 - i], v[i .. plain - 1]);
            n += plain - 1 - i;
            i = plain - 1;
        }
        const c = width.decode(v, i);
        const keep = if (c.cp < 0x80)
            true
        else if (isInvisible(c.cp))
            i < end and joins(v[i + c.len .. end], c.cp, before)
        else
            i < end or !width.isZero(c.cp);
        var buf: [10]u8 = undefined;
        // What follows a character that is written out has nothing to go on any more.
        const shown = if (keep) v[i..][0..c.len] else std.fmt.bufPrint(&buf, "\\u{{{x}}}", .{c.cp}) catch unreachable;
        if (keep and i >= end) end = i + width.unitAt(v, i).len;
        if (!keep) end = i + c.len;
        if (out) |o| @memcpy(o[n..][0..shown.len], shown);
        n += shown.len;
        before = c.cp;
        i += c.len;
    }
    return n;
}

/// A path or key on one line: as it is when it has only letters, digits and marks of any script
/// and `/._-+@~%=,:#`; else quoted, with quotes, backslashes, line breaks and tabs escaped.
/// The result is `bytes` itself when it needs no quotes: copy it to keep it longer.
pub fn name(arena: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    const shown = try text(arena, bytes);
    var i: usize = 0;
    const simple = while (i < shown.len) {
        const c = width.decode(shown, i);
        if (!width.isName(c.cp) and (c.cp >= 0x80 or std.mem.indexOfScalar(u8, "/._-+@~%=,:#", @intCast(c.cp)) == null)) break false;
        i += c.len;
    } else shown.len > 0;
    if (simple) return shown;
    // Escaped first, so that a backslash in the name differs from one that is written here.
    var escaped: std.ArrayList(u8) = .empty;
    for (bytes) |b| switch (b) {
        '"', '\\' => try escaped.appendSlice(arena, &.{ '\\', b }),
        '\n' => try escaped.appendSlice(arena, "\\n"),
        '\t' => try escaped.appendSlice(arena, "\\t"),
        else => try escaped.append(arena, b),
    };
    return std.fmt.allocPrint(arena, "\"{s}\"", .{try text(arena, escaped.items)});
}

/// What an approval covers (`permissions.suggest.text`), on one line that can be read in one way
/// only: as it is, or, when something in it is written out, quoted as a whole like a `name`. The
/// text of an approval never starts with `"`.
pub fn oneWay(arena: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    const shown = try text(arena, bytes);
    const same = std.mem.eql(u8, shown, bytes) and std.mem.indexOfAny(u8, bytes, "\n\t") == null;
    return if (same) shown else name(arena, bytes);
}

fn isPlain(bytes: []const u8) bool {
    for (bytes) |b| if ((b < 0x20 and b != '\n' and b != '\t') or b >= 0x7f) return false;
    return true;
}

/// Whether the joiner or variation selector `cp` is part of an emoji. `rest`: what follows it
/// in its unit.
fn joins(rest: []const u8, cp: u21, before: u21) bool {
    const next = width.decode(rest, 0).cp;
    return switch (cp) {
        // `width.unitAt` joins only emoji, so what follows in the unit is one.
        0x200d => width.isPictographic(next),
        0xfe0e, 0xfe0f => width.isPictographic(before) or (cp == 0xfe0f and next == 0x20e3),
        else => false,
    };
}

/// Shows as nothing or as a blank: Default_Ignorable_Code_Point, other format characters
/// without a shape, fillers, and all blanks but U+0020.
fn isInvisible(cp: u21) bool {
    return switch (cp) {
        0xa0, 0xad, 0x34f, 0x61c, 0x115f, 0x1160, 0x1680, 0x17b4, 0x17b5, 0x180b...0x180f => true,
        0x2000...0x200f, 0x2028...0x202f, 0x205f...0x206f, 0x2800, 0x3000, 0x3164 => true,
        0xfe00...0xfe0f, 0xfeff, 0xffa0, 0xfff0...0xfffb => true,
        0x13430...0x1343f, 0x1bca0...0x1bca3, 0x1d159, 0x1d173...0x1d17a, 0xe0000...0xe0fff => true,
        else => false,
    };
}

// ---------------------------------------------------------------- tests

const repeat = @import("fuzz_seed").repeat;

test "R14: invisible characters are written out, ordinary text of any language stays" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const invisible = [_][2]u21{
        .{ 0xad, 0xad },     .{ 0x61c, 0x61c },   .{ 0x180e, 0x180e }, .{ 0x200b, 0x200f }, .{ 0x2060, 0x2064 },   .{ 0x206a, 0x206f },
        .{ 0xfeff, 0xfeff }, .{ 0xfff9, 0xfffb }, .{ 0x115f, 0x1160 }, .{ 0x3164, 0x3164 }, .{ 0xffa0, 0xffa0 },   .{ 0x2800, 0x2800 },
        .{ 0x2028, 0x2029 }, .{ 0xa0, 0xa0 },     .{ 0x1680, 0x1680 }, .{ 0x2000, 0x200a }, .{ 0x202f, 0x202f },   .{ 0x205f, 0x205f },
        .{ 0x3000, 0x3000 }, .{ 0xfe00, 0xfe0f }, .{ 0x300, 0x36f },   .{ 0x20e3, 0x20e3 }, .{ 0xe0000, 0xe0fff },
    };
    for (invisible) |r| for (r[0]..r[1] + 1) |cp| {
        // At the start, after a line break, and twice: never anything to go on.
        const in = try std.fmt.allocPrint(a, "{u}x\n{u}{u}", .{ @as(u21, @intCast(cp)), @as(u21, @intCast(cp)), @as(u21, @intCast(cp)) });
        const want = try std.fmt.allocPrint(a, "\\u{{{x}}}x\n\\u{{{x}}}\\u{{{x}}}", .{ cp, cp, cp });
        try std.testing.expectEqualStrings(want, try text(a, in));
    };
    for ([_][]const u8{
        "plain\tASCII\n",
        "e\u{301}\u{302} été ñ",
        "مرحبا بالعالم، مُحَمَّد",
        "हिन्दी में क्षत्रिय",
        "ภาษาไทย ก็ น้ำ",
        "한국어 \u{1112}\u{1161}\u{11ab}",
        "日本語、ｱ",
        "שָׁלוֹם",
        "Tiếng Việt",
        "தமிழ்",
        "👩‍💻👨‍👩‍👧‍👦🏳️‍🌈❤️❤︎",
        "1️⃣🇯🇵👍🏽🕵🏽‍♂️",
        "👩🏽‍❤️‍💋‍👨🏿",
    }) |t| try std.testing.expectEqualStrings(t, try text(a, t));
    for ([_][2][]const u8{
        .{ "a\u{200d}b", "a\\u{200d}b" },
        .{ "👩\u{200d}", "👩\\u{200d}" },
        .{ "👩\u{200d}x", "👩\\u{200d}x" },
        .{ "👩\u{200b}\u{200d}👩", "👩\\u{200b}\\u{200d}👩" },
        .{ "日\u{200d}👩", "日\\u{200d}👩" },
        .{ "1\u{fe0f}", "1\\u{fe0f}" },
        .{ "❤\u{fe0f}\u{fe0f}", "❤\u{fe0f}\\u{fe0f}" },
        .{ "a\u{200b}\u{301}", "a\\u{200b}\\u{301}" },
        .{ "می\u{200c}خواهم", "می\\u{200c}خواهم" },
        .{ "क्\u{200d}ष", "क्\\u{200d}ष" },
        .{ "\x1b\u{301}\xff", "\\x1b\u{301}\\xff" },
        .{ "🏴\u{e0067}\u{e007f}", "🏴\\u{e0067}\\u{e007f}" },
    }) |c| try std.testing.expectEqualStrings(c[1], try text(a, c[0]));
}

test "R14: whatever the bytes, every character of the result has columns or goes on one that has" {
    const parts = [_][]const u8{ "a", " ", "\n", "\t", "1", "日", "❤", "👩", "🏽", "🇯", "\u{200d}", "\u{fe0f}", "\u{fe0e}", "\u{20e3}", "\u{301}", "\u{200b}", "\u{3164}", "\u{1161}", "\u{e0041}", "\xff", "\x1b" };
    var prng: std.Random.DefaultPrng = .init(3);
    const r = prng.random();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (0..20_000) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        var in: std.ArrayList(u8) = .empty;
        for (0..r.uintLessThan(usize, 12)) |_| try in.appendSlice(a, parts[r.uintLessThan(usize, parts.len)]);
        const out = try text(a, in.items);
        errdefer std.debug.print("in: {x}\nout: {s}\n", .{ in.items, out });
        // Nothing is left to write out, and nothing was lost.
        try std.testing.expectEqualStrings(out, try text(a, out));
        var i: usize = 0;
        while (i < out.len) {
            const unit = width.unitAt(out, i);
            if (out[i] != '\n' and out[i] != '\t') try std.testing.expect(unit.cols > 0);
            i += unit.len;
        }
        var back: std.ArrayList(u8) = .empty;
        i = 0;
        while (i < out.len) {
            if (std.mem.startsWith(u8, out[i..], "\\u{")) {
                const close = std.mem.indexOfScalarPos(u8, out, i, '}').?;
                try back.print(a, "{u}", .{try std.fmt.parseInt(u21, out[i + 3 .. close], 16)});
                i = close + 1;
            } else if (std.mem.startsWith(u8, out[i..], "\\x")) {
                try back.append(a, try std.fmt.parseInt(u8, out[i + 2 ..][0..2], 16));
                i += 4;
            } else {
                try back.append(a, out[i]);
                i += 1;
            }
        }
        try std.testing.expectEqualStrings(in.items, back.items);
    }
}

test "R14: the line of an approval is as it is, or quoted as a whole, and never the same for two" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{
        .{ "touch 'a b' …", "touch 'a b' …" },
        .{ "touch '\\x1b'", "touch '\\x1b'" },
        .{ "touch '\x1b'", "\"touch '\\x1b'\"" },
        .{ "touch '\x1b\\x1b'", "\"touch '\\x1b\\\\x1b'\"" },
        .{ "touch 'a\nb'", "\"touch 'a\\nb'\"" },
        .{ "touch 'a\tb'", "\"touch 'a\\tb'\"" },
        .{ "touch '\u{202e}\u{200b}'", "\"touch '\\u{202e}\\u{200b}'\"" },
    }) |c| try std.testing.expectEqualStrings(c[1], try oneWay(arena.allocator(), c[0]));
}

test "long runs of invisible characters take time in proportion" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const n = 1 << 17;
    const out = try text(arena.allocator(), "a" ++ repeat("\u{200b}", n) ++ "👩" ++ repeat("\u{301}", n));
    try std.testing.expectEqual(1 + n * 8 + 4 + n * 2, out.len);
}
