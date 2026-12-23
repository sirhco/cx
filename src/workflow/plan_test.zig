//! The `plan` engine (M4b-1 R6, R15, R18–R21) on the fake provider in a temp repository.
const std = @import("std");
const workflow = @import("workflow.zig");
const rig_mod = @import("test_rig.zig");
const Rig = rig_mod.Rig;
const writes = rig_mod.writes;
const runs = rig_mod.runs;
const says = rig_mod.says;

const testing = std.testing;

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

const two_tasks = "# Plan\n\n### Task 1: Add one\nWrite one.txt.\n\n### Task 2: Add two\nWrite two.txt.\n";

fn treePath(r: *Rig) ![]const u8 {
    return r.repo.path("repo/.worktrees/wf-plan");
}

fn short(r: *Rig, rev: []const u8) ![]const u8 {
    return std.mem.trimEnd(u8, try r.repo.shOut(try treePath(r), try std.fmt.allocPrint(r.a(), "git rev-parse --short {s}", .{rev})), "\n");
}

test "M4b-1 R15, R18, R19, R21: two tasks, each checked and committed; stderr and stdout exactly; exit 0" {
    const r = try Rig.init(.{
        .script = writes("Implement task 1 of", "one.txt", "1") ++ says("Implement task 1 of", "DONE") ++
            writes("Implement task 2 of", "two.txt", "2") ++ says("Implement task 2 of", "DONE"),
        .check = "test -f one.txt",
    });
    defer r.deinit();
    try testing.expectEqual(@as(u8, 0), try r.run(.plan, two_tasks));
    const path = try treePath(r);
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(),
        \\workflow plan: branch cx/wf-plan; worktree {s}
        \\task 1: implementing
        \\task 1: checking
        \\task 1: check passed
        \\task 1: committed {s}
        \\task 1: DONE
        \\task 2: implementing
        \\task 2: checking
        \\task 2: check passed
        \\task 2: committed {s}
        \\task 2: DONE
        \\
    , .{ path, try short(r, "HEAD~1"), try short(r, "HEAD") }), r.stderr());
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(),
        \\workflow plan: 2 of 2 tasks done; branch cx/wf-plan; worktree {s}; session {s}
        \\ 1  DONE                1 commit(s)  Add one
        \\ 2  DONE                1 commit(s)  Add two
        \\
    , .{ path, r.conv.sess.id }), r.stdout());
    try testing.expectEqualStrings("task 2: Add two\ntask 1: Add one\none\n", try r.repo.shOut(path, "git log --format=%s"));
    // R6: the branch is exactly cx/wf-plan; the user's checkout is untouched.
    try testing.expectEqualStrings("cx/wf-plan\n", try r.repo.shOut(r.repo.root, "git for-each-ref --format='%(refname:short)' refs/heads/cx/"));
    try testing.expectEqualStrings("main\n", try r.repo.shOut(r.repo.root, "git branch --show-current"));
    try testing.expect(!r.repo.exists("repo/one.txt"));
}

test "M4b-1 R15, R19: a BLOCKED task stops the run; the later tasks are NOT_RUN; no commit; exit 1" {
    const r = try Rig.init(.{ .script = says("Implement task 1 of", "BLOCKED") ++ says("Implement task 2 of", "DONE") });
    defer r.deinit();
    try testing.expectEqual(@as(u8, 1), try r.run(.plan, two_tasks));
    try testing.expect(std.mem.endsWith(u8, r.stdout(),
        \\ 1  BLOCKED             0 commit(s)  Add one
        \\ 2  NOT_RUN             0 commit(s)  Add two
        \\
    ));
    try testing.expect(has(r.stdout(), "; no check\n"));
    try testing.expectEqual(@as(usize, 0), (try r.requests("Implement task 2 of")).len);
    try testing.expectEqualStrings("one\n", try r.repo.shOut(try treePath(r), "git log --format=%s"));
}

