//! Lays styled text out in rows of at most `width` columns. Breaks at spaces, or inside a word
//! that is longer than a row. A line break starts a new row; a tab fills up to the next multiple
//! of 4 columns. A character wider than a whole row becomes `?`.
//!
//! What a terminal shows as one character (`width.Unit`) is kept together also when the spans
//! split it, in the style it starts with. Marks and joiners without a character before them
//! (after a line break, tab or prefix) are left out, or they would change what they land on.
const std = @import("std");
const width_mod = @import("width.zig");
const style = @import("style.zig");
const Span = style.Span;

pub const Row = struct { spans: []const Span, cols: usize };

pub const Options = struct {
    width: usize,
    /// In front of the first row and of every other row. Dropped when wider than half a row.
    first: []const Span = &.{},
    rest: []const Span = &.{},
    /// `exact` breaks only where a row is full and keeps every space: code, commands, diffs.
    mode: enum { words, exact } = .words,
};

pub const tab_columns = 4;

/// Always at least one row. Rows point into `opts`, `spans` and `arena`.
pub fn wrap(arena: std.mem.Allocator, spans: []const Span, opts: Options) ![]const Row {
    return (try wrapSome(arena, spans, opts, std.math.maxInt(usize))).rows;
}

pub const Some = struct {
    rows: []const Row,
    /// Rows that were only counted.
    more: usize,
};

/// The first `max` rows. `max` is for the mode `exact`, where rows can be counted without
/// laying them out.
pub fn wrapSome(arena: std.mem.Allocator, spans: []const Span, opts: Options, max: usize) !Some {
    std.debug.assert(opts.mode == .exact or max == std.math.maxInt(usize));
    const width = @max(opts.width, 1);
    var b: Builder = .{
        .arena = arena,
        .opts = opts,
        .width = width,
        .first_cols = try prefixColumns(arena, opts.first, width),
        .rest_cols = try prefixColumns(arena, opts.rest, width),
    };
    const text = try joined(arena, spans);
    if (max == 0) return .{ .rows = &.{}, .more = b.count(text, b.first_cols, b.first_cols) };
    try b.startRow(true);
    var i: usize = 0;
    // The span that `i` is in, and where it ends in `text`.
    var span: usize = 0;
    var span_end: usize = if (spans.len > 0) spans[0].text.len else 0;
    while (i < text.len) {
        while (i >= span_end) {
            span += 1;
            span_end += spans[span].text.len;
        }
        const s = spans[span].style;
        if (text[i] == '\n') {
            try b.endRow();
            i += 1;
            if (b.rows.items.len == max) return .{ .rows = b.rows.items, .more = b.count(text[i..], b.rest_cols, b.rest_cols) };
            try b.startRow(false);
            continue;
        }
        if (text[i] == '\t') {
            var n = @min(tab_columns - (b.cols - b.prefix_cols) % tab_columns, b.room());
            // Only in the mode `exact` does it go to the next row. Here it ends the row, or the
            // next word would stick to the one before.
            if (opts.mode == .words and b.cols < width) n = @min(n, width - b.cols);
            if (b.cols + n > width and b.rows.items.len + 1 == max) break;
            try b.put("    "[0..n], s, n, true);
            i += 1;
            continue;
        }
        const unit = width_mod.unitAt(text, i);
        const shown = text[i..][0..unit.len];
        if (b.cols + @min(unit.cols, b.room()) > width and unit.cols > 0 and b.rows.items.len + 1 == max) break;
        i += unit.len;
        if (unit.cols == 0) continue;
        if (unit.cols > b.room()) try b.put("?", s, 1, false) else try b.put(shown, s, unit.cols, shown[0] == ' ');
    }
    try b.endRow();
    return .{ .rows = b.rows.items, .more = b.count(text[i..], b.prefix_cols, b.cols) - 1 };
}

