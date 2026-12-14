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
const key_n: Span = .{ .text = "n", .style = .{ .bold = true } };
/// In front of every row of the model's question. Nothing else in cx starts like this.
const question_mark: []const Span = &.{.{ .text = "│ ", .style = .{ .fg = .cyan } }};

pub const Outcome = union(enum) {
    nothing,
    allow,
    deny,
    allow_session,
    allow_project,
    /// Another step: what is asked has changed.
    step,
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
        permission: struct { call: shared.chat.ToolCall, preview: ?tools.Preview, reason: []const u8, session: ?[]const u8, project: ?[]const u8 },
        question: struct { text: []const u8, options: []const []const u8 },
    },
    /// Of a permission: the question, or what `a` or `p` would remember.
    step: Step = .ask,
    /// When it was first seen on the terminal; null while it is not there.
    shown_at: ?i64 = null,
    /// The last frame has enough of the call to allow it, and since when the terminal shows that.
    legible: bool = false,
    legible_at: ?i64 = null,
    /// The last key that came too early.
    early_at: i64 = std.math.minInt(i64) / 2,
    /// The user has answered with `a` or `p`, so the keys that follow are for the prompt.
    used: bool = false,
    selected: ?usize = null,
    /// The free answer to a question.
    editor: Editor,
    /// The body laid out for a width: a diff of a large file is not made again for every frame.
    laid: std.heap.ArenaAllocator,
    laid_rows: []const Row = &.{},
    /// Its first rows that say what is asked, and what of the effect could not be laid out.
    laid_top: usize = 0,
    laid_for: struct { width: usize = 0, selected: ?usize = null, step: Step = .ask } = .{},

    const Step = enum { ask, session, project };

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
                .permission => |p| .{ .permission = .{ .call = p.call, .preview = p.preview, .reason = p.reason, .session = p.session, .project = p.project } },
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
        return p.allows(k) != null and if (p.legible_at) |since| t - since >= guard_ms else false;
    }

    /// What `k` would answer to the permission on the screen, if it came at a better time.
    pub fn meant(p: *const Prompt, k: keys.Key) ?u8 {
        if (p.ask != .permission or p.shown_at == null) return null;
        if (isChar(k, 'n')) return 'n';
        return if (p.legible) p.allows(k) else null;
    }

    /// `k` when it is one of the keys on the way to allow the call.
    fn allows(p: *const Prompt, k: keys.Key) ?u8 {
        const x = &p.ask.permission;
        if (isChar(k, 'y')) return 'y';
        if (p.step != .ask) return null;
        if (isChar(k, 'a') and x.session != null) return 'a';
        return if (isChar(k, 'p') and x.project != null) 'p' else null;
    }

    /// Asks something else from now on, which the user has to see first.
    pub fn goTo(p: *Prompt, step: Step) void {
        p.step = step;
        p.used = true;
        p.legible = false;
        p.hidden();
    }

    /// A key that may answer, see `takes`. Esc and Ctrl-C are the caller's.
    pub fn key(p: *Prompt, k: keys.Key) !Outcome {
        if (k.isCtrl('o')) return .show_all;
        const q = switch (p.ask) {
            .permission => {
                if (isChar(k, 'n')) {
                    if (p.step == .ask) return .deny;
                    p.goTo(.ask);
                    return .step;
                }
                switch (p.allows(k) orelse return .nothing) {
                    'y' => return switch (p.step) {
                        .ask => .allow,
                        .session => .allow_session,
                        .project => .allow_project,
                    },
                    'a' => p.goTo(.session),
                    else => p.goTo(.project),
                }
                return .step;
            },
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
                if (p.step != .ask) {
                    const what = if (p.step == .session) x.session.? else x.project.?;
                    try rows.appendSlice(arena, try wrap_mod.wrap(arena, &.{
                        .{ .text = if (p.step == .session) "Allow from now on in this session?" else "Allow from now on in this project?", .style = .{ .fg = .yellow } },
                    }, .{ .width = width }));
                    try rows.appendSlice(arena, try wrap_mod.wrap(arena, &.{.{ .text = try written.oneWay(arena, what), .style = .{ .bold = true } }}, .{
                        .width = width,
                        .first = &.{.{ .text = "  " }},
                        .rest = &.{.{ .text = "  " }},
                        .mode = .exact,
                    }));
                    return .{ .rows = rows.items, .top = rows.items.len };
                }
                // In full, and written out: it can be the model's text. So can the effect, which
                // `cards` has written out already.
                try rows.appendSlice(arena, try wrap_mod.wrap(arena, &.{
                    .{ .text = "Allow ", .style = .{ .fg = .yellow } },
                    .{ .text = try written.name(arena, x.call.name), .style = .{ .fg = .yellow, .bold = true } },
                    .{ .text = "?", .style = .{ .fg = .yellow } },
                }, .{ .width = width, .rest = &.{.{ .text = "  " }}, .mode = .exact }));
                if (x.reason.len > 0) try rows.appendSlice(arena, try wrap_mod.wrap(arena, &.{.{ .text = try written.text(arena, x.reason), .style = .{ .fg = .red } }}, .{ .width = width }));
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
        if (p.laid_rows.len == 0 or p.laid_for.width != width or p.laid_for.selected != p.selected or p.laid_for.step != p.step) {
            p.laid_rows = &.{};
            _ = p.laid.reset(.retain_capacity);
            const l = try p.lay(p.laid.allocator(), width);
            p.laid_rows = l.rows;
            p.laid_top = l.top;
            p.laid_for = .{ .width = width, .selected = p.selected, .step = p.step };
        }
        return p.laid_rows;
    }

    /// The first rows of the body in `height` rows, the last of which says what is missing.
    /// Decides whether that is enough to allow the call.
    pub fn shown(p: *Prompt, arena: std.mem.Allocator, width: usize, height: usize) ![]const Row {
        const all = try p.rowsFor(width);
        // What is remembered has to be there in full.
        p.legible = all.len <= height or p.step == .ask and height >= p.laid_top + min_effect_rows + 1;
        if (!p.legible) p.legible_at = null;
        if (all.len <= height or height == 0) return all[0..@min(all.len, height)];
        const missing = try std.fmt.allocPrint(arena, "{d} more lines, Ctrl-O shows all", .{all.len - (height - 1)});
        const row = try picker.cut(arena, &.{.{ .text = missing, .style = .{ .fg = .yellow, .bold = true } }}, width);
        return std.mem.concat(arena, Row, &.{ all[0 .. height - 1], &.{row} });
    }

    pub fn answerHeight(p: *const Prompt, arena: std.mem.Allocator, width: usize) !usize {
        return if (p.ask == .permission) (try p.keysRows(arena, width, true)).len else (try p.editor.view(arena, width, max_answer_rows)).rows.len + 1;
    }

    fn no(p: *const Prompt) []const Span {
        return if (p.step == .ask) &.{ key_n, .{ .text = " no", .style = faint } } else &.{ key_n, .{ .text = " back", .style = faint } };
    }

    /// The keys of a permission. One row when not `legible`: what is legible then must not
    /// depend on it.
    fn keysRows(p: *const Prompt, arena: std.mem.Allocator, width: usize, legible: bool) ![]const Row {
        const x = &p.ask.permission;
        var out: std.ArrayList(Span) = .empty;
        const add = struct {
            fn f(a: std.mem.Allocator, to: *std.ArrayList(Span), k: []const u8, what: []const u8) !void {
                try to.appendSlice(a, &.{ .{ .text = k, .style = .{ .bold = true } }, .{ .text = what, .style = faint } });
            }
        }.f;
        if (!legible) {
            try out.appendSlice(arena, &.{ .{ .text = if (width < 25) "too small" else "window too small", .style = .{ .fg = .yellow } }, .{ .text = " · ", .style = faint } });
        } else if (p.step != .ask) {
            try add(arena, &out, "y", " remember and run · ");
        } else {
            try add(arena, &out, "y", " once · ");
            if (x.session != null) try add(arena, &out, "a", " this session · ");
            if (x.project != null) try add(arena, &out, "p", " this project · ");
        }
        try out.appendSlice(arena, p.no());
        return wrap_mod.wrap(arena, out.items, .{ .width = width });
    }

    /// How to answer, in `height` rows, at least 1. Null: no cursor. After `shown`. Where its keys
    /// have no room, nothing but `n` answers, and that is always there.
    pub fn answer(p: *Prompt, arena: std.mem.Allocator, width: usize, height: usize) !struct { rows: []const Row, cursor: ?Cursor } {
        if (p.ask == .permission) {
            var rows = try p.keysRows(arena, width, p.legible);
            if (rows.len > height) {
                p.legible = false;
                p.legible_at = null;
                rows = try p.keysRows(arena, width, false);
            }
            if (rows.len > height) rows = try arena.dupe(Row, &.{try picker.cut(arena, p.no(), width)});
            return .{ .rows = rows, .cursor = null };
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
        try std.testing.expect(std.mem.startsWith(u8, try lines(a, (try p.answer(a, 40, 1)).rows), "window too small · n no"));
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
    try h.has("  two\ny once");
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
    try h.has("Allow apply_patch?\nmove a to b (replaces the file that is there)\n  1 - 1\n  1 + 2\ndelete l (only the link; /x/real stays)\ny once");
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
            try h.has("Allow shell?\n  two\ny once");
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
    try h.has("Allow shell?\n  a\n  b\n2 more lines, Ctrl-O shows all\ny once");
    h.now += 299;
    try h.typed("y");
    try h.has("2 more lines, Ctrl-O shows all\ny once · n no\ny went to the draft");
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

fn offered(seq: u64) bridge.What {
    return .{ .permission = .{ .seq = seq, .call = .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"zig build test -Dx\"}" }, .preview = null, .session = "zig build test …", .project = "zig build test …" } };
}

test "R14: what will be remembered is shown before it is, and only its y allows the call" {
    var h = try running();
    defer h.deinit();
    try h.event(offered(1));
    try h.has("Allow shell?\n  zig build test -Dx\ny once · a this session · p this project · n no\n");
    h.now += 300;
    try h.typed("p");
    try std.testing.expectEqual(null, h.action());
    try h.has("Allow from now on in this project?\n  zig build test …\ny remember and run · n back\n");
    // It is another question, so it waits as well; but `p` was no typing.
    h.now += 299;
    try h.typed("\r");
    h.now += 299;
    try h.typed("\r");
    h.now += 300;
    try h.typed("n");
    try std.testing.expectEqual(null, h.action());
    try h.has("Allow shell?");
    // `n` was typing: whoever types "any" allows nothing.
    h.now += 300;
    try h.typed("y");
    try std.testing.expectEqual(null, h.action());
    h.now += 1000;
    try h.typed("a");
    try h.has("in this session?\n  zig build test …\ny remember");
    try h.typed("\x1b");
    try h.has("Allow shell?");
    try std.testing.expectEqual(null, h.action());
    h.now += 1000;
    try h.typed("p");
    _ = try h.screen();
    h.now += 300;
    try h.typed("y");
    try std.testing.expect(h.action().?.answer.answer == .allow_project);
    // Ctrl-C stops the turn in the second step too.
    try h.event(offered(2));
    _ = try h.screen();
    h.now += 1000;
    try h.typed("a");
    _ = try h.screen();
    try h.typed("\x03");
    try std.testing.expect(h.action().? == .cancel);
}

test "R14: without an offer its key is missing, and a reason comes before the call" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p = madeCall("shell", "{\"command\":\"rm -rf x\"}");
    defer p.deinit();
    p.ask.permission.reason = "dangerous: rm -rf\x1b";
    try std.testing.expectEqualStrings("Allow shell?\ndangerous: rm -rf\\x1b\n  rm -rf x\n", try lines(a, try p.shown(a, 40, 10)));
    try std.testing.expectEqualStrings("y once · n no\n", try lines(a, (try p.answer(a, 40, 5)).rows));
    for ("ap") |c| try std.testing.expect(try p.key(.{ .code = .{ .char = c } }) == .nothing);
    // The reason is needed to allow it.
    _ = try p.shown(a, 40, 2);
    try std.testing.expect(!p.legible);
}

test "R14: what is remembered has to be on the screen in full, and narrow windows keep the keys" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p = madeCall("shell", "{\"command\":\"x\"}");
    defer p.deinit();
    p.ask.permission.session = "x '" ++ shared.text.repeat("w", 60) ++ "'";
    _ = try p.shown(a, 19, 10);
    try std.testing.expectEqual(@as(usize, 2), try p.answerHeight(a, 19));
    try std.testing.expect(std.mem.endsWith(u8, try lines(a, (try p.answer(a, 19, 5)).rows), "n no\n"));
    try std.testing.expect(try p.key(.{ .code = .{ .char = 'a' } }) == .step);
    const all = (try p.rowsFor(19)).len;
    for ([_]usize{ all - 1, all }) |height| {
        _ = try p.shown(a, 19, height);
        _ = p.seen(0);
        try std.testing.expectEqual(height == all, p.takes(.{ .code = .{ .char = 'y' } }, 1000, true));
        const keys_rows = try lines(a, (try p.answer(a, 19, 5)).rows);
        try std.testing.expectEqual(height < all, std.mem.eql(u8, keys_rows, "too small · n back\n"));
    }
}

