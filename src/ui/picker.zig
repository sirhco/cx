//! A list to choose from, narrowed by typing, and the fuzzy match behind it and `@` completion.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const keys = @import("keys.zig");
const style = @import("style.zig");
const width_mod = @import("width.zig");
const Row = @import("wrap.zig").Row;
const wrap_mod = @import("wrap.zig");
const Span = style.Span;

pub const max_filter_bytes = 256;

/// Typing searches the label only. `lead` is shown before it.
pub const Item = struct {
    label: []const u8,
    detail: []const u8 = "",
    lead: []const u8 = "",
    /// A long label loses its middle, not its end.
    both_ends: bool = false,
};

pub const Outcome = union(enum) {
    open,
    /// Not a key for the list.
    ignored,
    closed,
    /// An index into `items`.
    chosen: usize,
};

pub const Picker = struct {
    gpa: std.mem.Allocator,
    /// Holds the items and the matches.
    arena: std.heap.ArenaAllocator,
    title: []const u8,
    items: []const Item,
    /// Typing narrows the list. If not, only the arrow keys, Enter and Esc do something.
    filters: bool = true,
    /// The first item stays there, and is the chosen one, whatever is typed.
    keeps_first: bool = false,
    filter: std.ArrayList(u8) = .empty,
    /// Indices into `items`, best first.
    matches: std.ArrayList(u32) = .empty,
    selected: usize = 0,

    /// Copies and sanitizes the items. `title` is not copied.
    pub fn init(gpa: std.mem.Allocator, title: []const u8, items: []const Item) !Picker {
        var p: Picker = .{ .gpa = gpa, .arena = .init(gpa), .title = title, .items = &.{} };
        errdefer p.deinit();
        const a = p.arena.allocator();
        const copy = try a.alloc(Item, items.len);
        for (items, copy) |i, *c| c.* = .{ .label = try oneLine(a, i.label), .detail = try oneLine(a, i.detail), .lead = try oneLine(a, i.lead), .both_ends = i.both_ends };
        p.items = copy;
        try p.update();
        return p;
    }

    pub fn deinit(p: *Picker) void {
        p.filter.deinit(p.gpa);
        p.matches.deinit(p.gpa);
        p.arena.deinit();
        p.* = undefined;
    }

    /// ML R10: the label of the chosen row; null when nothing matches.
    pub fn selectedLabel(p: *const Picker) ?[]const u8 {
        if (p.selected >= p.matches.items.len) return null;
        return p.items[p.matches.items[p.selected]].label;
    }

    /// ML R10: the filter becomes `text` (as `filter` holds it: already stripped), cut at
    /// `max_filter_bytes`, and the items are ranked again; the best match is chosen.
    pub fn setFilter(p: *Picker, text: []const u8) !void {
        p.filter.clearRetainingCapacity();
        try p.filter.appendSlice(p.gpa, text[0..@min(text.len, max_filter_bytes)]);
        try p.update();
    }

    /// ML R10: chooses the matching row labelled `label`, else the first one.
    pub fn selectLabel(p: *Picker, label: []const u8) void {
        for (p.matches.items, 0..) |m, i| if (std.mem.eql(u8, p.items[m].label, label)) {
            p.selected = i;
            return;
        };
        p.selected = 0;
    }

    pub fn key(p: *Picker, k: keys.Key) !Outcome {
        if (!p.filters) switch (k.code) {
            .up, .down, .enter, .esc => {},
            else => return .ignored,
        };
        switch (k.code) {
            .esc => return .closed,
            .enter, .tab => return if (p.selected < p.matches.items.len) .{ .chosen = p.matches.items[p.selected] } else .open,
            .up => p.selected -|= 1,
            .down => p.selected = @min(p.selected + 1, p.matches.items.len -| 1),
            .page_up => p.selected -|= 8,
            .page_down => p.selected = @min(p.selected + 8, p.matches.items.len -| 1),
            .backspace => {
                p.filter.items.len = width_mod.unitBefore(p.filter.items, p.filter.items.len);
                try p.update();
            },
            .char => |c| {
                if (k.ctrl or k.alt) return .ignored;
                var buf: [4]u8 = undefined;
                const n = std.unicode.utf8Encode(c, &buf) catch return .open;
                const text = try shared.sanitize.strip(p.gpa, buf[0..n]);
                defer p.gpa.free(text);
                if (p.filter.items.len + text.len > max_filter_bytes) return .open;
                try p.filter.appendSlice(p.gpa, text);
                try p.update();
            },
            else => return .ignored,
        }
        return .open;
    }

    /// Ranks all items, unlike `best`: each one must be in reach.
    fn update(p: *Picker) !void {
        const scores = try p.gpa.alloc(i32, p.items.len);
        defer p.gpa.free(scores);
        try p.matches.ensureTotalCapacity(p.gpa, p.items.len);
        p.selected = 0;
        p.matches.clearRetainingCapacity();
        for (p.items, scores, 0..) |item, *s, i| {
            s.* = if (p.filter.items.len == 0) 0 else if (i == 0 and p.keeps_first) std.math.maxInt(i32) else score(p.filter.items, item.label) orelse continue;
            p.matches.appendAssumeCapacity(@intCast(i));
        }
        std.mem.sort(u32, p.matches.items, @as([]const i32, scores), struct {
            fn better(by: []const i32, a: u32, b: u32) bool {
                return by[a] > by[b];
            }
        }.better);
    }

    /// The title with the filter, then items around the chosen one: at most `max_rows` in all.
    /// C1 R13: the title wraps, and takes at most `max_rows - 1` rows (at least 1).
    pub fn rows(p: *const Picker, arena: std.mem.Allocator, width: usize, max_rows: usize) ![]const Row {
        if (max_rows == 0) return &.{};
        var out: std.ArrayList(Row) = .empty;
        const title = try p.head(arena, width);
        const title_rows = @min(title.len, @max(max_rows - 1, 1));
        try out.appendSlice(arena, title[0..title_rows]);
        const left = max_rows - title_rows;
        const labels = try arena.alloc(Item, p.matches.items.len);
        for (p.matches.items, labels) |m, *l| l.* = p.items[m];
        if (labels.len == 0 and left > 0) try out.append(arena, try cut(arena, &.{.{ .text = "  no match", .style = .{ .fg = .gray } }}, width));
        try out.appendSlice(arena, try listRows(arena, labels, p.selected, width, left));
        return out.items;
    }

    /// C1 R13: how many rows the whole title takes at `width`.
    pub fn titleRows(p: *const Picker, arena: std.mem.Allocator, width: usize) !usize {
        return (try p.head(arena, width)).len;
    }

    /// The title and the filter, wrapped at `width`.
    fn head(p: *const Picker, arena: std.mem.Allocator, width: usize) ![]const Row {
        const typed = if (p.filter.items.len > 0) p.filter.items else if (p.filters) "type to filter" else "";
        return wrap_mod.wrap(arena, &.{
            .{ .text = p.title, .style = .{ .bold = true } },
            .{ .text = "  " },
            .{ .text = typed, .style = if (p.filter.items.len > 0) .{} else .{ .fg = .gray } },
        }, .{ .width = width });
    }
};

