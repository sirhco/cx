// Ported from vercel-labs/fx src/gateway/responses_protocol.zig (Apache-2.0).
//! OpenAI Responses API: request body builder and SSE payload decoder, for the `openai`
//! provider's reasoning models, the Codex backend (`chatgpt`) and GitHub Copilot.
//!
//! Requests are stateless (`store: false`): the whole history is sent every time, without
//! item ids or encrypted reasoning, so any history can go to any model.
const std = @import("std");
const shared = @import("../../shared/shared.zig");
const chat = shared.chat;
const event = @import("../event.zig");
const recovery = @import("../recovery.zig");
const sse = @import("../sse.zig");
const rawjson = @import("rawjson.zig");

pub const Options = struct {
    /// The ChatGPT Codex backend: it rejects `max_output_tokens`, and is asked for low
    /// verbosity and reasoning summaries, as fx does.
    codex: bool = false,
};

/// Builds the JSON body for POST /responses (streaming). Caller owns the result.
pub fn buildRequest(gpa: std.mem.Allocator, req: event.Request, opts: Options) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var js: std.json.Stringify = .{ .writer = &out.writer };
    try js.beginObject();
    try js.objectField("model");
    try js.write(req.model);
    try js.objectField("store");
    try js.write(false);
    try js.objectField("stream");
    try js.write(true);
    if (opts.codex) {
        try js.objectField("text");
        try js.write(.{ .verbosity = "low" });
        try js.objectField("reasoning");
        try js.write(.{ .summary = "auto" });
    } else {
        try js.objectField("max_output_tokens");
        try js.write(req.max_output_tokens);
    }
    try js.objectField("input");
    try js.beginArray();
    if (req.system.len > 0) try writeText(&js, "developer", "input_text", req.system);
    for (req.messages) |m| switch (m.role) {
        // Never send empty or blank content (chat.sendable).
        .user => if (chat.sendable(m)) try writeText(&js, "user", "input_text", m.text),
        .assistant => {
            if (!chat.isBlank(m.text)) try writeText(&js, "assistant", "output_text", m.text);
            for (m.tool_calls) |c| {
                try js.beginObject();
                try js.objectField("type");
                try js.write("function_call");
                try js.objectField("call_id");
                try js.write(c.id);
                try js.objectField("name");
                try js.write(c.name);
                try js.objectField("arguments");
                try js.write(c.args_json); // a JSON string in this protocol
                try js.endObject();
            }
        },
        .tool => {
            const r = m.tool_result orelse continue;
            try js.beginObject();
            try js.objectField("type");
            try js.write("function_call_output");
            try js.objectField("call_id");
            try js.write(r.call_id);
            try js.objectField("output");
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
            try js.objectField("name");
            try js.write(t.name);
            try js.objectField("description");
            try js.write(t.description);
            try js.objectField("parameters");
            try rawjson.writeObjectOrEmpty(gpa, &js, t.schema_json);
            try js.objectField("strict");
            try js.write(false);
            try js.endObject();
        }
        try js.endArray();
        try js.objectField("tool_choice");
        try js.write("auto");
        try js.objectField("parallel_tool_calls");
        try js.write(true);
    }
    try js.endObject();
    return out.toOwnedSlice();
}

fn writeText(js: *std.json.Stringify, role: []const u8, part: []const u8, text: []const u8) !void {
    try js.write(.{ .role = role, .content = .{.{ .type = part, .text = text }} });
}

/// `code` is a number from some proxies; `type` says the same less exactly.
const Err = struct { code: ?std.json.Value = null, type: ?[]const u8 = null, message: ?[]const u8 = null };
/// Fields whose shape differs between item types stay `Value`, so an item cx does not
/// know never makes the whole payload malformed.
const Item = struct {
    type: []const u8 = "",
    id: ?std.json.Value = null,
    call_id: ?[]const u8 = null,
    name: ?[]const u8 = null,
    arguments: ?std.json.Value = null,
    content: ?std.json.Value = null,
};
const Wire = struct {
    type: []const u8 = "",
    output_index: ?u32 = null,
    item_id: ?std.json.Value = null,
    delta: ?std.json.Value = null,
    arguments: ?std.json.Value = null,
    item: ?Item = null,
    response: ?struct {
        status: ?[]const u8 = null,
        output: ?[]const Item = null,
        incomplete_details: ?struct { reason: ?[]const u8 = null } = null,
        @"error": ?Err = null,
        usage: ?struct {
            input_tokens: ?u64 = null,
            output_tokens: ?u64 = null,
            input_tokens_details: ?struct { cached_tokens: ?u64 = null } = null,
        } = null,
    } = null,
    // A top-level `error` event carries its fields here or under `error`.
    code: ?std.json.Value = null,
    message: ?[]const u8 = null,
    @"error": ?Err = null,
};

/// Most output items one response may open; more is treated as a malformed stream.
pub const max_output_items = 1024;

/// What was sent for one output item.
const Seen = struct {
    /// A function call that was started and not yet ended.
    open: bool = false,
    /// Argument or text bytes already forwarded.
    sent: usize = 0,
    /// Hash of a function call's `call_id`.
    id: u64 = 0,
    /// Hash of its item's `id`, when it was opened with one.
    item: ?u64 = null,
    /// Hash of the argument bytes forwarded, however they were split.
    content: std.hash.Wyhash = .init(0),
    /// An argument event named an item cx does not know, so only its index says the
    /// arguments are this call's. Cleared when the finished item has the same ones.
    doubt: bool = false,
};

