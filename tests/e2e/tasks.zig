//! M3b phase 2 on the built binary: the `task` tool, its children and their sessions, the slots,
//! SIGINT, SubagentStop, what `-c` and `-r` do with children, and a task's card in the UI.
const std = @import("std");
const H = @import("harness.zig");
const ui = @import("ui.zig");
const term = @import("term.zig");

const expect = std.testing.expect;
const io = std.testing.io;

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

inline fn task(comptime description: []const u8, comptime prompt: []const u8, comptime agent: []const u8) []const u8 {
    return "{\"name\":\"task\",\"args\":{\"description\":\"" ++ description ++ "\",\"prompt\":\"" ++ prompt ++ "\",\"agent\":\"" ++ agent ++ "\"}}";
}

const Sess = struct { dir: []const u8, id: []const u8, parent: []const u8, agent: []const u8 };

/// Every session of the project, from its `meta.json`.
fn sessions(p: *H.Project) ![]const Sess {
    const a = p.arena.allocator();
    var out: std.ArrayList(Sess) = .empty;
    var root = try p.tmp.dir.openDir(io, "home/sessions", .{ .iterate = true });
    defer root.close(io);
    var it = root.iterate();
    while (try it.next(io)) |proj| {
        if (proj.kind != .directory) continue;
        var pd = try root.openDir(io, proj.name, .{ .iterate = true });
        defer pd.close(io);
        var it2 = pd.iterate();
        while (try it2.next(io)) |s| {
            if (s.kind != .directory) continue;
            const dir = try std.fs.path.join(a, &.{ p.home, "sessions", proj.name, s.name });
            const text = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ dir, "meta.json" }), a, .limited(1 << 16));
            const M = struct { id: []const u8, parent: []const u8 = "", agent: []const u8 = "" };
            const m = try std.json.parseFromSliceLeaky(M, a, text, .{ .ignore_unknown_fields = true });
            try out.append(a, .{ .dir = dir, .id = m.id, .parent = m.parent, .agent = m.agent });
        }
    }
    return out.items;
}

fn parentOf(all: []const Sess) Sess {
    for (all) |s| if (s.parent.len == 0) return s;
    unreachable;
}

fn logOf(p: *H.Project, s: Sess) ![]u8 {
    const a = p.arena.allocator();
    return std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ s.dir, "log.jsonl" }), a, .limited(16 << 20));
}

/// Polls the fake log until `needle` is in it `count` times; 20 ms between looks.
fn waitForFakeLog(p: *H.Project, needle: []const u8, count: usize, timeout_ms: i64) !void {
    const t0 = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    while (std.Io.Timestamp.now(io, .awake).toMilliseconds() - t0 < timeout_ms) {
        if (p.fakeLog()) |log| {
            if (std.mem.count(u8, log, needle) >= count) return;
        } else |_| {}
        try io.sleep(.fromMilliseconds(20), .awake);
    }
    return error.Timeout;
}

test "M3b R22, R14: four children overlap, the fifth starts after one ended; the task description never changes" {
    const p = try H.Project.init(
        "{\"tool_calls\":[" ++ task("One", "job-1", "explore") ++ "," ++ task("Two", "job-2", "explore") ++ "," ++ task("Three", "job-3", "explore") ++ "," ++ task("Four", "job-4", "explore") ++ "," ++ task("Five", "job-5", "explore") ++ "]}\n" ++
            "{\"match\":\"job-1\",\"wait_for\":\"go\",\"text\":\"r1\"}\n" ++
            "{\"match\":\"job-2\",\"wait_for\":\"go\",\"text\":\"r2\"}\n" ++
            "{\"match\":\"job-3\",\"wait_for\":\"go\",\"text\":\"r3\"}\n" ++
            "{\"match\":\"job-4\",\"wait_for\":\"go\",\"text\":\"r4\"}\n" ++
            "{\"match\":\"job-5\",\"text\":\"r5\"}\n" ++
            "{\"text\":\"all done\"}\n",
    );
    defer p.deinit();
    try p.env.put("CX_FAKE_LOG_ENDS", "1");
    var child = try p.spawn(&.{ "ask", "go" });
    defer H.stopBounded(&child, 10_000);
    // Four children have sent their first request, and all four wait for `go`.
    try waitForFakeLog(p, "\"last_user\":\"job-", 4, 20_000);
    const before = try p.fakeLog();
    for ([_][]const u8{ "{\"end\":1}", "{\"end\":2}", "{\"end\":3}", "{\"end\":4}" }) |e| try expect(!contains(before, e));
    // No slot is free, so the fifth has sent nothing.
    try expect(!contains(before, "\"last_user\":\"job-5\""));
    try p.writeFile("go", "x");
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, try H.waitBounded(&child, 30_000));
    const log = try p.fakeLog();
    const fifth = std.mem.indexOf(u8, log, "\"last_user\":\"job-5\"").?;
    var first_end: usize = log.len;
    for ([_][]const u8{ "{\"end\":1}", "{\"end\":2}", "{\"end\":3}", "{\"end\":4}" }) |e| first_end = @min(first_end, std.mem.indexOf(u8, log, e).?);
    try expect(first_end < fifth);
    // R14: the parent's two requests carry the same tools, the task description among them.
    // The hash is a u64, so it is compared as text.
    var hashes: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, log, '\n');
    while (lines.next()) |l| {
        if (!contains(l, "\"last_user\":\"go\"")) continue;
        const tag = "\"tools_hash\":";
        const at = std.mem.indexOf(u8, l, tag).? + tag.len;
        const end = std.mem.indexOfScalarPos(u8, l, at, ',').?;
        try hashes.append(p.arena.allocator(), l[at..end]);
    }
    try std.testing.expectEqual(@as(usize, 2), hashes.items.len);
    try std.testing.expectEqualStrings(hashes.items[0], hashes.items[1]);
    // R17: five child sessions with the parent's id and their agent.
    const all = try sessions(p);
    try std.testing.expectEqual(@as(usize, 6), all.len);
    const parent = parentOf(all);
    for (all) |s| if (s.parent.len > 0) {
        try std.testing.expectEqualStrings(parent.id, s.parent);
        try std.testing.expectEqualStrings("explore", s.agent);
    };
}

