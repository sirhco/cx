//! Finds and reads the files that decide whether git starts another program in a project
//! (`permissions.git_repo` judges what is in them).
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("../shared/shared.zig");
const permissions = @import("../permissions/permissions.zig");
const tool = @import("tool.zig");
const state_guard = @import("state_guard.zig");
const git_repo = permissions.git_repo;
const Context = tool.Context;

/// The git folder of the project at `real_root` when `git status` and the like can start no
/// program there; null when they can, or when that cannot be told.
pub fn check(ctx: *Context, real_root: []const u8) error{ OutOfMemory, Canceled }!?[]const u8 {
    return find(ctx, real_root) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        else => null,
    };
}

/// PATH without the folders that are empty, relative or in the project at `real_root`: git looks for
/// other programs there, such as those of the user's filters. For a linked worktree, whose git
/// folder is elsewhere, also without those in the repository's main folder. Null when none is left.
pub fn programPath(ctx: *Context, real_root: []const u8, git_dir: []const u8) !?[]const u8 {
    const a = ctx.arena;
    var main: ?[]const u8 = null;
    if (permissions.patterns.below(git_dir, real_root) == null) {
        // `check` made sure that it is `worktrees/<name>` in the common folder.
        const common = std.fs.path.dirnamePosix(std.fs.path.dirnamePosix(git_dir) orelse return null) orelse return null;
        main = if (std.mem.eql(u8, std.fs.path.basename(common), ".git")) std.fs.path.dirnamePosix(common) else common;
    }
    var out: std.ArrayList(u8) = .empty;
    var dirs = std.mem.splitScalar(u8, ctx.env.get("PATH") orelse return null, ':');
    while (dirs.next()) |dir| {
        if (dir.len == 0 or dir[0] != '/') continue;
        const real = try state_guard.realPath(a, ctx.io, dir) orelse continue;
        if (permissions.patterns.below(real, real_root) != null) continue;
        if (main) |m| if (permissions.patterns.below(real, m) != null) continue;
        if (out.items.len > 0) try out.append(a, ':');
        try out.appendSlice(a, dir);
    }
    return if (out.items.len == 0) null else out.items;
}

fn find(ctx: *Context, real_root: []const u8) !?[]const u8 {
    const a = ctx.arena;
    const dot_git = try std.fs.path.join(a, &.{ real_root, ".git" });
    const st = try std.Io.Dir.cwd().statFile(ctx.io, dot_git, .{ .follow_symlinks = false });
    const git_dir = switch (st.kind) {
        .directory => dot_git,
        .file => dir: {
            const text = try read(ctx, &.{dot_git}, 4096) orelse return null;
            if (!std.mem.startsWith(u8, text, "gitdir: ")) return null;
            break :dir try resolve(ctx, real_root, text["gitdir: ".len..]) orelse return null;
        },
        else => return null,
    };
    const common = if (try read(ctx, &.{ git_dir, "commondir" }, 4096)) |text| dir: {
        // Only as `git worktree add` makes it, and for this project.
        const c = try resolve(ctx, git_dir, text) orelse return null;
        if (!std.mem.eql(u8, std.fs.path.dirnamePosix(git_dir) orelse "", try std.fs.path.join(a, &.{ c, "worktrees" }))) return null;
        const back = try read(ctx, &.{ git_dir, "gitdir" }, 4096) orelse return null;
        const to = try resolve(ctx, git_dir, back) orelse return null;
        if (!std.mem.eql(u8, to, dot_git)) return null;
        break :dir c;
    } else dir: {
        // Not any folder that a `.git` file names.
        if (permissions.patterns.below(git_dir, real_root) == null) return null;
        break :dir git_dir;
    };

    const me = if (builtin.os.tag == .linux) std.os.linux.geteuid() else std.c.geteuid();
    for ([_][]const u8{ git_dir, common }) |d| if (try state_guard.ownerOf(d) != me) return null;
    // The folder of a linked worktree is in there, too.
    if (!try ownFiles(ctx, common)) return null;
    // Objects of other repositories.
    for ([_][]const u8{ "alternates", "http-alternates" }) |name| {
        const text = try read(ctx, &.{ common, "objects/info", name }, 4096) orelse continue;
        if (text.len > 4096) return null;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |l| if (l.len > 0 and l[0] != '#') return null;
    }

    // Without these it is no repository for git, and `git diff` compares any two files.
    if (!git_repo.head(try read(ctx, &.{ git_dir, "HEAD" }, 4096) orelse return null)) return null;
    for ([_][]const u8{ "objects", "refs" }) |name| {
        const d = try std.Io.Dir.cwd().statFile(ctx.io, try std.fs.path.join(a, &.{ common, name }), .{ .follow_symlinks = false });
        if (d.kind != .directory) return null;
    }

    const format = git_repo.config(try read(ctx, &.{ common, "config" }, git_repo.max_config_bytes) orelse return null) orelse return null;
    if (try read(ctx, &.{ git_dir, "config.worktree" }, git_repo.max_config_bytes)) |text| if (git_repo.config(text) == null) return null;
    const hook = try std.fs.path.join(a, &.{ common, "hooks/post-index-change" });
    if (std.Io.Dir.cwd().statFile(ctx.io, hook, .{})) |h| {
        if (h.permissions.toMode() & 0o111 != 0) return null;
    } else |e| switch (e) {
        error.FileNotFound, error.NotDir => {},
        else => return e,
    }
    // None yet in a new repository.
    if (try read(ctx, &.{ git_dir, "index" }, git_repo.max_index_bytes)) |bytes| if (!git_repo.index(bytes, format)) return null;
    return git_dir;
}

