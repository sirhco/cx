//! Markdown to rows, while it arrives.
//!
//! `Stream` works on whole lines, so its result does not depend on how the text was cut. A
//! block is finished when a line shows that it is: a blank line, the start of another block, or
//! the end of a table. Code is finished line by line. Takes sanitized text.
//!
//! Not shown, besides the marks themselves: the words after an opening code fence, the title of
//! a link, and an address that is the same as its link's text. What does not parse is shown as
//! it was written.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const bp = @import("block_parse.zig");
const highlight = @import("highlight.zig");
const style = @import("style.zig");
const width_mod = @import("width.zig");
const wrap_mod = @import("wrap.zig");
const Row = wrap_mod.Row;
const Span = style.Span;
const Style = style.Style;

/// A block that grows over this is ended, and so is a line.
pub const max_block_bytes = 64 << 10;
/// Quotes in quotes, and emphasis in emphasis, beyond this are shown as text.
const max_depth = 8;

/// Columns that a list item is indented at most.
const max_indent = 12;

const faint: Style = .{ .fg = .gray };
const code_style: Style = .{ .fg = .cyan };

const Kind = enum { none, paragraph, item, quote, table_head, table, code, heading, rule };

pub const Stream = struct {
    gpa: std.mem.Allocator,
    /// The open block's lines, each with its `\n`, then the line that is not complete yet.
    buf: std.ArrayList(u8) = .empty,
    line_start: usize = 0,
    /// Where the open block's last complete line starts: the line after it can make it the
    /// head of a table.
    last_line: usize = 0,
    /// Up to here the open line has no `\n`.
    searched: usize = 0,
    kind: Kind = .none,
    /// The block finished last, to decide on the space before the next.
    previous: Kind = .none,
    blank_before: bool = false,
    /// Indented blocks belong to a list item, until a block without indent.
    in_list: bool = false,
    /// The open table goes on after its first rows were finished for their size.
    table_part: bool = false,
    fence: bp.CodeFence = undefined,
    lang: ?*const highlight.Lang = null,
    code_state: highlight.State = .none,
    depth: usize = 0,

    const Out = struct { arena: std.mem.Allocator, width: usize, rows: *std.ArrayList(Row) };

    pub fn init(gpa: std.mem.Allocator) Stream {
        return .{ .gpa = gpa };
    }
    pub fn deinit(s: *Stream) void {
        s.buf.deinit(s.gpa);
    }

    /// Drops the open block and starts over.
    pub fn reset(s: *Stream) void {
        s.buf.clearRetainingCapacity();
        s.* = .{ .gpa = s.gpa, .buf = s.buf, .depth = s.depth };
    }

    /// Adds `text` and appends the rows of every block that is now finished. The rows live in
    /// `arena` and have at most `width` columns.
    pub fn feed(s: *Stream, arena: std.mem.Allocator, text: []const u8, width: usize, rows: *std.ArrayList(Row)) std.mem.Allocator.Error!void {
        const out: Out = .{ .arena = arena, .width = width, .rows = rows };
        var left = text;
        while (left.len > 0) {
            // No more than one line's limit at a time, so that the cut below is always the same.
            const room = max_block_bytes + 1 - (s.buf.items.len - s.line_start);
            const n = @min(left.len, room);
            try s.buf.appendSlice(s.gpa, left[0..n]);
            left = left[n..];
            try s.lines(out);
        }
    }

    /// The text is complete: the open block is finished as it is.
    pub fn finish(s: *Stream, arena: std.mem.Allocator, width: usize, rows: *std.ArrayList(Row)) std.mem.Allocator.Error!void {
        const out: Out = .{ .arena = arena, .width = width, .rows = rows };
        if (s.buf.items.len > s.line_start) {
            try s.buf.append(s.gpa, '\n');
            try s.lines(out);
        }
        try s.end(out);
        s.reset();
    }

    /// The open block as it looks so far.
    pub fn open(s: *const Stream, arena: std.mem.Allocator, width: usize) ![]const Row {
        var rows: std.ArrayList(Row) = .empty;
        if (s.buf.items.len == 0) return rows.items;
        var copy = s.*;
        copy.gpa = arena;
        copy.buf = try s.buf.clone(arena);
        try copy.finish(arena, width, &rows);
        return rows.items;
    }

    /// Handles every complete line of `buf`.
    fn lines(s: *Stream, out: Out) !void {
        while (true) {
            const from = @max(s.searched, s.line_start);
            const nl = std.mem.indexOfScalarPos(u8, s.buf.items, from, '\n') orelse {
                s.searched = s.buf.items.len;
                if (s.buf.items.len - s.line_start <= max_block_bytes) return;
                // Too long for one line: end it at a character.
                var cut = s.line_start + max_block_bytes;
                while (s.buf.items[cut] & 0xc0 == 0x80) cut -= 1;
                try s.buf.insert(s.gpa, cut, '\n');
                s.searched = cut;
                continue;
            };
            try s.line(out, nl);
            s.searched = s.line_start;
        }
    }

    /// The line from `line_start` to the `\n` at `nl` is complete. Afterwards `buf` starts with
    /// the open block, and `line_start` is after it.
    fn line(s: *Stream, out: Out, nl: usize) !void {
        const l = s.buf.items[s.line_start..nl];
        if (s.kind == .code) {
            if (bp.closesCodeFence(l, s.fence)) {
                s.previous = .code;
                s.kind = .none;
            } else try s.codeLine(out, bp.stripFenceIndent(l, s.fence.indent));
            return s.drop(nl + 1);
        }
        const line_len = nl + 1 - s.line_start;
        if (s.headOfTable(l)) |head| {
            try s.endBefore(out, head);
            s.kind = .table;
            return s.keep(out, line_len);
        }
        const starts = s.startOf(l);
        const goes_on = switch (s.kind) {
            .paragraph, .item, .table_head => starts == .paragraph or starts == .table_head,
            .quote => starts == .quote,
            .table => starts == .table_head,
            else => false,
        };
        if (goes_on) {
            if (s.kind == .table_head) s.kind = .paragraph;
            return s.keep(out, line_len);
        }
        if (s.kind != .none) try s.end(out); // `buf` now starts with this line
        const this = s.buf.items[0 .. line_len - 1];
        if (starts != .none) s.in_list = starts == .item or (s.in_list and bp.indentOf(this) > 0);
        switch (starts) {
            .none => s.blank_before = true,
            .code => {
                try s.space(out, .code);
                s.openFence(this, 0);
            },
            .heading, .rule => {
                s.kind = starts;
                s.line_start = line_len;
                return s.end(out);
            },
            .item => if (fenceInItem(this)) |at| {
                try s.markerRow(out, this[0..at]);
                s.openFence(this, at);
            } else {
                s.kind = .item;
                return s.keep(out, line_len);
            },
            else => {
                s.kind = starts;
                return s.keep(out, line_len);
            },
        }
        s.drop(line_len);
    }

    /// The line at `line_start` is part of the open block.
    fn keep(s: *Stream, out: Out, line_len: usize) !void {
        s.last_line = s.line_start;
        s.line_start += line_len;
        if (s.line_start < max_block_bytes) return;
        const table_goes_on = s.kind == .table;
        try s.end(out);
        if (table_goes_on) {
            s.kind = .table;
            s.table_part = true;
        }
    }

    /// Where the head of a table starts in `buf`, if `l` is the line under one.
    fn headOfTable(s: *const Stream, l: []const u8) ?usize {
        if (!bp.isSeparatorLine(l)) return null;
        if (s.kind == .table_head) return 0;
        if (s.kind != .paragraph and s.kind != .item) return null;
        const last: []const u8 = s.buf.items[s.last_line .. s.line_start - 1];
        var head = last;
        if (s.kind == .item and s.last_line == 0) head = itemText(bp.parseListItem(last).?);
        if (s.startOf(head) != .table_head or countCells(head) != countCells(l)) return null;
        return s.last_line + (last.len - head.len);
    }

    /// Finishes what the open block has before `at`, which is in its last line.
    fn endBefore(s: *Stream, out: Out, at: usize) !void {
        if (at == 0) return;
        if (at == s.last_line) {
            try s.endAt(out, at);
            s.in_list = s.in_list and bp.indentOf(s.buf.items[0..s.line_start]) > 0;
        } else {
            try s.markerRow(out, s.buf.items[0..at]);
            s.dropStart(at);
        }
    }

    /// The start of a list item whose text is a block of its own. That follows without space.
    fn markerRow(s: *Stream, out: Out, text: []const u8) !void {
        try s.space(out, .item);
        try item(out, try out.arena.dupe(u8, text));
        s.previous = .none;
    }

    /// Where the fence starts in a list item, or in items inside it, that has nothing before it.
    fn fenceInItem(l: []const u8) ?usize {
        var rest = l;
        for (0..max_depth) |_| {
            rest = itemText(bp.parseListItem(rest) orelse return null);
            if (bp.parseCodeFence(rest) != null) return l.len - rest.len;
        }
        return null;
    }

    /// The code block whose fence is at `at` of `l`.
    fn openFence(s: *Stream, l: []const u8, at: usize) void {
        s.fence = bp.parseCodeFence(l[at..]).?;
        s.lang = highlight.find(bp.codeFenceLanguage(l[at..], s.fence));
        // A task's box is not part of the indent that the lines after it have.
        const box: usize = if (at >= 4 and bp.parseTask(l[at - 4 ..]) != null) 4 else 0;
        s.fence.indent += bp.columnAt(l, at - box);
        s.code_state = .none;
        s.kind = .code;
    }

    fn startOf(s: *const Stream, l: []const u8) Kind {
        if (bp.isBlank(l)) return .none;
        if (bp.parseCodeFence(l) != null) return .code;
        if (bp.parseHeader(l) != null) return .heading;
        if (bp.isHorizontalRule(l)) return .rule;
        if (bp.parseListItem(l) != null) return .item;
        if (s.depth < max_depth and bp.stripQuote(l) != null) return .quote;
        if (bp.isPipeLine(l)) return .table_head;
        return .paragraph;
    }

    fn drop(s: *Stream, n: usize) void {
        s.buf.replaceRangeAssumeCapacity(0, n, "");
        s.line_start = 0;
        s.last_line = 0;
    }

    /// Like `drop`, for a part of the open block.
    fn dropStart(s: *Stream, n: usize) void {
        const left = s.line_start - n;
        s.drop(n);
        s.line_start = left;
    }

    /// Renders the open block and removes it from `buf`.
    fn end(s: *Stream, out: Out) !void {
        try s.endAt(out, s.line_start);
        s.kind = .none;
        s.table_part = false;
    }

    /// Renders the first `n` bytes of the open block, whole lines, and removes them from `buf`.
    fn endAt(s: *Stream, out: Out, n: usize) !void {
        // Nothing is left of a table that was just cut for its size.
        if (n == 0 or s.kind == .none or s.kind == .code) return s.dropStart(n);
        const text = try out.arena.dupe(u8, std.mem.trimEnd(u8, s.buf.items[0..n], "\n"));
        s.dropStart(n);
        if (!s.table_part) try s.space(out, s.kind);
        try s.render(out, s.kind, text);
        s.previous = s.kind;
    }

    /// One empty row between blocks, but none between list items that follow each other.
    fn space(s: *Stream, out: Out, kind: Kind) !void {
        const tight = !s.blank_before and s.previous != .heading and kind != .heading and
            s.previous != .code and kind != .code and s.previous != .table and kind != .table;
        s.blank_before = false;
        if (s.previous == .none or tight) return;
        try out.rows.append(out.arena, .{ .spans = &.{}, .cols = 0 });
    }

    fn render(s: *Stream, out: Out, kind: Kind, text: []const u8) !void {
        const a = out.arena;
        switch (kind) {
            .none, .code => unreachable,
            .rule => {
                const line_text = "────────────────────────────────────────";
                try out.rows.append(a, .{ .spans = try a.dupe(Span, &.{.{ .text = width_mod.prefix(line_text, out.width), .style = faint }}), .cols = @min(40, out.width) });
            },
            .heading => {
                const h = bp.parseHeader(text).?;
                try emit(out, try inlines(a, h.content, .{ .bold = true, .underline = h.level == 1 }), &.{}, &.{});
            },
            .paragraph, .table_head => {
                // A paragraph of a list item keeps its place under the item.
                const indent = if (s.in_list) @min(bp.indentOf(text), max_indent, out.width / 2) else 0;
                const pre = try spaces(a, indent);
                try emit(out, try inlines(a, try joined(a, text), .{}), pre, pre);
            },
            .item => try item(out, text),
            .quote => {
                var inner: std.ArrayList(u8) = .empty;
                var it = std.mem.splitScalar(u8, text, '\n');
                while (it.next()) |l| {
                    try inner.appendSlice(a, bp.stripQuote(l) orelse l);
                    try inner.append(a, '\n');
                }
                var sub: Stream = .{ .gpa = a, .depth = s.depth + 1 };
                var rows: std.ArrayList(Row) = .empty;
                const bar = out.width >= 4;
                const w = if (bar) out.width - 2 else out.width;
                try sub.feed(a, inner.items, w, &rows);
                try sub.finish(a, w, &rows);
                for (rows.items) |r| try out.rows.append(a, if (bar) .{ .spans = try std.mem.concat(a, Span, &.{ &.{.{ .text = "│ ", .style = faint }}, r.spans }), .cols = r.cols + 2 } else r);
            },
            .table => try table(out, text, s.table_part),
        }
    }

    fn codeLine(s: *Stream, out: Out, l: []const u8) !void {
        const text = try out.arena.dupe(u8, l);
        const pre = try spaces(out.arena, 2 + @min(s.fence.indent, max_indent));
        const spans = try highlight.highlight(out.arena, s.lang, &s.code_state, text);
        try out.rows.appendSlice(out.arena, try wrap_mod.wrap(out.arena, spans, .{ .width = out.width, .first = pre, .rest = pre, .mode = .exact }));
    }
};