test "M3b R25: SIGINT stops the running children, the waiting one never starts, and every child log ends cancelled" {
    const p = try H.Project.init(
        "{\"tool_calls\":[" ++ task("One", "job-1", "general") ++ "," ++ task("Two", "job-2", "general") ++ "," ++ task("Three", "job-3", "general") ++ "," ++ task("Four", "job-4", "general") ++ "," ++ task("Five", "job-5", "general") ++ "]}\n" ++
            "{\"match\":\"job-1\",\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"echo $$ > c1 && sleep 30\"}}]}\n" ++
            "{\"match\":\"job-2\",\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"echo $$ > c2 && sleep 30\"}}]}\n" ++
            "{\"match\":\"job-3\",\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"echo $$ > c3 && sleep 30\"}}]}\n" ++
            "{\"match\":\"job-4\",\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"echo $$ > c4 && sleep 30\"}}]}\n" ++
            "{\"match\":\"job-5\",\"text\":\"never\"}\n",
    );
    defer p.deinit();
    var child = try p.spawn(&.{ "ask", "--yes", "go" });
    defer for ([_][]const u8{ "c1", "c2", "c3", "c4" }) |m| p.killGroupFromPidFile(m);
    defer H.stopBounded(&child, 10_000);
    // Each marker means that child's shell runs: all four slots are taken.
    for ([_][]const u8{ "c1", "c2", "c3", "c4" }) |m| try p.waitForFile(m, 20_000);
    try std.posix.kill(child.id.?, .INT);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, try H.waitBounded(&child, 10_000));
    for ([_][]const u8{ "c1", "c2", "c3", "c4" }) |m| try expect(H.groupGoneWithin(try p.readPidFile(m), 2000));
    try expect(!contains(try p.fakeLog(), "\"last_user\":\"job-5\""));
    const all = try sessions(p);
    try std.testing.expectEqual(@as(usize, 6), all.len);
    for (all) |s| if (s.parent.len > 0) try expect(std.mem.endsWith(u8, try logOf(p, s), "{\"turn_end\":{\"status\":\"cancelled\"}}\n"));
    const parent_log = try logOf(p, parentOf(all));
    try std.testing.expectEqual(@as(usize, 5), std.mem.count(u8, parent_log, "status: cancelled"));
}

