//! Provider-neutral stream events and an accumulator that assembles them into a message.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const chat = shared.chat;

/// `config`: the request could not be built (unknown provider, bad model ref, missing
/// project). `internal`: cx itself could not run it (out of threads or file handles).
/// Both are reported by the agent loop, never by a provider stream. The loop also reports
/// `stream_malformed`, for a reply it cannot use: one without text or calls, or cut off too often.
pub const ErrorKind = enum { transport, http_status, context_overflow, auth_expired, stream_malformed, deadline, cancelled, config, internal };
pub const ToolStart = struct { index: u32, id: []const u8, name: []const u8, signature: []const u8 = "" };
pub const ToolDelta = struct { index: u32, args_fragment: []const u8 };
pub const ToolEnd = struct { index: u32 };
pub const Retry = struct { attempt: u32, delay_ms: u64, reason: []const u8 };
/// `quota`: a decoder found a used-up quota in the stream's error (C1 R14); `status` is 429.
pub const Failure = struct { kind: ErrorKind, status: u16 = 0, message: []const u8, quota: bool = false };

/// One step of a provider stream. Slices are valid only during the `emit` call.
pub const Event = union(enum) {
    text_delta: []const u8,
    reasoning_delta: []const u8,
    tool_call_start: ToolStart,
    tool_call_delta: ToolDelta,
    tool_call_end: ToolEnd,
    usage: chat.Usage,
    finish: chat.FinishReason,
    retry: Retry,
    failure: Failure,
};

pub const Sink = struct {
    ctx: *anyopaque,
    emitFn: *const fn (ctx: *anyopaque, ev: Event) anyerror!void,
    pub fn emit(self: Sink, ev: Event) !void {
        return self.emitFn(self.ctx, ev);
    }
};

pub const Request = struct {
    model: []const u8,
    system: []const u8,
    messages: []const chat.Message,
    tools: []const chat.ToolSpec,
    max_output_tokens: u32 = 16384,
    /// What the request is for (M3b R12). Providers ignore it; the fake provider plays a
    /// title request from its own script.
    purpose: enum { turn, title } = .turn,
};

/// Collects a stream into one assistant message. Copies every slice it sees
/// into its own arena, so events may point into buffers the emitter reuses.
pub const Accumulator = struct {
    arena: std.heap.ArenaAllocator,
    text: std.ArrayList(u8) = .empty,
    reasoning: std.ArrayList(u8) = .empty,
    calls: std.ArrayList(Call) = .empty,
    finish: ?chat.FinishReason = null,
    usage: chat.Usage = .{},
    failure: ?Failure = null,
    any: bool = false,

    const Call = struct { index: u32, id: []const u8, name: []const u8, signature: []const u8, args: std.ArrayList(u8) = .empty };

    pub fn init(gpa: std.mem.Allocator) Accumulator {
        return .{ .arena = .init(gpa) };
    }
    pub fn deinit(self: *Accumulator) void {
        self.arena.deinit();
    }
    pub fn sink(self: *Accumulator) Sink {
        return .{ .ctx = self, .emitFn = emitErased };
    }
    pub fn sawAny(self: *const Accumulator) bool {
        return self.any;
    }
    fn emitErased(ctx: *anyopaque, ev: Event) anyerror!void {
        const self: *Accumulator = @ptrCast(@alignCast(ctx));
        try self.add(ev);
    }
    pub fn add(self: *Accumulator, ev: Event) !void {
        const a = self.arena.allocator();
        switch (ev) {
            .text_delta => |t| try self.text.appendSlice(a, t),
            .reasoning_delta => |t| try self.reasoning.appendSlice(a, t),
            .tool_call_start => |s| try self.calls.append(a, .{ .index = s.index, .id = try a.dupe(u8, s.id), .name = try a.dupe(u8, s.name), .signature = try a.dupe(u8, s.signature) }),
            .tool_call_delta => |d| for (self.calls.items) |*c| {
                if (c.index == d.index) try c.args.appendSlice(a, d.args_fragment);
            },
            .tool_call_end => {},
            .usage => |u| {
                // Saturating: counts come from provider bytes.
                self.usage.input_tokens +|= u.input_tokens;
                self.usage.output_tokens +|= u.output_tokens;
                self.usage.cache_read_tokens +|= u.cache_read_tokens;
                self.usage.cache_write_tokens +|= u.cache_write_tokens;
            },
            .finish => |f| self.finish = f,
            .retry => {
                // The gateway is about to re-send this step: drop partial content, keep usage.
                self.text.clearRetainingCapacity();
                self.reasoning.clearRetainingCapacity();
                self.calls.clearRetainingCapacity();
                self.finish = null;
                self.failure = null;
                return;
            },
            .failure => |f| self.failure = .{ .kind = f.kind, .status = f.status, .message = try a.dupe(u8, f.message), .quota = f.quota },
        }
        self.any = true;
    }
    /// Assembled assistant message; slices live in the accumulator's arena.
    pub fn message(self: *Accumulator) !chat.Message {
        const a = self.arena.allocator();
        std.mem.sort(Call, self.calls.items, {}, struct {
            fn lt(_: void, x: Call, y: Call) bool {
                return x.index < y.index;
            }
        }.lt);
        const calls = try a.alloc(chat.ToolCall, self.calls.items.len);
        for (self.calls.items, calls) |c, *out| out.* = .{ .id = c.id, .name = c.name, .signature = c.signature, .args_json = if (c.args.items.len == 0) "{}" else c.args.items };
        return .{ .role = .assistant, .text = self.text.items, .reasoning = self.reasoning.items, .tool_calls = calls };
    }
};

