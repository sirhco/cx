const std = @import("std");
pub const help = @import("help.zig");
pub const auth_cmd = @import("auth_cmd.zig");
pub const ask_cmd = @import("ask_cmd.zig");
pub const sinks = @import("sinks.zig");

/// Most arguments any subcommand takes; more is a usage error.
const max_args = 64;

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
    var w = std.Io.File.stderr().writerStreaming(io, &buf);
    const is_auth = std.mem.eql(u8, first, "auth");
    if (is_auth or std.mem.eql(u8, first, "ask")) {
        var rest: [max_args][]const u8 = undefined;
        var n: usize = 0;
        while (it.next()) |a| {
            if (n == rest.len) {
                try w.interface.writeAll("cx: too many arguments\n");
                try w.interface.flush();
                return 1;
            }
            rest[n] = a;
            n += 1;
        }
        var out_buf: [4096]u8 = undefined;
        var out = std.Io.File.stdout().writerStreaming(io, &out_buf);
        const cmd = if (is_auth) &auth_cmd.run else &ask_cmd.run;
        const code = cmd(init, rest[0..n], &out.interface, &w.interface) catch |e| blk: {
            w.interface.print("cx: {t}\n", .{e}) catch {};
            break :blk 1;
        };
        out.interface.flush() catch {};
        try w.interface.flush();
        return code;
    }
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
    _ = @import("auth_cmd.zig");
    _ = @import("ask_cmd.zig");
    _ = @import("sinks.zig");
}
