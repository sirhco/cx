//! The steps of one `tdd` task (M4b-2 R6–R9, R11, R13, R15) through real turns on the fake
//! provider, in a temp repository's worktree, with `Rig.checkSequence`'s check.
const std = @import("std");
const steps = @import("steps.zig");
const report = @import("report.zig");
const plan_file = @import("plan_file.zig");
const red_diff = @import("red_diff.zig");
const tdd_steps = @import("tdd_steps.zig");
const rig_mod = @import("test_rig.zig");
const Rig = rig_mod.Rig;
const writes = rig_mod.writes;
const runs = rig_mod.runs;
const says = rig_mod.says;
const approves = rig_mod.approves;
const rejects = rig_mod.rejects;

const testing = std.testing;

/// The test turn writes `greet_test.txt` and says DONE.
pub const test_turn = writes("Test task 1 of", "greet_test.txt", "expects greet") ++ says("Test task 1 of", "DONE");
/// The judge approves.
pub const genuine = approves("Judge task 1 of");
/// The implement turn writes `greet.txt` and says DONE.
pub const implement_turn = writes("Implement task 1 of", "greet.txt", "hello") ++ says("Implement task 1 of", "DONE");
/// Red, genuine, green.
pub const full = test_turn ++ genuine ++ implement_turn;

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

fn hasTool(q: rig_mod.Request, name: []const u8) bool {
    for (q.tools) |t| if (std.mem.eql(u8, t, name)) return true;
    return false;
}

const one: plan_file.Task = .{ .number = 1, .title = "Add a greeting", .body = "Write greet.txt with hello." };

fn runOne(r: *Rig, tree: steps.Tree) !report.TaskRun {
    var tr: report.TaskRun = .{ .number = one.number, .title = one.title };
    try tdd_steps.runTask(&r.ctx, one, tree, &tr);
    return tr;
}

fn short(r: *Rig, tree: steps.Tree, rev: []const u8) ![]const u8 {
    return std.mem.trimEnd(u8, try r.repo.shOut(tree.made.path, try std.fmt.allocPrint(r.a(), "git rev-parse --short {s}", .{rev})), "\n");
}

/// The titles of the workflow session's children that run `agent_name`, each followed by `;`.
fn titles(r: *Rig, agent_name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (try r.rt.store.children(r.a(), r.rt.root, r.conv.sess.id, agent_name, 10)) |id| {
        try out.print(r.a(), "{s};", .{(try r.rt.store.childMeta(r.a(), r.rt.root, id)).?.title});
    }
    return out.items;
}

test "M4b-2 R6, R7, R8, R11: red, genuine, green: DONE with two commits; the turns' agents, requests and titles" {
    const r = try Rig.init(.{ .script = full });
    defer r.deinit();
    try r.checkSequence("fp");
    const tree = try r.tree("wf-plan");
    const tr = try runOne(r, tree);
    try testing.expectEqual(report.Status.done, tr.status);
    try testing.expectEqual(@as(u32, 2), tr.commits);
    try testing.expectEqualStrings("task 1: Add a greeting\ntask 1: failing test: Add a greeting\none\n", try r.repo.shOut(tree.made.path, "git log --format=%s"));
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(),
        \\task 1: writing test (1/3)
        \\task 1: checking
        \\task 1: test fails
        \\task 1: judging
        \\task 1: judge: genuine
        \\task 1: committed {s}
        \\task 1: implementing
        \\task 1: checking
        \\task 1: check passed
        \\task 1: committed {s}
        \\task 1: DONE
        \\
    , .{ try short(r, tree, "HEAD~1"), try short(r, tree, "HEAD") }), r.stderr());
    // R6: the test and implement turns are `general`'s, the judge `explore`'s.
    const tests = try r.requests("Test task 1 of");
    try testing.expectEqual(@as(usize, 2), tests.len);
    try testing.expect(hasTool(tests[0], "write") and hasTool(tests[0], "shell"));
    const judged = try r.requests("Judge task 1 of");
    try testing.expectEqual(@as(usize, 1), judged.len);
    try testing.expect(hasTool(judged[0], "read") and !hasTool(judged[0], "write") and !hasTool(judged[0], "shell"));
    // R8: the new, untracked test file was staged for the judge's diff.
    try testing.expect(has(judged[0].last_user, "<diff>\n"));
    try testing.expect(has(judged[0].last_user, "+++ b/greet_test.txt\n"));
    try testing.expect(has(judged[0].last_user, "+expects greet"));
    try testing.expect(has(judged[0].last_user, "<check_output>\nFAIL: run 1: greet is not defined\n"));
    // R6: the implement turn gets the red commit's diff.
    const impl = (try r.requests("Implement task 1 of"))[0].last_user;
    try testing.expect(has(impl, "+expects greet"));
    try testing.expect(has(impl, "Do not change or remove the lines this diff adds"));
    const general = try titles(r, "general");
    try testing.expect(has(general, "task 1: test;") and has(general, "task 1: implement;"));
    try testing.expectEqualStrings("task 1: judge;", try titles(r, "explore"));
}