test "accumulator assembles text and tool calls in index order" {
    var acc = Accumulator.init(std.testing.allocator);
    defer acc.deinit();
    const s = acc.sink();
    try s.emit(.{ .text_delta = "hel" });
    try s.emit(.{ .text_delta = "lo" });
    try s.emit(.{ .tool_call_start = .{ .index = 1, .id = "b", .name = "grep" } });
    try s.emit(.{ .tool_call_start = .{ .index = 0, .id = "a", .name = "read" } });
    try s.emit(.{ .tool_call_delta = .{ .index = 0, .args_fragment = "{\"path\":" } });
    try s.emit(.{ .tool_call_delta = .{ .index = 0, .args_fragment = "\"x\"}" } });
    try s.emit(.{ .finish = .tool_calls });
    const m = try acc.message();
    try std.testing.expectEqualStrings("hello", m.text);
    try std.testing.expectEqualStrings("read", m.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"path\":\"x\"}", m.tool_calls[0].args_json);
    try std.testing.expectEqualStrings("{}", m.tool_calls[1].args_json);
    try std.testing.expectEqual(chat.FinishReason.tool_calls, acc.finish.?);
}

test "retry clears partial content but keeps usage" {
    var acc = Accumulator.init(std.testing.allocator);
    defer acc.deinit();
    const s = acc.sink();
    try s.emit(.{ .usage = .{ .input_tokens = 5 } });
    try s.emit(.{ .text_delta = "partial" });
    try s.emit(.{ .retry = .{ .attempt = 1, .delay_ms = 1000, .reason = "server_error" } });
    try s.emit(.{ .text_delta = "full" });
    const m = try acc.message();
    try std.testing.expectEqualStrings("full", m.text);
    try std.testing.expectEqual(@as(u64, 5), acc.usage.input_tokens);
}

test "accumulator copies every slice it is given" {
    var acc = Accumulator.init(std.testing.allocator);
    defer acc.deinit();
    const s = acc.sink();
    var buf: [4]u8 = "abcd".*;
    try s.emit(.{ .text_delta = &buf });
    try s.emit(.{ .reasoning_delta = &buf });
    try s.emit(.{ .tool_call_start = .{ .index = 0, .id = &buf, .name = &buf, .signature = &buf } });
    try s.emit(.{ .tool_call_delta = .{ .index = 0, .args_fragment = &buf } });
    try s.emit(.{ .failure = .{ .kind = .http_status, .status = 500, .message = &buf } });
    @memset(&buf, 'z');
    const m = try acc.message();
    try std.testing.expectEqualStrings("abcd", m.text);
    try std.testing.expectEqualStrings("abcd", m.reasoning);
    try std.testing.expectEqualStrings("abcd", m.tool_calls[0].id);
    try std.testing.expectEqualStrings("abcd", m.tool_calls[0].name);
    try std.testing.expectEqualStrings("abcd", m.tool_calls[0].signature);
    try std.testing.expectEqualStrings("abcd", m.tool_calls[0].args_json);
    try std.testing.expectEqualStrings("abcd", acc.failure.?.message);
    try std.testing.expectEqual(@as(u16, 500), acc.failure.?.status);
    try std.testing.expect(acc.sawAny());
}

test "retry clears tool calls, finish and failure; sawAny tracks content" {
    var acc = Accumulator.init(std.testing.allocator);
    defer acc.deinit();
    try std.testing.expect(!acc.sawAny());
    const s = acc.sink();
    try s.emit(.{ .reasoning_delta = "think" });
    try s.emit(.{ .tool_call_start = .{ .index = 0, .id = "a", .name = "read" } });
    try s.emit(.{ .finish = .tool_calls });
    try s.emit(.{ .failure = .{ .kind = .transport, .message = "reset" } });
    try s.emit(.{ .retry = .{ .attempt = 1, .delay_ms = 10, .reason = "transport" } });
    const m = try acc.message();
    try std.testing.expectEqual(@as(usize, 0), m.tool_calls.len);
    try std.testing.expectEqualStrings("", m.reasoning);
    try std.testing.expectEqual(null, acc.finish);
    try std.testing.expectEqual(null, acc.failure);
}
