//! M3b R29, R31: cx's worktrees of a repository, `<main>/.worktrees/<name>` on `cx/<name>`.
//! Nothing else in `.worktrees`, and no other worktree or branch, is listed, changed or removed.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const git_mod = @import("git.zig");
const names = @import("names.zig");
const porcelain = @import("porcelain.zig");
const Git = git_mod.Git;
const Error = git_mod.Error;

/// The folder in the main folder that holds cx's worktrees.
pub const folder = ".worktrees";
/// R29: the line in `<common>/info/exclude`.
pub const exclude_line = "/.worktrees/";
pub const no_commit_text = "the repository has no commit yet; a worktree needs one";
/// R29: in a worktree's entry folder `<common>/worktrees/<id>`, the commit it was made from.
pub const base_file = "cx-base";
/// R32: in a worktree's entry folder, the random identity of this one worktree. git reuses names
/// and entry ids; a resumed task checks this to know the worktree it was made with.
pub const id_file = "cx-id";
pub const not_a_folder_text = "cx keeps its worktrees only in a real folder: .worktrees in the main folder is a link or a file";
const branch_prefix = "refs/heads/cx/";
const max_small_bytes = 4096;
const max_exclude_bytes = 1 << 20;
/// Most entry folders in `<common>/worktrees` looked at.
const max_entries = 10_000;

pub const Made = struct {
    name: []const u8,
    path: []const u8,
    /// `cx/<name>`.
    branch: []const u8,
    /// R32: the folder cx runs in had changes or untracked files.
    dirty_source: bool,
    /// R32: the worktree's identity, in its `cx-id`.
    id: []const u8,
};

pub const State = enum { changes, clean, missing };

pub const Listed = struct {
    name: []const u8,
    /// `cx/<name>`.
    branch: []const u8,
    path: []const u8,
    state: State,
};

pub const Changes = struct {
    /// `git status --porcelain=v1` lines (`XY path`), untracked files one by one.
    files: []const []const u8,
    commits: u64,
};

/// M4b-1 R5, R6: `createExact` found the name or its branch taken.
pub const ExactError = Error || error{Taken};

