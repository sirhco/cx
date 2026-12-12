//! GitHub device flow (RFC 8628) for `cx auth login copilot`. cx shows a code, the user
//! enters it on github.com, and cx polls until GitHub hands out a token. Copilot takes that
//! token directly; it does not expire, so there is nothing to refresh.
//!
//! The flow needs no callback, so `--no-browser` only skips opening the page.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const oauth = @import("oauth.zig");
const net = shared.net;
const secret = shared.secret;

pub const store_key = "copilot";
pub const device_endpoint = "https://github.com/login/device/code";
pub const token_endpoint = "https://github.com/login/oauth/access_token";
/// otto's GitHub OAuth app, which has the device flow enabled.
pub const default_client_id = "Ov23liNvyZyqKthwNsRN";
pub const scope = "read:user";

const reply_cap = 64 * 1024;
/// Consecutive polls that may fail to reach GitHub before login gives up.
const max_poll_failures = 5;

pub const Device = struct {
    device_code: []const u8,
    /// 1..32 of `[A-Za-z0-9-]`: safe to print.
    user_code: []const u8,
    /// Always on https://github.com/, and made of `[A-Za-z0-9-._~/?=&%]`.
    verification_uri: []const u8,
    interval_s: i64,
    expires_s: i64,
};

/// The reply to the device code request. Anything but a usable code is `DeviceFlowRejected`.
/// Strings are copied into `arena`.
pub fn parseDevice(arena: std.mem.Allocator, status: u16, body: []const u8) error{ DeviceFlowRejected, OutOfMemory }!Device {
    const Raw = struct {
        device_code: []const u8 = "",
        user_code: []const u8 = "",
        verification_uri: []const u8 = "",
        interval: i64 = 5,
        expires_in: i64 = 900,
    };
    if (status != 200) return error.DeviceFlowRejected;
    const r = std.json.parseFromSliceLeaky(Raw, arena, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.DeviceFlowRejected,
    };
    if (r.device_code.len == 0 or r.user_code.len == 0 or r.user_code.len > 32) return error.DeviceFlowRejected;
    for (r.user_code) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return error.DeviceFlowRejected;
    // It is printed and opened in a browser: only GitHub's own page, and only plain URL characters.
    if (!std.mem.startsWith(u8, r.verification_uri, "https://github.com/") or r.verification_uri.len > 256) return error.DeviceFlowRejected;
    for (r.verification_uri["https:".len..]) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-._~/?=&%", c) == null) return error.DeviceFlowRejected;
    return .{
        .device_code = r.device_code,
        .user_code = r.user_code,
        .verification_uri = r.verification_uri,
        .interval_s = std.math.clamp(r.interval, 1, 60),
        .expires_s = std.math.clamp(r.expires_in, 1, 1800),
    };
}

pub const Poll = union(enum) {
    token: []const u8,
    pending,
    /// Wait at least this many seconds between polls from now on, or 5 more than before.
    slow_down: ?i64,
    expired,
    denied,
    /// A refusal polling again cannot fix, such as a wrong client id.
    rejected,
    /// An answer that is not GitHub's, such as a proxy's 502 page.
    unreadable,
};

/// One poll's reply. GitHub answers 200 even for errors. The token is copied into `arena`.
pub fn parsePoll(arena: std.mem.Allocator, body: []const u8) error{OutOfMemory}!Poll {
    const Raw = struct { access_token: ?[]const u8 = null, @"error": ?[]const u8 = null, interval: ?i64 = null };
    const r = std.json.parseFromSliceLeaky(Raw, arena, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .unreadable,
    };
    if (r.@"error") |e| {
        if (std.mem.eql(u8, e, "authorization_pending")) return .pending;
        if (std.mem.eql(u8, e, "slow_down")) return .{ .slow_down = if (r.interval) |i| std.math.clamp(i, 1, 300) else null };
        if (std.mem.eql(u8, e, "expired_token")) return .expired;
        if (std.mem.eql(u8, e, "access_denied")) return .denied;
        return .rejected;
    }
    const tok = r.access_token orelse return .unreadable;
    if (tok.len == 0 or tok.len > 4096) return .unreadable;
    for (tok) |c| if (c <= 0x20 or c >= 0x7f) return .unreadable;
    return .{ .token = tok };
}