fn emit(out: Stream.Out, spans: []const Span, first: []const Span, rest: []const Span) !void {
    try out.rows.appendSlice(out.arena, try wrap_mod.wrap(out.arena, spans, .{ .width = out.width, .first = first, .rest = rest }));
}

/// The text of a list item after the marker and a task's box.
fn itemText(i: bp.ListItem) []const u8 {
    return if (bp.parseTask(i.content)) |t| t.content else i.content;
}

fn item(out: Stream.Out, text: []const u8) !void {
    const a = out.arena;
    const i = bp.parseListItem(text).?;
    const box = if (bp.parseTask(i.content)) |t| (if (t.done) "[x] " else "[ ] ") else "";
    const marker: Span = .{ .text = try std.fmt.allocPrint(a, "{s} {s}", .{ if (i.number.len > 0) i.number else "•", box }), .style = faint };
    const content = try inlines(a, try joined(a, itemText(i)), .{});
    const cols = width_mod.columns(marker.text);
    // `wrap` drops a prefix over half the width. The indent gives way first, and a marker that
    // is still too wide becomes part of the text.
    if (cols > out.width / 2) return emit(out, try std.mem.concat(a, Span, &.{ &.{marker}, content }), &.{}, &.{});
    const indent = @min(i.indent, max_indent, out.width / 2 - cols);
    const first = try std.mem.concat(a, Span, &.{ try spaces(a, indent), &.{marker} });
    try emit(out, content, first, try spaces(a, indent + cols));
}

