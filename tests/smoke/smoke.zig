//! Opt-in live provider round-trips (`task smoke`). Each test is skipped unless its
//! `CX_SMOKE_<PROVIDER>=1` flag is set; see docs/smoke.md. Never part of `task ci`.
//!
//! The child env holds real credentials, so on failure these tests print only the exit
//! code, never the env, stdout, or stderr.
const std = @import("std");
const H = @import("../e2e/harness.zig");

const prompt = "Use the read tool to read README.md, then reply with only its first word.";

fn smoke(flag: []const u8, model: []const u8, extra_config: ?[]const u8) !void {
    const env_flag = std.testing.environ.getPosix(flag) orelse return error.SkipZigTest;
    if (!std.mem.eql(u8, env_flag, "1")) return error.SkipZigTest;
    const p = try H.Project.initLive(extra_config);
    defer p.deinit();
    try p.writeFile("README.md", "Zebra stripes are unique.\n");
    const r = try p.run(&.{ "ask", "--yes", "--model", model, prompt }, null);
    if (r.code != 0) {
        std.debug.print("smoke {s}: cx exited {d} (output withheld; rerun cx ask by hand to see it)\n", .{ model, r.code });
        return error.SmokeFailed;
    }
    try std.testing.expect(std.mem.indexOf(u8, try p.sessionLog(), "\"name\":\"read\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.stdout, "Zebra") != null);
}

test "smoke: anthropic" {
    try smoke("CX_SMOKE_ANTHROPIC", "anthropic/claude-haiku-5-5", null);
}

test "smoke: openai" {
    try smoke("CX_SMOKE_OPENAI", "openai/gpt-5.4-mini", null);
}

test "smoke: google" {
    try smoke("CX_SMOKE_GOOGLE", "google/gemini-3.8-flash", null);
}

/// For providers that need a sign-in. `CX_SMOKE_HOME` names a cx home the user signed in
/// to for this purpose. cx runs on it directly, not on a copy: ChatGPT replaces the
/// refresh token on use, so a copy would leave the original revoked.
fn smokeSignedIn(flag: []const u8, model: []const u8) !void {
    const env_flag = std.testing.environ.getPosix(flag) orelse return error.SkipZigTest;
    if (!std.mem.eql(u8, env_flag, "1")) return error.SkipZigTest;
    // Absolute, because cx runs in the temp repo, and not empty: cx would take an empty
    // CX_HOME for an unset one and use the real ~/.cx.
    const home = std.testing.environ.getPosix("CX_SMOKE_HOME") orelse "";
    if (!std.fs.path.isAbsolute(home)) {
        std.debug.print("smoke {s}: set CX_SMOKE_HOME to an absolute path; see docs/smoke.md\n", .{model});
        return error.SmokeNotConfigured;
    }
    const p = try H.Project.initLive(null);
    defer p.deinit();
    try p.env.put("CX_HOME", home);
    // A refresh must use the client id the home was signed in with. Copilot never refreshes.
    if (std.testing.environ.getPosix("CX_CHATGPT_CLIENT_ID")) |id| try p.env.put("CX_CHATGPT_CLIENT_ID", id);
    // On SIGTERM cx ends the turn, but first finishes a ChatGPT refresh (30 s limit) and saves
    // the new token; killed in the middle, it would lose the sign-in.
    p.term_grace_ms = 60_000;
    try p.writeFile("README.md", "Zebra stripes are unique.\n");
    const r = try p.run(&.{ "ask", "--yes", "--model", model, prompt }, null);
    if (r.code != 0) {
        std.debug.print("smoke {s}: cx exited {d} (output withheld; to see it, rerun as docs/smoke.md says under \"ChatGPT and Copilot (sign-in)\")\n", .{ model, r.code });
        return error.SmokeFailed;
    }
    // Only the file holds this word, so the model must have called a tool.
    try std.testing.expect(std.mem.indexOf(u8, r.stdout, "Zebra") != null);
}

test "smoke: chatgpt" {
    try smokeSignedIn("CX_SMOKE_CHATGPT", "chatgpt/gpt-5.4-mini");
}

// Copilot serves each model through one of its APIs: here Messages, below Responses.
test "smoke: copilot" {
    try smokeSignedIn("CX_SMOKE_COPILOT", "copilot/claude-haiku-4.5");
}

test "smoke: copilot responses" {
    try smokeSignedIn("CX_SMOKE_COPILOT", "copilot/gpt-5.4-mini");
}

/// Reports a missing variable instead of skipping: the flag says the test is wanted.
fn required(name: []const u8) ![]const u8 {
    const value = std.testing.environ.getPosix(name) orelse "";
    if (value.len > 0) return value;
    std.debug.print("smoke: CX_SMOKE_CUSTOM=1 also needs {s}\n", .{name});
    return error.SmokeNotConfigured;
}

test "smoke: google-cloud" {
    // The US multi-region, unless GOOGLE_CLOUD_LOCATION (copied by initLive) names another.
    const us = "{\"provider\":{\"google-cloud\":{\"location\":\"us\"}}}";
    const location = std.testing.environ.getPosix("GOOGLE_CLOUD_LOCATION") orelse "";
    try smoke("CX_SMOKE_GOOGLE_CLOUD", "google-cloud/gemini-3.8-flash", if (location.len == 0) us else null);
}

test "smoke: custom openai-compatible" {
    const flag = std.testing.environ.getPosix("CX_SMOKE_CUSTOM") orelse return error.SkipZigTest;
    if (!std.mem.eql(u8, flag, "1")) return error.SkipZigTest;
    const base = try required("CX_SMOKE_CUSTOM_BASEURL");
    const model = try required("CX_SMOKE_CUSTOM_MODEL");
    // A custom provider needs a key: SMOKE_API_KEY if set (copied by initLive), else a
    // placeholder that keyless local servers (e.g. Ollama) ignore.
    const key_field = if (std.testing.environ.getPosix("SMOKE_API_KEY") == null) ",\"apiKey\":\"smoke-placeholder-key\"" else "";
    var buf: [1024]u8 = undefined;
    const cfg = try std.fmt.bufPrint(&buf, "{{\"provider\":{{\"smoke\":{{\"baseURL\":{f}{s}}}}}}}", .{ std.json.fmt(base, .{}), key_field });
    var mbuf: [256]u8 = undefined;
    try smoke("CX_SMOKE_CUSTOM", try std.fmt.bufPrint(&mbuf, "smoke/{s}", .{model}), cfg);
}
