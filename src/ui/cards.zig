//! What the transcript says about a tool call, and what a permission prompt shows of one.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const tools = @import("../tools/tools.zig");
const diff = @import("diff.zig");
const picker = @import("picker.zig");
const style = @import("style.zig");
const wrap_mod = @import("wrap.zig");
const chat = shared.chat;
const Row = wrap_mod.Row;
const Span = style.Span;
const Style = style.Style;

pub const max_diff_lines = 40;
pub const max_output_lines = 5;
const max_line_bytes = 2000;

const faint: Style = .{ .fg = .gray };

/// The argument that says what a call is about, on one line; empty when there is none.
pub fn mainArg(arena: std.mem.Allocator, call: chat.ToolCall) ![]const u8 {
    const args = parse(arena, call.args_json) orelse return "";
    const key = mainKey(args.object) orelse {
        // `shell` with a background job.
        const action = args.object.get("action") orelse return "";
        const id = args.object.get("id") orelse return "";
        if (action != .string or id != .integer) return "";
        return picker.oneLine(arena, try std.fmt.allocPrint(arena, "{s} job {d}", .{ action.string, id.integer }));
    };
    const text = args.object.get(key).?.string;
    if (!std.mem.eql(u8, key, "patch")) return picker.oneLine(arena, cutBytes(firstLine(text)));
    // The files a patch names.
    var out: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| for ([_][]const u8{ "*** Add File: ", "*** Update File: ", "*** Delete File: " }) |p| if (std.mem.startsWith(u8, l, p)) {
        if (out.items.len > 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, std.mem.trim(u8, l[p.len..], " \r"));
    };
    return picker.oneLine(arena, cutBytes(out.items));
}

/// Parsed the way `Registry.execute` does it, so both see the same arguments.
fn parse(arena: std.mem.Allocator, json: []const u8) ?std.json.Value {
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch return null;
    return if (v == .object) v else null;
}

fn mainKey(args: std.json.ObjectMap) ?[]const u8 {
    for ([_][]const u8{ "command", "patch", "pattern", "path", "url", "question", "handle" }) |k| {
        if (args.get(k)) |v| if (v == .string) return k;
    }
    return null;
}

fn firstLine(text: []const u8) []const u8 {
    const t = std.mem.trimStart(u8, text, "\n");
    return t[0 .. std.mem.indexOfScalar(u8, t, '\n') orelse t.len];
}

/// Enough for any row; a cut character becomes U+FFFD when the text is sanitized.
fn cutBytes(text: []const u8) []const u8 {
    return text[0..@min(text.len, max_line_bytes)];
}

/// What a card shows of a preview: a copy of at most `max_diff_lines` lines, and as many titles.
pub const Changes = struct {
    files: []const File,
    /// Lines left out, with the titles of files that are left out.
    hidden: usize,

    pub const File = struct { title: []const u8, lines: []const diff.Line };
};

pub fn changes(arena: std.mem.Allocator, preview: tools.Preview) !Changes {
    var scratch = std.heap.ArenaAllocator.init(arena);
    defer scratch.deinit();
    var files: std.ArrayList(Changes.File) = .empty;
    var left: usize = max_diff_lines;
    var hidden: usize = 0;
    for (preview.files) |f| {
        const all = try diff.lines(scratch.allocator(), f.old, f.new);
        const kept = try arena.alloc(diff.Line, @min(left, all.len));
        for (kept, all[0..kept.len]) |*to, l| to.* = .{ .kind = l.kind, .number = l.number, .text = try arena.dupe(u8, cutBytes(l.text)), .open_end = l.open_end };
        if (left > 0 and files.items.len < max_diff_lines) try files.append(arena, .{
            .title = if (preview.files.len > 1 or f.kind != .changed or f.real.len > 0) try fileTitle(arena, f, .strip) else "",
            .lines = kept,
        }) else hidden += 1;
        left -= kept.len;
        hidden += all.len - kept.len;
        _ = scratch.reset(.retain_capacity);
    }
    return .{ .files = files.items, .hidden = hidden };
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
};