fn spaces(a: std.mem.Allocator, n: usize) ![]const Span {
    const text = try a.alloc(u8, n);
    @memset(text, ' ');
    return a.dupe(Span, &.{.{ .text = text }});
}

/// The lines of a paragraph as one: a line break stays only after two spaces or a backslash.
fn joined(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        const trimmed = std.mem.trim(u8, l, " \t");
        if (it.peek() == null) {
            try out.appendSlice(a, trimmed);
        } else if (std.mem.endsWith(u8, trimmed, "\\") and !std.mem.endsWith(u8, trimmed, "\\\\")) {
            try out.appendSlice(a, trimmed[0 .. trimmed.len - 1]);
            try out.append(a, '\n');
        } else {
            try out.appendSlice(a, trimmed);
            try out.append(a, if (std.mem.endsWith(u8, l, "  ")) '\n' else ' ');
        }
    }
    return out.items;
}

// ---------------------------------------------------------------- tables

const Cell = struct { spans: []const Span, cols: usize };

/// `part`: rows only, without the head and the line under it.
fn table(out: Stream.Out, text: []const u8, part: bool) !void {
    const a = out.arena;
    var rows: std.ArrayList([]const Cell) = .empty;
    var aligns: []const []const u8 = &.{};
    var columns: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    var n: usize = if (part) 2 else 0;
    while (it.next()) |l| : (n += 1) {
        const texts = try cellTexts(a, l);
        if (n == 1) {
            aligns = texts;
            continue;
        }
        const cells = try a.alloc(Cell, texts.len);
        for (texts, cells) |t, *c| {
            const spans = try inlines(a, t, .{ .bold = n == 0 });
            // Measured by `wrap`, which knows tabs and characters that go over two spans.
            const row = (try wrap_mod.wrap(a, spans, .{ .width = std.math.maxInt(u32) }))[0];
            c.* = .{ .spans = row.spans, .cols = row.cols };
        }
        columns = @max(columns, cells.len);
        try rows.append(a, cells);
    }
    // Columns are two apart. Too many for the width: show the source.
    const gap = 2;
    if (columns == 0 or columns * (3 + gap) > out.width + gap) {
        return out.rows.appendSlice(a, try wrap_mod.wrap(a, &.{.{ .text = text }}, .{ .width = out.width }));
    }
    const widths = try a.alloc(usize, columns);
    @memset(widths, 1);
    for (rows.items) |cells| for (cells, widths[0..cells.len]) |c, *w| {
        w.* = @max(w.*, c.cols);
    };
    shrink(widths, out.width - (columns - 1) * gap);

    for (rows.items, 0..) |cells, r| {
        const wrapped = try a.alloc([]const Row, cells.len);
        var height: usize = 1;
        for (cells, wrapped, widths[0..cells.len]) |c, *w, cols| {
            w.* = try wrap_mod.wrap(a, c.spans, .{ .width = cols });
            height = @max(height, w.len);
        }
        for (0..height) |h| {
            var spans: std.ArrayList(Span) = .empty;
            var at: usize = 0;
            var target: usize = 0;
            for (wrapped, 0..) |lines, c| {
                if (h < lines.len) {
                    const spare = widths[c] -| lines[h].cols;
                    const al = if (c < aligns.len) aligns[c] else "";
                    const right = std.mem.endsWith(u8, al, ":");
                    const left = if (!right) 0 else if (std.mem.startsWith(u8, al, ":")) spare / 2 else spare;
                    if (lines[h].cols > 0) {
                        try spans.appendSlice(a, try spaces(a, target + left - at));
                        try spans.appendSlice(a, lines[h].spans);
                        at = target + left + lines[h].cols;
                    }
                }
                target += widths[c] + gap;
            }
            try out.rows.append(a, .{ .spans = spans.items, .cols = at });
        }
        if (r > 0 or part) continue;
        var total: usize = (columns - 1) * gap;
        for (widths) |w| total += w;
        const bar = try a.alloc([3]u8, total);
        @memset(bar, "─".*);
        try out.rows.append(a, .{ .spans = try a.dupe(Span, &.{.{ .text = std.mem.sliceAsBytes(bar), .style = faint }}), .cols = total });
    }
}

/// Takes columns from the widest until the sum fits.
fn shrink(widths: []usize, room: usize) void {
    while (true) {
        var sum: usize = 0;
        var widest: usize = 0;
        var second: usize = 0;
        for (widths, 0..) |w, i| {
            sum += w;
            if (w > widths[widest]) widest = i;
        }
        if (sum <= room) return;
        for (widths, 0..) |w, i| if (i != widest) {
            second = @max(second, w);
        };
        const least = if (second < widths[widest]) second else widths[widest] - 1;
        widths[widest] = @max(least, widths[widest] -| (sum - room));
    }
}

