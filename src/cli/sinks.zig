//! Output sinks for `cx ask`: NDJSON (`--json`) and plain text. Both write one whole
//! line (or text delta) per call and flush, so a reader sees events as they happen;
//! plain mode holds a step's text back while stdout is not a terminal (see `PlainSink.hold`).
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
    err: *std.Io.Writer,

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

/// Something for the user that is no event, on stderr.
pub fn warning(err: *std.Io.Writer, text: []const u8) !void {
    try err.writeAll("cx: warning: ");
    try lineSafe(err, text);
    try err.writeByte('\n');
    try err.flush();
}

/// A line for the user that is no warning (hook notes in `cx ask`), on stderr.
pub fn note(err: *std.Io.Writer, text: []const u8) !void {
    try err.writeAll("cx: ");
    try lineSafe(err, text);
    try err.writeByte('\n');
    try err.flush();
}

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

/// Most bytes of one step's text held back when stdout is not a terminal.
pub const max_held_text_bytes = 1 << 20;

pub const PlainSink = struct {
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    /// Set when stdout is not a terminal (a file or pipe). Each attempt's text is then
    /// held and written once the step completed (at the next tool line or the turn end),
    /// so a stream the gateway retries does not leave its partial text before the full
    /// answer. Null streams text as it arrives; a retry after some text then says so on
    /// stderr and starts a new line.
    hold: ?std.mem.Allocator = null,
    /// Past this many held bytes the text is written and streams from then on (a retry
    /// may then repeat it; stderr says so once).
    hold_cap: usize = max_held_text_bytes,
    held: std.ArrayList(u8) = .empty,
    /// The current attempt's text reached stdout (streamed, or held past `hold_cap`).
    attempt_written: bool = false,
    /// The current attempt overflowed `hold_cap` and now streams.
    overflowed: bool = false,
    /// The start of a UTF-8 sequence a text delta ended in, completed by the next one.
    pending: Pending = .{},
    /// How the last reply finished; `turnEnd` says so when it was cut off.
    finish: chat.FinishReason = .stop,

    pub fn deinit(self: *PlainSink) void {
        if (self.hold) |gpa| self.held.deinit(gpa);
        self.held = .empty;
    }

    pub fn event(self: *PlainSink, ev: gateway.Event) !void {
        switch (ev) {
            .text_delta => |t| try self.text(t),
            .finish => |f| self.finish = f,
            .retry => |r| {
                self.finish = .stop;
                // This attempt's text is void: the next one sends the whole answer again.
                self.held.clearRetainingCapacity();
                const restart = self.attempt_written;
                self.attempt_written = false;
                self.overflowed = false;
                if (restart) {
                    try self.endText();
                    try self.out.writeByte('\n');
                    try self.out.flush();
                }
                try self.err.print("retrying (attempt {d}) in {d} ms: ", .{ r.attempt, r.delay_ms });
                try lineSafe(self.err, r.reason);
                if (restart) try self.err.writeAll(" (the reply starts over on a new line)");
                try self.err.writeByte('\n');
                try self.err.flush();
            },
            .failure => |f| {
                self.finish = .stop; // the error says what went wrong
                try self.settle();
                try self.err.writeAll("cx: error: ");
                try lineSafe(self.err, f.message);
                try self.err.writeByte('\n');
                try self.err.flush();
            },
            .reasoning_delta, .tool_call_start, .tool_call_delta, .tool_call_end, .usage => {},
        }
    }

    fn text(self: *PlainSink, t: []const u8) !void {
        if (t.len == 0) return;
        if (self.hold) |gpa| if (!self.overflowed) {
            if (self.held.items.len + t.len <= self.hold_cap) {
                try self.held.appendSlice(gpa, t);
                return;
            }
            self.overflowed = true;
            try self.err.print("cx: note: the reply is longer than {d} bytes, so it is written as it arrives; a retry may repeat part of it\n", .{self.hold_cap});
            try self.err.flush();
            try self.writeHeld();
        };
        try terminalSafe(self.out, t, .text, &self.pending);
        try self.out.flush();
        self.attempt_written = true;
    }

    fn writeHeld(self: *PlainSink) !void {
        if (self.held.items.len == 0) return;
        try terminalSafe(self.out, self.held.items, .text, &self.pending);
        try self.out.flush();
        self.held.clearRetainingCapacity();
        self.attempt_written = true;
    }

    /// The step's text is final: write what is held, then settle a pending sequence.
    fn settle(self: *PlainSink) !void {
        try self.writeHeld();
        try self.endText();
        self.attempt_written = false;
        self.overflowed = false;
    }

    /// `"• {name} {args (first 120 bytes)}"` on stderr.
    pub fn toolStart(self: *PlainSink, call: chat.ToolCall) !void {
        try self.settle();
        try self.err.writeAll("• ");
        try lineSafe(self.err, utf8Prefix(call.name, plain_name_bytes));
        try self.err.writeByte(' ');
        try lineSafe(self.err, utf8Prefix(call.args_json, plain_args_bytes));
        try self.err.writeByte('\n');
        try self.err.flush();
    }

    /// Only results that did not succeed are shown (why a call did not run or failed).
    pub fn toolResult(self: *PlainSink, r: chat.ToolResult) !void {
        try self.settle();
        if (r.status == .ok) return;
        try self.err.writeAll("• ");
        try lineSafe(self.err, utf8Prefix(r.name, plain_name_bytes));
        try self.err.print(" {s}: ", .{@tagName(r.status)});
        try lineSafe(self.err, utf8Prefix(r.content, plain_result_bytes));
        try self.err.writeByte('\n');
        try self.err.flush();
    }

    pub fn turnEnd(self: *PlainSink, status: []const u8, session_id: []const u8) !void {
        try self.settle();
        try self.out.writeByte('\n');
        try self.out.flush();
        if (std.mem.eql(u8, status, "cancelled"))
            try self.err.writeAll("cancelled\n")
        else if (self.finish.cutOff()) |why|
            try self.err.print("cx: note: the reply is incomplete: {s}\n", .{why});
        try self.err.print("session: {s}\n", .{session_id});
        try self.err.flush();
    }

    /// Settles a held incomplete sequence (as '?') before anything else is printed.
    fn endText(self: *PlainSink) !void {
        if (self.pending.len == 0) return;
        self.pending.len = 0;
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

/// Lead and continuation bytes of an incomplete UTF-8 sequence.
pub const Pending = struct { buf: [4]u8 = undefined, len: usize = 0 };

fn lineSafe(w: *std.Io.Writer, s: []const u8) !void {
    var pending: Pending = .{};
    try terminalSafe(w, s, .line, &pending);
    if (pending.len > 0) try w.writeByte('?');
}

/// Writes `s` with C0 controls, DEL, C1 controls (U+0080..U+009F) and every byte that
/// is not part of valid UTF-8 replaced by '?'. An incomplete sequence at the end of `s`
/// is held in `pending` until the next call completes or rejects it.
fn terminalSafe(w: *std.Io.Writer, s: []const u8, mode: Mode, pending: *Pending) !void {
    var i: usize = 0;
    if (pending.len > 0) {
        const need = std.unicode.utf8ByteSequenceLength(pending.buf[0]) catch unreachable;
        while (pending.len < need and i < s.len and s[i] & 0xC0 == 0x80) : (i += 1) {
            pending.buf[pending.len] = s[i];
            pending.len += 1;
        }
        if (pending.len < need and i == s.len) return; // still incomplete
        try writeChar(w, pending.buf[0..pending.len]);
        pending.len = 0;
    }
    var start = i;
    while (i < s.len) {
        const c = s[i];
        if (c >= 0x80) {
            const n = std.unicode.utf8ByteSequenceLength(c) catch 1;
            if (n > 1 and i + n > s.len and allContinuation(s[i + 1 ..])) {
                try w.writeAll(s[start..i]);
                @memcpy(pending.buf[0 .. s.len - i], s[i..]);
                pending.len = s.len - i;
                return;
            }
            const seq = s[i..@min(i + n, s.len)];
            if (seq.len == n and std.unicode.utf8ValidateSlice(seq) and !isC1(seq)) {
                i += n;
                continue;
            }
            try w.writeAll(s[start..i]);
            try w.writeByte('?');
            // A C1 control is one character; any other invalid byte is replaced alone.
            i += if (seq.len == n and isC1(seq)) n else 1;
            start = i;
            continue;
        }
        const replace: ?[]const u8 = switch (c) {
            '\n' => if (mode == .text) null else " ",
            '\t' => if (mode == .text) null else " ",
            '\r' => if (mode == .text) "" else " ",
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f, 0x7f => "?",
            else => null,
        };
        if (replace) |r| {
            try w.writeAll(s[start..i]);
            try w.writeAll(r);
            start = i + 1;
        }
        i += 1;
    }
    try w.writeAll(s[start..]);
}

/// A complete sequence held across calls: itself if valid and not a C1 control, else '?'.
fn writeChar(w: *std.Io.Writer, seq: []const u8) !void {
    const n = std.unicode.utf8ByteSequenceLength(seq[0]) catch 0;
    if (seq.len == n and std.unicode.utf8ValidateSlice(seq) and !isC1(seq)) try w.writeAll(seq) else try w.writeByte('?');
}

fn isC1(seq: []const u8) bool {
    return seq.len == 2 and seq[0] == 0xC2 and seq[1] <= 0x9f;
}

fn allContinuation(s: []const u8) bool {
    for (s) |c| if (c & 0xC0 != 0x80) return false;
    return true;
}

test "NDJSON sink writes one valid object per line with type" {
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var s = JsonSink{ .w = &w, .err = &w };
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
    var s = JsonSink{ .w = &w, .err = &w };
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

test "plain sink replaces invalid UTF-8 and C1 controls, and joins sequences split across deltas" {
    var out_buf: [256]u8 = undefined;
    var err_buf: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err: std.Io.Writer = .fixed(&err_buf);
    var s = PlainSink{ .out = &out, .err = &err };
    // Raw 8-bit CSI, a lone continuation byte, 0xFF, an overlong 0xC0 0xAF.
    try s.event(.{ .text_delta = "a\x9b[2Jb\x80c\xffd\xc0\xafe" });
    // "é" and "€" split across deltas; a lead byte followed by ASCII is invalid.
    try s.event(.{ .text_delta = "\xc3" });
    try s.event(.{ .text_delta = "\xa9\xe2\x82" });
    try s.event(.{ .text_delta = "\xac|\xe2" });
    try s.event(.{ .text_delta = "x" });
    try s.turnEnd("done", "0000000003e8ffffffff");
    try std.testing.expectEqualStrings("a?[2Jb?c?d??eé€|?x\n", out.buffered());

    var line_buf: [64]u8 = undefined;
    var line: std.Io.Writer = .fixed(&line_buf);
    try lineSafe(&line, "n\x9bm\xe2\x82");
    try std.testing.expectEqualStrings("n?m?", line.buffered());
}

test "utf8Prefix never splits a sequence" {
    try std.testing.expectEqualStrings("ab", utf8Prefix("abé", 3));
    try std.testing.expectEqualStrings("abé", utf8Prefix("abé", 4));
    try std.testing.expectEqualStrings("a", utf8Prefix("a€", 3));
    try std.testing.expectEqualStrings("a€", utf8Prefix("a€x", 4));
    try std.testing.expectEqualStrings("", utf8Prefix("€", 2));
}

test "plain sink, stdout not a terminal: a retried attempt's text is dropped, not repeated" {
    const gpa = std.testing.allocator;
    var out_buf: [256]u8 = undefined;
    var err_buf: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err: std.Io.Writer = .fixed(&err_buf);
    var s = PlainSink{ .out = &out, .err = &err, .hold = gpa };
    defer s.deinit();
    try s.event(.{ .text_delta = "The ans" });
    try std.testing.expectEqualStrings("", out.buffered()); // held until the step completes
    try s.event(.{ .retry = .{ .attempt = 1, .delay_ms = 5, .reason = "transport" } });
    try s.event(.{ .text_delta = "The answer" });
    try s.event(.{ .text_delta = " is 42." });
    try s.toolStart(.{ .id = "c", .name = "read", .args_json = "{}" });
    try std.testing.expectEqualStrings("The answer is 42.", out.buffered());
    try s.event(.{ .text_delta = " Done \xc3" });
    try s.event(.{ .text_delta = "\xa9" });
    try s.turnEnd("done", "0000000003e8ffffffff");
    try std.testing.expectEqualStrings("The answer is 42. Done é\n", out.buffered());
    try std.testing.expect(std.mem.indexOf(u8, err.buffered(), "retrying (attempt 1)") != null);
}

test "plain sink, stdout not a terminal: past the hold cap text streams, with a note, and a retry starts a new line" {
    const gpa = std.testing.allocator;
    var out_buf: [256]u8 = undefined;
    var err_buf: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err: std.Io.Writer = .fixed(&err_buf);
    var s = PlainSink{ .out = &out, .err = &err, .hold = gpa, .hold_cap = 4 };
    defer s.deinit();
    try s.event(.{ .text_delta = "abc" });
    try s.event(.{ .text_delta = "def" });
    try std.testing.expectEqualStrings("abcdef", out.buffered());
    try std.testing.expect(std.mem.indexOf(u8, err.buffered(), "a retry may repeat") != null);
    try s.event(.{ .retry = .{ .attempt = 1, .delay_ms = 5, .reason = "transport" } });
    try s.event(.{ .text_delta = "xy" });
    try s.turnEnd("done", "0000000003e8ffffffff");
    try std.testing.expectEqualStrings("abcdef\nxy\n", out.buffered());
    try std.testing.expect(std.mem.indexOf(u8, err.buffered(), "starts over") != null);
}

test "plain sink, terminal: text streams, and a retry after text says so and starts a new line" {
    var out_buf: [256]u8 = undefined;
    var err_buf: [512]u8 = undefined;
    var out: std.Io.Writer = .fixed(&out_buf);
    var err: std.Io.Writer = .fixed(&err_buf);
    var s = PlainSink{ .out = &out, .err = &err };
    try s.event(.{ .text_delta = "The ans" });
    try std.testing.expectEqualStrings("The ans", out.buffered());
    try s.event(.{ .retry = .{ .attempt = 1, .delay_ms = 5, .reason = "transport" } });
    try s.event(.{ .text_delta = "The answer" });
    try s.toolStart(.{ .id = "c", .name = "read", .args_json = "{}" });
    // A retry before any text of the next step adds no blank line.
    try s.event(.{ .retry = .{ .attempt = 1, .delay_ms = 5, .reason = "transport" } });
    try s.event(.{ .text_delta = "!" });
    try s.turnEnd("done", "0000000003e8ffffffff");
    try std.testing.expectEqualStrings("The ans\nThe answer!\n", out.buffered());
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, err.buffered(), "starts over"));
}

test "M2c: a note is one safe line, like a warning without its word" {
    const text = "hook: a\x1b[2Jb\nc\u{9b}d";
    var buf: [100]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try note(&w, text);
    var wbuf: [100]u8 = undefined;
    var ww: std.Io.Writer = .fixed(&wbuf);
    try warning(&ww, text);
    const want = try std.mem.concat(std.testing.allocator, u8, &.{ "cx: ", ww.buffered()["cx: warning: ".len..] });
    defer std.testing.allocator.free(want);
    try std.testing.expectEqualStrings(want, w.buffered());
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, w.buffered(), "\n"));
    try std.testing.expect(std.mem.indexOfScalar(u8, w.buffered(), 0x1b) == null);
}
