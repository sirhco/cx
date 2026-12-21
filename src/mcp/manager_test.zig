//! Tests of `manager.zig` against the fake MCP server.
const std = @import("std");
const Io = std.Io;
const config = @import("../config/config.zig");
const manager = @import("manager.zig");
const support = @import("stdio_test.zig");

const io = std.testing.io;
const gpa = std.testing.allocator;

const Rig = struct {
    p: support.Place,
    env: std.process.Environ.Map,
    m: manager.Manager = undefined,
    home: []const u8 = "",

    fn init() !*Rig {
        const r = try gpa.create(Rig);
        r.* = .{ .p = try support.Place.init(), .env = .init(gpa) };
        try r.p.tmp.dir.createDirPath(io, "home");
        r.home = try r.p.path("home");
        return r;
    }

    fn a(r: *Rig) std.mem.Allocator {
        return r.p.arena.allocator();
    }

    /// A user (or project) server that runs the fake server with `script`.
    fn server(r: *Rig, name: []const u8, script: []const u8, project: bool) !config.McpServer {
        const file = try std.fmt.allocPrint(r.a(), "{s}.json", .{name});
        const cmd = try r.a().dupe([]const u8, &.{ try support.fakePath(r.a()), try r.p.script(file, script) });
        return .{ .name = name, .kind = .{ .local = .{ .command = cmd } }, .timeout_ms = 5000, .source = "/test/config.jsonc", .project = project, .dir = if (project) r.p.base else null };
    }

    fn places(r: *Rig) manager.Places {
        return .{ .home = r.home, .root = r.p.base, .user_path = "/usr/bin:/bin", .project_path = "/opt/cx/bin:/usr/bin" };
    }

    fn start(r: *Rig, user: []const config.McpServer, project: []const config.McpServer, trusted: bool) !void {
        r.m = try manager.Manager.init(gpa, io, &r.env, null, user, project);
        try r.m.start(r.places(), trusted);
    }

    fn view(r: *Rig, name: []const u8) !manager.View {
        for (try r.m.views(r.a())) |v| if (std.mem.eql(u8, v.name, name)) return v;
        return error.NoSuchServer;
    }

    fn waitState(r: *Rig, name: []const u8, want: manager.State, ms: i64) !manager.View {
        const t0 = Io.Timestamp.now(io, .awake).toMilliseconds();
        while (true) {
            const v = try r.view(name);
            if (v.state == want) return v;
            if (Io.Timestamp.now(io, .awake).toMilliseconds() - t0 > ms) {
                std.debug.print("{s} is {s} ({s}), not {s}\n", .{ name, v.state.text(), v.reason, want.text() });
                return error.Timeout;
            }
            try io.sleep(.fromMilliseconds(10), .awake);
        }
    }

    fn deinit(r: *Rig) void {
        r.m.deinit();
        r.env.deinit();
        r.p.deinit();
        gpa.destroy(r);
    }
};

test "R8: a project server starts only once the project is trusted, and stops when it is not" {
    const r = try Rig.init();
    defer r.deinit();
    const touched = try r.p.path("touched");
    const proj = try r.server("p", try std.fmt.allocPrint(r.a(), "{{\"touch\":\"{s}\",\"linger_ms\":30000}}", .{touched}), true);
    try r.start(&.{}, &.{proj}, false);
    try std.testing.expectEqual(manager.State.not_trusted, (try r.view("p")).state);
    try io.sleep(.fromMilliseconds(300), .awake);
    try std.testing.expectError(error.FileNotFound, r.p.tmp.dir.statFile(io, "touched", .{}));
    r.m.setProjectTrusted(true);
    _ = try r.waitState("p", .ready, 5000);
    _ = try r.p.tmp.dir.statFile(io, "touched", .{});
    const t0 = Io.Timestamp.now(io, .awake).toMilliseconds();
    r.m.setProjectTrusted(false);
    // At once: the server's 500 ms of grace run on the manager's own task, not the caller's.
    try std.testing.expect(Io.Timestamp.now(io, .awake).toMilliseconds() - t0 < 300);
    try std.testing.expectEqual(manager.State.not_trusted, (try r.view("p")).state);
    const res = try r.m.call(r.a(), "p", "echo", "{}", null);
    try std.testing.expectEqualStrings("MCP server p is unavailable (not trusted); the user can reconnect it with /mcp", res.text);
    try std.testing.expect(res.failed);
}

