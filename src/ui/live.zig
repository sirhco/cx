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
    /// Where the next frame's are put together, so that one that fails changes nothing above.
    next_cells: std.ArrayList(u8) = .empty,
    next_ends: std.ArrayList(usize) = .empty,
    /// The text of one row.
    text: std.ArrayList(u8) = .empty,
    cursor: Cursor = .{ .row = 0, .col = 0 },
    painted_cols: u16 = 0,
    /// The painted rows and cursor as bytes, to skip a frame that changes nothing.
    last: std.ArrayList(u8) = .empty,
    /// The screen may not show `last`.
    stale: bool = false,

    pub fn init(gpa: std.mem.Allocator, color: bool) Live {
        return .{ .gpa = gpa, .color = color, .out = .init(gpa) };
    }

    pub fn deinit(l: *Live) void {
        l.out.deinit();
        l.cells.deinit(l.gpa);
        l.ends.deinit(l.gpa);
        l.next_cells.deinit(l.gpa);
        l.next_ends.deinit(l.gpa);
        l.text.deinit(l.gpa);
        l.last.deinit(l.gpa);
        l.* = undefined;
    }

    /// What to write so that `finished` goes to the scrollback and `rows` is the region, or null
    /// when the screen already shows that. `rows` has at least one row; with a null `cursor` the
    /// cursor stays hidden. Valid until the next call. After an error nothing is taken as painted.
    ///
    /// A caller that could not write all of the bytes calls `invalidate`. The next frame then
    /// counts from where this one would have left the cursor.
    pub fn frame(l: *Live, finished: []const Row, rows: []const Row, cursor: ?Cursor, size: Size) !?[]const u8 {
        std.debug.assert(rows.len > 0);
        const w = &l.out.writer;

        l.out.clearRetainingCapacity();
        try l.body(w, rows, cursor);
        const same_place = l.painted_cols == size.cols;
        if (!l.stale and finished.len == 0 and same_place and std.mem.eql(u8, l.last.items, l.out.written())) return null;
        l.stale = true; // until all that can fail is done
        l.last.clearRetainingCapacity();
        try l.last.appendSlice(l.gpa, l.out.written());
        try l.measure(rows);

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

        std.mem.swap(std.ArrayList(u8), &l.cells, &l.next_cells);
        std.mem.swap(std.ArrayList(usize), &l.ends, &l.next_ends);
        l.cursor = cursor orelse .{ .row = rows.len - 1, .col = 0 };
        l.painted_cols = size.cols;
        l.stale = false;
        return l.out.written();
    }

    /// Makes the next `frame` paint even when nothing changed. For after every resize, since a
    /// smaller window drops rows and the size can be the old one again, and after a failed write.
    pub fn invalidate(l: *Live) void {
        l.stale = true;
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

    /// Puts the cells of `rows` in `next_cells` and `next_ends`. A row is measured as one text, as
    /// `wrap` does: a character can be split between spans.
    fn measure(l: *Live, rows: []const Row) !void {
        l.next_cells.clearRetainingCapacity();
        l.next_ends.clearRetainingCapacity();
        for (rows) |r| {
            l.text.clearRetainingCapacity();
            for (r.spans) |s| try l.text.appendSlice(l.gpa, s.text);
            var i: usize = 0;
            while (i < l.text.items.len) {
                const unit = width.unitAt(l.text.items, i);
                i += unit.len;
                if (unit.cols > 0) try l.next_cells.append(l.gpa, unit.cols);
            }
            try l.next_ends.append(l.gpa, l.next_cells.items.len);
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

/// How many rows a line takes at `cols` columns: all of it, or up to the cell of the cursor, which
/// is at column `until` of the unwrapped line.
fn wrappedAt(cells: []const u8, cols: u16, until: ?usize) usize {
    var rows: usize = 1;
    var x: usize = 0;
    var at: usize = 0;
    for (cells) |c| {
        // First, because a character that does not fit takes the cursor along.
        if (x + c > cols) {
            rows += 1;
            x = 0;
        }
        if (until) |u| if (at + c > u) return rows;
        x += c;
        at += c;
    }
    // The cursor stands past the text. The cells between count as blanks.
    if (until) |u| rows += (x + u - at) / cols;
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
    for ([_]u16{ 100, 41, 40, 33, 25 }) |from| for ([_]u16{ 20, 21, 27, 28, 40, 99, 120 }) |to| {
        // 27 and 29 are on wide characters; at 28 columns the first of them does not fit its row.
        for ([_]usize{ 0, 7, 19, 27, 29, to - 1, to, to + 1, end_of_row }) |wanted| for (0..8) |row| {
            var s = try Screen.init(from, 30);
            defer s.deinit();
            const rows = try s.layout(region);
            if (row >= rows.len) continue;
            const col = if (wanted == end_of_row) rows[row].cols else wanted;
            if (col >= from) continue;
            errdefer std.debug.print("from {d} to {d}, cursor {d}, {d}\n", .{ from, to, row, col });
            _ = try s.paint(finished, region, null);
            _ = try s.paint("", region, .{ .row = row, .col = col });
            // Two changes before the next frame count as one.
            try s.term.resize(70, 30);
            try s.term.resize(to, 30);
            _ = try s.paint("", "> new\nfooter", .{ .row = 0, .col = 5 });
            try s.expect(finished ++ "\n> new\nfooter");
        };
    };
}
const end_of_row = std.math.maxInt(usize);

test "R7: the cursor is on a wide character that moves to the next row" {
    var s = try Screen.init(40, 10);
    defer s.deinit();
    _ = try s.paint("finished", "0123456789012345678日本\nfooter", .{ .row = 0, .col = 19 });
    try s.term.resize(20, 10);
    _ = try s.paint("", "new\nfooter", .{ .row = 0, .col = 0 });
    try s.expect("finished\nnew\nfooter");
}

test "a character that two styles split is measured as one" {
    var s = try Screen.init(40, 10);
    defer s.deinit();
    const size: Size = .{ .cols = 40, .rows = 10 };
    const spans = [_]style.Span{ .{ .text = "012345678901234567👩\u{200d}" }, .{ .text = "💻", .style = .{ .bold = true } } };
    const region = [_]Row{ .{ .spans = &spans, .cols = 20 }, .{ .spans = &.{.{ .text = "footer" }}, .cols = 6 } };
    try s.term.feed((try s.live.frame(try s.layout("one\ntwo"), &region, .{ .row = 1, .col = 0 }, size)).?);
    try s.expect("one\ntwo\n012345678901234567👩‍💻\nfooter");
    try s.term.resize(20, 10);
    _ = try s.paint("", "new", .{ .row = 0, .col = 0 });
    try s.expect("one\ntwo\nnew");
}

test "an invalidated region is painted again, also when nothing changed" {
    var s = try Screen.init(20, 8);
    defer s.deinit();
    const region = "1\n2\n3\n4\nfooter";
    _ = try s.paint("finished", region, .{ .row = 1, .col = 1 });
    // The rows below the cursor are lost, and the size is the old one again.
    try s.term.resize(20, 3);
    try s.term.resize(20, 8);
    try s.expect("finished\n1\n2\n3\n4");
    s.live.invalidate();
    try std.testing.expect(try s.paint("", region, .{ .row = 1, .col = 1 }));
    try s.expect("finished\n" ++ region);
    try std.testing.expect(!try s.paint("", region, .{ .row = 1, .col = 1 }));

    try s.term.feed(try s.live.erase(.{ .cols = 20, .rows = 8 }));
    s.live.invalidate();
    try std.testing.expect(try s.paint("", region, null));
    try s.expect("finished\n" ++ region);
}

test "a frame that failed is painted by the next call" {
    const region = "a first row that is long enough to wrap when narrow\n" ++ "two\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\nfooter";
    const at: Cursor = .{ .row = 6, .col = 2 };
    var failures: usize = 0;
    while (true) : (failures += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var s = try Screen.init(60, 30);
        defer s.deinit();
        s.live.gpa = failing.allocator();
        s.live.out = .init(failing.allocator());
        errdefer std.debug.print("allocation {d} fails\n", .{failures});
        _ = try s.paint("finished", "> a\nb\nc", .{ .row = 1, .col = 0 });
        failing.fail_index = failing.alloc_index + failures;
        const painted = s.paint("", shared.text.repeat("more text ", 40) ++ "\n" ++ region, at);
        failing.fail_index = std.math.maxInt(usize);
        if (painted) |_| break else |_| {}
        try std.testing.expect(try s.paint("", shared.text.repeat("more text ", 40) ++ "\n" ++ region, at));
        const got = try s.term.all(std.testing.allocator);
        defer std.testing.allocator.free(got);
        try std.testing.expect(std.mem.startsWith(u8, got, "finished\nmore text"));
        try std.testing.expect(std.mem.endsWith(u8, got, "more text\n" ++ region));
    }
    try std.testing.expect(failures >= 3);
}

test "a region that no longer fits does not move above the screen" {
    var s = try Screen.init(60, 6);
    defer s.deinit();
    _ = try s.paint("finished", shared.text.repeat("0123456789012345678901234567890123456789\n", 4) ++ "end", .{ .row = 4, .col = 0 });
    try s.term.resize(20, 6);
    // 8 rows up, of which the screen has 5.
    const bytes = (try s.live.frame(&.{}, try s.layout("end"), .{ .row = 0, .col = 0 }, .{ .cols = 20, .rows = 6 })).?;
    try std.testing.expect(std.mem.startsWith(u8, bytes, "\x1b[?2026h\x1b[?25l\r\x1b[5A\x1b[J"));
    try s.term.feed(bytes);
    try std.testing.expectEqual([2]usize{ 0, 0 }, .{ s.term.row, s.term.col });
    // What had left the screen stays, and nothing of the text above is lost.
    try s.expect("finished\n" ++ "0123456789012345678901234567890123456789\n" ++ "01234567890123456789end");
}

test "every style is one that the emulator knows" {
    var s = try Screen.init(20, 5);
    defer s.deinit();
    for (0..1 << 9) |bits| {
        if (bits & 0xf > @backingInt(style.Color.gray)) continue;
        var buf: [64]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        try style.writeSpans(&w, &.{.{ .text = "x", .style = @bitCast(@as(u16, @intCast(bits))) }}, true);
        try s.term.feed(w.buffered());
        try s.term.feed("\r");
    }
    try s.expect("x");
}

test "R7: random frames, sizes and cursors" {
    var compared: usize = 0;
    for (0..100) |seed| compared += try randomSession(seed);
    try std.testing.expect(compared > 500);
}

/// Frames on one screen, each compared with all text that must be there, until the region's first
/// row has left the screen: cx cannot remove it then. Returns the number of frames compared.
fn randomSession(seed: u64) !usize {
    var prng: std.Random.DefaultPrng = .init(seed);
    const r = prng.random();
    const low = r.boolean();
    var s = try Screen.init(randomCols(r), randomRows(r, low));
    defer s.deinit();
    const arena = s.arena.allocator();
    errdefer std.debug.print("seed {d}\n", .{seed});

    var finished_text: []const u8 = "";
    var region: []const Row = &.{};
    var cursor: ?Cursor = null;
    for (0..session_frames) |n| {
        errdefer std.debug.print("frame {d}, {d}x{d}\n", .{ n, s.term.cols, s.term.rows });
        const painted: Size = .{ .cols = @intCast(s.term.cols), .rows = @intCast(s.term.rows) };
        const resizes = if (n == 0) 0 else r.uintLessThan(usize, 4);
        for (0..resizes) |_| try s.term.resize(randomCols(r), randomRows(r, low));
        if (resizes > 0 and r.uintLessThan(u8, 3) == 0) try s.term.resize(painted.cols, painted.rows);
        if (resizes > 0) s.live.invalidate();
        const size: Size = .{ .cols = @intCast(s.term.cols), .rows = @intCast(s.term.rows) };
        const gone = if (regionTop(&s.term)) |top| top < s.term.top else false;

        const finished = if (r.boolean()) try randomText(&s, r, "", 60) else &.{};
        const same = n > 0 and r.uintLessThan(u8, 4) == 0 and size.cols == painted.cols and region.len < size.rows;
        if (!same) {
            region = try randomText(&s, r, "§", 200);
            region = region[0..@min(region.len, size.rows - 1)];
            const row = r.uintLessThan(usize, region.len);
            cursor = switch (r.uintLessThan(u8, 8)) {
                0 => null,
                1 => .{ .row = row, .col = region[row].cols },
                2 => .{ .row = row, .col = r.uintLessThan(usize, size.cols) },
                else => .{ .row = row, .col = r.uintAtMost(usize, region[row].cols) },
            };
        }
        const bytes = try s.live.frame(finished, region, cursor, size);
        try std.testing.expectEqual(same and resizes == 0 and finished.len == 0, bytes == null);
        if (bytes) |b| try s.term.feed(b);

        const region_text = try plain(arena, "", region);
        if (gone) {
            const got = try s.term.all(arena);
            try std.testing.expect(std.mem.startsWith(u8, got, finished_text));
            try std.testing.expect(std.mem.endsWith(u8, got, std.mem.trimEnd(u8, region_text, "\n")));
            return n;
        }
        finished_text = try plain(arena, finished_text, finished);
        try s.expect(std.mem.trimEnd(u8, try std.mem.concat(arena, u8, &.{ finished_text, region_text }), "\n"));
        const at: Cursor = cursor orelse .{ .row = region.len - 1, .col = 0 };
        try std.testing.expectEqual([2]usize{ regionTop(&s.term).? + at.row, at.col }, .{ s.term.top + s.term.row, s.term.col });
        try std.testing.expectEqual(cursor != null, s.term.cursor_shown);
    }
    return session_frames;
}
const session_frames = 12;

fn randomCols(r: std.Random) u16 {
    return r.intRangeAtMost(u16, 6, if (r.boolean()) 20 else 70);
}

fn randomRows(r: std.Random, low: bool) u16 {
    return if (low) r.intRangeAtMost(u16, 4, 14) else 60;
}

/// The line the region starts in; only there is a `§`.
fn regionTop(term: *const vt.Vt) ?usize {
    for (term.lines.items, 0..) |l, i| {
        if (l.cells.items.len > 0 and std.mem.startsWith(u8, &l.cells.items[0].bytes, "§")) return i;
    }
    return null;
}

fn randomText(s: *Screen, r: std.Random, start: []const u8, max: usize) ![]const Row {
    const arena = s.arena.allocator();
    const units = [_][]const u8{ "x", "y", " ", "x", "日", "日", "日", "\n", "e\u{301}", "👩‍💻", "🇩🇪" };
    var spans: std.ArrayList(style.Span) = .empty;
    try spans.append(arena, .{ .text = start });
    for (0..r.uintAtMost(usize, max)) |_| {
        try spans.append(arena, .{ .text = units[r.uintLessThan(usize, units.len)], .style = .{ .bold = r.uintLessThan(u8, 8) == 0 } });
    }
    return wrap(arena, spans.items, .{ .width = s.term.cols - 1, .mode = if (r.boolean()) .words else .exact });
}

/// `before` and the rows as the emulator shows them, each with a line break.
fn plain(arena: std.mem.Allocator, before: []const u8, rows: []const Row) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, before);
    for (rows) |row| {
        const start = out.items.len;
        for (row.spans) |span| try out.appendSlice(arena, span.text);
        out.items.len = start + std.mem.trimEnd(u8, out.items[start..], " ").len;
        try out.append(arena, '\n');
    }
    return out.items;
}
