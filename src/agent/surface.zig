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
    /// `summary` is the call's raw argument JSON (model-supplied, untrusted).
    askPermissionFn: *const fn (*anyopaque, tool: []const u8, summary: []const u8) Decision,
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
    pub fn askPermission(self: Surface, tool: []const u8, summary: []const u8) Decision {
        return self.askPermissionFn(self.ctx, tool, summary);
    }
};

test {
    std.testing.refAllDecls(@This());
}
