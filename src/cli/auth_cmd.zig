//! `cx auth login|list|logout`. Secrets never reach the output: `list`
//! prints provider and kind only, and an API key typed at a terminal is not
//! echoed.
const std = @import("std");
const builtin = @import("builtin");
const auth = @import("../auth/auth.zig");
const shared = @import("../shared/shared.zig");
const posix = std.posix;

pub const usage_text =
    \\Usage:
    \\  cx auth login google-cloud [--no-browser]   Sign in to Google Cloud (OAuth)
    \\  cx auth login chatgpt [--no-browser]        Sign in with a ChatGPT plan (OAuth)
    \\  cx auth login copilot [--no-browser]        Sign in to GitHub Copilot (device code)
    \\  cx auth login <provider>                    Store an API key read from stdin
    \\  cx auth list                                List stored credentials (never secrets)
    \\  cx auth logout <provider>                   Remove a stored credential
    \\
    \\--no-browser prints the URL instead of opening it. Afterwards paste the URL or code you
    \\end up with; copilot needs no paste.
    \\Provider ids are 1-64 characters of a-z, 0-9 and '-'.
    \\
;

/// Longest line read from stdin, an API key or a pasted callback URL.
pub const max_line_bytes = 4096;

pub const Ctx = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    /// Its buffer caps a line: a longer one is refused.
    stdin: *std.Io.Reader,
    /// Set when stdin is a terminal: echo is turned off while a key is typed.
    tty: ?posix.fd_t,
    now_ms: i64,
    /// Replaced by tests.
    endpoints: Endpoints = .{},
};

pub const Endpoints = struct {
    chatgpt_auth: []const u8 = auth.chatgpt.auth_endpoint,
    chatgpt_token: []const u8 = auth.chatgpt.token_endpoint,
    device: []const u8 = auth.github_device.device_endpoint,
    device_token: []const u8 = auth.github_device.token_endpoint,
    /// Milliseconds per second of device polling.
    second_ms: i64 = 1000,
};

/// argv after "auth". Returns the exit code.
pub fn run(init: std.process.Init, args: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    const io = init.io;
    const stdin = std.Io.File.stdin();
    var buf: [max_line_bytes]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf);
    var reader = stdin.readerStreaming(io, &buf);
    const tty: ?posix.fd_t = if (stdin.isTty(io) catch false) stdin.handle else null;
    return runWith(.{
        .gpa = init.gpa,
        .io = io,
        .env = init.environ_map,
        .stdin = &reader.interface,
        .tty = tty,
        .now_ms = std.Io.Timestamp.now(io, .real).toMilliseconds(),
    }, args, out, err);
}

pub fn runWith(ctx: Ctx, args: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    const code = dispatch(ctx, args, out, err) catch |e| {
        try report(err, e);
        return 1;
    };
    return code;
}

fn report(err: *std.Io.Writer, e: anyerror) !void {
    if (auth.credentials.storeErrorMessage(e)) |msg| {
        try err.print("cx: {s}\n", .{msg});
    } else switch (e) {
        error.OAuthRejected => try err.print("cx: the provider rejected the sign-in: {s}\n", .{auth.oauth.lastError()}),
        error.DeviceFlowRejected => try err.writeAll("cx: GitHub refused the sign-in; check CX_COPILOT_CLIENT_ID if you set it, or try again later\n"),
        error.LoginTimedOut => try err.writeAll("cx: timed out waiting for the sign-in; try again\n"),
        error.Timeout => try err.writeAll("cx: the sign-in server did not answer in time; check the network and try again\n"),
        error.CallbackPortsBusy => try err.writeAll("cx: ports 1455 and 1457 are both in use (another sign-in?); close it, or add --no-browser\n"),
        error.ChatgptAccountMissing => try err.writeAll("cx: OpenAI's reply names no ChatGPT account; nothing stored\n"),
        error.StateMismatch => try err.writeAll("cx: the pasted URL is from another sign-in attempt; try again\n"),
        error.SignInDenied => try err.writeAll("cx: sign-in was denied in the browser\n"),
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => try err.writeAll("cx: the directory that holds cx's credentials (~/.cx, or CX_HOME if set) cannot be read or written; check its owner and permissions\n"),
        error.ImplausibleToken => try err.writeAll("cx: the sign-in server's reply holds no usable token; nothing stored\n"),
        error.MissingCode => try err.writeAll("cx: the pasted URL has no authorization code\n"),
        error.NoRefreshToken => try err.writeAll("cx: the provider returned no refresh token; run the sign-in again\n"),
        error.EndOfStream => try err.writeAll("cx: no input on stdin\n"),
        error.StreamTooLong, error.LineTooLong => try err.print("cx: input line longer than {d} bytes\n", .{max_line_bytes - 1}),
        else => try err.print("cx: auth failed: {t}\n", .{e}),
    }
}

fn usage(err: *std.Io.Writer) !u8 {
    try err.writeAll(usage_text);
    return 1;
}

fn isHelp(a: []const u8) bool {
    return std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h");
}

