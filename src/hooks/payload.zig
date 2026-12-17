//! What a hook reads on stdin (M2c R13): Claude Code's payload, one JSON object of at most 1 MiB.
const std = @import("std");
const config = @import("../config/config.zig");
const names = @import("names.zig");

pub const max_bytes = 1 << 20;

pub const Common = struct { session_id: []const u8, transcript_path: []const u8, cwd: []const u8, permission_mode: []const u8 };
pub const Tool = struct { cx_name: []const u8, args_json: []const u8, id: []const u8 };
pub const Specific = union(enum) {
    session_start: struct { source: []const u8 },
    user_prompt_submit: struct { prompt: []const u8 },
    pre_tool_use: Tool,
    post_tool_use: struct { tool: Tool, content: []const u8, ok: bool },
    pre_compact: struct { trigger: []const u8, custom_instructions: []const u8 },
    stop: struct { stop_hook_active: bool },
    notification: struct { message: []const u8 },
    /// M3b R26: where Stop would fire for a child.
    subagent_stop: struct { stop_hook_active: bool, parent_session_id: []const u8, agent: []const u8 },
};

pub fn eventOf(s: Specific) config.HookEvent {
    return switch (s) {
        .session_start => .SessionStart,
        .user_prompt_submit => .UserPromptSubmit,
        .pre_tool_use => .PreToolUse,
        .post_tool_use => .PostToolUse,
        .pre_compact => .PreCompact,
        .stop => .Stop,
        .notification => .Notification,
        .subagent_stop => .SubagentStop,
    };
}

/// Room for the marker of a cut and its JSON quoting.
const marker_room = 40;
/// A field that is not cut by `build`'s rounds (an id, a path, a name) is cut to this first, so
/// that the payload always fits: the provider's `tool_use_id` is outside bytes.
pub const max_field_bytes = 4 << 10;
/// Rounds of cutting before a value goes as a whole: each round measures the payload once.
const max_rounds = 64;

/// R13: the JSON payload, at most `max_bytes`; string values inside `tool_input`, `tool_response`,
/// `prompt`, `custom_instructions` and `message` are cut, longest first, with "…[cut N bytes]",
/// until it fits; any other string field longer than `max_field_bytes` is cut to it first. The
/// work is bounded: sizes are counted without building the text, and after
/// `max_rounds` rounds (or with nothing left worth cutting) those values go as a whole.
pub fn build(a: std.mem.Allocator, common: Common, specific: Specific) error{OutOfMemory}![]const u8 {
    var obj: std.json.ObjectMap = .empty;
    try obj.put(a, "session_id", .{ .string = common.session_id });
    try obj.put(a, "transcript_path", .{ .string = common.transcript_path });
    try obj.put(a, "cwd", .{ .string = common.cwd });
    try obj.put(a, "hook_event_name", .{ .string = @tagName(eventOf(specific)) });
    try obj.put(a, "permission_mode", .{ .string = common.permission_mode });
    // What may be cut: inside these values only.
    var cuttable: std.ArrayList([]const u8) = .empty;
    switch (specific) {
        .session_start => |x| try obj.put(a, "source", .{ .string = x.source }),
        .user_prompt_submit => |x| {
            try obj.put(a, "prompt", .{ .string = x.prompt });
            try cuttable.append(a, "prompt");
        },
        .pre_tool_use => |x| try putTool(a, &obj, &cuttable, x),
        .post_tool_use => |x| {
            try putTool(a, &obj, &cuttable, x.tool);
            var response: std.json.ObjectMap = .empty;
            try response.put(a, "content", .{ .string = x.content });
            try response.put(a, "status", .{ .string = if (x.ok) "ok" else "failed" });
            try obj.put(a, "tool_response", .{ .object = response });
            try cuttable.append(a, "tool_response");
        },
        .pre_compact => |x| {
            try obj.put(a, "trigger", .{ .string = x.trigger });
            try obj.put(a, "custom_instructions", .{ .string = x.custom_instructions });
            try cuttable.append(a, "custom_instructions");
        },
        .stop => |x| try obj.put(a, "stop_hook_active", .{ .bool = x.stop_hook_active }),
        .notification => |x| {
            try obj.put(a, "message", .{ .string = x.message });
            try cuttable.append(a, "message");
        },
        .subagent_stop => |x| {
            try obj.put(a, "stop_hook_active", .{ .bool = x.stop_hook_active });
            try obj.put(a, "parent_session_id", .{ .string = x.parent_session_id });
            try obj.put(a, "agent", .{ .string = x.agent });
        },
    }
    // The rest is cut to a few KiB each, so the last resort below always fits.
    next: for (obj.keys(), obj.values()) |key, *v| {
        for (cuttable.items) |c| if (std.mem.eql(u8, c, key)) continue :next;
        if (v.* == .string and v.string.len > max_field_bytes) {
            const s = v.string;
            const keep = utf8Floor(s, max_field_bytes);
            v.* = .{ .string = try std.fmt.allocPrint(a, "{s}…[cut {d} bytes]", .{ s[0..keep], s.len - keep }) };
        }
    }
    const whole: std.json.Value = .{ .object = obj };
    var size = measure(whole);
    if (size <= max_bytes) return stringify(a, whole);

    var strings: std.ArrayList(*[]const u8) = .empty;
    for (cuttable.items) |key| try collect(a, obj.getPtr(key).?, &strings);
    // Each round cuts the longest strings, longest first, until the bytes they give up cover
    // what is too much (a byte cut saves at least a byte of JSON; the marker is in
    // `marker_room`), then measures again. Strings too short to help are left.
    var rounds: usize = 0;
    while (size > max_bytes and rounds < max_rounds) : (rounds += 1) {
        std.mem.sort(*[]const u8, strings.items, {}, longerFirst);
        var need = size - max_bytes;
        var cut_any = false;
        for (strings.items) |p| {
            const s = p.*;
            if (s.len <= marker_room) break;
            const keep = utf8Floor(s, s.len -| (need + marker_room));
            p.* = try std.fmt.allocPrint(a, "{s}…[cut {d} bytes]", .{ s[0..keep], s.len - keep });
            cut_any = true;
            need -|= s.len -| p.*.len;
            if (need == 0) break;
        }
        if (!cut_any) break;
        size = measure(whole);
    }
    if (size <= max_bytes) return stringify(a, whole);
    // Very many small values: they go as a whole.
    for (cuttable.items) |key| obj.getPtr(key).?.* = .{ .string = "…[cut: too large]" };
    return stringify(a, .{ .object = obj });
}