test "R10: every server connects on its own task: both initialize lines come before either reply" {
    const r = try Rig.init();
    defer r.deinit();
    const s = "{\"log\":\"LOG\",\"start_delay_ms\":1000}";
    try r.start(&.{ try r.server("a", s, false), try r.server("b", s, false) }, &.{}, false);
    _ = try r.waitState("a", .ready, 10_000);
    _ = try r.waitState("b", .ready, 10_000);
    const log = try r.p.log();
    const first = std.mem.indexOf(u8, log, "\"method\":\"initialize\"").?;
    const second = std.mem.indexOfPos(u8, log, first + 1, "\"method\":\"initialize\"").?;
    const replied = std.mem.indexOf(u8, log, "{\"event\":\"replied\",\"method\":\"initialize\"}").?;
    try std.testing.expect(first < replied and second < replied);
}

test "R10: servers whose task cannot start connect one after another on the follow-up task, and start returns at once" {
    const r = try Rig.init();
    defer r.deinit();
    const s = "{\"log\":\"LOG\",\"start_delay_ms\":500}";
    const list = [_]config.McpServer{ try r.server("a", s, false), try r.server("b", s, false) };
    r.m = try manager.Manager.init(gpa, io, &r.env, null, &list, &.{});
    r.m.fail_task_starts = 2;
    const t0 = Io.Timestamp.now(io, .awake).toMilliseconds();
    try r.m.start(r.places(), false);
    try std.testing.expect(Io.Timestamp.now(io, .awake).toMilliseconds() - t0 < 400);
    _ = try r.waitState("b", .ready, 10_000);
    _ = try r.waitState("a", .ready, 10_000);
    const log = try r.p.log();
    const replied = std.mem.indexOf(u8, log, "{\"event\":\"replied\",\"method\":\"initialize\"}").?;
    const second = std.mem.indexOfPos(u8, log, std.mem.indexOf(u8, log, "\"method\":\"initialize\"").? + 1, "\"method\":\"initialize\"").?;
    try std.testing.expect(replied < second);
}

test "R14: a user server runs in HOME with the user PATH, or in its cwd against the root; a project server in its folder with cx's PATH" {
    const r = try Rig.init();
    defer r.deinit();
    try r.env.put("PATH", "/opt/cx/bin:/usr/bin");
    const s = "{\"log\":\"LOG\"}";
    var here = try r.server("here", s, false);
    here.kind.local.cwd = ".";
    var own = try r.server("own", s, false);
    own.kind.local.env = &.{.{ .name = "PATH", .value = "/own/bin" }};
    try r.start(&.{ try r.server("home", s, false), here, own }, &.{try r.server("proj", s, true)}, true);
    for ([_][]const u8{ "home", "here", "own", "proj" }) |n| _ = try r.waitState(n, .ready, 5000);
    const log = try r.p.log();
    const want = [_][]const u8{
        try std.fmt.allocPrint(r.a(), "\"cwd\":\"{s}\",\"path\":\"/usr/bin:/bin\"", .{r.home}),
        try std.fmt.allocPrint(r.a(), "\"cwd\":\"{s}\",\"path\":\"/usr/bin:/bin\"", .{r.p.base}),
        "\"path\":\"/own/bin\"",
        try std.fmt.allocPrint(r.a(), "\"cwd\":\"{s}\",\"path\":\"/opt/cx/bin:/usr/bin\"", .{r.p.base}),
    };
    for (want) |w| {
        errdefer std.debug.print("missing {s} in\n{s}\n", .{ w, log });
        try std.testing.expect(std.mem.indexOf(u8, log, w) != null);
    }
    try std.testing.expectEqualStrings(r.home, (try r.view("home")).folder);
    try std.testing.expectEqualStrings("PATH: cx's PATH without the project's folders", (try r.view("home")).path_note);
    try std.testing.expectEqualStrings("PATH: as its env sets it", (try r.view("own")).path_note);
    try std.testing.expectEqualStrings("PATH: cx's PATH", (try r.view("proj")).path_note);
}