pub const Options = struct {
    client_id: []const u8 = default_client_id,
    no_browser: bool = false,
    device_url: []const u8 = device_endpoint,
    token_url: []const u8 = token_endpoint,
    opener: oauth.Opener = oauth.system_opener,
    /// Milliseconds per second of polling interval. Tests lower it.
    second_ms: i64 = 1000,
    /// Longest one request may take, so that a stalled connection cannot hold up the sign-in.
    request_limit_ms: i64 = 30_000,
};

/// Signs in and returns the GitHub token; the caller frees it with `secret.zeroAndFree`.
/// Errors: `DeviceFlowRejected`, `AccessDenied`, `LoginTimedOut` (the code expired),
/// `Timeout` (a request took too long), and network errors.
pub fn login(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, client: *net.Client, out: *std.Io.Writer, opts: Options) ![]u8 {
    var wiping: secret.Wiping = .init(gpa);
    var scratch = std.heap.ArenaAllocator.init(wiping.allocator());
    defer scratch.deinit();
    const sa = scratch.allocator();

    const ask = try oauth.formEncode(sa, &.{ .{ "client_id", opts.client_id }, .{ "scope", scope } });
    const first = try postWithin(gpa, io, client, opts.device_url, ask, opts.request_limit_ms);
    defer secret.zeroAndFree(gpa, first.body);
    const dev = try parseDevice(sa, first.status, first.body);
    try out.print("Open this URL to sign in:\n{s}\nand enter the code: {s}\n", .{ dev.verification_uri, dev.user_code });
    try out.flush();
    if (!opts.no_browser) opts.opener.openFn(opts.opener.ctx, gpa, io, env, dev.verification_uri);

    const form = try oauth.formEncode(sa, &.{
        .{ "client_id", opts.client_id },
        .{ "device_code", dev.device_code },
        .{ "grant_type", "urn:ietf:params:oauth:grant-type:device_code" },
    });
    var interval = dev.interval_s;
    // Pauses at their nominal length plus the time the requests took.
    var waited_ms: i64 = 0;
    var failures: u32 = 0;
    // A poll due after the code has expired could not succeed, so it is not waited for.
    while (waited_ms + interval * 1000 < dev.expires_s * 1000) {
        try io.sleep(.fromMilliseconds(interval * opts.second_ms), .awake);
        const started = std.Io.Clock.awake.now(io);
        waited_ms += interval * 1000;
        const limit_ms = @min(opts.request_limit_ms, dev.expires_s * 1000 - waited_ms);
        const result = postWithin(gpa, io, client, opts.token_url, form, limit_ms);
        waited_ms += started.untilNow(io, .awake).toMilliseconds();
        const r = result catch |err| {
            failures += 1;
            if (err == error.Canceled or err == error.OutOfMemory or failures >= max_poll_failures) return err;
            continue;
        };
        defer secret.zeroAndFree(gpa, r.body);
        // Per poll, so that memory does not grow with the number of polls.
        var poll_arena = std.heap.ArenaAllocator.init(wiping.allocator());
        defer poll_arena.deinit();
        // Any other status is a gateway's or a redirect's, whatever the body says.
        const poll: Poll = switch (r.status) {
            200, 400, 401 => try parsePoll(poll_arena.allocator(), r.body),
            else => .unreadable,
        };
        switch (poll) {
            .token => |t| return gpa.dupe(u8, t),
            .pending => failures = 0,
            .slow_down => |s| {
                failures = 0;
                interval = @max(interval + 5, s orelse 0);
            },
            .expired => return error.LoginTimedOut,
            .denied => return error.AccessDenied,
            .rejected => return error.DeviceFlowRejected,
            .unreadable => {
                failures += 1;
                if (failures >= max_poll_failures) return error.DeviceFlowRejected;
            },
        }
    }
    return error.LoginTimedOut;
}

const Race = union(enum) { reply: anyerror!net.Fetched, timer: std.Io.Cancelable!void };

