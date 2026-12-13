//! A question the turn waits for: may this call run, or one that the model asks.
//!
//! Only input that came well after the prompt was on the screen can answer it. Whoever types
//! when it appears did not mean it. And nobody can allow a call of which the screen shows too
//! little.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const tools = @import("../tools/tools.zig");
const bridge = @import("bridge.zig");
const cards = @import("cards.zig");
const keys = @import("keys.zig");
const picker = @import("picker.zig");
const style = @import("style.zig");
const wrap_mod = @import("wrap.zig");
const written = @import("written.zig");
const Cursor = @import("live.zig").Cursor;
const Editor = @import("editor.zig").Editor;
const Row = wrap_mod.Row;
const Span = style.Span;

/// From the first frame that shows the prompt, and from the last key that came too early, until
/// a key can answer it.
pub const guard_ms = 300;
/// A permission is also not answered within this time after any other text was typed or pasted:
/// that is a key held down, or a message that goes on.
pub const quiet_ms = 1000;
pub const max_answer_rows = 5;
/// Rows of a call's effect without which it cannot be allowed, if it has that many.
const min_effect_rows = 2;

const faint: style.Style = .{ .fg = .gray };
/// In front of every row of the model's question. Nothing else in cx starts like this.
const question_mark: []const Span = &.{.{ .text = "│ ", .style = .{ .fg = .cyan } }};

pub const Outcome = union(enum) {
    nothing,
    allow,
    deny,
    /// Valid until the prompt is freed.
    text: []const u8,
    /// Print all of it.
    show_all,
    too_long,
};

