//! A small terminal emulator for tests: a screen with scrollback that re-wraps its lines when
//! the width changes, as kitty, Ghostty, iTerm2 and VTE do. Knows only the sequences cx may
//! write; any other one is counted in `unexpected`.
//!
//! Text at the end of the input waits for what follows, because the next piece may belong to
//! its last character. Every frame of cx ends in a sequence, so nothing waits for long.
const std = @import("std");

pub const Unit = struct { len: usize, cols: u2 };
/// How wide the character at an index is; the tests pass cx's own measure.
pub const UnitAt = *const fn (text: []const u8, index: usize) Unit;

const Cell = struct {
    bytes: [96]u8 = undefined,
    len: u8 = 0,
    /// 0: the second half of a wide character. It always follows its first half.
    cols: u2 = 1,
};
const Line = struct {
    cells: std.ArrayList(Cell) = .empty,
    /// The text goes on in the next line.
    wrapped: bool = false,
};

pub const Vt = struct {
    gpa: std.mem.Allocator,
    unit_at: UnitAt,
    cols: usize,
    rows: usize,
    /// Scrollback and screen. The screen is the last `rows` lines, or all if there are fewer.
    lines: std.ArrayList(Line) = .empty,
    top: usize = 0,
    /// On the screen, from 0. After a character in the last column `col` is `cols`: the next one
    /// wraps, and everything else counts from the last column.
    row: usize = 0,
    col: usize = 0,
    /// The column of the character just written, while a mark or joiner can still add to it.
    last: ?usize = null,
    pending: std.ArrayList(u8) = .empty,
    /// Everything written so far.
    raw: std.ArrayList(u8) = .empty,

    cursor_shown: bool = true,
    paste_mode: bool = false,
    in_update: bool = false,
    unexpected: usize = 0,

    pub fn init(gpa: std.mem.Allocator, cols: usize, rows: usize, unit_at: UnitAt) !Vt {
        var v: Vt = .{ .gpa = gpa, .unit_at = unit_at, .cols = cols, .rows = rows };
        errdefer v.deinit();
        try v.fill();
        return v;
    }

    pub fn deinit(v: *Vt) void {
        for (v.lines.items) |*l| l.cells.deinit(v.gpa);
        v.lines.deinit(v.gpa);
        v.pending.deinit(v.gpa);
        v.raw.deinit(v.gpa);
    }

    pub fn feed(v: *Vt, bytes: []const u8) !void {
        try v.raw.appendSlice(v.gpa, bytes);
        try v.pending.appendSlice(v.gpa, bytes);
        var i: usize = 0;
        const p = v.pending.items;
        while (i < p.len) {
            const n = try v.one(p[i..]) orelse break;
            i += n;
        }
        v.pending.replaceRangeAssumeCapacity(0, i, "");
    }

    /// Handles what `p` starts with and returns its length; null: more bytes are needed.
    fn one(v: *Vt, p: []const u8) !?usize {
        switch (p[0]) {
            0x1b => {
                if (p.len < 2) return null;
                if (p[1] != '[') {
                    v.unexpected += 1;
                    return 2;
                }
                var end: usize = 2;
                while (end < p.len and p[end] < 0x40) end += 1;
                if (end == p.len) return null;
                try v.csi(p[2..end], p[end]);
                return end + 1;
            },
            '\r' => {
                v.col = 0;
                v.last = null;
            },
            '\n' => {
                v.toLastColumn();
                try v.lineFeed();
            },
            0x00...0x09, 0x0b, 0x0c, 0x0e...0x1a, 0x1c...0x1f, 0x7f => v.unexpected += 1,
            else => {
                // The run of text up to the next control byte.
                const run = for (p, 0..) |b, i| {
                    if (b < 0x20 or b == 0x7f) break p[0..i];
                } else return null;
                var i = try v.extend(run);
                while (i < run.len) {
                    const unit = v.unit_at(run, i);
                    try v.put(run[i..][0..unit.len], unit.cols);
                    i += unit.len;
                }
                return run.len;
            },
        }
        return 1;
    }

    /// Adds the start of `run` that belongs to the character before it and returns its length.
    /// The two are apart when the style changes between them.
    fn extend(v: *Vt, run: []const u8) !usize {
        const at = v.last orelse return 0;
        const line = v.top + v.row;
        const cell = v.lines.items[line].cells.items[at];
        const both = try std.mem.concat(v.gpa, u8, &.{ cell.bytes[0..cell.len], run });
        defer v.gpa.free(both);
        const unit = v.unit_at(both, 0);
        if (unit.len <= cell.len) return 0;
        if (at + unit.cols > v.cols) v.cut(line, at);
        v.col = at;
        try v.put(both[0..unit.len], unit.cols);
        return unit.len - cell.len;
    }

    fn toLastColumn(v: *Vt) void {
        v.col = @min(v.col, v.cols - 1);
        v.last = null;
    }

    fn csi(v: *Vt, params: []const u8, final: u8) !void {
        if (params.len > 0 and params[0] == '?') {
            const on = final == 'h';
            if (!on and final != 'l') {
                v.unexpected += 1;
                return;
            }
            const mode = std.fmt.parseInt(u32, params[1..], 10) catch 0;
            switch (mode) {
                25 => v.cursor_shown = on,
                2004 => v.paste_mode = on,
                2026 => v.in_update = on,
                else => v.unexpected += 1, // the alternate screen among them
            }
            return;
        }
        if (final == 'm') {
            if (!isStyle(params)) v.unexpected += 1;
            return;
        }
        const n = if (params.len == 0) 0 else std.fmt.parseInt(usize, params, 10) catch {
            v.unexpected += 1;
            return;
        };
        v.toLastColumn();
        switch (final) {
            'A' => v.row -|= @max(n, 1),
            'B' => v.row = @min(v.row + @max(n, 1), v.rows - 1),
            'C' => v.col = @min(v.col + @max(n, 1), v.cols - 1),
            'D' => v.col -|= @max(n, 1),
            'J' => {
                if (n != 0) {
                    v.unexpected += 1;
                    return;
                }
                v.cut(v.top + v.row, v.col);
                for (v.top + v.row + 1..v.lines.items.len) |i| v.cut(i, 0);
            },
            'K' => if (n == 0) v.cut(v.top + v.row, v.col) else {
                v.unexpected += 1;
            },
            else => v.unexpected += 1,
        }
    }

    fn cut(v: *Vt, line: usize, col: usize) void {
        const l = &v.lines.items[line];
        l.wrapped = false;
        if (col >= l.cells.items.len) return;
        if (l.cells.items[col].cols == 0) l.cells.items[col - 1] = blank();
        l.cells.items.len = col;
    }

    fn put(v: *Vt, text: []const u8, cols: u2) !void {
        if (cols == 0) {
            // Nothing before it that it could belong to.
            v.unexpected += 1;
            return;
        }
        if (v.col + cols > v.cols) {
            v.lines.items[v.top + v.row].wrapped = true;
            v.col = 0;
            try v.lineFeed();
        }
        const l = &v.lines.items[v.top + v.row];
        while (l.cells.items.len < v.col + cols) try l.cells.append(v.gpa, blank());
        var cell: Cell = .{ .cols = cols };
        cell.len = @intCast(@min(text.len, cell.bytes.len));
        if (cell.len < text.len) v.unexpected += 1;
        @memcpy(cell.bytes[0..cell.len], text[0..cell.len]);
        // The other halves of wide characters that this one covers in part.
        if (l.cells.items[v.col].cols == 0) l.cells.items[v.col - 1] = blank();
        const after = v.col + cols;
        if (after < l.cells.items.len and l.cells.items[after].cols == 0) l.cells.items[after] = blank();
        l.cells.items[v.col] = cell;
        if (cols == 2) l.cells.items[v.col + 1] = .{ .cols = 0 };
        v.last = v.col;
        v.col = after;
    }

    fn blank() Cell {
        var c: Cell = .{ .len = 1 };
        c.bytes[0] = ' ';
        return c;
    }

    fn lineFeed(v: *Vt) !void {
        if (v.row + 1 < v.rows) {
            v.row += 1;
            return;
        }
        try v.lines.append(v.gpa, .{});
        v.top += 1;
    }

    fn fill(v: *Vt) !void {
        while (v.lines.items.len < v.top + v.rows) try v.lines.append(v.gpa, .{});
    }

    /// Changes the size and re-wraps all lines. The cursor stays on its character; when it stands
    /// past the text of its line, the cells between count as blanks.
    pub fn resize(v: *Vt, cols: usize, rows: usize) !void {
        v.toLastColumn();
        const at = v.top + v.row;
        // Empty lines below the cursor are not content.
        var used = v.lines.items.len;
        while (used > at + 1 and v.lines.items[used - 1].cells.items.len == 0) used -= 1;

        var new: std.ArrayList(Line) = .empty;
        var new_at: usize = 0;
        var new_col: usize = 0;
        var fresh = true;
        for (v.lines.items[0..used], 0..) |*l, i| {
            if (fresh) try new.append(v.gpa, .{});
            fresh = !l.wrapped;
            var x: usize = 0;
            const len = if (i == at) @max(l.cells.items.len, v.col + 1) else l.cells.items.len;
            while (x < len) {
                const cell = if (x < l.cells.items.len) l.cells.items[x] else blank();
                var to = &new.items[new.items.len - 1];
                if (to.cells.items.len + cell.cols > cols) {
                    to.wrapped = true;
                    try new.append(v.gpa, .{});
                    to = &new.items[new.items.len - 1];
                }
                if (i == at and (x == v.col or (cell.cols == 2 and x + 1 == v.col))) {
                    new_at = new.items.len - 1;
                    new_col = to.cells.items.len;
                }
                // The cursor's own cell is not text.
                if (x < l.cells.items.len or x < v.col) {
                    try to.cells.append(v.gpa, cell);
                    if (cell.cols == 2) try to.cells.append(v.gpa, .{ .cols = 0 });
                }
                std.debug.assert(cell.cols > 0);
                x += cell.cols;
            }
        }
        for (v.lines.items) |*l| l.cells.deinit(v.gpa);
        v.lines.deinit(v.gpa);
        v.lines = new;
        v.cols = cols;
        v.rows = rows;
        v.top = new.items.len -| rows;
        if (new_at < v.top) v.top = new_at;
        v.row = new_at - v.top;
        v.col = @min(new_col, cols - 1);
        // Lines below the screen would be lost, as in a real terminal.
        while (v.lines.items.len > v.top + rows) {
            var l = v.lines.pop().?;
            l.cells.deinit(v.gpa);
        }
        try v.fill();
    }

    /// The screen, one line per row, without spaces at the ends of rows. Caller owns it.
    pub fn screen(v: *const Vt, gpa: std.mem.Allocator) ![]u8 {
        return v.render(gpa, v.top, false);
    }

    /// Scrollback and screen, with wrapped lines joined and empty lines at the end cut.
    pub fn all(v: *const Vt, gpa: std.mem.Allocator) ![]u8 {
        const t = try v.render(gpa, 0, true);
        defer gpa.free(t);
        return gpa.dupe(u8, std.mem.trimEnd(u8, t, "\n"));
    }

    fn render(v: *const Vt, gpa: std.mem.Allocator, from: usize, join: bool) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var start: usize = 0;
        for (v.lines.items[from..]) |l| {
            for (l.cells.items) |*c| try out.appendSlice(gpa, c.bytes[0..c.len]);
            if (join and l.wrapped) continue;
            while (out.items.len > start and out.items[out.items.len - 1] == ' ') out.items.len -= 1;
            try out.append(gpa, '\n');
            start = out.items.len;
        }
        return out.toOwnedSlice(gpa);
    }
};