/// `postForm`, or `Timeout` after `limit_ms`. The request runs in its own task, so a
/// cancelled caller gets `Canceled` and not the error the broken-off request made of it.
/// The caller frees the body with `secret.zeroAndFree`.
fn postWithin(gpa: std.mem.Allocator, io: std.Io, client: *net.Client, url: []const u8, form: []const u8, limit_ms: i64) anyerror!net.Fetched {
    var buf: [2]Race = undefined;
    var race = std.Io.Select(Race).init(io, &buf);
    defer while (race.cancel()) |left| switch (left) {
        .reply => |r| if (r) |f| secret.zeroAndFree(gpa, f.body) else |_| {},
        .timer => {},
    };
    try race.concurrent(.timer, sleepFor, .{ io, limit_ms });
    try race.concurrent(.reply, post, .{ gpa, client, url, form });
    switch (try race.await()) {
        .reply => |r| return r,
        .timer => {
            // GitHub hands a token out once: use a reply that arrived together with the timer.
            while (race.cancel()) |left| switch (left) {
                .reply => |r| if (r) |f| return f else |_| {},
                .timer => {},
            };
            return error.Timeout;
        },
    }
}

fn post(gpa: std.mem.Allocator, client: *net.Client, url: []const u8, form: []const u8) anyerror!net.Fetched {
    return client.postForm(gpa, url, form, reply_cap);
}

fn sleepFor(io: std.Io, ms: i64) std.Io.Cancelable!void {
    return io.sleep(.fromMilliseconds(ms), .awake);
}

// ---------------------------------------------------------------- tests

test "parseDevice clamps times and refuses unsafe replies" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try parseDevice(a, 200, "{\"device_code\":\"dc\",\"user_code\":\"AB12-CD34\",\"verification_uri\":\"https://github.com/login/device\",\"expires_in\":99999,\"interval\":0}");
    try std.testing.expectEqualStrings("AB12-CD34", d.user_code);
    try std.testing.expectEqual(@as(i64, 1), d.interval_s);
    try std.testing.expectEqual(@as(i64, 1800), d.expires_s);
    for ([_][]const u8{
        "<html>",
        "{\"error\":\"unauthorized_client\"}",
        "{\"device_code\":\"dc\",\"user_code\":\"A\\u001b[2J\",\"verification_uri\":\"https://github.com/login/device\"}",
        "{\"device_code\":\"dc\",\"user_code\":\"AB\",\"verification_uri\":\"https://github.com.evil.example/x\"}",
        "{\"device_code\":\"dc\",\"user_code\":\"AB\",\"verification_uri\":\"file:///etc/passwd\"}",
        "{\"device_code\":\"dc\",\"user_code\":\"AB\",\"verification_uri\":\"https://github.com/$(x)\"}",
        "{\"device_code\":\"dc\",\"user_code\":\"AB\",\"verification_uri\":\"https://github.com/a\\u009bb\"}",
        "{\"device_code\":\"dc\",\"user_code\":\"AB\",\"verification_uri\":\"https://github.com/x\",\"interval\":99999999999999999999}",
        "{\"device_code\":\"dc\",\"user_code\":\"AB\",\"verification_uri\":\"https://github.com/x\",\"expires_in\":1e999}",
    }) |body| try std.testing.expectError(error.DeviceFlowRejected, parseDevice(a, 200, body));
    try std.testing.expectError(error.DeviceFlowRejected, parseDevice(a, 404, "{}"));
}

test "parsePoll maps GitHub's errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("gho_x", (try parsePoll(a, "{\"access_token\":\"gho_x\",\"scope\":\"read:user\"}")).token);
    try std.testing.expectEqual(Poll.pending, try parsePoll(a, "{\"error\":\"authorization_pending\"}"));
    try std.testing.expectEqual(Poll{ .slow_down = 10 }, try parsePoll(a, "{\"error\":\"slow_down\",\"interval\":10}"));
    try std.testing.expectEqual(Poll.expired, try parsePoll(a, "{\"error\":\"expired_token\"}"));
    try std.testing.expectEqual(Poll.denied, try parsePoll(a, "{\"error\":\"access_denied\"}"));
    try std.testing.expectEqual(Poll.rejected, try parsePoll(a, "{\"error\":\"incorrect_client_credentials\"}"));
    for ([_][]const u8{ "<html>", "{}", "{\"access_token\":\"a b\"}" }) |b| try std.testing.expectEqual(Poll.unreadable, try parsePoll(a, b));
}

/// Fails a test that blocks for longer than 60 s instead of hanging the suite.
fn watchdog(io: std.Io) void {
    io.sleep(.fromSeconds(60), .awake) catch return;
    @panic("github_device test timed out after 60 s");
}