test "R14: keys that come together are text, and remember and allow nothing" {
    // In the question, and in the second step of `a` and `p`.
    for ([_][]const u8{ "", "a", "p" }) |way| for ([_][]const u8{
        "pay",                 "any",                  "ay",   "py",                    "yes", "yarn install", "yy", "pppp", "aaay", "yyyyyyyyyy", "no", "nay", "p y", "y y", "pa",
        "\x1b[200~y\x1b[201~", "\x1b[200~p\x1b[201~y", "ya\r", "\x1b[200~y\n\x1b[201~",
    }) |typed_| {
        errdefer std.debug.print("after {s}: {s}\n", .{ way, typed_ });
        var h = try running();
        defer h.deinit();
        try h.event(offered(1));
        _ = try h.screen();
        h.now += 1000;
        try h.typed(way);
        const step = h.app.prompt.?.step;
        _ = try h.screen();
        h.now += 1000;
        try h.typed(typed_);
        try std.testing.expectEqual(null, h.action());
        try std.testing.expectEqual(step, h.app.prompt.?.step);
        // All of it is in the draft, and only a second later a key counts.
        const a = h.arena.allocator();
        var want = try std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, typed_, "\x1b[200~", ""), "\x1b[201~", "");
        want = try std.mem.replaceOwned(u8, a, want, "\r", "");
        try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ "draft", want }), h.app.editor.text.items);
        _ = try h.screen();
        h.now += 999;
        try h.typed("y");
        try std.testing.expectEqual(null, h.action());
        _ = try h.screen();
        h.now += 1000;
        try h.typed("y");
        const got = h.action().?.answer.answer;
        try std.testing.expect(switch (step) {
            .ask => got == .allow,
            .session => got == .allow_session,
            .project => got == .allow_project,
        });
    };
}

