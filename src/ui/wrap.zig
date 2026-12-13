//! Lays styled text out in rows of at most `width` columns. Breaks at spaces, or inside a word
//! that is longer than a row. A line break starts a new row; a tab fills up to the next multiple
//! of 4 columns. A character wider than a whole row becomes `?`.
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

/// Always at least one row. Rows point into `spans` and `arena`.
pub fn wrap(arena: std.mem.Allocator, spans: []const Span, opts: Options) ![]const Row {
    const width = @max(opts.width, 1);
    var b: Builder = .{ .arena = arena, .opts = opts, .width = width, .first_cols = prefixColumns(opts.first, width), .rest_cols = prefixColumns(opts.rest, width) };
    try b.startRow(true);
    for (spans) |s| {
        var i: usize = 0;
        while (i < s.text.len) {
            if (s.text[i] == '\n') {
                try b.endRow();
                try b.startRow(false);
                i += 1;
                continue;
            }
            if (s.text[i] == '\t') {
                const n = @min(tab_columns - (b.cols - b.prefix_cols) % tab_columns, b.room());
                try b.put("    "[0..n], s.style, n, true);
                i += 1;
                continue;
            }
            const unit = width_mod.unitAt(s.text, i);
            const text = s.text[i..][0..unit.len];
            i += unit.len;
            if (unit.cols > b.room()) try b.put("?", s.style, 1, false) else try b.put(text, s.style, unit.cols, text[0] == ' ');
        }
    }
    try b.endRow();
    return b.rows.items;
}

/// `text`, one line, with its tabs as spaces, as `wrap` would show them.
pub fn expandTabs(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '\t') == null) return arena.dupe(u8, text);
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
        const unit = width_mod.unitAt(text, i);
        try out.appendSlice(arena, text[i..][0..unit.len]);
        cols += unit.cols;
        i += unit.len;
    }
    return out.items;
}

/// 0 for a prefix that leaves less than half of the row: it is dropped.
fn prefixColumns(prefix: []const Span, width: usize) usize {
    var n: usize = 0;
    for (prefix) |p| n += width_mod.columns(p.text);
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

test "R6: no row is wider than asked, and no character is lost" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "日本語 e\u{301}e\u{301} 👩‍💻👨‍👩‍👧‍👦 🇯🇵🇩🇪 averyveryverylongword\tx ❤️ 1️⃣ end of it 한국어";
    for ([_][]const u8{ text, "a" ++ text }) |t| for (1..200) |w| for ([_]@FieldType(Options, "mode"){ .words, .exact }) |mode| {
        const rows = try wrap(a, &.{ .{ .text = t[0..10] }, .{ .text = t[10..], .style = .{ .bold = true } } }, .{ .width = w, .mode = mode, .rest = &.{.{ .text = "> " }} });
        var marks: usize = 0;
        for (rows) |r| {
            var cols: usize = 0;
            for (r.spans) |s| {
                cols += width_mod.columns(s.text);
                marks += std.mem.count(u8, s.text, "e\u{301}");
            }
            try std.testing.expectEqual(r.cols, cols);
            try std.testing.expect(cols <= w);
        }
        try std.testing.expectEqual(@as(usize, 2), marks);
        _ = arena.reset(.retain_capacity);
    };
}
