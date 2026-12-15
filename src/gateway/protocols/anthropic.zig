//! Anthropic Messages API: request body builder and SSE payload decoder.
const std = @import("std");
const shared = @import("../../shared/shared.zig");
const chat = shared.chat;
const event = @import("../event.zig");
const sse = @import("../sse.zig");
const rawjson = @import("rawjson.zig");

/// The most `cache_control` marks Anthropic takes in one request.
pub const max_cache_marks = 4;

/// The index of the last message `buildRequest` sends, or null.
fn lastSent(msgs: []const chat.Message) ?usize {
    var i = msgs.len;
    while (i > 0) {
        i -= 1;
        const m = msgs[i];
        if (if (m.role == .tool) m.tool_result != null else chat.sendable(m)) return i;
    }
    return null;
}

fn cacheControl(js: *std.json.Stringify) !void {
    try js.objectField("cache_control");
    try js.beginObject();
    try js.objectField("type");
    try js.write("ephemeral");
    try js.endObject();
}

/// Builds the JSON body for POST /v1/messages (streaming). Caller owns the result.
pub fn buildRequest(gpa: std.mem.Allocator, req: event.Request) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var js: std.json.Stringify = .{ .writer = &out.writer };
    try js.beginObject();
    try js.objectField("model");
    try js.write(req.model);
    try js.objectField("max_tokens");
    try js.write(req.max_output_tokens);
    try js.objectField("stream");
    try js.write(true);
    if (req.system.len > 0) {
        try js.objectField("system");
        try js.beginArray();
        try js.beginObject();
        try js.objectField("type");
        try js.write("text");
        try js.objectField("text");
        try js.write(req.system);
        try cacheControl(&js);
        try js.endObject();
        try js.endArray();
    }
    // R23 (M2b): the system prompt, the summary message and the last message are cached.
    const last = lastSent(req.messages);
    var marks_left: usize = max_cache_marks - @as(usize, @intFromBool(req.system.len > 0));
    if (req.tools.len > 0) {
        try js.objectField("tools");
        try js.beginArray();
        for (req.tools) |t| {
            try js.beginObject();
            try js.objectField("name");
            try js.write(t.name);
            try js.objectField("description");
            try js.write(t.description);
            try js.objectField("input_schema");
            try rawjson.writeObjectOrEmpty(gpa, &js, t.schema_json);
            try js.endObject();
        }
        try js.endArray();
    }
    try js.objectField("messages");
    try js.beginArray();
    var i: usize = 0;
    while (i < req.messages.len) : (i += 1) {
        const m = req.messages[i];
        // Never send empty or blank content: the API rejects it with a 400 (chat.sendable).
        if (m.role != .tool and !chat.sendable(m)) continue;
        switch (m.role) {
            .user => {
                // One mark is kept for the last message.
                const mark = i == last or (m.compacted != null and marks_left > 1);
                if (mark) marks_left -= 1;
                try js.beginObject();
                try js.objectField("role");
                try js.write("user");
                try js.objectField("content");
                if (mark) {
                    try js.beginArray();
                    try js.beginObject();
                    try js.objectField("type");
                    try js.write("text");
                    try js.objectField("text");
                    try js.write(m.text);
                    try cacheControl(&js);
                    try js.endObject();
                    try js.endArray();
                } else try js.write(m.text);
                try js.endObject();
            },
            .assistant => {
                try js.beginObject();
                try js.objectField("role");
                try js.write("assistant");
                try js.objectField("content");
                try js.beginArray();
                const mark = i == last;
                if (!chat.isBlank(m.text)) {
                    try js.beginObject();
                    try js.objectField("type");
                    try js.write("text");
                    try js.objectField("text");
                    try js.write(m.text);
                    if (mark and m.tool_calls.len == 0) try cacheControl(&js);
                    try js.endObject();
                }
                for (m.tool_calls, 0..) |c, ci| {
                    try js.beginObject();
                    try js.objectField("type");
                    try js.write("tool_use");
                    try js.objectField("id");
                    try js.write(c.id);
                    try js.objectField("name");
                    try js.write(c.name);
                    try js.objectField("input");
                    try rawjson.writeObjectOrEmpty(gpa, &js, c.args_json);
                    if (mark and ci + 1 == m.tool_calls.len) try cacheControl(&js);
                    try js.endObject();
                }
                try js.endArray();
                try js.endObject();
            },
            .tool => {
                // Consecutive tool results travel together in one user message.
                var j = i;
                var any = false;
                while (j < req.messages.len and req.messages[j].role == .tool) : (j += 1) {
                    if (req.messages[j].tool_result != null) any = true;
                }
                defer i = j - 1;
                if (!any) continue; // an empty content array is rejected
                try js.beginObject();
                try js.objectField("role");
                try js.write("user");
                try js.objectField("content");
                try js.beginArray();
                // The run holds the last message: its last result carries the mark.
                const mark_at: ?usize = if (last) |l| (if (l >= i and l < j) l else null) else null;
                for (req.messages[i..j], i..) |tm, k| {
                    const r = tm.tool_result orelse continue;
                    try js.beginObject();
                    try js.objectField("type");
                    try js.write("tool_result");
                    try js.objectField("tool_use_id");
                    try js.write(r.call_id);
                    try js.objectField("content");
                    try js.write(r.content);
                    if (r.status != .ok) {
                        try js.objectField("is_error");
                        try js.write(true);
                    }
                    if (mark_at == k) try cacheControl(&js);
                    try js.endObject();
                }
                try js.endArray();
                try js.endObject();
            },
        }
    }
    try js.endArray();
    try js.endObject();
    return out.toOwnedSlice();
}