/// One finished call: a line with its status, then its diff or the output worth seeing. The
/// rows do not point into `f`.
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
    // The status and time stay, the argument is cut.
    const fixed = (try picker.cut(arena, &.{ .{ .text = mark[0] }, .{ .text = name }, .{ .text = time } }, 1000)).cols;
    const arg = try picker.cut(arena, &.{ .{ .text = "  " }, .{ .text = try arena.dupe(u8, f.arg) } }, width -| fixed);
    const head = try std.mem.concat(arena, Span, &.{
        &.{ .{ .text = mark[0], .style = .{ .fg = mark[1] } }, .{ .text = name, .style = .{ .bold = true } } },
        arg.spans,
        &.{.{ .text = time, .style = faint }},
    });
    try rows.append(arena, try picker.cut(arena, head, width));

    if (f.status == .ok) if (f.changes) |c| {
        for (c.files) |file| {
            if (file.title.len > 0) try rows.append(arena, try picker.cut(arena, &.{ .{ .text = "  " }, .{ .text = try arena.dupe(u8, file.title), .style = faint } }, width));
            const digits = numberWidth(file.lines);
            for (file.lines) |l| try rows.append(arena, try picker.cut(arena, try diffSpans(arena, l, digits, .strip), width));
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
        const flat = try wrap_mod.expandTabs(arena, try shared.sanitize.strip(arena, cutBytes(l)));
        try rows.append(arena, try picker.cut(arena, &.{ .{ .text = "    " }, .{ .text = flat, .style = faint } }, width));
    }
    if (skip == 0 and more > 0) try rows.append(arena, try note(arena, "    … {d} more lines (Ctrl-O shows all)", .{more}, width));
    return rows.items;
}

/// Everything a call would do, with control characters written out: all of it, wrapped.
pub fn effect(arena: std.mem.Allocator, call: chat.ToolCall, preview: ?tools.Preview, width: usize) ![]const Row {
    var rows: std.ArrayList(Row) = .empty;
    if (preview) |p| {
        for (p.files) |file| {
            try put(arena, &rows, &.{.{ .text = try fileTitle(arena, file, .visible), .style = .{ .bold = true } }}, &.{}, width);
            if (!p.texts) continue;
            const ls = try diff.lines(arena, file.old, file.new);
            const digits = numberWidth(ls);
            for (ls) |l| {
                const spans = try diffSpans(arena, l, digits, .visible);
                try put(arena, &rows, spans[1..], spans[0..1], width);
            }
            // A link that goes away has no text of its own.
            if (ls.len == 0 and !(file.kind == .deleted and file.link_only)) try put(arena, &rows, &.{.{ .text = "no line changes", .style = faint }}, &.{}, width);
        }
        if (p.texts) return rows.items;
        try put(arena, &rows, &.{.{ .text = "too large to compare; the whole call:", .style = faint }}, &.{}, width);
    }
    const args = parse(arena, call.args_json) orelse {
        try put(arena, &rows, &.{.{ .text = try shared.sanitize.visible(arena, call.args_json) }}, &.{}, width);
        return rows.items;
    };
    const main = mainKey(args.object);
    if (main) |k| try put(arena, &rows, &.{.{ .text = try shared.sanitize.visible(arena, args.object.get(k).?.string) }}, &.{}, width);
    var it = args.object.iterator();
    while (it.next()) |e| {
        if (main) |k| if (std.mem.eql(u8, k, e.key_ptr.*)) continue;
        const value = switch (e.value_ptr.*) {
            .string => |s| s,
            else => |v| try std.json.Stringify.valueAlloc(arena, v, .{}),
        };
        try put(arena, &rows, &.{
            .{ .text = try std.fmt.allocPrint(arena, "{s}: ", .{try Safe.visible.line(arena, e.key_ptr.*)}), .style = faint },
            .{ .text = try shared.sanitize.visible(arena, value) },
        }, &.{}, width);
    }
    return rows.items;
}

fn put(arena: std.mem.Allocator, rows: *std.ArrayList(Row), spans: []const Span, first: []const Span, width: usize) !void {
    const blank = try arena.alloc(Span, first.len);
    for (first, blank) |f, *b| {
        const t = try arena.alloc(u8, f.text.len);
        @memset(t, ' ');
        b.* = .{ .text = t };
    }
    try rows.appendSlice(arena, try wrap_mod.wrap(arena, spans, .{ .width = width, .first = first, .rest = blank, .mode = .exact }));
}

