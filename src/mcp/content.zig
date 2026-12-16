//! What cx keeps of an MCP tool (M3a R21) and makes of a call's result (R23). Server text is
//! data: cleaned of terminal controls, cut, and framed by the caller.
const std = @import("std");
const shared = @import("../shared/shared.zig");

pub const max_description_bytes = 2048;
pub const max_schema_bytes = 64 * 1024;
pub const max_instructions_bytes = 4096;
const truncated = "\n[truncated]";

/// `text` cut to at most `max` bytes, at a character boundary.
pub fn cut(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var end = max;
    while (end > 0 and text[end] & 0xC0 == 0x80) end -= 1;
    return text[0..end];
}

/// `text` without control and reordering characters (newlines and tabs stay), valid UTF-8,
/// cut to `max` bytes.
pub fn clean(a: std.mem.Allocator, text: []const u8, max: usize) error{OutOfMemory}![]const u8 {
    // A bounded slice first: the description may be huge.
    const safe = try shared.sanitize.strip(a, cut(text, max * 2));
    return cut(safe, max);
}

/// `text` cut to `max` bytes with "…" when it went on (the permission prompt's arguments).
pub fn cutMarked(a: std.mem.Allocator, text: []const u8, max: usize) error{OutOfMemory}![]const u8 {
    if (text.len <= max) return text;
    return std.mem.concat(a, u8, &.{ cut(text, max), "…" });
}

/// R21: `[MCP <server>] ` and the cleaned description.
pub fn description(a: std.mem.Allocator, server: []const u8, raw: []const u8) error{OutOfMemory}![]const u8 {
    return std.mem.concat(a, u8, &.{ "[MCP ", server, "] ", try clean(a, raw, max_description_bytes) });
}

/// R27: cleaned, and cut to 4 KiB with a `[truncated]` line.
pub fn instructions(a: std.mem.Allocator, raw: []const u8) error{OutOfMemory}![]const u8 {
    const safe = try clean(a, raw, max_instructions_bytes * 2);
    if (safe.len <= max_instructions_bytes) return safe;
    return std.mem.concat(a, u8, &.{ cut(safe, max_instructions_bytes - truncated.len), truncated });
}

/// R21: the compact JSON of `schema` when it is an object whose `type` is "object", nested at
/// most 64 levels, and whose text is at most 64 KiB; null otherwise.
pub fn schemaJson(a: std.mem.Allocator, schema: ?std.json.Value) error{OutOfMemory}!?[]const u8 {
    const s = schema orelse return null;
    if (s != .object or tooDeep(s)) return null;
    const t = s.object.get("type") orelse return null;
    if (t != .string or !std.mem.eql(u8, t.string, "object")) return null;
    const text = try std.json.Stringify.valueAlloc(a, s, .{});
    return if (text.len <= max_schema_bytes) text else null;
}

/// How many levels of arrays and objects a server value may have before cx writes it back as
/// JSON: `std.json.Stringify` recurses once per level.
pub const max_depth = 64;

/// Whether `bytes` opens more than `max` arrays and objects at once. Iterative; brackets inside
/// strings do not count. Bytes that are not JSON give an answer that does not matter: the parser
/// refuses them next.
pub fn nestedOver(bytes: []const u8, max: usize) bool {
    var depth: usize = 0;
    var in_string = false;
    var i: usize = 0;
    while (i < bytes.len) : (i += 1) {
        const c = bytes[i];
        if (in_string) {
            if (c == '\\') {
                i += 1;
            } else if (c == '"') {
                in_string = false;
            }
            continue;
        }
        switch (c) {
            '"' => in_string = true,
            '[', '{' => {
                depth += 1;
                if (depth > max) return true;
            },
            ']', '}' => depth -|= 1,
            else => {},
        }
    }
    return false;
}

/// Whether `v` has more than `max_depth` levels of arrays and objects, found with an explicit
/// stack of at most `max_depth` slices (no recursion).
pub fn tooDeep(v: std.json.Value) bool {
    return deeperThan(v, max_depth);
}

