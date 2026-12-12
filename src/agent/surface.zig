//! What the agent loop reports to and asks of its user interface (headless CLI now, TUI
//! later). Callbacks are never called concurrently with each other. Tool and permission
//! callbacks run on the task that called `loop.runTurn`; `onEventFn` may run on the
//! gateway's attempt task while `gw.run` streams.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const gateway = @import("../gateway/gateway.zig");
const tools = @import("../tools/tools.zig");
const chat = shared.chat;

/// The user's answer to a permission prompt. `deny_noninteractive` means nobody could be
/// asked (headless without `--yes`); the turn ends as `denied_noninteractive`.
pub const Decision = enum { allow, deny, deny_noninteractive };

pub const Surface = struct {
    ctx: *anyopaque,
    onEventFn: *const fn (*anyopaque, gateway.Event) anyerror!void,
    onToolStartFn: *const fn (*anyopaque, chat.ToolCall) anyerror!void,
    onToolResultFn: *const fn (*anyopaque, chat.ToolResult) anyerror!void,
    /// Optional. Called once for every call of a step as soon as it has its result, also when
    /// it did not run (`elapsed_ms` 0). Calls that run together report from their own tasks,
    /// so unlike the others this one must be thread-safe. `result` is valid during the call.
    onToolFinishFn: ?*const fn (*anyopaque, call: chat.ToolCall, result: chat.ToolResult, elapsed_ms: u64) void = null,
    /// Optional. Called after each usage record that the turn logs. `context_tokens`: input plus
    /// output of the step's last attempt, or 0 for a step that was cut off. Runs on the turn's task.
    onUsageFn: ?*const fn (*anyopaque, record: chat.Usage, context_tokens: u64) void = null,
    /// May wait for the user. When `Turn.cancel` is set, or the wait returns
    /// `error.Canceled` (then it sets `Turn.cancel` itself), it returns `deny`.
    /// `call` is model-supplied and untrusted. `preview` is the change it would make to files,
    /// if that could be worked out; both are valid during the call.
    askPermissionFn: *const fn (*anyopaque, call: chat.ToolCall, preview: ?tools.Preview) Decision,
    /// False when `askPermission` does not show the preview: then none is worked out, and it
    /// gets null.
    wants_previews: bool = true,
    /// Passed to tools as `Context.asker` (the `question` tool); null when headless.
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
    pub fn onToolFinish(self: Surface, call: chat.ToolCall, result: chat.ToolResult, elapsed_ms: u64) void {
        if (self.onToolFinishFn) |f| f(self.ctx, call, result, elapsed_ms);
    }
    pub fn onUsage(self: Surface, record: chat.Usage, context_tokens: u64) void {
        if (self.onUsageFn) |f| f(self.ctx, record, context_tokens);
    }
    pub fn askPermission(self: Surface, call: chat.ToolCall, preview: ?tools.Preview) Decision {
        return self.askPermissionFn(self.ctx, call, preview);
    }
};

test {
    std.testing.refAllDecls(@This());
}
