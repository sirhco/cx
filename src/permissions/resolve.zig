//! C1 R16: the second form of an absolute rule pattern, with its folder spelled as it really
//! is. On macOS a deny of `/tmp/x` then also covers `/private/tmp/x`. Only deny and ask rules
//! get it: a symlink in a repository must never widen what an allow covers.
const std = @import("std");
const types = @import("types.zig");

/// Copies of `rules` in `arena`. A deny or ask path rule whose pattern is absolute and whose literal
/// prefix resolves to another real path gets `real_pattern = <real prefix><rest>`. At most one
/// `realpath` per part of the prefix of an absolute pattern. Reads the file system: never before
/// the first paint. An allow rule gets no second form: a symlink in a repository (`out` ->
/// `/home/u/bin`) would otherwise widen an allow of `<repo>/out/**` to the folder it points at.
pub fn resolveRules(arena: std.mem.Allocator, io: std.Io, rules: []const types.Rule) error{ OutOfMemory, Canceled }![]types.Rule {
    const out = try arena.dupe(types.Rule, rules);
    for (out) |*r| {
        if (r.tool != .read and r.tool != .edit and r.tool != .any) continue;
        if (r.action == .allow) continue;
        const pattern = r.pattern orelse continue;
        r.real_pattern = try realForm(arena, io, pattern);
    }
    return out;
}

/// `pattern` with its literal prefix resolved. The nearest folder of the prefix that exists is
/// resolved, and the parts below it that do not exist yet are kept as written: a deny of
/// `/tmp/out.txt` covers `/private/tmp/out.txt` before it is made. Glob characters in the
/// resolved spelling are escaped. Null when the pattern is not absolute, has a glob in its first
/// part, or its prefix does not resolve or resolves to itself.
pub fn realForm(arena: std.mem.Allocator, io: std.Io, pattern: []const u8) error{ OutOfMemory, Canceled }!?[]const u8 {
    if (pattern.len < 2 or pattern[0] != '/') return null;
    const end = literalEnd(pattern) orelse return null;
    // Walk up from the whole prefix to the nearest part that exists; `/` always does.
    var known = end;
    const real = while (true) {
        break std.Io.Dir.realPathFileAbsoluteAlloc(io, if (known == 0) "/" else pattern[0..known], arena) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            error.FileNotFound => {
                if (known == 0) return null;
                known = std.mem.lastIndexOfScalar(u8, pattern[0..known], '/').?;
                continue;
            },
            else => return null,
        };
    };
    var out: std.ArrayList(u8) = .empty;
    // `/` resolved: the rest starts with its own slash.
    for (if (std.mem.eql(u8, real, "/")) "" else real) |c| {
        if (std.mem.indexOfScalar(u8, "*?[\\", c) != null) try out.append(arena, '\\');
        try out.append(arena, c);
    }
    try out.appendSlice(arena, pattern[known..]);
    if (out.items.len == 0) try out.append(arena, '/');
    if (std.mem.eql(u8, out.items, pattern)) return null;
    return out.items;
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
        // The prefix does not exist yet: its nearest folder that does is resolved (fix round 1).
        .{ try std.mem.concat(a, u8, &.{ link, "/none" }), try std.mem.concat(a, u8, &.{ real, "/none" }) },
        .{ try std.mem.concat(a, u8, &.{ link, "/none/*" }), try std.mem.concat(a, u8, &.{ real, "/none/*" }) },
        .{ try std.mem.concat(a, u8, &.{ link, "/none/deeper/" }), try std.mem.concat(a, u8, &.{ real, "/none/deeper/" }) },
        .{ try std.mem.concat(a, u8, &.{ real, "/none/x" }), null },
        .{ "/cx-test-none-at-all/x", null },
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

test "C1 R16: resolveRules copies the rules and sets the second form of deny and ask path rules only" {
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
        .{ .tool = .edit, .pattern = link_x, .action = .allow },
    };
    const out = try resolveRules(a, io, &rules);
    try std.testing.expectEqual(@as(usize, 5), out.len);
    const real_x = try std.fs.path.join(a, &.{ base, "real", "x" });
    try std.testing.expectEqualStrings(real_x, out[0].real_pattern.?);
    try std.testing.expectEqualStrings(real_x, out[1].real_pattern.?);
    try std.testing.expectEqual(null, out[2].real_pattern);
    try std.testing.expectEqual(null, out[3].real_pattern);
    // An allow matches only as written.
    try std.testing.expectEqual(null, out[4].real_pattern);
    try std.testing.expectEqual(null, rules[0].real_pattern);
    try std.testing.expectEqualStrings(link_x, out[0].pattern.?);
}

test "C1 R16: glob characters in the real spelling are escaped" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "d[x]*?");
    try tmp.dir.symLink(io, "d[x]*?", "link", .{});
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const got = (try realForm(a, io, try std.mem.concat(a, u8, &.{ base, "/link/*.zig" }))).?;
    try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ base, "/d\\[x]\\*\\?/*.zig" }), got);
    // The second form matches the real folder only, not `/dx/...` that `[x]` would.
    const wildmatch = @import("../shared/shared.zig").wildmatch;
    try std.testing.expect(wildmatch.match(got, try std.mem.concat(a, u8, &.{ base, "/d[x]*?/a.zig" }), .{ .pathname = true }));
    try std.testing.expect(!wildmatch.match(got, try std.mem.concat(a, u8, &.{ base, "/dx*?/a.zig" }), .{ .pathname = true }));
    try std.testing.expect(!wildmatch.match(got, try std.mem.concat(a, u8, &.{ base, "/d[x]ab/a.zig" }), .{ .pathname = true }));
}

test "C1 R16: a deny of a file that does not exist yet covers its real spelling" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real");
    try tmp.dir.symLink(io, "real", "link", .{});
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const patterns = @import("patterns.zig");
    const rules = [_]types.Rule{.{ .tool = .edit, .pattern = try std.mem.concat(a, u8, &.{ base, "/link/out.txt" }), .action = .deny }};
    const out = try resolveRules(a, io, &rules);
    const real = try std.mem.concat(a, u8, &.{ base, "/real/out.txt" });
    try std.testing.expectEqualStrings(real, out[0].real_pattern.?);
    const t: types.Target = .{ .text = real, .subject = .{ .edit = .{ .given = real, .real = real, .inside = false } } };
    const at: patterns.Places = .{ .root = "/p", .real_root = "/p", .home = null };
    try std.testing.expectEqual(patterns.Match.yes, patterns.rule(out[0], t, at));
    try std.testing.expectEqual(patterns.Match.no, patterns.rule(rules[0], t, at));
}
