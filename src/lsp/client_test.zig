//! Tests of `client.zig` against the fake language server (`tests/fake_lsp/fake_lsp.zig`).
const std = @import("std");
const client = @import("client.zig");
const frame = @import("frame.zig");
const rig = @import("test_rig.zig");
const build_options = @import("build_options");

const testing = std.testing;
const io = rig.io;
const gpa = rig.gpa;
const Client = client.Client;

const Run = struct {
    p: rig.Place,
    got: rig.Got = .{},
    env: std.process.Environ.Map,
    seq: std.atomic.Value(u64) = .init(0),
    c: ?*Client = null,

    fn init() !*Run {
        const r = try gpa.create(Run);
        r.* = .{ .p = try rig.Place.init(), .env = .init(gpa) };
        try r.env.put("KEEP", "kept");
        return r;
    }

    /// Starts the fake with `script` in `root` (made under the temp folder).
    fn start(r: *Run, script: []const u8, root: []const u8, init_ms: i64) !*Client {
        try r.p.tmp.dir.createDirPath(io, root);
        r.c = try Client.start(gpa, io, .{
            .id = 7,
            .name = "fake",
            .argv = try r.p.argv("script.json", script),
            .root = try r.p.path(root),
            .env = &r.env,
            .seq = &r.seq,
            .sink = r.got.sink(),
            .init_timeout_ms = init_ms,
        });
        return r.c.?;
    }

    fn deinit(r: *Run) void {
        if (r.c) |c| c.destroy();
        r.got.deinit();
        r.env.deinit();
        r.p.deinit();
        gpa.destroy(r);
    }
};

fn waitState(c: *Client, ms: i64) !client.State {
    const until = rig.nowMs() + ms;
    while (rig.nowMs() < until) : (try io.sleep(.fromMilliseconds(5), .awake)) {
        const s = c.stateNow();
        if (s != .starting) return s;
    }
    return .starting;
}

fn waitFresh(c: *Client, path: []const u8, sent: @import("docs.zig").Sent, ms: i64) !void {
    const until = rig.nowMs() + ms;
    while (!c.fresh(path, sent)) {
        if (rig.nowMs() > until) return error.Timeout;
        try io.sleep(.fromMilliseconds(5), .awake);
    }
}

fn str(v: std.json.Value, comptime keys: []const []const u8) []const u8 {
    var x = v;
    inline for (keys) |k| x = x.object.get(k).?;
    return x.string;
}

fn int(v: std.json.Value, comptime keys: []const []const u8) i64 {
    var x = v;
    inline for (keys) |k| x = x.object.get(k).?;
    return x.integer;
}

test "M4a R12, R13: the server runs in its root with AI_AGENT=cx, gets cx's initialize, then initialized" {
    const r = try Run.init();
    defer r.deinit();
    const a = r.p.arena.allocator();
    const c = try r.start("{\"log\":\"LOG\"}", "my proj", 5000);
    try testing.expectEqual(client.State.ready, try waitState(c, 5000));
    _ = try r.p.waitLog("\"initialized\"", 2000);
    const root = try r.p.path("my proj");
    const start = (try r.p.received(""))[0];
    try testing.expectEqualStrings("start", str(start, &.{"event"}));
    try testing.expectEqualStrings(root, str(start, &.{"cwd"}));
    try testing.expectEqualStrings("cx", str(start, &.{"ai_agent"}));
    const init_ = (try r.p.received("initialize"))[0];
    try testing.expectEqual(@as(i64, 1), int(init_, &.{"id"}));
    try testing.expectEqual(@as(i64, std.posix.system.getpid()), int(init_, &.{ "params", "processId" }));
    try testing.expectEqualStrings("cx", str(init_, &.{ "params", "clientInfo", "name" }));
    try testing.expectEqualStrings(build_options.version, str(init_, &.{ "params", "clientInfo", "version" }));
    const uri = try frame.fileUri(a, root);
    try testing.expectEqualStrings(uri, str(init_, &.{ "params", "rootUri" }));
    try testing.expectEqualStrings(root, str(init_, &.{ "params", "rootPath" }));
    const folder = init_.object.get("params").?.object.get("workspaceFolders").?.array.items[0];
    try testing.expectEqualStrings(uri, str(folder, &.{"uri"}));
    try testing.expectEqualStrings("my proj", str(folder, &.{"name"}));
    try testing.expectEqualStrings(
        "{\"textDocument\":{\"synchronization\":{\"didSave\":true},\"publishDiagnostics\":{\"versionSupport\":true}},\"workspace\":{\"configuration\":true,\"workspaceFolders\":true},\"window\":{\"workDoneProgress\":false}}",
        try std.json.Stringify.valueAlloc(a, init_.object.get("params").?.object.get("capabilities").?, .{}),
    );
    const done = (try r.p.received("initialized"))[0];
    try testing.expectEqualStrings("{}", try std.json.Stringify.valueAlloc(a, done.object.get("params").?, .{}));
    try testing.expect(done.object.get("id") == null);
    try testing.expectEqual(@as(usize, 0), r.got.count());
}

