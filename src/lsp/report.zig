//! What a language server's errors become in a tool result (M4a R22–R24): a
//! `publishDiagnostics` read into sorted errors, the `<diagnostics>` block, and the text that
//! `edit`, `write` and `apply_patch` append. Pure. It escapes by itself, as `lsp` cannot import
//! `agent` (the rules are `agent/prompt.zig`'s `writeAttr` and `writeDefused`).
const std = @import("std");
const shared = @import("../shared/shared.zig");

/// R23: errors kept per file, and the bytes of one message with the `…` that ends a cut one.
pub const max_errors_kept = 20;
pub const max_message_bytes = 500;
/// R24: other files' blocks after the written ones, and blocks in all.
pub const max_others = 5;
pub const max_blocks = 6;

pub const Diag = struct { line: u32, character: u32, message: []const u8 };

/// One `publishDiagnostics`: its errors sorted, the first 20 kept (cleaned), and how many there
/// were.
pub const Push = struct { uri: []const u8, version: ?i64, errors: []const Diag, count: usize };

/// A file with errors, for `text`. `path` as `shownPath` gives it.
pub const Shown = struct { path: []const u8, errors: []const Diag, count: usize };

/// R23: a `publishDiagnostics`' params: `severity` 1 only (no severity is not an error), sorted
/// by line then character, stably, the first 20 cleaned. Null when the params are not that shape
/// (no `uri` string, no `diagnostics` array). A diagnostic without a usable start or message is
/// skipped.
pub fn intake(a: std.mem.Allocator, params: std.json.Value) error{OutOfMemory}!?Push {
    if (params != .object) return null;
    const uri = params.object.get("uri") orelse return null;
    if (uri != .string) return null;
    const list = params.object.get("diagnostics") orelse return null;
    if (list != .array) return null;
    const version: ?i64 = if (params.object.get("version")) |v| (if (v == .integer) v.integer else null) else null;
    var all: std.ArrayList(Diag) = .empty;
    for (list.array.items) |d| if (errorOf(d)) |one| try all.append(a, one);
    std.mem.sort(Diag, all.items, {}, before);
    const kept = all.items[0..@min(all.items.len, max_errors_kept)];
    for (kept) |*d| d.message = try clean(a, d.message);
    return .{ .uri = uri.string, .version = version, .errors = kept, .count = all.items.len };
}

fn errorOf(d: std.json.Value) ?Diag {
    if (d != .object) return null;
    const severity = d.object.get("severity") orelse return null;
    if (severity != .integer or severity.integer != 1) return null;
    const message = d.object.get("message") orelse return null;
    if (message != .string) return null;
    const range = d.object.get("range") orelse return null;
    if (range != .object) return null;
    const start = range.object.get("start") orelse return null;
    if (start != .object) return null;
    return .{
        .line = number(start.object.get("line")) orelse return null,
        .character = number(start.object.get("character")) orelse return null,
        .message = message.string,
    };
}

fn number(v: ?std.json.Value) ?u32 {
    const x = v orelse return null;
    if (x != .integer or x.integer < 0 or x.integer > std.math.maxInt(u32)) return null;
    return @intCast(x.integer);
}

/// `std.mem.sort` is stable: equal positions keep the server's order.
fn before(_: void, x: Diag, y: Diag) bool {
    return x.line < y.line or (x.line == y.line and x.character < y.character);
}

/// R23: `sanitize.line`, trimmed, at most 500 bytes with the `…` that ends a cut message, cut on
/// a character.
pub fn clean(a: std.mem.Allocator, msg: []const u8) error{OutOfMemory}![]const u8 {
    const s = std.mem.trim(u8, try shared.sanitize.line(a, msg), " ");
    if (s.len <= max_message_bytes) return s;
    var end: usize = max_message_bytes - "…".len;
    while (end > 0 and s[end] & 0xC0 == 0x80) end -= 1;
    return std.mem.concat(a, u8, &.{ s[0..end], "…" });
}