const WireUsage = struct { input_tokens: ?u64 = null, output_tokens: ?u64 = null, cache_read_input_tokens: ?u64 = null, cache_creation_input_tokens: ?u64 = null };
const WireError = struct { type: []const u8 = "", message: []const u8 = "" };
const Wire = struct {
    type: []const u8,
    index: ?u32 = null,
    message: ?struct { usage: ?WireUsage = null } = null,
    content_block: ?struct { type: []const u8, id: ?[]const u8 = null, name: ?[]const u8 = null } = null,
    delta: ?struct { type: ?[]const u8 = null, text: ?[]const u8 = null, partial_json: ?[]const u8 = null, thinking: ?[]const u8 = null, stop_reason: ?[]const u8 = null } = null,
    usage: ?WireUsage = null,
    @"error": ?WireError = null,
};

/// Most `tool_use` blocks one response may open; more is treated as a malformed stream.
pub const max_tool_blocks = 256;

/// Turns Anthropic SSE `data:` payloads into `event.Event`s. Payload bytes are
/// untrusted: decoded indexes are only used as map keys, never to index memory.
pub const Decoder = struct {
    gpa: std.mem.Allocator,
    /// Per-payload parse scratch, reset on every `feed`.
    arena: std.heap.ArenaAllocator,
    /// Indexes of open `tool_use` blocks, capped at `max_tool_blocks`.
    tool_blocks: std.AutoHashMapUnmanaged(u32, void) = .empty,
    /// The latest value of each count on the wire.
    latest: WireUsage = .{},
    /// The sum of the `.usage` events emitted so far.
    reported: chat.Usage = .{},

    pub fn init(gpa: std.mem.Allocator) Decoder {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }
    pub fn deinit(self: *Decoder) void {
        self.tool_blocks.deinit(self.gpa);
        self.arena.deinit();
    }

    pub fn feed(self: *Decoder, payload: []const u8, sink: event.Sink) !void {
        _ = self.arena.reset(.retain_capacity);
        const w = std.json.parseFromSliceLeaky(Wire, self.arena.allocator(), payload, .{ .ignore_unknown_fields = true }) catch
            return malformed(sink, "malformed anthropic stream event");
        if (std.mem.eql(u8, w.type, "message_start")) {
            if (w.message) |m| if (m.usage) |u| try self.reportUsage(u, sink);
        } else if (std.mem.eql(u8, w.type, "content_block_start")) {
            const cb = w.content_block orelse return;
            const idx = w.index orelse return;
            if (!std.mem.eql(u8, cb.type, "tool_use")) return;
            if (self.tool_blocks.contains(idx)) return malformed(sink, "anthropic stream reopened a tool_use block");
            if (self.tool_blocks.count() >= max_tool_blocks) return malformed(sink, "anthropic stream opened too many tool_use blocks");
            try self.tool_blocks.put(self.gpa, idx, {});
            try sink.emit(.{ .tool_call_start = .{ .index = idx, .id = cb.id orelse "", .name = cb.name orelse "" } });
        } else if (std.mem.eql(u8, w.type, "content_block_delta")) {
            const d = w.delta orelse return;
            if (d.text) |t| try sink.emit(.{ .text_delta = t });
            if (d.thinking) |t| try sink.emit(.{ .reasoning_delta = t });
            if (d.partial_json) |p| if (w.index) |idx| if (self.tool_blocks.contains(idx))
                try sink.emit(.{ .tool_call_delta = .{ .index = idx, .args_fragment = p } });
        } else if (std.mem.eql(u8, w.type, "content_block_stop")) {
            const idx = w.index orelse return;
            if (self.tool_blocks.contains(idx)) try sink.emit(.{ .tool_call_end = .{ .index = idx } });
        } else if (std.mem.eql(u8, w.type, "message_delta")) {
            if (w.usage) |u| try self.reportUsage(u, sink);
            if (w.delta) |d| if (d.stop_reason) |r| try sink.emit(.{ .finish = mapStop(r) });
        } else if (std.mem.eql(u8, w.type, "error")) {
            const e = w.@"error" orelse WireError{};
            if (e.type.len == 0 and e.message.len == 0)
                return sink.emit(.{ .failure = .{ .kind = .http_status, .status = 500, .message = "the provider reported an error without details" } });
            const overloaded = std.mem.eql(u8, e.type, "overloaded_error") or std.mem.eql(u8, e.type, "api_error");
            try sink.emit(.{ .failure = .{ .kind = .http_status, .status = if (overloaded) 529 else 400, .message = if (e.message.len > 0) e.message else e.type } });
        }
    }

    /// Emits what `u` adds to the usage reported so far. Wire counts are running totals,
    /// and a null or absent one is unchanged.
    fn reportUsage(self: *Decoder, u: WireUsage, sink: event.Sink) !void {
        inline for (@typeInfo(WireUsage).@"struct".field_names) |name| {
            if (@field(u, name)) |n| @field(self.latest, name) = n;
        }
        const read = self.latest.cache_read_input_tokens orelse 0;
        const written = self.latest.cache_creation_input_tokens orelse 0;
        // Anthropic's `input_tokens` leaves cached tokens out; `chat.Usage` counts them in.
        // The increase is taken on the whole prompt, as tokens may move between its parts.
        const total: chat.Usage = .{
            .input_tokens = (self.latest.input_tokens orelse 0) +| read +| written,
            .output_tokens = self.latest.output_tokens orelse 0,
            .cache_read_tokens = read,
            .cache_write_tokens = written,
        };
        const added: chat.Usage = .{
            .input_tokens = total.input_tokens -| self.reported.input_tokens,
            .output_tokens = total.output_tokens -| self.reported.output_tokens,
            .cache_read_tokens = total.cache_read_tokens -| self.reported.cache_read_tokens,
            .cache_write_tokens = total.cache_write_tokens -| self.reported.cache_write_tokens,
        };
        if (std.meta.eql(added, chat.Usage{})) return;
        try sink.emit(.{ .usage = added });
        // Cannot overflow: each sum is the larger of `total` and the old `reported`.
        self.reported.input_tokens += added.input_tokens;
        self.reported.output_tokens += added.output_tokens;
        self.reported.cache_read_tokens += added.cache_read_tokens;
        self.reported.cache_write_tokens += added.cache_write_tokens;
    }

    pub fn finish(_: *Decoder, _: event.Sink) !void {}
};

