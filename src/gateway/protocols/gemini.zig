//! Gemini API (Vertex `streamGenerateContent?alt=sse`): request body builder and SSE payload decoder.
const std = @import("std");
const shared = @import("../../shared/shared.zig");
const chat = shared.chat;
const event = @import("../event.zig");
const sse = @import("../sse.zig");
const rawjson = @import("rawjson.zig");

/// Builds the JSON body for Vertex `:streamGenerateContent?alt=sse`. The model
/// is part of the URL, not the body. Caller owns the result.
pub fn buildRequest(gpa: std.mem.Allocator, req: event.Request) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var js: std.json.Stringify = .{ .writer = &out.writer };
    try js.beginObject();
    if (req.system.len > 0) {
        try js.objectField("systemInstruction");
        try js.beginObject();
        try js.objectField("parts");
        try js.beginArray();
        try writeTextPart(&js, req.system);
        try js.endArray();
        try js.endObject();
    }
    try js.objectField("contents");
    try js.beginArray();
    var i: usize = 0;
    while (i < req.messages.len) : (i += 1) {
        const m = req.messages[i];
        switch (m.role) {
            .user => {
                if (!chat.sendable(m)) continue; // blank text is rejected
                try js.beginObject();
                try js.objectField("role");
                try js.write("user");
                try js.objectField("parts");
                try js.beginArray();
                try writeTextPart(&js, m.text);
                try js.endArray();
                try js.endObject();
            },
            .assistant => {
                // The API rejects a content with no parts (chat.sendable).
                if (!chat.sendable(m)) continue;
                try js.beginObject();
                try js.objectField("role");
                try js.write("model");
                try js.objectField("parts");
                try js.beginArray();
                if (!chat.isBlank(m.text)) try writeTextPart(&js, m.text);
                for (m.tool_calls) |c| {
                    try js.beginObject();
                    try js.objectField("functionCall");
                    try js.beginObject();
                    // Gemini 3.8 needs the id on every result, and it must match the call's.
                    if (c.id.len > 0) {
                        try js.objectField("id");
                        try js.write(c.id);
                    }
                    try js.objectField("name");
                    try js.write(c.name);
                    try js.objectField("args");
                    try rawjson.writeObjectOrEmpty(gpa, &js, c.args_json);
                    try js.endObject();
                    if (c.signature.len > 0) {
                        try js.objectField("thoughtSignature");
                        try js.write(c.signature);
                    }
                    try js.endObject();
                }
                try js.endArray();
                try js.endObject();
            },
            .tool => {
                // Consecutive tool results travel together in one user content.
                var j = i;
                var any = false;
                while (j < req.messages.len and req.messages[j].role == .tool) : (j += 1) {
                    if (req.messages[j].tool_result != null) any = true;
                }
                defer i = j - 1;
                if (!any) continue; // no parts: the API rejects an empty content
                try js.beginObject();
                try js.objectField("role");
                try js.write("user");
                try js.objectField("parts");
                try js.beginArray();
                for (req.messages[i..j]) |tm| {
                    const r = tm.tool_result orelse continue;
                    try js.beginObject();
                    try js.objectField("functionResponse");
                    try js.beginObject();
                    if (r.call_id.len > 0) {
                        try js.objectField("id");
                        try js.write(r.call_id);
                    }
                    try js.objectField("name");
                    try js.write(r.name);
                    try js.objectField("response");
                    try js.beginObject();
                    try js.objectField("content");
                    try js.write(r.content);
                    try js.endObject();
                    try js.endObject();
                    try js.endObject();
                }
                try js.endArray();
                try js.endObject();
            },
        }
    }
    try js.endArray();
    if (req.tools.len > 0) {
        try js.objectField("tools");
        try js.beginArray();
        try js.beginObject();
        try js.objectField("functionDeclarations");
        try js.beginArray();
        for (req.tools) |t| {
            try js.beginObject();
            try js.objectField("name");
            try js.write(t.name);
            try js.objectField("description");
            try js.write(t.description);
            // R21: `parameters` takes an OpenAPI subset; MCP schemas need full JSON Schema.
            try js.objectField(if (t.json_schema) "parametersJsonSchema" else "parameters");
            try rawjson.writeObjectOrEmpty(gpa, &js, t.schema_json);
            try js.endObject();
        }
        try js.endArray();
        try js.endObject();
        try js.endArray();
    }
    try js.objectField("generationConfig");
    try js.beginObject();
    try js.objectField("maxOutputTokens");
    try js.write(req.max_output_tokens);
    try js.endObject();
    try js.endObject();
    return out.toOwnedSlice();
}

