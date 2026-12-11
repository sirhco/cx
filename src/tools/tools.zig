//! Tools front door: the tool interface, the registry with its output cap, and the
//! meta tools (`todo`, `question`, `read_tool_result`).
const std = @import("std");
const tool = @import("tool.zig");
const registry = @import("registry.zig");
pub const meta_tools = @import("meta_tools.zig");

pub const Context = tool.Context;
pub const Asker = tool.Asker;
pub const Output = tool.Output;
pub const Tool = tool.Tool;
pub const TodoList = tool.TodoList;
pub const ReadTracker = tool.ReadTracker;
pub const ShellJobs = tool.ShellJobs;
pub const decodeArgs = tool.decodeArgs;
pub const Registry = registry.Registry;

test {
    std.testing.refAllDecls(@This());
    _ = @import("tool.zig");
    _ = @import("registry.zig");
    _ = @import("meta_tools.zig");
    _ = @import("read_tracker.zig");
    _ = @import("shell_jobs.zig");
}