fn cellTexts(a: std.mem.Allocator, l: []const u8) ![]const []const u8 {
    var cells: std.ArrayList([]const u8) = .empty;
    var it = Cells.of(l);
    // Only here a backslash also works inside code.
    while (it.next()) |c| try cells.append(a, if (std.mem.indexOf(u8, c, "\\|") == null) c else try std.mem.replaceOwned(u8, a, c, "\\|", "|"));
    return cells.items;
}

fn countCells(l: []const u8) usize {
    var n: usize = 0;
    var it = Cells.of(l);
    while (it.next()) |_| n += 1;
    return n;
}

const Cells = struct {
    rest: ?[]const u8,

    fn of(l: []const u8) Cells {
        var t = std.mem.trim(u8, l, " \t");
        if (std.mem.startsWith(u8, t, "|")) t = t[1..];
        if (std.mem.endsWith(u8, t, "|") and !std.mem.endsWith(u8, t, "\\|")) t = t[0 .. t.len - 1];
        return .{ .rest = t };
    }

    fn next(c: *Cells) ?[]const u8 {
        const t = c.rest orelse return null;
        const end = for (t, 0..) |b, i| {
            if (b == '|' and (i == 0 or t[i - 1] != '\\')) break i;
        } else t.len;
        c.rest = if (end < t.len) t[end + 1 ..] else null;
        return std.mem.trim(u8, t[0..end], " \t");
    }
};

// ---------------------------------------------------------------- text inside a block

/// Emphasis, code, links and escapes of one block. Linear in the length of `text` for a fixed
/// `max_depth`: a search that failed is not repeated.
fn inlines(a: std.mem.Allocator, text: []const u8, base: Style) ![]const Span {
    var p: Inline = .{ .arena = a, .text = text, .mark = try a.alloc(u32, text.len), .pair = try a.alloc(u32, text.len) };
    p.markLiterals();
    p.pairBrackets();
    try p.range(0, text.len, base, 0);
    return p.spans.items;
}