fn writeTextPart(js: *std.json.Stringify, text: []const u8) !void {
    try js.beginObject();
    try js.objectField("text");
    try js.write(text);
    try js.endObject();
}

const Part = struct {
    text: ?[]const u8 = null,
    thought: ?bool = null,
    functionCall: ?struct { id: ?[]const u8 = null, name: []const u8 = "", args: ?std.json.Value = null } = null,
    thoughtSignature: ?[]const u8 = null,
};
const Wire = struct {
    candidates: []const struct { content: ?struct { parts: []const Part = &.{} } = null, finishReason: ?[]const u8 = null } = &.{},
    usageMetadata: ?struct { promptTokenCount: u64 = 0, candidatesTokenCount: u64 = 0, thoughtsTokenCount: u64 = 0, cachedContentTokenCount: u64 = 0 } = null,
    /// `code` is untrusted and may be any JSON value; see `errorStatus`.
    @"error": ?struct { code: ?std.json.Value = null, message: []const u8 = "" } = null,
};

/// Most function calls one response may carry; more is treated as a malformed
/// stream. This also bounds the call counter.
pub const max_tool_calls = 256;

/// Status reported for an in-stream error whose `code` is missing, not an
/// integer, or outside 100..599.
pub const fallback_error_status: u16 = 500;

/// Turns Gemini SSE `data:` payloads into `event.Event`s. Each payload is a
/// complete GenerateContentResponse; usage in it is cumulative, so the gateway
/// keeps only the last usage event.
pub const Decoder = struct {
    gpa: std.mem.Allocator,
    /// Per-payload parse scratch, reset on every `feed`.
    arena: std.heap.ArenaAllocator,
    /// Function calls seen so far; never exceeds `max_tool_calls`.
    next_call: u32 = 0,
    /// Part of the id of every call that Gemini sent without one, as models before Gemini 3
    /// do. The gateway sets it at random, so that ids stay unique in a session; tests leave it 0.
    response_tag: u64 = 0,

    pub fn init(gpa: std.mem.Allocator) Decoder {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }
    pub fn deinit(self: *Decoder) void {
        self.arena.deinit();
    }

    pub fn feed(self: *Decoder, payload: []const u8, sink: event.Sink) !void {
        _ = self.arena.reset(.retain_capacity);
        const a = self.arena.allocator();
        const w = std.json.parseFromSliceLeaky(Wire, a, payload, .{ .ignore_unknown_fields = true }) catch
            return malformed(sink, "malformed gemini chunk");
        if (w.@"error") |e| return sink.emit(.{ .failure = .{ .kind = .http_status, .status = errorStatus(e.code), .message = e.message } });
        if (w.candidates.len > 0) {
            const c = w.candidates[0];
            if (c.content) |content| for (content.parts) |p| {
                if (p.text) |t| if (t.len > 0) {
                    if (p.thought orelse false) try sink.emit(.{ .reasoning_delta = t }) else try sink.emit(.{ .text_delta = t });
                };
                if (p.functionCall) |fc| {
                    // An empty name replayed in the next request makes the API reject it.
                    if (fc.name.len == 0) return malformed(sink, "gemini function call has no name");
                    if (self.next_call >= max_tool_calls) return malformed(sink, "gemini stream sent too many function calls");
                    const args: []const u8 = if (fc.args) |v| switch (v) {
                        .object => try std.json.Stringify.valueAlloc(a, v, .{}),
                        .null => "{}",
                        else => return malformed(sink, "gemini function call args is not an object"),
                    } else "{}";
                    const idx = self.next_call;
                    self.next_call += 1;
                    var idbuf: [32]u8 = undefined;
                    const sent_id = fc.id orelse "";
                    const id = if (sent_id.len > 0) sent_id else try std.fmt.bufPrint(&idbuf, "call_{x:0>16}_{d}", .{ self.response_tag, idx });
                    try sink.emit(.{ .tool_call_start = .{ .index = idx, .id = id, .name = fc.name, .signature = p.thoughtSignature orelse "" } });
                    try sink.emit(.{ .tool_call_delta = .{ .index = idx, .args_fragment = args } });
                    try sink.emit(.{ .tool_call_end = .{ .index = idx } });
                }
            };
            if (c.finishReason) |r| try sink.emit(.{ .finish = self.mapFinish(r) });
        }
        if (w.usageMetadata) |u| try sink.emit(.{ .usage = .{
            .input_tokens = u.promptTokenCount,
            .output_tokens = u.candidatesTokenCount +| u.thoughtsTokenCount,
            .cache_read_tokens = u.cachedContentTokenCount,
        } });
    }

    /// Every function call is complete within its chunk, so nothing is left open.
    pub fn finish(_: *Decoder, _: event.Sink) !void {}

    fn mapFinish(self: *const Decoder, r: []const u8) chat.FinishReason {
        if (std.mem.eql(u8, r, "STOP")) return if (self.next_call > 0) .tool_calls else .stop;
        if (std.mem.eql(u8, r, "MAX_TOKENS")) return .length;
        if (std.mem.eql(u8, r, "SAFETY") or std.mem.eql(u8, r, "RECITATION") or std.mem.eql(u8, r, "PROHIBITED_CONTENT")) return .content_filter;
        return .other;
    }
};