pub const Columns = struct {
    /// What every row has for text, at least.
    room: usize,
    /// What the first row and every other one have.
    first: usize,
    later: usize,
    /// Already used in the first row, and in the row after each line break.
    taken: usize = 0,
    line: usize = 0,
};

/// How many rows `text` has in the mode `exact`, without laying it out, and how many columns of
/// the last one it takes.
pub fn countRows(text: []const u8, c: Columns) struct { rows: usize, taken: usize } {
    var rows: usize = 1;
    // The columns of this row for text, and how many are taken.
    var all = c.first;
    var taken = c.taken;
    var i: usize = 0;
    while (i < text.len) {
        // Plain text in one go; its last character may have marks after it.
        var end = i;
        while (end < text.len and text[end] >= 0x20 and text[end] < 0x7f) end += 1;
        if (end < text.len and text[end] >= 0x80 and end > i) end -= 1;
        if (end > i) {
            const n = end - i;
            i = end;
            if (n <= all - taken) {
                taken += n;
                continue;
            }
            const left = n - (all - taken);
            all = c.later;
            const full = (left - 1) / all;
            rows += 1 + full;
            taken = left - full * all;
            continue;
        }
        var cols: usize = undefined;
        if (text[i] == '\n') {
            rows += 1;
            all = c.later;
            taken = c.line;
            i += 1;
            continue;
        } else if (text[i] == '\t') {
            cols = @min(tab_columns - taken % tab_columns, c.room);
            i += 1;
        } else {
            const unit = width_mod.unitAt(text, i);
            cols = if (unit.cols > c.room) 1 else unit.cols;
            i += unit.len;
        }
        if (taken + cols > all) {
            rows += 1;
            all = c.later;
            taken = 0;
        }
        taken += cols;
    }
    return .{ .rows = rows, .taken = taken };
}

/// The text of all spans in one piece, so that units are found across their borders.
fn joined(arena: std.mem.Allocator, spans: []const Span) ![]const u8 {
    if (spans.len == 1) return spans[0].text;
    var len: usize = 0;
    for (spans) |s| len += s.text.len;
    var all: std.ArrayList(u8) = try .initCapacity(arena, len);
    for (spans) |s| all.appendSliceAssumeCapacity(s.text);
    return all.items;
}

/// `text` with its tabs as spaces, as `wrap` would show them.
pub fn expandTabs(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var cols: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == '\t') {
            const n = tab_columns - cols % tab_columns;
            try out.appendSlice(arena, "    "[0..n]);
            cols += n;
            i += 1;
            continue;
        }
        if (text[i] == '\n') {
            try out.append(arena, '\n');
            cols = 0;
            i += 1;
            continue;
        }
        const unit = width_mod.unitAt(text, i);
        if (unit.cols > 0) try out.appendSlice(arena, text[i..][0..unit.len]);
        cols += unit.cols;
        i += unit.len;
    }
    return out.items;
}

/// 0 for a prefix that leaves less than half of the row: it is dropped.
fn prefixColumns(arena: std.mem.Allocator, prefix: []const Span, width: usize) !usize {
    const n = width_mod.columns(try joined(arena, prefix));
    return if (n * 2 <= width) n else 0;
}