const Inline = struct {
    arena: std.mem.Allocator,
    text: []const u8,
    /// For each byte: 0 plain; 1 a backslash that escapes the next one; else the end of the
    /// code span or address that starts here.
    mark: []u32,
    /// For each `[` and `(`: where its closing bracket is, or 0.
    pair: []u32,
    spans: std.ArrayList(Span) = .empty,

    const max_ticks = 16;
    const max_link_text = 1000;
    const max_link_url = 2000;

    fn markLiterals(p: *Inline) void {
        @memset(p.mark, 0);
        const t = p.text;
        // Run lengths that have no closing run in the rest of the text.
        var unclosed: [max_ticks + 1]bool = @splat(false);
        // A `**` or `~~` is open here.
        var open: [2]bool = @splat(false);
        var i: usize = 0;
        while (i < t.len) {
            if (t[i] == '\\' and i + 1 < t.len and isPunctuation(t[i + 1])) {
                p.mark[i] = 1;
                i += 2;
            } else if (t[i] == '`') {
                const n = run(t, i);
                if (n <= max_ticks and !unclosed[n]) {
                    if (closingRun(t, i + n, n)) |close| {
                        p.mark[i] = @intCast(close + n);
                        i = close + n;
                        continue;
                    }
                    unclosed[n] = true;
                }
                i += n;
            } else if (std.mem.startsWith(u8, t[i..], "http://") or std.mem.startsWith(u8, t[i..], "https://")) {
                const end = addressEnd(t, i, open);
                p.mark[i] = @intCast(end);
                i = end;
            } else if (t[i] == '*' or t[i] == '~') {
                const n = run(t, i);
                const o = &open[@intFromBool(t[i] == '~')];
                if (if (t[i] == '*') n >= 2 else n == 2) {
                    if (!o.*) o.* = opens(t, i, n, t.len) else if (!std.ascii.isWhitespace(t[i - 1])) o.* = false;
                }
                i += n;
            } else i += 1;
        }
    }

    /// Marks at its end and the punctuation of the sentence are not part of an address. `**` and
    /// `~~` end it when they are `open`, or when it does not go on after them as in `/**/x`.
    fn addressEnd(t: []const u8, at: usize, open: [2]bool) usize {
        var end = at;
        while (end < t.len and std.mem.indexOfScalar(u8, " \n\t<>)]`\"", t[end]) == null) {
            if (t[end] != '*' and t[end] != '~') {
                end += 1;
                continue;
            }
            const n = run(t, end);
            const next = if (end + n < t.len) t[end + n] else ' ';
            if (n >= 2 and (open[@intFromBool(t[end] == '~')] or (next != '/' and !std.ascii.isAlphanumeric(next)))) break;
            end += n;
        }
        // Ends at the `/` after the scheme at the latest.
        while (std.mem.indexOfScalar(u8, "*_~.,;:!?'", t[end - 1]) != null) end -= 1;
        return end;
    }

    /// Brackets in code do not count. The open ones are a list through `pair`.
    fn pairBrackets(p: *Inline) void {
        @memset(p.pair, 0);
        const none = std.math.maxInt(u32);
        var open: [2]u32 = .{ none, none };
        var i: usize = 0;
        while (i < p.text.len) : (i += 1) {
            const b = p.text[i];
            if (p.mark[i] == 1) {
                i += 1;
            } else if (b == '`' and p.mark[i] > 1) {
                i = p.mark[i] - 1;
            } else if (b == '[' or b == '(') {
                const o = &open[@intFromBool(b == '(')];
                p.pair[i] = o.*;
                o.* = @intCast(i);
            } else if (b == ']' or b == ')') {
                const o = &open[@intFromBool(b == ')')];
                if (o.* == none) continue;
                const at = o.*;
                o.* = p.pair[at];
                p.pair[at] = @intCast(i);
            }
        }
        for (open) |last| {
            var at = last;
            while (at != none) {
                const before = p.pair[at];
                p.pair[at] = 0;
                at = before;
            }
        }
    }

    fn isPunctuation(b: u8) bool {
        return b > ' ' and b < 0x7f and !std.ascii.isAlphanumeric(b);
    }

    fn closingRun(t: []const u8, from: usize, n: usize) ?usize {
        var i = from;
        while (std.mem.indexOfScalarPos(u8, t, i, '`')) |at| {
            const len = run(t, at);
            if (len == n) return at;
            i = at + len;
        }
        return null;
    }

    fn run(t: []const u8, at: usize) usize {
        var n: usize = 1;
        while (at + n < t.len and t[at + n] == t[at]) n += 1;
        return n;
    }

    fn put(p: *Inline, from: usize, to: usize, s: Style) !void {
        if (to > from) try p.spans.append(p.arena, .{ .text = p.text[from..to], .style = s });
    }

    fn range(p: *Inline, start: usize, end: usize, s: Style, depth: usize) std.mem.Allocator.Error!void {
        const t = p.text;
        var plain = start;
        var i = start;
        // Emphasis marks with no closing mark in the rest of this range: * ** _ __ ~~
        var unclosed: [5]bool = @splat(false);
        while (i < end) {
            const m = p.mark[i];
            if (m == 1) {
                try p.put(plain, i, s);
                plain = i + 1;
                i += 2;
                continue;
            }
            if (m > 1) {
                if (t[i] == '`' and m <= end) {
                    try p.put(plain, i, s);
                    const n = run(t, i);
                    var from = i + n;
                    var to = m - n;
                    // "`` `a` ``" has spaces around it to keep the ticks apart.
                    if (to - from > 2 and t[from] == ' ' and t[to - 1] == ' ') {
                        from += 1;
                        to -= 1;
                    }
                    try p.put(from, to, s.with(code_style));
                    plain = m;
                }
                i = @min(m, end);
                continue;
            }
            switch (t[i]) {
                '*', '_', '~' => {
                    const n = run(t, i);
                    const want: usize = if (n >= 2) 2 else 1;
                    const slot: usize = switch (t[i]) {
                        '*' => want - 1,
                        '_' => want + 1,
                        else => 4,
                    };
                    if (depth < max_depth and !unclosed[slot] and (t[i] != '~' or n == 2) and opens(t, i, n, end)) {
                        if (p.closer(i + want, end, t[i], want)) |close| {
                            try p.put(plain, i, s);
                            const over: Style = if (t[i] == '~') .{ .strike = true } else if (want == 2) .{ .bold = true } else .{ .italic = true };
                            try p.range(i + want, close, s.with(over), depth + 1);
                            i = close + want;
                            plain = i;
                            continue;
                        }
                        unclosed[slot] = true;
                    }
                    i += n;
                },
                '[', '!' => {
                    if (p.link(i, end)) |l| {
                        try p.put(plain, i, s);
                        if (depth < max_depth) try p.range(l.text[0], l.text[1], s.with(.{ .underline = true }), depth + 1) else try p.put(l.text[0], l.text[1], s);
                        if (l.url[1] > l.url[0] and !std.mem.eql(u8, t[l.text[0]..l.text[1]], t[l.url[0]..l.url[1]])) {
                            try p.spans.append(p.arena, .{ .text = " (", .style = faint });
                            try p.put(l.url[0], l.url[1], faint);
                            try p.spans.append(p.arena, .{ .text = ")", .style = faint });
                        }
                        i = l.end;
                        plain = i;
                    } else i += 1;
                },
                else => i += 1,
            }
        }
        try p.put(plain, end, s);
    }

    fn opens(t: []const u8, i: usize, n: usize, end: usize) bool {
        if (i + n >= end or std.ascii.isWhitespace(t[i + n])) return false;
        return t[i] != '_' or i == 0 or !std.ascii.isAlphanumeric(t[i - 1]);
    }

    /// Where `want` marks `c` close what opened before `from`.
    fn closer(p: *const Inline, from: usize, end: usize, c: u8, want: usize) ?usize {
        const t = p.text;
        var i = from;
        while (i < end) {
            if (p.mark[i] == 1) {
                i += 2;
            } else if (p.mark[i] > 1) {
                i = p.mark[i];
            } else if (t[i] != c) {
                i += 1;
            } else {
                const n = @min(run(t, i), end - i);
                const fits = if (want == 2) n >= 2 else n != 2;
                const after = i + n >= t.len or !std.ascii.isAlphanumeric(t[i + n]);
                if (fits and i > from and !std.ascii.isWhitespace(t[i - 1]) and (c != '_' or after)) return i + n - want;
                i += n;
            }
        }
        return null;
    }

    const Link = struct { text: [2]usize, url: [2]usize, end: usize };

    /// `[text](url)` or `![text](url)` at `at`.
    fn link(p: *const Inline, at: usize, end: usize) ?Link {
        const t = p.text;
        const open = if (t[at] == '!') at + 1 else at;
        if (open >= end or t[open] != '[') return null;
        const close = p.pair[open];
        if (close == 0 or close - open > max_link_text or close + 1 >= end or t[close + 1] != '(') return null;
        const last = p.pair[close + 1];
        if (last == 0 or last >= end or last - close > max_link_url) return null;
        const url = address(t[0..last], close + 2) orelse return null;
        return .{ .text = .{ open + 1, close }, .url = url, .end = last + 1 };
    }

    /// The address in `t[from..]`: `url` or `<url>`, then nothing or a title in quotes. With
    /// anything else it is not a link, but text such as `list[i](a, b)`.
    fn address(t: []const u8, from: usize) ?[2]usize {
        const blanks = " \t\n";
        const b = std.mem.trimEnd(u8, t, blanks).len;
        const a = std.mem.indexOfNonePos(u8, t, from, blanks) orelse return null;
        const in_angles = t[a] == '<';
        const url: [2]usize = if (in_angles)
            .{ a + 1, std.mem.indexOfAnyPos(u8, t, a + 1, "<>\n") orelse return null }
        else
            .{ a, std.mem.indexOfAnyPos(u8, t, a, blanks) orelse b };
        if (url[0] == url[1] or (in_angles and t[url[1]] != '>')) return null;
        const after = url[1] + @intFromBool(in_angles);
        if (after == b) return url;
        const title = std.mem.indexOfNonePos(u8, t, after, blanks).?;
        if (title == after) return null;
        const quote: u8 = switch (t[title]) {
            '"', '\'' => t[title],
            '(' => ')',
            else => return null,
        };
        var i = title + 1;
        while (i < b) : (i += 1) {
            if (t[i] == '\\') i += 1 else if (t[i] == quote) return if (i + 1 == b) url else null;
        }
        return null;
    }
};

// ---------------------------------------------------------------- tests

/// Rows as text: `{b:…}` marks a style, for tests.
fn show(gpa: std.mem.Allocator, pieces: []const []const u8, width: usize) ![]u8 {
    return showAs(gpa, pieces, width, .styled);
}

