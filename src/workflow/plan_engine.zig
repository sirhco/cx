//! `plan` (M4b-1 R15): the tasks in file order, all in the workflow tree. A task that does not
//! end DONE or DONE_WITH_CONCERNS stops the run; the tasks after it stay NOT_RUN. A cancel
//! (R20) ends the running task as CANCELLED and starts no other.
const plan_file = @import("plan_file.zig");
const report = @import("report.zig");
const steps = @import("steps.zig");

pub fn run(c: *steps.Ctx, plan: plan_file.Plan, tree: steps.Tree, runs: []report.TaskRun) error{OutOfMemory}!void {
    for (plan.tasks, runs) |task, *r| {
        if (c.cancelled()) return;
        try steps.runTask(c, task, tree, false, r);
        if (!r.status.good()) return;
    }
}
