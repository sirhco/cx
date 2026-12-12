//! Embeds model-produced JSON text into a request body only when it is a JSON object.
const std = @import("std");

/// Writes `text` raw if it is exactly one JSON object (surrounding whitespace
/// allowed), otherwise `{}`. Validation streams over `text` with no size cap;
/// `gpa` holds only the scanner's nesting stack (one bit per level).
pub fn writeObjectOrEmpty(gpa: std.mem.Allocator, js: *std.json.Stringify, text: []const u8) !void {
    if (try isObject(gpa, text)) try js.print("{s}", .{text}) else try js.print("{{}}", .{});
}

/// Whether `text` is exactly one JSON object.
pub fn isObject(gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}!bool {
    var scanner = std.json.Scanner.initCompleteInput(gpa, text);
    defer scanner.deinit();
    const first = scanner.next() catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => false,
    };
    if (first != .object_begin) return false;
    while (true) {
        const tok = scanner.next() catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => false,
        };
        if (tok == .end_of_document) return true;
    }
}

test "valid object kept, anything else becomes {}" {
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var js: std.json.Stringify = .{ .writer = &w };
    try js.beginArray();
    try writeObjectOrEmpty(std.testing.allocator, &js, "{\"a\":1}");
    try writeObjectOrEmpty(std.testing.allocator, &js, "[1]");
    try writeObjectOrEmpty(std.testing.allocator, &js, "nope");
    try js.endArray();
    try std.testing.expectEqualStrings("[{\"a\":1},{},{}]", w.buffered());
}

fn render(gpa: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var js: std.json.Stringify = .{ .writer = &out.writer };
    try writeObjectOrEmpty(gpa, &js, text);
    return out.toOwnedSlice();
}

test "objects larger than 64 KiB are written verbatim" {
    const gpa = std.testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.appendSlice(gpa, "{\"content\":\"");
    for (0..200 * 1024 / 4) |_| try text.appendSlice(gpa, "a\\n\\\"");
    try text.appendSlice(gpa, "\",\"nested\":{\"k\":[1,2,{\"x\":null}]}}");
    const got = try render(gpa, text.items);
    defer gpa.free(got);
    try std.testing.expectEqualStrings(text.items, got);
}

test "trailing garbage, non-objects, and truncated JSON become {}" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "{\"a\":1} x", "{\"a\":1}{}", "[1,2]", "\"str\"", "42", "", "{\"a\":", "{\"a\":1", "{\"a\":\"unterminated" }) |bad| {
        const got = try render(gpa, bad);
        defer gpa.free(got);
        try std.testing.expectEqualStrings("{}", got);
    }
    const ok = try render(gpa, " {\"a\":1}\n");
    defer gpa.free(ok);
    try std.testing.expectEqualStrings(" {\"a\":1}\n", ok);
}