const Safe = enum {
    strip,
    visible,

    fn of(s: Safe, arena: std.mem.Allocator, text: []const u8) ![]const u8 {
        return if (s == .strip) shared.sanitize.strip(arena, text) else shared.sanitize.visible(arena, text);
    }

    /// Without line breaks and tabs, so that a name cannot pass for other rows.
    fn line(s: Safe, arena: std.mem.Allocator, text: []const u8) ![]const u8 {
        if (s == .strip) return picker.oneLine(arena, text);
        const no_breaks = try std.mem.replaceOwned(u8, arena, try s.of(arena, text), "\n", "\\n");
        return std.mem.replaceOwned(u8, arena, no_breaks, "\t", "\\t");
    }
};

/// What happens to a file, on one line, with all that its diff does not say.
fn fileTitle(arena: std.mem.Allocator, f: tools.preview_mod.File, safe: Safe) ![]const u8 {
    const verb = switch (f.kind) {
        .created => "new file",
        .changed => "change",
        .deleted => "delete",
        .moved => "move",
    };
    const from = if (!f.link_only)
        try withReal(arena, f.path, f.real, safe)
    else if (f.kind == .deleted)
        try std.fmt.allocPrint(arena, "{s} (only the link; {s} stays)", .{ try safe.line(arena, f.path), try safe.line(arena, f.real) })
    else
        try std.fmt.allocPrint(arena, "{s} (a link; {s} stays as it is)", .{ try safe.line(arena, f.path), try safe.line(arena, f.real) });
    return std.fmt.allocPrint(arena, "{s} {s}{s}{s}{s}", .{
        verb,
        from,
        if (f.to.len > 0) " to " else "",
        try withReal(arena, f.to, f.real_to, safe),
        if (f.replaces) " (replaces the file that is there)" else "",
    });
}

/// A path that a symlink leads somewhere else is shown with the file it really names.
fn withReal(arena: std.mem.Allocator, path: []const u8, real: []const u8, safe: Safe) ![]const u8 {
    if (real.len == 0) return safe.line(arena, path);
    return std.fmt.allocPrint(arena, "{s} (really {s})", .{ try safe.line(arena, path), try safe.line(arena, real) });
}

/// The line number, then the sign and the text.
fn diffSpans(arena: std.mem.Allocator, l: diff.Line, digits: usize, safe: Safe) ![]const Span {
    if (l.kind == .gap) return arena.dupe(Span, &.{ .{ .text = "    " }, .{ .text = "⋯", .style = faint } });
    const number = try std.fmt.allocPrint(arena, "{[n]d: >[w]} ", .{ .n = l.number, .w = digits + 2 });
    const sign: []const u8, const s: Style = switch (l.kind) {
        .removed => .{ "- ", .{ .fg = .red } },
        .added => .{ "+ ", .{ .fg = .green } },
        .same => .{ "  ", .{} },
        .gap => unreachable,
    };
    const flat = try wrap_mod.expandTabs(arena, try safe.of(arena, l.text));
    return arena.dupe(Span, &.{
        .{ .text = number, .style = faint },
        .{ .text = sign, .style = s },
        .{ .text = flat, .style = s },
        .{ .text = if (l.open_end and l.kind != .same) " (no line break at the end)" else "", .style = faint },
    });
}

fn numberWidth(ls: []const diff.Line) usize {
    var max: usize = 1;
    for (ls) |l| max = @max(max, l.number);
    return std.math.log10_int(max) + 1;
}

