//! R9: each built-in provider completes a streamed, tool-calling turn over loopback HTTP,
//! with the URL, headers and body its endpoint expects.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const auth = @import("../auth/auth.zig");
const event = @import("event.zig");
const kit = @import("stream_testkit.zig");
const Outcome = @import("stream.zig").Outcome;
const chat = shared.chat;

const responses_call = kit.sseResponse(
    "event: response.output_item.done\ndata: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"c2\",\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"b\\\"}\"}}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"usage\":{\"input_tokens\":9,\"output_tokens\":4}}}\n\n",
);
// Three running totals, as some compatible servers send: only the last counts.
const chat_call = kit.sseResponse(
    "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c2\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"b\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":9,\"completion_tokens\":1}}\n\n" ++
        "data: {\"choices\":[{\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":9,\"completion_tokens\":3}}\n\n" ++
        "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":9,\"completion_tokens\":4}}\n\ndata: [DONE]\n\n",
);
const messages_call = kit.sseResponse(
    "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":9}}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"c2\",\"name\":\"read\"}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"path\\\":\\\"b\\\"}\"}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":4}}\n\n",
);
const gemini_call = kit.sseResponse(
    "data: {\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":{\"name\":\"read\",\"args\":{\"path\":\"b\"}}}]},\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"promptTokenCount\":9,\"candidatesTokenCount\":4}}\n\n",
);

const history = [_]chat.Message{
    .{ .role = .user, .text = "go" },
    .{ .role = .assistant, .tool_calls = &.{.{ .id = "c1", .name = "read", .args_json = "{\"path\":\"a\"}" }} },
    .{ .role = .tool, .tool_result = .{ .call_id = "c1", .name = "read", .content = "A" } },
};
const tools = [_]chat.ToolSpec{.{ .name = "read", .description = "Read a file", .schema_json = "{\"type\":\"object\"}" }};

const key = "secret-credential-0123456789";

const Case = struct {
    ref: []const u8,
    reply: []const u8,
    target: []const u8,
    head: []const []const u8,
    body: []const []const u8,
    not_body: []const []const u8 = &.{},
};

fn completes(c: Case) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var dog = try io.concurrent(kit.watchdog, .{io});
    defer dog.cancel(io);
    var srv = try kit.Server.start(&.{.{ .bytes = c.reply }});
    defer srv.deinit();
    var fut = try io.concurrent(kit.Server.serve, .{ &srv, io });
    const h = kit.Harness.init("") catch |e| {
        fut.cancel(io);
        return e;
    };
    defer h.deinit();
    const provider = c.ref[0..std.mem.indexOfScalar(u8, c.ref, '/').?];
    var url_buf: [64]u8 = undefined;
    try h.provider(provider, srv.url(&url_buf));
    try h.env.put("OPENAI_API_KEY", key);
    try h.env.put("GOOGLE_API_KEY", key);
    var st = auth.Store.init(gpa, io, &h.env, h.home);
    try st.put("copilot", .{ .oauth = .{ .refresh_token = "", .access_token = key } });
    var token_buf: [512]u8 = undefined;
    const token = auth.jwt.testToken(&token_buf, "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct_test\"}}");
    try st.put("chatgpt", .{ .oauth = .{ .refresh_token = "rt", .access_token = token, .expires_ms = std.math.maxInt(i64) } });
    var cancel = std.atomic.Value(bool).init(false);
    const out = h.gw.run(.{ .model = "", .system = "sys", .messages = &history, .tools = &tools }, c.ref, h.acc.sink(), &cancel);
    fut.cancel(io);
    try std.testing.expectEqual(Outcome.completed, try out);

    const m = try h.acc.message();
    try std.testing.expectEqual(@as(usize, 1), m.tool_calls.len);
    try std.testing.expectEqualStrings("read", m.tool_calls[0].name);
    try std.testing.expectEqualStrings("{\"path\":\"b\"}", m.tool_calls[0].args_json);
    try std.testing.expectEqual(chat.FinishReason.tool_calls, h.acc.finish.?);
    try std.testing.expectEqual(@as(u64, 9), h.acc.usage.input_tokens);
    try std.testing.expectEqual(@as(u64, 4), h.acc.usage.output_tokens);

    const req = srv.first.?;
    try std.testing.expectEqualStrings(c.target, req.target);
    for (c.head) |line| if (std.mem.indexOf(u8, req.head, line) == null) {
        std.debug.print("{s}: no header \"{s}\"\n", .{ c.ref, line });
        return error.HeaderMissing;
    };
    for (c.body) |part| if (std.mem.indexOf(u8, req.body, part) == null) {
        std.debug.print("{s}: no \"{s}\" in {s}\n", .{ c.ref, part, req.body });
        return error.BodyPartMissing;
    };
    for (c.not_body) |part| try std.testing.expect(std.mem.indexOf(u8, req.body, part) == null);
}