fn malformed(sink: event.Sink, message: []const u8) !void {
    return sink.emit(.{ .failure = .{ .kind = .stream_malformed, .message = message } });
}

fn mapStop(r: []const u8) chat.FinishReason {
    if (std.mem.eql(u8, r, "tool_use")) return .tool_calls;
    if (std.mem.eql(u8, r, "end_turn") or std.mem.eql(u8, r, "stop_sequence")) return .stop;
    if (std.mem.eql(u8, r, "max_tokens")) return .length;
    if (std.mem.eql(u8, r, "refusal")) return .content_filter;
    return .other;
}

fn feedAll(gpa: std.mem.Allocator, payloads: []const []const u8, acc: *event.Accumulator) !void {
    var d = Decoder.init(gpa);
    defer d.deinit();
    for (payloads) |p| try d.feed(p, acc.sink());
    try d.finish(acc.sink());
}

test "malformed JSON becomes stream_malformed; other errors map to 400" {
    const gpa = std.testing.allocator;
    var acc = event.Accumulator.init(gpa);
    defer acc.deinit();
    try feedAll(gpa, &.{"{not json"}, &acc);
    try std.testing.expectEqual(event.ErrorKind.stream_malformed, acc.failure.?.kind);
    var acc2 = event.Accumulator.init(gpa);
    defer acc2.deinit();
    try feedAll(gpa, &.{"{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"bad\"}}"}, &acc2);
    try std.testing.expectEqual(@as(u16, 400), acc2.failure.?.status);
    try std.testing.expectEqualStrings("bad", acc2.failure.?.message);
}

