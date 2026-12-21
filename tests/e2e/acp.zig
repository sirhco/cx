//! `cx acp` end to end (M3c): a scripted JSON-RPC client over pipes against the fake provider.
//! Every line cx writes to stdout must be one JSON value; `Client.next` fails the test otherwise.
const std = @import("std");
const posix = std.posix;
const H = @import("harness.zig");
const T = std.testing;

const wait_ms: i64 = 20_000;

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

const Client = struct {
    p: *H.Project,
    child: std.process.Child,
    err_name: []const u8,
    buf: std.ArrayList(u8) = .empty,
    next_id: i64 = 1,
    /// Every message read so far, in order.
    seen: std.ArrayList(std.json.ObjectMap) = .empty,

    fn start(p: *H.Project, args: []const []const u8) !*Client {
        const a = p.arena.allocator();
        p.seq += 1;
        const err_name = try std.fmt.allocPrint(a, "acp-err-{d}.txt", .{p.seq});
        const err_f = try p.tmp.dir.createFile(p.io, err_name, .{});
        defer err_f.close(p.io);
        const argv = try a.alloc([]const u8, args.len + 2);
        argv[0] = p.bin;
        argv[1] = "acp";
        @memcpy(argv[2..], args);
        const c = try a.create(Client);
        c.* = .{
            .p = p,
            .err_name = err_name,
            .child = try std.process.spawn(p.io, .{
                .argv = argv,
                .cwd = .{ .path = p.repo },
                .environ_map = &p.env,
                .stdin = .pipe,
                .stdout = .pipe,
                .stderr = .{ .file = err_f },
            }),
        };
        return c;
    }

    /// Starts cx and initializes.
    fn open(p: *H.Project, args: []const []const u8) !*Client {
        const c = try start(p, args);
        const r = try c.response(try c.request("initialize", "{\"protocolVersion\":1,\"clientCapabilities\":{}}"));
        try T.expect(r.get("result") != null);
        return c;
    }

    fn deinit(c: *Client) void {
        if (c.child.stdin) |f| {
            f.close(c.p.io);
            c.child.stdin = null;
        }
        H.stopBounded(&c.child, 5_000);
        c.buf.deinit(c.p.gpa);
    }

    fn send(c: *Client, line: []const u8) !void {
        try c.child.stdin.?.writeStreamingAll(c.p.io, line);
        try c.child.stdin.?.writeStreamingAll(c.p.io, "\n");
    }

    fn request(c: *Client, method: []const u8, params: []const u8) !i64 {
        const id = c.next_id;
        c.next_id += 1;
        try c.send(try std.fmt.allocPrint(c.p.arena.allocator(), "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}", .{ id, method, params }));
        return id;
    }

    fn notify(c: *Client, method: []const u8, params: []const u8) !void {
        try c.send(try std.fmt.allocPrint(c.p.arena.allocator(), "{{\"jsonrpc\":\"2.0\",\"method\":\"{s}\",\"params\":{s}}}", .{ method, params }));
    }

    /// Answers cx's request `id` (a `std.json.Value` integer) with `result`.
    fn answer(c: *Client, id: std.json.Value, result: []const u8) !void {
        try c.send(try std.fmt.allocPrint(c.p.arena.allocator(), "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}", .{ id.integer, result }));
    }

    /// The next line, which must be JSON.
    fn next(c: *Client, timeout_ms: i64) !std.json.ObjectMap {
        const a = c.p.arena.allocator();
        const deadline = std.Io.Timestamp.now(c.p.io, .awake).toMilliseconds() + timeout_ms;
        while (true) {
            if (std.mem.indexOfScalar(u8, c.buf.items, '\n')) |nl| {
                const line = try a.dupe(u8, c.buf.items[0..nl]);
                const rest = c.buf.items.len - nl - 1;
                std.mem.copyForwards(u8, c.buf.items[0..rest], c.buf.items[nl + 1 ..]);
                c.buf.shrinkRetainingCapacity(rest);
                const v = std.json.parseFromSliceLeaky(std.json.Value, a, line, .{}) catch {
                    std.debug.print("cx acp wrote a line that is not JSON: {s}\n", .{line});
                    return error.NotJson;
                };
                if (v != .object) return error.NotJson;
                try c.seen.append(a, v.object);
                return v.object;
            }
            const left = deadline - std.Io.Timestamp.now(c.p.io, .awake).toMilliseconds();
            if (left <= 0) return error.Timeout;
            var fds = [_]posix.pollfd{.{ .fd = c.child.stdout.?.handle, .events = posix.POLL.IN, .revents = 0 }};
            if (try posix.poll(&fds, @intCast(left)) == 0) return error.Timeout;
            var chunk: [65536]u8 = undefined;
            const n = try posix.read(c.child.stdout.?.handle, &chunk);
            if (n == 0) return error.EndOfStream;
            try c.buf.appendSlice(c.p.gpa, chunk[0..n]);
        }
    }

    fn isResponse(m: std.json.ObjectMap, id: i64) bool {
        if (m.get("method") != null) return false;
        const got = m.get("id") orelse return false;
        return got == .integer and got.integer == id;
    }

    /// Reads up to the response to `id`.
    fn response(c: *Client, id: i64) !std.json.ObjectMap {
        while (true) {
            const m = try c.next(wait_ms);
            if (isResponse(m, id)) return m;
        }
    }

    /// Reads up to cx's own request `method`.
    fn waitRequest(c: *Client, method: []const u8) !std.json.ObjectMap {
        while (true) {
            const m = try c.next(wait_ms);
            const got = m.get("method") orelse continue;
            if (m.get("id") != null and std.mem.eql(u8, got.string, method)) return m;
        }
    }

    /// Reads up to a `session/update` of `kind`.
    fn waitUpdate(c: *Client, kind: []const u8) !std.json.ObjectMap {
        while (true) {
            const m = try c.next(wait_ms);
            if (updateOf(m, kind)) |u| return u;
        }
    }

    /// The updates of `kind` seen so far.
    fn updates(c: *Client, a: std.mem.Allocator, kind: []const u8) ![]const std.json.ObjectMap {
        var out: std.ArrayList(std.json.ObjectMap) = .empty;
        for (c.seen.items) |m| if (updateOf(m, kind)) |u| try out.append(a, u);
        return out.items;
    }

    /// Closes stdin, reads stdout to its end (every line JSON), and returns the exit code.
    fn finish(c: *Client) !u8 {
        c.child.stdin.?.close(c.p.io);
        c.child.stdin = null;
        while (true) _ = c.next(wait_ms) catch |e| switch (e) {
            error.EndOfStream => break,
            else => return e,
        };
        return switch (try H.waitBounded(&c.child, wait_ms)) {
            .exited => |code| code,
            else => 255,
        };
    }

    fn stderr(c: *Client) ![]u8 {
        return c.p.tmp.dir.readFileAlloc(c.p.io, c.err_name, c.p.arena.allocator(), .limited(1 << 20));
    }

    /// `session/new` in `cwd` (the repo when null); returns the session id.
    fn newSession(c: *Client, cwd: ?[]const u8) ![]const u8 {
        const params = try std.fmt.allocPrint(c.p.arena.allocator(), "{{\"cwd\":\"{s}\",\"mcpServers\":[]}}", .{cwd orelse c.p.repo});
        const r = try c.response(try c.request("session/new", params));
        return r.get("result").?.object.get("sessionId").?.string;
    }

    fn prompt(c: *Client, session_id: []const u8, text: []const u8) !i64 {
        const a = c.p.arena.allocator();
        const params = try std.fmt.allocPrint(a, "{{\"sessionId\":\"{s}\",\"prompt\":[{{\"type\":\"text\",\"text\":\"{s}\"}}]}}", .{ session_id, text });
        return c.request("session/prompt", params);
    }

    fn sessionParams(c: *Client, session_id: []const u8) ![]const u8 {
        return std.fmt.allocPrint(c.p.arena.allocator(), "{{\"sessionId\":\"{s}\"}}", .{session_id});
    }
};