const Builder = struct {
    arena: std.mem.Allocator,
    opts: Options,
    width: usize,
    first_cols: usize,
    rest_cols: usize,
    rows: std.ArrayList(Row) = .empty,
    row: std.ArrayList(Span) = .empty,
    cols: usize = 0,
    prefix_cols: usize = 0,
    prefix_spans: usize = 0,
    /// Where the row can be broken: after this many spans, the last of them cut to `break_len`
    /// bytes. 0 spans: nowhere.
    break_spans: usize = 0,
    break_len: usize = 0,
    break_cols: usize = 0,

    /// Columns that every row has for text.
    fn room(b: *const Builder) usize {
        return b.width - @max(b.first_cols, b.rest_cols);
    }

    /// The rows of `text` when it goes on at `cols` in a row with `prefix` columns in front.
    fn count(b: *const Builder, text: []const u8, prefix: usize, cols: usize) usize {
        return countRows(text, .{ .room = b.room(), .first = b.width - prefix, .later = b.width - b.rest_cols, .taken = cols - prefix }).rows;
    }

    fn startRow(b: *Builder, first: bool) !void {
        b.row = .empty;
        b.break_spans = 0;
        b.cols = if (first) b.first_cols else b.rest_cols;
        b.prefix_cols = b.cols;
        if (b.cols > 0) try b.row.appendSlice(b.arena, if (first) b.opts.first else b.opts.rest);
        b.prefix_spans = b.row.items.len;
    }

    fn endRow(b: *Builder) !void {
        try b.rows.append(b.arena, .{ .spans = b.row.items, .cols = b.cols });
    }

    fn put(b: *Builder, text: []const u8, s: style.Style, cols: usize, space: bool) !void {
        if (b.cols + cols > b.width) {
            if (space and b.opts.mode == .words) {
                // The break takes the place of the space.
                return b.mark(true);
            }
            try b.breakRow(cols);
        }
        // Nothing but the text of one span can be joined without copying.
        if (b.row.items.len > b.prefix_spans) {
            const last = &b.row.items[b.row.items.len - 1];
            if (last.style.eql(s) and last.text.ptr + last.text.len == text.ptr) {
                last.text.len += text.len;
                b.cols += cols;
                return b.mark(space);
            }
        }
        try b.row.append(b.arena, .{ .text = text, .style = s });
        b.cols += cols;
        b.mark(space);
    }

    fn mark(b: *Builder, space: bool) void {
        if (!space or b.opts.mode == .exact) return;
        b.break_spans = b.row.items.len;
        b.break_len = if (b.break_spans == 0) 0 else b.row.items[b.break_spans - 1].text.len;
        b.break_cols = b.cols;
    }

    /// Ends the row at its last space and moves the word after it to a new row, where `next`
    /// more columns must fit. Without such a space, or for a word longer than a row, ends it here.
    fn breakRow(b: *Builder, next: usize) !void {
        const whole = b.break_spans <= b.prefix_spans or b.rest_cols + (b.cols - b.break_cols) + next > b.width;
        const at = if (whole) b.row.items.len else b.break_spans;
        var tail: std.ArrayList(Span) = .empty;
        if (!whole) {
            const last = &b.row.items[at - 1];
            if (last.text.len > b.break_len) try tail.append(b.arena, .{ .text = last.text[b.break_len..], .style = last.style });
            last.text.len = b.break_len;
        }
        try tail.appendSlice(b.arena, b.row.items[at..]);
        const tail_cols = if (whole) 0 else b.cols - b.break_cols;
        if (!whole) {
            b.row.items.len = at;
            b.cols = b.break_cols;
        }
        try b.endRow();
        try b.startRow(false);
        try b.row.appendSlice(b.arena, tail.items);
        b.cols += tail_cols;
    }
};

// ---------------------------------------------------------------- tests

const repeat = @import("fuzz_seed").repeat;

fn expectRows(want: []const []const u8, text: []const u8, opts: Options) !void {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const rows = try wrap(arena.allocator(), &.{.{ .text = text }}, opts);
    var got: std.Io.Writer.Allocating = .init(arena.allocator());
    for (rows) |r| {
        for (r.spans) |s| try got.writer.writeAll(s.text);
        try got.writer.writeByte('|');
    }
    var wanted: std.Io.Writer.Allocating = .init(arena.allocator());
    for (want) |r| try wanted.writer.print("{s}|", .{r});
    try std.testing.expectEqualStrings(wanted.written(), got.written());
}

