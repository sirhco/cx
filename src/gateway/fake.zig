//! The `fake` provider: plays model steps from a JSONL script so tests and the
//! e2e suite can drive the gateway without a network. See `Script.play`.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const event = @import("event.zig");

/// The most bytes `play` reads from `CX_FAKE_SCRIPT`.
pub const max_script_bytes = 8 << 20;
/// The most bytes of each message's text or result that `CX_FAKE_LOG` records.
const max_logged_bytes = 200;
/// The same for each tool's description, and for the system prompt from its MCP section on.
const max_logged_description_bytes = 1000;
const max_logged_mcp_bytes = 4000;
/// The end of the system prompt that `CX_FAKE_LOG` records (M3b R8: the agent's prompt).
const max_logged_tail_bytes = 2000;

/// The last `max` bytes of `s`, from the start of a character.
fn tailText(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var at = s.len - max;
    while (at < s.len and s[at] & 0xC0 == 0x80) at += 1;
    return s[at..];
}

/// `s` cut to at most `max` bytes at a character boundary.
fn cutText(s: []const u8, max: usize) []const u8 {
    var n = @min(s.len, max);
    while (n > 0 and n < s.len and s[n] & 0xC0 == 0x80) n -= 1;
    return s[0..n];
}

pub const Step = struct {
    text: []const u8 = "",
    reasoning: []const u8 = "",
    tool_calls: []const struct { name: []const u8, args: ?std.json.Value = null } = &.{},
    finish: []const u8 = "",
    /// `body` is classified as a provider's error body is (`recovery.classifyStatus`).
    fail: ?struct { status: u16, retry_after_ms: ?u64 = null, body: []const u8 = "" } = null,
    sleep_ms: u64 = 0,
    /// The step starts once this file is there; relative to cx's working directory.
    wait_for: []const u8 = "",
    usage: ?shared.chat.Usage = null,
};

/// `http.body` lives in the `Script` until its next `play`.
pub const Result = union(enum) { ok, cancelled, http: struct { status: u16, retry_after_ms: ?u64, body: []const u8 = "" } };

/// The most bytes of a failing step's body that `play` keeps.
const max_body_bytes = 256;

/// Parses one script line. `a` should be an arena: the result borrows from it.
pub fn parseStep(a: std.mem.Allocator, line: []const u8) !Step {
    return std.json.parseFromSliceLeaky(Step, a, line, .{ .ignore_unknown_fields = true });
}

