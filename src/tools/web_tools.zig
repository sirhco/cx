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
const summary = @import("summary.zig");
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

const schema =
    \\{"type":"object","properties":{"url":{"type":"string","description":"http or https URL to fetch"},"max_bytes":{"type":"integer","minimum":1,"maximum":10485760,"description":"Most response bytes to read (default 5242880)"}},"required":["url"]}
;

pub const web_fetch: Tool = .{
    .name = "web_fetch",
    .description = "Fetch an http or https URL and return its content as text; HTML is converted to markdown. Follows up to 5 redirects on the same site; for another site it gives the new address. Private and local network addresses are refused.",
    .schema_json = schema,
    .effect = .net,
    .run = runFetch,
};

const Args = struct { url: []const u8, max_bytes: ?i64 = null };

fn runFetch(ctx: *Context, args: std.json.Value) anyerror!Output {
    const a = try tool_mod.decodeArgs(Args, ctx, args);
    if (a.url.len > max_url_bytes) return tool_mod.invalid(ctx, "invalid arguments: url is longer than {d} bytes", .{max_url_bytes});
    try tool_mod.checkRefused(ctx);
    const limit: usize = @intCast(std.math.clamp(a.max_bytes orelse default_max_bytes, 1, max_max_bytes));
    const opts: net.WebOptions = .{ .limit = limit, .allow_private = ctx.cfg.web_fetch.allow_private };
    var url: []const u8 = a.url;
    var hops: usize = 0;
    while (true) {
        var res = ctx.fetches.fetch(ctx.io, ctx.net, url, opts, ctx.cancel, fetch_timeout_ms) catch |e| return describe(ctx, url, e);
        defer res.deinit(ctx.gpa);
        if (isRedirect(res.status) and res.location.len > 0) {
            if (hops == max_redirects) return failed(ctx, "stopped after {d} redirects at {s}", .{ max_redirects, url });
            hops += 1;
            const to = resolveLocation(ctx.arena, url, res.location) catch
                return failed(ctx, "{s} redirected to an invalid location", .{url});
            if (try notFollowed(ctx.arena, url, to)) |what|
                return failed(ctx, "{s} {s}, which was not followed. To fetch it, call web_fetch with this url: {s}", .{ url, what, to });
            url = to;
            continue;
        }
        // LA R2: the status and the bytes received, before any conversion.
        return .{ .text = try render(ctx, url, &res, limit), .shown = .{ .summary = summary.fetched(ctx.arena, res.status, res.body.len) catch "" } };
    }
}

/// What a redirect from `a` to `b` does when it is not to be followed, else null.
fn notFollowed(arena: std.mem.Allocator, a: []const u8, b: []const u8) !?[]const u8 {
    if (try sameSite(arena, a, b)) return null;
    // The other way round it would be followed.
    return if (try sameSite(arena, b, a)) "redirects from https to http" else "redirects to another site";
}

/// Whether a redirect from `a` to `b` stays where the user allowed the call to go.
fn sameSite(arena: std.mem.Allocator, a: []const u8, b: []const u8) !bool {
    const x = try net.siteOf(arena, a) orelse return false;
    // Nothing is sent to what is not a site: the next hop is refused with the reason.
    const y = try net.siteOf(arena, b) orelse return true;
    const unsafe = std.ascii.startsWithIgnoreCase(a, "https:") and std.ascii.startsWithIgnoreCase(b, "http:");
    return !unsafe and std.mem.eql(u8, x, y);
}

fn isRedirect(status: u16) bool {
    return switch (status) {
        301, 302, 303, 307, 308 => true,
        else => false,
    };
}

