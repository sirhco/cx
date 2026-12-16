//! A fake MCP server for cx's tests (M3a), std only, never installed. It speaks JSON-RPC 2.0
//! over stdio, one message per line, driven by a JSON script: the path in argv[1], else in
//! `CX_FAKE_MCP_SCRIPT`. Every line it receives is appended to `log`, with `{"event": …}`
//! lines for its start, its replies and the end of stdin.
const std = @import("std");
const Io = std.Io;
const posix = std.posix;

const ToolDef = struct {
    name: []const u8,
    description: []const u8 = "Echoes its arguments.",
    /// Sent as `inputSchema` unchanged; `{"type":"object","properties":{}}` when null.
    schema: ?std.json.Value = null,
};

const Script = struct {
    /// `http`: streamable HTTP on 127.0.0.1; `sse`: the 2024-11-05 HTTP+SSE transport there
    /// (a POST to any other path than `/messages…` gets 405, a GET opens the event stream).
    mode: enum { stdio, http, sse } = .stdio,
    tools: []const ToolDef = &.{.{ .name = "echo" }},
    /// Adds the tools `t1` … `tN` ("Tool number N.") after `tools`.
    tool_count: u32 = 0,
    /// Bytes of padding in the schema of each generated tool (`"description"` of `x`s).
    schema_pad: u32 = 0,
    /// Never reads stdin: logs `{"event":"flood_started"}`, writes `flood_pings` ping requests
    /// (ids "p-1" …), then sleeps `linger_ms` and exits.
    never_read: bool = false,
    flood_pings: u32 = 0,
    /// From the second start counted in `state`, these instead of `tools`.
    tools_later: ?[]const ToolDef = null,
    /// A file that counts the starts.
    state: []const u8 = "",
    instructions: ?[]const u8 = null,
    version: []const u8 = "2025-06-18",
    /// Tools per `tools/list` page; 0: one page.
    page_size: u32 = 0,
    /// Every page names the same next cursor.
    repeat_cursor: bool = false,
    /// Waits this long before answering `initialize`.
    start_delay_ms: u32 = 0,
    /// Never answers `initialize`.
    mute: bool = false,
    /// After answering this many `tools/call`s, exits with code 3.
    crash_after_calls: u32 = 0,
    /// After answering this many `tools/call`s, sends `notifications/tools/list_changed`.
    list_changed_after_calls: u32 = 0,
    /// `tools/call` is answered with the JSON-RPC error -32000 "boom <tool> <arguments><env>".
    error_reply: bool = false,
    /// `tools/call`'s text is this many `x`.
    reply_bytes: u32 = 0,
    /// A tool that never answers.
    hang_tool: []const u8 = "",
    /// A request sent to cx (id "s-1") after `notifications/initialized`.
    server_request: []const u8 = "",
    /// Written to stderr at start, then ` NAME=value` for each name of `stderr_env`.
    stderr: []const u8 = "",
    stderr_env: []const []const u8 = &.{},
    /// Writes "B", this many - 2 `e`, and "E" to stderr at start.
    stderr_bytes: u32 = 0,
    /// Written to stdout as a line at start.
    raw_line: []const u8 = "",
    /// A line of this many `x` written to stdout at start.
    raw_line_bytes: u32 = 0,
    /// A file created at start.
    touch: []const u8 = "",
    log: []const u8 = "",
    /// Variables whose values the start line, and every tool's text, report.
    report_env: []const []const u8 = &.{},
    /// After stdin ends, waits this long before exiting.
    linger_ms: u32 = 0,
    /// http, sse: the file the listening port is written to, with a LF.
    port_file: []const u8 = "",
    /// http: replies as SSE bodies instead of JSON bodies.
    sse_replies: bool = false,
    /// http: the `Mcp-Session-Id` of the reply to `initialize`; null: none.
    session_id: ?[]const u8 = null,
    /// http, sse: every POST is answered with this status and no body; 0: none.
    status: u16 = 0,
    /// http, sse: every POST is answered with a 302 to another port.
    redirect: bool = false,
    /// sse: the `endpoint` event's data.
    endpoint: []const u8 = "/messages?session=1",
    /// http: a POST with a session id after this many `tools/call`s gets 404; 0: never.
    expire_session_after_calls: u32 = 0,
    /// http: a DELETE is logged and never answered.
    hang_delete: bool = false,
    /// http: a POSTed `notifications/cancelled` is logged and never answered (other
    /// notifications are, so that connecting still works).
    hang_notifications: bool = false,
    /// http: a `tools/call` is answered without its response: `sse`, an SSE body with only a
    /// notification; `json`, a JSON body holding a notification. "": answered.
    unanswered_calls: []const u8 = "",
};

