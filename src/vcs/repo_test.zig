//! M4b-1 R5, R6, R9, R11, R16, R17, R26 against temp repositories (`vcs.testing`).
const std = @import("std");
const repo = @import("repo.zig");
const worktrees = @import("worktrees.zig");
const testing = @import("testing.zig");
const TestRepo = testing.TestRepo;
const Worktrees = worktrees.Worktrees;
const repeat = @import("fuzz_seed").repeat;

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

/// A repository with one commit and an identity in its own config: `vcs.Git` drops
/// `GIT_AUTHOR_*` from the environment, so commits that cx makes take it from there.
fn withIdentity() !*TestRepo {
    const t = try TestRepo.init(true);
    errdefer t.deinit();
    try t.sh(t.root, "git config user.name a && git config user.email a@example.invalid");
    return t;
}

test "M4b-1 R5: head is null before the first commit; identity, cleanliness and the top-level files" {
    const empty = try TestRepo.init(false);
    defer empty.deinit();
    var g0 = empty.git();
    try std.testing.expectEqual(null, try repo.head(&g0, empty.arena.allocator(), empty.root));

    const t = try withIdentity();
    defer t.deinit();
    const a = t.arena.allocator();
    var g = t.git();
    const h = (try repo.head(&g, a, t.root)).?;
    try std.testing.expectEqualStrings(std.mem.trimEnd(u8, try t.shOut(t.root, "git rev-parse HEAD"), "\n"), h);
    try std.testing.expect(try repo.hasIdentity(&g, a, t.root));
    try std.testing.expect(try repo.isClean(&g, a, t.root));
    try t.sh(t.root, "echo x > untracked");
    try std.testing.expect(!try repo.isClean(&g, a, t.root));
    // Only what HEAD holds, not the working folder.
    try t.sh(t.root, "mkdir sub && echo y > sub/f && echo z > Taskfile.yml && git add sub && " ++ testing.commit ++ " -m two");
    const files = try repo.topFiles(&g, a, t.root);
    try std.testing.expectEqual(@as(usize, 2), files.len);
    try std.testing.expectEqualStrings("a", files[0]);
    try std.testing.expectEqualStrings("sub", files[1]);
}

test "M4b-1 R5: no identity when git may not guess one" {
    const t = try TestRepo.init(true);
    defer t.deinit();
    for ([_][2][]const u8{ .{ "GIT_CONFIG_COUNT", "1" }, .{ "GIT_CONFIG_KEY_0", "user.useConfigOnly" }, .{ "GIT_CONFIG_VALUE_0", "true" } }) |v| try t.env.put(v[0], v[1]);
    var g = t.git();
    try std.testing.expect(!try repo.hasIdentity(&g, t.arena.allocator(), t.root));
}

test "M4b-1 R9: the message is one line of at most 72 characters" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("task 3: Add the parser", try repo.message(a, 3, "Add the parser"));
    try std.testing.expectEqualStrings("task 3: a b", try repo.message(a, 3, "a\tb"));
    try std.testing.expectEqualStrings("task 12", try repo.message(a, 12, ""));
    const long = try repo.message(a, 1, repeat("é", 100));
    try std.testing.expectEqual(@as(usize, 72), try std.unicode.utf8CountCodepoints(long));
    try std.testing.expect(std.mem.startsWith(u8, long, "task 1: é"));
}

test "M4b-1 R9: commitAll commits everything, unsigned even when the repository asks for signing; nothing to commit is null" {
    const t = try withIdentity();
    defer t.deinit();
    const a = t.arena.allocator();
    var g = t.git();
    try std.testing.expectEqual(null, try repo.commitAll(&g, a, t.root, "task 1: nothing"));
    try t.sh(t.root, "git config commit.gpgsign true && echo new > b && echo changed > a");
    const hash = (try repo.commitAll(&g, a, t.root, "task 1: Add b")).?;
    try std.testing.expectEqualStrings(std.mem.trimEnd(u8, try t.shOut(t.root, "git rev-parse --short HEAD"), "\n"), hash);
    try std.testing.expectEqualStrings("task 1: Add b\n", try t.shOut(t.root, "git log -1 --format=%s"));
    try std.testing.expectEqualStrings("", try t.shOut(t.root, "git status --porcelain"));
}