/// Maps an untrusted `error.code` to an HTTP status without trusting its range:
/// only an integer in 100..599 is used as-is; anything else is `fallback_error_status`.
fn errorStatus(code: ?std.json.Value) u16 {
    const v = code orelse return fallback_error_status;
    return switch (v) {
        .integer => |n| if (n >= 100 and n <= 599) @intCast(n) else fallback_error_status,
        else => fallback_error_status,
    };
}

fn malformed(sink: event.Sink, message: []const u8) !void {
    return sink.emit(.{ .failure = .{ .kind = .stream_malformed, .message = message } });
}

fn feedAll(gpa: std.mem.Allocator, payloads: []const []const u8, acc: *event.Accumulator) !void {
    var d = Decoder.init(gpa);
    defer d.deinit();
    for (payloads) |p| try d.feed(p, acc.sink());
    try d.finish(acc.sink());
}

fn decodeAll(gpa: std.mem.Allocator, wire: []const u8, acc: *event.Accumulator) !void {
    var src = std.Io.Reader.fixed(wire);
    var r = sse.Reader{ .max_event_bytes = 1 << 20, .line_events = true };
    defer r.deinit(gpa);
    var d = Decoder.init(gpa);
    defer d.deinit();
    const cancelled = std.atomic.Value(bool).init(false);
    while (try r.next(gpa, &src, &cancelled)) |payload| try d.feed(payload, acc.sink());
    try d.finish(acc.sink());
}

test "decodes text, thought, and a signed function call" {
    const gpa = std.testing.allocator;
    var acc = event.Accumulator.init(gpa);
    defer acc.deinit();
    try decodeAll(gpa, @import("fixtures").gemini_tool_call, &acc);
    const m = try acc.message();
    try std.testing.expectEqualStrings("I'll read it.", m.text);
    try std.testing.expectEqualStrings("Thinking...", m.reasoning);
    try std.testing.expectEqualStrings("read", m.tool_calls[0].name);
    try std.testing.expectEqualStrings("sig123", m.tool_calls[0].signature);
    try std.testing.expectEqualStrings("{\"path\":\"a.zig\"}", m.tool_calls[0].args_json);
    try std.testing.expectEqual(chat.FinishReason.tool_calls, acc.finish.?);
    try std.testing.expectEqual(@as(u64, 17), acc.usage.output_tokens);
}