const Fake = struct {
    io: Io,
    env: *const std.process.Environ.Map,
    s: Script,
    tools: []const ToolDef,
    calls: u32 = 0,
    log_fd: ?posix.fd_t = null,
    /// Set by `handle`: exit with this code once its replies are written.
    exit_code: ?u8 = null,
    /// http, sse: one request is handled at a time.
    mutex: Io.Mutex = .init,
    /// sse: the open event stream.
    stream: ?Io.net.Stream = null,

    fn logLine(f: *Fake, bytes: []const u8) void {
        const fd = f.log_fd orelse return;
        var buf: [64 * 1024]u8 = undefined;
        // One write per line, so that lines of two processes never mix.
        const n = @min(bytes.len, buf.len - 1);
        @memcpy(buf[0..n], bytes[0..n]);
        buf[n] = '\n';
        const file: Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
        file.writeStreamingAll(f.io, buf[0 .. n + 1]) catch {};
    }

    fn logEvent(f: *Fake, a: std.mem.Allocator, event: []const u8, method: []const u8) void {
        f.logLine(std.fmt.allocPrint(a, "{{\"event\":{f},\"method\":{f}}}", .{ std.json.fmt(event, .{}), std.json.fmt(method, .{}) }) catch return);
    }

    fn envText(f: *Fake, a: std.mem.Allocator) ![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        for (f.s.report_env) |name| try out.print(a, " {s}={s}", .{ name, f.env.get(name) orelse "" });
        return out.items;
    }

    /// The replies to one received line, in order.
    fn handle(f: *Fake, a: std.mem.Allocator, line: []const u8, out: *std.ArrayList([]const u8)) !void {
        f.logLine(line);
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, line, .{}) catch return;
        if (v != .object) return;
        const m = v.object.get("method") orelse return; // cx's answer to `server_request`: logged only
        if (m != .string) return;
        const method = m.string;
        const params = v.object.get("params");
        const id = v.object.get("id") orelse {
            if (std.mem.eql(u8, method, "notifications/initialized") and f.s.server_request.len > 0)
                try out.append(a, try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":\"s-1\",\"method\":{f}}}", .{std.json.fmt(f.s.server_request, .{})}));
            return;
        };
        const id_json = try std.json.Stringify.valueAlloc(a, id, .{});
        const before = out.items.len;
        if (std.mem.eql(u8, method, "initialize")) {
            if (f.s.mute) return;
            if (f.s.start_delay_ms > 0) try f.io.sleep(.fromMilliseconds(f.s.start_delay_ms), .awake);
            var result: std.ArrayList(u8) = .empty;
            try result.print(a, "{{\"protocolVersion\":{f},\"capabilities\":{{\"tools\":{{\"listChanged\":true}}}},\"serverInfo\":{{\"name\":\"fake\",\"version\":\"1\"}}", .{std.json.fmt(f.s.version, .{})});
            if (f.s.instructions) |i| try result.print(a, ",\"instructions\":{f}", .{std.json.fmt(i, .{})});
            try result.append(a, '}');
            try out.append(a, try reply(a, id_json, result.items));
        } else if (std.mem.eql(u8, method, "ping")) {
            try out.append(a, try reply(a, id_json, "{}"));
        } else if (std.mem.eql(u8, method, "tools/list")) {
            try out.append(a, try reply(a, id_json, try f.page(a, params)));
        } else if (std.mem.eql(u8, method, "tools/call")) {
            try f.call(a, id_json, params, out);
        } else {
            try out.append(a, try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32601,\"message\":\"Method not found\"}}}}", .{id_json}));
        }
        if (out.items.len > before) f.logEvent(a, "replied", method);
    }

    fn page(f: *Fake, a: std.mem.Allocator, params: ?std.json.Value) ![]const u8 {
        const total = f.tools.len + f.s.tool_count;
        var start: usize = 0;
        if (params) |p| if (p == .object) if (p.object.get("cursor")) |c| if (c == .string and c.string.len > 1) {
            start = std.fmt.parseInt(usize, c.string[1..], 10) catch 0;
        };
        const size = if (f.s.page_size == 0) total else f.s.page_size;
        const end = @min(total, start + size);
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, "{\"tools\":[");
        for (start..end) |i| {
            if (i > start) try out.append(a, ',');
            if (i < f.tools.len) {
                const t = f.tools[i];
                const schema = if (t.schema) |s| try std.json.Stringify.valueAlloc(a, s, .{}) else "{\"type\":\"object\",\"properties\":{}}";
                try out.print(a, "{{\"name\":{f},\"description\":{f},\"inputSchema\":{s}}}", .{ std.json.fmt(t.name, .{}), std.json.fmt(t.description, .{}), schema });
            } else {
                const n = i - f.tools.len + 1;
                const pad = try a.alloc(u8, f.s.schema_pad);
                @memset(pad, 'x');
                try out.print(a, "{{\"name\":\"t{d}\",\"description\":\"Tool number {d}.\",\"inputSchema\":{{\"type\":\"object\",\"description\":\"{s}\",\"properties\":{{}}}}}}", .{ n, n, pad });
            }
        }
        try out.append(a, ']');
        if (end < total) {
            const next = if (f.s.repeat_cursor) size else end;
            try out.print(a, ",\"nextCursor\":\"c{d}\"", .{next});
        }
        try out.append(a, '}');
        return out.items;
    }

    fn call(f: *Fake, a: std.mem.Allocator, id_json: []const u8, params: ?std.json.Value, out: *std.ArrayList([]const u8)) !void {
        const p = params orelse return;
        if (p != .object) return;
        const name = if (p.object.get("name")) |n| (if (n == .string) n.string else "") else "";
        const args = if (p.object.get("arguments")) |x| try std.json.Stringify.valueAlloc(a, x, .{}) else "{}";
        f.calls += 1;
        if (f.s.hang_tool.len > 0 and std.mem.eql(u8, name, f.s.hang_tool)) return;
        const said = try std.fmt.allocPrint(a, "{s} {s}{s}", .{ name, args, try f.envText(a) });
        if (f.s.error_reply) {
            try out.append(a, try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32000,\"message\":{f}}}}}", .{ id_json, std.json.fmt(try std.mem.concat(a, u8, &.{ "boom ", said }), .{}) }));
        } else {
            const text = if (f.s.reply_bytes > 0) blk: {
                const x = try a.alloc(u8, f.s.reply_bytes);
                @memset(x, 'x');
                break :blk x;
            } else said;
            const failed = std.mem.eql(u8, name, "fail");
            try out.append(a, try reply(a, id_json, try std.fmt.allocPrint(a, "{{\"content\":[{{\"type\":\"text\",\"text\":{f}}}],\"isError\":{}}}", .{ std.json.fmt(text, .{}), failed })));
        }
        if (f.calls == f.s.list_changed_after_calls) try out.append(a, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"}");
        if (f.calls == f.s.crash_after_calls) f.exit_code = 3;
    }
};

