//! M3b R28–R31 against temp repositories (`vcs.testing`): create, list, changes and remove, from
//! the main folder and from inside a worktree.
const std = @import("std");
const git_mod = @import("git.zig");
const worktrees = @import("worktrees.zig");
const testing = @import("testing.zig");
const Worktrees = worktrees.Worktrees;
const TestRepo = testing.TestRepo;
const io = std.testing.io;

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

test "M3b R28, R29: create makes cx/<name> in the main folder's .worktrees, records its base, and excludes the folder once" {
    const t = try TestRepo.init(true);
    defer t.deinit();
    var g = t.git();
    var w = try Worktrees.open(t.arena.allocator(), &g, t.root);
    try std.testing.expectEqualStrings(t.root, w.main);
    const made = try w.create("Fix Auth!!");
    try std.testing.expectEqualStrings("fix-auth", made.name);
    try std.testing.expectEqualStrings(try t.path("repo/.worktrees/fix-auth"), made.path);
    try std.testing.expectEqualStrings("cx/fix-auth", made.branch);
    try std.testing.expect(!made.dirty_source);
    try std.testing.expectEqualStrings("cx/fix-auth\n", try t.shOut(made.path, "git branch --show-current"));
    try std.testing.expectEqualStrings(try t.shOut(t.root, "git rev-parse HEAD"), try t.read("repo/.git/worktrees/fix-auth/cx-base"));
    // R31: clean right after create, by its base.
    const listed = try w.list();
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try std.testing.expectEqual(worktrees.State.clean, listed[0].state);
    try std.testing.expectEqualStrings("fix-auth-2", (try w.create("fix auth")).name);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, try t.read("repo/.git/info/exclude"), "/.worktrees/\n"));
    try std.testing.expect(!t.exists("repo/.gitignore"));
    // The main folder stays clean: `.worktrees` is excluded.
    try std.testing.expectEqualStrings("", try t.shOut(t.root, "git status --porcelain=v1"));
    // A folder with changes is told.
    try t.sh(t.root, "echo two > a");
    try std.testing.expect((try w.create("x")).dirty_source);
}

test "M3b R28, R35: a taken folder of any kind or a taken branch moves to the next name; the 51st fails" {
    const t = try TestRepo.init(true);
    defer t.deinit();
    try t.sh(t.root, "mkdir .worktrees && touch .worktrees/x && ln -s nowhere .worktrees/x-2 && for i in $(seq 3 25); do mkdir .worktrees/x-$i; done && for i in $(seq 26 50); do git branch cx/x-$i; done");
    var g = t.git();
    var w = try Worktrees.open(t.arena.allocator(), &g, t.root);
    try std.testing.expectError(error.Failed, w.create("x"));
    try std.testing.expectEqualStrings("no free worktree name: x and x-2 to x-50 are taken", g.why);
    try t.sh(t.root, "rmdir .worktrees/x-7");
    try std.testing.expectEqualStrings("x-7", (try w.create("X")).name);
    // None of what was there is listed: only the one cx made.
    const listed = try w.list();
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try std.testing.expectEqualStrings("x-7", listed[0].name);
}

test "M3b R31: only cx worktrees directly in .worktrees are listed or removed" {
    const t = try TestRepo.init(true);
    defer t.deinit();
    const a = t.arena.allocator();
    var g = t.git();
    var w = try Worktrees.open(a, &g, t.root);
    _ = try w.create("mine");
    try t.sh(t.root, "mkdir -p .worktrees/notes && git worktree add -q -b feature/x .worktrees/feat && git worktree add -q -b cx/out ../out && git worktree add -q -b cx/other .worktrees/renamed");
    const listed = try w.list();
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try std.testing.expectEqualStrings("mine", listed[0].name);
    try std.testing.expectEqualStrings("cx/mine", listed[0].branch);
    for ([_][]const u8{ "feat", "out", "renamed", "notes", "other" }) |n| {
        try std.testing.expectError(error.Failed, w.remove(n, true));
        try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "no cx worktree named {s}", .{n}), g.why);
    }
    for ([_][]const u8{ "repo/.worktrees/feat", "out", "repo/.worktrees/renamed", "repo/.worktrees/notes" }) |p| try std.testing.expect(t.exists(p));
}

