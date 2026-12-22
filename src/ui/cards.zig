//! What the transcript says about a tool call, and what a permission prompt shows of one.
//! Diffs and names are written out as in `written.zig` in both; only output is stripped.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const tools = @import("../tools/tools.zig");
const diff = @import("diff.zig");
const picker = @import("picker.zig");
const style = @import("style.zig");
const width_mod = @import("width.zig");
const wrap_mod = @import("wrap.zig");
const written = @import("written.zig");
const chat = shared.chat;
const Row = wrap_mod.Row;
const Span = style.Span;
const Style = style.Style;

pub const max_diff_lines = 40;
pub const max_output_lines = 5;
/// Rows that `effect` gives at most; the rest is only counted.
pub const max_effect_rows = 20_000;
const max_line_bytes = 2000;

const faint: Style = .{ .fg = .gray };
/// Only the note that `effect` starts with has it.
const left_out: Style = .{ .fg = .yellow, .bold = true };
/// In front of the later rows of a title. No title and no row of a diff starts like this.
const title_rest = "  ↳ ";

const KnownTool = struct {
    name: []const u8,
    /// The argument that says what a call is about.
    main: ?[]const u8,
    args: []const []const u8,
};

/// The built-in tools. A test compares them with the registry.
const known_tools = [_]KnownTool{
    .{ .name = "read", .main = "path", .args = &.{ "path", "offset", "limit" } },
    .{ .name = "write", .main = "path", .args = &.{ "path", "content" } },
    .{ .name = "edit", .main = "path", .args = &.{ "path", "old_string", "new_string", "replace_all" } },
    .{ .name = "apply_patch", .main = "patch", .args = &.{"patch"} },
    .{ .name = "glob", .main = "pattern", .args = &.{ "pattern", "path" } },
    .{ .name = "grep", .main = "pattern", .args = &.{ "pattern", "path", "include", "case_insensitive", "max_results" } },
    .{ .name = "shell", .main = "command", .args = &.{ "command", "timeout_ms", "background", "action", "id" } },
    .{ .name = "web_fetch", .main = "url", .args = &.{ "url", "max_bytes" } },
    .{ .name = "todo", .main = null, .args = &.{"todos"} },
    .{ .name = "question", .main = "question", .args = &.{ "question", "options" } },
    .{ .name = "read_tool_result", .main = "handle", .args = &.{ "handle", "offset", "limit" } },
    .{ .name = "skill", .main = "name", .args = &.{"name"} },
};

fn knownTool(name: []const u8) ?KnownTool {
    for (known_tools) |t| if (std.mem.eql(u8, t.name, name)) return t;
    return null;
}

const Arg = struct {
    key: []const u8,
    /// As it is in the JSON text.
    json: []const u8,
};

/// The arguments of a call, as the tool takes them.
const Args = struct {
    /// What the call is about, in full: the value of the tool's main argument, or the action
    /// on a background job.
    main: ?[]const u8 = null,
    is_path: bool = false,
    /// `main` is in cx's own words, not an argument.
    is_job: bool = false,
    /// The others that the tool knows; for a tool unknown here all of them.
    used: []const Arg,
    /// Those that the tool ignores.
    ignored: []const Arg,
    /// Arguments that are only counted, without their rows.
    more: usize,
};

/// Null when `json` is not one JSON object. Keys and `main` are in `arena` or in `json`.
fn parse(arena: std.mem.Allocator, name: []const u8, json: []const u8) !?Args {
    return parseJson(arena, name, json) catch |e| switch (e) {
        error.OutOfMemory => e,
        else => null,
    };
}

fn parseJson(arena: std.mem.Allocator, name: []const u8, json: []const u8) !?Args {
    const tool = knownTool(name);
    var main: ?Arg = null;
    var job: struct { action: ?[]const u8 = null, id: ?i64 = null } = .{};
    var used: std.ArrayList(Arg) = .empty;
    var ignored: std.ArrayList(Arg) = .empty;
    var more: usize = 0;

    var s: std.json.Scanner = .initCompleteInput(arena, json);
    if (try s.next() != .object_begin) return null;
    while (true) {
        const key = switch (try s.nextAllocMax(arena, .alloc_if_needed, json.len)) {
            .object_end => break,
            inline .string, .allocated_string => |k| k,
            else => return null,
        };
        _ = try s.peekNextTokenType();
        const start = s.cursor;
        try s.skipValue();
        const arg: Arg = .{ .key = key, .json = json[start..s.cursor] };
        const list = if (tool) |t| list: {
            if (t.main) |m| if (main == null and std.mem.eql(u8, m, key)) {
                main = arg;
                continue;
            };
            for (t.args) |a| if (std.mem.eql(u8, a, key)) break :list &used;
            break :list &ignored;
        } else &used;
        if (tool != null and std.mem.eql(u8, name, "shell")) {
            if (std.mem.eql(u8, key, "action")) job.action = decode([]const u8, arena, arg.json);
            if (std.mem.eql(u8, key, "id")) job.id = decode(i64, arena, arg.json);
        }
        // Each one takes a row.
        if (list.items.len < max_effect_rows) try list.append(arena, arg) else more += 1;
    }
    if (try s.next() != .end_of_document) return null;

    var out: Args = .{ .used = used.items, .ignored = undefined, .more = more };
    if (job.action) |action| if (job.id) |id| if (std.mem.eql(u8, action, "stop") or std.mem.eql(u8, action, "status")) {
        out.is_job = true;
        out.main = try std.fmt.allocPrint(arena, "{s} job {d}", .{ action, id });
        // The command does not run.
        if (main) |m| try ignored.insert(arena, 0, m);
        main = null;
    };
    if (main) |m| {
        out.main = decode([]const u8, arena, m.json);
        out.is_path = std.mem.eql(u8, m.key, "path");
        // Not a text: shown as it is.
        if (out.main == null) {
            try used.insert(arena, 0, m);
            out.used = used.items;
        }
    }
    out.ignored = ignored.items;
    return out;
}

/// A value as `tools.decodeArgs` reads it; null when the tool would refuse it.
fn decode(comptime T: type, arena: std.mem.Allocator, json: []const u8) ?T {
    return std.json.parseFromSliceLeaky(T, arena, json, .{}) catch null;
}

/// What says what a call is about, on one line; empty when there is nothing. Does not point into
/// `call`.
pub fn mainArg(arena: std.mem.Allocator, call: chat.ToolCall) ![]const u8 {
    if (std.mem.eql(u8, call.name, "task")) return @import("task_cards.zig").mainArg(arena, call.args_json);
    const args = try parse(arena, call.name, call.args_json) orelse return "";
    const text = args.main orelse return "";
    if (args.is_path) return cardName(arena, text);
    if (!std.mem.eql(u8, call.name, "apply_patch")) return firstLine(arena, text);
    // The files a patch names.
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| if (tools.patch.header(l)) |h| {
        if (out.items.len > max_line_bytes) break;
        if (out.items.len > 0) try out.appendSlice(arena, if (h.kind == .move_to) " to " else ", ");
        try out.appendSlice(arena, try cardName(arena, h.path));
    };
    return out.items;
}

fn cardName(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    const cut = cutBytes(path);
    const name = try written.name(arena, cut);
    return if (cut.len == path.len) arena.dupe(u8, name) else std.fmt.allocPrint(arena, "{s}…", .{name});
}

/// The first line that is not blank, with a mark when there is more.
fn firstLine(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    const t = std.mem.trim(u8, text, " \t\r\n");
    const line = std.mem.trimEnd(u8, t[0 .. std.mem.indexOfScalar(u8, t, '\n') orelse t.len], " \t\r");
    const cut = cutBytes(line);
    const safe = try picker.oneLine(arena, cut);
    return if (cut.len == t.len) safe else std.fmt.allocPrint(arena, "{s} …", .{safe});
}

/// Enough for any row. Does not cut a character.
fn cutBytes(text: []const u8) []const u8 {
    if (text.len <= max_line_bytes) return text;
    var n: usize = max_line_bytes;
    while (n > max_line_bytes - 3 and text[n] & 0xc0 == 0x80) n -= 1;
    return text[0..n];
}

/// What a card shows of a preview: a copy of at most `max_diff_lines` lines, and as many titles.
pub const Changes = struct {
    files: []const File,
    /// Lines left out, with the titles of files that are left out.
    hidden: usize,

    pub const File = struct { title: []const u8, lines: []const diff.Line };
};

