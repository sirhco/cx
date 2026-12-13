const std = @import("std");
const cli = @import("cli/cli.zig");
const ui = @import("ui/ui.zig");

pub const panic = std.debug.FullPanic(onPanic);

/// Puts the terminal back first, so that the message can be read.
fn onPanic(msg: []const u8, first_trace_addr: ?usize) noreturn {
    ui.tty.emergencyRestore();
    std.debug.defaultPanic(msg, first_trace_addr);
}

pub fn main(init: std.process.Init) !void {
    const code = try cli.run(init);
    if (code != 0) std.process.exit(code);
}
