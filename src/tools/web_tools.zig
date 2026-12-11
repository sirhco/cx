//! `web_fetch`: GETs an http(s) URL through `shared.net.Client.fetchWeb` and returns the
//! body as text, HTML converted to markdown. Redirects are followed here, at most
//! `max_redirects` hops, and each hop goes through `fetchWeb` again, so its scheme and
//! host are re-checked (public addresses only, pinned connection; see `shared/net.zig`).
//! No hop carries credentials or cookies: `fetchWeb` sends none.
//!
//! `web_search` has no backend in M1a, so `tools.builtin` does not offer it (R18).
const std = @import("std");
const shared = @import("../shared/shared.zig");
const tool_mod = @import("tool.zig");
const html_md = @import("html_md.zig");
const net = shared.net;

const Context = tool_mod.Context;
const Output = tool_mod.Output;
const Tool = tool_mod.Tool;

pub const default_max_bytes = 5 << 20;
pub const max_max_bytes = 10 << 20;
pub const max_redirects = 5;
pub const max_url_bytes = 8192;
/// One hop, connect to last body byte.
pub const fetch_timeout_ms = 60_000;
const poll_ms = 50;

const schema =
    \\{"type":"object","properties":{"url":{"type":"string","description":"http or https URL to fetch"},"max_bytes":{"type":"integer","minimum":1,"maximum":10485760,"description":"Most response bytes to read (default 5242880)"}},"required":["url"]}
;

pub const web_fetch: Tool = .{
    .name = "web_fetch",
    .description = "Fetch an http or https URL and return its content as text; HTML is converted to markdown. Follows up to 5 redirects. Private and local network addresses are refused.",
    .schema_json = schema,
    .effect = .net,
    .run = runFetch,
};

const Args = struct { url: []const u8, max_bytes: ?i64 = null };

fn runFetch(ctx: *Context, args: std.json.Value) anyerror!Output {
    const a = try tool_mod.decodeArgs(Args, ctx, args);
    if (a.url.len > max_url_bytes) return tool_mod.invalid(ctx, "invalid arguments: url is longer than {d} bytes", .{max_url_bytes});
    const limit: usize = @intCast(std.math.clamp(a.max_bytes orelse default_max_bytes, 1, max_max_bytes));
    const opts: net.WebOptions = .{ .limit = limit, .allow_private = ctx.cfg.web_fetch.allow_private };
    var url: []const u8 = a.url;
    var hops: usize = 0;
    while (true) {
        var res = fetchCancellable(ctx, url, opts) catch |e| return describe(ctx, url, e);
        defer res.deinit(ctx.gpa);
        if (isRedirect(res.status) and res.location.len > 0) {
            if (hops == max_redirects) return failed(ctx, "stopped after {d} redirects at {s}", .{ max_redirects, url });
            hops += 1;
            url = resolveLocation(ctx.arena, url, res.location) catch
                return failed(ctx, "{s} redirected to an invalid location", .{url});
            continue;
        }
        return .{ .text = try render(ctx, url, &res, limit) };
    }
}

fn isRedirect(status: u16) bool {
    return switch (status) {
        301, 302, 303, 307, 308 => true,
        else => false,
    };
}

/// `location` (absolute or relative) resolved against `base`.
fn resolveLocation(arena: std.mem.Allocator, base: []const u8, location: []const u8) ![]const u8 {
    const base_uri = try std.Uri.parse(base);
    const buf = try arena.alloc(u8, 2 * (location.len + base.len) + 16);
    @memcpy(buf[0..location.len], location);
    var aux: []u8 = buf;
    const resolved = try base_uri.resolveInPlace(location.len, &aux);
    return std.fmt.allocPrint(arena, "{f}", .{resolved});
}

fn render(ctx: *Context, url: []const u8, res: *const net.WebResponse, limit: usize) ![]const u8 {
    const body: []const u8 = if (res.encoded)
        try std.fmt.allocPrint(ctx.arena, "compressed content ({d} bytes, not decoded)", .{res.body.len})
    else if (isHtml(res.content_type, res.body))
        try html_md.convert(ctx.arena, res.body)
    else if (textPrefix(res.body, res.truncated)) |t|
        t
    else
        try std.fmt.allocPrint(ctx.arena, "binary content ({d} bytes)", .{res.body.len});
    const note = if (res.truncated) try std.fmt.allocPrint(ctx.arena, "\n[response truncated at {d} bytes]", .{limit}) else "";
    return std.fmt.allocPrint(ctx.arena, "URL: {s}\nStatus: {d}\n\n{s}{s}", .{ url, res.status, body, note });
}

