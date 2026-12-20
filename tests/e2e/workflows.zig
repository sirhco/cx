//! M4b-1 on the built binary: `cx workflow` in a real temp repository with the fake provider.
//! Git's settings are isolated (`gitRepo`), and the repository has its own identity, because
//! cx's git never sees `GIT_AUTHOR_*`.
const std = @import("std");
const H = @import("harness.zig");
const worktrees = @import("worktrees.zig");
const mcp = @import("mcp.zig");

const expect = std.testing.expect;
const io = std.testing.io;

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

/// `gitRepo`, and the identity in the repository's config.
fn repo(p: *H.Project) !void {
    try worktrees.gitRepo(p);
    const r = try p.runRaw(&.{ "/bin/sh", "-c", "git config user.name a && git config user.email a@example.invalid" });
    try std.testing.expectEqual(@as(u8, 0), r.code);
}

fn sh(p: *H.Project, line: []const u8) ![]const u8 {
    const r = try p.runRaw(&.{ "/bin/sh", "-c", line });
    if (r.code != 0) std.debug.print("{s}\n{s}{s}", .{ line, r.stdout, r.stderr });
    try std.testing.expectEqual(@as(u8, 0), r.code);
    return r.stdout;
}

const three = "# Fixture\n### Task 1: One\nWrite one.\n### Task 2: Two\nWrite two.\n### Task 3: Three\nWrite three.\n";