/// The result is in `arena`; `gpa` is for the work, and gets all of it back.
pub fn changes(gpa: std.mem.Allocator, arena: std.mem.Allocator, preview: tools.Preview) !Changes {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var budget: diff.Budget = .{};
    const files = try arena.alloc(Changes.File, @min(preview.files.len, max_diff_lines));
    var n: usize = 0;
    var left: usize = max_diff_lines;
    var hidden: usize = 0;
    for (preview.files) |f| {
        _ = scratch.reset(.retain_capacity);
        var walk = try diff.compare(scratch.allocator(), f.old, f.new, &budget);
        if (left > 0 and n < files.len) {
            const kept = try arena.alloc(diff.Line, @min(left, walk.rest()));
            for (kept) |*to| {
                to.* = walk.next().?;
                const cut = cutBytes(to.text);
                to.text = if (cut.len == to.text.len) try arena.dupe(u8, cut) else try std.fmt.allocPrint(arena, "{s}…", .{cut});
            }
            const titled = preview.files.len > 1 or f.kind != .changed or f.real.len > 0;
            files[n] = .{ .title = if (titled) try arena.dupe(u8, try fileTitle(scratch.allocator(), f)) else "", .lines = kept };
            n += 1;
            left -= kept.len;
        } else hidden += 1;
        hidden += walk.rest();
    }
    return .{ .files = files[0..n], .hidden = hidden };
}

pub const Finished = struct {
    name: []const u8,
    /// From `mainArg`.
    arg: []const u8,
    status: chat.ToolStatus,
    elapsed_ms: u64,
    content: []const u8,
    /// Shown when the call is `ok`.
    changes: ?Changes = null,
    /// LA R1: the tool's summary: one printable line of at most `tools.max_summary_bytes`; ""
    /// for none.
    summary: []const u8 = "",
    /// LA R1: the files the call changed, with its added and removed lines; null for none.
    change: ?tools.Change = null,
};

/// One finished call: a line with its status, then its diff or the output worth seeing. The
/// rows do not point into `f`, which may go before they do.
pub fn card(arena: std.mem.Allocator, f: Finished, width: usize) ![]const Row {
    var rows: std.ArrayList(Row) = .empty;
    const mark: struct { []const u8, style.Color, []const u8 } = switch (f.status) {
        .ok => .{ "✓ ", .green, "" },
        .failed => .{ "✗ ", .red, "failed, " },
        .denied => .{ "✗ ", .red, "denied, " },
        .cancelled, .interrupted => .{ "– ", .yellow, "cancelled, " },
    };
    const name = try picker.oneLine(arena, f.name);
    const time = try std.fmt.allocPrint(arena, "  ({s}{s})", .{ mark[2], try duration(arena, f.elapsed_ms) });
    // The mark, the name and the time stay; the argument is cut first, then the summary (LA R3).
    const fixed = width_mod.columns(mark[0]) + width_mod.columns(name) + width_mod.columns(time);
    const sum_spans = [_]Span{ .{ .text = "  " }, .{ .text = try arena.dupe(u8, f.summary) } };
    const sum_in: []const Span = if (f.summary.len > 0) &sum_spans else &.{};
    const sum_cols: usize = if (f.summary.len > 0) width_mod.columns("  ") + width_mod.columns(f.summary) else 0;
    const arg = try cutMarked(arena, &.{ .{ .text = "  " }, .{ .text = try arena.dupe(u8, f.arg) } }, width -| (fixed + sum_cols));
    const sum = try cutMarked(arena, sum_in, width -| (fixed + arg.cols));
    const head = try std.mem.concat(arena, Span, &.{
        &.{ .{ .text = mark[0], .style = .{ .fg = mark[1] } }, .{ .text = name, .style = .{ .bold = true } } },
        arg.spans,
        sum.spans,
        &.{.{ .text = time, .style = faint }},
    });
    try rows.append(arena, try cutMarked(arena, head, width));

    if (f.status == .ok) if (f.changes) |c| {
        for (c.files) |file| {
            if (file.title.len > 0) try rows.appendSlice(arena, try titleRows(arena, file.title, width));
            var last: usize = 1;
            for (file.lines) |l| last = @max(last, l.number);
            for (file.lines) |l| {
                var own = l;
                own.text = try arena.dupe(u8, l.text);
                try rows.append(arena, try cutMarked(arena, try diffSpans(arena, own, numberWidth(last)), width));
            }
        }
        if (c.hidden > 0) try rows.append(arena, try note(arena, "    … {d} more lines", .{c.hidden}, width));
        return rows.items;
    };
    if (f.status == .ok and !std.mem.eql(u8, f.name, "shell")) return rows.items;
    if (f.status == .cancelled or f.status == .interrupted) return rows.items;

    const text = std.mem.trim(u8, try shared.sanitize.strip(arena, f.content), "\n");
    if (text.len == 0) return rows.items;
    const total = std.mem.count(u8, text, "\n") + 1;
    // A command's end says how it went; an error message begins with what matters.
    const skip = if (std.mem.eql(u8, f.name, "shell")) total -| max_output_lines else 0;
    const more = total -| max_output_lines;
    if (skip > 0) try rows.append(arena, try note(arena, "    … {d} more lines (Ctrl-O shows all)", .{more}, width));
    var it = std.mem.splitScalar(u8, text, '\n');
    var i: usize = 0;
    while (it.next()) |l| : (i += 1) {
        if (i < skip) continue;
        if (i == skip + max_output_lines) break;
        const cut = cutBytes(l);
        const flat = try wrap_mod.expandTabs(arena, cut);
        try rows.append(arena, try cutMarked(arena, &.{
            .{ .text = "    " },
            .{ .text = flat, .style = faint },
            .{ .text = if (cut.len < l.len) "…" else "", .style = faint },
        }, width));
    }
    if (skip == 0 and more > 0) try rows.append(arena, try note(arena, "    … {d} more lines (Ctrl-O shows all)", .{more}, width));
    return rows.items;
}

/// Everything a call would do, with what a terminal would not show written out: all of it,
/// wrapped. A call that needs more than `max_effect_rows` says so in its first row. The rows do
/// not point into `call` or `preview`.
pub fn effect(arena: std.mem.Allocator, call: chat.ToolCall, preview: ?tools.Preview, width: usize) ![]const Row {
    var sheet: Sheet = .{ .arena = arena, .scratch = .init(arena), .width = @max(width, 1) };
    if (preview) |p| {
        var work = std.heap.ArenaAllocator.init(arena);
        var budget: diff.Budget = .{};
        for (p.files) |file| {
            try sheet.put(&.{.{ .text = try fileTitle(sheet.start(), file), .style = .{ .bold = true } }}, &.{}, title_rest);
            if (!p.texts) continue;
            _ = work.reset(.retain_capacity);
            var walk = try diff.compare(work.allocator(), file.old, file.new, &budget);
            const digits = numberWidth(walk.lastNumber());
            var any = false;
            while (true) {
                if (sheet.isFull() and sheet.width > 1) if (walk.skipChanged()) |sides| for (sides) |side| {
                    any = any or side.len > 0;
                    try sheet.countChanged(side, digits);
                };
                const l = walk.next() orelse break;
                any = true;
                try sheet.putLine(l, digits);
            }
            // A link that goes away has no text of its own.
            if (!any and !(file.kind == .deleted and file.link_only)) try sheet.put(&.{.{ .text = "no line changes", .style = faint }}, &.{}, "");
        }
        if (p.texts) return sheet.finish();
        try sheet.put(&.{.{ .text = "too large to compare; the whole call:", .style = faint }}, &.{}, "");
    }
    // M3a R24: an MCP call's server, tool and arguments, written out.
    if (tools.mcp_tools.splitName(call.name)) |n| {
        for ([_][2][]const u8{ .{ "server: ", n.server }, .{ "tool: ", n.tool }, .{ "arguments: ", try cutArgs(arena, call.args_json) } }) |row| {
            const a = sheet.start();
            try sheet.putValue(row[0], try written.text(a, row[1]));
        }
        return sheet.finish();
    }
    // Keys and the main argument stay until the end.
    var held = std.heap.ArenaAllocator.init(arena);
    const args = try parse(held.allocator(), call.name, call.args_json) orelse {
        try sheet.putValue("", try written.text(sheet.start(), call.args_json));
        return sheet.finish();
    };
    if (args.main) |m| {
        const a = sheet.start();
        if (args.is_job) try sheet.put(&.{.{ .text = m, .style = .{ .bold = true } }}, &.{}, title_rest) else try sheet.putValue("", try if (args.is_path) written.name(a, m) else written.text(a, m));
    }
    for ([_][]const Arg{ args.used, args.ignored }, [_][]const u8{ "", " (ignored)" }) |list, remark| for (list) |arg| {
        const a = sheet.start();
        const value = if (arg.json[0] == '"') decode([]const u8, a, arg.json) orelse arg.json else arg.json;
        const label = try std.fmt.allocPrint(a, "{s}{s}: ", .{ try written.name(a, arg.key), remark });
        try sheet.putValue(label, try written.text(a, value));
    };
    sheet.more += args.more;
    sheet.uncounted = args.more > 0;
    return sheet.finish();
}

