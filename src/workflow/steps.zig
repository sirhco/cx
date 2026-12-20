//! The steps of one workflow task (M4b-1 R7–R10, R15, R16, R21, R22): one agent turn through
//! `subagent.child.runChild` in its own child session, the check, the commit and the review, in
//! the order of the step tables. Every failure ends the task with a status and a note; only
//! running out of memory is an error. Git runs in the task's tree only, without the cancel
//! flag, so a commit is never cut in half; the flag is looked at between steps.
const std = @import("std");
const permissions = @import("../permissions/permissions.zig");
const runtime = @import("../runtime/runtime.zig");
const gateway = @import("../gateway/gateway.zig");
const skills = @import("../skills/skills.zig");
const subagent = @import("../subagent/subagent.zig");
const tools = @import("../tools/tools.zig");
const vcs = @import("../vcs/vcs.zig");
const plan_file = @import("plan_file.zig");
const status = @import("status.zig");
const check = @import("check.zig");
const prompts = @import("prompts.zig");
const report = @import("report.zig");
const Task = plan_file.Task;
const TaskRun = report.TaskRun;
const ChildResult = subagent.child.ChildResult;

/// R15, R16: fix turns per task; so at most 3 reviews.
pub const max_fixes = 2;

/// R16: the finding a fix turn gets when the review did not approve and gave none.
pub const no_findings_text = "the review did not approve the task but gave no findings";

pub const Tree = struct {
    made: vcs.Made,
    places: permissions.patterns.Places,
    /// The commit the tree started from: the reviewer's diff starts here (R26).
    base: []const u8,
};

pub const Setup = struct {
    rt: *runtime.Runtime,
    /// The workflow session (R21), its tools fixed by `prepareToolsFor`.
    conv: *runtime.Conversation,
    skills: ?*const skills.Set = null,
    /// R22: `--yes` or `--auto`.
    yes: bool,
    /// The run's model: `--model`, config `model`, `CX_MODEL`.
    model: []const u8,
    /// Null: `--no-check`.
    check: ?[]const u8,
    report: *report.Report,
};

/// What every task of a run shares. Must not move while tasks run.
pub const Ctx = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    rt: *runtime.Runtime,
    /// R24: what each turn borrows; no parent agent.
    parts: subagent.child.ChildParts,
    report: *report.Report,
    session_id: []const u8,
    model: []const u8,
    check: ?[]const u8,
    check_timeout_s: u32,
    general: *const subagent.Agent,
    explore: *const subagent.Agent,
    /// Over `createChildIn`: concurrent tasks make sessions in one store.
    store_mutex: std.Io.Mutex = .init,
    /// What git's failure texts hide (`loadSecrets`): every credential cx knows of.
    secrets: []const []const u8 = &.{},

    /// `shared_state` is the locked surface of the run's turns, over `s.report`.
    pub fn init(c: *Ctx, shared_state: *subagent.child_surface.Shared, s: Setup) error{NoAgent}!void {
        const rt = s.rt;
        const general = rt.agents.get("general") orelse return error.NoAgent;
        const explore = rt.agents.get("explore") orelse return error.NoAgent;
        shared_state.* = .{ .parent = s.report.surface(), .parent_session = s.conv.sess };
        c.* = .{
            .gpa = rt.gpa,
            .io = rt.io,
            .rt = rt,
            .parts = .{
                .gpa = rt.gpa,
                .io = rt.io,
                .env = rt.env,
                .cfg = &rt.cfg,
                .gw = &rt.gw,
                // R23: the conversation's registry, MCP tools included.
                .registry = if (s.conv.mcp) |m| &m.registry else &rt.registry,
                .net = &rt.net,
                .mcp = s.conv.mcp,
                .hooks = &rt.hooks,
                .skills = s.skills,
                .diagnoser = rt.diagnoser(),
                .permissions = &rt.permissions,
                .yes = s.yes,
                .cancel = &rt.cancel,
                .shared = shared_state,
                .parent_session_id = s.conv.sess.id,
            },
            .report = s.report,
            .session_id = s.conv.sess.id,
            .model = s.model,
            .check = s.check,
            .check_timeout_s = rt.cfg.workflow.check_timeout_s,
            .general = general,
            .explore = explore,
        };
    }

    /// R20: Ctrl-C, SIGTERM or SIGHUP was seen.
    pub fn cancelled(c: *const Ctx) bool {
        return c.parts.cancel.load(.acquire);
    }

    /// The secrets of `gateway.secrets.known` for the run's models, in `a`, for `git`: once
    /// per run, as M3b's runner does.
    pub fn loadSecrets(c: *Ctx, a: std.mem.Allocator) error{ OutOfMemory, Canceled }!void {
        c.secrets = try gateway.secrets.known(&c.rt.gw, a, &.{ c.model, c.general.model orelse c.model, c.explore.model orelse c.model });
    }

    /// A git runner for one task or phase. Its arguments hold no secret; its failure texts hide
    /// `secrets`.
    pub fn git(c: *const Ctx) vcs.Git {
        return .{ .gpa = c.gpa, .io = c.io, .env = c.rt.env, .safe = tools.git_files.checkAt, .secrets = c.secrets };
    }

    /// A made worktree with its permission places (the turn's `places`).
    pub fn treeOf(c: *const Ctx, a: std.mem.Allocator, made: vcs.Made, base: []const u8) !Tree {
        return .{ .made = made, .base = base, .places = try tools.targets.places(a, c.io, c.rt.env, made.path) };
    }
};