pub const Script = struct {
    next_in_memory: usize = 0,
    /// The next step of `CX_FAKE_TITLE_SCRIPT` (M3b R12).
    next_title: usize = 0,
    body_buf: [max_body_bytes]u8 = undefined,

    /// Plays the next step of the script named by env `CX_FAKE_SCRIPT` into `sink`.
    /// The step index lives in the file named by `CX_FAKE_STATE` when set, so it
    /// persists across processes; otherwise it lives in `self`.
    pub fn play(self: *Script, gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, req: event.Request, sink: event.Sink, cancel: *const std.atomic.Value(bool)) !Result {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        // M3b R12: a title request without a title script fails before it is logged.
        const is_title = req.purpose == .title;
        if (is_title and env.get("CX_FAKE_TITLE_SCRIPT") == null) return error.NoFakeScript;
        if (env.get("CX_FAKE_LOG")) |p| try appendLog(a, io, p, req);
        const script_path = env.get(if (is_title) "CX_FAKE_TITLE_SCRIPT" else "CX_FAKE_SCRIPT") orelse return error.NoFakeScript;
        const text = try std.Io.Dir.cwd().readFileAlloc(io, script_path, a, .limited(max_script_bytes));
        const idx = if (is_title) title: {
            defer self.next_title += 1;
            break :title self.next_title;
        } else try self.takeIndex(a, io, env);
        var lines = std.mem.splitScalar(u8, text, '\n');
        var i: usize = 0;
        const line = while (lines.next()) |l| : (i += 1) {
            if (i == idx) break l;
        } else return error.FakeScriptExhausted;
        if (std.mem.trim(u8, line, " \t\r").len == 0) return error.FakeScriptExhausted;
        const step = try parseStep(a, line);
        while (step.wait_for.len > 0) {
            if (cancel.load(.acquire)) return .cancelled;
            if (std.Io.Dir.cwd().access(io, step.wait_for, .{})) |_| break else |e| if (e != error.FileNotFound) return e;
            try io.sleep(.fromMilliseconds(10), .awake);
        }
        var slept: u64 = 0;
        while (slept < step.sleep_ms) : (slept += 50) {
            if (cancel.load(.acquire)) return .cancelled;
            try io.sleep(.fromMilliseconds(@min(50, step.sleep_ms - slept)), .awake);
        }
        if (cancel.load(.acquire)) return .cancelled;
        if (step.reasoning.len > 0) try sink.emit(.{ .reasoning_delta = step.reasoning });
        if (step.text.len > 0) try sink.emit(.{ .text_delta = step.text });
        // A failing step streams its text first: a stream that breaks partway.
        if (step.fail) |f| {
            const n = @min(f.body.len, self.body_buf.len);
            @memcpy(self.body_buf[0..n], f.body[0..n]);
            return .{ .http = .{ .status = f.status, .retry_after_ms = f.retry_after_ms, .body = self.body_buf[0..n] } };
        }
        for (step.tool_calls, 0..) |c, ci| {
            const id = try std.fmt.allocPrint(a, "fake_{d}_{d}", .{ idx, ci });
            try sink.emit(.{ .tool_call_start = .{ .index = @intCast(ci), .id = id, .name = c.name } });
            const args = if (c.args) |v| try std.json.Stringify.valueAlloc(a, v, .{}) else "{}";
            try sink.emit(.{ .tool_call_delta = .{ .index = @intCast(ci), .args_fragment = args } });
            try sink.emit(.{ .tool_call_end = .{ .index = @intCast(ci) } });
        }
        if (step.usage) |u| try sink.emit(.{ .usage = u });
        try sink.emit(.{ .finish = finishReason(step) });
        return .ok;
    }

    fn takeIndex(self: *Script, a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) !usize {
        const state = env.get("CX_FAKE_STATE") orelse {
            defer self.next_in_memory += 1;
            return self.next_in_memory;
        };
        const cur = blk: {
            const t = std.Io.Dir.cwd().readFileAlloc(io, state, a, .limited(64)) catch break :blk 0;
            break :blk std.fmt.parseInt(usize, std.mem.trim(u8, t, " \r\n"), 10) catch 0;
        };
        const next = try std.fmt.allocPrint(a, "{d}\n", .{cur +| 1});
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = state, .data = next });
        return cur;
    }

    fn appendLog(a: std.mem.Allocator, io: std.Io, path: []const u8, req: event.Request) !void {
        var names: std.ArrayList([]const u8) = .empty;
        for (req.tools) |t| try names.append(a, t.name);
        var last_user: []const u8 = "";
        for (req.messages) |m| if (m.role == .user) {
            last_user = m.text;
        };
        const Brief = struct { role: []const u8, text: []const u8 };
        const history = try a.alloc(Brief, req.messages.len);
        for (req.messages, history) |m, *b| {
            const body = if (m.tool_result) |r| r.content else m.text;
            var n = @min(body.len, max_logged_bytes);
            while (n > 0 and n < body.len and body[n] & 0xC0 == 0x80) n -= 1;
            b.* = .{ .role = @tagName(m.role), .text = body[0..n] };
        }
        // M3a: what the end-to-end tests compare between requests (R13, R22, R27).
        var hash = std.hash.Wyhash.init(0);
        const descriptions = try a.alloc([]const u8, req.tools.len);
        for (req.tools, descriptions) |t, *d| {
            for ([_][]const u8{ t.name, t.description, t.schema_json, if (t.json_schema) "1" else "0" }) |part| {
                hash.update(part);
                hash.update("\x00");
            }
            d.* = cutText(t.description, max_logged_description_bytes);
        }
        const at = std.mem.indexOf(u8, req.system, "\n\n<mcp_servers>");
        // Up to the end of the section: what comes after it (skills) is not the section.
        const system_mcp = if (at) |i| blk: {
            const rest = req.system[i..];
            const close = "</mcp_servers>";
            const end = if (std.mem.indexOf(u8, rest, close)) |e| e + close.len else rest.len;
            break :blk cutText(rest[0..end], max_logged_mcp_bytes);
        } else "";
        const line = try std.json.Stringify.valueAlloc(a, .{
            .model = req.model,
            .system_len = req.system.len,
            .messages = req.messages.len,
            .tools = names.items,
            .last_user = last_user,
            .tools_hash = hash.final(),
            .system_hash = std.hash.Wyhash.hash(0, req.system),
            .descriptions = descriptions,
            .system_mcp = system_mcp,
            .purpose = @tagName(req.purpose),
            .system_tail = tailText(req.system, max_logged_tail_bytes),
            // Last: end-to-end tests compare the history of two lines from here to the end.
            .history = history,
        }, .{});
        var f = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false });
        defer f.close(io);
        const end = try f.length(io);
        try f.writePositionalAll(io, line, end);
        try f.writePositionalAll(io, "\n", end + line.len);
    }
};

