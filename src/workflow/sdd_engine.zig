//! `sdd` (M4b-1 R16, R17, R20): every task in a tree of its own, `wf-<stem>-t<i>` (its position)
//! from the workflow tree's commit, all made before any task starts; up to 4 tasks at once,
//! started in file order, each reviewed; a task that ends badly stops no other. When all have
//! ended: the merges into the workflow branch in task order, one git command at a time, then
//! the removal of the merged tasks' trees, then the check on the merged branch. A conflict stops
//! the merging; a cancel starts no merge. What is not merged stays, with its branch.
const std = @import("std");
const subagent = @import("../subagent/subagent.zig");
const vcs = @import("../vcs/vcs.zig");
const plan_file = @import("plan_file.zig");
const check = @import("check.zig");
const report = @import("report.zig");
const steps = @import("steps.zig");
const workflow = @import("workflow.zig");

/// R16: tasks at once.
pub const max_at_once = subagent.max_children;

/// What the engine leaves for the table and the exit code.
pub const Ending = struct {
    /// R17: the check after the merges failed (a cancel of it is the run's cancel, R20).
    merged_check_failed: bool = false,
    /// The task trees could not all be made.
    setup_failed: bool = false,
    /// R17: the branches and trees left behind, the workflow's first.
    kept: []const report.Kept = &.{},
};

pub fn workers(tasks: usize) usize {
    return @min(tasks, max_at_once);
}

/// `error.Canceled`: an `std.Io` cancel of the run; the tasks stop, nothing more is merged, and
/// no table is written.
pub fn run(c: *steps.Ctx, a: std.mem.Allocator, w: *vcs.Worktrees, plan: plan_file.Plan, wf: steps.Tree, stem: []const u8, runs: []report.TaskRun) error{ OutOfMemory, Canceled }!Ending {
    // R16: every tree before any task. A failure keeps, and names, what was made.
    var made_so_far: std.ArrayList(report.Kept) = .empty;
    try made_so_far.append(a, .{ .branch = wf.made.branch, .path = wf.made.path });
    const trees = try a.alloc(steps.Tree, plan.tasks.len);
    for (trees, 0..) |*t, i| {
        const name = try workflow.treeName(a, stem, i + 1);
        const made = w.createExact(name, wf.base) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => {
                c.report.print("cx: the worktree {s} could not be made: {s}\n", .{ name, if (e == error.Taken) "the name or its branch is taken" else w.git.why });
                return .{ .setup_failed = true, .kept = made_so_far.items };
            },
        };
        try made_so_far.append(a, .{ .branch = made.branch, .path = made.path });
        t.* = try c.treeOf(a, made, wf.base);
    }
    // R16: up to 4 at once, taken in file order.
    var jobs: Jobs = .{ .c = c, .tasks = plan.tasks, .trees = trees, .runs = runs };
    var group: std.Io.Group = .init;
    var started: usize = 0;
    for (0..workers(plan.tasks.len)) |_| {
        group.concurrent(c.io, Jobs.work, .{&jobs}) catch break;
        started += 1;
    }
    // Without concurrency the tasks run here, one at a time.
    if (started == 0) try jobs.work();
    // An `std.Io` cancel of the whole run: the tasks stop, nothing is merged, it goes up.
    group.await(c.io) catch |e| {
        group.cancel(c.io);
        return e;
    };
    return finish(c, a, w, wf, trees, runs);
}

const Jobs = struct {
    c: *steps.Ctx,
    tasks: []const plan_file.Task,
    trees: []const steps.Tree,
    runs: []report.TaskRun,
    next: std.atomic.Value(usize) = .init(0),

    /// R20: no task starts after a cancel. An `std.Io` cancel is not always still pending when
    /// the task it ended returns (freeing its arena can take it), so a task that ended CANCELLED
    /// ends its worker too.
    fn work(j: *Jobs) std.Io.Cancelable!void {
        while (true) {
            if (j.c.cancelled()) return;
            try j.c.io.checkCancel();
            const i = j.next.fetchAdd(1, .acq_rel);
            if (i >= j.tasks.len) return;
            // R20: a task taken after a cancel did not start.
            if (j.c.cancelled()) return;
            steps.runTask(j.c, j.tasks[i], j.trees[i], true, &j.runs[i]) catch {
                j.runs[i].status = .failed;
                j.runs[i].note("out of memory");
            };
            if (j.runs[i].status == .cancelled) return;
        }
    }
};