fn reply(a: std.mem.Allocator, id_json: []const u8, result_json: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{s}}}", .{ id_json, result_json });
}

fn openAppend(a: std.mem.Allocator, path: []const u8) !posix.fd_t {
    const z = try a.dupeSentinel(u8, path, 0);
    const rc = posix.system.open(z.ptr, .{ .ACCMODE = .WRONLY, .APPEND = true, .CREAT = true, .CLOEXEC = true }, @as(posix.mode_t, 0o644));
    if (posix.errno(rc) != .SUCCESS) return error.CannotOpenLog;
    return @intCast(rc);
}

/// The number of this start, counted in `path`.
fn bumpState(io: Io, a: std.mem.Allocator, path: []const u8) !u32 {
    const old = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64)) catch "0";
    const n = (std.fmt.parseInt(u32, std.mem.trim(u8, old, " \n"), 10) catch 0) + 1;
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = try std.fmt.allocPrint(a, "{d}\n", .{n}) });
    return n;
}

fn writeAll(io: Io, file: Io.File, bytes: []const u8) void {
    file.writeStreamingAll(io, bytes) catch std.process.exit(4);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const a = init.arena.allocator();
    var it = init.minimal.args.iterate();
    _ = it.next();
    const path = it.next() orelse init.environ_map.get("CX_FAKE_MCP_SCRIPT") orelse return error.NoScript;
    const text = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(16 << 20));
    const s = try std.json.parseFromSliceLeaky(Script, a, text, .{});
    var f: Fake = .{ .io = io, .env = init.environ_map, .s = s, .tools = s.tools };
    if (s.log.len > 0) f.log_fd = try openAppend(a, s.log);
    if (s.state.len > 0 and try bumpState(io, a, s.state) >= 2) if (s.tools_later) |later| {
        f.tools = later;
    };

    var start: std.ArrayList(u8) = .empty;
    const cwd = try std.process.currentPathAlloc(io, a);
    try start.print(a, "{{\"event\":\"start\",\"pid\":{d},\"cwd\":{f},\"path\":{f},\"env\":{{", .{ posix.system.getpid(), std.json.fmt(cwd, .{}), std.json.fmt(init.environ_map.get("PATH") orelse "", .{}) });
    for (s.report_env, 0..) |name, i| {
        if (i > 0) try start.append(a, ',');
        try start.print(a, "{f}:{f}", .{ std.json.fmt(name, .{}), std.json.fmt(init.environ_map.get(name), .{}) });
    }
    try start.appendSlice(a, "}}");
    f.logLine(start.items);
    if (s.touch.len > 0) try Io.Dir.cwd().writeFile(io, .{ .sub_path = s.touch, .data = "started\n" });

    const err_file = Io.File.stderr();
    if (s.stderr.len > 0 or s.stderr_env.len > 0) {
        var e: std.ArrayList(u8) = .empty;
        try e.appendSlice(a, s.stderr);
        for (s.stderr_env) |name| try e.print(a, " {s}={s}", .{ name, init.environ_map.get(name) orelse "" });
        try e.append(a, '\n');
        writeAll(io, err_file, e.items);
    }
    if (s.stderr_bytes >= 2) {
        const e = try a.alloc(u8, s.stderr_bytes);
        @memset(e, 'e');
        e[0] = 'B';
        e[e.len - 1] = 'E';
        writeAll(io, err_file, e);
    }

    const out_file = Io.File.stdout();
    if (s.raw_line.len > 0) writeAll(io, out_file, try std.mem.concat(a, u8, &.{ s.raw_line, "\n" }));
    if (s.raw_line_bytes > 0) {
        const x = try a.alloc(u8, s.raw_line_bytes + 1);
        @memset(x, 'x');
        x[x.len - 1] = '\n';
        writeAll(io, out_file, x);
    }

    switch (s.mode) {
        .stdio => try serveStdio(&f, init.gpa),
        .http, .sse => try serveHttp(&f, init.gpa),
    }
}