/// R7 and M4b-2 R6: the turns, and their child sessions' titles (`task N: <kind>`).
pub const Kind = enum { implement, fix, review, @"test", judge };

/// M4b-2 R15: frees a task's arena with `std.Io` cancel protection blocked, so that a cancel
/// pending for the task is not taken by the teardown and stays pending for its caller.
pub fn freeArena(c: *const Ctx, arena: *std.heap.ArenaAllocator) void {
    const was = c.io.swapCancelProtection(.blocked);
    defer _ = c.io.swapCancelProtection(was);
    arena.deinit();
}

/// R15 (`with_review` false) and R16 (true): one task in `tree`, to its end, which is in
/// `run.status`; its progress goes to the report, its last line the status.
pub fn runTask(c: *Ctx, task: Task, tree: Tree, with_review: bool, run: *TaskRun) error{OutOfMemory}!void {
    var arena = std.heap.ArenaAllocator.init(c.gpa);
    // M4b-2 R15.
    defer freeArena(c, &arena);
    run.status = try stepsOf(c, arena.allocator(), task, tree, with_review, run);
    c.report.step(task.number, "{s}", .{run.status.label()});
}

fn stepsOf(c: *Ctx, a: std.mem.Allocator, task: Task, tree: Tree, with_review: bool, run: *TaskRun) error{OutOfMemory}!report.Status {
    const n = task.number;
    const path = tree.made.path;
    var git = c.git();
    var fixes: u32 = 0;
    // M4b-2 R17: the review turns so far.
    var reviews: u32 = 0;
    if (c.cancelled()) return .cancelled;
    c.report.step(n, "implementing", .{});
    var said = try say(c, a, task, tree, .implement, try prompts.implement(a, task, path), run);
    while (true) {
        switch (said) {
            .done => {},
            .done_with_concerns => run.concerns = true,
            else => return said,
        }
        if (c.check) |cmd| {
            if (c.cancelled()) return .cancelled;
            c.report.step(n, "checking", .{});
            const r = try runCheck(c, a, cmd, path);
            if (r.cancelled or c.cancelled()) return .cancelled;
            if (!r.passed) {
                c.report.step(n, "check failed", .{});
                if (fixes == max_fixes) {
                    run.note("the check failed after 2 fixes");
                    return .check_failed;
                }
                fixes += 1;
                const out = try fixOutput(c, a, r) orelse return .cancelled;
                c.report.step(n, "fixing ({d}/2)", .{fixes});
                said = try say(c, a, task, tree, .fix, try prompts.fix(a, task, path, out, &.{}), run);
                continue;
            }
            c.report.step(n, "check passed", .{});
        }
        if (try commit(c, a, &git, task, tree, run)) |ended| return ended;
        const ok: report.Status = if (run.concerns) .done_with_concerns else .done;
        if (!with_review) return ok;
        if (c.cancelled()) return .cancelled;
        c.report.step(n, "reviewing", .{});
        const v = switch (try reviewTurn(c, a, &git, task, tree, run)) {
            .ended => |s| return s,
            .verdict => |got| got,
        };
        reviews += 1;
        if (v.approved) {
            c.report.step(n, "review approved", .{});
            return ok;
        }
        c.report.step(n, "review: {d} findings", .{v.findings.len});
        if (fixes == max_fixes) {
            run.note(try std.fmt.allocPrint(a, "not approved after {d} reviews", .{reviews}));
            if (v.note.len > 0) run.note(v.note);
            for (v.findings) |f| run.note(try std.fmt.allocPrint(a, "finding: {s}", .{f}));
            return .done_with_concerns;
        }
        fixes += 1;
        if (c.cancelled()) return .cancelled;
        const findings: []const []const u8 = if (v.note.len > 0) &.{"the review gave no verdict"} else if (v.findings.len == 0) &.{no_findings_text} else v.findings;
        c.report.step(n, "fixing ({d}/2)", .{fixes});
        said = try say(c, a, task, tree, .fix, try prompts.fix(a, task, path, null, findings), run);
    }
}

