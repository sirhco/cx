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
    /// A byte index. After a move or a removal it is between two shown characters; after an
    /// insertion it is right behind the new text, even when that joins what follows: the parts of
    /// a flag or an emoji are typed one by one.
    cursor: usize = 0,
    /// The column that Up and Down try to keep.
    goal: ?usize = null,
    /// Earlier prompts and displaced drafts, oldest first.
    history: std.ArrayList(Entry) = .empty,
    history_bytes: usize = 0,
    /// The prompt shown instead of the draft, and that draft. While one is shown, `history` has
    /// room for one more entry, so that the draft can always go there.
    browsing: ?usize = null,
    draft: []u8 = &.{},

    /// `unsent`: a displaced draft, or a message that could not be sent. There is no other copy.
    const Entry = struct { text: []u8, unsent: bool };

    pub fn init(gpa: std.mem.Allocator) Editor {
        return .{ .gpa = gpa };
    }

    pub fn deinit(e: *Editor) void {
        e.text.deinit(e.gpa);
        e.clearHistory();
        e.history.deinit(e.gpa);
        e.* = undefined;
    }

    /// Empties the text. A draft behind a recalled prompt goes to the history.
    pub fn clear(e: *Editor) void {
        e.text.clearRetainingCapacity();
        e.cursor = 0;
        e.changed();
    }

    /// Replaces the text; the cursor goes to its end.
    pub fn set(e: *Editor, text: []const u8) !void {
        std.debug.assert(text.len <= max_bytes);
        try e.text.ensureTotalCapacity(e.gpa, text.len);
        e.clear();
        e.text.appendSliceAssumeCapacity(text);
        e.cursor = text.len;
    }

    /// Puts `text` in at the cursor, all of it or nothing.
    pub fn insert(e: *Editor, text: []const u8) !Result {
        if (text.len > max_bytes -| e.text.items.len) return .too_long;
        if (text.len == 0) return .handled;
        try e.text.insertSlice(e.gpa, e.cursor, text);
        e.cursor += text.len;
        e.changed();
        return .handled;
    }

    /// Replaces the bytes from `start` to the cursor.
    pub fn replace(e: *Editor, start: usize, text: []const u8) !Result {
        if (e.text.items.len - (e.cursor - start) + text.len > max_bytes) return .too_long;
        try e.text.ensureUnusedCapacity(e.gpa, text.len);
        e.text.replaceRangeAssumeCapacity(start, e.cursor - start, text);
        e.cursor = start + text.len;
        e.changed();
        return .handled;
    }

    /// Remembers a sent prompt, unless the composer could not hold it: one from `cx ask` can be
    /// longer. The same one twice in a row counts once. An earlier prompt that is shown stays, and
    /// so does the draft behind it; without a draft, Up starts from the newest prompt again.
    pub fn remember(e: *Editor, prompt: []const u8) !void {
        for (e.history.items) |*h| if (h.unsent and std.mem.eql(u8, h.text, prompt)) {
            h.unsent = false;
        };
        if (e.newestIs(prompt) != null) return;
        if (prompt.len == 0 or prompt.len > max_bytes) return;
        try e.history.ensureUnusedCapacity(e.gpa, 2); // this one, and later the draft
        const copy = try e.gpa.dupe(u8, prompt);
        if (e.draft.len == 0) e.stopBrowsing();
        e.push(.{ .text = copy, .unsent = false });
    }

    /// `prompt` was remembered, but not sent after all: it stays like a displaced draft.
    pub fn notSent(e: *Editor, prompt: []const u8) !void {
        var i = e.history.items.len;
        while (i > 0) : (i -= 1) {
            const h = &e.history.items[i - 1];
            if (!std.mem.eql(u8, h.text, prompt)) continue;
            h.unsent = true;
            return;
        }
        // Displaced drafts can have pushed it out since.
        try e.history.ensureUnusedCapacity(e.gpa, 2); // this one, and later the draft
        e.push(.{ .text = try e.gpa.dupe(u8, prompt), .unsent = true });
    }

    fn newestIs(e: *Editor, text: []const u8) ?*Entry {
        if (e.history.items.len == 0) return null;
        const entry = &e.history.items[e.history.items.len - 1];
        return if (std.mem.eql(u8, entry.text, text)) entry else null;
    }

    /// Adds `entry`, which the history then owns, and drops the oldest ones beyond the limits,
    /// sent ones first, but not the one that is shown: the limits have room for that and a new one.
    fn push(e: *Editor, entry: Entry) void {
        comptime std.debug.assert(max_history >= 2 and max_history_bytes >= 2 * max_bytes);
        while (e.history.items.len >= max_history or e.history_bytes + entry.text.len > max_history_bytes) {
            const i = for (e.history.items, 0..) |h, i| {
                if (!h.unsent and i != e.browsing) break i;
            } else @intFromBool(e.browsing == 0);
            e.drop(i);
            if (e.browsing) |*b| b.* -= @intFromBool(i < b.*);
        }
        e.history.appendAssumeCapacity(entry);
        e.history_bytes += entry.text.len;
    }

    fn drop(e: *Editor, i: usize) void {
        const old = e.history.orderedRemove(i);
        e.history_bytes -= old.text.len;
        e.gpa.free(old.text);
    }

    /// For another session: drops the prompts that were sent in this one. The text stays, and so
    /// do drafts that were displaced, the one behind a recalled prompt included.
    pub fn forgetSent(e: *Editor) void {
        e.changed();
        var i: usize = 0;
        while (i < e.history.items.len) if (e.history.items[i].unsent) {
            i += 1;
        } else e.drop(i);
    }

    /// Up then gives the displaced drafts before the prompts.
    pub fn draftsFirst(e: *Editor) void {
        std.debug.assert(e.browsing == null);
        std.sort.insertion(Entry, e.history.items, {}, struct {
            fn older(_: void, a: Entry, b: Entry) bool {
                return !a.unsent and b.unsent;
            }
        }.older);
    }

    pub fn clearHistory(e: *Editor) void {
        for (e.history.items) |h| e.gpa.free(h.text);
        e.history.clearRetainingCapacity();
        e.history_bytes = 0;
        e.stopBrowsing();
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
                    'f' => e.move(e.unitAfter()),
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
            .delete => e.remove(e.cursor, if (word) e.wordAfter() else e.unitAfter()),
            .left => e.move(if (word) e.wordBefore() else width_mod.unitBefore(t, e.cursor)),
            .right => e.move(if (word) e.wordAfter() else e.unitAfter()),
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

    /// The text is not the recalled prompt any more: it is the draft now, and the one before it
    /// becomes the newest entry, unless it is blank or there already.
    fn changed(e: *Editor) void {
        e.goal = null;
        if (e.browsing != null and std.mem.trim(u8, e.draft, &std.ascii.whitespace).len > 0) {
            if (e.newestIs(e.draft)) |entry| entry.unsent = true else {
                const draft = e.draft;
                e.draft = &.{};
                e.browsing = null;
                e.push(.{ .text = draft, .unsent = true });
            }
        }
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
        // What is left on both sides can join.
        e.cursor = if (from == 0) 0 else unitEnd(e.text.items, width_mod.unitBefore(e.text.items, from));
        e.changed();
    }

    /// The unit at `i`, as the composer shows it: a tab has one column, so that the cursor can be
    /// counted.
    fn unitAt(t: []const u8, i: usize) width_mod.Unit {
        return if (i < t.len and t[i] == '\t') .{ .len = 1, .cols = 1 } else width_mod.unitAt(t, i);
    }
    fn unitEnd(t: []const u8, start: usize) usize {
        return start + unitAt(t, start).len;
    }
    /// The start of the unit that `at` is inside of, or `at` when it is between two.
    fn unitStart(t: []const u8, at: usize) usize {
        const before = width_mod.unitBefore(t, at);
        return if (unitEnd(t, before) == at) at else before;
    }
    fn unitAfter(e: *const Editor) usize {
        return unitEnd(e.text.items, unitStart(e.text.items, e.cursor));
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
        const goal = e.goal orelse goal: {
            const here = unitStart(t, e.cursor);
            var cols: usize = 0;
            var i = e.lineStart();
            while (i < here) : (i = unitEnd(t, i)) cols += unitAt(t, i).cols;
            break :goal cols;
        };
        var left = goal;
        var i = start;
        while (i < t.len and t[i] != '\n') : (i = unitEnd(t, i)) {
            const cols = unitAt(t, i).cols;
            if (cols > left) break;
            left -= cols;
        }
        e.cursor = i;
        e.goal = goal;
    }

    fn older(e: *Editor) !Result {
        const at = e.browsing orelse e.history.items.len;
        if (at == 0) return .handled;
        const prompt = e.history.items[at - 1].text;
        if (e.browsing == null) {
            try e.text.ensureTotalCapacity(e.gpa, prompt.len);
            try e.history.ensureUnusedCapacity(e.gpa, 1);
            e.draft = try e.gpa.dupe(u8, e.text.items);
        }
        try e.show(at - 1, prompt);
        return .handled;
    }

    fn newer(e: *Editor) !Result {
        const at = e.browsing orelse return .handled;
        if (at + 1 < e.history.items.len) {
            try e.show(at + 1, e.history.items[at + 1].text);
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
        return unitStart(t, i);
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
        return unitStart(t, i);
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
            const unit = unitAt(t, i);
            if (i < t.len and t[i] != '\n' and col + unit.cols > room) {
                try ranges.append(arena, .{ start, i });
                start = i;
                col = 0;
            }
            // Inside a unit it is shown at its start.
            if (i <= e.cursor) cursor = .{ .row = ranges.items.len, .col = mark + col };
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
            // As `unitAt` counts it.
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
    while (d.next(&in)) |ev| switch (ev) {
        .key => |k| _ = try e.key(k),
        .paste => |text| _ = try e.insert(text),
        else => {},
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
        // A tab has the column that it is shown with.
        .{ .in = "\x1b[200~\t\tfoo\x1b[201~\nabcdef\x01\x1b[A!", .want = "!|\t\tfoo\nabcdef" },
        .{ .in = "\x1b[200~\t\tfoo\x1b[201~\nabcdef\x1b[A\x01\x1b[C\x1b[C\x1b[C\x1b[B!", .want = "\t\tfoo\nabc!|def" },
        // Word moves and removals end between characters.
        .{ .in = "a (\u{301}x\x1bb!", .want = "a !|(\u{301}x" },
        .{ .in = "a \u{301}x\x17", .want = "a|" },
        .{ .in = "🇯a🇵" ++ left ++ "\x7f!", .want = "🇯🇵!|" },
        .{ .in = "🇯🇵🇸🇪\x01🇺\x1b[C!", .want = "🇺🇯!|🇵🇸🇪" },
        // Typed text stays together, also when its first part joins what follows.
        .{ .in = "🇯🇵\x01🇺🇸", .want = "🇺🇸|🇯🇵" },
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

test "R6: inside a joined character the cursor is shown at its start" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    for (0..20) |_| _ = try e.insert("line\n");
    try typeBytes(&e, "ab🇯🇵\x1b[D🇺");
    const all = try e.view(a, 20, 100);
    try std.testing.expectEqual(Cursor{ .row = 20, .col = 4 }, all.cursor);
    const some = try e.view(a, 20, 5);
    try std.testing.expectEqual(Cursor{ .row = 4, .col = 4 }, some.cursor);
    try std.testing.expectEqualStrings("ab🇺🇯🇵", some.rows[4].spans[1].text);
}

test "R24: a draft that an edited prompt displaces is the newest entry" {
    const up: keys.Key = .{ .code = .up };
    const down: keys.Key = .{ .code = .down };
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    try e.remember("old");
    try e.set("draft");
    _ = try e.key(up);
    try typeBytes(&e, "!");
    _ = try e.key(down);
    try std.testing.expectEqualStrings("old!", e.text.items);
    _ = try e.key(up);
    try std.testing.expectEqualStrings("draft", e.text.items);
    _ = try e.key(up);
    try std.testing.expectEqualStrings("old", e.text.items);
    // Sending or clearing a recalled prompt displaces the draft too.
    e.clear();
    _ = try e.key(up);
    try std.testing.expectEqualStrings("old!", e.text.items);
    // Blanks are not worth an entry, and none is there twice in a row.
    e.clear();
    for ([_][]const u8{ " \n\t", "", "old!" }) |draft| {
        const before = e.history.items.len;
        try e.set(draft);
        _ = try e.key(up);
        try typeBytes(&e, "\x7f");
        try std.testing.expectEqual(before, e.history.items.len);
    }
}

test "R24: a prompt remembered while an earlier one is shown keeps the draft" {
    const up: keys.Key = .{ .code = .up };
    const down: keys.Key = .{ .code = .down };
    const gpa = std.testing.allocator;
    var e = Editor.init(gpa);
    defer e.deinit();
    try e.remember("one");
    try e.remember("two");
    try e.set("draft");
    _ = try e.key(up);
    try e.remember("three");
    try std.testing.expectEqualStrings("two", e.text.items);
    for ([_][]const u8{ "three", "draft" }) |want| {
        _ = try e.key(down);
        try std.testing.expectEqualStrings(want, e.text.items);
    }
    // Entries that are dropped meanwhile do not move the place in the history, and the one shown
    // is not dropped.
    for ([_]usize{ 1, 5, max_history }) |ups| {
        e.clearHistory();
        var buf: [16]u8 = undefined;
        for (0..max_history) |i| try e.remember(try std.fmt.bufPrint(&buf, "{d}", .{i}));
        try e.set("draft");
        for (0..ups) |_| _ = try e.key(up);
        for (0..3) |i| try e.remember(try std.fmt.bufPrint(&buf, "new {d}", .{i}));
        try std.testing.expectEqual(@as(usize, max_history), e.history.items.len);
        try std.testing.expectEqualStrings(e.text.items, e.history.items[e.browsing.?].text);
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&buf, "{d}", .{max_history - ups}), e.text.items);
        _ = try e.key(down);
        const next = if (ups == 1) "new 0" else try std.fmt.bufPrint(&buf, "{d}", .{if (ups == max_history) 4 else max_history - ups + 1});
        try std.testing.expectEqualStrings(next, e.text.items);
        for (0..max_history) |_| _ = try e.key(down);
        try std.testing.expectEqualStrings("draft", e.text.items);
    }
    // By bytes.
    e.clearHistory();
    const big = try gpa.alloc(u8, max_bytes);
    defer gpa.free(big);
    for (0..4) |i| {
        @memset(big, @intCast('a' + i));
        try e.remember(big);
    }
    for (0..4) |_| _ = try e.key(up);
    @memset(big, 'z');
    try e.remember(big);
    try std.testing.expect(e.history_bytes <= max_history_bytes);
    try std.testing.expectEqualStrings(e.text.items, e.history.items[e.browsing.?].text);
    for (0..4) |_| _ = try e.key(down);
    try std.testing.expectEqualStrings("draft", e.text.items);
}

test "R24: clearing the history while a prompt of it is shown" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    try e.remember("one");
    try e.set("draft");
    _ = try e.key(.{ .code = .up });
    e.clearHistory();
    try std.testing.expectEqual(@as(usize, 0), e.draft.len);
    try e.remember("two");
    _ = try e.key(.{ .code = .up });
    try std.testing.expectEqualStrings("two", e.text.items);
    _ = try e.key(.{ .code = .down });
    try std.testing.expectEqualStrings("one", e.text.items);
}