/// Answers one request per entry of `replies`, in order: with the entry as it is when it
/// starts with "HTTP/", never when it is empty, else with status 200 and the entry as body.
const TestServer = struct {
    lb: net.Loopback,
    replies: []const []const u8,
    forms: [8][512]u8 = undefined,
    form_lens: [8]usize = @splat(0),
    served: usize = 0,
    /// The connection of the last request left unanswered, kept open.
    stalled: @FieldType(net.Loopback, "conn") = null,

    fn serve(self: *TestServer, io: std.Io) void {
        const gpa = std.testing.allocator;
        for (self.replies, 0..) |body, i| {
            var req = self.lb.acceptRequest(gpa, io, 1 << 16) catch return;
            defer req.deinit(gpa);
            self.form_lens[i] = @min(req.body.len, self.forms[i].len);
            @memcpy(self.forms[i][0..self.form_lens[i]], req.body[0..self.form_lens[i]]);
            self.served += 1;
            if (body.len == 0) {
                if (self.stalled) |c| c.close(io);
                self.stalled = self.lb.conn;
                self.lb.conn = null;
                continue;
            }
            var buf: [1024]u8 = undefined;
            const reply = if (std.mem.startsWith(u8, body, "HTTP/")) body else std.fmt.bufPrint(&buf, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body }) catch unreachable;
            self.lb.respondRaw(io, reply) catch return;
        }
    }

    fn deinit(self: *TestServer, io: std.Io) void {
        if (self.stalled) |c| c.close(io);
        self.lb.deinit(io);
    }
};

/// Counts the pages it is asked to open and keeps the last URL.
const FakeOpener = struct {
    opened: usize = 0,
    url_buf: [256]u8 = undefined,
    url_len: usize = 0,
    /// Set when a page was opened.
    called: std.Io.Event = .unset,

    fn open(ctx: ?*anyopaque, _: std.mem.Allocator, io: std.Io, _: *const std.process.Environ.Map, url: []const u8) void {
        const self: *FakeOpener = @ptrCast(@alignCast(ctx.?));
        self.opened += 1;
        self.url_len = url.len;
        @memcpy(self.url_buf[0..url.len], url);
        self.called.set(io);
    }
};

/// One sign-in against a server that gives `replies`.
const Trial = struct {
    srv: TestServer,
    browser: FakeOpener = .{},
    /// Used in place of `browser`.
    opener: ?oauth.Opener = null,
    out_buf: [1024]u8 = undefined,
    out_len: usize = 0,

    fn init(replies: []const []const u8) !Trial {
        return .{ .srv = .{ .lb = try net.Loopback.listen(std.testing.io), .replies = replies } };
    }

    fn deinit(self: *Trial) void {
        self.srv.deinit(std.testing.io);
    }

    /// `login` with the URLs, the client id and the opener of `options` replaced.
    fn run(self: *Trial, options: Options) anyerror![]u8 {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        var dog = try io.concurrent(watchdog, .{io});
        defer dog.cancel(io);
        var env: std.process.Environ.Map = .init(gpa);
        defer env.deinit();
        var client = try net.Client.init(gpa, io, &env);
        defer client.deinit();
        var fut = try io.concurrent(TestServer.serve, .{ &self.srv, io });
        defer fut.cancel(io);
        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/x", .{self.srv.lb.port()});
        var out: std.Io.Writer = .fixed(&self.out_buf);
        defer self.out_len = out.end;
        var opts = options;
        opts.client_id = "cid";
        opts.device_url = url;
        opts.token_url = url;
        opts.opener = self.opener orelse .{ .ctx = &self.browser, .openFn = FakeOpener.open };
        return login(gpa, io, &env, &client, &out, opts);
    }

    fn form(self: *const Trial, i: usize) []const u8 {
        return self.srv.forms[i][0..self.srv.form_lens[i]];
    }

    fn printed(self: *const Trial) []const u8 {
        return self.out_buf[0..self.out_len];
    }
};

const test_device_reply = "{\"device_code\":\"dc\",\"user_code\":\"AB12-CD34\",\"verification_uri\":\"https://github.com/login/device\",\"expires_in\":900,\"interval\":1}";
const test_token_reply = "{\"access_token\":\"gho_secret\"}";
const test_pending_reply = "{\"error\":\"authorization_pending\"}";