pub const Worktrees = struct {
    git: *Git,
    /// Holds every result.
    arena: std.mem.Allocator,
    /// The folder cx runs in: its `HEAD` and changes are those of a new worktree's start.
    here: []const u8,
    /// R29: the repository's main folder.
    main: []const u8,
    /// The common git folder.
    common: []const u8,

    /// The worktrees of the repository of `project_root`. `NotARepository` when it has no `.git`.
    pub fn open(arena: std.mem.Allocator, git: *Git, project_root: []const u8) Error!Worktrees {
        const dot_git = try std.fs.path.join(arena, &.{ project_root, ".git" });
        if (std.Io.Dir.cwd().statFile(git.io, dot_git, .{ .follow_symlinks = false })) |_| {} else |e| switch (e) {
            error.Canceled => return error.Canceled,
            error.FileNotFound, error.NotDir => {
                git.why = git_mod.not_a_repository_text;
                return error.NotARepository;
            },
            // The safety check says what it is.
            else => {},
        }
        const out = try git.run(arena, project_root, &.{ "rev-parse", "--path-format=absolute", "--git-common-dir" }, .read);
        const common = std.mem.trimEnd(u8, out, "\r\n");
        if (common.len == 0 or common[0] != '/' or std.mem.indexOfScalar(u8, common, '\n') != null) return git.fail("git rev-parse gave no git folder");
        // Not `shared.paths.worktreeMain`, which gives null inside `<main>/.worktrees/<n>`.
        const main = if (std.mem.endsWith(u8, common, "/.git")) common[0 .. common.len - "/.git".len] else common;
        return .{ .git = git, .arena = arena, .here = project_root, .main = main, .common = common };
    }

    /// R28, R29: a new worktree for `requested` (any text), on a new branch from `HEAD` of the
    /// folder cx runs in.
    pub fn create(w: *Worktrees, requested: []const u8) Error!Made {
        const a = w.arena;
        try w.ownFolder();
        const head = try w.git.exec(a, w.here, &.{ "rev-parse", "--verify", "-q", "HEAD" }, .read, &.{ 0, 1 });
        if (head.code != 0) return w.git.fail(no_commit_text);
        const base = std.mem.trimEnd(u8, head.stdout, "\r\n");
        const dirty = try w.excludeAndDirty();
        return w.makeAt(try w.freeName(requested), base, dirty);
    }

    /// M4b-1 R5, R6, R16: nothing is in the way of a worktree `name`: no folder
    /// `<main>/.worktrees/<name>` (a link to nothing counts) and no branch `cx/<name>`.
    pub fn isFree(w: *Worktrees, name: []const u8) Error!bool {
        if (try w.exists(try std.fs.path.join(w.arena, &.{ w.main, folder, name }))) return false;
        return !try w.branchThere(try std.fmt.allocPrint(w.arena, "cx/{s}", .{name}));
    }

    /// M4b-1 R6, R16: a worktree with exactly `name` (valid for `names`) on a new branch
    /// `cx/<name>` from `commit`. A taken name is `error.Taken`, never given a suffix.
    pub fn createExact(w: *Worktrees, name: []const u8, commit: []const u8) ExactError!Made {
        const a = w.arena;
        try w.ownFolder();
        if (!try w.isFree(name)) return error.Taken;
        const dirty = try w.excludeAndDirty();
        return w.makeAt(try a.dupe(u8, name), commit, dirty);
    }

    /// `.worktrees/` excluded; then whether the folder cx runs in has changes (`dirty_source`).
    fn excludeAndDirty(w: *Worktrees) Error!bool {
        try w.exclude();
        return (try w.git.run(w.arena, w.here, &.{ "status", "--porcelain=v1" }, .read)).len > 0;
    }

    /// `create` and `createExact`: the worktree `name` (in the arena) on `cx/<name>` from
    /// `base`. From here on, a failure (a cancel, the time running out, a signal) removes what
    /// this call made, and nothing else.
    fn makeAt(w: *Worktrees, name: []const u8, base: []const u8, dirty: bool) Error!Made {
        const a = w.arena;
        const path = try std.fs.path.join(a, &.{ w.main, folder, name });
        const branch = try std.fmt.allocPrint(a, "cx/{s}", .{name});
        var made: Progress = .{};
        const id = w.add(path, branch, base, &made) catch |e| {
            w.undo(path, branch, made);
            return e;
        };
        return .{ .name = name, .path = path, .branch = branch, .dirty_source = dirty, .id = id };
    }

    /// R32: a worktree, folder or branch that is there already is refused, never used or
    /// removed. Then `git branch`, `git worktree add`, and the entry's `cx-base` and `cx-id`: the
    /// new identity. `made` says what `undo` may remove.
    fn add(w: *Worktrees, path: []const u8, branch: []const u8, base: []const u8, made: *Progress) Error![]const u8 {
        const a = w.arena;
        const io = w.git.io;
        if (try w.entryOf(path) != null)
            return w.git.fail(try std.fmt.allocPrint(a, "git already has a worktree at {s}; cx leaves it alone", .{try shared.sanitize.visible(a, path)}));
        if (try w.exists(path))
            return w.git.fail(try std.fmt.allocPrint(a, "{s} was made while cx chose the name; cx leaves it alone", .{try shared.sanitize.visible(a, path)}));
        if (try w.branchThere(branch))
            return w.git.fail(try std.fmt.allocPrint(a, "the branch {s} was made while cx chose the name; cx leaves it alone", .{branch}));
        // A git that exits with a failure made nothing: one that was stopped may have.
        made.branch = .maybe;
        _ = w.git.run(a, w.here, &.{ "branch", "--no-track", branch, base }, .write) catch |e| {
            if (e == error.Failed and w.git.exited) made.branch = .no;
            return e;
        };
        made.branch = .yes;
        made.tree = .maybe;
        _ = w.git.run(a, w.here, &.{ "worktree", "add", "-q", path, branch }, .write) catch |e| {
            // git removes what it made before it exits; anything at `path` then is not cx's.
            if (e == error.Failed and w.git.exited) made.tree = .no;
            return e;
        };
        made.tree = .yes;
        const entry = try w.entryOf(path) orelse return w.git.fail(try std.fmt.allocPrint(a, "git made the worktree, but its entry in the git folder cannot be found; git may keep the worktree registered, and the branch {s} cannot be deleted until `git worktree prune` removes that", .{branch}));
        // Without it, `changes` counts the commits that no other branch has.
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ entry, base_file }), .data = try std.mem.concat(a, u8, &.{ base, "\n" }) }) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            else => {},
        };
        var random: [16]u8 = undefined;
        io.random(&random);
        const id = try a.dupe(u8, &std.fmt.bytesToHex(random, .lower));
        const file = try std.fs.path.join(a, &.{ entry, id_file });
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = try std.mem.concat(a, u8, &.{ id, "\n" }) }) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            else => return w.git.fail(try std.fmt.allocPrint(a, "{s} cannot be written: {t}", .{ file, e })),
        };
        return id;
    }

    /// R32: what a failed `add` made: the worktree (locked or half made), then the branch. Not
    /// stopped by the cancel flag; `Git.why` keeps the failure's text, and says what is left. A
    /// `std.Io` cancel skips the rest and is given again at the end.
    fn undo(w: *Worktrees, path: []const u8, branch: []const u8, made: Progress) void {
        var git = w.git.*;
        git.cancel = null;
        var arena = std.heap.ArenaAllocator.init(git.gpa);
        defer arena.deinit();
        var u: Worktrees = w.*;
        u.git = &git;
        u.arena = arena.allocator();
        const left = u.undoSteps(path, branch, made) catch |e| switch (e) {
            error.Canceled => return git.io.recancel(),
            error.OutOfMemory => return,
        };
        if (left.len > 0) w.git.why = std.fmt.allocPrint(w.arena, "{s}; cx could not remove {s}", .{ w.git.why, left }) catch w.git.why;
    }

    /// `undo`'s work, in `w.arena`: what is left of what this call made ("" when nothing).
    fn undoSteps(w: *Worktrees, path: []const u8, branch: []const u8, made: Progress) error{ OutOfMemory, Canceled }![]const u8 {
        const a = w.arena;
        const io = w.git.io;
        var tree_left = false;
        if (made.tree != .no) {
            // `add` found nothing at `path` and no entry for it: what is there now, git made.
            const entry = try quiet(?[]const u8, w.entryOf(path), null);
            // Twice: a worktree that git was still making is locked. git finds it by its path, also
            // when cx cannot find its entry.
            if (w.git.run(a, w.main, &.{ "worktree", "remove", "-f", "-f", path }, .write)) |_| {} else |e| {
                if (e == error.Canceled) return error.Canceled;
                // Only this worktree's entry and folder: never a whole-repository prune.
                if (entry) |en| try removeTree(io, en);
                try removeTree(io, path);
            }
            tree_left = try quiet(bool, w.exists(path), true) or try quiet(?[]const u8, w.entryOf(path), null) != null;
        }
        var branch_left = false;
        if (made.branch != .no and try quiet(bool, w.branchThere(branch), false)) {
            if (w.git.run(a, w.main, &.{ "branch", "-D", branch }, .write)) |_| {} else |e| {
                if (e == error.Canceled) return error.Canceled;
                branch_left = true;
            }
        }
        const shown = try shared.sanitize.visible(a, path);
        if (tree_left and branch_left) return std.fmt.allocPrint(a, "{s} and the branch {s}", .{ shown, branch });
        if (tree_left) return shown;
        if (branch_left) return std.fmt.allocPrint(a, "the branch {s}", .{branch});
        return "";
    }

    /// Whether the branch `name` (such as `cx/x`) is there.
    fn branchThere(w: *Worktrees, name: []const u8) Error!bool {
        const ref = try std.fmt.allocPrint(w.arena, "refs/heads/{s}", .{name});
        return (try w.git.exec(w.arena, w.main, &.{ "rev-parse", "--verify", "-q", ref }, .read, &.{ 0, 1 })).code == 0;
    }

    /// R32: the identity in the `cx-id` of the worktree at `path`; null without one.
    pub fn idOf(w: *Worktrees, path: []const u8) Error!?[]const u8 {
        const entry = try w.entryOf(path) orelse return null;
        const text = try w.readSmall(try std.fs.path.join(w.arena, &.{ entry, id_file })) orelse return null;
        const id = std.mem.trimEnd(u8, text, "\r\n");
        return if (id.len == 0) null else id;
    }

    /// `<main>/.worktrees` is absent or a real folder: never a link that git would follow and
    /// make worktrees elsewhere through.
    fn ownFolder(w: *Worktrees) Error!void {
        const dir = try std.fs.path.join(w.arena, &.{ w.main, folder });
        const st = std.Io.Dir.cwd().statFile(w.git.io, dir, .{ .follow_symlinks = false }) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            error.FileNotFound => return,
            else => return w.git.fail(try std.fmt.allocPrint(w.arena, "{s} cannot be looked at: {t}", .{ dir, e })),
        };
        if (st.kind != .directory) return w.git.fail(not_a_folder_text);
    }

    /// R31: each cx worktree with its state.
    pub fn list(w: *Worktrees) Error![]Listed {
        const all = try w.entries();
        for (all) |*l| {
            if (l.state == .missing) continue;
            const ch = try w.changesOf(l.*);
            if (ch.files.len > 0 or ch.commits > 0) l.state = .changes;
        }
        return all;
    }

    /// The cx worktree `name`; its state is `missing` or `clean` (changes are not looked at).
    pub fn find(w: *Worktrees, name: []const u8) Error!?Listed {
        for (try w.entries()) |l| if (std.mem.eql(u8, l.name, name)) return l;
        return null;
    }

    /// R31: the changed files and new commits of `name`. A missing one's files count 0.
    pub fn changes(w: *Worktrees, name: []const u8) Error!Changes {
        const l = try w.find(name) orelse return w.git.fail(try w.noSuch(name));
        if (l.state == .missing) return .{ .files = &.{}, .commits = try w.commitsOf(l) };
        return w.changesOf(l);
    }

    /// R31: the worktree `name` and its branch. Without `force`, only when it has no changes.
    pub fn remove(w: *Worktrees, name: []const u8, force: bool) Error!void {
        const a = w.arena;
        const l = try w.find(name) orelse return w.git.fail(try w.noSuch(name));
        if (!force) {
            const ch: Changes = if (l.state == .missing) .{ .files = &.{}, .commits = try w.commitsOf(l) } else try w.changesOf(l);
            if (ch.files.len > 0 or ch.commits > 0)
                return w.git.fail(try std.fmt.allocPrint(a, "worktree {s} has {d} changed files and {d} new commits; pass --force to remove it", .{ l.name, ch.files.len, ch.commits }));
        }
        if (l.state == .missing) {
            // Only this entry: never a whole-repository `git worktree prune`.
            const entry = try w.entryOf(l.path) orelse return w.git.fail(try std.fmt.allocPrint(a, "the folder of worktree {s} is gone and cx cannot find its entry in the git folder; `git worktree prune` and then `git branch -D {s}` remove what is left", .{ l.name, l.branch }));
            std.Io.Dir.cwd().deleteTree(w.git.io, entry) catch |e| switch (e) {
                error.Canceled => return error.Canceled,
                else => return w.git.fail(try std.fmt.allocPrint(a, "{s} cannot be removed: {t}", .{ entry, e })),
            };
        } else if (force) {
            // Twice: also one that git left locked, as for a cx that was killed while making it.
            _ = try w.git.run(a, w.main, &.{ "worktree", "remove", "-f", "-f", l.path }, .write);
        } else {
            _ = try w.git.run(a, w.main, &.{ "worktree", "remove", l.path }, .write);
        }
        _ = try w.git.run(a, w.main, &.{ "branch", "-D", l.branch }, .write);
    }

    /// R29: `/.worktrees/` in `<common>/info/exclude` unless git ignores the folder already.
    pub fn exclude(w: *Worktrees) Error!void {
        const a = w.arena;
        const io = w.git.io;
        const ignored = try w.git.exec(a, w.main, &.{ "check-ignore", "-q", folder ++ "/" }, .read, &.{ 0, 1 });
        if (ignored.code == 0) return;
        const info = try std.fs.path.join(a, &.{ w.common, "info" });
        std.Io.Dir.cwd().createDirPath(io, info) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            else => return w.git.fail(try std.fmt.allocPrint(a, "{s} cannot be made: {t}", .{ info, e })),
        };
        const path = try std.fs.path.join(a, &.{ info, "exclude" });
        const old: []const u8 = shared.regular_file.readAlloc(io, path, a, max_exclude_bytes) catch |e| switch (e) {
            error.FileNotFound => "",
            error.OutOfMemory, error.Canceled => |x| return x,
            else => return w.git.fail(try std.fmt.allocPrint(a, "{s} cannot be read: {t}", .{ path, e })),
        };
        const sep: []const u8 = if (old.len > 0 and old[old.len - 1] != '\n') "\n" else "";
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = try std.mem.concat(a, u8, &.{ old, sep, exclude_line, "\n" }) }) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            else => return w.git.fail(try std.fmt.allocPrint(a, "{s} cannot be written: {t}", .{ path, e })),
        };
    }

    /// R31: the entries of `git worktree list` that are cx's, `missing` or `clean`.
    fn entries(w: *Worktrees) Error![]Listed {
        const a = w.arena;
        try w.ownFolder();
        const out = try w.git.run(a, w.main, &.{ "worktree", "list", "--porcelain" }, .read);
        const all = porcelain.parse(a, out) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooLarge => return w.git.fail("git worktree wrote more than 1 MiB"),
        };
        const dir = try std.fs.path.join(a, &.{ w.main, folder });
        var list_: std.ArrayList(Listed) = .empty;
        for (all) |e| {
            // Exact: the path is `<main>/.worktrees/<name>` byte for byte, never a prefix test that
            // `..`, a trailing `/` or more segments could pass (the list is read without `-z`).
            if (e.path.len <= dir.len + 1 or !std.mem.startsWith(u8, e.path, dir) or e.path[dir.len] != '/') continue;
            const name = e.path[dir.len + 1 ..];
            if (!names.valid(name)) continue;
            if (!std.mem.startsWith(u8, e.branch, branch_prefix) or !std.mem.eql(u8, e.branch[branch_prefix.len..], name)) continue;
            const gone = e.prunable or !try w.exists(e.path);
            try list_.append(a, .{ .name = name, .branch = e.branch["refs/heads/".len..], .path = e.path, .state = if (gone) .missing else .clean });
        }
        return list_.items;
    }

    fn changesOf(w: *Worktrees, l: Listed) Error!Changes {
        const a = w.arena;
        const status = try w.git.run(a, l.path, &.{ "status", "--porcelain=v1", "--untracked-files=all" }, .read);
        var files: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.splitScalar(u8, status, '\n');
        while (lines.next()) |line| if (line.len > 0) try files.append(a, line);
        return .{ .files = files.items, .commits = try w.commitsOf(l) };
    }

    /// R31: the commits on the branch since its base; without one, those that no other local
    /// branch has.
    fn commitsOf(w: *Worktrees, l: Listed) Error!u64 {
        const a = w.arena;
        const ref = try std.fmt.allocPrint(a, "refs/heads/{s}", .{l.branch});
        const out = if (try w.baseOf(l.path)) |base|
            try w.git.run(a, w.main, &.{ "rev-list", "--count", try std.fmt.allocPrint(a, "{s}..{s}", .{ base, ref }) }, .read)
        else
            try w.git.run(a, w.main, &.{ "rev-list", "--count", ref, "--not", try std.fmt.allocPrint(a, "--exclude={s}", .{l.branch}), "--branches" }, .read);
        return std.fmt.parseInt(u64, std.mem.trim(u8, out, " \r\n"), 10) catch return w.git.fail("git rev-list gave no count");
    }

    /// The commit in the worktree's `cx-base`; null without one that is a whole hex id.
    fn baseOf(w: *Worktrees, path: []const u8) Error!?[]const u8 {
        const entry = try w.entryOf(path) orelse return null;
        const text = try w.readSmall(try std.fs.path.join(w.arena, &.{ entry, base_file })) orelse return null;
        const id = std.mem.trimEnd(u8, text, "\r\n");
        if (id.len != 40 and id.len != 64) return null;
        for (id) |c| if (!std.ascii.isHex(c)) return null;
        return id;
    }

    /// The folder `<common>/worktrees/<id>` whose `gitdir` file names `<path>/.git`: by the text,
    /// or, as git matches, by the real paths of both sides (links, and the case of a file system
    /// that ignores it). C1 R24: the first match by the text wins over any match by real path,
    /// whatever the order the folder lists them in.
    fn entryOf(w: *Worktrees, path: []const u8) Error!?[]const u8 {
        const a = w.arena;
        const io = w.git.io;
        const top = try std.fs.path.join(a, &.{ w.common, "worktrees" });
        const want = try std.fs.path.join(a, &.{ path, ".git" });
        const want_real = try w.realOf(path);
        var dir = std.Io.Dir.cwd().openDir(io, top, .{ .iterate = true }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return null,
        };
        defer dir.close(io);
        var it = dir.iterate();
        var seen: usize = 0;
        var by_real: ?[]const u8 = null;
        while (it.next(io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return null,
        }) |ent| {
            seen += 1;
            if (seen > max_entries) return null;
            if (ent.kind != .directory and ent.kind != .unknown) continue;
            const entry = try std.fs.path.join(a, &.{ top, ent.name });
            const text = try w.readSmall(try std.fs.path.join(a, &.{ entry, "gitdir" })) orelse continue;
            const named = std.mem.trimEnd(u8, text, "\r\n");
            if (std.mem.eql(u8, named, want)) return entry;
            if (by_real != null) continue;
            const real = want_real orelse continue;
            if (!std.mem.endsWith(u8, named, "/.git")) continue;
            const named_real = try w.realOf(named[0 .. named.len - "/.git".len]) orelse continue;
            if (std.mem.eql(u8, named_real, real)) by_real = entry;
        }
        return by_real;
    }

    /// The real path of the absolute `path`; of its parent and its own name when it is gone; null
    /// when neither can be found.
    fn realOf(w: *Worktrees, path: []const u8) Error!?[]const u8 {
        if (path.len == 0 or path[0] != '/') return null;
        if (try w.realPath(path)) |r| return r;
        const parent = std.fs.path.dirnamePosix(path) orelse return null;
        const r = try w.realPath(parent) orelse return null;
        return try std.fs.path.join(w.arena, &.{ r, std.fs.path.basenamePosix(path) });
    }

    fn realPath(w: *Worktrees, path: []const u8) Error!?[]const u8 {
        return std.Io.Dir.realPathFileAbsoluteAlloc(w.git.io, path, w.arena) catch |e| switch (e) {
            error.OutOfMemory, error.Canceled => |x| return x,
            else => return null,
        };
    }

    /// R28: the first of `<n>`, `<n>-2` … `<n>-50` whose folder and branch are both free.
    fn freeName(w: *Worktrees, requested: []const u8) Error![]const u8 {
        const a = w.arena;
        try w.ownFolder();
        var base_buf: [names.max_len]u8 = undefined;
        const base = names.sanitize(&base_buf, requested);
        const taken = try w.cxBranches();
        var i: u32 = 1;
        while (i <= names.max_tries) : (i += 1) {
            var buf: [names.max_len]u8 = undefined;
            const n = names.candidate(&buf, base, i);
            if (contains(taken, n)) continue;
            if (try w.exists(try std.fs.path.join(a, &.{ w.main, folder, n }))) continue;
            return try a.dupe(u8, n);
        }
        return w.git.fail(try std.fmt.allocPrint(a, "no free worktree name: {s} and {s}-2 to {s}-{d} are taken", .{ base, base, base, names.max_tries }));
    }

    /// The `<n>` of every branch `cx/<n>`.
    fn cxBranches(w: *Worktrees) Error![]const []const u8 {
        const out = try w.git.run(w.arena, w.main, &.{ "for-each-ref", "--format=%(refname)", branch_prefix }, .read);
        var list_: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.splitScalar(u8, out, '\n');
        while (lines.next()) |l| if (std.mem.startsWith(u8, l, branch_prefix)) try list_.append(w.arena, l[branch_prefix.len..]);
        return list_.items;
    }

    /// Whether anything is at `path`, a link to nothing too; true when that cannot be told.
    fn exists(w: *Worktrees, path: []const u8) Error!bool {
        _ = std.Io.Dir.cwd().statFile(w.git.io, path, .{ .follow_symlinks = false }) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            error.FileNotFound => return false,
            else => return true,
        };
        return true;
    }

    /// A regular file of at most 4 KiB; null when it is missing or not that.
    fn readSmall(w: *Worktrees, path: []const u8) Error!?[]const u8 {
        return shared.regular_file.readAlloc(w.git.io, path, w.arena, max_small_bytes) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => return null,
        };
    }

    fn noSuch(w: *Worktrees, name: []const u8) error{OutOfMemory}![]const u8 {
        return std.fmt.allocPrint(w.arena, "no cx worktree named {s}", .{try shared.sanitize.line(w.arena, name)});
    }
};