/// Turns Responses SSE `data:` payloads into `event.Event`s. Payload bytes are
/// untrusted: output indexes are only used as map keys, never to index memory.
pub const Decoder = struct {
    gpa: std.mem.Allocator,
    /// Per-payload parse scratch, reset on every `feed`.
    arena: std.heap.ArenaAllocator,
    calls: std.AutoArrayHashMapUnmanaged(u32, Seen) = .empty,
    texts: std.AutoArrayHashMapUnmanaged(u32, Seen) = .empty,
    /// Set by a terminal event or a failure; later payloads are ignored.
    done: bool = false,
    saw_text: bool = false,
    saw_reasoning: bool = false,
    /// A text delta came without `output_index`, so a completed message cannot be matched
    /// with the text already sent.
    unplaced_text: bool = false,

    pub fn init(gpa: std.mem.Allocator) Decoder {
        return .{ .gpa = gpa, .arena = .init(gpa) };
    }
    pub fn deinit(self: *Decoder) void {
        self.calls.deinit(self.gpa);
        self.texts.deinit(self.gpa);
        self.arena.deinit();
    }

    pub fn feed(self: *Decoder, payload: []const u8, sink: event.Sink) !void {
        if (self.done) return;
        // Some proxies end the stream the Chat Completions way.
        if (std.mem.eql(u8, std.mem.trim(u8, payload, " \t\r\n"), "[DONE]")) return;
        _ = self.arena.reset(.retain_capacity);
        const w = std.json.parseFromSliceLeaky(Wire, self.arena.allocator(), payload, .{ .ignore_unknown_fields = true }) catch
            return self.malformed(sink, "malformed responses event");
        const index = w.output_index orelse 0;
        if (is(w.type, "response.output_text.delta") or is(w.type, "response.refusal.delta")) {
            const t = string(w.delta) orelse return;
            const seen = (try self.slot(&self.texts, index, sink)) orelse return;
            if (w.output_index == null) self.unplaced_text = true;
            try self.text(seen, t, sink);
        } else if (is(w.type, "response.reasoning_summary_text.delta") or is(w.type, "response.reasoning_text.delta")) {
            const t = string(w.delta) orelse return;
            if (t.len == 0) return;
            self.saw_reasoning = true;
            try sink.emit(.{ .reasoning_delta = t });
        } else if (is(w.type, "response.reasoning_summary_part.done")) {
            if (self.saw_reasoning) try sink.emit(.{ .reasoning_delta = "\n\n" });
        } else if (is(w.type, "response.output_item.added")) {
            const item = w.item orelse return;
            if (!is(item.type, "function_call")) return;
            const call = (try self.startCall(index, item, sink)) orelse return;
            try self.args(index, call, string(item.arguments) orelse "", sink);
        } else if (is(w.type, "response.function_call_arguments.delta")) {
            const at = (try self.route(w.output_index, string(w.item_id), sink)) orelse return;
            const call = self.calls.getPtr(at).?;
            if (!call.open) return self.malformed(sink, "responses stream reused a finished tool call");
            try self.args(at, call, string(w.delta) orelse "", sink);
        } else if (is(w.type, "response.function_call_arguments.done")) {
            const at = (try self.route(w.output_index, string(w.item_id), sink)) orelse return;
            const call = self.calls.getPtr(at).?;
            if (call.open) _ = try self.settleArgs(at, call, string(w.arguments) orelse "", sink);
        } else if (is(w.type, "response.output_item.done")) {
            const item = w.item orelse return;
            // Without an index a message cannot be matched with the text already sent. Limit:
            // a server that sends only finished items, without indexes, gets just its first
            // message through.
            if (w.output_index == null and self.saw_text and is(item.type, "message")) return;
            try self.finishItem(w.output_index, item, sink);
        } else if (is(w.type, "response.completed") or is(w.type, "response.done") or is(w.type, "response.incomplete") or is(w.type, "response.failed")) {
            try self.terminal(w, sink);
        } else if (is(w.type, "error")) {
            const e = w.@"error" orelse Err{};
            try self.fail(.{ .code = w.code orelse e.code, .type = e.type, .message = w.message orelse e.message }, sink);
        }
    }

    /// The entry for `index`, created on first use. Null after reporting a malformed stream.
    fn slot(self: *Decoder, map: *std.AutoArrayHashMapUnmanaged(u32, Seen), index: u32, sink: event.Sink) !?*Seen {
        const gop = try map.getOrPut(self.gpa, index);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{};
            if (map.count() > max_output_items) {
                try self.malformed(sink, "responses stream opened too many output items");
                return null;
            }
        }
        return gop.value_ptr;
    }

    fn text(self: *Decoder, seen: *Seen, t: []const u8, sink: event.Sink) !void {
        if (t.len == 0) return;
        seen.sent += t.len;
        self.saw_text = true;
        try sink.emit(.{ .text_delta = t });
    }

    fn startCall(self: *Decoder, index: u32, item: Item, sink: event.Sink) !?*Seen {
        if (self.calls.contains(index)) {
            try self.malformed(sink, "responses stream reopened a tool call");
            return null;
        }
        // An empty id replayed in the next request makes the API reject it.
        const id = item.call_id orelse "";
        if (id.len == 0) {
            try self.malformed(sink, "responses tool call has no call_id");
            return null;
        }
        // Calls are matched by id, so arguments could reach the wrong one's tool.
        if (self.findCall(id) != null) {
            try self.malformed(sink, "responses stream reused a tool call's call_id");
            return null;
        }
        const item_id = itemHash(string(item.id));
        if (item_id) |h| if (self.findItem(h) != null) {
            try self.malformed(sink, "responses stream reused a tool call's item id");
            return null;
        };
        const call = (try self.slot(&self.calls, index, sink)) orelse return null;
        call.open = true;
        call.id = std.hash.Wyhash.hash(0, id);
        call.item = item_id;
        try sink.emit(.{ .tool_call_start = .{ .index = index, .id = id, .name = item.name orelse "" } });
        return call;
    }

    /// The index of the call an argument event is for. Its labels must not name two calls,
    /// and one of them must name a call. Null after reporting a malformed stream.
    fn route(self: *Decoder, output_index: ?u32, item_id: ?[]const u8, sink: event.Sink) !?u32 {
        const item = itemHash(item_id);
        const named: ?u32 = if (item) |h| self.findItem(h) else null;
        const index = output_index orelse named orelse {
            try self.malformed(sink, "responses stream sent arguments without saying for which tool call");
            return null;
        };
        const call = self.calls.getPtr(index) orelse {
            try self.malformed(sink, "responses stream sent arguments for an unknown tool call");
            return null;
        };
        if (named) |n| if (n != index) {
            try self.malformed(sink, "responses stream sent arguments labelled for two tool calls");
            return null;
        };
        // Not malformed yet: GitHub Copilot sends a new item id with every event.
        if (item != null and named == null) call.doubt = true;
        return index;
    }

    fn findItem(self: *Decoder, item: u64) ?u32 {
        for (self.calls.keys(), self.calls.values()) |index, c| if (c.item == item) return index;
        return null;
    }

    fn args(_: *Decoder, index: u32, call: *Seen, fragment: []const u8, sink: event.Sink) !void {
        if (fragment.len == 0) return;
        call.sent += fragment.len;
        call.content.update(fragment);
        try sink.emit(.{ .tool_call_delta = .{ .index = index, .args_fragment = fragment } });
    }

    /// Reconciles the complete arguments with the fragments already sent: all of them when
    /// none were, else both must be the same bytes. False after reporting a malformed stream.
    fn settleArgs(self: *Decoder, index: u32, call: *Seen, full: []const u8, sink: event.Sink) !bool {
        if (call.sent == 0) {
            try self.args(index, call, full, sink);
        } else if (full.len != 0 and (full.len != call.sent or std.hash.Wyhash.hash(0, full) != call.content.final())) {
            try self.malformed(sink, "responses tool call arguments do not match their fragments");
            return false;
        }
        return true;
    }

    /// The index of the call with `call_id`: the final list and some servers do not repeat
    /// the index a call was opened with.
    fn findCall(self: *Decoder, call_id: []const u8) ?u32 {
        const id = std.hash.Wyhash.hash(0, call_id);
        for (self.calls.keys(), self.calls.values()) |index, c| if (c.id == id) return index;
        return null;
    }

    /// A completed output item. Servers that stream no deltas send everything here.
    fn finishItem(self: *Decoder, at: ?u32, item: Item, sink: event.Sink) !void {
        if (is(item.type, "function_call")) {
            const index = self.findCall(item.call_id orelse "") orelse if (item.call_id == null)
                (try self.route(at, string(item.id), sink)) orelse return
            else
                at orelse 0;
            const call = self.calls.getPtr(index) orelse (try self.startCall(index, item, sink)) orelse return;
            // Another call's arguments must never reach this one's tool.
            if (item.call_id) |id| if (call.id != std.hash.Wyhash.hash(0, id))
                return self.malformed(sink, "responses stream finished a different tool call than it opened");
            if (!call.open) return;
            // Left open without complete arguments: the final list may bring them, and
            // `terminal` decides. An empty string means the call has none, unless fragments
            // came before it: then it says nothing about them.
            const full = string(item.arguments) orelse return;
            if (full.len == 0 and call.sent > 0) return;
            if (!try self.settleArgs(index, call, full, sink)) return;
            if (item.call_id != null) call.doubt = false;
            if (call.doubt) return;
            call.open = false;
            try sink.emit(.{ .tool_call_end = .{ .index = index } });
        } else if (is(item.type, "message")) {
            if (self.unplaced_text) return;
            const seen = (try self.slot(&self.texts, at orelse 0, sink)) orelse return;
            if (seen.sent > 0) return;
            const parts = item.content orelse return;
            if (parts != .array) return;
            for (parts.array.items) |p| {
                if (p != .object) continue;
                const t = string(p.object.get("text")) orelse string(p.object.get("refusal")) orelse continue;
                try self.text(seen, t, sink);
            }
        }
    }

    fn terminal(self: *Decoder, w: Wire, sink: event.Sink) !void {
        const r = w.response orelse return self.malformed(sink, "responses stream ended without a response");
        const status = r.status orelse if (is(w.type, "response.incomplete")) "incomplete" else "completed";
        if (r.usage) |u| try sink.emit(.{ .usage = .{
            .input_tokens = u.input_tokens orelse 0,
            .output_tokens = u.output_tokens orelse 0,
            .cache_read_tokens = if (u.input_tokens_details) |d| d.cached_tokens orelse 0 else 0,
        } });
        const incomplete = is(status, "incomplete");
        if (is(w.type, "response.failed") or r.@"error" != null or (!incomplete and !is(status, "completed"))) return self.fail(r.@"error" orelse .{}, sink);
        // The final list repeats what was streamed, and may hold what was not. It may also
        // leave items out, so its positions do not match earlier indexes: calls are matched
        // by `call_id`, and text counts only when none was streamed.
        const had_text = self.saw_text;
        var free: u32 = 0;
        for (r.output orelse &.{}, 0..) |item, i| {
            if (i >= max_output_items) return self.malformed(sink, "responses stream opened too many output items");
            if (had_text and is(item.type, "message")) continue;
            while (self.calls.contains(free) or self.texts.contains(free)) free += 1;
            try self.finishItem(free, item, sink);
            if (self.done) return;
        }
        for (self.calls.values()) |call| if (call.open and call.doubt)
            return self.malformed(sink, "responses stream sent arguments for an unknown item");
        // Better to fail the turn than to run a call with made-up empty arguments.
        if (!incomplete) for (self.calls.values()) |call| if (call.open and call.sent == 0)
            return self.malformed(sink, "responses stream ended without a tool call's arguments");
        try self.closeOpen(sink);
        self.done = true;
        const reason = if (r.incomplete_details) |d| d.reason orelse "" else "";
        try sink.emit(.{ .finish = if (!incomplete)
            (if (self.calls.count() > 0) .tool_calls else .stop)
        else if (is(reason, "max_output_tokens"))
            .length
        else if (is(reason, "content_filter"))
            .content_filter
        else
            .other });
    }

    fn closeOpen(self: *Decoder, sink: event.Sink) !void {
        for (self.calls.keys(), self.calls.values()) |index, *call| if (call.open) {
            call.open = false;
            try sink.emit(.{ .tool_call_end = .{ .index = index } });
        };
    }

    fn fail(self: *Decoder, e: Err, sink: event.Sink) !void {
        self.done = true;
        const code = string(e.code) orelse "";
        const message = e.message orelse if (code.len > 0) code else "the provider reported an error without a message";
        // The type counts when the code is missing or unknown.
        const known = if (statusOf(code) != null) code else e.type orelse "";
        // `recovery.classifyStatus` finds an overflow by its wording, not by code.
        const overflow = is(known, "context_length_exceeded");
        try sink.emit(.{ .failure = .{
            .kind = .http_status,
            .status = statusOf(known) orelse 500,
            .message = if (overflow) "the input exceeds the context window of this model" else message,
        } });
    }

    fn malformed(self: *Decoder, sink: event.Sink, message: []const u8) !void {
        self.done = true;
        return sink.emit(.{ .failure = .{ .kind = .stream_malformed, .message = message } });
    }

    /// A stream without a terminal event is truncated: no finish is emitted, so the
    /// gateway retries it. Only the open tool calls are closed.
    pub fn finish(self: *Decoder, sink: event.Sink) !void {
        try self.closeOpen(sink);
    }
};

