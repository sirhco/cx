//! Workflows (M4b-1, M4b-2): `cx workflow plan|sdd|tdd <plan.md>` carries out a markdown plan
//! task by task on a branch and worktree of its own. Agent turns do the work; cx checks, commits,
//! reviews (`sdd`), judges a failing test first (`tdd`) and merges (`sdd`). `cli` calls `run`;
//! nothing else imports this module.
const std = @import("std");
const vcs = @import("../vcs/vcs.zig");
const shared = @import("../shared/shared.zig");
pub const plan_file = @import("plan_file.zig");
pub const status = @import("status.zig");
pub const check = @import("check.zig");
pub const prompts = @import("prompts.zig");
pub const report = @import("report.zig");
pub const steps = @import("steps.zig");
pub const plan_engine = @import("plan_engine.zig");
pub const sdd_engine = @import("sdd_engine.zig");
pub const red_diff = @import("red_diff.zig");
pub const tdd_steps = @import("tdd_steps.zig");
pub const tdd_engine = @import("tdd_engine.zig");
pub const Task = plan_file.Task;
pub const Plan = plan_file.Plan;
pub const Status = report.Status;

pub const Engine = enum { plan, sdd, tdd };

/// R6: so that `wf-<stem>-t64` fits in a worktree name's 40 bytes.
pub const max_stem_bytes = 33;

/// R6: the plan file's name without `.md`, made safe by `vcs.names`, cut to 33 bytes and
/// stripped of a trailing `-`. In `buf`, or static.
pub fn stemOf(buf: *[vcs.names.max_len]u8, file: []const u8) []const u8 {
    const base = std.fs.path.basename(file);
    const bare = if (std.mem.endsWith(u8, base, ".md")) base[0 .. base.len - ".md".len] else base;
    const safe = vcs.names.sanitize(buf, bare);
    var n = @min(safe.len, max_stem_bytes);
    while (n > 0 and safe[n - 1] == '-') n -= 1;
    return safe[0..n];
}

/// R6, R16: `wf-<stem>`, or `wf-<stem>-t<position>` for a task's tree (1-based).
pub fn treeName(a: std.mem.Allocator, stem: []const u8, position: ?usize) error{OutOfMemory}![]const u8 {
    return if (position) |p| std.fmt.allocPrint(a, "wf-{s}-t{d}", .{ stem, p }) else std.fmt.allocPrint(a, "wf-{s}", .{stem});
}

pub const Options = struct {
    /// R6: `stemOf` the plan file.
    stem: []const u8,
    /// R18: `--no-check`; the header says so.
    no_check: bool = false,
    /// The final table.
    out: *std.Io.Writer,
};

pub const Outcome = struct { code: u8 };

/// R6: once, when the user's checkout has changes.
pub const dirty_text = "your checkout has changes that are not committed: they are not part of the run, which starts from HEAD";