fn finishReason(step: Step) shared.chat.FinishReason {
    for ([_]shared.chat.FinishReason{ .length, .content_filter, .other }) |f| if (std.mem.eql(u8, step.finish, @tagName(f))) return f;
    if (step.tool_calls.len > 0 or std.mem.eql(u8, step.finish, "tool_calls")) return .tool_calls;
    return .stop;
}

test "persisted step index survives a new Script" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "s.jsonl", .data = "{\"text\":\"one\"}\n{\"text\":\"two\"}\n" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const script = try std.fs.path.join(gpa, &.{ base, "s.jsonl" });
    defer gpa.free(script);
    const state = try std.fs.path.join(gpa, &.{ base, "state" });
    defer gpa.free(state);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("CX_FAKE_SCRIPT", script);
    try env.put("CX_FAKE_STATE", state);
    const cancel = std.atomic.Value(bool).init(false);
    const req: event.Request = .{ .model = "m", .system = "", .messages = &.{}, .tools = &.{} };
    for ([_][]const u8{ "one", "two" }) |want| {
        var acc = event.Accumulator.init(gpa);
        defer acc.deinit();
        var s: Script = .{};
        try std.testing.expectEqual(Result.ok, try s.play(gpa, io, &env, req, acc.sink(), &cancel));
        try std.testing.expectEqualStrings(want, (try acc.message()).text);
        try std.testing.expectEqual(shared.chat.FinishReason.stop, acc.finish.?);
    }
    var s: Script = .{};
    var acc = event.Accumulator.init(gpa);
    defer acc.deinit();
    try std.testing.expectError(error.FakeScriptExhausted, s.play(gpa, io, &env, req, acc.sink(), &cancel));
}