/// The HTTP status a mid-stream error code stands for: what a retry can fix is 429 or
/// 5xx, what it cannot is 400. Null for a code cx does not know.
fn statusOf(code: []const u8) ?u16 {
    for ([_][]const u8{ "rate_limit_exceeded", "rate_limit_error", "slow_down" }) |c| if (is(code, c)) return 429;
    for (recovery.quota_codes ++ [_][]const u8{ "context_length_exceeded", "invalid_prompt", "invalid_request_error" }) |c| if (is(code, c)) return 400;
    return null;
}

fn is(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// Hash of an item id; null without one.
fn itemHash(id: ?[]const u8) ?u64 {
    const s = id orelse return null;
    return if (s.len == 0) null else std.hash.Wyhash.hash(0, s);
}

fn string(v: ?std.json.Value) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .string) x.string else null;
}

// ---------------------------------------------------------------- tests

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

fn feedAll(gpa: std.mem.Allocator, payloads: []const []const u8, acc: *event.Accumulator) !void {
    var d = Decoder.init(gpa);
    defer d.deinit();
    for (payloads) |p| try d.feed(p, acc.sink());
    try d.finish(acc.sink());
}

test "buildRequest shapes developer, user, assistant, call and output items" {
    const gpa = std.testing.allocator;
    const msgs = [_]chat.Message{
        .{ .role = .user, .text = "hi" },
        .{ .role = .assistant, .text = " " }, // blank: never sent
        .{ .role = .assistant, .text = "ok", .tool_calls = &.{.{ .id = "c1", .name = "read", .args_json = "{\"path\":\"x\"}" }} },
        .{ .role = .tool, .tool_result = .{ .call_id = "c1", .name = "read", .content = "A" } },
    };
    const body = try buildRequest(gpa, .{ .model = "gpt-5.5", .system = "sys", .messages = &msgs, .tools = &.{.{ .name = "read", .description = "R", .schema_json = "{\"type\":\"object\"}" }}, .max_output_tokens = 9 }, .{});
    defer gpa.free(body);
    const v = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
    defer v.deinit();
    const o = v.value.object;
    try std.testing.expectEqual(false, o.get("store").?.bool);
    try std.testing.expectEqual(true, o.get("stream").?.bool);
    try std.testing.expectEqual(@as(i64, 9), o.get("max_output_tokens").?.integer);
    try std.testing.expect(o.get("reasoning") == null);
    const in = o.get("input").?.array.items;
    try std.testing.expectEqual(@as(usize, 5), in.len);
    try std.testing.expectEqualStrings("developer", in[0].object.get("role").?.string);
    try std.testing.expectEqualStrings("input_text", in[1].object.get("content").?.array.items[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("output_text", in[2].object.get("content").?.array.items[0].object.get("type").?.string);
    try std.testing.expectEqualStrings("function_call", in[3].object.get("type").?.string);
    try std.testing.expectEqualStrings("{\"path\":\"x\"}", in[3].object.get("arguments").?.string);
    try std.testing.expectEqualStrings("c1", in[4].object.get("call_id").?.string);
    try std.testing.expectEqualStrings("A", in[4].object.get("output").?.string);
    const tool = o.get("tools").?.array.items[0].object;
    try std.testing.expectEqualStrings("read", tool.get("name").?.string);
    try std.testing.expectEqualStrings("object", tool.get("parameters").?.object.get("type").?.string);
}

test "the codex body leaves out max_output_tokens and asks for reasoning summaries" {
    const gpa = std.testing.allocator;
    const body = try buildRequest(gpa, .{ .model = "m", .system = "", .messages = &.{.{ .role = .user, .text = "hi" }}, .tools = &.{} }, .{ .codex = true });
    defer gpa.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "max_output_tokens") == null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"reasoning\":{\"summary\":\"auto\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"text\":{\"verbosity\":\"low\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "tools") == null);
}

test "decodes the recorded text and tool_call streams" {
    const gpa = std.testing.allocator;
    const fixtures = @import("fixtures");
    {
        var acc = event.Accumulator.init(gpa);
        defer acc.deinit();
        try decodeAll(gpa, fixtures.openai_responses_text, &acc);
        // Deltas, output_text.done, output_item.done and the final list all repeat it.
        try std.testing.expectEqualStrings("ok", (try acc.message()).text);
        try std.testing.expectEqual(chat.FinishReason.stop, acc.finish.?);
        try std.testing.expectEqual(@as(u64, 36), acc.usage.input_tokens);
        try std.testing.expectEqual(@as(u64, 24), acc.usage.cache_read_tokens);
        try std.testing.expectEqual(@as(u64, 2), acc.usage.output_tokens);
    }
    var acc = event.Accumulator.init(gpa);
    defer acc.deinit();
    try decodeAll(gpa, fixtures.openai_responses_tool_call, &acc);
    const m = try acc.message();
    try std.testing.expectEqual(@as(usize, 1), m.tool_calls.len);
    try std.testing.expectEqualStrings("call_jwjijtgk", m.tool_calls[0].id);
    try std.testing.expectEqualStrings("read_file", m.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"path\":\"/path/to/your/note.txt\"}", m.tool_calls[0].args_json);
    try std.testing.expectEqual(chat.FinishReason.tool_calls, acc.finish.?);
}

test "items that arrive only complete are decoded once" {
    const gpa = std.testing.allocator;
    const call = "{\"type\":\"function_call\",\"call_id\":\"c\",\"name\":\"n\",\"arguments\":\"{}\"}";
    const msg = "{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"hey\"}]}";
    for ([_][]const []const u8{
        &.{"{\"type\":\"response.completed\",\"response\":{\"output\":[" ++ msg ++ "," ++ call ++ "]}}"},
        &.{
            "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":" ++ msg ++ "}",
            "{\"type\":\"response.output_item.done\",\"output_index\":4,\"item\":" ++ call ++ "}",
            "{\"type\":\"response.completed\",\"response\":{\"output\":[" ++ msg ++ "," ++ call ++ "]}}",
        },
    }) |payloads| {
        var acc = event.Accumulator.init(gpa);
        defer acc.deinit();
        try feedAll(gpa, payloads, &acc);
        const m = try acc.message();
        try std.testing.expectEqualStrings("hey", m.text);
        try std.testing.expectEqual(@as(usize, 1), m.tool_calls.len);
        try std.testing.expectEqual(chat.FinishReason.tool_calls, acc.finish.?);
    }
}

