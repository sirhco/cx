//! A fake language server for cx's tests (M4a R28), std only, never installed. It speaks LSP's
//! `Content-Length` framing over stdio, driven by a JSON script: the path in argv[1], else in
//! `CX_FAKE_LSP_SCRIPT`. Every body it receives is appended to `log` as a line, after a start
//! line, and `{"event":"stdin_closed"}` when its input ends.
const std = @import("std");
const Io = std.Io;
const posix = std.posix;

const Rule = struct {
    /// Pushes these errors when an opened or changed text contains this.
    contains: []const u8,
    message: []const u8 = "bad",
    line: u32 = 0,
    character: u32 = 0,
    severity: u32 = 1,
    /// Diagnostics in the push, on lines `line` … `line + count - 1`.
    count: u32 = 1,
    /// Sends the text's `version` (plus `version_offset`); false: no `version`.
    versioned: bool = true,
    version_offset: i64 = 0,
    /// Waits this long before the push.
    delay_ms: u32 = 0,
};

const Other = struct { path: []const u8, message: []const u8 = "elsewhere", line: u32 = 0 };

const Script = struct {
    log: []const u8 = "",
    /// An opened or changed text that no rule matches gets an empty push.
    rules: []const Rule = &.{},
    /// Pushed (without `version`) after each push for an opened or changed text.
    others: []const Other = &.{},
    /// No push at all for an opened or changed text.
    quiet: bool = false,
    init_delay_ms: u32 = 0,
    /// Never answers `initialize`.
    mute: bool = false,
    /// Answers `initialize` with the error -32603 "no workspace here".
    init_error: bool = false,
    /// After `initialized`, never reads its stdin again.
    stall: bool = false,
    /// Exits with code 3 once it has read this many messages; 0: never.
    exit_after: u32 = 0,
    /// After the first `didOpen`: `header` (a header line without a colon), `length` (a
    /// Content-Length of 17 MiB) or `body` (a body that is not JSON).
    garbage: []const u8 = "",
    /// After `initialized`: the requests s-1 … s-5 (configuration with two items, folders,
    /// registerCapability, workDoneProgress/create, showMessageRequest).
    server_requests: bool = false,
    /// Never answers `shutdown` and ignores `exit`.
    ignore_shutdown: bool = false,
    /// After stdin ends, waits this long before exiting.
    linger_ms: u32 = 0,
    /// Right after its `initialize` reply: this many pushes, each with a 1 KiB message, for
    /// `<rootUri>/p<i % 10>.zig`, written without reading stdin in between.
    init_pushes: u32 = 0,
    /// When a frame over 60,000 bytes starts: one push (without `version`, message "early")
    /// for this path, sent after its header and before its body is read, so that cx reads the
    /// push while its write is still blocked. Once.
    early_push: []const u8 = "",
};

const Pos = struct { line: u32, character: u32 };
const Diag = struct { range: struct { start: Pos, end: Pos }, severity: u32, message: []const u8 };
const PushParams = struct { uri: []const u8, version: ?i64 = null, diagnostics: []const Diag };
const Push = struct { jsonrpc: []const u8 = "2.0", method: []const u8 = "textDocument/publishDiagnostics", params: PushParams };

