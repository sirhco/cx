//! The loop's side of compaction (M2b R1–R4, R13, R14, R18, R21): when one runs, the cap per
//! turn, and what the surface hears. `compactor` does the work.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const compactor = @import("../compactor/compactor.zig");
const loop = @import("loop.zig");
const hooks_glue = @import("hooks_glue.zig");
const chat = shared.chat;
const Turn = loop.Turn;
const TurnResult = loop.TurnResult;

pub const max_per_turn = 3;
pub const cap_text = std.fmt.comptimePrint("the conversation was compacted {d} times in this turn and is still too long; use /compact with a focus, or start a new session", .{max_per_turn});
pub const nothing_text = "nothing to compact yet";
/// No summary and no tool output to drop (R13): nothing changed.
pub const failed_fmt = "couldn't summarise: {s}";
pub const too_long_fmt = "the conversation is too long for {s} even after compacting; use /compact with a focus, or start a new session";

pub const Reason = enum { auto, overflow, manual };
/// `go`: the history was compacted; `nothing`: there was nothing to compact; `stop`: the turn
/// ended (`TurnResult.status` says how).
pub const Next = enum { go, nothing, stop };

pub fn limit(t: *const Turn) u64 {
    return compactor.budget.limit(t.model_ref, t.cfg.compaction);
}

/// R1: whether the next request should be compacted first.
pub fn due(t: *const Turn) bool {
    return t.cfg.compaction.auto and compactor.budget.due(t.gauge.*, t.history.items, limit(t));
}

/// One compaction for `t`. Run it with the task's cancellation blocked.
pub fn run(t: *Turn, result: *TurnResult, reason: Reason, focus: []const u8) !Next {
    if (reason != .manual and result.compactions >= max_per_turn) {
        try fail(t, result, cap_text);
        return .stop;
    }
    var arena = std.heap.ArenaAllocator.init(t.gpa);
    defer arena.deinit();
    // M2c R20: PreCompact fires once there is something to compact (`on_start`).
    var starting: Starting = .{ .t = t, .manual = reason == .manual, .focus = focus };
    var c = ctxOf(t);
    c.on_start = .{ .ctx = &starting, .f = Starting.call };
    const out = try compactor.run.compact(c, arena.allocator(), focus);
    switch (out) {
        .nothing => return .nothing,
        .failed => |f| {
            // Not counted toward the cap: the history did not change.
            charge(t, result, f.charges);
            t.surface.onNotice(try std.fmt.allocPrint(arena.allocator(), failed_fmt, .{f.reason}));
            if (reason == .manual) return .stop;
            try fail(t, result, try std.fmt.allocPrint(arena.allocator(), too_long_fmt, .{t.model_ref}));
            return .stop;
        },
        .cancelled => |charges| {
            // C1 R18: the requests made before the cancel are paid for; the log has them already.
            charge(t, result, charges);
            result.status = .cancelled;
            return .stop;
        },
        .summarised, .stubbed => |d| {
            result.compactions += 1;
            charge(t, result, d.charges);
            const stubbed = out == .stubbed;
            t.surface.onCompacted(.{ .before = d.before, .after = d.after, .model = d.model, .fallback = if (stubbed) d.reason else null });
            if (stubbed and reason != .manual and compactor.budget.estimate(t.gauge.*, t.history.items) >= limit(t)) {
                try fail(t, result, try std.fmt.allocPrint(arena.allocator(), too_long_fmt, .{t.model_ref}));
                return .stop;
            }
            return .go;
        },
    }
}

fn charge(t: *Turn, result: *TurnResult, charges: []const compactor.run.Charge) void {
    for (charges) |c| {
        loop.addUsage(&result.usage, c.usage);
        t.surface.onCompactionUsage(c.model, c.usage);
    }
}

/// Ends the turn as failed with `text`.
pub fn fail(t: *Turn, result: *TurnResult, text: []const u8) !void {
    try t.surface.onEvent(.{ .failure = .{ .kind = .context_overflow, .message = text } });
    result.status = .failed;
}

/// `/compact [focus]` between turns (R2): one compaction, with no turn records. The status is
/// `.done`, `.cancelled` or `.failed`, as a turn's.
pub fn compactNow(t: *Turn, focus: []const u8) !TurnResult {
    const was = t.io.swapCancelProtection(.blocked);
    defer _ = t.io.swapCancelProtection(was);
    var result: TurnResult = .{ .status = .done, .steps = 0, .usage = .{} };
    const text = compactor.prompt.capUtf8(focus, compactor.prompt.max_focus_bytes);
    if (try run(t, &result, .manual, text) == .nothing) t.surface.onNotice(nothing_text);
    return result;
}

fn ctxOf(t: *Turn) compactor.run.Ctx {
    return .{
        .gpa = t.gpa,
        .io = t.io,
        .cfg = t.cfg,
        .gw = t.gw,
        .session = t.session,
        .history = t.history,
        .history_arena = t.history_arena,
        .gauge = t.gauge,
        .cancel = t.cancel,
        .model_ref = t.model_ref,
        .notice = .{ .ctx = t, .sayFn = say },
        .on_start = .{ .ctx = t, .f = started },
    };
}

fn say(ctx: *anyopaque, text: []const u8) void {
    const t: *Turn = @ptrCast(@alignCast(ctx));
    t.surface.onNotice(text);
}

fn started(ctx: *anyopaque) void {
    const t: *Turn = @ptrCast(@alignCast(ctx));
    t.surface.onCompacting();
}

/// The compaction starts: R21's spinner, then M2c R20's PreCompact hooks, whose outcome never
/// stops it. `compactor.run.compact` calls this only when there is something to compact.
const Starting = struct {
    t: *Turn,
    manual: bool,
    focus: []const u8,

    fn call(ctx: *anyopaque) void {
        const s: *Starting = @ptrCast(@alignCast(ctx));
        s.t.surface.onCompacting();
        // A cancel while redacting a hook's words: the summary request then ends as cancelled.
        hooks_glue.preCompact(s.t, s.manual, s.focus) catch s.t.cancel.store(true, .release);
    }
};
