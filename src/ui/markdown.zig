//! Markdown to rows, while it arrives.
//!
//! `Stream` works on whole lines, so its result does not depend on how the text was cut. A
//! block is finished when a line shows that it is: a blank line, the start of another block, or
//! the end of a table. Code is finished line by line. Takes sanitized text.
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

const faint: Style = .{ .fg = .gray };
const code_style: Style = .{ .fg = .cyan };

const Kind = enum { none, paragraph, item, quote, table_head, table, code, heading, rule };

pub const Stream = struct {
    gpa: std.mem.Allocator,
    /// The open block's lines, each with its `\n`, then the line that is not complete yet.
    buf: std.ArrayList(u8) = .empty,
    line_start: usize = 0,
    /// Up to here the open line has no `\n`.
    searched: usize = 0,
    kind: Kind = .none,
    /// The block finished last, to decide on the space before the next.
    previous: Kind = .none,
    blank_before: bool = false,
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
        const starts = s.startOf(l);
        const goes_on = switch (s.kind) {
            .paragraph => starts == .paragraph or starts == .table_head,
            .item => starts == .paragraph or starts == .table_head,
            .quote => starts == .quote,
            .table_head => bp.isSeparatorLine(l) or starts == .paragraph or starts == .table_head,
            .table => bp.isPipeLine(l),
            else => false,
        };
        if (goes_on) {
            if (s.kind == .table_head) s.kind = if (bp.isSeparatorLine(l)) .table else .paragraph;
            s.line_start = nl + 1;
            if (s.line_start >= max_block_bytes) try s.end(out);
            return;
        }
        const line_len = nl + 1 - s.line_start;
        if (s.kind != .none) try s.end(out); // `buf` now starts with this line
        const this = s.buf.items[0 .. line_len - 1];
        switch (starts) {
            .none => s.blank_before = true,
            .code => {
                s.fence = bp.parseCodeFence(this).?;
                s.lang = highlight.find(bp.codeFenceLanguage(this, s.fence));
                s.code_state = .none;
                try s.space(out, .code);
                s.kind = .code;
            },
            .heading, .rule => {
                s.kind = starts;
                s.line_start = line_len;
                return s.end(out);
            },
            else => {
                s.kind = starts;
                s.line_start = line_len;
                if (line_len >= max_block_bytes) try s.end(out);
                return;
            },
        }
        s.drop(line_len);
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
    }

    /// Renders the open block and removes it from `buf`.
    fn end(s: *Stream, out: Out) !void {
        const kind = s.kind;
        s.kind = .none;
        if (kind == .none or kind == .code) return s.drop(s.line_start);
        const text = try out.arena.dupe(u8, std.mem.trimEnd(u8, s.buf.items[0..s.line_start], "\n"));
        s.drop(s.line_start);
        try s.space(out, kind);
        try s.render(out, kind, text);
        s.previous = kind;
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
                const indent = if (s.previous == .item) @min(bp.indentOf(text), 12) else 0;
                const pre = try spaces(a, indent);
                try emit(out, try inlines(a, try joined(a, text), .{}), pre, pre);
            },
            .item => {
                const item = bp.parseListItem(text).?;
                const task = bp.parseTask(item.content);
                const indent = (try spaces(a, @min(item.indent, 12)))[0].text;
                const marker = if (item.number.len > 0) item.number else "•";
                const box = if (task) |t| (if (t.done) "[x] " else "[ ] ") else "";
                const first = try a.dupe(Span, &.{ .{ .text = indent }, .{ .text = try std.fmt.allocPrint(a, "{s} {s}", .{ marker, box }), .style = faint } });
                const rest = try spaces(a, indent.len + width_mod.columns(first[1].text));
                const content = if (task) |t| t.content else item.content;
                try emit(out, try inlines(a, try joined(a, content), .{}), first, rest);
            },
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
            .table => try table(out, text),
        }
    }

    fn codeLine(s: *Stream, out: Out, l: []const u8) !void {
        const text = try out.arena.dupe(u8, l);
        const pre = try spaces(out.arena, 2 + @min(s.fence.indent, 12));
        const spans = try highlight.highlight(out.arena, s.lang, &s.code_state, text);
        try out.rows.appendSlice(out.arena, try wrap_mod.wrap(out.arena, spans, .{ .width = out.width, .first = pre, .rest = pre, .mode = .exact }));
    }
};