test "R24, R27: for another session only drafts that were never sent stay" {
    const up: keys.Key = .{ .code = .up };
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    try e.remember("one");
    try e.set("lost?");
    _ = try e.key(up);
    try e.set("two");
    try e.remember("two");
    e.clear();
    // The same text as the newest prompt, not sent again; and it is still behind a recalled one.
    try e.set("two");
    _ = try e.key(up);
    e.forgetSent();
    try std.testing.expectEqualStrings("two", e.text.items); // the recalled one
    e.clear();
    // However many prompts the other session has, the drafts stay and come first.
    var buf: [16]u8 = undefined;
    for (0..max_history + 5) |i| try e.remember(try std.fmt.bufPrint(&buf, "{d}", .{i}));
    e.draftsFirst();
    try std.testing.expectEqual(@as(usize, max_history), e.history.items.len);
    for ([_][]const u8{ "two", "lost?", "204", "203" }) |want| {
        _ = try e.key(up);
        try std.testing.expectEqualStrings(want, e.text.items);
    }
    // Sent by now, so it goes with the others.
    e.clear();
    try e.remember("lost?");
    e.forgetSent();
    for (0..2) |_| {
        _ = try e.key(up);
        try std.testing.expectEqualStrings("two", e.text.items);
    }
    e.clear();
    // Drafts alone keep to the limit too.
    for (0..max_history + 5) |i| {
        try e.set(try std.fmt.bufPrint(&buf, "draft {d}", .{i}));
        _ = try e.key(up);
        e.clear();
    }
    try std.testing.expectEqual(@as(usize, max_history), e.history.items.len);
}