test "M4b-2 R7, R11: a test that passes, then a genuine red on try 2; the first try's work stays and is committed" {
    const r = try Rig.init(.{ .script = writes("Test task 1 of", "a_test.txt", "x") ++ says("Test task 1 of", "DONE") ++
        writes("Test task 1 of", "b_test.txt", "y") ++ says("Test task 1 of", "DONE") ++ genuine ++ implement_turn });
    defer r.deinit();
    try r.checkSequence("pfp");
    const tree = try r.tree("wf-plan");
    const tr = try runOne(r, tree);
    try testing.expectEqual(report.Status.done, tr.status);
    try testing.expect(std.mem.startsWith(u8, r.stderr(), "task 1: writing test (1/3)\ntask 1: checking\ntask 1: test passes\ntask 1: writing test (2/3)\ntask 1: checking\ntask 1: test fails\n"));
    const tests = try r.requests("Test task 1 of");
    try testing.expectEqual(@as(usize, 4), tests.len);
    try testing.expect(!has(tests[0].last_user, "<findings>\n"));
    try testing.expect(has(tests[2].last_user, "<findings>\n- " ++ tdd_steps.passed_finding ++ "\n</findings>"));
    try testing.expectEqualStrings("a_test.txt\nb_test.txt\n", try r.repo.shOut(tree.made.path, "git show --name-only --format= HEAD~1"));
}

test "M4b-2 R7, R11: a red check that times out is a try with its finding" {
    const r = try Rig.init(.{ .script = test_turn ++ says("Test task 1 of", "DONE") ++ genuine ++ implement_turn });
    defer r.deinit();
    try r.checkSequence("tfp");
    r.ctx.check_timeout_s = 1;
    const tr = try runOne(r, try r.tree("wf-plan"));
    try testing.expectEqual(report.Status.done, tr.status);
    try testing.expect(has(r.stderr(), "task 1: checking\ntask 1: check timed out\ntask 1: writing test (2/3)\n"));
    const retry = (try r.requests("Test task 1 of"))[2].last_user;
    try testing.expect(has(retry, "<findings>\n- the check ran longer than 1 s and was stopped\n</findings>"));
}

test "M4b-2 R7, R11: a red check that cannot start ends the task FAILED with the start error, and only the status line" {
    const r = try Rig.init(.{ .script = runs("Test task 1 of", "chmod 000 .") ++ says("Test task 1 of", "DONE") });
    defer r.deinit();
    // `chmod 000` does not stop root.
    if (std.mem.eql(u8, try r.repo.shOut(r.repo.base, "id -u"), "0\n")) return error.SkipZigTest;
    try r.checkSequence("fp");
    const tree = try r.tree("wf-plan");
    // Before `r.deinit` (defers run last first): the tree can be deleted again.
    defer r.repo.sh(r.repo.base, "chmod 755 repo/.worktrees/wf-plan") catch {};
    const tr = try runOne(r, tree);
    try testing.expectEqual(report.Status.failed, tr.status);
    try testing.expect(std.mem.startsWith(u8, tr.noteAt(0), "the check could not start: "));
    try testing.expectEqualStrings("task 1: writing test (1/3)\ntask 1: checking\ntask 1: FAILED\n", r.stderr());
    try testing.expectEqual(@as(usize, 0), (try r.requests("Judge task 1 of")).len);
}