test "M4b-1 R9: a failed commit says git's reason, which names the subcommand" {
    const t = try TestRepo.init(true);
    defer t.deinit();
    for ([_][2][]const u8{ .{ "GIT_CONFIG_COUNT", "1" }, .{ "GIT_CONFIG_KEY_0", "user.useConfigOnly" }, .{ "GIT_CONFIG_VALUE_0", "true" } }) |v| try t.env.put(v[0], v[1]);
    try t.sh(t.root, "echo new > b");
    var g = t.git();
    try std.testing.expectError(error.Failed, repo.commitAll(&g, t.arena.allocator(), t.root, "task 1: b"));
    try std.testing.expect(std.mem.startsWith(u8, g.why, "git commit failed: "));
}

test "M4b-1 R17: merge merges with --no-ff; a conflict is aborted and leaves the branch as it was" {
    const t = try withIdentity();
    defer t.deinit();
    const a = t.arena.allocator();
    var g = t.git();
    try t.sh(t.root, "git branch one && git branch two && git checkout -q one && echo 1 > same && git add same && " ++ testing.commit ++ " -m one && git checkout -q two && echo 2 > same && git add same && " ++ testing.commit ++ " -m two && git checkout -q main");
    try std.testing.expectEqual(repo.MergeResult.merged, try repo.merge(&g, a, t.root, "one", "merge task 1: One"));
    try std.testing.expectEqualStrings("merge task 1: One\n", try t.shOut(t.root, "git log -1 --format=%s"));
    try std.testing.expectEqualStrings("1\n", try t.shOut(t.root, "git rev-list --count --merges HEAD"));
    const before = try t.shOut(t.root, "git rev-parse HEAD");
    try std.testing.expectEqual(repo.MergeResult.conflict, try repo.merge(&g, a, t.root, "two", "merge task 2: Two"));
    try std.testing.expectEqualStrings(before, try t.shOut(t.root, "git rev-parse HEAD"));
    try std.testing.expectEqualStrings("", try t.shOut(t.root, "git status --porcelain"));
    try std.testing.expect(!t.exists("repo/.git/MERGE_HEAD"));
    // A branch that is not there is git's failure, not a conflict.
    try std.testing.expectError(error.Failed, repo.merge(&g, a, t.root, "nope", "merge task 3: x"));
    try std.testing.expect(std.mem.startsWith(u8, g.why, "git merge failed: "));
}

test "M4b-1 R26: the diff from the base; cut at 64 KiB with a note; --stat past 1 MiB" {
    const t = try withIdentity();
    defer t.deinit();
    const a = t.arena.allocator();
    var g = t.git();
    const base = (try repo.head(&g, a, t.root)).?;
    try t.sh(t.root, "echo small > s && git add s && " ++ testing.commit ++ " -m s");
    const small = try repo.diff(&g, a, t.root, base, repo.max_diff_bytes);
    try std.testing.expect(has(small.text, "+small"));
    try std.testing.expectEqualStrings("", small.note);
    // About 100 KiB of added lines.
    try t.sh(t.root, "awk 'BEGIN { for (i = 0; i < 2000; i++) printf \"line %05d of a long file, long enough to matter\\n\", i }' > big && git add big && " ++ testing.commit ++ " -m big");
    const cut = try repo.diff(&g, a, t.root, base, repo.max_diff_bytes);
    try std.testing.expect(cut.text.len <= repo.max_diff_bytes);
    try std.testing.expect(has(cut.note, "the diff is cut: "));
    try std.testing.expect(has(cut.note, " bytes are left out"));
    // Over git's 1 MiB of stdout: the stat.
    try t.sh(t.root, "awk 'BEGIN { for (i = 0; i < 30000; i++) printf \"line %06d of a file that makes the diff pass one mebibyte\\n\", i }' > huge && git add huge && " ++ testing.commit ++ " -m huge");
    const stat = try repo.diff(&g, a, t.root, base, repo.max_diff_bytes);
    try std.testing.expect(has(stat.text, "huge"));
    try std.testing.expect(has(stat.text, "files changed"));
    try std.testing.expectEqualStrings("the full diff is over 1 MiB, so this is `git diff --stat`", stat.note);
}

