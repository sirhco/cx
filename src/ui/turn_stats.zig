//! LA: the turn that runs, for the live region. Its time and tokens make the status row (R4); the
//! running tools get their rows here (R5, R6). No I/O; rows live in the caller's arena.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const footer = @import("footer.zig");
const picker = @import("picker.zig");
const style = @import("style.zig");
const task_cards = @import("task_cards.zig");
const width_mod = @import("width.zig");
const Row = @import("wrap.zig").Row;
const Span = style.Span;
const chat = shared.chat;

const faint: style.Style = .{ .fg = .gray };
const bullet: style.Style = .{ .fg = .cyan };

/// R6: in a live region of fewer rows, each running tool gets one row.
pub const min_wide_rows = 10;

/// R5: in front of a tool's row, and of the row that goes on with its argument.
const head = "  ";
const mark = "• ";
const head_cols = 4;
const on = "    ";
const on_mark = "↳ ";
const on_cols = 6;

pub const Turn = struct {
    gpa: std.mem.Allocator,
    /// When the turn started. R4's time counts from here, also while it compacts or retries;
    /// `App.since` is the activity's.
    since: i64,
    /// Input plus output tokens of the turn's usage reports, a compaction's too (R4, R8). While
    /// 0 the status row has no tokens part: a provider that reports none sends zeros.
    tokens: u64 = 0,

    pub fn start(gpa: std.mem.Allocator, now: i64) Turn {
        return .{ .gpa = gpa, .since = now };
    }

    pub fn deinit(t: *Turn) void {
        t.* = undefined;
    }

    /// One `usage` item of the turn; `model_ref` is the model it was for.
    pub fn usage(t: *Turn, model_ref: []const u8, u: chat.Usage) void {
        _ = model_ref; // the cost comes with LA R8
        t.tokens +|= u.input_tokens +| u.output_tokens;
    }
};

/// One running tool, as `App` has it; borrowed.
pub const Running = struct {
    /// `<name>  <argument>`, one line.
    label: []const u8,
    since: i64,
    /// M3b R24: a task's last finished call, under its rows when there is room.
    line: ?[]const u8 = null,
};

/// R4: `12 s` under a minute, `1m 12s` under an hour, then `1h 02m`.
pub fn duration(arena: std.mem.Allocator, ms: i64) ![]const u8 {
    const s: u64 = @intCast(@divFloor(@max(ms, 0), 1000));
    if (s < 60) return std.fmt.allocPrint(arena, "{d} s", .{s});
    if (s < 3600) return std.fmt.allocPrint(arena, "{d}m {d:0>2}s", .{ s / 60, s % 60 });
    return std.fmt.allocPrint(arena, "{d}h {d:0>2}m", .{ s / 3600, s % 3600 / 60 });
}

/// R4: `• <activity> · <turn time> · <tokens> tokens`, the tokens only when there are some. The
/// activity is cut first.
pub fn statusRow(arena: std.mem.Allocator, t: *const Turn, activity: []const u8, now: i64, width: usize) !Row {
    const time = try duration(arena, now - t.since);
    const tail = if (t.tokens == 0)
        try std.fmt.allocPrint(arena, " · {s}", .{time})
    else
        try std.fmt.allocPrint(arena, " · {s} · {s} tokens", .{ time, try footer.tokens(arena, t.tokens) });
    const left = try picker.cut(arena, &.{ .{ .text = mark, .style = bullet }, .{ .text = activity, .style = faint } }, width -| width_mod.columns(tail));
    return picker.cut(arena, try std.mem.concat(arena, Span, &.{ left.spans, &.{.{ .text = tail, .style = faint }} }), width);
}

/// R5, R6: the rows the running tools would take. In a region of fewer than `min_wide_rows`
/// rows one each; else one or two for the label, and one for a task's line.
pub fn toolRowsWanted(running: []const Running, now: i64, width: usize, region: usize) usize {
    var n: usize = 0;
    for (running) |r| n += wanted(r, now, width, region >= min_wide_rows);
    return n;
}

/// R5, R6: the running tools in at most `max` rows. When they all fit, each has the rows it
/// wants. Else, when each can have one, each gets one, and the rows left over go to the first
/// ones. Else the last row is `  + <n> more running`.
pub fn toolRows(arena: std.mem.Allocator, running: []const Running, now: i64, width: usize, region: usize, max: usize) ![]const Row {
    var out: std.ArrayList(Row) = .empty;
    if (max == 0 or running.len == 0) return out.items;
    const wide = region >= min_wide_rows;
    if (toolRowsWanted(running, now, width, region) <= max) {
        for (running) |r| try rowsOf(arena, &out, r, now, width, wanted(r, now, width, wide));
    } else if (running.len <= max) {
        var extra = max - running.len;
        for (running) |r| {
            const more = @min(wanted(r, now, width, wide) - 1, extra);
            extra -= more;
            try rowsOf(arena, &out, r, now, width, 1 + more);
        }
    } else {
        for (running[0 .. max - 1]) |r| try rowsOf(arena, &out, r, now, width, 1);
        const rest = try std.fmt.allocPrint(arena, "  + {d} more running", .{running.len - (max - 1)});
        try out.append(arena, try picker.cut(arena, &.{.{ .text = rest, .style = faint }}, width));
    }
    return out.items;
}