test "M3a: the log has a hash of the tools, their descriptions, and the system prompt's MCP section" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "s.jsonl", .data = "{\"text\":\"one\"}\n{\"text\":\"two\"}\n" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("CX_FAKE_SCRIPT", try std.fs.path.join(a, &.{ base, "s.jsonl" }));
    try env.put("CX_FAKE_LOG", try std.fs.path.join(a, &.{ base, "log" }));
    const cancel = std.atomic.Value(bool).init(false);
    const long = try a.alloc(u8, 1500);
    @memset(long, 'd');
    const tools_one = [_]shared.chat.ToolSpec{.{ .name = "mcp__s__t", .description = long, .schema_json = "{\"type\":\"object\"}", .json_schema = true }};
    const tools_two = [_]shared.chat.ToolSpec{.{ .name = "mcp__s__t", .description = long, .schema_json = "{\"type\":\"object\"}" }};
    var s: Script = .{};
    for ([_][]const shared.chat.ToolSpec{ &tools_one, &tools_two }) |list| {
        var acc = event.Accumulator.init(gpa);
        defer acc.deinit();
        _ = try s.play(gpa, io, &env, .{ .model = "m", .system = "BASE\n\n<mcp_servers>\nX\n</mcp_servers>\n\n<skills>after</skills>", .messages = &.{}, .tools = list }, acc.sink(), &cancel);
    }
    const log = try tmp.dir.readFileAlloc(io, "log", a, .limited(1 << 20));
    var lines = std.mem.tokenizeScalar(u8, log, '\n');
    const Line = struct { tools_hash: u64, system_hash: u64, descriptions: []const []const u8, system_mcp: []const u8 };
    const one = try std.json.parseFromSliceLeaky(Line, a, lines.next().?, .{ .ignore_unknown_fields = true });
    const two = try std.json.parseFromSliceLeaky(Line, a, lines.next().?, .{ .ignore_unknown_fields = true });
    try std.testing.expect(one.tools_hash != two.tools_hash);
    try std.testing.expectEqual(one.system_hash, two.system_hash);
    try std.testing.expectEqual(@as(usize, 1000), one.descriptions[0].len);
    try std.testing.expectEqualStrings("\n\n<mcp_servers>\nX\n</mcp_servers>", one.system_mcp);
}

test "fuzz: fake_step" {
    const Probe = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [512]u8 = undefined;
            const n = smith.slice(&buf);
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const step = parseStep(arena.allocator(), buf[0..n]) catch return;
            _ = finishReason(step);
        }
    };
    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{
        "{\"text\":\"hi\",\"finish\":\"stop\"}",
        "{\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"a\"}}],\"finish\":\"tool_calls\"}",
        "{\"fail\":{\"status\":429,\"retry_after_ms\":10},\"sleep_ms\":5,\"usage\":{\"input_tokens\":1}}",
    }) ++ @import("fuzz_corpus").fake_step.*) });
}

test "M3b R12: a title request plays its own script, and without one fails unlogged" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "s.jsonl", .data = "{\"text\":\"one\"}\n{\"text\":\"two\"}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "t.jsonl", .data = "{\"text\":\"Title\"}\n" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("CX_FAKE_SCRIPT", try std.fs.path.join(a, &.{ base, "s.jsonl" }));
    try env.put("CX_FAKE_LOG", try std.fs.path.join(a, &.{ base, "log" }));
    const cancel = std.atomic.Value(bool).init(false);
    const turn: event.Request = .{ .model = "m", .system = "", .messages = &.{}, .tools = &.{} };
    var title = turn;
    title.purpose = .title;
    var s: Script = .{};
    var acc = event.Accumulator.init(gpa);
    defer acc.deinit();
    try std.testing.expectError(error.NoFakeScript, s.play(gpa, io, &env, title, acc.sink(), &cancel));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "log", .{}));
    try env.put("CX_FAKE_TITLE_SCRIPT", try std.fs.path.join(a, &.{ base, "t.jsonl" }));
    _ = try s.play(gpa, io, &env, title, acc.sink(), &cancel);
    _ = try s.play(gpa, io, &env, turn, acc.sink(), &cancel);
    try std.testing.expectEqualStrings("Titleone", acc.text.items);
    const log = try tmp.dir.readFileAlloc(io, "log", a, .limited(1 << 20));
    try std.testing.expect(std.mem.indexOf(u8, log, "\"purpose\":\"title\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, log, "\"purpose\":\"turn\"") != null);
}