test "R14: no key answers the second step, or the first one again, before it is on the screen" {
    for ([_]i64{ 0, 1, 5000 }) |later| for ([_][]const u8{ "y", "n", "a", "p" }) |k| for ([_]bool{ false, true }) |back| {
        errdefer std.debug.print("{s} after {d} ms, back: {}\n", .{ k, later, back });
        var h = try running();
        defer h.deinit();
        try h.event(offered(1));
        _ = try h.screen();
        h.now += 1000;
        try h.typed("p");
        if (back) {
            _ = try h.screen();
            h.now += 1000;
            try h.typed("\x1b");
        }
        const step = h.app.prompt.?.step;
        h.now += later;
        try h.typed(k); // of another read than the key before
        try std.testing.expectEqual(null, h.action());
        try std.testing.expectEqual(step, h.app.prompt.?.step);
    };
}

test "R14: a key that is held down opens the second step and no more" {
    for ([_][]const u8{ "a", "p" }) |k| for ([_]i64{ 0, 250, 500, 2000 }) |delay| {
        var h = try running();
        defer h.deinit();
        try h.event(offered(1));
        _ = try h.screen();
        h.now += 1000;
        try h.typed(k);
        _ = try h.screen();
        try types(&h, &.{k}, delay);
        try types(&h, &(@as([100][]const u8, @splat(k))), 30);
        try types(&h, &.{"y"}, 999); // the hand goes on to `y`
        try h.has("y went to the draft · wait a second, press it again");
        h.now += 1000;
        try h.typed("n");
        try std.testing.expectEqual(null, h.action());
        try std.testing.expectEqual(null, h.app.notice); // it was about the second step
        try h.has("Allow shell?");
        // A held `n` goes back once and denies nothing.
        try types(&h, &.{"n"}, 500);
        try types(&h, &(@as([100][]const u8, @splat("n"))), 30);
        try std.testing.expect(h.app.prompt.?.step == .ask);
    };
}