const responses_history = "{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"a\\\"}\"},{\"type\":\"function_call_output\",\"call_id\":\"c1\",\"output\":\"A\"}";
const bearer = "authorization: Bearer " ++ key;

test "R9: openai uses Responses for reasoning models" {
    try completes(.{
        .ref = "openai/gpt-5.5",
        .reply = responses_call,
        .target = "/responses",
        .head = &.{bearer},
        .body = &.{ responses_history, "\"max_output_tokens\":128000", "\"store\":false" },
    });
}

test "R9: openai uses Chat Completions for the others" {
    try completes(.{
        .ref = "openai/gpt-4.1",
        .reply = chat_call,
        .target = "/chat/completions",
        .head = &.{bearer},
        .body = &.{ "\"tool_call_id\":\"c1\"", "\"max_completion_tokens\":32768" },
    });
    // Not in the model table, so it may be a reasoning model, which rejects `max_tokens`.
    try completes(.{
        .ref = "openai/gpt-from-next-year",
        .reply = chat_call,
        .target = "/chat/completions",
        .head = &.{bearer},
        .body = &.{"\"max_completion_tokens\":8192"},
        .not_body = &.{"\"max_tokens\""},
    });
}

test "R9: google sends the key in a header, never in the URL" {
    try completes(.{
        .ref = "google/gemini-2.5-flash",
        .reply = gemini_call,
        .target = "/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse",
        .head = &.{"x-goog-api-key: " ++ key},
        .body = &.{ "\"functionResponse\":{\"id\":\"c1\",\"name\":\"read\"", "\"maxOutputTokens\":65536" },
    });
}

test "R9: chatgpt talks to the Codex backend with its account" {
    try completes(.{
        .ref = "chatgpt/gpt-5.5",
        .reply = responses_call,
        .target = "/codex/responses",
        .head = &.{ "authorization: Bearer ey", "chatgpt-account-id: acct_test", "originator: cx", "openai-beta: responses=experimental" },
        .body = &.{ responses_history, "\"summary\":\"auto\"" },
        .not_body = &.{"max_output_tokens"},
    });
}

test "R9: copilot picks the protocol per model" {
    const head = [_][]const u8{ bearer, "openai-intent: conversation-edits", "x-github-api-version: 2026-06-01", "x-initiator: agent" };
    try completes(.{ .ref = "copilot/claude-sonnet-4.6", .reply = messages_call, .target = "/v1/messages", .head = &(head ++ .{"anthropic-version: 2023-06-01"}), .body = &.{"\"tool_use_id\":\"c1\""} });
    try completes(.{ .ref = "copilot/gpt-5.5", .reply = responses_call, .target = "/responses", .head = &head, .body = &.{responses_history} });
    try completes(.{ .ref = "copilot/gpt-4.1", .reply = chat_call, .target = "/chat/completions", .head = &head, .body = &.{"\"tool_call_id\":\"c1\""}, .not_body = &.{"max_tokens"} });
    try completes(.{ .ref = "copilot/gemini-3.1-pro-preview", .reply = chat_call, .target = "/chat/completions", .head = &head, .body = &.{"\"max_tokens\":64000"} });
}