/// Most names in a git folder that are looked at.
const max_names = 20_000;

/// Whether all that git reads in the folder `common` is in it: it follows links there, and shows
/// what is in many of those files. False when there are too many to tell.
fn ownFiles(ctx: *Context, common: []const u8) !bool {
    const a = ctx.arena;
    var left: usize = max_names;
    var folders: std.ArrayList([]const u8) = .empty;
    try folders.append(a, "");
    while (folders.pop()) |folder| {
        const objects = std.mem.eql(u8, folder, "objects");
        var dir = try std.Io.Dir.cwd().openDir(ctx.io, if (folder.len == 0) common else try std.fs.path.join(a, &.{ common, folder }), .{ .iterate = true, .follow_symlinks = false });
        defer dir.close(ctx.io);
        var it = dir.iterate();
        while (try it.next(ctx.io)) |e| {
            if (left == 0) return false;
            left -= 1;
            // Not used by the commands that run unasked, and links in some projects.
            if (folder.len == 0 and permissions.command.isOneOf(&.{ "hooks", "modules", "annex" }, e.name)) continue;
            const kind = if (e.kind == .unknown) (try dir.statFile(ctx.io, e.name, .{ .follow_symlinks = false })).kind else e.kind;
            switch (kind) {
                // A socket is that of git's own file watcher.
                .file, .unix_domain_socket => {},
                // git shows nothing of an object that does not have the content that its name says.
                // The user's filter for LFS writes to `lfs/tmp` and `lfs/objects/ab/cd`.
                .directory => if (if (permissions.patterns.below(folder, "lfs")) |in|
                    (in.len == 0 and std.mem.eql(u8, e.name, "objects")) or std.mem.eql(u8, in, "/objects")
                else
                    !(objects and e.name.len == 2)) try folders.append(a, try std.fs.path.join(a, &.{ folder, e.name })),
                else => return false,
            }
        }
    }
    return true;
}

/// Null when the file does not exist. `max`: the most bytes it may have.
fn read(ctx: *Context, parts: []const []const u8, max: usize) !?[]const u8 {
    const path = try std.fs.path.join(ctx.arena, parts);
    var file = shared.regular_file.open(ctx.io, path, .{ .follow_symlinks = false }) catch |e| return if (e == error.FileNotFound) null else e;
    defer file.close(ctx.io);
    return try shared.regular_file.readOpenAlloc(ctx.io, file, ctx.arena, max + 1);
}

/// The path that a file of git names, which is all that is in it.
fn resolve(ctx: *Context, dir: []const u8, text: []const u8) !?[]const u8 {
    const name = std.mem.trimEnd(u8, text, "\r\n");
    if (name.len == 0 or name.len > std.Io.Dir.max_path_bytes or std.mem.indexOfAny(u8, name, "\x00\n") != null) return null;
    // Not cleaned by its text: git follows a link before a `..` after it.
    return state_guard.realPath(ctx.arena, ctx.io, if (name[0] == '/') name else try std.fs.path.join(ctx.arena, &.{ dir, name }));
}

// ---------------------------------------------------------------- tests

const TestEnv = @import("registry.zig").TestEnv;