test "M3b R21: a child of plan cannot write, even as general (main spec R36)" {
    const p = try H.Project.init(
        "{\"tool_calls\":[" ++ task("Write", "job-w", "general") ++ "]}\n" ++
            "{\"match\":\"job-w\",\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"w.txt\",\"content\":\"x\"}}]}\n" ++
            "{\"match\":\"job-w\",\"text\":\"tried\"}\n" ++
            "{\"text\":\"done\"}\n",
    );
    defer p.deinit();
    // `plan` may start `general` here; its own rules (deny edit) stay.
    try p.env.put("CX_CONFIG_CONTENT", "{\"model\":\"fake/m\",\"agent\":{\"plan\":{\"tools\":[\"read\",\"glob\",\"grep\",\"task(general)\"]}}}");
    const r = try p.run(&.{ "ask", "--agent", "plan", "--yes", "go" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try expect(!try p.fileExists("w.txt"));
    // The parent and its one child: the child ran, and its write was refused.
    const all = try sessions(p);
    try std.testing.expectEqual(@as(usize, 2), all.len);
    for (all) |s| if (s.parent.len > 0) try expect(contains(try logOf(p, s), "tool 'write' is not available to agent general"));
}

test "M3b R23: cx ask --yes exits 2 when a child's dangerous call is refused" {
    const p = try H.Project.init(
        "{\"tool_calls\":[" ++ task("Wipe", "job-y", "general") ++ "]}\n" ++
            "{\"match\":\"job-y\",\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"rm -rf x; touch y.txt\"}}]}\n" ++
            "{\"match\":\"job-y\",\"text\":\"could not\"}\n" ++
            "{\"text\":\"done\"}\n",
    );
    defer p.deinit();
    const r = try p.run(&.{ "ask", "--yes", "go" }, null);
    try std.testing.expectEqual(@as(u8, 2), r.code);
    try expect(!try p.fileExists("y.txt"));
}

test "M3b R26: a child fires SubagentStop with its agent and its parent's id" {
    const p = try H.Project.init(
        "{\"tool_calls\":[" ++ task("Look", "job-s", "explore") ++ "]}\n" ++
            "{\"match\":\"job-s\",\"text\":\"found\"}\n" ++
            "{\"text\":\"done\"}\n",
    );
    defer p.deinit();
    try p.env.put("CX_CONFIG_CONTENT", "{\"model\":\"fake/m\",\"hooks\":{\"SubagentStop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"cat > stop.json\"}]}],\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"echo x >> stops.txt\"}]}]}}");
    const r = try p.run(&.{ "ask", "go" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    const all = try sessions(p);
    const parent = parentOf(all);
    const stop = try p.readFile("stop.json");
    try expect(contains(stop, "\"hook_event_name\":\"SubagentStop\""));
    try expect(contains(stop, "\"agent\":\"explore\""));
    try expect(contains(stop, try std.fmt.allocPrint(p.arena.allocator(), "\"parent_session_id\":\"{s}\"", .{parent.id})));
    // Stop fired once: for the parent, not for the child.
    try std.testing.expectEqualStrings("x\n", try p.readFile("stops.txt"));
}

test "M3b R17: -c takes the parent, -r of a child is refused" {
    const p = try H.Project.init(
        "{\"tool_calls\":[" ++ task("Look", "job-a", "explore") ++ "]}\n" ++
            "{\"match\":\"job-a\",\"text\":\"found\"}\n" ++
            "{\"text\":\"done\"}\n" ++
            "{\"text\":\"again done\"}\n",
    );
    defer p.deinit();
    try std.testing.expectEqual(@as(u8, 0), (try p.run(&.{ "ask", "go" }, null)).code);
    const all = try sessions(p);
    try std.testing.expectEqual(@as(usize, 2), all.len);
    const parent = parentOf(all);
    const kid = if (std.mem.eql(u8, all[0].id, parent.id)) all[1] else all[0];
    const c = try p.run(&.{ "ask", "-c", "again" }, null);
    try std.testing.expectEqual(@as(u8, 0), c.code);
    try expect(contains(try logOf(p, parent), "again"));
    try expect(!contains(try logOf(p, kid), "again"));
    const r = try p.run(&.{ "ask", "-r", kid.id, "x" }, null);
    try std.testing.expectEqual(@as(u8, 1), r.code);
    try expect(contains(r.stderr, try std.fmt.allocPrint(p.arena.allocator(), "session {s} is a task of session {s}; resume that one", .{ kid.id, parent.id })));
}

test "M3b R24, R25: the UI shows a child's call under its task, and Esc ends the turn and the child's" {
    const p = try H.Project.init(
        "{\"tool_calls\":[" ++ task("Find auth code", "job-u", "explore") ++ "]}\n" ++
            "{\"match\":\"job-u\",\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"a.txt\"}}]}\n" ++
            "{\"match\":\"job-u\",\"wait_for\":\"never\",\"text\":\"never\"}\n",
    );
    defer p.deinit();
    try p.writeFile("a.txt", "hello\n");
    const t = try ui.open(p, &.{});
    defer t.deinit();
    try t.send("go\r");
    // The child's finished call, under the task's row.
    try t.see("task  Find auth code · explore");
    try t.see("    ✓ read  a.txt");
    // The child waits in its second request (script line 2) until it is cancelled.
    try waitForFakeLog(p, "\"n\":2,", 1, term.wait_ms);
    try t.send("\x1b");
    try t.see("  cancelled · 1 tool call · ");
    try t.see("\ncancelled\n"); // the parent's turn has ended
    const all = try sessions(p);
    try std.testing.expectEqual(@as(usize, 2), all.len);
    for (all) |s| try expect(std.mem.endsWith(u8, try logOf(p, s), "{\"turn_end\":{\"status\":\"cancelled\"}}\n"));
    try ui.quit(t);
}
