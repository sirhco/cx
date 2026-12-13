//! The composer's text: editing, the cursor, earlier prompts, and its rows on screen. The text
//! is always sanitized (`shared.sanitize`): the decoder gives no control characters, and pastes
//! go through `cleanPaste`.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const keys = @import("keys.zig");
const style = @import("style.zig");
const width_mod = @import("width.zig");
const Row = @import("wrap.zig").Row;
const Cursor = @import("live.zig").Cursor;
const Span = style.Span;

pub const max_bytes = 256 << 10;
pub const max_history = 200;
pub const max_history_bytes = 1 << 20;

pub const Result = enum { handled, ignored, too_long };

pub const Editor = struct {
    gpa: std.mem.Allocator,
    text: std.ArrayList(u8) = .empty,
    /// A byte index between two characters.
    cursor: usize = 0,
    /// The column that Up and Down try to keep.
    goal: ?usize = null,
    /// Earlier prompts, oldest first.
    history: std.ArrayList([]u8) = .empty,
    history_bytes: usize = 0,
    /// The prompt shown instead of the draft, and that draft.
    browsing: ?usize = null,
    draft: []u8 = &.{},

    pub fn init(gpa: std.mem.Allocator) Editor {
        return .{ .gpa = gpa };
    }

    pub fn deinit(e: *Editor) void {
        e.text.deinit(e.gpa);
        e.gpa.free(e.draft);
        e.clearHistory();
        e.history.deinit(e.gpa);
        e.* = undefined;
    }

    pub fn clear(e: *Editor) void {
        e.text.clearRetainingCapacity();
        e.cursor = 0;
        e.goal = null;
        e.stopBrowsing();
    }

    /// Replaces the text; the cursor goes to its end.
    pub fn set(e: *Editor, text: []const u8) !void {
        std.debug.assert(text.len <= max_bytes);
        e.clear();
        try e.text.appendSlice(e.gpa, text);
        e.cursor = text.len;
    }

    /// Puts `text` in at the cursor, all of it or nothing.
    pub fn insert(e: *Editor, text: []const u8) !Result {
        if (text.len > max_bytes -| e.text.items.len) return .too_long;
        try e.text.insertSlice(e.gpa, e.cursor, text);
        e.cursor += text.len;
        e.changed();
        return .handled;
    }

    /// Replaces the bytes from `start` to the cursor.
    pub fn replace(e: *Editor, start: usize, text: []const u8) !Result {
        if (e.text.items.len - (e.cursor - start) + text.len > max_bytes) return .too_long;
        e.remove(start, e.cursor);
        return e.insert(text);
    }

    /// Remembers a sent prompt, unless the composer could not hold it: one from `cx ask` can be
    /// longer. The same one twice in a row counts once.
    pub fn remember(e: *Editor, prompt: []const u8) !void {
        if (e.history.items.len > 0 and std.mem.eql(u8, e.history.items[e.history.items.len - 1], prompt)) return;
        if (prompt.len == 0 or prompt.len > max_bytes) return;
        while (e.history.items.len == max_history or e.history_bytes + prompt.len > max_history_bytes) {
            const old = e.history.orderedRemove(0);
            e.history_bytes -= old.len;
            e.gpa.free(old);
        }
        const copy = try e.gpa.dupe(u8, prompt);
        errdefer e.gpa.free(copy);
        try e.history.append(e.gpa, copy);
        e.history_bytes += copy.len;
        e.stopBrowsing();
    }

    pub fn clearHistory(e: *Editor) void {
        for (e.history.items) |h| e.gpa.free(h);
        e.history.clearRetainingCapacity();
        e.history_bytes = 0;
        e.browsing = null;
    }

    /// Handles an editing key. Enter alone, Esc, Tab, Page Up and Page Down, and the Ctrl keys
    /// that do not edit are `ignored`.
    pub fn key(e: *Editor, k: keys.Key) !Result {
        const t = e.text.items;
        const word = k.ctrl or k.alt;
        switch (k.code) {
            .char => |c| {
                if (k.ctrl and !k.alt) switch (c) {
                    'a' => e.move(e.lineStart()),
                    'e' => e.move(e.lineEnd()),
                    'b' => e.move(width_mod.unitBefore(t, e.cursor)),
                    'f' => e.move(e.cursor + width_mod.unitAt(t, e.cursor).len),
                    'j' => return e.insert("\n"),
                    'w' => e.remove(e.blankBefore(), e.cursor),
                    'u' => e.remove(e.lineStart(), e.cursor),
                    'k' => {
                        const end = e.lineEnd();
                        e.remove(e.cursor, if (end == e.cursor) @min(end + 1, t.len) else end);
                    },
                    else => return .ignored,
                } else if (k.alt) switch (c) {
                    'b' => e.move(e.wordBefore()),
                    'f' => e.move(e.wordAfter()),
                    'd' => e.remove(e.cursor, e.wordAfter()),
                    else => return .ignored,
                } else {
                    var buf: [4]u8 = undefined;
                    const n = std.unicode.utf8Encode(c, &buf) catch return .ignored;
                    var out: std.ArrayList(u8) = .empty;
                    defer out.deinit(e.gpa);
                    // A typed character can be a bidirectional control.
                    var s: shared.sanitize.Stream = .{};
                    try s.feed(e.gpa, &out, buf[0..n]);
                    return e.insert(out.items);
                }
            },
            .enter => return if (k.alt or k.shift or k.ctrl) e.insert("\n") else .ignored,
            .backspace => e.remove(if (word) e.wordBefore() else width_mod.unitBefore(t, e.cursor), e.cursor),
            .delete => e.remove(e.cursor, if (word) e.wordAfter() else e.cursor + width_mod.unitAt(t, e.cursor).len),
            .left => e.move(if (word) e.wordBefore() else width_mod.unitBefore(t, e.cursor)),
            .right => e.move(if (word) e.wordAfter() else e.cursor + width_mod.unitAt(t, e.cursor).len),
            .home => e.move(e.lineStart()),
            .end => e.move(e.lineEnd()),
            .up => {
                const start = e.lineStart();
                if (start == 0) return e.older();
                e.vertical(lineStartAt(t, start - 1));
            },
            .down => {
                const end = e.lineEnd();
                if (end == t.len) return e.newer();
                e.vertical(end + 1);
            },
            .tab, .esc, .page_up, .page_down => return .ignored,
        }
        return .handled;
    }

    fn changed(e: *Editor) void {
        e.goal = null;
        e.stopBrowsing();
    }

    fn stopBrowsing(e: *Editor) void {
        e.browsing = null;
        e.gpa.free(e.draft);
        e.draft = &.{};
    }

    fn move(e: *Editor, to: usize) void {
        e.cursor = to;
        e.goal = null;
    }

    fn remove(e: *Editor, from: usize, to: usize) void {
        if (from == to) return;
        e.text.replaceRangeAssumeCapacity(from, to - from, "");
        e.cursor = from;
        e.changed();
    }

    fn lineStartAt(t: []const u8, at: usize) usize {
        return if (std.mem.lastIndexOfScalar(u8, t[0..at], '\n')) |nl| nl + 1 else 0;
    }
    fn lineStart(e: *const Editor) usize {
        return lineStartAt(e.text.items, e.cursor);
    }
    fn lineEnd(e: *const Editor) usize {
        return std.mem.indexOfScalarPos(u8, e.text.items, e.cursor, '\n') orelse e.text.items.len;
    }

    /// To the goal column of the line that starts at `start`.
    fn vertical(e: *Editor, start: usize) void {
        const t = e.text.items;
        const goal = e.goal orelse width_mod.columns(t[e.lineStart()..e.cursor]);
        const end = std.mem.indexOfScalarPos(u8, t, start, '\n') orelse t.len;
        e.cursor = start + width_mod.prefix(t[start..end], goal).len;
        e.goal = goal;
    }

    fn older(e: *Editor) !Result {
        const at = e.browsing orelse e.history.items.len;
        if (at == 0) return .handled;
        if (e.browsing == null) e.draft = try e.gpa.dupe(u8, e.text.items);
        try e.show(at - 1, e.history.items[at - 1]);
        return .handled;
    }

    fn newer(e: *Editor) !Result {
        const at = e.browsing orelse return .handled;
        if (at + 1 < e.history.items.len) {
            try e.show(at + 1, e.history.items[at + 1]);
        } else {
            try e.show(null, e.draft);
            e.stopBrowsing();
        }
        return .handled;
    }

    fn show(e: *Editor, at: ?usize, text: []const u8) !void {
        try e.text.ensureTotalCapacity(e.gpa, text.len);
        e.text.clearRetainingCapacity();
        e.text.appendSliceAssumeCapacity(text);
        e.cursor = text.len;
        e.goal = null;
        e.browsing = at;
    }

    /// Letters, digits, `_` and everything that is not ASCII make a word.
    fn inWord(b: u8) bool {
        return std.ascii.isAlphanumeric(b) or b == '_' or b >= 0x80;
    }
    fn wordBefore(e: *const Editor) usize {
        const t = e.text.items;
        var i = e.cursor;
        while (i > 0 and !inWord(t[i - 1])) i -= 1;
        while (i > 0 and inWord(t[i - 1])) i -= 1;
        return i;
    }
    fn wordAfter(e: *const Editor) usize {
        const t = e.text.items;
        var i = e.cursor;
        while (i < t.len and !inWord(t[i])) i += 1;
        while (i < t.len and inWord(t[i])) i += 1;
        return i;
    }
    fn blankBefore(e: *const Editor) usize {
        const t = e.text.items;
        var i = e.cursor;
        while (i > 0 and std.ascii.isWhitespace(t[i - 1])) i -= 1;
        while (i > 0 and !std.ascii.isWhitespace(t[i - 1])) i -= 1;
        return i;
    }

    pub const View = struct { rows: []const Row, cursor: Cursor };

    /// The rows of the text at `width` columns, at most `max_rows`, with the cursor's among them.
    pub fn view(e: *const Editor, arena: std.mem.Allocator, width: usize, max_rows: usize) !View {
        const t = e.text.items;
        const mark = 2;
        const room = @max(width, mark + 2) - mark;
        // Where each row starts and ends.
        var ranges: std.ArrayList([2]usize) = .empty;
        var cursor: Cursor = .{ .row = 0, .col = mark };
        var start: usize = 0;
        var col: usize = 0;
        var i: usize = 0;
        while (true) {
            const unit: width_mod.Unit = if (i < t.len and t[i] == '\t') .{ .len = 1, .cols = 1 } else width_mod.unitAt(t, i);
            if (i < t.len and t[i] != '\n' and col + unit.cols > room) {
                try ranges.append(arena, .{ start, i });
                start = i;
                col = 0;
            }
            if (i == e.cursor) cursor = .{ .row = ranges.items.len, .col = mark + col };
            if (i == t.len) break;
            if (t[i] == '\n') {
                try ranges.append(arena, .{ start, i });
                start = i + 1;
                col = 0;
                i += 1;
                continue;
            }
            col += unit.cols;
            i += unit.len;
        }
        try ranges.append(arena, .{ start, t.len });

        const top = (cursor.row + 1) -| @max(max_rows, 1);
        const shown = ranges.items[top..@min(top + @max(max_rows, 1), ranges.items.len)];
        const rows = try arena.alloc(Row, shown.len);
        for (rows, shown, top..) |*r, range, n| {
            const text = try arena.dupe(u8, t[range[0]..range[1]]);
            // One column in the composer, so that the cursor can be counted.
            std.mem.replaceScalar(u8, text, '\t', ' ');
            const spans = try arena.dupe(Span, &.{ .{ .text = if (n == 0) "> " else "  ", .style = .{ .fg = .cyan } }, .{ .text = text } });
            r.* = .{ .spans = spans, .cols = mark + width_mod.columns(text) };
        }
        cursor.row -= top;
        return .{ .rows = rows, .cursor = cursor };
    }
};