test "M3b R31: changes counts files and new commits from the base; remove refuses them without --force" {
    const t = try TestRepo.init(true);
    defer t.deinit();
    var g = t.git();
    var w = try Worktrees.open(t.arena.allocator(), &g, t.root);
    const b = try w.create("b");
    try t.sh(b.path, "echo x > new.txt");
    var ch = try w.changes("b");
    try std.testing.expectEqual(@as(usize, 1), ch.files.len);
    try std.testing.expectEqualStrings("?? new.txt", ch.files[0]);
    try std.testing.expectEqual(@as(u64, 0), ch.commits);
    try std.testing.expectEqual(worktrees.State.changes, (try w.list())[0].state);
    try std.testing.expectError(error.Failed, w.remove("b", false));
    try std.testing.expectEqualStrings("worktree b has 1 changed files and 0 new commits; pass --force to remove it", g.why);
    // A new commit after create counts 1 from `cx-base`.
    try t.sh(b.path, "git add new.txt && " ++ testing.commit ++ " -m two");
    ch = try w.changes("b");
    try std.testing.expectEqual(@as(usize, 0), ch.files.len);
    try std.testing.expectEqual(@as(u64, 1), ch.commits);
    try std.testing.expectError(error.Failed, w.remove("b", false));
    try std.testing.expectEqualStrings("worktree b has 0 changed files and 1 new commits; pass --force to remove it", g.why);
    // Without a base: the commits that no other local branch has.
    try t.sh(t.root, "rm .git/worktrees/b/cx-base");
    try std.testing.expectEqual(@as(u64, 1), (try w.changes("b")).commits);
    try t.sh(t.root, "git branch keep cx/b");
    try std.testing.expectEqual(@as(u64, 0), (try w.changes("b")).commits);
    try t.sh(t.root, "git branch -D keep");
    try w.remove("b", true);
    try std.testing.expect(!t.exists("repo/.worktrees/b"));
    try std.testing.expectEqualStrings("", try t.shOut(t.root, "git branch --list cx/b"));
    // A clean one goes without --force.
    _ = try w.create("c");
    try w.remove("c", false);
    try std.testing.expectEqual(@as(usize, 0), (try w.list()).len);
    try std.testing.expectError(error.Failed, w.changes("c"));
    try std.testing.expectEqualStrings("no cx worktree named c", g.why);
}

test "M3b R31: removing a missing worktree deletes only its own entry" {
    const t = try TestRepo.init(true);
    defer t.deinit();
    var g = t.git();
    var w = try Worktrees.open(t.arena.allocator(), &g, t.root);
    _ = try w.create("m");
    try t.sh(t.root, "git worktree add -q -b other ../other && rm -rf .worktrees/m ../other");
    const listed = try w.list();
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try std.testing.expectEqual(worktrees.State.missing, listed[0].state);
    try w.remove("m", false);
    const left = try t.shOut(t.root, "git worktree list --porcelain");
    try std.testing.expect(has(left, "/other\n") and !has(left, "/repo/.worktrees/m\n"));
    try std.testing.expect(!t.exists("repo/.git/worktrees/m"));
    try std.testing.expectEqualStrings("", try t.shOut(t.root, "git branch --list cx/m"));
}

test "M3b R29: from inside a worktree, create and list use the main folder's .worktrees" {
    const t = try TestRepo.init(true);
    defer t.deinit();
    var g = t.git();
    var w = try Worktrees.open(t.arena.allocator(), &g, t.root);
    const x = try w.create("x");
    var inside = try Worktrees.open(t.arena.allocator(), &g, x.path);
    try std.testing.expectEqualStrings(t.root, inside.main);
    try std.testing.expectEqualStrings(try t.path("repo/.worktrees/y"), (try inside.create("y")).path);
    const listed = try inside.list();
    try std.testing.expectEqual(@as(usize, 2), listed.len);
    try std.testing.expectEqualStrings("x", listed[0].name);
    try std.testing.expectEqualStrings("y", listed[1].name);
    try std.testing.expect(!t.exists("repo/.worktrees/x/.worktrees"));
}

test "M3b R29: no commit yet, and no repository" {
    const t = try TestRepo.init(false);
    defer t.deinit();
    var g = t.git();
    var w = try Worktrees.open(t.arena.allocator(), &g, t.root);
    try std.testing.expectError(error.Failed, w.create("x"));
    try std.testing.expectEqualStrings(worktrees.no_commit_text, g.why);
    try std.testing.expectError(error.NotARepository, Worktrees.open(t.arena.allocator(), &g, t.base));
    try std.testing.expectEqualStrings(git_mod.not_a_repository_text, g.why);
}