test "the final list supplies what was not streamed, and nothing twice" {
    const gpa = std.testing.allocator;
    const msg = "{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"hey\"}]}";
    const call = "{\"type\":\"function_call\",\"call_id\":\"c\",\"name\":\"n\",\"arguments\":\"{\\\"a\\\":1}\"}";
    const end = "{\"type\":\"response.completed\",\"response\":{\"output\":[" ++ msg ++ "," ++ call ++ "]}}";
    for ([_][]const []const u8{
        &.{ "{\"type\":\"response.reasoning_text.delta\",\"delta\":\"hm\"}", end },
        &.{ "{\"type\":\"response.output_text.delta\",\"output_index\":2,\"delta\":\"hey\"}", end },
        &.{ "{\"type\":\"response.output_item.added\",\"output_index\":7,\"item\":{\"type\":\"function_call\",\"call_id\":\"c\",\"name\":\"n\"}}", end },
        &.{ "{\"type\":\"response.output_text.delta\",\"delta\":\"hey\"}", "{\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":" ++ msg ++ "}", end },
        &.{ "{\"type\":\"response.output_text.delta\",\"output_index\":1,\"delta\":\"hey\"}", "{\"type\":\"response.output_item.done\",\"item\":" ++ msg ++ "}", end },
    }) |payloads| {
        var acc = event.Accumulator.init(gpa);
        defer acc.deinit();
        try feedAll(gpa, payloads, &acc);
        try std.testing.expectEqual(null, acc.failure);
        const m = try acc.message();
        try std.testing.expectEqualStrings("hey", m.text);
        try std.testing.expectEqual(@as(usize, 1), m.tool_calls.len);
        try std.testing.expectEqualStrings("{\"a\":1}", m.tool_calls[0].args_json);
        try std.testing.expectEqual(chat.FinishReason.tool_calls, acc.finish.?);
    }
}