fn isHtml(content_type: []const u8, body: []const u8) bool {
    const ct = std.mem.trim(u8, content_type, " \t");
    if (ct.len > 0) return std.ascii.startsWithIgnoreCase(ct, "text/html") or std.ascii.startsWithIgnoreCase(ct, "application/xhtml+xml");
    const start = std.mem.trimStart(u8, body[0..@min(body.len, 512)], " \t\r\n");
    return std.ascii.startsWithIgnoreCase(start, "<!doctype html") or std.ascii.startsWithIgnoreCase(start, "<html");
}

/// `body` when it is valid UTF-8 (a truncated body may end mid-character), else null.
fn textPrefix(body: []const u8, truncated: bool) ?[]const u8 {
    if (std.unicode.utf8ValidateSlice(body)) return body;
    if (!truncated) return null;
    var cut: usize = 1;
    while (cut <= 3 and cut <= body.len) : (cut += 1) {
        if (std.unicode.utf8ValidateSlice(body[0 .. body.len - cut])) return body[0 .. body.len - cut];
    }
    return null;
}

const FetchError = error{ Cancelled, Timeout };

/// `fetchWeb` on its own task, abandoned when `ctx.cancel` is set or after
/// `fetch_timeout_ms`; a blocked connect or read is interrupted, not waited for.
fn fetchCancellable(ctx: *Context, url: []const u8, opts: net.WebOptions) !net.WebResponse {
    const Task = struct {
        result: ?(anyerror!net.WebResponse) = null,
        done: std.atomic.Value(bool) = .init(false),

        fn go(t: *@This(), client: *net.Client, gpa: std.mem.Allocator, u: []const u8, o: net.WebOptions) void {
            t.result = client.fetchWeb(gpa, u, o);
            t.done.store(true, .release);
        }

        /// Cancels the task and frees a response it may have finished meanwhile.
        fn abandon(t: *@This(), fut: anytype, io: std.Io, gpa: std.mem.Allocator) void {
            fut.cancel(io);
            if (t.result) |r| if (r) |ok| {
                var res = ok;
                res.deinit(gpa);
            } else |_| {};
        }
    };
    var task: Task = .{};
    var fut = try ctx.io.concurrent(Task.go, .{ &task, ctx.net, ctx.gpa, url, opts });
    const start = nowMs(ctx.io);
    while (!task.done.load(.acquire)) {
        if (ctx.cancel.load(.acquire)) {
            task.abandon(&fut, ctx.io, ctx.gpa);
            return error.Cancelled;
        }
        if (nowMs(ctx.io) - start >= fetch_timeout_ms) {
            task.abandon(&fut, ctx.io, ctx.gpa);
            return error.Timeout;
        }
        ctx.io.sleep(.fromMilliseconds(poll_ms), .awake) catch |e| {
            task.abandon(&fut, ctx.io, ctx.gpa);
            return e;
        };
    }
    fut.await(ctx.io);
    return task.result.?;
}

fn nowMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

fn describe(ctx: *Context, url: []const u8, err: anyerror) !Output {
    return switch (err) {
        error.PrivateAddress => failed(ctx, "refused {s}: the host is or resolves to a private, loopback, link-local or other non-public address (only the global config setting web_fetch.allow_private permits this)", .{url}),
        error.NonCanonicalAddress => failed(ctx, "refused {s}: a numeric host must be a plain dotted IPv4 address such as 93.184.216.34", .{url}),
        error.UnsupportedScheme => failed(ctx, "refused {s}: only http and https URLs can be fetched", .{url}),
        error.CredentialsInUrl => failed(ctx, "refused {s}: URLs with a user name or password are not fetched", .{url}),
        error.Cancelled => .{ .text = "[cancelled]", .status = .cancelled },
        error.Timeout => failed(ctx, "fetching {s} timed out after {d}s", .{ url, fetch_timeout_ms / 1000 }),
        error.OutOfMemory => err,
        else => failed(ctx, "fetching {s} failed: {t}", .{ url, err }),
    };
}

fn failed(ctx: *Context, comptime fmt: []const u8, args: anytype) !Output {
    return .{ .text = try std.fmt.allocPrint(ctx.arena, fmt, args), .status = .failed };
}

const chat = shared.chat;
const Registry = @import("registry.zig").Registry;
const TestEnv = @import("registry.zig").TestEnv;

fn watchdog(io: std.Io) void {
    io.sleep(.fromSeconds(10), .awake) catch return;
    @panic("web_fetch test timed out after 10 s");
}