fn updateOf(m: std.json.ObjectMap, kind: []const u8) ?std.json.ObjectMap {
    const method = m.get("method") orelse return null;
    if (!std.mem.eql(u8, method.string, "session/update")) return null;
    const u = m.get("params").?.object.get("update").?.object;
    return if (std.mem.eql(u8, u.get("sessionUpdate").?.string, kind)) u else null;
}

fn stopReason(m: std.json.ObjectMap) []const u8 {
    return m.get("result").?.object.get("stopReason").?.string;
}

fn errorCode(m: std.json.ObjectMap) i64 {
    return m.get("error").?.object.get("code").?.integer;
}

fn chunkText(u: std.json.ObjectMap) []const u8 {
    return u.get("content").?.object.get("text").?.string;
}

const allow = "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"allow\"}}";

test "M3c R1: a usage error exits 2; --help lists acp; EOF exits 0" {
    const p = try H.Project.init("");
    defer p.deinit();
    const bad = try p.run(&.{ "acp", "--bogus" }, "");
    try T.expectEqual(@as(u8, 2), bad.code);
    try T.expect(contains(bad.stderr, "usage: cx acp"));
    try T.expectEqualStrings("", bad.stdout);
    const help = try p.run(&.{"--help"}, null);
    try T.expect(contains(help.stdout, "cx acp"));
    const eof = try p.run(&.{"acp"}, "");
    try T.expectEqual(@as(u8, 0), eof.code);
    try T.expectEqualStrings("", eof.stdout);
}