test "thinking deltas become reasoning; deltas for unopened blocks are dropped" {
    const gpa = std.testing.allocator;
    var acc = event.Accumulator.init(gpa);
    defer acc.deinit();
    try feedAll(gpa, &.{
        "{\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"hmm\"}}",
        "{\"type\":\"content_block_delta\",\"index\":4294967295,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{}\"}}",
        "{\"type\":\"content_block_stop\",\"index\":7}",
        "{\"type\":\"content_block_delta\",\"index\":-1,\"delta\":{\"type\":\"text_delta\",\"text\":\"x\"}}",
    }, &acc);
    const m = try acc.message();
    try std.testing.expectEqualStrings("hmm", m.reasoning);
    try std.testing.expectEqualStrings("", m.text);
    try std.testing.expectEqual(@as(usize, 0), m.tool_calls.len);
    try std.testing.expectEqual(event.ErrorKind.stream_malformed, acc.failure.?.kind); // index -1 does not fit u32
}

test "tool_use blocks are capped and may not be reopened" {
    const gpa = std.testing.allocator;
    var d = Decoder.init(gpa);
    defer d.deinit();
    var acc = event.Accumulator.init(gpa);
    defer acc.deinit();
    var buf: [128]u8 = undefined;
    for (0..max_tool_blocks) |i| {
        const p = try std.fmt.bufPrint(&buf, "{{\"type\":\"content_block_start\",\"index\":{d},\"content_block\":{{\"type\":\"tool_use\",\"id\":\"t\",\"name\":\"n\"}}}}", .{i});
        try d.feed(p, acc.sink());
    }
    try std.testing.expectEqual(null, acc.failure);
    try d.feed("{\"type\":\"content_block_start\",\"index\":999,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t\",\"name\":\"n\"}}", acc.sink());
    try std.testing.expectEqual(event.ErrorKind.stream_malformed, acc.failure.?.kind);
    acc.failure = null;
    try d.feed("{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t\",\"name\":\"n\"}}", acc.sink());
    try std.testing.expectEqual(event.ErrorKind.stream_malformed, acc.failure.?.kind);
    try std.testing.expectEqual(@as(usize, max_tool_blocks), (try acc.message()).tool_calls.len);
}

