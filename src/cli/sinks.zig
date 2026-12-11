//! Output sinks for `cx ask`: NDJSON (`--json`) and plain text. Both write one whole
//! line (or text delta) per call and flush, so a reader sees events as they happen.
//!
//! Everything printed here may come from the model or a tool (data, never authority):
//! - NDJSON strings are JSON-escaped; invalid UTF-8 becomes U+FFFD, so every line parses.
//! - Plain mode never passes a raw control byte to the terminal: ESC, C1 controls and
//!   the like become '?', so model text cannot move the cursor or retitle the window.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const gateway = @import("../gateway/gateway.zig");
const chat = shared.chat;

/// Most bytes of a tool call's arguments shown on a plain-mode tool line.
pub const plain_args_bytes = 120;
/// Most bytes of a non-ok tool result shown in plain mode.
pub const plain_result_bytes = 300;
/// Most bytes of a tool name shown in plain mode (names come from the model).
const plain_name_bytes = 64;

pub const JsonSink = struct {
    w: *std.Io.Writer,

    pub fn event(self: *JsonSink, ev: gateway.Event) !void {
        const w = self.w;
        try w.print("{{\"type\":\"{s}\"", .{@tagName(ev)});
        switch (ev) {
            .text_delta, .reasoning_delta => |t| try field(w, "text", t),
            .tool_call_start => |s| {
                try w.print(",\"index\":{d}", .{s.index});
                try field(w, "id", s.id);
                try field(w, "name", s.name);
            },
            .tool_call_delta => |d| {
                try w.print(",\"index\":{d}", .{d.index});
                try field(w, "args_fragment", d.args_fragment);
            },
            .tool_call_end => |e| try w.print(",\"index\":{d}", .{e.index}),
            .usage => |u| try w.print(",\"input_tokens\":{d},\"output_tokens\":{d},\"cache_read_tokens\":{d},\"cache_write_tokens\":{d}", .{ u.input_tokens, u.output_tokens, u.cache_read_tokens, u.cache_write_tokens }),
            .finish => |f| try field(w, "reason", @tagName(f)),
            .retry => |r| {
                try w.print(",\"attempt\":{d},\"delay_ms\":{d}", .{ r.attempt, r.delay_ms });
                try field(w, "reason", r.reason);
            },
            .failure => |f| {
                try field(w, "kind", @tagName(f.kind));
                try w.print(",\"status\":{d}", .{f.status});
                try field(w, "message", f.message);
            },
        }
        try endLine(w);
    }

    /// `args` is the call's raw argument text, emitted as a JSON string (it is
    /// model-supplied and may not be valid JSON).
    pub fn toolStart(self: *JsonSink, call: chat.ToolCall) !void {
        const w = self.w;
        try w.writeAll("{\"type\":\"tool_start\"");
        try field(w, "id", call.id);
        try field(w, "name", call.name);
        try field(w, "args", call.args_json);
        try endLine(w);
    }

    pub fn toolResult(self: *JsonSink, r: chat.ToolResult) !void {
        const w = self.w;
        try w.writeAll("{\"type\":\"tool_result\"");
        try field(w, "id", r.call_id);
        try field(w, "name", r.name);
        try field(w, "status", @tagName(r.status));
        try field(w, "content", r.content);
        try endLine(w);
    }

    pub fn turnEnd(self: *JsonSink, status: []const u8, steps: u32, session_id: []const u8) !void {
        const w = self.w;
        try w.writeAll("{\"type\":\"turn_end\"");
        try field(w, "status", status);
        try w.print(",\"steps\":{d}", .{steps});
        try field(w, "session", session_id);
        try endLine(w);
    }
};

fn field(w: *std.Io.Writer, name: []const u8, value: []const u8) !void {
    try w.print(",\"{s}\":", .{name});
    try jsonString(w, value);
}

fn endLine(w: *std.Io.Writer) !void {
    try w.writeAll("}\n");
    try w.flush();
}