test "signing in is asked for when chatgpt or copilot has no credential" {
    for ([_][]const u8{ "chatgpt/gpt-5.5", "copilot/gpt-5.5" }) |ref| {
        const h = try kit.Harness.init("");
        defer h.deinit();
        // Nothing is sent without a credential. Were it sent, it must not reach the real provider.
        try h.provider(ref[0..std.mem.indexOfScalar(u8, ref, '/').?], "http://127.0.0.1:1");
        var cancel = std.atomic.Value(bool).init(false);
        const req: event.Request = .{ .model = "", .system = "", .messages = &history, .tools = &.{} };
        try std.testing.expectEqual(Outcome.failed, try h.gw.run(req, ref, h.acc.sink(), &cancel));
        try std.testing.expectEqual(event.ErrorKind.auth_expired, h.acc.failure.?.kind);
        try std.testing.expect(std.mem.indexOf(u8, h.acc.failure.?.message, "cx auth login ") != null);
    }
}

test "https through a proxy is refused once, with the way out, for the request and the refresh" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    for ([_]struct { ref: []const u8, host: []const u8 }{
        .{ .ref = "openai/gpt-5.5", .host = "llm.test" },
        .{ .ref = "chatgpt/gpt-5.5", .host = "auth.openai.com" }, // the token has expired
    }) |c| {
        var dog = try io.concurrent(kit.watchdog, .{io});
        defer dog.cancel(io);
        var srv = try kit.Server.start(&.{.{ .bytes = kit.plainResponse("502 Bad Gateway", "", "") }});
        defer srv.deinit();
        var fut = try io.concurrent(kit.Server.serve, .{ &srv, io });
        defer fut.cancel(io);
        const h = try kit.Harness.init("");
        defer h.deinit();
        h.cfg.retry.budget_ms = 1;
        h.net.deinit();
        var buf: [64]u8 = undefined;
        try h.env.put("HTTPS_PROXY", try std.fmt.bufPrint(&buf, "http://user:hunter2@127.0.0.1:{d}", .{srv.lb.port()}));
        h.net = try shared.net.Client.init(gpa, io, &h.env);
        for ([_][]const u8{ "openai", "chatgpt" }) |id| try h.provider(id, "https://llm.test/v1");
        try h.env.put("OPENAI_API_KEY", key);
        var token_buf: [512]u8 = undefined;
        const token = auth.jwt.testToken(&token_buf, "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct_test\"}}");
        var st = auth.Store.init(gpa, io, &h.env, h.home);
        try st.put("chatgpt", .{ .oauth = .{ .refresh_token = "rt", .access_token = token, .expires_ms = 0 } });

        var rec: kit.Recorder = .{};
        var cancel = std.atomic.Value(bool).init(false);
        try std.testing.expectEqual(Outcome.failed, try h.gw.run(.{ .model = "", .system = "", .messages = &history, .tools = &.{} }, c.ref, rec.tee(h.acc.sink()), &cancel));
        const f = h.acc.failure.?;
        errdefer std.debug.print("{s}: {t} {s}\n", .{ c.ref, f.kind, f.message });
        try std.testing.expectEqual(@as(u32, 0), rec.retries);
        try std.testing.expectEqual(event.ErrorKind.transport, f.kind);
        var want: [128]u8 = undefined;
        try std.testing.expect(std.mem.indexOf(u8, f.message, try std.fmt.bufPrint(&want, "add {s} to NO_PROXY", .{c.host})) != null);
        try std.testing.expect(std.mem.indexOf(u8, f.message, "hunter2") == null and std.mem.indexOf(u8, f.message, "127.0.0.1") == null);
        try std.testing.expectEqual(@as(u32, 0), srv.served.load(.acquire));
    }
}