/// The length of `v` as JSON, counted without keeping the text.
fn measure(v: std.json.Value) usize {
    var buf: [256]u8 = undefined;
    var d: std.Io.Writer.Discarding = .init(&buf);
    std.json.Stringify.value(v, .{}, &d.writer) catch return std.math.maxInt(usize);
    return @intCast(d.fullCount());
}

fn longerFirst(_: void, x: *[]const u8, y: *[]const u8) bool {
    return x.*.len > y.*.len;
}

fn putTool(a: std.mem.Allocator, obj: *std.json.ObjectMap, cuttable: *std.ArrayList([]const u8), t: Tool) !void {
    try obj.put(a, "tool_name", .{ .string = names.shownName(t.cx_name) });
    const input = try names.toolInput(a, t.cx_name, t.args_json);
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, input, .{}) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory else std.json.Value{ .object = .empty };
    try obj.put(a, "tool_input", v);
    try obj.put(a, "tool_use_id", .{ .string = t.id });
    try obj.put(a, "cx_tool_name", .{ .string = t.cx_name });
    try cuttable.append(a, "tool_input");
}

fn stringify(a: std.mem.Allocator, v: std.json.Value) error{OutOfMemory}![]const u8 {
    return std.json.Stringify.valueAlloc(a, v, .{}) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
    };
}

fn collect(a: std.mem.Allocator, v: *std.json.Value, out: *std.ArrayList(*[]const u8)) error{OutOfMemory}!void {
    switch (v.*) {
        .string => |*s| try out.append(a, s),
        .object => |*o| for (o.values()) |*x| try collect(a, x, out),
        .array => |*l| for (l.items) |*x| try collect(a, x, out),
        else => {},
    }
}

/// The largest `n <= want` at which `s` can be cut without splitting a character.
fn utf8Floor(s: []const u8, want: usize) usize {
    var n = @min(want, s.len);
    while (n > 0 and n < s.len and s[n] & 0xC0 == 0x80) n -= 1;
    return n;
}

const common_test: Common = .{ .session_id = "abc", .transcript_path = "/h/sessions/x/abc/log.jsonl", .cwd = "/repo", .permission_mode = "auto" };

