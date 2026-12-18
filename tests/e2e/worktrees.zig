//! M3b phase 3 on the built binary: `cx worktree` in a real temp repository.
const std = @import("std");
const H = @import("harness.zig");

const expect = std.testing.expect;
const io = std.testing.io;

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

/// Makes the project a git repository with one commit. The harness copies only a few variables, so git's
/// settings and the commit's author are in the run's environment.
pub fn gitRepo(p: *H.Project) !void {
    for ([_][2][]const u8{
        .{ "HOME", p.base },
        .{ "GIT_CONFIG_GLOBAL", "/dev/null" },
        .{ "GIT_CONFIG_NOSYSTEM", "1" },
        .{ "GIT_AUTHOR_NAME", "a" },
        .{ "GIT_AUTHOR_EMAIL", "a@example.invalid" },
        .{ "GIT_COMMITTER_NAME", "a" },
        .{ "GIT_COMMITTER_EMAIL", "a@example.invalid" },
    }) |v| try p.env.put(v[0], v[1]);
    try p.tmp.dir.deleteTree(io, "repo/.git");
    const r = try p.runRaw(&.{ "/bin/sh", "-c", "git -c init.defaultBranch=main init -q && echo one > a && git add a && git commit -qm one" });
    if (r.code != 0) std.debug.print("{s}{s}", .{ r.stdout, r.stderr });
    try std.testing.expectEqual(@as(u8, 0), r.code);
}

test "M3b R29, R33: cx worktree create, list and remove; remove refuses a worktree with changes" {
    const p = try H.Project.init("");
    defer p.deinit();
    try gitRepo(p);
    const a = p.arena.allocator();
    const path = try std.fs.path.join(a, &.{ p.repo, ".worktrees", "x" });
    const made = try p.run(&.{ "worktree", "create", "x" }, null);
    try std.testing.expectEqual(@as(u8, 0), made.code);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}\n", .{path}), made.stdout);
    const listed = try p.run(&.{ "worktree", "list" }, null);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "x  cx/x  {s}  clean\n", .{path}), listed.stdout);
    try p.writeFile(".worktrees/x/new.txt", "x");
    const refused = try p.run(&.{ "worktree", "remove", "x" }, null);
    try std.testing.expectEqual(@as(u8, 1), refused.code);
    try std.testing.expectEqualStrings("cx: worktree x has 1 changed files and 0 new commits; pass --force to remove it\n", refused.stderr);
    try expect(contains((try p.run(&.{ "worktree", "list" }, null)).stdout, "  changes\n"));
    const removed = try p.run(&.{ "worktree", "remove", "x", "--force" }, null);
    try std.testing.expectEqual(@as(u8, 0), removed.code);
    try std.testing.expectEqualStrings("", removed.stdout);
    try expect(!try p.fileExists(".worktrees/x"));
    try std.testing.expectEqualStrings("no cx worktrees\n", (try p.run(&.{ "worktree", "list" }, null)).stdout);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, try p.readFile(".git/info/exclude"), "/.worktrees/\n"));
}

test "M3b R29: cx worktree create and list from inside .worktrees/x use the main folder" {
    const p = try H.Project.init("");
    defer p.deinit();
    try gitRepo(p);
    const a = p.arena.allocator();
    try std.testing.expectEqual(@as(u8, 0), (try p.run(&.{ "worktree", "create", "x" }, null)).code);
    const inside = try std.fs.path.join(a, &.{ p.repo, ".worktrees", "x" });
    const made = try p.runIn(inside, &.{ "worktree", "create", "y" }, null);
    try std.testing.expectEqual(@as(u8, 0), made.code);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}\n", .{try std.fs.path.join(a, &.{ p.repo, ".worktrees", "y" })}), made.stdout);
    const listed = try p.runIn(inside, &.{ "worktree", "list" }, null);
    try expect(contains(listed.stdout, "x  cx/x  ") and contains(listed.stdout, "y  cx/y  "));
    try expect(!try p.fileExists(".worktrees/x/.worktrees"));
    // R29: each records the commit it was made from.
    const head = try p.runRaw(&.{ "git", "rev-parse", "HEAD" });
    for ([_][]const u8{ ".git/worktrees/x/cx-base", ".git/worktrees/y/cx-base" }) |f| try std.testing.expectEqualStrings(head.stdout, try p.readFile(f));
}

test "M3b R33: a wrong argument prints the usage" {
    const p = try H.Project.init("");
    defer p.deinit();
    for ([_][]const []const u8{ &.{"worktree"}, &.{ "worktree", "frob" }, &.{ "worktree", "remove" }, &.{ "worktree", "list", "x" } }) |args| {
        const r = try p.run(args, null);
        try std.testing.expectEqual(@as(u8, 1), r.code);
        try std.testing.expectEqualStrings("usage: cx worktree list | create [name] | remove <name> [--force]\n", r.stderr);
    }
}

inline fn treeTask(comptime description: []const u8, comptime prompt: []const u8) []const u8 {
    return "{\"name\":\"task\",\"args\":{\"description\":\"" ++ description ++ "\",\"prompt\":\"" ++ prompt ++ "\",\"agent\":\"general\",\"worktree\":true}}";
}

test "M3b R32: a worktree task that changed nothing leaves no worktree and no branch" {
    const p = try H.Project.init("{\"tool_calls\":[" ++ treeTask("Look", "job-l") ++ "]}\n" ++
        "{\"match\":\"job-l\",\"text\":\"nothing to do\"}\n" ++
        "{\"text\":\"parent done\"}\n");
    defer p.deinit();
    try gitRepo(p);
    const r = try p.run(&.{ "ask", "go" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try expect(contains(r.stdout, "parent done"));
    try expect(contains(try p.fakeLog(), "status: done"));
    try expect(!try p.fileExists(".worktrees/look"));
    try std.testing.expectEqualStrings("", (try p.runRaw(&.{ "git", "branch", "--list", "cx/look" })).stdout);
    try std.testing.expectEqualStrings("no cx worktrees\n", (try p.run(&.{ "worktree", "list" }, null)).stdout);
}

test "M3b R32: a worktree task that wrote a file keeps its worktree and says what is in it" {
    const p = try H.Project.init("{\"tool_calls\":[" ++ treeTask("Write", "job-w") ++ "]}\n" ++
        "{\"match\":\"job-w\",\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"w.txt\",\"content\":\"x\"}}]}\n" ++
        "{\"match\":\"job-w\",\"text\":\"wrote it\"}\n" ++
        "{\"text\":\"parent done\"}\n");
    defer p.deinit();
    try gitRepo(p);
    const r = try p.run(&.{ "ask", "--yes", "go" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    const log = try p.fakeLog();
    // The fake log cuts a tool result short, so only its first lines are there.
    try expect(contains(log, "status: done\\nworktree: "));
    try std.testing.expectEqualStrings("+ cx/write\n", (try p.runRaw(&.{ "git", "branch", "--list", "cx/write" })).stdout);
    try std.testing.expectEqualStrings("?? w.txt\n", (try p.runRaw(&.{ "git", "-C", ".worktrees/write", "status", "--porcelain" })).stdout);
    try expect(try p.fileExists(".worktrees/write/w.txt"));
    try expect(!try p.fileExists("w.txt"));
    const listed = try p.run(&.{ "worktree", "list" }, null);
    try expect(contains(listed.stdout, "write  cx/write  ") and contains(listed.stdout, "  changes\n"));
}