test "M3b R30: hooks never run" {
    const t = try TestRepo.init(true);
    defer t.deinit();
    const a = t.arena.allocator();
    try t.tmp.dir.createDirPath(io, "repo/.git/hooks");
    try t.tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/hooks/post-checkout", .data = try std.fmt.allocPrint(a, "#!/bin/sh\n/usr/bin/touch '{s}'\n", .{try t.path("hook-ran")}) });
    try t.sh(t.root, "chmod +x .git/hooks/post-checkout");
    var g = t.git();
    var w = try Worktrees.open(a, &g, t.root);
    _ = try w.create("h");
    try std.testing.expect(!t.exists("hook-ran"));
    // The same hook runs for a git without cx's settings.
    try t.sh(t.root, "git worktree add -q -b plain ../plain");
    try std.testing.expect(t.exists("hook-ran"));
}

test "M3b R32: each worktree gets an identity of its own in its entry, also under a reused name" {
    const t = try TestRepo.init(true);
    defer t.deinit();
    var g = t.git();
    var w = try Worktrees.open(t.arena.allocator(), &g, t.root);
    const first = try w.create("same");
    try std.testing.expectEqual(@as(usize, 32), first.id.len);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(t.arena.allocator(), "{s}\n", .{first.id}), try t.read("repo/.git/worktrees/same/cx-id"));
    try std.testing.expectEqualStrings(first.id, (try w.idOf(first.path)).?);
    try w.remove("same", false);
    const again = try w.create("same");
    try std.testing.expectEqualStrings(first.path, again.path);
    try std.testing.expect(!std.mem.eql(u8, first.id, again.id));
    try std.testing.expectEqualStrings(again.id, (try w.idOf(again.path)).?);
}

test "M3b R32: a worktree add that runs out of time leaves no worktree, entry or branch, and keeps its failure" {
    const t = try TestRepo.init(true);
    defer t.deinit();
    const a = t.arena.allocator();
    // The real git, then a fake in front of it that makes the worktree and then hangs.
    const real = std.mem.trimEnd(u8, try t.shOut(t.base, "command -v git"), "\n");
    try t.tmp.dir.createDirPath(io, "fake");
    try t.tmp.dir.writeFile(io, .{ .sub_path = "fake/git", .data = try std.fmt.allocPrint(a,
        \\#!/bin/sh
        \\case " $* " in
        \\*" worktree add "*) "{s}" "$@"; /bin/sleep 5 ;;
        \\*) exec "{s}" "$@" ;;
        \\esac
        \\
    , .{ real, real }) });
    try t.sh(t.base, "chmod +x fake/git");
    try t.env.put("PATH", try t.path("fake"));
    var g = t.git();
    g.timeout_ms = 1000;
    var w = try Worktrees.open(a, &g, t.root);
    try std.testing.expectError(error.Failed, w.create("slow"));
    try std.testing.expectEqualStrings("git worktree took longer than 1 s", g.why);
    try std.testing.expect(!t.exists("repo/.worktrees/slow"));
    try std.testing.expect(!t.exists("repo/.git/worktrees/slow"));
    try std.testing.expectEqualStrings("", try t.shOut(t.root, "git branch --list 'cx/*'"));
    // The name is free again.
    g.timeout_ms = git_mod.default_timeout_ms;
    try t.env.put("PATH", "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin");
    try std.testing.expectEqualStrings("slow", (try w.create("slow")).name);
}

test "M3b R29: a .worktrees that is a link is refused, and nothing is made where it points" {
    const t = try TestRepo.init(true);
    defer t.deinit();
    try t.sh(t.base, "mkdir elsewhere && ln -s ../elsewhere repo/.worktrees");
    var g = t.git();
    var w = try Worktrees.open(t.arena.allocator(), &g, t.root);
    try std.testing.expectError(error.Failed, w.create("x"));
    try std.testing.expectEqualStrings(worktrees.not_a_folder_text, g.why);
    try std.testing.expectError(error.Failed, w.list());
    try std.testing.expectEqualStrings(worktrees.not_a_folder_text, g.why);
    try std.testing.expectEqualStrings("", try t.shOut(t.base, "ls -A elsewhere"));
    try std.testing.expectEqualStrings("", try t.shOut(t.root, "git branch --list 'cx/*'"));
    // A file there is refused too.
    try t.sh(t.root, "rm .worktrees && touch .worktrees");
    try std.testing.expectError(error.Failed, w.create("x"));
    try std.testing.expectEqualStrings(worktrees.not_a_folder_text, g.why);
}

/// A fake `git` in front of the real one: for a command with ` <when> ` in it, `first` runs with
/// the real git before the command does. Another creator racing this one.
fn raceGit(t: *TestRepo, when: []const u8, first: []const u8) !void {
    const a = t.arena.allocator();
    const real = std.mem.trimEnd(u8, try t.shOut(t.base, "command -v git"), "\n");
    try t.tmp.dir.createDirPath(io, "fake");
    try t.tmp.dir.writeFile(io, .{ .sub_path = "fake/git", .data = try std.fmt.allocPrint(a,
        \\#!/bin/sh
        \\case " $* " in
        \\*" {s} "*) GIT="{s}"; {s} ;;
        \\esac
        \\exec "{s}" "$@"
        \\
    , .{ when, real, first, real }) });
    try t.sh(t.base, "chmod +x fake/git");
    try t.env.put("PATH", try t.path("fake"));
}

