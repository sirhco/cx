//! Tool → ACP `kind`, card title and locations (M3c R6). Arguments are the model's: untrusted, so
//! the title is cleaned of terminal controls and cut, and paths are only shown, never opened.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const wire = @import("wire.zig");

pub const max_title_bytes = 120;
pub const max_locations = 16;
/// Past this size or depth, arguments are not looked into.
const max_args_bytes = 1 << 20;
const max_args_depth = 64;

/// R6: the card's kind. `delete`, `move` and `switch_mode` are never sent.
pub fn kind(name: []const u8) wire.Kind {
    const table = [_]struct { []const u8, wire.Kind }{
        .{ "read", .read },       .{ "read_tool_result", .read }, .{ "skill", .read },
        .{ "write", .edit },      .{ "edit", .edit },             .{ "apply_patch", .edit },
        .{ "glob", .search },     .{ "grep", .search },           .{ "shell", .execute },
        .{ "web_fetch", .fetch }, .{ "web_search", .fetch },      .{ "todo", .think },
    };
    for (table) |t| if (std.mem.eql(u8, t[0], name)) return t[1];
    return .other;
}

/// R6: `<tool> <main argument>`, the argument's first line only, cleaned and cut.
pub fn title(a: std.mem.Allocator, name: []const u8, args_json: []const u8) error{OutOfMemory}![]const u8 {
    const arg: ?[]const u8 = if (try parsed(a, args_json)) |o| mainArg(name, o) else null;
    const raw = if (arg) |x| try std.fmt.allocPrint(a, "{s} {s}", .{ name, firstLine(x) }) else name;
    const clean = shared.sanitize.line(a, raw) catch return error.OutOfMemory;
    return cut(clean, max_title_bytes);
}

/// The arguments as an object; null when they are not one, or too large or deep to look into.
pub fn parsed(a: std.mem.Allocator, args_json: []const u8) error{OutOfMemory}!?std.json.ObjectMap {
    if (args_json.len > max_args_bytes or shared.jsonrpc.nestedOver(args_json, max_args_depth)) return null;
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, args_json, .{}) catch |e|
        return if (e == error.OutOfMemory) error.OutOfMemory else null;
    return if (v == .object) v.object else null;
}

fn mainArg(name: []const u8, o: std.json.ObjectMap) ?[]const u8 {
    const keys = [_]struct { []const u8, []const u8 }{
        .{ "read", "path" },     .{ "write", "path" },        .{ "edit", "path" },
        .{ "glob", "pattern" },  .{ "grep", "pattern" },      .{ "shell", "command" },
        .{ "web_fetch", "url" }, .{ "web_search", "query" },  .{ "task", "description" },
        .{ "skill", "name" },    .{ "question", "question" },
    };
    const key = for (keys) |k| {
        if (std.mem.eql(u8, k[0], name)) break k[1];
    } else return null;
    return str(o, key);
}

fn str(o: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const x = o.get(key) orelse return null;
    return if (x == .string) x.string else null;
}

fn firstLine(text: []const u8) []const u8 {
    return text[0 .. std.mem.indexOfAny(u8, text, "\r\n") orelse text.len];
}

/// `text` cut to at most `max` bytes, at a character boundary.
pub fn cut(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var n = max;
    while (n > 0 and text[n] & 0xC0 == 0x80) n -= 1;
    return text[0..n];
}

/// `path` as the editor can open it: relative ones are taken from the session's folder.
pub fn absolute(a: std.mem.Allocator, cwd: []const u8, path: []const u8) error{OutOfMemory}![]const u8 {
    if (std.fs.path.isAbsolute(path)) return path;
    return std.fs.path.join(a, &.{ cwd, path });
}

