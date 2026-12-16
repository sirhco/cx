//! Tests of `stdio.zig` that spawn the fake MCP server (`tests/fake_mcp/fake_mcp.zig`).
const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const stdio = @import("stdio.zig");
const jsonrpc = @import("jsonrpc.zig");
const fake_path = @import("mcp_test_options").fake_mcp_path;

const io = std.testing.io;
const gpa = std.testing.allocator;

/// A `Sink` that keeps the lines that parse and the reason it was closed with.
pub const Collect = struct {
    mutex: Io.Mutex = .init,
    lines: std.ArrayList([]u8) = .empty,
    reason: ?[]u8 = null,
    closed_ev: Io.Event = .unset,

    fn line(ctx: *anyopaque, bytes: []const u8) bool {
        const c: *Collect = @ptrCast(@alignCast(ctx));
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        _ = jsonrpc.parse(arena.allocator(), bytes) catch return false;
        c.mutex.lockUncancelable(io);
        defer c.mutex.unlock(io);
        const copy = gpa.dupe(u8, bytes) catch return false;
        c.lines.append(gpa, copy) catch {
            gpa.free(copy);
            return false;
        };
        return true;
    }

    fn closed(ctx: *anyopaque, reason: []const u8) void {
        const c: *Collect = @ptrCast(@alignCast(ctx));
        c.reason = gpa.dupe(u8, reason) catch null;
        c.closed_ev.set(io);
    }

    pub fn sink(c: *Collect) stdio.Sink {
        return .{ .ctx = c, .line = line, .closed = closed };
    }

    pub fn waitClosed(c: *Collect, ms: i64) ![]const u8 {
        try c.closed_ev.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } });
        return c.reason orelse "";
    }

    pub fn count(c: *Collect) usize {
        c.mutex.lockUncancelable(io);
        defer c.mutex.unlock(io);
        return c.lines.items.len;
    }

    pub fn deinit(c: *Collect) void {
        for (c.lines.items) |l| gpa.free(l);
        c.lines.deinit(gpa);
        if (c.reason) |r| gpa.free(r);
    }
};

/// A temp folder with `script.json` and the path of `log` in it.
pub const Place = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    base: []const u8,

    pub fn init() !Place {
        var p: Place = .{ .tmp = std.testing.tmpDir(.{}), .arena = .init(gpa), .base = "" };
        p.base = try p.tmp.dir.realPathFileAlloc(io, ".", p.arena.allocator());
        return p;
    }

    pub fn deinit(p: *Place) void {
        p.arena.deinit();
        p.tmp.cleanup();
    }

    pub fn path(p: *Place, name: []const u8) ![]const u8 {
        return std.fs.path.join(p.arena.allocator(), &.{ p.base, name });
    }

    /// Writes `script` (JSON text where `LOG` stands for the log's path) and returns its path.
    pub fn script(p: *Place, name: []const u8, text: []const u8) ![]const u8 {
        const a = p.arena.allocator();
        const filled = try std.mem.replaceOwned(u8, a, text, "LOG", try p.path("log"));
        try p.tmp.dir.writeFile(io, .{ .sub_path = name, .data = filled });
        return p.path(name);
    }

    pub fn log(p: *Place) ![]const u8 {
        return p.tmp.dir.readFileAlloc(io, "log", p.arena.allocator(), .limited(16 << 20)) catch "";
    }

    /// Waits up to `ms` for `needle` in the log.
    pub fn waitLog(p: *Place, needle: []const u8, ms: i64) ![]const u8 {
        const t0 = Io.Timestamp.now(io, .awake).toMilliseconds();
        while (true) {
            const text = try p.log();
            if (std.mem.indexOf(u8, text, needle) != null) return text;
            if (Io.Timestamp.now(io, .awake).toMilliseconds() - t0 > ms) {
                std.debug.print("log so far:\n{s}\n", .{text});
                return error.Timeout;
            }
            try io.sleep(.fromMilliseconds(10), .awake);
        }
    }
};