test "reasoning, refusals, unknown items, and incomplete endings" {
    const gpa = std.testing.allocator;
    var acc = event.Accumulator.init(gpa);
    defer acc.deinit();
    try feedAll(gpa, &.{
        "{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"tool_search_call\",\"arguments\":{\"q\":1},\"content\":7}}",
        "{\"type\":\"response.reasoning_summary_text.delta\",\"delta\":\"think\"}",
        "{\"type\":\"response.reasoning_summary_part.done\"}",
        "{\"type\":\"response.refusal.delta\",\"output_index\":1,\"delta\":\"no\"}",
        "{\"type\":\"response.incomplete\",\"response\":{\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"max_output_tokens\"}}}",
        "{\"type\":\"response.output_text.delta\",\"delta\":\"ignored after the end\"}",
    }, &acc);
    const m = try acc.message();
    try std.testing.expectEqualStrings("think\n\n", m.reasoning);
    try std.testing.expectEqualStrings("no", m.text);
    try std.testing.expectEqual(chat.FinishReason.length, acc.finish.?);
}

test "errors map to retryable and terminal statuses" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { wire: []const u8, status: u16, text: []const u8 }{
        .{ .wire = "{\"type\":\"error\",\"code\":\"rate_limit_exceeded\",\"message\":\"slow\"}", .status = 429, .text = "slow" },
        .{ .wire = "{\"type\":\"error\",\"error\":{\"code\":\"insufficient_quota\",\"message\":\"pay\"}}", .status = 400, .text = "pay" },
        .{ .wire = "{\"type\":\"response.failed\",\"response\":{\"status\":\"failed\",\"error\":{\"code\":\"server_error\",\"message\":\"oops\"}}}", .status = 500, .text = "oops" },
        .{ .wire = "{\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"big\"}}}", .status = 400, .text = "the input exceeds the context window of this model" },
        .{ .wire = "{\"type\":\"response.failed\",\"response\":{\"error\":{\"type\":\"usage_limit_reached\",\"message\":\"later\"}}}", .status = 400, .text = "later" },
        .{ .wire = "{\"type\":\"error\",\"error\":{\"type\":\"context_length_exceeded\",\"code\":\"x\",\"message\":\"big\"}}", .status = 400, .text = "the input exceeds the context window of this model" },
        .{ .wire = "{\"type\":\"response.failed\",\"response\":{\"status\":\"completed\",\"error\":{\"code\":\"rate_limit_exceeded\",\"message\":\"slow\"}}}", .status = 429, .text = "slow" },
        .{ .wire = "{\"type\":\"response.failed\",\"response\":{\"status\":\"incomplete\"}}", .status = 500, .text = "the provider reported an error without a message" },
        .{ .wire = "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"error\":{\"message\":\"oops\"}}}", .status = 500, .text = "oops" },
        .{ .wire = "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"code\":null,\"message\":\"bad\"}}", .status = 400, .text = "bad" },
        .{ .wire = "{\"type\":\"error\",\"error\":{\"code\":503,\"message\":\"busy\"}}", .status = 500, .text = "busy" },
        .{ .wire = "{\"type\":\"error\"}", .status = 500, .text = "the provider reported an error without a message" },
    };
    for (cases) |c| {
        var acc = event.Accumulator.init(gpa);
        defer acc.deinit();
        try feedAll(gpa, &.{c.wire}, &acc);
        try std.testing.expectEqual(event.ErrorKind.http_status, acc.failure.?.kind);
        try std.testing.expectEqual(c.status, acc.failure.?.status);
        try std.testing.expectEqualStrings(c.text, acc.failure.?.message);
        try std.testing.expectEqual(null, acc.finish);
    }
}

