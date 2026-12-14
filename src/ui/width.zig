//! Display width and the units a cursor moves over. A unit is one shown character: a base with
//! its marks, an emoji with skin tone or joined emoji, or a pair of regional indicators (flag).
//! Units are as a terminal that knows clusters shows them; one that does not draws the parts of
//! an emoji side by side, so `max_joined` bounds how far the two can differ.
//! Expects the output of `shared.sanitize`: valid UTF-8 without control characters. Anything
//! else still gives a unit of at least one byte, so loops over text always end.
const std = @import("std");
const data = @import("width_data.zig");

/// Emoji that zero width joiners make into one unit: as many as the longest standard
/// sequences have (a family or a kiss, with skin tones). More start the next unit.
pub const max_joined = 4;

pub const Unit = struct {
    /// Bytes; 0 only at the end of the text.
    len: usize,
    /// Columns: 0, 1 or 2.
    cols: u2,
};

pub fn unitAt(text: []const u8, index: usize) Unit {
    if (index >= text.len) return .{ .len = 0, .cols = 0 };
    const first = decode(text, index);
    var end = index + first.len;
    var cols: u2 = columnsOf(first.cp);
    // The most common case, and it cannot be the base of anything but marks.
    if (first.cp < 0x80 and (end >= text.len or text[end] < 0x80)) return .{ .len = 1, .cols = cols };
    // Marks do not join a line break, tab or other control character.
    if (isControl(first.cp)) return .{ .len = first.len, .cols = 0 };
    if (isRegional(first.cp)) {
        const next = decode(text, end);
        if (next.len > 0 and isRegional(next.cp)) end += next.len;
        cols = 2;
    }
    var emoji: usize = @intFromBool(isPictographic(first.cp));
    var previous = first.cp;
    var joiners: usize = 0; // since the last emoji
    while (end < text.len) {
        const next = decode(text, end);
        if (inRanges(next.cp, &data.zero)) {
            if (next.cp == 0xfe0f and inRanges(first.cp, &data.variation_bases)) cols = 2;
            if (next.cp == 0x20e3 and isKeycapBase(first.cp)) cols = 2;
            joiners += @intFromBool(next.cp == 0x200d);
        } else if (isSkinTone(next.cp)) {
            // Only right after an emoji; any other is an emoji of its own.
            if (!isPictographic(previous)) break;
            cols = 2;
        } else {
            if (previous != 0x200d or joiners != 1 or emoji == 0 or emoji == max_joined or !isPictographic(next.cp)) break;
            emoji += 1;
            joiners = 0;
            cols = 2;
        }
        previous = next.cp;
        end += next.len;
    }
    return .{ .len = end - index, .cols = cols };
}

/// Where the unit that ends at `index` starts. Walks from the start of the line, because what
/// belongs together is only known from the left.
pub fn unitBefore(text: []const u8, index: usize) usize {
    if (index == 0) return 0;
    if (text[index - 1] == '\n') return index - 1;
    var at = if (std.mem.lastIndexOfScalar(u8, text[0..index], '\n')) |nl| nl + 1 else 0;
    while (true) {
        const next = at + unitAt(text, at).len;
        if (next >= index) return at;
        at = next;
    }
}

/// Columns of one line of text.
pub fn columns(text: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const unit = unitAt(text, i);
        n += unit.cols;
        i += unit.len;
    }
    return n;
}

/// The longest start of `text` that fits `max` columns.
pub fn prefix(text: []const u8, max: usize) []const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const unit = unitAt(text, i);
        if (n + unit.cols > max) break;
        n += unit.cols;
        i += unit.len;
    }
    return text[0..i];
}

/// The longest end of `text` that fits `max` columns.
pub fn suffix(text: []const u8, max: usize) []const u8 {
    var left = columns(text);
    var i: usize = 0;
    while (left > max) {
        const unit = unitAt(text, i);
        left -= unit.cols;
        i += unit.len;
    }
    return text[i..];
}

/// A character, or U+FFFD for a byte that does not start one.
pub const Decoded = struct { cp: u21, len: usize };