pub const Prompt = struct {
    /// The bridge item's: holds the request.
    arena: std.heap.ArenaAllocator,
    seq: u64,
    ask: union(enum) {
        permission: struct { call: shared.chat.ToolCall, preview: ?tools.Preview },
        question: struct { text: []const u8, options: []const []const u8 },
    },
    /// When it was first seen on the terminal; null while it is not there.
    shown_at: ?i64 = null,
    /// The last frame has enough of the call to allow it, and since when the terminal shows that.
    legible: bool = false,
    legible_at: ?i64 = null,
    /// The last key that came too early.
    early_at: i64 = std.math.minInt(i64) / 2,
    selected: ?usize = null,
    /// The free answer to a question.
    editor: Editor,
    /// The body laid out for a width: a diff of a large file is not made again for every frame.
    laid: std.heap.ArenaAllocator,
    laid_rows: []const Row = &.{},
    /// Its first rows that say what is asked, and what of the effect could not be laid out.
    laid_top: usize = 0,
    laid_for: struct { width: usize = 0, selected: ?usize = null } = .{},

    /// Takes the memory of `item`, which is a permission or a question. `item` stays valid to free.
    pub fn init(gpa: std.mem.Allocator, item: *bridge.Item) Prompt {
        defer item.arena = .init(gpa);
        return .{
            .arena = item.arena,
            .seq = switch (item.what) {
                .permission => |p| p.seq,
                .question => |q| q.seq,
                else => unreachable,
            },
            .ask = switch (item.what) {
                .permission => |p| .{ .permission = .{ .call = p.call, .preview = p.preview } },
                .question => |q| .{ .question = .{ .text = q.text, .options = q.options } },
                else => unreachable,
            },
            .editor = .init(gpa),
            .laid = .init(gpa),
        };
    }

    pub fn deinit(p: *Prompt) void {
        p.editor.deinit();
        p.laid.deinit();
        p.arena.deinit();
        p.* = undefined;
    }

    /// The last frame is on the terminal. True when a wait begins.
    pub fn seen(p: *Prompt, now: i64) bool {
        const begins = p.shown_at == null or (p.legible and p.legible_at == null);
        if (p.shown_at == null) p.shown_at = now;
        if (p.legible and p.legible_at == null) p.legible_at = now;
        return begins;
    }

    /// The terminal does not show it, or not for long.
    pub fn hidden(p: *Prompt) void {
        p.shown_at = null;
        p.legible_at = null;
    }

    /// Whether input typed at `t` may answer.
    pub fn armed(p: *const Prompt, t: i64) bool {
        const since = p.shown_at orelse return false;
        return t - @max(since, p.early_at) >= guard_ms;
    }

    /// Whether `k`, typed at `t`, is for the prompt. `quiet`: nothing was typed or pasted in the
    /// `quiet_ms` before. To allow a call takes more than to deny it.
    pub fn takes(p: *const Prompt, k: keys.Key, t: i64, quiet: bool) bool {
        if (!p.armed(t)) return false;
        if (p.ask == .question or !isPrintable(k)) return true;
        if (!quiet) return false;
        if (isChar(k, 'n')) return true;
        return isChar(k, 'y') and if (p.legible_at) |since| t - since >= guard_ms else false;
    }

    /// What `k` would answer to the permission on the screen, if it came at a better time.
    pub fn meant(p: *const Prompt, k: keys.Key) ?enum { allow, deny } {
        if (p.ask != .permission or p.shown_at == null) return null;
        if (isChar(k, 'n')) return .deny;
        return if (isChar(k, 'y') and p.legible) .allow else null;
    }

    /// A key that may answer, see `takes`. Esc and Ctrl-C are the caller's.
    pub fn key(p: *Prompt, k: keys.Key) !Outcome {
        if (k.isCtrl('o')) return .show_all;
        const q = switch (p.ask) {
            .permission => return if (isChar(k, 'y')) .allow else if (isChar(k, 'n')) .deny else .nothing,
            .question => |q| q,
        };
        const typed = std.mem.trim(u8, p.editor.text.items, &std.ascii.whitespace);
        if (k.code == .enter and k.plain()) {
            if (p.selected) |i| return .{ .text = q.options[i] };
            return if (typed.len > 0) .{ .text = p.editor.text.items } else .nothing;
        }
        if ((k.code == .up or k.code == .down) and q.options.len > 0 and (typed.len == 0 or p.selected != null)) {
            const last = q.options.len - 1;
            p.selected = if (p.selected) |i| (if (k.code == .up) i -| 1 else @min(i + 1, last)) else if (k.code == .up) last else 0;
            p.editor.clear();
            return .nothing;
        }
        const r = try p.editor.key(k);
        p.choose();
        return if (r == .too_long) .too_long else .nothing;
    }

    pub fn paste(p: *Prompt, text: []const u8) !Outcome {
        const r = try p.editor.insert(text);
        p.choose();
        return if (r == .too_long) .too_long else .nothing;
    }

    /// A typed number selects its option.
    fn choose(p: *Prompt) void {
        const n = std.fmt.parseInt(usize, std.mem.trim(u8, p.editor.text.items, " "), 10) catch 0;
        p.selected = if (n >= 1 and n <= p.ask.question.options.len) n - 1 else null;
    }

    /// All of it, in `arena`.
    pub fn body(p: *const Prompt, arena: std.mem.Allocator, width: usize) ![]const Row {
        return (try p.lay(arena, width)).rows;
    }

    fn lay(p: *const Prompt, arena: std.mem.Allocator, width: usize) !struct { rows: []const Row, top: usize } {
        var rows: std.ArrayList(Row) = .empty;
        switch (p.ask) {
            .permission => |x| {
                // In full, and written out: it can be the model's text. So can the effect, which
                // `cards` has written out already.
                try rows.appendSlice(arena, try wrap_mod.wrap(arena, &.{
                    .{ .text = "Allow ", .style = .{ .fg = .yellow } },
                    .{ .text = try written.name(arena, x.call.name), .style = .{ .fg = .yellow, .bold = true } },
                    .{ .text = "?", .style = .{ .fg = .yellow } },
                }, .{ .width = width, .rest = &.{.{ .text = "  " }}, .mode = .exact }));
                const effect = try cards.effect(arena, x.call, x.preview, width);
                const top = rows.items.len + cards.noteRows(effect);
                try rows.appendSlice(arena, effect);
                return .{ .rows = rows.items, .top = top };
            },
            .question => |q| {
                try rows.appendSlice(arena, try wrap_mod.wrap(arena, &.{.{ .text = try shared.sanitize.strip(arena, q.text), .style = .{ .bold = true } }}, .{
                    .width = width,
                    .first = question_mark,
                    .rest = question_mark,
                }));
                for (q.options, 1..) |o, n| {
                    const on = p.selected == n - 1;
                    const mark = try std.fmt.allocPrint(arena, "{s}{d}. ", .{ if (on) "❯ " else "  ", n });
                    try rows.appendSlice(arena, try wrap_mod.wrap(arena, &.{.{ .text = try shared.sanitize.strip(arena, o), .style = if (on) .{ .fg = .cyan } else .{} }}, .{
                        .width = width,
                        .first = try arena.dupe(Span, &.{.{ .text = mark, .style = .{ .fg = .cyan } }}),
                        .rest = &.{.{ .text = "     " }},
                    }));
                }
                return .{ .rows = rows.items, .top = 0 };
            },
        }
    }

    /// The laid out body. Valid until the next call.
    pub fn rowsFor(p: *Prompt, width: usize) ![]const Row {
        if (p.laid_rows.len == 0 or p.laid_for.width != width or p.laid_for.selected != p.selected) {
            p.laid_rows = &.{};
            _ = p.laid.reset(.retain_capacity);
            const l = try p.lay(p.laid.allocator(), width);
            p.laid_rows = l.rows;
            p.laid_top = l.top;
            p.laid_for = .{ .width = width, .selected = p.selected };
        }
        return p.laid_rows;
    }

    /// The first rows of the body in `height` rows, the last of which says what is missing.
    /// Decides whether that is enough to allow the call.
    pub fn shown(p: *Prompt, arena: std.mem.Allocator, width: usize, height: usize) ![]const Row {
        const all = try p.rowsFor(width);
        p.legible = all.len <= height or height >= p.laid_top + min_effect_rows + 1;
        if (!p.legible) p.legible_at = null;
        if (all.len <= height or height == 0) return all[0..@min(all.len, height)];
        const missing = try std.fmt.allocPrint(arena, "{d} more lines, Ctrl-O shows all", .{all.len - (height - 1)});
        const row = try picker.cut(arena, &.{.{ .text = missing, .style = .{ .fg = .yellow, .bold = true } }}, width);
        return std.mem.concat(arena, Row, &.{ all[0 .. height - 1], &.{row} });
    }

    pub fn answerHeight(p: *const Prompt, arena: std.mem.Allocator, width: usize) !usize {
        return if (p.ask == .permission) 1 else (try p.editor.view(arena, width, max_answer_rows)).rows.len + 1;
    }

    /// How to answer, in `height` rows, at least 1. Null: no cursor. After `shown`.
    pub fn answer(p: *const Prompt, arena: std.mem.Allocator, width: usize, height: usize) !struct { rows: []const Row, cursor: ?Cursor } {
        if (p.ask == .permission) {
            const allow: []const Span = if (p.legible)
                &.{ .{ .text = "y", .style = .{ .bold = true } }, .{ .text = " allow · ", .style = faint } }
            else
                &.{ .{ .text = "window too small", .style = .{ .fg = .yellow } }, .{ .text = " · ", .style = faint } };
            const row = try picker.cut(arena, try std.mem.concat(arena, Span, &.{ allow, &.{
                .{ .text = "n", .style = .{ .bold = true } },
                .{ .text = " deny · ", .style = faint },
                .{ .text = "Esc", .style = .{ .bold = true } },
                .{ .text = " stop the turn", .style = faint },
            } }), width);
            return .{ .rows = try arena.dupe(Row, &.{row}), .cursor = null };
        }
        const v = try p.editor.view(arena, width, @max(height, 2) - 1);
        if (height < 2) return .{ .rows = v.rows, .cursor = v.cursor };
        const text = if (p.ask.question.options.len > 0)
            "the model asks: type an answer, or choose with a number or the arrow keys; Enter sends"
        else
            "the model asks: type an answer; Enter sends";
        const hint = try picker.cut(arena, &.{.{ .text = text, .style = faint }}, width);
        return .{ .rows = try std.mem.concat(arena, Row, &.{ v.rows, &.{hint} }), .cursor = v.cursor };
    }
};

