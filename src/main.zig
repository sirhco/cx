const std = @import("std");
const cli = @import("cli/cli.zig");
const ui = @import("ui/ui.zig");
const shared = @import("shared/shared.zig");

pub const panic = std.debug.FullPanic(onPanic);
/// So that an allocation in a Debug build does not take a cancel away.
pub const std_options_debug_io = shared.debug_io.io;

/// Puts the terminal back first, so that the message can be read. Nothing else would end the
/// commands that run, which have process groups of their own.
fn onPanic(msg: []const u8, first_trace_addr: ?usize) noreturn {
    ui.tty.emergencyRestore();
    shared.process.killAll();
    std.debug.defaultPanic(msg, first_trace_addr);
}

pub fn main(init: std.process.Init) !void {
    const code = try cli.run(init);
    if (code != 0) std.process.exit(code);
}