test "M4b-1 R5, R6, R16: createExact makes exactly the name from a commit; a taken name or branch is refused" {
    const t = try withIdentity();
    defer t.deinit();
    const a = t.arena.allocator();
    var g = t.git();
    var w = try Worktrees.open(a, &g, t.root);
    const base = (try repo.head(&g, a, t.root)).?;
    try std.testing.expect(try w.isFree("wf-plan"));
    try t.sh(t.root, "echo later > later && git add later && " ++ testing.commit ++ " -m later");
    const made = try w.createExact("wf-plan", base);
    try std.testing.expectEqualStrings("wf-plan", made.name);
    try std.testing.expectEqualStrings("cx/wf-plan", made.branch);
    try std.testing.expectEqualStrings(try t.path("repo/.worktrees/wf-plan"), made.path);
    // From the commit given, not from HEAD.
    try std.testing.expectEqualStrings(try t.shOut(t.root, "git rev-parse HEAD~1"), try t.shOut(made.path, "git rev-parse HEAD"));
    try std.testing.expect(!t.exists("repo/.worktrees/wf-plan/later"));
    try std.testing.expect(!try w.isFree("wf-plan"));
    try std.testing.expectError(error.Taken, w.createExact("wf-plan", base));
    // A branch alone takes the name too.
    try t.sh(t.root, "git branch cx/wf-other");
    try std.testing.expect(!try w.isFree("wf-other"));
    try std.testing.expectError(error.Taken, w.createExact("wf-other", base));
    try std.testing.expect(!t.exists("repo/.worktrees/wf-other"));
    // A dirty checkout is reported, as `create` does.
    try t.sh(t.root, "echo dirty > dirty");
    const second = try w.createExact("wf-plan-t1", base);
    try std.testing.expect(second.dirty_source);
}

test "M4b-2 R7: the red commit's message is one line of at most 72 characters" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("task 3: failing test: Add the parser", try repo.redMessage(a, 3, "  Add the parser "));
    try std.testing.expectEqualStrings("task 3: failing test: a b", try repo.redMessage(a, 3, "a\nb"));
    try std.testing.expectEqualStrings("task 4: failing test", try repo.redMessage(a, 4, ""));
    const long = try repo.redMessage(a, 5, repeat("é", 100));
    try std.testing.expectEqual(@as(usize, 72), try std.unicode.utf8CountCodepoints(long));
    try std.testing.expect(std.mem.startsWith(u8, long, "task 5: failing test: é"));
    // The green commit's message is unchanged.
    try std.testing.expectEqualStrings("task 3: Add the parser", try repo.message(a, 3, "Add the parser"));
    try std.testing.expectEqualStrings("task 12", try repo.message(a, 12, ""));
}

test "M4b-2 R7, R8: stage takes untracked files; diffCached shows what is staged from the base, cut with a note" {
    const t = try withIdentity();
    defer t.deinit();
    const a = t.arena.allocator();
    var g = t.git();
    const base = (try repo.head(&g, a, t.root)).?;
    try std.testing.expectEqualStrings("", (try repo.diffCached(&g, a, t.root, base, repo.max_diff_bytes)).text);
    try t.sh(t.root, "echo 'test \"x\" {}' > new_test.zig");
    try repo.stage(&g, a, t.root);
    try std.testing.expectEqualStrings("A  new_test.zig\n", try t.shOut(t.root, "git status --porcelain"));
    const staged = try repo.diffCached(&g, a, t.root, base, repo.max_diff_bytes);
    try std.testing.expect(has(staged.text, "+++ b/new_test.zig"));
    try std.testing.expect(has(staged.text, "+test \"x\" {}"));
    try std.testing.expectEqualStrings("", staged.note);
    // About 100 KiB staged: cut, with `diff`'s note.
    try t.sh(t.root, "awk 'BEGIN { for (i = 0; i < 2000; i++) printf \"line %05d of a long file, long enough to matter\\n\", i }' > big && git add big");
    const cut = try repo.diffCached(&g, a, t.root, base, repo.max_diff_bytes);
    try std.testing.expect(cut.text.len <= repo.max_diff_bytes);
    try std.testing.expect(has(cut.note, "the diff is cut: "));
    // Over git's 1 MiB: the stat.
    try t.sh(t.root, "awk 'BEGIN { for (i = 0; i < 30000; i++) printf \"line %06d of a file that makes the diff pass one mebibyte\\n\", i }' > huge && git add huge");
    const stat = try repo.diffCached(&g, a, t.root, base, repo.max_diff_bytes);
    try std.testing.expect(has(stat.text, "huge"));
    try std.testing.expectEqualStrings("the full diff is over 1 MiB, so this is `git diff --stat`", stat.note);
}

