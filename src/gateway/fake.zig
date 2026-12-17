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
    /// M3b: played by the first request whose last user message contains this, out of turn;
    /// empty: played in file order by the requests that no match step takes.
    match: []const u8 = "",
};

/// The most bytes of a failing step's body that `play` keeps.
const max_body_bytes = 256;
/// Match steps must be among the script's first this many lines.
pub const max_match_steps = 1024;

/// A failing step's answer. It carries its own body: several turns can fail at once.
pub const Http = struct {
    status: u16,
    retry_after_ms: ?u64,
    buf: [max_body_bytes]u8 = undefined,
    len: usize = 0,

    pub fn body(h: *const Http) []const u8 {
        return h.buf[0..h.len];
    }
};

pub const Result = union(enum) { ok, cancelled, http: Http };

/// Parses one script line. `a` should be an arena: the result borrows from it.
pub fn parseStep(a: std.mem.Allocator, line: []const u8) !Step {
    return std.json.parseFromSliceLeaky(Step, a, line, .{ .ignore_unknown_fields = true });
}

pub const Script = struct {
    next_in_memory: usize = 0,
    /// The match steps played, without `CX_FAKE_STATE`.
    played: std.bit_set.StaticBitSet(max_match_steps) = .empty,
    /// The next step of `CX_FAKE_TITLE_SCRIPT` (M3b R12).
    next_title: usize = 0,
    /// Over the choice of a step, the state and the log: children play at once (M3b R19).
    mutex: std.Io.Mutex = .init,

    /// Plays a step of the script named by env `CX_FAKE_SCRIPT` into `sink`: the first unplayed
    /// `match` step that the request's last user message names, else the next step without
    /// `match`. The index and the played match steps live in the file named by `CX_FAKE_STATE`
    /// when set, so they persist across processes; otherwise in `self`.
    pub fn play(self: *Script, gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, req: event.Request, sink: event.Sink, cancel: *const std.atomic.Value(bool)) !Result {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        // M3b R12: a title request without a title script fails before it is logged.
        const is_title = req.purpose == .title;
        if (is_title and env.get("CX_FAKE_TITLE_SCRIPT") == null) return error.NoFakeScript;
        const script_path = env.get(if (is_title) "CX_FAKE_TITLE_SCRIPT" else "CX_FAKE_SCRIPT");
        const text = if (script_path) |p| try std.Io.Dir.cwd().readFileAlloc(io, p, a, .limited(max_script_bytes)) else "";
        const log_path = env.get("CX_FAKE_LOG");
        const chosen: ?Chosen = chosen: {
            self.mutex.lockUncancelable(io);
            defer self.mutex.unlock(io);
            const c: ?Chosen = if (script_path == null) null else if (is_title) title: {
                defer self.next_title += 1;
                break :title try lineAt(a, text, self.next_title);
            } else try self.choose(a, io, env, text, lastUser(req));
            if (log_path) |p| try appendLog(a, io, p, req, if (c) |x| x.index else null);
            break :chosen c;
        };
        if (script_path == null) return error.NoFakeScript;
        const c = chosen orelse return error.FakeScriptExhausted;
        const ends = log_path != null and std.mem.eql(u8, env.get("CX_FAKE_LOG_ENDS") orelse "", "1");
        defer if (ends) self.logEnd(io, log_path.?, c.index);
        return playStep(a, io, sink, cancel, c);
    }

    const Chosen = struct { index: usize, step: Step };

    /// The step that the next request without a match plays, as `CX_FAKE_STATE` or `self` say.
    fn choose(self: *Script, a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, text: []const u8, last_user: []const u8) !?Chosen {
        const state_path = env.get("CX_FAKE_STATE");
        var next = self.next_in_memory;
        var played = self.played;
        if (state_path) |p| {
            next = 0;
            played = .empty;
            const t = std.Io.Dir.cwd().readFileAlloc(io, p, a, .limited(16 << 10)) catch "";
            var words = std.mem.tokenizeAny(u8, t, " \r\n");
            if (words.next()) |w| next = std.fmt.parseInt(usize, w, 10) catch 0;
            while (words.next()) |w| {
                const i = std.fmt.parseInt(usize, w, 10) catch continue;
                if (i < max_match_steps) played.set(i);
            }
        }
        var lines: std.ArrayList(Line) = .empty;
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |l| {
            const blank = std.mem.trim(u8, l, " \t\r").len == 0;
            const step: ?Step = if (blank) null else parseStep(a, l) catch null;
            try lines.append(a, .{ .text = l, .step = step, .blank = blank });
        }
        const picked: ?usize = picked: {
            for (lines.items, 0..) |l, i| {
                const s = l.step orelse continue;
                if (s.match.len == 0) continue;
                if (i >= max_match_steps) return error.FakeScriptTooLong;
                if (played.isSet(i) or std.mem.indexOf(u8, last_user, s.match) == null) continue;
                played.set(i);
                break :picked i;
            }
            // The next line that is not a match step: a plain step, a blank line or one that
            // does not parse.
            var i = next;
            while (i < lines.items.len) : (i += 1) {
                const s = lines.items[i].step orelse break;
                if (s.match.len == 0) break;
            }
            next = i + 1;
            break :picked if (i < lines.items.len and !lines.items[i].blank) i else null;
        };
        if (state_path) |p| {
            var out: std.ArrayList(u8) = .empty;
            try out.print(a, "{d}", .{next});
            var bits = played.iterator(.{});
            while (bits.next()) |i| try out.print(a, " {d}", .{i});
            try out.append(a, '\n');
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = out.items });
        } else {
            self.next_in_memory = next;
            self.played = played;
        }
        const i = picked orelse return null;
        // A line that does not parse fails as it always did.
        const l = lines.items[i];
        return .{ .index = i, .step = l.step orelse try parseStep(a, l.text) };
    }

    const Line = struct { text: []const u8, step: ?Step, blank: bool };

    /// The step at `idx` of a script without `match` (the title script); null past its end.
    fn lineAt(a: std.mem.Allocator, text: []const u8, idx: usize) !?Chosen {
        var lines = std.mem.splitScalar(u8, text, '\n');
        var i: usize = 0;
        const line = while (lines.next()) |l| : (i += 1) {
            if (i == idx) break l;
        } else return null;
        if (std.mem.trim(u8, line, " \t\r").len == 0) return null;
        return .{ .index = idx, .step = try parseStep(a, line) };
    }

    fn playStep(a: std.mem.Allocator, io: std.Io, sink: event.Sink, cancel: *const std.atomic.Value(bool), c: Chosen) !Result {
        const step = c.step;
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
            var h: Http = .{ .status = f.status, .retry_after_ms = f.retry_after_ms };
            h.len = @min(f.body.len, h.buf.len);
            @memcpy(h.buf[0..h.len], f.body[0..h.len]);
            return .{ .http = h };
        }
        for (step.tool_calls, 0..) |call, ci| {
            const id = try std.fmt.allocPrint(a, "fake_{d}_{d}", .{ c.index, ci });
            try sink.emit(.{ .tool_call_start = .{ .index = @intCast(ci), .id = id, .name = call.name } });
            const args = if (call.args) |v| try std.json.Stringify.valueAlloc(a, v, .{}) else "{}";
            try sink.emit(.{ .tool_call_delta = .{ .index = @intCast(ci), .args_fragment = args } });
            try sink.emit(.{ .tool_call_end = .{ .index = @intCast(ci) } });
        }
        if (step.usage) |u| try sink.emit(.{ .usage = u });
        try sink.emit(.{ .finish = finishReason(step) });
        return .ok;
    }

    /// `{"end":<index>}` after a step was played (`CX_FAKE_LOG_ENDS=1`). A failed write is lost.
    fn logEnd(self: *Script, io: std.Io, path: []const u8, index: usize) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        var buf: [48]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "{{\"end\":{d}}}\n", .{index}) catch return;
        var f = std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false }) catch return;
        defer f.close(io);
        const end = f.length(io) catch return;
        f.writePositionalAll(io, line, end) catch {};
    }

    fn lastUser(req: event.Request) []const u8 {
        var last: []const u8 = "";
        for (req.messages) |m| if (m.role == .user) {
            last = m.text;
        };
        return last;
    }

    fn appendLog(a: std.mem.Allocator, io: std.Io, path: []const u8, req: event.Request, n: ?usize) !void {
        var names: std.ArrayList([]const u8) = .empty;
        for (req.tools) |t| try names.append(a, t.name);
        const last_user = lastUser(req);
        const Brief = struct { role: []const u8, text: []const u8 };
        const history = try a.alloc(Brief, req.messages.len);
        for (req.messages, history) |m, *b| {
            const body = if (m.tool_result) |r| r.content else m.text;
            var len = @min(body.len, max_logged_bytes);
            while (len > 0 and len < body.len and body[len] & 0xC0 == 0x80) len -= 1;
            b.* = .{ .role = @tagName(m.role), .text = body[0..len] };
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
            // M3b: the step this request plays.
            .n = n,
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

/// A temp folder with a script, and an environment that names it.
const TestScript = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    base: []const u8,
    env: std.process.Environ.Map,

    fn init(script: []const u8) !*TestScript {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        const t = try gpa.create(TestScript);
        t.* = .{ .tmp = std.testing.tmpDir(.{}), .arena = .init(gpa), .base = "", .env = .init(gpa) };
        const a = t.arena.allocator();
        try t.tmp.dir.writeFile(io, .{ .sub_path = "s.jsonl", .data = script });
        t.base = try t.tmp.dir.realPathFileAlloc(io, ".", a);
        try t.env.put("CX_FAKE_SCRIPT", try std.fs.path.join(a, &.{ t.base, "s.jsonl" }));
        try t.env.put("CX_FAKE_LOG", try std.fs.path.join(a, &.{ t.base, "log" }));
        return t;
    }

    fn deinit(t: *TestScript) void {
        t.env.deinit();
        t.arena.deinit();
        t.tmp.cleanup();
        std.testing.allocator.destroy(t);
    }

    /// Plays one step for a request whose last user message is `user`; its text, in the arena.
    fn play(t: *TestScript, s: *Script, user: []const u8) ![]const u8 {
        const gpa = std.testing.allocator;
        const cancel = std.atomic.Value(bool).init(false);
        const msgs = [_]shared.chat.Message{.{ .role = .user, .text = user }};
        var acc = event.Accumulator.init(gpa);
        defer acc.deinit();
        _ = try s.play(gpa, std.testing.io, &t.env, .{ .model = "m", .system = "", .messages = &msgs, .tools = &.{} }, acc.sink(), &cancel);
        return t.arena.allocator().dupe(u8, (try acc.message()).text);
    }

    fn log(t: *TestScript) ![]const u8 {
        return t.tmp.dir.readFileAlloc(std.testing.io, "log", t.arena.allocator(), .limited(1 << 20));
    }
};

test "M3b R22: a match step plays for the request that names it; the others play in file order" {
    const t = try TestScript.init("{\"text\":\"p1\"}\n{\"match\":\"job-b\",\"text\":\"b1\"}\n{\"match\":\"job-a\",\"text\":\"a1\"}\n{\"text\":\"p2\"}\n{\"match\":\"job-a\",\"text\":\"a2\"}\n");
    defer t.deinit();
    var s: Script = .{};
    try std.testing.expectEqualStrings("a1", try t.play(&s, "do job-a now"));
    try std.testing.expectEqualStrings("p1", try t.play(&s, "go"));
    try std.testing.expectEqualStrings("a2", try t.play(&s, "do job-a now"));
    try std.testing.expectEqualStrings("p2", try t.play(&s, "go"));
    try std.testing.expectEqualStrings("b1", try t.play(&s, "job-b"));
    // No match step is left for job-a, and no plain step either.
    try std.testing.expectError(error.FakeScriptExhausted, t.play(&s, "job-a"));
}

test "M3b R22: the state file keeps the next index and the played match steps" {
    const t = try TestScript.init("{\"match\":\"x\",\"text\":\"x1\"}\n{\"text\":\"p1\"}\n{\"match\":\"x\",\"text\":\"x2\"}\n{\"text\":\"p2\"}\n");
    defer t.deinit();
    try t.env.put("CX_FAKE_STATE", try std.fs.path.join(t.arena.allocator(), &.{ t.base, "state" }));
    var first: Script = .{};
    try std.testing.expectEqualStrings("x1", try t.play(&first, "x"));
    try std.testing.expectEqualStrings("p1", try t.play(&first, "go"));
    const state = try t.tmp.dir.readFileAlloc(std.testing.io, "state", t.arena.allocator(), .limited(64));
    try std.testing.expectEqualStrings("2 0\n", state);
    // A new process goes on from the file.
    var second: Script = .{};
    try std.testing.expectEqualStrings("x2", try t.play(&second, "x"));
    try std.testing.expectEqualStrings("p2", try t.play(&second, "go"));
}

test "M3b R22: log lines carry the step's n; end lines come only with CX_FAKE_LOG_ENDS" {
    const t = try TestScript.init("{\"text\":\"one\"}\n{\"match\":\"m\",\"text\":\"two\"}\n{\"text\":\"three\"}\n");
    defer t.deinit();
    var s: Script = .{};
    _ = try t.play(&s, "go");
    try t.env.put("CX_FAKE_LOG_ENDS", "1");
    _ = try t.play(&s, "m");
    _ = try t.play(&s, "go");
    const log = try t.log();
    var lines = std.mem.tokenizeScalar(u8, log, '\n');
    const N = struct { n: ?usize = null, end: ?usize = null };
    const a = t.arena.allocator();
    const want = [_]N{ .{ .n = 0 }, .{ .n = 1 }, .{ .end = 1 }, .{ .n = 2 }, .{ .end = 2 } };
    for (want) |w| {
        const got = try std.json.parseFromSliceLeaky(N, a, lines.next().?, .{ .ignore_unknown_fields = true });
        try std.testing.expectEqual(w.n, got.n);
        try std.testing.expectEqual(w.end, got.end);
    }
    try std.testing.expectEqual(null, lines.next());
}

test "M3b R19: turns that play at once each get a step of their own" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const t = try TestScript.init("{\"match\":\"c0\",\"text\":\"t0\"}\n{\"match\":\"c1\",\"text\":\"t1\"}\n{\"match\":\"c2\",\"text\":\"t2\"}\n{\"match\":\"c3\",\"text\":\"t3\"}\n{\"match\":\"c4\",\"text\":\"t4\",\"fail\":{\"status\":500,\"body\":\"four\"}}\n{\"match\":\"c5\",\"text\":\"t5\",\"fail\":{\"status\":500,\"body\":\"five\"}}\n");
    defer t.deinit();
    var s: Script = .{};
    const One = struct {
        fn run(ts: *TestScript, sc: *Script, i: usize, out: *[16]u8, body: *[16]u8) void {
            var buf: [8]u8 = undefined;
            const user = std.fmt.bufPrint(&buf, "c{d}", .{i}) catch unreachable;
            const cancel = std.atomic.Value(bool).init(false);
            const msgs = [_]shared.chat.Message{.{ .role = .user, .text = user }};
            var acc = event.Accumulator.init(std.testing.allocator);
            defer acc.deinit();
            const r = sc.play(std.testing.allocator, std.testing.io, &ts.env, .{ .model = "m", .system = "", .messages = &msgs, .tools = &.{} }, acc.sink(), &cancel) catch return;
            const text = (acc.message() catch return).text;
            @memcpy(out[0..text.len], text);
            if (r == .http) @memcpy(body[0..r.http.body().len], r.http.body());
        }
    };
    var texts: [6][16]u8 = @splat(@splat(0));
    var bodies: [6][16]u8 = @splat(@splat(0));
    var group: std.Io.Group = .init;
    for (0..6) |i| try group.concurrent(io, One.run, .{ t, &s, i, &texts[i], &bodies[i] });
    try group.await(io);
    for (0..6) |i| {
        var want: [8]u8 = undefined;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&want, "t{d}", .{i}), std.mem.sliceTo(&texts[i], 0));
    }
    try std.testing.expectEqualStrings("four", std.mem.sliceTo(&bodies[4], 0));
    try std.testing.expectEqualStrings("five", std.mem.sliceTo(&bodies[5], 0));
    _ = gpa;
}