test "login polls through pending and slow_down, and reports the other ends" {
    const cases = [_]struct { replies: []const []const u8, want: ?anyerror = null }{
        .{ .replies = &.{ test_device_reply, test_pending_reply, "oops", "{\"error\":\"slow_down\"}", test_token_reply } },
        // A gateway's error is not GitHub's refusal, even when it looks like one.
        .{ .replies = &.{ test_device_reply, "HTTP/1.1 503 Busy\r\nContent-Length: 16\r\nConnection: close\r\n\r\n{\"error\":\"busy\"}", test_token_reply } },
        .{ .replies = &.{ test_device_reply, "a", "b", "c", "d", test_token_reply } },
        .{ .replies = &.{ test_device_reply, "a", "b", "c", "d", "e" }, .want = error.DeviceFlowRejected },
        .{ .replies = &.{ test_device_reply, "{\"error\":\"incorrect_client_credentials\"}" }, .want = error.DeviceFlowRejected },
        .{ .replies = &.{ test_device_reply, "{\"error\":\"access_denied\"}" }, .want = error.AccessDenied },
        .{ .replies = &.{ test_device_reply, "{\"error\":\"expired_token\"}" }, .want = error.LoginTimedOut },
        .{ .replies = &.{"{\"error\":\"unauthorized_client\"}"}, .want = error.DeviceFlowRejected },
    };
    for (cases) |c| {
        var t: Trial = try .init(c.replies);
        defer t.deinit();
        const r = t.run(.{ .no_browser = true, .second_ms = 1 });
        defer if (r) |tok| secret.zeroAndFree(std.testing.allocator, tok) else |_| {};
        if (c.want) |e| try std.testing.expectError(e, r) else try std.testing.expectEqualStrings("gho_secret", try r);
        try std.testing.expectEqual(c.replies.len, t.srv.served);
        try std.testing.expectEqualStrings("client_id=cid&scope=read%3Auser", t.form(0));
        if (c.replies.len == 1) {
            try std.testing.expectEqualStrings("", t.printed());
            continue;
        }
        try std.testing.expectEqualStrings("client_id=cid&device_code=dc&grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Adevice_code", t.form(1));
        // The whole output: neither the device code nor the token is in it.
        try std.testing.expectEqualStrings("Open this URL to sign in:\nhttps://github.com/login/device\nand enter the code: AB12-CD34\n", t.printed());
        try std.testing.expectEqual(@as(usize, 0), t.browser.opened);
    }
}

test "login opens GitHub's page once, and only after a usable reply" {
    var t: Trial = try .init(&.{ test_device_reply, test_pending_reply, test_token_reply });
    defer t.deinit();
    secret.zeroAndFree(std.testing.allocator, try t.run(.{ .second_ms = 1 }));
    try std.testing.expectEqual(@as(usize, 1), t.browser.opened);
    try std.testing.expectEqualStrings("https://github.com/login/device", t.browser.url_buf[0..t.browser.url_len]);

    var bad: Trial = try .init(&.{"{\"device_code\":\"dc\",\"user_code\":\"AB\",\"verification_uri\":\"https://evil.example/\"}"});
    defer bad.deinit();
    try std.testing.expectError(error.DeviceFlowRejected, bad.run(.{ .second_ms = 1 }));
    try std.testing.expectEqual(@as(usize, 0), bad.browser.opened);
    try std.testing.expectEqualStrings("", bad.printed());
}

test "login stops when the code expires, without a poll or a wait past that time" {
    const reply = "{\"device_code\":\"dc\",\"user_code\":\"AB\",\"verification_uri\":\"https://github.com/login/device\",\"expires_in\":600,\"interval\":60}";
    // slow_down asks for the longest pause believed: 60 s + 300 s + 300 s is past the end.
    var t: Trial = try .init(&.{ reply, "{\"error\":\"slow_down\",\"interval\":9999999999}", test_pending_reply, test_token_reply });
    defer t.deinit();
    const r = t.run(.{ .no_browser = true, .second_ms = 1 });
    defer if (r) |tok| secret.zeroAndFree(std.testing.allocator, tok) else |_| {};
    try std.testing.expectError(error.LoginTimedOut, r);
    try std.testing.expectEqual(@as(usize, 3), t.srv.served);
}