/// Whether `v` has more than `max` levels of arrays and objects (`max` at most `max_depth`).
fn deeperThan(v: std.json.Value, comptime max: usize) bool {
    comptime std.debug.assert(max <= max_depth);
    var stack: [max][]const std.json.Value = undefined;
    var n: usize = 0;
    const top = [1]std.json.Value{v};
    var rest: []const std.json.Value = &top;
    while (true) {
        if (rest.len == 0) {
            if (n == 0) return false;
            n -= 1;
            rest = stack[n];
            continue;
        }
        const item = rest[0];
        rest = rest[1..];
        const kids: []const std.json.Value = switch (item) {
            .array => |l| l.items,
            .object => |o| o.values(),
            else => continue,
        };
        if (n == max) return true;
        stack[n] = rest;
        n += 1;
        rest = kids;
    }
}

pub const Result = struct { text: []const u8, failed: bool };

/// R23: a `tools/call` result as text. `error.Invalid` when it is not an object, or `content`
/// is not a list.
pub fn callResult(a: std.mem.Allocator, v: std.json.Value) error{ OutOfMemory, Invalid }!Result {
    if (v != .object) return error.Invalid;
    const failed = if (v.object.get("isError")) |e| e == .bool and e.bool else false;
    const items: []const std.json.Value = if (v.object.get("content")) |c| switch (c) {
        .array => |l| l.items,
        .null => &.{},
        else => return error.Invalid,
    } else &.{};
    if (items.len == 0) {
        if (v.object.get("structuredContent")) |s| {
            // Counted from the result object, which holds it: one level is the result's own.
            if (deeperThan(s, max_depth - 1)) return .{ .text = "the server's structuredContent is too deeply nested (over 64 levels)", .failed = true };
            return .{ .text = try std.json.Stringify.valueAlloc(a, s, .{}), .failed = failed };
        }
        return .{ .text = "", .failed = failed };
    }
    var out: std.ArrayList(u8) = .empty;
    for (items, 0..) |item, i| {
        if (i > 0) try out.append(a, '\n');
        try writeItem(a, &out, item);
    }
    return .{ .text = out.items, .failed = failed };
}

fn writeItem(a: std.mem.Allocator, out: *std.ArrayList(u8), item: std.json.Value) error{OutOfMemory}!void {
    if (item != .object) return out.appendSlice(a, "[unknown content]");
    const o = item.object;
    const kind = str(o, "type") orelse "unknown";
    if (std.mem.eql(u8, kind, "text")) return out.appendSlice(a, str(o, "text") orelse "");
    if (std.mem.eql(u8, kind, "image") or std.mem.eql(u8, kind, "audio"))
        return out.print(a, "[{s}: {s}, {d} bytes]", .{ kind, try word(a, str(o, "mimeType") orelse "unknown"), decodedLen(str(o, "data") orelse "") });
    if (std.mem.eql(u8, kind, "resource_link"))
        return out.print(a, "[resource: {s} {s}]", .{ try word(a, str(o, "uri") orelse ""), try word(a, str(o, "title") orelse str(o, "name") orelse "") });
    if (std.mem.eql(u8, kind, "resource")) {
        const r = o.get("resource") orelse return out.appendSlice(a, "[resource content]");
        if (r != .object) return out.appendSlice(a, "[resource content]");
        if (str(r.object, "text")) |t| return out.appendSlice(a, t);
        return out.print(a, "[resource: {s}, {s}, {d} bytes]", .{ try word(a, str(r.object, "uri") orelse ""), try word(a, str(r.object, "mimeType") orelse "unknown"), decodedLen(str(r.object, "blob") orelse "") });
    }
    return out.print(a, "[{s} content]", .{try word(a, kind)});
}