/// A key that types text.
pub fn isPrintable(k: keys.Key) bool {
    return k.code == .char and !k.ctrl and !k.alt;
}

fn isChar(k: keys.Key, c: u21) bool {
    return isPrintable(k) and k.code.char == c;
}

// ---------------------------------------------------------------- tests

fn made(what: bridge.What) Prompt {
    var item: bridge.Item = .{ .arena = .init(std.testing.allocator), .what = what };
    return .init(std.testing.allocator, &item);
}

fn madeCall(name: []const u8, args_json: []const u8) Prompt {
    return made(.{ .permission = .{ .seq = 3, .call = .{ .id = "1", .name = name, .args_json = args_json }, .preview = null } });
}

fn lines(arena: std.mem.Allocator, rows: []const Row) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (rows) |r| {
        for (r.spans) |s| try out.appendSlice(arena, s.text);
        try out.append(arena, '\n');
    }
    return out.items;
}

test "R14, R15: only y and n answer, and only 300 ms after the prompt was seen" {
    var p = madeCall("shell", "{\"command\":\"a\\nb\\nc\\nd\"}");
    defer p.deinit();
    try std.testing.expect(!p.armed(1_000_000));
    p.shown_at = 1000;
    try std.testing.expect(!p.armed(1299) and p.armed(1300));
    for ([_]keys.Key{ .{ .code = .enter }, .{ .code = .{ .char = 'Y' } }, .{ .code = .{ .char = 'y' }, .alt = true }, .{ .code = .tab } }) |k| try std.testing.expect(try p.key(k) == .nothing);
    try std.testing.expect(try p.key(.{ .code = .{ .char = 'y' } }) == .allow);
    try std.testing.expect(try p.key(.{ .code = .{ .char = 'n' } }) == .deny);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(@as(usize, 5), (try p.shown(arena.allocator(), 40, 10)).len);
    const cut = try p.shown(arena.allocator(), 40, 3);
    try std.testing.expectEqualStrings("3 more lines, Ctrl-O shows all", cut[2].spans[0].text);
}

