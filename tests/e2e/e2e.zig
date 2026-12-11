//! End-to-end tests: the built `cx` binary (env `CX_BIN`) against the fake provider.
//! Run with `task test:e2e`.
const std = @import("std");
const H = @import("harness.zig");

const io = std.testing.io;

fn nowMs() i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

test "R31: stdin is appended to the prompt and --json emits NDJSON" {
    const p = try H.Project.init("{\"text\":\"ok\",\"finish\":\"stop\"}\n");
    defer p.deinit();
    const r = try p.run(&.{ "ask", "--json", "x" }, "hi\n");
    try std.testing.expectEqual(@as(u8, 0), r.code);
    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, r.stdout, "\n"), '\n');
    var n: usize = 0;
    while (lines.next()) |l| : (n += 1) {
        const v = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, l, .{});
        defer v.deinit();
        try std.testing.expect(v.value.object.get("type").? == .string);
    }
    try std.testing.expect(n >= 2);
    try std.testing.expect(contains(try p.fakeLog(), "\"last_user\":\"x\\nhi\""));
}

test "R31: write needs approval → exit 2; with --yes → exit 0 and the file exists" {
    const script = "{\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"o.txt\",\"content\":\"z\"}}]}\n{\"text\":\"ok\"}\n";
    const p = try H.Project.init(script);
    defer p.deinit();
    const denied = try p.run(&.{ "ask", "w" }, null);
    try std.testing.expectEqual(@as(u8, 2), denied.code);
    try std.testing.expect(contains(denied.stderr, "rerun with --yes"));
    try std.testing.expect(!try p.fileExists("o.txt"));
    const q = try H.Project.init(script);
    defer q.deinit();
    try std.testing.expectEqual(@as(u8, 0), (try q.run(&.{ "ask", "--yes", "w" }, null)).code);
    try std.testing.expectEqualStrings("z", try q.readFile("o.txt"));
}

test "R31: question tool errors in ask mode" {
    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"question\",\"args\":{\"question\":\"?\"}}]}\n{\"text\":\"ok\"}\n");
    defer p.deinit();
    _ = try p.run(&.{ "ask", "q" }, null);
    try std.testing.expect(contains(try p.sessionLog(), "no interactive user"));
}

test "R14: a 429 between steps does not re-run a finished shell tool" {
    const p = try H.Project.init(
        "{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"echo x >> count.txt\"}}]}\n" ++
            "{\"fail\":{\"status\":429,\"retry_after_ms\":10}}\n{\"text\":\"done\"}\n",
    );
    defer p.deinit();
    try std.testing.expectEqual(@as(u8, 0), (try p.run(&.{ "ask", "--yes", "go" }, null)).code);
    try std.testing.expectEqualStrings("x\n", try p.readFile("count.txt"));
    // All three steps were requested: the 429 was retried, not skipped.
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, try p.fakeLog(), "\n"));
}

test "R15: SIGINT during a long shell exits within 1 s and records a cancelled result" {
    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"echo $$ > started && sleep 30\"}}]}\n");
    defer p.deinit();
    var child = try p.spawn(&.{ "ask", "--yes", "go" });
    defer p.killGroupFromPidFile("started");
    defer child.kill(io);
    // The marker file means the shell tool is running.
    try p.waitForFile("started", 10_000);
    try io.sleep(.fromMilliseconds(200), .awake);
    const t0 = nowMs();
    try std.posix.kill(child.id.?, .INT);
    const term = try H.waitBounded(&child, 10_000);
    const took = nowMs() - t0;
    try std.testing.expect(took < 1000); // spec target 500 ms; 1 s bound for CI scheduling noise
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 1 }, term);
    try std.testing.expect(try p.sessionLogHasLine(&.{ "\"role\":\"tool\"", "\"status\":\"cancelled\"" }));
}