fn note(arena: std.mem.Allocator, comptime fmt: []const u8, args: anytype, width: usize) !Row {
    return picker.cut(arena, &.{.{ .text = try std.fmt.allocPrint(arena, fmt, args), .style = faint }}, width);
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
    try std.testing.expectEqualStrings("npm test", arg);
    const ok = try card(a, .{ .name = "shell", .arg = arg, .status = .ok, .elapsed_ms = 1234, .content = "1\n2\n3\n4\n5\na\t6\n\x1b[31m7\n" }, 80);
    try std.testing.expectEqualStrings("✓ shell  npm test  (1.2 s)\n    … 2 more lines (Ctrl-O shows all)\n    3\n    4\n    5\n    a   6\n    7\n", try shown(a, ok));
    const bad = try card(a, .{ .name = "read", .arg = "a/very/long/path/to/a/file.zig", .status = .failed, .elapsed_ms = 3, .content = "no such file" }, 40);
    try std.testing.expectEqualStrings("✗ read  a/very/long/path  (failed, 3 ms)\n    no such file\n", try shown(a, bad));
    const quiet = try card(a, .{ .name = "read", .arg = "x", .status = .ok, .elapsed_ms = 65_000, .content = "a lot" }, 40);
    try std.testing.expectEqualStrings("✓ read  x  (1 min 05 s)\n", try shown(a, quiet));
    for (ok) |r| try std.testing.expect(r.cols <= 80);
    try std.testing.expectEqualStrings("a, b", try mainArg(a, .{ .id = "", .name = "apply_patch", .args_json = "{\"patch\":\"*** Begin Patch\\n*** Add File: a\\n+x\\n*** Delete File: b\\n*** End Patch\"}" }));
    try std.testing.expectEqualStrings("stop job 2", try mainArg(a, .{ .id = "", .name = "shell", .args_json = "{\"action\":\"stop\",\"id\":2}" }));
    try std.testing.expectEqualStrings("", try mainArg(a, .{ .id = "", .name = "x", .args_json = "[1" }));
}

test "R19: diffs on cards: signs, colours, several files, and forty lines at most" {
    const a = TestArena.init();
    defer TestArena.arena.deinit();
    const edit = try card(a, .{ .name = "edit", .arg = "f", .status = .ok, .elapsed_ms = 1, .content = "", .changes = try changes(a, .{ .files = &.{.{ .kind = .changed, .path = "f", .old = "a\nb\n", .new = "a\n\tc\n" }} }) }, 80);
    try std.testing.expectEqualStrings("✓ edit  f  (1 ms)\n  1   a\n  2 - b\n  2 +     c\n", try shown(a, edit));
    const end = try shown(a, try effect(a, .{ .id = "", .name = "edit", .args_json = "{}" }, .{ .files = &.{.{ .kind = .changed, .path = "f", .real = "/o\x1b/g", .old = "x\ty\n", .new = "x\ty" }} }, 60));
    try std.testing.expectEqualStrings("change f (really /o\\x1b/g)\n  1 - x   y\n  1 + x   y (no line break at the end)\n", end);
    const large = try shown(a, try effect(a, .{ .id = "", .name = "write", .args_json = "{\"path\":\"f\",\"content\":\"x\"}" }, .{ .texts = false, .files = &.{.{ .kind = .moved, .path = "f", .to = "g", .real_to = "/o/g", .old = "", .new = "" }} }, 60));
    try std.testing.expectEqualStrings("move f to g (really /o/g)\ntoo large to compare; the whole call:\nf\ncontent: x\n", large);
    try std.testing.expectEqual(style.Color.red, edit[2].spans[1].style.fg);
    try std.testing.expectEqual(style.Color.green, edit[3].spans[1].style.fg);

    const hundred = shared.text.repeat("x\n", 100);
    const long = try shown(a, try card(a, .{ .name = "write", .arg = "f", .status = .ok, .elapsed_ms = 1, .content = "", .changes = try changes(a, .{ .files = &.{.{ .kind = .created, .path = "f", .old = "", .new = hundred }} }) }, 80));
    try std.testing.expect(std.mem.endsWith(u8, long, "  40 + x\n    … 60 more lines\n"));

    const patch = try shown(a, try card(a, .{ .name = "apply_patch", .arg = "", .status = .ok, .elapsed_ms = 1, .content = "", .changes = try changes(a, .{ .files = &.{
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
    try std.testing.expectEqualStrings("ls\\x1b[8m;\nrm -rf \\u{202e}x\nbackground: true\n", shell);
    try std.testing.expectEqualStrings("{not json\\x07\n", try shown(a, try effect(a, .{ .id = "", .name = "shell", .args_json = "{not json\x07" }, null, 30)));
    const edit = try effect(a, .{ .id = "", .name = "edit", .args_json = "{}" }, .{ .files = &.{.{ .kind = .changed, .path = "a\x1b", .old = "x\n", .new = "a long line\x07 that wraps\n" }} }, 20);
    try std.testing.expectEqualStrings("change a\\x1b\n  1 - x\n  1 + a long line\\x0\n    7 that wraps\n", try shown(a, edit));
    for (edit) |r| try std.testing.expect(r.cols <= 20);
}

test "R14: titles say what a move overwrites and which file a removed symlink leaves" {
    const a = TestArena.init();
    defer TestArena.arena.deinit();
    const File = tools.preview_mod.File;
    const cases = [_]struct { File, []const u8, []const u8 }{
        .{ .{ .kind = .moved, .path = "a", .to = "b", .replaces = true, .old = "1\n", .new = "2\n" }, "move a to b (replaces the file that is there)", "  1 - 1\n  1 + 2\n" },
        .{ .{ .kind = .moved, .path = "a", .to = "b", .real_to = "/o/b", .replaces = true, .old = "1\n", .new = "2\n" }, "move a to b (really /o/b) (replaces the file that is there)", "  1 - 1\n  1 + 2\n" },
        .{ .{ .kind = .deleted, .path = "l", .real = "/x/re\x1bal", .link_only = true, .old = "", .new = "" }, "delete l (only the link; /x/re\\x1bal stays)", "" },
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
        try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ title, "too large to compare; the whole call:\nP\n" }), try shown(a, try effect(a, call, large, 120)));

        // The card removes what the prompt writes out.
        const stripped = try std.mem.replaceOwned(u8, a, title, "re\\x1bal", "rel");
        for ([_]tools.Preview{ .{ .files = &.{c[0]} }, large }, [_][]const u8{ c[2], "" }) |p, diff_rows| {
            const got = try shown(a, try card(a, .{ .name = "apply_patch", .arg = "", .status = .ok, .elapsed_ms = 1, .content = "", .changes = try changes(a, p) }, 120));
            try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ "✓ apply_patch    (1 ms)\n  ", stripped, diff_rows }), got);
        }
    }
}

