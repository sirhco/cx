//! Tests of `manager.zig` against the fake language server.
const std = @import("std");
const manager = @import("manager.zig");
const servers = @import("servers.zig");
const rig = @import("test_rig.zig");

const testing = std.testing;
const io = rig.io;
const gpa = rig.gpa;
const Manager = manager.Manager;

/// A manager over the fake, in a temp folder whose `proj/` is the project root.
pub const Run = struct {
    p: rig.Place,
    env: std.process.Environ.Map,
    cancel: std.atomic.Value(bool) = .init(false),
    m: ?Manager = null,
    root: []const u8 = "",

    pub fn create() !*Run {
        const r = try gpa.create(Run);
        r.* = .{ .p = try rig.Place.init(), .env = .init(gpa) };
        try r.p.tmp.dir.createDirPath(io, "proj");
        r.root = try r.p.path("proj");
        return r;
    }

    /// The fake as a user-added server `fake` for `.zig` and `.rs`, with the script `text`.
    pub fn fake(r: *Run, text: []const u8) ![]const servers.Listed {
        return r.server(text, .{ .name = "fake", .command = &.{}, .extensions = &.{ ".zig", ".rs" } });
    }

    /// The fake as `s` (its command replaced), with the script `text`.
    pub fn server(r: *Run, text: []const u8, s: servers.Server) ![]const servers.Listed {
        const a = r.p.arena.allocator();
        const argv = try r.p.argv("script.json", text);
        var with = s;
        with.command = argv;
        return a.dupe(servers.Listed, &.{.{ .server = with, .argv = argv, .line = "LSP fake" }});
    }

    pub fn start(r: *Run, listed: []const servers.Listed, trusted: bool, opts: manager.Options) void {
        r.m = Manager.init(gpa, io, &r.env, listed, trusted, opts);
    }

    /// `afterWrite` for `rel` (under `proj/`, written first) with `text`, as `edit` would.
    pub fn write(r: *Run, rel: []const u8, text: []const u8) ![]const u8 {
        const abs = try r.p.file(try std.fs.path.join(r.p.arena.allocator(), &.{ "proj", rel }), text);
        return r.call(&.{.{ .abs = abs, .text = text }}, &.{}, false);
    }

    pub fn call(r: *Run, files: []const manager.File, gone: []const []const u8, patch: bool) ![]const u8 {
        return r.m.?.afterWrite(r.p.arena.allocator(), .{ .root = r.root, .files = files, .gone = gone, .cancel = &r.cancel, .patch = patch });
    }

    pub fn events(r: *Run) ![]const []const u8 {
        return r.m.?.takeEvents(r.p.arena.allocator());
    }

    /// The pids of the fake's starts, in order.
    pub fn starts(r: *Run) ![]std.posix.pid_t {
        const a = r.p.arena.allocator();
        var out: std.ArrayList(std.posix.pid_t) = .empty;
        for (try r.p.received("")) |v| {
            const e = v.object.get("event") orelse continue;
            if (std.mem.eql(u8, e.string, "start")) try out.append(a, @intCast(v.object.get("pid").?.integer));
        }
        return out.items;
    }

    pub fn deinit(r: *Run) void {
        if (r.m) |*m| m.deinit();
        r.env.deinit();
        r.p.deinit();
        gpa.destroy(r);
    }
};

