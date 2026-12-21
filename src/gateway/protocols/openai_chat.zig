//! OpenAI Chat Completions API: request body builder and SSE payload decoder, for custom
//! OpenAI-compatible providers and the `openai` and `copilot` models that do not use Responses.
const std = @import("std");
const shared = @import("../../shared/shared.zig");
const chat = shared.chat;
const event = @import("../event.zig");
const sse = @import("../sse.zig");
const rawjson = @import("rawjson.zig");
const recovery = @import("../recovery.zig");

pub const Options = struct {
    /// The field that carries the output limit. OpenAI's reasoning models reject
    /// `max_tokens`, most compatible servers know nothing else, and Copilot rejects it for
    /// its `gpt*` models.
    limit: enum { max_tokens, max_completion_tokens, none } = .max_tokens,
};

/// Builds the JSON body for POST /chat/completions (streaming). Caller owns the result.
pub fn buildRequest(gpa: std.mem.Allocator, req: event.Request) ![]u8 {
    return buildRequestWith(gpa, req, .{});
}

pub fn buildRequestWith(gpa: std.mem.Allocator, req: event.Request, opts: Options) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var js: std.json.Stringify = .{ .writer = &out.writer };
    try js.beginObject();
    try js.objectField("model");
    try js.write(req.model);
    try js.objectField("stream");
    try js.write(true);
    try js.objectField("stream_options");
    try js.beginObject();
    try js.objectField("include_usage");
    try js.write(true);
    try js.endObject();
    if (opts.limit != .none) {
        try js.objectField(@tagName(opts.limit));
        try js.write(req.max_output_tokens);
    }
    try js.objectField("messages");
    try js.beginArray();
    if (req.system.len > 0) try writeTextMessage(&js, "system", req.system);
    for (req.messages) |m| switch (m.role) {
        // Never send empty or blank content (chat.sendable).
        .user => if (chat.sendable(m)) try writeTextMessage(&js, "user", m.text),
        .assistant => {
            if (!chat.sendable(m)) continue;
            try js.beginObject();
            try js.objectField("role");
            try js.write("assistant");
            try js.objectField("content");
            // Servers reject null content unless tool_calls carries the turn.
            if (chat.isBlank(m.text)) try js.write(null) else try js.write(m.text);
            if (m.tool_calls.len > 0) {
                try js.objectField("tool_calls");
                try js.beginArray();
                for (m.tool_calls) |c| {
                    try js.beginObject();
                    try js.objectField("id");
                    try js.write(c.id);
                    try js.objectField("type");
                    try js.write("function");
                    try js.objectField("function");
                    try js.beginObject();
                    try js.objectField("name");
                    try js.write(c.name);
                    try js.objectField("arguments");
                    try js.write(c.args_json); // a JSON string in this protocol
                    try js.endObject();
                    try js.endObject();
                }
                try js.endArray();
            }
            try js.endObject();
        },
        .tool => {
            const r = m.tool_result orelse continue;
            try js.beginObject();
            try js.objectField("role");
            try js.write("tool");
            try js.objectField("tool_call_id");
            try js.write(r.call_id);
            try js.objectField("content");
            try js.write(r.content);
            try js.endObject();
        },
    };
    try js.endArray();
    if (req.tools.len > 0) {
        try js.objectField("tools");
        try js.beginArray();
        for (req.tools) |t| {
            try js.beginObject();
            try js.objectField("type");
            try js.write("function");
            try js.objectField("function");
            try js.beginObject();
            try js.objectField("name");
            try js.write(t.name);
            try js.objectField("description");
            try js.write(t.description);
            try js.objectField("parameters");
            try rawjson.writeObjectOrEmpty(gpa, &js, t.schema_json);
            try js.endObject();
            try js.endObject();
        }
        try js.endArray();
    }
    try js.endObject();
    return out.toOwnedSlice();
}

