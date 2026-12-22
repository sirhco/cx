//! What the agent loop reports to and asks of its user interface (headless CLI now, TUI
//! later). Callbacks are never called concurrently with each other, with two exceptions:
//! `onToolFinishFn` (calls that run together), and turns with `task` children (M3b). There
//! `subagent.Runner` wraps the turn's surface, so that the parent's reports and the children's
//! forwarded ones (`onNoticeFn`, `onHookNoticeFn`, `onHookWarningFn`, `onCompactionUsageFn`,
//! `onChildFn`) come one at a time under one lock. Children's `askPermissionFn` and asker calls
//! come one at a time in the order asked, by turns of their own, and may overlap with those
//! reports. Otherwise tool and permission callbacks run on the task that called
//! `loop.runTurn`; `onEventFn` may run on the gateway's attempt task while `gw.run` streams.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const gateway = @import("../gateway/gateway.zig");
const tools = @import("../tools/tools.zig");
const chat = shared.chat;

/// The user's answer to a permission prompt. `deny_noninteractive` means nobody could be
/// asked (headless without `--yes`); the turn ends as `denied_noninteractive`. The last two
/// allow the call and remember `Ask.session` or `Ask.project`, which must not be null then.
pub const Decision = enum { allow, deny, deny_noninteractive, allow_session, allow_project };

/// A question whether a call may run. Everything is valid during `askPermission` only.
pub const Ask = struct {
    /// Model-supplied and untrusted.
    call: chat.ToolCall,
    /// The change it would make to files, if that could be worked out.
    preview: ?tools.Preview = null,
    /// Why cx asks; empty when only the mode does.
    reason: []const u8 = "",
    /// What would be allowed from now on in this session, and in this project. Null: not offered.
    session: ?[]const u8 = null,
    project: ?[]const u8 = null,
    /// M3b R23: for a child's call, `<agent> · <description>: `, shown before the question.
    label: []const u8 = "",
    /// M3c R6: for a child's call, the id of the parent's `task` call that runs it; else empty.
    task_id: []const u8 = "",
};

/// What a compaction did (M2b R21). Valid during the call.
pub const Compacted = struct {
    /// Estimates of context use, in tokens.
    before: u64,
    after: u64,
    /// The model that wrote the summary; empty for the fallback.
    model: []const u8 = "",
    /// Why there is no summary (R13); null when there is one.
    fallback: ?[]const u8 = null,
};