/// What one `create` made, for `undo`. Each part was absent right before it was made.
const Progress = struct {
    branch: Step = .no,
    tree: Step = .no,
};

/// `maybe`: git was stopped partway, so the part is cx's when it is there now.
const Step = enum { no, maybe, yes };

/// `r`'s value; `otherwise` for a failure that is not a cancel or a lack of memory.
fn quiet(comptime T: type, r: Error!T, otherwise: T) error{ OutOfMemory, Canceled }!T {
    return r catch |e| switch (e) {
        error.OutOfMemory, error.Canceled => |x| x,
        error.Failed, error.NotARepository => otherwise,
    };
}

/// `path` and what is in it removed, best effort; a cancel is passed on.
fn removeTree(io: std.Io, path: []const u8) error{Canceled}!void {
    std.Io.Dir.cwd().deleteTree(io, path) catch |e| switch (e) {
        error.Canceled => return error.Canceled,
        else => {},
    };
}

fn contains(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

test "M3b R32: a folder made at the chosen name before git runs is refused, and nothing is made or removed" {
    const testing = @import("testing.zig");
    const t = try testing.TestRepo.init(true);
    defer t.deinit();
    const a = t.arena.allocator();
    var g = t.git();
    var w = try Worktrees.open(a, &g, t.root);
    // As `create` would have it after `freeName`: then another program makes the folder.
    const path = try t.path("repo/.worktrees/late");
    try t.sh(t.root, "mkdir -p .worktrees/late && touch .worktrees/late/theirs");
    var made: Progress = .{};
    try std.testing.expectError(error.Failed, w.add(path, "cx/late", std.mem.trimEnd(u8, try t.shOut(t.root, "git rev-parse HEAD"), "\n"), &made));
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s} was made while cx chose the name; cx leaves it alone", .{path}), g.why);
    // `undo` removes nothing.
    try std.testing.expectEqual(Step.no, made.branch);
    try std.testing.expectEqual(Step.no, made.tree);
    w.undo(path, "cx/late", made);
    try std.testing.expect(t.exists("repo/.worktrees/late/theirs"));
    try std.testing.expectEqualStrings("", try t.shOut(t.root, "git branch --list 'cx/*'"));
}

