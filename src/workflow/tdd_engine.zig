//! `tdd` (M4b-2 R5, R13): the check once in the workflow tree before any task (the baseline),
//! then the tasks in file order, all in that tree, through `tdd_steps`. A baseline that fails
//! runs no task. A task that does not end DONE or DONE_WITH_CONCERNS stops the run; the tasks
//! after it stay NOT_RUN. A cancel ends the running task (or the baseline) and starts nothing.
const std = @import("std");
const plan_file = @import("plan_file.zig");
const report = @import("report.zig");
const steps = @import("steps.zig");
const tdd_steps = @import("tdd_steps.zig");

pub const Ending = struct {
    /// R5: the baseline check failed, so no task ran.
    baseline_failed: bool = false,
};

pub fn run(c: *steps.Ctx, plan: plan_file.Plan, tree: steps.Tree, runs: []report.TaskRun) error{OutOfMemory}!Ending {
    if (c.check) |cmd| switch (try baseline(c, cmd, tree)) {
        .passed => {},
        .failed => return .{ .baseline_failed = true },
        .cancelled => return .{},
    };
    for (plan.tasks, runs) |task, *r| {
        if (c.cancelled()) return .{};
        try tdd_steps.runTask(c, task, tree, r);
        if (!r.status.good()) return .{};
    }
    return .{};
}

const Baseline = enum { passed, failed, cancelled };

/// R5: the check in the tree before the first task, with its lines.
fn baseline(c: *steps.Ctx, cmd: []const u8, tree: steps.Tree) error{OutOfMemory}!Baseline {
    var arena = std.heap.ArenaAllocator.init(c.gpa);
    defer steps.freeArena(c, &arena);
    if (c.cancelled()) return .cancelled;
    c.report.print("baseline: checking\n", .{});
    const r = try steps.runCheck(c, arena.allocator(), cmd, tree.made.path);
    if (r.cancelled or c.cancelled()) return .cancelled;
    if (r.passed) {
        c.report.print("baseline: check passed\n", .{});
        return .passed;
    }
    if (r.start_error.len > 0) c.report.print("baseline: check failed: {s}\n", .{r.start_error}) else c.report.print("baseline: check failed\n", .{});
    return .failed;
}
