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
    bytes: [40]u8 = undefined,
    len: u8 = 0,
    /// 0: the second half of a wide character.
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
    /// On the screen, from 0.
    row: usize = 0,
    col: usize = 0,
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
            '\r' => v.col = 0,
            '\n' => try v.lineFeed(),
            0x00...0x09, 0x0b, 0x0c, 0x0e...0x1a, 0x1c...0x1f, 0x7f => v.unexpected += 1,
            else => {
                // The run of text up to the next control byte.
                const run = for (p, 0..) |b, i| {
                    if (b < 0x20 or b == 0x7f) break p[0..i];
                } else return null;
                var i: usize = 0;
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
        if (final == 'm') return;
        const n = if (params.len == 0) 0 else std.fmt.parseInt(usize, params, 10) catch {
            v.unexpected += 1;
            return;
        };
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
        if (col < l.cells.items.len) l.cells.items.len = col;
    }

    fn put(v: *Vt, text: []const u8, cols: u2) !void {
        if (cols == 0) return;
        if (v.col + cols > v.cols) {
            v.lines.items[v.top + v.row].wrapped = true;
            v.col = 0;
            try v.lineFeed();
        }
        const l = &v.lines.items[v.top + v.row];
        while (l.cells.items.len < v.col + cols) try l.cells.append(v.gpa, blank());
        var cell: Cell = .{ .len = @intCast(@min(text.len, 40)), .cols = cols };
        @memcpy(cell.bytes[0..cell.len], text[0..cell.len]);
        l.cells.items[v.col] = cell;
        if (cols == 2) l.cells.items[v.col + 1] = .{ .cols = 0 };
        v.col += cols;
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

    /// Changes the size and re-wraps all lines. The cursor stays on its character.
    pub fn resize(v: *Vt, cols: usize, rows: usize) !void {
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
            // The cursor can stand past the text.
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
                if (x < l.cells.items.len) {
                    try to.cells.append(v.gpa, cell);
                    if (cell.cols == 2) try to.cells.append(v.gpa, .{ .cols = 0 });
                }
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
        for (v.lines.items[from..]) |l| {
            const start = out.items.len;
            for (l.cells.items) |*c| try out.appendSlice(gpa, c.bytes[0..c.len]);
            if (join and l.wrapped) continue;
            while (out.items.len > start and out.items[out.items.len - 1] == ' ') out.items.len -= 1;
            try out.append(gpa, '\n');
        }
        return out.toOwnedSlice(gpa);
    }
};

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
    try v.feed("[m");
    try expectScreen(&v, "cdefg\nh\nxyz\n");
    const all = try v.all(std.testing.allocator);
    defer std.testing.allocator.free(all);
    try std.testing.expectEqualStrings("ab\ncdefgh\nxyz", all);
    try v.feed("\x1b[2A\r\x1b[2C\x1b[J");
    try expectScreen(&v, "cd\n\n\n");
    try std.testing.expectEqual(@as(usize, 0), v.unexpected);
    try v.feed("\x1b[?1049h\x1b[2J\x1b]0;t\x07\x1b[1;3r\x07\x1b[m");
    try std.testing.expect(v.unexpected >= 5);
}

test "resize re-wraps lines and keeps the cursor on its character" {
    var v = try Vt.init(std.testing.allocator, 10, 3, ascii);
    defer v.deinit();
    try v.feed("one\r\nabcdefgh\r\nxy\x1b[A\r\x1b[6C\x1b[m");
    try v.resize(4, 3);
    try expectScreen(&v, "abcd\nefgh\nxy\n");
    try std.testing.expectEqual([2]usize{ 1, 2 }, .{ v.row, v.col });
    try v.resize(10, 4);
    try expectScreen(&v, "one\nabcdefgh\nxy\n\n");
    try std.testing.expectEqual([2]usize{ 1, 6 }, .{ v.row, v.col });
}