/// Pasted bytes as text: terminals send line breaks as `\r`. Caller owns it.
pub fn cleanPaste(gpa: std.mem.Allocator, raw: []const u8) ![]u8 {
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(gpa);
    try lines.ensureTotalCapacity(gpa, raw.len);
    for (raw, 0..) |b, i| {
        if (b == '\n' and i > 0 and raw[i - 1] == '\r') continue;
        lines.appendAssumeCapacity(if (b == '\r') '\n' else b);
    }
    return shared.sanitize.strip(gpa, lines.items);
}

// ---------------------------------------------------------------- tests

/// Types `input` as a terminal would send it.
fn typeBytes(e: *Editor, input: []const u8) !void {
    var d: keys.Decoder = .{};
    var in = input;
    while (d.next(&in)) |ev| if (ev == .key) {
        _ = try e.key(ev.key);
    };
}

test "R24: keys and the text and cursor they give" {
    const left = "\x1b[D";
    const cases = [_]struct { in: []const u8, want: []const u8 }{
        .{ .in = "abc" ++ left ++ "X", .want = "abX|c" },
        .{ .in = "日e\u{301}👩‍💻" ++ left ++ left ++ "|", .want = "日||e\u{301}👩‍💻" },
        .{ .in = "日e\u{301}👩‍💻\x7f\x7f", .want = "日|" },
        .{ .in = "one two\x1bb\x1bb\x1bf!", .want = "one!| two" },
        .{ .in = "one two.x\x17", .want = "one |" },
        .{ .in = "one two.x\x1b\x7f", .want = "one two.|" },
        .{ .in = "one two\x1b[1;5D\x0b", .want = "one |" },
        .{ .in = "a\nbc" ++ left ++ "\x15", .want = "a\n|c" },
        .{ .in = "a\x1b\rb\x1b[13;2uc\nd", .want = "a\nb\nc\nd|" },
        .{ .in = "a\nb\x01\x1b[3~\x01\x1b[D\x0b", .want = "a|" },
        .{ .in = "abcd\nx\nabcd\x1b[A\x1b[A!", .want = "abcd!|\nx\nabcd" },
        .{ .in = "abcd\nx\x01\x1b[A\x05\x1b[B!", .want = "abcd\nx!|" },
        .{ .in = "\x7f\x17\x15\x0b\x1b[3~" ++ left ++ "\x1b[C", .want = "|" },
        .{ .in = "a\u{202e}b", .want = "ab|" },
    };
    for (cases) |c| {
        errdefer std.debug.print("keys: {any}\n", .{c.in});
        var e = Editor.init(std.testing.allocator);
        defer e.deinit();
        try typeBytes(&e, c.in);
        var buf: [128]u8 = undefined;
        const got = try std.fmt.bufPrint(&buf, "{s}|{s}", .{ e.text.items[0..e.cursor], e.text.items[e.cursor..] });
        try std.testing.expectEqualStrings(c.want, got);
    }
}