/// The parameters that `style.writeSpans` of cx writes: 0, then some of these in this order, and
/// at most one colour.
fn isStyle(params: []const u8) bool {
    const order = [_][]const u8{ "1", "2", "3", "4", "9", "31", "32", "33", "34", "35", "36", "90" };
    const first_color = 5;
    var it = std.mem.splitScalar(u8, params, ';');
    if (!std.mem.eql(u8, it.first(), "0")) return false;
    var from: usize = 0;
    while (it.next()) |p| {
        const at = for (order[from..], from..) |o, i| {
            if (std.mem.eql(u8, o, p)) break i;
        } else return false;
        from = if (at >= first_color) order.len else at + 1;
    }
    return true;
}

// ---------------------------------------------------------------- tests

fn ascii(_: []const u8, _: usize) Unit {
    return .{ .len = 1, .cols = 1 };
}

fn expectScreen(v: *const Vt, want: []const u8) !void {
    const got = try v.screen(std.testing.allocator);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
}

test "text, scrolling, erasing, and a sequence cut in two" {
    var v = try Vt.init(std.testing.allocator, 5, 3, ascii);
    defer v.deinit();
    try v.feed("ab\r\ncdefgh\r\nxyz\x1b");
    try v.feed("[0m");
    try expectScreen(&v, "cdefg\nh\nxyz\n");
    const all = try v.all(std.testing.allocator);
    defer std.testing.allocator.free(all);
    try std.testing.expectEqualStrings("ab\ncdefgh\nxyz", all);
    try v.feed("\x1b[2A\r\x1b[2C\x1b[J");
    try expectScreen(&v, "cd\n\n\n");
    try std.testing.expectEqual(@as(usize, 0), v.unexpected);
    try v.feed("\x1b[?1049h\x1b[2J\x1b]0;t\x07\x1b[1;3r\x07\x1b[0m");
    try std.testing.expect(v.unexpected >= 5);
}

