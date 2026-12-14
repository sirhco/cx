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
    const common = if (try read(ctx, &.{ git_dir, "commondir" }, 4096)) |text|
        try resolve(ctx, git_dir, text) orelse return null
    else
        git_dir;

    const me = if (builtin.os.tag == .linux) std.os.linux.geteuid() else std.c.geteuid();
    for ([_][]const u8{ git_dir, common }) |d| if (try state_guard.ownerOf(d) != me) return null;
    const below = permissions.patterns.below;
    if (below(git_dir, real_root) == null or below(common, real_root) == null) {
        // Not any folder that a `.git` file names, but one that knows this project.
        const back = try read(ctx, &.{ git_dir, "gitdir" }, 4096) orelse return null;
        const to = try resolve(ctx, git_dir, back) orelse return null;
        if (!std.mem.eql(u8, to, dot_git)) return null;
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
