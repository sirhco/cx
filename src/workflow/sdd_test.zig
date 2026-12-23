//! The `sdd` engine (M4b-1 R16–R20) on the fake provider in a temp repository: per-task trees,
//! reviews, ordered merges, conflicts and cancel.
const std = @import("std");
const sdd_engine = @import("sdd_engine.zig");
const rig_mod = @import("test_rig.zig");
const Rig = rig_mod.Rig;
const writes = rig_mod.writes;
const runs = rig_mod.runs;
const says = rig_mod.says;
const approves = rig_mod.approves;

const testing = std.testing;

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

fn branches(r: *Rig) ![]const u8 {
    return r.repo.shOut(r.repo.root, "git for-each-ref --format='%(refname:short)' refs/heads/cx/");
}

/// The steps of task `n` on stderr, in order, without `task <n>: `.
fn stepsOf(r: *Rig, n: u32) ![]const []const u8 {
    const prefix = try std.fmt.allocPrint(r.a(), "task {d}: ", .{n});
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, r.stderr(), '\n');
    while (lines.next()) |l| if (std.mem.startsWith(u8, l, prefix)) try out.append(r.a(), l[prefix.len..]);
    return out.items;
}

const three = "### Task 1: One\nLook for the third tree.\n### Task 2: Two\nWrite two.txt.\n### Task 3: Three\nWrite three.txt.\n";

test "M4b-1 R16, R17, R18, R19: three tasks in their own trees, all made first; reviewed, merged in order, the merged trees removed, the final check run" {
    const r = try Rig.init(.{
        .script = runs("Implement task 1 of", "test -d ../wf-plan-t3 && touch saw-t3") ++ says("Implement task 1 of", "DONE") ++
            writes("Implement task 2 of", "two.txt", "2") ++ says("Implement task 2 of", "DONE") ++
            writes("Implement task 3 of", "three.txt", "3") ++ says("Implement task 3 of", "DONE") ++
            approves("Review task 1 of") ++ approves("Review task 2 of") ++ approves("Review task 3 of"),
        .check = "true",
    });
    defer r.deinit();
    try testing.expectEqual(@as(u8, 0), try r.run(.sdd, three));
    const wf = try r.repo.path("repo/.worktrees/wf-plan");
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(),
        \\workflow sdd: 3 of 3 tasks done; branch cx/wf-plan; worktree {s}; session {s}
        \\ 1  DONE                1 commit(s)  One
        \\ 2  DONE                1 commit(s)  Two
        \\ 3  DONE                1 commit(s)  Three
        \\kept: cx/wf-plan ({s})
        \\
    , .{ wf, r.conv.sess.id, wf }), r.stdout());
    // Task 1 saw the third tree: every tree was there before the first turn.
    try testing.expect(r.repo.exists("repo/.worktrees/wf-plan/saw-t3"));
    try testing.expect(r.repo.exists("repo/.worktrees/wf-plan/three.txt"));
    try testing.expectEqualStrings("merge task 3: Three\nmerge task 2: Two\nmerge task 1: One\n", try r.repo.shOut(wf, "git log --merges --format=%s"));
    try testing.expectEqualStrings("cx/wf-plan\n", try branches(r));
    try testing.expect(!r.repo.exists("repo/.worktrees/wf-plan-t1"));
    // R18: each task's lines in step order.
    const s2 = try stepsOf(r, 2);
    try testing.expectEqual(@as(usize, 8), s2.len);
    for ([_][]const u8{ "implementing", "checking", "check passed" }, s2[0..3]) |want, got| try testing.expectEqualStrings(want, got);
    try testing.expect(std.mem.startsWith(u8, s2[3], "committed "));
    for ([_][]const u8{ "reviewing", "review approved", "DONE", "merged" }, s2[4..]) |want, got| try testing.expectEqualStrings(want, got);
    try testing.expect(has(r.stderr(), "workflow: checking the merged branch\nworkflow: check passed\n"));
}