/// `plain`: without the style marks. `live`: the end of the text comes from `open`.
fn showAs(gpa: std.mem.Allocator, pieces: []const []const u8, width: usize, as: enum { styled, plain, live }) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var s = Stream.init(gpa);
    defer s.deinit();
    var rows: std.ArrayList(Row) = .empty;
    for (pieces) |p| try s.feed(arena.allocator(), p, width, &rows);
    if (as == .live) try rows.appendSlice(arena.allocator(), try s.open(arena.allocator(), width)) else try s.finish(arena.allocator(), width, &rows);
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    for (rows.items) |r| {
        var cols: usize = 0;
        for (r.spans) |sp| {
            cols += width_mod.columns(sp.text);
            const st = sp.style;
            const marks = [_]struct { bool, []const u8 }{ .{ st.bold, "b" }, .{ st.italic, "i" }, .{ st.underline, "u" }, .{ st.strike, "s" } };
            var styled = st.fg != .default;
            for (marks) |m| styled = styled or m[0];
            if (!styled or as == .plain) {
                try out.writer.writeAll(sp.text);
                continue;
            }
            try out.writer.writeByte('{');
            for (marks) |m| if (m[0]) try out.writer.writeAll(m[1]);
            if (st.fg != .default) try out.writer.writeAll(@tagName(st.fg)[0..3]);
            try out.writer.print(":{s}}}", .{sp.text});
        }
        if (cols != r.cols or cols > width) return error.WrongWidth;
        try out.writer.writeByte('\n');
    }
    return out.toOwnedSlice();
}

const fixtures = [_][2][]const u8{
    .{ "# One\ntext *a* **b** ***c*** _d_ ~~e~~ `f*g*`\n## Two ##", "{bu:One}\n\ntext {i:a} {b:b} {bi:c} {i:d} {s:e} {cya:f*g*}\n\n{b:Two}\n" },
    .{ "one\ntwo  \nthree\\\nfour\n\nfive", "one two\nthree\nfour\n\nfive\n" },
    .{ "see [the docs](http://x.y/a_b_c \"t\") and https://z.w/_q_ or [http://a](http://a)", "see {u:the docs}{gra: (http://x.y/a_b_c)} and https://z.w/_q_ or {u:http://a}\n" },
    .{ "snake_case_name 2 * 3 * 4 \\*no\\* **open `a ** b`", "snake_case_name 2 * 3 * 4 *no* **open {cya:a ** b}\n" },
    .{ "- a\n- b\n  more\n  - c\n\n1. x\n2) y\n- [ ] t\n- [x] d", "{gra:• }a\n{gra:• }b more\n  {gra:• }c\n\n{gra:1. }x\n{gra:2) }y\n{gra:• [ ] }t\n{gra:• [x] }d\n" },
    .{ "> a **b**\n> - c\n> > d\n\ne", "{gra:│ }a {b:b}\n{gra:│ }{gra:• }c\n{gra:│ }{gra:│ }d\n\ne\n" },
    .{ "a\n\n---\nb", "a\n\n{gra:────────────────────────────────────────}\nb\n" },
    .{ "```zig\nconst a = 1;\n\n  x\n```\nafter", "  {mag:const} a = {yel:1};\n  \n    x\n\nafter\n" },
    .{ "- i\n  ```\n  code\n    in\n  ```", "{gra:• }i\n\n    code\n      in\n" },
    .{ "```\nnever closed\n", "  never closed\n" },
    .{ "| a | bb |\n|--:|:-:|\n| 1 | `x` |\n| 22 | a\\|b |\nend", " {b:a}  {b:bb}\n{gra:───────}\n 1   {cya:x}\n22  a|b\n\nend\n" },
    .{ "not a | table\nat all", "not a | table at all\n" },
    // What is not a link stays as it is.
    .{ "call handlers[name](req, res, next) now", "call handlers[name](req, res, next) now\n" },
    .{ "[My Doc](docs/My Doc.md) arr[0](the first item of it) h[i]()", "[My Doc](docs/My Doc.md) arr[0](the first item of it) h[i]()\n" },
    .{ "[a](<docs/My Doc.md>) [b](<c> \"t\")", "{u:a}{gra: (docs/My Doc.md)} {u:b}{gra: (c)}\n" },
    .{ "[a](b 't') [c](d (t)) [e](f \"t\" g) [h](i \"t\\\"\")", "{u:a}{gra: (b)} {u:c}{gra: (d)} [e](f \"t\" g) {u:h}{gra: (i)}\n" },
    .{ "[w](https://x.y/A_(b)) [`]`](c)", "{u:w}{gra: (https://x.y/A_(b))} {ucya:]}{gra: (c)}\n" },
    // A table right under text, an item, a line with a pipe, and in an item.
    .{ "**Summary**\n| a | b |\n|---|---|\n| 1 | 2 |", "{b:Summary}\n\n{b:a}  {b:b}\n{gra:────}\n1  2\n" },
    .{ "- x\n  y\n| a | b |\n|---|---|\n| 1 | 2 |", "{gra:• }x y\n\n{b:a}  {b:b}\n{gra:────}\n1  2\n" },
    .{ "one | two\n| a | b |\n|---|---|\n| 1 | 2 |", "one | two\n\n{b:a}  {b:b}\n{gra:────}\n1  2\n" },
    .{ "- | a | b |\n  |---|---|\n  | 1 | 2 |", "{gra:• }\n{b:a}  {b:b}\n{gra:────}\n1  2\n" },
    .{ "x\na | b\n|---|\nc", "x a | b |---| c\n" },
    // A fence on the item's own line.
    .{ "1. ```bash\n   ls\n   ```\n2. Then **this** text\n\nAll the rest", "{gra:1. }\n     {blu:ls}\n\n{gra:2. }Then {b:this} text\n\nAll the rest\n" },
    .{ "- [ ] ```\n  a\n    b\n  ```\n- 1. ~~~\n     c\n     ~~~\nd", "{gra:• [ ] }\n    a\n      b\n\n{gra:• }1.\n       c\n\nd\n" },
    // Marks and punctuation after an address are not part of it.
    .{ "**https://example.com** **more: https://a.b/c**, _https://a.b/c_d_ ~~http://x.~~ https://a.b/c_d_e.", "{b:https://example.com} {b:more: https://a.b/c}, {i:https://a.b/c_d} {s:http://x.} https://a.b/c_d_e.\n" },
    .{ "**https://a.b/c**。", "{b:https://a.b/c}。\n" },
    // Unless they go on in it.
    .{ "https://a.com/**/x.js and https://b.com/**/y.js", "https://a.com/**/x.js and https://b.com/**/y.js\n" },
    .{ "https://a.com/~~b and https://b.com/~~c, **https://a.b/**", "https://a.com/~~b and https://b.com/~~c, {b:https://a.b/}\n" },
    .{ "**see https://a.b/c**d and ~~https://a.b/c~~d", "{b:see https://a.b/c}d and {s:https://a.b/c}d\n" },
    .{ "**a** 2 ** 3 https://a.b/**c, https://a.b/**d", "{b:a} 2 ** 3 https://a.b/**c, https://a.b/**d\n" },
    .{ "| a |\n|---|\n| `x \\| y` |", "{b:a}\n{gra:─────}\n{cya:x | y}\n" },
    .{ "| a |\n|---|\n| x\ty |", "{b:a}\n{gra:─────}\nx   y\n" },
    .{ "| a | b |\n|---|---|\n| 1 | 2 |\n- c | d\n> e | f\n# g | h", "{b:a}  {b:b}\n{gra:────}\n1  2\n\n{gra:• }c | d\n{gra:│ }e | f\n\n{bu:g | h}\n" },
    // What belongs to an item stays under it.
    .{ "- a\n  ```\n  x\n  ```\n  b\n\n  c\n\nd\n\n  e", "{gra:• }a\n\n    x\n\n  b\n\n  c\n\nd\n\ne\n" },
    .{ "- a\n\t- b\n\t\t- c", "{gra:• }a\n    {gra:• }b\n        {gra:• }c\n" },
    .{ "- a\n\t```\n\tx\n\t\ty\n\t```", "{gra:• }a\n\n      x\n          y\n" },
};