/// Writes `s` as a JSON string; each byte that is not part of valid UTF-8 becomes U+FFFD.
pub fn jsonString(w: *std.Io.Writer, s: []const u8) !void {
    try w.writeByte('"');
    var start: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
        if (n == 0 or i + n > s.len or !std.unicode.utf8ValidateSlice(s[i .. i + n])) {
            try std.json.Stringify.encodeJsonStringChars(s[start..i], .{}, w);
            try w.writeAll("\\ufffd");
            i += 1;
            start = i;
            continue;
        }
        i += n;
    }
    try std.json.Stringify.encodeJsonStringChars(s[start..], .{}, w);
    try w.writeByte('"');
}

pub const PlainSink = struct {
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    /// A text delta ended in 0xC2, the first byte of a possible C1 control.
    pending_c2: bool = false,

    pub fn event(self: *PlainSink, ev: gateway.Event) !void {
        switch (ev) {
            .text_delta => |t| {
                try terminalSafe(self.out, t, .text, &self.pending_c2);
                try self.out.flush();
            },
            .retry => |r| {
                try self.endText();
                try self.err.print("retrying (attempt {d}) in {d} ms: ", .{ r.attempt, r.delay_ms });
                try lineSafe(self.err, r.reason);
                try self.err.writeByte('\n');
                try self.err.flush();
            },
            .failure => |f| {
                try self.endText();
                try self.err.writeAll("cx: error: ");
                try lineSafe(self.err, f.message);
                try self.err.writeByte('\n');
                try self.err.flush();
            },
            .reasoning_delta, .tool_call_start, .tool_call_delta, .tool_call_end, .usage, .finish => {},
        }
    }

    /// `"• {name} {args (first 120 bytes)}"` on stderr.
    pub fn toolStart(self: *PlainSink, call: chat.ToolCall) !void {
        try self.endText();
        try self.err.writeAll("• ");
        try lineSafe(self.err, utf8Prefix(call.name, plain_name_bytes));
        try self.err.writeByte(' ');
        try lineSafe(self.err, utf8Prefix(call.args_json, plain_args_bytes));
        try self.err.writeByte('\n');
        try self.err.flush();
    }

    /// Only results that did not succeed are shown (why a call did not run or failed).
    pub fn toolResult(self: *PlainSink, r: chat.ToolResult) !void {
        if (r.status == .ok) return;
        try self.endText();
        try self.err.writeAll("• ");
        try lineSafe(self.err, utf8Prefix(r.name, plain_name_bytes));
        try self.err.print(" {s}: ", .{@tagName(r.status)});
        try lineSafe(self.err, utf8Prefix(r.content, plain_result_bytes));
        try self.err.writeByte('\n');
        try self.err.flush();
    }

    pub fn turnEnd(self: *PlainSink, status: []const u8, session_id: []const u8) !void {
        try self.endText();
        try self.out.writeByte('\n');
        try self.out.flush();
        if (std.mem.eql(u8, status, "cancelled")) try self.err.writeAll("cancelled\n");
        try self.err.print("session: {s}\n", .{session_id});
        try self.err.flush();
    }

    /// Settles a held 0xC2 before anything else is printed.
    fn endText(self: *PlainSink) !void {
        if (!self.pending_c2) return;
        self.pending_c2 = false;
        try self.out.writeByte('?');
        try self.out.flush();
    }
};

/// The longest prefix of `s` of at most `max` bytes that does not end inside a UTF-8
/// sequence.
pub fn utf8Prefix(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var end = max;
    // Back off over continuation bytes to the lead byte, which then starts the cut-off
    // sequence and is excluded.
    while (end > 0 and s[end] & 0xC0 == 0x80) end -= 1;
    return s[0..end];
}

const Mode = enum {
    /// Model text: keeps '\n' and '\t', drops '\r'.
    text,
    /// One line: '\n', '\r' and '\t' become ' '.
    line,
};

fn lineSafe(w: *std.Io.Writer, s: []const u8) !void {
    var pending = false;
    try terminalSafe(w, s, .line, &pending);
    if (pending) try w.writeByte('?');
}