test "R14: allowing takes the title, two rows of the effect and the count of the rest, for 300 ms" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const y: keys.Key = .{ .code = .{ .char = 'y' } };
    const n: keys.Key = .{ .code = .{ .char = 'n' } };
    var p = madeCall("shell", "{\"command\":\"a\\nb\\nc\\nd\"}");
    defer p.deinit();
    for (1..4) |height| {
        _ = try p.shown(a, 40, height);
        _ = p.seen(0);
        try std.testing.expect(!p.takes(y, 10_000, true) and p.takes(n, 10_000, true));
        try std.testing.expect(std.mem.startsWith(u8, try lines(a, (try p.answer(a, 40, 1)).rows), "window too small · n deny"));
    }
    try std.testing.expectEqualStrings("Allow shell?\n  a\n  b\n2 more lines, Ctrl-O shows all\n", try lines(a, try p.shown(a, 40, 4)));
    try std.testing.expect(p.seen(20_000) and !p.seen(20_100));
    try std.testing.expect(!p.takes(y, 20_299, true) and p.takes(n, 20_299, true) and p.takes(y, 20_300, true));
    _ = try p.shown(a, 40, 3);
    _ = try p.shown(a, 40, 5);
    try std.testing.expect(!p.takes(y, 30_000, true)); // not on the terminal yet
    try std.testing.expect(p.seen(30_000) and !p.takes(y, 30_299, true) and p.takes(y, 30_300, true));

    // Little of a short one is enough when it is all there is.
    var short = madeCall("shell", "{\"command\":\"a\"}");
    defer short.deinit();
    _ = try short.shown(a, 40, 2);
    _ = short.seen(0);
    try std.testing.expect(short.takes(y, 300, true));
}

test "R14: what could not be laid out is said first, and needed to allow the call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p = madeCall("shell", "{\"command\":\"" ++ shared.text.repeat("l\\n", 20_010) ++ "\"}");
    defer p.deinit();
    const note = "Too large to show in full: 12 lines are left out at the end.\n";
    for (2..6) |height| {
        const s = try lines(a, try p.shown(a, 80, height));
        try std.testing.expectEqual(height >= 3, std.mem.indexOf(u8, s, note) != null);
        // Nothing of the command without it.
        if (height == 2) try std.testing.expect(std.mem.indexOf(u8, s, "  l\n") == null);
        try std.testing.expectEqual(height >= 5, p.legible);
    }
    try std.testing.expect(std.mem.startsWith(u8, try lines(a, try p.body(a, 80)), "Allow shell?\n" ++ note ++ "  l\n"));
    // In a narrow window it has several rows, and all of them count.
    const narrow = try p.rowsFor(19);
    const rows = p.laid_top;
    try std.testing.expect(rows > 2);
    try std.testing.expectEqualStrings("  l\n", try lines(a, narrow[rows..][0..1]));
    _ = try p.shown(a, 19, rows + 2);
    try std.testing.expect(!p.legible);
    _ = try p.shown(a, 19, rows + 3);
    try std.testing.expect(p.legible);
}