test "M4b-2 R9: redDiff is -U0 with a/ and b/ whatever diff.noprefix says; null past 1 MiB" {
    const t = try withIdentity();
    defer t.deinit();
    const a = t.arena.allocator();
    var g = t.git();
    try t.sh(t.root, "git config diff.noprefix true && git config diff.mnemonicPrefix true");
    const base = (try repo.head(&g, a, t.root)).?;
    try t.sh(t.root, "printf 'one\\ntwo\\n' > a && printf 'x\\n' > t.txt && git add . && " ++ testing.commit ++ " -m red");
    const red = (try repo.head(&g, a, t.root)).?;
    const text = (try repo.redDiff(&g, a, t.root, base, red)).?;
    // git adds the function context after `@@` (here `one`), so the header is matched up to it.
    try std.testing.expect(has(text, "+++ b/a\n@@ -1,0 +2 @@"));
    try std.testing.expect(has(text, "\n+two\n"));
    try std.testing.expect(has(text, "+++ b/t.txt\n@@ -0,0 +1 @@\n+x\n"));
    try t.sh(t.root, "awk 'BEGIN { for (i = 0; i < 30000; i++) printf \"line %06d of a file that makes the diff pass one mebibyte\\n\", i }' > huge && git add huge && " ++ testing.commit ++ " -m huge");
    const huge = (try repo.head(&g, a, t.root)).?;
    try std.testing.expect(try repo.redDiff(&g, a, t.root, base, huge) == null);
}

fn expectArgv(want: []const []const u8, got: []const []const u8) !void {
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try std.testing.expectEqualStrings(w, g);
}

test "C1 R25: every diff's argv has --end-of-options before the revisions and -- last" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectArgv(&.{ "diff", "--no-ext-diff", "--no-textconv", "--no-color", "--end-of-options", "-x..HEAD", "--" }, try repo.diffArgv(a, &.{}, false, &.{"-x..HEAD"}));
    try expectArgv(&.{ "diff", "--no-ext-diff", "--no-textconv", "--no-color", "--stat", "--end-of-options", "-x..HEAD", "--" }, try repo.diffArgv(a, &.{}, true, &.{"-x..HEAD"}));
    try expectArgv(&.{ "diff", "--no-ext-diff", "--no-textconv", "--no-color", "--cached", "--end-of-options", "-x", "--" }, try repo.diffArgv(a, &.{"--cached"}, false, &.{"-x"}));
    try expectArgv(&.{ "diff", "--no-ext-diff", "--no-textconv", "--no-color", "--cached", "--stat", "--end-of-options", "-x", "--" }, try repo.diffArgv(a, &.{"--cached"}, true, &.{"-x"}));
    try expectArgv(&.{ "diff", "--no-ext-diff", "--no-textconv", "--no-color", "--no-renames", "--src-prefix=a/", "--dst-prefix=b/", "-U0", "--end-of-options", "-x..abc", "--" }, try repo.redDiffArgv(a, "-x", "abc"));
}

test "C1 R25: a base that starts with - is a revision for diff, diffCached and redDiff, also past 1 MiB" {
    const t = try withIdentity();
    defer t.deinit();
    const a = t.arena.allocator();
    var g = t.git();
    try t.sh(t.root, "git update-ref refs/heads/-x HEAD");
    try t.sh(t.root, "echo small > s && git add s && " ++ testing.commit ++ " -m s");
    const red = (try repo.head(&g, a, t.root)).?;
    const plain = try repo.diff(&g, a, t.root, "-x", repo.max_diff_bytes);
    try std.testing.expect(has(plain.text, "+small"));
    try std.testing.expect(has((try repo.redDiff(&g, a, t.root, "-x", red)).?, "+small"));
    try t.sh(t.root, "echo staged > c && git add c");
    const staged = try repo.diffCached(&g, a, t.root, "-x", repo.max_diff_bytes);
    try std.testing.expect(has(staged.text, "+staged"));
    try std.testing.expect(has(staged.text, "+small"));
    // Over git's 1 MiB of stdout: the `--stat` fallback, with the same revisions.
    try t.sh(t.root, "awk 'BEGIN { for (i = 0; i < 30000; i++) printf \"line %06d of a file that makes the diff pass one mebibyte\\n\", i }' > huge && git add huge && " ++ testing.commit ++ " -m huge");
    const stat = try repo.diff(&g, a, t.root, "-x", repo.max_diff_bytes);
    try std.testing.expect(has(stat.text, "huge"));
    try std.testing.expectEqualStrings("the full diff is over 1 MiB, so this is `git diff --stat`", stat.note);
}

test "C1 R25: docs/workflows.md names git 2.24 as the floor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // Unit tests run in the build root.
    const text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "docs/workflows.md", arena.allocator(), .limited(1 << 20));
    try std.testing.expect(has(text, "git 2.24 or later"));
}