test "R14: in the second step Esc goes back, also with a list behind it, and Ctrl-C stops the turn" {
    for ([_][]const u8{ "a", "p" }) |k| for ([_]bool{ false, true }) |list| for ([_]i64{ 0, 299, 1000 }) |later| {
        var h = try running();
        defer h.deinit();
        const policy: @import("../permissions/permissions.zig").decide.Policy = .{ .places = .{ .root = "/p", .real_root = "/p", .home = null }, .session_approvals = &.{.edits} };
        if (list) try h.app.showPermissions(policy);
        try h.event(offered(1));
        _ = try h.screen();
        h.now += 1000;
        try h.typed(k);
        if (later > 0) try h.has("y remember and run · n back");
        h.now += later;
        if (later == 299) {
            try h.typed("y");
            try std.testing.expect(h.app.notice != null);
        }
        try h.typed("\x1b");
        try std.testing.expectEqual(null, h.action());
        try std.testing.expectEqual(null, h.app.notice); // it was about the second step
        try std.testing.expectEqual(list, h.app.list != null);
        try h.has("Allow shell?\n  zig build test -Dx\ny once · a this session · p this project · n no\n");
        h.now += 1000;
        try h.typed(k);
        if (later > 0) _ = try h.screen();
        h.now += later;
        try h.typed("\x03");
        try std.testing.expect(h.action().? == .cancel);
        try std.testing.expect(h.app.prompt == null);
        try std.testing.expectEqual(null, h.action());
    };
}