fn serveStdio(f: *Fake, gpa: std.mem.Allocator) !void {
    const io = f.io;
    if (f.s.never_read) {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        f.logLine("{\"event\":\"flood_started\"}");
        for (0..f.s.flood_pings) |i|
            writeAll(io, Io.File.stdout(), try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":\"p-{d}\",\"method\":\"ping\"}}\n", .{i + 1}));
        if (f.s.linger_ms > 0) try io.sleep(.fromMilliseconds(f.s.linger_ms), .awake);
        return;
    }
    const buf = try gpa.alloc(u8, 8 << 20);
    defer gpa.free(buf);
    var r = Io.File.stdin().readerStreaming(io, buf);
    const out_file = Io.File.stdout();
    while (r.interface.takeDelimiter('\n') catch null) |line| {
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var out: std.ArrayList([]const u8) = .empty;
        try f.handle(a, line, &out);
        for (out.items) |m| writeAll(io, out_file, try std.mem.concat(a, u8, &.{ m, "\n" }));
        if (f.exit_code) |code| std.process.exit(code);
    }
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    f.logEvent(arena.allocator(), "stdin_closed", "");
    if (f.s.linger_ms > 0) try io.sleep(.fromMilliseconds(f.s.linger_ms), .awake);
}

// ------------------------------------------------------------------ http and sse modes

const HttpRequest = struct {
    method: []const u8,
    path: []const u8,
    headers: []const [2][]const u8,
    body: []const u8,

    fn header(r: HttpRequest, name: []const u8) ?[]const u8 {
        for (r.headers) |h| if (std.ascii.eqlIgnoreCase(h[0], name)) return h[1];
        return null;
    }
};

