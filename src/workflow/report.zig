//! What a workflow tells the user (M4b-1 R18, R19): one progress line per step on stderr, and
//! the final table on stdout. Lines of concurrent `sdd` tasks never mix within a line: each
//! line is written and flushed under `Report.mutex`. The surface of the workflow's turns (R24)
//! reports through it too: their notices become warnings, and every question is denied, as in
//! `cx ask` (R22).
const std = @import("std");
const shared = @import("../shared/shared.zig");
const agent = @import("../agent/agent.zig");
const gateway = @import("../gateway/gateway.zig");
const chat = shared.chat;

pub const Status = enum {
    done,
    done_with_concerns,
    needs_context,
    blocked,
    failed,
    cancelled,
    check_failed,
    /// M4b-2 R10: `tdd` found no genuine failing test.
    no_red,
    not_run,
    conflict,
    not_merged,

    pub fn label(s: Status) []const u8 {
        return switch (s) {
            .done => "DONE",
            .done_with_concerns => "DONE_WITH_CONCERNS",
            .needs_context => "NEEDS_CONTEXT",
            .blocked => "BLOCKED",
            .failed => "FAILED",
            .cancelled => "CANCELLED",
            .check_failed => "CHECK_FAILED",
            .no_red => "NO_RED",
            .not_run => "NOT_RUN",
            .conflict => "CONFLICT",
            .not_merged => "NOT_MERGED",
        };
    }

    /// R15, R17, R19: a task that went well.
    pub fn good(s: Status) bool {
        return s == .done or s == .done_with_concerns;
    }
};

pub const max_notes = 8;
pub const max_note_bytes = 2048;

/// One task of a run. Owned by one task's steps while it runs; the engine reads it after.
pub const TaskRun = struct {
    number: u32,
    /// The plan's text: written made safe.
    title: []const u8,
    status: Status = .not_run,
    commits: u32 = 0,
    /// A turn said DONE_WITH_CONCERNS.
    concerns: bool = false,
    /// `sdd`: its branch is in the workflow branch.
    merged: bool = false,
    notes_len: usize = 0,
    note_lens: [max_notes]u16 = @splat(0),
    note_bufs: [max_notes][max_note_bytes]u8 = undefined,

    /// One line, at most 2 KiB at a character boundary; control and reordering characters and
    /// bytes that are not UTF-8 as spaces (`shared.sanitize.writeLine`); past 8, none.
    pub fn note(t: *TaskRun, text: []const u8) void {
        if (t.notes_len == max_notes) return;
        var n = @min(text.len, max_note_bytes);
        while (n > 0 and n < text.len and text[n] & 0xC0 == 0x80) n -= 1;
        var w: std.Io.Writer = .fixed(&t.note_bufs[t.notes_len]);
        // Never longer than its input, so it fits.
        shared.sanitize.writeLine(&w, text[0..n], ' ') catch unreachable;
        t.note_lens[t.notes_len] = @intCast(w.end);
        t.notes_len += 1;
    }

    pub fn noteCount(t: *const TaskRun) usize {
        return t.notes_len;
    }

    pub fn noteAt(t: *const TaskRun, i: usize) []const u8 {
        return t.note_bufs[i][0..t.note_lens[i]];
    }

    pub fn hasNote(t: *const TaskRun, text: []const u8) bool {
        for (0..t.notes_len) |i| if (std.mem.eql(u8, t.noteAt(i), text)) return true;
        return false;
    }
};