test "M3c R2, R13: initialize first; bad lines get null-id errors and the server goes on" {
    const p = try H.Project.init("");
    defer p.deinit();
    const c = try Client.start(p, &.{});
    defer c.deinit();
    const early = try c.response(try c.request("session/new", "{\"cwd\":\"/\",\"mcpServers\":[]}"));
    try T.expectEqual(@as(i64, -32600), errorCode(early));
    const init = try c.response(try c.request("initialize", "{\"protocolVersion\":5,\"clientCapabilities\":{}}"));
    const result = init.get("result").?.object;
    try T.expectEqual(@as(i64, 1), result.get("protocolVersion").?.integer);
    try T.expect(result.get("agentCapabilities").?.object.get("loadSession").?.bool);
    try T.expectEqualStrings("cx", result.get("agentInfo").?.object.get("name").?.string);
    try c.send("this is not json");
    const bad = try c.next(wait_ms);
    try T.expect(bad.get("id").? == .null);
    try T.expectEqual(@as(i64, -32700), errorCode(bad));
    try c.send("{\"jsonrpc\":\"2.0\",\"result\":{}}");
    try T.expectEqual(@as(i64, -32600), errorCode(try c.next(wait_ms)));
    // R13: a line of 4 MiB + 1 bytes is refused, and the next one is read.
    const big = try p.arena.allocator().alloc(u8, 4 * 1024 * 1024 + 1);
    @memset(big, ' ');
    big[0] = '[';
    big[big.len - 1] = ']';
    try c.send(big);
    const refused = try c.next(wait_ms);
    try T.expect(refused.get("id").? == .null);
    try T.expectEqual(@as(i64, -32600), errorCode(refused));
    try T.expectEqual(@as(i64, -32601), errorCode(try c.response(try c.request("session/fly", "{}"))));
    try T.expectEqual(@as(u8, 0), try c.finish());
}

test "M3c R3, R5, R6, R10: a new session, a streamed reply, a read card, and end_turn" {
    const p = try H.Project.init(
        "{\"text\":\"Hi there\"}\n" ++
            "{\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"a.txt\"}}]}\n{\"text\":\"read it\"}\n",
    );
    defer p.deinit();
    try p.writeFile("a.txt", "alpha\n");
    const c = try Client.open(p, &.{});
    defer c.deinit();
    const new = try c.response(try c.request("session/new", try std.fmt.allocPrint(p.arena.allocator(), "{{\"cwd\":\"{s}\",\"mcpServers\":[{{\"name\":\"x\",\"command\":\"y\",\"args\":[],\"env\":[]}}]}}", .{p.repo})));
    const r = new.get("result").?.object;
    const sid = r.get("sessionId").?.string;
    try T.expectEqualStrings("ask", r.get("modes").?.object.get("currentModeId").?.string);
    try T.expectEqual(@as(usize, 2), r.get("configOptions").?.array.items.len);
    const cmds = try c.waitUpdate("available_commands_update");
    try T.expectEqualStrings("compact", cmds.get("availableCommands").?.array.items[0].object.get("name").?.string);
    try T.expect(contains(try c.stderr(), "MCP servers are not started"));

    const id = try c.prompt(sid, "hello");
    try T.expectEqualStrings("end_turn", stopReason(try c.response(id)));
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    var text: std.ArrayList(u8) = .empty;
    for (try c.updates(arena.allocator(), "agent_message_chunk")) |u| try text.appendSlice(arena.allocator(), chunkText(u));
    try T.expectEqualStrings("Hi there", text.items);
    try T.expect(contains(try p.fakeLog(), "\"last_user\":\"hello\""));

    const id2 = try c.prompt(sid, "read a.txt");
    try T.expectEqualStrings("end_turn", stopReason(try c.response(id2)));
    const card = (try c.updates(arena.allocator(), "tool_call"))[0];
    try T.expectEqualStrings("read", card.get("kind").?.string);
    try T.expect(std.mem.startsWith(u8, card.get("toolCallId").?.string, "2-"));
    try T.expect(std.mem.endsWith(u8, card.get("locations").?.array.items[0].object.get("path").?.string, "/repo/a.txt"));
    const finals = try c.updates(arena.allocator(), "tool_call_update");
    const last = finals[finals.len - 1];
    try T.expectEqualStrings("completed", last.get("status").?.string);
    try T.expect(contains(last.get("content").?.array.items[0].object.get("content").?.object.get("text").?.string, "alpha"));
}