test "resize re-wraps lines and keeps the cursor on its character" {
    var v = try Vt.init(std.testing.allocator, 10, 3, ascii);
    defer v.deinit();
    try v.feed("one\r\nabcdefgh\r\nxy\x1b[A\r\x1b[6C\x1b[0m");
    try v.resize(4, 3);
    try expectScreen(&v, "abcd\nefgh\nxy\n");
    try std.testing.expectEqual([2]usize{ 1, 2 }, .{ v.row, v.col });
    try v.resize(10, 4);
    try expectScreen(&v, "one\nabcdefgh\nxy\n\n");
    try std.testing.expectEqual([2]usize{ 1, 6 }, .{ v.row, v.col });
}

/// For the tests below: `日` is wide, and acute accents belong to the character
/// before them.
fn mixed(text: []const u8, index: usize) Unit {
    const rest = text[index..];
    if (std.mem.startsWith(u8, rest, "\u{301}")) return .{ .len = 2, .cols = 0 };
    var unit: Unit = if (std.mem.startsWith(u8, rest, "日")) .{ .len = 3, .cols = 2 } else .{ .len = 1, .cols = 1 };
    while (std.mem.startsWith(u8, rest[unit.len..], "\u{301}")) unit.len += 2;
    return unit;
}

test "after a full row, erasing and moving start from its last column" {
    inline for (.{ .{ "\x1b[J", "abcd\n\n", 4 }, .{ "\x1b[K", "abcd\n\n", 4 }, .{ "\x1b[Dx", "abcxe\n\n", 4 }, .{ "\x1b[0mx", "abcde\nx\n", 1 }, .{ "\nx", "abcde\n    x\n", 5 } }) |c| {
        var v = try Vt.init(std.testing.allocator, 5, 2, mixed);
        defer v.deinit();
        try v.feed("abcde" ++ c[0] ++ "\x1b[0m");
        try expectScreen(&v, c[1]);
        try std.testing.expectEqual(@as(usize, c[2]), v.col);
    }
}