test "a 401 from chatgpt rules out the token that was sent, also when the retry fails" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const rejected = kit.plainResponse("401 Unauthorized", "", "");
    var bufs: [2][512]u8 = undefined;
    var tokens: [2][]const u8 = undefined;
    for (&tokens, &bufs, [_][]const u8{ "1", "2" }) |*t, *b, jti| {
        var claims: [128]u8 = undefined;
        t.* = auth.jwt.testToken(b, try std.fmt.bufPrint(&claims, "{{\"jti\":\"{s}\",\"https://api.openai.com/auth\":{{\"chatgpt_account_id\":\"acct_test\"}}}}", .{jti}));
    }
    for ([_]Outcome{ .completed, .failed }) |want| {
        var dog = try io.concurrent(kit.watchdog, .{io});
        defer dog.cancel(io);
        var srv = try kit.Server.start(&.{ .{ .bytes = rejected }, .{ .bytes = if (want == .completed) responses_call else rejected } });
        defer srv.deinit();
        var fut = try io.concurrent(kit.Server.serve, .{ &srv, io });
        defer fut.cancel(io);
        const h = try kit.Harness.init("");
        defer h.deinit();
        var url_buf: [64]u8 = undefined;
        try h.provider("chatgpt", srv.url(&url_buf));

        // Before the retry, stores the second token, as another cx process would.
        const SignIn = struct {
            st: auth.Store,
            tokens: [2][]const u8,
            runs: usize = 0,
            fn put(self: *@This(), i: usize) !void {
                try self.st.put("chatgpt", .{ .oauth = .{ .refresh_token = "rt", .access_token = self.tokens[i], .expires_ms = std.math.maxInt(i64) } });
            }
            fn run(ctx: *anyopaque) void {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                if (self.runs == 1) self.put(1) catch @panic("could not store the second token");
                self.runs += 1;
            }
        };
        var sign_in: SignIn = .{ .st = .init(gpa, io, &h.env, h.home), .tokens = tokens };
        try sign_in.put(0);
        h.gw.before_request = .{ .ctx = &sign_in, .run = SignIn.run };
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        // Creates the token cache, so that no refresh can reach the real endpoint.
        _ = try h.creds.headers(arena.allocator(), "chatgpt", .bearer, .chatgpt, 0);
        h.creds.chatgpt.?.real.endpoint = "http://127.0.0.1:1/";

        var cancel = std.atomic.Value(bool).init(false);
        const req: event.Request = .{ .model = "", .system = "", .messages = &history, .tools = &.{} };
        try std.testing.expectEqual(want, try h.gw.run(req, "chatgpt/gpt-5.5", h.acc.sink(), &cancel));
        try std.testing.expectEqual(@as(usize, 2), sign_in.runs);
        try std.testing.expectEqual(@as(u32, if (want == .completed) 1 else 2), h.creds.invalidations);
        const next = h.creds.headers(arena.allocator(), "chatgpt", .bearer, .chatgpt, 0);
        if (want == .completed)
            try std.testing.expectEqualStrings(tokens[1], (try next)[0].value["Bearer ".len..])
        else
            try std.testing.expectError(error.ConnectionRefused, next);
    }
}

test "a used-up quota is reported after one request, a plain 429 is retried" {
    const io = std.testing.io;
    const ok: kit.Resp = .{ .bytes = responses_call };
    const filler = shared.text.repeat("x", 2000);
    const limit_body = "{\"error\":{\"message\":\"The usage limit of " ++ key ++ " has been reached\",\"filler\":\"" ++ filler ++ "\",\"type\":\"usage_limit_reached\"}}";
    for ([_]struct { reply: []const u8, want: Outcome }{
        .{ .reply = kit.plainResponse("429 Too Many Requests", "Retry-After: 1\r\n", limit_body), .want = .failed },
        .{ .reply = kit.plainResponse("429 Too Many Requests", "Retry-After: 1\r\n", "{\"error\":{\"code\":\"rate_limit_exceeded\"}}"), .want = .completed },
    }) |c| {
        var dog = try io.concurrent(kit.watchdog, .{io});
        defer dog.cancel(io);
        var srv = try kit.Server.start(&.{ .{ .bytes = c.reply }, ok });
        defer srv.deinit();
        var fut = try io.concurrent(kit.Server.serve, .{ &srv, io });
        defer fut.cancel(io);
        const h = try kit.Harness.init("");
        defer h.deinit();
        var url_buf: [64]u8 = undefined;
        try h.provider("openai", srv.url(&url_buf));
        try h.env.put("OPENAI_API_KEY", key);
        h.gw.retry_scale = 0.01;
        var rec: kit.Recorder = .{};
        var cancel = std.atomic.Value(bool).init(false);
        const req: event.Request = .{ .model = "", .system = "", .messages = &history, .tools = &.{} };
        try std.testing.expectEqual(c.want, try h.gw.run(req, "openai/gpt-5.5", rec.tee(h.acc.sink()), &cancel));
        const retries: u32 = if (c.want == .failed) 0 else 1;
        try std.testing.expectEqual(retries, rec.retries);
        try std.testing.expectEqual(retries + 1, srv.served.load(.acquire));
        if (c.want == .completed) continue;
        const f = h.acc.failure.?;
        try std.testing.expectEqual(@as(u16, 429), f.status);
        try std.testing.expect(std.mem.indexOf(u8, f.message, "The usage limit of [REDACTED] has been reached") != null);
        try std.testing.expect(std.mem.indexOf(u8, f.message, key) == null);
    }
}

