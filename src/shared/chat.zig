//! Provider-neutral conversation types. Persisted as JSON in session logs.
const std = @import("std");

pub const Role = enum { user, assistant, tool };

pub const ToolCall = struct {
    id: []const u8,
    name: []const u8,
    /// Raw JSON object text of the arguments.
    args_json: []const u8,
    /// Opaque provider token that must be sent back with this call (Gemini thoughtSignature). Empty if none.
    signature: []const u8 = "",
};

pub const ToolStatus = enum { ok, failed, cancelled, interrupted, denied };

pub const ToolResult = struct {
    call_id: []const u8,
    name: []const u8,
    content: []const u8,
    status: ToolStatus = .ok,
};

pub const Message = struct {
    role: Role,
    text: []const u8 = "",
    reasoning: []const u8 = "",
    tool_calls: []const ToolCall = &.{},
    tool_result: ?ToolResult = null,
};

pub const Usage = struct {
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    cache_read_tokens: u64 = 0,
    cache_write_tokens: u64 = 0,
};

pub const FinishReason = enum { stop, tool_calls, length, content_filter, other };

pub const ToolSpec = struct {
    name: []const u8,
    description: []const u8,
    /// JSON Schema object text for the arguments.
    schema_json: []const u8,
};

test "message round-trips through std.json" {
    const gpa = std.testing.allocator;
    const m: Message = .{ .role = .assistant, .text = "hi", .tool_calls = &.{.{ .id = "c1", .name = "read", .args_json = "{\"path\":\"a\"}" }} };
    const s = try std.json.Stringify.valueAlloc(gpa, m, .{});
    defer gpa.free(s);
    const p = try std.json.parseFromSlice(Message, gpa, s, .{});
    defer p.deinit();
    try std.testing.expectEqualStrings("read", p.value.tool_calls[0].name);
    try std.testing.expectEqual(Role.assistant, p.value.role);
}