fn writeTextMessage(js: *std.json.Stringify, role: []const u8, text: []const u8) !void {
    try js.beginObject();
    try js.objectField("role");
    try js.write(role);
    try js.objectField("content");
    try js.write(text);
    try js.endObject();
}

const WireCall = struct {
    index: u32 = 0,
    id: ?[]const u8 = null,
    function: ?struct { name: ?[]const u8 = null, arguments: ?[]const u8 = null } = null,
};
const Wire = struct {
    choices: ?[]const struct {
        delta: ?struct {
            content: ?[]const u8 = null,
            reasoning_content: ?[]const u8 = null,
            tool_calls: ?[]const WireCall = null,
        } = null,
        finish_reason: ?[]const u8 = null,
    } = null,
    usage: ?struct {
        prompt_tokens: ?u64 = null,
        completion_tokens: ?u64 = null,
        prompt_tokens_details: ?struct { cached_tokens: ?u64 = null } = null,
    } = null,
    /// `code` and `type` count only as strings (C1 R14); any JSON is accepted for them.
    @"error": ?struct { message: []const u8 = "", code: ?std.json.Value = null, type: ?std.json.Value = null } = null,
};

/// Most tool calls one response may open; more is treated as a malformed stream.
pub const max_tool_calls = 256;

/// Turns Chat Completions SSE `data:` payloads into `event.Event`s. Payload bytes
/// are untrusted: decoded indexes are only used as map keys, never to index memory.
pub const Decoder = struct {
    gpa: std.mem.Allocator,
    /// Per-payload parse scratch, reset on every `feed`.
    arena: std.heap.ArenaAllocator,
    /// Every tool call index seen, in first-sighting order, capped at
    /// `max_tool_calls`. The value is true while the call is open.
    calls: std.AutoArrayHashMapUnmanaged(u32, bool) = .empty,
    /// Set by the `[DONE]` payload; later payloads are ignored.
    done: bool = false,
    /// Set once a `finish_reason` has been emitted.
    finished: bool = false,
    /// Set once text, reasoning, or a tool call has been emitted.
    saw_output: bool = false,

    pub fn init(gpa: std.mem.Allocator) Decoder {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }
    pub fn deinit(self: *Decoder) void {
        self.calls.deinit(self.gpa);
        self.arena.deinit();
    }

    pub fn feed(self: *Decoder, payload: []const u8, sink: event.Sink) !void {
        if (self.done) return;
        if (std.mem.eql(u8, std.mem.trim(u8, payload, " \t\r\n"), "[DONE]")) {
            self.done = true;
            return;
        }
        _ = self.arena.reset(.retain_capacity);
        const w = std.json.parseFromSliceLeaky(Wire, self.arena.allocator(), payload, .{ .ignore_unknown_fields = true }) catch
            return malformed(sink, "malformed chat completions chunk");
        if (w.@"error") |e| {
            // C1 R14: a used-up quota is a client error, as an HTTP 429 with that code is.
            const quota = quotaCode(e.code) or quotaCode(e.type);
            return sink.emit(.{ .failure = .{ .kind = .http_status, .status = if (quota) 429 else 500, .quota = quota, .message = e.message } });
        }
        for (w.choices orelse &.{}) |ch| {
            if (ch.delta) |d| {
                if (d.content) |t| if (t.len > 0) {
                    self.saw_output = true;
                    try sink.emit(.{ .text_delta = t });
                };
                if (d.reasoning_content) |t| if (t.len > 0) {
                    self.saw_output = true;
                    try sink.emit(.{ .reasoning_delta = t });
                };
                for (d.tool_calls orelse &.{}) |c| if (!try self.toolCall(c, sink)) return;
            }
            if (ch.finish_reason) |r| {
                try self.closeOpen(sink);
                self.finished = true;
                try sink.emit(.{ .finish = mapFinish(r) });
            }
        }
        if (w.usage) |u| try sink.emit(.{ .usage = .{
            .input_tokens = u.prompt_tokens orelse 0,
            .output_tokens = u.completion_tokens orelse 0,
            .cache_read_tokens = if (u.prompt_tokens_details) |p| p.cached_tokens orelse 0 else 0,
        } });
    }

    /// Emits events for one `delta.tool_calls` entry. Returns false after
    /// reporting a malformed stream, so the caller stops processing the chunk.
    fn toolCall(self: *Decoder, c: WireCall, sink: event.Sink) !bool {
        const f = c.function;
        if (self.calls.get(c.index)) |open| {
            if (!open) {
                try malformed(sink, "chat completions stream reused a finished tool call index");
                return false;
            }
        } else {
            const id = c.id orelse "";
            // An empty id replayed in the next request makes the API reject it.
            if (id.len == 0) {
                try malformed(sink, "chat completions tool call has no id");
                return false;
            }
            if (self.calls.count() >= max_tool_calls) {
                try malformed(sink, "chat completions stream opened too many tool calls");
                return false;
            }
            try self.calls.put(self.gpa, c.index, true);
            self.saw_output = true;
            const name = if (f) |x| x.name orelse "" else "";
            try sink.emit(.{ .tool_call_start = .{ .index = c.index, .id = id, .name = name } });
        }
        if (f) |x| if (x.arguments) |a| if (a.len > 0)
            try sink.emit(.{ .tool_call_delta = .{ .index = c.index, .args_fragment = a } });
        return true;
    }

    fn closeOpen(self: *Decoder, sink: event.Sink) !void {
        for (self.calls.keys(), self.calls.values()) |idx, *open| if (open.*) {
            open.* = false;
            try sink.emit(.{ .tool_call_end = .{ .index = idx } });
        };
    }

    /// Closes any tool call the stream left open (no `finish_reason` seen). Some
    /// servers end with `[DONE]` and never send a `finish_reason`; `[DONE]` proves
    /// the stream ended cleanly, so a finish is synthesized: `tool_calls` when any
    /// tool call was opened, else `stop`. Only after real output: a stream of just
    /// `[DONE]` (or usage and `[DONE]`) gets no finish, so the gateway retries it
    /// as empty. Without `[DONE]` none is emitted, so the gateway treats the
    /// stream as truncated.
    pub fn finish(self: *Decoder, sink: event.Sink) !void {
        try self.closeOpen(sink);
        if (self.done and !self.finished and self.saw_output) {
            self.finished = true;
            try sink.emit(.{ .finish = if (self.calls.count() > 0) .tool_calls else .stop });
        }
    }
};