/// `raw` (absolute or relative) resolved against `base`. Some servers write blanks as they
/// are; they become `%20`.
fn resolveLocation(arena: std.mem.Allocator, base: []const u8, raw: []const u8) ![]const u8 {
    const location = try std.mem.replaceOwned(u8, arena, raw, " ", "%20");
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

fn describe(ctx: *Context, url: []const u8, err: anyerror) !Output {
    return switch (err) {
        error.PrivateAddress => failed(ctx, "refused {s}: the host is or resolves to a private, loopback, link-local or other non-public address (only the global config setting web_fetch.allow_private permits this)", .{url}),
        error.NonCanonicalAddress => failed(ctx, "refused {s}: a numeric host must be a plain dotted IPv4 address such as 93.184.216.34", .{url}),
        error.UnsupportedScheme => failed(ctx, "refused {s}: only http and https URLs can be fetched", .{url}),
        error.BlankInUrl => failed(ctx, "refused {s}: the address has a blank or a control character in it; write a blank as %20", .{url}),
        error.HttpsProxyUnsupported => {
            var buf: [512]u8 = undefined;
            return failed(ctx, "{s} was not fetched: {s}", .{ url, net.httpsProxyMessage(&buf, url) });
        },
        error.InvalidHostName => failed(ctx, "refused {s}: the host is not a valid name; one with other letters than a to z has to be written in its xn-- form", .{url}),
        error.CredentialsInUrl => failed(ctx, "refused {s}: URLs with a user name or password are not fetched", .{url}),
        // The registry turns both into a cancelled result.
        error.Canceled, error.Cancelled => err,
        error.TooManyFetches => failed(ctx, "not fetched: {d} other fetches are still running or ending; try again later", .{tool_mod.FetchJobs.max_kept}),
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

test "LA R2: web_fetch's summary is the HTTP status and the body's size" {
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
        "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: 11\r\nConnection: close\r\n\r\n<h1>Hi</h1>",
        "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain\r\nContent-Length: 7\r\nConnection: close\r\n\r\nmissing",
    }, &targets });
    defer fut.cancel(io);
    const reg = Registry.init(&.{web_fetch});
    for ([_][]const u8{ "/", "/gone" }, [_][]const u8{ "200 \u{00b7} 11 B", "404 \u{00b7} 7 B" }) |path, want| {
        const args = try std.fmt.allocPrint(t.ctx.arena, "{{\"url\":\"http://127.0.0.1:{d}{s}\"}}", .{ lb.port(), path });
        const e = reg.executeShown(&t.ctx, .{ .id = "1", .name = "web_fetch", .args_json = args });
        try std.testing.expectEqual(chat.ToolStatus.ok, e.result.status);
        try std.testing.expectEqualStrings(want, e.shown.summary);
    }
    // A refused fetch has none.
    t.cfg.web_fetch.allow_private = false;
    const f = reg.executeShown(&t.ctx, .{ .id = "2", .name = "web_fetch", .args_json = "{\"url\":\"http://127.0.0.1:1/\"}" });
    try std.testing.expectEqual(chat.ToolStatus.failed, f.result.status);
    try std.testing.expectEqualStrings("", f.shown.summary);
}

test "R24: a redirect to another site is not followed" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    t.cfg.web_fetch.allow_private = true;
    const io = t.ctx.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    var first = try shared.net.Loopback.listen(io);
    defer first.deinit(io);
    var second = try shared.net.Loopback.listen(io);
    defer second.deinit(io);
    var targets: [2][8]?[]u8 = @splat(@splat(null));
    defer for (targets) |list| for (list) |tg| if (tg) |x| std.testing.allocator.free(x);
    const there = try std.fmt.allocPrint(t.ctx.arena, "http://127.0.0.1:{d}/secret", .{second.port()});
    const hop = try std.fmt.allocPrint(t.ctx.arena, "HTTP/1.1 302 Found\r\nLocation: {s}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{there});
    var a = try io.concurrent(Script.serve, .{ &first, io, &[_][]const u8{hop}, &targets[0] });
    defer a.cancel(io);
    var b = try io.concurrent(Script.serve, .{ &second, io, &[_][]const u8{hop}, &targets[1] });
    defer b.cancel(io);
    const reg = Registry.init(&.{web_fetch});
    const r = reg.execute(&t.ctx, .{ .id = "1", .name = "web_fetch", .args_json = try std.fmt.allocPrint(t.ctx.arena, "{{\"url\":\"http://127.0.0.1:{d}/\"}}", .{first.port()}) });
    try std.testing.expectEqual(chat.ToolStatus.failed, r.status);
    try std.testing.expect(std.mem.endsWith(u8, r.content, there));
    try std.testing.expect(targets[0][0] != null and targets[1][0] == null);
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "http://a.com/x", "https://a.com/y", true },   .{ "https://a.com", "http://a.com", false },   .{ "https://a.com", "https://b.a.com", false },
        .{ "https://a.com", "https://A.com.:443", true }, .{ "http://a.com", "http://a.com:81", false },
    }) |c| try std.testing.expectEqual(c[2], try sameSite(t.ctx.arena, c[0], c[1]));
}