/// R6, R15–R21 and M4b-2 R5: makes the workflow tree `wf-<stem>` on `cx/wf-<stem>` from `HEAD`,
/// runs the engine, and prints the table. The command has refused what R5 refuses before this.
pub fn run(c: *steps.Ctx, engine: Engine, plan: Plan, opts: Options) error{ OutOfMemory, Canceled }!Outcome {
    var arena = std.heap.ArenaAllocator.init(c.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // Every git failure text of the run hides them.
    try c.loadSecrets(a);
    defer c.secrets = &.{};
    var git = c.git();
    var w = vcs.Worktrees.open(a, &git, c.rt.root) catch |e| return setupFailed(c, &git, e);
    const head = (vcs.repo.head(&git, a, c.rt.root) catch |e| return setupFailed(c, &git, e)) orelse {
        c.report.print("cx: {s}\n", .{vcs.worktrees.no_commit_text});
        return .{ .code = 1 };
    };
    const name = try treeName(a, opts.stem, null);
    const made = w.createExact(name, head) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Taken => {
            c.report.print("cx: the worktree {s} or its branch cx/{s} is taken: remove it with cx worktree remove {s}\n", .{ name, name, name });
            return .{ .code = 1 };
        },
        else => |x| return setupFailed(c, &git, x),
    };
    // R6: the branch and the path first.
    c.report.print("workflow {s}: branch {s}; worktree {s}\n", .{ @tagName(engine), try visible(a, made.branch), try visible(a, made.path) });
    if (made.dirty_source) c.report.warn(dirty_text);
    const tree = try c.treeOf(a, made, head);
    const runs = try c.gpa.alloc(report.TaskRun, plan.tasks.len);
    defer c.gpa.free(runs);
    for (plan.tasks, runs) |t, *r| r.* = .{ .number = t.number, .title = t.title };
    var ending: sdd_engine.Ending = .{};
    var baseline_failed = false;
    switch (engine) {
        .plan => try plan_engine.run(c, plan, tree, runs),
        .sdd => ending = try sdd_engine.run(c, a, &w, plan, tree, opts.stem, runs),
        .tdd => baseline_failed = (try tdd_engine.run(c, plan, tree, runs)).baseline_failed,
    }
    report.writeTable(opts.out, .{
        .engine = @tagName(engine),
        .branch = made.branch,
        .path = made.path,
        .session = c.session_id,
        .no_check = opts.no_check,
        .baseline_failed = baseline_failed,
    }, runs, ending.merged_check_failed, ending.kept) catch {};
    opts.out.flush() catch {};
    // R20: a cancel after the last task or merge still exits 1.
    return .{ .code = report.exitCode(runs, ending.merged_check_failed or ending.setup_failed or baseline_failed or c.cancelled()) };
}

fn visible(a: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}![]const u8 {
    return shared.sanitize.visible(a, bytes);
}

fn setupFailed(c: *steps.Ctx, git: *vcs.Git, e: anyerror) error{ OutOfMemory, Canceled }!Outcome {
    if (e == error.OutOfMemory) return error.OutOfMemory;
    if (e == error.Canceled) return error.Canceled;
    const why = shared.sanitize.visible(c.gpa, if (git.why.len > 0) git.why else @errorName(e)) catch return error.OutOfMemory;
    defer c.gpa.free(why);
    c.report.print("cx: {s}\n", .{why});
    return .{ .code = 1 };
}

test "M4b-1 R6: the stem is the safe file name without .md, at most 33 bytes, with no trailing -" {
    var buf: [vcs.names.max_len]u8 = undefined;
    try std.testing.expectEqualStrings("2026-12-19-cx-m4b1-workflows", stemOf(&buf, "docs/plans/2026-12-19-cx-m4b1-workflows.md"));
    try std.testing.expectEqualStrings("my-plan", stemOf(&buf, "/x/My Plan!.md"));
    try std.testing.expectEqualStrings("notes-txt", stemOf(&buf, "notes.txt"));
    try std.testing.expectEqualStrings("task", stemOf(&buf, "!!!.md"));
    const long = stemOf(&buf, "abcdefghij-abcdefghij-abcdefghij-xyz.md");
    try std.testing.expectEqualStrings("abcdefghij-abcdefghij-abcdefghij", long);
    const cut = stemOf(&buf, "A very long plan name that goes on and on.md");
    try std.testing.expectEqual(@as(usize, 33), cut.len);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const most = try treeName(arena.allocator(), cut, 64);
    try std.testing.expect(most.len <= vcs.names.max_len);
    try std.testing.expect(vcs.names.valid(most));
    try std.testing.expectEqualStrings("wf-plan", try treeName(arena.allocator(), "plan", null));
    try std.testing.expectEqualStrings("wf-plan-t3", try treeName(arena.allocator(), "plan", 3));
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("plan_file.zig");
    _ = @import("status.zig");
    _ = @import("check.zig");
    _ = @import("prompts.zig");
    _ = @import("report.zig");
    _ = @import("fuzz.zig");
    _ = @import("steps.zig");
    _ = @import("test_rig.zig");
    _ = @import("steps_test.zig");
    _ = @import("plan_engine.zig");
    _ = @import("sdd_engine.zig");
    _ = @import("plan_test.zig");
    _ = @import("sdd_test.zig");
    _ = @import("red_diff.zig");
    _ = @import("tdd_steps.zig");
    _ = @import("tdd_test.zig");
    _ = @import("tdd_engine.zig");
    _ = @import("tdd_run_test.zig");
}
