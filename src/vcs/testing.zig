//! Temp git repositories for tests (M3b Global Constraints): `GIT_CONFIG_GLOBAL=/dev/null`,
//! `GIT_CONFIG_NOSYSTEM=1`, `HOME` in the temp folder, and commits with
//! `-c user.name=… -c user.email=…`. The temp folder is inside this checkout; `repo` has a `.git`
//! of its own, so git never goes up to the checkout's.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const git_mod = @import("git.zig");

/// `git commit -q` as `a <a@example.invalid>`.
pub const commit = "git -c user.name=a -c user.email=a@example.invalid commit -q";

pub const TestRepo = struct {
    gpa: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    /// The temp folder, by its real path.
    base: []const u8,
    /// `<base>/repo`: a repository on `main`, with one commit (`a`) unless made without.
    root: []const u8,
    env: std.process.Environ.Map,

    pub fn init(with_commit: bool) !*TestRepo {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        const t = try gpa.create(TestRepo);
        errdefer gpa.destroy(t);
        t.gpa = gpa;
        t.tmp = std.testing.tmpDir(.{});
        errdefer t.tmp.cleanup();
        t.arena = .init(gpa);
        errdefer t.arena.deinit();
        const a = t.arena.allocator();
        try t.tmp.dir.createDirPath(io, "repo");
        t.base = try t.tmp.dir.realPathFileAlloc(io, ".", a);
        t.root = try std.fs.path.join(a, &.{ t.base, "repo" });
        t.env = .init(gpa);
        errdefer t.env.deinit();
        for ([_][2][]const u8{ .{ "PATH", "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin" }, .{ "HOME", t.base }, .{ "GIT_CONFIG_GLOBAL", "/dev/null" }, .{ "GIT_CONFIG_NOSYSTEM", "1" } }) |v| try t.env.put(v[0], v[1]);
        try t.sh(t.root, "git -c init.defaultBranch=main init -q");
        if (with_commit) try t.sh(t.root, "echo one > a && git add a && " ++ commit ++ " -m one");
        return t;
    }

    pub fn deinit(t: *TestRepo) void {
        t.env.deinit();
        t.arena.deinit();
        t.tmp.cleanup();
        t.gpa.destroy(t);
    }

    /// `/bin/sh -c line` in `dir`; fails, after printing its output, on any exit but 0.
    pub fn sh(t: *TestRepo, dir: []const u8, line: []const u8) !void {
        _ = try t.shOut(dir, line);
    }

    /// `sh`, and its output (stdout, then stderr), in the arena.
    pub fn shOut(t: *TestRepo, dir: []const u8, line: []const u8) ![]const u8 {
        const out = try shared.process.run(t.gpa, std.testing.io, .{ .argv = &.{ "/bin/sh", "-c", line }, .cwd = dir, .env = &t.env, .timeout_ms = 60_000, .max_output_bytes = 1 << 16 });
        defer t.gpa.free(out.output);
        if (out.exit_code != 0) {
            std.debug.print("{s}\n{s}\n", .{ line, out.output });
            return error.CommandFailed;
        }
        return t.arena.allocator().dupe(u8, out.output);
    }

    /// A `Git` for this repository's environment that trusts every repository.
    pub fn git(t: *TestRepo) git_mod.Git {
        return .{ .gpa = t.gpa, .io = std.testing.io, .env = &t.env, .safe = trusting };
    }

    /// `<base>/<rel>`.
    pub fn path(t: *TestRepo, rel: []const u8) ![]const u8 {
        return std.fs.path.join(t.arena.allocator(), &.{ t.base, rel });
    }

    /// The file `<base>/<rel>`, in the arena.
    pub fn read(t: *TestRepo, rel: []const u8) ![]const u8 {
        return t.tmp.dir.readFileAlloc(std.testing.io, rel, t.arena.allocator(), .limited(1 << 20));
    }

    /// Whether anything is at `<base>/<rel>`.
    pub fn exists(t: *TestRepo, rel: []const u8) bool {
        _ = t.tmp.dir.statFile(std.testing.io, rel, .{ .follow_symlinks = false }) catch return false;
        return true;
    }
};

/// A `SafeCheck` that trusts the repository: the git folder that `<real_root>/.git` is or names.
pub fn trusting(arena: std.mem.Allocator, io: std.Io, real_root: []const u8) error{ OutOfMemory, Canceled }!?[]const u8 {
    const dot_git = try std.fs.path.join(arena, &.{ real_root, ".git" });
    const text = std.Io.Dir.cwd().readFileAlloc(io, dot_git, arena, .limited(4096)) catch |e| switch (e) {
        error.OutOfMemory, error.Canceled => |x| return x,
        // A folder.
        else => return dot_git,
    };
    if (!std.mem.startsWith(u8, text, "gitdir: ")) return null;
    return std.mem.trimEnd(u8, text["gitdir: ".len..], "\r\n");
}

/// A `SafeCheck` that trusts nothing.
pub fn refusing(arena: std.mem.Allocator, io: std.Io, real_root: []const u8) error{ OutOfMemory, Canceled }!?[]const u8 {
    _ = arena;
    _ = io;
    _ = real_root;
    return null;
}