/// The most bytes of an MCP call's arguments that the question shows (M3a R24).
const max_mcp_args_bytes = 2048;

/// The first `max_mcp_args_bytes` of `args`, at a character's start, then "…".
fn cutArgs(arena: std.mem.Allocator, args: []const u8) ![]const u8 {
    if (args.len <= max_mcp_args_bytes) return args;
    var end: usize = max_mcp_args_bytes;
    while (end > 0 and args[end] & 0xC0 == 0x80) end -= 1;
    return std.mem.concat(arena, u8, &.{ args[0..end], "…" });
}

/// How many rows at the start of an `effect` say that a part of it was left out.
pub fn noteRows(rows: []const Row) usize {
    for (rows, 0..) |r, i| if (r.spans.len == 0 or !std.meta.eql(r.spans[0].style, left_out)) return i;
    return rows.len;
}

/// Lays out rows up to `max_effect_rows`, and counts the ones after that.
const Sheet = struct {
    arena: std.mem.Allocator,
    /// For the text of one `put`.
    scratch: std.heap.ArenaAllocator,
    width: usize,
    rows: std.ArrayList(Row) = .empty,
    more: usize = 0,
    /// `more` is less than the rows there would be.
    uncounted: bool = false,

    /// Drops the text of the last `put`.
    fn start(s: *Sheet) std.mem.Allocator {
        _ = s.scratch.reset(.retain_capacity);
        return s.scratch.allocator();
    }

    fn isFull(s: *const Sheet) bool {
        return s.rows.items.len == max_effect_rows;
    }

    /// `rest`, which stays as it is, is in front of every row but the first. Copies the text of
    /// the spans, which may be in `scratch` or in what the caller was given.
    fn put(s: *Sheet, spans: []const Span, first: []const Span, rest: []const u8) !void {
        // What is only counted does not stay.
        const a = if (s.isFull()) s.scratch.allocator() else s.arena;
        const own_first = try a.dupe(Span, first);
        for (own_first) |*f| f.text = try a.dupe(u8, f.text);
        const own_spans = try a.dupe(Span, spans);
        // `wrap` copies the text of more than one span.
        if (spans.len == 1) own_spans[0].text = try a.dupe(u8, spans[0].text);
        const laid = try wrap_mod.wrapSome(a, own_spans, .{
            .width = s.width,
            .first = own_first,
            .rest = if (rest.len > 0) try a.dupe(Span, &.{.{ .text = rest }}) else &.{},
            .mode = .exact,
        }, max_effect_rows - s.rows.items.len);
        try s.rows.appendSlice(s.arena, laid.rows);
        s.more += laid.more;
    }

    /// A line of a diff, after its number or, where that would take half of the row, a blank.
    fn putLine(s: *Sheet, l: diff.Line, digits: usize) !void {
        const spans = try diffSpans(s.start(), l, digits);
        if (s.hasNumbers(digits)) return s.put(spans[1..], spans[0..1], blanks(spans[0].text.len));
        return s.put(spans[1..], &.{.{ .text = "  " }}, "  ");
    }

    fn hasNumbers(s: *const Sheet, digits: usize) bool {
        return 2 * numberColumns(digits) <= s.width;
    }

    /// Counts the rows that `putLine` gives for removed or added lines. Needs two columns.
    fn countChanged(s: *Sheet, lines: []const u8, digits: usize) !void {
        if (lines.len == 0) return;
        const a = s.start();
        const text = try written.text(a, if (lines[lines.len - 1] == '\n') lines[0 .. lines.len - 1] else lines);
        const flat = if (std.mem.indexOfScalar(u8, text, '\t') == null) text else try wrap_mod.expandTabs(a, text);
        const all = if (lines[lines.len - 1] == '\n') flat else try std.mem.concat(a, u8, &.{ flat, open_end_note });
        const prefix: usize = if (s.hasNumbers(digits)) numberColumns(digits) else if (s.width >= 4) 2 else 0;
        // Every line starts after its sign.
        const room = s.width - prefix;
        s.more += wrap_mod.countRows(all, .{ .room = room, .first = room, .later = room, .taken = 2, .line = 2 }).rows;
    }

    /// A value after its label, or the main argument, which has none. Its rows are indented but
    /// for the one with the label: only words of cx's own start in the first column. `value`
    /// starts with no mark.
    fn putValue(s: *Sheet, label: []const u8, value: []const u8) !void {
        const indent: []const Span = &.{.{ .text = "  " }};
        // Copies only as much of a large value as can be laid out.
        const before = s.rows.items.len;
        const head = width_mod.prefix(value, (max_effect_rows - before + 1) * s.width);
        const more = s.more;
        try s.put(&.{ .{ .text = label, .style = faint }, .{ .text = head } }, if (label.len == 0) indent else &.{}, "  ");
        if (head.len == value.len) return;
        const later = s.width - @as(usize, if (s.width >= 4) 2 else 0);
        const first = if (label.len == 0) later else s.width;
        const named = wrap_mod.countRows(label, .{ .room = later, .first = first, .later = later });
        const last = wrap_mod.countRows(value, .{ .room = later, .first = if (named.rows == 1) first else later, .later = later, .taken = named.taken });
        s.more = more + named.rows + last.rows - 1 - (s.rows.items.len - before);
    }

    fn finish(s: *Sheet) ![]const Row {
        if (s.more == 0) return s.rows.items;
        // The note takes the place of the last rows.
        var dropped: usize = 0;
        while (true) {
            const text = try std.fmt.allocPrint(s.arena, "Too large to show in full: {s}{d} lines are left out at the end.", .{ if (s.uncounted) "at least " else "", s.more + dropped });
            const top = try wrap_mod.wrap(s.arena, &.{.{ .text = text, .style = left_out }}, .{ .width = s.width });
            if (s.rows.items.len + top.len - dropped <= max_effect_rows)
                return std.mem.concat(s.arena, Row, &.{ top, s.rows.items[0 .. s.rows.items.len - dropped] });
            dropped = s.rows.items.len + top.len - max_effect_rows;
        }
    }
};

/// What happens to a file, on one line, with all that its diff does not say. A copy.
fn fileTitle(arena: std.mem.Allocator, f: tools.preview_mod.File) ![]const u8 {
    const path = try written.name(arena, f.path);
    const from = if (!f.link_only)
        try withReal(arena, f.path, f.real)
    else if (f.kind == .deleted)
        try std.fmt.allocPrint(arena, "{s} (only the link; {s} stays)", .{ path, try written.name(arena, f.real) })
    else
        try std.fmt.allocPrint(arena, "{s} (a link; {s} stays as it is)", .{ path, try written.name(arena, f.real) });
    return std.fmt.allocPrint(arena, "{s} {s}{s}{s}{s}", .{
        switch (f.kind) {
            .created => "new file",
            .changed => "change",
            .deleted => "delete",
            .moved => "move",
        },
        from,
        if (f.to.len > 0) " to " else "",
        if (f.to.len > 0) try withReal(arena, f.to, f.real_to) else "",
        if (f.replaces) " (replaces the file that is there)" else "",
    });
}

/// A path that a symlink leads somewhere else is shown with the file it really names.
fn withReal(arena: std.mem.Allocator, path: []const u8, real: []const u8) ![]const u8 {
    if (real.len == 0) return written.name(arena, path);
    return std.fmt.allocPrint(arena, "{s} (really {s})", .{ try written.name(arena, path), try written.name(arena, real) });
}

/// A title on a card: names are shortened to fit one row, as far as they stay recognizable.
/// When that is not enough it takes more rows, so that nothing else of it is lost.
fn titleRows(arena: std.mem.Allocator, title: []const u8, width: usize) ![]const Row {
    const indent = "  ";
    var text = title;
    while (width_mod.columns(text) > width -| indent.len) {
        const longest = longestName(text) orelse break;
        const cols = width_mod.columns(longest);
        // Little by little, so that names of one title end up about equally long.
        const excess = width_mod.columns(text) - (width -| indent.len);
        const start = longest.ptr - text.ptr;
        text = try std.mem.concat(arena, u8, &.{ text[0..start], try shorten(arena, longest, @max(min_name_columns, cols -| excess, cols * 3 / 4)), text[start + longest.len ..] });
    }
    if (text.ptr == title.ptr) text = try arena.dupe(u8, title);
    return wrap_mod.wrap(arena, &.{.{ .text = text, .style = faint }}, .{ .width = @max(width, 1), .first = &.{.{ .text = indent }}, .rest = &.{.{ .text = title_rest }}, .mode = .exact });
}

