//! The steps of one `tdd` task (M4b-2 R6–R9, R11, R13, R15). Red: test turns until the check
//! fails and the judge calls the failure genuine, at most 3 tries, then the red commit. Green:
//! the implement turn and at most 2 fix turns until the check passes and the test guard finds
//! every line the red commit added, then the green commit. Turns, checks and commits are
//! `steps`'; the cancel flag is looked at before each. Every failure ends the task with a status
//! and a note; only running out of memory is an error.
const std = @import("std");
const vcs = @import("../vcs/vcs.zig");
const plan_file = @import("plan_file.zig");
const status = @import("status.zig");
const prompts = @import("prompts.zig");
const report = @import("report.zig");
const steps = @import("steps.zig");
const red_diff = @import("red_diff.zig");
const Task = plan_file.Task;
const TaskRun = report.TaskRun;
const Ctx = steps.Ctx;
const Tree = steps.Tree;

/// R7: test turns per task.
pub const max_tries = 3;

pub const passed_finding = "the check passed: the test does not fail, so it tests nothing missing";
pub const no_verdict_finding = "the judge gave no verdict";
pub const no_red_note = "no genuine failing test after 3 tries";
pub const nothing_staged_note = "the test turn changed nothing";
pub const too_many_blocks_note = "the test's diff has too many blocks for the test guard";
pub const too_large_note = "the test's diff is over 1 MiB, so the test guard cannot check it";
pub const test_changed_note = "the test was changed";
/// The command never starts `tdd` without a check (R3).
pub const no_check_note = "cx workflow tdd needs a check";

/// R7: one task in `tree`, to its end, which is in `run.status`; its progress goes to the
/// report, its last line the status. R15: the arena is freed without taking a pending cancel.
pub fn runTask(c: *Ctx, task: Task, tree: Tree, run: *TaskRun) error{OutOfMemory}!void {
    var arena = std.heap.ArenaAllocator.init(c.gpa);
    defer steps.freeArena(c, &arena);
    run.status = try stepsOf(c, arena.allocator(), task, tree, run);
    c.report.step(task.number, "{s}", .{run.status.label()});
}

fn stepsOf(c: *Ctx, a: std.mem.Allocator, task: Task, tree: Tree, run: *TaskRun) error{OutOfMemory}!report.Status {
    const cmd = c.check orelse {
        run.note(no_check_note);
        return .failed;
    };
    if (c.cancelled()) return .cancelled;
    var git = c.git();
    // R8: the task base is the tree's HEAD now.
    const now = vcs.repo.head(&git, a, tree.made.path) catch |e| return steps.gitEnded(c, &git, e, run);
    const base = now orelse tree.base;
    const red = switch (try redPhase(c, a, &git, task, tree, cmd, base, run)) {
        .ended => |s| return s,
        .red => |hash| hash,
    };
    return greenPhase(c, a, &git, task, tree, cmd, base, red, run);
}

const Red = union(enum) { ended: report.Status, red: []const u8 };

/// R7's rows from the test turn to the red commit: the red commit's hash, or how the task ended.
fn redPhase(c: *Ctx, a: std.mem.Allocator, git: *vcs.Git, task: Task, tree: Tree, cmd: []const u8, base: []const u8, run: *TaskRun) error{OutOfMemory}!Red {
    const n = task.number;
    const path = tree.made.path;
    var findings: []const []const u8 = &.{};
    var tries: u32 = 0;
    while (tries < max_tries) {
        tries += 1;
        if (c.cancelled()) return .{ .ended = .cancelled };
        c.report.step(n, "writing test ({d}/3)", .{tries});
        const said = try steps.say(c, a, task, tree, .@"test", try prompts.writeTest(a, task, path, findings), run);
        switch (said) {
            .done => {},
            .done_with_concerns => run.concerns = true,
            else => return .{ .ended = said },
        }
        if (c.cancelled()) return .{ .ended = .cancelled };
        c.report.step(n, "checking", .{});
        const r = try steps.runCheck(c, a, cmd, path);
        if (r.cancelled or c.cancelled()) return .{ .ended = .cancelled };
        if (r.start_error.len > 0) {
            run.note(r.start_error);
            return .{ .ended = .failed };
        }
        if (r.passed) {
            c.report.step(n, "test passes", .{});
            findings = try single(a, passed_finding);
            continue;
        }
        if (r.timed_out) {
            c.report.step(n, "check timed out", .{});
            findings = try single(a, try std.fmt.allocPrint(a, "the check ran longer than {d} s and was stopped", .{c.check_timeout_s}));
            continue;
        }
        c.report.step(n, "test fails", .{});
        // R8: the judge sees what the test turns changed, new files included.
        vcs.repo.stage(git, a, path) catch |e| return .{ .ended = try steps.gitEnded(c, git, e, run) };
        const diff = vcs.repo.diffCached(git, a, path, base, vcs.repo.max_diff_bytes) catch |e| return .{ .ended = try steps.gitEnded(c, git, e, run) };
        const out = try steps.fixOutput(c, a, r) orelse return .{ .ended = .cancelled };
        if (c.cancelled()) return .{ .ended = .cancelled };
        c.report.step(n, "judging", .{});
        const res = try steps.turn(c, a, task, tree, .judge, try prompts.judge(a, task, path, diff, out));
        if (res.io_canceled) return .{ .ended = .cancelled };
        switch (res.status) {
            .cancelled => return .{ .ended = .cancelled },
            .failed => {
                run.note(if (res.reason.len > 0) res.reason else "the judge failed");
                return .{ .ended = .failed };
            },
            .done, .denied_noninteractive, .blocked => {},
        }
        // R6: a capped judge is read too.
        const v = try status.readVerdict(a, res.final);
        if (v.approved) {
            c.report.step(n, "judge: genuine", .{});
            break;
        }
        c.report.step(n, "judge: {d} findings", .{v.findings.len});
        findings = if (v.note.len > 0) try single(a, no_verdict_finding) else if (v.findings.len == 0) try single(a, steps.no_findings_text) else v.findings;
    } else {
        run.note(no_red_note);
        return .{ .ended = .no_red };
    }
    if (c.cancelled()) return .{ .ended = .cancelled };
    const msg = try vcs.repo.redMessage(a, n, task.title);
    const hash = vcs.repo.commitAll(git, a, path, msg) catch |e| return .{ .ended = try steps.gitEnded(c, git, e, run) };
    const h = hash orelse {
        // A flaky check: it failed, but nothing changed.
        c.report.step(n, "no changes", .{});
        run.note(nothing_staged_note);
        return .{ .ended = .no_red };
    };
    run.commits += 1;
    c.report.step(n, "committed {s}", .{h});
    return .{ .red = h };
}