test "M4b-1 R16: a BLOCKED task does not stop the others; its tree is kept" {
    const r = try Rig.init(.{ .script = says("Implement task 1 of", "BLOCKED") ++ writes("Implement task 2 of", "two.txt", "2") ++ says("Implement task 2 of", "DONE") ++ approves("Review task 2 of") });
    defer r.deinit();
    try testing.expectEqual(@as(u8, 1), try r.run(.sdd, "### Task 1: One\nx\n### Task 2: Two\ny\n"));
    const wf = try r.repo.path("repo/.worktrees/wf-plan");
    const t1 = try r.repo.path("repo/.worktrees/wf-plan-t1");
    try testing.expect(std.mem.endsWith(u8, r.stdout(), try std.fmt.allocPrint(r.a(),
        \\ 1  BLOCKED             0 commit(s)  One
        \\ 2  DONE                1 commit(s)  Two
        \\kept: cx/wf-plan ({s})
        \\kept: cx/wf-plan-t1 ({s})
        \\
    , .{ wf, t1 })));
    try testing.expectEqualStrings("cx/wf-plan\ncx/wf-plan-t1\n", try branches(r));
}

test "M4b-1 R17, R19: a conflict aborts its merge and stops the merging; the later tasks are NOT_MERGED; their branches are kept; exit 1" {
    const r = try Rig.init(.{ .script = writes("Implement task 1 of", "same.txt", "1") ++ says("Implement task 1 of", "DONE") ++
        writes("Implement task 2 of", "same.txt", "2") ++ says("Implement task 2 of", "DONE") ++
        writes("Implement task 3 of", "three.txt", "3") ++ says("Implement task 3 of", "DONE") ++
        approves("Review task 1 of") ++ approves("Review task 2 of") ++ approves("Review task 3 of"), .check = "true" });
    defer r.deinit();
    try testing.expectEqual(@as(u8, 1), try r.run(.sdd, three));
    const wf = try r.repo.path("repo/.worktrees/wf-plan");
    const t2 = try r.repo.path("repo/.worktrees/wf-plan-t2");
    const t3 = try r.repo.path("repo/.worktrees/wf-plan-t3");
    try testing.expect(std.mem.endsWith(u8, r.stdout(), try std.fmt.allocPrint(r.a(),
        \\ 1  DONE                1 commit(s)  One
        \\ 2  CONFLICT            1 commit(s)  Two — its branch conflicts with the tasks merged before it
        \\ 3  NOT_MERGED          1 commit(s)  Three — an earlier task did not merge
        \\kept: cx/wf-plan ({s})
        \\kept: cx/wf-plan-t2 ({s})
        \\kept: cx/wf-plan-t3 ({s})
        \\
    , .{ wf, t2, t3 })));
    try testing.expectEqualStrings("cx/wf-plan\ncx/wf-plan-t2\ncx/wf-plan-t3\n", try branches(r));
    try testing.expectEqualStrings("1", try r.repo.shOut(wf, "cat same.txt"));
    try testing.expectEqualStrings("", try r.repo.shOut(wf, "git status --porcelain"));
    try testing.expect(has(r.stderr(), "task 2: merge conflict\n"));
    // No final check after a conflict.
    try testing.expect(!has(r.stderr(), "checking the merged branch"));
}

test "M4b-1 R16: a check that still fails after two fixes is CHECK_FAILED, and the tree is kept" {
    const r = try Rig.init(.{ .script = says("Implement task 1 of", "DONE") ++ says("Fix task 1 of", "DONE") ++ says("Fix task 1 of", "DONE"), .check = "false" });
    defer r.deinit();
    try testing.expectEqual(@as(u8, 1), try r.run(.sdd, "### Task 1: One\nx\n"));
    try testing.expect(has(r.stdout(), " 1  CHECK_FAILED        0 commit(s)  One — the check failed after 2 fixes\n"));
    try testing.expectEqual(@as(usize, 0), (try r.requests("Review task 1 of")).len);
    try testing.expect(r.repo.exists("repo/.worktrees/wf-plan-t1"));
}

test "M4b-1 R6, R16: trees are named by position, whatever the task's number" {
    const r = try Rig.init(.{ .script = says("Implement task 100 of", "BLOCKED") ++ says("Implement task 7 of", "BLOCKED") });
    defer r.deinit();
    try testing.expectEqual(@as(u8, 1), try r.run(.sdd, "### Task 100: Hundred\nx\n### Task 7: Seven\ny\n"));
    try testing.expectEqualStrings("cx/wf-plan\ncx/wf-plan-t1\ncx/wf-plan-t2\n", try branches(r));
    try testing.expect(has(r.stdout(), "100  BLOCKED "));
    try testing.expect(has((try r.requests("Implement task 100 of"))[0].last_user, "/.worktrees/wf-plan-t1."));
    try testing.expect(has((try r.requests("Implement task 7 of"))[0].last_user, "/.worktrees/wf-plan-t2."));
}