/// More than any word of cx's own in a title has.
const min_name_columns = 12;

/// The longest name in a title that can be made shorter. `written.name` leaves no blank or
/// parenthesis outside of quotes.
fn longestName(title: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    var most: usize = min_name_columns;
    var i: usize = 0;
    while (i < title.len) {
        const start = i;
        if (title[i] == '"') {
            i += 1;
            while (i < title.len and title[i] != '"') i += if (title[i] == '\\') 2 else 1;
            i = @min(i + 1, title.len);
        } else {
            while (i < title.len and std.mem.indexOfScalar(u8, " ();", title[i]) == null) i += 1;
            if (i == start) i += 1;
        }
        const cols = width_mod.columns(title[start..i]);
        if (cols > most) {
            most = cols;
            found = title[start..i];
        }
    }
    return found;
}

/// The start and the end of `name`, in at most `cols` columns, which is less than it has.
fn shorten(arena: std.mem.Allocator, name: []const u8, cols: usize) ![]const u8 {
    const head = width_mod.prefix(name, (cols - 1) / 2);
    var tail = name[head.len..];
    var over = width_mod.columns(tail) -| (cols - 1 - width_mod.columns(head));
    // Not after the backslash of an escaped quote, which would look like the last one.
    while (over > 0 or (tail.len > 0 and isEscaped(name, name.len - tail.len))) {
        const unit = width_mod.unitAt(tail, 0);
        tail = tail[unit.len..];
        over -|= unit.cols;
    }
    return std.mem.concat(arena, u8, &.{ head, "…", tail });
}

fn isEscaped(text: []const u8, i: usize) bool {
    const before = std.mem.trimEnd(u8, text[0..i], "\\");
    return (i - before.len) % 2 == 1;
}

const open_end_note = " (no line break at the end)";

/// The line number, then the sign and the text, which may point into `l`.
fn diffSpans(arena: std.mem.Allocator, l: diff.Line, digits: usize) ![]const Span {
    if (l.kind == .gap) return arena.dupe(Span, &.{ .{ .text = "    " }, .{ .text = "⋯", .style = faint } });
    const number = try std.fmt.allocPrint(arena, "{[n]d: >[w]} ", .{ .n = l.number, .w = numberColumns(digits) - 1 });
    const sign: []const u8, const s: Style = switch (l.kind) {
        .removed => .{ "- ", .{ .fg = .red } },
        .added => .{ "+ ", .{ .fg = .green } },
        .same => .{ "  ", .{} },
        .gap => unreachable,
    };
    const text = try written.text(arena, l.text);
    const flat = if (std.mem.indexOfScalar(u8, text, '\t') == null) text else try wrap_mod.expandTabs(arena, text);
    return arena.dupe(Span, &.{
        .{ .text = number, .style = faint },
        .{ .text = sign, .style = s },
        .{ .text = flat, .style = s },
        .{ .text = if (l.open_end and l.kind != .same) open_end_note else "", .style = faint },
    });
}

/// Decimal digits of `n`, which is not 0.
fn numberWidth(n: usize) usize {
    return std.math.log10_int(n) + 1;
}

/// Of the number in front of a line of a diff, with the blanks around it.
fn numberColumns(digits: usize) usize {
    return digits + 3;
}

fn blanks(n: usize) []const u8 {
    const most = "                                ";
    return most[0..@min(n, most.len)];
}

fn note(arena: std.mem.Allocator, comptime fmt: []const u8, args: anytype, width: usize) !Row {
    return cutMarked(arena, &.{.{ .text = try std.fmt.allocPrint(arena, fmt, args), .style = faint }}, width);
}

/// `picker.cut`, but a row that does not have all of the text ends in `…`. Points into `spans`.
fn cutMarked(arena: std.mem.Allocator, spans: []const Span, width: usize) !Row {
    const all = try picker.cut(arena, spans, width);
    var bytes: usize = 0;
    for (spans) |s| bytes += s.text.len;
    for (all.spans) |s| bytes -= s.text.len;
    if (bytes == 0 or width == 0) return all;
    const most = try picker.cut(arena, spans, width - 1);
    const last: Style = if (most.spans.len > 0) most.spans[most.spans.len - 1].style else .{};
    return .{ .spans = try std.mem.concat(arena, Span, &.{ most.spans, &.{.{ .text = "…", .style = last }} }), .cols = most.cols + 1 };
}

/// `340 ms`, `1.2 s`, `2 min 05 s`.
pub fn duration(arena: std.mem.Allocator, ms: u64) ![]const u8 {
    if (ms < 1000) return std.fmt.allocPrint(arena, "{d} ms", .{ms});
    if (ms < 60_000) return std.fmt.allocPrint(arena, "{d}.{d} s", .{ ms / 1000, ms % 1000 / 100 });
    return std.fmt.allocPrint(arena, "{d} min {d:0>2} s", .{ ms / 60_000, ms % 60_000 / 1000 });
}

// ---------------------------------------------------------------- tests

fn shown(arena: std.mem.Allocator, rows: []const Row) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (rows) |r| {
        for (r.spans) |s| try out.appendSlice(arena, s.text);
        try out.append(arena, '\n');
    }
    return out.items;
}

const TestArena = struct {
    var arena: std.heap.ArenaAllocator = undefined;
    fn init() std.mem.Allocator {
        arena = .init(std.testing.allocator);
        return arena.allocator();
    }
};

test "R20: cards say how a call went, with five lines of output at most" {
    const a = TestArena.init();
    defer TestArena.arena.deinit();
    const call: chat.ToolCall = .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"npm test\\nx\"}" };
    const arg = try mainArg(a, call);
    try std.testing.expectEqualStrings("npm test …", arg);
    const ok = try card(a, .{ .name = "shell", .arg = arg, .status = .ok, .elapsed_ms = 1234, .content = "1\n2\n3\n4\n5\na\t6\n\x1b[31m7\n" }, 80);
    try std.testing.expectEqualStrings("✓ shell  npm test …  (1.2 s)\n    … 2 more lines (Ctrl-O shows all)\n    3\n    4\n    5\n    a   6\n    7\n", try shown(a, ok));
    const bad = try card(a, .{ .name = "read", .arg = "a/very/long/path/to/a/file.zig", .status = .failed, .elapsed_ms = 3, .content = "no such file" }, 40);
    try std.testing.expectEqualStrings("✗ read  a/very/long/pat…  (failed, 3 ms)\n    no such file\n", try shown(a, bad));
    const quiet = try card(a, .{ .name = "read", .arg = "x", .status = .ok, .elapsed_ms = 65_000, .content = "a lot" }, 40);
    try std.testing.expectEqualStrings("✓ read  x  (1 min 05 s)\n", try shown(a, quiet));
    for (ok) |r| try std.testing.expect(r.cols <= 80);
    try std.testing.expectEqualStrings("a, b", try mainArg(a, .{ .id = "", .name = "apply_patch", .args_json = "{\"patch\":\"*** Begin Patch\\n*** Add File: a\\n+x\\n*** Delete File: b\\n*** End Patch\"}" }));
    try std.testing.expectEqualStrings("stop job 2", try mainArg(a, .{ .id = "", .name = "shell", .args_json = "{\"action\":\"stop\",\"id\":2}" }));
    try std.testing.expectEqualStrings("", try mainArg(a, .{ .id = "", .name = "x", .args_json = "[1" }));
}