test "M4a R13: each request from the server gets its answer" {
    const r = try Run.init();
    defer r.deinit();
    const a = r.p.arena.allocator();
    const c = try r.start("{\"log\":\"LOG\",\"server_requests\":true}", "root", 5000);
    try testing.expectEqual(client.State.ready, try waitState(c, 5000));
    _ = try r.p.waitLog("\"s-5\"", 2000);
    var answers: [5][]const u8 = .{ "", "", "", "", "" };
    for (try r.p.received("")) |v| {
        const id = v.object.get("id") orelse continue;
        if (id != .string or v.object.get("method") != null) continue;
        const i = id.string[2] - '1';
        answers[i] = try std.json.Stringify.valueAlloc(a, v.object.get("result") orelse v.object.get("error").?, .{});
    }
    try testing.expectEqualStrings("[null,null]", answers[0]);
    const uri = try frame.fileUri(a, try r.p.path("root"));
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "[{{\"uri\":\"{s}\",\"name\":\"root\"}}]", .{uri}), answers[1]);
    try testing.expectEqualStrings("null", answers[2]);
    try testing.expectEqualStrings("null", answers[3]);
    try testing.expect(std.mem.indexOf(u8, answers[4], "-32601") != null);
}

test "M4a R13: the reader keeps draining stdout while a giver holds the write lock; the writer task sends what it queued" {
    const r = try Run.init();
    defer r.deinit();
    // 300 pushes of over 1 KiB: well past a 64 KiB pipe, written before the server reads again.
    const c = try r.start("{\"log\":\"LOG\",\"init_pushes\":300,\"init_delay_ms\":300}", "root", 5000);
    // As a giver stuck mid-write would.
    try c.write_mutex.lock(io);
    var held = true;
    defer if (held) c.write_mutex.unlock(io);
    try testing.expectEqual(client.State.ready, try waitState(c, 5000));
    const until = rig.nowMs() + 5000;
    while (true) {
        const reads = read: {
            c.mutex.lockUncancelable(io);
            defer c.mutex.unlock(io);
            break :read c.reads;
        };
        if (reads == 300) break;
        if (rig.nowMs() > until) return error.ReaderStalled;
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    try testing.expect(std.mem.indexOf(u8, try r.p.log(), "\"initialized\"") == null);
    // A plain unlock: the writer task, not the test, sends `initialized`.
    held = false;
    c.write_mutex.unlock(io);
    _ = try r.p.waitLog("\"initialized\"", 2000);
    try testing.expectEqual(@as(usize, 0), r.got.count());
}

test "M4a R13: the reader never waits for the write lock: initialized and answers wait in the outbox" {
    const r = try Run.init();
    defer r.deinit();
    const c = try r.start("{\"log\":\"LOG\",\"server_requests\":true,\"init_delay_ms\":300}", "root", 5000);
    // A sender holds the lock (as one stuck on a full pipe would) while the server answers.
    try c.write_mutex.lock(io);
    var held = true;
    defer if (held) c.unlockWrite();
    try testing.expectEqual(client.State.ready, try waitState(c, 5000));
    try io.sleep(.fromMilliseconds(200), .awake);
    try testing.expect(std.mem.indexOf(u8, try r.p.log(), "\"initialized\"") == null);
    try testing.expectEqual(@as(usize, 1), c.outbox.items.len);
    held = false;
    c.unlockWrite();
    _ = try r.p.waitLog("\"initialized\"", 2000);
    // The server's requests come after `initialized`, with the lock free: answered at once.
    _ = try r.p.waitLog("\"s-5\"", 2000);
    try testing.expectEqual(@as(usize, 0), c.outbox.items.len);
    try testing.expectEqual(@as(usize, 0), r.got.count());
}

test "M4a R15: didOpen v1 with its language id, didChange v2 with the whole text, didSave after each, didClose when gone" {
    const r = try Run.init();
    defer r.deinit();
    const a = r.p.arena.allocator();
    const c = try r.start("{\"log\":\"LOG\"}", "root", 5000);
    try testing.expectEqual(client.State.ready, try waitState(c, 5000));
    const path = try r.p.path("root/src/a b.zig");
    const deadline = rig.nowMs() + 3000;
    const one = (try c.give(a, path, "const x = 1;\n", "zig", deadline)).?;
    try testing.expectEqual(@as(i64, 1), one.version);
    const two = (try c.give(a, path, "const x = 2;\n", "zig", deadline)).?;
    try testing.expectEqual(@as(i64, 2), two.version);
    try c.close(a, path, deadline);
    try c.close(a, path, deadline); // not open: nothing sent
    _ = try r.p.waitLog("didClose", 2000);
    var methods: std.ArrayList([]const u8) = .empty;
    for (try r.p.received("")) |v| if (v.object.get("method")) |m| try methods.append(a, m.string);
    const want = [_][]const u8{ "initialize", "initialized", "textDocument/didOpen", "textDocument/didSave", "textDocument/didChange", "textDocument/didSave", "textDocument/didClose" };
    try testing.expectEqual(want.len, methods.items.len);
    for (want, methods.items) |w, m| try testing.expectEqualStrings(w, m);
    const uri = try frame.fileUri(a, path);
    try testing.expect(std.mem.indexOf(u8, uri, "a%20b.zig") != null);
    const open = (try r.p.received("textDocument/didOpen"))[0];
    try testing.expectEqualStrings(uri, str(open, &.{ "params", "textDocument", "uri" }));
    try testing.expectEqualStrings("zig", str(open, &.{ "params", "textDocument", "languageId" }));
    try testing.expectEqual(@as(i64, 1), int(open, &.{ "params", "textDocument", "version" }));
    try testing.expectEqualStrings("const x = 1;\n", str(open, &.{ "params", "textDocument", "text" }));
    const change = (try r.p.received("textDocument/didChange"))[0];
    try testing.expectEqual(@as(i64, 2), int(change, &.{ "params", "textDocument", "version" }));
    const changes = change.object.get("params").?.object.get("contentChanges").?.array.items;
    try testing.expectEqual(@as(usize, 1), changes.len);
    try testing.expectEqualStrings("const x = 2;\n", str(changes[0], &.{"text"}));
    try testing.expect(changes[0].object.get("range") == null);
    const save = (try r.p.received("textDocument/didSave"))[0];
    try testing.expectEqualStrings(uri, str(save, &.{ "params", "textDocument", "uri" }));
    try testing.expect(save.object.get("params").?.object.get("text") == null);
    try testing.expectEqualStrings(uri, str((try r.p.received("textDocument/didClose"))[0], &.{ "params", "textDocument", "uri" }));
}

test "M4a R15: before a 257th open file, the one given least recently is closed" {
    const r = try Run.init();
    defer r.deinit();
    const a = r.p.arena.allocator();
    const c = try r.start("{\"log\":\"LOG\",\"quiet\":true}", "root", 5000);
    try testing.expectEqual(client.State.ready, try waitState(c, 5000));
    const deadline = rig.nowMs() + 10_000;
    for (0..256) |i| _ = (try c.give(a, try r.p.path(try std.fmt.allocPrint(a, "root/f{d}.zig", .{i})), "x", "zig", deadline)).?;
    _ = (try c.give(a, try r.p.path("root/f0.zig"), "y", "zig", deadline)).?;
    _ = (try c.give(a, try r.p.path("root/new.zig"), "z", "zig", deadline)).?;
    _ = try r.p.waitLog("new.zig", 3000);
    const closed = try r.p.received("textDocument/didClose");
    try testing.expectEqual(@as(usize, 1), closed.len);
    try testing.expect(std.mem.endsWith(u8, str(closed[0], &.{ "params", "textDocument", "uri" }), "/root/f1.zig"));
    try testing.expectEqual(@as(usize, 257), (try r.p.received("textDocument/didOpen")).len);
}

test "M4a R22, R23: a push lands in the book, fresh by its version or by when it was read" {
    const r = try Run.init();
    defer r.deinit();
    const a = r.p.arena.allocator();
    const c = try r.start(
        \\{"log":"LOG","rules":[{"contains":"bad","message":"expected type 'u32'","line":0,"character":15},
        \\  {"contains":"plain","message":"no version","versioned":false},
        \\  {"contains":"stale","message":"old","version_offset":-1}]}
    , "root", 5000);
    try testing.expectEqual(client.State.ready, try waitState(c, 5000));
    const path = try r.p.path("root/bad.zig");
    const deadline = rig.nowMs() + 3000;
    const sent = (try c.give(a, path, "const bad = 1;", "zig", deadline)).?;
    try waitFresh(c, path, sent, 2000);
    const mine = (try c.copyOf(a, try r.p.path("root"), path)).?;
    try testing.expectEqualStrings("bad.zig", mine.path);
    try testing.expectEqual(@as(usize, 1), mine.count);
    try testing.expectEqual(@as(u32, 15), mine.errors[0].character);
    try testing.expectEqualStrings("expected type 'u32'", mine.errors[0].message);
    try testing.expect(c.lastPushMs() > 0);
    const plain = (try c.give(a, path, "plain", "zig", deadline)).?;
    try waitFresh(c, path, plain, 2000);
    const stale = (try c.give(a, path, "stale", "zig", deadline)).?;
    _ = try r.p.waitLog("\"stale\"", 2000);
    try io.sleep(.fromMilliseconds(200), .awake);
    try testing.expect(!c.fresh(path, stale));
    try testing.expectEqual(@as(u64, 3), r.seq.load(.acquire));
}

test "M4a R22: a push without version read while give's write is still blocked counts as fresh" {
    const r = try Run.init();
    defer r.deinit();
    const a = r.p.arena.allocator();
    const path = try r.p.path("root/early.zig");
    // The fake pushes for `path` once it has read the didOpen's header, before its 4 MiB body:
    // the push is out before `give`'s write can return.
    const c = try r.start(try std.fmt.allocPrint(a, "{{\"log\":\"LOG\",\"quiet\":true,\"early_push\":\"{s}\"}}", .{path}), "root", 5000);
    try testing.expectEqual(client.State.ready, try waitState(c, 5000));
    const big = try a.alloc(u8, 4 << 20);
    @memset(big, 'x');
    const sent = (try c.give(a, path, big, "zig", rig.nowMs() + 5000)).?;
    try waitFresh(c, path, sent, 2000);
    const mine = (try c.copyOf(a, try r.p.path("root"), path)).?;
    try testing.expectEqualStrings("early", mine.errors[0].message);
    try testing.expectEqual(@as(usize, 0), r.got.count());
}

test "M4a R14, R15: a file over 16 MiB, or not UTF-8, is not given; the server stays ready" {
    const r = try Run.init();
    defer r.deinit();
    const a = r.p.arena.allocator();
    const c = try r.start("{\"log\":\"LOG\",\"quiet\":true}", "root", 5000);
    try testing.expectEqual(client.State.ready, try waitState(c, 5000));
    const path = try r.p.path("root/big.zig");
    const big = try a.alloc(u8, frame.max_body_bytes);
    @memset(big, 'x');
    const deadline = rig.nowMs() + 3000;
    try testing.expectEqual(@as(?@import("docs.zig").Sent, null), try c.give(a, path, big, "zig", deadline));
    try testing.expectEqual(client.State.ready, c.stateNow());
    const after = (try c.give(a, path, "small", "zig", deadline)).?;
    try testing.expectEqual(@as(i64, 1), after.version); // forgotten: opened again
    _ = try r.p.waitLog("small", 2000);
    try testing.expectEqual(@as(?@import("docs.zig").Sent, null), try c.give(a, path, "bad \xff byte", "zig", deadline));
    try testing.expectEqual(client.State.ready, c.stateNow());
    try testing.expectEqual(@as(usize, 0), r.got.count());
}

test "M4a R17: each failure breaks the server with one warning" {
    const cases = [_]struct { script: []const u8, kind: []const u8, give: bool = false }{
        .{ .script = "{\"init_error\":true}", .kind = "could not start: it answered initialize with an error: no workspace here" },
        .{ .script = "{\"exit_after\":1}", .kind = "could not start: it exited with code 3" },
        .{ .script = "{\"exit_after\":3}", .kind = "stopped: it exited with code 3", .give = true },
        .{ .script = "{\"garbage\":\"header\"}", .kind = "sent output cx cannot read: a header line without a colon", .give = true },
        .{ .script = "{\"garbage\":\"length\"}", .kind = "sent output cx cannot read: a Content-Length that is not a number from 1 to 16 MiB", .give = true },
        .{ .script = "{\"garbage\":\"body\"}", .kind = "sent output cx cannot read: a body that is not a JSON-RPC message", .give = true },
    };
    for (cases) |case| {
        errdefer std.debug.print("case {s}\n", .{case.script});
        const r = try Run.init();
        defer r.deinit();
        const a = r.p.arena.allocator();
        const c = try r.start(case.script, "root", 5000);
        if (case.give) {
            try testing.expectEqual(client.State.ready, try waitState(c, 5000));
            _ = try c.give(a, try r.p.path("root/a.zig"), "x", "zig", rig.nowMs() + 3000);
        }
        const line = try r.got.first(a, 3000);
        try testing.expectEqualStrings(try std.fmt.allocPrint(a, "language server fake {s}; edits go on without its diagnostics until cx restarts", .{case.kind}), line);
        try testing.expectEqual(client.State.broken, c.stateNow());
        try testing.expectEqual(@as(?@import("docs.zig").Sent, null), try c.give(a, try r.p.path("root/b.zig"), "x", "zig", rig.nowMs() + 3000));
        const pid = c.pid();
        c.shutdown();
        try testing.expect(try rig.groupGone(pid, 1000));
        try testing.expectEqual(@as(usize, 1), r.got.count());
    }
}

test "M4a R13, R17: no answer to initialize by the start limit" {
    const r = try Run.init();
    defer r.deinit();
    const a = r.p.arena.allocator();
    const c = try r.start("{\"log\":\"LOG\",\"mute\":true}", "root", 200);
    const t0 = rig.nowMs();
    const line = try r.got.first(a, 3000);
    try testing.expect(rig.nowMs() - t0 < 1000);
    try testing.expectEqualStrings("language server fake could not start: it did not answer initialize in time; edits go on without its diagnostics until cx restarts", line);
    try testing.expectEqual(client.State.broken, c.stateNow());
}

test "M4a R18: a write still blocked at its deadline breaks the server and ends its group" {
    const r = try Run.init();
    defer r.deinit();
    const a = r.p.arena.allocator();
    const c = try r.start("{\"log\":\"LOG\",\"stall\":true}", "root", 5000);
    try testing.expectEqual(client.State.ready, try waitState(c, 5000));
    const big = try a.alloc(u8, 4 << 20);
    @memset(big, 'x');
    const t0 = rig.nowMs();
    try testing.expectEqual(@as(?@import("docs.zig").Sent, null), try c.give(a, try r.p.path("root/a.zig"), big, "zig", t0 + 300));
    try testing.expect(rig.nowMs() - t0 < 1000);
    try testing.expectEqualStrings("language server fake stopped: it did not read its input before the deadline; edits go on without its diagnostics until cx restarts", try r.got.first(a, 1000));
    const pid = c.pid();
    c.shutdown();
    try testing.expect(try rig.groupGone(pid, 1000));
}

test "M4a R20: shutdown, then exit, then stdin closed; a server that ignores them is killed in about 1 s" {
    {
        const r = try Run.init();
        defer r.deinit();
        const c = try r.start("{\"log\":\"LOG\"}", "root", 5000);
        try testing.expectEqual(client.State.ready, try waitState(c, 5000));
        const t0 = rig.nowMs();
        c.shutdown();
        try testing.expect(rig.nowMs() - t0 < 400);
        try testing.expectEqual(client.State.stopped, c.stateNow());
        _ = try r.p.waitLog("\"exit\"", 1000);
        try testing.expectEqual(@as(usize, 1), (try r.p.received("shutdown")).len);
        try testing.expectEqual(@as(i64, 2), int((try r.p.received("shutdown"))[0], &.{"id"}));
        try testing.expectEqual(@as(usize, 0), r.got.count());
    }
    {
        const r = try Run.init();
        defer r.deinit();
        const c = try r.start("{\"log\":\"LOG\",\"ignore_shutdown\":true,\"linger_ms\":30000}", "root", 5000);
        try testing.expectEqual(client.State.ready, try waitState(c, 5000));
        const pid = c.pid();
        const t0 = rig.nowMs();
        c.shutdown();
        const took = rig.nowMs() - t0;
        try testing.expect(took >= 900 and took < 1500);
        try testing.expect(try rig.groupGone(pid, 500));
        var order: std.ArrayList([]const u8) = .empty;
        const a = r.p.arena.allocator();
        for (try r.p.received("")) |v| {
            if (v.object.get("method")) |m| try order.append(a, m.string);
            if (v.object.get("event")) |e| if (std.mem.eql(u8, e.string, "stdin_closed")) try order.append(a, "stdin_closed");
        }
        const tail = order.items[order.items.len - 3 ..];
        for ([_][]const u8{ "shutdown", "exit", "stdin_closed" }, tail) |w, got| try testing.expectEqualStrings(w, got);
    }
}

test "M4a R12: a command with a NUL in an argument, or that names . or .., is refused before any spawn" {
    const r = try Run.init();
    defer r.deinit();
    const a = r.p.arena.allocator();
    const fake = try rig.fakePath(a);
    const bad = [_][]const []const u8{
        &.{ fake, "script\x00.json" },
        &.{try std.mem.concat(a, u8, &.{ fake, "\x00x" })},
        &.{"."},
        &.{".."},
        &.{"/usr/bin/.."},
    };
    for (bad) |argv| try testing.expectError(error.BadCommand, Client.start(gpa, io, .{
        .id = 7,
        .name = "fake",
        .argv = argv,
        .root = r.p.base,
        .env = &r.env,
        .seq = &r.seq,
        .sink = r.got.sink(),
    }));
    try testing.expectEqual(@as(usize, 0), r.got.count());
}

/// Holds the write lock for `ms`, as the writer task flushing `initialized` or a giver mid-frame.
/// `since`: when the lock was taken (awake ms), for a test that measures from there.
fn holdWriteSince(c: *Client, held: *std.atomic.Value(bool), since: *std.atomic.Value(i64), ms: u32) void {
    c.write_mutex.lockUncancelable(io);
    since.store(rig.nowMs(), .release);
    held.store(true, .release);
    io.sleep(.fromMilliseconds(ms), .awake) catch {};
    c.unlockWrite();
}

fn holdWrite(c: *Client, held: *std.atomic.Value(bool), ms: u32) void {
    c.write_mutex.lockUncancelable(io);
    held.store(true, .release);
    io.sleep(.fromMilliseconds(ms), .awake) catch {};
    c.unlockWrite();
}

test "M4a R20: shutdown waits for a send in progress, then still asks politely" {
    const r = try Run.init();
    defer r.deinit();
    const c = try r.start("{\"log\":\"LOG\"}", "root", 5000);
    try testing.expectEqual(client.State.ready, try waitState(c, 5000));
    var held: std.atomic.Value(bool) = .init(false);
    var since: std.atomic.Value(i64) = .init(0);
    var holder = try io.concurrent(holdWriteSince, .{ c, &held, &since, 100 });
    defer holder.await(io);
    while (!held.load(.acquire)) try io.sleep(.fromMilliseconds(1), .awake);
    c.shutdown();
    // From when the holder took the lock: shutdown waited for its 100 ms, within the reply's
    // 500 ms budget (with room for the polite exit).
    const took = rig.nowMs() - since.load(.acquire);
    try testing.expect(took >= 100 and took < 1000);
    try testing.expectEqual(client.State.stopped, c.stateNow());
    _ = try r.p.waitLog("\"exit\"", 1000);
    try testing.expectEqual(@as(usize, 1), (try r.p.received("shutdown")).len);
    try testing.expectEqual(@as(usize, 0), r.got.count());
}

test "M4a R18: a give whose deadline passes while another send holds the write lock sends nothing and leaves the server ready" {
    const r = try Run.init();
    defer r.deinit();
    const a = r.p.arena.allocator();
    const c = try r.start("{\"log\":\"LOG\"}", "root", 5000);
    try testing.expectEqual(client.State.ready, try waitState(c, 5000));
    const path = try r.p.path("root/a.zig");
    _ = (try c.give(a, path, "one", "zig", rig.nowMs() + 3000)).?;
    var held: std.atomic.Value(bool) = .init(false);
    var holder = try io.concurrent(holdWrite, .{ c, &held, 300 });
    defer holder.await(io);
    while (!held.load(.acquire)) try io.sleep(.fromMilliseconds(1), .awake);
    // The lock comes free about 200 ms after this deadline.
    try testing.expectEqual(@as(?@import("docs.zig").Sent, null), try c.give(a, path, "two", "zig", rig.nowMs() + 100));
    c.close(a, path, rig.nowMs() - 1) catch unreachable;
    // A few of the watch's 50 ms rounds: nothing it could end.
    try io.sleep(.fromMilliseconds(200), .awake);
    try testing.expectEqual(client.State.ready, c.stateNow());
    try testing.expectEqual(@as(usize, 0), r.got.count());
    try testing.expectEqual(@as(usize, 0), (try r.p.received("textDocument/didChange")).len);
    try testing.expectEqual(@as(usize, 0), (try r.p.received("textDocument/didClose")).len);
    // The book still has the file open at version 1: the next give is didChange v2.
    _ = (try c.give(a, path, "three", "zig", rig.nowMs() + 3000)).?;
    _ = try r.p.waitLog("\"three\"", 2000);
    const change = (try r.p.received("textDocument/didChange"))[0];
    try testing.expectEqual(@as(i64, 2), int(change, &.{ "params", "textDocument", "version" }));
}

/// C1 R32: stands in for an eviction `didClose` that takes longer than the give's deadline.
fn sleepPastDeadline(c: *Client) void {
    _ = c;
    io.sleep(.fromMilliseconds(150), .awake) catch {};
}

test "C1 R32: a deadline that passes during the eviction's didClose sends nothing more, forgets the file and leaves the server ready" {
    const r = try Run.init();
    defer r.deinit();
    const a = r.p.arena.allocator();
    const c = try r.start("{\"log\":\"LOG\",\"quiet\":true}", "root", 5000);
    try testing.expectEqual(client.State.ready, try waitState(c, 5000));
    const far = rig.nowMs() + 10_000;
    for (0..256) |i| _ = (try c.give(a, try r.p.path(try std.fmt.allocPrint(a, "root/f{d}.zig", .{i})), "x", "zig", far)).?;
    // The 257th file evicts f0; the deadline passes while its `didClose` is under way.
    c.on_evicted = sleepPastDeadline;
    const new = try r.p.path("root/new.zig");
    try testing.expectEqual(@as(?@import("docs.zig").Sent, null), try c.give(a, new, "z", "zig", rig.nowMs() + 100));
    c.on_evicted = null;
    _ = try r.p.waitLog("didClose", 3000);
    // A few of the watch's 50 ms rounds: nothing it could end.
    try io.sleep(.fromMilliseconds(200), .awake);
    try testing.expectEqual(client.State.ready, c.stateNow());
    try testing.expectEqual(@as(usize, 0), r.got.count());
    try testing.expectEqual(@as(usize, 256), (try r.p.received("textDocument/didOpen")).len);
    const closed = try r.p.received("textDocument/didClose");
    try testing.expectEqual(@as(usize, 1), closed.len);
    try testing.expect(std.mem.endsWith(u8, str(closed[0], &.{ "params", "textDocument", "uri" }), "/root/f0.zig"));
    // The book no longer has new.zig: the next give opens it (version 1), with room to spare.
    const again = (try c.give(a, new, "z", "zig", rig.nowMs() + 3000)).?;
    try testing.expectEqual(@as(i64, 1), again.version);
    _ = try r.p.waitLog("new.zig", 3000);
    try testing.expectEqual(@as(usize, 257), (try r.p.received("textDocument/didOpen")).len);
}