test "a 401 rejects the token once, even when its body never arrives" {
    const io = std.testing.io;
    const stalled: kit.Resp = .{ .bytes = "HTTP/1.1 401 Unauthorized\r\nContent-Length: 10\r\n\r\n", .stall = true };
    for ([_]Outcome{ .failed, .cancelled }) |want| {
        var dog = try io.concurrent(kit.watchdog, .{io});
        defer dog.cancel(io);
        var srv = try kit.Server.start(&.{stalled});
        defer srv.deinit();
        var fut = try io.concurrent(kit.Server.serve, .{ &srv, io });
        defer fut.cancel(io);
        const h = try kit.Harness.init("");
        defer h.deinit();
        var url_buf: [64]u8 = undefined;
        try h.provider("openai", srv.url(&url_buf));
        try h.env.put("OPENAI_API_KEY", key);
        h.cfg.retry.budget_ms = 0; // no retry
        if (want == .failed) h.cfg.timeouts.idle_ms = 150;
        var cancel = std.atomic.Value(bool).init(false);
        const Flip = struct {
            fn go(s: *kit.Server, c: *std.atomic.Value(bool), i: std.Io) void {
                while (s.served.load(.acquire) == 0) i.sleep(.fromMilliseconds(5), .awake) catch return;
                i.sleep(.fromMilliseconds(100), .awake) catch return;
                c.store(true, .release);
            }
        };
        var flip: ?std.Io.Future(void) = if (want == .cancelled) try io.concurrent(Flip.go, .{ &srv, &cancel, io }) else null;
        defer if (flip) |*f| f.cancel(io);
        const req: event.Request = .{ .model = "", .system = "", .messages = &history, .tools = &.{} };
        try std.testing.expectEqual(want, try h.gw.run(req, "openai/gpt-5.5", h.acc.sink(), &cancel));
        try std.testing.expectEqual(@as(u32, 1), h.creds.invalidations);
    }
}

test "two Gemini responses never share a tool call id" {
    const io = std.testing.io;
    var dog = try io.concurrent(kit.watchdog, .{io});
    defer dog.cancel(io);
    var srv = try kit.Server.start(&.{ .{ .bytes = gemini_call }, .{ .bytes = gemini_call } });
    defer srv.deinit();
    var fut = try io.concurrent(kit.Server.serve, .{ &srv, io });
    defer fut.cancel(io);
    const h = try kit.Harness.init("");
    defer h.deinit();
    var url_buf: [64]u8 = undefined;
    try h.provider("google", srv.url(&url_buf));
    try h.env.put("GOOGLE_API_KEY", key);
    var cancel = std.atomic.Value(bool).init(false);
    const req: event.Request = .{ .model = "", .system = "", .messages = &history, .tools = &.{} };
    var second = event.Accumulator.init(std.testing.allocator);
    defer second.deinit();
    var ids: [2][]const u8 = undefined;
    for ([_]*event.Accumulator{ &h.acc, &second }, &ids) |acc, *id| {
        try std.testing.expectEqual(Outcome.completed, try h.gw.run(req, "google/gemini-2.5-flash", acc.sink(), &cancel));
        id.* = (try acc.message()).tool_calls[0].id;
        // What Anthropic and OpenAI accept as an id.
        try std.testing.expect(id.len > 0 and id.len <= 64);
        for (id.*) |c| try std.testing.expect(std.ascii.isAlphanumeric(c) or c == '_' or c == '-');
    }
    try std.testing.expect(!std.mem.eql(u8, ids[0], ids[1]));
}