test "R17: every element, whole and cut at every byte" {
    const gpa = std.testing.allocator;
    for (fixtures) |f| {
        errdefer std.debug.print("source:\n{s}\n", .{f[0]});
        const whole = try show(gpa, &.{f[0]}, 100);
        defer gpa.free(whole);
        try std.testing.expectEqualStrings(f[1], whole);
        for (0..f[0].len + 1) |cut| {
            const parts = try show(gpa, &.{ f[0][0..cut], f[0][cut..] }, 100);
            defer gpa.free(parts);
            try std.testing.expectEqualStrings(whole, parts);
            // The live region shows what the text so far would be.
            const so_far = try show(gpa, &.{f[0][0..cut]}, 100);
            defer gpa.free(so_far);
            const live = try showAs(gpa, &.{ f[0][0 .. cut / 2], f[0][cut / 2 .. cut] }, 100, .live);
            defer gpa.free(live);
            try std.testing.expectEqualStrings(so_far, live);
        }
    }
}

test "R6: tables and lists stay inside narrow widths" {
    const gpa = std.testing.allocator;
    const t = "| name | what it does |\n|---|---|\n| 日本語日本語 | a long text with many words |\n\n1. a list item with 日本語日本語\n> > deep quote of some length";
    for (1..60) |w| gpa.free(try show(gpa, &.{t}, w));
    // The indent goes before the marker does.
    const items = "      - [x] done it\n      - [ ] not done\n        10. ten\n123456789) last";
    for (1..60) |w| {
        errdefer std.debug.print("width {d}\n", .{w});
        const shown = try showAs(gpa, &.{items}, w, .plain);
        defer gpa.free(shown);
        var n: usize = 0;
        for (shown) |b| if (b != ' ' and b != '\n') {
            shown[n] = b;
            n += 1;
        };
        try std.testing.expectEqualStrings("•[x]doneit•[]notdone10.ten123456789)last", shown[0..n]);
    }
}

test "a table over the limit keeps one row per line" {
    const gpa = std.testing.allocator;
    var text: std.Io.Writer.Allocating = .init(gpa);
    defer text.deinit();
    try text.writer.writeAll("| name | value |\n|---|---|\n");
    const n = 9000;
    for (0..n) |i| try text.writer.print("| row {d} | {d} |\n", .{ i, i });
    try text.writer.writeAll("end");
    const t = text.written();
    try std.testing.expect(t.len > 2 * max_block_bytes);
    const whole = try showAs(gpa, &.{t}, 40, .plain);
    defer gpa.free(whole);
    const parts = try showAs(gpa, &.{ t[0..65_000], t[65_000..66_001], t[66_001..] }, 40, .plain);
    defer gpa.free(parts);
    try std.testing.expectEqualStrings(whole, parts);
    var it = std.mem.splitScalar(u8, whole, '\n');
    _ = it.next();
    _ = it.next();
    var buf: [40]u8 = undefined;
    for (0..n) |i| try std.testing.expect(std.mem.startsWith(u8, it.next().?, try std.fmt.bufPrint(&buf, "row {d} ", .{i})));
    try std.testing.expectEqualStrings("", it.next().?);
    try std.testing.expectEqualStrings("end", it.next().?);
}

test "R17: a finished block comes out at once, the open one only from open()" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var s = Stream.init(gpa);
    defer s.deinit();
    var rows: std.ArrayList(Row) = .empty;
    try s.feed(a, "one\n\ntwo **b", 40, &rows);
    try std.testing.expectEqual(@as(usize, 1), rows.items.len);
    const open = try s.open(a, 40);
    try std.testing.expectEqual(@as(usize, 2), open.len); // the empty row, then the text
    try std.testing.expectEqualStrings("two **b", open[1].spans[0].text);
    try s.feed(a, "**\n```\nx = 1\ny", 40, &rows);
    try std.testing.expectEqual(@as(usize, 5), rows.items.len);
    s.reset();
    try std.testing.expectEqual(@as(usize, 0), (try s.open(a, 40)).len);
}

test "a block or line over the limit is ended, at the same place for any cut" {
    const gpa = std.testing.allocator;
    const long = try gpa.alloc(u8, 2 * max_block_bytes + 100);
    defer gpa.free(long);
    for (long, 0..) |*b, i| b.* = "日"[i % 3];
    const text = long[0 .. long.len - long.len % 3];
    const whole = try show(gpa, &.{text}, 50);
    defer gpa.free(whole);
    const parts = try show(gpa, &.{ text[0..70_001], text[70_001..] }, 50);
    defer gpa.free(parts);
    try std.testing.expectEqualStrings(whole, parts);
    for (long, 0..) |*b, i| b.* = if (i % 100 == 99) '\n' else 'x';
    gpa.free(try show(gpa, &.{long}, 50));
}

test "marks and brackets without an end cost linear time" {
    const gpa = std.testing.allocator;
    const n = max_block_bytes - 8;
    const text = try gpa.alloc(u8, n);
    defer gpa.free(text);
    for ([_][]const u8{ " *a", "_a ", "**a ", "`a", "[", "![a](", "[a](<", "[a](b \"", "http://**", "*a**b", "~~a " }) |p| {
        for (text, 0..) |*b, i| b.* = p[i % p.len];
        const t0 = std.Io.Timestamp.now(std.testing.io, .awake).toMilliseconds();
        gpa.free(try show(gpa, &.{text}, 80));
        const ms = std.Io.Timestamp.now(std.testing.io, .awake).toMilliseconds() - t0;
        errdefer std.debug.print("{s}: {d} ms\n", .{ p, ms });
        try std.testing.expect(ms < 1_000);
    }
}