fn serveHttp(f: *Fake, gpa: std.mem.Allocator) !void {
    const io = f.io;
    const addr = try Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var port_buf: [16]u8 = undefined;
    const port_text = try std.fmt.bufPrint(&port_buf, "{d}\n", .{server.socket.address.getPort()});
    if (f.s.port_file.len > 0) try Io.Dir.cwd().writeFile(io, .{ .sub_path = f.s.port_file, .data = port_text });
    var group: Io.Group = .init;
    defer group.cancel(io);
    while (true) {
        const conn = server.accept(io) catch |e| {
            if (@as(anyerror, e) == error.Canceled) return;
            continue;
        };
        group.concurrent(io, serveConn, .{ f, gpa, conn }) catch serveConn(f, gpa, conn);
    }
}

fn serveConn(f: *Fake, gpa: std.mem.Allocator, conn: Io.net.Stream) void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    answerHttp(f, arena.allocator(), conn) catch {};
    conn.close(f.io);
}

fn readRequest(a: std.mem.Allocator, r: *Io.Reader) !HttpRequest {
    const first = (try r.takeDelimiter('\n')) orelse return error.EndOfStream;
    var parts = std.mem.tokenizeScalar(u8, std.mem.trimEnd(u8, first, "\r"), ' ');
    const method = try a.dupe(u8, parts.next() orelse return error.BadRequest);
    const path = try a.dupe(u8, parts.next() orelse return error.BadRequest);
    var headers: std.ArrayList([2][]const u8) = .empty;
    var length: usize = 0;
    while (try r.takeDelimiter('\n')) |raw| {
        const h = std.mem.trimEnd(u8, raw, "\r");
        if (h.len == 0) break;
        const colon = std.mem.indexOfScalar(u8, h, ':') orelse return error.BadRequest;
        const value = std.mem.trim(u8, h[colon + 1 ..], " \t");
        try headers.append(a, .{ try a.dupe(u8, h[0..colon]), try a.dupe(u8, value) });
        if (std.ascii.eqlIgnoreCase(h[0..colon], "content-length")) length = try std.fmt.parseInt(usize, value, 10);
    }
    return .{ .method = method, .path = path, .headers = headers.items, .body = try r.readAllocAll(a, length) };
}

/// The method of a JSON-RPC message and whether it has an id; null for a response.
fn methodOf(a: std.mem.Allocator, body: []const u8) ?struct { []const u8, bool } {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{}) catch return null;
    if (v != .object) return null;
    const m = v.object.get("method") orelse return null;
    if (m != .string) return null;
    return .{ m.string, v.object.get("id") != null };
}

fn logHttp(f: *Fake, a: std.mem.Allocator, req: HttpRequest) void {
    f.logLine(std.json.Stringify.valueAlloc(a, .{
        .event = "http",
        .method = req.method,
        .path = req.path,
        .session = req.header("mcp-session-id"),
        .version = req.header("mcp-protocol-version"),
        .authorization = req.header("authorization"),
        .accept = req.header("accept"),
        .x_test = req.header("x-test"),
    }, .{}) catch return);
}

fn respond(out: *Io.Writer, status: []const u8, extra: []const u8, body: []const u8) !void {
    try out.print("HTTP/1.1 {s}\r\n{s}Content-Length: {d}\r\nConnection: close\r\n\r\n", .{ status, extra, body.len });
    try out.writeAll(body);
    try out.flush();
}

fn chunk(out: *Io.Writer, bytes: []const u8) !void {
    try out.print("{x}\r\n", .{bytes.len});
    try out.writeAll(bytes);
    try out.writeAll("\r\n");
    try out.flush();
}