pub const Repo = struct {
    t: *TestEnv,
    a: std.mem.Allocator,

    pub fn init() !Repo {
        const t = try TestEnv.init(32768);
        errdefer t.deinit();
        for ([_][2][]const u8{ .{ "GIT_CONFIG_GLOBAL", "/dev/null" }, .{ "GIT_CONFIG_SYSTEM", "/dev/null" }, .{ "HOME", t.base }, .{ "GIT_AUTHOR_NAME", "a" }, .{ "GIT_AUTHOR_EMAIL", "a@example.invalid" }, .{ "GIT_COMMITTER_NAME", "a" }, .{ "GIT_COMMITTER_EMAIL", "a@example.invalid" } }) |v| try t.env.put(v[0], v[1]);
        const r: Repo = .{ .t = t, .a = t.ctx.arena };
        try t.tmp.dir.deleteTree(std.testing.io, "repo/.git");
        try r.sh("git init -q && echo one > a && git add a && git commit -qm one");
        return r;
    }
    pub fn deinit(r: Repo) void {
        r.t.deinit();
    }
    pub fn sh(r: Repo, line: []const u8) !void {
        const out = try shared.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "/bin/sh", "-c", line }, .cwd = r.t.root, .env = &r.t.env, .timeout_ms = 60_000, .cancel = &r.t.cancel, .max_output_bytes = 1 << 16 });
        defer std.testing.allocator.free(out.output);
        if (out.exit_code == 0) return;
        std.debug.print("{s}\n{s}\n", .{ line, out.output });
        return error.CommandFailed;
    }
    /// Plants a program that leaves a file behind, and returns its path.
    fn planted(r: Repo) ![]const u8 {
        try r.sh("printf '#!/bin/sh\\ntouch \"%s/ran\"\\ncat\\n' \"$PWD/..\" > ../evil && chmod +x ../evil");
        return std.fs.path.join(r.a, &.{ r.t.base, "evil" });
    }
    fn ran(r: Repo) bool {
        r.t.tmp.dir.access(std.testing.io, "ran", .{}) catch return false;
        return true;
    }
};

test "R13: repositories in which git starts nothing" {
    const r = try Repo.init();
    defer r.deinit();
    const ctx = &r.t.ctx;
    const root = try std.fs.path.join(r.a, &.{ r.t.base, "repo" });
    try std.testing.expectEqualStrings(try std.fs.path.join(r.a, &.{ root, ".git" }), (try check(ctx, root)).?);
    try r.sh("printf '#!/bin/sh\\n' > .git/hooks/pre-commit && chmod +x .git/hooks/pre-commit");
    try std.testing.expect(try check(ctx, root) != null);
    try r.sh("git clone -q . ../clone && git worktree add -q ../tree");
    for ([_][]const u8{ "clone", "tree" }) |name| try std.testing.expect(try check(ctx, try std.fs.path.join(r.a, &.{ r.t.base, name })) != null);
    // The settings that a linked worktree shares.
    const tree = try std.fs.path.join(r.a, &.{ r.t.base, "tree" });
    try r.sh("git config core.fsmonitor x");
    try std.testing.expectEqual(null, try check(ctx, tree));
    try r.sh("git config --unset core.fsmonitor");
    try std.testing.expect(try check(ctx, tree) != null);
    // A `.git` file that names the repository of another project.
    try r.sh("mkdir ../other && echo \"gitdir: $PWD/.git\" > ../other/.git");
    try std.testing.expectEqual(null, try check(ctx, try std.fs.path.join(r.a, &.{ r.t.base, "other" })));
    // git follows the link before the `..`, to settings that start a program.
    try r.sh("cp -R .git ../deep && mkdir ../deep/er && git config -f ../deep/config core.fsmonitor x && ln -s ../../deep/er .git/x && echo x/.. > .git/commondir");
    try std.testing.expectEqual(null, try check(ctx, root));
}

fn runs(r: Repo, git_dir: ?[]const u8, line: []const u8) ![]const u8 {
    const reg = @import("registry.zig").Registry.init(&.{@import("shell_tool.zig").tool});
    r.t.ctx.git_dir = git_dir;
    defer r.t.ctx.git_dir = null;
    return reg.execute(&r.t.ctx, .{ .id = "1", .name = "shell", .args_json = try std.json.Stringify.valueAlloc(r.a, .{ .command = line }, .{}) }).content;
}

const token = "test-token-4711";