test "R24: earlier prompts, the draft, and the limits" {
    const gpa = std.testing.allocator;
    var e = Editor.init(gpa);
    defer e.deinit();
    for ([_][]const u8{ "one", "two\nlines", "two\nlines" }) |p| try e.remember(p);
    try e.set("draft");
    try typeBytes(&e, "\x1b[A");
    try std.testing.expectEqualStrings("two\nlines", e.text.items);
    try typeBytes(&e, "\x1b[A\x1b[A\x1b[A");
    try std.testing.expectEqualStrings("one", e.text.items);
    try typeBytes(&e, "\x1b[B\x1b[B");
    try std.testing.expectEqualStrings("draft", e.text.items);
    // Editing a recalled prompt makes it the draft.
    try typeBytes(&e, "\x1b[A!\x1b[B");
    try std.testing.expectEqualStrings("two\nlines!", e.text.items);

    const big = try gpa.alloc(u8, max_bytes);
    defer gpa.free(big);
    @memset(big, 'x');
    e.clear();
    try std.testing.expectEqual(Result.handled, try e.insert(big));
    try std.testing.expectEqual(Result.too_long, try e.insert("y"));
    try std.testing.expectEqual(max_bytes, e.text.items.len);
    for (0..max_history + 5) |i| {
        var buf: [8]u8 = undefined;
        try e.remember(try std.fmt.bufPrint(&buf, "{d}", .{i}));
    }
    try std.testing.expectEqual(@as(usize, max_history), e.history.items.len);
    for (0..8) |i| {
        big[0] = @intCast('a' + i);
        try e.remember(big);
    }
    try std.testing.expect(e.history_bytes <= max_history_bytes);
}