fn checkProvider(err: *std.Io.Writer, id: []const u8) !bool {
    if (auth.credentials.validProviderId(id)) return true;
    try err.writeAll("cx: invalid provider id: use 1-64 characters of a-z, 0-9 and '-'\n");
    return false;
}

fn dispatch(ctx: Ctx, args: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    if (args.len == 0) return usage(err);
    for (args) |a| if (isHelp(a)) {
        try out.writeAll(usage_text);
        return 0;
    };
    const home = try shared.paths.cxHome(ctx.gpa, ctx.env);
    defer ctx.gpa.free(home);
    var st = auth.Store.init(ctx.gpa, ctx.io, ctx.env, home);
    const sub = args[0];
    if (std.mem.eql(u8, sub, "list")) {
        if (args.len != 1) return usage(err);
        var arena = std.heap.ArenaAllocator.init(ctx.gpa);
        defer arena.deinit();
        const entries = try st.list(arena.allocator());
        if (entries.len == 0) try out.writeAll("no stored credentials\n");
        for (entries) |e| {
            try writePrintable(out, e.provider);
            try out.print("\t{s}\n", .{e.kind});
        }
        return 0;
    }
    if (std.mem.eql(u8, sub, "logout")) {
        if (args.len != 2) return usage(err);
        // ML R14: `vertex` is `google-cloud`.
        const provider = shared.model_ref.canonicalProvider(args[1]);
        if (!try checkProvider(err, provider)) return 1;
        if (try st.remove(provider)) try out.print("removed {s}\n", .{provider}) else try out.print("no credential for {s}\n", .{provider});
        return 0;
    }
    if (std.mem.eql(u8, sub, "login")) {
        if (args.len < 2) return usage(err);
        // ML R14: `vertex` is `google-cloud`.
        const provider = shared.model_ref.canonicalProvider(args[1]);
        if (!try checkProvider(err, provider)) return 1;
        for (oauth_logins) |l| if (std.mem.eql(u8, provider, l.id)) {
            if (args.len > 3 or (args.len == 3 and !std.mem.eql(u8, args[2], "--no-browser"))) return usage(err);
            return l.run(ctx, &st, args.len == 3, out, err);
        };
        if (args.len != 2) return usage(err);
        return loginApiKey(ctx, &st, provider, out, err);
    }
    return usage(err);
}

/// Store keys come from a file; never let one drive the terminal.
fn writePrintable(out: *std.Io.Writer, s: []const u8) !void {
    for (s) |c| try out.writeByte(if (c < 0x20 or c >= 0x7f) '?' else c);
}

const StdinLines = struct {
    r: *std.Io.Reader,
    fn readLine(ctx: *anyopaque, buf: []u8) anyerror![]const u8 {
        const self: *StdinLines = @ptrCast(@alignCast(ctx));
        const line = (try self.r.takeDelimiter('\n')) orelse return error.EndOfStream;
        const t = std.mem.trim(u8, line, " \r\t");
        if (t.len > buf.len) return error.LineTooLong;
        @memcpy(buf[0..t.len], t);
        return buf[0..t.len];
    }
};

pub const google_client_missing = "cx auth login google-cloud needs CX_GOOGLE_CLOUD_CLIENT_ID and CX_GOOGLE_CLOUD_CLIENT_SECRET (or build with -Dgoogle-cloud-client-id/-secret). Alternatively run: gcloud auth application-default login — cx uses those credentials automatically.\n";

/// Says so when the sign-in server could be asked only through a proxy. Before the sign-in: a
/// code that the user fetched could not be used.
fn proxyInTheWay(client: *shared.net.Client, url: []const u8, err: *std.Io.Writer) !bool {
    client.check(url) catch |e| {
        if (e != error.HttpsProxyUnsupported) return e;
        var buf: [512]u8 = undefined;
        try err.print("cx: {s}\n", .{shared.net.httpsProxyMessage(&buf, url)});
        return true;
    };
    return false;
}

fn loginGoogleCloud(ctx: Ctx, st: *auth.Store, no_browser: bool, out: *std.Io.Writer, err: *std.Io.Writer) anyerror!u8 {
    const client = auth.credentials.googleOAuthClient(ctx.env);
    const client_id = client.id orelse {
        try err.writeAll(google_client_missing);
        return 1;
    };
    const client_secret = client.secret orelse {
        try err.writeAll(google_client_missing);
        return 1;
    };
    const gc = auth.google_cloud;
    const flow: auth.oauth.Flow = .{
        .auth_endpoint = gc.auth_endpoint,
        .token_endpoint = gc.token_endpoint,
        .client_id = client_id,
        .client_secret = client_secret,
        .scope = gc.scope,
        .extra_auth = &.{ .{ "access_type", "offline" }, .{ "prompt", "consent" } },
    };
    var net_client = try shared.net.Client.init(ctx.gpa, ctx.io, ctx.env);
    defer net_client.deinit();
    if (try proxyInTheWay(&net_client, gc.token_endpoint, err)) return 1;
    var lines: StdinLines = .{ .r = ctx.stdin };
    const tr = try auth.oauth.login(ctx.gpa, ctx.io, ctx.env, &net_client, flow, no_browser, out, .{ .ctx = &lines, .readLineFn = StdinLines.readLine });
    defer tr.deinit();
    const ttl = std.math.clamp(tr.value.expires_in orelse 3600, 0, 24 * 3600);
    try st.put(gc.store_key, .{ .oauth = .{
        .refresh_token = tr.value.refresh_token orelse return error.NoRefreshToken,
        .access_token = tr.value.access_token,
        .expires_ms = ctx.now_ms + ttl * 1000,
    } });
    try out.writeAll("signed in to google-cloud\n");
    return 0;
}