/// `gpa` is an arena. The letters and digits of `text` that must be shown, in lower case. Left out on purpose are
/// the words after an opening fence, the title of a link, and an address that is the link's
/// text. This leaves out a little more than `Stream` does, never less. (Cells beyond the
/// table's head are shown.)
fn required(gpa: std.mem.Allocator, text: []const u8) ![]u8 {
    const out = try gpa.dupe(u8, text);
    var at: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| : (at += l.len + 1) {
        if (std.mem.indexOf(u8, l, "```") != null or std.mem.indexOf(u8, l, "~~~") != null) @memset(out[at..][0..l.len], ' ');
    }
    if (std.mem.indexOf(u8, text, "](")) |first| {
        for (first + 2..text.len) |q| {
            const close: u8 = switch (text[q]) {
                '"', '\'' => text[q],
                '(' => ')',
                else => continue,
            };
            if (std.mem.indexOfScalar(u8, " \t\n", text[q - 1]) == null) continue;
            var i = q + 1;
            while (i < text.len) : (i += 1) {
                if (text[i] == '\\') i += 1 else if (text[i] == close) {
                    // Line breaks inside a quote have a `>` after them.
                    if (std.mem.startsWith(u8, std.mem.trimStart(u8, text[i + 1 ..], " \t\n>"), ")")) @memset(out[q..i], ' ');
                    break;
                }
            }
        }
    }
    var from: usize = 0;
    while (std.mem.indexOfPos(u8, text, from, "](")) |p| : (from = p + 2) {
        const url = std.mem.trimStart(u8, text[p + 2 ..], " \t\n<>");
        for (0..p) |b| if (text[b] == '[' and std.mem.startsWith(u8, url, text[b + 1 .. p])) @memset(out[text.len - url.len ..][0 .. p - b - 1], ' ');
    }
    return lettersOf(gpa, out);
}

/// Takes `text`.
fn lettersOf(gpa: std.mem.Allocator, text: []u8) ![]u8 {
    var n: usize = 0;
    for (text) |b| if (std.ascii.isAlphanumeric(b)) {
        text[n] = std.ascii.toLower(b);
        n += 1;
    };
    return gpa.realloc(text, n);
}

/// The same rows for any cuts, and no lost text.
fn check(text: []const u8, pieces: []const []const u8, width: usize) !void {
    // The testing allocator takes a stack trace per allocation, which makes fuzzing too slow.
    // The other tests look for leaks.
    var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer arena.deinit();
    const gpa = arena.allocator();
    const whole = try show(gpa, &.{text}, width);
    const parts = try show(gpa, pieces, width);
    try std.testing.expectEqualStrings(whole, parts);

    const want = try required(gpa, text);
    // Wide enough that no table cell is broken: everything is there in its order.
    const wide = try lettersOf(gpa, try showAs(gpa, &.{text}, 8 * 1024, .plain));
    var i: usize = 0;
    for (wide) |b| if (i < want.len and want[i] == b) {
        i += 1;
    };
    if (i < want.len) {
        std.debug.print("lost after {d} letters: {s}\n", .{ i, want[i..] });
        return error.LostText;
    }
    // Broken cells are side by side, so here only the number of each letter is known.
    const narrow = try lettersOf(gpa, try showAs(gpa, &.{text}, width, .plain));
    var count: [256]i32 = @splat(0);
    for (narrow) |b| count[b] += 1;
    for (want) |b| count[b] -= 1;
    for (count) |c| if (c < 0) return error.LostText;
}

/// `text` in pieces that end at `cuts`, which this sorts.
fn cutAt(text: []const u8, cuts: []usize, pieces: [][]const u8) []const []const u8 {
    std.mem.sort(usize, cuts, {}, std.sort.asc(usize));
    var from: usize = 0;
    for (cuts, pieces[0..cuts.len]) |c, *p| {
        p.* = text[from..c];
        from = c;
    }
    pieces[cuts.len] = text[from..];
    return pieces[0 .. cuts.len + 1];
}

test "R17: random documents keep their text, and do not depend on the cuts" {
    const gpa = std.testing.allocator;
    const documents = 1500;
    const parts = [_][]const u8{
        "\n",      "\n",       "\n",       "\n\n",         " ",        "  ",              "\t",            "a",            "bc ",        "d1 ",         "word ",
        "日本",
        "- ",      "* ",       "12. ",     "3) ",          "- [x] ",   "- [ ] ",          "> ",            "# ",           "## ",        "---\n",
        "• ",
        "\\",      "```",      "```zig\n", "\n```\n",      "~~~\n",    "`",               "``",            "*",            "**",         "_",           "__",
        "~~",      "\\\n",     "|",        " | ",          "\\|",      "| e | f |",       "\n|---|---|\n", "\n|---|\n",    "|:-:|--:|",  "\n| g | h |", "i | j",
        "!",       "[",        "]",        "](",           "(",        ")",               "[k](l)",        "[m](n \"t\")", "[o](<p q>)", "(r s)",       "\"",
        "'",       "<",        ">",        "[u](v w)",     "http://x", "https://y.z/a_b", "/*",            "*/",           "\"\"\"",
        "❤\u{fe0f}",
        "\u{301}", "\u{200d}", "      - ", "        10. ", "  ",       "x = 1;",
    };
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (0..documents) |n| {
        text.clearRetainingCapacity();
        for (0..r.uintLessThan(usize, 30)) |_| try text.appendSlice(gpa, parts[r.uintLessThan(usize, parts.len)]);
        var cuts: [6]usize = undefined;
        for (&cuts) |*c| c.* = r.uintAtMost(usize, text.items.len);
        var pieces: [cuts.len + 1][]const u8 = undefined;
        const width = r.intRangeAtMost(usize, 1, 40);
        check(text.items, cutAt(text.items, &cuts, &pieces), width) catch |err| {
            std.debug.print("document {d}, width {d}:\n{s}\n", .{ n, width, text.items });
            return err;
        };
    }
}

test "fuzz: markdown_render" {
    const Probe = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [1024]u8 = undefined;
            const gpa = std.testing.allocator;
            const width = smith.valueRangeAtMost(u8, 1, 100);
            const in = buf[0..smith.slice(&buf)];
            const text = try shared.sanitize.strip(gpa, in);
            defer gpa.free(text);
            var cuts: [4]usize = undefined;
            for (&cuts) |*c| c.* = if (text.len == 0) 0 else smith.index(text.len);
            var pieces: [cuts.len + 1][]const u8 = undefined;
            try check(text, cutAt(text, &cuts, &pieces), width);
        }
    };
    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{
        "# a\n- b\n> c\n```zig\nfn\n", "|a|b|\n|-|-|\n|c|", "**a *b* `c` [d](e)**", "- ```c\nx\n```\na\n|b|\n|-|\n[a](b c)",
    }) ++ @import("fuzz_corpus").markdown_render.*) });
}