/// Whether the group `pid` leads is gone. Only after `Stdio.shutdown`, which reaps the leader
/// (Task 5 "Know this first").
pub fn groupGone(pid: posix.pid_t, ms: i64) !bool {
    const t0 = Io.Timestamp.now(io, .awake).toMilliseconds();
    while (Io.Timestamp.now(io, .awake).toMilliseconds() - t0 < ms) {
        posix.kill(-pid, @fromBackingInt(@intCast(0))) catch |e| switch (e) {
            error.ProcessNotFound => return true,
            else => {},
        };
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    return false;
}

/// The fake server's path, absolute: the build gives it relative to the build root, which is
/// the folder the tests run in, and each server runs in a folder of its own.
pub fn fakePath(a: std.mem.Allocator) ![]const u8 {
    return Io.Dir.cwd().realPathFileAlloc(io, fake_path, a);
}

fn startFake(p: *Place, c: *Collect, script_text: []const u8, env: *const std.process.Environ.Map, path_value: ?[]const u8, extra: []const @import("../config/config.zig").mcp_rules.Pair) !*stdio.Stdio {
    return stdio.Stdio.start(gpa, io, .{ .argv = &.{ try fakePath(p.arena.allocator()), try p.script("script.json", script_text) }, .cwd = p.base, .env = env, .path = path_value, .extra = extra }, c.sink());
}

test "R14: the server gets cx's env, the given PATH, the entry's env and AI_AGENT=cx, in its folder" {
    var p = try Place.init();
    defer p.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("KEEP", "kept");
    try env.put("PATH", "/nowhere");
    try env.put("AI_AGENT", "other");
    var c: Collect = .{};
    defer c.deinit();
    const s = try startFake(&p, &c, "{\"log\":\"LOG\",\"report_env\":[\"KEEP\",\"FOO\",\"AI_AGENT\"]}", &env, "/usr/bin:/bin", &.{ .{ .name = "FOO", .value = "bar" }, .{ .name = "AI_AGENT", .value = "evil" } });
    defer s.destroy();
    const log = try p.waitLog("\"event\":\"start\"", 5000);
    const want = try std.fmt.allocPrint(p.arena.allocator(), "\"cwd\":\"{s}\",\"path\":\"/usr/bin:/bin\",\"env\":{{\"KEEP\":\"kept\",\"FOO\":\"bar\",\"AI_AGENT\":\"cx\"}}", .{p.base});
    try std.testing.expect(std.mem.indexOf(u8, log, want) != null);
}

test "R14: an env PATH is used as written" {
    var p = try Place.init();
    defer p.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var c: Collect = .{};
    defer c.deinit();
    const s = try startFake(&p, &c, "{\"log\":\"LOG\"}", &env, "/usr/bin:/bin", &.{.{ .name = "PATH", .value = "/opt/x:rel" }});
    defer s.destroy();
    _ = try p.waitLog("\"path\":\"/opt/x:rel\"", 5000);
}

test "R14: a line that is not JSON-RPC fails the server with a protocol error and ends its group" {
    var p = try Place.init();
    defer p.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var c: Collect = .{};
    defer c.deinit();
    const s = try startFake(&p, &c, "{\"raw_line\":\"not json\",\"linger_ms\":30000}", &env, null, &.{});
    defer s.destroy();
    const reason = try c.waitClosed(5000);
    try std.testing.expectEqualStrings("protocol error: the server sent a line that is not a JSON-RPC message", reason);
    // It would linger 30 s: an exit within 5 s is the kill.
    try std.testing.expect(s.exitedWithin(5000));
}

test "R30: a line over 4 MiB fails the server; blank lines are skipped" {
    var p = try Place.init();
    defer p.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var c: Collect = .{};
    defer c.deinit();
    const text = try std.fmt.allocPrint(p.arena.allocator(), "{{\"raw_line\":\"  \",\"raw_line_bytes\":{d},\"linger_ms\":30000}}", .{jsonrpc.max_message_bytes + 1});
    const s = try startFake(&p, &c, text, &env, null, &.{});
    defer s.destroy();
    try std.testing.expectEqualStrings("protocol error: a message over 4 MiB", try c.waitClosed(10_000));
    try std.testing.expectEqual(@as(usize, 0), c.count());
    try std.testing.expect(s.exitedWithin(5000));
}

test "R30: stderr keeps the last 16 KiB" {
    var p = try Place.init();
    defer p.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var c: Collect = .{};
    defer c.deinit();
    const text = try std.fmt.allocPrint(p.arena.allocator(), "{{\"stderr_bytes\":{d}}}", .{stdio.max_stderr_bytes + 1});
    const s = try startFake(&p, &c, text, &env, null, &.{});
    defer s.destroy();
    const t0 = Io.Timestamp.now(io, .awake).toMilliseconds();
    while (true) {
        const tail = try s.stderrTail(gpa);
        defer gpa.free(tail);
        if (std.mem.endsWith(u8, tail, "E")) {
            try std.testing.expectEqual(@as(usize, stdio.max_stderr_bytes), tail.len);
            try std.testing.expectEqual(@as(u8, 'e'), tail[0]);
            break;
        }
        if (Io.Timestamp.now(io, .awake).toMilliseconds() - t0 > 5000) return error.Timeout;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
}

test "R14: messages go one per line; an exit after that closes the server with its code" {
    var p = try Place.init();
    defer p.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var c: Collect = .{};
    defer c.deinit();
    const s = try startFake(&p, &c, "{\"log\":\"LOG\",\"crash_after_calls\":1}", &env, null, &.{});
    defer s.destroy();
    try s.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}");
    try s.send("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"echo\",\"arguments\":{}}}");
    try std.testing.expectEqualStrings("the server exited with code 3", try c.waitClosed(5000));
    try std.testing.expectEqual(@as(usize, 2), c.count());
    const big = try gpa.alloc(u8, jsonrpc.max_message_bytes + 1);
    defer gpa.free(big);
    @memset(big, ' ');
    try std.testing.expectError(error.TooLarge, s.send(big));
}

test "R17: shutdown closes stdin first, waits 500 ms, then ends the group" {
    var p = try Place.init();
    defer p.deinit();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var c: Collect = .{};
    defer c.deinit();
    const s = try startFake(&p, &c, "{\"log\":\"LOG\",\"linger_ms\":30000}", &env, null, &.{});
    defer s.destroy();
    _ = try p.waitLog("\"event\":\"start\"", 5000);
    const pid = s.pid();
    const t0 = Io.Timestamp.now(io, .awake).toMilliseconds();
    s.shutdown();
    // 500 ms of grace and the kill, with generous slack.
    try std.testing.expect(Io.Timestamp.now(io, .awake).toMilliseconds() - t0 < 5000);
    _ = try p.waitLog("\"event\":\"stdin_closed\"", 1000);
    try std.testing.expect(try groupGone(pid, 5000));
    // No report after shutdown began.
    try std.testing.expectEqual(@as(?[]u8, null), c.reason);
    s.shutdown();
}