test "R14: the name of the tool is written out in full" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "a\x1b[8mb\u{200b}\u{202e}c", "Allow \"a\\x1b[8mb\\u{200b}\\u{202e}c\"?\n" },
        .{ "read?\n  x", "Allow \"read?\\n  x\"?\n" },
        .{ "mcp_" ++ shared.text.repeat("x", 60) ++ "end", "Allow mcp_" ++ shared.text.repeat("x", 50) ++ "\n  " ++ shared.text.repeat("x", 10) ++ "end?\n" },
    }) |c| {
        var p = madeCall(c[0], "{}");
        defer p.deinit();
        try std.testing.expectEqualStrings(c[1], try lines(a, try p.body(a, 60)));
    }
}

test "R16: the model's question cannot look like a permission prompt" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p = made(.{ .question = .{ .seq = 1, .text = "Allow shell?\n  ls\x1b[2J\ny allow · n deny · Esc stop the turn", .options = &.{"a\nAllow shell?"} } });
    defer p.deinit();
    for ([_]usize{ 19, 60 }) |width| {
        const body = try p.body(a, width);
        for (body) |r| {
            const first = r.spans[0];
            try std.testing.expect(std.mem.eql(u8, first.text, "│ ") or std.mem.startsWith(u8, first.text, "  "));
            for (r.spans) |s| try std.testing.expect(s.style.fg != .yellow);
        }
    }
    try std.testing.expectEqualStrings("│ Allow shell?\n│   ls\n│ y allow · n deny · Esc stop the turn\n  1. a\n     Allow shell?\n", try lines(a, try p.body(a, 60)));
    try std.testing.expect(std.mem.startsWith(u8, try lines(a, (try p.answer(a, 60, 2)).rows), "> \nthe model asks: "));
    // `y` is text, and only Enter sends it.
    try std.testing.expect(try p.key(.{ .code = .{ .char = 'y' } }) == .nothing);
    try std.testing.expectEqualStrings("y", (try p.key(.{ .code = .enter })).text);
}

test "R16: answers by number, by arrow keys and in words" {
    const options = [_][]const u8{ "red", "blue" };
    const char = struct {
        fn f(c: u21) keys.Key {
            return .{ .code = .{ .char = c } };
        }
    }.f;
    const enter: keys.Key = .{ .code = .enter };
    var p = made(.{ .question = .{ .seq = 1, .text = "Which?", .options = &options } });
    defer p.deinit();
    try std.testing.expect(try p.key(enter) == .nothing);
    _ = try p.key(char('2'));
    try std.testing.expectEqualStrings("blue", (try p.key(enter)).text);
    _ = try p.key(char('0')); // "20" is no option, so it is the answer
    try std.testing.expectEqualStrings("20", (try p.key(enter)).text);
    p.editor.clear();
    p.selected = null;
    _ = try p.key(.{ .code = .down });
    try std.testing.expectEqualStrings("red", (try p.key(enter)).text);
    _ = try p.key(.{ .code = .down });
    _ = try p.key(.{ .code = .down });
    try std.testing.expectEqualStrings("blue", (try p.key(enter)).text);
    _ = try p.key(char('g'));
    _ = try p.paste("reen\n");
    try std.testing.expectEqualStrings("green\n", (try p.key(enter)).text);
}

// In the app.

const Harness = @import("test_ui.zig").Harness;

fn permission(seq: u64, command: []const u8, arena: std.mem.Allocator) !bridge.What {
    return .{ .permission = .{ .seq = seq, .call = .{ .id = "1", .name = "shell", .args_json = try std.fmt.allocPrint(arena, "{{\"command\":\"{s}\"}}", .{command}) }, .preview = null } };
}

/// A turn that runs, and a draft that was typed some time ago.
fn running() !Harness {
    var h = Harness.init();
    errdefer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.typed("go\rdraft");
    try h.sent("go");
    h.now += quiet_ms;
    return h;
}

test "R15: a prompt right after another one waits anew, also for a key that is held down" {
    var h = try running();
    defer h.deinit();
    const a = h.arena.allocator();
    try h.event(try permission(1, "one", a));
    _ = try h.screen();
    h.now += 300;
    try h.typed("y");
    try std.testing.expectEqual(@as(u64, 1), h.action().?.answer.seq);
    try std.testing.expect(h.app.prompt == null);
    try h.event(try permission(2, "two", a));
    try h.has("  two\ny allow");
    // It repeats for longer than the prompt waits.
    for (0..20) |_| {
        h.now += 90;
        try h.typed("y");
        try std.testing.expectEqual(null, h.action());
    }
    h.now += 700;
    try h.typed("\r");
    h.now += 300;
    try h.typed("y");
    try std.testing.expectEqual(@as(u64, 2), h.action().?.answer.seq);
    try std.testing.expectEqualStrings("draft" ++ shared.text.repeat("y", 20), h.app.editor.text.items);
}

