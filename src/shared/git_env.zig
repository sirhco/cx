//! The git settings and environment of the git that cx runs unasked: `vcs`'s own commands
//! (M3b R30) and `git` through the `shell` tool in auto mode (M2a R13). Here so that `vcs`, which
//! depends on `shared` only, uses the same ones as `tools`.
const std = @import("std");
const paths = @import("paths.zig");

/// The user's own settings count, so those are set here that would make git start a program that
/// the project has: its own one by a relative name, or one that the settings of a submodule name.
pub const settings = [_][2][]const u8{
    .{ "diff.autoRefreshIndex", "false" },
    .{ "core.fsmonitor", "false" },
    .{ "core.hooksPath", "/dev/null" },
    // These run git in a submodule, also in one that only a commit names.
    .{ "diff.submodule", "short" },
    .{ "status.submoduleSummary", "false" },
    // These start the programs for signatures, which nothing that runs unasked needs.
    .{ "log.showSignature", "false" },
    .{ "format.pretty", "medium" },
    // So does `branch.sort`, and a setting cannot clear that.
    .{ "gpg.program", "/dev/null" },
    .{ "gpg.openpgp.program", "/dev/null" },
    .{ "gpg.x509.program", "/dev/null" },
    .{ "gpg.ssh.program", "/dev/null" },
};

/// Whether the `GIT_*` variable `name` stands for the user's own settings files or settings: the
/// only ones that stay. The others choose other repositories, objects, settings, programs and
/// files to write to.
pub fn own(name: []const u8) bool {
    for ([_][]const u8{ "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM", "GIT_CONFIG_NOSYSTEM", "GIT_CONFIG_COUNT", "GIT_ATTR_NOSYSTEM" }) |x| {
        if (std.mem.eql(u8, name, x)) return true;
    }
    return std.mem.startsWith(u8, name, "GIT_CONFIG_KEY_") or std.mem.startsWith(u8, name, "GIT_CONFIG_VALUE_");
}

/// A copy of `env`, owned by `gpa`, without the `GIT_*` variables that are not `own`.
pub fn clean(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) error{OutOfMemory}!std.process.Environ.Map {
    var m = try env.clone(gpa);
    errdefer m.deinit();
    for (env.keys()) |k| {
        if (std.mem.startsWith(u8, k, "GIT_") and !own(k)) _ = m.swapRemove(k);
    }
    return m;
}

/// PATH without the folders that are empty, relative or in the project at `real_root`: git looks for
/// other programs there, such as those of the user's filters. For a linked worktree, whose git
/// folder `git_dir` is elsewhere, also without those in the repository's main folder. Null when
/// none is left.
pub fn programPath(arena: std.mem.Allocator, io: std.Io, path_value: ?[]const u8, real_root: []const u8, git_dir: []const u8) error{ OutOfMemory, Canceled }!?[]const u8 {
    var main: ?[]const u8 = null;
    if (!paths.below(git_dir, real_root)) {
        // The safety check made sure that it is `worktrees/<name>` in the common folder.
        const common = std.fs.path.dirnamePosix(std.fs.path.dirnamePosix(git_dir) orelse return null) orelse return null;
        main = if (std.mem.eql(u8, std.fs.path.basename(common), ".git")) std.fs.path.dirnamePosix(common) else common;
    }
    return paths.programPath(arena, io, path_value, real_root, if (main) |m| &.{m} else &.{});
}

test "M3b R30: only the user's own git variables stay" {
    const gpa = std.testing.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    for ([_][2][]const u8{
        .{ "GIT_DIR", "/x" },
        .{ "GIT_EXEC_PATH", "/x" },
        .{ "GIT_SSH_COMMAND", "x" },
        .{ "GIT_CONFIG_GLOBAL", "/dev/null" },
        .{ "GIT_CONFIG_NOSYSTEM", "1" },
        .{ "GIT_CONFIG_COUNT", "1" },
        .{ "GIT_CONFIG_KEY_0", "a.b" },
        .{ "GIT_CONFIG_VALUE_0", "c" },
        .{ "HOME", "/h" },
    }) |v| try env.put(v[0], v[1]);
    var m = try clean(gpa, &env);
    defer m.deinit();
    for ([_][]const u8{ "GIT_DIR", "GIT_EXEC_PATH", "GIT_SSH_COMMAND" }) |k| try std.testing.expectEqual(null, m.get(k));
    for ([_][]const u8{ "GIT_CONFIG_GLOBAL", "GIT_CONFIG_NOSYSTEM", "GIT_CONFIG_COUNT", "GIT_CONFIG_KEY_0", "GIT_CONFIG_VALUE_0", "HOME" }) |k| try std.testing.expect(m.get(k) != null);
    try std.testing.expect(own("GIT_ATTR_NOSYSTEM") and !own("GIT_WORK_TREE"));
    try std.testing.expectEqual(@as(usize, 11), settings.len);
    try std.testing.expectEqualStrings("core.hooksPath", settings[2][0]);
    try std.testing.expectEqualStrings("/dev/null", settings[2][1]);
}

test "M3b R30: a linked worktree's PATH leaves out the main folder too" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "main/bin", "wt/bin", "other" }) |d| try tmp.dir.createDirPath(io, d);
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const main = try std.fs.path.join(a, &.{ base, "main" });
    const wt = try std.fs.path.join(a, &.{ base, "wt" });
    const path = try std.fmt.allocPrint(a, "{s}/bin:{s}/bin:{s}/other:relative:", .{ main, wt, base });
    const other = try std.fs.path.join(a, &.{ base, "other" });
    // A linked worktree: its git folder is in the main folder's `.git/worktrees`.
    try std.testing.expectEqualStrings(other, (try programPath(a, io, path, wt, try std.fs.path.join(a, &.{ main, ".git/worktrees/wt" }))).?);
    // The main folder's own: only the project's entries go.
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}/bin:{s}", .{ wt, other }), (try programPath(a, io, path, main, try std.fs.path.join(a, &.{ main, ".git" }))).?);
    try std.testing.expectEqual(null, try programPath(a, io, try std.fmt.allocPrint(a, "{s}/bin", .{main}), main, try std.fs.path.join(a, &.{ main, ".git" })));
}