/// What the editor should do, written for clarity only: every step looks at the whole text.
const Model = struct {
    a: std.mem.Allocator,
    text: []const u8 = "",
    at: usize = 0,
    goal: ?usize = null,
    past: std.ArrayList([]const u8) = .empty,
    shown: ?usize = null,
    draft: []const u8 = "",

    /// The last place between two characters up to `at`, and the first one from `at` on.
    fn around(m: *const Model, at: usize) [2]usize {
        var i: usize = 0;
        while (i < m.text.len) {
            const next = i + width_mod.unitAt(m.text, i).len;
            if (i == at) return .{ i, i };
            if (next > at) return .{ i, next };
            i = next;
        }
        return .{ i, i };
    }
    fn cols(text: []const u8) usize {
        return width_mod.columns(text) + std.mem.count(u8, text, "\t");
    }
    fn line(m: *const Model, at: usize) [2]usize {
        var r = [2]usize{ at, at };
        while (r[0] > 0 and m.text[r[0] - 1] != '\n') r[0] -= 1;
        while (r[1] < m.text.len and m.text[r[1]] != '\n') r[1] += 1;
        return r;
    }
    fn go(m: *Model, at: usize) void {
        m.at = at;
        m.goal = null;
    }
    fn displace(m: *Model) !void {
        if (m.shown == null) return;
        m.shown = null;
        const last = if (m.past.items.len > 0) m.past.items[m.past.items.len - 1] else "";
        if (std.mem.trim(u8, m.draft, " \t\n").len > 0 and !std.mem.eql(u8, m.draft, last)) try m.past.append(m.a, m.draft);
    }
    fn put(m: *Model, from: usize, to: usize, new: []const u8) !void {
        if (from == to and new.len == 0) return;
        m.text = try std.mem.concat(m.a, u8, &.{ m.text[0..from], new, m.text[to..] });
        m.go(from + new.len);
        if (new.len == 0) m.at = m.around(from)[1];
        try m.displace();
    }
    fn show(m: *Model, i: usize) void {
        const draft = i == m.past.items.len;
        m.text = if (draft) m.draft else m.past.items[i];
        m.shown = if (draft) null else i;
        m.go(m.text.len);
    }
    fn vertical(m: *Model, up: bool) void {
        const here = m.line(m.at);
        if (up and here[0] == 0) {
            const i = m.shown orelse m.past.items.len;
            if (i == 0) return;
            if (m.shown == null) m.draft = m.text;
            return m.show(i - 1);
        }
        if (!up and here[1] == m.text.len) return if (m.shown) |i| m.show(i + 1);
        const goal = m.goal orelse cols(m.text[here[0]..m.around(m.at)[0]]);
        const to = m.line(if (up) here[0] - 1 else here[1] + 1);
        var i = to[1];
        while (m.around(i)[0] != i or cols(m.text[to[0]..i]) > goal) i -= 1;
        m.at = i;
        m.goal = goal;
    }
    fn back(m: *const Model, in: *const fn (u8) bool) usize {
        var i = m.at;
        while (i > 0 and !in(m.text[i - 1])) i -= 1;
        while (i > 0 and in(m.text[i - 1])) i -= 1;
        return m.around(i)[0];
    }
    fn isDark(b: u8) bool {
        return !std.ascii.isWhitespace(b);
    }
    fn forth(m: *const Model) usize {
        var i = m.at;
        while (i < m.text.len and !Editor.inWord(m.text[i])) i += 1;
        while (i < m.text.len and Editor.inWord(m.text[i])) i += 1;
        return i;
    }
    fn after(m: *const Model) usize {
        return if (m.at == m.text.len) m.at else m.around(m.at + 1)[1];
    }
    fn before(m: *const Model) usize {
        return if (m.at == 0) 0 else m.around(m.at - 1)[0];
    }

    /// The view at any size has the cursor where the text has it.
    fn expectView(m: *const Model, a: std.mem.Allocator, e: *const Editor, width: usize, max_rows: usize) !void {
        const at = m.around(m.at)[0];
        const wide = try e.view(a, 10_000, 10_000);
        try std.testing.expectEqual(Cursor{ .row = std.mem.count(u8, m.text[0..at], "\n"), .col = 2 + cols(m.text[m.line(at)[0]..at]) }, wide.cursor);

        const all = try e.view(a, width, 10_000);
        var left = at - wide.cursor.row; // without line breaks
        for (all.rows[0..all.cursor.row]) |r| left -= r.spans[1].text.len;
        const row = all.rows[all.cursor.row].spans[1].text;
        try std.testing.expectEqual(all.cursor.col, 2 + width_mod.columns(row[0..left]));

        const some = try e.view(a, width, max_rows);
        try std.testing.expect(some.rows.len == @min(max_rows, all.rows.len) and some.cursor.row < some.rows.len);
        try std.testing.expectEqual(all.cursor.col, some.cursor.col);
        try std.testing.expectEqualStrings(row, some.rows[some.cursor.row].spans[1].text);
    }
};