test "R16: kill -9 mid-tool, then -c resumes with an interrupted result" {
    const p = try H.Project.init(
        "{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"echo $$ > started && sleep 30\"}}]}\n{\"text\":\"resumed fine\",\"finish\":\"stop\"}\n",
    );
    defer p.deinit();
    var child = try p.spawn(&.{ "ask", "--yes", "go" });
    defer p.killGroupFromPidFile("started");
    defer child.kill(io);
    try p.waitForFile("started", 10_000);
    try std.posix.kill(child.id.?, .KILL);
    _ = try H.waitBounded(&child, 10_000);
    try std.testing.expect(!try p.sessionLogHasLine(&.{"\"interrupted\""}));
    const r = try p.run(&.{ "ask", "-c", "continue" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    // The repair is appended to the log (after the killed run's records) before the new turn.
    try std.testing.expect(try p.sessionLogHasLine(&.{ "\"role\":\"tool\"", "\"status\":\"interrupted\"" }));
    try std.testing.expect(contains(r.stdout, "resumed fine"));
}

test "R17: a second writer on the same session fails clearly" {
    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"echo $$ > started && sleep 5\"}}]}\n{\"text\":\"x\"}\n");
    defer p.deinit();
    var child = try p.spawn(&.{ "ask", "--yes", "go" });
    defer p.killGroupFromPidFile("started");
    defer child.kill(io);
    try p.waitForFile("started", 10_000);
    const id = std.fs.path.basename(try p.sessionDir());
    const r = try p.run(&.{ "ask", "-r", id, "again" }, null);
    try std.testing.expectEqual(@as(u8, 1), r.code);
    try std.testing.expect(contains(r.stderr, "in use"));
}

test "R19: edit without read is refused" {
    const p = try H.Project.init(
        "{\"tool_calls\":[{\"name\":\"edit\",\"args\":{\"path\":\"f.txt\",\"old_string\":\"a\",\"new_string\":\"b\"}}]}\n{\"text\":\"ok\"}\n",
    );
    defer p.deinit();
    try p.writeFile("f.txt", "a\n");
    _ = try p.run(&.{ "ask", "--yes", "e" }, null);
    try std.testing.expect(contains(try p.sessionLog(), "read it first"));
    try std.testing.expectEqualStrings("a\n", try p.readFile("f.txt"));
}

test "R19: after a read, a change on disk refuses the edit again" {
    const p = try H.Project.init(
        "{\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"f.txt\"}}]}\n" ++
            "{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"printf 'aa\\\\naa\\\\n' > f.txt\"}}]}\n" ++
            "{\"tool_calls\":[{\"name\":\"edit\",\"args\":{\"path\":\"f.txt\",\"old_string\":\"a\\n\",\"new_string\":\"b\\n\"}}]}\n" ++
            "{\"text\":\"ok\"}\n",
    );
    defer p.deinit();
    try p.writeFile("f.txt", "a\n");
    try std.testing.expectEqual(@as(u8, 0), (try p.run(&.{ "ask", "--yes", "e" }, null)).code);
    try std.testing.expect(contains(try p.sessionLog(), "changed on disk since you read it"));
    try std.testing.expectEqualStrings("aa\naa\n", try p.readFile("f.txt"));
}

test "R20: oversized shell output is capped at 32768 with a read_tool_result handle" {
    const p = try H.Project.init(
        "{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"head -c 100000 /dev/zero | tr '\\\\0' a\"}}]}\n{\"text\":\"ok\"}\n",
    );
    defer p.deinit();
    const r = try p.run(&.{ "ask", "--yes", "--json", "big" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    // Find the tool_result line and check its content length and hint.
    var lines = std.mem.splitScalar(u8, r.stdout, '\n');
    var checked = false;
    while (lines.next()) |l| if (contains(l, "\"tool_result\"")) {
        const v = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, l, .{});
        defer v.deinit();
        const content = v.value.object.get("content").?.string;
        try std.testing.expect(content.len <= 32768);
        try std.testing.expect(content.len > 1000);
        try std.testing.expect(contains(content, "read_tool_result(handle="));
        checked = true;
    };
    try std.testing.expect(checked);
}

test "R21: grep through the binary respects .gitignore" {
    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"grep\",\"args\":{\"pattern\":\"needle\"}}]}\n{\"text\":\"ok\"}\n");
    defer p.deinit();
    try p.writeFile(".gitignore", "ignored/\n");
    try p.writeFile("a.txt", "needle\n");
    try p.writeFile("ignored/b.txt", "needle\n");
    try std.testing.expectEqual(@as(u8, 0), (try p.run(&.{ "ask", "g" }, null)).code);
    const log = try p.sessionLog();
    try std.testing.expect(contains(log, "a.txt:1:needle"));
    try std.testing.expect(!contains(log, "ignored/b.txt"));
}

test "R42: a full session completes with networking disabled (Linux, unshare)" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"a.txt\"}}]}\n{\"text\":\"ok\"}\n");
    defer p.deinit();
    try p.writeFile("a.txt", "hi\n");
    // No unshare binary, or user namespaces unavailable on this runner: skip.
    const probe = p.runRaw(&.{ "unshare", "-rn", "true" }) catch return error.SkipZigTest;
    if (probe.code != 0) return error.SkipZigTest;
    const r = try p.runRaw(&.{ "unshare", "-rn", p.bin, "ask", "r" });
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try std.testing.expect(try p.sessionLogHasLine(&.{ "\"role\":\"tool\"", "\"status\":\"ok\"" }));
}