/// R7's rows from the implement turn to the green commit, with R9's guard.
fn greenPhase(c: *Ctx, a: std.mem.Allocator, git: *vcs.Git, task: Task, tree: Tree, cmd: []const u8, base: []const u8, red: []const u8, run: *TaskRun) error{OutOfMemory}!report.Status {
    const n = task.number;
    const path = tree.made.path;
    // R9: the red blocks, before the implement turn.
    const text = vcs.repo.redDiff(git, a, path, base, red) catch |e| return steps.gitEnded(c, git, e, run);
    const raw = text orelse {
        run.note(too_large_note);
        return .failed;
    };
    const list = red_diff.blocks(a, raw) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooManyBlocks => {
            run.note(too_many_blocks_note);
            return .failed;
        },
    };
    // R6: what the implement and fix turns are shown of the red commit.
    const shown = vcs.repo.diff(git, a, path, base, vcs.repo.max_diff_bytes) catch |e| return steps.gitEnded(c, git, e, run);
    if (c.cancelled()) return .cancelled;
    c.report.step(n, "implementing", .{});
    var said = try steps.say(c, a, task, tree, .implement, try prompts.implementRed(a, task, path, shown), run);
    var fixes: u32 = 0;
    while (true) {
        switch (said) {
            .done => {},
            .done_with_concerns => run.concerns = true,
            else => return said,
        }
        if (c.cancelled()) return .cancelled;
        c.report.step(n, "checking", .{});
        const r = try steps.runCheck(c, a, cmd, path);
        if (r.cancelled or c.cancelled()) return .cancelled;
        var out: ?[]const u8 = null;
        var findings: []const []const u8 = &.{};
        if (r.passed) {
            c.report.step(n, "check passed", .{});
            const g = red_diff.guard(a, c.io, path, list, c.parts.cancel) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => {
                    c.io.recancel();
                    return .cancelled;
                },
                // C1 R34: the run's cancel, seen while the guard split or searched a file.
                error.Cancelled => return .cancelled,
            };
            if (g.ok) break;
            c.report.step(n, "test lines changed", .{});
            if (fixes == steps.max_fixes) {
                run.note(test_changed_note);
                return .failed;
            }
            findings = try single(a, g.message);
        } else {
            if (r.timed_out) c.report.step(n, "check timed out", .{}) else c.report.step(n, "check failed", .{});
            if (fixes == steps.max_fixes) {
                run.note("the check failed after 2 fixes");
                return .check_failed;
            }
            out = try steps.fixOutput(c, a, r) orelse return .cancelled;
        }
        fixes += 1;
        if (c.cancelled()) return .cancelled;
        c.report.step(n, "fixing ({d}/2)", .{fixes});
        said = try steps.say(c, a, task, tree, .fix, try prompts.fixRed(a, task, path, shown, out, findings), run);
    }
    if (c.cancelled()) return .cancelled;
    // R7: a green commit with no changes gets the "no changes" note and the task is done.
    if (try steps.commit(c, a, git, task, tree, run)) |ended| return ended;
    return if (run.concerns) .done_with_concerns else .done;
}

/// A list of one finding, in `a`.
fn single(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const []const u8 {
    return a.dupe([]const u8, &.{text});
}