const Fake = struct {
    io: Io,
    s: Script,
    log_fd: ?posix.fd_t = null,
    received: u32 = 0,
    garbage_sent: bool = false,
    early_sent: bool = false,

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

    fn send(f: *Fake, a: std.mem.Allocator, body: []const u8) void {
        const framed = std.fmt.allocPrint(a, "Content-Length: {d}\r\n\r\n{s}", .{ body.len, body }) catch std.process.exit(4);
        writeAll(f.io, framed);
    }

    fn handle(f: *Fake, a: std.mem.Allocator, body: []const u8) !void {
        f.received += 1;
        if (body.len > 60_000) {
            f.logLine(try std.fmt.allocPrint(a, "{{\"event\":\"big\",\"bytes\":{d}}}", .{body.len}));
        } else f.logLine(body);
        if (f.s.exit_after > 0 and f.received >= f.s.exit_after) std.process.exit(3);
        const v = std.json.parseFromSliceLeaky(std.json.Value, a, body, .{}) catch return;
        if (v != .object) return;
        const m = v.object.get("method") orelse return; // cx's answer to a server request: logged only
        if (m != .string) return;
        const method = m.string;
        const params = v.object.get("params");
        const id_json = if (v.object.get("id")) |id| try std.json.Stringify.valueAlloc(a, id, .{}) else "null";
        if (std.mem.eql(u8, method, "initialize")) {
            if (f.s.mute) return;
            if (f.s.init_delay_ms > 0) try f.io.sleep(.fromMilliseconds(f.s.init_delay_ms), .awake);
            if (f.s.init_error) return f.send(a, try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":-32603,\"message\":\"no workspace here\"}}}}", .{id_json}));
            f.send(a, try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{{\"capabilities\":{{\"textDocumentSync\":1}}}}}}", .{id_json}));
            const root_uri = params.?.object.get("rootUri").?.string;
            const message: [1024]u8 = @splat('m');
            for (0..f.s.init_pushes) |i| {
                const diags = [_]Diag{.{ .range = .{ .start = .{ .line = 0, .character = 0 }, .end = .{ .line = 0, .character = 1 } }, .severity = 1, .message = &message }};
                const uri = try std.fmt.allocPrint(a, "{s}/p{d}.zig", .{ root_uri, i % 10 });
                f.send(a, try std.json.Stringify.valueAlloc(a, Push{ .params = .{ .uri = uri, .diagnostics = &diags } }, .{ .emit_null_optional_fields = false }));
            }
            return;
        }
        if (std.mem.eql(u8, method, "initialized")) {
            if (f.s.server_requests) for ([_][]const u8{
                "{\"jsonrpc\":\"2.0\",\"id\":\"s-1\",\"method\":\"workspace/configuration\",\"params\":{\"items\":[{\"section\":\"a\"},{}]}}",
                "{\"jsonrpc\":\"2.0\",\"id\":\"s-2\",\"method\":\"workspace/workspaceFolders\"}",
                "{\"jsonrpc\":\"2.0\",\"id\":\"s-3\",\"method\":\"client/registerCapability\",\"params\":{\"registrations\":[]}}",
                "{\"jsonrpc\":\"2.0\",\"id\":\"s-4\",\"method\":\"window/workDoneProgress/create\",\"params\":{\"token\":1}}",
                "{\"jsonrpc\":\"2.0\",\"id\":\"s-5\",\"method\":\"window/showMessageRequest\",\"params\":{\"type\":1,\"message\":\"?\"}}",
            }) |q| f.send(a, q);
            if (f.s.stall) while (true) try f.io.sleep(.fromSeconds(600), .awake);
            return;
        }
        if (std.mem.eql(u8, method, "shutdown")) {
            if (!f.s.ignore_shutdown) f.send(a, try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":null}}", .{id_json}));
            return;
        }
        if (std.mem.eql(u8, method, "exit")) {
            if (!f.s.ignore_shutdown) std.process.exit(0);
            return;
        }
        const p = params orelse return;
        if (p != .object) return;
        const doc = p.object.get("textDocument") orelse return;
        if (doc != .object) return;
        const uri = (doc.object.get("uri") orelse return).string;
        const version: i64 = if (doc.object.get("version")) |x| (if (x == .integer) x.integer else 0) else 0;
        if (std.mem.eql(u8, method, "textDocument/didOpen")) {
            f.sendGarbage();
            return f.push(a, uri, version, (doc.object.get("text") orelse return).string);
        }
        if (std.mem.eql(u8, method, "textDocument/didChange")) {
            const changes = (p.object.get("contentChanges") orelse return).array.items;
            if (changes.len == 0) return;
            return f.push(a, uri, version, (changes[0].object.get("text") orelse return).string);
        }
    }

    /// `early_push`, for a frame of `length` bytes whose body is not read yet.
    fn sendEarly(f: *Fake, a: std.mem.Allocator, length: usize) !void {
        if (f.early_sent or f.s.early_push.len == 0 or length <= 60_000) return;
        f.early_sent = true;
        const at: Pos = .{ .line = 0, .character = 0 };
        const one = [_]Diag{.{ .range = .{ .start = at, .end = at }, .severity = 1, .message = "early" }};
        const p: Push = .{ .params = .{ .uri = try std.mem.concat(a, u8, &.{ "file://", f.s.early_push }), .diagnostics = &one } };
        f.send(a, try std.json.Stringify.valueAlloc(a, p, .{ .emit_null_optional_fields = false }));
    }

    fn sendGarbage(f: *Fake) void {
        if (f.garbage_sent or f.s.garbage.len == 0) return;
        f.garbage_sent = true;
        const bytes = if (std.mem.eql(u8, f.s.garbage, "header"))
            "Content-Length 5\r\n\r\nhello"
        else if (std.mem.eql(u8, f.s.garbage, "length"))
            "Content-Length: 17825792\r\n\r\n"
        else
            "Content-Length: 5\r\n\r\nhello";
        writeAll(f.io, bytes);
    }

    fn push(f: *Fake, a: std.mem.Allocator, uri: []const u8, version: i64, text: []const u8) !void {
        if (f.s.quiet) return;
        var diags: std.ArrayList(Diag) = .empty;
        var versioned = true;
        var offset: i64 = 0;
        var delay: u32 = 0;
        var matched = false;
        for (f.s.rules) |r| {
            if (std.mem.indexOf(u8, text, r.contains) == null) continue;
            if (!matched) offset = r.version_offset;
            matched = true;
            versioned = versioned and r.versioned;
            delay = @max(delay, r.delay_ms);
            for (0..r.count) |i| {
                const at: Pos = .{ .line = r.line + @as(u32, @intCast(i)), .character = r.character };
                try diags.append(a, .{ .range = .{ .start = at, .end = at }, .severity = r.severity, .message = r.message });
            }
        }
        if (delay > 0) try f.io.sleep(.fromMilliseconds(delay), .awake);
        const own: Push = .{ .params = .{ .uri = uri, .version = if (versioned) version + offset else null, .diagnostics = diags.items } };
        f.send(a, try std.json.Stringify.valueAlloc(a, own, .{ .emit_null_optional_fields = false }));
        for (f.s.others) |o| {
            const at: Pos = .{ .line = o.line, .character = 0 };
            const one = [_]Diag{.{ .range = .{ .start = at, .end = at }, .severity = 1, .message = o.message }};
            const other: Push = .{ .params = .{ .uri = try std.mem.concat(a, u8, &.{ "file://", o.path }), .diagnostics = &one } };
            f.send(a, try std.json.Stringify.valueAlloc(a, other, .{ .emit_null_optional_fields = false }));
        }
    }
};

