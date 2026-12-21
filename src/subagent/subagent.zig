//! Agents (M3b): what an agent is, where definitions come from, the agent of a turn, the text
//! of `cx agent list` and the title agent. `tools`, `agent`, `config` and `session` never
//! import this module.
const std = @import("std");
pub const defs = @import("defs.zig");
pub const frontmatter = @import("frontmatter.zig");
pub const discover = @import("discover.zig");
pub const Running = @import("running.zig").Running;
pub const list_cmd = @import("list_cmd.zig");
pub const title = @import("title.zig");
pub const task_tool = @import("task_tool.zig");
pub const Runner = @import("runner.zig").Runner;
pub const RunnerOptions = @import("runner.zig").Options;
pub const child_surface = @import("child_surface.zig");
pub const worktree_task = @import("worktree_task.zig");
pub const child = @import("child.zig");
pub const Agent = defs.Agent;
pub const max_children = defs.max_children;
pub const max_tasks_per_turn = defs.max_tasks_per_turn;
pub const Mode = defs.Mode;
pub const Set = discover.Set;
pub const Chosen = discover.Chosen;
pub const find = discover.find;
pub const choose = discover.choose;
pub const startModel = discover.startModel;

test {
    std.testing.refAllDecls(@This());
    _ = @import("defs.zig");
    _ = @import("frontmatter.zig");
    _ = @import("discover.zig");
    _ = @import("running.zig");
    _ = @import("list_cmd.zig");
    _ = @import("title.zig");
    _ = @import("task_tool.zig");
    _ = @import("slots.zig");
    _ = @import("offer.zig");
    _ = @import("child_surface.zig");
    _ = @import("runner.zig");
    _ = @import("runner_test.zig");
    _ = @import("worktree_task.zig");
    _ = @import("child.zig");
}