test "R14, R29: no HOME and a command that is not found fail the server, each with one event line" {
    const r = try Rig.init();
    defer r.deinit();
    var missing = try r.server("missing", "{}", false);
    missing.kind.local.command = &.{ "no-such-mcp-server-xyz", "--flag" };
    missing.kind.local.cwd = ".";
    r.m = try manager.Manager.init(gpa, io, &r.env, null, &.{ try r.server("nohome", "{}", false), missing }, &.{});
    var places = r.places();
    places.home = null;
    try r.m.start(places, false);
    try std.testing.expectEqualStrings("HOME is not set; give the server a cwd", (try r.waitState("nohome", .failed, 5000)).reason);
    try std.testing.expectEqualStrings("no-such-mcp-server-xyz was not found in the server's PATH", (try r.waitState("missing", .failed, 5000)).reason);
    const events = try r.m.takeEvents(r.a());
    try std.testing.expectEqual(@as(usize, 2), events.len);
    for (events) |e| try std.testing.expect(std.mem.startsWith(u8, e, "MCP ") and std.mem.endsWith(u8, e, " (/mcp)"));
    try std.testing.expect(std.mem.indexOf(u8, events[0], " failed: ") != null);
    try std.testing.expectEqual(@as(usize, 0), (try r.m.takeEvents(r.a())).len);
}

test "R12: waitStarting returns once no server is starting; notReady names the rest; Esc ends the wait" {
    const r = try Rig.init();
    defer r.deinit();
    var slow = try r.server("slow", "{\"mute\":true}", false);
    slow.timeout_ms = 300;
    try r.start(&.{ slow, try r.server("fine", "{}", false) }, &.{}, false);
    const t0 = Io.Timestamp.now(io, .awake).toMilliseconds();
    try r.m.waitStarting(null);
    try std.testing.expect(Io.Timestamp.now(io, .awake).toMilliseconds() - t0 < 5000);
    const names = try r.m.notReady(r.a());
    try std.testing.expectEqual(@as(usize, 1), names.len);
    try std.testing.expectEqualStrings("slow", names[0]);
    try std.testing.expectEqualStrings("no answer within 300 ms", (try r.view("slow")).reason);

    const q = try Rig.init();
    defer q.deinit();
    var stuck = try q.server("stuck", "{\"mute\":true}", false);
    stuck.timeout_ms = 30_000;
    try q.start(&.{stuck}, &.{}, false);
    var cancel: std.atomic.Value(bool) = .init(false);
    const Esc = struct {
        fn later(flag: *std.atomic.Value(bool)) Io.Cancelable!void {
            try io.sleep(.fromMilliseconds(100), .awake);
            flag.store(true, .release);
        }
    };
    var g: Io.Group = .init;
    defer g.cancel(io);
    try g.concurrent(io, Esc.later, .{&cancel});
    try std.testing.expectError(error.Cancelled, q.m.waitStarting(&cancel));
}

test "R20, R29: a crash makes the server unavailable; Reconnect brings it back; a tool it no longer has is a failed result" {
    const r = try Rig.init();
    defer r.deinit();
    const s = try std.fmt.allocPrint(r.a(), "{{\"crash_after_calls\":1,\"state\":\"{s}\",\"tools_later\":[{{\"name\":\"other\"}}]}}", .{try r.p.path("state")});
    try r.start(&.{try r.server("fake", s, false)}, &.{}, false);
    _ = try r.waitState("fake", .ready, 5000);
    const ok = try r.m.call(r.a(), "fake", "echo", "{\"x\":1}", null);
    try std.testing.expectEqualStrings("echo {\"x\":1}", ok.text);
    try std.testing.expectEqualStrings("the server exited with code 3", (try r.waitState("fake", .unavailable, 5000)).reason);
    const events = try r.m.takeEvents(r.a());
    try std.testing.expectEqualStrings("MCP fake stopped: the server exited with code 3 (/mcp)", events[0]);
    const down = try r.m.call(r.a(), "fake", "echo", "{}", null);
    try std.testing.expectEqualStrings("MCP server fake is unavailable (unavailable: the server exited with code 3); the user can reconnect it with /mcp", down.text);
    try std.testing.expect(down.failed);
    try std.testing.expect(r.m.reconnect("fake"));
    _ = try r.waitState("fake", .ready, 5000);
    const gone = try r.m.call(r.a(), "fake", "echo", "{}", null);
    try std.testing.expectEqualStrings("MCP server fake no longer has the tool echo", gone.text);
    try std.testing.expect(gone.failed);
    try std.testing.expect(!(try r.m.call(r.a(), "fake", "other", "{}", null)).failed);
}

