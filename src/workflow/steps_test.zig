//! The steps of one task (M4b-1 R7–R10, R15, R16, R21, R22, R26) through real turns on the fake
//! provider, in a temp repository's worktree.
const std = @import("std");
const steps = @import("steps.zig");
const report = @import("report.zig");
const plan_file = @import("plan_file.zig");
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

fn hasTool(q: rig_mod.Request, name: []const u8) bool {
    for (q.tools) |t| if (std.mem.eql(u8, t, name)) return true;
    return false;
}

const one: plan_file.Task = .{ .number = 1, .title = "Add one", .body = "Write one.txt with 1." };

fn run(r: *Rig, tree: steps.Tree, with_review: bool) !report.TaskRun {
    var tr: report.TaskRun = .{ .number = one.number, .title = one.title };
    try steps.runTask(&r.ctx, one, tree, with_review, &tr);
    return tr;
}

fn shortHead(r: *Rig, tree: steps.Tree) ![]const u8 {
    return std.mem.trimEnd(u8, try r.repo.shOut(tree.made.path, "git rev-parse --short HEAD"), "\n");
}

test "M4b-1 R7, R9, R15, R21: implement, check, commit; the implementer's request; one child session per turn" {
    const r = try Rig.init(.{ .script = writes("Implement task 1 of", "one.txt", "1") ++ says("Implement task 1 of", "DONE"), .check = "test -f one.txt" });
    defer r.deinit();
    const tree = try r.tree("wf-plan");
    const tr = try run(r, tree, false);
    try testing.expectEqual(report.Status.done, tr.status);
    try testing.expectEqual(@as(u32, 1), tr.commits);
    try testing.expectEqualStrings("task 1: Add one\n", try r.repo.shOut(tree.made.path, "git log -1 --format=%s"));
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(), "task 1: implementing\ntask 1: checking\ntask 1: check passed\ntask 1: committed {s}\ntask 1: DONE\n", .{try shortHead(r, tree)}), r.stderr());
    // R7: `general`'s tools; the tree is the turn's folder, and the prompt names it.
    const reqs = try r.requests("Implement task 1 of");
    try testing.expectEqual(@as(usize, 2), reqs.len);
    try testing.expect(hasTool(reqs[0], "write") and hasTool(reqs[0], "shell"));
    try testing.expect(has(reqs[0].last_user, tree.made.path));
    try testing.expectEqualStrings("m", reqs[0].model);
    // R21: a child of the workflow session, with the agent, the title and the tree.
    const kids = try r.rt.store.children(r.a(), r.rt.root, r.conv.sess.id, "general", 10);
    try testing.expectEqual(@as(usize, 1), kids.len);
    const meta = (try r.rt.store.childMeta(r.a(), r.rt.root, kids[0])).?;
    try testing.expectEqualStrings("task 1: implement", meta.title);
    try testing.expectEqualStrings("wf-plan", meta.worktree);
    try testing.expectEqualStrings(tree.made.path, meta.worktree_path);
    try testing.expectEqualStrings(tree.made.id, meta.worktree_id);
    try testing.expectEqualStrings("workflow", (try r.rt.store.childMeta(r.a(), r.rt.root, r.conv.sess.id)).?.agent);
}

test "M4b-1 R9: work with no changes makes no commit and gets the note" {
    const r = try Rig.init(.{ .script = says("Implement task 1 of", "DONE") });
    defer r.deinit();
    const tree = try r.tree("wf-plan");
    const tr = try run(r, tree, false);
    try testing.expectEqual(report.Status.done, tr.status);
    try testing.expectEqual(@as(u32, 0), tr.commits);
    try testing.expectEqualStrings("no changes", tr.noteAt(0));
    try testing.expectEqualStrings("task 1: implementing\ntask 1: no changes\ntask 1: DONE\n", r.stderr());
}