fn answerHttp(f: *Fake, a: std.mem.Allocator, conn: Io.net.Stream) !void {
    const io = f.io;
    var rbuf: [64 * 1024]u8 = undefined;
    var r = conn.reader(io, &rbuf);
    const req = try readRequest(a, &r.interface);
    logHttp(f, a, req);
    var wbuf: [4096]u8 = undefined;
    var w = conn.writer(io, &wbuf);
    const out = &w.interface;
    if (std.mem.eql(u8, req.method, "GET")) {
        if (f.s.mode != .sse) return respond(out, "405 Method Not Allowed", "", "");
        return holdStream(f, a, conn, out);
    }
    if (std.mem.eql(u8, req.method, "DELETE")) {
        if (f.s.hang_delete) return io.sleep(.fromSeconds(3600), .awake) catch {};
        return respond(out, "200 OK", "", "");
    }
    if (f.s.redirect) return respond(out, "302 Found", "Location: http://127.0.0.1:1/mcp\r\n", "");
    if (f.s.status != 0) return respond(out, try std.fmt.allocPrint(a, "{d} Scripted", .{f.s.status}), "", "");
    if (f.s.mode == .sse and !std.mem.startsWith(u8, req.path, "/messages")) return respond(out, "405 Method Not Allowed", "", "");
    if (f.s.expire_session_after_calls > 0 and req.header("mcp-session-id") != null and f.calls >= f.s.expire_session_after_calls)
        return respond(out, "404 Not Found", "", "");
    var replies: std.ArrayList([]const u8) = .empty;
    f.mutex.lockUncancelable(io);
    f.handle(a, req.body, &replies) catch {};
    const exit_code = f.exit_code;
    f.mutex.unlock(io);
    const kind = methodOf(a, req.body);
    const is_request = if (kind) |k| k[1] else false;
    if (f.s.mode == .sse) {
        try respond(out, "202 Accepted", "", "");
        for (replies.items) |m| pushEvent(f, a, "message", m);
    } else if (!is_request) {
        if (f.s.hang_notifications and kind != null and std.mem.eql(u8, kind.?[0], "notifications/cancelled"))
            return io.sleep(.fromSeconds(3600), .awake) catch {};
        try respond(out, "202 Accepted", "", "");
    } else if (f.s.unanswered_calls.len > 0 and std.mem.eql(u8, kind.?[0], "tools/call")) {
        const note = "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{}}";
        if (std.mem.eql(u8, f.s.unanswered_calls, "sse")) {
            try out.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n");
            try chunk(out, try std.fmt.allocPrint(a, "event: message\ndata: {s}\n\n", .{note}));
            try out.writeAll("0\r\n\r\n");
            try out.flush();
        } else try respond(out, "200 OK", "Content-Type: application/json\r\n", note);
    } else if (replies.items.len == 0) {
        io.sleep(.fromSeconds(3600), .awake) catch {}; // a tool that never answers
        return;
    } else {
        const initializing = std.mem.eql(u8, kind.?[0], "initialize");
        const extra = if (f.s.session_id) |sid| (if (initializing) try std.fmt.allocPrint(a, "Mcp-Session-Id: {s}\r\n", .{sid}) else "") else "";
        if (f.s.sse_replies) {
            try out.print("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n{s}Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n", .{extra});
            try chunk(out, ": priming\n\n");
            for (replies.items) |m| try chunk(out, try std.fmt.allocPrint(a, "event: message\ndata: {s}\n\n", .{m}));
            try out.writeAll("0\r\n\r\n");
            try out.flush();
        } else try respond(out, "200 OK", try std.mem.concat(a, u8, &.{ "Content-Type: application/json\r\n", extra }), replies.items[0]);
    }
    if (exit_code) |code| std.process.exit(code);
}

/// sse: the event stream; it names the endpoint, then carries the replies until the process ends.
fn holdStream(f: *Fake, a: std.mem.Allocator, conn: Io.net.Stream, out: *Io.Writer) !void {
    const io = f.io;
    try out.writeAll("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n");
    try out.flush();
    f.mutex.lockUncancelable(io);
    f.stream = conn;
    f.mutex.unlock(io);
    pushEvent(f, a, "endpoint", f.s.endpoint);
    io.sleep(.fromSeconds(3600), .awake) catch {};
}

fn pushEvent(f: *Fake, a: std.mem.Allocator, name: []const u8, data: []const u8) void {
    f.mutex.lockUncancelable(f.io);
    defer f.mutex.unlock(f.io);
    const s = f.stream orelse return;
    var buf: [4096]u8 = undefined;
    var w = s.writer(f.io, &buf);
    chunk(&w.interface, std.fmt.allocPrint(a, "event: {s}\ndata: {s}\n\n", .{ name, data }) catch return) catch {};
}