test "breaks at spaces, inside long words, at line breaks" {
    try expectRows(&.{""}, "", .{ .width = 5 });
    try expectRows(&.{ "one ", "two ", "three" }, "one two three", .{ .width = 5 });
    try expectRows(&.{ "abcde", "fgh i" }, "abcdefgh i", .{ .width = 5 });
    try expectRows(&.{ "ab ", "cdefg", "hij" }, "ab cdefghij", .{ .width = 5 });
    try expectRows(&.{ "abcde", "f" }, "abcde f", .{ .width = 5 });
    try expectRows(&.{ "a", "", "b" }, "a\n\nb", .{ .width = 5 });
    try expectRows(&.{ "a b", " c" }, "a b c", .{ .width = 3, .mode = .exact });
}

test "prefixes, tabs and wide characters" {
    try expectRows(&.{ "- one ", "  two" }, "one two", .{ .width = 6, .first = &.{.{ .text = "- " }}, .rest = &.{.{ .text = "  " }} });
    try expectRows(&.{ "a   b", "    c" }, "a\tb\n\tc", .{ .width = 8 });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("日本    x   y", try expandTabs(arena.allocator(), "日本\tx\ty"));
    try expectRows(&.{ "日本", "語" }, "日本語", .{ .width = 5 });
    try expectRows(&.{ "?", "a" }, "日a", .{ .width = 1 });
    // Later rows have less room than the first: the long word breaks where it is.
    try expectRows(&.{ "a bcd", "> efg", "> h" }, "a bcdefgh", .{ .width = 5, .rest = &.{.{ .text = "> " }} });
    // A prefix that leaves too little room goes.
    try expectRows(&.{ "abc", "d" }, "abcd", .{ .width = 3, .first = &.{.{ .text = "> " }}, .rest = &.{.{ .text = "> " }} });
}

/// What a row is on screen: the width of its whole text, not of each span.
fn shownColumns(arena: std.mem.Allocator, row: Row) !usize {
    var all: std.ArrayList(u8) = .empty;
    for (row.spans) |s| try all.appendSlice(arena, s.text);
    return width_mod.columns(all.items);
}

/// `text` with every character in a span and style of its own.
fn splitSpans(arena: std.mem.Allocator, text: []const u8) ![]const Span {
    var spans: std.ArrayList(Span) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const n = try std.unicode.utf8ByteSequenceLength(text[i]);
        try spans.append(arena, .{ .text = text[i..][0..n], .style = .{ .bold = spans.items.len % 2 == 1 } });
        i += n;
    }
    return spans.items;
}

test "expandTabs shows what wrap shows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "", "ab", "a\tb", "\u{301}a\t\u{fe0f}b", "\u{20e3}x", "日\t❤️\ty" }) |text| {
        const rows = try wrap(a, &.{.{ .text = text }}, .{ .width = 40 });
        try std.testing.expectEqual(@as(usize, 1), rows.len);
        var all: std.ArrayList(u8) = .empty;
        for (rows[0].spans) |s| try all.appendSlice(a, s.text);
        try std.testing.expectEqualStrings(all.items, try expandTabs(a, text));
    }
}

/// `rows`, joined by line breaks, has all of `text` that is not blank, in order, and still
/// something between any two words.
fn expectSameText(text: []const u8, rows: []const u8) !void {
    var i: usize = 0;
    var r: usize = 0;
    while (i < text.len) {
        const word = std.mem.indexOfAnyPos(u8, text, i, " \t") orelse text.len;
        for (text[i..word]) |b| {
            while (r < rows.len and rows[r] == '\n') r += 1; // a word over two rows
            try std.testing.expect(r < rows.len);
            try std.testing.expectEqual(b, rows[r]);
            r += 1;
        }
        i = std.mem.indexOfNonePos(u8, text, word, " \t") orelse text.len;
        if (i == text.len) break;
        const next = std.mem.indexOfNonePos(u8, rows, r, " \n") orelse rows.len;
        try std.testing.expect(next > r);
        r = next;
    }
    try std.testing.expectEqual(null, std.mem.indexOfNonePos(u8, rows, r, " \n"));
}