test "M4b-1 R8: no status line, and a turn at its step limit, are NEEDS_CONTEXT with their notes" {
    {
        const r = try Rig.init(.{ .script = "{\"match\":\"Implement task 1 of\",\"text\":\"I did some of it.\"}\n" });
        defer r.deinit();
        const tr = try run(r, try r.tree("wf-plan"), false);
        try testing.expectEqual(report.Status.needs_context, tr.status);
        try testing.expectEqualStrings("no status line", tr.noteAt(0));
        try testing.expectEqual(@as(u32, 0), tr.commits);
    }
    const r = try Rig.init(.{ .config = "{\"model\":\"fake/m\",\"max_steps\":1}", .script = writes("Implement task 1 of", "one.txt", "1") ++ says("Implement task 1 of", "DONE") });
    defer r.deinit();
    const tr = try run(r, try r.tree("wf-plan"), false);
    try testing.expectEqual(report.Status.needs_context, tr.status);
    try testing.expectEqualStrings("step limit", tr.noteAt(0));
    try testing.expectEqualStrings("task 1: implementing\ntask 1: NEEDS_CONTEXT\n", r.stderr());
}

test "M4b-1 R10, R15: a failed check's fix turn gets at most 16 KiB of its output, cleaned and redacted; then the check passes" {
    const secret = "sk-ant-workflow-secret-0123456789";
    const r = try Rig.init(.{
        .script = says("Implement task 1 of", "DONE") ++ writes("Fix task 1 of", "fixed.txt", "ok") ++ says("Fix task 1 of", "DONE"),
        .check = "printf 'start\\033[2J\\n'; head -c 40000 /dev/zero | tr '\\0' x; echo; echo key=$ANTHROPIC_API_KEY; test -f fixed.txt",
        .env = &.{.{ "ANTHROPIC_API_KEY", secret }},
    });
    defer r.deinit();
    const tree = try r.tree("wf-plan");
    const tr = try run(r, tree, false);
    try testing.expectEqual(report.Status.done, tr.status);
    try testing.expectEqual(@as(u32, 1), tr.commits);
    try testing.expect(has(r.stderr(), "task 1: check failed\ntask 1: fixing (1/2)\ntask 1: checking\ntask 1: check passed\n"));
    const fix = (try r.requests("Fix task 1 of"))[0].last_user;
    try testing.expect(!has(fix, secret));
    try testing.expect(has(fix, "key=[REDACTED]"));
    const start = std.mem.indexOf(u8, fix, "<check_output>\n").? + "<check_output>\n".len;
    const end = std.mem.indexOf(u8, fix, "\n</check_output>").?;
    try testing.expect(end - start <= 16 * 1024);
    for (fix[start..end]) |c| try testing.expect(c >= 0x20 or c == '\n' or c == '\t');
}

test "M4b-1 R15: two failed fixes end the task CHECK_FAILED with no commit" {
    const r = try Rig.init(.{
        .script = writes("Implement task 1 of", "one.txt", "1") ++ says("Implement task 1 of", "DONE") ++ says("Fix task 1 of", "DONE") ++ says("Fix task 1 of", "DONE"),
        .check = "false",
    });
    defer r.deinit();
    const tree = try r.tree("wf-plan");
    const tr = try run(r, tree, false);
    try testing.expectEqual(report.Status.check_failed, tr.status);
    try testing.expectEqual(@as(u32, 0), tr.commits);
    try testing.expect(has(r.stderr(), "task 1: fixing (2/2)\ntask 1: checking\ntask 1: check failed\ntask 1: CHECK_FAILED\n"));
    // The work stays in the tree, not committed.
    try testing.expectEqualStrings("?? one.txt\n", try r.repo.shOut(tree.made.path, "git status --porcelain"));
}

test "M4b-1 R15: a fix that says BLOCKED ends the task BLOCKED" {
    const r = try Rig.init(.{ .script = says("Implement task 1 of", "DONE_WITH_CONCERNS") ++ says("Fix task 1 of", "BLOCKED"), .check = "false" });
    defer r.deinit();
    const tr = try run(r, try r.tree("wf-plan"), false);
    try testing.expectEqual(report.Status.blocked, tr.status);
    try testing.expectEqual(@as(u32, 0), tr.commits);
}