test "C1 R24: entryOf prefers the entry whose gitdir names the folder byte for byte, whatever the order" {
    const testing = @import("testing.zig");
    const t = try testing.TestRepo.init(true);
    defer t.deinit();
    const a = t.arena.allocator();
    var g = t.git();
    var w = try Worktrees.open(a, &g, t.root);
    try t.sh(t.base, "ln -s repo alias && mkdir -p repo/.worktrees/x");
    const path = try t.path("repo/.worktrees/x");
    const by_bytes = try std.fmt.allocPrint(a, "{s}/.git\n", .{path});
    const by_real = try std.fmt.allocPrint(a, "{s}/.git\n", .{try t.path("alias/.worktrees/x")});
    // Each order of names, so one of the two runs meets the real-path match first in any readdir
    // order.
    for ([_][2][]const u8{ .{ by_real, by_bytes }, .{ by_bytes, by_real } }) |texts| {
        try t.sh(t.root, "rm -rf .git/worktrees && mkdir -p .git/worktrees/e1 .git/worktrees/e2");
        try t.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "repo/.git/worktrees/e1/gitdir", .data = texts[0] });
        try t.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "repo/.git/worktrees/e2/gitdir", .data = texts[1] });
        const want: []const u8 = if (texts[0].ptr == by_bytes.ptr) "e1" else "e2";
        try std.testing.expectEqualStrings(want, std.fs.path.basename((try w.entryOf(path)).?));
    }
}
