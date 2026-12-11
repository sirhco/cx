const std = @import("std");
const cli = @import("cli/cli.zig");

pub fn main(init: std.process.Init) !void {
    const code = try cli.run(init);
    if (code != 0) std.process.exit(code);
}