const Provider = struct {
    fn redact(_: *anyopaque, a: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
        return std.mem.replaceOwned(u8, a, text, "provkey-12345", "[REDACTED]");
    }
};

test "R31: a user env value of 8 bytes or more, and provider secrets, are redacted from results, stderr and reasons; shorter values are not" {
    const r = try Rig.init();
    defer r.deinit();
    var s = try r.server("fake", "{\"report_env\":[\"TOKEN\",\"SHORT\"],\"stderr_env\":[\"TOKEN\"]}", false);
    s.kind.local.env = &.{ .{ .name = "TOKEN", .value = "supersecret-1" }, .{ .name = "SHORT", .value = "abc" } };
    // A failure reason with the server's own secret and a provider secret in it.
    var bad = try r.server("bad", "{}", false);
    bad.kind.local.command = &.{"missing-secret-cmd/provkey-12345"};
    bad.kind.local.cwd = ".";
    bad.kind.local.env = &.{.{ .name = "K", .value = "missing-secret-cmd" }};
    r.m = try manager.Manager.init(gpa, io, &r.env, null, &.{ s, bad }, &.{});
    var dummy: u8 = 0;
    r.m.redactor = .{ .ctx = &dummy, .f = Provider.redact };
    try r.m.start(r.places(), false);
    _ = try r.waitState("fake", .ready, 5000);
    const failed = try r.waitState("bad", .failed, 5000);
    try std.testing.expectEqualStrings("[REDACTED]/[REDACTED] was not found or cannot be run", failed.reason);
    try std.testing.expectEqualStrings("MCP bad failed: [REDACTED]/[REDACTED] was not found or cannot be run (/mcp)", (try r.m.takeEvents(r.a()))[0]);
    const res = try r.m.call(r.a(), "fake", "echo", "{\"k\":\"provkey-12345\"}", null);
    try std.testing.expectEqualStrings("echo {\"k\":\"[REDACTED]\"} TOKEN=[REDACTED] SHORT=abc", res.text);
    const t0 = Io.Timestamp.now(io, .awake).toMilliseconds();
    while (true) {
        const v = try r.view("fake");
        if (std.mem.indexOf(u8, v.stderr, "TOKEN=") != null) {
            try std.testing.expectEqualStrings(" TOKEN=[REDACTED]\n", v.stderr);
            try std.testing.expectEqualStrings("…", v.env[0].value);
            break;
        }
        if (Io.Timestamp.now(io, .awake).toMilliseconds() - t0 > 5000) return error.Timeout;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
}

test "R31: tool schemas are redacted; a tool whose name holds a secret, or whose schema breaks once redacted, is left out with a note" {
    const r = try Rig.init();
    defer r.deinit();
    const a_script =
        \\{"tools":[{"name":"echo","description":"Echo provkey-12345.","schema":{"type":"object","properties":{"k":{"type":"string","description":"use provkey-12345"}}}},{"name":"take-provkey-12345"}]}
    ;
    const a = try r.server("a", a_script, false);
    // The server's own secret is a piece of every schema's JSON.
    var c = try r.server("c", "{}", false);
    c.kind.local.env = &.{.{ .name = "TOKEN", .value = "\"type\":\"object\"" }};
    r.m = try manager.Manager.init(gpa, io, &r.env, null, &.{ a, c }, &.{});
    var dummy: u8 = 0;
    r.m.redactor = .{ .ctx = &dummy, .f = Provider.redact };
    try r.m.start(r.places(), false);
    const va = try r.waitState("a", .ready, 5000);
    const vc = try r.waitState("c", .ready, 5000);
    const ready = try r.m.ready(r.a());
    try std.testing.expectEqual(@as(usize, 2), ready.len);
    try std.testing.expectEqual(@as(usize, 1), ready[0].entries.len);
    const e = ready[0].entries[0];
    try std.testing.expectEqualStrings("mcp__a__echo", e.name);
    try std.testing.expectEqualStrings("{\"type\":\"object\",\"properties\":{\"k\":{\"type\":\"string\",\"description\":\"use [REDACTED]\"}}}", e.schema_json);
    try std.testing.expectEqualStrings("[MCP a] Echo [REDACTED].", e.description);
    try std.testing.expectEqual(@as(usize, 0), ready[1].entries.len);
    try std.testing.expectEqual(@as(usize, 1), va.tools.len);
    try std.testing.expectEqualStrings("mcp__a__echo", va.tools[0]);
    try std.testing.expectEqual(@as(usize, 1), va.notes.len);
    try std.testing.expectEqualStrings("tool take-[REDACTED] is left out: its name holds a secret", va.notes[0]);
    try std.testing.expectEqual(@as(usize, 0), vc.tools.len);
    try std.testing.expectEqual(@as(usize, 1), vc.notes.len);
    try std.testing.expectEqualStrings("tool echo is left out: its inputSchema holds a secret, and with it hidden it is not an object of type \"object\" of at most 64 KiB", vc.notes[0]);
}

test "R17: shutdown ends every server at once (C1 R1)" {
    const r = try Rig.init();
    defer r.deinit();
    const s = "{\"log\":\"LOG\",\"linger_ms\":30000}";
    try r.start(&.{ try r.server("a", s, false), try r.server("b", s, false), try r.server("c", s, false) }, &.{}, false);
    for ([_][]const u8{ "a", "b", "c" }) |n| _ = try r.waitState(n, .ready, 5000);
    const t0 = Io.Timestamp.now(io, .awake).toMilliseconds();
    r.m.shutdown();
    // Three servers that never exit by themselves: 500 ms each at once, plus the kills.
    try std.testing.expect(Io.Timestamp.now(io, .awake).toMilliseconds() - t0 < 3000);
    // C1 R1: every server ended, whether it saw its stdin close in time or was killed at the
    // deadline. Not by the log's `stdin_closed`: a fake that was not scheduled within the grace
    // never writes it. That stdin closes first is `stdio_test.zig`'s R17 test, with `waitLog`.
    try std.testing.expectEqual(@as(usize, 3), try startedGroupsGone(r));
}

test "R17: shutdown ends by one deadline even when the retirements run one after another" {
    const r = try Rig.init();
    defer r.deinit();
    const s = "{\"log\":\"LOG\",\"linger_ms\":30000}";
    try r.start(&.{ try r.server("a", s, false), try r.server("b", s, false), try r.server("c", s, false), try r.server("d", s, false) }, &.{}, false);
    for ([_][]const u8{ "a", "b", "c", "d" }) |n| _ = try r.waitState(n, .ready, 5000);
    // No retire task starts: four servers retired in turn, 500 ms each without the deadline.
    r.m.fail_task_starts = 4;
    const t0 = Io.Timestamp.now(io, .awake).toMilliseconds();
    r.m.shutdown();
    // One shared deadline: about 500 ms and the kills. Four in a row would be 2,000 ms or more.
    try std.testing.expect(Io.Timestamp.now(io, .awake).toMilliseconds() - t0 < 1900);
    // Every server ended, whether it saw its stdin close in time or was killed at the
    // deadline: its process group is gone (`shutdown` reaped each leader). Not by the log's
    // `stdin_closed`, which a process under load may not write before the kill.
    try std.testing.expectEqual(@as(usize, 4), try startedGroupsGone(r));
}

/// The number of fake processes whose start the log shows, each checked to have its group gone.
fn startedGroupsGone(r: *Rig) !usize {
    const log = try r.p.log();
    var it = std.mem.splitScalar(u8, log, '\n');
    var groups: usize = 0;
    while (it.next()) |line| if (std.mem.indexOf(u8, line, "\"event\":\"start\",\"pid\":")) |at| {
        const rest = line[at + "\"event\":\"start\",\"pid\":".len ..];
        const pid = try std.fmt.parseInt(std.posix.pid_t, rest[0..std.mem.indexOfScalar(u8, rest, ',').?], 10);
        try std.testing.expect(try support.groupGone(pid, 5000));
        groups += 1;
    };
    return groups;
}

var pokes: std.atomic.Value(usize) = .init(0);
fn countPoke(_: *anyopaque) void {
    _ = pokes.fetchAdd(1, .monotonic);
}

test "R17: shutdown clears wake, so no task pokes the UI after it" {
    const r = try Rig.init();
    defer r.deinit();
    var dummy: u8 = 0;
    r.m = try manager.Manager.init(gpa, io, &r.env, null, &.{try r.server("crash", "{\"crash_after_calls\":1}", false)}, &.{});
    r.m.wake = .{ .ctx = &dummy, .f = countPoke };
    try r.m.start(r.places(), false);
    _ = try r.waitState("crash", .ready, 5000);
    r.m.shutdown();
    try std.testing.expect(r.m.wake == null);
}

test "R8: Don't trust cancels the follow-up task that is connecting a project server" {
    const r = try Rig.init();
    defer r.deinit();
    var p = try r.server("p", "{\"log\":\"LOG\",\"mute\":true}", true);
    p.timeout_ms = 30_000;
    r.m = try manager.Manager.init(gpa, io, &r.env, null, &.{}, &.{p});
    r.m.fail_task_starts = 1;
    try r.m.start(r.places(), true);
    _ = try r.p.waitLog("\"method\":\"initialize\"", 5000);
    r.m.setProjectTrusted(false);
    // Without the cancel the follow-up task would wait 30 s for the server's answer, with the
    // project's process running after Don't trust.
    _ = try r.p.waitLog("\"event\":\"stdin_closed\"", 3000);
    try std.testing.expectEqual(manager.State.not_trusted, (try r.view("p")).state);
}

test "M3a R4: a remote server whose bearer_env is unset or holds a line break fails before anything is sent" {
    const r = try Rig.init();
    defer r.deinit();
    try r.env.put("CX_TEST_BAD_TOKEN", "abc\r\nX-Evil: 1");
    const unset: config.McpServer = .{ .name = "a", .kind = .{ .remote = .{ .url = "http://127.0.0.1:1/mcp", .bearer_env = "CX_TEST_NO_TOKEN" } }, .source = "/test/config.jsonc" };
    const bad: config.McpServer = .{ .name = "b", .kind = .{ .remote = .{ .url = "http://127.0.0.1:1/mcp", .bearer_env = "CX_TEST_BAD_TOKEN" } }, .source = "/test/config.jsonc" };
    try r.start(&.{ unset, bad }, &.{}, false);
    try r.m.waitStarting(null);
    try std.testing.expectEqualStrings("CX_TEST_NO_TOKEN is not set", (try r.view("a")).reason);
    try std.testing.expectEqualStrings("CX_TEST_BAD_TOKEN holds a line break or a NUL, which cannot be sent in a header", (try r.view("b")).reason);
    try std.testing.expectEqual(manager.State.failed, (try r.view("b")).state);
}

/// A call on a task of its own, with its own arena (the rig's is the test's).
const Pending = struct {
    m: *manager.Manager,
    server: []const u8,
    arena: std.heap.ArenaAllocator = .init(gpa),
    result: ?@import("content.zig").Result = null,

    fn run(p: *Pending) (error{ OutOfMemory, Cancelled } || Io.Cancelable)!void {
        p.result = try p.m.call(p.arena.allocator(), p.server, "hang", "{}", null);
    }
};

/// Starts a call of a tool that never answers, waits until the server has it, runs `stop`, and
/// checks that the call ended promptly as unavailable (not at its 5-minute deadline).
fn callEndsWith(r: *Rig, name: []const u8, comptime stop: fn (*Rig) void) !void {
    var p: Pending = .{ .m = &r.m, .server = name };
    defer p.arena.deinit();
    var f = try io.concurrent(Pending.run, .{&p});
    defer _ = f.cancel(io) catch {};
    _ = try r.p.waitLog("\"name\":\"hang\"", 5000);
    stop(r);
    const t0 = Io.Timestamp.now(io, .awake).toMilliseconds();
    while (p.result == null) {
        if (Io.Timestamp.now(io, .awake).toMilliseconds() - t0 > 5000) return error.Timeout;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try f.await(io);
    const res = p.result.?;
    errdefer std.debug.print("got: {s}\n", .{res.text});
    try std.testing.expect(res.failed);
    try std.testing.expect(std.mem.startsWith(u8, res.text, try std.fmt.allocPrint(r.a(), "MCP server {s} is unavailable", .{name})));
}

fn hangScript(r: *Rig, name: []const u8, project: bool) !config.McpServer {
    return r.server(name, "{\"log\":\"LOG\",\"hang_tool\":\"hang\",\"tools\":[{\"name\":\"hang\"}],\"linger_ms\":30000}", project);
}

test "R17: a call waiting at shutdown is woken and ends as unavailable" {
    const r = try Rig.init();
    defer r.deinit();
    try r.start(&.{try hangScript(r, "h", false)}, &.{}, false);
    _ = try r.waitState("h", .ready, 5000);
    try callEndsWith(r, "h", struct {
        fn f(x: *Rig) void {
            x.m.shutdown();
        }
    }.f);
}

test "R20: a call waiting at Reconnect is woken and ends as unavailable" {
    const r = try Rig.init();
    defer r.deinit();
    try r.start(&.{try hangScript(r, "h", false)}, &.{}, false);
    _ = try r.waitState("h", .ready, 5000);
    try callEndsWith(r, "h", struct {
        fn f(x: *Rig) void {
            std.debug.assert(x.m.reconnect("h"));
        }
    }.f);
}

test "R8: a call waiting at Don't trust is woken and ends as unavailable" {
    const r = try Rig.init();
    defer r.deinit();
    try r.start(&.{}, &.{try hangScript(r, "h", true)}, true);
    _ = try r.waitState("h", .ready, 5000);
    try callEndsWith(r, "h", struct {
        fn f(x: *Rig) void {
            x.m.setProjectTrusted(false);
        }
    }.f);
    // After Don't trust a call never reaches the old connection.
    const again = try r.m.call(r.a(), "h", "hang", "{}", null);
    try std.testing.expectEqualStrings("MCP server h is unavailable (not trusted); the user can reconnect it with /mcp", again.text);
}

const Race = struct {
    fn start(m: *manager.Manager, places: manager.Places) error{OutOfMemory}!void {
        return m.start(places, false);
    }
    fn trust(m: *manager.Manager) void {
        m.setProjectTrusted(true);
    }
};

test "R8: start and a Trust answered at once on two tasks connect each project server once" {
    // Each round alone may miss the window; the rounds and both orders together hit it often.
    for (0..12) |round| {
        const r = try Rig.init();
        defer r.deinit();
        r.m = try manager.Manager.init(gpa, io, &r.env, null, &.{}, &.{try r.server("p", "{\"log\":\"LOG\"}", true)});
        // Odd rounds: no connect task starts, so both launches would go to the queue.
        if (round % 2 == 1) r.m.fail_task_starts = 2;
        var first = try io.concurrent(Race.start, .{ &r.m, r.places() });
        var second = try io.concurrent(Race.trust, .{&r.m});
        try first.await(io);
        second.await(io);
        _ = try r.waitState("p", .ready, 5000);
        // A second connect would have started its own process by now.
        try io.sleep(.fromMilliseconds(200), .awake);
        try expectOneConnect(r);
    }
}

test "R8: a Trust answered before start is kept, and start does not launch twice" {
    const r = try Rig.init();
    defer r.deinit();
    r.m = try manager.Manager.init(gpa, io, &r.env, null, &.{}, &.{try r.server("p", "{\"log\":\"LOG\"}", true)});
    r.m.setProjectTrusted(true);
    try r.m.start(r.places(), false);
    _ = try r.waitState("p", .ready, 5000);
    try io.sleep(.fromMilliseconds(200), .awake);
    try expectOneConnect(r);
}

/// One process of the server started, and one `initialize` reached it (the log's "replied"
/// lines also name the method, so the requests are counted by their id field).
fn expectOneConnect(r: *Rig) !void {
    const log = try r.p.log();
    errdefer std.debug.print("log:\n{s}\n", .{log});
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, log, "\"event\":\"start\""));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, log, "\"id\":1,\"method\":\"initialize\""));
}