test "M3c R3: a bad cwd is -32602 and makes nothing" {
    const p = try H.Project.init("");
    defer p.deinit();
    const c = try Client.open(p, &.{});
    defer c.deinit();
    for ([_][]const u8{ "relative", "/nonexistent/cx-acp-test" }) |cwd| {
        const params = try std.fmt.allocPrint(p.arena.allocator(), "{{\"cwd\":\"{s}\",\"mcpServers\":[]}}", .{cwd});
        try T.expectEqual(@as(i64, -32602), errorCode(try c.response(try c.request("session/new", params))));
    }
    const sessions_dir = try std.fs.path.join(p.arena.allocator(), &.{ p.home, "sessions" });
    try T.expectError(error.FileNotFound, std.Io.Dir.cwd().access(p.io, sessions_dir, .{}));
}

test "M3c R6, R7: a write asks with its diff; Allow writes and the card shows the diff; Deny fails the call" {
    const p = try H.Project.init(
        "{\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"n.txt\",\"content\":\"new\"}}]}\n{\"text\":\"wrote\"}\n" ++
            "{\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"m.txt\",\"content\":\"no\"}}]}\n{\"text\":\"denied\"}\n",
    );
    defer p.deinit();
    const c = try Client.open(p, &.{});
    defer c.deinit();
    const sid = try c.newSession(null);
    const id = try c.prompt(sid, "write n");
    const ask = try c.waitRequest("session/request_permission");
    const params = ask.get("params").?.object;
    const call = params.get("toolCall").?.object;
    try T.expectEqualStrings("edit", call.get("kind").?.string);
    const diff = call.get("content").?.array.items[call.get("content").?.array.items.len - 1].object;
    try T.expectEqualStrings("diff", diff.get("type").?.string);
    try T.expectEqualStrings("new", diff.get("newText").?.string);
    const options = params.get("options").?.array.items;
    try T.expectEqualStrings("allow", options[0].object.get("optionId").?.string);
    try T.expectEqualStrings("deny", options[options.len - 1].object.get("optionId").?.string);
    try c.answer(ask.get("id").?, allow);
    try T.expectEqualStrings("end_turn", stopReason(try c.response(id)));
    try T.expect(try p.fileExists("n.txt"));
    // R6: tool_call (pending), the question, in_progress, then completed.
    var order: std.ArrayList([]const u8) = .empty;
    for (c.seen.items) |m| {
        const method = (m.get("method") orelse continue).string;
        if (std.mem.eql(u8, method, "session/request_permission")) try order.append(p.arena.allocator(), "ask");
        if (updateOf(m, "tool_call")) |u| try order.append(p.arena.allocator(), u.get("status").?.string);
        if (updateOf(m, "tool_call_update")) |u| if (u.get("status")) |st| try order.append(p.arena.allocator(), st.string);
    }
    try T.expectEqual(@as(usize, 4), order.items.len);
    for ([_][]const u8{ "pending", "ask", "in_progress", "completed" }, order.items) |w, g| try T.expectEqualStrings(w, g);
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const finals = try c.updates(arena.allocator(), "tool_call_update");
    var saw_diff = false;
    for (finals) |u| if (u.get("content")) |content| for (content.array.items) |x| {
        if (std.mem.eql(u8, x.object.get("type").?.string, "diff")) saw_diff = true;
    };
    try T.expect(saw_diff);

    const id2 = try c.prompt(sid, "write m");
    const ask2 = try c.waitRequest("session/request_permission");
    try c.answer(ask2.get("id").?, "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"deny\"}}");
    try T.expectEqualStrings("end_turn", stopReason(try c.response(id2)));
    try T.expect(!try p.fileExists("m.txt"));
    const after = try c.updates(arena.allocator(), "tool_call_update");
    try T.expectEqualStrings("failed", after[after.len - 1].get("status").?.string);
}