test "M4b-2 R6, R7: a judge turn that hits its step limit is still read for a verdict" {
    // `explore` gets one step: the judge's only reply is its last, with a verdict and a call.
    const capped_judge = "{\"match\":\"Judge task 1 of\",\"text\":\"Genuine.\\n{\\\"approved\\\": true, \\\"findings\\\": []}\",\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"greet_test.txt\"}}]}\n";
    const r = try Rig.init(.{ .config = "{\"model\":\"fake/m\",\"agent\":{\"explore\":{\"steps\":1}}}", .script = test_turn ++ capped_judge ++ implement_turn });
    defer r.deinit();
    try r.checkSequence("fp");
    const tr = try runOne(r, try r.tree("wf-plan"));
    try testing.expectEqual(report.Status.done, tr.status);
    try testing.expect(has(r.stderr(), "task 1: judging\ntask 1: judge: genuine\n"));
    try testing.expectEqual(@as(usize, 1), (try r.requests("Judge task 1 of")).len);
}

test "M4b-2 R7, R11: a judge's findings, or no verdict, reach the next try's prompt" {
    {
        const r = try Rig.init(.{ .script = test_turn ++ rejects("Judge task 1 of", "the test imports the wrong module") ++
            says("Test task 1 of", "DONE") ++ genuine ++ implement_turn });
        defer r.deinit();
        try r.checkSequence("ffp");
        const tr = try runOne(r, try r.tree("wf-plan"));
        try testing.expectEqual(report.Status.done, tr.status);
        try testing.expect(has(r.stderr(), "task 1: judging\ntask 1: judge: 1 findings\ntask 1: writing test (2/3)\n"));
        try testing.expect(has((try r.requests("Test task 1 of"))[2].last_user, "<findings>\n- the test imports the wrong module\n</findings>"));
    }
    const no_verdict = "{\"match\":\"Judge task 1 of\",\"text\":\"Hard to say.\"}\n";
    const r = try Rig.init(.{ .script = test_turn ++ no_verdict ++ says("Test task 1 of", "DONE") ++ genuine ++ implement_turn });
    defer r.deinit();
    try r.checkSequence("ffp");
    const tr = try runOne(r, try r.tree("wf-plan"));
    try testing.expectEqual(report.Status.done, tr.status);
    try testing.expect(has(r.stderr(), "task 1: judge: 0 findings\ntask 1: writing test (2/3)\n"));
    try testing.expect(has((try r.requests("Test task 1 of"))[2].last_user, "<findings>\n- " ++ tdd_steps.no_verdict_finding ++ "\n</findings>"));
}

test "M4b-2 R7, R11: three tries without a genuine red end NO_RED with no commit" {
    const r = try Rig.init(.{ .script = says("Test task 1 of", "DONE") ++ says("Test task 1 of", "DONE") ++ says("Test task 1 of", "DONE") });
    defer r.deinit();
    try r.checkSequence("ppp");
    const tree = try r.tree("wf-plan");
    const tr = try runOne(r, tree);
    try testing.expectEqual(report.Status.no_red, tr.status);
    try testing.expectEqual(@as(u32, 0), tr.commits);
    try testing.expectEqualStrings(tdd_steps.no_red_note, tr.noteAt(0));
    try testing.expect(std.mem.endsWith(u8, r.stderr(), "task 1: writing test (3/3)\ntask 1: checking\ntask 1: test passes\ntask 1: NO_RED\n"));
    try testing.expectEqual(@as(usize, 3), (try r.requests("Test task 1 of")).len);
    try testing.expectEqualStrings("one\n", try r.repo.shOut(tree.made.path, "git log --format=%s"));
}

test "M4b-2 R7: a flaky check that fails with nothing staged, and a judge that approves, is NO_RED: the test turn changed nothing" {
    const r = try Rig.init(.{ .script = says("Test task 1 of", "DONE") ++ genuine });
    defer r.deinit();
    try r.checkSequence("f");
    const tr = try runOne(r, try r.tree("wf-plan"));
    try testing.expectEqual(report.Status.no_red, tr.status);
    try testing.expectEqualStrings(tdd_steps.nothing_staged_note, tr.noteAt(0));
    try testing.expectEqual(@as(u32, 0), tr.commits);
    try testing.expect(std.mem.endsWith(u8, r.stderr(), "task 1: judge: genuine\ntask 1: no changes\ntask 1: NO_RED\n"));
}