test "R24, R6: random keys do what a simple model does" {
    const pieces = [_][]const u8{
        "a",        "B_",
        "日",
        "\t",       " ",
        "\n",       "(",
        "e\u{301}", "\u{301}",
        "👩‍💻",
        "👩",
        "\u{200d}",
        "💻",
        "\u{fe0f}", "\u{1f3fd}",
        "🇯",
        "🇵",
        "🇺🇸",
        "x y\nz",   "\t\tq",
    };
    const left_word: keys.Key = .{ .code = .left, .ctrl = true };
    const right_word: keys.Key = .{ .code = .right, .alt = true };
    for (0..6) |seed| {
        var prng: std.Random.DefaultPrng = .init(seed);
        const r = prng.random();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer scratch.deinit();
        var m: Model = .{ .a = arena.allocator() };
        var e = Editor.init(std.testing.allocator);
        defer e.deinit();
        for (0..1500) |step| {
            const op = if (m.text.len > 60) 20 else r.uintLessThan(usize, 34);
            errdefer std.debug.print("seed {d}, step {d}, op {d}: {any} at {d}, want {any} at {d}\n", .{ seed, step, op, e.text.items, e.cursor, m.text, m.at });
            const ctrl = struct {
                fn ctrl(c: u21) keys.Key {
                    return .{ .code = .{ .char = c }, .ctrl = true };
                }
            }.ctrl;
            const line = m.line(m.at);
            const key: ?keys.Key = switch (op) {
                0, 1 => .{ .code = .up },
                2, 3 => .{ .code = .down },
                4, 5 => .{ .code = .left },
                6 => .{ .code = .right },
                7 => .{ .code = .home },
                8 => .{ .code = .end },
                9, 10 => .{ .code = .backspace },
                11, 12 => .{ .code = .delete },
                13 => left_word,
                14 => right_word,
                15 => ctrl('w'),
                16 => ctrl('u'),
                17 => ctrl('k'),
                18 => .{ .code = .{ .char = 'd' }, .alt = true },
                else => null,
            };
            switch (op) {
                0...3 => m.vertical(op < 2),
                4, 5 => m.go(m.before()),
                6 => m.go(m.after()),
                7 => m.go(line[0]),
                8 => m.go(line[1]),
                9, 10 => try m.put(m.before(), m.at, ""),
                11, 12 => try m.put(m.at, m.after(), ""),
                13 => m.go(m.back(Editor.inWord)),
                14 => m.go(m.forth()),
                15 => try m.put(m.back(Model.isDark), m.at, ""),
                16 => try m.put(line[0], m.at, ""),
                17 => try m.put(m.at, if (line[1] == m.at) @min(m.at + 1, m.text.len) else line[1], ""),
                18 => try m.put(m.at, m.forth(), ""),
                19, 20 => {
                    // Sent or cleared.
                    if (op == 19) try e.remember(m.text);
                    e.clear();
                    const last = if (m.past.items.len > 0) m.past.items[m.past.items.len - 1] else "";
                    if (op == 19 and m.text.len > 0 and !std.mem.eql(u8, m.text, last)) try m.past.append(m.a, m.text);
                    try m.displace();
                    m.text = "";
                    m.go(0);
                },
                21 => if (m.past.items.len > 30) {
                    e.clearHistory();
                    m.past.clearRetainingCapacity();
                    m.shown = null;
                } else {
                    // From elsewhere, while the text stays.
                    const prompt = try std.fmt.allocPrint(m.a, "{d}\n\t日", .{step});
                    try e.remember(prompt);
                    try m.past.append(m.a, prompt);
                    if (m.draft.len == 0) m.shown = null;
                },
                else => {
                    const piece = pieces[r.uintLessThan(usize, pieces.len)];
                    try std.testing.expectEqual(Result.handled, try e.insert(piece));
                    try m.put(m.at, m.at, piece);
                },
            }
            if (key) |k| try std.testing.expectEqual(Result.handled, try e.key(k));
            try std.testing.expectEqualStrings(m.text, e.text.items);
            try std.testing.expectEqual(m.at, e.cursor);
            try std.testing.expectEqual(m.past.items.len, e.history.items.len);
            try m.expectView(scratch.allocator(), &e, r.intRangeAtMost(usize, 4, 24), r.intRangeAtMost(usize, 1, 6));
            _ = scratch.reset(.retain_capacity);
        }
    }
}

test "R10, R24: a message that was not sent after all is kept, also when drafts had pushed it out" {
    const up: keys.Key = .{ .code = .up };
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    for ([_]bool{ false, true }) |pushed_out| {
        e.clearHistory();
        try e.remember("queued");
        try e.remember("sent");
        var buf: [16]u8 = undefined;
        if (pushed_out) for (0..max_history) |i| {
            try e.set(try std.fmt.bufPrint(&buf, "draft {d}", .{i}));
            _ = try e.key(up);
            e.clear();
        };
        try e.notSent("queued");
        try std.testing.expect(e.history.items.len <= max_history);
        e.forgetSent();
        _ = try e.key(up);
        try std.testing.expectEqualStrings("queued", e.text.items);
        e.clear();
    }
}