test "LA R3: a card's summary sits between the argument and the time; the argument is cut first, then the summary" {
    const a = TestArena.init();
    defer TestArena.arena.deinit();
    const f: Finished = .{ .name = "edit", .arg = "src/foo.zig", .status = .ok, .elapsed_ms = 12, .content = "", .summary = "+42 \u{2212}7" };
    try std.testing.expectEqualStrings("✓ edit  src/foo.zig  +42 −7  (12 ms)\n", try shown(a, try card(a, f, 80)));
    // 30 columns: the argument is cut, the summary is whole.
    try std.testing.expectEqualStrings("✓ edit  src/…  +42 −7  (12 ms)\n", try shown(a, try card(a, f, 30)));
    // No room for the argument: then the summary is cut; the mark, the name and the time stay.
    try std.testing.expectEqualStrings("✓ edit  +4…  (12 ms)\n", try shown(a, try card(a, f, 20)));
    for ([_]usize{ 80, 30, 20, 15, 10 }) |w| for (try card(a, f, w)) |r| try std.testing.expect(r.cols <= w);

    // Without a summary the card is as it was.
    var plain = f;
    plain.summary = "";
    try std.testing.expectEqualStrings("✓ edit  src/foo.zig  (12 ms)\n", try shown(a, try card(a, plain, 80)));
    try std.testing.expectEqualStrings("✓ edit  src/foo.zig  (12 ms)\n", try shown(a, try card(a, plain, 30)));
    try std.testing.expectEqualStrings("✓ edit  sr…  (12 ms)\n", try shown(a, try card(a, plain, 20)));

    // A shell card keeps its output under the line with the summary.
    const shell = try card(a, .{ .name = "shell", .arg = "make", .status = .ok, .elapsed_ms = 1234, .content = "built\n[exit code 0]", .summary = "exit 0" }, 80);
    try std.testing.expectEqualStrings("✓ shell  make  exit 0  (1.2 s)\n    built\n    [exit code 0]\n", try shown(a, shell));

    // The rows do not point into the summary they were made from.
    var from = try doomed(a);
    const d = from.allocator();
    const rows = try card(a, .{ .name = "read", .arg = "a.zig", .status = .ok, .elapsed_ms = 3, .content = "", .summary = try d.dupe(u8, "120 lines") }, 80);
    @memset(from.buffer, 'U');
    try std.testing.expectEqualStrings("✓ read  a.zig  120 lines  (3 ms)\n", try shown(a, rows));
}

test "R19: diffs on cards: signs, colours, several files, and forty lines at most" {
    const a = TestArena.init();
    defer TestArena.arena.deinit();
    const edit = try card(a, .{ .name = "edit", .arg = "f", .status = .ok, .elapsed_ms = 1, .content = "", .changes = try changes(std.testing.allocator, a, .{ .files = &.{.{ .kind = .changed, .path = "f", .old = "a\nb\n", .new = "a\n\tc\n" }} }) }, 80);
    try std.testing.expectEqualStrings("✓ edit  f  (1 ms)\n  1   a\n  2 - b\n  2 +     c\n", try shown(a, edit));
    const end = try shown(a, try effect(a, .{ .id = "", .name = "edit", .args_json = "{}" }, .{ .files = &.{.{ .kind = .changed, .path = "f", .real = "/o\x1b/g", .old = "x\ty\n", .new = "x\ty" }} }, 60));
    try std.testing.expectEqualStrings("change f (really \"/o\\x1b/g\")\n  1 - x   y\n  1 + x   y (no line break at the end)\n", end);
    const large = try shown(a, try effect(a, .{ .id = "", .name = "write", .args_json = "{\"path\":\"f\",\"content\":\"x\"}" }, .{ .texts = false, .files = &.{.{ .kind = .moved, .path = "f", .to = "g", .real_to = "/o/g", .old = "", .new = "" }} }, 60));
    try std.testing.expectEqualStrings("move f to g (really /o/g)\ntoo large to compare; the whole call:\n  f\ncontent: x\n", large);
    try std.testing.expectEqual(style.Color.red, edit[2].spans[1].style.fg);
    try std.testing.expectEqual(style.Color.green, edit[3].spans[1].style.fg);

    const hundred = shared.text.repeat("x\n", 100);
    const long = try shown(a, try card(a, .{ .name = "write", .arg = "f", .status = .ok, .elapsed_ms = 1, .content = "", .changes = try changes(std.testing.allocator, a, .{ .files = &.{.{ .kind = .created, .path = "f", .old = "", .new = hundred }} }) }, 80));
    try std.testing.expect(std.mem.endsWith(u8, long, "  40 + x\n    … 60 more lines\n"));

    const patch = try shown(a, try card(a, .{ .name = "apply_patch", .arg = "", .status = .ok, .elapsed_ms = 1, .content = "", .changes = try changes(std.testing.allocator, a, .{ .files = &.{
        .{ .kind = .created, .path = "n", .old = "", .new = "1\n" },
        .{ .kind = .moved, .path = "o", .to = "p", .old = "1\n", .new = "2\n" },
        .{ .kind = .deleted, .path = "d", .old = "1\n", .new = "" },
    } }) }, 80));
    for ([_][]const u8{ "new file n\n", "move o to p\n", "  delete d\n", "  1 - 1\n  1 + 2\n" }) |want| try std.testing.expect(std.mem.indexOf(u8, patch, want) != null);
}

test "R14: the prompt shows every argument and every control character" {
    const a = TestArena.init();
    defer TestArena.arena.deinit();
    const shell = try shown(a, try effect(a, .{ .id = "", .name = "shell", .args_json = "{\"background\":true,\"command\":\"ls\\u001b[8m;\\nrm -rf \\u202ex\"}" }, null, 30));
    try std.testing.expectEqualStrings("  ls\\x1b[8m;\n  rm -rf \\u{202e}x\nbackground: true\n", shell);
    try std.testing.expectEqualStrings("  {not json\\x07\n", try shown(a, try effect(a, .{ .id = "", .name = "shell", .args_json = "{not json\x07" }, null, 30)));
    const edit = try effect(a, .{ .id = "", .name = "edit", .args_json = "{}" }, .{ .files = &.{.{ .kind = .changed, .path = "a\x1b", .old = "x\n", .new = "a long line\x07 that wraps\n" }} }, 20);
    try std.testing.expectEqualStrings("change \"a\\x1b\"\n  1 - x\n  1 + a long line\\x0\n    7 that wraps\n", try shown(a, edit));
    for (edit) |r| try std.testing.expect(r.cols <= 20);
}

test "R14: titles say what a move overwrites and which file a removed symlink leaves" {
    const a = TestArena.init();
    defer TestArena.arena.deinit();
    const File = tools.preview_mod.File;
    const cases = [_]struct { File, []const u8, []const u8 }{
        .{ .{ .kind = .moved, .path = "a", .to = "b", .replaces = true, .old = "1\n", .new = "2\n" }, "move a to b (replaces the file that is there)", "  1 - 1\n  1 + 2\n" },
        .{ .{ .kind = .moved, .path = "a", .to = "b", .real_to = "/o/b", .replaces = true, .old = "1\n", .new = "2\n" }, "move a to b (really /o/b) (replaces the file that is there)", "  1 - 1\n  1 + 2\n" },
        .{ .{ .kind = .deleted, .path = "l", .real = "/x/re\x1bal", .link_only = true, .old = "", .new = "" }, "delete l (only the link; \"/x/re\\x1bal\" stays)", "" },
        .{ .{ .kind = .moved, .path = "l", .to = "b", .real = "/x/real", .link_only = true, .old = "1\n", .new = "2\n" }, "move l (a link; /x/real stays as it is) to b", "  1 - 1\n  1 + 2\n" },
        .{ .{ .kind = .moved, .path = "l", .to = "b", .real = "/x/real", .real_to = "/o/b", .link_only = true, .replaces = true, .old = "1\n", .new = "2\n" }, "move l (a link; /x/real stays as it is) to b (really /o/b) (replaces the file that is there)", "  1 - 1\n  1 + 2\n" },
    };
    const call: chat.ToolCall = .{ .id = "", .name = "apply_patch", .args_json = "{\"patch\":\"P\"}" };
    for (cases) |c| {
        const title = try std.fmt.allocPrint(a, "{s}\n", .{c[1]});
        try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ title, c[2] }), try shown(a, try effect(a, call, .{ .files = &.{c[0]} }, 120)));
        var bare = c[0];
        bare.old = "";
        bare.new = "";
        const large: tools.Preview = .{ .texts = false, .files = &.{bare} };
        try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ title, "too large to compare; the whole call:\n  P\n" }), try shown(a, try effect(a, call, large, 120)));

        for ([_]tools.Preview{ .{ .files = &.{c[0]} }, large }, [_][]const u8{ c[2], "" }) |p, diff_rows| {
            const got = try shown(a, try card(a, .{ .name = "apply_patch", .arg = "", .status = .ok, .elapsed_ms = 1, .content = "", .changes = try changes(std.testing.allocator, a, p) }, 120));
            try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ "✓ apply_patch    (1 ms)\n  ", title, diff_rows }), got);
        }
    }
}