/// R6: where a file tool works: its path (a read's offset as the line), or a patch's files.
pub fn locations(a: std.mem.Allocator, name: []const u8, args_json: []const u8, cwd: []const u8) error{OutOfMemory}![]const wire.Location {
    const o = (try parsed(a, args_json)) orelse return &.{};
    const one_path = std.mem.eql(u8, name, "read") or std.mem.eql(u8, name, "write") or std.mem.eql(u8, name, "edit");
    if (one_path) {
        const p = str(o, "path") orelse return &.{};
        var line: ?u32 = null;
        if (std.mem.eql(u8, name, "read")) {
            if (o.get("offset")) |off| {
                if (off == .integer and off.integer >= 1 and off.integer <= std.math.maxInt(u32)) line = @intCast(off.integer);
            }
        }
        return a.dupe(wire.Location, &.{.{ .path = try absolute(a, cwd, p), .line = line }});
    }
    if (!std.mem.eql(u8, name, "apply_patch")) return &.{};
    const patch = str(o, "patch") orelse return &.{};
    var out: std.ArrayList(wire.Location) = .empty;
    var lines = std.mem.splitScalar(u8, patch, '\n');
    while (lines.next()) |raw| {
        if (out.items.len == max_locations) break;
        const l = std.mem.trimEnd(u8, raw, "\r");
        for ([_][]const u8{ "*** Add File:", "*** Delete File:", "*** Update File:", "*** Move to:" }) |prefix| {
            if (!std.mem.startsWith(u8, l, prefix)) continue;
            const p = std.mem.trim(u8, l[prefix.len..], " \t");
            if (p.len > 0) try out.append(a, .{ .path = try absolute(a, cwd, p) });
            break;
        }
    }
    return out.items;
}

const testing = std.testing;
const repeat = @import("fuzz_seed").repeat;

test "M3c R6: every tool has a kind" {
    try testing.expectEqual(wire.Kind.read, kind("read"));
    try testing.expectEqual(wire.Kind.edit, kind("apply_patch"));
    try testing.expectEqual(wire.Kind.search, kind("grep"));
    try testing.expectEqual(wire.Kind.execute, kind("shell"));
    try testing.expectEqual(wire.Kind.fetch, kind("web_fetch"));
    try testing.expectEqual(wire.Kind.think, kind("todo"));
    try testing.expectEqual(wire.Kind.other, kind("task"));
    try testing.expectEqual(wire.Kind.other, kind("mcp__github__issues"));
}

test "M3c R6: a title is the tool and its main argument, on one clean line, cut" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("read src/a.zig", try title(a, "read", "{\"path\":\"src/a.zig\"}"));
    try testing.expectEqualStrings("shell ls -la", try title(a, "shell", "{\"command\":\"ls -la\\nrm -rf x\"}"));
    try testing.expectEqualStrings("todo", try title(a, "todo", "{\"todos\":[]}"));
    try testing.expectEqualStrings("read", try title(a, "read", "not json"));
    const red = try title(a, "shell", "{\"command\":\"echo \\u001b[31mred\"}");
    try testing.expect(std.mem.indexOfScalar(u8, red, 0x1b) == null);
    const long = try title(a, "grep", try std.fmt.allocPrint(a, "{{\"pattern\":\"{s}\"}}", .{repeat("é", 100)}));
    try testing.expect(long.len <= max_title_bytes);
    try testing.expect(std.unicode.utf8ValidateSlice(long));
}

test "M3c R6: locations of file tools are absolute; a read's offset is its line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try locations(a, "read", "{\"path\":\"src/a.zig\",\"offset\":12}", "/p");
    try testing.expectEqual(@as(usize, 1), r.len);
    try testing.expectEqualStrings("/p/src/a.zig", r[0].path);
    try testing.expectEqual(@as(?u32, 12), r[0].line);
    try testing.expectEqualStrings("/abs/x", (try locations(a, "write", "{\"path\":\"/abs/x\",\"content\":\"\"}", "/p"))[0].path);
    const patch = try locations(a, "apply_patch", "{\"patch\":\"*** Begin Patch\\n*** Add File: n.txt\\n+hi\\n*** Update File: o.txt\\n*** Move to: m.txt\\n*** Delete File: d.txt\\n*** End Patch\\n\"}", "/p");
    try testing.expectEqual(@as(usize, 4), patch.len);
    try testing.expectEqualStrings("/p/n.txt", patch[0].path);
    try testing.expectEqualStrings("/p/d.txt", patch[3].path);
    try testing.expectEqual(@as(usize, 0), (try locations(a, "shell", "{\"command\":\"ls\"}", "/p")).len);
    try testing.expectEqual(@as(usize, 0), (try locations(a, "read", "[1]", "/p")).len);
}