test "tolerates missing blank lines between events (Vertex quirk)" {
    const gpa = std.testing.allocator;
    var acc = event.Accumulator.init(gpa);
    defer acc.deinit();
    try decodeAll(gpa, @import("fixtures").gemini_no_blank_lines, &acc);
    try std.testing.expectEqual(@as(usize, 1), (try acc.message()).tool_calls.len);
    try std.testing.expect(acc.failure == null);
}

test "buildRequest echoes thoughtSignature and groups function responses" {
    const gpa = std.testing.allocator;
    const msgs = [_]chat.Message{
        .{ .role = .user, .text = "go" },
        .{ .role = .assistant, .tool_calls = &.{ .{ .id = "call_0", .name = "read", .args_json = "{\"path\":\"a\"}", .signature = "sig" }, .{ .id = "call_1", .name = "read", .args_json = "{}" } } },
        .{ .role = .tool, .tool_result = .{ .call_id = "call_0", .name = "read", .content = "A" } },
        .{ .role = .tool, .tool_result = .{ .call_id = "call_1", .name = "read", .content = "B" } },
    };
    const body = try buildRequest(gpa, .{ .model = "gemini-2.5-pro", .system = "sys", .messages = &msgs, .tools = &.{.{ .name = "read", .description = "R", .schema_json = "{\"type\":\"object\"}" }} });
    defer gpa.free(body);
    const v = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
    defer v.deinit();
    const contents = v.value.object.get("contents").?.array.items;
    try std.testing.expectEqual(@as(usize, 3), contents.len);
    try std.testing.expectEqualStrings("model", contents[1].object.get("role").?.string);
    try std.testing.expectEqualStrings("sig", contents[1].object.get("parts").?.array.items[0].object.get("thoughtSignature").?.string);
    try std.testing.expectEqual(@as(usize, 2), contents[2].object.get("parts").?.array.items.len);
}

test "a call keeps the id Gemini sent, and the next request sends it with the result" {
    const gpa = std.testing.allocator;
    var acc = event.Accumulator.init(gpa);
    defer acc.deinit();
    try feedAll(gpa, &.{"{\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":{\"id\":\"srv-1\",\"name\":\"read\",\"args\":{}}},{\"functionCall\":{\"id\":\"\",\"name\":\"read\"}}]}}]}"}, &acc);
    const m = try acc.message();
    try std.testing.expectEqualStrings("srv-1", m.tool_calls[0].id);
    try std.testing.expectEqualStrings("call_0000000000000000_1", m.tool_calls[1].id);

    const msgs = [_]chat.Message{
        .{ .role = .user, .text = "go" },
        .{ .role = .assistant, .tool_calls = m.tool_calls },
        .{ .role = .tool, .tool_result = .{ .call_id = m.tool_calls[0].id, .name = "read", .content = "A" } },
        .{ .role = .tool, .tool_result = .{ .call_id = m.tool_calls[1].id, .name = "read", .content = "B" } },
    };
    const body = try buildRequest(gpa, .{ .model = "gemini-3.8-flash", .system = "", .messages = &msgs, .tools = &.{} });
    defer gpa.free(body);
    const v = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
    defer v.deinit();
    const contents = v.value.object.get("contents").?.array.items;
    const calls = contents[1].object.get("parts").?.array.items;
    const results = contents[2].object.get("parts").?.array.items;
    for ([_][]const u8{ "srv-1", "call_0000000000000000_1" }, calls, results) |want, c, r| {
        try std.testing.expectEqualStrings(want, (c.object.get("functionCall").?.object.get("id") orelse return error.CallHasNoId).string);
        try std.testing.expectEqualStrings(want, (r.object.get("functionResponse").?.object.get("id") orelse return error.ResultHasNoId).string);
    }
}

test "finish reasons, usage sums, and cached tokens" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { wire: []const u8, want: chat.FinishReason }{
        .{ .wire = "{\"candidates\":[{\"finishReason\":\"STOP\"}]}", .want = .stop },
        .{ .wire = "{\"candidates\":[{\"finishReason\":\"MAX_TOKENS\"}]}", .want = .length },
        .{ .wire = "{\"candidates\":[{\"finishReason\":\"SAFETY\"}]}", .want = .content_filter },
        .{ .wire = "{\"candidates\":[{\"finishReason\":\"RECITATION\"}]}", .want = .content_filter },
        .{ .wire = "{\"candidates\":[{\"finishReason\":\"PROHIBITED_CONTENT\"}]}", .want = .content_filter },
        .{ .wire = "{\"candidates\":[{\"finishReason\":\"MALFORMED_FUNCTION_CALL\"}]}", .want = .other },
    };
    for (cases) |c| {
        var acc = event.Accumulator.init(gpa);
        defer acc.deinit();
        try feedAll(gpa, &.{c.wire}, &acc);
        try std.testing.expectEqual(c.want, acc.finish.?);
    }
    var acc = event.Accumulator.init(gpa);
    defer acc.deinit();
    try feedAll(gpa, &.{"{\"usageMetadata\":{\"promptTokenCount\":9,\"candidatesTokenCount\":18446744073709551615,\"thoughtsTokenCount\":7,\"cachedContentTokenCount\":4}}"}, &acc);
    try std.testing.expectEqual(@as(u64, std.math.maxInt(u64)), acc.usage.output_tokens);
    try std.testing.expectEqual(@as(u64, 9), acc.usage.input_tokens);
    try std.testing.expectEqual(@as(u64, 4), acc.usage.cache_read_tokens);
}