pub const Surface = struct {
    ctx: *anyopaque,
    onEventFn: *const fn (*anyopaque, gateway.Event) anyerror!void,
    onToolStartFn: *const fn (*anyopaque, chat.ToolCall) anyerror!void,
    onToolResultFn: *const fn (*anyopaque, chat.ToolResult) anyerror!void,
    /// Optional. Called once for every call of a step as soon as it has its result, also when
    /// it did not run (`elapsed_ms` 0). Calls that run together report from their own tasks,
    /// so unlike the others this one must be thread-safe. `result` is valid during the call.
    /// `shown` (LA R1): what the tool gave the terminal besides its result, valid during the
    /// call; empty for a call that did not run or is not `ok`. It is for the user's eyes only.
    onToolFinishFn: ?*const fn (*anyopaque, call: chat.ToolCall, result: chat.ToolResult, elapsed_ms: u64, shown: tools.Shown) void = null,
    /// Optional. Called after each usage record that the turn logs. `context_tokens`: input plus
    /// output of the step's last attempt, or 0 for a step that was cut off. Runs on the turn's task.
    onUsageFn: ?*const fn (*anyopaque, record: chat.Usage, context_tokens: u64) void = null,
    /// May wait for the user. When `Turn.cancel` is set, or the wait returns
    /// `error.Canceled` (then it sets `Turn.cancel` itself), it returns `deny`.
    askPermissionFn: *const fn (*anyopaque, Ask) Decision,
    /// Optional. Something to tell the user that is not for the model. Valid during the call.
    onNoticeFn: ?*const fn (*anyopaque, text: []const u8) void = null,
    /// Optional. A line about hooks, shown dimmed (M2c R14, R15, R22): a warning, a
    /// `systemMessage`, "hook added context (N bytes)". Redacted, valid during the call. Runs on
    /// the turn's task.
    onHookNoticeFn: ?*const fn (*anyopaque, text: []const u8) void = null,
    /// Optional. A hook line that is a warning (a failed hook, `hook <Event> (<source>): <why>`,
    /// or the glue's own `hook <Event>: <why>`), as `onHookNoticeFn`. Null: it goes to
    /// `onHookNoticeFn` (the UI shows both dimmed); `cx ask` prints it as `cx: warning:`.
    onHookWarningFn: ?*const fn (*anyopaque, text: []const u8) void = null,
    /// Optional. A compaction starts (R21's spinner). Runs on the turn's task, as do the next two.
    onCompactingFn: ?*const fn (*anyopaque) void = null,
    /// Optional. A compaction ended with a new history.
    onCompactedFn: ?*const fn (*anyopaque, Compacted) void = null,
    /// Optional. A summary request's usage, logged with its model. It says nothing about how full
    /// the context is (R18). Also a child's request (M3b R27), from the child's task.
    onCompactionUsageFn: ?*const fn (*anyopaque, model: []const u8, record: chat.Usage) void = null,
    /// Optional. M3b R24: a call of the child of the `task` call `task_id` has its result.
    /// Children run at once, so this must be thread-safe. Valid during the call.
    onChildFn: ?*const fn (*anyopaque, task_id: []const u8, call: chat.ToolCall, status: chat.ToolStatus) void = null,
    /// False when `askPermission` does not show the preview: then none is worked out, and it
    /// gets null.
    wants_previews: bool = true,
    /// False when `askPermission` never waits for anyone (`cx ask`, which answers
    /// `deny_noninteractive` at once): then no Notification hook fires for it (M2c R23).
    interactive: bool = true,
    /// Passed to tools as `Context.asker` (the `question` tool); null when headless,
    /// where nobody answers `askPermission` either.
    asker: ?tools.Asker,

    pub fn onEvent(self: Surface, ev: gateway.Event) !void {
        return self.onEventFn(self.ctx, ev);
    }
    pub fn onToolStart(self: Surface, call: chat.ToolCall) !void {
        return self.onToolStartFn(self.ctx, call);
    }
    pub fn onToolResult(self: Surface, result: chat.ToolResult) !void {
        return self.onToolResultFn(self.ctx, result);
    }
    pub fn onToolFinish(self: Surface, call: chat.ToolCall, result: chat.ToolResult, elapsed_ms: u64, shown: tools.Shown) void {
        if (self.onToolFinishFn) |f| f(self.ctx, call, result, elapsed_ms, shown);
    }
    pub fn onUsage(self: Surface, record: chat.Usage, context_tokens: u64) void {
        if (self.onUsageFn) |f| f(self.ctx, record, context_tokens);
    }
    pub fn askPermission(self: Surface, ask: Ask) Decision {
        return self.askPermissionFn(self.ctx, ask);
    }
    pub fn onNotice(self: Surface, text: []const u8) void {
        if (self.onNoticeFn) |f| f(self.ctx, text);
    }
    pub fn onHookNotice(self: Surface, text: []const u8) void {
        if (self.onHookNoticeFn) |f| f(self.ctx, text);
    }
    pub fn onHookWarning(self: Surface, text: []const u8) void {
        if (self.onHookWarningFn orelse self.onHookNoticeFn) |f| f(self.ctx, text);
    }
    pub fn onCompacting(self: Surface) void {
        if (self.onCompactingFn) |f| f(self.ctx);
    }
    pub fn onCompacted(self: Surface, c: Compacted) void {
        if (self.onCompactedFn) |f| f(self.ctx, c);
    }
    pub fn onCompactionUsage(self: Surface, model: []const u8, record: chat.Usage) void {
        if (self.onCompactionUsageFn) |f| f(self.ctx, model, record);
    }
    pub fn onChild(self: Surface, task_id: []const u8, call: chat.ToolCall, status: chat.ToolStatus) void {
        if (self.onChildFn) |f| f(self.ctx, task_id, call, status);
    }
};