const fixture = @import("fixtures").anthropic_tool_call;

fn decodeAll(gpa: std.mem.Allocator, wire: []const u8, acc: *event.Accumulator) !void {
    var src = std.Io.Reader.fixed(wire);
    var r = sse.Reader{ .max_event_bytes = 1 << 20 };
    defer r.deinit(gpa);
    var d = Decoder.init(gpa);
    defer d.deinit();
    const cancelled = std.atomic.Value(bool).init(false);
    while (try r.next(gpa, &src, &cancelled)) |payload| try d.feed(payload, acc.sink());
    try d.finish(acc.sink());
}

test "decodes the tool_call fixture" {
    const gpa = std.testing.allocator;
    var acc = event.Accumulator.init(gpa);
    defer acc.deinit();
    try decodeAll(gpa, fixture, &acc);
    const m = try acc.message();
    try std.testing.expectEqualStrings("Reading it.", m.text);
    try std.testing.expectEqual(@as(usize, 1), m.tool_calls.len);
    try std.testing.expectEqualStrings("toolu_1", m.tool_calls[0].id);
    try std.testing.expectEqualStrings("{\"path\":\"README.md\"}", m.tool_calls[0].args_json);
    try std.testing.expectEqual(chat.FinishReason.tool_calls, acc.finish.?);
    // 120 uncached + 100 read from the cache.
    try std.testing.expectEqual(@as(u64, 220), acc.usage.input_tokens);
    try std.testing.expectEqual(@as(u64, 42), acc.usage.output_tokens);
    try std.testing.expectEqual(@as(u64, 100), acc.usage.cache_read_tokens);
}

test "error event becomes a failure" {
    const gpa = std.testing.allocator;
    var acc = event.Accumulator.init(gpa);
    defer acc.deinit();
    try decodeAll(gpa, "data: {\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\",\"message\":\"Overloaded\"}}\n\n", &acc);
    try std.testing.expectEqual(@as(u16, 529), acc.failure.?.status);
}

test "buildRequest maps messages, merges tool results, and caches the system prompt" {
    const gpa = std.testing.allocator;
    const msgs = [_]chat.Message{
        .{ .role = .user, .text = "hi" },
        .{ .role = .assistant, .text = "ok", .tool_calls = &.{ .{ .id = "a", .name = "read", .args_json = "{\"path\":\"x\"}" }, .{ .id = "b", .name = "read", .args_json = "not json" } } },
        .{ .role = .tool, .tool_result = .{ .call_id = "a", .name = "read", .content = "A" } },
        .{ .role = .tool, .tool_result = .{ .call_id = "b", .name = "read", .content = "B", .status = .failed } },
    };
    const body = try buildRequest(gpa, .{ .model = "claude-sonnet-5-5", .system = "sys", .messages = &msgs, .tools = &.{.{ .name = "read", .description = "Read", .schema_json = "{\"type\":\"object\"}" }} });
    defer gpa.free(body);
    const v = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
    defer v.deinit();
    const o = v.value.object;
    try std.testing.expect(o.get("stream").?.bool);
    try std.testing.expectEqualStrings("ephemeral", o.get("system").?.array.items[0].object.get("cache_control").?.object.get("type").?.string);
    const m = o.get("messages").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), m.len); // user, assistant, merged tool results
    try std.testing.expectEqualStrings("tool_use", m[1].object.get("content").?.array.items[1].object.get("type").?.string);
    try std.testing.expectEqual(@as(usize, 0), m[1].object.get("content").?.array.items[2].object.get("input").?.object.count()); // "not json" → {}
    const results = m[2].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), results.len);
    try std.testing.expect(results[1].object.get("is_error").?.bool);
}