const oauth_logins = [_]struct {
    id: []const u8,
    run: *const fn (ctx: Ctx, st: *auth.Store, no_browser: bool, out: *std.Io.Writer, err: *std.Io.Writer) anyerror!u8,
}{
    .{ .id = auth.google_cloud.store_key, .run = loginGoogleCloud },
    .{ .id = auth.chatgpt.store_key, .run = loginChatgpt },
    .{ .id = auth.github_device.store_key, .run = loginCopilot },
};

fn loginChatgpt(ctx: Ctx, st: *auth.Store, no_browser: bool, out: *std.Io.Writer, err: *std.Io.Writer) anyerror!u8 {
    const cg = auth.chatgpt;
    try st.check();
    const flow: auth.oauth.Flow = .{
        .auth_endpoint = ctx.endpoints.chatgpt_auth,
        .token_endpoint = ctx.endpoints.chatgpt_token,
        .client_id = auth.credentials.chatgptClientId(ctx.env),
        .scope = cg.scope,
        .extra_auth = &cg.extra_auth,
        .redirect = cg.redirect,
    };
    var net_client = try shared.net.Client.init(ctx.gpa, ctx.io, ctx.env);
    defer net_client.deinit();
    if (try proxyInTheWay(&net_client, ctx.endpoints.chatgpt_token, err)) return 1;
    var lines: StdinLines = .{ .r = ctx.stdin };
    const tr = try auth.oauth.login(ctx.gpa, ctx.io, ctx.env, &net_client, flow, no_browser, out, .{ .ctx = &lines, .readLineFn = StdinLines.readLine });
    defer tr.deinit();
    var wiping: shared.secret.Wiping = .init(ctx.gpa);
    var scratch = std.heap.ArenaAllocator.init(wiping.allocator());
    defer scratch.deinit();
    try st.put(cg.store_key, .{ .oauth = try cg.credential(scratch.allocator(), tr.value, null, ctx.now_ms) });
    try out.writeAll("signed in to chatgpt\n");
    return 0;
}

fn loginCopilot(ctx: Ctx, st: *auth.Store, no_browser: bool, out: *std.Io.Writer, err: *std.Io.Writer) anyerror!u8 {
    const gd = auth.github_device;
    try st.check();
    var net_client = try shared.net.Client.init(ctx.gpa, ctx.io, ctx.env);
    defer net_client.deinit();
    if (try proxyInTheWay(&net_client, ctx.endpoints.device, err)) return 1;
    const token = gd.login(ctx.gpa, ctx.io, ctx.env, &net_client, out, .{
        .client_id = auth.credentials.copilotClientId(ctx.env),
        .no_browser = no_browser,
        .device_url = ctx.endpoints.device,
        .token_url = ctx.endpoints.device_token,
        .second_ms = ctx.endpoints.second_ms,
    }) catch |e| switch (e) {
        error.LoginTimedOut => {
            try err.writeAll("cx: the code expired before the sign-in was approved; run the command again for a new one\n");
            return 1;
        },
        else => return e,
    };
    defer shared.secret.zeroAndFree(ctx.gpa, token);
    // GitHub issues no refresh token here, and the token has no expiry.
    try st.put(gd.store_key, .{ .oauth = .{ .refresh_token = "", .access_token = token } });
    try out.writeAll("signed in to copilot\n");
    return 0;
}

fn loginApiKey(ctx: Ctx, st: *auth.Store, provider: []const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    try out.print("Paste API key for {s}: ", .{provider});
    try out.flush();
    const line = blk: {
        var echo: NoEcho = .{};
        if (ctx.tty) |fd| echo.begin(fd);
        defer if (echo.active) {
            echo.end();
            out.writeAll("\n") catch {};
        };
        break :blk (try ctx.stdin.takeDelimiter('\n')) orelse "";
    };
    // At a terminal the user's Enter ended the prompt line (or the defer did).
    if (ctx.tty == null) try out.writeAll("\n");
    if (line.len >= max_line_bytes) return error.LineTooLong;
    const key = std.mem.trim(u8, line, " \t\r\n");
    if (key.len == 0) {
        try err.writeAll("cx: empty API key; nothing stored\n");
        return 1;
    }
    if (!auth.google_cloud.plausibleToken(key)) {
        try err.writeAll("cx: the API key holds whitespace or control characters; nothing stored\n");
        return 1;
    }
    try st.put(provider, .{ .api_key = key });
    try out.print("stored API key for {s}\n", .{provider});
    return 0;
}