test "M4b-1 R6: a dirty checkout warns once; the run starts from HEAD" {
    const r = try Rig.init(.{ .script = says("Implement task 1 of", "DONE") });
    defer r.deinit();
    try r.repo.sh(r.repo.root, "echo draft > draft.txt");
    try testing.expectEqual(@as(u8, 0), try r.run(.plan, "### Task 1: Look\nLook.\n"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, r.stderr(), "cx: warning: " ++ workflow.dirty_text ++ "\n"));
    try testing.expect(!r.repo.exists("repo/.worktrees/wf-plan/draft.txt"));
}

test "M4b-1 R20: a cancel during a check: CANCELLED, the rest NOT_RUN, the table, the tree kept, exit 1" {
    const r = try Rig.init(.{ .script = says("Implement task 1 of", "DONE"), .check = "touch checking && sleep 30" });
    defer r.deinit();
    try r.cancelWhen(&.{"repo/.worktrees/wf-plan/checking"});
    try testing.expectEqual(@as(u8, 1), try r.run(.plan, two_tasks));
    try testing.expect(std.mem.endsWith(u8, r.stdout(),
        \\ 1  CANCELLED           0 commit(s)  Add one
        \\ 2  NOT_RUN             0 commit(s)  Add two
        \\
    ));
    try testing.expect(r.repo.exists("repo/.worktrees/wf-plan"));
    try testing.expectEqualStrings("cx/wf-plan\n", try r.repo.shOut(r.repo.root, "git for-each-ref --format='%(refname:short)' refs/heads/cx/"));
}

test "M4b-1 R20: a cancel during a turn: CANCELLED, the rest NOT_RUN, exit 1" {
    const r = try Rig.init(.{ .script = runs("Implement task 1 of", "touch turning && sleep 30") ++ says("Implement task 1 of", "DONE") });
    defer r.deinit();
    try r.cancelWhen(&.{"repo/.worktrees/wf-plan/turning"});
    try testing.expectEqual(@as(u8, 1), try r.run(.plan, two_tasks));
    try testing.expect(has(r.stdout(), " 1  CANCELLED "));
    try testing.expect(has(r.stdout(), " 2  NOT_RUN "));
    try testing.expect(has(r.stderr(), "task 1: CANCELLED\n"));
}

test "M4b-2 R18: a cancel after the last task, before the table: the task stays DONE, the table is printed, exit 1" {
    const r = try Rig.init(.{ .script = says("Implement task 1 of", "DONE") });
    defer r.deinit();
    r.cancelAt("task 1: DONE\n");
    try testing.expectEqual(@as(u8, 1), try r.run(.plan, "### Task 1: Look\nLook.\n"));
    try testing.expect(std.mem.endsWith(u8, r.stderr(), "task 1: DONE\n"));
    try testing.expect(std.mem.startsWith(u8, r.stdout(), "workflow plan: 1 of 1 tasks done; "));
    try testing.expect(std.mem.endsWith(u8, r.stdout(), " 1  DONE                0 commit(s)  Look — no changes\n"));
}

test "M4b-1 R6: a taken workflow tree, and a repository without a commit, end the run before any task, exit 1" {
    {
        const r = try Rig.init(.{ .script = says("Implement task 1 of", "DONE") });
        defer r.deinit();
        try r.repo.sh(r.repo.root, "git branch cx/wf-plan");
        try testing.expectEqual(@as(u8, 1), try r.run(.plan, two_tasks));
        try testing.expectEqualStrings("cx: the worktree wf-plan or its branch cx/wf-plan is taken: remove it with cx worktree remove wf-plan\n", r.stderr());
        try testing.expectEqualStrings("", r.stdout());
    }
    const r = try Rig.init(.{ .script = says("Implement task 1 of", "DONE") });
    defer r.deinit();
    try r.repo.sh(r.repo.root, "git update-ref -d HEAD");
    try testing.expectEqual(@as(u8, 1), try r.run(.plan, two_tasks));
    try testing.expect(std.mem.startsWith(u8, r.stderr(), "cx: ") and !has(r.stderr(), "implementing"));
    try testing.expectEqualStrings("", r.stdout());
    try testing.expect(!r.repo.exists("repo/.worktrees/wf-plan"));
}