/// Must not move while a turn uses its `surface()`.
pub const Report = struct {
    io: std.Io,
    err: *std.Io.Writer,
    mutex: std.Io.Mutex = .init,

    /// One whole line (or more) on stderr, flushed. A write is no cancellation point here: a
    /// task's re-armed `std.Io` cancel stays pending, and its line is not lost (R20).
    pub fn print(r: *Report, comptime fmt: []const u8, args: anytype) void {
        const was = r.io.swapCancelProtection(.blocked);
        defer _ = r.io.swapCancelProtection(was);
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        r.err.print(fmt, args) catch {};
        r.err.flush() catch {};
    }

    /// R18: `task <N>: <step>`.
    pub fn step(r: *Report, number: u32, comptime fmt: []const u8, args: anytype) void {
        r.print("task {d}: " ++ fmt ++ "\n", .{number} ++ args);
    }

    /// `cx: warning: <text>`, made safe; as `print`, no cancellation point.
    pub fn warn(r: *Report, text: []const u8) void {
        const was = r.io.swapCancelProtection(.blocked);
        defer _ = r.io.swapCancelProtection(was);
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        r.err.writeAll("cx: warning: ") catch {};
        writeClean(r.err, text) catch {};
        r.err.writeByte('\n') catch {};
        r.err.flush() catch {};
    }

    /// R24: the surface under `child_surface.Shared` for every turn of the run.
    pub fn surface(r: *Report) agent.Surface {
        return .{
            .ctx = r,
            .onEventFn = onEvent,
            .onToolStartFn = onToolStart,
            .onToolResultFn = onToolResult,
            .askPermissionFn = askPermission,
            .onNoticeFn = onNotice,
            .onHookNoticeFn = onNotice,
            .onHookWarningFn = onNotice,
            .wants_previews = false,
            .interactive = false,
            .asker = null,
        };
    }

    fn of(ctx: *anyopaque) *Report {
        return @ptrCast(@alignCast(ctx));
    }

    fn onEvent(_: *anyopaque, _: gateway.Event) anyerror!void {}
    fn onToolStart(_: *anyopaque, _: chat.ToolCall) anyerror!void {}
    fn onToolResult(_: *anyopaque, _: chat.ToolResult) anyerror!void {}

    /// R22: nobody can be asked; `--yes` approves before this is asked.
    fn askPermission(_: *anyopaque, _: agent.Ask) agent.Decision {
        return .deny_noninteractive;
    }

    fn onNotice(ctx: *anyopaque, text: []const u8) void {
        of(ctx).warn(text);
    }
};

/// Control and reordering characters (C1 too) and bytes that are not UTF-8 as `?`, so the
/// plan's or a model's text cannot move the terminal; the rules of the rest of cx.
fn writeClean(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    return shared.sanitize.writeLine(w, text, '?');
}

pub const Header = struct {
    engine: []const u8,
    branch: []const u8,
    path: []const u8,
    session: []const u8,
    no_check: bool,
    /// M4b-2 R5: `tdd`'s baseline check failed; `baseline_failed_text` follows the tasks.
    baseline_failed: bool = false,
};

/// M4b-2 R5.
pub const baseline_failed_text = "the check fails before any test is written: fix it first";

pub const Kept = struct { branch: []const u8, path: []const u8 };

/// R18: the final table.
pub fn writeTable(w: *std.Io.Writer, h: Header, runs: []const TaskRun, merged_check_failed: bool, kept: []const Kept) std.Io.Writer.Error!void {
    var done: usize = 0;
    for (runs) |r| if (r.status.good()) {
        done += 1;
    };
    try w.print("workflow {s}: {d} of {d} tasks done; branch ", .{ h.engine, done, runs.len });
    try writeClean(w, h.branch);
    try w.writeAll("; worktree ");
    try writeClean(w, h.path);
    try w.print("; session {s}", .{h.session});
    if (h.no_check) try w.writeAll("; no check");
    try w.writeByte('\n');
    for (runs) |*r| {
        try w.print("{d: >2}  {s: <18}  {d} commit(s)  ", .{ r.number, r.status.label(), r.commits });
        try writeClean(w, r.title);
        if (r.noteCount() > 0) {
            try w.writeAll(" — ");
            try writeClean(w, r.noteAt(0));
        }
        try w.writeByte('\n');
    }
    if (h.baseline_failed) try w.writeAll(baseline_failed_text ++ "\n");
    if (merged_check_failed) try w.writeAll("check failed after merging\n");
    for (kept) |k| {
        try w.writeAll("kept: ");
        try writeClean(w, k.branch);
        try w.writeAll(" (");
        try writeClean(w, k.path);
        try w.writeAll(")\n");
    }
}