/// Turns terminal echo off for the length of a key read and back on after,
/// including when SIGINT, SIGTERM or SIGHUP arrives in between: the handler
/// restores the terminal and then lets the signal take its default action.
const NoEcho = struct {
    active: bool = false,
    old_actions: [signals.len]posix.Sigaction = undefined,

    const signals = [_]posix.SIG{ .INT, .TERM, .HUP };
    var fd: posix.fd_t = -1;
    var saved: posix.termios = undefined;

    fn begin(self: *NoEcho, tty_fd: posix.fd_t) void {
        const t = posix.tcgetattr(tty_fd) catch return;
        fd = tty_fd;
        saved = t;
        const act: posix.Sigaction = .{
            .handler = .{ .handler = onSignal },
            .mask = posix.sigemptyset(),
            .flags = posix.SA.RESETHAND,
        };
        for (signals, &self.old_actions) |sig, *old| posix.sigaction(sig, &act, old);
        var quiet = t;
        quiet.lflag.ECHO = false;
        posix.tcsetattr(tty_fd, .NOW, quiet) catch {
            self.restoreHandlers();
            return;
        };
        self.active = true;
    }

    fn end(self: *NoEcho) void {
        posix.tcsetattr(fd, .NOW, saved) catch {};
        self.restoreHandlers();
        self.active = false;
    }

    fn restoreHandlers(self: *NoEcho) void {
        for (signals, &self.old_actions) |sig, *old| posix.sigaction(sig, old, null);
    }

    fn onSignal(sig: posix.SIG) callconv(.c) void {
        posix.tcsetattr(fd, .NOW, saved) catch {};
        // RESETHAND restored the default action.
        posix.raise(sig) catch {};
    }
};

// Tests

const TestHome = struct {
    tmp: std.testing.TmpDir,
    home: [:0]u8,
    env: std.process.Environ.Map,
    endpoints: Endpoints = .{},

    fn init() !TestHome {
        const gpa = std.testing.allocator;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
        errdefer gpa.free(home);
        var env: std.process.Environ.Map = .init(gpa);
        errdefer env.deinit();
        try env.put("CX_HOME", home);
        try env.put("CX_NO_KEYCHAIN", "1");
        return .{ .tmp = tmp, .home = home, .env = env };
    }

    fn deinit(self: *TestHome) void {
        self.env.deinit();
        std.testing.allocator.free(self.home);
        self.tmp.cleanup();
    }

    const Result = struct { code: u8, out: []u8, err: []u8 };

    fn call(self: *TestHome, input: []const u8, args: []const []const u8) !Result {
        const gpa = std.testing.allocator;
        var reader: std.Io.Reader = .fixed(input);
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var err: std.Io.Writer.Allocating = .init(gpa);
        defer err.deinit();
        const code = try runWith(.{ .gpa = gpa, .io = std.testing.io, .env = &self.env, .stdin = &reader, .tty = null, .now_ms = 0, .endpoints = self.endpoints }, args, &out.writer, &err.writer);
        const o = try out.toOwnedSlice();
        errdefer gpa.free(o);
        return .{ .code = code, .out = o, .err = try err.toOwnedSlice() };
    }
};

fn freeResult(r: TestHome.Result) void {
    std.testing.allocator.free(r.out);
    std.testing.allocator.free(r.err);
}

test "login stores an API key from stdin; list shows kind only; logout removes it" {
    var h = try TestHome.init();
    defer h.deinit();
    {
        const r = try h.call("  sk-test-123\n", &.{ "login", "anthropic" });
        defer freeResult(r);
        try std.testing.expectEqual(@as(u8, 0), r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.out, "sk-test") == null);
        try std.testing.expect(std.mem.indexOf(u8, r.err, "sk-test") == null);
    }
    var st = auth.Store.init(std.testing.allocator, std.testing.io, &h.env, h.home);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("sk-test-123", (try st.get(arena.allocator(), "anthropic")).?.api_key);
    try st.put("google-cloud", .{ .oauth = .{ .refresh_token = "1//secret-rt", .access_token = "ya29.secret" } });
    {
        const r = try h.call("", &.{"list"});
        defer freeResult(r);
        try std.testing.expectEqual(@as(u8, 0), r.code);
        try std.testing.expectEqualStrings("anthropic\tapi_key\ngoogle-cloud\toauth\n", r.out);
    }
    {
        const r = try h.call("", &.{ "logout", "anthropic" });
        defer freeResult(r);
        try std.testing.expectEqualStrings("removed anthropic\n", r.out);
    }
    {
        const r = try h.call("", &.{ "logout", "anthropic" });
        defer freeResult(r);
        try std.testing.expectEqualStrings("no credential for anthropic\n", r.out);
    }
    _ = try st.remove("google-cloud");
    {
        const r = try h.call("", &.{"list"});
        defer freeResult(r);
        try std.testing.expectEqualStrings("no stored credentials\n", r.out);
    }
}

