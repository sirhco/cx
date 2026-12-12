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

/// True when `text` is empty or only ASCII whitespace. Providers reject such message
/// content (Anthropic answers 400 for an empty or blank text block).
pub fn isBlank(text: []const u8) bool {
    return std.mem.trim(u8, text, &std.ascii.whitespace).len == 0;
}

/// The encoder contract shared by every protocol: a user message with blank text and
/// an assistant message with blank text and no tool calls are never sent. Such
/// messages can sit in older session logs (a stream that ended with only a stop
/// reason), so encoders skip them instead of trusting the history.
pub fn sendable(m: Message) bool {
    return switch (m.role) {
        .user => !isBlank(m.text),
        .assistant => !isBlank(m.text) or m.tool_calls.len > 0,
        .tool => m.tool_result != null,
    };
}

/// Token counts, the same for every provider: protocol decoders convert to this.
pub const Usage = struct {
    /// The whole prompt of one response, including the cached tokens counted below. Sums
    /// (`event.Accumulator` over retries, a turn, a session) count the prompt once per
    /// response, so they can be more than what fills the context window. For the uncached
    /// part use `input_tokens -| cache_read_tokens -| cache_write_tokens`.
    input_tokens: u64 = 0,
    /// Includes reasoning tokens.
    output_tokens: u64 = 0,
    /// The part of `input_tokens` read from the provider's prompt cache.
    cache_read_tokens: u64 = 0,
    /// The part of `input_tokens` written to it.
    cache_write_tokens: u64 = 0,
};

pub const FinishReason = enum {
    stop,
    tool_calls,
    length,
    content_filter,
    other,

    /// Why the reply was cut off, as a clause about the reply, or null when it was not.
    /// `.other` is not a cut: custom servers send finish reasons of their own.
    pub fn cutOff(self: FinishReason) ?[]const u8 {
        return switch (self) {
            .length => "it reached the output token limit",
            .content_filter => "the provider's content filter stopped it",
            .stop, .tool_calls, .other => null,
        };
    }
};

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

test "sendable: blank user and empty assistant messages are not sent" {
    try std.testing.expect(isBlank(""));
    try std.testing.expect(isBlank(" \t\r\n"));
    try std.testing.expect(!isBlank(" x "));
    try std.testing.expect(!sendable(.{ .role = .user, .text = "  " }));
    try std.testing.expect(sendable(.{ .role = .user, .text = "hi" }));
    try std.testing.expect(!sendable(.{ .role = .assistant, .text = "\n" }));
    try std.testing.expect(sendable(.{ .role = .assistant, .tool_calls = &.{.{ .id = "a", .name = "read", .args_json = "{}" }} }));
    try std.testing.expect(!sendable(.{ .role = .tool }));
}