/// At most `max_rows` rows of `items`, the selected one among them.
pub fn listRows(arena: std.mem.Allocator, items: []const Item, selected: usize, width: usize, max_rows: usize) ![]const Row {
    const n = @min(items.len, max_rows);
    const top = @min((selected + 1) -| n, items.len - n);
    const out = try arena.alloc(Row, n);
    for (out, items[top..][0..n], top..) |*r, item, i| {
        const on = i == selected;
        const room = width -| (2 + width_mod.columns(item.lead));
        // With less room there is more to see without it.
        const label = if (item.both_ends and room >= 30) try shorten(arena, item.label, room) else item.label;
        r.* = try cut(arena, &.{
            .{ .text = if (on) "❯ " else "  ", .style = .{ .fg = .cyan } },
            .{ .text = item.lead, .style = if (on) .{ .fg = .cyan } else .{} },
            .{ .text = label, .style = if (on) .{ .fg = .cyan } else .{} },
            .{ .text = if (item.detail.len > 0) "  " else "" },
            .{ .text = item.detail, .style = .{ .fg = .gray } },
        }, width);
    }
    return out;
}

/// The spans as one row, cut at `width`.
pub fn cut(arena: std.mem.Allocator, spans: []const Span, width: usize) !Row {
    var out: std.ArrayList(Span) = .empty;
    var cols: usize = 0;
    for (spans) |s| {
        const text = width_mod.prefix(s.text, width - cols);
        if (text.len > 0) try out.append(arena, .{ .text = text, .style = s.style });
        cols += width_mod.columns(text);
        if (text.len < s.text.len) break;
    }
    return .{ .spans = out.items, .cols = cols };
}