fn malformed(sink: event.Sink, message: []const u8) !void {
    return sink.emit(.{ .failure = .{ .kind = .stream_malformed, .message = message } });
}

fn mapFinish(r: []const u8) chat.FinishReason {
    if (std.mem.eql(u8, r, "tool_calls") or std.mem.eql(u8, r, "function_call")) return .tool_calls;
    if (std.mem.eql(u8, r, "stop")) return .stop;
    if (std.mem.eql(u8, r, "length")) return .length;
    if (std.mem.eql(u8, r, "content_filter")) return .content_filter;
    return .other;
}

/// C1 R14: whether `v` is a string of `recovery.quota_codes`.
fn quotaCode(v: ?std.json.Value) bool {
    const x = v orelse return false;
    if (x != .string) return false;
    for (recovery.quota_codes) |q| if (std.mem.eql(u8, x.string, q)) return true;
    return false;
}

fn feedAll(gpa: std.mem.Allocator, payloads: []const []const u8, acc: *event.Accumulator) !void {
    var d = Decoder.init(gpa);
    defer d.deinit();
    for (payloads) |p| try d.feed(p, acc.sink());
    try d.finish(acc.sink());
}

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
    try decodeAll(gpa, @import("fixtures").openai_chat_tool_call, &acc);
    const m = try acc.message();
    try std.testing.expectEqualStrings("Let me look.", m.text);
    try std.testing.expectEqualStrings("call_1", m.tool_calls[0].id);
    try std.testing.expectEqualStrings("{\"pattern\":\"main\"}", m.tool_calls[0].args_json);
    try std.testing.expectEqual(chat.FinishReason.tool_calls, acc.finish.?);
    try std.testing.expectEqual(@as(u64, 50), acc.usage.input_tokens);
    try std.testing.expectEqual(@as(u64, 10), acc.usage.cache_read_tokens);
}