test "error chunks: in-range code is the status, anything else falls back to 500" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { wire: []const u8, want: u16 }{
        .{ .wire = "{\"error\":{\"code\":429,\"message\":\"quota\"}}", .want = 429 },
        .{ .wire = "{\"error\":{\"code\":-1,\"message\":\"x\"}}", .want = fallback_error_status },
        .{ .wire = "{\"error\":{\"code\":70000,\"message\":\"x\"}}", .want = fallback_error_status },
        .{ .wire = "{\"error\":{\"code\":99999999999999999999999,\"message\":\"x\"}}", .want = fallback_error_status },
        .{ .wire = "{\"error\":{\"code\":4.5e2,\"message\":\"x\"}}", .want = fallback_error_status },
        .{ .wire = "{\"error\":{\"code\":\"429\",\"message\":\"x\"}}", .want = fallback_error_status },
        .{ .wire = "{\"error\":{\"message\":\"x\"}}", .want = fallback_error_status },
    };
    for (cases) |c| {
        var acc = event.Accumulator.init(gpa);
        defer acc.deinit();
        try feedAll(gpa, &.{c.wire}, &acc);
        try std.testing.expectEqual(event.ErrorKind.http_status, acc.failure.?.kind);
        try std.testing.expectEqual(c.want, acc.failure.?.status);
    }
}