/// At most `max` columns, or no more than how much is left out: then that is in the middle, as two
/// of them can differ at the end only. Not with `…`, which stands for more words in an approval.
pub fn shorten(arena: std.mem.Allocator, shown: []const u8, max: usize) ![]const u8 {
    if (width_mod.columns(shown) <= max) return shown;
    const longest = std.fmt.count("[{d} more bytes]", .{shown.len});
    const room = max -| longest;
    const start = width_mod.prefix(shown, (room + 1) / 2);
    const end = width_mod.suffix(shown[start.len..], room - width_mod.columns(start));
    return std.fmt.allocPrint(arena, "{s}[{d} more bytes]{s}", .{ start, shown.len - start.len - end.len, end });
}

/// Safe text without line breaks and tabs.
pub fn oneLine(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    return shared.sanitize.line(arena, text);
}

/// The best matches of `pattern` among `texts`, best first, at most `out.len`. Equal ones keep
/// their order; an empty pattern matches everything.
pub fn best(pattern: []const u8, texts: []const []const u8, out: []u32) []u32 {
    var scores: [64]i32 = undefined;
    if (pattern.len == 0) {
        const n = @min(texts.len, out.len);
        for (out[0..n], 0..) |*o, i| o.* = @intCast(i);
        return out[0..n];
    }
    // Only the first `scores.len` are ranked; more are not worth showing in order.
    const cap = @min(out.len, scores.len);
    var n: usize = 0;
    for (texts, 0..) |t, i| {
        const s = score(pattern, t) orelse continue;
        if (n == cap and (cap == 0 or s <= scores[n - 1])) continue;
        var at = if (n < cap) n else n - 1;
        while (at > 0 and scores[at - 1] < s) : (at -= 1) {
            scores[at] = scores[at - 1];
            out[at] = out[at - 1];
        }
        scores[at] = s;
        out[at] = @intCast(i);
        if (n < cap) n += 1;
    }
    return out[0..n];
}

/// How well `text` has the letters of `pattern` in order, or null when it does not. Letters
/// that follow each other, start a word, or are in the last part of a path count more.
fn score(pattern: []const u8, text: []const u8) ?i32 {
    const base = if (std.mem.lastIndexOfScalar(u8, text, '/')) |s| s + 1 else 0;
    const in_base = walk(pattern, text, base);
    const anywhere = walk(pattern, text, 0);
    const s = if (in_base) |b| @max(b + 20, anywhere orelse b) else anywhere orelse return null;
    return s - @as(i32, @intCast(@min(text.len, 200) / 8));
}

fn walk(pattern: []const u8, text: []const u8, from: usize) ?i32 {
    var total: i32 = 0;
    var at = from;
    var last: ?usize = null;
    for (pattern) |p| {
        const c = std.ascii.toLower(p);
        // After a letter that fits, prefer the next one, then one that starts a word.
        var found: ?usize = null;
        var i = at;
        while (i < text.len) : (i += 1) if (std.ascii.toLower(text[i]) == c) {
            if (found == null) found = i;
            if (startsWord(text, i)) {
                found = i;
                break;
            }
            if (i == at and last != null) break;
        };
        // The word start may leave no room for the rest of the pattern: take the first then.
        const f = found orelse return if (from < text.len) plainWalk(pattern, text, from) else null;
        total += 1;
        if (last != null and f == last.? + 1) total += 8;
        if (startsWord(text, f)) total += 6;
        last = f;
        at = f + 1;
    }
    return total;
}