/// R17, R20: the merges, the removals and the check on the merged branch. Each git command runs
/// to its end, whatever cancel comes; an `std.Io` cancel is seen between them and goes up.
fn finish(c: *steps.Ctx, a: std.mem.Allocator, w: *vcs.Worktrees, wf: steps.Tree, trees: []const steps.Tree, runs: []report.TaskRun) error{ OutOfMemory, Canceled }!Ending {
    var git = c.git();
    var stopped = false;
    var all_merged = true;
    var any_merged = false;
    for (runs, trees) |*r, t| {
        if (!r.status.good()) continue;
        if (stopped or c.cancelled()) {
            r.status = .not_merged;
            r.note(if (c.cancelled()) "the run was cancelled" else "an earlier task did not merge");
            all_merged = false;
            stopped = true;
            continue;
        }
        try c.io.checkCancel();
        const msg = try std.fmt.allocPrint(a, "merge {s}", .{try vcs.repo.message(a, r.number, r.title)});
        const res = merge(c, &git, a, wf.made.path, t.made.branch, msg) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                r.status = .failed;
                r.note(if (git.why.len > 0) git.why else @errorName(e));
                c.report.step(r.number, "FAILED", .{});
                all_merged = false;
                stopped = true;
                continue;
            },
        };
        switch (res) {
            .merged => {
                r.merged = true;
                any_merged = true;
                c.report.step(r.number, "merged", .{});
            },
            .conflict => {
                r.status = .conflict;
                r.note("its branch conflicts with the tasks merged before it");
                c.report.step(r.number, "merge conflict", .{});
                all_merged = false;
                stopped = true;
            },
        }
    }
    // R17: the merged tasks' trees and branches go; R20: after a cancel, everything stays.
    var kept: std.ArrayList(report.Kept) = .empty;
    try kept.append(a, .{ .branch = wf.made.branch, .path = wf.made.path });
    for (runs, trees) |r, t| {
        if (r.merged and !c.cancelled()) {
            try c.io.checkCancel();
            if (remove(c, w, t.made.name)) |_| continue else |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => c.report.warn(try std.fmt.allocPrint(a, "the worktree {s} could not be removed: {s}", .{ t.made.name, w.git.why })),
            }
        }
        try kept.append(a, .{ .branch = t.made.branch, .path = t.made.path });
    }
    var ending: Ending = .{ .kept = kept.items };
    // R17: the check once on the merged branch.
    if (all_merged and any_merged and !c.cancelled()) if (c.check) |cmd| {
        c.report.print("workflow: checking the merged branch\n", .{});
        const r = try check.run(c.gpa, c.io, a, .{ .cmd = cmd, .cwd = wf.made.path, .env = c.rt.env, .timeout_s = c.check_timeout_s, .cancel = c.parts.cancel });
        if (r.passed) {
            c.report.print("workflow: check passed\n", .{});
        } else if (r.cancelled or c.cancelled()) {
            c.report.print("workflow: the check after merging was cancelled\n", .{});
        } else {
            ending.merged_check_failed = true;
            c.report.print("workflow: check failed after merging\n", .{});
        }
    };
    return ending;
}

/// R20: a merge in progress finishes or aborts; no `std.Io` cancel cuts it.
fn merge(c: *steps.Ctx, git: *vcs.Git, a: std.mem.Allocator, dir: []const u8, branch: []const u8, msg: []const u8) vcs.Error!vcs.repo.MergeResult {
    const was = c.io.swapCancelProtection(.blocked);
    defer _ = c.io.swapCancelProtection(was);
    return vcs.repo.merge(git, a, dir, branch, msg);
}

/// R17: a merged task's tree and branch, removed whole.
fn remove(c: *steps.Ctx, w: *vcs.Worktrees, name: []const u8) vcs.Error!void {
    const was = c.io.swapCancelProtection(.blocked);
    defer _ = c.io.swapCancelProtection(was);
    return w.remove(name, true);
}