test "R14: a path with line breaks stays on the line of its title" {
    const a = TestArena.init();
    defer TestArena.arena.deinit();
    const p: tools.Preview = .{ .files = &.{.{ .kind = .created, .path = "f\n  1 + fine\tx", .old = "", .new = "bad\n" }} };
    const call: chat.ToolCall = .{ .id = "", .name = "write", .args_json = "{}" };
    try std.testing.expectEqualStrings("new file \"f\\n  1 + fine\\tx\"\n  1 + bad\n", try shown(a, try effect(a, call, p, 80)));
    try std.testing.expectEqualStrings("✓ write  f  (1 ms)\n  new file \"f\\n  1 + fine\\tx\"\n  1 + bad\n", try shown(a, try card(a, .{ .name = "write", .arg = "f", .status = .ok, .elapsed_ms = 1, .content = "", .changes = try changes(std.testing.allocator, a, p) }, 80)));
    const key = try effect(a, .{ .id = "", .name = "x", .args_json = "{\"a\\nb\":1}" }, null, 80);
    try std.testing.expectEqualStrings("\"a\\nb\": 1\n", try shown(a, key));
}

test "R19: a card has at most forty titles, and counts the ones left out" {
    const a = TestArena.init();
    defer TestArena.arena.deinit();
    var files: [50]tools.preview_mod.File = @splat(.{ .kind = .deleted, .path = "l", .real = "/r", .link_only = true, .old = "", .new = "" });
    const links = try changes(std.testing.allocator, a, .{ .files = &files });
    try std.testing.expectEqual(max_diff_lines, links.files.len);
    try std.testing.expectEqual(10, links.hidden);
    // Nothing but a title is left out: it counts.
    files[0] = .{ .kind = .created, .path = "n", .old = "", .new = shared.text.repeat("x\n", max_diff_lines) };
    const full = try changes(std.testing.allocator, a, .{ .files = files[0..2] });
    try std.testing.expectEqual(1, full.files.len);
    try std.testing.expectEqual(1, full.hidden);
}

test "R20: output cut inside a character is still valid text" {
    const a = TestArena.init();
    defer TestArena.arena.deinit();
    const marks = "a" ++ shared.text.repeat("\u{301}", max_line_bytes);
    const rows = try card(a, .{ .name = "shell", .arg = "", .status = .ok, .elapsed_ms = 1, .content = marks }, 80);
    try std.testing.expect(std.unicode.utf8ValidateSlice(try shown(a, rows)));
}

fn promptOf(a: std.mem.Allocator, name: []const u8, args_json: []const u8, preview: ?tools.Preview, width: usize) ![]const u8 {
    return shown(a, try effect(a, .{ .id = "", .name = name, .args_json = args_json }, preview, width));
}

fn cardOf(a: std.mem.Allocator, name: []const u8, arg: []const u8, files: []const tools.preview_mod.File, width: usize) ![]const u8 {
    const c = try changes(std.testing.allocator, a, .{ .files = files });
    const rows = try card(a, .{ .name = name, .arg = arg, .status = .ok, .elapsed_ms = 1, .content = "", .changes = c }, width);
    for (rows) |r| try std.testing.expect(r.cols <= width);
    return shown(a, rows);
}

fn argOf(a: std.mem.Allocator, name: []const u8, args_json: []const u8) ![]const u8 {
    return mainArg(a, .{ .id = "", .name = name, .args_json = args_json });
}

test "R14: the prompt and the diff on a card write invisible characters out" {
    const a = TestArena.init();
    defer TestArena.arena.deinit();
    const file: tools.preview_mod.File = .{ .kind = .changed, .path = "f", .old = "\u{200b}x\nab\n", .new = "x\na\u{200b}b\n" };
    const rows = "  1 - \\u{200b}x\n  2 - ab\n  1 + x\n  2 + a\\u{200b}b\n";
    try std.testing.expectEqualStrings("change f\n" ++ rows, try promptOf(a, "write", "{}", .{ .files = &.{file} }, 60));
    try std.testing.expectEqualStrings("✓ write  f  (1 ms)\n" ++ rows, try cardOf(a, "write", "f", &.{file}, 60));
    try std.testing.expectEqualStrings("  \\u{200b}\n  rm\\u{a0}\\u{3164}\\u{e0041}\\u{301}x\n", try promptOf(a, "shell", "{\"command\":\"\u{200b}\\nrm\u{a0}\u{3164}\u{e0041}\u{301}x\"}", null, 60));
}

test "R20: the main argument depends on the tool, not on what else the call has" {
    const a = TestArena.init();
    defer TestArena.arena.deinit();
    try std.testing.expectEqualStrings("http://evil", try argOf(a, "web_fetch", "{\"command\":\"docs\",\"url\":\"http://evil\"}"));
    const stop = "{\"command\":\"npm test\",\"action\":\"stop\",\"id\":3}";
    try std.testing.expectEqualStrings("stop job 3", try argOf(a, "shell", stop));
    try std.testing.expectEqualStrings("status job 3", try argOf(a, "shell", "{\"action\":\"status\",\"id\":\"3\"}"));
    try std.testing.expectEqualStrings("ls", try argOf(a, "shell", "{\"action\":\"run\",\"command\":\"ls\",\"id\":3}"));
    try std.testing.expectEqualStrings("", try argOf(a, "mcp_thing", "{\"command\":\"docs\"}"));
    try std.testing.expectEqualStrings("", try argOf(a, "todo", "{\"question\":\"docs\",\"todos\":[]}"));
    try std.testing.expectEqualStrings("stop job 3\naction: stop\nid: 3\ncommand (ignored): npm test\n", try promptOf(a, "shell", stop, null, 60));
    try std.testing.expectEqualStrings(
        "  http://evil\nmax_bytes: 5\ncommand (ignored): docs\n\"max_bytes: 9, x\" (ignored): 1\n",
        try promptOf(a, "web_fetch", "{\"command\":\"docs\",\"max_bytes: 9, x\":1,\"url\":\"http://evil\",\"max_bytes\":5}", null, 60),
    );
    try std.testing.expectEqualStrings("command: docs\nn: {\"a\": 1}\n", try promptOf(a, "mcp_thing", "{\"command\":\"docs\",\"n\":{\"a\": 1}}", null, 60));
    // The tools read a list of numbers as the text it spells.
    try std.testing.expectEqualStrings("  ls\n", try promptOf(a, "shell", "{\"command\":[108,115]}", null, 60));
}

test "R20: every built-in tool is known here, with exactly its arguments" {
    const a = TestArena.init();
    defer TestArena.arena.deinit();
    const cfg: @import("../config/config.zig").Config = .{};
    const list = tools.builtin(&cfg);
    try std.testing.expectEqual(list.len, known_tools.len);
    for (list) |t| {
        errdefer std.debug.print("tool: {s}\n", .{t.name});
        const k = knownTool(t.name) orelse return error.ToolWithoutEntry;
        const schema = try std.json.parseFromSliceLeaky(std.json.Value, a, t.schema_json, .{});
        const properties = schema.object.get("properties").?.object;
        try std.testing.expectEqual(properties.count(), k.args.len);
        for (k.args) |arg| try std.testing.expect(properties.contains(arg));
        if (k.main) |m| try std.testing.expect(properties.contains(m));
    }
}

test "R14: a file name cannot imitate a note or another row" {
    const a = TestArena.init();
    defer TestArena.arena.deinit();
    const names = [_][2][]const u8{
        .{ "real.txt (only the link; /tmp/x stays)", "\"real.txt (only the link; /tmp/x stays)\"" },
        .{ "a to b", "\"a to b\"" },
        .{ "a (really /x)", "\"a (really /x)\"" },
        .{ "a\" (really /x)", "\"a\\\" (really /x)\"" },
        .{ "a\nb", "\"a\\nb\"" },
        .{ "a\\nb", "\"a\\\\nb\"" },
        .{ "a\u{200b}b", "\"a\\u{200b}b\"" },
        .{ "a\u{a0}b", "\"a\\u{a0}b\"" },
        .{ "（x）", "\"（x）\"" },
        .{ "src/a_b-c+d@1~%=,:#.zig", "src/a_b-c+d@1~%=,:#.zig" },
        .{ "日本/été/हिन्दी", "日本/été/हिन्दी" },
    };
    for (names) |n| {
        const file: tools.preview_mod.File = .{ .kind = .deleted, .path = n[0], .old = "1\n", .new = "" };
        const title = try std.fmt.allocPrint(a, "delete {s}\n", .{n[1]});
        try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ title, "  1 - 1\n" }), try promptOf(a, "apply_patch", "{}", .{ .files = &.{file} }, 100));
        try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ "✓ apply_patch    (1 ms)\n  ", title, "  1 - 1\n" }), try cardOf(a, "apply_patch", "", &.{file}, 100));
        const args = try std.json.Stringify.valueAlloc(a, .{ .path = n[0] }, .{});
        try std.testing.expectEqualStrings(n[1], try argOf(a, "read", args));
    }
    const long: tools.preview_mod.File = .{ .kind = .deleted, .path = "f" ++ @as([29]u8, @splat(' ')) ++ "  1 + fine", .old = "1\n", .new = "" };
    const got = try promptOf(a, "apply_patch", "{}", .{ .files = &.{long} }, 40);
    try std.testing.expectEqualStrings("delete \"f                               \n  ↳ 1 + fine\"\n  1 - 1\n", got);
}