fn str(o: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = o.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

/// A short server-given word for a placeholder: one line, at most 256 bytes.
fn word(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    const safe = try shared.sanitize.line(a, cut(text, 512));
    return cut(safe, 256);
}

/// The size of base64 `data` once decoded; an estimate when it is not valid base64.
fn decodedLen(data: []const u8) usize {
    return std.base64.standard.Decoder.calcSizeForSlice(data) catch data.len / 4 * 3;
}

const testing = std.testing;
const repeat = @import("fuzz_seed").repeat;

fn parsed(a: std.mem.Allocator, text: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
}

test "R21: descriptions lose controls, keep newlines, are cut at 2 KiB on a character, and carry the server" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("[MCP gh] Lists issues.\n\tFast", try description(a, "gh", "Lists\x1b[2J issues.\u{202e}\n\tFast"));
    const long = try description(a, "gh", repeat("é", 2000));
    try testing.expect(long.len <= "[MCP gh] ".len + max_description_bytes);
    try testing.expect(std.unicode.utf8ValidateSlice(long));
    try testing.expect(std.mem.endsWith(u8, long, "é"));
}

test "R21: a schema is kept only as an object of type object of at most 64 KiB" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ok = "{\"type\":\"object\",\"$defs\":{\"x\":{}},\"additionalProperties\":false}";
    try testing.expectEqualStrings(ok, (try schemaJson(a, try parsed(a, ok))).?);
    try testing.expectEqual(@as(?[]const u8, null), try schemaJson(a, null));
    try testing.expectEqual(@as(?[]const u8, null), try schemaJson(a, try parsed(a, "[1]")));
    try testing.expectEqual(@as(?[]const u8, null), try schemaJson(a, try parsed(a, "{\"type\":\"array\"}")));
    try testing.expectEqual(@as(?[]const u8, null), try schemaJson(a, try parsed(a, "{\"properties\":{}}")));
    const pad = max_schema_bytes - "{\"type\":\"object\",\"d\":\"\"}".len;
    const exact = try std.fmt.allocPrint(a, "{{\"type\":\"object\",\"d\":\"{s}\"}}", .{try filled(a, pad)});
    try testing.expectEqual(max_schema_bytes, exact.len);
    try testing.expect((try schemaJson(a, try parsed(a, exact))) != null);
    const over = try std.fmt.allocPrint(a, "{{\"type\":\"object\",\"d\":\"{s}\"}}", .{try filled(a, pad + 1)});
    try testing.expectEqual(@as(?[]const u8, null), try schemaJson(a, try parsed(a, over)));
}

fn filled(a: std.mem.Allocator, n: usize) ![]u8 {
    const out = try a.alloc(u8, n);
    @memset(out, 'x');
    return out;
}

test "R27: instructions are cleaned and cut at 4 KiB with a marker" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("Use the\ntools.", try instructions(a, "Use the\x07\ntools."));
    const long = try instructions(a, try filled(a, 5000));
    try testing.expect(long.len <= max_instructions_bytes);
    try testing.expect(std.mem.endsWith(u8, long, "\n[truncated]"));
}

test "R23: each content kind becomes text; isError fails; structuredContent when there is no content" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const C = struct { []const u8, []const u8, bool };
    for ([_]C{
        .{ "{\"content\":[{\"type\":\"text\",\"text\":\"one\"},{\"type\":\"text\",\"text\":\"two\"}]}", "one\ntwo", false },
        .{ "{\"content\":[{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"AAAA\"}]}", "[image: image/png, 3 bytes]", false },
        .{ "{\"content\":[{\"type\":\"audio\",\"mimeType\":\"audio/wav\",\"data\":\"AAA=\"}]}", "[audio: audio/wav, 2 bytes]", false },
        .{ "{\"content\":[{\"type\":\"resource_link\",\"uri\":\"file:///a\",\"name\":\"a\",\"title\":\"The A\"}]}", "[resource: file:///a The A]", false },
        .{ "{\"content\":[{\"type\":\"resource_link\",\"uri\":\"file:///a\",\"name\":\"a\"}]}", "[resource: file:///a a]", false },
        .{ "{\"content\":[{\"type\":\"resource\",\"resource\":{\"uri\":\"file:///b\",\"text\":\"body\"}}]}", "body", false },
        .{ "{\"content\":[{\"type\":\"resource\",\"resource\":{\"uri\":\"file:///b\",\"mimeType\":\"application/pdf\",\"blob\":\"AAAAAA==\"}}]}", "[resource: file:///b, application/pdf, 4 bytes]", false },
        .{ "{\"content\":[{\"type\":\"chart\"}]}", "[chart content]", false },
        .{ "{\"content\":[],\"structuredContent\":{\"a\":[1, 2]}}", "{\"a\":[1,2]}", false },
        .{ "{\"content\":[{\"type\":\"text\",\"text\":\"bad\"}],\"isError\":true}", "bad", true },
        .{ "{}", "", false },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        const r = try callResult(a, try parsed(a, c[0]));
        try testing.expectEqualStrings(c[1], r.text);
        try testing.expectEqual(c[2], r.failed);
    }
    try testing.expectError(error.Invalid, callResult(a, try parsed(a, "[1]")));
    try testing.expectError(error.Invalid, callResult(a, try parsed(a, "{\"content\":\"x\"}")));
}