test "usage of a stream that fails is counted, also when a retry succeeds" {
    const io = std.testing.io;
    const usage = "data: {\"choices\":[{\"delta\":{\"content\":\"par\"}}],\"usage\":{\"prompt_tokens\":5,\"completion_tokens\":1}}\n\n";
    for ([_][]const u8{
        kit.sseResponse(usage), // breaks off
        kit.sseResponse(usage ++ "data: {\"error\":{\"message\":\"boom\"}}\n\n"),
    }) |broken| {
        var dog = try io.concurrent(kit.watchdog, .{io});
        defer dog.cancel(io);
        var srv = try kit.Server.start(&.{ .{ .bytes = broken }, .{ .bytes = chat_call } });
        defer srv.deinit();
        var fut = try io.concurrent(kit.Server.serve, .{ &srv, io });
        defer fut.cancel(io);
        const h = try kit.Harness.init("");
        defer h.deinit();
        var url_buf: [64]u8 = undefined;
        try h.provider("local", srv.url(&url_buf));
        try h.env.put("LOCAL_API_KEY", key);
        h.gw.retry_scale = 0.01;
        var cancel = std.atomic.Value(bool).init(false);
        const req: event.Request = .{ .model = "", .system = "", .messages = &history, .tools = &.{} };
        try std.testing.expectEqual(Outcome.completed, try h.gw.run(req, "local/m", h.acc.sink(), &cancel));
        try std.testing.expectEqual(@as(u64, 5 + 9), h.acc.usage.input_tokens);
        try std.testing.expectEqual(@as(u64, 1 + 4), h.acc.usage.output_tokens);
    }
}

test "C1 R14: a used-up quota inside a Chat Completions stream fails at once; another stream error is retried" {
    const io = std.testing.io;
    var dog = try io.concurrent(kit.watchdog, .{io});
    defer dog.cancel(io);
    const quota = kit.sseResponse("data: {\"error\":{\"message\":\"You exceeded your current quota\",\"code\":\"insufficient_quota\"}}\n\n");
    const plain = kit.sseResponse("data: {\"error\":{\"message\":\"internal\"}}\n\n");
    const ok = kit.sseResponse("data: {\"choices\":[{\"delta\":{\"content\":\"hi\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n");
    var srv = try kit.Server.start(&.{ .{ .bytes = quota }, .{ .bytes = plain }, .{ .bytes = ok } });
    defer srv.deinit();
    var fut = try io.concurrent(kit.Server.serve, .{ &srv, io });
    defer fut.cancel(io);
    var url_buf: [64]u8 = undefined;
    const h = try kit.Harness.init("");
    defer h.deinit();
    try h.provider("local", srv.url(&url_buf));
    try h.env.put("LOCAL_API_KEY", key);
    h.gw.retry_scale = 0.01;
    const req: event.Request = .{ .model = "m", .system = "", .messages = &.{}, .tools = &.{} };
    var cancel = std.atomic.Value(bool).init(false);
    var rec = kit.Recorder{};
    try std.testing.expectEqual(Outcome.failed, try h.gw.run(req, "local/m", rec.tee(h.acc.sink()), &cancel));
    try std.testing.expectEqual(@as(u32, 0), rec.retries);
    try std.testing.expectEqual(@as(u32, 1), srv.served.load(.acquire));
    const f = h.acc.failure.?;
    try std.testing.expectEqual(event.ErrorKind.http_status, f.kind);
    try std.testing.expectEqual(@as(u16, 429), f.status);
    try std.testing.expectEqualStrings("You exceeded your current quota", f.message);
    // Any other stream error is a server error: retried, and the next stream completes.
    var rec2 = kit.Recorder{};
    var acc2 = event.Accumulator.init(std.testing.allocator);
    defer acc2.deinit();
    try std.testing.expectEqual(Outcome.completed, try h.gw.run(req, "local/m", rec2.tee(acc2.sink()), &cancel));
    try std.testing.expectEqual(@as(u32, 1), rec2.retries);
    try std.testing.expectEqual(@as(u32, 3), srv.served.load(.acquire));
    try std.testing.expectEqualStrings("hi", (try acc2.message()).text);
}