test "M4b-1 R1, R4: cx workflow sdd fixture.md --dry-run lists 3 tasks; no model, session or worktree" {
    const p = try H.Project.init("");
    defer p.deinit();
    try repo(p);
    try p.writeFile("fixture.md", three);
    const r = try p.run(&.{ "workflow", "sdd", "fixture.md", "--dry-run", "--check", "true" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try std.testing.expectEqualStrings(
        "task 1: One (1 line): Write one.\ntask 2: Two (1 line): Write two.\ntask 3: Three (1 line): Write three.\ncheck: true (from --check)\n",
        r.stdout,
    );
    try std.testing.expectEqualStrings("", r.stderr);
    try expect(!try p.fileExists(".worktrees"));
    try std.testing.expectError(error.FileNotFound, p.tmp.dir.access(io, "fake.log", .{}));
    try std.testing.expectError(error.FileNotFound, p.tmp.dir.access(io, "home/sessions", .{}));
}

test "M4b-2 R1, R4: cx workflow tdd fixture.md --dry-run: the task, the check, the steps; no model, session or worktree; --help lists tdd" {
    const p = try H.Project.init("");
    defer p.deinit();
    try repo(p);
    try p.writeFile("fixture.md", "# Add a greeting\nWrite greet.txt with hello.\n");
    const r = try p.run(&.{ "workflow", "tdd", "fixture.md", "--dry-run", "--check", "true" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try std.testing.expectEqualStrings(
        "task 1: Add a greeting (2 lines): # Add a greeting\ncheck: true (from --check)\neach task: test, red check, judge, commit, implement, green check and test guard, commit\n",
        r.stdout,
    );
    try std.testing.expectEqualStrings("", r.stderr);
    try expect(!try p.fileExists(".worktrees"));
    try std.testing.expectError(error.FileNotFound, p.tmp.dir.access(io, "fake.log", .{}));
    try std.testing.expectError(error.FileNotFound, p.tmp.dir.access(io, "home/sessions", .{}));
    const u = try p.run(&.{ "workflow", "tdd", "fixture.md", "--no-check" }, null);
    try std.testing.expectEqual(@as(u8, 2), u.code);
    try expect(contains(u.stderr, "cx: cx workflow tdd needs a check: --no-check is not allowed\nusage: cx workflow plan|sdd|tdd <file>"));
    try expect(contains((try p.run(&.{"--help"}, null)).stdout, "cx workflow plan|sdd|tdd <file>"));
}

test "M4b-1 R5: outside a repository the run is refused with exit 2" {
    const p = try H.Project.init("");
    defer p.deinit();
    const a = p.arena.allocator();
    // The test's temporary folder is inside this repository's checkout, so this one is in /tmp.
    var rnd: [8]u8 = undefined;
    io.random(&rnd);
    const name = try std.fmt.allocPrint(a, "cx-workflow-e2e-{x}", .{rnd});
    var sys_tmp = std.Io.Dir.openDirAbsolute(io, "/tmp", .{}) catch return error.SkipZigTest;
    defer sys_tmp.close(io);
    try sys_tmp.createDirPath(io, name);
    defer sys_tmp.deleteTree(io, name) catch {};
    const dir = try sys_tmp.realPathFileAlloc(io, name, a);
    var probe: []const u8 = dir;
    while (std.fs.path.dirname(probe)) |up| : (probe = up) {
        if (std.Io.Dir.cwd().access(io, try std.fs.path.join(a, &.{ up, ".git" }), .{})) |_| return error.SkipZigTest else |_| {}
    }
    try sys_tmp.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/p.md", .{name}), .data = three });
    const r = try p.runIn(dir, &.{ "workflow", "plan", "p.md", "--no-check" }, null);
    try std.testing.expectEqual(@as(u8, 2), r.code);
    try std.testing.expectEqualStrings("cx: not in a git repository\n", r.stderr);
}

test "M4b-1 R12: a detected check is refused without trust; with --trust-project it runs" {
    const p = try H.Project.init("{\"match\":\"Implement task 1 of\",\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"one.txt\",\"content\":\"1\"}}]}\n" ++
        "{\"match\":\"Implement task 1 of\",\"text\":\"{\\\"status\\\": \\\"DONE\\\"}\"}\n");
    defer p.deinit();
    try repo(p);
    // A `go` of our own: the detected `go test ./...` runs it, not a real toolchain.
    const bin = try std.fs.path.join(p.arena.allocator(), &.{ p.base, "bin" });
    try p.tmp.dir.createDirPath(io, "bin");
    try p.tmp.dir.writeFile(io, .{ .sub_path = "bin/go", .data = "#!/bin/sh\necho \"fake go $*\"\ntest -f one.txt\n" });
    _ = try sh(p, try std.fmt.allocPrint(p.arena.allocator(), "chmod +x {s}/go", .{bin}));
    try p.env.put("PATH", try std.fmt.allocPrint(p.arena.allocator(), "{s}:{s}", .{ bin, p.env.get("PATH") orelse "/usr/bin:/bin" }));
    try p.writeFile("go.mod", "module x\n");
    _ = try sh(p, "git add go.mod && git commit -qm go");
    try p.writeFile("plan.md", "### Task 1: One\nWrite one.txt.\n");
    const refused = try p.run(&.{ "workflow", "plan", "plan.md", "--yes" }, null);
    try std.testing.expectEqual(@as(u8, 2), refused.code);
    try std.testing.expectEqualStrings("cx: the check `go test ./...` was detected from the project's files and runs its code: pass --check \"go test ./...\" to run it, or --trust-project\n", refused.stderr);
    try expect(!try p.fileExists(".worktrees"));
    const ran = try p.run(&.{ "workflow", "plan", "plan.md", "--yes", "--trust-project" }, null);
    try std.testing.expectEqual(@as(u8, 0), ran.code);
    try expect(contains(ran.stderr, "task 1: checking\ntask 1: check passed\n"));
    try expect(contains(ran.stdout, " 1  DONE                1 commit(s)  One\n"));
    try std.testing.expectEqualStrings("task 1: One\n", try sh(p, "git -C .worktrees/wf-plan log -1 --format=%s"));
}

test "M4b-1 R17, R19: a conflicting fixture stops with CONFLICT; the branches are kept; exit 1" {
    const p = try H.Project.init(
        "{\"match\":\"Implement task 1 of\",\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"same.txt\",\"content\":\"one\"}}]}\n" ++
            "{\"match\":\"Implement task 1 of\",\"text\":\"{\\\"status\\\": \\\"DONE\\\"}\"}\n" ++
            "{\"match\":\"Implement task 2 of\",\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"same.txt\",\"content\":\"two\"}}]}\n" ++
            "{\"match\":\"Implement task 2 of\",\"text\":\"{\\\"status\\\": \\\"DONE\\\"}\"}\n" ++
            "{\"match\":\"Review task 1 of\",\"text\":\"{\\\"approved\\\": true, \\\"findings\\\": []}\"}\n" ++
            "{\"match\":\"Review task 2 of\",\"text\":\"{\\\"approved\\\": true, \\\"findings\\\": []}\"}\n",
    );
    defer p.deinit();
    try repo(p);
    try p.writeFile("conflict.md", "### Task 1: One\nWrite same.txt with one.\n### Task 2: Two\nWrite same.txt with two.\n");
    _ = try sh(p, "git add conflict.md && git commit -qm plan");
    const r = try p.run(&.{ "workflow", "sdd", "conflict.md", "--yes", "--check", "test -f same.txt" }, null);
    try std.testing.expectEqual(@as(u8, 1), r.code);
    const wf = try std.fs.path.join(p.arena.allocator(), &.{ p.repo, ".worktrees", "wf-conflict" });
    const t2 = try std.fs.path.join(p.arena.allocator(), &.{ p.repo, ".worktrees", "wf-conflict-t2" });
    try expect(contains(r.stdout, " 1  DONE                1 commit(s)  One\n"));
    try expect(contains(r.stdout, " 2  CONFLICT            1 commit(s)  Two — its branch conflicts with the tasks merged before it\n"));
    try expect(contains(r.stdout, try std.fmt.allocPrint(p.arena.allocator(), "kept: cx/wf-conflict ({s})\nkept: cx/wf-conflict-t2 ({s})\n", .{ wf, t2 })));
    try std.testing.expectEqualStrings("cx/wf-conflict\ncx/wf-conflict-t2\n", try sh(p, "git for-each-ref --format='%(refname:short)' refs/heads/cx/"));
    try expect(!try p.fileExists(".worktrees/wf-conflict-t1"));
    try std.testing.expectEqualStrings("one", try p.readFile(".worktrees/wf-conflict/same.txt"));
    try std.testing.expectEqualStrings("", try sh(p, "git -C .worktrees/wf-conflict status --porcelain"));
    // The user's checkout is where it was.
    try std.testing.expectEqualStrings("main\n", try sh(p, "git branch --show-current"));
}

test "M4b-2 R39: a full cx workflow tdd run: the baseline, a failing test commit, then the green commit; exit 0" {
    const p = try H.Project.init(
        "{\"match\":\"Test task 1 of\",\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"greet_test.txt\",\"content\":\"expects hello\"}}]}\n" ++
            "{\"match\":\"Test task 1 of\",\"text\":\"{\\\"status\\\": \\\"DONE\\\"}\"}\n" ++
            "{\"match\":\"Judge task 1 of\",\"text\":\"{\\\"approved\\\": true, \\\"findings\\\": []}\"}\n" ++
            "{\"match\":\"Implement task 1 of\",\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"greet.txt\",\"content\":\"hello\"}}]}\n" ++
            "{\"match\":\"Implement task 1 of\",\"text\":\"{\\\"status\\\": \\\"DONE\\\"}\"}\n",
    );
    defer p.deinit();
    try repo(p);
    try p.writeFile("greet.md", "# Add a greeting\nWrite greet.txt with hello.\n");
    _ = try sh(p, "git add greet.md && git commit -qm plan");
    // Passes before the test exists, fails once it does, passes once the greeting exists.
    const r = try p.run(&.{ "workflow", "tdd", "greet.md", "--yes", "--check", "test ! -f greet_test.txt || test -f greet.txt" }, null);
    if (r.code != 0) std.debug.print("{s}\n{s}\n", .{ r.stdout, r.stderr });
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try expect(contains(r.stderr, "baseline: checking\nbaseline: check passed\ntask 1: writing test (1/3)\ntask 1: checking\ntask 1: test fails\ntask 1: judging\ntask 1: judge: genuine\n"));
    try expect(contains(r.stdout, " 1  DONE                2 commit(s)  Add a greeting\n"));
    try std.testing.expectEqualStrings("task 1: Add a greeting\ntask 1: failing test: Add a greeting\n", try sh(p, "git log --format=%s main..cx/wf-greet"));
    try std.testing.expectEqualStrings("main\n", try sh(p, "git branch --show-current"));
}

test "M4b-2 R20: the docs describe tdd: the command, the baseline, the judge, the test guard, NO_RED and the comparison" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Doc = struct { path: []const u8, words: []const []const u8 };
    const docs = [_]Doc{
        .{ .path = "docs/workflows.md", .words = &.{
            "cx workflow tdd",                                                                          "cx workflow plan|sdd|tdd <file>", "`NO_RED`",                     "baseline",
            "test guard",                                                                               "judge",                           "`--no-check`",                 "4,096",
            "4 MiB",                                                                                    "failing test: Title",             "| | `plan` | `sdd` | `tdd` |", "a new test that is never run",
            "each task: test, red check, judge, commit, implement, green check and test guard, commit",
        } },
        .{ .path = "README.md", .words = &.{"cx workflow tdd"} },
        .{ .path = "docs/orchestration/specs/2026-12-11-cx-architecture-design.md", .words = &.{
            "2026-12-19-cx-m4b2-tdd-design.md",
            "`workflow_red_diff` (M4b-2)",
            "M4b-2: workflow `tdd` (`2026-12-19-cx-m4b2-tdd-design.md`), done",
        } },
    };
    for (docs) |d| {
        const text = try std.Io.Dir.cwd().readFileAlloc(io, d.path, a, .limited(1 << 20));
        for (d.words) |w| {
            errdefer std.debug.print("{s} lacks {s}\n", .{ d.path, w });
            try expect(contains(text, w));
        }
    }
}

test "M4b-1 R23: a user MCP server's tool is offered to the implementer" {
    const p = try H.Project.init("{\"match\":\"Implement task 1 of\",\"text\":\"{\\\"status\\\": \\\"DONE\\\"}\"}\n");
    defer p.deinit();
    try repo(p);
    const a = p.arena.allocator();
    const script = try std.fmt.allocPrint(a, "{{\"log\":{f}}}", .{std.json.fmt(try mcp.basePath(p, "mcp.log"), .{})});
    try p.tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = try std.fmt.allocPrint(a, "{{\"mcp\":{{{s}}}}}", .{try mcp.entry(p, "fake", script, "")}) });
    try p.writeFile("plan.md", "### Task 1: One\nLook.\n");
    const r = try p.run(&.{ "workflow", "plan", "plan.md", "--yes", "--no-check" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    const Request = struct { tools: []const []const u8 = &.{}, last_user: []const u8 = "" };
    var lines = std.mem.tokenizeScalar(u8, try p.fakeLog(), '\n');
    var offered = false;
    while (lines.next()) |l| {
        const q = try std.json.parseFromSliceLeaky(Request, a, l, .{ .ignore_unknown_fields = true });
        if (!contains(q.last_user, "Implement task 1 of")) continue;
        for (q.tools) |t| offered = offered or std.mem.eql(u8, t, "mcp__fake__echo");
    }
    try expect(offered);
}

test "M4b-1 R28: the docs name every flag, every status, the trust notes, the limits and the spec rows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Doc = struct { path: []const u8, words: []const []const u8 };
    const docs = [_]Doc{
        .{ .path = "docs/workflows.md", .words = &.{
            "cx workflow plan",                                                                       "cx workflow sdd",                                                    "`--dry-run`",          "`--check \"<cmd>\"`",             "`--no-check`",
            "`--mode <mode>`",                                                                        "`--yes`",                                                            "`--auto`",             "`--trust-project`",               "`--model <p/m>`",
            "`### Task N: Title`",                                                                    "`DONE`",                                                             "`DONE_WITH_CONCERNS`", "`NEEDS_CONTEXT`",                 "`BLOCKED`",
            "`FAILED`",                                                                               "`CANCELLED`",                                                        "`CHECK_FAILED`",       "`NOT_RUN`",                       "`CONFLICT`",
            "`NOT_MERGED`",                                                                           "`task ci`",                                                          "`zig build test`",     "`cargo test`",                    "`go test ./...`",
            "`npm test`",                                                                             "`pytest`",                                                           "`workflow.check`",     "`workflow.check_timeout_s`",      "1200",
            "a stored yes exists only for projects that have hooks, MCP servers or language servers", "the trust fingerprint does not cover the marker files or the check", "unsigned",             "skip the repository's git hooks", "kept:",
            "cx worktree remove",                                                                     "64 KiB",                                                             "1 MiB",                "4 at once",                       "16 KiB",
            "exit code",                                                                              "`{\"status\": \"DONE\"}`",
        } },
        .{ .path = "README.md", .words = &.{ "cx workflow plan", "docs/workflows.md" } },
        .{ .path = "docs/orchestration/specs/2026-12-11-cx-architecture-design.md", .words = &.{
            "2026-12-19-cx-m4b1-workflows-design.md",
            "| `workflow/` | `plan`, `sdd` (M4b-1) and `tdd` (M4b-2) engines: agent turns through `subagent.child.runChild`, checks, commits, reviews, judged failing tests, the test guard and merges | `workflow.run(ctx, engine, plan, opts)` | shared, agent, gateway, permissions, skills, tools, subagent, vcs, runtime |",
            "`workflow_plan` and `workflow_status` (M4b-1), `workflow_red_diff` (M4b-2)",
            "M4b-1: workflows",
        } },
    };
    for (docs) |d| {
        const text = try std.Io.Dir.cwd().readFileAlloc(io, d.path, a, .limited(1 << 20));
        for (d.words) |w| {
            errdefer std.debug.print("{s} lacks {s}\n", .{ d.path, w });
            try expect(contains(text, w));
        }
    }
}