test "web_fetch refuses private and loopback addresses by default" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    var dog = try t.ctx.io.concurrent(watchdog, .{t.ctx.io});
    defer dog.cancel(t.ctx.io);
    const reg = Registry.init(&.{web_fetch});
    const r = reg.execute(&t.ctx, .{ .id = "1", .name = "web_fetch", .args_json = "{\"url\":\"http://127.0.0.1:1/\"}" });
    try std.testing.expectEqual(chat.ToolStatus.failed, r.status);
    try std.testing.expect(std.mem.indexOf(u8, r.content, "private") != null);
    const f = reg.execute(&t.ctx, .{ .id = "2", .name = "web_fetch", .args_json = "{\"url\":\"file:///etc/passwd\"}" });
    try std.testing.expectEqual(chat.ToolStatus.failed, f.status);
}

test "web_fetch converts HTML from an allowed loopback server" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    t.cfg.web_fetch.allow_private = true;
    const io = t.ctx.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    var lb = try shared.net.Loopback.listen(io);
    defer lb.deinit(io);
    const Server = struct {
        fn serve(l: *shared.net.Loopback, i: std.Io) void {
            const target = l.acceptRequestTarget(std.testing.allocator, i) catch return;
            std.testing.allocator.free(target);
            l.respondRaw(i, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 11\r\nConnection: close\r\n\r\n<h1>Hi</h1>") catch {};
        }
    };
    var fut = try io.concurrent(Server.serve, .{ &lb, io });
    defer fut.cancel(io);
    const reg = Registry.init(&.{web_fetch});
    const args = try std.fmt.allocPrint(t.ctx.arena, "{{\"url\":\"http://127.0.0.1:{d}/\"}}", .{lb.port()});
    const r = reg.execute(&t.ctx, .{ .id = "1", .name = "web_fetch", .args_json = args });
    try std.testing.expectEqual(chat.ToolStatus.ok, r.status);
    try std.testing.expect(std.mem.indexOf(u8, r.content, "# Hi") != null);
    try std.testing.expect(std.mem.startsWith(u8, r.content, "URL: http://127.0.0.1:"));
    try std.testing.expect(std.mem.indexOf(u8, r.content, "\nStatus: 200\n\n") != null);
}

/// Serves `responses` in order, one connection each, recording each request target;
/// `{port}` in a response becomes the listener's port.
const Script = struct {
    fn serve(l: *shared.net.Loopback, i: std.Io, responses: []const []const u8, targets: *[8]?[]u8) void {
        for (responses, 0..) |resp, k| {
            const target = l.acceptRequestTarget(std.testing.allocator, i) catch return;
            targets[k] = target;
            const port_text = std.fmt.allocPrint(std.testing.allocator, "{d}", .{l.port()}) catch return;
            defer std.testing.allocator.free(port_text);
            const out = std.mem.replaceOwned(u8, std.testing.allocator, resp, "{port}", port_text) catch return;
            defer std.testing.allocator.free(out);
            l.respondRaw(i, out) catch {};
        }
    }
};