test "M4b-1 R7, R16, R26: the reviewer runs explore with its own model, gets the cut diff with its note, and approves" {
    const r = try Rig.init(.{
        .config = "{\"model\":\"fake/m\",\"agent\":{\"explore\":{\"model\":\"fake/r\"}}}",
        // About 110 KB of new lines: the diff is cut.
        .script = runs("Implement task 1 of", "seq 1 20000 > big.txt") ++
            says("Implement task 1 of", "DONE_WITH_CONCERNS") ++ approves("Review task 1 of"),
    });
    defer r.deinit();
    const tree = try r.tree("wf-plan-t1");
    const tr = try run(r, tree, true);
    try testing.expectEqual(report.Status.done_with_concerns, tr.status);
    try testing.expect(has(r.stderr(), "task 1: reviewing\ntask 1: review approved\ntask 1: DONE_WITH_CONCERNS\n"));
    const rev = (try r.requests("Review task 1 of"))[0];
    try testing.expectEqualStrings("r", rev.model);
    try testing.expect(hasTool(rev, "read") and !hasTool(rev, "write") and !hasTool(rev, "shell"));
    try testing.expect(has(rev.last_user, "+1\n+2\n+3\n"));
    try testing.expect(has(rev.last_user, "Note: the diff is cut: "));
    const kids = try r.rt.store.children(r.a(), r.rt.root, r.conv.sess.id, "explore", 10);
    try testing.expectEqual(@as(usize, 1), kids.len);
}

test "M4b-1 R16: findings, a fix, then approval is DONE; not approved after 3 reviews is DONE_WITH_CONCERNS" {
    {
        const r = try Rig.init(.{ .script = writes("Implement task 1 of", "one.txt", "1") ++ says("Implement task 1 of", "DONE") ++
            rig_mod.rejects("Review task 1 of", "one.txt lacks a newline") ++ writes("Fix task 1 of", "two.txt", "2") ++ says("Fix task 1 of", "DONE") ++ approves("Review task 1 of") });
        defer r.deinit();
        const tr = try run(r, try r.tree("wf-plan-t1"), true);
        try testing.expectEqual(report.Status.done, tr.status);
        try testing.expectEqual(@as(u32, 2), tr.commits);
        try testing.expect(has(r.stderr(), "task 1: review: 1 findings\ntask 1: fixing (1/2)\n"));
        try testing.expect(has((try r.requests("Fix task 1 of"))[0].last_user, "<findings>\n- one.txt lacks a newline\n</findings>"));
    }
    const r = try Rig.init(.{ .script = says("Implement task 1 of", "DONE") ++ rejects3 });
    defer r.deinit();
    const tr = try run(r, try r.tree("wf-plan-t1"), true);
    try testing.expectEqual(report.Status.done_with_concerns, tr.status);
    try testing.expectEqual(@as(usize, 3), (try r.requests("Review task 1 of")).len);
    try testing.expectEqualStrings("no changes", tr.noteAt(0));
    try testing.expect(tr.hasNote("not approved after 3 reviews"));
    try testing.expect(tr.hasNote("finding: still wrong"));
}

test "M4b-1 R16: a review that does not approve and gives no findings still gives the fix turn a finding" {
    const rejects_bare = "{\"match\":\"Review task 1 of\",\"text\":\"No.\\n{\\\"approved\\\": false, \\\"findings\\\": []}\"}\n";
    const r = try Rig.init(.{ .script = writes("Implement task 1 of", "one.txt", "1") ++ says("Implement task 1 of", "DONE") ++
        rejects_bare ++ writes("Fix task 1 of", "two.txt", "2") ++ says("Fix task 1 of", "DONE") ++ approves("Review task 1 of") });
    defer r.deinit();
    const tr = try run(r, try r.tree("wf-plan-t1"), true);
    try testing.expectEqual(report.Status.done, tr.status);
    try testing.expect(has(r.stderr(), "task 1: review: 0 findings\ntask 1: fixing (1/2)\n"));
    try testing.expect(has((try r.requests("Fix task 1 of"))[0].last_user, "<findings>\n- " ++ steps.no_findings_text ++ "\n</findings>"));
}