test "R13, R12: the fields every payload has, and those of each event" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const C = struct { Specific, []const u8 };
    for ([_]C{
        .{ .{ .session_start = .{ .source = "resume" } }, "\"hook_event_name\":\"SessionStart\",\"permission_mode\":\"auto\",\"source\":\"resume\"}" },
        .{ .{ .user_prompt_submit = .{ .prompt = "hi" } }, "\"hook_event_name\":\"UserPromptSubmit\",\"permission_mode\":\"auto\",\"prompt\":\"hi\"}" },
        .{ .{ .pre_tool_use = .{ .cx_name = "shell", .args_json = "{\"command\":\"ls\",\"background\":true}", .id = "c1" } }, "\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"ls\",\"run_in_background\":true},\"tool_use_id\":\"c1\",\"cx_tool_name\":\"shell\"}" },
        .{ .{ .pre_tool_use = .{ .cx_name = "apply_patch", .args_json = "{\"patch\":\"p\"}", .id = "c2" } }, "\"tool_name\":\"apply_patch\",\"tool_input\":{\"patch\":\"p\"},\"tool_use_id\":\"c2\",\"cx_tool_name\":\"apply_patch\"}" },
        .{ .{ .post_tool_use = .{ .tool = .{ .cx_name = "read", .args_json = "{\"path\":\"a\"}", .id = "c3" }, .content = "text", .ok = false } }, "\"tool_input\":{\"file_path\":\"a\"},\"tool_use_id\":\"c3\",\"cx_tool_name\":\"read\",\"tool_response\":{\"content\":\"text\",\"status\":\"failed\"}}" },
        .{ .{ .pre_compact = .{ .trigger = "manual", .custom_instructions = "keep the API" } }, "\"trigger\":\"manual\",\"custom_instructions\":\"keep the API\"}" },
        .{ .{ .stop = .{ .stop_hook_active = true } }, "\"hook_event_name\":\"Stop\",\"permission_mode\":\"auto\",\"stop_hook_active\":true}" },
        .{ .{ .notification = .{ .message = "May cx run shell?" } }, "\"hook_event_name\":\"Notification\",\"permission_mode\":\"auto\",\"message\":\"May cx run shell?\"}" },
        .{ .{ .subagent_stop = .{ .stop_hook_active = false, .parent_session_id = "p1", .agent = "explore" } }, "\"hook_event_name\":\"SubagentStop\",\"permission_mode\":\"auto\",\"stop_hook_active\":false,\"parent_session_id\":\"p1\",\"agent\":\"explore\"}" },
        .{ .{ .pre_tool_use = .{ .cx_name = "task", .args_json = "{\"description\":\"d\",\"prompt\":\"p\",\"agent\":\"explore\"}", .id = "c4" } }, "\"tool_name\":\"Task\",\"tool_input\":{\"description\":\"d\",\"prompt\":\"p\",\"subagent_type\":\"explore\"},\"tool_use_id\":\"c4\",\"cx_tool_name\":\"task\"}" },
    }) |c| {
        const p = try build(a, common_test, c[0]);
        errdefer std.debug.print("{s}\n", .{p});
        try std.testing.expect(std.mem.startsWith(u8, p, "{\"session_id\":\"abc\",\"transcript_path\":\"/h/sessions/x/abc/log.jsonl\",\"cwd\":\"/repo\",\"hook_event_name\":"));
        try std.testing.expect(std.mem.endsWith(u8, p, c[1]));
    }
}

test "R13: a 2 MiB write is cut to fit 1 MiB, with a marker, and the rest is whole" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const big = try a.alloc(u8, 2 << 20);
    @memset(big, 'x');
    big[0] = '"'; // escaped in JSON: two bytes
    const args = try std.json.Stringify.valueAlloc(a, .{ .path = "a.txt", .content = big }, .{});
    const p = try build(a, common_test, .{ .pre_tool_use = .{ .cx_name = "write", .args_json = args, .id = "c1" } });
    try std.testing.expect(p.len <= max_bytes);
    try std.testing.expect(p.len > max_bytes - 1024);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, p, .{});
    const input = v.object.get("tool_input").?.object;
    try std.testing.expectEqualStrings("a.txt", input.get("file_path").?.string);
    const content = input.get("content").?.string;
    try std.testing.expect(std.mem.indexOf(u8, content, "…[cut ") != null);
    try std.testing.expect(std.mem.endsWith(u8, content, " bytes]"));
    try std.testing.expectEqualStrings("write", v.object.get("cx_tool_name").?.string);
    // A prompt too, and a tool's response.
    const q = try build(a, common_test, .{ .user_prompt_submit = .{ .prompt = big } });
    try std.testing.expect(q.len <= max_bytes);
    const r = try build(a, common_test, .{ .post_tool_use = .{ .tool = .{ .cx_name = "read", .args_json = "{\"path\":\"a\"}", .id = "c" }, .content = big, .ok = true } });
    try std.testing.expect(r.len <= max_bytes);
    try std.testing.expect(std.mem.indexOf(u8, r, "\"status\":\"ok\"") != null);
}