test "M4b-2 R7: a bad test status, a failed judge turn, and a bad implement status end the task so" {
    {
        const r = try Rig.init(.{ .script = says("Test task 1 of", "BLOCKED") });
        defer r.deinit();
        try r.checkSequence("fp");
        const tr = try runOne(r, try r.tree("wf-plan"));
        try testing.expectEqual(report.Status.blocked, tr.status);
        try testing.expectEqualStrings("task 1: writing test (1/3)\ntask 1: BLOCKED\n", r.stderr());
    }
    {
        const failing_judge = "{\"match\":\"Judge task 1 of\",\"fail\":{\"status\":400,\"body\":\"bad request\"}}\n";
        const r = try Rig.init(.{ .script = test_turn ++ failing_judge });
        defer r.deinit();
        try r.checkSequence("fp");
        const tr = try runOne(r, try r.tree("wf-plan"));
        try testing.expectEqual(report.Status.failed, tr.status);
        try testing.expectEqual(@as(u32, 0), tr.commits);
        try testing.expect(std.mem.endsWith(u8, r.stderr(), "task 1: judging\ntask 1: FAILED\n"));
        try testing.expectEqual(@as(usize, 0), (try r.requests("Implement task 1 of")).len);
    }
    const r = try Rig.init(.{ .script = test_turn ++ genuine ++ says("Implement task 1 of", "NEEDS_CONTEXT") });
    defer r.deinit();
    try r.checkSequence("fp");
    const tree = try r.tree("wf-plan");
    const tr = try runOne(r, tree);
    try testing.expectEqual(report.Status.needs_context, tr.status);
    // The red commit stays.
    try testing.expectEqual(@as(u32, 1), tr.commits);
    try testing.expectEqualStrings("task 1: failing test: Add a greeting\n", try r.repo.shOut(tree.made.path, "git log -1 --format=%s"));
    try testing.expect(std.mem.endsWith(u8, r.stderr(), "task 1: implementing\ntask 1: NEEDS_CONTEXT\n"));
}

test "M4b-2 R6, R7: a check that still fails after 2 fixes is CHECK_FAILED; the red commit stays; the fix turns get the red diff and the output" {
    const r = try Rig.init(.{ .script = test_turn ++ genuine ++ says("Implement task 1 of", "DONE") ++ says("Fix task 1 of", "DONE") ++ says("Fix task 1 of", "DONE") });
    defer r.deinit();
    try r.checkSequence("ffff");
    const tree = try r.tree("wf-plan");
    const tr = try runOne(r, tree);
    try testing.expectEqual(report.Status.check_failed, tr.status);
    try testing.expectEqual(@as(u32, 1), tr.commits);
    try testing.expectEqualStrings("the check failed after 2 fixes", tr.noteAt(0));
    try testing.expect(std.mem.endsWith(u8, r.stderr(), "task 1: fixing (2/2)\ntask 1: checking\ntask 1: check failed\ntask 1: CHECK_FAILED\n"));
    const fixes = try r.requests("Fix task 1 of");
    try testing.expectEqual(@as(usize, 2), fixes.len);
    try testing.expect(has(fixes[0].last_user, "+expects greet"));
    try testing.expect(has(fixes[0].last_user, "<check_output>\nFAIL: run 2: greet is not defined\n"));
    try testing.expect(has(try titles(r, "general"), "task 1: fix;"));
    try testing.expectEqualStrings("task 1: failing test: Add a greeting\n", try r.repo.shOut(tree.made.path, "git log -1 --format=%s"));
}

