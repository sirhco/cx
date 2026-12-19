//! `sdd` (M4b-1 R16, R17, R20). The engine comes in Task 13.
const std = @import("std");
const vcs = @import("../vcs/vcs.zig");
const plan_file = @import("plan_file.zig");
const report = @import("report.zig");
const steps = @import("steps.zig");

/// What the engine leaves for the table and the exit code.
pub const Ending = struct {
    /// R17: the check after the merges failed (or was cancelled).
    merged_check_failed: bool = false,
    /// The task trees could not all be made.
    setup_failed: bool = false,
    /// R17: the branches and trees left behind, the workflow's first.
    kept: []const report.Kept = &.{},
};

pub fn run(c: *steps.Ctx, a: std.mem.Allocator, w: *vcs.Worktrees, plan: plan_file.Plan, wf: steps.Tree, stem: []const u8, runs: []report.TaskRun) error{ OutOfMemory, Canceled }!Ending {
    _ = .{ c, a, w, plan, wf, stem, runs };
    @panic("Task 13");
}