test "M3b R32: a worktree git still has registered at the folder is refused, and it and its branch stay" {
    const t = try TestRepo.init(true);
    defer t.deinit();
    const a = t.arena.allocator();
    try t.sh(t.root, "git worktree add -q -b userb .worktrees/foo && rm -rf .worktrees/foo");
    var g = t.git();
    var w = try Worktrees.open(a, &g, t.root);
    try std.testing.expectError(error.Failed, w.create("foo"));
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "git already has a worktree at {s}; cx leaves it alone", .{try t.path("repo/.worktrees/foo")}), g.why);
    const left = try t.shOut(t.root, "git worktree list --porcelain");
    try std.testing.expect(has(left, "/repo/.worktrees/foo\n") and has(left, "branch refs/heads/userb\n"));
    try std.testing.expect(t.exists("repo/.git/worktrees/foo/gitdir"));
    try t.sh(t.root, "git rev-parse --verify -q refs/heads/userb");
    try std.testing.expectEqualStrings("", try t.shOut(t.root, "git branch --list 'cx/*'"));
}

test "M3b R32: a worktree and branch made by another creator after the name was chosen stay" {
    const t = try TestRepo.init(true);
    defer t.deinit();
    const a = t.arena.allocator();
    // The other makes `cx/race` and its worktree just before cx's `git branch`.
    try raceGit(t, "branch", "\"$GIT\" worktree add -q -b cx/race .worktrees/race >/dev/null 2>&1");
    var g = t.git();
    var w = try Worktrees.open(a, &g, t.root);
    try std.testing.expectError(error.Failed, w.create("race"));
    try std.testing.expect(has(g.why, "git branch failed: ") and has(g.why, "already exists") and !has(g.why, "cx could not remove"));
    try std.testing.expectEqualStrings("cx/race\n", try t.shOut(try t.path("repo/.worktrees/race"), "git branch --show-current"));
    try std.testing.expect(t.exists("repo/.git/worktrees/race/gitdir"));
    try std.testing.expect(has(try t.shOut(t.root, "git worktree list --porcelain"), "/repo/.worktrees/race\n"));
}

test "M3b R32: a worktree made at the folder by another creator after cx's branch stays; cx removes only its branch" {
    const t = try TestRepo.init(true);
    defer t.deinit();
    const a = t.arena.allocator();
    try raceGit(t, "worktree add", "\"$GIT\" worktree add -q -b other .worktrees/race >/dev/null 2>&1");
    var g = t.git();
    var w = try Worktrees.open(a, &g, t.root);
    try std.testing.expectError(error.Failed, w.create("race"));
    try std.testing.expect(has(g.why, "git worktree failed: ") and has(g.why, "already exists") and !has(g.why, "cx could not remove"));
    try std.testing.expectEqualStrings("other\n", try t.shOut(try t.path("repo/.worktrees/race"), "git branch --show-current"));
    try std.testing.expect(t.exists("repo/.git/worktrees/race/gitdir"));
    // The branch cx made is gone.
    try std.testing.expectEqualStrings("", try t.shOut(t.root, "git branch --list 'cx/*'"));
}

test "M3b R32: when the new worktree's entry cannot be found, cx removes the folder it made and says what is left" {
    const t = try TestRepo.init(true);
    defer t.deinit();
    const a = t.arena.allocator();
    try raceGit(t, "worktree add", "\"$GIT\" \"$@\" && echo /elsewhere/.git > .git/worktrees/lost/gitdir; exit $?");
    var g = t.git();
    var w = try Worktrees.open(a, &g, t.root);
    try std.testing.expectError(error.Failed, w.create("lost"));
    // git still counts the branch as checked out by the entry it cannot find, so it stays: said.
    try std.testing.expectEqualStrings("git made the worktree, but its entry in the git folder cannot be found; git may keep the worktree registered, and the branch cx/lost cannot be deleted until `git worktree prune` removes that; cx could not remove the branch cx/lost", g.why);
    try std.testing.expect(!t.exists("repo/.worktrees/lost"));
    try std.testing.expectEqualStrings("+ cx/lost\n", try t.shOut(t.root, "git branch --list 'cx/*'"));
}

