//! One session log record per JSONL line, serialized as std.json's tagged-union object
//! (e.g. `{"message":{...}}`).
const std = @import("std");
const shared = @import("../shared/shared.zig");
const chat = shared.chat;

pub const Record = union(enum) {
    message: chat.Message,
    usage: chat.Usage,
    turn_start: struct { model: []const u8 },
    turn_end: struct { status: []const u8 },
};

/// Encodes `rec` as one JSON line terminated by '\n'. Caller owns the result.
pub fn encodeLine(gpa: std.mem.Allocator, rec: Record) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    try std.json.Stringify.value(rec, .{}, &out.writer);
    try out.writer.writeByte('\n');
    return out.toOwnedSlice();
}

test "records encode as one tagged-union object per line" {
    const gpa = std.testing.allocator;
    const line = try encodeLine(gpa, .{ .message = .{
        .role = .tool,
        .tool_result = .{ .call_id = "c1", .name = "bash", .content = "x", .status = .cancelled },
    } });
    defer gpa.free(line);
    try std.testing.expect(std.mem.startsWith(u8, line, "{\"message\":{"));
    try std.testing.expect(std.mem.endsWith(u8, line, "}\n"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, line, "\n"));
    try std.testing.expect(std.mem.indexOf(u8, line, "\"cancelled\"") != null);

    const p = try std.json.parseFromSlice(Record, gpa, line[0 .. line.len - 1], .{});
    defer p.deinit();
    try std.testing.expectEqualStrings("c1", p.value.message.tool_result.?.call_id);

    const end = try encodeLine(gpa, .{ .turn_end = .{ .status = "interrupted" } });
    defer gpa.free(end);
    try std.testing.expectEqualStrings("{\"turn_end\":{\"status\":\"interrupted\"}}\n", end);
}