test "buildRequest shapes system, assistant tool_calls, and tool messages" {
    const gpa = std.testing.allocator;
    const msgs = [_]chat.Message{
        .{ .role = .user, .text = "hi" },
        .{ .role = .assistant, .tool_calls = &.{.{ .id = "a", .name = "read", .args_json = "{\"path\":\"x\"}" }} },
        .{ .role = .tool, .tool_result = .{ .call_id = "a", .name = "read", .content = "A" } },
    };
    const body = try buildRequest(gpa, .{ .model = "llama3", .system = "sys", .messages = &msgs, .tools = &.{.{ .name = "read", .description = "R", .schema_json = "{\"type\":\"object\"}" }} });
    defer gpa.free(body);
    const v = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
    defer v.deinit();
    const m = v.value.object.get("messages").?.array.items;
    try std.testing.expectEqualStrings("system", m[0].object.get("role").?.string);
    try std.testing.expect(m[2].object.get("content").? == .null);
    try std.testing.expectEqualStrings("{\"path\":\"x\"}", m[2].object.get("tool_calls").?.array.items[0].object.get("function").?.object.get("arguments").?.string);
    try std.testing.expectEqualStrings("a", m[3].object.get("tool_call_id").?.string);
    try std.testing.expect(v.value.object.get("stream_options").?.object.get("include_usage").?.bool);
}

test "reasoning, error chunks, and malformed JSON" {
    const gpa = std.testing.allocator;
    var acc = event.Accumulator.init(gpa);
    defer acc.deinit();
    try feedAll(gpa, &.{
        "{\"choices\":[{\"delta\":{\"reasoning_content\":\"hmm\",\"content\":null}}],\"usage\":null}",
        "{\"choices\":[{\"delta\":{},\"finish_reason\":\"length\"}]}",
    }, &acc);
    try std.testing.expectEqualStrings("hmm", (try acc.message()).reasoning);
    try std.testing.expectEqual(chat.FinishReason.length, acc.finish.?);
    try std.testing.expectEqual(null, acc.failure);
    try feedAll(gpa, &.{"{\"error\":{\"message\":\"boom\"}}"}, &acc);
    try std.testing.expectEqualStrings("boom", acc.failure.?.message);
    try std.testing.expectEqual(event.ErrorKind.http_status, acc.failure.?.kind);
    try feedAll(gpa, &.{"{not json"}, &acc);
    try std.testing.expectEqual(event.ErrorKind.stream_malformed, acc.failure.?.kind);
}

test "tool calls: missing id, reuse after finish, and out-of-range index are malformed" {
    const gpa = std.testing.allocator;
    var acc = event.Accumulator.init(gpa);
    defer acc.deinit();
    try feedAll(gpa, &.{"{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"name\":\"n\"}}]}}]}"}, &acc);
    try std.testing.expectEqual(event.ErrorKind.stream_malformed, acc.failure.?.kind);
    try std.testing.expectEqual(@as(usize, 0), (try acc.message()).tool_calls.len);

    var acc2 = event.Accumulator.init(gpa);
    defer acc2.deinit();
    try feedAll(gpa, &.{
        "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":3,\"id\":\"a\",\"function\":{\"name\":\"n\",\"arguments\":\"{}\"}}]},\"finish_reason\":\"tool_calls\"}]}",
        "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":3,\"id\":\"b\",\"function\":{\"name\":\"n\"}}]}}]}",
    }, &acc2);
    try std.testing.expectEqual(event.ErrorKind.stream_malformed, acc2.failure.?.kind);
    try std.testing.expectEqual(@as(usize, 1), (try acc2.message()).tool_calls.len);

    var acc3 = event.Accumulator.init(gpa);
    defer acc3.deinit();
    try feedAll(gpa, &.{"{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":-1,\"id\":\"a\"}]}}]}"}, &acc3);
    try std.testing.expectEqual(event.ErrorKind.stream_malformed, acc3.failure.?.kind);
}