test "R14: a resize keeps the second step, and its y waits until all of it was in view" {
    var h = try running();
    defer h.deinit();
    const a = h.arena.allocator();
    var what = offered(1);
    what.permission.project = "zig '" ++ shared.text.repeat("w", 150) ++ "' …";
    try h.event(what);
    _ = try h.screen();
    h.now += 1000;
    try h.typed("p");
    try h.has("…\ny remember and run · n back\n");
    h.app.resized(.{ .cols = 30, .rows = 8 }); // not all of it
    h.now += 1000;
    const small = try h.screen();
    try std.testing.expect(std.mem.indexOf(u8, small, " more lines") != null and std.mem.indexOf(u8, small, "\nwindow too small · n back\n") != null);
    h.now += 5000;
    try h.typed("y");
    try std.testing.expectEqual(null, h.action());
    try std.testing.expect(h.app.prompt.?.step == .project);
    h.app.resized(.{ .cols = 60, .rows = 20 });
    h.now += 5000;
    try h.typed("y"); // not painted yet
    try std.testing.expectEqual(null, h.action());
    try h.has(try std.mem.concat(a, u8, &.{ "…\ny remember and run · n back\n", "" }));
    h.now += 1000;
    _ = try h.screen();
    h.app.resized(.{ .cols = 60, .rows = 20 });
    _ = try h.screen();
    h.now += 299;
    try h.typed("y");
    try std.testing.expectEqual(null, h.action());
    _ = try h.screen();
    h.now += 1000;
    try h.typed("y");
    try std.testing.expect(h.action().?.answer.answer == .allow_project);
}

/// `text` with one space between its words: rows of words are put together again.
fn unwrapped(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var words = std.mem.tokenizeAny(u8, text, " \n");
    while (words.next()) |w| try out.print(arena, "{s} ", .{w});
    return out.items;
}

test "R14: in any width and height the keys on the screen are those that answer, and n is one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Step = @FieldType(Prompt, "step");
    for (10..81) |width| for (1..6) |height| for ([_]usize{ 2, 30 }) |body| for (std.enums.values(Step)) |step| for (0..4) |offers| {
        _ = arena.reset(.retain_capacity);
        errdefer std.debug.print("{d}x{d}, body {d}, {t}, offers {d}\n", .{ width, height, body, step, offers });
        var p = madeCall("shell", "{\"command\":\"a\\nb\\nc\\nd\"}");
        defer p.deinit();
        if (offers & 1 != 0) p.ask.permission.session = "x …";
        if (offers & 2 != 0) p.ask.permission.project = "x …";
        if (step == .session and offers & 1 == 0 or step == .project and offers & 2 == 0) continue;
        if (step != .ask) p.goTo(step);
        // A larger window was there before.
        _ = try p.shown(a, width, 30);
        _ = try p.answer(a, width, 10);
        _ = p.seen(0);
        _ = try p.shown(a, width, body);
        const rows = (try p.answer(a, width, height)).rows;
        _ = p.seen(0);
        try std.testing.expect(rows.len >= 1 and rows.len <= height);
        for (rows) |r| try std.testing.expect(r.cols <= width);
        const s = try unwrapped(a, try lines(a, rows));
        try std.testing.expect(std.mem.endsWith(u8, s, if (step == .ask) "n no " else "n back "));
        for ([_]u8{ 'y', 'a', 'p', 'n' }, [_][]const u8{ if (step == .ask) "y once" else "y remember and run", "a this session", "p this project", "n " }) |c, label| {
            const k: keys.Key = .{ .code = .{ .char = c } };
            const there = std.mem.indexOf(u8, s, label) != null;
            try std.testing.expectEqual(there, p.takes(k, 1000, true));
            try std.testing.expectEqual(there, p.meant(k) != null);
        }
        // Nothing is left out in what the smallest window of the app has room for.
        if (body == 30 and width >= 19 and height >= 3) try std.testing.expectEqual(offers & 1 != 0 and step == .ask, std.mem.indexOf(u8, s, "a this session") != null);
    };
}

