const std = @import("std");
pub const help = @import("help.zig");

/// Parses argv and dispatches. Returns the process exit code.
pub fn run(init: std.process.Init) !u8 {
    const io = init.io;
    var it = init.minimal.args.iterate();
    _ = it.next(); // argv[0]
    const first = it.next() orelse return printOut(io, help.text, 0);
    if (std.mem.eql(u8, first, "--version") or std.mem.eql(u8, first, "-V")) {
        return printOut(io, help.version ++ "\n", 0);
    }
    if (std.mem.eql(u8, first, "--help") or std.mem.eql(u8, first, "-h")) {
        return printOut(io, help.text, 0);
    }
    var buf: [256]u8 = undefined;
    var w = std.Io.File.stderr().writer(io, &buf);
    try w.interface.print("cx: unknown command '{s}'. Run cx --help.\n", .{first});
    try w.interface.flush();
    return 1;
}

fn printOut(io: std.Io, bytes: []const u8, code: u8) !u8 {
    try std.Io.File.stdout().writeStreamingAll(io, bytes);
    return code;
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("help.zig");
}