test "login refuses empty, spaced, and over-long keys and bad provider ids" {
    var h = try TestHome.init();
    defer h.deinit();
    const long = @as([max_line_bytes + 10]u8, @splat('k')) ++ "\n";
    for ([_][]const u8{ "\n", "", "  \t\r\n", "sk one\n", "sk\x1b[2J\n", long }) |input| {
        const r = try h.call(input, &.{ "login", "anthropic" });
        defer freeResult(r);
        try std.testing.expectEqual(@as(u8, 1), r.code);
    }
    for ([_][]const u8{ "Anthropic", "../x", "a_b", "" }) |id| {
        const r = try h.call("sk\n", &.{ "login", id });
        defer freeResult(r);
        try std.testing.expectEqual(@as(u8, 1), r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.err, "invalid provider id") != null);
    }
    {
        const r = try h.call("sk\n", &.{ "login", "anthropic", "--no-browser" });
        defer freeResult(r);
        try std.testing.expectEqual(@as(u8, 1), r.code);
    }
    // Nothing was written.
    try std.testing.expectError(error.FileNotFound, h.tmp.dir.statFile(std.testing.io, "auth.json", .{}));
}

test "usage, help, and unknown subcommands" {
    var h = try TestHome.init();
    defer h.deinit();
    inline for (.{ &[_][]const u8{}, &[_][]const u8{"frob"}, &[_][]const u8{"login"}, &[_][]const u8{"logout"}, &[_][]const u8{ "list", "x" } }) |args| {
        const r = try h.call("", args);
        defer freeResult(r);
        try std.testing.expectEqual(@as(u8, 1), r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.err, "cx auth login") != null);
    }
    const r = try h.call("", &.{ "login", "--help" });
    defer freeResult(r);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "cx auth logout <provider>") != null);
}

test "google-cloud login without an OAuth client names both ways forward" {
    const build_options = @import("build_options");
    if (build_options.google_cloud_client_id != null) return error.SkipZigTest;
    var h = try TestHome.init();
    defer h.deinit();
    const r = try h.call("", &.{ "login", "google-cloud", "--no-browser" });
    defer freeResult(r);
    try std.testing.expectEqual(@as(u8, 1), r.code);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "CX_GOOGLE_CLOUD_CLIENT_ID") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "CX_GOOGLE_CLOUD_CLIENT_SECRET") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "gcloud auth application-default login") != null);
    const bad = try h.call("", &.{ "login", "google-cloud", "--browser" });
    defer freeResult(bad);
    try std.testing.expectEqual(@as(u8, 1), bad.code);
}

test "store errors become clear messages without secrets" {
    var h = try TestHome.init();
    defer h.deinit();
    try h.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "auth.json", .data = "{\"anthropic\":{\"api_key\":\"sk-leak\"" });
    for ([_][]const []const u8{ &.{"list"}, &.{ "logout", "anthropic" } }) |args| {
        const r = try h.call("sk-new\n", args);
        defer freeResult(r);
        try std.testing.expectEqual(@as(u8, 1), r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.err, "damaged") != null);
        try std.testing.expect(std.mem.indexOf(u8, r.err, "sk-leak") == null);
    }
    const r = try h.call("sk-new\n", &.{ "login", "anthropic" });
    defer freeResult(r);
    try std.testing.expectEqual(@as(u8, 1), r.code);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "sk-new") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "sk-new") == null);
}

test "list prints control bytes in provider names as ?" {
    var h = try TestHome.init();
    defer h.deinit();
    try h.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "auth.json", .data = "{\"a\\u001b[2Jb\":{\"api_key\":\"k\"}}" });
    const r = try h.call("", &.{"list"});
    defer freeResult(r);
    try std.testing.expectEqualStrings("a?[2Jb\tapi_key\n", r.out);
}

test "NoEcho turns echo off and restores the terminal" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // Only meaningful on a real terminal; CI has none, so open the controlling
    // terminal if there is one and skip otherwise.
    const tty = std.Io.Dir.cwd().openFile(std.testing.io, "/dev/tty", .{ .mode = .read_write }) catch return error.SkipZigTest;
    defer tty.close(std.testing.io);
    const before = posix.tcgetattr(tty.handle) catch return error.SkipZigTest;
    var e: NoEcho = .{};
    e.begin(tty.handle);
    try std.testing.expect(e.active);
    try std.testing.expect(!(try posix.tcgetattr(tty.handle)).lflag.ECHO);
    e.end();
    try std.testing.expectEqual(before.lflag.ECHO, (try posix.tcgetattr(tty.handle)).lflag.ECHO);
}

/// Answers each request with the next of `bodies`, status 200, and keeps the last body received.
const SignInServer = struct {
    lb: shared.net.Loopback,
    bodies: []const []const u8,
    last: [1024]u8 = undefined,
    last_len: usize = 0,

    fn serve(self: *SignInServer, io: std.Io) void {
        const gpa = std.testing.allocator;
        for (self.bodies) |body| {
            var req = self.lb.acceptRequest(gpa, io, 1 << 16) catch return;
            defer req.deinit(gpa);
            self.last_len = @min(req.body.len, self.last.len);
            @memcpy(self.last[0..self.last_len], req.body[0..self.last_len]);
            var buf: [2048]u8 = undefined;
            const reply = std.fmt.bufPrint(&buf, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body }) catch return;
            self.lb.respondRaw(io, reply) catch return;
        }
    }
};