test "redirects are followed, re-checked per hop, and bounded" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    t.cfg.web_fetch.allow_private = true;
    const io = t.ctx.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    const reg = Registry.init(&.{web_fetch});

    {
        var lb = try shared.net.Loopback.listen(io);
        defer lb.deinit(io);
        var targets: [8]?[]u8 = @splat(null);
        defer for (targets) |tg| if (tg) |x| std.testing.allocator.free(x);
        var fut = try io.concurrent(Script.serve, .{ &lb, io, &[_][]const u8{
            "HTTP/1.1 302 Found\r\nLocation: next?a=1\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: 4\r\nConnection: close\r\n\r\ndone",
        }, &targets });
        defer fut.cancel(io);
        const args = try std.fmt.allocPrint(t.ctx.arena, "{{\"url\":\"http://127.0.0.1:{d}/dir/start\"}}", .{lb.port()});
        const r = reg.execute(&t.ctx, .{ .id = "1", .name = "web_fetch", .args_json = args });
        try std.testing.expectEqual(chat.ToolStatus.ok, r.status);
        const want = try std.fmt.allocPrint(t.ctx.arena, "URL: http://127.0.0.1:{d}/dir/next?a=1\nStatus: 200\n\ndone", .{lb.port()});
        try std.testing.expectEqualStrings(want, r.content);
        try std.testing.expectEqualStrings("/dir/next?a=1", targets[1].?);
    }
    {
        // A hop to another scheme is refused like a first request.
        var lb = try shared.net.Loopback.listen(io);
        defer lb.deinit(io);
        var targets: [8]?[]u8 = @splat(null);
        defer for (targets) |tg| if (tg) |x| std.testing.allocator.free(x);
        var fut = try io.concurrent(Script.serve, .{ &lb, io, &[_][]const u8{
            "HTTP/1.1 301 Moved\r\nLocation: file:///etc/passwd\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        }, &targets });
        defer fut.cancel(io);
        const args = try std.fmt.allocPrint(t.ctx.arena, "{{\"url\":\"http://127.0.0.1:{d}/\"}}", .{lb.port()});
        const r = reg.execute(&t.ctx, .{ .id = "2", .name = "web_fetch", .args_json = args });
        try std.testing.expectEqual(chat.ToolStatus.failed, r.status);
        try std.testing.expect(std.mem.indexOf(u8, r.content, "only http and https") != null);
    }
    {
        var lb = try shared.net.Loopback.listen(io);
        defer lb.deinit(io);
        var targets: [8]?[]u8 = @splat(null);
        defer for (targets) |tg| if (tg) |x| std.testing.allocator.free(x);
        const loop = "HTTP/1.1 307 Again\r\nLocation: /again\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
        var fut = try io.concurrent(Script.serve, .{ &lb, io, &[_][]const u8{ loop, loop, loop, loop, loop, loop }, &targets });
        defer fut.cancel(io);
        const args = try std.fmt.allocPrint(t.ctx.arena, "{{\"url\":\"http://127.0.0.1:{d}/\"}}", .{lb.port()});
        const r = reg.execute(&t.ctx, .{ .id = "3", .name = "web_fetch", .args_json = args });
        try std.testing.expectEqual(chat.ToolStatus.failed, r.status);
        try std.testing.expect(std.mem.indexOf(u8, r.content, "stopped after 5 redirects") != null);
    }
}

test "non-HTML bodies: text, binary, truncated" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    t.cfg.web_fetch.allow_private = true;
    const io = t.ctx.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    var lb = try shared.net.Loopback.listen(io);
    defer lb.deinit(io);
    var targets: [8]?[]u8 = @splat(null);
    defer for (targets) |tg| if (tg) |x| std.testing.allocator.free(x);
    var fut = try io.concurrent(Script.serve, .{ &lb, io, &[_][]const u8{
        "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: 4\r\nConnection: close\r\n\r\n\x00\xff\xfe\x01",
        "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\nContent-Length: 12\r\nConnection: close\r\n\r\n\xc3\xa9t\xc3\xa9 missing",
    }, &targets });
    defer fut.cancel(io);
    const reg = Registry.init(&.{web_fetch});
    const a1 = try std.fmt.allocPrint(t.ctx.arena, "{{\"url\":\"http://127.0.0.1:{d}/bin\"}}", .{lb.port()});
    const r1 = reg.execute(&t.ctx, .{ .id = "1", .name = "web_fetch", .args_json = a1 });
    try std.testing.expect(std.mem.endsWith(u8, r1.content, "\n\nbinary content (4 bytes)"));
    // Truncated inside "é": the partial character is dropped, not shown as binary.
    const a2 = try std.fmt.allocPrint(t.ctx.arena, "{{\"url\":\"http://127.0.0.1:{d}/t\",\"max_bytes\":4}}", .{lb.port()});
    const r2 = reg.execute(&t.ctx, .{ .id = "2", .name = "web_fetch", .args_json = a2 });
    try std.testing.expect(std.mem.indexOf(u8, r2.content, "Status: 404\n\n\xc3\xa9t\n[response truncated at 4 bytes]") != null);
}

test "isHtml and resolveLocation" {
    try std.testing.expect(isHtml("Text/HTML; charset=utf-8", ""));
    try std.testing.expect(!isHtml("text/plain", "<html>"));
    try std.testing.expect(isHtml("", "  <!DOCTYPE html><p>"));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("https://b.dev/x", try resolveLocation(a, "http://a.dev/p/q", "https://b.dev/x"));
    try std.testing.expectEqualStrings("http://a.dev/p/r", try resolveLocation(a, "http://a.dev/p/q", "r"));
    try std.testing.expectEqualStrings("http://a.dev/root", try resolveLocation(a, "http://a.dev/p/q", "/root"));
    try std.testing.expectEqualStrings("https://c.dev/", try resolveLocation(a, "https://a.dev/p", "//c.dev/"));
}