test "R11, R15: whatever stops the turn closes the prompt, allows nothing and keeps the draft" {
    for ([_][]const u8{ "\x1b", "\x03", "y\x1b", "y\x03", "n\x03", "\x03y", "yy\x03y", "end", "signal" }) |way| for ([_]bool{ true, false }) |armed| {
        var h = try running();
        defer h.deinit();
        const a = h.arena.allocator();
        try h.event(try permission(1, "one", a));
        _ = try h.screen();
        if (armed) h.now += 300;
        if (std.mem.eql(u8, way, "end")) {
            try h.app.turnEnded(.{ .err = error.OutOfMemory }, h.now);
        } else if (std.mem.eql(u8, way, "signal")) {
            h.app.stopping = h.now; // as `Ui.leave` does
        } else {
            try h.typed(way);
            try std.testing.expect(h.action().? == .cancel);
        }
        try std.testing.expectEqual(null, h.action());
        // A request that was on its way opens nothing.
        if (h.app.phase == .running) try h.event(try permission(2, "two", a));
        try std.testing.expect(h.app.prompt == null);
        h.now += 1500;
        const s = try h.screen();
        try std.testing.expect(std.mem.indexOf(u8, s, "Allow") == null);
        try std.testing.expect(std.mem.indexOf(u8, s, "> draft") != null);
        try std.testing.expectEqual(h.app.phase == .running, std.mem.indexOf(u8, s, "still stopping") != null);
        try h.typed("y");
        try std.testing.expectEqual(null, h.action());
        if (h.app.phase == .running) try h.app.turnEnded(.{ .status = .cancelled }, h.now);
        try h.has("> draft");
    };
    // The same for the answer to a question.
    var h = try running();
    defer h.deinit();
    try h.event(.{ .question = .{ .seq = 1, .text = "Which?", .options = &.{} } });
    _ = try h.screen();
    h.now += 300;
    try h.typed("blue\r\x03");
    try std.testing.expect(h.action().? == .cancel);
    try std.testing.expectEqual(null, h.action());
}

test "R15: Enter right after an answer does not send the draft" {
    for ([_][]const u8{ "y", "n" }) |answer| {
        var h = try running();
        defer h.deinit();
        try h.event(try permission(1, "one", h.arena.allocator()));
        _ = try h.screen();
        h.now += 300;
        try h.typed(answer);
        try std.testing.expect(h.action().? == .answer);
        try h.typed("\r");
        h.now += 299;
        try h.typed("\r");
        // Read later, but it may have been typed before.
        h.app.typed_from = h.now;
        h.now += 5000;
        try h.typed("\r");
        try std.testing.expectEqual(null, h.app.queued);
        try h.has("> draft");
        h.app.typed_from += 1;
        try h.typed("\r");
        try std.testing.expectEqualStrings("draft", h.app.queued.?);
    }
}

test "R15: input that waited while cx was busy counts from when it may have been typed" {
    var h = try running();
    defer h.deinit();
    try h.event(try permission(1, "one", h.arena.allocator()));
    _ = try h.screen();
    h.app.typed_from = h.now + 299;
    h.now += 5000;
    try h.typed("y");
    try std.testing.expectEqual(null, h.action());
    // The same for the time since the last key.
    h.app.typed_from = h.now + 999;
    h.now += 5000;
    try h.typed("y");
    try std.testing.expectEqual(null, h.action());
    h.now += 1000;
    h.app.typed_from = h.now;
    try h.typed("y");
    try std.testing.expect(h.action().?.answer.answer == .allow);
}

test "R15: after a resize a prompt has to be painted again before it takes an answer" {
    var h = try running();
    defer h.deinit();
    try h.event(try permission(1, "one", h.arena.allocator()));
    _ = try h.screen();
    h.now += 1000;
    h.app.resized(h.app.size);
    try h.typed("y");
    try std.testing.expectEqual(null, h.action());
    h.now += 1000;
    _ = try h.screen();
    h.now += 299;
    try h.typed("y");
    try std.testing.expectEqual(null, h.action());
    h.now += 1000;
    try h.typed("y");
    try std.testing.expect(h.action().?.answer.answer == .allow);
}