test "R9: chatgpt --no-browser login stores a token for its account" {
    const io = std.testing.io;
    var h = try TestHome.init();
    defer h.deinit();
    var token_buf: [512]u8 = undefined;
    const token = auth.jwt.testToken(&token_buf, "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct_test\"}}");
    var body_buf: [1024]u8 = undefined;
    const good = try std.fmt.bufPrint(&body_buf, "{{\"access_token\":\"{s}\",\"refresh_token\":\"rt-secret\",\"expires_in\":600}}", .{token});
    const cases = [_]struct { body: []const u8, code: u8, err: []const u8 = "" }{
        .{ .body = "{\"access_token\":\"not-a-jwt\",\"refresh_token\":\"rt-secret\"}", .code = 1, .err = "cx: OpenAI's reply names no ChatGPT account; nothing stored\n" },
        .{ .body = "{\"error\":\"invalid_grant\",\"error_description\":\"bad code pasted-code\"}", .code = 1, .err = "cx: the provider rejected the sign-in: invalid_grant: bad code [REDACTED]\n" },
        .{ .body = good, .code = 0 },
    };
    try h.env.put("CX_CHATGPT_CLIENT_ID", "my-app");
    for (cases) |c| {
        var srv: SignInServer = .{ .lb = try shared.net.Loopback.listen(io), .bodies = &.{c.body} };
        defer srv.lb.deinit(io);
        var fut = try io.concurrent(SignInServer.serve, .{ &srv, io });
        defer fut.cancel(io);
        var url_buf: [64]u8 = undefined;
        h.endpoints.chatgpt_token = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/oauth/token", .{srv.lb.port()});
        const r = try h.call("pasted-code\n", &.{ "login", "chatgpt", "--no-browser" });
        defer freeResult(r);
        try std.testing.expectEqual(c.code, r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.out, "redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fcallback") != null);
        try std.testing.expect(std.mem.indexOf(u8, r.out, "originator=cx") != null);
        try std.testing.expect(std.mem.indexOf(u8, r.out, "client_id=my-app&") != null);
        for ([_][]const u8{ "rt-secret", "acct_test", "pasted-code", token }) |s| try std.testing.expect(std.mem.indexOf(u8, r.out, s) == null);
        try std.testing.expectEqualStrings(c.err, r.err);
        const listed = try h.call("", &.{"list"});
        defer freeResult(listed);
        try std.testing.expectEqual(c.code == 0, std.mem.indexOf(u8, listed.out, "chatgpt") != null);
    }
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var st = auth.Store.init(std.testing.allocator, io, &h.env, h.home);
    const stored = (try st.get(arena.allocator(), "chatgpt")).?.oauth;
    try std.testing.expectEqualStrings(token, stored.access_token);
    try std.testing.expectEqualStrings("rt-secret", stored.refresh_token);
    try std.testing.expectEqual(@as(i64, 600_000), stored.expires_ms);
}

test "R9: copilot --no-browser login shows the code and stores the GitHub token" {
    const io = std.testing.io;
    var h = try TestHome.init();
    defer h.deinit();
    var srv: SignInServer = .{ .lb = try shared.net.Loopback.listen(io), .bodies = &.{
        "{\"device_code\":\"dc\",\"user_code\":\"AB12-CD34\",\"verification_uri\":\"https://github.com/login/device\",\"interval\":1}",
        "{\"access_token\":\"gho_secret\"}",
    } };
    defer srv.lb.deinit(io);
    var fut = try io.concurrent(SignInServer.serve, .{ &srv, io });
    defer fut.cancel(io);
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/x", .{srv.lb.port()});
    h.endpoints = .{ .device = url, .device_token = url, .second_ms = 1 };
    try h.env.put("CX_COPILOT_CLIENT_ID", "my-app");
    const r = try h.call("", &.{ "login", "copilot", "--no-browser" });
    defer freeResult(r);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "AB12-CD34") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "gho_secret") == null);
    fut.await(io);
    try std.testing.expect(std.mem.startsWith(u8, srv.last[0..srv.last_len], "client_id=my-app&device_code=dc"));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var st = auth.Store.init(std.testing.allocator, io, &h.env, h.home);
    try std.testing.expectEqualStrings("gho_secret", (try st.get(arena.allocator(), "copilot")).?.oauth.access_token);
}