test "M3b R31: remove --force clears a worktree that git left locked; without it, it is refused" {
    const t = try TestRepo.init(true);
    defer t.deinit();
    var g = t.git();
    var w = try Worktrees.open(t.arena.allocator(), &g, t.root);
    _ = try w.create("locked");
    try t.sh(t.root, "git worktree lock --reason 'initializing' .worktrees/locked");
    try std.testing.expectError(error.Failed, w.remove("locked", false));
    try std.testing.expect(has(g.why, "git worktree failed: ") and has(g.why, "locked"));
    try std.testing.expect(t.exists("repo/.worktrees/locked"));
    try w.remove("locked", true);
    try std.testing.expect(!t.exists("repo/.worktrees/locked"));
    try std.testing.expect(!t.exists("repo/.git/worktrees/locked"));
    try std.testing.expectEqualStrings("", try t.shOut(t.root, "git branch --list 'cx/*'"));
}

test "M3b R31: a missing worktree whose entry cx cannot find is not removed, with a reason of cx's" {
    const t = try TestRepo.init(true);
    defer t.deinit();
    const a = t.arena.allocator();
    var g = t.git();
    var w = try Worktrees.open(a, &g, t.root);
    const m = try w.create("m");
    // git trims the spaces when it reads `gitdir`; cx compares what it reads.
    try t.sh(t.root, try std.fmt.allocPrint(a, "printf '%s/.git   \\n' '{s}' > .git/worktrees/m/gitdir && rm -rf .worktrees/m", .{m.path}));
    try std.testing.expectEqual(worktrees.State.missing, (try w.list())[0].state);
    try std.testing.expectError(error.Failed, w.remove("m", true));
    try std.testing.expectEqualStrings("the folder of worktree m is gone and cx cannot find its entry in the git folder; `git worktree prune` and then `git branch -D cx/m` remove what is left", g.why);
    try std.testing.expect(t.exists("repo/.git/worktrees/m/gitdir"));
    try std.testing.expectEqualStrings("+ cx/m\n", try t.shOut(t.root, "git branch --list 'cx/*'"));
}

test "M3b R32: a worktree's entry is found by real path, also when its gitdir names it through a link" {
    const t = try TestRepo.init(true);
    defer t.deinit();
    const a = t.arena.allocator();
    var g = t.git();
    var w = try Worktrees.open(a, &g, t.root);
    const x = try w.create("x");
    try t.sh(t.base, "ln -s repo alias");
    try t.tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/worktrees/x/gitdir", .data = try std.fmt.allocPrint(a, "{s}/.git\n", .{try t.path("alias/.worktrees/x")}) });
    try std.testing.expectEqualStrings(x.id, (try w.idOf(x.path)).?);
    // And when the folder is gone: by the real path of its parent.
    try t.sh(t.root, "rm -rf .worktrees/x");
    try std.testing.expectEqualStrings(x.id, (try w.idOf(x.path)).?);
}

test "M3b R32: a cx/<n> branch made while cx chose the name is refused and stays" {
    const t = try TestRepo.init(true);
    defer t.deinit();
    // The other makes `cx/race` right before cx looks for it, after the name was chosen.
    try raceGit(t, "refs/heads/cx/race", "\"$GIT\" branch cx/race >/dev/null 2>&1");
    var g = t.git();
    var w = try Worktrees.open(t.arena.allocator(), &g, t.root);
    try std.testing.expectError(error.Failed, w.create("race"));
    try std.testing.expectEqualStrings("the branch cx/race was made while cx chose the name; cx leaves it alone", g.why);
    try std.testing.expectEqualStrings("  cx/race\n", try t.shOut(t.root, "git branch --list 'cx/*'"));
    try std.testing.expect(!t.exists("repo/.worktrees/race"));
}

test "M3b R29: a .worktrees that git ignores already is not excluded again; an exclude without a last line break gets one" {
    const t = try TestRepo.init(true);
    defer t.deinit();
    var g = t.git();
    var w = try Worktrees.open(t.arena.allocator(), &g, t.root);
    try t.sh(t.root, "printf '.worktrees/\\n' > .gitignore && rm -f .git/info/exclude");
    try w.exclude();
    try std.testing.expect(!t.exists("repo/.git/info/exclude"));
    try t.sh(t.root, "rm .gitignore && printf '*.log' > .git/info/exclude");
    try w.exclude();
    try std.testing.expectEqualStrings("*.log\n/.worktrees/\n", try t.read("repo/.git/info/exclude"));
    // Once only.
    try w.exclude();
    try std.testing.expectEqualStrings("*.log\n/.worktrees/\n", try t.read("repo/.git/info/exclude"));
}
