//! One session log record per JSONL line, serialized as std.json's tagged-union object
//! (e.g. `{"message":{...}}`).
const std = @import("std");
const shared = @import("../shared/shared.zig");
const compact_apply = @import("compact_apply.zig");
const chat = shared.chat;

pub const Record = union(enum) {
    message: chat.Message,
    usage: Usage,
    turn_start: struct { model: []const u8 },
    turn_end: struct { status: []const u8 },
    /// R15: the history is rebuilt from it with `compact_apply.apply`.
    compaction: compact_apply.Compaction,
};

/// A usage record: the counts of `chat.Usage`, at the same level as before M2b, and the model
/// when it is not the turn's (a compaction's, R18).
pub const Usage = struct {
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cache_read_tokens: u64 = 0,
    cache_write_tokens: u64 = 0,
    model: ?[]const u8 = null,

    pub fn of(u: chat.Usage, model: ?[]const u8) Usage {
        return .{ .input_tokens = u.input_tokens, .output_tokens = u.output_tokens, .cache_read_tokens = u.cache_read_tokens, .cache_write_tokens = u.cache_write_tokens, .model = model };
    }

    pub fn counts(self: Usage) chat.Usage {
        return .{ .input_tokens = self.input_tokens, .output_tokens = self.output_tokens, .cache_read_tokens = self.cache_read_tokens, .cache_write_tokens = self.cache_write_tokens };
    }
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

test "R15, R18: the compaction record and usage with a model, as one line each" {
    const gpa = std.testing.allocator;
    const c = try encodeLine(gpa, .{ .compaction = .{ .keep_from = 2, .summary = "S", .unquoted_users = 1, .stubs = &.{.{ .call_id = "c1", .text = "x" }}, .model = "anthropic/claude-haiku-5-5" } });
    defer gpa.free(c);
    try std.testing.expectEqualStrings("{\"compaction\":{\"keep_from\":2,\"summary\":\"S\",\"unquoted_users\":1,\"stubs\":[{\"call_id\":\"c1\",\"text\":\"x\"}],\"model\":\"anthropic/claude-haiku-5-5\",\"quotes_typed\":false}}\n", c);
    const none = try encodeLine(gpa, .{ .compaction = .{ .keep_from = 4 } });
    defer gpa.free(none);
    try std.testing.expect(std.mem.indexOf(u8, none, "\"summary\":null") != null);

    const u = try encodeLine(gpa, .{ .usage = .of(.{ .input_tokens = 3, .output_tokens = 4 }, "anthropic/claude-haiku-5-5") });
    defer gpa.free(u);
    const p = try std.json.parseFromSlice(Record, gpa, u[0 .. u.len - 1], .{});
    defer p.deinit();
    try std.testing.expectEqualStrings("anthropic/claude-haiku-5-5", p.value.usage.model.?);
    try std.testing.expectEqual(@as(u64, 4), p.value.usage.counts().output_tokens);
    // A line from before M2b.
    const old = try std.json.parseFromSlice(Record, gpa, "{\"usage\":{\"input_tokens\":5,\"output_tokens\":3}}", .{});
    defer old.deinit();
    try std.testing.expectEqual(null, old.value.usage.model);
    try std.testing.expectEqual(@as(u64, 5), old.value.usage.counts().input_tokens);
}

test "M2c R22: what the user typed is stored with the message, and old lines have none" {
    const gpa = std.testing.allocator;
    const line = try encodeLine(gpa, .{ .message = .{ .role = .user, .text = "<skill name=\"review\">\nbody\n</skill>\n\nfix it", .shown = "/review fix it" } });
    defer gpa.free(line);
    try std.testing.expect(std.mem.indexOf(u8, line, "\"shown\":\"/review fix it\"") != null);
    const p = try std.json.parseFromSlice(Record, gpa, line[0 .. line.len - 1], .{});
    defer p.deinit();
    try std.testing.expectEqualStrings("/review fix it", p.value.message.shown.?);
    const feedback = try encodeLine(gpa, .{ .message = .{ .role = .user, .text = "<hook_output event=\"Stop\">go on</hook_output>", .shown = "" } });
    defer gpa.free(feedback);
    try std.testing.expect(std.mem.indexOf(u8, feedback, "\"shown\":\"\"") != null);
    const old = try std.json.parseFromSlice(Record, gpa, "{\"message\":{\"role\":\"user\",\"text\":\"hi\"}}", .{});
    defer old.deinit();
    try std.testing.expectEqual(null, old.value.message.shown);
    // A compaction says whether its quotes are what the user typed; one from before M2c does not.
    const c = try encodeLine(gpa, .{ .compaction = .{ .keep_from = 2, .summary = "S", .model = "fake/m", .quotes_typed = true } });
    defer gpa.free(c);
    try std.testing.expect(std.mem.endsWith(u8, c, "\"model\":\"fake/m\",\"quotes_typed\":true}}\n"));
    const old_c = try std.json.parseFromSlice(Record, gpa, "{\"compaction\":{\"keep_from\":2,\"summary\":\"S\",\"unquoted_users\":0,\"stubs\":[],\"model\":\"fake/m\"}}", .{});
    defer old_c.deinit();
    try std.testing.expect(!old_c.value.compaction.quotes_typed);
}