test "R6: no row is wider than asked, and no character is lost" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "日本語 e\u{301}e\u{301} 👩‍💻👨‍👩‍👧‍👦 🇯🇵🇩🇪 averyveryverylongword\tx ❤️ 1️⃣ ✌🏽 日\u{200d}本 end of it 한국어";
    for ([_][]const u8{ text, "a" ++ text, "aaaaa\tb cc\tdddd\te\t\tff 日本\tg" }) |t| for (1..120) |w| for ([_]@FieldType(Options, "mode"){ .words, .exact }) |mode| for ([_]bool{ false, true }) |split| {
        const spans: []const Span = if (split) try splitSpans(a, t) else &.{ .{ .text = t[0..10] }, .{ .text = t[10..], .style = .{ .bold = true } } };
        const rows = try wrap(a, spans, .{ .width = w, .mode = mode, .rest = &.{.{ .text = "> " }} });
        var marks: usize = 0;
        var shown: std.ArrayList(u8) = .empty;
        for (rows, 0..) |r, n| {
            var all: std.ArrayList(u8) = .empty;
            for (r.spans) |s| try all.appendSlice(a, s.text);
            const prefixed = n > 0 and std.mem.eql(u8, r.spans[0].text, "> ");
            try shown.print(a, "{s}{s}", .{ if (n > 0) "\n" else "", all.items[if (prefixed) 2 else 0..] });
            marks += std.mem.count(u8, all.items, "e\u{301}");
            try std.testing.expectEqual(r.cols, width_mod.columns(all.items));
            try std.testing.expect(r.cols <= w);
        }
        try std.testing.expectEqual(@as(usize, std.mem.count(u8, t, "e\u{301}")), marks);
        errdefer std.debug.print("width {d}, {t}:\n{s}\n", .{ w, mode, shown.items });
        if (w > 1) try expectSameText(t, shown.items); // else wide ones are `?`
        _ = arena.reset(.retain_capacity);
    };
}

test "R6: characters that meet in a row are measured together" {
    const bold: style.Style = .{ .bold = true };
    const Case = struct { spans: []const Span, width: usize, first: []const Span = &.{}, want: []const usize };
    for ([_]Case{
        // A style change inside a keycap, an emoji, a joined emoji and a flag.
        .{ .spans = &.{ .{ .text = "aa1" }, .{ .text = "\u{20e3}", .style = bold } }, .width = 3, .want = &.{ 2, 2 } },
        .{ .spans = &.{ .{ .text = "aa❤" }, .{ .text = "\u{fe0f}", .style = bold } }, .width = 3, .want = &.{ 2, 2 } },
        .{ .spans = &.{ .{ .text = "👩\u{200d}" }, .{ .text = "💻", .style = bold } }, .width = 5, .want = &.{2} },
        .{ .spans = &.{ .{ .text = "👩" }, .{ .text = "\u{200d}💻", .style = bold } }, .width = 5, .want = &.{2} },
        .{ .spans = &.{ .{ .text = "🇯" }, .{ .text = "🇵", .style = bold } }, .width = 5, .want = &.{2} },
        .{ .spans = &.{ .{ .text = "日\u{200d}" }, .{ .text = "本", .style = bold } }, .width = 3, .want = &.{ 2, 2 } },
        // A tab or space without room goes, and what is after it must not join what was before.
        .{ .spans = &.{.{ .text = "aa❤\t\u{fe0f}" }}, .width = 3, .want = &.{3} },
        .{ .spans = &.{.{ .text = "aa1\t\u{20e3}" }}, .width = 3, .want = &.{3} },
        .{ .spans = &.{ .{ .text = "aa1 " }, .{ .text = "\u{20e3}", .style = bold } }, .width = 3, .want = &.{3} },
        // The prefix does not join the text, and its own spans are measured together.
        .{ .spans = &.{.{ .text = "\u{20e3}ab" }}, .width = 3, .first = &.{.{ .text = "1" }}, .want = &.{3} },
        .{ .spans = &.{.{ .text = "ab" }}, .width = 4, .first = &.{ .{ .text = "1" }, .{ .text = "\u{20e3}", .style = bold } }, .want = &.{4} },
        // Wide text with joiners.
        .{ .spans = &.{.{ .text = repeat("日\u{200d}", 100) }}, .width = 79, .want = &.{ 78, 78, 44 } },
    }, 0..) |c, n| {
        errdefer std.debug.print("case {d}\n", .{n});
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const rows = try wrap(arena.allocator(), c.spans, .{ .width = c.width, .first = c.first });
        for (rows, 0..) |r, i| {
            const shown = try shownColumns(arena.allocator(), r);
            errdefer std.debug.print("row {d}: cols {d}, shown {d}\n", .{ i, r.cols, shown });
            try std.testing.expect(i < c.want.len);
            try std.testing.expectEqual(c.want[i], r.cols);
            try std.testing.expectEqual(c.want[i], shown);
        }
        try std.testing.expectEqual(c.want.len, rows.len);
    }
}