/// Writes `s` with C0 controls, DEL and C1 controls (U+0080..U+009F) replaced by '?'.
/// A trailing 0xC2 is held in `pending_c2` until the next call decides what it starts.
fn terminalSafe(w: *std.Io.Writer, s: []const u8, mode: Mode, pending_c2: *bool) !void {
    var i: usize = 0;
    if (pending_c2.*) {
        pending_c2.* = false;
        if (s.len == 0) {
            pending_c2.* = true;
            return;
        }
        if (s[0] >= 0x80 and s[0] <= 0x9f) {
            try w.writeByte('?');
            i = 1;
        } else try w.writeByte(0xC2);
    }
    var start = i;
    while (i < s.len) {
        const c = s[i];
        const replace: ?[]const u8 = switch (c) {
            '\n' => if (mode == .text) null else " ",
            '\t' => if (mode == .text) null else " ",
            '\r' => if (mode == .text) "" else " ",
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f, 0x7f => "?",
            0xC2 => blk: {
                if (i + 1 == s.len) {
                    try w.writeAll(s[start..i]);
                    pending_c2.* = true;
                    return;
                }
                break :blk if (s[i + 1] >= 0x80 and s[i + 1] <= 0x9f) "?" else null;
            },
            else => null,
        };
        if (replace) |r| {
            try w.writeAll(s[start..i]);
            try w.writeAll(r);
            // A C1 control is two bytes.
            i += if (c == 0xC2) 2 else 1;
            start = i;
        } else i += 1;
    }
    try w.writeAll(s[start..]);
}

test "NDJSON sink writes one valid object per line with type" {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var s = JsonSink{ .w = &w };
    try s.event(.{ .text_delta = "hi\n\"q\"" });
    try s.event(.{ .tool_call_start = .{ .index = 0, .id = "c", .name = "read" } });
    try s.toolResult(.{ .call_id = "c", .name = "read", .content = "x", .status = .ok });
    try s.turnEnd("done", 1, "0000000003e8ffffffff");
    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, w.buffered(), "\n"), '\n');
    var n: usize = 0;
    while (lines.next()) |l| : (n += 1) {
        const v = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, l, .{});
        defer v.deinit();
        try std.testing.expect(v.value.object.get("type") != null);
    }
    try std.testing.expectEqual(@as(usize, 4), n);
}

test "NDJSON sink serializes every event kind with its fields, and invalid UTF-8 as U+FFFD" {
    const gpa = std.testing.allocator;
    var buf: [8192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var s = JsonSink{ .w = &w };
    const events = [_]gateway.Event{
        .{ .text_delta = "a\xffb" },
        .{ .reasoning_delta = "think" },
        .{ .tool_call_start = .{ .index = 1, .id = "c1", .name = "write" } },
        .{ .tool_call_delta = .{ .index = 1, .args_fragment = "{\"p" } },
        .{ .tool_call_end = .{ .index = 1 } },
        .{ .usage = .{ .input_tokens = 5, .output_tokens = 7 } },
        .{ .finish = .tool_calls },
        .{ .retry = .{ .attempt = 2, .delay_ms = 1000, .reason = "429" } },
        .{ .failure = .{ .kind = .config, .message = "unknown provider" } },
    };
    for (events) |ev| try s.event(ev);
    try s.toolStart(.{ .id = "c1", .name = "write", .args_json = "{\"path\":\"x\"" });
    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, w.buffered(), "\n"), '\n');
    var parsed: [events.len + 1]std.json.Parsed(std.json.Value) = undefined;
    var n: usize = 0;
    defer for (parsed[0..n]) |p| p.deinit();
    while (lines.next()) |l| : (n += 1) parsed[n] = try std.json.parseFromSlice(std.json.Value, gpa, l, .{});
    try std.testing.expectEqual(parsed.len, n);
    for (events, parsed[0..events.len]) |ev, p| try std.testing.expectEqualStrings(@tagName(ev), p.value.object.get("type").?.string);
    const o = struct {
        fn get(p: std.json.Parsed(std.json.Value), k: []const u8) std.json.Value {
            return p.value.object.get(k).?;
        }
    };
    try std.testing.expectEqualStrings("a\u{fffd}b", o.get(parsed[0], "text").string);
    try std.testing.expectEqualStrings("think", o.get(parsed[1], "text").string);
    try std.testing.expectEqualStrings("write", o.get(parsed[2], "name").string);
    try std.testing.expectEqualStrings("{\"p", o.get(parsed[3], "args_fragment").string);
    try std.testing.expectEqual(@as(i64, 1), o.get(parsed[4], "index").integer);
    try std.testing.expectEqual(@as(i64, 7), o.get(parsed[5], "output_tokens").integer);
    try std.testing.expectEqualStrings("tool_calls", o.get(parsed[6], "reason").string);
    try std.testing.expectEqual(@as(i64, 1000), o.get(parsed[7], "delay_ms").integer);
    try std.testing.expectEqualStrings("config", o.get(parsed[8], "kind").string);
    try std.testing.expectEqualStrings("unknown provider", o.get(parsed[8], "message").string);
    try std.testing.expectEqualStrings("tool_start", o.get(parsed[9], "type").string);
    try std.testing.expectEqualStrings("{\"path\":\"x\"", o.get(parsed[9], "args").string);
}