fn plainWalk(pattern: []const u8, text: []const u8, from: usize) ?i32 {
    var at = from;
    for (pattern) |p| {
        while (at < text.len and std.ascii.toLower(text[at]) != std.ascii.toLower(p)) at += 1;
        if (at == text.len) return null;
        at += 1;
    }
    return 1;
}

fn startsWord(text: []const u8, i: usize) bool {
    return i == 0 or !std.ascii.isAlphanumeric(text[i - 1]) or (std.ascii.isUpper(text[i]) and std.ascii.isLower(text[i - 1]));
}

// ---------------------------------------------------------------- tests

test "R26: fuzzy matches, best first" {
    const texts = [_][]const u8{ "domain/mailer.zig", "src/main.zig", "README.md", "src/ui/markdown.zig", "src/agent/instructions.zig" };
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "mai", "src/main.zig" },  .{ "md", "README.md" },                     .{ "uimark", "src/ui/markdown.zig" },
        .{ "MAIN", "src/main.zig" }, .{ "agins", "src/agent/instructions.zig" }, .{ "main.zig", "src/main.zig" },
    };
    for (cases) |c| {
        errdefer std.debug.print("pattern: {s}\n", .{c[0]});
        var out: [8]u32 = undefined;
        const got = best(c[0], &texts, &out);
        try std.testing.expect(got.len > 0);
        try std.testing.expectEqualStrings(c[1], texts[got[0]]);
    }
    var out: [2]u32 = undefined;
    try std.testing.expectEqual(@as(usize, 0), best("zzz", &texts, &out).len);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1 }, best("", &texts, &out));
    try std.testing.expectEqual(@as(usize, 2), best("i", &texts, &out).len);
}

test "R27: filtering, moving and choosing" {
    var p = try Picker.init(std.testing.allocator, "model", &.{ .{ .label = "a/one" }, .{ .label = "a/two\x1b[31m", .detail = "x\ny" }, .{ .label = "b/three" } });
    defer p.deinit();
    const key = struct {
        fn key(q: *Picker, c: keys.Code) !Outcome {
            return q.key(.{ .code = c });
        }
    }.key;
    _ = try key(&p, .down);
    _ = try key(&p, .down);
    _ = try key(&p, .down);
    try std.testing.expectEqual(Outcome{ .chosen = 2 }, try key(&p, .enter));
    _ = try key(&p, .{ .char = 'a' });
    try std.testing.expectEqual(@as(usize, 0), p.selected);
    _ = try key(&p, .{ .char = 't' });
    _ = try key(&p, .{ .char = 'w' });
    try std.testing.expectEqual(Outcome{ .chosen = 1 }, try key(&p, .enter));
    _ = try key(&p, .{ .char = 'z' });
    try std.testing.expectEqual(Outcome.open, try key(&p, .enter));
    for (0..6) |_| _ = try key(&p, .backspace);
    try std.testing.expectEqual(@as(usize, 3), p.matches.items.len);
    try std.testing.expectEqual(Outcome.closed, try key(&p, .esc));
    try std.testing.expectEqual(Outcome.ignored, try p.key(.{ .code = .{ .char = 'c' }, .ctrl = true }));

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    p.selected = 2;
    const rows = try p.rows(arena.allocator(), 10, 3);
    try std.testing.expectEqual(@as(usize, 3), rows.len);
    try std.testing.expectEqualStrings("b/three", rows[2].spans[1].text);
    for (rows) |r| try std.testing.expect(r.cols <= 10);
    try std.testing.expectEqualStrings("x y", p.items[1].detail);
}