test "R24: a message that the composer cannot hold is not recalled" {
    const gpa = std.testing.allocator;
    var e = Editor.init(gpa);
    defer e.deinit();
    const big = try gpa.alloc(u8, max_bytes + 1);
    defer gpa.free(big);
    @memset(big, 'x');
    try e.remember("short");
    try e.remember(big);
    _ = try e.key(.{ .code = .up });
    try std.testing.expectEqualStrings("short", e.text.items);
    try e.remember(big[0..max_bytes]);
    _ = try e.key(.{ .code = .up });
    try std.testing.expectEqual(max_bytes, e.text.items.len);
    try std.testing.expectEqual(.too_long, try e.insert("y"));
}

test "R25: a paste keeps its lines" {
    const t = try cleanPaste(std.testing.allocator, "a\r\nb\rc\n\x1b[31md\te");
    defer std.testing.allocator.free(t);
    try std.testing.expectEqualStrings("a\nb\nc\nd\te", t);
}

test "R6: the view has the cursor's row, and no row is too wide" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    const empty = try e.view(a, 20, 10);
    try std.testing.expect(empty.rows.len == 1 and empty.cursor.col == 2);
    _ = try e.insert("abcdef");
    var v = try e.view(a, 6, 10);
    try std.testing.expectEqualStrings("ef", v.rows[1].spans[1].text);
    try std.testing.expectEqual(Cursor{ .row = 1, .col = 4 }, v.cursor);
    // At the end of a full row the cursor stays on it.
    e.clear();
    _ = try e.insert("abcd");
    v = try e.view(a, 6, 10);
    try std.testing.expectEqual(Cursor{ .row = 0, .col = 6 }, v.cursor);
    e.clear();
    for (0..100) |_| _ = try e.insert("日本語\tabc\n");
    for (4..60) |w| {
        v = try e.view(a, w, 10);
        try std.testing.expect(v.rows.len == 10 and v.cursor.row == 9 and v.cursor.col == 2);
        for (v.rows) |r| try std.testing.expect(r.cols <= w);
    }
}

