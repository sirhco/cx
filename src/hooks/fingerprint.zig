//! The project's hook fingerprint (M2c R5): what a trust answer is stored for.
const std = @import("std");
const config = @import("../config/config.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;

/// Lowercase hex SHA-256 of the list's canonical form: the number of hooks, then for each in
/// order its event, matcher and command, each with its length before it, and its timeout. What
/// file a hook came from, and how that file was written, does not count.
pub fn fingerprint(list: []const config.Hook) [64]u8 {
    var h = Sha256.init(.{});
    int(&h, list.len);
    for (list) |x| {
        str(&h, @tagName(x.event));
        str(&h, x.matcher);
        str(&h, x.command);
        int(&h, x.timeout_s);
    }
    var digest: [Sha256.digest_length]u8 = undefined;
    h.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn int(h: *Sha256, n: u64) void {
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, n, .little);
    h.update(&b);
}

fn str(h: *Sha256, s: []const u8) void {
    int(h, s.len);
    h.update(s);
}

/// The project's hooks of a repository with `files` (path, content) and no user config.
fn printOf(files: []const [2][]const u8) ![64]u8 {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/.git");
    try tmp.dir.createDirPath(io, "repo/.cx");
    try tmp.dir.createDirPath(io, "home");
    for (files) |f| try tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("CX_HOME", try std.fs.path.join(a, &.{ base, "home" }));
    var l = try config.load(std.testing.allocator, io, &env, try std.fs.path.join(a, &.{ base, "repo" }));
    defer l.deinit();
    try std.testing.expectEqual(@as(usize, 0), l.warnings.len);
    return fingerprint(l.project_hooks);
}

test "R5: layout, comments, key order and the file split keep the fingerprint; any change of a hook changes it" {
    const one = "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"Bash\",\"hooks\":[{\"type\":\"command\",\"command\":\"./check.sh\",\"timeout\":30}]}],\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"say done\"}]}]}}";
    const base = try printOf(&.{.{ "repo/cx.jsonc", one }});
    for ([_][]const [2][]const u8{
        &.{.{ "repo/cx.jsonc", "// hooks\n{\n  \"hooks\": {\n    \"PreToolUse\": [ { \"hooks\": [ { \"timeout\": 30, \"command\": \"./check.sh\", \"type\": \"command\" } ], \"matcher\": \"Bash\" } ],\n    /* end */ \"Stop\": [{\"hooks\":[{\"type\":\"command\",\"command\":\"say done\"}]}]\n  }\n}\n" }},
        &.{
            .{ "repo/cx.jsonc", "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"Bash\",\"hooks\":[{\"type\":\"command\",\"command\":\"./check.sh\",\"timeout\":30}]}]}}" },
            .{ "repo/.cx/config.jsonc", "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"say done\"}]}]}}" },
        },
    }) |files| try std.testing.expectEqualStrings(&base, &try printOf(files));
    for ([_][]const u8{
        "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"Bash\",\"hooks\":[{\"type\":\"command\",\"command\":\"./check2.sh\",\"timeout\":30}]}],\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"say done\"}]}]}}",
        "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"Bash\",\"hooks\":[{\"type\":\"command\",\"command\":\"./check.sh\",\"timeout\":31}]}],\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"say done\"}]}]}}",
        "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"Edit\",\"hooks\":[{\"type\":\"command\",\"command\":\"./check.sh\",\"timeout\":30}]}],\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"say done\"}]}]}}",
        "{\"hooks\":{\"PostToolUse\":[{\"matcher\":\"Bash\",\"hooks\":[{\"type\":\"command\",\"command\":\"./check.sh\",\"timeout\":30}]}],\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"say done\"}]}]}}",
        // The order.
        "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"say done\"}]}],\"PreToolUse\":[{\"matcher\":\"Bash\",\"hooks\":[{\"type\":\"command\",\"command\":\"./check.sh\",\"timeout\":30}]}]}}",
    }) |other| {
        errdefer std.debug.print("{s}\n", .{other});
        try std.testing.expect(!std.mem.eql(u8, &base, &try printOf(&.{.{ "repo/cx.jsonc", other }})));
    }
    // No hooks have a fingerprint too, and it is not that of any list.
    try std.testing.expect(!std.mem.eql(u8, &base, &fingerprint(&.{})));
    for (base) |c| try std.testing.expect(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'));
}