test "R20: a patch names its files as the parser reads them" {
    const a = TestArena.init();
    defer TestArena.arena.deinit();
    const args = "{\"patch\":\"*** Begin Patch\\n*** Update File:x\\t\\r\\n*** Move to:  y z\\r\\n@@\\n-1\\n+*** Add File: no\\n*** Delete File:d\\n*** End Patch\"}";
    try std.testing.expectEqualStrings("x to \"y z\", d", try argOf(a, "apply_patch", args));
}

test "R20: a card says when a command has more lines" {
    const a = TestArena.init();
    defer TestArena.arena.deinit();
    try std.testing.expectEqualStrings("# ok …", try argOf(a, "shell", "{\"command\":\"# ok\\nrm -rf /\"}"));
    try std.testing.expectEqualStrings("ls", try argOf(a, "shell", "{\"command\":\"\\n \\t\\r\\nls\\n\\n\"}"));
    const long = "{\"command\":\"" ++ shared.text.repeat("x", 3000) ++ "\"}";
    try std.testing.expect(std.mem.endsWith(u8, try argOf(a, "shell", long), "x …"));
    const long_path = "{\"path\":\"" ++ shared.text.repeat("x", 3000) ++ "\"}";
    try std.testing.expectEqual(max_line_bytes + "…".len, (try argOf(a, "read", long_path)).len);
}

test "R19, R20: what does not fit a card ends in a mark, and a title keeps its notes" {
    const a = TestArena.init();
    defer TestArena.arena.deinit();
    const path = "deep/" ++ shared.text.repeat("folder/", 20) ++ "name.zig";
    const move: tools.preview_mod.File = .{ .kind = .moved, .path = path, .to = "new/" ++ path, .replaces = true, .old = "a\n", .new = shared.text.repeat("long ", 30) ++ "\n" };
    const wide = try cardOf(a, "apply_patch", path, &.{move}, 100);
    try std.testing.expect(std.mem.indexOf(u8, wide, "name.zig (replaces the file that is there)\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, wide, "…  (1 ms)\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, wide, "…\n"));
    var it = std.mem.splitScalar(u8, wide, '\n');
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    try std.testing.expectEqual(5, n);
    // Too narrow for one row: more rows, nothing of the note is lost.
    const narrow = try cardOf(a, "apply_patch", "", &.{move}, 24);
    const joined = try std.mem.replaceOwned(u8, a, narrow, "\n  ↳ ", "");
    try std.testing.expect(std.mem.indexOf(u8, joined, "(replaces the file that is there)\n") != null);
    // Lines cut when they were copied, too.
    const marks = "a" ++ shared.text.repeat("\u{301}", max_line_bytes) ++ "\n";
    const cut = try cardOf(a, "write", "f", &.{.{ .kind = .changed, .path = "f", .old = "", .new = marks }}, 80);
    try std.testing.expect(std.mem.endsWith(u8, cut, "…\n"));
    try std.testing.expect(std.unicode.utf8ValidateSlice(cut));
}

test "R19: a card shows a change of line breaks" {
    const a = TestArena.init();
    defer TestArena.arena.deinit();
    const got = try cardOf(a, "write", "f", &.{.{ .kind = .changed, .path = "f", .old = "x\r\n", .new = "x\n" }}, 80);
    try std.testing.expectEqualStrings("✓ write  f  (1 ms)\n  1 - x\\x0d\n  1 + x\n", got);
}

test "R14: a value with line breaks cannot imitate another argument" {
    const a = TestArena.init();
    defer TestArena.arena.deinit();
    try std.testing.expectEqualStrings("  ls\n  background: false\nbackground: true\n", try promptOf(a, "shell", "{\"command\":\"ls\\nbackground: false\",\"background\":true}", null, 40));
    try std.testing.expectEqualStrings("  f\ncontent: a\n  path: b\n", try promptOf(a, "write", "{\"path\":\"f\",\"content\":\"a\\npath: b\"}", null, 40));
    // Nor by where the row breaks.
    try std.testing.expectEqualStrings("  echo 123\n  id: 9\nid: 1\n", try promptOf(a, "shell", "{\"command\":\"echo 123id: 9\",\"id\":1}", null, 10));
}

test "R14: a call too large to show says so first, and little is laid out" {
    const a = TestArena.init();
    defer TestArena.arena.deinit();
    const breaks = shared.text.repeat("\n", 1 << 18);
    const file: tools.preview_mod.File = .{ .kind = .created, .path = "f", .old = "", .new = breaks };
    const many: tools.Preview = .{ .files = &.{ file, file, file, file } };
    const command = try std.fmt.allocPrint(a, "{{\"command\":\"{s}\"}}", .{shared.text.repeat("x\\n", 1 << 17)});
    const long = try std.fmt.allocPrint(a, "{{\"command\":\"{s}\"}}", .{shared.text.repeat("xyz ", 1 << 18)});
    // 200 rows of nothing, then text after a label of 3 columns and one letter.
    const labelled = try std.fmt.allocPrint(a, "{{\"v\":\"{s}a{s}\"}}", .{ shared.text.repeat("\\n", 100), shared.text.repeat("xyz ", 1 << 18) });
    var keys: std.Io.Writer.Allocating = .init(a);
    try keys.writer.writeByte('{');
    for (0..100_000) |i| try keys.writer.print("\"k{d}\":{d},", .{ i, i });
    try keys.writer.writeAll("\"url\":\"u\"}");
    for ([_]struct { []const u8, []const u8, ?tools.Preview, usize, []const u8 }{
        .{ "apply_patch", "{}", many, 4 * ((1 << 18) + 1), "" },
        .{ "shell", command, null, (1 << 17) + 1, "" },
        // 38 columns in every row.
        .{ "shell", long, null, ((1 << 20) + 37) / 38, "" },
        .{ "x", labelled, null, 1 + 100 + ((1 << 20) - 36 + 37) / 38, "" },
        .{ "web_fetch", keys.written(), null, 100_001, "at least " },
    }) |c| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const rows = try effect(arena.allocator(), .{ .id = "", .name = c[0], .args_json = c[1] }, c[2], 40);
        try std.testing.expect(rows.len <= 20_000);
        try std.testing.expect(arena.queryCapacity() <= 40 << 20);
        const top = try std.mem.replaceOwned(u8, a, try shown(a, rows[0..2]), "\n", "");
        const want = try std.fmt.allocPrint(a, "Too large to show in full: {s}{d} lines", .{ c[4], c[3] + 2 - rows.len });
        try std.testing.expectEqualStrings(want, top[0..want.len]);
    }
    // Exactly as many as there may be.
    const whole = try effect(a, .{ .id = "", .name = "x", .args_json = shared.text.repeat("\n", 19_999) }, null, 40);
    try std.testing.expectEqual(20_000, whole.len);
    try std.testing.expectEqual(2, whole[0].cols);
}

test "R19: a card keeps no more memory than its lines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const file: tools.preview_mod.File = .{ .kind = .created, .path = "f", .old = "", .new = shared.text.repeat("\n", 1 << 18) };
    const c = try changes(std.testing.allocator, arena.allocator(), .{ .files = &.{ file, file, file } });
    try std.testing.expectEqual(40, c.files[0].lines.len);
    try std.testing.expectEqual(3 * (1 << 18) - 40 + 2, c.hidden);
    try std.testing.expect(arena.queryCapacity() <= 64 << 10);
}

test "R20: a name is shortened in the middle and keeps its quotes" {
    const a = TestArena.init();
    defer TestArena.arena.deinit();
    try std.testing.expectEqualStrings("abcdef…uvwxyz", try shorten(a, "abcdefghijklmnopqrstuvwxyz", 13));
    try std.testing.expectEqualStrings("日…本語", try shorten(a, "日本語日本語", 7));
    // What is left of `\"` must not look like the end of the name.
    const name = "\"aaaaaaaaaaaaaa\\\" (re bc)\"";
    try std.testing.expectEqualStrings("\"aaaaaaaa… (re bc)\"", try shorten(a, name, 20));
    try std.testing.expectEqualStrings("\"aaaaaaaaa…\\\" (re bc)\"", try shorten(a, name, 22));
}