test "M3c R7, R8: a project approval in one session holds in another; modes are per session" {
    const p = try H.Project.init(
        "{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"ls\"}}]}\n{\"text\":\"a\"}\n" ++
            "{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"ls\"}}]}\n{\"text\":\"b\"}\n" ++
            "{\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"auto.txt\",\"content\":\"x\"}}]}\n{\"text\":\"c\"}\n",
    );
    defer p.deinit();
    const c = try Client.open(p, &.{});
    defer c.deinit();
    const a_id = try c.newSession(null);
    const b_id = try c.newSession(null);
    const first = try c.prompt(a_id, "list");
    const ask = try c.waitRequest("session/request_permission");
    var project_offered = false;
    for (ask.get("params").?.object.get("options").?.array.items) |o| {
        if (std.mem.eql(u8, o.object.get("optionId").?.string, "allow_project")) project_offered = true;
    }
    try T.expect(project_offered);
    try c.answer(ask.get("id").?, "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"allow_project\"}}");
    try T.expectEqualStrings("end_turn", stopReason(try c.response(first)));
    // B asks nothing: it loads the approval at its turn's start.
    const second = try c.prompt(b_id, "list again");
    while (true) {
        const m = try c.next(wait_ms);
        if (m.get("method")) |method| try T.expect(!std.mem.eql(u8, method.string, "session/request_permission"));
        if (Client.isResponse(m, second)) {
            try T.expectEqualStrings("end_turn", stopReason(m));
            break;
        }
    }
    const set = try c.response(try c.request("session/set_mode", try std.fmt.allocPrint(p.arena.allocator(), "{{\"sessionId\":\"{s}\",\"modeId\":\"auto\"}}", .{a_id})));
    try T.expect(set.get("result") != null);
    try T.expectEqualStrings("auto", (try c.updates(p.arena.allocator(), "current_mode_update"))[0].get("currentModeId").?.string);
    try T.expect((try c.updates(p.arena.allocator(), "config_option_update")).len >= 1);
    // R8: in auto, the next write runs without asking.
    const third = try c.prompt(a_id, "write in auto");
    while (true) {
        const m = try c.next(wait_ms);
        if (m.get("method")) |method| try T.expect(!std.mem.eql(u8, method.string, "session/request_permission"));
        if (Client.isResponse(m, third)) break;
    }
    try T.expect(try p.fileExists("auto.txt"));
    const b_load = try c.response(try c.request("session/load", try std.fmt.allocPrint(p.arena.allocator(), "{{\"sessionId\":\"{s}\",\"cwd\":\"{s}\",\"mcpServers\":[]}}", .{ b_id, p.repo })));
    try T.expectEqualStrings("ask", b_load.get("result").?.object.get("modes").?.object.get("currentModeId").?.string);
    try T.expectEqual(@as(i64, -32602), errorCode(try c.response(try c.request("session/set_mode", try std.fmt.allocPrint(p.arena.allocator(), "{{\"sessionId\":\"{s}\",\"modeId\":\"yolo\"}}", .{a_id})))));
}

test "M3c R9: the model list has the config's models; a chosen model runs the next turn; unknown ones are refused" {
    const p = try H.Project.init("{\"text\":\"from n\"}\n");
    defer p.deinit();
    try p.env.put("CX_CONFIG_CONTENT", "{\"model\":\"fake/m\",\"provider\":{\"fake\":{\"models\":[\"m\",\"n\"]}}}");
    const c = try Client.open(p, &.{});
    defer c.deinit();
    const new = try c.response(try c.request("session/new", try std.fmt.allocPrint(p.arena.allocator(), "{{\"cwd\":\"{s}\",\"mcpServers\":[]}}", .{p.repo})));
    const r = new.get("result").?.object;
    const sid = r.get("sessionId").?.string;
    const model = r.get("configOptions").?.array.items[1].object;
    try T.expectEqualStrings("fake/m", model.get("currentValue").?.string);
    var has_n = false;
    for (model.get("options").?.array.items) |o| has_n = has_n or std.mem.eql(u8, o.object.get("value").?.string, "fake/n");
    try T.expect(has_n);
    const set = try c.response(try c.request("session/set_config_option", try std.fmt.allocPrint(p.arena.allocator(), "{{\"sessionId\":\"{s}\",\"configId\":\"model\",\"value\":\"fake/n\"}}", .{sid})));
    try T.expectEqualStrings("fake/n", set.get("result").?.object.get("configOptions").?.array.items[1].object.get("currentValue").?.string);
    try T.expect((try c.updates(p.arena.allocator(), "config_option_update")).len >= 1);
    try T.expectEqualStrings("end_turn", stopReason(try c.response(try c.prompt(sid, "go"))));
    try T.expect(contains(try p.fakeLog(), "\"model\":\"n\""));
    const bad = try c.response(try c.request("session/set_config_option", try std.fmt.allocPrint(p.arena.allocator(), "{{\"sessionId\":\"{s}\",\"configId\":\"model\",\"value\":\"fake/zzz\"}}", .{sid})));
    try T.expectEqual(@as(i64, -32602), errorCode(bad));
}