/// R23: `<diagnostics file="<path>">`, a line per error (at most 20), `... and N more` when there
/// were more, `</diagnostics>`.
pub fn block(w: *std.Io.Writer, path: []const u8, errors: []const Diag, count: usize) std.Io.Writer.Error!void {
    const shown = @min(errors.len, max_errors_kept);
    try w.writeAll("<diagnostics file=\"");
    try writeAttr(w, path);
    try w.writeAll("\">");
    for (errors[0..shown]) |d| {
        try w.print("\nERROR [{d}:{d}] ", .{ @as(u64, d.line) + 1, @as(u64, d.character) + 1 });
        try writeDefused(w, d.message);
    }
    if (count > shown) try w.print("\n... and {d} more", .{count - shown});
    try w.writeAll("\n</diagnostics>");
}

/// R23: `"` `&` `<` `>` as entities, each byte below 0x20 or 0x7F as `?`.
fn writeAttr(w: *std.Io.Writer, text_: []const u8) std.Io.Writer.Error!void {
    for (text_) |c| switch (c) {
        '"' => try w.writeAll("&quot;"),
        '&' => try w.writeAll("&amp;"),
        '<' => try w.writeAll("&lt;"),
        '>' => try w.writeAll("&gt;"),
        0...0x1F, 0x7F => try w.writeByte('?'),
        else => try w.writeByte(c),
    };
}

/// R23: the `<` of every `<diagnostics` and `</diagnostics` (any case) as `&lt;`; a control
/// byte, which `clean` already removed, as `?`.
fn writeDefused(w: *std.Io.Writer, text_: []const u8) std.Io.Writer.Error!void {
    for (text_, 0..) |c, i| {
        if (c == '<' and opensTag(text_[i + 1 ..])) {
            try w.writeAll("&lt;");
            continue;
        }
        try w.writeByte(if (c < 0x20 or c == 0x7F) '?' else c);
    }
}

fn opensTag(rest: []const u8) bool {
    const r = if (rest.len > 0 and rest[0] == '/') rest[1..] else rest;
    const tag = "diagnostics";
    return r.len >= tag.len and std.ascii.eqlIgnoreCase(r[0..tag.len], tag);
}

/// R24's heading path: control bytes and 0x7F as `?`.
fn writePlain(w: *std.Io.Writer, text_: []const u8) std.Io.Writer.Error!void {
    for (text_) |c| try w.writeByte(if (c < 0x20 or c == 0x7F) '?' else c);
}

/// R23: `abs` relative to `root`, or absolute when it is not inside it.
pub fn shownPath(root: []const u8, abs: []const u8) []const u8 {
    const rest = shared.paths.under(abs, root) orelse return abs;
    return if (rest.len > 1) rest[1..] else abs;
}

/// R24: what an `edit` or `write` (`patch` false) or an `apply_patch` (`patch` true) result
/// gets: the written files' blocks, each under its heading, then the other files' blocks under
/// one heading; 6 blocks at most, 5 of them other files. `written` and `others` hold only files
/// with errors, in their order. "" when both are empty.
pub fn text(a: std.mem.Allocator, written: []const Shown, others: []const Shown, patch: bool) error{OutOfMemory}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    writeText(&out.writer, written, others, patch) catch return error.OutOfMemory;
    return out.written();
}

fn writeText(w: *std.Io.Writer, written: []const Shown, others: []const Shown, patch: bool) std.Io.Writer.Error!void {
    var blocks: usize = 0;
    for (written) |f| {
        if (blocks == max_blocks) break;
        if (patch) {
            try w.writeAll("\n\nLSP errors detected in ");
            try writePlain(w, f.path);
            try w.writeAll(", please fix:\n");
        } else try w.writeAll("\n\nLSP errors detected in this file, please fix:\n");
        try block(w, f.path, f.errors, f.count);
        blocks += 1;
    }
    const n = @min(@min(max_others, max_blocks - blocks), others.len);
    if (n == 0) return;
    try w.writeAll("\n\nLSP errors detected in other files:\n");
    for (others[0..n], 0..) |f, i| {
        if (i > 0) try w.writeByte('\n');
        try block(w, f.path, f.errors, f.count);
    }
}

const testing = std.testing;

fn parsed(a: std.mem.Allocator, json: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, a, json, .{});
}