test "R14: in every window of the app the keys on the screen do what they say, and the others nothing" {
    for ([_]u16{ 20, 21, 24, 25, 26, 28, 30, 35, 40, 48, 49, 60, 80 }) |cols| for (6..12) |height| for ([_][]const u8{ "", "a", "p" }) |way| for ([_][]const u8{ "y", "a", "p", "n" }) |k| {
        errdefer std.debug.print("{d}x{d}: {s} after {s}\n", .{ cols, height, k, way });
        var h = try running();
        defer h.deinit();
        try h.event(offered(1));
        _ = try h.screen();
        h.now += 1000;
        try h.typed(way);
        h.app.resized(.{ .cols = cols, .rows = @intCast(height) });
        const s = try unwrapped(h.arena.allocator(), try h.screen());
        const there = std.mem.indexOf(u8, s, switch (k[0]) {
            'y' => if (way.len == 0) " y once ·" else " y remember and run ·",
            'a' => " a this session ·",
            'p' => " p this project ·",
            else => if (way.len == 0) " n no " else " n back ",
        }) != null;
        errdefer std.debug.print("{s}\n", .{s});
        if (k[0] == 'n') try std.testing.expect(there);
        if (height == 11 and k[0] == 'y') try std.testing.expect(there);
        h.now += 1000;
        const before = h.app.prompt.?.step;
        try h.typed(k);
        const act = h.action();
        const moved = h.app.prompt == null or h.app.prompt.?.step != before;
        try std.testing.expectEqual(there, act != null or moved);
        if (act) |x| try std.testing.expect(switch (k[0]) {
            'y' => if (way.len == 0) x.answer.answer == .allow else if (way[0] == 'a') x.answer.answer == .allow_session else x.answer.answer == .allow_project,
            'n' => way.len == 0 and x.answer.answer == .deny,
            else => false,
        });
    };
}

const permissions = @import("../permissions/permissions.zig");
const permission_commands = @import("permission_commands.zig");
const Approval = permissions.Approval;

/// What the second step says in front of its keys, put together again.
fn said(arena: std.mem.Allocator, rows: []const Row) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var all = std.mem.splitScalar(u8, try lines(arena, rows), '\n');
    while (all.next()) |l| if (std.mem.startsWith(u8, l, "Allow from now on")) break;
    while (all.next()) |l| {
        if (!std.mem.startsWith(u8, l, "  ")) break;
        try out.appendSlice(arena, l[2..]);
    }
    return out.items;
}

test "R14, R20: what is remembered can be read in one way only, and /permissions says it in the same words" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var list: std.ArrayList(Approval) = .empty;
    try list.append(a, .edits);
    const odd = [_][]const u8{ "…", "b …", "\x1b[2J", "\\x1b[2J", "b\nc", "b\\nc", "b\tc", "\u{202e}b", "\\u{202e}b", "\u{200b}", "\\u{200b}", "b c", "'b'", "\"b\"", "b' …", "everything", "b and everything in /c", "b' everything in '/c", "\xff", "\\xff", "👩\u{200d}💻", "日本" };
    for (odd) |w| {
        for ([_]bool{ true, false }) |yes| {
            try list.append(a, .{ .command = .{ .words = try a.dupe([]const u8, &.{ "touch", w }), .start = yes } });
            try list.append(a, .{ .command = .{ .words = try a.dupe([]const u8, &.{w}), .start = yes } });
            try list.append(a, .{ .folder = .{ .path = try std.mem.concat(a, u8, &.{ "/a/", w }), .edit = yes } });
        }
        try list.append(a, .{ .site = w });
    }
    for ([_][]const []const u8{ &.{"touch"}, &.{ "touch", "" }, &.{ "touch", "b", "c" }, &.{ "read", "everything", "in", "/a" }, &.{ "all", "edits", "in", "this", "project" } }) |w| for ([_]bool{ true, false }) |yes| try list.append(a, .{ .command = .{ .words = w, .start = yes } });
    const entries = try a.alloc(permission_commands.Entry, list.items.len);
    for (entries, list.items) |*e, x| e.* = .{ .scope = .project, .approval = x };
    const items = (try permission_commands.entryItems(a, entries))[1..];
    var seen_: std.StringHashMapUnmanaged(void) = .empty;
    for (list.items, items) |x, item| {
        errdefer std.debug.print("{s}\n", .{item.label});
        var p = madeCall("shell", "{}");
        defer p.deinit();
        p.ask.permission.session = try permissions.suggest.text(a, x);
        p.ask.permission.project = p.ask.permission.session;
        for ([_]@FieldType(Prompt, "step"){ .session, .project }) |step| {
            p.goTo(step);
            for ([_]usize{ 1000, 40 }) |width| {
                const rows = try p.body(a, width);
                // Nothing of it starts a row of its own.
                if (width == 1000) try std.testing.expectEqual(@as(usize, 2), rows.len);
                try std.testing.expectEqualStrings(item.label, try said(a, rows));
            }
        }
        for (item.label) |c| try std.testing.expect(c >= 0x20 and c != 0x7f);
        for ([_][]const u8{ "\u{202e}", "\u{200b}" }) |bad| try std.testing.expect(std.mem.indexOf(u8, item.label, bad) == null);
        try std.testing.expect(!(try seen_.getOrPut(a, item.label)).found_existing);
    }
}

// With a real turn.

const TestUi = @import("test_ui.zig").TestUi;