test "R6: rows of hostile text are as wide as they say" {
    const parts = [_][]const u8{ "a", "b", " ", " ", "日", "\t", "\n", "❤", "👩", "💻", "🇯", "🇵", "1", "🏽", "\u{fe0f}", "\u{200d}", "\u{20e3}", "\u{301}" };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(1);
    const r = prng.random();
    for (0..5000) |_| {
        var text: std.ArrayList(u8) = .empty;
        for (0..r.uintLessThan(usize, 40)) |_| try text.appendSlice(a, parts[r.uintLessThan(usize, parts.len)]);
        const w = r.intRangeAtMost(usize, 1, 14);
        const one = [_]Span{.{ .text = text.items }};
        const rows = try wrap(a, if (r.boolean()) &one else try splitSpans(a, text.items), .{
            .width = w,
            .mode = if (r.boolean()) .words else .exact,
            .first = &.{.{ .text = "- " }},
            .rest = &.{.{ .text = "> " }},
        });
        for (rows) |row| {
            errdefer std.debug.print("width {d}: {x}\n", .{ w, text.items });
            try std.testing.expectEqual(row.cols, try shownColumns(a, row));
            try std.testing.expect(row.cols <= w);
        }
        _ = arena.reset(.retain_capacity);
    }
}

test "rows after the limit are counted as they would be laid out" {
    const parts = [_][]const u8{ "a", "bcd efg", " ", "\n", "\t", "日", "👩", "\u{200d}", "\u{301}", "1\u{fe0f}\u{20e3}", "1", "\xff" };
    var prng: std.Random.DefaultPrng = .init(9);
    const r = prng.random();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (0..20_000) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        var text: std.ArrayList(u8) = .empty;
        for (0..r.uintLessThan(usize, 30)) |_| try text.appendSlice(a, parts[r.uintLessThan(usize, parts.len)]);
        const prefixes = [_][]const Span{ &.{}, &.{.{ .text = "> " }}, &.{.{ .text = "12345" }} };
        const opts: Options = .{
            .width = r.intRangeAtMost(usize, 1, 14),
            .first = prefixes[r.uintLessThan(usize, 3)],
            .rest = prefixes[r.uintLessThan(usize, 3)],
            .mode = .exact,
        };
        errdefer std.debug.print("text: {x}\nwidth: {d}\n", .{ text.items, opts.width });
        const all = try wrap(a, &.{.{ .text = text.items }}, opts);
        for (0..4) |max| {
            const some = try wrapSome(a, &.{.{ .text = text.items }}, opts, max);
            try std.testing.expectEqual(@min(max, all.len), some.rows.len);
            try std.testing.expectEqual(all.len - some.rows.len, some.more);
            for (all[0..some.rows.len], some.rows) |x, y| try std.testing.expectEqual(x.cols, y.cols);
        }
    }
}