const bad_rule =
    \\{"log":"LOG","rules":[{"contains":"bad","message":"expected type 'u32'","character":15}]
;

fn script(comptime rest: []const u8) []const u8 {
    return bad_rule ++ rest ++ "}";
}

fn blockOf(comptime path: []const u8) []const u8 {
    return "<diagnostics file=\"" ++ path ++ "\">\nERROR [1:16] expected type 'u32'\n</diagnostics>";
}

test "M4a R21, R22, R24: an edit with an error gets its block; a clean edit gets nothing" {
    const r = try Run.create();
    defer r.deinit();
    r.start(try r.fake(script("")), true, .{});
    const t0 = rig.nowMs();
    // The clean edit first: after it, bad.zig's errors would be "other files" (R24).
    try testing.expectEqualStrings("", try r.write("src/fine.zig", "const x: u32 = 1;"));
    try testing.expectEqualStrings("\n\nLSP errors detected in this file, please fix:\n" ++ comptime blockOf("src/bad.zig"), try r.write("src/bad.zig", "const x: u32 = \"hi\"; // bad"));
    try testing.expect(rig.nowMs() - t0 < 2500);
    try testing.expectEqualStrings("", try r.write("notes.txt", "bad")); // no server takes it
    try testing.expectEqual(@as(usize, 1), (try r.starts()).len);
    try testing.expectEqual(@as(usize, 0), (try r.events()).len);
}

test "M4a R24: apply_patch headings; other files most recently pushed first; 5 others, 6 blocks" {
    const r = try Run.create();
    defer r.deinit();
    const a = r.p.arena.allocator();
    var others: std.ArrayList(u8) = .empty;
    for (1..8) |i| try others.print(a, "{{\"path\":\"{s}/o{d}.zig\"}},", .{ r.root, i });
    try others.print(a, "{{\"path\":\"{s}/outside.zig\"}}", .{r.p.base});
    r.start(try r.fake(try std.fmt.allocPrint(a, "{s},\"others\":[{s}]}}", .{ bad_rule, others.items })), true, .{});
    const files = [_]manager.File{
        .{ .abs = try r.p.file("proj/a.zig", "bad"), .text = "bad" },
        .{ .abs = try r.p.file("proj/ok.zig", "ok"), .text = "ok" },
        .{ .abs = try r.p.file("proj/sub/b.zig", "bad"), .text = "bad" },
    };
    const got = try r.call(&files, &.{}, true);
    const other = "<diagnostics file=\"o{d}.zig\">\nERROR [1:1] elsewhere\n</diagnostics>";
    var want: std.ArrayList(u8) = .empty;
    try want.appendSlice(a, "\n\nLSP errors detected in a.zig, please fix:\n" ++ comptime blockOf("a.zig"));
    try want.appendSlice(a, "\n\nLSP errors detected in sub/b.zig, please fix:\n" ++ comptime blockOf("sub/b.zig"));
    try want.appendSlice(a, "\n\nLSP errors detected in other files:\n");
    for ([_]usize{ 7, 6, 5, 4 }, 0..) |n, i| {
        if (i > 0) try want.append(a, '\n');
        try want.print(a, other, .{n});
    }
    try testing.expectEqualStrings(want.items, got);
    // `edit`: one block of its own, then the 5 most recent others.
    const one = try r.write("a.zig", "bad again");
    try testing.expectEqual(@as(usize, 6), std.mem.count(u8, one, "<diagnostics file="));
    try testing.expect(std.mem.indexOf(u8, one, "outside.zig") == null);
    try testing.expect(std.mem.indexOf(u8, one, "o3.zig") != null and std.mem.indexOf(u8, one, "o2.zig") == null);
}

test "M4a R22: a stale versioned push, or a push after the deadline, gives nothing; the tool returns within 3.5 s" {
    const r = try Run.create();
    defer r.deinit();
    r.start(try r.fake(
        \\{"log":"LOG","rules":[{"contains":"stale","version_offset":-1},{"contains":"slow","delay_ms":4000}]}
    ), true, .{});
    try testing.expectEqualStrings("", try r.write("a.zig", "fine"));
    try testing.expectEqualStrings("", try r.write("a.zig", "stale"));
    const t0 = rig.nowMs();
    try testing.expectEqualStrings("", try r.write("b.zig", "slow"));
    const took = rig.nowMs() - t0;
    try testing.expect(took >= 2900 and took < 3500);
}

test "M4a R21: a slow initialize is not waited for past the deadline, and serves the next edit" {
    const r = try Run.create();
    defer r.deinit();
    r.start(try r.fake(script(",\"init_delay_ms\":1200")), true, .{ .deadline_ms = 600 });
    const t0 = rig.nowMs();
    try testing.expectEqualStrings("", try r.write("a.zig", "bad"));
    // The deadline, not the 1.2 s start.
    try testing.expect(rig.nowMs() - t0 < 1100);
    // Ready by now (1.2 s from the start, with room); the next edit gets its 600 ms.
    try io.sleep(.fromMilliseconds(1300), .awake);
    try testing.expectEqualStrings("\n\nLSP errors detected in this file, please fix:\n" ++ comptime blockOf("a.zig"), try r.write("a.zig", "bad"));
    try testing.expectEqual(@as(usize, 1), (try r.starts()).len);
}

const Pending = struct {
    r: *Run,
    arena: std.heap.ArenaAllocator,
    files: [1]manager.File = undefined,

    fn run(p: *Pending) error{ OutOfMemory, Canceled }![]const u8 {
        return p.r.m.?.afterWrite(p.arena.allocator(), .{ .root = p.r.root, .files = &p.files, .cancel = &p.r.cancel });
    }
};

test "M4a R25: a cancel ends the wait at once; Io cancellation gives error.Canceled" {
    const r = try Run.create();
    defer r.deinit();
    r.start(try r.fake("{\"log\":\"LOG\",\"rules\":[{\"contains\":\"slow\",\"delay_ms\":5000}]}"), true, .{});
    _ = try r.write("warm.zig", "fine"); // started and ready
    var p: Pending = .{ .r = r, .arena = .init(gpa) };
    defer p.arena.deinit();
    p.files[0] = .{ .abs = try r.p.file("proj/a.zig", "slow"), .text = "slow" };
    var f = try io.concurrent(Pending.run, .{&p});
    try io.sleep(.fromMilliseconds(100), .awake);
    const t0 = rig.nowMs();
    r.cancel.store(true, .release);
    try testing.expectEqualStrings("", try f.await(io));
    try testing.expect(rig.nowMs() - t0 < 1000);
    r.cancel.store(false, .release);
    p.files[0].text = "slow 2";
    var g = try io.concurrent(Pending.run, .{&p});
    try io.sleep(.fromMilliseconds(100), .awake);
    const t1 = rig.nowMs();
    try testing.expectError(error.Canceled, g.cancel(io));
    try testing.expect(rig.nowMs() - t1 < 1000);
}

test "M4a R10: untrusted: one warning on the first matching write, none later or for other files; nothing starts" {
    const r = try Run.create();
    defer r.deinit();
    r.start(try r.fake(script("")), false, .{});
    try testing.expectEqualStrings("", try r.write("notes.txt", "bad"));
    try testing.expectEqual(@as(usize, 0), (try r.events()).len);
    try testing.expectEqualStrings("", try r.write("a.zig", "bad"));
    try testing.expectEqualStrings("", try r.write("b.zig", "bad"));
    const lines = try r.events();
    try testing.expectEqual(@as(usize, 1), lines.len);
    try testing.expectEqualStrings("language server fake not started: this project is not trusted; answer the trust question in cx (/hooks), or pass --trust-project to cx ask", lines[0]);
    try testing.expectEqual(@as(usize, 0), (try r.events()).len);
    try testing.expectEqualStrings("", try r.p.log());
    // Trusted later (the UI's Trust): the next edit starts the server.
    r.m.?.setTrusted(true);
    try testing.expectEqualStrings("\n\nLSP errors detected in this file, please fix:\n" ++ comptime blockOf("c.zig"), try r.write("c.zig", "bad"));
}

test "M4a R12: one server per workspace; two members share it; a file outside the root starts nothing" {
    const r = try Run.create();
    defer r.deinit();
    const a = r.p.arena.allocator();
    for ([_][]const u8{ "proj/ws/Cargo.lock", "proj/ws/a/Cargo.toml", "proj/ws/b/Cargo.toml", "proj/solo/Cargo.toml", "outside/Cargo.toml" }) |f| _ = try r.p.file(f, "");
    r.start(try r.server("{\"log\":\"LOG\"}", .{ .name = "ra", .command = &.{}, .extensions = &.{".rs"}, .workspace = &.{"Cargo.lock"}, .markers = &.{"Cargo.toml"}, .builtin = true }), true, .{});
    _ = try r.write("ws/a/src/x.rs", "fn main() {}");
    _ = try r.write("ws/b/y.rs", "fn main() {}");
    const outside = try r.p.file("outside/z.rs", "x");
    try testing.expectEqualStrings("", try r.call(&.{.{ .abs = outside, .text = "x" }}, &.{}, false));
    _ = try r.write("solo/m.rs", "fn main() {}");
    var cwds: std.ArrayList([]const u8) = .empty;
    for (try r.p.received("")) |v| if (v.object.get("event")) |e| if (std.mem.eql(u8, e.string, "start")) try cwds.append(a, v.object.get("cwd").?.string);
    try testing.expectEqual(@as(usize, 2), cwds.items.len);
    try testing.expectEqualStrings(try r.p.path("proj/ws"), cwds.items[0]);
    try testing.expectEqualStrings(try r.p.path("proj/solo"), cwds.items[1]);
    const inits = try r.p.received("initialize");
    try testing.expectEqualStrings(try r.p.path("proj/ws"), inits[0].object.get("params").?.object.get("rootPath").?.string);
}

test "M4a R15, R21: a gone path is closed and its errors are dropped" {
    const r = try Run.create();
    defer r.deinit();
    r.start(try r.fake(script("")), true, .{});
    const a_path = try r.p.path("proj/a.zig");
    _ = try r.write("a.zig", "bad");
    const b = try r.p.file("proj/b.zig", "fine");
    // A move of a.zig to b.zig with fine text: a.zig's errors are not "other files".
    try testing.expectEqualStrings("", try r.call(&.{.{ .abs = b, .text = "fine" }}, &.{a_path}, true));
    const closes = try r.p.received("textDocument/didClose");
    try testing.expectEqual(@as(usize, 1), closes.len);
    try testing.expect(std.mem.endsWith(u8, closes[0].object.get("params").?.object.get("textDocument").?.object.get("uri").?.string, "/proj/a.zig"));
}

test "M4a R17: a crash and a missing program: one warning each, the text unchanged, no second start" {
    {
        const r = try Run.create();
        defer r.deinit();
        r.start(try r.fake(script(",\"exit_after\":3")), true, .{});
        try testing.expectEqualStrings("", try r.write("a.zig", "bad"));
        try io.sleep(.fromMilliseconds(600), .awake); // the reader reports the exit
        const lines = try r.events();
        try testing.expectEqual(@as(usize, 1), lines.len);
        try testing.expectEqualStrings("language server fake stopped: it exited with code 3; edits go on without its diagnostics until cx restarts", lines[0]);
        try testing.expectEqualStrings("", try r.write("b.zig", "bad"));
        try testing.expectEqual(@as(usize, 1), (try r.starts()).len);
        try testing.expectEqual(@as(usize, 0), (try r.events()).len);
    }
    {
        const r = try Run.create();
        defer r.deinit();
        const argv: []const []const u8 = &.{"/nonexistent/cx-fake-lsp"};
        const listed = [_]servers.Listed{.{ .server = .{ .name = "fake", .command = argv, .extensions = &.{".zig"} }, .argv = argv, .line = "LSP fake" }};
        r.start(&listed, true, .{});
        try testing.expectEqualStrings("", try r.write("a.zig", "bad"));
        try testing.expectEqualStrings("", try r.write("b.zig", "bad"));
        const lines = try r.events();
        try testing.expectEqual(@as(usize, 1), lines.len);
        try testing.expect(std.mem.startsWith(u8, lines[0], "language server fake could not start: it could not be run ("));
        try testing.expect(std.mem.endsWith(u8, lines[0], "); edits go on without its diagnostics until cx restarts"));
    }
}

// The fake as a built-in-like server for `.zig` whose root is the nearest `m.txt`.
fn rooted(r: *Run, script_text: []const u8) ![]const servers.Listed {
    return r.server(script_text, .{ .name = "fake", .command = &.{}, .extensions = &.{".zig"}, .markers = &.{"m.txt"}, .builtin = true });
}

/// The pid of the server started in `proj/<root>`.
fn pidIn(r: *Run, root: []const u8) !std.posix.pid_t {
    const want = try r.p.path(try std.fs.path.join(r.p.arena.allocator(), &.{ "proj", root }));
    var pid: ?std.posix.pid_t = null;
    for (try r.p.received("")) |v| if (v.object.get("event")) |e| if (std.mem.eql(u8, e.string, "start") and std.mem.eql(u8, v.object.get("cwd").?.string, want)) {
        pid = @intCast(v.object.get("pid").?.integer);
    };
    return pid orelse error.NotStarted;
}

fn roots(r: *Run, n: usize) !void {
    var buf: [32]u8 = undefined;
    for (1..n + 1) |i| _ = try r.p.file(try std.fmt.bufPrint(&buf, "proj/r{d}/m.txt", .{i}), "");
}

test "M4a R16: a fifth root shuts down the least recently given idle server, then starts" {
    const r = try Run.create();
    defer r.deinit();
    try roots(r, 5);
    r.start(try rooted(r, "{\"log\":\"LOG\"}"), true, .{});
    for ([_][]const u8{ "r1/a.zig", "r2/a.zig", "r3/a.zig", "r4/a.zig", "r1/b.zig" }) |f| _ = try r.write(f, "x");
    try testing.expectEqual(@as(usize, 4), (try r.starts()).len);
    _ = try r.write("r5/a.zig", "x");
    try testing.expectEqual(@as(usize, 5), (try r.starts()).len);
    try testing.expect(try rig.groupGone(try pidIn(r, "r2"), 1500));
    try testing.expect(!try rig.groupGone(try pidIn(r, "r1"), 50));
    try testing.expect(!try rig.groupGone(try pidIn(r, "r5"), 50));
    try testing.expectEqual(@as(usize, 0), (try r.events()).len);
}

test "M4a R16: with four waits in progress, a fifth root gets no diagnostics at once" {
    const r = try Run.create();
    defer r.deinit();
    try roots(r, 5);
    r.start(try rooted(r, "{\"log\":\"LOG\",\"rules\":[{\"contains\":\"slow\",\"delay_ms\":1500}]}"), true, .{});
    var waits: [4]Pending = undefined;
    var futures: [4]std.Io.Future(error{ OutOfMemory, Canceled }![]const u8) = undefined;
    var buf: [32]u8 = undefined;
    for (&waits, &futures, 1..) |*p, *f, i| {
        p.* = .{ .r = r, .arena = .init(gpa) };
        p.files[0] = .{ .abs = try r.p.file(try std.fmt.bufPrint(&buf, "proj/r{d}/a.zig", .{i}), "slow"), .text = "slow" };
        f.* = try io.concurrent(Pending.run, .{p});
    }
    defer for (&waits) |*p| p.arena.deinit();
    _ = try r.p.waitLog("\"slow\"", 2000);
    while ((try r.p.received("textDocument/didOpen")).len < 4) try io.sleep(.fromMilliseconds(10), .awake);
    const t0 = rig.nowMs();
    try testing.expectEqualStrings("", try r.write("r5/a.zig", "slow"));
    try testing.expect(rig.nowMs() - t0 < 200);
    for (&futures) |*f| try testing.expect(std.mem.indexOf(u8, try f.await(io), "<diagnostics file=") != null);
    try testing.expectEqual(@as(usize, 4), (try r.starts()).len);
}

test "M4a R17: a broken server frees its place without stopping the others" {
    const r = try Run.create();
    defer r.deinit();
    const a = r.p.arena.allocator();
    try roots(r, 5);
    const good = (try rooted(r, "{\"log\":\"LOG\"}"))[0];
    const crash_argv = try r.p.argv("crash.json", "{\"log\":\"LOG\",\"exit_after\":3}");
    const listed = try a.dupe(servers.Listed, &.{ good, .{ .server = .{ .name = "crash", .command = crash_argv, .extensions = &.{".rs"} }, .argv = crash_argv, .line = "LSP crash" } });
    r.start(listed, true, .{});
    for ([_][]const u8{ "r1/a.zig", "r2/a.zig", "r3/a.zig", "r4/x.rs" }) |f| _ = try r.write(f, "x");
    while ((try r.events()).len == 0) try io.sleep(.fromMilliseconds(10), .awake);
    try io.sleep(.fromMilliseconds(200), .awake); // the broken place's shutdown ends
    _ = try r.write("r5/a.zig", "x");
    try testing.expectEqual(@as(usize, 5), (try r.starts()).len);
    for ([_][]const u8{ "r1", "r2", "r3", "r5" }) |root| try testing.expect(!try rig.groupGone(try pidIn(r, root), 50));
}

test "M4a R11: Don't trust stops every server at once and quietly; Trust starts them again on the next edit" {
    const r = try Run.create();
    defer r.deinit();
    try roots(r, 2);
    r.start(try rooted(r, "{\"log\":\"LOG\"}"), true, .{});
    _ = try r.write("r1/a.zig", "x");
    _ = try r.write("r2/a.zig", "x");
    const p1 = try pidIn(r, "r1");
    const p2 = try pidIn(r, "r2");
    r.m.?.setTrusted(false);
    try testing.expect(try rig.groupGone(p1, 1500));
    try testing.expect(try rig.groupGone(p2, 1500));
    try testing.expectEqual(@as(usize, 0), (try r.events()).len);
    r.m.?.setTrusted(true);
    _ = try r.write("r1/a.zig", "x");
    try testing.expectEqual(@as(usize, 3), (try r.starts()).len);
}

test "M4a R20: shutdown ends every server at once, in about 1 s for servers that ignore it" {
    const r = try Run.create();
    defer r.deinit();
    try roots(r, 3);
    r.start(try rooted(r, "{\"log\":\"LOG\",\"ignore_shutdown\":true,\"linger_ms\":30000}"), true, .{});
    for ([_][]const u8{ "r1/a.zig", "r2/a.zig", "r3/a.zig" }) |f| _ = try r.write(f, "x");
    const pids = try r.starts();
    try testing.expectEqual(@as(usize, 3), pids.len);
    const t0 = rig.nowMs();
    r.m.?.shutdown();
    const took = rig.nowMs() - t0;
    try testing.expect(took >= 900 and took < 1500);
    for (pids) |pid| try testing.expect(try rig.groupGone(pid, 200));
    try testing.expectEqualStrings("", try r.write("r1/b.zig", "x")); // closed: nothing starts
    try testing.expectEqual(@as(usize, 3), (try r.starts()).len);
}

test "M4a R18: a server that stops reading cannot hold an edit past the deadline" {
    const r = try Run.create();
    defer r.deinit();
    const a = r.p.arena.allocator();
    // The fake reads nothing after `initialized`: the 4 MiB `didOpen` fills the pipe.
    r.start(try r.fake("{\"log\":\"LOG\",\"stall\":true}"), true, .{});
    const big = try a.alloc(u8, 4 << 20);
    @memset(big, 'x');
    const t0 = rig.nowMs();
    try testing.expectEqualStrings("", try r.write("big.zig", big));
    try testing.expect(rig.nowMs() - t0 < 3500);
    const lines = try r.events();
    try testing.expectEqual(@as(usize, 1), lines.len);
    try testing.expectEqualStrings("language server fake stopped: it did not read its input before the deadline; edits go on without its diagnostics until cx restarts", lines[0]);
}

const Held = struct { id: u32, c: *@import("client.zig").Client };

/// Takes a call's reference to the one place, as `Call.use` does; `Manager.letGo` lets go of
/// it, as `Call.release` does.
fn hold(m: *Manager) ?Held {
    m.mutex.lockUncancelable(io);
    defer m.mutex.unlock(io);
    for (&m.slots) |*s| if (s.*) |*slot| {
        slot.refs += 1;
        return .{ .id = slot.id, .c = slot.client.? };
    };
    return null;
}

fn places(m: *Manager) usize {
    m.mutex.lockUncancelable(io);
    defer m.mutex.unlock(io);
    var n: usize = 0;
    for (m.slots) |s| n += @intFromBool(s != null);
    return n;
}

fn shutdownTask(m: *Manager) void {
    m.shutdown();
}

test "M4a R11, R20: a server a call still uses ends at once, and is freed only after the call lets go or 1.5 s pass" {
    const r = try Run.create();
    defer r.deinit();
    r.start(try r.fake("{\"log\":\"LOG\",\"rules\":[{\"contains\":\"slow\",\"delay_ms\":1500}]}"), true, .{});
    _ = try r.write("warm.zig", "fine");
    const m = &r.m.?;
    // A call in its wait while Don't trust ends the server: it returns, nothing is freed under it.
    var p: Pending = .{ .r = r, .arena = .init(gpa) };
    defer p.arena.deinit();
    p.files[0] = .{ .abs = try r.p.file("proj/a.zig", "slow"), .text = "slow" };
    var f = try io.concurrent(Pending.run, .{&p});
    _ = try r.p.waitLog("\"slow\"", 2000);
    m.setTrusted(false);
    try testing.expectEqualStrings("", try f.await(io));
    try testing.expect(try rig.groupGone((try r.starts())[0], 1500));
    // A reference held past the server's end keeps its place and client until it is let go.
    m.setTrusted(true);
    _ = try r.write("b.zig", "fine");
    const h = hold(m).?;
    m.setTrusted(false);
    try testing.expect(try rig.groupGone((try r.starts())[1], 1500));
    try io.sleep(.fromMilliseconds(100), .awake);
    try testing.expectEqual(@as(usize, 1), places(m));
    try testing.expectEqual(.stopped, h.c.stateNow()); // still valid memory
    m.letGo(h.id);
    var t0 = rig.nowMs();
    while (places(m) > 0 and rig.nowMs() - t0 < 1000) try io.sleep(.fromMilliseconds(10), .awake);
    try testing.expectEqual(@as(usize, 0), places(m));
    // A reference held past 1.5 s (a stuck send, a wait for another server): the place frees;
    // the client is left to the call, and freed when it lets go (else std.testing.allocator
    // reports the leak).
    m.setTrusted(true);
    _ = try r.write("c.zig", "fine");
    const h2 = hold(m).?;
    t0 = rig.nowMs();
    m.setTrusted(false);
    while (places(m) > 0 and rig.nowMs() - t0 < 2500) try io.sleep(.fromMilliseconds(10), .awake);
    try testing.expectEqual(@as(usize, 0), places(m));
    try testing.expect(rig.nowMs() - t0 >= manager.release_wait_ms - 100);
    try testing.expectEqual(.stopped, h2.c.stateNow());
    m.letGo(h2.id);
    // The same for shutdown: it returns within about 1.5 s, the call still holding its client.
    m.setTrusted(true);
    _ = try r.write("d.zig", "fine");
    const h3 = hold(m).?;
    t0 = rig.nowMs();
    var s = try io.concurrent(shutdownTask, .{m});
    try testing.expect(try rig.groupGone((try r.starts())[3], 1500));
    s.await(io);
    const took = rig.nowMs() - t0;
    // At least the release wait; the upper bound has room for a loaded machine.
    try testing.expect(took >= 1400 and took < 3500);
    try testing.expectEqual(@as(usize, 0), places(m));
    try testing.expectEqual(.stopped, h3.c.stateNow());
    m.letGo(h3.id);
}

test "M4a R18, R21: a call whose deadline has passed sends nothing; the server stays ready" {
    const r = try Run.create();
    defer r.deinit();
    r.start(try r.fake(script("")), true, .{});
    _ = try r.write("a.zig", "fine"); // started, ready, a.zig open
    const m = &r.m.?;
    m.opts.deadline_ms = -1;
    try testing.expectEqualStrings("", try r.write("a.zig", "bad"));
    try testing.expectEqualStrings("", try r.call(&.{}, &.{try r.p.path("proj/a.zig")}, true));
    // A few of the watch's 50 ms rounds: nothing it could end.
    try io.sleep(.fromMilliseconds(200), .awake);
    try testing.expectEqual(@as(usize, 0), (try r.p.received("textDocument/didChange")).len);
    try testing.expectEqual(@as(usize, 0), (try r.p.received("textDocument/didClose")).len);
    try testing.expectEqual(@as(usize, 0), (try r.events()).len);
    m.opts.deadline_ms = manager.deadline_ms;
    try testing.expectEqualStrings("\n\nLSP errors detected in this file, please fix:\n" ++ comptime blockOf("a.zig"), try r.write("a.zig", "bad"));
    try testing.expectEqual(@as(usize, 1), (try r.starts()).len);
}

test "M4a R17: out of memory while a server starts loses only the diagnostics: not broken, no warning" {
    const r = try Run.create();
    defer r.deinit();
    // The place's root (allocation 0), then the client's first allocation fails.
    var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = 1 });
    r.m = Manager.init(failing.allocator(), io, &r.env, try r.fake(script("")), true, .{});
    defer {
        r.m.?.deinit();
        r.m = null;
    }
    try testing.expectEqualStrings("", try r.write("a.zig", "bad"));
    try testing.expect(failing.has_induced_failure);
    try testing.expectEqual(@as(usize, 0), places(&r.m.?));
    try testing.expect(!r.m.?.broken.isSet(0));
    try testing.expectEqual(@as(usize, 0), (try r.events()).len);
    try testing.expectEqual(@as(usize, 0), (try r.starts()).len);
}

