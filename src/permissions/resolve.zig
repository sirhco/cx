//! C1 R16: the second form of an absolute rule pattern, with its folder spelled as it really
//! is. On macOS a deny of `/tmp/x` then also covers `/private/tmp/x`.
const std = @import("std");
const types = @import("types.zig");

/// Copies of `rules` in `arena`. A path rule whose pattern is absolute and whose literal
/// prefix resolves to another real path gets `real_pattern = <real prefix><rest>`. At most one
/// `realpath` per absolute pattern. Reads the file system: never before the first paint.
pub fn resolveRules(arena: std.mem.Allocator, io: std.Io, rules: []const types.Rule) error{ OutOfMemory, Canceled }![]types.Rule {
    const out = try arena.dupe(types.Rule, rules);
    for (out) |*r| {
        if (r.tool != .read and r.tool != .edit and r.tool != .any) continue;
        const pattern = r.pattern orelse continue;
        r.real_pattern = try realForm(arena, io, pattern);
    }
    return out;
}

/// `pattern` with its literal prefix resolved. Null when the pattern is not absolute, has a
/// glob in its first part, or its prefix does not resolve or resolves to itself.
pub fn realForm(arena: std.mem.Allocator, io: std.Io, pattern: []const u8) error{ OutOfMemory, Canceled }!?[]const u8 {
    if (pattern.len < 2 or pattern[0] != '/') return null;
    const end = literalEnd(pattern) orelse return null;
    const prefix = pattern[0..end];
    const real = std.Io.Dir.realPathFileAbsoluteAlloc(io, prefix, arena) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => return null,
    };
    if (std.mem.eql(u8, real, prefix)) return null;
    return try std.mem.concat(arena, u8, &.{ real, pattern[end..] });
}

/// Where the parts before the first one with `*`, `?`, `[` or `\` end: `/a/b` of `/a/b/*.zig`.
/// A slash at the end stays in the rest. Null for a glob in the first part.
fn literalEnd(pattern: []const u8) ?usize {
    const body = if (pattern[pattern.len - 1] == '/') pattern.len - 1 else pattern.len;
    var end: usize = 0;
    var start: usize = 1;
    while (start <= body) {
        const next = std.mem.indexOfScalarPos(u8, pattern[0..body], start, '/') orelse body;
        if (std.mem.indexOfAny(u8, pattern[start..next], "*?[\\") != null) break;
        end = next;
        start = next + 1;
    }
    return if (end == 0) null else end;
}

test "C1 R16: the literal prefix of an absolute pattern is resolved; the rest is kept" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "real/x", .data = "" });
    try tmp.dir.symLink(io, "real", "link", .{});
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const link = try std.fs.path.join(a, &.{ base, "link" });
    const real = try std.fs.path.join(a, &.{ base, "real" });
    const C = struct { []const u8, ?[]const u8 };
    for ([_]C{
        .{ try std.mem.concat(a, u8, &.{ link, "/x" }), try std.mem.concat(a, u8, &.{ real, "/x" }) },
        .{ try std.mem.concat(a, u8, &.{ link, "/*.zig" }), try std.mem.concat(a, u8, &.{ real, "/*.zig" }) },
        .{ try std.mem.concat(a, u8, &.{ link, "/sub/" }), try std.mem.concat(a, u8, &.{ real, "/sub/" }) },
        .{ try std.mem.concat(a, u8, &.{ link, "/sub/**" }), try std.mem.concat(a, u8, &.{ real, "/sub/**" }) },
        .{ try std.mem.concat(a, u8, &.{ link, "/s[u]b/x" }), try std.mem.concat(a, u8, &.{ real, "/s[u]b/x" }) },
        // Already real.
        .{ try std.mem.concat(a, u8, &.{ real, "/x" }), null },
        // The prefix does not exist.
        .{ try std.mem.concat(a, u8, &.{ link, "/none" }), null },
        .{ try std.mem.concat(a, u8, &.{ link, "/none/*" }), null },
        // A glob in the first part, or not absolute.
        .{ "/*/x", null },
        .{ "/[ab]/x", null },
        .{ "/", null },
        .{ "src/*.zig", null },
        .{ "~/x", null },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        const got = try realForm(a, io, c[0]);
        if (c[1]) |want| try std.testing.expectEqualStrings(want, got.?) else try std.testing.expectEqual(null, got);
    }
}

test "C1 R16: resolveRules copies the rules and sets the second form of path rules only" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real");
    try tmp.dir.writeFile(io, .{ .sub_path = "real/x", .data = "" });
    try tmp.dir.symLink(io, "real", "link", .{});
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const link_x = try std.fs.path.join(a, &.{ base, "link", "x" });
    const rules = [_]types.Rule{
        .{ .tool = .read, .pattern = link_x, .action = .deny },
        .{ .tool = .any, .pattern = link_x, .action = .ask },
        .{ .tool = .shell, .pattern = try std.mem.concat(a, u8, &.{ link_x, " *" }), .action = .deny },
        .{ .tool = .edit, .action = .deny },
    };
    const out = try resolveRules(a, io, &rules);
    try std.testing.expectEqual(@as(usize, 4), out.len);
    const real_x = try std.fs.path.join(a, &.{ base, "real", "x" });
    try std.testing.expectEqualStrings(real_x, out[0].real_pattern.?);
    try std.testing.expectEqualStrings(real_x, out[1].real_pattern.?);
    try std.testing.expectEqual(null, out[2].real_pattern);
    try std.testing.expectEqual(null, out[3].real_pattern);
    try std.testing.expectEqual(null, rules[0].real_pattern);
    try std.testing.expectEqualStrings(link_x, out[0].pattern.?);
}