test "malformed streams fail, and a truncated one has no finish" {
    const gpa = std.testing.allocator;
    const added = "{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"c\",\"name\":\"n\"}}";
    const delta = "{\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"delta\":\"{}\"}";
    for ([_][]const []const u8{
        &.{"{"},
        &.{"{\"type\":7}"},
        &.{delta},
        &.{ added, added },
        &.{ added, delta, "{\"type\":\"response.function_call_arguments.done\",\"output_index\":0,\"arguments\":\"{\\\"a\\\":1}\"}" },
        &.{"{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"name\":\"n\"}}"},
        &.{"{\"type\":\"response.completed\"}"},
        &.{ added, "{\"type\":\"response.completed\",\"response\":{}}" },
        &.{ added, "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"other\",\"name\":\"shell\",\"arguments\":\"{}\"}}" },
    }) |payloads| {
        var acc = event.Accumulator.init(gpa);
        defer acc.deinit();
        try feedAll(gpa, payloads, &acc);
        try std.testing.expectEqual(event.ErrorKind.stream_malformed, acc.failure.?.kind);
    }
    var acc = event.Accumulator.init(gpa);
    defer acc.deinit();
    try feedAll(gpa, &.{ added, delta }, &acc);
    try std.testing.expectEqual(null, acc.finish);
    try std.testing.expectEqual(null, acc.failure);
}

test "a call whose arguments never came as a string is not run with empty ones" {
    const gpa = std.testing.allocator;
    const head = "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"c\",\"name\":\"n\"";
    const end = "{\"type\":\"response.completed\",\"response\":{}}";
    for ([_][]const []const u8{
        &.{ head ++ "}}", end },
        &.{ head ++ ",\"arguments\":{\"a\":1}}}", end },
        &.{"{\"type\":\"response.completed\",\"response\":{\"output\":[{\"type\":\"function_call\",\"call_id\":\"c\",\"name\":\"n\"}]}}"},
    }) |payloads| {
        var acc = event.Accumulator.init(gpa);
        defer acc.deinit();
        try feedAll(gpa, payloads, &acc);
        try std.testing.expectEqual(event.ErrorKind.stream_malformed, acc.failure.?.kind);
        try std.testing.expectEqual(null, acc.finish);
    }
    // The final list may still bring them, and an empty string means there are none.
    for ([_]struct { wire: []const []const u8, args: []const u8 }{
        .{ .wire = &.{ head ++ "}}", "{\"type\":\"response.completed\",\"response\":{\"output\":[{\"type\":\"function_call\",\"call_id\":\"c\",\"name\":\"n\",\"arguments\":\"[1]\"}]}}" }, .args = "[1]" },
        .{ .wire = &.{ head ++ ",\"arguments\":\"\"}}", end }, .args = "{}" },
    }) |c| {
        var acc = event.Accumulator.init(gpa);
        defer acc.deinit();
        try feedAll(gpa, c.wire, &acc);
        try std.testing.expectEqual(null, acc.failure);
        try std.testing.expectEqualStrings(c.args, (try acc.message()).tool_calls[0].args_json);
    }
}