test "buildRequest never sends empty or blank content (encoder contract)" {
    const gpa = std.testing.allocator;
    const msgs = [_]chat.Message{
        .{ .role = .user, .text = "hi" },
        .{ .role = .assistant, .text = "" }, // a stream that ended with only a stop reason
        .{ .role = .user, .text = " \n" },
        .{ .role = .assistant, .text = "  ", .tool_calls = &.{.{ .id = "a", .name = "read", .args_json = "{}" }} },
        .{ .role = .tool, .tool_result = .{ .call_id = "a", .name = "read", .content = "A" } },
        .{ .role = .tool },
        .{ .role = .user, .text = "next" },
    };
    const body = try buildRequest(gpa, .{ .model = "claude-sonnet-5-5", .system = "", .messages = &msgs, .tools = &.{} });
    defer gpa.free(body);
    const v = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
    defer v.deinit();
    const m = v.value.object.get("messages").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), m.len); // hi, tool_use, tool_result, next
    try std.testing.expectEqualStrings("hi", m[0].object.get("content").?.string);
    const blocks = m[1].object.get("content").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), blocks.len);
    try std.testing.expectEqualStrings("tool_use", blocks[0].object.get("type").?.string);
    try std.testing.expectEqual(@as(usize, 1), m[2].object.get("content").?.array.items.len);
    // The last message carries the cache mark (R23 of M2b), so its content is a block.
    try std.testing.expectEqualStrings("next", m[3].object.get("content").?.array.items[0].object.get("text").?.string);
}

test "buildRequest skips a run of tool rows with no results" {
    const gpa = std.testing.allocator;
    const msgs = [_]chat.Message{ .{ .role = .user, .text = "hi" }, .{ .role = .tool }, .{ .role = .tool } };
    const body = try buildRequest(gpa, .{ .model = "m", .system = "", .messages = &msgs, .tools = &.{} });
    defer gpa.free(body);
    const v = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
    defer v.deinit();
    try std.testing.expectEqual(@as(usize, 1), v.value.object.get("messages").?.array.items.len);
}

test "R23: cache marks on the system prompt, the summary message and the last message" {
    const gpa = std.testing.allocator;
    const msgs = [_]chat.Message{
        .{ .role = .user, .text = "[Summary…]", .compacted = .{ .quoted = &.{"one"}, .summary = "S" } },
        .{ .role = .assistant, .text = "Understood. Continuing from the summary." },
        .{ .role = .user, .text = "two" },
        .{ .role = .assistant, .text = "ok", .tool_calls = &.{ .{ .id = "a", .name = "read", .args_json = "{}" }, .{ .id = "b", .name = "read", .args_json = "{}" } } },
        .{ .role = .tool, .tool_result = .{ .call_id = "a", .name = "read", .content = "A" } },
        .{ .role = .tool, .tool_result = .{ .call_id = "b", .name = "read", .content = "B" } },
    };
    const body = try buildRequest(gpa, .{ .model = "claude-sonnet-5-5", .system = "sys", .messages = &msgs, .tools = &.{} });
    defer gpa.free(body);
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, body, "\"cache_control\""));
    const v = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
    defer v.deinit();
    const m = v.value.object.get("messages").?.array.items;
    const summary = m[0].object.get("content").?.array.items;
    try std.testing.expectEqualStrings("[Summary…]", summary[0].object.get("text").?.string);
    try std.testing.expectEqualStrings("ephemeral", summary[0].object.get("cache_control").?.object.get("type").?.string);
    try std.testing.expectEqualStrings("two", m[2].object.get("content").?.string);
    const results = m[4].object.get("content").?.array.items;
    try std.testing.expect(results[0].object.get("cache_control") == null);
    try std.testing.expect(results[1].object.get("cache_control") != null);

    // The last message is the model's: its last block is marked. No system prompt, no summary.
    const two = [_]chat.Message{ msgs[2], msgs[3] };
    const b2 = try buildRequest(gpa, .{ .model = "m", .system = "", .messages = &two, .tools = &.{} });
    defer gpa.free(b2);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, b2, "\"cache_control\""));
    const v2 = try std.json.parseFromSlice(std.json.Value, gpa, b2, .{});
    defer v2.deinit();
    const blocks = v2.value.object.get("messages").?.array.items[1].object.get("content").?.array.items;
    try std.testing.expect(blocks[2].object.get("cache_control") != null);
    try std.testing.expect(blocks[0].object.get("cache_control") == null);

    // A summary that is the last message is marked once.
    const only = [_]chat.Message{msgs[0]};
    const b3 = try buildRequest(gpa, .{ .model = "m", .system = "sys", .messages = &only, .tools = &.{} });
    defer gpa.free(b3);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, b3, "\"cache_control\""));
}