test "R7: the cursor is never past the end of its row as painted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    // At 6 columns a row has room for 4: blanks at the end, tabs, empty rows, full rows.
    for ([_][]const u8{
        "",           "   ",      "ab  ",       "abcd", "abcd ",    "abcd    ",
        "abc\t",      "\t\t\t\t", "\t\t\t\t\t", "\n",   "\n\n  \n", "abcd\n",
        "abcd\nabcd",
        "日本",
        "日本 ",
        "a日本\t",
        "日\t\u{301}\t ",
        "\u{301}\t\u{200d}👩\u{200d}\t",
        "e\u{301}  ",
        "👩‍💻👩‍💻  ",
        "🇯🇵\t🇯🇵 ",
        "❤️ 1️⃣ ",
    }) |text| for ([_]usize{ 1, 4, 5, 6, 7, 40 }) |w| for ([_]usize{ 0, 1, 2, 10 }) |max_rows| {
        errdefer std.debug.print("text: {any}, width {d}, rows {d}\n", .{ text, w, max_rows });
        try e.set(text);
        for (0..text.len + 1) |at| {
            e.cursor = at;
            const v = try e.view(a, w, max_rows);
            // What the terminal gets for the cursor's row, measured as `Live` does.
            var painted: std.ArrayList(u8) = .empty;
            for (v.rows[v.cursor.row].spans) |s| try painted.appendSlice(a, s.text);
            const cols = width_mod.columns(painted.items);
            try std.testing.expectEqual(cols, v.rows[v.cursor.row].cols);
            try std.testing.expect(v.cursor.col <= cols);
            // Blanks just typed are painted: the cursor is right after them.
            if (at == text.len) try std.testing.expectEqual(cols, v.cursor.col);
        }
    };
}