pub fn decode(text: []const u8, index: usize) Decoded {
    if (index >= text.len) return .{ .cp = 0, .len = 0 };
    const n = std.unicode.utf8ByteSequenceLength(text[index]) catch return .{ .cp = 0xfffd, .len = 1 };
    if (index + n > text.len) return .{ .cp = 0xfffd, .len = 1 };
    return .{ .cp = std.unicode.utf8Decode(text[index..][0..n]) catch return .{ .cp = 0xfffd, .len = 1 }, .len = n };
}

fn columnsOf(cp: u21) u2 {
    if (isControl(cp)) return 0;
    if (cp < 0x300) return 1;
    if (inRanges(cp, &data.zero)) return 0;
    return if (inRanges(cp, &data.wide)) 2 else 1;
}

fn isControl(cp: u21) bool {
    return cp < 0x20 or (cp >= 0x7f and cp < 0xa0);
}

fn isRegional(cp: u21) bool {
    return cp >= 0x1f1e6 and cp <= 0x1f1ff;
}

fn isKeycapBase(cp: u21) bool {
    return cp == '#' or cp == '*' or (cp >= '0' and cp <= '9');
}

fn isSkinTone(cp: u21) bool {
    return cp >= 0x1f3fb and cp <= 0x1f3ff;
}

pub fn isPictographic(cp: u21) bool {
    return cp >= 0xa9 and inRanges(cp, &data.pictographic);
}

/// No column of its own: it goes on the character before it.
pub fn isZero(cp: u21) bool {
    return cp >= 0x300 and inRanges(cp, &data.zero);
}

/// A letter, a digit or a mark, of any script.
pub fn isName(cp: u21) bool {
    return if (cp < 0x80) std.ascii.isAlphanumeric(@intCast(cp)) else inRanges(cp, &data.names);
}

fn inRanges(cp: u21, ranges: []const data.Range) bool {
    var lo: usize = 0;
    var hi: usize = ranges.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (cp < ranges[mid][0]) hi = mid else if (cp > ranges[mid][1]) lo = mid + 1 else return true;
    }
    return false;
}

const repeat = @import("fuzz_seed").repeat;

test "R6: one unit per shown character, with its columns" {
    const Case = struct { []const u8, u2 };
    for ([_]Case{
        .{ "a", 1 },
        .{ "é", 1 },
        .{ "e\u{301}", 1 },
        .{ "日", 2 },
        .{ "ｱ", 1 },
        .{ "한", 2 },
        .{ "\u{1112}\u{1161}\u{11ab}", 2 },
        .{ "😀", 2 },
        .{ "👍🏽", 2 },
        .{ "👩‍💻", 2 },
        .{ "👨‍👩‍👧‍👦", 2 },
        .{ "🇯🇵", 2 },
        .{ "❤️", 2 },
        .{ "❤", 1 },
        .{ "❤︎", 1 },
        .{ "1️⃣", 2 },
        .{ "🏳️‍🌈", 2 },
        .{ "ก็", 1 },
        .{ "✌🏽", 2 },
        .{ "🕵🏽‍♂️", 2 },
        .{ "👩🏽‍❤️‍💋‍👨🏿", 2 },
        .{ "🏴\u{e0067}\u{e0062}\u{e0065}\u{e006e}\u{e0067}\u{e007f}", 2 },
        .{ "\u{200b}", 0 },
        .{ "\u{301}", 0 },
    }) |c| {
        errdefer std.debug.print("unit: {s}\n", .{c[0]});
        try std.testing.expectEqual(Unit{ .len = c[0].len, .cols = c[1] }, unitAt(c[0], 0));
        // The same in front of other text.
        var buf: [64]u8 = undefined;
        const more = try std.fmt.bufPrint(&buf, "{s}x", .{c[0]});
        try std.testing.expectEqual(c[0].len, unitAt(more, 0).len);
    }
    // Two flags are two units; an odd regional indicator stands alone.
    try std.testing.expectEqual(@as(usize, 8), unitAt("🇯🇵🇩🇪", 0).len);
    try std.testing.expectEqual(@as(usize, 6), columns("🇯🇵🇩🇪🇯"));
}