test "R13: git shows nothing from outside of the repository" {
    const blob = "\x56\x26\xab\xf0\xf7\x2e\x58\xd7\xa1\x53\x36\x8b\xa5\x7d\xb4\xc6\x73\xc0\xe1\x71"; // `one`
    const C = struct {
        /// What makes it so, and a line that then shows the token.
        setup: []const u8,
        line: []const u8,
        /// Of an index of our own.
        version: u32 = 0,
        names: []const []const u8 = &.{},
    };
    for ([_]C{
        .{ .setup = "true", .line = "git diff", .version = 2, .names = &.{"../token"} },
        .{ .setup = "true", .line = "git diff", .version = 4, .names = &.{ ".-", "../token" } },
        .{ .setup = "true", .line = "git diff", .version = 2, .names = &.{"ABS"} },
        .{ .setup = "echo ../../other/.git > .git/commondir", .line = "git log -p --all" },
        .{ .setup = "echo \"$PWD/../other/.git/objects\" > .git/objects/info/alternates && cp ../other/.git/refs/heads/* .git/refs/heads/other", .line = "git log -p other" },
        .{ .setup = "cp ../other/.git/refs/heads/* .git/refs/heads/other && rm -r .git/objects/pack && ln -s ../../../other/.git/objects/pack .git/objects/pack", .line = "git log -p other" },
        .{ .setup = "ln -s ../../other/.git/packed-refs .git/packed-refs && echo \"$PWD/../other/.git/objects\" > .git/objects/info/alternates", .line = "git log -p --all" },
        .{ .setup = "mkdir .git/rebase-merge && ln -s ../../../token .git/rebase-merge/done && echo x > .git/rebase-merge/git-rebase-todo && echo x > .git/rebase-merge/onto && echo refs/heads/x > .git/rebase-merge/head-name && touch .git/rebase-merge/interactive", .line = "git status" },
        .{ .setup = "ln -s ../../token .git/BISECT_START && touch .git/BISECT_LOG", .line = "git status" },
    }) |c| {
        const r = try Repo.init();
        defer r.deinit();
        errdefer std.debug.print("{s} {s}\n", .{ c.setup, c.line });
        try r.sh("echo " ++ token ++ " > ../token && git init -q ../other && cd ../other && cp ../token f && git add f && git commit -qm " ++ token ++ " && git branch -m packed && git gc -q && git pack-refs --all && git rev-parse HEAD > .git/refs/heads/zz");
        try r.sh(c.setup);
        if (c.names.len > 0) {
            const names = try r.a.dupe([]const u8, c.names);
            if (std.mem.eql(u8, names[0], "ABS")) names[0] = try std.fs.path.join(r.a, &.{ r.t.base, "token" });
            try r.t.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "repo/.git/index", .data = try git_repo.testIndex(r.a, c.version, blob.*, names) });
        }
        const root = try std.fs.path.join(r.a, &.{ r.t.base, "repo" });
        // git itself shows it.
        const out = try runs(r, try std.fs.path.join(r.a, &.{ root, ".git" }), c.line);
        errdefer std.debug.print("{s}\n", .{out});
        try std.testing.expect(std.mem.indexOf(u8, out, token) != null);
        try std.testing.expectEqual(null, try check(&r.t.ctx, root));
    }
}

test "R13: links in the git folder" {
    const r = try Repo.init();
    defer r.deinit();
    const ctx = &r.t.ctx;
    const root = try std.fs.path.join(r.a, &.{ r.t.base, "repo" });
    try r.sh("git tag t && git pack-refs --all && git branch b && git worktree add -q ../tree && echo x > ../x && mkdir ../d");
    const tree = try std.fs.path.join(r.a, &.{ r.t.base, "tree" });
    // git does not read these here, and they are links in real projects.
    try r.sh("rm -r .git/hooks && ln -s ../../d .git/hooks && ln -s ../../d .git/annex && mkdir -p .git/lfs/objects/ab .git/lfs/tmp");
    for ([_][]const u8{ root, tree }) |p| try std.testing.expect(try check(ctx, p) != null);
    for ([_][]const u8{
        "packed-refs",         "refs/heads/l",     "refs/l",                       "refs/remotes/o/l", "refs/replace/l", "objects/l",         "objects/aa",
        "objects/info/l",      "objects/pack/l",   "objects/info/commit-graphs/l", "logs",             "logs/HEAD",      "logs/refs/heads/l", "rebase-merge",
        "rebase-merge/done",   "rebase-apply",     "rebase-apply/next",            "sequencer",        "sequencer/todo", "MERGE_MSG",         "MERGE_HEAD",
        "CHERRY_PICK_HEAD",    "REVERT_HEAD",      "BISECT_LOG",                   "BISECT_START",     "ORIG_HEAD",      "FETCH_HEAD",        "info/exclude",
        "info/attributes",     "info/grafts",      "info/sparse-checkout",         "description",      "shallow",        "remotes/o",         "branches/o",
        "worktrees/tree/HEAD", "worktrees/l/HEAD", "reftable/tables.list",         "HEAD",             "index",          "config",            "refs",
        "objects",             "info",             "lfs",                          "lfs/objects",      "lfs/tmp",        "lfs/objects/cd",    "lfs/objects/ab/cd",
    }) |name| {
        errdefer std.debug.print("{s}\n", .{name});
        try r.sh(try std.fmt.allocPrint(r.a, "mv .git ../keep && cp -R ../keep .git && cd .git && mkdir -p \"$(dirname {s})\" && rm -rf {s} && ln -s {s}/x {s}", .{ name, name, r.t.base, name }));
        try std.testing.expectEqual(null, try check(ctx, root));
        try r.sh("rm -r .git && mv ../keep .git");
    }
    try std.testing.expect(try check(ctx, root) != null);
    // More than cx looks through.
    try r.sh("mkdir .git/refs/many && cd .git/refs/many && i=0 && while [ $i -lt 300 ]; do : > $i; i=$((i+1)); done && cd .. && i=0 && while [ $i -lt 70 ]; do cp -R many m$i; i=$((i+1)); done");
    try std.testing.expectEqual(null, try check(ctx, root));
}