test "M4b-1 R16, R20: at most 4 tasks at once; a cancel ends them CANCELLED, leaves the fifth NOT_RUN, merges nothing and keeps everything" {
    try testing.expectEqual(@as(usize, 4), sdd_engine.workers(5));
    try testing.expectEqual(@as(usize, 2), sdd_engine.workers(2));
    const r = try Rig.init(.{ .script = runs("Implement task 1 of", "touch s1 && sleep 30") ++ runs("Implement task 2 of", "touch s2 && sleep 30") ++
        runs("Implement task 3 of", "touch s3 && sleep 30") ++ runs("Implement task 4 of", "touch s4 && sleep 30") ++
        runs("Implement task 5 of", "touch s5 && sleep 30") });
    defer r.deinit();
    try r.cancelWhen(&.{ "repo/.worktrees/wf-plan-t1/s1", "repo/.worktrees/wf-plan-t2/s2", "repo/.worktrees/wf-plan-t3/s3", "repo/.worktrees/wf-plan-t4/s4" });
    try testing.expectEqual(@as(u8, 1), try r.run(.sdd, "### Task 1: A\na\n### Task 2: B\nb\n### Task 3: C\nc\n### Task 4: D\nd\n### Task 5: E\ne\n"));
    for ([_][]const u8{ " 1  CANCELLED ", " 2  CANCELLED ", " 3  CANCELLED ", " 4  CANCELLED ", " 5  NOT_RUN " }) |line| {
        errdefer std.debug.print("{s}\n", .{r.stdout()});
        try testing.expect(has(r.stdout(), line));
    }
    try testing.expect(!r.repo.exists("repo/.worktrees/wf-plan-t5/s5"));
    try testing.expect(!has(r.stderr(), "merged"));
    try testing.expectEqualStrings("cx/wf-plan\ncx/wf-plan-t1\ncx/wf-plan-t2\ncx/wf-plan-t3\ncx/wf-plan-t4\ncx/wf-plan-t5\n", try branches(r));
}

const five = "### Task 1: A\na\n### Task 2: B\nb\n### Task 3: C\nc\n### Task 4: D\nd\n### Task 5: E\ne\n";

fn runSdd(r: *Rig, plan: []const u8) !u8 {
    return r.run(.sdd, plan);
}

test "M4b-1 R20: a std.Io cancel of the run: each running task still says CANCELLED, the fifth never starts, nothing is merged, the cancel goes up" {
    // The checks are cut by the cancel, which they leave pending for their tasks (as a turn's
    // createChildIn would); a turn's own tools turn it into the cancel flag instead.
    const r = try Rig.init(.{ .script = says("Implement task 1 of", "DONE") ++ says("Implement task 2 of", "DONE") ++ says("Implement task 3 of", "DONE") ++
        says("Implement task 4 of", "DONE") ++ says("Implement task 5 of", "DONE"), .check = "touch checking && sleep 30" });
    defer r.deinit();
    // Stderr's writes are cancellation points, as a real terminal's are.
    var point: rig_mod.CancelPoint = .{ .io = testing.io, .to = &r.err.writer };
    r.rep.err = &point.writer;
    var run = try testing.io.concurrent(runSdd, .{ r, five });
    r.waitFor(&.{ "repo/.worktrees/wf-plan-t1/checking", "repo/.worktrees/wf-plan-t2/checking", "repo/.worktrees/wf-plan-t3/checking", "repo/.worktrees/wf-plan-t4/checking" }) catch |e| {
        _ = run.cancel(testing.io) catch {};
        return e;
    };
    try testing.expectError(error.Canceled, run.cancel(testing.io));
    try testing.expect(!r.rt.cancel.load(.acquire));
    errdefer std.debug.print("{s}\n", .{r.stderr()});
    for (1..5) |n| try testing.expect(has(r.stderr(), try std.fmt.allocPrint(r.a(), "task {d}: CANCELLED\n", .{n})));
    try testing.expect(!has(r.stderr(), "task 5:"));
    try testing.expect(!has(r.stderr(), "merged"));
    try testing.expectEqualStrings("", try r.repo.shOut(try r.repo.path("repo/.worktrees/wf-plan"), "git log --merges --format=%s"));
    try testing.expectEqualStrings("cx/wf-plan\ncx/wf-plan-t1\ncx/wf-plan-t2\ncx/wf-plan-t3\ncx/wf-plan-t4\ncx/wf-plan-t5\n", try branches(r));
}