test "M4b-1: git's failure text in a task's note is redacted with every credential cx knows of" {
    const secret = "sk-ant-workflow-secret-0123456789";
    const r = try Rig.init(.{ .script = "", .env = &.{.{ "ANTHROPIC_API_KEY", secret }} });
    defer r.deinit();
    try r.ctx.loadSecrets(r.a());
    var g = r.ctx.git();
    try testing.expectError(error.Failed, g.run(r.a(), r.rt.root, &.{ "rev-parse", secret }, .read));
    try testing.expect(has(g.why, "[REDACTED]"));
    try testing.expect(!has(g.why, secret));
}

/// Three reviews that do not approve, with the two fixes between them.
const rejects3 = rig_mod.rejects("Review task 1 of", "still wrong") ++ says("Fix task 1 of", "DONE") ++
    rig_mod.rejects("Review task 1 of", "still wrong") ++ says("Fix task 1 of", "DONE") ++
    rig_mod.rejects("Review task 1 of", "still wrong");

test "M4b-1 R22: without --yes a write is denied and the turn goes on; with --yes a dangerous call is still denied" {
    {
        const r = try Rig.init(.{ .yes = false, .mode = .ask, .script = writes("Implement task 1 of", "one.txt", "1") ++ says("Implement task 1 of", "DONE") });
        defer r.deinit();
        const tree = try r.tree("wf-plan");
        const tr = try run(r, tree, false);
        try testing.expectEqual(report.Status.done, tr.status);
        try testing.expectEqual(@as(u32, 0), tr.commits);
        try testing.expect(!r.repo.exists("repo/.worktrees/wf-plan/one.txt"));
    }
    const r = try Rig.init(.{ .mode = .ask, .script = runs("Implement task 1 of", "rm -rf build") ++ writes("Implement task 1 of", "one.txt", "1") ++ says("Implement task 1 of", "DONE") });
    defer r.deinit();
    try r.repo.sh(r.repo.root, "mkdir build && echo keep > build/x && git add build && git commit -qm build");
    const tree = try r.tree("wf-plan");
    const tr = try run(r, tree, false);
    try testing.expectEqual(report.Status.done, tr.status);
    try testing.expectEqual(@as(u32, 1), tr.commits);
    try testing.expect(r.repo.exists("repo/.worktrees/wf-plan/build/x"));
    try testing.expect(r.repo.exists("repo/.worktrees/wf-plan/one.txt"));
}

/// R15: a task in a task of its own; true when the `std.Io` cancel that ended it is still
/// pending once `runTask` has returned.
fn taskLeavesCancel(r: *Rig, tree: steps.Tree, tr: *report.TaskRun) bool {
    steps.runTask(&r.ctx, one, tree, false, tr) catch return false;
    std.testing.io.checkCancel() catch return true;
    return false;
}

test "M4b-2 R15: a std.Io cancel that ends steps.runTask is still pending when it returns" {
    const r = try Rig.init(.{ .script = says("Implement task 1 of", "DONE"), .check = "touch checking && sleep 30" });
    defer r.deinit();
    const tree = try r.tree("wf-plan");
    var tr: report.TaskRun = .{ .number = one.number, .title = one.title };
    var task = try testing.io.concurrent(taskLeavesCancel, .{ r, tree, &tr });
    r.waitFor(&.{"repo/.worktrees/wf-plan/checking"}) catch |e| {
        _ = task.cancel(testing.io);
        return e;
    };
    try testing.expect(task.cancel(testing.io));
    try testing.expectEqual(report.Status.cancelled, tr.status);
    try testing.expect(has(r.stderr(), "task 1: checking\ntask 1: CANCELLED\n"));
    // An `std.Io` cancel, not the run's flag.
    try testing.expect(!r.rt.cancel.load(.acquire));
}