/// R19, R20: 0 when every task went well and nothing else failed (`failed`: the merged check,
/// the trees could not be made, or the run was cancelled); else 1. The refusals' 2 is the command's.
pub fn exitCode(runs: []const TaskRun, failed: bool) u8 {
    if (failed) return 1;
    for (runs) |r| if (!r.status.good()) return 1;
    return 0;
}

const testing = std.testing;

test "M4b-1 R18: the table: header, aligned task lines with their first note, the merged check, kept branches" {
    var runs = [_]TaskRun{
        .{ .number = 1, .title = "Add the parser", .status = .done, .commits = 1 },
        .{ .number = 12, .title = "Wire \x1b[31mit", .status = .done_with_concerns, .commits = 2 },
        .{ .number = 3, .title = "Last \xc2\x9b31mred \xe2\x80\xaeevil \xffbad", .status = .conflict },
    };
    runs[1].note("not approved after 3 reviews");
    runs[1].note("finding: x");
    runs[2].note("git merge stopped on a conflict \xc2\x9b2J \xe2\x81\xa6x \xfe");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeTable(&out.writer, .{ .engine = "sdd", .branch = "cx/wf-plan", .path = "/r/.worktrees/wf-plan", .session = "0123456789abcdef0123", .no_check = true }, &runs, true, &.{
        .{ .branch = "cx/wf-plan", .path = "/r/.worktrees/wf-plan" },
        .{ .branch = "cx/wf-plan-t3", .path = "/r/.worktrees/wf-plan-t3" },
    });
    try testing.expectEqualStrings(
        "workflow sdd: 2 of 3 tasks done; branch cx/wf-plan; worktree /r/.worktrees/wf-plan; session 0123456789abcdef0123; no check\n" ++
            " 1  DONE                1 commit(s)  Add the parser\n" ++
            "12  DONE_WITH_CONCERNS  2 commit(s)  Wire ?[31mit — not approved after 3 reviews\n" ++
            " 3  CONFLICT            0 commit(s)  Last ?31mred ?evil ?bad — git merge stopped on a conflict  2J  x  \n" ++
            "check failed after merging\n" ++
            "kept: cx/wf-plan (/r/.worktrees/wf-plan)\n" ++
            "kept: cx/wf-plan-t3 (/r/.worktrees/wf-plan-t3)\n",
        out.written(),
    );
}

test "M4b-1 R19: the exit code" {
    var good = [_]TaskRun{ .{ .number = 1, .title = "", .status = .done }, .{ .number = 2, .title = "", .status = .done_with_concerns } };
    try testing.expectEqual(@as(u8, 0), exitCode(&good, false));
    try testing.expectEqual(@as(u8, 1), exitCode(&good, true));
    for ([_]Status{ .needs_context, .blocked, .failed, .cancelled, .check_failed, .not_run, .conflict, .not_merged }) |s| {
        var one = [_]TaskRun{.{ .number = 1, .title = "", .status = s }};
        try testing.expectEqual(@as(u8, 1), exitCode(&one, false));
    }
}

test "M4b-1 R18: the labels, and the notes' caps" {
    try testing.expectEqualStrings("DONE_WITH_CONCERNS", Status.done_with_concerns.label());
    try testing.expectEqualStrings("NOT_MERGED", Status.not_merged.label());
    try testing.expectEqualStrings("CHECK_FAILED", Status.check_failed.label());
    var r: TaskRun = .{ .number = 1, .title = "" };
    for (0..10) |i| r.note(if (i == 0) "first\nline" else "more");
    try testing.expectEqual(@as(usize, max_notes), r.noteCount());
    try testing.expectEqualStrings("first line", r.noteAt(0));
    try testing.expect(r.hasNote("more"));
    var long: TaskRun = .{ .number = 1, .title = "" };
    long.note(@import("fuzz_seed").repeat("é", 1500));
    try testing.expectEqual(@as(usize, max_note_bytes), long.noteAt(0).len);
}