test "copilot login that ends without a token says why and stores nothing" {
    const io = std.testing.io;
    var h = try TestHome.init();
    defer h.deinit();
    for ([_]struct { poll: []const u8, want: []const u8 }{
        .{ .poll = "{\"error\":\"expired_token\"}", .want = "the code expired" },
        .{ .poll = "{\"error\":\"access_denied\"}", .want = "denied" },
        .{ .poll = "{\"error\":\"incorrect_client_credentials\"}", .want = "CX_COPILOT_CLIENT_ID" },
    }) |c| {
        var srv: SignInServer = .{ .lb = try shared.net.Loopback.listen(io), .bodies = &.{
            "{\"device_code\":\"dc-secret\",\"user_code\":\"AB12-CD34\",\"verification_uri\":\"https://github.com/login/device\",\"interval\":1}",
            c.poll,
        } };
        defer srv.lb.deinit(io);
        var fut = try io.concurrent(SignInServer.serve, .{ &srv, io });
        defer fut.cancel(io);
        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/x", .{srv.lb.port()});
        h.endpoints = .{ .device = url, .device_token = url, .second_ms = 1 };
        const r = try h.call("", &.{ "login", "copilot", "--no-browser" });
        defer freeResult(r);
        try std.testing.expectEqual(@as(u8, 1), r.code);
        try std.testing.expect(std.mem.indexOf(u8, r.err, c.want) != null);
        try std.testing.expect(std.mem.indexOf(u8, r.out, "dc-secret") == null and std.mem.indexOf(u8, r.err, "dc-secret") == null);
        try std.testing.expectError(error.FileNotFound, h.tmp.dir.statFile(io, "auth.json", .{}));
    }
}

test "sign-in errors become messages that name the way out" {
    for ([_]struct { e: anyerror, want: []const u8 }{
        .{ .e = error.CallbackPortsBusy, .want = "--no-browser" },
        .{ .e = error.Timeout, .want = "did not answer" },
        .{ .e = error.LoginTimedOut, .want = "timed out waiting" },
        .{ .e = error.FileLocksUnsupported, .want = "CX_HOME" },
        .{ .e = error.SignInDenied, .want = "denied in the browser" },
        .{ .e = error.AccessDenied, .want = "CX_HOME" },
        .{ .e = error.ReadOnlyFileSystem, .want = "CX_HOME" },
        .{ .e = error.ImplausibleToken, .want = "no usable token" },
    }) |c| {
        var buf: [512]u8 = undefined;
        var err: std.Io.Writer = .fixed(&buf);
        try report(&err, c.e);
        try std.testing.expect(std.mem.indexOf(u8, err.buffered(), c.want) != null);
        try std.testing.expect(std.mem.indexOf(u8, err.buffered(), @errorName(c.e)) == null);
    }
}

/// Runs `cx auth login <id>` against a server that would refuse the sign-in. Returns its
/// result and whether the server was asked.
fn refusedLogin(h: *TestHome, id: []const u8) !struct { r: TestHome.Result, asked: bool } {
    const io = std.testing.io;
    var srv: SignInServer = .{ .lb = try shared.net.Loopback.listen(io), .bodies = &.{"{\"error\":\"unauthorized_client\"}"} };
    defer srv.lb.deinit(io);
    var fut = try io.concurrent(SignInServer.serve, .{ &srv, io });
    defer fut.cancel(io);
    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/x", .{srv.lb.port()});
    h.endpoints = .{ .chatgpt_token = url, .device = url, .device_token = url, .second_ms = 1 };
    const r = try h.call("pasted-code\n", &.{ "login", id, "--no-browser" });
    return .{ .r = r, .asked = srv.last_len > 0 };
}

test "https through a proxy is refused before the sign-in, with the way out" {
    for ([_][2][]const u8{ .{ "chatgpt", "auth.test" }, .{ "copilot", "auth.test" }, .{ "google-cloud", "oauth2.googleapis.com" } }) |c| {
        var h = try TestHome.init();
        defer h.deinit();
        try h.env.put("HTTPS_PROXY", "http://user:hunter2@127.0.0.1:1");
        try h.env.put("CX_GOOGLE_CLOUD_CLIENT_ID", "id");
        try h.env.put("CX_GOOGLE_CLOUD_CLIENT_SECRET", "dummy");
        const url = "https://auth.test/x";
        h.endpoints = .{ .chatgpt_token = url, .device = url, .device_token = url, .second_ms = 1 };
        const r = try h.call("pasted\n", &.{ "login", c[0], "--no-browser" });
        defer freeResult(r);
        errdefer std.debug.print("{s}: {s}{s}\n", .{ c[0], r.out, r.err });
        try std.testing.expectEqual(@as(u8, 1), r.code);
        try std.testing.expectEqualStrings("", r.out);
        var want: [128]u8 = undefined;
        try std.testing.expect(std.mem.indexOf(u8, r.err, try std.fmt.bufPrint(&want, "add {s} to NO_PROXY", .{c[1]})) != null);
        try std.testing.expect(std.mem.indexOf(u8, r.err, "hunter2") == null and std.mem.indexOf(u8, r.err, "127.0.0.1") == null);
    }
}