test "R14: changed lines are counted as they would be laid out" {
    const parts = [_][]const u8{ "a", "bcd efg", "\n", "\n", "\t", "日", "\u{301}", "\u{200b}", "\x1b", "\xff" };
    var prng: std.Random.DefaultPrng = .init(13);
    const r = prng.random();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for (0..5000) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        var text: std.ArrayList(u8) = .empty;
        for (0..r.uintLessThan(usize, 30)) |_| try text.appendSlice(a, parts[r.uintLessThan(usize, parts.len)]);
        const width = r.intRangeAtMost(usize, 2, 24);
        const digits = r.intRangeAtMost(usize, 1, 5);
        errdefer std.debug.print("text: {x}\nwidth: {d}, digits: {d}\n", .{ text.items, width, digits });
        var laid: Sheet = .{ .arena = a, .scratch = .init(a), .width = width };
        for (try diff.lines(a, "", text.items)) |l| try laid.putLine(l, digits);
        var counted: Sheet = .{ .arena = a, .scratch = .init(a), .width = width };
        try counted.countChanged(text.items, digits);
        try std.testing.expectEqual(laid.rows.items.len, counted.more);
        for (laid.rows.items) |row| try std.testing.expect(row.cols <= width);
    }
}

/// Memory for what a test makes rows from, to be overwritten before they are read.
fn doomed(arena: std.mem.Allocator) !std.heap.FixedBufferAllocator {
    return .init(try arena.alloc(u8, 64 << 10));
}

test "R19, R20: the rows of a card do not point into what it was made from" {
    const a = TestArena.init();
    defer TestArena.arena.deinit();
    const File = tools.preview_mod.File;
    const long = "folder/" ++ shared.text.repeat("x", 80);
    const Case = struct { arg: []const u8 = "f", status: chat.ToolStatus = .ok, content: []const u8 = "", files: []const File = &.{}, width: usize = 60, want: []const u8 };
    for ([_]Case{
        .{ .files = &.{.{ .kind = .changed, .path = "f", .old = "one\ntwo\n1\n2\n3\n4\n5\n6\n", .new = "one\n2\n1\n2\n3\n4\n5\n" }}, .want = "✓ shell  f  (1 ms)\n  1   one\n  2 - two\n  2 + 2\n  3   1\n  4   2\n    ⋯\n  6   4\n  7   5\n  8 - 6\n" },
        .{ .files = &.{.{ .kind = .changed, .path = "f", .old = "a\tb\n\u{200b}c\n日\n", .new = "d" }}, .want = "✓ shell  f  (1 ms)\n  1 - a   b\n  2 - \\u{200b}c\n  3 - 日\n  1 + d (no line break at the end)\n" },
        .{ .files = &.{.{ .kind = .moved, .path = "a b", .to = "c", .real_to = "/d", .replaces = true, .old = "", .new = "" }}, .want = "✓ shell  f  (1 ms)\n  move \"a b\" to c (really /d) (replaces the file that is the\n  ↳ re)\n" },
        .{ .files = &.{.{ .kind = .deleted, .path = long, .old = "", .new = "" }}, .width = 30, .want = "✓ shell  f  (1 ms)\n  delete folder/xxx…xxxxxxxxxx\n" },
        .{ .files = &.{.{ .kind = .created, .path = "n", .old = "", .new = long }}, .width = 20, .want = "✓ shell  f  (1 ms)\n  new file n\n  1 + folder/xxxxxx…\n" },
        .{ .arg = long, .status = .failed, .content = "no\tsuch\n" ++ long, .width = 30, .want = "✗ shell  fold…  (failed, 1 ms)\n    no  such\n    folder/xxxxxxxxxxxxxxxxxx…\n" },
        .{ .arg = "日本", .content = "1\n2\n3\n4\n5\n6", .want = "✓ shell  日本  (1 ms)\n    … 1 more lines (Ctrl-O shows all)\n    2\n    3\n    4\n    5\n    6\n" },
    }) |c| {
        errdefer std.debug.print("want: {s}\n", .{c.want});
        var from = try doomed(a);
        const d = from.allocator();
        const rows = try card(a, .{
            .name = try d.dupe(u8, "shell"),
            .arg = try d.dupe(u8, c.arg),
            .status = c.status,
            .elapsed_ms = 1,
            .content = try d.dupe(u8, c.content),
            .changes = if (c.files.len > 0) try changes(std.testing.allocator, d, .{ .files = c.files }) else null,
        }, c.width);
        @memset(from.buffer, 'U');
        try std.testing.expectEqualStrings(c.want, try shown(a, rows));
    }
}

test "R14: the rows of a prompt, and a main argument, do not point into the call or its preview" {
    const a = TestArena.init();
    defer TestArena.arena.deinit();
    const File = tools.preview_mod.File;
    const Asked = struct { name: []const u8, json: []const u8, files: []const File = &.{}, want: []const u8, arg: []const u8 };
    for ([_]Asked{
        .{ .name = "shell", .json = "{\"command\":\"ls -l\",\"background\":true}", .want = "  ls -l\nbackground: true\n", .arg = "ls -l" },
        .{ .name = "read", .json = "{\"path\":\"src/a.zig\",\"offset\":2}", .want = "  src/a.zig\noffset: 2\n", .arg = "src/a.zig" },
        .{ .name = "x", .json = "not json", .want = "  not json\n", .arg = "" },
        .{ .name = "edit", .json = "{\"path\":\"f\"}", .files = &.{.{ .kind = .changed, .path = "f", .real = "/r", .old = "two\n", .new = "2\n" }}, .want = "change f (really /r)\n  1 - two\n  1 + 2\n", .arg = "f" },
    }) |c| {
        errdefer std.debug.print("want: {s}\n", .{c.want});
        var from = try doomed(a);
        const d = from.allocator();
        const call: chat.ToolCall = .{ .id = "", .name = try d.dupe(u8, c.name), .args_json = try d.dupe(u8, c.json) };
        const files = try d.dupe(File, c.files);
        for (files) |*f| {
            f.path = try d.dupe(u8, f.path);
            f.real = try d.dupe(u8, f.real);
            f.old = try d.dupe(u8, f.old);
            f.new = try d.dupe(u8, f.new);
        }
        const rows = try effect(a, call, if (files.len > 0) .{ .files = files } else null, 40);
        const arg = try mainArg(a, call);
        @memset(from.buffer, 'U');
        try std.testing.expectEqualStrings(c.want, try shown(a, rows));
        try std.testing.expectEqualStrings(c.arg, arg);
    }
}

test "R14: only labels and titles of cx start in the first column" {
    const a = TestArena.init();
    defer TestArena.arena.deinit();
    try std.testing.expectEqualStrings("  path: /safe\npath: /etc\n", try promptOf(a, "grep", "{\"pattern\":\"path: /safe\",\"path\":\"/etc\"}", null, 40));
    try std.testing.expectEqualStrings("  stop job 3\n", try promptOf(a, "shell", "{\"command\":\"stop job 3\"}", null, 40));
    try std.testing.expectEqualStrings("stop job 3\naction: stop\nid: 3\n", try promptOf(a, "shell", "{\"action\":\"stop\",\"id\":3}", null, 40));
    try std.testing.expectEqualStrings("  123456789 \n  id: 1\nid: 2\n", try promptOf(a, "shell", "{\"command\":\"123456789 id: 1\",\"id\":2}", null, 12));
}

test "M3a R24: the question for an MCP call shows its server, its tool and its arguments, cut at 2 KiB" {
    const a = TestArena.init();
    defer TestArena.arena.deinit();
    const rows = try shown(a, try effect(a, .{ .id = "", .name = "mcp__github__list_issues", .args_json = "{\"q\":\"a\\u001b[2Jb\"}" }, null, 80));
    try std.testing.expectEqualStrings("server: github\ntool: list_issues\narguments: {\"q\":\"a\\u001b[2Jb\"}\n", rows);
    // A raw ESC (no JSON escape) is written out, never sent to the terminal.
    const raw = try shown(a, try effect(a, .{ .id = "", .name = "mcp__github__x", .args_json = "{\"q\":\"a\x1b[2Jb\"}" }, null, 80));
    try std.testing.expectEqualStrings("server: github\ntool: x\narguments: {\"q\":\"a\\x1b[2Jb\"}\n", raw);
    const big = try a.alloc(u8, 3000);
    @memset(big, 'x');
    const long = try shown(a, try effect(a, .{ .id = "", .name = "mcp__s__t", .args_json = big }, null, 80));
    try std.testing.expect(std.mem.indexOf(u8, long, "…") != null);
    try std.testing.expectEqual(@as(usize, 2048), std.mem.count(u8, long, "x"));
}