test {
    std.testing.refAllDecls(@This());
}

test "M2c R14: a hook warning goes to onHookWarningFn, else to onHookNoticeFn" {
    const Rec = struct {
        notes: u32 = 0,
        warnings: u32 = 0,
        fn of(ctx: *anyopaque) *@This() {
            return @ptrCast(@alignCast(ctx));
        }
        fn note(ctx: *anyopaque, _: []const u8) void {
            of(ctx).notes += 1;
        }
        fn warning(ctx: *anyopaque, _: []const u8) void {
            of(ctx).warnings += 1;
        }
        fn ask(_: *anyopaque, _: Ask) Decision {
            return .deny;
        }
        fn ev(_: *anyopaque, _: gateway.Event) anyerror!void {}
        fn start(_: *anyopaque, _: chat.ToolCall) anyerror!void {}
        fn result(_: *anyopaque, _: chat.ToolResult) anyerror!void {}
    };
    var r: Rec = .{};
    var s: Surface = .{ .ctx = &r, .onEventFn = Rec.ev, .onToolStartFn = Rec.start, .onToolResultFn = Rec.result, .askPermissionFn = Rec.ask, .asker = null, .onHookNoticeFn = Rec.note };
    s.onHookWarning("hook Stop: x");
    try std.testing.expectEqual(@as(u32, 1), r.notes);
    s.onHookWarningFn = Rec.warning;
    s.onHookWarning("hook Stop: x");
    s.onHookNotice("hook added context (1 bytes)");
    try std.testing.expectEqual(@as(u32, 2), r.notes);
    try std.testing.expectEqual(@as(u32, 1), r.warnings);
}

test "M3b R23, R24: a child's finished call reaches onChildFn; the label is part of the question" {
    const Rec = struct {
        calls: u32 = 0,
        last: chat.ToolStatus = .ok,
        fn of(ctx: *anyopaque) *@This() {
            return @ptrCast(@alignCast(ctx));
        }
        fn child(ctx: *anyopaque, task_id: []const u8, call: chat.ToolCall, status: chat.ToolStatus) void {
            std.debug.assert(std.mem.eql(u8, task_id, "t1") and std.mem.eql(u8, call.name, "read"));
            of(ctx).calls += 1;
            of(ctx).last = status;
        }
        fn ask(_: *anyopaque, q: Ask) Decision {
            return if (std.mem.eql(u8, q.label, "explore · Find x: ")) .allow else .deny;
        }
        fn ev(_: *anyopaque, _: gateway.Event) anyerror!void {}
        fn start(_: *anyopaque, _: chat.ToolCall) anyerror!void {}
        fn result(_: *anyopaque, _: chat.ToolResult) anyerror!void {}
    };
    var r: Rec = .{};
    var s: Surface = .{ .ctx = &r, .onEventFn = Rec.ev, .onToolStartFn = Rec.start, .onToolResultFn = Rec.result, .askPermissionFn = Rec.ask, .asker = null };
    const call: chat.ToolCall = .{ .id = "c", .name = "read", .args_json = "{}" };
    s.onChild("t1", call, .ok);
    try std.testing.expectEqual(@as(u32, 0), r.calls);
    s.onChildFn = Rec.child;
    s.onChild("t1", call, .denied);
    try std.testing.expectEqual(@as(u32, 1), r.calls);
    try std.testing.expectEqual(chat.ToolStatus.denied, r.last);
    try std.testing.expectEqual(Decision.allow, s.askPermission(.{ .call = call, .label = "explore · Find x: " }));
    try std.testing.expectEqual(Decision.deny, s.askPermission(.{ .call = call }));
}