test "cached tokens count as input, and null counts do not drop the stop reason" {
    const gpa = std.testing.allocator;
    var acc = event.Accumulator.init(gpa);
    defer acc.deinit();
    var d = Decoder.init(gpa);
    defer d.deinit();
    try d.feed("{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":3,\"cache_read_input_tokens\":40,\"cache_creation_input_tokens\":500}}}", acc.sink());
    try d.feed("{\"type\":\"message_delta\",\"usage\":{\"output_tokens\":5}}", acc.sink());
    try d.feed("{\"type\":\"message_delta\",\"usage\":{\"output_tokens\":9}}", acc.sink()); // a running total
    try d.feed("{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":null}}", acc.sink());
    try std.testing.expectEqual(chat.Usage{ .input_tokens = 543, .output_tokens = 9, .cache_read_tokens = 40, .cache_write_tokens = 500 }, acc.usage);
    try std.testing.expectEqual(chat.FinishReason.stop, acc.finish.?);
    try d.feed("{\"type\":\"error\"}", acc.sink());
    try std.testing.expectEqual(@as(u16, 500), acc.failure.?.status);
}

fn expectUsage(expected: chat.Usage, payloads: []const []const u8) !void {
    var acc = event.Accumulator.init(std.testing.allocator);
    defer acc.deinit();
    try feedAll(std.testing.allocator, payloads, &acc);
    try std.testing.expectEqual(null, acc.failure);
    try std.testing.expectEqual(expected, acc.usage);
}

test "anthropic usage: message_delta can raise or first give the prompt size" {
    // A server that only knows the prompt size at the end.
    try expectUsage(.{ .input_tokens = 70, .output_tokens = 4, .cache_read_tokens = 20 }, &.{
        "{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":0,\"output_tokens\":0}}}",
        "{\"type\":\"message_delta\",\"usage\":{\"input_tokens\":50,\"cache_read_input_tokens\":20,\"output_tokens\":4}}",
    });
    try expectUsage(.{ .input_tokens = 50, .output_tokens = 4 }, &.{
        "{\"type\":\"message_start\",\"message\":{}}",
        "{\"type\":\"message_delta\",\"usage\":{\"input_tokens\":50,\"output_tokens\":4}}",
    });
    // Server-side tools grow the prompt; null and absent counts keep their old value.
    try expectUsage(.{ .input_tokens = 10_782, .output_tokens = 510, .cache_write_tokens = 100 }, &.{
        "{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":2679,\"cache_creation_input_tokens\":100,\"output_tokens\":3}}}",
        "{\"type\":\"message_delta\",\"usage\":{\"input_tokens\":10682,\"cache_creation_input_tokens\":null,\"output_tokens\":510}}",
    });
}

test "anthropic usage: repeated or reclassified counts are not added again" {
    const start = "{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":100,\"output_tokens\":1}}}";
    const delta = "{\"type\":\"message_delta\",\"usage\":{\"input_tokens\":100,\"output_tokens\":9}}";
    try expectUsage(.{ .input_tokens = 100, .output_tokens = 9 }, &.{ start, delta, delta });
    try expectUsage(.{ .input_tokens = 100, .output_tokens = 9 }, &.{ start, start, delta });
    // The same 100-token prompt, now split into uncached and cached.
    try expectUsage(.{ .input_tokens = 100, .output_tokens = 1, .cache_read_tokens = 80 }, &.{
        start,
        "{\"type\":\"message_delta\",\"usage\":{\"input_tokens\":20,\"cache_read_input_tokens\":80}}",
    });
}