/// R7, R8: one turn, and what it said as the step tables take it.
pub fn say(c: *Ctx, a: std.mem.Allocator, task: Task, tree: Tree, kind: Kind, prompt: []const u8, run: *TaskRun) error{OutOfMemory}!report.Status {
    const res = try turn(c, a, task, tree, kind, prompt);
    if (res.io_canceled) return .cancelled;
    switch (res.status) {
        .cancelled => return .cancelled,
        .failed => {
            run.note(if (res.reason.len > 0) res.reason else "the turn failed");
            return .failed;
        },
        .done, .denied_noninteractive, .blocked => {},
    }
    if (res.capped) {
        run.note("step limit");
        return .needs_context;
    }
    const s = try status.readStatus(a, res.final) orelse {
        run.note("no status line");
        return .needs_context;
    };
    return switch (s) {
        .done => .done,
        .done_with_concerns => .done_with_concerns,
        .needs_context => .needs_context,
        .blocked => .blocked,
    };
}

/// R7, R21, R24, M4b-2 R6: the turn of `general` (implement, fix, test) or `explore` (review,
/// judge) in the tree, in a child session of the workflow session. The agent's own model, else
/// the run's.
pub fn turn(c: *Ctx, a: std.mem.Allocator, task: Task, tree: Tree, kind: Kind, prompt: []const u8) error{OutOfMemory}!ChildResult {
    const who = if (kind == .review or kind == .judge) c.explore else c.general;
    const model = who.model orelse c.model;
    const title = try std.fmt.allocPrint(a, "task {d}: {s}", .{ task.number, @tagName(kind) });
    const sess = s: {
        c.store_mutex.lockUncancelable(c.io);
        defer c.store_mutex.unlock(c.io);
        break :s c.rt.store.createChildIn(c.rt.root, model, .{
            .parent = c.session_id,
            .agent = who.name,
            .title = title,
            .worktree = tree.made.name,
            .worktree_path = tree.made.path,
            .worktree_id = tree.made.id,
        }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => {
                c.io.recancel();
                return .{ .status = .cancelled, .io_canceled = true };
            },
            else => return .{ .status = .failed, .reason = try std.fmt.allocPrint(a, "its session could not be made: {t}", .{e}) },
        };
    };
    defer sess.close();
    const res = try subagent.child.runChild(c.parts, .{
        .out = a,
        .agent = who,
        .model = model,
        .prompt = prompt,
        .session = sess,
        .label = try std.fmt.allocPrint(a, "task {d}: ", .{task.number}),
        .id = sess.id,
        .root = tree.made.path,
        .cwd = tree.made.path,
        .tree = .{ .name = tree.made.name, .path = tree.made.path, .id = tree.made.id, .places = tree.places },
        .max_steps = c.rt.cfg.max_steps,
    });
    // An `std.Io` cancel reached the turn: it stays pending for the caller's task.
    if (res.io_canceled) c.io.recancel();
    return res;
}