test "a character too long for a cell is counted" {
    var v = try Vt.init(std.testing.allocator, 5, 2, mixed);
    defer v.deinit();
    // 41 bytes, as four joined emoji with skin tones.
    try v.feed("a");
    for (0..20) |_| try v.feed("\u{301}");
    try v.feed("\x1b[0m");
    try std.testing.expectEqual(@as(usize, 0), v.unexpected);
    try std.testing.expectEqual(@as(u8, 41), v.lines.items[0].cells.items[0].len);
    try v.feed("b");
    for (0..200) |_| try v.feed("\u{301}");
    try v.feed("\x1b[0m");
    try std.testing.expectEqual(@as(usize, 1), v.unexpected);
}

test "half of a wide character that is overwritten or erased leaves a blank" {
    inline for (.{ .{ "日\rx", "x\n\n" }, .{ "a日\r\x1b[2Cx", "a x\n\n" }, .{ "a日\r\x1b[2C\x1b[K", "a\n\n" }, .{ "日日\r\x1b[1C日", " 日\n\n" } }) |c| {
        // Bounded, so that a resize that never ends fails.
        var buf: [64 * 1024]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&buf);
        var v = try Vt.init(fixed.allocator(), 6, 2, mixed);
        try v.feed(c[0] ++ "\x1b[0m");
        try expectScreen(&v, c[1]);
        try v.resize(5, 2);
        try v.resize(6, 2);
        try expectScreen(&v, c[1]);
        for (v.lines.items) |l| for (l.cells.items, 0..) |cell, i| {
            if (cell.cols == 0) try std.testing.expectEqual(@as(u2, 2), l.cells.items[i - 1].cols);
            if (cell.cols == 2) try std.testing.expectEqual(@as(u2, 0), l.cells.items[i + 1].cols);
        };
    }
}