test "R13: very many small values go as a whole, and what is not cut is never cut" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var args: std.ArrayList(u8) = .empty;
    try args.appendSlice(a, "{\"todos\":[");
    for (0..60_000) |i| try args.print(a, "{s}{{\"content\":\"x\",\"status\":\"pending\"}}", .{if (i > 0) "," else ""});
    try args.appendSlice(a, "]}");
    const p = try build(a, common_test, .{ .pre_tool_use = .{ .cx_name = "todo", .args_json = args.items, .id = "c1" } });
    try std.testing.expect(p.len <= max_bytes);
    try std.testing.expect(std.mem.indexOf(u8, p, "\"tool_input\":\"…[cut: too large]\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, p, "\"tool_name\":\"TodoWrite\"") != null);
}

/// `{"todos":[...]}` with `n` items whose content is `len` bytes, as strings or as todo objects.
fn manyStrings(a: std.mem.Allocator, n: usize, len: usize, objects: bool) ![]const u8 {
    var args: std.ArrayList(u8) = .empty;
    try args.appendSlice(a, "{\"todos\":[");
    const one = try a.alloc(u8, len);
    @memset(one, 'y');
    for (0..n) |i| {
        if (i > 0) try args.append(a, ',');
        if (objects) try args.print(a, "{{\"content\":\"{s}\",\"status\":\"pending\"}}", .{one}) else try args.print(a, "\"{s}\"", .{one});
    }
    try args.appendSlice(a, "]}");
    return args.items;
}

test "R13: many medium strings are cut in bounded work, and the cap holds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // 25,000 todos of 50 bytes: cutting each cannot make it fit, so the input goes as a whole.
    const p = try build(a, common_test, .{ .pre_tool_use = .{ .cx_name = "todo", .args_json = try manyStrings(a, 25_000, 50, true), .id = "c1" } });
    try std.testing.expect(p.len <= max_bytes);
    try std.testing.expect(std.mem.indexOf(u8, p, "\"tool_input\":\"…[cut: too large]\"") != null);
    // 15,000 strings of 80 bytes: cuts are enough, and the input stays a list.
    const q = try build(a, common_test, .{ .pre_tool_use = .{ .cx_name = "todo", .args_json = try manyStrings(a, 15_000, 80, false), .id = "c1" } });
    try std.testing.expect(q.len <= max_bytes);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, q, .{});
    const todos = v.object.get("tool_input").?.object.get("todos").?.array.items;
    try std.testing.expectEqual(@as(usize, 15_000), todos.len);
    try std.testing.expect(std.mem.indexOf(u8, todos[0].string, "…[cut ") != null);
}

test "R13: compaction instructions and a notification's message are cut too" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const big = try a.alloc(u8, 2 << 20);
    @memset(big, 'z');
    for ([_]struct { Specific, []const u8 }{
        .{ .{ .pre_compact = .{ .trigger = "manual", .custom_instructions = big } }, "custom_instructions" },
        .{ .{ .notification = .{ .message = big } }, "message" },
    }) |c| {
        const p = try build(a, common_test, c[0]);
        try std.testing.expect(p.len <= max_bytes);
        try std.testing.expect(p.len > max_bytes - 1024);
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, p, .{});
        try std.testing.expect(std.mem.endsWith(u8, v.object.get(c[1]).?.string, " bytes]"));
    }
}

test "R13: a provider's 2 MiB tool_use_id, or any other long field, is cut and the cap holds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const big = try a.alloc(u8, 2 << 20);
    @memset(big, 'i');
    big[0] = 0x01; // six bytes in JSON
    for ([_]Specific{
        .{ .pre_tool_use = .{ .cx_name = "shell", .args_json = "{\"command\":\"ls\"}", .id = big } },
        .{ .post_tool_use = .{ .tool = .{ .cx_name = "read", .args_json = "{\"path\":\"a\"}", .id = big }, .content = big, .ok = true } },
        .{ .pre_compact = .{ .trigger = big, .custom_instructions = big } },
        .{ .session_start = .{ .source = big } },
    }) |s| {
        const p = try build(a, .{ .session_id = big, .transcript_path = big, .cwd = big, .permission_mode = big }, s);
        try std.testing.expect(p.len <= max_bytes);
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, p, .{});
        const id = v.object.get("session_id").?.string;
        try std.testing.expect(id.len <= max_field_bytes + marker_room);
        try std.testing.expect(std.mem.endsWith(u8, id, " bytes]"));
    }
    // A short field is whole.
    const q = try build(a, common_test, .{ .pre_tool_use = .{ .cx_name = "shell", .args_json = "{}", .id = big[1 .. max_field_bytes + 1] } });
    try std.testing.expect(std.mem.indexOf(u8, q, big[1 .. max_field_bytes + 1]) != null);
}