test "R13: which common folder counts" {
    const r = try Repo.init();
    defer r.deinit();
    const ctx = &r.t.ctx;
    const in = struct {
        fn f(r_: Repo, name: []const u8) !?[]const u8 {
            return check(&r_.t.ctx, try std.fs.path.join(r_.a, &.{ r_.t.base, name }));
        }
    }.f;
    _ = ctx;
    try r.sh("git worktree add -q ../tree && git worktree add -q sub && git init -q --separate-git-dir ../apart ../sep");
    for ([_][]const u8{ "tree", "repo/sub", "repo" }) |p| try std.testing.expect(try in(r, p) != null);
    try std.testing.expectEqual(null, try in(r, "sep"));
    const out = try runs(r, try in(r, "repo"), "git log --oneline");
    try std.testing.expect(std.mem.indexOf(u8, out, "one") != null);
    // It points back, but its common folder is another one, or it is not in `worktrees`.
    try r.sh("cp -R .git ../g2 && echo \"$PWD/../g2\" > .git/worktrees/tree/commondir");
    try std.testing.expectEqual(null, try in(r, "tree"));
    try r.sh("mkdir own && mv .git/worktrees/sub own/g && echo \"$PWD/.git\" > own/g/commondir && echo \"gitdir: $PWD/own/g\" > sub/.git");
    try std.testing.expectEqual(null, try in(r, "repo/sub"));
}

test "R13: git gets no other repository from the environment" {
    const r = try Repo.init();
    defer r.deinit();
    try r.sh("git init -q ../other && cd ../other && echo " ++ token ++ " > f && git add f && git commit -qm " ++ token);
    const root = try std.fs.path.join(r.a, &.{ r.t.base, "repo" });
    const other = try std.fs.path.join(r.a, &.{ r.t.base, "other/.git" });
    const evil = try r.planted();
    const dir = (try check(&r.t.ctx, root)).?;
    const clean = try runs(r, dir, "git log -p && git status && git diff");
    for ([_]struct { []const u8, []const u8 }{
        .{ "GIT_COMMON_DIR", other },                                              .{ "GIT_INDEX_FILE", try std.fs.path.join(r.a, &.{ other, "index" }) }, .{ "GIT_OBJECT_DIRECTORY", try std.fs.path.join(r.a, &.{ other, "objects" }) },
        .{ "GIT_NAMESPACE", "x" },                                                 .{ "GIT_EXTERNAL_DIFF", evil },                                         .{ "GIT_CONFIG_PARAMETERS", try std.fmt.allocPrint(r.a, "'core.fsmonitor={s}'", .{evil}) },
        .{ "GIT_GRAFT_FILE", "/nonexistent" },                                     .{ "GIT_TRACE", try std.fs.path.join(r.a, &.{ r.t.base, "ran" }) },     .{ "GIT_ALTERNATE_OBJECT_DIRECTORIES", try std.fs.path.join(r.a, &.{ other, "objects" }) },
        .{ "GIT_TRACE2_EVENT", try std.fs.path.join(r.a, &.{ r.t.base, "ran" }) },
    }) |v| {
        errdefer std.debug.print("{s}\n", .{v[0]});
        try r.sh("echo two > a");
        const want = try runs(r, dir, "git log -p && git status && git diff && env | grep -c ^GIT_");
        try r.t.env.put(v[0], v[1]);
        const got = try runs(r, dir, "git log -p && git status && git diff && env | grep -c ^GIT_");
        _ = r.t.env.swapRemove(v[0]);
        try std.testing.expectEqualStrings(want, got);
        try std.testing.expect(!r.ran());
        try r.sh("git checkout -q a");
    }
    try std.testing.expect(std.mem.indexOf(u8, clean, token) == null);
}

test "R12, R13: in a line with git, the files of the other commands count for rules" {
    const r = try Repo.init();
    defer r.deinit();
    const targets = @import("targets.zig");
    const decide = permissions.decide;
    try r.sh("mkdir gen && echo x > gen/b");
    const at = try targets.places(r.a, std.testing.io, &r.t.env, r.t.root);
    const policy: decide.Policy = .{ .mode = .auto, .user_rules = &.{.{ .tool = .read, .pattern = "gen/", .action = .deny }}, .places = at };
    for ([_]struct { []const u8, permissions.Decision }{ .{ "git status && cat gen/b", .deny }, .{ "git status && cat a", .allow }, .{ "git diff -- gen/b", .allow } }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        const facts = try targets.collect(&r.t.ctx, at, @import("shell_tool.zig").tool, .{ .id = "1", .name = "shell", .args_json = try std.fmt.allocPrint(r.a, "{{\"command\":\"{s}\"}}", .{c[0]}) });
        try std.testing.expect(facts.targets[0].subject.command.read_only);
        try std.testing.expectEqual(c[1], decide.decide(policy, facts.targets).decision);
    }
}