test "two calls may not share a call_id" {
    const gpa = std.testing.allocator;
    var acc = event.Accumulator.init(gpa);
    defer acc.deinit();
    // Calls are matched by id: the second one's arguments would reach the first one's tool.
    try feedAll(gpa, &.{
        "{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"c\",\"name\":\"read\"}}",
        "{\"type\":\"response.output_item.added\",\"output_index\":1,\"item\":{\"type\":\"function_call\",\"call_id\":\"c\",\"name\":\"shell\"}}",
        "{\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":{\"type\":\"function_call\",\"call_id\":\"c\",\"name\":\"shell\",\"arguments\":\"{}\"}}",
    }, &acc);
    try std.testing.expectEqual(event.ErrorKind.stream_malformed, acc.failure.?.kind);
    try std.testing.expectEqualStrings("{}", (try acc.message()).tool_calls[0].args_json); // none were sent
    try std.testing.expectEqual(@as(usize, 1), (try acc.message()).tool_calls.len);
}

test "output items are capped, streamed or in the final list" {
    const gpa = std.testing.allocator;
    const call = "{{\"type\":\"function_call\",\"call_id\":\"c{d}\",\"name\":\"n\",\"arguments\":\"{{}}\"}}";
    for ([_]usize{ max_output_items, max_output_items + 1 }) |n| {
        var d = Decoder.init(gpa);
        defer d.deinit();
        var streamed = event.Accumulator.init(gpa);
        defer streamed.deinit();
        var list: std.Io.Writer.Allocating = .init(gpa);
        defer list.deinit();
        try list.writer.writeAll("{\"type\":\"response.completed\",\"response\":{\"output\":[");
        var buf: [256]u8 = undefined;
        for (0..n) |i| {
            try d.feed(try std.fmt.bufPrint(&buf, "{{\"type\":\"response.output_item.done\",\"output_index\":{d},\"item\":" ++ call ++ "}}", .{ i, i }), streamed.sink());
            if (i > 0) try list.writer.writeByte(',');
            try list.writer.print(call, .{i});
        }
        try list.writer.writeAll("]}}");
        var listed = event.Accumulator.init(gpa);
        defer listed.deinit();
        try feedAll(gpa, &.{list.written()}, &listed);
        for ([_]*event.Accumulator{ &streamed, &listed }) |acc| {
            try std.testing.expectEqual(@as(usize, max_output_items), (try acc.message()).tool_calls.len);
            if (n > max_output_items)
                try std.testing.expectEqual(event.ErrorKind.stream_malformed, acc.failure.?.kind)
            else
                try std.testing.expectEqual(null, acc.failure);
        }
    }
}

/// Two open calls, `a`/`read` at index 0 and `b`/`shell` at index 1, for the routing tests.
const two_calls = [_][]const u8{
    "{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"id\":\"fa\",\"call_id\":\"a\",\"name\":\"read\"}}",
    "{\"type\":\"response.output_item.added\",\"output_index\":1,\"item\":{\"type\":\"function_call\",\"id\":\"fb\",\"call_id\":\"b\",\"name\":\"shell\"}}",
};
const two_done = [_][]const u8{
    "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"id\":\"fa\",\"call_id\":\"a\",\"name\":\"read\",\"arguments\":\"[1,2]\"}}",
    "{\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":{\"type\":\"function_call\",\"id\":\"fb\",\"call_id\":\"b\",\"name\":\"shell\",\"arguments\":\"[3,4]\"}}",
};
const completed = "{\"type\":\"response.completed\",\"response\":{}}";

/// An arguments delta labelled with `labels`, JSON fields that end in a comma.
fn argsDelta(comptime labels: []const u8, comptime fragment: []const u8) []const u8 {
    return "{\"type\":\"response.function_call_arguments.delta\"," ++ labels ++ "\"delta\":\"" ++ fragment ++ "\"}";
}

test "an argument event that could be another call's is malformed" {
    const gpa = std.testing.allocator;
    const at0 = "\"output_index\":0,";
    const at1 = "\"output_index\":1,";
    const fa = "\"item_id\":\"fa\",";
    const fb = "\"item_id\":\"fb\",";
    const new = "\"item_id\":\"new\",";
    for ([_][]const []const u8{
        // Indexes swapped, with and without the complete arguments after them.
        &(two_calls ++ .{ argsDelta(at1 ++ fa, "[1,2]"), argsDelta(at0 ++ fb, "[3,4]") } ++ two_done ++ .{completed}),
        &(two_calls ++ .{ argsDelta(at1 ++ fa, "[1,2]"), argsDelta(at0 ++ fb, "[3,4]"), completed }),
        // Swapped without ids: only the content tells, at the same length.
        &(two_calls ++ .{ argsDelta(at1, "[1,2]"), argsDelta(at0, "[3,4]") } ++ two_done ++ .{completed}),
        // Nothing names the call.
        &(two_calls ++ .{argsDelta("", "[3,4]")} ++ two_done ++ .{completed}),
        &(two_calls ++ .{argsDelta(new, "[3,4]")} ++ two_done ++ .{completed}),
        &(two_calls ++ .{"{\"type\":\"response.function_call_arguments.done\",\"arguments\":\"[3,4]\"}"} ++ two_done ++ .{completed}),
        &(two_calls ++ .{"{\"type\":\"response.output_item.done\",\"item\":{\"type\":\"function_call\",\"arguments\":\"[3,4]\"}}"} ++ two_done ++ .{completed}),
        // An id of no known call, and nothing later that confirms the index.
        &(two_calls ++ .{ argsDelta(at0 ++ new, "[3,4]"), argsDelta(at1 ++ new, "[1,2]"), completed }),
        // Two items with one id.
        &.{ two_calls[0], "{\"type\":\"response.output_item.added\",\"output_index\":1,\"item\":{\"type\":\"function_call\",\"id\":\"fa\",\"call_id\":\"b\",\"name\":\"shell\"}}" },
    }, 0..) |payloads, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var acc = event.Accumulator.init(gpa);
        defer acc.deinit();
        try feedAll(gpa, payloads, &acc);
        try std.testing.expectEqual(null, acc.finish);
        try std.testing.expect(acc.failure != null);
        try std.testing.expectEqual(event.ErrorKind.stream_malformed, acc.failure.?.kind);
    }
}

test "argument events reach their call by index, by item id, or by both" {
    const gpa = std.testing.allocator;
    for ([_][]const []const u8{
        // No `output_index`: the item id names the call.
        &(two_calls ++ .{ argsDelta("\"item_id\":\"fb\",", "[3,4]"), argsDelta("\"item_id\":\"fa\",", "[1,2]") } ++ two_done ++ .{completed}),
        // No `item_id`, complete arguments or not.
        &(two_calls ++ .{ argsDelta("\"output_index\":1,", "[3,"), argsDelta("\"output_index\":0,", "[1,2]"), argsDelta("\"output_index\":1,", "4]"), completed }),
        // An item id that is not a string says nothing; the index does.
        &(two_calls ++ .{ argsDelta("\"output_index\":1,\"item_id\":7,", "[3,4]"), argsDelta("\"output_index\":0,\"item_id\":null,", "[1,2]"), completed }),
        // GitHub Copilot sends a new item id with every event; the finished item confirms.
        &(two_calls ++ .{ argsDelta("\"output_index\":1,\"item_id\":\"x\",", "[3,"), argsDelta("\"output_index\":1,\"item_id\":\"y\",", "4]") } ++ two_done ++ .{completed}),
    }, 0..) |payloads, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        var acc = event.Accumulator.init(gpa);
        defer acc.deinit();
        try feedAll(gpa, payloads, &acc);
        try std.testing.expectEqual(null, acc.failure);
        const m = try acc.message();
        try std.testing.expectEqualStrings("[1,2]", m.tool_calls[0].args_json);
        try std.testing.expectEqualStrings("[3,4]", m.tool_calls[1].args_json);
    }
}