test "tool calls are capped; finish closes calls left open; [DONE] ends the stream" {
    const gpa = std.testing.allocator;
    var d = Decoder.init(gpa);
    defer d.deinit();
    var acc = event.Accumulator.init(gpa);
    defer acc.deinit();
    var buf: [128]u8 = undefined;
    for (0..max_tool_calls) |i| {
        const p = try std.fmt.bufPrint(&buf, "{{\"choices\":[{{\"delta\":{{\"tool_calls\":[{{\"index\":{d},\"id\":\"t\"}}]}}}}]}}", .{i});
        try d.feed(p, acc.sink());
    }
    try std.testing.expectEqual(null, acc.failure);
    try d.feed("{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":999,\"id\":\"t\"}]}}]}", acc.sink());
    try std.testing.expectEqual(event.ErrorKind.stream_malformed, acc.failure.?.kind);
    try d.feed(" [DONE]\n", acc.sink());
    try d.feed("{\"choices\":[{\"delta\":{\"content\":\"late\"}}]}", acc.sink());
    const Count = struct {
        ends: usize = 0,
        fn emit(ctx: *anyopaque, ev: event.Event) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (ev == .tool_call_end) self.ends += 1;
        }
    };
    var count: Count = .{};
    try d.finish(.{ .ctx = &count, .emitFn = Count.emit });
    try std.testing.expectEqual(@as(usize, max_tool_calls), count.ends);
    const m = try acc.message();
    try std.testing.expectEqual(@as(usize, max_tool_calls), m.tool_calls.len);
    try std.testing.expectEqualStrings("", m.text);
}

test "buildRequest: plain assistant text, skipped tool rows, no empty tools array" {
    const gpa = std.testing.allocator;
    const msgs = [_]chat.Message{
        .{ .role = .assistant, .text = "" },
        .{ .role = .tool },
        .{ .role = .assistant, .text = "ok", .tool_calls = &.{.{ .id = "a", .name = "read", .args_json = "{}" }} },
    };
    const body = try buildRequest(gpa, .{ .model = "m", .system = "", .messages = &msgs, .tools = &.{} });
    defer gpa.free(body);
    const v = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
    defer v.deinit();
    const m = v.value.object.get("messages").?.array.items;
    try std.testing.expectEqual(@as(usize, 1), m.len); // the empty assistant message is skipped
    try std.testing.expectEqualStrings("ok", m[0].object.get("content").?.string);
    try std.testing.expect(v.value.object.get("tools") == null);
    try std.testing.expectEqual(@as(i64, 16384), v.value.object.get("max_tokens").?.integer);
}