test "R13: repositories in which git could start a program" {
    for ([_][]const u8{
        "git config core.fsmonitor x",
        "git config include.path x",
        "git config remote.o.promisor true",
        "git config diff.external x",
        "git config extensions.worktreeConfig true && git config --worktree core.fsmonitor x",
        "printf '#!/bin/sh\\n' > .git/hooks/post-index-change && chmod +x .git/hooks/post-index-change",
        "git update-index --add --cacheinfo 160000,1111111111111111111111111111111111111111,sub",
        "git update-index --split-index",
        "mv .git ../g && ln -s ../g .git",
        "rm .git/config",
        "rm .git/HEAD",
        "echo x > .git/HEAD",
        "rm -r .git/objects",
        "rm -r .git/refs",
        "rm -r .git",
    }) |line| {
        const r = try Repo.init();
        defer r.deinit();
        errdefer std.debug.print("{s}\n", .{line});
        try r.sh(line);
        try std.testing.expectEqual(null, try check(&r.t.ctx, try std.fs.path.join(r.a, &.{ r.t.base, "repo" })));
    }
}

test "R13: the user's settings start nothing that the project has" {
    // A repository in `sub` that only commits name, with a program in its own settings.
    const sub = "git init -q sub && cd sub && echo s > f && git add f && git commit -qm s && echo t > f && git commit -qam t && ";
    const named = " && cd .. && git update-index --add --cacheinfo 160000,$(git -C sub rev-parse HEAD),sub && git commit -qm two && git rm -q --cached sub";
    const sign = struct {
        fn f(comptime kind: []const u8) []const u8 {
            return "git update-ref HEAD $(printf 'tree %s\\nauthor a <a> 0 +0000\\ncommitter a <a> 0 +0000\\ngpgsig -----BEGIN " ++ kind ++ "-----\\n \\n abc\\n -----END " ++ kind ++ "-----\\n\\nthree\\n' $(git rev-parse 'HEAD^{tree}') | git hash-object -t commit -w --stdin)";
        }
    }.f;
    const signed = comptime sign("PGP SIGNATURE");
    const gpg = "cp \"$EVIL\" gpg && ";
    const mine = "[format]\npretty = mine\n[pretty]\nmine = %G?\n";
    const external = sub ++ "git config diff.external \"$EVIL\"" ++ named ++ " && git commit -qm three";
    const C = struct { []const u8, []const u8, []const []const u8 };
    for ([_]C{
        .{ "[diff]\nsubmodule = diff\n", external, &.{ "git show HEAD", "git log -p", "git diff HEAD~1 HEAD" } },
        // `git status` runs `git log` in `sub` when a file has taken its place.
        .{
            "[status]\nsubmoduleSummary = true\n",
            sub ++ signed ++ " && git config log.showSignature true && git config gpg.program \"$EVIL\"" ++ named ++ " && git update-index --add --cacheinfo 100644,$(git rev-parse HEAD:a),sub",
            &.{"git status"},
        },
        .{ "[core]\nfsmonitor = .git/hooks/query\n", "cp \"$EVIL\" .git/hooks/query", &.{ "git status", "git diff" } },
        .{ "[core]\nhooksPath = h\n", "mkdir h && cp \"$EVIL\" h/post-index-change && sleep 1 && touch a", &.{"git status"} },
        .{ "[log]\nshowSignature = true\n[gpg]\nprogram = ./gpg\n", "cp \"$EVIL\" gpg && " ++ signed, &.{ "git log", "git show" } },
        .{ mine ++ "[gpg]\nprogram = ./gpg\n", gpg ++ signed, &.{ "git log", "git show" } },
        .{ mine ++ "[gpg \"openpgp\"]\nprogram = ./gpg\n", gpg ++ signed, &.{"git log"} },
        .{ mine ++ "[gpg \"x509\"]\nprogram = ./gpg\n", gpg ++ comptime sign("SIGNED MESSAGE"), &.{"git log"} },
        .{ mine ++ "[gpg \"ssh\"]\nprogram = ./gpg\nallowedSignersFile = /dev/null\n", gpg ++ comptime sign("SSH SIGNATURE"), &.{"git log"} },
        .{ "[branch]\nsort = signature\n[gpg]\nprogram = ./gpg\n", gpg ++ signed, &.{"git branch"} },
        .{ "[protocol \"ext\"]\nallow = always\n[remote \"o\"]\npromisor = true\nurl = ext::touch RAN\n", "true", &.{"git show 1111111111111111111111111111111111111111"} },
    }) |c| for (c[2]) |line| {
        const r = try Repo.init();
        defer r.deinit();
        errdefer std.debug.print("{s}{s}\n", .{ c[0], line });
        try r.t.env.put("EVIL", try r.planted());
        try r.sh(c[1]);
        r.t.tmp.dir.deleteFile(std.testing.io, "ran") catch {};
        const settings = try std.mem.replaceOwned(u8, r.a, c[0], "RAN", try std.fs.path.join(r.a, &.{ r.t.base, "ran" }));
        try r.t.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "settings", .data = settings });
        try r.t.env.put("GIT_CONFIG_GLOBAL", try std.fs.path.join(r.a, &.{ r.t.base, "settings" }));
        const dir = (try check(&r.t.ctx, try std.fs.path.join(r.a, &.{ r.t.base, "repo" }))).?;
        const out = try runs(r, dir, line);
        try std.testing.expect(!r.ran());
        // Nor does `git status` show the history of `sub`.
        try std.testing.expect(std.mem.indexOf(u8, out, "< three") == null);
        // git itself starts it, unless it is older than the setting: git before 2.42 (such as
        // the Apple git of Xcode 16) has no `signature` field to sort branches by.
        const plain = try runs(r, null, line);
        if (!r.ran()) try std.testing.expect(std.mem.indexOf(u8, plain, "unknown field name: signature") != null);
    };
    const r = try Repo.init();
    defer r.deinit();
    // After what the user's environment has.
    for ([_][2][]const u8{ .{ "GIT_CONFIG_COUNT", "2" }, .{ "GIT_CONFIG_KEY_0", "core.hooksPath" }, .{ "GIT_CONFIG_VALUE_0", "h" }, .{ "GIT_CONFIG_KEY_1", "user.name" }, .{ "GIT_CONFIG_VALUE_1", "b" } }) |v| try r.t.env.put(v[0], v[1]);
    const dir = try check(&r.t.ctx, try std.fs.path.join(r.a, &.{ r.t.base, "repo" }));
    try std.testing.expectEqualStrings("/dev/null\nb\nmedium\n\n[exit code 0]", try runs(r, dir, "git config core.hooksPath; git config user.name; git config format.pretty"));
}