test "R14, R19: the prompt and the card say what a move overwrites and that only a link goes" {
    const files = [_]tools.preview_mod.File{
        .{ .kind = .moved, .path = "a", .to = "b", .replaces = true, .old = "1\n", .new = "2\n" },
        .{ .kind = .deleted, .path = "l", .real = "/x/real", .link_only = true, .old = "", .new = "" },
    };
    var h = try running();
    defer h.deinit();
    const a = h.arena.allocator();
    try h.event(.{ .permission = .{ .seq = 1, .call = .{ .id = "1", .name = "apply_patch", .args_json = "{\"patch\":\"P\"}" }, .preview = .{ .files = &files } } });
    try h.has("Allow apply_patch?\nmove a to b (replaces the file that is there)\n  1 - 1\n  1 + 2\ndelete l (only the link; /x/real stays)\ny allow");
    h.now += 300;
    try h.typed("y");
    try std.testing.expect(h.action().?.answer.answer == .allow);
    try h.event(.{ .tool_end = .{ .id = "1", .handle = null, .card = .{ .name = "apply_patch", .arg = "a to b, l", .status = .ok, .elapsed_ms = 1, .content = "", .changes = try cards.changes(std.testing.allocator, a, .{ .files = &files }) } } });
    _ = try h.screen();
    try std.testing.expect(std.mem.endsWith(u8, h.transcript.items, "  move a to b (replaces the file that is there)\n  1 - 1\n  1 + 2\n  delete l (only the link; /x/real stays)\n"));
}

test "R14: the prompt and Ctrl-O say when the effect is too large to be laid out" {
    var h = try running();
    defer h.deinit();
    const note = "Allow shell?\nToo large to show in full: 13 lines are left out at the \nend.\n  l\n";
    try h.event(try permission(1, shared.text.repeat("l\\n", 20_010), h.arena.allocator()));
    for ([_]u16{ 9, 20 }) |rows| {
        h.app.size.rows = rows;
        try h.has(note);
    }
    h.now += 300;
    try h.typed("\x0f\x0f\x0f"); // a key that is held down prints it once
    _ = try h.screen();
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, h.transcript.items, note));
    try h.typed("\x0f");
    _ = try h.screen();
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, h.transcript.items, note));
}

test "R25: a paste that misses its question is in the draft, and cx says so" {
    var h = try running();
    defer h.deinit();
    const input = struct {
        fn f(x: *Harness, ev: keys.Event) !void {
            try x.app.input(ev, x.now);
        }
    }.f;
    const question: bridge.What = .{ .question = .{ .seq = 1, .text = "Which?", .options = &.{} } };
    try h.event(question);
    _ = try h.screen();
    h.now += 1000;
    try input(&h, .paste_start);
    try input(&h, .{ .paste = " one" });
    try input(&h, .paste_end);
    try h.has(">  one\n");
    try std.testing.expectEqualStrings(" one", h.app.prompt.?.editor.text.items);
    try std.testing.expectEqual(null, h.action());
    // Too early for the second one.
    try h.event(.{ .question = .{ .seq = 2, .text = "And?", .options = &.{} } });
    try input(&h, .paste_start);
    try input(&h, .{ .paste = " two" });
    _ = try h.screen();
    h.now += 1000;
    try input(&h, .paste_end);
    try h.has("the paste went to your draft");
    // And the turn ends while one comes in for the third.
    try h.event(.{ .question = .{ .seq = 3, .text = "Last?", .options = &.{} } });
    _ = try h.screen();
    h.now += 1000;
    try input(&h, .paste_start);
    try input(&h, .{ .paste = " three" });
    try h.app.turnEnded(.{ .status = .failed }, h.now);
    try input(&h, .paste_end);
    try h.has("> draft two three\n");
    try std.testing.expectEqual(null, h.action());
}

/// Types each part, `ms` after the one before, and expects that none of them answers.
fn types(h: *Harness, parts: []const []const u8, ms: i64) !void {
    for (parts) |part| {
        h.now += ms;
        try h.typed(part);
        try std.testing.expectEqual(null, h.action());
        _ = try h.screen();
    }
}