test "R6: only emoji join over a zero width joiner, and only so many" {
    const Case = struct { text: []const u8, units: usize, cols: usize };
    for ([_]Case{
        .{ .text = "日\u{200d}本", .units = 2, .cols = 4 },
        .{ .text = "한\u{200d}국", .units = 2, .cols = 4 },
        .{ .text = "Ａ\u{200d}Ｂ", .units = 2, .cols = 4 },
        .{ .text = "か\u{200d}👩", .units = 2, .cols = 4 },
        .{ .text = "👩\u{200d}日", .units = 2, .cols = 4 },
        .{ .text = "🇯🇵\u{200d}🇩🇪", .units = 2, .cols = 4 },
        .{ .text = repeat("日\u{200d}", 100), .units = 100, .cols = 200 },
        // One skin tone, and only right after an emoji.
        .{ .text = "日🏽", .units = 2, .cols = 4 },
        .{ .text = "日🏽🏽🏽", .units = 4, .cols = 8 },
        .{ .text = "👩🏽🏽", .units = 2, .cols = 4 },
        .{ .text = "a🏽", .units = 2, .cols = 3 },
        // Four joined emoji are one unit, the fifth starts another.
        // One joiner joins, and marks may stand before it, but no second joiner.
        .{ .text = "👩\u{200d}\u{200d}👩", .units = 2, .cols = 4 },
        .{ .text = "👩\u{200d}\u{fe0f}\u{200d}👩", .units = 2, .cols = 4 },
        .{ .text = "👩🏽\u{fe0f}\u{200d}👩", .units = 1, .cols = 2 },
        .{ .text = "👩\u{200d}👩\u{200d}\u{200d}👩", .units = 2, .cols = 4 },
        .{ .text = repeat("👩\u{200d}", 4), .units = 1, .cols = 2 },
        .{ .text = repeat("👩\u{200d}", 5), .units = 2, .cols = 4 },
        .{ .text = repeat("👩\u{200d}", 100), .units = 25, .cols = 50 },
    }) |c| {
        errdefer std.debug.print("text: {s}\n", .{c.text});
        var units: usize = 0;
        var i: usize = 0;
        while (i < c.text.len) : (units += 1) i += unitAt(c.text, i).len;
        try std.testing.expectEqual(c.units, units);
        try std.testing.expectEqual(c.cols, columns(c.text));
    }
}

fn expectSameBoundaries(text: []const u8) !void {
    errdefer std.debug.print("text: {x}\n", .{text});
    var i: usize = 0;
    while (i < text.len) {
        const next = i + unitAt(text, i).len;
        try std.testing.expectEqual(i, unitBefore(text, next));
        i = next;
    }
}

test "unitBefore undoes unitAt, also over line breaks" {
    for ([_][]const u8{
        "a👩‍💻\ne\u{301}🇯🇵🇩🇪",
        "日\u{200d}本\u{200d}語",
        "👩🏽🏽✌🏽" ++ repeat("👩\u{200d}", 9),
        "\n\u{301}\n\n\u{200d}👩\t\u{fe0f}🏽",
    }) |text| try expectSameBoundaries(text);
    const parts = [_][]const u8{ "a", "\n", "\t", "日", "1", "❤", "👩", "🏽", "🇯", "\u{200d}", "\u{fe0f}", "\u{20e3}", "\u{301}", "\xff" };
    var prng: std.Random.DefaultPrng = .init(1);
    const r = prng.random();
    for (0..2000) |_| {
        var buf: [128]u8 = undefined;
        var n: usize = 0;
        for (0..r.uintLessThan(usize, 24)) |_| {
            const part = parts[r.uintLessThan(usize, parts.len)];
            @memcpy(buf[n..][0..part.len], part);
            n += part.len;
        }
        try expectSameBoundaries(buf[0..n]);
    }
}

test "prefix never splits a unit; broken bytes do not stop the loops" {
    try std.testing.expectEqualStrings("a", prefix("a日b", 2));
    try std.testing.expectEqualStrings("a日", prefix("a日b", 3));
    try std.testing.expectEqual(@as(usize, 3), columns("\xff\xe6\x97"));
}
