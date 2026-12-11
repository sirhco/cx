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

test "smoke: google-cloud" {
    try smoke("CX_SMOKE_GOOGLE_CLOUD", "google-cloud/gemini-2.5-flash", null);
}

test "smoke: custom openai-compatible" {
    const flag = std.testing.environ.getPosix("CX_SMOKE_CUSTOM") orelse return error.SkipZigTest;
    if (!std.mem.eql(u8, flag, "1")) return error.SkipZigTest;
    const base = std.testing.environ.getPosix("CX_SMOKE_CUSTOM_BASEURL") orelse return error.SkipZigTest;
    const model = std.testing.environ.getPosix("CX_SMOKE_CUSTOM_MODEL") orelse return error.SkipZigTest;
    // A custom provider needs a key: SMOKE_API_KEY if set (copied by initLive), else a
    // placeholder that keyless local servers (e.g. Ollama) ignore.
    const key_field = if (std.testing.environ.getPosix("SMOKE_API_KEY") == null) ",\"apiKey\":\"smoke-placeholder-key\"" else "";
    var buf: [1024]u8 = undefined;
    const cfg = try std.fmt.bufPrint(&buf, "{{\"provider\":{{\"smoke\":{{\"baseURL\":{f}{s}}}}}}}", .{ std.json.fmt(base, .{}), key_field });
    var mbuf: [256]u8 = undefined;
    try smoke("CX_SMOKE_CUSTOM", try std.fmt.bufPrint(&mbuf, "smoke/{s}", .{model}), cfg);
}