test "R15: the key that answered one prompt does not answer the next while it is held down" {
    for ([_][]const u8{ "y", "n" }) |k| {
        var h = try running();
        defer h.deinit();
        const a = h.arena.allocator();
        try h.event(try permission(1, "one", a));
        _ = try h.screen();
        h.now += 1000;
        try h.typed(k);
        try std.testing.expectEqual(@as(u64, 1), h.action().?.answer.seq);
        try h.event(try permission(2, "two", a));
        _ = try h.screen();
        try types(&h, &.{k}, 500); // the keyboard's delay before it repeats
        try types(&h, &(@as([100][]const u8, @splat(k))), 30);
        try types(&h, &.{k}, 999);
        // What to do is said, also in a small window, where it takes nothing from the prompt.
        try h.has(if (k[0] == 'y') "y went to the draft · wait a second, press it again" else "n went to the draft · wait a second, press it again");
        for ([_]u16{ 6, 20 }) |rows| {
            h.app.size = .{ .cols = 40, .rows = rows };
            try h.has("Allow shell?\n  two\ny allow");
        }
        h.now += 1000;
        try h.typed(k);
        try std.testing.expectEqual(@as(u64, 2), h.action().?.answer.seq);
        try std.testing.expectEqual(@as(usize, 5 + 102), h.app.editor.text.items.len);
        try std.testing.expect(std.mem.indexOf(u8, try h.screen(), "went to the draft") == null);
    }
}

test "R15: the notice about an early y does not make a small window take no answer" {
    var h = try running();
    defer h.deinit();
    h.app.size = .{ .cols = 40, .rows = 7 };
    try h.event(try permission(1, "a\\nb\\nc\\nd", h.arena.allocator()));
    try h.has("Allow shell?\n  a\n  b\n2 more lines, Ctrl-O shows all\ny allow");
    h.now += 299;
    try h.typed("y");
    try h.has("2 more lines, Ctrl-O shows all\ny allow · n deny · Esc stop the turn\ny went to the draft");
    h.now += 1000;
    _ = try h.screen();
    try h.typed("y");
    try std.testing.expect(h.action().?.answer.answer == .allow);
}

test "R15: going on with a message while a prompt opens answers nothing and loses no letter" {
    const Case = struct { before: []const u8, wait: i64, parts: []const []const u8 };
    for ([_]Case{
        .{ .before = " use the ", .wait = 1500, .parts = &.{ "k", "e", "y", " ", "n", "o", "w" } },
        .{ .before = " ke", .wait = 400, .parts = &.{"y"} },
        .{ .before = " ma", .wait = 400, .parts = &.{"n"} },
        .{ .before = " ", .wait = 1500, .parts = &.{"hey"} }, // in one read
        .{ .before = " ", .wait = 1500, .parts = &.{"ten"} },
        .{ .before = "", .wait = 1500, .parts = &.{ "\x1b[200~ a\x1b[201~", "y" } },
    }) |c| {
        var h = try running();
        defer h.deinit();
        try h.typed(c.before);
        try h.event(try permission(1, "one", h.arena.allocator()));
        _ = try h.screen();
        h.now += c.wait - 120;
        try types(&h, c.parts, 120);
        const a = h.arena.allocator();
        const all = try std.mem.concat(a, u8, &.{ "draft", c.before, try std.mem.concat(a, u8, c.parts) });
        const want = try std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, all, "\x1b[200~", ""), "\x1b[201~", "");
        try std.testing.expectEqualStrings(want, h.app.editor.text.items);
        h.now += 1000;
        try h.typed("y");
        try std.testing.expect(h.action().?.answer.answer == .allow);
    }
}

test "R11, R15: Esc right behind an answer stops the turn also when the draft has an open list" {
    var h = try running();
    defer h.deinit();
    h.app.complete.files = &.{"src/main.zig"};
    try h.typed(" @src");
    try std.testing.expect(h.app.complete.isOpen());
    for ([_][]const u8{ "y\x1b", "n\x1b" }) |keys_| {
        h.app.stopping = null;
        try h.event(try permission(1, "one", h.arena.allocator()));
        _ = try h.screen();
        h.now += 2000;
        try h.typed(keys_);
        try std.testing.expect(h.action().? == .cancel);
        try std.testing.expectEqual(null, h.action());
        try std.testing.expect(h.app.complete.isOpen());
    }
    // Without an answer it closes the list first.
    try h.typed("\x1b");
    try std.testing.expectEqual(null, h.action());
    try std.testing.expect(!h.app.complete.isOpen());
}