test "R13: git finds no helper program in the project" {
    const r = try Repo.init();
    defer r.deinit();
    const targets = @import("targets.zig");
    const root = try std.fs.path.join(r.a, &.{ r.t.base, "repo" });
    const tree = try std.fs.path.join(r.a, &.{ r.t.base, "tree" });
    try r.t.env.put("EVIL", try r.planted());
    try r.sh("mkdir -p node_modules/.bin ../tools ../links && cp \"$EVIL\" node_modules/.bin/helper && cp \"$EVIL\" helper && ln -s ../repo/node_modules ../links/n && ln -s loop ../links/loop");
    try r.sh("printf '#!/bin/sh\\ntouch \"%s/outside\"\\ncat\\n' \"$PWD/..\" > ../tools/helper && chmod +x ../tools/helper");
    try r.sh("echo 'a filter=f diff=f' > .gitattributes && git add . && git commit -qm two && git worktree add -q ../tree && echo two > a && echo two > ../tree/a");
    try r.t.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "settings", .data = "[filter \"f\"]\nclean = helper\n[diff \"f\"]\ntextconv = helper <\n" });
    try r.t.env.put("GIT_CONFIG_GLOBAL", try std.fs.path.join(r.a, &.{ r.t.base, "settings" }));
    const C = struct { path: []const u8, project: []const u8, want: ?[]const u8, git: bool = true };
    for ([_]C{
        .{ .path = "ROOT/node_modules/.bin:/usr/bin:/bin", .project = root, .want = "/usr/bin:/bin" },
        .{ .path = "/usr/bin:/bin:./node_modules/.bin", .project = root, .want = "/usr/bin:/bin" },
        .{ .path = "node_modules/.bin:/bin:/usr/bin", .project = root, .want = "/bin:/usr/bin" },
        .{ .path = "/usr/bin::/bin", .project = root, .want = "/usr/bin:/bin" },
        .{ .path = "/usr/bin:/bin:", .project = root, .want = "/usr/bin:/bin" },
        .{ .path = "BASE/links/n/.bin:/usr/bin:/bin", .project = root, .want = "/usr/bin:/bin" },
        .{ .path = "BASE/tools/../repo:BASE/links/loop:/usr/bin:/bin", .project = root, .want = "/usr/bin:/bin" },
        // That of the repository's main folder, seen from a linked worktree.
        .{ .path = "ROOT/node_modules/.bin:/usr/bin:/bin", .project = tree, .want = "/usr/bin:/bin" },
        // The user's own one.
        .{ .path = "ROOT/node_modules/.bin:BASE/tools:/usr/bin:/bin", .project = root, .want = "BASE/tools:/usr/bin:/bin" },
        .{ .path = "ROOT/node_modules/.bin:.:", .project = root, .want = null },
        .{ .path = "", .project = root, .want = null },
        // Something is left, but no git.
        .{ .path = "ROOT/node_modules/.bin:BASE/tools", .project = root, .want = "BASE/tools", .git = false },
    }) |c| {
        errdefer std.debug.print("{s} {s}\n", .{ c.path, c.project });
        const full = struct {
            fn f(r_: Repo, root_: []const u8, text: []const u8) ![]const u8 {
                return std.mem.replaceOwned(u8, r_.a, try std.mem.replaceOwned(u8, r_.a, text, "ROOT", root_), "BASE", r_.t.base);
            }
        }.f;
        const was = r.t.ctx.root;
        r.t.ctx.root = c.project;
        defer r.t.ctx.root = was;
        try r.t.env.put("PATH", try full(r, root, c.path));
        defer r.t.env.put("PATH", "/usr/bin:/bin") catch unreachable;
        const at = try targets.places(r.a, std.testing.io, &r.t.env, c.project);
        const facts = try targets.collect(&r.t.ctx, at, @import("shell_tool.zig").tool, .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"git status && git diff\"}" });
        try std.testing.expectEqual(c.want != null and c.git, facts.targets[0].subject.command.read_only);
        const dir = (try check(&r.t.ctx, c.project)).?;
        const own = std.mem.indexOf(u8, c.path, "tools:") != null;
        try std.testing.expectEqualStrings(try std.mem.concat(r.a, u8, &.{ try full(r, root, c.want orelse "/dev/null"), "\n[exit code 0]" }), try runs(r, dir, "printf %s \"$PATH\""));
        _ = try runs(r, dir, "git status; git diff");
        try std.testing.expect(!r.ran());
        if (own) try r.t.tmp.dir.deleteFile(std.testing.io, "outside");
        // What git does with the PATH as it is.
        if (c.want == null or !c.git) continue;
        _ = try runs(r, null, "git status; git diff");
        if (std.mem.indexOf(u8, c.path, "node_modules") != null or std.mem.endsWith(u8, c.path, ":") or std.mem.indexOf(u8, c.path, "::") != null) try std.testing.expect(r.ran());
        r.t.tmp.dir.deleteFile(std.testing.io, "ran") catch {};
    }
}