test "[DONE] without finish_reason synthesizes a finish; no [DONE] emits none" {
    const gpa = std.testing.allocator;
    {
        var acc = event.Accumulator.init(gpa);
        defer acc.deinit();
        try feedAll(gpa, &.{ "{\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}", "[DONE]" }, &acc);
        try std.testing.expectEqual(chat.FinishReason.stop, acc.finish.?);
    }
    {
        var acc = event.Accumulator.init(gpa);
        defer acc.deinit();
        try feedAll(gpa, &.{ "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\",\"function\":{\"name\":\"read\",\"arguments\":\"{}\"}}]}}]}", "[DONE]" }, &acc);
        try std.testing.expectEqual(chat.FinishReason.tool_calls, acc.finish.?);
        try std.testing.expectEqual(@as(usize, 1), (try acc.message()).tool_calls.len);
    }
    {
        var acc = event.Accumulator.init(gpa);
        defer acc.deinit();
        try feedAll(gpa, &.{ "{\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}", "{\"choices\":[{\"delta\":{},\"finish_reason\":\"length\"}]}", "[DONE]" }, &acc);
        try std.testing.expectEqual(chat.FinishReason.length, acc.finish.?);
    }
    {
        var acc = event.Accumulator.init(gpa);
        defer acc.deinit();
        try feedAll(gpa, &.{"{\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}"}, &acc);
        try std.testing.expectEqual(null, acc.finish);
    }
    for ([_][]const []const u8{
        &.{"[DONE]"},
        &.{ "{\"choices\":[],\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":0}}", "[DONE]" },
    }) |payloads| {
        var acc = event.Accumulator.init(gpa);
        defer acc.deinit();
        try feedAll(gpa, payloads, &acc);
        try std.testing.expectEqual(null, acc.finish);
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
    const m = v.value.object.get("messages").?.array.items;
    try std.testing.expectEqual(@as(usize, 4), m.len); // hi, tool_calls, tool, next
    try std.testing.expectEqualStrings("hi", m[0].object.get("content").?.string);
    try std.testing.expect(m[1].object.get("content").? == .null);
    try std.testing.expectEqualStrings("tool", m[2].object.get("role").?.string);
    try std.testing.expectEqualStrings("next", m[3].object.get("content").?.string);
}

test "C1 R14: a quota code or type in a stream's error is a 429 quota failure; only strings count" {
    const gpa = std.testing.allocator;
    var acc = event.Accumulator.init(gpa);
    defer acc.deinit();
    try feedAll(gpa, &.{"{\"error\":{\"message\":\"m\",\"code\":\"insufficient_quota\"}}"}, &acc);
    try std.testing.expect(acc.failure.?.quota);
    try std.testing.expectEqual(event.ErrorKind.http_status, acc.failure.?.kind);
    try std.testing.expectEqual(@as(u16, 429), acc.failure.?.status);
    try std.testing.expectEqualStrings("m", acc.failure.?.message);
    try feedAll(gpa, &.{"{\"error\":{\"message\":\"m\",\"type\":\"usage_limit_reached\"}}"}, &acc);
    try std.testing.expect(acc.failure.?.quota);
    try std.testing.expectEqual(@as(u16, 429), acc.failure.?.status);
    // A number or a list is no code; the payload is still a plain stream error, not malformed.
    try feedAll(gpa, &.{"{\"error\":{\"message\":\"m\",\"code\":429,\"type\":[\"insufficient_quota\"]}}"}, &acc);
    try std.testing.expect(!acc.failure.?.quota);
    try std.testing.expectEqual(event.ErrorKind.http_status, acc.failure.?.kind);
    try std.testing.expectEqual(@as(u16, 500), acc.failure.?.status);
    // A message that only mentions a code does not count.
    try feedAll(gpa, &.{"{\"error\":{\"message\":\"insufficient_quota\",\"code\":\"server_error\"}}"}, &acc);
    try std.testing.expect(!acc.failure.?.quota);
    try std.testing.expectEqual(@as(u16, 500), acc.failure.?.status);
}

test "fuzz: openai_chat_decode" {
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
            // C1 R14: a quota failure is always a 429.
            if (acc.failure) |f| if (f.quota) try std.testing.expectEqual(@as(u16, 429), f.status);
        }
    };
    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{
        "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"x\",\"function\":{\"name\":\"n\",\"arguments\":\"{\"}}]}}]}",
        "[DONE]",
        "{\"error\":{\"message\":\"m\",\"code\":\"insufficient_quota\"}}",
        "{\"error\":{\"message\":\"m\",\"code\":7,\"type\":[\"usage_limit_reached\"]}}",
    }) ++ @import("fuzz_corpus").openai_chat_decode.*) });
}
