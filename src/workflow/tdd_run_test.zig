//! The `tdd` engine through `workflow.run` (M4b-2 R2, R5, R11–R13) on the fake provider in a
//! temp repository, with `Rig.checkSequence`'s check: its first run is the baseline.
const std = @import("std");
const report = @import("report.zig");
const tdd_test = @import("tdd_test.zig");
const rig_mod = @import("test_rig.zig");
const Rig = rig_mod.Rig;
const says = rig_mod.says;

const testing = std.testing;

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

fn treePath(r: *Rig) ![]const u8 {
    return r.repo.path("repo/.worktrees/wf-plan");
}

fn short(r: *Rig, rev: []const u8) ![]const u8 {
    return std.mem.trimEnd(u8, try r.repo.shOut(try treePath(r), try std.fmt.allocPrint(r.a(), "git rev-parse --short {s}", .{rev})), "\n");
}

const two_tasks = "# Plan\n\n### Task 1: Add one\nWrite one.\n\n### Task 2: Add two\nWrite two.\n";

test "M4b-2 R2, R5, R11, R12: a file without headings is one task: baseline, red, genuine, green; stderr and stdout exactly; exit 0" {
    const r = try Rig.init(.{ .script = tdd_test.full });
    defer r.deinit();
    try r.checkSequence("pfp");
    try testing.expectEqual(@as(u8, 0), try r.run(.tdd, "# Add a greeting\n\nWrite greet.txt with hello.\n"));
    const path = try treePath(r);
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(),
        \\workflow tdd: branch cx/wf-plan; worktree {s}
        \\baseline: checking
        \\baseline: check passed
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
    , .{ path, try short(r, "HEAD~1"), try short(r, "HEAD") }), r.stderr());
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(),
        \\workflow tdd: 1 of 1 tasks done; branch cx/wf-plan; worktree {s}; session {s}
        \\ 1  DONE                2 commit(s)  Add a greeting
        \\
    , .{ path, r.conv.sess.id }), r.stdout());
    try testing.expectEqualStrings("task 1: Add a greeting\ntask 1: failing test: Add a greeting\none\n", try r.repo.shOut(path, "git log --format=%s"));
    // R2: the whole file is the task's body.
    try testing.expect(has((try r.requests("Test task 1 of"))[0].last_user, ">\n# Add a greeting\n\nWrite greet.txt with hello.\n</task>"));
}

test "M4b-2 R10, R11, R12: NO_RED stops the run; the next task is NOT_RUN; stderr and stdout exactly; exit 1" {
    const r = try Rig.init(.{ .script = says("Test task 1 of", "DONE") ++ says("Test task 1 of", "DONE") ++ says("Test task 1 of", "DONE") });
    defer r.deinit();
    try r.checkSequence("pppp");
    try testing.expectEqual(@as(u8, 1), try r.run(.tdd, two_tasks));
    const path = try treePath(r);
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(),
        \\workflow tdd: branch cx/wf-plan; worktree {s}
        \\baseline: checking
        \\baseline: check passed
        \\task 1: writing test (1/3)
        \\task 1: checking
        \\task 1: test passes
        \\task 1: writing test (2/3)
        \\task 1: checking
        \\task 1: test passes
        \\task 1: writing test (3/3)
        \\task 1: checking
        \\task 1: test passes
        \\task 1: NO_RED
        \\
    , .{path}), r.stderr());
    try testing.expectEqualStrings(try std.fmt.allocPrint(r.a(),
        \\workflow tdd: 0 of 2 tasks done; branch cx/wf-plan; worktree {s}; session {s}
        \\ 1  NO_RED              0 commit(s)  Add one — no genuine failing test after 3 tries
        \\ 2  NOT_RUN             0 commit(s)  Add two
        \\
    , .{ path, r.conv.sess.id }), r.stdout());
    try testing.expectEqual(@as(usize, 0), (try r.requests("Test task 2 of")).len);
    try testing.expectEqualStrings("one\n", try r.repo.shOut(path, "git log --format=%s"));
}

test "M4b-2 R5, R12: a baseline that fails or times out runs no task: all NOT_RUN, the line after the tasks, the tree kept, exit 1" {
    for ([_][]const u8{ "f", "t" }) |pattern| {
        const r = try Rig.init(.{ .script = tdd_test.full });
        defer r.deinit();
        try r.checkSequence(pattern);
        r.ctx.check_timeout_s = 1;
        try testing.expectEqual(@as(u8, 1), try r.run(.tdd, two_tasks));
        errdefer std.debug.print("{s}\n{s}\n", .{ r.stderr(), r.stdout() });
        try testing.expect(std.mem.endsWith(u8, r.stderr(), "\nbaseline: checking\nbaseline: check failed\n"));
        try testing.expect(std.mem.endsWith(u8, r.stdout(), " 1  NOT_RUN             0 commit(s)  Add one\n 2  NOT_RUN             0 commit(s)  Add two\n" ++ report.baseline_failed_text ++ "\n"));
        try testing.expectEqual(@as(usize, 0), (try r.requests("")).len);
        try testing.expect(r.repo.exists("repo/.worktrees/wf-plan"));
        try testing.expectEqualStrings("cx/wf-plan\n", try r.repo.shOut(r.repo.root, "git for-each-ref --format='%(refname:short)' refs/heads/cx/"));
    }
}

test "M4b-2 R13: a cancel during the baseline: every task NOT_RUN, no baseline line, exit 1" {
    const r = try Rig.init(.{ .script = tdd_test.full });
    defer r.deinit();
    try r.checkSequence("c");
    r.cancelAt("baseline: checking\n");
    try testing.expectEqual(@as(u8, 1), try r.run(.tdd, two_tasks));
    try testing.expect(!has(r.stderr(), "task 1:"));
    try testing.expect(!has(r.stderr(), "baseline: check failed"));
    try testing.expect(std.mem.endsWith(u8, r.stdout(), " 1  NOT_RUN             0 commit(s)  Add one\n 2  NOT_RUN             0 commit(s)  Add two\n"));
}

test "M4b-2 R13: a cancel at each step of a task: CANCELLED, the rest NOT_RUN, the table, the tree kept, exit 1" {
    const Case = struct { line: []const u8, row: []const u8 };
    for ([_]Case{
        .{ .line = "task 1: writing test (1/3)\n", .row = " 1  CANCELLED           0 commit(s)  Add one\n" },
        .{ .line = "task 1: writing test (1/3)\ntask 1: checking\n", .row = " 1  CANCELLED           0 commit(s)  Add one\n" },
        .{ .line = "task 1: judging\n", .row = " 1  CANCELLED           0 commit(s)  Add one\n" },
        .{ .line = "task 1: implementing\n", .row = " 1  CANCELLED           1 commit(s)  Add one\n" },
        .{ .line = "task 1: implementing\ntask 1: checking\n", .row = " 1  CANCELLED           1 commit(s)  Add one\n" },
    }) |x| {
        const r = try Rig.init(.{ .script = tdd_test.full });
        defer r.deinit();
        try r.checkSequence("pff");
        r.cancelAt(x.line);
        try testing.expectEqual(@as(u8, 1), try r.run(.tdd, two_tasks));
        errdefer std.debug.print("{s}\n---\n{s}\n", .{ x.line, r.stdout() });
        try testing.expect(has(r.stdout(), x.row));
        try testing.expect(std.mem.endsWith(u8, r.stdout(), " 2  NOT_RUN             0 commit(s)  Add two\n"));
        try testing.expect(r.repo.exists("repo/.worktrees/wf-plan"));
    }
}