test "M4b-2 R7, R9, R11: a green that changes a test line fails the guard; a fix that puts it back passes it; prefixes from the user's config change nothing" {
    // R9: `diff.noprefix` and `diff.mnemonicPrefix` as the user's settings. Not in the
    // repository's config: cx's git safety check (`permissions/git_repo`) refuses a repository
    // whose config sets them. `shared.git_env.clean` keeps `GIT_CONFIG_COUNT/KEY_*/VALUE_*`, and
    // `steps.Ctx.git()` uses the runtime's env, which is the rig's.
    const r = try Rig.init(.{
        .script = test_turn ++ genuine ++
            runs("Implement task 1 of", "printf changed > greet_test.txt && printf hello > greet.txt") ++ says("Implement task 1 of", "DONE") ++
            runs("Fix task 1 of", "printf 'expects greet' > greet_test.txt") ++ says("Fix task 1 of", "DONE"),
        .env = &.{
            .{ "GIT_CONFIG_COUNT", "2" },
            .{ "GIT_CONFIG_KEY_0", "diff.noprefix" },
            .{ "GIT_CONFIG_VALUE_0", "true" },
            .{ "GIT_CONFIG_KEY_1", "diff.mnemonicPrefix" },
            .{ "GIT_CONFIG_VALUE_1", "true" },
        },
    });
    defer r.deinit();
    // The settings do reach git: a plain `git diff` of the rig's repository has no `b/`.
    try r.repo.sh(r.repo.root, "echo two >> a");
    try testing.expect(has(try r.repo.shOut(r.repo.root, "git diff"), "+++ a\n"));
    try r.repo.sh(r.repo.root, "git checkout -q -- a");
    try r.checkSequence("fpp");
    const tree = try r.tree("wf-plan");
    const tr = try runOne(r, tree);
    try testing.expectEqual(report.Status.done, tr.status);
    try testing.expectEqual(@as(u32, 2), tr.commits);
    try testing.expect(has(r.stderr(), "task 1: implementing\ntask 1: checking\ntask 1: check passed\ntask 1: test lines changed\ntask 1: fixing (1/2)\ntask 1: checking\ntask 1: check passed\ntask 1: committed "));
    const fix = (try r.requests("Fix task 1 of"))[0].last_user;
    try testing.expect(has(fix, "<findings>\n- " ++ red_diff.changed_text ++ "greet_test.txt\n</findings>"));
    try testing.expect(!has(fix, "<check_output>\n"));
    try testing.expectEqualStrings("expects greet", try r.repo.shOut(tree.made.path, "cat greet_test.txt"));
    // The green commit holds the implementation only.
    try testing.expectEqualStrings("greet.txt\n", try r.repo.shOut(tree.made.path, "git show --name-only --format= HEAD"));
}

test "M4b-2 R7, R9: a green that keeps changing a test line ends FAILED: the test was changed; the red commit stays" {
    const r = try Rig.init(.{ .script = test_turn ++ genuine ++
        runs("Implement task 1 of", "printf changed > greet_test.txt") ++ says("Implement task 1 of", "DONE") ++
        says("Fix task 1 of", "DONE") ++ says("Fix task 1 of", "DONE") });
    defer r.deinit();
    try r.checkSequence("fppp");
    const tr = try runOne(r, try r.tree("wf-plan"));
    try testing.expectEqual(report.Status.failed, tr.status);
    try testing.expectEqualStrings(tdd_steps.test_changed_note, tr.noteAt(0));
    try testing.expectEqual(@as(u32, 1), tr.commits);
    try testing.expect(std.mem.endsWith(u8, r.stderr(), "task 1: fixing (2/2)\ntask 1: checking\ntask 1: check passed\ntask 1: test lines changed\ntask 1: FAILED\n"));
}

test "M4b-2 R9: a red diff over 1 MiB, or with 4,097 blocks, ends FAILED with its note before any implement turn" {
    {
        const r = try Rig.init(.{ .script = runs("Test task 1 of", "seq 1 200000 > huge_test.txt") ++ says("Test task 1 of", "DONE") ++ genuine });
        defer r.deinit();
        try r.checkSequence("f");
        const tr = try runOne(r, try r.tree("wf-plan"));
        try testing.expectEqual(report.Status.failed, tr.status);
        try testing.expectEqualStrings(tdd_steps.too_large_note, tr.noteAt(0));
        try testing.expectEqual(@as(u32, 1), tr.commits);
        try testing.expectEqual(@as(usize, 0), (try r.requests("Implement task 1 of")).len);
    }
    const r = try Rig.init(.{ .script = runs("Test task 1 of", "seq 1 8194 | sed 's/[02468]$/x&/' > f.txt") ++ says("Test task 1 of", "DONE") ++ genuine });
    defer r.deinit();
    // 8,194 lines; the turn changes every second one: 4,097 hunks of one added line each.
    try r.repo.sh(r.repo.root, "seq 1 8194 > f.txt && git add f.txt && git commit -qm f");
    try r.checkSequence("f");
    const tr = try runOne(r, try r.tree("wf-plan"));
    try testing.expectEqual(report.Status.failed, tr.status);
    try testing.expectEqualStrings(tdd_steps.too_many_blocks_note, tr.noteAt(0));
    try testing.expectEqual(@as(usize, 0), (try r.requests("Implement task 1 of")).len);
    try testing.expect(std.mem.endsWith(u8, r.stderr(), "task 1: FAILED\n"));
}