fn emit(out: Stream.Out, spans: []const Span, first: []const Span, rest: []const Span) !void {
    try out.rows.appendSlice(out.arena, try wrap_mod.wrap(out.arena, spans, .{ .width = out.width, .first = first, .rest = rest }));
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

fn table(out: Stream.Out, text: []const u8) !void {
    const a = out.arena;
    var rows: std.ArrayList([]const Cell) = .empty;
    var aligns: []const []const u8 = &.{};
    var columns: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (it.next()) |l| : (n += 1) {
        const texts = try cellTexts(a, l);
        if (n == 1) {
            aligns = texts;
            continue;
        }
        const cells = try a.alloc(Cell, texts.len);
        for (texts, cells) |t, *c| {
            const spans = try inlines(a, t, .{ .bold = n == 0 });
            var cols: usize = 0;
            for (spans) |s| cols += width_mod.columns(s.text);
            c.* = .{ .spans = spans, .cols = cols };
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
        if (r > 0) continue;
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
    var t = std.mem.trim(u8, l, " \t");
    if (std.mem.startsWith(u8, t, "|")) t = t[1..];
    if (std.mem.endsWith(u8, t, "|") and !std.mem.endsWith(u8, t, "\\|")) t = t[0 .. t.len - 1];
    var cells: std.ArrayList([]const u8) = .empty;
    var start: usize = 0;
    for (t, 0..) |c, i| if (c == '|' and (i == 0 or t[i - 1] != '\\')) {
        try cells.append(a, std.mem.trim(u8, t[start..i], " \t"));
        start = i + 1;
    };
    try cells.append(a, std.mem.trim(u8, t[start..], " \t"));
    return cells.items;
}

// ---------------------------------------------------------------- text inside a block

/// Emphasis, code, links and escapes of one block. Linear in the length of `text` for a fixed
/// `max_depth`: a search that failed is not repeated.
fn inlines(a: std.mem.Allocator, text: []const u8, base: Style) ![]const Span {
    var p: Inline = .{ .arena = a, .text = text, .mark = try a.alloc(u32, text.len) };
    p.markLiterals();
    try p.range(0, text.len, base, 0);
    return p.spans.items;
}

const Inline = struct {
    arena: std.mem.Allocator,
    text: []const u8,
    /// For each byte: 0 plain; 1 a backslash that escapes the next one; else the end of the
    /// code span or address that starts here.
    mark: []u32,
    spans: std.ArrayList(Span) = .empty,

    const max_ticks = 16;
    const max_link_text = 1000;
    const max_link_url = 2000;

    fn markLiterals(p: *Inline) void {
        @memset(p.mark, 0);
        const t = p.text;
        // Run lengths that have no closing run in the rest of the text.
        var unclosed: [max_ticks + 1]bool = @splat(false);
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
                const end = std.mem.indexOfAnyPos(u8, t, i, " \n\t<>)]`\"") orelse t.len;
                p.mark[i] = @intCast(end);
                i = end;
            } else i += 1;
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
        var nested: usize = 0;
        var i = open + 1;
        const close = while (i < @min(end, open + max_link_text)) : (i += 1) {
            if (p.mark[i] == 1) i += 1 else if (t[i] == '[') nested += 1 else if (t[i] == ']') {
                if (nested == 0) break i;
                nested -= 1;
            }
        } else return null;
        if (close + 1 >= end or t[close + 1] != '(') return null;
        i = close + 2;
        nested = 0;
        const last = while (i < @min(end, close + max_link_url)) : (i += 1) {
            if (t[i] == '(') nested += 1 else if (t[i] == ')') {
                if (nested == 0) break i;
                nested -= 1;
            } else if (t[i] == '\n') return null;
        } else return null;
        // A title after the address is left out.
        const url_end = std.mem.indexOfScalarPos(u8, t[0..last], close + 2, ' ') orelse last;
        return .{ .text = .{ open + 1, close }, .url = .{ close + 2, url_end }, .end = last + 1 };
    }
};

// ---------------------------------------------------------------- tests

/// Rows as text: `{b:…}` marks a style, for tests.
fn show(gpa: std.mem.Allocator, pieces: []const []const u8, width: usize) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var s = Stream.init(gpa);
    defer s.deinit();
    var rows: std.ArrayList(Row) = .empty;
    for (pieces) |p| try s.feed(arena.allocator(), p, width, &rows);
    try s.finish(arena.allocator(), width, &rows);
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
            if (!styled) {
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
        }
    }
}

test "R6: tables and lists stay inside narrow widths" {
    const gpa = std.testing.allocator;
    const t = "| name | what it does |\n|---|---|\n| 日本語日本語 | a long text with many words |\n\n1. a list item with 日本語日本語\n> > deep quote of some length";
    for (1..60) |w| gpa.free(try show(gpa, &.{t}, w));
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

test "emphasis marks without an end cost linear time" {
    const gpa = std.testing.allocator;
    const n = max_block_bytes - 8;
    const text = try gpa.alloc(u8, n);
    defer gpa.free(text);
    for ([_][]const u8{ " *a", "_a ", "**a ", "`a", "[", "![a](", "*a**b", "~~a " }) |p| {
        for (text, 0..) |*b, i| b.* = p[i % p.len];
        const t0 = std.Io.Timestamp.now(std.testing.io, .awake).toMilliseconds();
        gpa.free(try show(gpa, &.{text}, 80));
        const ms = std.Io.Timestamp.now(std.testing.io, .awake).toMilliseconds() - t0;
        errdefer std.debug.print("{s}: {d} ms\n", .{ p, ms });
        try std.testing.expect(ms < 5_000);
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
            const whole = try show(gpa, &.{text}, width);
            defer gpa.free(whole);
            const cut = if (text.len == 0) 0 else smith.index(text.len);
            const parts = try show(gpa, &.{ text[0..cut], text[cut..] }, width);
            defer gpa.free(parts);
            try std.testing.expectEqualStrings(whole, parts);
        }
    };
    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{
        "# a\n- b\n> c\n```zig\nfn\n", "|a|b|\n|-|-|\n|c|", "**a *b* `c` [d](e)**",
    }) ++ @import("fuzz_corpus").markdown_render.*) });
}