test "C1 R33: a call that holds a client past release_wait_ms makes leaked() true after shutdown; none does not" {
    {
        const r = try Run.create();
        defer r.deinit();
        r.start(try r.fake("{\"log\":\"LOG\"}"), true, .{});
        _ = try r.write("a.zig", "fine");
        r.m.?.shutdown();
        try testing.expect(!r.m.?.leaked());
    }
    const r = try Run.create();
    defer r.deinit();
    r.start(try r.fake("{\"log\":\"LOG\"}"), true, .{});
    _ = try r.write("a.zig", "fine");
    const m = &r.m.?;
    const h = hold(m).?;
    try testing.expect(!m.leaked());
    m.shutdown();
    try testing.expect(m.leaked());
    try testing.expectEqual(.stopped, h.c.stateNow()); // still valid memory
    m.letGo(h.id);
}

test "C1 R33: with every orphan place taken, a client left to its call makes leaked() true" {
    const r = try Run.create();
    defer r.deinit();
    r.start(try r.fake("{\"log\":\"LOG\"}"), true, .{});
    _ = try r.write("a.zig", "fine");
    const m = &r.m.?;
    const h = hold(m).?;
    // Every orphan place taken, by ids no place has: `orphanLocked` finds no room.
    {
        m.mutex.lockUncancelable(io);
        defer m.mutex.unlock(io);
        for (&m.orphans, 0..) |*o, i| o.* = .{ .id = 1000 + @as(u32, @intCast(i)), .client = h.c, .refs = 1 };
    }
    try testing.expect(!m.leaked());
    const t0 = rig.nowMs();
    m.setTrusted(false);
    while (places(m) > 0 and rig.nowMs() - t0 < 2500) try io.sleep(.fromMilliseconds(10), .awake);
    try testing.expectEqual(@as(usize, 0), places(m));
    try testing.expect(m.leaked());
    // The test's own cleanup: the stand-ins go, and the client left for good is freed here.
    {
        m.mutex.lockUncancelable(io);
        defer m.mutex.unlock(io);
        for (&m.orphans) |*o| o.* = null;
    }
    m.letGo(h.id); // no place and no orphan has the id: nothing
    h.c.destroy();
}