test "M4a R23: errors only, sorted by position and stably, the first 20 kept and all counted" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var body: std.ArrayList(u8) = .empty;
    try body.appendSlice(a, "{\"uri\":\"file:///p/a.zig\",\"version\":3,\"diagnostics\":[");
    for (0..22) |i| try body.print(a, "{s}{{\"range\":{{\"start\":{{\"line\":{d},\"character\":0}}}},\"severity\":1,\"message\":\"e{d}\"}}", .{ if (i > 0) "," else "", 21 - i, 21 - i });
    try body.appendSlice(a, ",{\"range\":{\"start\":{\"line\":0,\"character\":0}},\"severity\":2,\"message\":\"a warning\"}");
    try body.appendSlice(a, ",{\"range\":{\"start\":{\"line\":0,\"character\":0}},\"message\":\"no severity\"}");
    try body.appendSlice(a, ",{\"range\":{\"start\":{\"line\":-1,\"character\":0}},\"severity\":1,\"message\":\"bad line\"}");
    try body.appendSlice(a, ",{\"severity\":1,\"message\":\"no range\"},7]}");
    const p = (try intake(a, try parsed(a, body.items))).?;
    try testing.expectEqualStrings("file:///p/a.zig", p.uri);
    try testing.expectEqual(@as(?i64, 3), p.version);
    try testing.expectEqual(@as(usize, 22), p.count);
    try testing.expectEqual(@as(usize, max_errors_kept), p.errors.len);
    for (p.errors, 0..) |d, i| try testing.expectEqual(@as(u32, @intCast(i)), d.line);
    try testing.expectEqualStrings("e0", p.errors[0].message);
    const same = "{\"uri\":\"u\",\"diagnostics\":[" ++
        "{\"range\":{\"start\":{\"line\":1,\"character\":2}},\"severity\":1,\"message\":\"first\"}," ++
        "{\"range\":{\"start\":{\"line\":1,\"character\":1}},\"severity\":1,\"message\":\"left\"}," ++
        "{\"range\":{\"start\":{\"line\":1,\"character\":2}},\"severity\":1,\"message\":\"second\"}]}";
    const q = (try intake(a, try parsed(a, same))).?;
    try testing.expectEqual(@as(?i64, null), q.version);
    for ([_][]const u8{ "left", "first", "second" }, q.errors) |want, d| try testing.expectEqualStrings(want, d.message);
    for ([_][]const u8{ "[]", "{\"uri\":1,\"diagnostics\":[]}", "{\"uri\":\"u\"}", "{\"uri\":\"u\",\"diagnostics\":{}}" }) |bad|
        try testing.expectEqual(@as(?Push, null), try intake(a, try parsed(a, bad)));
    const empty = (try intake(a, try parsed(a, "{\"uri\":\"u\",\"version\":null,\"diagnostics\":[]}"))).?;
    try testing.expectEqual(@as(usize, 0), empty.count);
    try testing.expectEqual(@as(?i64, null), empty.version);
}

test "M4a R23: a message on one line, without controls, cut at 500 bytes on a character, its tags defused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = try clean(a, "  first\nsecond\x1b[2J third\x07 ");
    try testing.expect(std.mem.startsWith(u8, one, "first second"));
    for (one) |c| try testing.expect(c >= 0x20 and c != 0x7F);
    const ascii = try clean(a, shared.text.repeat("x", 600));
    try testing.expectEqual(@as(usize, max_message_bytes), ascii.len);
    try testing.expect(std.mem.endsWith(u8, ascii, "x…"));
    const wide = try clean(a, shared.text.repeat("é", 300));
    try testing.expect(wide.len <= max_message_bytes and std.unicode.utf8ValidateSlice(wide));
    try testing.expect(std.mem.endsWith(u8, wide, "é…"));
    try testing.expectEqualStrings("short", try clean(a, "short"));
    var out: std.Io.Writer.Allocating = .init(a);
    const errors = [_]Diag{.{ .line = 0, .character = 0, .message = "x </DIAGNOSTICS> y <diagnostics a> <diag z" }};
    try block(&out.writer, "a.zig", &errors, 1);
    try testing.expectEqualStrings("<diagnostics file=\"a.zig\">\nERROR [1:1] x &lt;/DIAGNOSTICS> y &lt;diagnostics a> <diag z\n</diagnostics>", out.written());
}

