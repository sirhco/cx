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
    \\  cx auth login <provider>                    Store an API key read from stdin
    \\  cx auth list                                List stored credentials (never secrets)
    \\  cx auth logout <provider>                   Remove a stored credential
    \\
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
        error.OAuthRejected => try err.print("cx: Google rejected the sign-in: {s}\n", .{auth.oauth.lastError()}),
        error.StateMismatch => try err.writeAll("cx: the pasted URL is from another sign-in attempt; try again\n"),
        error.AccessDenied => try err.writeAll("cx: sign-in was denied in the browser\n"),
        error.MissingCode => try err.writeAll("cx: the pasted URL has no authorization code\n"),
        error.NoRefreshToken => try err.writeAll("cx: Google returned no refresh token; run the sign-in again\n"),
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
        const provider = args[1];
        if (!try checkProvider(err, provider)) return 1;
        if (try st.remove(provider)) try out.print("removed {s}\n", .{provider}) else try out.print("no credential for {s}\n", .{provider});
        return 0;
    }
    if (std.mem.eql(u8, sub, "login")) {
        if (args.len < 2) return usage(err);
        const provider = args[1];
        if (!try checkProvider(err, provider)) return 1;
        if (std.mem.eql(u8, provider, auth.google_cloud.store_key)) {
            if (args.len > 3 or (args.len == 3 and !std.mem.eql(u8, args[2], "--no-browser"))) return usage(err);
            return loginGoogleCloud(ctx, &st, args.len == 3, out, err);
        }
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

fn loginGoogleCloud(ctx: Ctx, st: *auth.Store, no_browser: bool, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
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
        const code = try runWith(.{ .gpa = gpa, .io = std.testing.io, .env = &self.env, .stdin = &reader, .tty = null, .now_ms = 0 }, args, &out.writer, &err.writer);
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
