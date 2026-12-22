//! The inline terminal UI behind `cx` without a subcommand.
const std = @import("std");
const run_mod = @import("run.zig");
pub const tty = @import("tty.zig");

pub const Options = run_mod.Options;
pub const run = run_mod.run;

test {
    _ = @import("width.zig");
    _ = @import("style.zig");
    _ = @import("wrap.zig");
    _ = @import("keys.zig");
    _ = @import("tty.zig");
    _ = @import("live.zig");
    _ = @import("block_parse.zig");
    _ = @import("highlight.zig");
    _ = @import("markdown.zig");
    _ = @import("editor.zig");
    _ = @import("picker.zig");
    _ = @import("complete.zig");
    _ = @import("written.zig");
    _ = @import("diff.zig");
    _ = @import("cards.zig");
    _ = @import("task_cards.zig");
    _ = @import("turn_stats.zig");
    _ = @import("bridge.zig");
    _ = @import("shown_test.zig");
    _ = @import("footer.zig");
    _ = @import("view.zig");
    _ = @import("prompt.zig");
    _ = @import("prompt_test.zig");
    _ = @import("commands.zig");
    _ = @import("permission_commands.zig");
    _ = @import("app.zig");
    _ = @import("app_test.zig");
    _ = @import("walk.zig");
    _ = @import("run.zig");
    _ = @import("run_test.zig");
    _ = @import("extension_commands.zig");
    _ = @import("mcp_commands.zig");
    _ = @import("extension_test.zig");
    _ = @import("agent_commands.zig");
    _ = @import("agent_test.zig");
    _ = @import("title_test.zig");
    _ = @import("copilot_list_test.zig");
}