/// A turn whose first call has its prompt on the screen.
const Turn = struct {
    t: *TestUi,
    /// When the next key is typed: each one long after the last.
    at: i64,

    fn start(script: []const u8) !Turn {
        const t = try TestUi.init(script);
        errdefer t.deinit();
        return begin(t);
    }
    fn begin(t: *TestUi) !Turn {
        var r: Turn = .{ .t = t, .at = t.ui.now() };
        try r.press("go\r");
        for (0..10_000) |_| {
            try t.ui.drain();
            if (t.ui.app.prompt != null) {
                try r.paint();
                return r;
            }
            try std.testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        return error.NothingAsked;
    }
    fn press(r: *Turn, k: []const u8) !void {
        r.at += 5000;
        try r.t.typed(k, r.at);
        try r.t.ui.act();
        try r.paint();
    }
    fn paint(r: *Turn) !void {
        try r.t.ui.paint();
        _ = try r.t.written(); // a terminal that nobody reads takes no more
    }
    fn rows(r: *Turn) ![]const Row {
        return (try r.t.ui.app.frame(r.t.arena.allocator(), r.t.ui.now())).rows;
    }
    /// Waits for the end. All that the transcript got since the last frame.
    fn end(r: *Turn) ![]const u8 {
        for (0..10_000) |_| {
            try r.t.ui.drain();
            if (r.t.ui.turn == null) return unwrapped(r.t.arena.allocator(), try lines(r.t.arena.allocator(), r.t.ui.app.finished.items));
            try std.testing.expect(r.t.ui.app.prompt == null);
            try std.testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        return error.TurnNeverEnded;
    }
    fn has(r: *Turn, name: []const u8) bool {
        r.t.tmp.dir.access(std.testing.io, name, .{}) catch return false;
        return true;
    }
    fn policy(r: *Turn) !permissions.decide.Policy {
        return r.t.ui.rt.?.permissions.policy(r.t.arena.allocator());
    }
};

const touch_made = "{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"touch made\"}}]}\n{\"text\":\"ok\"}\n";

test "R14, R15, R16, R17: what the second step says is what is stored" {
    const io = std.testing.io;
    const Case = struct { tool: []const u8, args: []const u8, want: []const u8, project: bool = true };
    for ([_]Case{
        .{ .tool = "shell", .args = "{\"command\":\"touch made 'x y'\"}", .want = "touch …" },
        .{ .tool = "shell", .args = "{\"command\":\"mkfifo 'a b' '…'\"}", .want = "mkfifo 'a b' '…'" },
        .{ .tool = "read", .args = "{\"path\":\"../everything in/f\"}", .want = "read everything in '@/everything in'" },
        .{ .tool = "write", .args = "{\"path\":\"../everything in/new\",\"content\":\"x\"}", .want = "edit everything in '@/everything in'" },
        .{ .tool = "web_fetch", .args = "{\"url\":\"http://LOCALHOST.:1/x\"}", .want = "web pages of localhost:1" },
        .{ .tool = "write", .args = "{\"path\":\"new\",\"content\":\"x\"}", .want = "all edits in this project", .project = false },
    }) |c| for ([_][]const u8{ "a", "p" }) |k| {
        errdefer std.debug.print("{s} {s}\n", .{ k, c.want });
        const t = try TestUi.init("");
        defer t.deinit();
        const a = t.arena.allocator();
        try t.tmp.dir.createDirPath(io, "everything in");
        try t.tmp.dir.writeFile(io, .{ .sub_path = "everything in/f", .data = "x\n" });
        try t.tmp.dir.writeFile(io, .{ .sub_path = "script.jsonl", .data = try std.fmt.allocPrint(a, "{{\"tool_calls\":[{{\"name\":\"{s}\",\"args\":{s}}}]}}\n{{\"text\":\"ok\"}}\n", .{ c.tool, c.args }) });
        var r = try Turn.begin(t);
        const base = try t.tmp.dir.realPathFileAlloc(io, ".", a);
        const want = try std.mem.replaceOwned(u8, a, c.want, "@", base);
        try r.press(k);
        if (k[0] == 'p' and !c.project) {
            try std.testing.expect(t.ui.app.prompt.?.step == .ask);
            continue;
        }
        const shown = try said(a, try r.rows());
        try std.testing.expectEqualStrings(want, shown);
        const before = try r.policy();
        try std.testing.expect(before.session_approvals.len == 0 and before.project_approvals.len == 0);
        try r.press("y");
        try std.testing.expect(std.mem.indexOf(u8, try r.end(), "not remembered") == null);
        const after = try r.policy();
        const lists = if (k[0] == 'a') .{ after.session_approvals, after.project_approvals } else .{ after.project_approvals, after.session_approvals };
        try std.testing.expect(lists[0].len == 1 and lists[1].len == 0);
        try std.testing.expectEqualStrings(shown, try written.oneWay(a, try permissions.suggest.text(a, lists[0][0])));
        // For a project also in the file, word for word.
        if (k[0] == 'a') try std.testing.expect(!r.has("home/permissions.json")) else {
            const list = try t.ui.rt.?.permissions.store.load(a);
            try std.testing.expect(list.len == 1 and list[0].eql(lists[0][0]));
        }
    };
}

test "R14: what changes while the prompt is open changes nothing about what it stores" {
    var r = try Turn.start(touch_made);
    defer r.t.deinit();
    const state = &r.t.ui.rt.?.permissions;
    const a = r.t.arena.allocator();
    try r.press("\x1b[Z");
    try std.testing.expect(state.getMode() == .ask);
    try r.press("p");
    try r.press("\x1b[Z");
    try std.testing.expect(state.getMode() == .ask);
    state.setMode(.auto);
    // Another cx stores the same one, and one more.
    _ = try state.store.change(a, .{ .add = .{ .command = .{ .words = &.{"touch"}, .start = true } } });
    _ = try state.store.change(a, .{ .add = .{ .site = "b.com" } });
    try state.remember(.session, .edits);
    try std.testing.expectEqualStrings("touch …", try said(a, try r.rows()));
    try std.testing.expect(!r.has("repo/made"));
    try r.press("y");
    _ = try r.end();
    try std.testing.expect(r.has("repo/made"));
    const after = try r.policy();
    try std.testing.expect(after.session_approvals.len == 1 and after.session_approvals[0] == .edits);
    try std.testing.expectEqual(@as(usize, 2), after.project_approvals.len);
    var n: usize = 0;
    for (after.project_approvals) |x| n += @intFromBool(x.eql(.{ .command = .{ .words = &.{"touch"}, .start = true } }));
    try std.testing.expectEqual(@as(usize, 1), n);
}

test "R18: when an approval cannot be stored, the call runs and the UI says so" {
    var r = try Turn.start(touch_made);
    defer r.t.deinit();
    const io = std.testing.io;
    try r.t.tmp.dir.writeFile(io, .{ .sub_path = "home/permissions.json", .data = "{broken" });
    try r.press("p");
    try r.press("y");
    const s = try r.end();
    errdefer std.debug.print("{s}\n", .{s});
    try std.testing.expect(std.mem.indexOf(u8, s, "not remembered: permissions.json cannot be read; correct or delete it") != null);
    try std.testing.expect(r.has("repo/made"));
    try std.testing.expectEqualStrings("{broken", try r.t.tmp.dir.readFileAlloc(io, "home/permissions.json", r.t.arena.allocator(), .limited(100)));
}

test "R18: while another cx holds the lock the UI takes keys, and then the call runs" {
    var r = try Turn.start(touch_made);
    defer r.t.deinit();
    const io = std.testing.io;
    const lock = try r.t.tmp.dir.createFile(io, "home/permissions.lock", .{ .truncate = false });
    defer lock.close(io);
    try std.testing.expect(try lock.tryLock(io, .exclusive));
    try r.press("p");
    try r.press("y");
    try r.press("still here");
    const s = try lines(r.t.arena.allocator(), try r.rows());
    try std.testing.expect(std.mem.indexOf(u8, s, "> still here") != null);
    // It was typed while the turn waited.
    try r.t.ui.drain();
    try std.testing.expect(r.t.ui.turn != null and !r.has("repo/made"));
    const ended = try r.end();
    errdefer std.debug.print("{s}\n", .{ended});
    try std.testing.expect(std.mem.indexOf(u8, ended, "not remembered: another cx is using permissions.json ") != null);
    try std.testing.expect(r.has("repo/made"));
    try std.testing.expectEqual(@as(usize, 0), (try r.policy()).project_approvals.len);
}

test "R14: text that the terminal sends in one piece answers nothing in either step" {
    var r = try Turn.start(touch_made);
    defer r.t.deinit();
    const app = &r.t.ui.app;
    for ([_]@FieldType(Prompt, "step"){ .ask, .project }) |step| {
        if (step == .project) try r.press("p");
        for ([_][]const u8{ "yes", "pay", "any", "now", "\x1b[200~y\x1b[201~" }) |text| {
            try r.press(text);
            try std.testing.expectEqual(step, app.prompt.?.step);
        }
    }
    try std.testing.expectEqualStrings(shared.text.repeat("yespayanynowy", 2), app.editor.text.items);
    try r.press("y");
    _ = try r.end();
    try std.testing.expect(r.has("repo/made"));
}