test "R24: a redirect to an address without a site is refused with the reason" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    t.cfg.web_fetch.allow_private = true;
    const io = t.ctx.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    const reg = Registry.init(&.{web_fetch});
    const blank = "the address has a blank or a control character in it";
    for ([_][2][]const u8{
        .{ "http://user@127.0.0.1:{port}/next", "URLs with a user name or password are not fetched" },
        .{ "/a\tb", blank },
        .{ "http://b.com/a\x0bb", blank },
        .{ "http://b c.com/", "xn--" },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        var lb = try shared.net.Loopback.listen(io);
        defer lb.deinit(io);
        var targets: [8]?[]u8 = @splat(null);
        defer for (targets) |tg| if (tg) |x| std.testing.allocator.free(x);
        const hop = try std.fmt.allocPrint(t.ctx.arena, "HTTP/1.1 302 Found\r\nLocation: {s}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{c[0]});
        var fut = try io.concurrent(Script.serve, .{ &lb, io, &[_][]const u8{ hop, "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n" }, &targets });
        defer fut.cancel(io);
        const r = reg.execute(&t.ctx, .{ .id = "1", .name = "web_fetch", .args_json = try std.fmt.allocPrint(t.ctx.arena, "{{\"url\":\"http://127.0.0.1:{d}/\"}}", .{lb.port()}) });
        errdefer std.debug.print("{s}\n", .{r.content});
        try std.testing.expectEqual(chat.ToolStatus.failed, r.status);
        try std.testing.expect(std.mem.indexOf(u8, r.content, c[1]) != null);
        try std.testing.expect(targets[0] != null and targets[1] == null);
    }
    // `sameSite` lets it go on to the hop that refuses it, also when the host is another one.
    try std.testing.expect(try sameSite(t.ctx.arena, "http://a.com/", "http://user@b.com/"));
}

test "R24: a redirect on the same site is followed with blanks in it and its scheme in capitals" {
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
        "HTTP/1.1 302 Found\r\nLocation: HTTP://127.0.0.1:{port}/a b?c  d%20\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 4\r\nConnection: close\r\n\r\ndone",
    }, &targets });
    defer fut.cancel(io);
    const reg = Registry.init(&.{web_fetch});
    const r = reg.execute(&t.ctx, .{ .id = "1", .name = "web_fetch", .args_json = try std.fmt.allocPrint(t.ctx.arena, "{{\"url\":\"HTTP://127.0.0.1:{d}/\"}}", .{lb.port()}) });
    errdefer std.debug.print("{s}\n", .{r.content});
    try std.testing.expectEqual(chat.ToolStatus.ok, r.status);
    try std.testing.expectEqualStrings("/a%20b?c%20%20d%20", targets[1].?);
    // A blank that the model writes is not corrected.
    const own = reg.execute(&t.ctx, .{ .id = "2", .name = "web_fetch", .args_json = try std.fmt.allocPrint(t.ctx.arena, "{{\"url\":\"http://127.0.0.1:{d}/a b\"}}", .{lb.port()}) });
    try std.testing.expect(std.mem.indexOf(u8, own.content, "the address has a blank") != null);
}

test "R24: the words for a redirect that is not followed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]struct { []const u8, []const u8, ?[]const u8 }{
        .{ "https://a.com/x", "http://a.com/y", "redirects from https to http" },
        .{ "https://a.com/x", "HTTP://A.com./y", "redirects from https to http" },
        .{ "https://a.com/x", "http://b.com/y", "redirects to another site" },
        .{ "http://a.com/x", "http://a.com:81/y", "redirects to another site" },
        .{ "http://a.com/x", "https://a.com/y", null },
        .{ "https://a.com/x", "http://u@a.com/", null },
    }) |c| try std.testing.expectEqualDeep(c[2], try notFollowed(arena.allocator(), c[0], c[1]));
}