test "M4b-1 R18, R22, R24: progress lines; the surface denies every question and prints notices as warnings" {
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    var rep: Report = .{ .io = testing.io, .err = &err.writer };
    rep.step(2, "fixing ({d}/2)", .{1});
    rep.step(2, "committed {s}", .{"abc1234"});
    const s = rep.surface();
    try testing.expect(!s.interactive and !s.wants_previews and s.asker == null);
    try testing.expectEqual(agent.Decision.deny_noninteractive, s.askPermission(.{ .call = .{ .id = "1", .name = "write", .args_json = "{}" } }));
    s.onNotice("task 2: a hook said \x1b[2Jhi \xc2\x9b2J\xe2\x80\xae\xc3");
    try testing.expectEqualStrings("task 2: fixing (1/2)\ntask 2: committed abc1234\ncx: warning: task 2: a hook said ?[2Jhi ?2J??\n", err.written());
}

fn stepWhileCancelled(rep: *Report) bool {
    // An `std.Io` cancel reaches the task, which re-arms it and reports, as `steps` does.
    rep.io.sleep(.fromSeconds(60), .awake) catch rep.io.recancel();
    rep.step(1, "CANCELLED", .{});
    rep.warn("still here");
    rep.io.checkCancel() catch return true;
    return false;
}

test "M4b-1 R20: a write of the report neither takes a pending std.Io cancel nor is lost to it" {
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    var point: @import("test_rig.zig").CancelPoint = .{ .io = testing.io, .to = &err.writer };
    var rep: Report = .{ .io = testing.io, .err = &point.writer };
    var f = try testing.io.concurrent(stepWhileCancelled, .{&rep});
    try testing.expect(f.cancel(testing.io));
    try testing.expectEqualStrings("task 1: CANCELLED\ncx: warning: still here\n", err.written());
}

test "M4b-2 R10, R5: NO_RED is not good and exits 1; the header counts it as not done; the baseline line" {
    try testing.expectEqualStrings("NO_RED", Status.no_red.label());
    try testing.expect(!Status.no_red.good());
    var runs = [_]TaskRun{
        .{ .number = 1, .title = "A", .status = .done, .commits = 2 },
        .{ .number = 2, .title = "B", .status = .no_red },
    };
    runs[1].note("no genuine failing test after 3 tries");
    try testing.expectEqual(@as(u8, 1), exitCode(&runs, false));
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeTable(&out.writer, .{ .engine = "tdd", .branch = "cx/wf-p", .path = "/r/.worktrees/wf-p", .session = "s1", .no_check = false }, &runs, false, &.{});
    try testing.expectEqualStrings(
        "workflow tdd: 1 of 2 tasks done; branch cx/wf-p; worktree /r/.worktrees/wf-p; session s1\n" ++
            " 1  DONE                2 commit(s)  A\n" ++
            " 2  NO_RED              0 commit(s)  B — no genuine failing test after 3 tries\n",
        out.written(),
    );
    var none = [_]TaskRun{.{ .number = 1, .title = "A" }};
    var after: std.Io.Writer.Allocating = .init(testing.allocator);
    defer after.deinit();
    try writeTable(&after.writer, .{ .engine = "tdd", .branch = "cx/wf-p", .path = "/r/.worktrees/wf-p", .session = "s1", .no_check = false, .baseline_failed = true }, &none, false, &.{});
    try testing.expectEqualStrings(
        "workflow tdd: 0 of 1 tasks done; branch cx/wf-p; worktree /r/.worktrees/wf-p; session s1\n" ++
            " 1  NOT_RUN             0 commit(s)  A\n" ++
            baseline_failed_text ++ "\n",
        after.written(),
    );
}