test "M4b-1 R17, R19, R20: a cancel during the check after merging is a cancel, not a failed check, and exits 1" {
    const r = try Rig.init(.{
        .script = writes("Implement task 1 of", "one.txt", "1") ++ says("Implement task 1 of", "DONE") ++ approves("Review task 1 of"),
        .check = "case $(pwd -P) in */wf-plan) touch merged-check; sleep 30;; esac",
    });
    defer r.deinit();
    try r.cancelWhen(&.{"repo/.worktrees/wf-plan/merged-check"});
    try testing.expectEqual(@as(u8, 1), try r.run(.sdd, "### Task 1: One\nWrite one.txt.\n"));
    errdefer std.debug.print("{s}\n{s}\n", .{ r.stdout(), r.stderr() });
    try testing.expect(has(r.stderr(), "task 1: merged\nworkflow: checking the merged branch\nworkflow: the check after merging was cancelled\n"));
    try testing.expect(!has(r.stderr(), "check failed"));
    try testing.expect(has(r.stdout(), " 1  DONE "));
    try testing.expect(!has(r.stdout(), "check failed after merging"));
}

test "M4b-2 R17: a task not approved on its only review, because the check used both fixes, is not approved after 1 reviews" {
    const r = try Rig.init(.{ .script = writes("Implement task 1 of", "one.txt", "1") ++ says("Implement task 1 of", "DONE") ++
        says("Fix task 1 of", "DONE") ++ says("Fix task 1 of", "DONE") ++ rig_mod.rejects("Review task 1 of", "still wrong") });
    defer r.deinit();
    // The task's check fails twice, then passes; the fourth run is the check after merging.
    try r.checkSequence("ffpp");
    try testing.expectEqual(@as(u8, 0), try r.run(.sdd, "### Task 1: One\nWrite one.txt.\n"));
    errdefer std.debug.print("{s}\n{s}\n", .{ r.stdout(), r.stderr() });
    try testing.expectEqual(@as(usize, 1), (try r.requests("Review task 1 of")).len);
    try testing.expect(has(r.stdout(), " 1  DONE_WITH_CONCERNS  1 commit(s)  One — not approved after 1 reviews\n"));
}

/// Tasks 1 and 2, each with a file of its own, reviewed and approved.
const both = writes("Implement task 1 of", "one.txt", "1") ++ says("Implement task 1 of", "DONE") ++ approves("Review task 1 of") ++
    writes("Implement task 2 of", "two.txt", "2") ++ says("Implement task 2 of", "DONE") ++ approves("Review task 2 of");
const two = "### Task 1: One\nWrite one.txt.\n### Task 2: Two\nWrite two.txt.\n";

test "M4b-1 R17, R20: a cancel between two merges: the first stays merged, the second is NOT_MERGED, no tree is removed, no check, exit 1" {
    const r = try Rig.init(.{ .script = both, .check = "true" });
    defer r.deinit();
    r.cancelAt("task 1: merged\n");
    try testing.expectEqual(@as(u8, 1), try r.run(.sdd, two));
    errdefer std.debug.print("{s}\n{s}\n", .{ r.stdout(), r.stderr() });
    const wf = try r.repo.path("repo/.worktrees/wf-plan");
    try testing.expect(std.mem.endsWith(u8, r.stdout(), try std.fmt.allocPrint(r.a(),
        \\ 1  DONE                1 commit(s)  One
        \\ 2  NOT_MERGED          1 commit(s)  Two — the run was cancelled
        \\kept: cx/wf-plan ({s})
        \\kept: cx/wf-plan-t1 ({s}-t1)
        \\kept: cx/wf-plan-t2 ({s}-t2)
        \\
    , .{ wf, wf, wf })));
    try testing.expectEqualStrings("merge task 1: One\n", try r.repo.shOut(wf, "git log --merges --format=%s"));
    try testing.expectEqualStrings("cx/wf-plan\ncx/wf-plan-t1\ncx/wf-plan-t2\n", try branches(r));
    try testing.expect(r.repo.exists("repo/.worktrees/wf-plan-t2/two.txt"));
    try testing.expect(!has(r.stderr(), "checking the merged branch"));
}