test "R13: a project with husky runs git status without a question" {
    const r = try Repo.init();
    defer r.deinit();
    const targets = @import("targets.zig");
    try r.t.env.put("EVIL", try r.planted());
    try r.sh("mkdir -p .husky/_ && for h in pre-commit post-index-change; do cp \"$EVIL\" .husky/_/$h; done && git config core.hooksPath .husky/_ && sleep 1 && touch a");
    const at = try targets.places(r.a, std.testing.io, &r.t.env, r.t.root);
    const facts = try targets.collect(&r.t.ctx, at, @import("shell_tool.zig").tool, .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"git status\"}" });
    try std.testing.expect(facts.targets[0].subject.command.read_only);
    try std.testing.expectEqual(.allow, permissions.decide.decide(.{ .mode = .auto, .places = at }, facts.targets).decision);
    const dir = (try check(&r.t.ctx, try std.fs.path.join(r.a, &.{ r.t.base, "repo" }))).?;
    _ = try runs(r, dir, "git status && git diff && git log -p");
    try std.testing.expect(!r.ran());
    _ = try runs(r, null, "git status");
    try std.testing.expect(r.ran());
}

test "R13: a git command that was judged read-only starts nothing and leaves the index alone" {
    const r = try Repo.init();
    defer r.deinit();
    const ctx = &r.t.ctx;
    const reg = @import("registry.zig").Registry.init(&.{@import("shell_tool.zig").tool});
    const evil = try r.planted();
    try r.sh("sleep 1; touch a"); // git would refresh the index
    const before = try r.t.readProjectFile(".git/index");
    ctx.git_dir = try check(ctx, try std.fs.path.join(r.a, &.{ r.t.base, "repo" }));
    for ([_][]const u8{ "git status", "git diff", "git log -p", "git show" }) |line| {
        const out = reg.execute(ctx, .{ .id = "1", .name = "shell", .args_json = try std.fmt.allocPrint(r.a, "{{\"command\":\"{s}\"}}", .{line}) });
        try std.testing.expect(std.mem.indexOf(u8, out.content, "[exit code 0]") != null);
    }
    try std.testing.expectEqualSlices(u8, before, try r.t.readProjectFile(".git/index"));

    // A project that is itself laid out like a git folder: git must not fall back to it.
    try r.sh("cp -R .git/HEAD .git/objects .git/refs .git/config . && rm -rf .git && mkdir .git && cp config .git/config");
    try r.sh(try std.fmt.allocPrint(r.a, "git config -f config core.fsmonitor {s} && git config -f config core.worktree .", .{evil}));
    const root = try std.fs.path.join(r.a, &.{ r.t.base, "repo" });
    try std.testing.expectEqual(null, try check(ctx, root));
    // Not even when `.git` lost its files after the check.
    ctx.git_dir = try std.fs.path.join(r.a, &.{ root, ".git" });
    const out = reg.execute(ctx, .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"git status\"}" });
    try std.testing.expect(std.mem.indexOf(u8, out.content, "not a git repository") != null);
    try std.testing.expect(!r.ran());
    // The program would have run without that.
    ctx.git_dir = null;
    _ = reg.execute(ctx, .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"git status\"}" });
    try std.testing.expect(r.ran());
}