test "a host name that is not valid is refused with words" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const reg = Registry.init(&.{web_fetch});
    const r = reg.execute(&t.ctx, .{ .id = "1", .name = "web_fetch", .args_json = "{\"url\":\"http://b\u{fc}cher.test/\"}" });
    try std.testing.expectEqual(chat.ToolStatus.failed, r.status);
    try std.testing.expect(std.mem.indexOf(u8, r.content, "xn--") != null and std.mem.indexOf(u8, r.content, "InvalidHostName") == null);
}

/// A site is where the client of the standard library would connect to, in printable ASCII, and
/// there is none for an address that `WebTarget.of` refuses.
fn checkSite(arena: std.mem.Allocator, url: []const u8) !void {
    var buf: [net.WebTarget.max_host]u8 = undefined;
    const site = try net.siteOf(arena, url) orelse
        return if (net.WebTarget.of(url, &buf)) |_| error.SiteMissing else |_| {};
    const to = try net.WebTarget.of(url, &buf);
    for (site) |c| if (c <= ' ' or c >= 0x7f) return error.SiteNotPrintable;
    for (url) |c| if (c <= ' ' or c == 0x7f) return error.BlankLetThrough;
    const uri = try std.Uri.parse(url);
    if (uri.user != null or uri.password != null) return error.UserLetThrough;
    var raw_buf: [net.WebTarget.max_host]u8 = undefined;
    const raw = try uri.host.?.toRaw(&raw_buf);
    const host = try std.ascii.allocLowerString(arena, if (std.mem.endsWith(u8, raw, ".")) raw[0 .. raw.len - 1] else raw);
    const own: u16 = if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) 443 else 80;
    const port = uri.port orelse own;
    try std.testing.expectEqual(port, to.port);
    try std.testing.expectEqualStrings(if (port == own) host else try std.fmt.allocPrint(arena, "{s}:{d}", .{ host, port }), site);
}

test "fuzz: web_address" {
    const Probe = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [1024]u8 = undefined;
            const in = buf[0..smith.slice(&buf)];
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            try checkSite(a, in);
            // An address, and on the next line a `Location` that was its answer.
            const url, const location = std.mem.cutScalar(u8, in, '\n') orelse .{ "https://a.com/b/c?d", in };
            try checkSite(a, url);
            if (try net.siteOf(a, url) == null) return;
            const to = resolveLocation(a, url, location) catch |e| return if (e == error.OutOfMemory) e;
            if (std.mem.indexOfScalar(u8, to, ' ') != null) return error.BlankLeft;
            try checkSite(a, to);
        }
    };
    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{
        "HTTPS://A.com.:443/x?y#z",              "http://u:p@b.com:81/",         "http://[fe80::1%25en0]:81/",
        "http://%41%2Ecom%3a/",                  "http://a.com/b/c\n../d e?f g", "https://a.com:8443/\n//b.com:0080/..",
        "http://a.com/\nhttp:/.//b.com/%0d%0aX", "http://127.1/\n?\x00",
    }) ++ @import("fuzz_corpus").web_address.*) });
}

test "web_fetch says what to do about https through a proxy" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    t.net.deinit();
    try t.env.put("HTTPS_PROXY", "http://user:hunter2@127.0.0.1:1");
    t.net = try net.Client.init(t.gpa, t.ctx.io, &t.env);
    const reg = Registry.init(&.{web_fetch});
    const r = reg.execute(&t.ctx, .{ .id = "1", .name = "web_fetch", .args_json = "{\"url\":\"https://a.test/x\"}" });
    try std.testing.expectEqual(chat.ToolStatus.failed, r.status);
    try std.testing.expect(std.mem.indexOf(u8, r.content, "https through a proxy is not supported yet; add a.test to NO_PROXY") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.content, "hunter2") == null);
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