/// R13: the check in the tree; an `std.Io` cancel counts as the run's cancel.
pub fn runCheck(c: *Ctx, a: std.mem.Allocator, cmd: []const u8, dir: []const u8) error{OutOfMemory}!check.Result {
    return check.run(c.gpa, c.io, a, .{ .cmd = cmd, .cwd = dir, .env = c.rt.env, .timeout_s = c.check_timeout_s, .cancel = c.parts.cancel }) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => r: {
            c.io.recancel();
            break :r check.Result{ .passed = false, .cancelled = true };
        },
    };
}

/// R10: what the fix turn gets of a failed check; null after an `std.Io` cancel.
pub fn fixOutput(c: *Ctx, a: std.mem.Allocator, r: check.Result) error{OutOfMemory}!?[]const u8 {
    if (r.start_error.len > 0) return r.start_error;
    const text = check.forFix(&c.rt.gw, a, c.model, r.tail) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => {
            c.io.recancel();
            return null;
        },
    };
    if (r.timed_out) return try std.fmt.allocPrint(a, "{s}\n(the check ran longer than {d} s and was stopped)", .{ text, c.check_timeout_s });
    return text;
}

/// R9: null when the work is committed (or there was none); else how the task ends, with the
/// commit's failure as a note.
pub fn commit(c: *Ctx, a: std.mem.Allocator, git: *vcs.Git, task: Task, tree: Tree, run: *TaskRun) error{OutOfMemory}!?report.Status {
    const msg = try vcs.repo.message(a, task.number, task.title);
    const hash = vcs.repo.commitAll(git, a, tree.made.path, msg) catch |e| return try gitEnded(c, git, e, run);
    if (hash) |h| {
        run.commits += 1;
        c.report.step(task.number, "committed {s}", .{h});
    } else {
        if (!run.hasNote("no changes")) run.note("no changes");
        c.report.step(task.number, "no changes", .{});
    }
    return null;
}

/// A git step's failure: CANCELLED for an `std.Io` cancel, which stays pending; FAILED with git's
/// reason as a note otherwise.
pub fn gitEnded(c: *Ctx, git: *const vcs.Git, e: vcs.Error, run: *TaskRun) error{OutOfMemory}!report.Status {
    switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => {
            c.io.recancel();
            return .cancelled;
        },
        error.Failed, error.NotARepository => {
            run.note(if (git.why.len > 0) git.why else @errorName(e));
            return .failed;
        },
    }
}

const Reviewed = union(enum) { ended: report.Status, verdict: status.Verdict };

/// R16, R26: the reviewer's turn on the task's diff from its base.
fn reviewTurn(c: *Ctx, a: std.mem.Allocator, git: *vcs.Git, task: Task, tree: Tree, run: *TaskRun) error{OutOfMemory}!Reviewed {
    const diff = vcs.repo.diff(git, a, tree.made.path, tree.base, vcs.repo.max_diff_bytes) catch |e|
        return .{ .ended = try gitEnded(c, git, e, run) };
    const res = try turn(c, a, task, tree, .review, try prompts.review(a, task, tree.made.path, diff));
    if (res.io_canceled) return .{ .ended = .cancelled };
    switch (res.status) {
        .cancelled => return .{ .ended = .cancelled },
        .failed => {
            run.note(if (res.reason.len > 0) res.reason else "the review failed");
            return .{ .ended = .failed };
        },
        .done, .denied_noninteractive, .blocked => {},
    }
    return .{ .verdict = try status.readVerdict(a, res.final) };
}