test "R21, R23: values past 64 levels are refused before they are written back as JSON" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(!tooDeep(try parsed(a, repeat("[", 64) ++ repeat("]", 64))));
    try testing.expect(tooDeep(try parsed(a, repeat("[", 65) ++ repeat("]", 65))));
    try testing.expect(tooDeep(try parsed(a, repeat("{\"a\":", 300) ++ "1" ++ repeat("}", 300))));
    const deep_schema = "{\"type\":\"object\",\"d\":" ++ repeat("[", 64) ++ repeat("]", 64) ++ "}";
    try testing.expectEqual(@as(?[]const u8, null), try schemaJson(a, try parsed(a, deep_schema)));
    const ok_schema = "{\"type\":\"object\",\"d\":" ++ repeat("[", 63) ++ repeat("]", 63) ++ "}";
    try testing.expect((try schemaJson(a, try parsed(a, ok_schema))) != null);
    for ([_][]const u8{
        "{\"content\":[],\"structuredContent\":" ++ repeat("[", 64) ++ repeat("]", 64) ++ "}",
        "{\"content\":[],\"structuredContent\":" ++ repeat("[", 299) ++ repeat("]", 299) ++ "}",
    }) |text| {
        const r = try callResult(a, try parsed(a, text));
        try testing.expect(r.failed);
        try testing.expectEqualStrings("the server's structuredContent is too deeply nested (over 64 levels)", r.text);
    }
    const ok_structured = try callResult(a, try parsed(a, "{\"content\":[],\"structuredContent\":" ++ repeat("[", 63) ++ repeat("]", 63) ++ "}"));
    try testing.expect(!ok_structured.failed);
    try testing.expect(nestedOver(repeat("[", 65) ++ repeat("]", 65), 64));
    try testing.expect(!nestedOver(repeat("[", 64) ++ repeat("]", 64), 64));
    try testing.expect(!nestedOver("[\"" ++ repeat("[", 100) ++ "\\\"\"]", 64));
    try testing.expect(nestedOver(repeat("[", 300), 64));
}

test "fuzz: mcp_content" {
    try testing.fuzz({}, struct {
        fn one(_: void, smith: *testing.Smith) !void {
            var buf: [4096]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const d = try description(a, "s", bytes);
            try testing.expect(std.unicode.utf8ValidateSlice(d) and d.len <= "[MCP s] ".len + max_description_bytes);
            const v = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{}) catch return;
            if (try schemaJson(a, v)) |s| try testing.expect(s.len <= max_schema_bytes);
            _ = callResult(a, v) catch |e| try testing.expect(e == error.Invalid);
        }
    }.one, .{ .corpus = &(@import("fuzz_seed").slices(.{
        "{\"content\":[{\"type\":\"text\",\"text\":\"hi\"},{\"type\":\"image\",\"mimeType\":\"image/png\",\"data\":\"AAAA\"},{\"type\":\"resource\",\"resource\":{\"uri\":\"u\",\"blob\":\"AA==\"}}],\"isError\":false,\"type\":\"object\"}",
        "{\"type\":\"object\",\"content\":[],\"structuredContent\":" ++ repeat("[", 300) ++ repeat("]", 300) ++ "}",
    }) ++ @import("fuzz_corpus").mcp_content.*) });
}