test "malformed JSON, nameless calls, and non-object args are stream_malformed" {
    const gpa = std.testing.allocator;
    const bad = [_][]const u8{
        "{not json",
        "{\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"x\",\"thought\":\"yes\"}]}}]}",
        "{\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":{\"args\":{}}}]}}]}",
        "{\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":{\"name\":\"n\",\"args\":[1]}}]}}]}",
        "{\"usageMetadata\":{\"promptTokenCount\":-1}}",
    };
    for (bad) |b| {
        var acc = event.Accumulator.init(gpa);
        defer acc.deinit();
        try feedAll(gpa, &.{b}, &acc);
        try std.testing.expectEqual(event.ErrorKind.stream_malformed, acc.failure.?.kind);
        try std.testing.expectEqual(@as(usize, 0), (try acc.message()).tool_calls.len);
    }
    var acc = event.Accumulator.init(gpa);
    defer acc.deinit();
    try feedAll(gpa, &.{"{\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":{\"name\":\"n\",\"args\":null}},{\"functionCall\":{\"name\":\"m\"}}]}}]}"}, &acc);
    const m = try acc.message();
    try std.testing.expectEqual(null, acc.failure);
    try std.testing.expectEqualStrings("call_0000000000000000_1", m.tool_calls[1].id);
    try std.testing.expectEqualStrings("{}", m.tool_calls[1].args_json);
    try std.testing.expectEqualStrings("", m.tool_calls[1].signature);
}

test "function calls are capped at max_tool_calls" {
    const gpa = std.testing.allocator;
    var d = Decoder.init(gpa);
    defer d.deinit();
    d.response_tag = 0xfedc_ba98_7654_3210;
    var acc = event.Accumulator.init(gpa);
    defer acc.deinit();
    const one = "{\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":{\"name\":\"n\"}}]}}]}";
    for (0..max_tool_calls) |_| try d.feed(one, acc.sink());
    try std.testing.expectEqual(null, acc.failure);
    try d.feed(one, acc.sink());
    try std.testing.expectEqual(event.ErrorKind.stream_malformed, acc.failure.?.kind);
    const m = try acc.message();
    try std.testing.expectEqual(@as(usize, max_tool_calls), m.tool_calls.len);
    try std.testing.expectEqualStrings("call_fedcba9876543210_255", m.tool_calls[max_tool_calls - 1].id);
}

test "buildRequest: systemInstruction, generationConfig, and omitted empties" {
    const gpa = std.testing.allocator;
    const msgs = [_]chat.Message{
        .{ .role = .user, .text = "hi" },
        .{ .role = .assistant, .text = "" },
        .{ .role = .tool },
        .{ .role = .assistant, .text = "ok", .tool_calls = &.{.{ .id = "a", .name = "read", .args_json = "not json" }} },
    };
    {
        const body = try buildRequest(gpa, .{ .model = "m", .system = "", .messages = &msgs, .tools = &.{}, .max_output_tokens = 99 });
        defer gpa.free(body);
        const v = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
        defer v.deinit();
        const o = v.value.object;
        try std.testing.expect(o.get("systemInstruction") == null);
        try std.testing.expect(o.get("tools") == null);
        try std.testing.expect(o.get("model") == null);
        try std.testing.expectEqual(@as(i64, 99), o.get("generationConfig").?.object.get("maxOutputTokens").?.integer);
        const contents = o.get("contents").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), contents.len);
        const parts = contents[1].object.get("parts").?.array.items;
        try std.testing.expectEqualStrings("ok", parts[0].object.get("text").?.string);
        try std.testing.expectEqual(@as(usize, 0), parts[1].object.get("functionCall").?.object.get("args").?.object.count());
        try std.testing.expect(parts[1].object.get("thoughtSignature") == null);
    }
    {
        const tool_msgs = [_]chat.Message{.{ .role = .tool, .tool_result = .{ .call_id = "c", .name = "read", .content = "X" } }};
        const body = try buildRequest(gpa, .{ .model = "m", .system = "sys", .messages = &tool_msgs, .tools = &.{.{ .name = "t", .description = "d", .schema_json = "[]" }} });
        defer gpa.free(body);
        const v = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
        defer v.deinit();
        const o = v.value.object;
        try std.testing.expectEqualStrings("sys", o.get("systemInstruction").?.object.get("parts").?.array.items[0].object.get("text").?.string);
        const fr = o.get("contents").?.array.items[0].object.get("parts").?.array.items[0].object.get("functionResponse").?.object;
        try std.testing.expectEqualStrings("read", fr.get("name").?.string);
        try std.testing.expectEqualStrings("X", fr.get("response").?.object.get("content").?.string);
        const decl = o.get("tools").?.array.items[0].object.get("functionDeclarations").?.array.items[0].object;
        try std.testing.expectEqual(@as(usize, 0), decl.get("parameters").?.object.count());
    }
}

test "buildRequest never sends empty or blank content (encoder contract)" {
    const gpa = std.testing.allocator;
    const msgs = [_]chat.Message{
        .{ .role = .user, .text = "hi" },
        .{ .role = .assistant, .text = "" },
        .{ .role = .user, .text = " \n" },
        .{ .role = .assistant, .text = "  ", .tool_calls = &.{.{ .id = "a", .name = "read", .args_json = "{}" }} },
        .{ .role = .tool, .tool_result = .{ .call_id = "a", .name = "read", .content = "A" } },
        .{ .role = .user, .text = "next" },
    };
    const body = try buildRequest(gpa, .{ .model = "m", .system = "", .messages = &msgs, .tools = &.{} });
    defer gpa.free(body);
    const v = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
    defer v.deinit();
    const c = v.value.object.get("contents").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), c.len); // hi, functionCall, functionResponse, next
    const parts = c[1].object.get("parts").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), parts.len);
    try std.testing.expect(parts[0].object.get("functionCall") != null);
    try std.testing.expectEqualStrings("next", c[3].object.get("parts").?.array.items[0].object.get("text").?.string);
}