/// One body, or null when stdin ends.
fn readFrame(f: *Fake, r: *Io.Reader, a: std.mem.Allocator) !?[]u8 {
    var length: ?usize = null;
    while (true) {
        const raw = (try r.takeDelimiter('\n')) orelse return null;
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) break;
        const key = "content-length:";
        if (std.ascii.startsWithIgnoreCase(line, key)) length = try std.fmt.parseInt(usize, std.mem.trim(u8, line[key.len..], " "), 10);
    }
    const n = length orelse return error.NoLength;
    try f.sendEarly(a, n);
    return try r.readAllocAll(a, n);
}

fn openAppend(a: std.mem.Allocator, path: []const u8) !posix.fd_t {
    const z = try a.dupeSentinel(u8, path, 0);
    const rc = posix.system.open(z.ptr, .{ .ACCMODE = .WRONLY, .APPEND = true, .CREAT = true, .CLOEXEC = true }, @as(posix.mode_t, 0o644));
    if (posix.errno(rc) != .SUCCESS) return error.CannotOpenLog;
    return @intCast(rc);
}

fn writeAll(io: Io, bytes: []const u8) void {
    Io.File.stdout().writeStreamingAll(io, bytes) catch std.process.exit(4);
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const a = init.arena.allocator();
    var it = init.minimal.args.iterate();
    _ = it.next();
    const path = it.next() orelse init.environ_map.get("CX_FAKE_LSP_SCRIPT") orelse return error.NoScript;
    const text = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20));
    const s = try std.json.parseFromSliceLeaky(Script, a, text, .{});
    var f: Fake = .{ .io = io, .s = s };
    if (s.log.len > 0) f.log_fd = try openAppend(a, s.log);
    const cwd = try std.process.currentPathAlloc(io, a);
    f.logLine(try std.fmt.allocPrint(a, "{{\"event\":\"start\",\"pid\":{d},\"cwd\":{f},\"ai_agent\":{f}}}", .{ posix.system.getpid(), std.json.fmt(cwd, .{}), std.json.fmt(init.environ_map.get("AI_AGENT"), .{}) }));
    const buf = try init.gpa.alloc(u8, 64 * 1024);
    defer init.gpa.free(buf);
    var r = Io.File.stdin().readerStreaming(io, buf);
    while (true) {
        var arena = std.heap.ArenaAllocator.init(init.gpa);
        defer arena.deinit();
        const body = (readFrame(&f, &r.interface, arena.allocator()) catch null) orelse break;
        try f.handle(arena.allocator(), body);
    }
    f.logLine("{\"event\":\"stdin_closed\"}");
    if (s.linger_ms > 0) try io.sleep(.fromMilliseconds(s.linger_ms), .awake);
}