test "a store problem shows before the sign-in, not after it" {
    const io = std.testing.io;
    for ([_][]const u8{ "chatgpt", "copilot" }) |id| {
        var h = try TestHome.init();
        defer h.deinit();
        try h.tmp.dir.writeFile(io, .{ .sub_path = "auth.json", .data = "{\"anthropic\":" });
        const damaged = try refusedLogin(&h, id);
        defer freeResult(damaged.r);
        try std.testing.expectEqual(@as(u8, 1), damaged.r.code);
        try std.testing.expect(std.mem.indexOf(u8, damaged.r.err, "damaged") != null);
        try std.testing.expectEqualStrings("", damaged.r.out);
        try std.testing.expect(!damaged.asked);

        // A directory that can no longer be written, with the lock file of earlier use in it,
        // and one that cannot be created.
        try h.tmp.dir.createDirPath(io, "ro");
        try h.tmp.dir.writeFile(io, .{ .sub_path = "ro/auth.lock", .data = "" });
        var ro = try h.tmp.dir.openDir(io, "ro", .{ .iterate = true });
        defer ro.close(io);
        try ro.setPermissions(io, .fromMode(0o555));
        defer ro.setPermissions(io, .fromMode(0o755)) catch {};
        // Root ignores the mode; nothing to test then.
        if (ro.createFile(io, "probe", .{})) |f| {
            f.close(io);
            continue;
        } else |_| {}
        for ([_][]const u8{ "ro", "ro/new/home" }) |sub| {
            const home = try std.fs.path.join(std.testing.allocator, &.{ h.home, sub });
            defer std.testing.allocator.free(home);
            try h.env.put("CX_HOME", home);
            const denied = try refusedLogin(&h, id);
            defer freeResult(denied.r);
            try std.testing.expectEqual(@as(u8, 1), denied.r.code);
            try std.testing.expect(std.mem.indexOf(u8, denied.r.err, "directory") != null);
            try std.testing.expect(std.mem.indexOf(u8, denied.r.err, "browser") == null);
            try std.testing.expectEqualStrings("", denied.r.out);
            try std.testing.expect(!denied.asked);
        }
    }
}

test "a failed sign-in leaves no new state directory behind, and does not hold the lock" {
    const io = std.testing.io;
    for ([_][]const u8{ "chatgpt", "copilot" }) |id| {
        var h = try TestHome.init();
        defer h.deinit();
        const home = try std.fs.path.join(std.testing.allocator, &.{ h.home, "new/home" });
        defer std.testing.allocator.free(home);
        try h.env.put("CX_HOME", home);
        const f = try refusedLogin(&h, id);
        defer freeResult(f.r);
        try std.testing.expectEqual(@as(u8, 1), f.r.code);
        try std.testing.expect(f.asked);
        var dir = try h.tmp.dir.openDir(io, ".", .{ .iterate = true });
        defer dir.close(io);
        var it = dir.iterate();
        try std.testing.expect(try it.next(io) == null);
    }
    var h = try TestHome.init();
    defer h.deinit();
    const HoldsLock = struct {
        var free: bool = false;
        fn read(_: *std.Io.Reader, _: *std.Io.Writer, _: std.Io.Limit) std.Io.Reader.StreamError!usize {
            // The pasted code is read in the middle of the sign-in.
            const lock = dir.?.createFile(std.testing.io, "auth.lock", .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true }) catch return error.EndOfStream;
            lock.close(std.testing.io);
            free = true;
            return error.EndOfStream;
        }
        var dir: ?std.Io.Dir = null;
    };
    HoldsLock.dir = h.tmp.dir;
    var buf: [64]u8 = undefined;
    var stdin: std.Io.Reader = .{ .vtable = &.{ .stream = HoldsLock.read }, .buffer = &buf, .seek = 0, .end = 0 };
    var sink_buf: [4096]u8 = undefined;
    var out: std.Io.Writer = .fixed(&sink_buf);
    var err_buf: [512]u8 = undefined;
    var err: std.Io.Writer = .fixed(&err_buf);
    const code = try runWith(.{ .gpa = std.testing.allocator, .io = io, .env = &h.env, .stdin = &stdin, .tty = null, .now_ms = 0 }, &.{ "login", "chatgpt", "--no-browser" }, &out, &err);
    try std.testing.expectEqual(@as(u8, 1), code);
    try std.testing.expect(HoldsLock.free);
}

test "ML R14: cx auth logout vertex removes the stored google-cloud credential" {
    var h = try TestHome.init();
    defer h.deinit();
    var st = auth.Store.init(std.testing.allocator, std.testing.io, &h.env, h.home);
    try st.put("google-cloud", .{ .oauth = .{ .refresh_token = "1//secret-rt", .access_token = "ya29.secret" } });
    const r = try h.call("", &.{ "logout", "vertex" });
    defer freeResult(r);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try std.testing.expectEqualStrings("removed google-cloud\n", r.out);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect((try st.get(arena.allocator(), "google-cloud")) == null);
}

test "ML R14: cx auth login vertex without an OAuth client prints the google-cloud text" {
    const build_options = @import("build_options");
    if (build_options.google_cloud_client_id != null) return error.SkipZigTest;
    var h = try TestHome.init();
    defer h.deinit();
    const r = try h.call("", &.{ "login", "vertex" });
    defer freeResult(r);
    try std.testing.expectEqual(@as(u8, 1), r.code);
    try std.testing.expectEqualStrings(google_client_missing, r.err);
}