test "M3c R4: load in a new process replays the history and restores the mode and model; unknown ids are -32002" {
    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"a.txt\"}}]}\n{\"text\":\"one\"}\n");
    defer p.deinit();
    try p.writeFile("a.txt", "alpha\n");
    const sid = sid: {
        const c = try Client.open(p, &.{});
        defer c.deinit();
        const sid = try p.arena.allocator().dupe(u8, try c.newSession(null));
        try T.expectEqualStrings("end_turn", stopReason(try c.response(try c.prompt(sid, "first"))));
        _ = try c.response(try c.request("session/set_mode", try std.fmt.allocPrint(p.arena.allocator(), "{{\"sessionId\":\"{s}\",\"modeId\":\"auto\"}}", .{sid})));
        try T.expectEqual(@as(u8, 0), try c.finish());
        break :sid sid;
    };
    // R4 (D1): the recorded model wins over --model, which only picks new sessions' model.
    const c = try Client.open(p, &.{ "--model", "fake/flag" });
    defer c.deinit();
    const id = try c.request("session/load", try std.fmt.allocPrint(p.arena.allocator(), "{{\"sessionId\":\"{s}\",\"cwd\":\"{s}\",\"mcpServers\":[]}}", .{ sid, p.repo }));
    const r = try c.response(id);
    try T.expectEqualStrings("auto", r.get("result").?.object.get("modes").?.object.get("currentModeId").?.string);
    try T.expectEqualStrings("fake/m", r.get("result").?.object.get("configOptions").?.array.items[1].object.get("currentValue").?.string);
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    try T.expectEqualStrings("first", chunkText((try c.updates(arena.allocator(), "user_message_chunk"))[0]));
    try T.expectEqualStrings("one", chunkText((try c.updates(arena.allocator(), "agent_message_chunk"))[0]));
    const card = (try c.updates(arena.allocator(), "tool_call"))[0];
    try T.expectEqualStrings("1-", card.get("toolCallId").?.string[0..2]);
    try T.expectEqualStrings("completed", (try c.updates(arena.allocator(), "tool_call_update"))[0].get("status").?.string);
    _ = try c.waitUpdate("available_commands_update");
    const unknown = try c.response(try c.request("session/load", try std.fmt.allocPrint(p.arena.allocator(), "{{\"sessionId\":\"ffffffffffffffffffff\",\"cwd\":\"{s}\",\"mcpServers\":[]}}", .{p.repo})));
    try T.expectEqual(@as(i64, -32002), errorCode(unknown));
}

test "M3c R5: a model without a credential fails the prompt with -32603 and a reason" {
    const p = try H.Project.init("");
    defer p.deinit();
    const c = try Client.open(p, &.{ "--model", "anthropic/claude-haiku-5-5" });
    defer c.deinit();
    const sid = try c.newSession(null);
    const r = try c.response(try c.prompt(sid, "hi"));
    try T.expectEqual(@as(i64, -32603), errorCode(r));
    const message = r.get("error").?.object.get("message").?.string;
    try T.expect(contains(message, "no API key for anthropic"));
}

test "M3c R10: /compact runs as a command, not a turn" {
    const p = try H.Project.init("{\"text\":\"a\"}\n{\"text\":\"b\"}\n{\"text\":\"c\"}\n{\"text\":\"S\"}\n");
    defer p.deinit();
    try p.env.put("CX_CONFIG_CONTENT", "{\"model\":\"fake/m\",\"compaction\":{\"auto\":false}}");
    const c = try Client.open(p, &.{});
    defer c.deinit();
    const sid = try c.newSession(null);
    try T.expectEqualStrings("end_turn", stopReason(try c.response(try c.prompt(sid, "/compact"))));
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    var notes: usize = 0;
    for (try c.updates(arena.allocator(), "agent_message_chunk")) |u| notes += @intFromBool(contains(chunkText(u), "_cx: nothing to compact"));
    try T.expectEqual(@as(usize, 1), notes);
    for ([_][]const u8{ "one", "two", "three" }) |t| try T.expectEqualStrings("end_turn", stopReason(try c.response(try c.prompt(sid, t))));
    try T.expectEqualStrings("end_turn", stopReason(try c.response(try c.prompt(sid, "/compact the parser"))));
    var compacted = false;
    for (try c.updates(arena.allocator(), "agent_message_chunk")) |u| compacted = compacted or contains(chunkText(u), "_cx: compacted");
    try T.expect(compacted);
    // "/compact" went to no model as a user message.
    try T.expect(!contains(try p.fakeLog(), "\"last_user\":\"/compact"));
}

