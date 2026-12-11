//! Tools front door: the tool interface, the registry with its output cap, the meta
//! tools (`todo`, `question`, `read_tool_result`), and the file tools (`read`, `write`,
//! `edit`, `apply_patch`), and the
//! search tools (`glob`, `grep`).
const std = @import("std");
const tool = @import("tool.zig");
const registry = @import("registry.zig");
pub const meta_tools = @import("meta_tools.zig");
pub const file_tools = @import("file_tools.zig");
pub const edit_apply = @import("edit_apply.zig");
pub const patch = @import("patch.zig");
pub const search_tools = @import("search_tools.zig");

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
    _ = @import("edit_apply.zig");
    _ = @import("file_tools.zig");
    _ = @import("patch.zig");
    _ = @import("shell_jobs.zig");
    _ = @import("search_tools.zig");
    _ = @import("search/regex.zig");
    _ = @import("search/wildmatch.zig");
    _ = @import("search/ignore.zig");
    _ = @import("search/walk.zig");
    _ = @import("search/search_fuzz.zig");
}