test "R14: a path with line breaks stays on the line of its title" {
    const a = TestArena.init();
    defer TestArena.arena.deinit();
    const p: tools.Preview = .{ .files = &.{.{ .kind = .created, .path = "f\n  1 + fine\tx", .old = "", .new = "bad\n" }} };
    const call: chat.ToolCall = .{ .id = "", .name = "write", .args_json = "{}" };
    try std.testing.expectEqualStrings("new file f\\n  1 + fine\\tx\n  1 + bad\n", try shown(a, try effect(a, call, p, 80)));
    try std.testing.expectEqualStrings("✓ write  f  (1 ms)\n  new file f   1 + fine x\n  1 + bad\n", try shown(a, try card(a, .{ .name = "write", .arg = "f", .status = .ok, .elapsed_ms = 1, .content = "", .changes = try changes(a, p) }, 80)));
    const key = try effect(a, .{ .id = "", .name = "x", .args_json = "{\"a\\nb\":1}" }, null, 80);
    try std.testing.expectEqualStrings("a\\nb: 1\n", try shown(a, key));
}

test "R19: a card has at most forty titles, and counts the ones left out" {
    const a = TestArena.init();
    defer TestArena.arena.deinit();
    var files: [50]tools.preview_mod.File = @splat(.{ .kind = .deleted, .path = "l", .real = "/r", .link_only = true, .old = "", .new = "" });
    const links = try changes(a, .{ .files = &files });
    try std.testing.expectEqual(max_diff_lines, links.files.len);
    try std.testing.expectEqual(10, links.hidden);
    // Nothing but a title is left out: it counts.
    files[0] = .{ .kind = .created, .path = "n", .old = "", .new = shared.text.repeat("x\n", max_diff_lines) };
    const full = try changes(a, .{ .files = files[0..2] });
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
