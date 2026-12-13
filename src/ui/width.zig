//! Display width and the units a cursor moves over. A unit is one shown character: a base with
//! its marks, an emoji with modifier or joined emoji, or a pair of regional indicators (flag).
//! Expects the output of `shared.sanitize`: valid UTF-8 without control characters. Anything
//! else still gives a unit of at least one byte, so loops over text always end.
const std = @import("std");
const data = @import("width_data.zig");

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
    if (isRegional(first.cp)) {
        const next = decode(text, end);
        if (next.len > 0 and isRegional(next.cp)) end += next.len;
        cols = 2;
    }
    var joined = false;
    while (end < text.len) {
        const next = decode(text, end);
        if (next.cp == 0xfe0f) {
            if (inRanges(first.cp, &data.variation_bases)) cols = 2;
        } else if (next.cp == 0x20e3) {
            cols = if (isKeycapBase(first.cp)) 2 else cols;
        } else if (next.cp >= 0x1f3fb and next.cp <= 0x1f3ff) {
            if (cols != 2) break; // a modifier alone is an emoji of its own
        } else if (joined) {
            if (!isEmojiLike(next.cp)) break;
            cols = 2;
        } else if (!inRanges(next.cp, &data.zero)) break;
        joined = next.cp == 0x200d and isEmojiLike(first.cp);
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

const Decoded = struct { cp: u21, len: usize };

fn decode(text: []const u8, index: usize) Decoded {
    if (index >= text.len) return .{ .cp = 0, .len = 0 };
    const n = std.unicode.utf8ByteSequenceLength(text[index]) catch return .{ .cp = 0xfffd, .len = 1 };
    if (index + n > text.len) return .{ .cp = 0xfffd, .len = 1 };
    return .{ .cp = std.unicode.utf8Decode(text[index..][0..n]) catch return .{ .cp = 0xfffd, .len = 1 }, .len = n };
}

fn columnsOf(cp: u21) u2 {
    if (cp < 0x20 or (cp >= 0x7f and cp < 0xa0)) return 0;
    if (cp < 0x300) return 1;
    if (inRanges(cp, &data.zero)) return 0;
    return if (inRanges(cp, &data.wide)) 2 else 1;
}

fn isRegional(cp: u21) bool {
    return cp >= 0x1f1e6 and cp <= 0x1f1ff;
}

fn isKeycapBase(cp: u21) bool {
    return cp == '#' or cp == '*' or (cp >= '0' and cp <= '9');
}

fn isEmojiLike(cp: u21) bool {
    return cp >= 0x2190 and (inRanges(cp, &data.wide) or inRanges(cp, &data.variation_bases));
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

test "unitBefore undoes unitAt, also over a line break" {
    const text = "a👩‍💻\ne\u{301}🇯🇵🇩🇪";
    var starts: [16]usize = undefined;
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) : (n += 1) {
        starts[n] = i;
        i += unitAt(text, i).len;
    }
    while (n > 0) {
        n -= 1;
        i = unitBefore(text, i);
        try std.testing.expectEqual(starts[n], i);
    }
}

test "prefix never splits a unit; broken bytes do not stop the loops" {
    try std.testing.expectEqualStrings("a", prefix("a日b", 2));
    try std.testing.expectEqualStrings("a日", prefix("a日b", 3));
    try std.testing.expectEqual(@as(usize, 3), columns("\xff\xe6\x97"));
}