test "a cursor past the text keeps its column, and the blanks before it wrap" {
    var v = try Vt.init(std.testing.allocator, 12, 4, mixed);
    defer v.deinit();
    try v.feed("ab\r\x1b[9C");
    try v.resize(12, 3);
    try std.testing.expectEqual([2]usize{ 0, 9 }, .{ v.row, v.col });
    try v.resize(4, 3);
    try std.testing.expectEqual([2]usize{ 2, 1 }, .{ v.row, v.col });
    try v.resize(12, 3);
    try std.testing.expectEqual([2]usize{ 0, 9 }, .{ v.row, v.col });
    const all = try v.all(std.testing.allocator);
    defer std.testing.allocator.free(all);
    try std.testing.expectEqualStrings("ab", all);
}

test "only the styles of cx are expected" {
    var v = try Vt.init(std.testing.allocator, 12, 4, mixed);
    defer v.deinit();
    try v.feed("\x1b[0m\x1b[0;1m\x1b[0;1;2;3;4;9;36m\x1b[0;90m");
    try std.testing.expectEqual(@as(usize, 0), v.unexpected);
    const bad = [_][]const u8{ "", "1", ">4;1", "38;5;999", "0;", "0;5", "0;37", "0;2;1", "0;31;32", "0;31;1" };
    for (bad, 1..) |params, n| {
        try v.feed("\x1b[");
        try v.feed(params);
        try v.feed("m");
        try std.testing.expectEqual(n, v.unexpected);
    }
}

test "a mark joins the character before it, also after a change of style, or is counted" {
    var v = try Vt.init(std.testing.allocator, 5, 2, mixed);
    defer v.deinit();
    try v.feed("ae\x1b[0;1m\u{301}b\x1b[0m");
    try expectScreen(&v, "ae\u{301}b\n\n");
    try std.testing.expectEqual([2]usize{ 3, 0 }, .{ v.col, v.unexpected });
    try v.feed("\r\u{301}\x1b[0m");
    try std.testing.expectEqual(@as(usize, 1), v.unexpected);
}