test "plain sink: text to stdout, tool line to stderr cut at 120 bytes on a UTF-8 boundary, no raw controls" {
    var out_buf: [1024]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err: std.Io.Writer = .fixed(&err_buf);
    var s = PlainSink{ .out = &out, .err = &err };
    // ESC, CSI split across deltas as C2|9B, CR dropped, newline kept.
    try s.event(.{ .text_delta = "hi\x1b[2J\r\nx\xc2" });
    try s.event(.{ .text_delta = "\x9by \xc2" });
    try s.event(.{ .text_delta = "\xa9" });
    try s.event(.{ .reasoning_delta = "hidden" });
    // 118 ASCII bytes then "é" (2 bytes) then more: the cut at 120 keeps "é" whole.
    const args = "{" ++ shared.text.repeat("a", 117) ++ "é tail";
    try s.toolStart(.{ .id = "c", .name = "wr\x1bite", .args_json = args });
    try s.toolResult(.{ .call_id = "c", .name = "write", .content = "permission required: rerun with --yes\nmore", .status = .denied });
    try s.toolResult(.{ .call_id = "c", .name = "read", .content = "ok text", .status = .ok });
    try s.event(.{ .failure = .{ .kind = .http_status, .status = 500, .message = "boom\x1b]0;t\x07" } });
    try s.turnEnd("done", "0000000003e8ffffffff");

    try std.testing.expectEqualStrings("hi?[2J\nx?y ©\n", out.buffered());
    const e = err.buffered();
    try std.testing.expect(std.mem.indexOfScalar(u8, e, 0x1b) == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, e, 0x07) == null);
    const want_tool = "• wr?ite {" ++ shared.text.repeat("a", 117) ++ "é\n";
    try std.testing.expect(std.mem.startsWith(u8, e, want_tool));
    try std.testing.expect(std.mem.indexOf(u8, e, "• write denied: permission required: rerun with --yes more\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, e, "ok text") == null);
    try std.testing.expect(std.mem.indexOf(u8, e, "cx: error: boom?]0;t?\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, e, "session: 0000000003e8ffffffff\n"));
}

test "utf8Prefix never splits a sequence" {
    try std.testing.expectEqualStrings("ab", utf8Prefix("abé", 3));
    try std.testing.expectEqualStrings("abé", utf8Prefix("abé", 4));
    try std.testing.expectEqualStrings("a", utf8Prefix("a€", 3));
    try std.testing.expectEqualStrings("a€", utf8Prefix("a€x", 4));
    try std.testing.expectEqualStrings("", utf8Prefix("€", 2));
}