fn seconds(since: i64, now: i64) u64 {
    return @intCast(@divFloor(@max(now - since, 0), 1000));
}

/// Of `  <s> s`.
fn timeCols(since: i64, now: i64) usize {
    var n = seconds(since, now);
    var cols: usize = "  0 s".len;
    while (n >= 10) : (n /= 10) cols += 1;
    return cols;
}

fn wanted(r: Running, now: i64, width: usize, wide: bool) usize {
    if (!wide) return 1;
    const room = width -| (head_cols + timeCols(r.since, now));
    const label: usize = if (width_mod.columns(r.label) <= room) 1 else 2;
    return label + @intFromBool(r.line != null);
}

/// `text` in at most `cols` columns; text that is cut ends in `…`.
fn cutEnd(arena: std.mem.Allocator, text: []const u8, cols: usize) ![]const u8 {
    if (width_mod.columns(text) <= cols) return text;
    if (cols == 0) return "";
    return std.mem.concat(arena, u8, &.{ width_mod.prefix(text, cols - 1), "…" });
}

/// The first `n` (at least 1) rows of `r`: its label and seconds, the rest of a long label after
/// `↳`, then a task's line.
fn rowsOf(arena: std.mem.Allocator, out: *std.ArrayList(Row), r: Running, now: i64, width: usize, n: usize) !void {
    const time = try std.fmt.allocPrint(arena, "  {d} s", .{seconds(r.since, now)});
    const room = width -| (head_cols + time.len);
    const fits = width_mod.columns(r.label) <= room;
    const goes_on = !fits and n >= 2;
    const first = if (fits or goes_on) width_mod.prefix(r.label, room) else try cutEnd(arena, r.label, room);
    try out.append(arena, try picker.cut(arena, &.{
        .{ .text = head },
        .{ .text = mark, .style = bullet },
        .{ .text = first, .style = faint },
        .{ .text = time, .style = faint },
    }, width));
    var left = n - 1;
    if (goes_on) {
        const rest = try cutEnd(arena, r.label[first.len..], width -| on_cols);
        try out.append(arena, try picker.cut(arena, &.{ .{ .text = on }, .{ .text = on_mark, .style = faint }, .{ .text = rest, .style = faint } }, width));
        left -= 1;
    }
    if (left > 0) {
        if (r.line) |l| try out.append(arena, try task_cards.liveRow(arena, l, width));
    }
}

// ---------------------------------------------------------------- tests

const repeat = @import("fuzz_seed").repeat;

fn shown(arena: std.mem.Allocator, rows: []const Row) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (rows) |r| {
        for (r.spans) |s| try out.appendSlice(arena, s.text);
        try out.append(arena, '\n');
    }
    return out.items;
}

test "LA R4: the turn's time: seconds, then minutes, then hours" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { i64, []const u8 }{
        .{ -5, "0 s" },           .{ 0, "0 s" },              .{ 12_000, "12 s" },       .{ 59_999, "59 s" },
        .{ 60_000, "1m 00s" },    .{ 72_000, "1m 12s" },      .{ 3_599_999, "59m 59s" }, .{ 3_600_000, "1h 00m" },
        .{ 3_725_000, "1h 02m" }, .{ 90_000_000, "25h 00m" },
    }) |c| try std.testing.expectEqualStrings(c[1], try duration(a, c[0]));
}