test "anthropic usage: an unchanged or lower report emits no event" {
    const Count = struct {
        n: usize = 0,
        fn emit(ctx: *anyopaque, ev: event.Event) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (ev == .usage) self.n += 1;
        }
    };
    var count: Count = .{};
    const sink: event.Sink = .{ .ctx = &count, .emitFn = Count.emit };
    var d = Decoder.init(std.testing.allocator);
    defer d.deinit();
    try d.feed("{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":0}}}", sink);
    try std.testing.expectEqual(@as(usize, 0), count.n);
    try d.feed("{\"type\":\"message_delta\",\"usage\":{\"input_tokens\":10,\"output_tokens\":5}}", sink);
    try d.feed("{\"type\":\"message_delta\",\"usage\":{\"input_tokens\":10,\"output_tokens\":5}}", sink);
    try d.feed("{\"type\":\"message_delta\",\"usage\":{\"input_tokens\":3,\"output_tokens\":2}}", sink);
    try std.testing.expectEqual(@as(usize, 1), count.n);
}

test "anthropic usage: huge counts saturate, and later lower ones do not underflow" {
    const max = std.math.maxInt(u64);
    try expectUsage(.{ .input_tokens = max, .output_tokens = max, .cache_read_tokens = max, .cache_write_tokens = 7 }, &.{
        "{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":5,\"cache_read_input_tokens\":18446744073709551615,\"cache_creation_input_tokens\":7,\"output_tokens\":18446744073709551615}}}",
        "{\"type\":\"message_delta\",\"usage\":{\"input_tokens\":1,\"cache_read_input_tokens\":0,\"cache_creation_input_tokens\":0,\"output_tokens\":0}}",
    });
}

test "anthropic error events without details are a retryable failure" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{
        "{\"type\":\"error\"}",
        "{\"type\":\"error\",\"error\":{}}",
        "{\"type\":\"error\",\"error\":{\"type\":\"\",\"message\":\"\"}}",
    }) |payload| {
        var acc = event.Accumulator.init(gpa);
        defer acc.deinit();
        try feedAll(gpa, &.{payload}, &acc);
        try std.testing.expectEqual(@as(u16, 500), acc.failure.?.status);
        try std.testing.expectEqualStrings("the provider reported an error without details", acc.failure.?.message);
    }
    // One of the two is still detail enough to keep.
    var acc = event.Accumulator.init(gpa);
    defer acc.deinit();
    try feedAll(gpa, &.{"{\"type\":\"error\",\"error\":{\"message\":\"bad\"}}"}, &acc);
    try std.testing.expectEqual(@as(u16, 400), acc.failure.?.status);
    try std.testing.expectEqualStrings("bad", acc.failure.?.message);
    var acc2 = event.Accumulator.init(gpa);
    defer acc2.deinit();
    try feedAll(gpa, &.{"{\"type\":\"error\",\"error\":{\"type\":\"overloaded_error\"}}"}, &acc2);
    try std.testing.expectEqual(@as(u16, 529), acc2.failure.?.status);
    try std.testing.expectEqualStrings("overloaded_error", acc2.failure.?.message);
}

test "fuzz: anthropic_decode" {
    const Probe = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [768]u8 = undefined;
            const n = smith.slice(&buf);
            var acc = event.Accumulator.init(std.testing.allocator);
            defer acc.deinit();
            var d = Decoder.init(std.testing.allocator);
            defer d.deinit();
            d.feed(buf[0..n], acc.sink()) catch return;
            d.finish(acc.sink()) catch return;
            _ = try acc.message();
        }
    };
    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{
        "{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t\",\"name\":\"n\"}}",
        "{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":1}}",
    }) ++ @import("fuzz_corpus").anthropic_decode.*) });
}
