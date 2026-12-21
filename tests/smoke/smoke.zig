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

const cx_models = @import("cx_models");

/// `cx acp` over pipes: lines out, JSON lines in.
const Lines = struct {
    child: *std.process.Child,
    a: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,

    fn send(l: *Lines, line: []const u8) !void {
        try l.child.stdin.?.writeStreamingAll(std.testing.io, line);
        try l.child.stdin.?.writeStreamingAll(std.testing.io, "\n");
    }

    /// The response to `id`; notifications and cx's own requests are skipped.
    fn response(l: *Lines, id: i64, timeout_ms: i64) !std.json.ObjectMap {
        const io = std.testing.io;
        const deadline = std.Io.Timestamp.now(io, .awake).toMilliseconds() + timeout_ms;
        while (true) {
            if (std.mem.indexOfScalar(u8, l.buf.items, '\n')) |nl| {
                const line = try l.a.dupe(u8, l.buf.items[0..nl]);
                const rest = l.buf.items.len - nl - 1;
                std.mem.copyForwards(u8, l.buf.items[0..rest], l.buf.items[nl + 1 ..]);
                l.buf.shrinkRetainingCapacity(rest);
                const v = std.json.parseFromSliceLeaky(std.json.Value, l.a, line, .{}) catch return error.NotJson;
                if (v != .object) return error.NotJson;
                if (v.object.get("method") != null) continue;
                const got = v.object.get("id") orelse continue;
                if (got == .integer and got.integer == id) return v.object;
                continue;
            }
            const left = deadline - std.Io.Timestamp.now(io, .awake).toMilliseconds();
            if (left <= 0) return error.Timeout;
            var fds = [_]std.posix.pollfd{.{ .fd = l.child.stdout.?.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            if (try std.posix.poll(&fds, @intCast(left)) == 0) return error.Timeout;
            var chunk: [65536]u8 = undefined;
            const n = try std.posix.read(l.child.stdout.?.handle, &chunk);
            if (n == 0) return error.EndOfStream;
            try l.buf.appendSlice(l.a, chunk[0..n]);
        }
    }
};

/// cx's built-in `copilot/` rows in table order, without `current`.
fn builtinCopilot(a: std.mem.Allocator, current: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (cx_models.table) |m| {
        if (!std.mem.eql(u8, m.provider, "copilot")) continue;
        const ref = try std.fmt.allocPrint(a, "copilot/{s}", .{m.id});
        if (!std.mem.eql(u8, ref, current)) try out.append(a, ref);
    }
    return out.items;
}

/// The model option's values of a `session/new` response; null for an error response.
fn modelValues(a: std.mem.Allocator, r: std.json.ObjectMap) !?[]const []const u8 {
    const result = r.get("result") orelse return null;
    if (result != .object) return null;
    const opts = result.object.get("configOptions") orelse return null;
    for (opts.array.items) |o| {
        if (!std.mem.eql(u8, o.object.get("id").?.string, "model")) continue;
        var out: std.ArrayList([]const u8) = .empty;
        for (o.object.get("options").?.array.items) |c| try out.append(a, c.object.get("value").?.string);
        return out.items;
    }
    return null;
}

/// The `copilot/` rows after the first value, which is the current model.
fn copilotRows(a: std.mem.Allocator, values: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (values.len == 0) return out.items;
    for (values[1..]) |v| if (std.mem.startsWith(u8, v, "copilot/")) try out.append(a, v);
    return out.items;
}

fn sameList(x: []const []const u8, y: []const []const u8) bool {
    if (x.len != y.len) return false;
    for (x, y) |p, q| if (!std.mem.eql(u8, p, q)) return false;
    return true;
}

// ML (Live): the editor's model list takes in GitHub's reply to `GET /models`, which confirms
// the field names cx reads. It fails only if the reply never comes in 15 s, or if GitHub's list
// is exactly cx's table (docs/smoke.md says so).
test "smoke: copilot model list (ML R7)" {
    const env_flag = std.testing.environ.getPosix("CX_SMOKE_COPILOT") orelse return error.SkipZigTest;
    if (!std.mem.eql(u8, env_flag, "1")) return error.SkipZigTest;
    const home = std.testing.environ.getPosix("CX_SMOKE_HOME") orelse "";
    if (!std.fs.path.isAbsolute(home)) {
        std.debug.print("smoke copilot model list: set CX_SMOKE_HOME to an absolute path; see docs/smoke.md\n", .{});
        return error.SmokeNotConfigured;
    }
    const current = "copilot/gpt-4.1";
    const p = try H.Project.initLive("{\"model\":\"" ++ current ++ "\"}");
    defer p.deinit();
    try p.env.put("CX_HOME", home);
    const a = p.arena.allocator();
    const io = p.io;
    var child = try std.process.spawn(io, .{
        .argv = &.{ p.bin, "acp" },
        .cwd = .{ .path = p.repo },
        .environ_map = &p.env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer {
        if (child.stdin) |f| {
            f.close(io);
            child.stdin = null;
        }
        H.stopBounded(&child, 5_000);
    }
    var lines: Lines = .{ .child = &child, .a = a };
    try lines.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1,\"clientCapabilities\":{}}}");
    _ = try lines.response(1, 20_000);
    const builtin = try builtinCopilot(a, current);
    const params = try std.fmt.allocPrint(a, "{{\"cwd\":{f},\"mcpServers\":[]}}", .{std.json.fmt(p.repo, .{})});
    const t0 = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    var id: i64 = 2;
    while (true) : (id += 1) {
        try lines.send(try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"session/new\",\"params\":{s}}}", .{ id, params }));
        const values = (try modelValues(a, try lines.response(id, 20_000))) orelse {
            std.debug.print("smoke copilot model list: session/new failed (output withheld)\n", .{});
            return error.SmokeFailed;
        };
        if (!sameList(try copilotRows(a, values), builtin)) return;
        if (std.Io.Timestamp.now(io, .awake).toMilliseconds() - t0 >= 15_000) {
            std.debug.print("smoke copilot model list: after 15 s the editor's list still has cx's built-in Copilot rows; see docs/smoke.md\n", .{});
            return error.SmokeFailed;
        }
        try io.sleep(.fromSeconds(1), .awake);
    }
}
