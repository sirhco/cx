//! `cx acp [--model <provider/model>] [--mode <mode>]` (M3c R1): serves ACP on stdin and stdout
//! until stdin ends. Usage errors exit 2 before stdin is read.
const std = @import("std");
const acp = @import("../acp/acp.zig");
const permissions = @import("../permissions/permissions.zig");
const help = @import("help.zig");

pub const usage_text = "usage: cx acp [--model <provider/model>] [--mode <mode>]";

const Parsed = struct { model: ?[]const u8 = null, mode: ?permissions.Mode = null };

fn parse(args: []const []const u8) error{ Usage, Help }!Parsed {
    var p: Parsed = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) return error.Help;
        const is_model = std.mem.eql(u8, arg, "--model");
        if (!is_model and !std.mem.eql(u8, arg, "--mode")) return error.Usage;
        if (i + 1 == args.len) return error.Usage;
        i += 1;
        const v = args[i];
        if (is_model) {
            if (std.mem.indexOfScalar(u8, v, '/') == null) return error.Usage;
            p.model = v;
        } else p.mode = permissions.Mode.parse(v) orelse return error.Usage;
    }
    return p;
}

/// R1: a usage error exits 2 before stdin is read.
pub fn run(init: std.process.Init, args: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    const p = parse(args) catch |e| switch (e) {
        error.Help => {
            try out.print("{s}\n", .{usage_text});
            return 0;
        },
        error.Usage => {
            try err.print("{s}\n", .{usage_text});
            return 2;
        },
    };
    const buf = try init.gpa.alloc(u8, acp.line_buffer_bytes);
    defer init.gpa.free(buf);
    var in = std.Io.File.stdin().readerStreaming(init.io, buf);
    return acp.serve(init.gpa, init.io, init.environ_map, &in.interface, out, err, .{ .model = p.model, .mode = p.mode, .version = help.version });
}

const T = std.testing;

test "M3c R1: flags parse; usage errors say why" {
    const ok = try parse(&.{ "--model", "fake/m", "--mode", "auto" });
    try T.expectEqualStrings("fake/m", ok.model.?);
    try T.expectEqual(permissions.Mode.auto, ok.mode.?);
    try T.expectEqual(@as(?[]const u8, null), (try parse(&.{})).model);
    try T.expectError(error.Usage, parse(&.{"--bogus"}));
    try T.expectError(error.Usage, parse(&.{"--model"}));
    try T.expectError(error.Usage, parse(&.{ "--model", "nomodel" }));
    try T.expectError(error.Usage, parse(&.{ "--mode", "yolo" }));
    try T.expectError(error.Help, parse(&.{"--help"}));
}