test "fuzz: gemini_decode" {
    const Probe = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [768]u8 = undefined;
            const n = smith.slice(&buf);
            var acc = event.Accumulator.init(std.testing.allocator);
            defer acc.deinit();
            var d = Decoder.init(std.testing.allocator);
            defer d.deinit();
            // One payload per line, so the decoder's cross-chunk state is exercised.
            var it = std.mem.splitScalar(u8, buf[0..n], '\n');
            while (it.next()) |p| d.feed(p, acc.sink()) catch return;
            d.finish(acc.sink()) catch return;
            _ = try acc.message();
        }
    };
    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{
        "{\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":{\"name\":\"n\",\"args\":{}}}]},\"finishReason\":\"STOP\"}]}",
    }) ++ @import("fuzz_corpus").gemini_decode.*) });
}

test "R21: an MCP schema goes out whole: parametersJsonSchema for Gemini, input_schema and parameters for the others; built-in tools keep parameters" {
    const gpa = std.testing.allocator;
    const schema = "{\"$schema\":\"http://json-schema.org/draft-07/schema#\",\"type\":\"object\",\"$defs\":{\"p\":{\"type\":\"string\"}},\"properties\":{\"a\":{\"$ref\":\"#/$defs/p\"}},\"additionalProperties\":false}";
    const msgs = [_]chat.Message{.{ .role = .user, .text = "hi" }};
    const tools_ = [_]chat.ToolSpec{
        .{ .name = "read", .description = "R", .schema_json = "{\"type\":\"object\"}" },
        .{ .name = "mcp__s__t", .description = "[MCP s] T", .schema_json = schema, .json_schema = true },
    };
    const req: event.Request = .{ .model = "m", .system = "sys", .messages = &msgs, .tools = &tools_ };
    const g = try buildRequest(gpa, req);
    defer gpa.free(g);
    try std.testing.expect(std.mem.indexOf(u8, g, "\"parametersJsonSchema\":" ++ schema) != null);
    try std.testing.expect(std.mem.indexOf(u8, g, "\"parameters\":{\"type\":\"object\"}") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, g, "\"parameters\""));
    const an = try @import("anthropic.zig").buildRequest(gpa, req);
    defer gpa.free(an);
    try std.testing.expect(std.mem.indexOf(u8, an, "\"input_schema\":" ++ schema) != null);
    const oc = try @import("openai_chat.zig").buildRequest(gpa, req);
    defer gpa.free(oc);
    try std.testing.expect(std.mem.indexOf(u8, oc, "\"parameters\":" ++ schema) != null);
    const or_ = try @import("openai_responses.zig").buildRequest(gpa, req, .{});
    defer gpa.free(or_);
    try std.testing.expect(std.mem.indexOf(u8, or_, "\"parameters\":" ++ schema) != null);
    for ([_][]const u8{ an, oc, or_ }) |body| try std.testing.expect(std.mem.indexOf(u8, body, "parametersJsonSchema") == null);
}