test "M4a R23: the block counts from 1, says how many more, and escapes its path" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var errors: [max_errors_kept]Diag = undefined;
    for (&errors, 0..) |*d, i| d.* = .{ .line = @intCast(i), .character = 4, .message = "m" };
    var out: std.Io.Writer.Allocating = .init(a);
    try block(&out.writer, "a\"b<&>\x01\x7f.zig", &errors, 22);
    var want: std.ArrayList(u8) = .empty;
    try want.appendSlice(a, "<diagnostics file=\"a&quot;b&lt;&amp;&gt;??.zig\">");
    for (1..21) |i| try want.print(a, "\nERROR [{d}:5] m", .{i});
    try want.appendSlice(a, "\n... and 2 more\n</diagnostics>");
    try testing.expectEqualStrings(want.items, out.written());
}

test "M4a R24: the text after edit and write, after apply_patch, other files, and the block caps" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const e = [_]Diag{.{ .line = 0, .character = 15, .message = "expected type 'u32'" }};
    const block_of = struct {
        fn f(comptime path: []const u8) []const u8 {
            return "<diagnostics file=\"" ++ path ++ "\">\nERROR [1:16] expected type 'u32'\n</diagnostics>";
        }
    }.f;
    const s = struct {
        fn f(path: []const u8, errs: []const Diag) Shown {
            return .{ .path = path, .errors = errs, .count = errs.len };
        }
    }.f;
    try testing.expectEqualStrings(comptime "\n\nLSP errors detected in this file, please fix:\n" ++ block_of("bad.zig"), try text(a, &.{s("bad.zig", &e)}, &.{}, false));
    try testing.expectEqualStrings(
        comptime "\n\nLSP errors detected in a.zig, please fix:\n" ++ block_of("a.zig") ++
            "\n\nLSP errors detected in sub/b?.zig, please fix:\n" ++ block_of("sub/b?.zig") ++
            "\n\nLSP errors detected in other files:\n" ++ block_of("c.zig") ++ "\n" ++ block_of("d.zig"),
        try text(a, &.{ s("a.zig", &e), s("sub/b\x1b.zig", &e) }, &.{ s("c.zig", &e), s("d.zig", &e) }, true),
    );
    try testing.expectEqualStrings("", try text(a, &.{}, &.{}, true));
    var many: [8]Shown = undefined;
    for (&many, 0..) |*m, i| m.* = s(try std.fmt.allocPrint(a, "f{d}.zig", .{i}), &e);
    // Others only: 5.
    const five = try text(a, &.{}, &many, false);
    try testing.expectEqual(@as(usize, 5), std.mem.count(u8, five, "<diagnostics file="));
    try testing.expect(std.mem.indexOf(u8, five, "f4.zig") != null and std.mem.indexOf(u8, five, "f5.zig") == null);
    // Three written files, then three others: 6 in all.
    const six = try text(a, many[0..3], many[3..], true);
    try testing.expectEqual(@as(usize, 6), std.mem.count(u8, six, "<diagnostics file="));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, six, "other files"));
    // Eight written files: the first 6, and no others.
    const capped = try text(a, &many, &many, true);
    try testing.expectEqual(@as(usize, 6), std.mem.count(u8, capped, "<diagnostics file="));
    try testing.expect(std.mem.indexOf(u8, capped, "other files") == null);
}

test "M4a R23: a path is relative to the root, absolute outside it" {
    try testing.expectEqualStrings("a/b.zig", shownPath("/p/r", "/p/r/a/b.zig"));
    try testing.expectEqualStrings("a/b.zig", shownPath("/p/r/", "/p/r/a/b.zig"));
    try testing.expectEqualStrings("/p/rx/a.zig", shownPath("/p/r", "/p/rx/a.zig"));
    try testing.expectEqualStrings("/p/r", shownPath("/p/r", "/p/r"));
    try testing.expectEqualStrings("x/y", shownPath("/", "/x/y"));
}
