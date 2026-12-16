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

/// What the summary message of a compaction holds (`compactor`, R5). Its `Message.text` is
/// rendered from it (`session.compact_apply.render`), and that text is what providers get.
pub const Compacted = struct {
    /// The user's earlier messages, word for word, oldest first.
    quoted: []const []const u8 = &.{},
    /// Written by the summary model.
    summary: []const u8 = "",
    /// How many earlier user messages only the summary covers (R8), counting earlier compactions.
    unquoted_users: u32 = 0,
    /// `quoted` is what the user typed (`Message.shown`, or a sent text with its `/` doubled
    /// back) (M2c R22); false: the sent texts, as compactions from before M2c have them.
    quotes_typed: bool = false,
};

pub const Message = struct {
    role: Role,
    text: []const u8 = "",
    reasoning: []const u8 = "",
    tool_calls: []const ToolCall = &.{},
    tool_result: ?ToolResult = null,
    /// Set on the summary message of a compaction only.
    compacted: ?Compacted = null,
    /// What the user typed, where `text` carries skill or hook text (M2c R22); `""` for a Stop
    /// hook's feedback. The UI and the compactor's quotes use it instead of `text`; `""` leaves
    /// the message out of both. Never sent to a provider.
    shown: ?[]const u8 = null,
};

/// The bytes of `m` that a request carries: text, reasoning, calls and result. Estimates divide
/// them by 4.
pub fn messageBytes(m: Message) u64 {
    var n: u64 = @as(u64, m.text.len) +| m.reasoning.len;
    for (m.tool_calls) |c| n +|= @as(u64, c.id.len) +| c.name.len +| c.args_json.len;
    if (m.tool_result) |r| n +|= @as(u64, r.call_id.len) +| r.name.len +| r.content.len;
    return n;
}

pub fn historyBytes(messages: []const Message) u64 {
    var n: u64 = 0;
    for (messages) |m| n +|= messageBytes(m);
    return n;
}

/// What the estimate of context use starts from (compaction R1). One per conversation: the loop
/// updates it, a compaction resets it.
pub const Gauge = struct {
    /// Input plus output tokens of the last completed response; null when none was reported since
    /// the session was opened or last compacted.
    reported: ?u64 = null,
    /// Bytes of the messages added to the history since that response.
    bytes_since: u64 = 0,
    /// Of the system prompt of the last step, for an estimate without a reported response.
    system_bytes: u64 = 0,

    pub fn added(g: *Gauge, m: Message) void {
        g.bytes_since +|= messageBytes(m);
    }

    /// A completed response said how full the context is.
    pub fn report(g: *Gauge, context_tokens: u64) void {
        g.reported = context_tokens;
        g.bytes_since = 0;
    }

    /// After a compaction: only the history counts until the next response.
    pub fn reset(g: *Gauge) void {
        g.reported = null;
        g.bytes_since = 0;
    }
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
    /// Full JSON Schema (an MCP tool's): Gemini takes it as `parametersJsonSchema`, not as
    /// its OpenAPI-subset `parameters` (M3a R21).
    json_schema: bool = false,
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

test "compaction: bytes of a message, the gauge, and a summary message through std.json" {
    const m: Message = .{ .role = .assistant, .text = "abcd", .reasoning = "ef", .tool_calls = &.{.{ .id = "c1", .name = "read", .args_json = "{}" }} };
    try std.testing.expectEqual(@as(u64, 4 + 2 + 2 + 4 + 2), messageBytes(m));
    const r: Message = .{ .role = .tool, .tool_result = .{ .call_id = "c1", .name = "read", .content = "12345" } };
    try std.testing.expectEqual(@as(u64, 2 + 4 + 5), messageBytes(r));
    try std.testing.expectEqual(messageBytes(m) + messageBytes(r), historyBytes(&.{ m, r }));

    var g: Gauge = .{ .system_bytes = 40 };
    g.added(m);
    try std.testing.expectEqual(null, g.reported);
    g.report(900);
    try std.testing.expectEqual(@as(?u64, 900), g.reported);
    try std.testing.expectEqual(@as(u64, 0), g.bytes_since);
    g.added(r);
    try std.testing.expectEqual(@as(u64, 11), g.bytes_since);
    g.reset();
    try std.testing.expectEqual(null, g.reported);
    try std.testing.expectEqual(@as(u64, 0), g.bytes_since);
    try std.testing.expectEqual(@as(u64, 40), g.system_bytes);

    const gpa = std.testing.allocator;
    const s: Message = .{ .role = .user, .text = "x", .compacted = .{ .quoted = &.{"one"}, .summary = "S", .unquoted_users = 2 } };
    const json = try std.json.Stringify.valueAlloc(gpa, s, .{});
    defer gpa.free(json);
    const p = try std.json.parseFromSlice(Message, gpa, json, .{});
    defer p.deinit();
    try std.testing.expectEqualStrings("one", p.value.compacted.?.quoted[0]);
    try std.testing.expectEqual(@as(u32, 2), p.value.compacted.?.unquoted_users);
}