test "R27: never more rows than asked for" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const Item{ &.{}, &.{ .{ .label = "a" }, .{ .label = "b" } } }) |items| {
        var p = try Picker.init(std.testing.allocator, "model", items);
        defer p.deinit();
        for (0..3) |n| try std.testing.expectEqual(n, (try p.rows(arena.allocator(), 20, n)).len);
    }
}

test "R27: every match can be reached, best first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var items: [100]Item = undefined;
    for (&items, 0..) |*item, i| item.* = .{ .label = try std.fmt.allocPrint(arena.allocator(), "{s}/item{d}", .{ if (i == 70) "item" else "x", i }) };
    items[80].label = "other";
    var p = try Picker.init(std.testing.allocator, "model", &items);
    defer p.deinit();
    for ("item") |c| _ = try p.key(.{ .code = .{ .char = c } });
    try std.testing.expectEqual(@as(usize, 99), p.matches.items.len);
    // Equal ones keep their order.
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, p.matches.items[0..3]);
    for (0..99) |_| _ = try p.key(.{ .code = .down });
    try std.testing.expectEqual(Outcome{ .chosen = 99 }, try p.key(.{ .code = .enter }));
    for ("80") |c| _ = try p.key(.{ .code = .{ .char = c } });
    try std.testing.expectEqual(@as(usize, 0), p.matches.items.len);
}

fn rowText(a: std.mem.Allocator, r: Row) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (r.spans) |s| try out.appendSlice(a, s.text);
    return out.items;
}

test "C1 R13: a title wider than the window wraps, and the list keeps the other rows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const title = "Trust this project's hooks, MCP servers and language servers?"; // 61 columns
    var p = try Picker.init(std.testing.allocator, title, &.{ .{ .label = "Trust" }, .{ .label = "Don't trust" } });
    defer p.deinit();
    p.filters = false;
    try std.testing.expectEqual(@as(usize, 2), try p.titleRows(a, 40));
    const all = try p.rows(a, 40, 8);
    try std.testing.expectEqual(@as(usize, 4), all.len);
    for (all) |r| try std.testing.expect(r.cols <= 40);
    const both = try std.mem.concat(a, u8, &.{ try rowText(a, all[0]), try rowText(a, all[1]) });
    var words = std.mem.tokenizeScalar(u8, title, ' ');
    while (words.next()) |w| try std.testing.expect(std.mem.indexOf(u8, both, w) != null);
    try std.testing.expect(std.mem.startsWith(u8, try rowText(a, all[1]), "and language servers?"));
    try std.testing.expectEqualStrings("❯ Trust", try rowText(a, all[2]));
    try std.testing.expectEqualStrings("  Don't trust", try rowText(a, all[3]));
    // Three rows: two for the title, one for the list.
    const three = try p.rows(a, 40, 3);
    try std.testing.expectEqual(@as(usize, 3), three.len);
    try std.testing.expectEqualStrings("❯ Trust", try rowText(a, three[2]));
    // One row: the title's first, at least.
    const one = try p.rows(a, 40, 1);
    try std.testing.expectEqual(@as(usize, 1), one.len);
    try std.testing.expect(std.mem.startsWith(u8, try rowText(a, one[0]), "Trust this project's"));
}

test "ML R10: setFilter ranks again; selectLabel finds a row by its label, else takes the first" {
    var p = try Picker.init(std.testing.allocator, "Model", &.{ .{ .label = "a/one" }, .{ .label = "b/two" }, .{ .label = "c/three" } });
    defer p.deinit();
    try p.setFilter("t");
    try std.testing.expectEqualStrings("t", p.filter.items);
    try std.testing.expectEqual(@as(usize, 2), p.matches.items.len); // b/two and c/three
    p.selectLabel("c/three");
    try std.testing.expectEqualStrings("c/three", p.selectedLabel().?);
    p.selectLabel("a/one"); // filtered out
    try std.testing.expectEqual(@as(usize, 0), p.selected);
    try p.setFilter("zzz");
    try std.testing.expectEqual(@as(?[]const u8, null), p.selectedLabel());
}
