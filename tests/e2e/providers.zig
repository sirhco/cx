//! R9 end to end: the built binary completes a tool-calling turn with each provider, whose
//! `baseURL` points at a loopback mock. Credentials are made up.
const std = @import("std");
const H = @import("harness.zig");
const Mock = @import("mock.zig").Mock;

const key = "e2e-credential-0123456789";

const responses = [_][]const u8{
    "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"README.md\\\"}\"}}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n",
    "data: {\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":\"Zebra\"}\n\n" ++
        "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n",
};
const gemini = [_][]const u8{
    "data: {\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":{\"name\":\"read\",\"args\":{\"path\":\"README.md\"}}}]},\"finishReason\":\"STOP\"}]}\n\n",
    "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"Zebra\"}]},\"finishReason\":\"STOP\"}]}\n\n",
};
const messages = [_][]const u8{
    "data: {\"type\":\"message_start\",\"message\":{}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"c1\",\"name\":\"read\"}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"path\\\":\\\"README.md\\\"}\"}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}\n\n",
    "data: {\"type\":\"message_start\",\"message\":{}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Zebra\"}}\n\n" ++
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\n",
};

/// An unsigned access token that names the account `acct_e2e`.
const chatgpt_token = blk: {
    const claims = "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct_e2e\"}}";
    const encoder = std.base64.url_safe_no_pad.Encoder;
    var buf: [encoder.calcSize(claims.len)]u8 = undefined;
    _ = encoder.encode(&buf, claims);
    const encoded = buf;
    break :blk "e30." ++ encoded ++ ".sig";
};
const chatgpt_refresh_token = "e2e-refresh-0123456789";

/// The store's file; a plain one, because the harness sets CX_NO_KEYCHAIN=1.
const auth_json = std.fmt.comptimePrint(
    \\{{"copilot":{{"oauth":{{"refresh_token":"","access_token":"{s}"}}}},"chatgpt":{{"oauth":{{"refresh_token":"{s}","access_token":"{s}","expires_ms":{d}}}}}}}
, .{ key, chatgpt_refresh_token, chatgpt_token, std.math.maxInt(i64) });

fn turn(model: []const u8, replies: []const []const u8, head: []const []const u8) !void {
    const mock = try Mock.start(replies);
    defer mock.stop();
    const p = try H.Project.init("");
    defer p.deinit();
    const a = p.arena.allocator();
    const provider = model[0..std.mem.indexOfScalar(u8, model, '/').?];
    try p.env.put("CX_CONFIG_CONTENT", try std.fmt.allocPrint(a, "{{\"provider\":{{\"{s}\":{{\"baseURL\":\"http://127.0.0.1:{d}\"}}}}}}", .{ provider, mock.port() }));
    try p.env.put("OPENAI_API_KEY", key);
    try p.env.put("GOOGLE_API_KEY", key);
    try p.tmp.dir.writeFile(p.io, .{ .sub_path = "home/auth.json", .data = auth_json });
    try p.writeFile("README.md", "Zebra stripes are unique.\n");

    const r = try p.run(&.{ "ask", "--yes", "--model", model, "read it" }, null);
    if (r.code != 0) std.debug.print("{s}: exit {d}\n{s}\n", .{ model, r.code, r.stderr });
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try std.testing.expect(std.mem.indexOf(u8, r.stdout, "Zebra") != null);
    try std.testing.expectEqual(@as(usize, 2), mock.count.load(.acquire));
    // Only the second request, which carries the tool's result back, holds the file's text.
    try std.testing.expect(std.mem.indexOf(u8, mock.requests[0], "stripes are unique") == null);
    try std.testing.expect(std.mem.indexOf(u8, mock.requests[1], "stripes are unique") != null);
    for (head) |h| if (std.mem.indexOf(u8, mock.requests[0], h) == null) {
        std.debug.print("{s}: no \"{s}\"\n", .{ model, h });
        return error.HeaderMissing;
    };
    const log = try p.sessionLog();
    for ([_][]const u8{ key, chatgpt_token, chatgpt_refresh_token }) |secret| {
        for ([_][]const u8{ log, r.stdout, r.stderr }) |text| try std.testing.expect(std.mem.indexOf(u8, text, secret) == null);
    }
}

test "R9: openai completes a tool-calling turn" {
    try turn("openai/gpt-5.5", &responses, &.{ "POST /responses ", "authorization: Bearer " ++ key });
}

test "R9: google completes a tool-calling turn" {
    try turn("google/gemini-2.5-flash", &gemini, &.{ "POST /v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse ", "x-goog-api-key: " ++ key });
}

test "R9: chatgpt completes a tool-calling turn" {
    try turn("chatgpt/gpt-5.5", &responses, &.{ "POST /codex/responses ", "authorization: Bearer " ++ chatgpt_token, "chatgpt-account-id: acct_e2e" });
}

test "R9: copilot completes a tool-calling turn" {
    try turn("copilot/claude-sonnet-4.6", &messages, &.{ "POST /v1/messages ", "authorization: Bearer " ++ key, "x-initiator: user" });
}

test "a google session with two tool steps goes on with openai: every call has its own id" {
    const mock = try Mock.start(&.{ gemini[0], gemini[0], gemini[1], responses[1] });
    defer mock.stop();
    const p = try H.Project.init("");
    defer p.deinit();
    const url = try std.fmt.allocPrint(p.arena.allocator(), "http://127.0.0.1:{d}", .{mock.port()});
    try p.env.put("CX_CONFIG_CONTENT", try std.fmt.allocPrint(p.arena.allocator(), "{{\"provider\":{{\"google\":{{\"baseURL\":\"{s}\"}},\"openai\":{{\"baseURL\":\"{s}\"}}}}}}", .{ url, url }));
    try p.env.put("OPENAI_API_KEY", key);
    try p.env.put("GOOGLE_API_KEY", key);
    try p.writeFile("README.md", "Zebra stripes are unique.\n");
    try std.testing.expectEqual(@as(u8, 0), (try p.run(&.{ "ask", "--yes", "--model", "google/gemini-2.5-flash", "read it twice" }, null)).code);
    try std.testing.expectEqual(@as(u8, 0), (try p.run(&.{ "ask", "--yes", "-c", "--model", "openai/gpt-5.5", "go on" }, null)).code);
    try std.testing.expectEqual(@as(usize, 4), mock.count.load(.acquire));

    var ids: [4][]const u8 = undefined; // call, its output, call, its output
    var it = std.mem.splitSequence(u8, mock.requests[3], "\"call_id\":\"");
    _ = it.next();
    for (&ids) |*id| {
        const rest = it.next() orelse return error.CallIdMissing;
        id.* = rest[0..std.mem.indexOfScalar(u8, rest, '"').?];
    }
    try std.testing.expect(it.next() == null);
    try std.testing.expectEqualStrings(ids[0], ids[1]);
    try std.testing.expectEqualStrings(ids[2], ids[3]);
    try std.testing.expect(!std.mem.eql(u8, ids[0], ids[2]));
}
