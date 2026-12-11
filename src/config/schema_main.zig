const std = @import("std");
const schema = @import("schema.zig");

/// zig build schema [-- --check <path>]  | writes schema/config.json or checks it is current.
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const want = try schema.generate(gpa);
    defer gpa.free(want);
    var it = init.minimal.args.iterate();
    _ = it.next();
    if (it.next()) |flag| if (std.mem.eql(u8, flag, "--check")) {
        const path = it.next() orelse return error.MissingPath;
        const have = std.Io.Dir.cwd().readFileAlloc(io, path, init.arena.allocator(), .limited(1 << 20)) catch "";
        if (!std.mem.eql(u8, have, want)) {
            std.debug.print("{s} is stale: run `task schema`\n", .{path});
            std.process.exit(1);
        }
        return;
    };
    try std.Io.Dir.cwd().createDirPath(io, "schema");
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = "schema/config.json", .data = want });
}