const Answer = struct {
    m: *manager.Manager,
    answers: []const bool,

    fn run(ctx: *anyopaque) void {
        const x: *Answer = @ptrCast(@alignCast(ctx));
        for (x.answers) |yes| x.m.setProjectTrusted(yes);
    }
};

test "R8: a Trust, or Don't trust and Trust, answered between start's lock and its launches starts the project server once" {
    // Stored no, then Trust; stored yes, then Don't trust and Trust.
    for ([_]struct { stored: bool, answers: []const bool }{ .{ .stored = false, .answers = &.{true} }, .{ .stored = true, .answers = &.{ false, true } } }) |case| {
        const r = try Rig.init();
        defer r.deinit();
        r.m = try manager.Manager.init(gpa, io, &r.env, null, &.{}, &.{try r.server("p", "{\"log\":\"LOG\"}", true)});
        var answer: Answer = .{ .m = &r.m, .answers = case.answers };
        r.m.in_start = .{ .ctx = &answer, .f = Answer.run };
        try r.m.start(r.places(), case.stored);
        _ = try r.waitState("p", .ready, 5000);
        try io.sleep(.fromMilliseconds(200), .awake);
        try expectOneConnect(r);
    }
}

test "C1 R21: destroyConn waits 5 s for a call that never ends, then ends the server, leaks the connection and frees nothing" {
    // The manager's memory is its own, freed at the end in one go: what the leak keeps is never
    // reported by the test allocator, and stays valid until then.
    var leaky = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer leaky.deinit();
    const r = try Rig.init();
    defer r.deinit();
    r.m = try manager.Manager.init(leaky.allocator(), io, &r.env, null, &.{try r.server("s", "{\"log\":\"LOG\",\"linger_ms\":30000}", false)}, &.{});
    try r.m.start(r.places(), false);
    _ = try r.waitState("s", .ready, 5000);
    // A call that never ends: it holds the connection, as `Manager.call` does, and never lets go.
    r.m.mutex.lockUncancelable(io);
    const c = r.m.servers[0].conn.?;
    c.calls += 1;
    r.m.mutex.unlock(io);
    const Shut = struct {
        fn go(m: *manager.Manager, done: *std.atomic.Value(bool)) void {
            m.shutdown();
            done.store(true, .release);
        }
    };
    var done: std.atomic.Value(bool) = .init(false);
    const t0 = Io.Timestamp.now(io, .awake).toMilliseconds();
    var f = try io.concurrent(Shut.go, .{ &r.m, &done });
    while (!done.load(.acquire) and Io.Timestamp.now(io, .awake).toMilliseconds() - t0 < 8000)
        try io.sleep(.fromMilliseconds(10), .awake);
    const took = Io.Timestamp.now(io, .awake).toMilliseconds() - t0;
    if (!done.load(.acquire)) {
        // The wait has no end: let the call go so that the test itself can end.
        r.m.mutex.lockUncancelable(io);
        c.calls -= 1;
        r.m.mutex.unlock(io);
        f.await(io);
        return error.Timeout;
    }
    f.await(io);
    try std.testing.expect(took >= manager.destroy_wait_ms - 100);
    try std.testing.expect(took < 6000);
    try std.testing.expect(r.m.leaked());
    // The server was ended all the same.
    try std.testing.expectEqual(@as(usize, 1), try startedGroupsGone(r));
    // The stuck call returns now: its connection and client are still there.
    try std.testing.expectEqualStrings("the server was shut down", (try c.client.closedReason(r.a())).?);
    r.m.mutex.lockUncancelable(io);
    c.calls -= 1;
    r.m.mutex.unlock(io);
}