test "M4b-1 R17: a merge that git refuses without a conflict is FAILED with git's reason; the file in its way is untouched, the later task NOT_MERGED, all kept" {
    // Task 1's check leaves a file that is not committed where its merge would write.
    const r = try Rig.init(.{ .script = both, .check = "case $(pwd -P) in */wf-plan-t1) printf mine > ../wf-plan/one.txt;; esac" });
    defer r.deinit();
    try testing.expectEqual(@as(u8, 1), try r.run(.sdd, two));
    errdefer std.debug.print("{s}\n{s}\n", .{ r.stdout(), r.stderr() });
    const wf = try r.repo.path("repo/.worktrees/wf-plan");
    try testing.expect(has(r.stderr(), "task 1: FAILED\n"));
    try testing.expect(!has(r.stderr(), "merged\n"));
    try testing.expect(has(r.stdout(), " 1  FAILED              1 commit(s)  One — "));
    try testing.expect(has(r.stdout(), "would be overwritten by merge"));
    try testing.expect(has(r.stdout(), " 2  NOT_MERGED          1 commit(s)  Two — an earlier task did not merge\n"));
    try testing.expectEqualStrings("mine", try r.repo.shOut(wf, "cat one.txt"));
    try testing.expectEqualStrings("one\n", try r.repo.shOut(wf, "git log --format=%s"));
    try testing.expectEqualStrings("cx/wf-plan\ncx/wf-plan-t1\ncx/wf-plan-t2\n", try branches(r));
    try testing.expect(!has(r.stderr(), "checking the merged branch"));
}

test "M4b-1 R16: a task's tree that cannot be made: no task starts, what was made is kept and named, exit 1" {
    const r = try Rig.init(.{ .script = both });
    defer r.deinit();
    try r.repo.sh(r.repo.root, "git branch cx/wf-plan-t2");
    try testing.expectEqual(@as(u8, 1), try r.run(.sdd, two));
    errdefer std.debug.print("{s}\n{s}\n", .{ r.stdout(), r.stderr() });
    const wf = try r.repo.path("repo/.worktrees/wf-plan");
    try testing.expect(has(r.stderr(), "cx: the worktree wf-plan-t2 could not be made: the name or its branch is taken\n"));
    try testing.expect(!has(r.stderr(), "implementing"));
    try testing.expect(std.mem.endsWith(u8, r.stdout(), try std.fmt.allocPrint(r.a(),
        \\ 1  NOT_RUN             0 commit(s)  One
        \\ 2  NOT_RUN             0 commit(s)  Two
        \\kept: cx/wf-plan ({s})
        \\kept: cx/wf-plan-t1 ({s}-t1)
        \\
    , .{ wf, wf })));
}

test "M4b-1 R16, R20: a cancel before a task's review or its fix turn ends it CANCELLED; nothing is merged and its tree is kept" {
    const Case = struct { at: []const u8, script: []const u8, check: ?[]const u8 = null, commits: []const u8, never: []const u8 };
    for ([_]Case{
        .{ .at = "task 1: reviewing\n", .script = both, .commits = "1 commit(s)", .never = "review approved" },
        .{ .at = "task 1: fixing (1/2)\n", .script = both ++ says("Fix task 1 of", "DONE"), .check = "false", .commits = "0 commit(s)", .never = "fixing (2/2)" },
    }) |case| {
        const r = try Rig.init(.{ .script = case.script, .check = case.check });
        defer r.deinit();
        r.cancelAt(case.at);
        try testing.expectEqual(@as(u8, 1), try r.run(.sdd, "### Task 1: One\nWrite one.txt.\n"));
        errdefer std.debug.print("{s}\n{s}\n", .{ r.stdout(), r.stderr() });
        try testing.expect(has(r.stdout(), try std.fmt.allocPrint(r.a(), " 1  CANCELLED           {s}  One\n", .{case.commits})));
        try testing.expect(!has(r.stderr(), case.never));
        try testing.expect(!has(r.stderr(), "merged"));
        try testing.expect(r.repo.exists("repo/.worktrees/wf-plan-t1/one.txt"));
    }
}
