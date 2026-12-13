//! The live region: the rows at the bottom that cx repaints. Finished rows are written above it
//! once and then belong to the terminal.
//!
//! `frame` returns bytes; the caller writes them. A region row never fills the terminal's last
//! column, so the terminal does not wrap one by itself. When the window changes its width, most
//! terminals wrap the old rows again; `Live` repeats that with the widths it remembers, to find
//! the region's first row.
const std = @import("std");
const style = @import("style.zig");
const width = @import("width.zig");
const Row = @import("wrap.zig").Row;
const Size = @import("tty.zig").Size;

pub const Cursor = struct { row: usize, col: usize };

pub const Live = struct {
    gpa: std.mem.Allocator,
    color: bool,
    out: std.Io.Writer.Allocating,
    /// The columns of each character of the painted rows; `ends` has the end of each row.
    cells: std.ArrayList(u8) = .empty,
    ends: std.ArrayList(usize) = .empty,
    cursor: Cursor = .{ .row = 0, .col = 0 },
    painted_cols: u16 = 0,
    /// The painted rows and cursor as bytes, to skip a frame that changes nothing.
    last: std.ArrayList(u8) = .empty,

    pub fn init(gpa: std.mem.Allocator, color: bool) Live {
        return .{ .gpa = gpa, .color = color, .out = .init(gpa) };
    }

    pub fn deinit(l: *Live) void {
        l.out.deinit();
        l.cells.deinit(l.gpa);
        l.ends.deinit(l.gpa);
        l.last.deinit(l.gpa);
        l.* = undefined;
    }

    /// What to write so that `finished` goes to the scrollback and `rows` is the region, or null
    /// when the screen already shows that. `rows` has at least one row; with a null `cursor` the
    /// cursor stays hidden. Valid until the next call.
    pub fn frame(l: *Live, finished: []const Row, rows: []const Row, cursor: ?Cursor, size: Size) !?[]const u8 {
        std.debug.assert(rows.len > 0);
        const w = &l.out.writer;

        l.out.clearRetainingCapacity();
        try l.body(w, rows, cursor);
        const same_place = l.painted_cols == size.cols;
        if (finished.len == 0 and same_place and std.mem.eql(u8, l.last.items, l.out.written())) return null;
        l.last.clearRetainingCapacity();
        try l.last.appendSlice(l.gpa, l.out.written());

        const up = l.rowsAbove(size);
        l.out.clearRetainingCapacity();
        try w.writeAll("\x1b[?2026h\x1b[?25l\r");
        if (up > 0) try w.print("\x1b[{d}A", .{up});
        try w.writeAll("\x1b[J");
        for (finished) |r| {
            try style.writeSpans(w, r.spans, l.color);
            try w.writeAll("\r\n");
        }
        try w.writeAll(l.last.items);
        try w.writeAll("\x1b[?2026l");

        try l.remember(rows);
        const at: Cursor = cursor orelse .{ .row = rows.len - 1, .col = 0 };
        l.cursor = at;
        l.painted_cols = size.cols;
        return l.out.written();
    }

    /// Removes the region and leaves the cursor where it began.
    pub fn erase(l: *Live, size: Size) ![]const u8 {
        const up = l.rowsAbove(size);
        l.out.clearRetainingCapacity();
        const w = &l.out.writer;
        try w.writeByte('\r');
        if (up > 0) try w.print("\x1b[{d}A", .{up});
        try w.writeAll("\x1b[J\x1b[?25h");
        l.ends.clearRetainingCapacity();
        l.cells.clearRetainingCapacity();
        l.last.clearRetainingCapacity();
        l.cursor = .{ .row = 0, .col = 0 };
        return l.out.written();
    }

    fn body(l: *Live, w: *std.Io.Writer, rows: []const Row, cursor: ?Cursor) !void {
        for (rows, 0..) |r, i| {
            if (i > 0) try w.writeAll("\r\n");
            try style.writeSpans(w, r.spans, l.color);
        }
        try w.writeByte('\r');
        const c = cursor orelse return;
        if (rows.len - 1 > c.row) try w.print("\x1b[{d}A", .{rows.len - 1 - c.row});
        if (c.col > 0) try w.print("\x1b[{d}C", .{c.col});
        try w.writeAll("\x1b[?25h");
    }

    fn remember(l: *Live, rows: []const Row) !void {
        l.cells.clearRetainingCapacity();
        l.ends.clearRetainingCapacity();
        for (rows) |r| {
            for (r.spans) |s| {
                var i: usize = 0;
                while (i < s.text.len) {
                    const unit = width.unitAt(s.text, i);
                    i += unit.len;
                    if (unit.cols > 0) try l.cells.append(l.gpa, unit.cols);
                }
            }
            try l.ends.append(l.gpa, l.cells.items.len);
        }
    }

    /// Rows from the region's first one to the cursor, on a terminal of this size.
    fn rowsAbove(l: *const Live, size: Size) usize {
        if (l.ends.items.len == 0) return 0;
        var n = l.cursor.row;
        if (size.cols != l.painted_cols) {
            n = 0;
            for (0..l.cursor.row) |r| n += wrappedAt(l.rowCells(r), size.cols, null);
            n += wrappedAt(l.rowCells(l.cursor.row), size.cols, l.cursor.col) - 1;
        }
        return @min(n, size.rows - 1);
    }

    fn rowCells(l: *const Live, row: usize) []const u8 {
        const start = if (row == 0) 0 else l.ends.items[row - 1];
        return l.cells.items[start..l.ends.items[row]];
    }
};