test "login gives up on a stalled request and polls again" {
    var t: Trial = try .init(&.{ test_device_reply, "", test_token_reply });
    defer t.deinit();
    const tok = try t.run(.{ .no_browser = true, .second_ms = 1, .request_limit_ms = 2000 });
    defer secret.zeroAndFree(std.testing.allocator, tok);
    try std.testing.expectEqualStrings("gho_secret", tok);

    var first: Trial = try .init(&.{""});
    defer first.deinit();
    try std.testing.expectError(error.Timeout, first.run(.{ .no_browser = true, .request_limit_ms = 50 }));
}

test "login can be cancelled while a request is under way" {
    const io = std.testing.io;
    var t: Trial = try .init(&.{ test_device_reply, "" });
    defer t.deinit();
    var fut = try io.concurrent(Trial.run, .{ &t, Options{ .no_browser = true, .second_ms = 1 } });
    io.sleep(.fromMilliseconds(100), .awake) catch {};
    try std.testing.expectError(error.Canceled, fut.cancel(io));
}

test "login cancelled while the browser starts or between polls does not poll" {
    const io = std.testing.io;
    var t: Trial = try .init(&.{ test_device_reply, test_token_reply });
    defer t.deinit();
    var browser: oauth.CancelledOpener = .{};
    t.opener = browser.opener();
    var fut = try io.concurrent(Trial.run, .{ &t, Options{} });
    try browser.waiting.wait(io);
    const r = fut.cancel(io);
    defer if (r) |tok| secret.zeroAndFree(std.testing.allocator, tok) else |_| {};
    try std.testing.expectError(error.Canceled, r);
    try std.testing.expectEqual(@as(usize, 1), t.srv.served);

    // The first poll is a minute away, so this cancel lands in the pause before it.
    var paused: Trial = try .init(&.{"{\"device_code\":\"dc\",\"user_code\":\"AB\",\"verification_uri\":\"https://github.com/x\",\"interval\":60}"});
    defer paused.deinit();
    var paused_fut = try io.concurrent(Trial.run, .{ &paused, Options{} });
    try paused.browser.called.wait(io);
    io.sleep(.fromMilliseconds(50), .awake) catch {};
    try std.testing.expectError(error.Canceled, paused_fut.cancel(io));
}

test "a request counts toward the code's expiry and is cut off at it" {
    const io = std.testing.io;
    var t: Trial = try .init(&.{ "{\"device_code\":\"dc\",\"user_code\":\"AB\",\"verification_uri\":\"https://github.com/x\",\"expires_in\":3,\"interval\":1}", "", test_token_reply });
    defer t.deinit();
    const started = std.Io.Clock.awake.now(io);
    // The poll stalls with 2 s left. Uncounted, there would be time for another, which succeeds.
    const r = t.run(.{ .no_browser = true, .second_ms = 1, .request_limit_ms = 30_000 });
    defer if (r) |tok| secret.zeroAndFree(std.testing.allocator, tok) else |_| {};
    try std.testing.expectError(error.LoginTimedOut, r);
    try std.testing.expect(started.untilNow(io, .awake).toMilliseconds() < 20_000);
}

test "fuzz: github_device_reply" {
    const Probe = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [512]u8 = undefined;
            const n = smith.slice(&buf);
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            if (parseDevice(a, 200, buf[0..n])) |d| {
                try std.testing.expect(std.mem.startsWith(u8, d.verification_uri, "https://github.com/"));
                for (d.user_code) |c| try std.testing.expect(std.ascii.isAlphanumeric(c) or c == '-');
                for (d.verification_uri) |c| try std.testing.expect(c > 0x20 and c < 0x7f);
                try std.testing.expect(d.interval_s >= 1 and d.interval_s <= 60 and d.expires_s >= 1 and d.expires_s <= 1800);
            } else |_| {}
            switch (try parsePoll(a, buf[0..n])) {
                .token => |t| for (t) |c| try std.testing.expect(c > 0x20 and c < 0x7f),
                .slow_down => |i| if (i) |n_s| try std.testing.expect(n_s >= 1 and n_s <= 300),
                else => {},
            }
        }
    };
    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{ test_device_reply, "{\"access_token\":\"gho_x\"}" }) ++ @import("fuzz_corpus").github_device_reply.*) });
}