test "LA R4: the status row: the activity, the turn's time, and its tokens once there are some" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var t = Turn.start(std.testing.allocator, 1_000);
    defer t.deinit();
    const row = struct {
        fn row(ar: std.mem.Allocator, turn: *const Turn, activity: []const u8, now: i64, width: usize) ![]const u8 {
            return shown(ar, &.{try statusRow(ar, turn, activity, now, width)});
        }
    }.row;
    try std.testing.expectEqualStrings("• thinking · 12 s\n", try row(a, &t, "thinking", 13_000, 60));
    // A provider that reported nothing gives an all-zero report: still no tokens part.
    t.usage("fake/m", .{});
    try std.testing.expectEqualStrings("• thinking · 12 s\n", try row(a, &t, "thinking", 13_000, 60));
    t.usage("fake/m", .{ .input_tokens = 1_000, .output_tokens = 234 });
    try std.testing.expectEqualStrings("• thinking · 12 s · 1.2k tokens\n", try row(a, &t, "thinking", 13_000, 60));
    try std.testing.expectEqualStrings("• writing · 1m 12s · 1.2k tokens\n", try row(a, &t, "writing", 73_000, 60));
    try std.testing.expectEqualStrings("• waiting for the model · 1h 02m · 1.2k tokens\n", try row(a, &t, "waiting for the model", 3_726_000, 60));
    // Reports add up; the cached tokens are part of the input already.
    t.usage("fake/m", .{ .input_tokens = 500, .output_tokens = 266, .cache_read_tokens = 400 });
    try std.testing.expectEqual(@as(u64, 2_000), t.tokens);
    // Narrow: the activity is cut, the time and the tokens stay.
    try std.testing.expectEqualStrings("• thinkin · 12 s · 2.0k tokens\n", try row(a, &t, "thinking", 13_000, 30));
    for (1..60) |w| try std.testing.expect((try statusRow(a, &t, "waiting for the model", 3_726_000, w)).cols <= w);
}

test "LA R5: a long command goes on in a second row that starts with ↳ and ends in …" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long = [_]Running{.{ .label = "shell  " ++ repeat("x", 200), .since = 0 }};
    try std.testing.expectEqual(@as(usize, 2), toolRowsWanted(&long, 3_000, 60, 20));
    const rows = try toolRows(a, &long, 3_000, 60, 20, 2);
    try std.testing.expectEqualStrings("  • shell  " ++ repeat("x", 44) ++ "  3 s\n    ↳ " ++ repeat("x", 53) ++ "…\n", try shown(a, rows));
    for (rows) |r| try std.testing.expectEqual(@as(usize, 60), r.cols);
    // With one row: cut with …, and the seconds stay.
    try std.testing.expectEqualStrings("  • shell  " ++ repeat("x", 43) ++ "…  3 s\n", try shown(a, try toolRows(a, &long, 3_000, 60, 20, 1)));
    // A short one has one row, with its own seconds.
    const short = [_]Running{.{ .label = "read  a.zig", .since = 1_000 }};
    try std.testing.expectEqual(@as(usize, 1), toolRowsWanted(&short, 3_000, 60, 20));
    try std.testing.expectEqualStrings("  • read  a.zig  2 s\n", try shown(a, try toolRows(a, &short, 3_000, 60, 20, 1)));
    // M3b R24: a task's last finished call goes under its row.
    const task = [_]Running{.{ .label = "task  Find · explore", .since = 0, .line = "✓ grep  login" }};
    try std.testing.expectEqual(@as(usize, 2), toolRowsWanted(&task, 0, 60, 20));
    try std.testing.expectEqualStrings("  • task  Find · explore  0 s\n    ✓ grep  login\n", try shown(a, try toolRows(a, &task, 0, 60, 20, 2)));
    for (1..70) |w| for (try toolRows(a, &long, 3_000, w, 20, 2)) |r| try std.testing.expect(r.cols <= w);
}

test "LA R6: fewer than 10 rows give each tool one row; tools that do not fit are + n more running" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const running = [_]Running{
        .{ .label = "shell  " ++ repeat("x", 200), .since = 0 },
        .{ .label = "read  b", .since = 0 },
        .{ .label = "read  c", .since = 0 },
        .{ .label = "read  d", .since = 0 },
    };
    const one_row = "  • shell  " ++ repeat("x", 43) ++ "…  0 s\n";
    // A region of 9 rows: one row each, and three rows hold two tools and the count.
    try std.testing.expectEqual(@as(usize, 4), toolRowsWanted(&running, 0, 60, 9));
    try std.testing.expectEqualStrings(one_row ++ "  • read  b  0 s\n  + 2 more running\n", try shown(a, try toolRows(a, &running, 0, 60, 9, 3)));
    // A region of 10: the long one wants two rows; five rows hold all, four hold one row each.
    try std.testing.expectEqual(@as(usize, 5), toolRowsWanted(&running, 0, 60, 10));
    try std.testing.expectEqual(@as(usize, 5), (try toolRows(a, &running, 0, 60, 10, 5)).len);
    try std.testing.expectEqualStrings(one_row ++ "  • read  b  0 s\n  • read  c  0 s\n  • read  d  0 s\n", try shown(a, try toolRows(a, &running, 0, 60, 10, 4)));
    // One row: only the count. None: nothing.
    try std.testing.expectEqualStrings("  + 4 more running\n", try shown(a, try toolRows(a, &running, 0, 60, 9, 1)));
    try std.testing.expectEqual(@as(usize, 0), (try toolRows(a, &running, 0, 60, 9, 0)).len);
    try std.testing.expectEqual(@as(usize, 0), (try toolRows(a, &.{}, 0, 60, 9, 3)).len);
}