/// Waits until the fake provider has logged a request whose last user message is `text`.
fn waitRequestFor(p: *H.Project, text: []const u8) !void {
    const needle = try std.fmt.allocPrint(p.arena.allocator(), "\"last_user\":\"{s}\"", .{text});
    for (0..2000) |_| {
        if (contains(p.fakeLog() catch "", needle)) return;
        try p.io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.Timeout;
}

test "M3c R5, R12: a second prompt is busy; cancel stops streaming fast and drops a waiting prompt at once" {
    const p = try H.Project.init("{\"sleep_ms\":30000,\"text\":\"never\"}\n");
    defer p.deinit();
    const c = try Client.open(p, &.{});
    defer c.deinit();
    const a_id = try c.newSession(null);
    const b_id = try c.newSession(null);
    const running = try c.prompt(a_id, "stream");
    try waitRequestFor(p, "stream");
    // R5: one prompt at a time in a session.
    try T.expectEqual(@as(i64, -32600), errorCode(try c.response(try c.prompt(a_id, "again"))));
    // R12: a waiting prompt leaves the line at once.
    const waiting = try c.prompt(b_id, "after");
    try c.notify("session/cancel", try c.sessionParams(b_id));
    try T.expectEqualStrings("cancelled", stopReason(try c.response(waiting)));
    const t0 = std.Io.Timestamp.now(p.io, .awake).toMilliseconds();
    try c.notify("session/cancel", try c.sessionParams(a_id));
    const r = try c.response(running);
    const ms = std.Io.Timestamp.now(p.io, .awake).toMilliseconds() - t0;
    try T.expectEqualStrings("cancelled", stopReason(r));
    // The spec's budget is 500 ms inside cx; the rest is slack for pipes on a loaded CI machine.
    try T.expect(ms < 1000);
    // A cancel of an idle session is ignored.
    try c.notify("session/cancel", try c.sessionParams(a_id));
    try T.expectEqual(@as(u8, 0), try c.finish());
}

test "M3c R12: cancel during a running command stops it fast" {
    const p = try H.Project.init(
        "{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"sleep 30\"}}]}\n{\"text\":\"never\"}\n",
    );
    defer p.deinit();
    const c = try Client.open(p, &.{ "--mode", "full-access" });
    defer c.deinit();
    const sid = try c.newSession(null);
    const running = try c.prompt(sid, "sleep");
    while (true) {
        const u = try c.waitUpdate("tool_call_update");
        if (u.get("status")) |st| if (std.mem.eql(u8, st.string, "in_progress")) break;
    }
    const t0 = std.Io.Timestamp.now(p.io, .awake).toMilliseconds();
    try c.notify("session/cancel", try c.sessionParams(sid));
    try T.expectEqualStrings("cancelled", stopReason(try c.response(running)));
    try T.expect(std.Io.Timestamp.now(p.io, .awake).toMilliseconds() - t0 < 1000);
}

test "M3c R14: a prompt of session B sent during A's turn finishes after A's" {
    const p = try H.Project.init("{\"sleep_ms\":1000,\"text\":\"a\"}\n{\"text\":\"b\"}\n");
    defer p.deinit();
    const c = try Client.open(p, &.{});
    defer c.deinit();
    const a_id = try c.newSession(null);
    const b_id = try c.newSession(null);
    const first = try c.prompt(a_id, "one");
    try waitRequestFor(p, "one");
    const second = try c.prompt(b_id, "two");
    var order: [2]i64 = undefined;
    var n: usize = 0;
    while (n < 2) {
        const m = try c.next(wait_ms);
        if (Client.isResponse(m, first) or Client.isResponse(m, second)) {
            try T.expectEqualStrings("end_turn", stopReason(m));
            order[n] = m.get("id").?.integer;
            n += 1;
        }
    }
    try T.expectEqual(first, order[0]);
    try T.expectEqual(second, order[1]);
    try T.expectEqual(@as(u8, 0), try c.finish());
}

test "M3c R7, R12, R14: the reader answers during a permission wait; a cancel then ends the turn; EOF ends a running one" {
    const p = try H.Project.init(
        // The write's turn is cancelled during its question, so it plays no second step: the
        // script goes straight on to the next turn's command.
        "{\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"w.txt\",\"content\":\"x\"}}]}\n" ++
            "{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"sleep 30\"}}]}\n{\"text\":\"never\"}\n",
    );
    defer p.deinit();
    const c = try Client.open(p, &.{});
    defer c.deinit();
    const sid = try c.newSession(null);
    const id = try c.prompt(sid, "write");
    _ = try c.waitRequest("session/request_permission");
    // R14: the reader never waits on the turn.
    const again = try c.response(try c.request("initialize", "{\"protocolVersion\":1}"));
    try T.expect(again.get("result") != null);
    try c.notify("session/cancel", try c.sessionParams(sid));
    try T.expectEqualStrings("cancelled", stopReason(try c.response(id)));
    try T.expect(!try p.fileExists("w.txt"));
    // R1: EOF during a running turn cancels it, answers it, and exits 0.
    _ = try c.response(try c.request("session/set_mode", try std.fmt.allocPrint(p.arena.allocator(), "{{\"sessionId\":\"{s}\",\"modeId\":\"full-access\"}}", .{sid})));
    const last = try c.prompt(sid, "sleep");
    while (true) {
        const u = try c.waitUpdate("tool_call_update");
        if (u.get("status")) |s| if (std.mem.eql(u8, s.string, "in_progress")) break;
    }
    const t0 = std.Io.Timestamp.now(p.io, .awake).toMilliseconds();
    try T.expectEqual(@as(u8, 0), try c.finish());
    try T.expect(std.Io.Timestamp.now(p.io, .awake).toMilliseconds() - t0 < 5_000);
    var answered = false;
    for (c.seen.items) |m| if (Client.isResponse(m, last)) {
        answered = std.mem.eql(u8, stopReason(m), "cancelled");
    };
    try T.expect(answered);
}

test "M3c R1, R14: EOF while the model streams cancels the turn, answers it, and exits 0" {
    const p = try H.Project.init("{\"sleep_ms\":30000,\"text\":\"never\"}\n");
    defer p.deinit();
    const c = try Client.open(p, &.{});
    defer c.deinit();
    const sid = try c.newSession(null);
    const running = try c.prompt(sid, "stream");
    try waitRequestFor(p, "stream");
    const t0 = std.Io.Timestamp.now(p.io, .awake).toMilliseconds();
    try T.expectEqual(@as(u8, 0), try c.finish());
    try T.expect(std.Io.Timestamp.now(p.io, .awake).toMilliseconds() - t0 < 5_000);
    var answered = false;
    for (c.seen.items) |m| if (Client.isResponse(m, running)) {
        answered = std.mem.eql(u8, stopReason(m), "cancelled");
    };
    try T.expect(answered);
}

test "C1 R29: turn ids go on in a new process after /compact lowered the count; meta.json keeps acp_turn" {
    const p = try H.Project.init(
        "{\"text\":\"a\"}\n{\"text\":\"b\"}\n{\"text\":\"c\"}\n{\"text\":\"S\"}\n" ++
            "{\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"a.txt\"}}]}\n{\"text\":\"read it\"}\n",
    );
    defer p.deinit();
    try p.env.put("CX_CONFIG_CONTENT", "{\"model\":\"fake/m\",\"compaction\":{\"auto\":false}}");
    try p.writeFile("a.txt", "alpha\n");
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sid = sid: {
        const c = try Client.open(p, &.{});
        defer c.deinit();
        const sid = try a.dupe(u8, try c.newSession(null));
        // Turns 1 to 3, then turn 4: `/compact` leaves fewer user messages than turns.
        for ([_][]const u8{ "one", "two", "three" }) |t| try T.expectEqualStrings("end_turn", stopReason(try c.response(try c.prompt(sid, t))));
        try T.expectEqualStrings("end_turn", stopReason(try c.response(try c.prompt(sid, "/compact"))));
        try T.expectEqual(@as(u8, 0), try c.finish());
        break :sid sid;
    };
    const c = try Client.open(p, &.{});
    defer c.deinit();
    _ = try c.response(try c.request("session/load", try std.fmt.allocPrint(a, "{{\"sessionId\":\"{s}\",\"cwd\":\"{s}\",\"mcpServers\":[]}}", .{ sid, p.repo })));
    try T.expectEqualStrings("end_turn", stopReason(try c.response(try c.prompt(sid, "read a.txt"))));
    const card = (try c.updates(a, "tool_call"))[0];
    errdefer std.debug.print("toolCallId {s}\n", .{card.get("toolCallId").?.string});
    try T.expect(std.mem.startsWith(u8, card.get("toolCallId").?.string, "5-"));
    const meta_text = try std.Io.Dir.cwd().readFileAlloc(p.io, try std.fs.path.join(a, &.{ try p.sessionDir(), "meta.json" }), a, .limited(1 << 20));
    const meta = (try std.json.parseFromSliceLeaky(std.json.Value, a, meta_text, .{})).object;
    try T.expectEqual(@as(i64, 5), meta.get("acp_turn").?.integer);
}