test "M4b-2 R13: a cancel during the test turn, the red check, the judge, the implement turn or the green check ends the task CANCELLED" {
    // The flag is set the moment the line is written: the next step sees it.
    const Case = struct { line: []const u8, commits: u32 };
    for ([_]Case{
        .{ .line = "task 1: writing test (1/3)\n", .commits = 0 },
        .{ .line = "task 1: writing test (1/3)\ntask 1: checking\n", .commits = 0 },
        .{ .line = "task 1: judging\n", .commits = 0 },
        .{ .line = "task 1: implementing\n", .commits = 1 },
        .{ .line = "task 1: implementing\ntask 1: checking\n", .commits = 1 },
    }) |x| {
        const r = try Rig.init(.{ .script = full });
        defer r.deinit();
        try r.checkSequence("ff");
        r.cancelAt(x.line);
        const tr = try runOne(r, try r.tree("wf-plan"));
        errdefer std.debug.print("{s}\n---\n{s}\n", .{ x.line, r.stderr() });
        try testing.expectEqual(report.Status.cancelled, tr.status);
        try testing.expectEqual(x.commits, tr.commits);
        try testing.expect(has(r.stderr(), x.line));
        try testing.expect(std.mem.endsWith(u8, r.stderr(), "task 1: CANCELLED\n"));
    }
}

/// R15: the task in a task of its own; true when the `std.Io` cancel that ended it is still
/// pending once `runTask` has returned.
fn taskLeavesCancel(r: *Rig, tree: steps.Tree, tr: *report.TaskRun) bool {
    tdd_steps.runTask(&r.ctx, one, tree, tr) catch return false;
    std.testing.io.checkCancel() catch return true;
    return false;
}

test "M4b-2 R15: a std.Io cancel that ends tdd_steps.runTask is still pending when it returns" {
    const r = try Rig.init(.{ .script = full });
    defer r.deinit();
    try r.checkSequence("c");
    const tree = try r.tree("wf-plan");
    var tr: report.TaskRun = .{ .number = one.number, .title = one.title };
    var task = try testing.io.concurrent(taskLeavesCancel, .{ r, tree, &tr });
    r.waitFor(&.{"checking"}) catch |e| {
        _ = task.cancel(testing.io);
        return e;
    };
    try testing.expect(task.cancel(testing.io));
    try testing.expectEqual(report.Status.cancelled, tr.status);
    try testing.expect(std.mem.endsWith(u8, r.stderr(), "task 1: checking\ntask 1: CANCELLED\n"));
    try testing.expect(!r.rt.cancel.load(.acquire));
}

test "C1 R34: a cancel during the test guard ends the task CANCELLED before its verdict" {
    // The implement turn changes a test line, so a guard that ran to the end would say so.
    const r = try Rig.init(.{ .script = test_turn ++ genuine ++
        runs("Implement task 1 of", "printf changed > greet_test.txt && printf hello > greet.txt") ++ says("Implement task 1 of", "DONE") });
    defer r.deinit();
    try r.checkSequence("fp");
    // Set as `check passed` is written, just before the guard runs.
    r.cancelAt("task 1: check passed\n");
    const tr = try runOne(r, try r.tree("wf-plan"));
    errdefer std.debug.print("{s}\n", .{r.stderr()});
    try testing.expectEqual(report.Status.cancelled, tr.status);
    try testing.expectEqual(@as(u32, 1), tr.commits);
    try testing.expect(std.mem.endsWith(u8, r.stderr(), "task 1: check passed\ntask 1: CANCELLED\n"));
}