/// How many rows a line takes at `cols` columns: all of it, or up to the cursor at `until`.
fn wrappedAt(cells: []const u8, cols: u16, until: ?usize) usize {
    var rows: usize = 1;
    var x: usize = 0;
    var at: usize = 0;
    for (cells) |c| {
        if (until) |u| if (at >= u) break;
        if (x + c > cols) {
            rows += 1;
            x = 0;
        }
        x += c;
        at += c;
    }
    // The cursor stands on the cell after the text it was counted to.
    if (until != null and x + 1 > cols) rows += 1;
    return rows;
}

// ---------------------------------------------------------------- tests

const vt = @import("vt");
const shared = @import("../shared/shared.zig");
const wrap = @import("wrap.zig").wrap;

fn unitAt(text: []const u8, index: usize) vt.Unit {
    const u = width.unitAt(text, index);
    return .{ .len = u.len, .cols = u.cols };
}

const Screen = struct {
    arena: std.heap.ArenaAllocator,
    live: Live,
    term: vt.Vt,

    fn init(cols: u16, rows: u16) !Screen {
        return .{ .arena = .init(std.testing.allocator), .live = .init(std.testing.allocator, true), .term = try .init(std.testing.allocator, cols, rows, unitAt) };
    }
    fn deinit(s: *Screen) void {
        s.arena.deinit();
        s.live.deinit();
        s.term.deinit();
    }
    fn layout(s: *Screen, text: []const u8) ![]const Row {
        if (text.len == 0) return &.{};
        return wrap(s.arena.allocator(), &.{.{ .text = text }}, .{ .width = s.term.cols - 1 });
    }
    fn paint(s: *Screen, finished: []const u8, region: []const u8, cursor: ?Cursor) !bool {
        const size: Size = .{ .cols = @intCast(s.term.cols), .rows = @intCast(s.term.rows) };
        const bytes = try s.live.frame(try s.layout(finished), try s.layout(region), cursor, size) orelse return false;
        try s.term.feed(bytes);
        return true;
    }
    fn expect(s: *Screen, want: []const u8) !void {
        const got = try s.term.all(std.testing.allocator);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(want, got);
        try std.testing.expectEqual(@as(usize, 0), s.term.unexpected);
        try std.testing.expect(!s.term.in_update);
    }
};

test "R5: finished rows go above the region once, in order, also past the screen" {
    var s = try Screen.init(20, 5);
    defer s.deinit();
    try std.testing.expect(try s.paint("", "> \nfooter", .{ .row = 0, .col = 2 }));
    try s.expect(">\nfooter");
    try std.testing.expectEqual([2]usize{ 0, 2 }, .{ s.term.row, s.term.col });
    try std.testing.expect(!try s.paint("", "> \nfooter", .{ .row = 0, .col = 2 }));
    try std.testing.expect(try s.paint("1\n2\n3\n4", "open\n> x\nfooter", .{ .row = 1, .col = 3 }));
    try std.testing.expect(try s.paint("5", "> \nfooter", .{ .row = 0, .col = 2 }));
    try std.testing.expect(try s.paint("6", "> \nfooter", null));
    try std.testing.expect(!s.term.cursor_shown);
    try s.expect("1\n2\n3\n4\n5\n6\n>\nfooter");
    try s.term.feed(try s.live.erase(.{ .cols = 20, .rows = 5 }));
    try s.expect("1\n2\n3\n4\n5\n6");
    try std.testing.expect(s.term.cursor_shown);
}

test "R7: one region and all finished text after every change of width" {
    const region = "a reply that is still open 日本語日本語 and goes on e\u{301}👩‍💻\n> some typed text, quite long too\nfooter with a model name";
    const finished = "finished one\nfinished 日本語 two";
    for ([_]u16{ 100, 41, 40, 33, 25 }) |from| for ([_]u16{ 20, 21, 27, 40, 99, 120 }) |to| for ([_]usize{ 0, 7, 19 }) |col| {
        var s = try Screen.init(from, 30);
        defer s.deinit();
        errdefer std.debug.print("from {d} to {d}, cursor {d}\n", .{ from, to, col });
        _ = try s.paint(finished, region, null);
        const rows = try s.layout(region);
        _ = try s.paint("", region, .{ .row = rows.len / 2, .col = col });
        // Two changes before the next frame count as one.
        try s.term.resize(70, 30);
        try s.term.resize(to, 30);
        _ = try s.paint("", "> new\nfooter", .{ .row = 0, .col = 5 });
        try s.expect(finished ++ "\n> new\nfooter");
    };
}

test "a region that no longer fits does not move above the screen" {
    var s = try Screen.init(60, 6);
    defer s.deinit();
    _ = try s.paint("", shared.text.repeat("0123456789012345678901234567890123456789\n", 4) ++ "end", .{ .row = 4, .col = 0 });
    try s.term.resize(20, 6);
    _ = try s.paint("", "end", .{ .row = 0, .col = 0 });
    try std.testing.expectEqual([2]usize{ 0, 0 }, .{ s.term.row, s.term.col });
    try std.testing.expectEqual(@as(usize, 0), s.term.unexpected);
}