test "the content check does not depend on how arguments were split" {
    const gpa = std.testing.allocator;
    var full: [130]u8 = undefined;
    for (&full, 0..) |*c, i| c.* = 'a' + @as(u8, @intCast(i % 26));
    for (1..full.len + 1) |step| for ([_]bool{ true, false }) |same| {
        var d = Decoder.init(gpa);
        defer d.deinit();
        var acc = event.Accumulator.init(gpa);
        defer acc.deinit();
        try d.feed(two_calls[0], acc.sink());
        var buf: [512]u8 = undefined;
        var at: usize = 0;
        while (at < full.len) : (at += step)
            try d.feed(try std.fmt.bufPrint(&buf, "{{\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"delta\":\"{s}\"}}", .{full[at..@min(at + step, full.len)]}), acc.sink());
        var other = full;
        if (!same) other[step - 1] = '0';
        try d.feed(try std.fmt.bufPrint(&buf, "{{\"type\":\"response.function_call_arguments.done\",\"output_index\":0,\"arguments\":\"{s}\"}}", .{other}), acc.sink());
        try std.testing.expectEqual(same, acc.failure == null);
    };
}

test "fuzz: openai_responses_decode" {
    const Probe = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [1024]u8 = undefined;
            const n = smith.slice(&buf);
            var acc = event.Accumulator.init(std.testing.allocator);
            defer acc.deinit();
            var d = Decoder.init(std.testing.allocator);
            defer d.deinit();
            // One payload per line, so the decoder's cross-event state is exercised.
            var it = std.mem.splitScalar(u8, buf[0..n], '\n');
            while (it.next()) |p| try d.feed(p, acc.sink());
            try d.finish(acc.sink());
            for (d.calls.values()) |c| try std.testing.expect(!c.open);
            // A response both finished and failed would be persisted and retried.
            try std.testing.expect(acc.finish == null or acc.failure == null);
            _ = try acc.message();
            try routing(smith);
        }

        /// Feeds two calls whose argument events carry right, wrong, unknown or no labels.
        /// Property: a finished response never gives a call the other one's arguments.
        fn routing(smith: *std.testing.Smith) !void {
            const own = [_][]const u8{ "[1,2]", "[3,4]" };
            const items = [_][]const u8{ "fa", "fb" };
            const Label = enum { right, wrong, none, unknown };
            var acc = event.Accumulator.init(std.testing.allocator);
            defer acc.deinit();
            var d = Decoder.init(std.testing.allocator);
            defer d.deinit();
            for (two_calls) |p| try d.feed(p, acc.sink());
            const finished_items = smith.value(bool);
            var next = [_]usize{ 0, 0 };
            while (next[0] + next[1] < own[0].len + own[1].len) {
                var k: usize = @intFromBool(smith.value(bool));
                if (next[k] == own[k].len) k = 1 - k;
                const fragment = own[k][next[k]..@min(next[k] + 1 + smith.value(u2), own[k].len)];
                next[k] += fragment.len;
                var index = smith.value(Label);
                const id = smith.value(Label);
                // Labels that agree on the wrong call can only be caught by a finished item.
                if (!finished_items and (id == .wrong or id == .none) and index != .right) index = .right;
                var buf: [256]u8 = undefined;
                var w: std.Io.Writer = .fixed(&buf);
                try w.writeAll("{\"type\":\"response.function_call_arguments.delta\",");
                switch (index) {
                    .right => try w.print("\"output_index\":{d},", .{k}),
                    .wrong => try w.print("\"output_index\":{d},", .{1 - k}),
                    .unknown => try w.writeAll("\"output_index\":9,"),
                    .none => {},
                }
                switch (id) {
                    .right => try w.print("\"item_id\":\"{s}\",", .{items[k]}),
                    .wrong => try w.print("\"item_id\":\"{s}\",", .{items[1 - k]}),
                    .unknown => try w.writeAll("\"item_id\":\"new\","),
                    .none => {},
                }
                try w.print("\"delta\":\"{s}\"}}", .{fragment});
                try d.feed(w.buffered(), acc.sink());
            }
            if (finished_items) for (two_done) |p| try d.feed(p, acc.sink());
            try d.feed(completed, acc.sink());
            if (acc.finish == null) return;
            const m = try acc.message();
            try std.testing.expectEqual(own.len, m.tool_calls.len);
            for (own, m.tool_calls) |want, got| try std.testing.expectEqualStrings(want, got.args_json);
        }
    };
    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{
        "{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"c\",\"name\":\"n\"}}\n{\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"delta\":\"{}\"}\n{\"type\":\"response.completed\",\"response\":{}}",
        "{\"type\":\"error\",\"code\":\"x\"}",
    }) ++ @import("fuzz_corpus").openai_responses_decode.*) });
}
