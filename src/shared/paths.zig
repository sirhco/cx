const std = @import("std");
const builtin = @import("builtin");
const regular_file = @import("regular_file.zig");

pub fn cxHome(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) ![]u8 {
    if (env.get("CX_HOME")) |h| if (h.len > 0) return gpa.dupe(u8, h);
    const home = env.get("HOME") orelse return error.NoHome;
    return std.fs.path.join(gpa, &.{ home, ".cx" });
}

/// Makes a relative `CX_HOME` absolute, once when cx starts: the folder that it is relative to can
/// disappear later, and commands run in another one. One with a `..`, which for the system is above
/// the folder that a symlink before it leads to, becomes the path of that folder without it: what
/// compares paths takes a `..` out by the text.
pub fn makeHomeAbsolute(gpa: std.mem.Allocator, io: std.Io, env: *std.process.Environ.Map) !void {
    const home = env.get("CX_HOME") orelse return;
    if (home.len == 0) return;
    const after = afterLastUp(home);
    if (after == 0 and std.fs.path.isAbsolute(home)) return;
    const from: ?[:0]u8 = std.Io.Dir.cwd().realPathFileAlloc(io, if (after == 0) "." else home[0..after], gpa) catch |e| switch (e) {
        // By the text, then: the system would not find it either.
        error.FileNotFound, error.NotDir => if (after == 0) return e else null,
        else => return e,
    };
    defer if (from) |f| gpa.free(f);
    const abs = if (from) |f| try std.fs.path.resolve(gpa, &.{ f, std.mem.trimStart(u8, home[after..], "/") }) else by_text: {
        if (std.fs.path.isAbsolute(home)) break :by_text try std.fs.path.resolve(gpa, &.{home});
        const cwd = try cwdAlloc(gpa, io);
        defer gpa.free(cwd);
        break :by_text try std.fs.path.resolve(gpa, &.{ cwd, home });
    };
    defer gpa.free(abs);
    try env.put("CX_HOME", abs);
}

/// Where the last `..` of `path` ends; 0 without one.
fn afterLastUp(path: []const u8) usize {
    var end = path.len;
    while (true) {
        const start = if (std.mem.lastIndexOfScalar(u8, path[0..end], '/')) |slash| slash + 1 else 0;
        if (std.mem.eql(u8, path[start..end], "..")) return end;
        if (start == 0) return 0;
        end = start - 1;
    }
}

pub fn cwdAlloc(gpa: std.mem.Allocator, io: std.Io) ![:0]u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(io, ".", gpa);
}

pub fn projectRoot(gpa: std.mem.Allocator, io: std.Io, cwd_abs: []const u8) ![]u8 {
    var dir: []const u8 = cwd_abs;
    while (true) {
        const probe = try std.fs.path.join(gpa, &.{ dir, ".git" });
        defer gpa.free(probe);
        if (std.Io.Dir.cwd().access(io, probe, .{})) |_| return gpa.dupe(u8, dir) else |_| {}
        dir = std.fs.path.dirname(dir) orelse return gpa.dupe(u8, cwd_abs);
    }
}

/// M2a R13's `PATH` rule, for git and for MCP servers (M3a R14): the entries of `path_value`
/// that are absolute and resolve, symlinks included, to a folder that is not `real_root` or below
/// it, nor one of `extra_excluded` or below it. Kept in order and as written; null when none is
/// left (an empty `PATH` would be the current folder for some programs).
pub fn programPath(arena: std.mem.Allocator, io: std.Io, path_value: ?[]const u8, real_root: []const u8, extra_excluded: []const []const u8) error{ OutOfMemory, Canceled }!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var dirs = std.mem.splitScalar(u8, path_value orelse return null, ':');
    next: while (dirs.next()) |dir| {
        if (dir.len == 0 or dir[0] != '/') continue;
        // As `state_guard` does: the prefix first, before the system resolves anything.
        if (builtin.os.tag == .macos and std.mem.startsWith(u8, dir, "/.resolve/")) continue;
        const real = std.Io.Dir.realPathFileAbsoluteAlloc(io, dir, arena) catch |e| switch (e) {
            error.OutOfMemory, error.Canceled => |x| return x,
            else => continue,
        };
        if (builtin.os.tag == .macos and std.mem.startsWith(u8, real, "/.resolve/")) continue;
        if (below(real, real_root)) continue;
        for (extra_excluded) |x| if (below(real, x)) continue :next;
        if (out.items.len > 0) try out.append(arena, ':');
        try out.appendSlice(arena, dir);
    }
    return if (out.items.len == 0) null else out.items;
}

/// C1 R23: what a git link file holds. `.git` in a linked worktree is `gitdir: <path>`; the
/// `gitdir` file in its entry `<common>/worktrees/<name>/` is `<path>`.
pub const GitFile = enum { dot_git, gitdir };

/// C1 R23: the path that a `.git` file or an entry's `gitdir` file names: one line, without the
/// spaces and line breaks around it; a slice of `text`. Null for anything else. Pure: the text
/// comes from the repository.
pub fn parseGitFile(text: []const u8, kind: GitFile) ?[]const u8 {
    const line = std.mem.trim(u8, text, " \r\n");
    const path = switch (kind) {
        .dot_git => if (std.mem.startsWith(u8, line, "gitdir: ")) line["gitdir: ".len..] else return null,
        .gitdir => line,
    };
    if (path.len == 0 or std.mem.indexOfAny(u8, path, "\r\n\x00") != null) return null;
    return path;
}

/// For a linked worktree, whose `.git` is a file `gitdir: <common>/worktrees/<name>`, the
/// repository's main folder: the folder that holds `<common>` when that is a `.git`, else
/// `<common>` (a bare repository). C1 R23: only when the link goes both ways: the entry's
/// `gitdir` file names `<real_root>/.git` (by real path), and, for a non-bare repository,
/// `<main>/.git` is a folder whose real path is `<common>`'s. Null for anything else, when it
/// cannot be read, and when the main folder is `/`, `real_root` or a folder above it, or under
/// macOS's `/.resolve/`.
pub fn worktreeMain(arena: std.mem.Allocator, io: std.Io, real_root: []const u8) error{ OutOfMemory, Canceled }!?[]const u8 {
    const dot_git = try std.fs.path.join(arena, &.{ real_root, ".git" });
    // Only a regular file: a `.git` that is a named pipe would block the opening for good (this
    // runs on the UI's `Load` task, Task 12). A folder (a plain repository), a missing file,
    // a device or a file of 4 KiB or more is no linked worktree.
    const text = regular_file.readAlloc(io, dot_git, arena, 4096) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => return null,
    };
    const given = parseGitFile(text, .dot_git) orelse return null;
    const git_dir = try std.fs.path.resolve(arena, &.{ real_root, given });
    const worktrees = std.fs.path.dirname(git_dir) orelse return null;
    if (!std.mem.eql(u8, std.fs.path.basename(worktrees), "worktrees")) return null;
    const common = std.fs.path.dirname(worktrees) orelse return null;
    const bare = !std.mem.eql(u8, std.fs.path.basename(common), ".git");
    const main = if (bare) common else std.fs.path.dirname(common) orelse return null;
    // The text comes from the repository. As `programPath` does: the prefix first, before the
    // system resolves anything.
    if (builtin.os.tag == .macos and std.mem.startsWith(u8, main, "/.resolve/")) return null;
    const real = std.Io.Dir.realPathFileAbsoluteAlloc(io, main, arena) catch |e| switch (e) {
        error.OutOfMemory, error.Canceled => |x| return x,
        else => main,
    };
    if (builtin.os.tag == .macos and std.mem.startsWith(u8, real, "/.resolve/")) return null;
    // `/` or a folder that holds the project would take every `PATH` entry under it away.
    if (below(real_root, real)) return null;
    // C1 R23: the entry names this worktree back.
    if (!try linksBack(arena, io, git_dir, dot_git)) return null;
    // C1 R23: and `<main>/.git` is the common folder itself.
    if (!bare) {
        const main_git = try std.fs.path.join(arena, &.{ real, ".git" });
        const st = std.Io.Dir.cwd().statFile(io, main_git, .{}) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            else => return null,
        };
        if (st.kind != .directory) return null;
        const a_real = try realOrNull(arena, io, main_git) orelse return null;
        const b_real = try realOrNull(arena, io, common) orelse return null;
        if (!std.mem.eql(u8, a_real, b_real)) return null;
    }
    return real;
}

/// C1 R23: the `gitdir` file in the entry `git_dir` is a regular file under 4 KiB that names
/// `dot_git`, compared by real path. git writes the path absolute, or, with
/// `worktree.useRelativePaths`, relative to the entry.
fn linksBack(arena: std.mem.Allocator, io: std.Io, git_dir: []const u8, dot_git: []const u8) error{ OutOfMemory, Canceled }!bool {
    const text = regular_file.readAlloc(io, try std.fs.path.join(arena, &.{ git_dir, "gitdir" }), arena, 4096) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => return false,
    };
    const named = parseGitFile(text, .gitdir) orelse return false;
    const abs = try std.fs.path.resolve(arena, &.{ git_dir, named });
    if (builtin.os.tag == .macos and std.mem.startsWith(u8, abs, "/.resolve/")) return false;
    const named_real = try realOrNull(arena, io, abs) orelse return false;
    const want = try realOrNull(arena, io, dot_git) orelse return false;
    return std.mem.eql(u8, named_real, want);
}

/// The real path of the absolute `path`; null when it cannot be resolved.
fn realOrNull(arena: std.mem.Allocator, io: std.Io, path: []const u8) error{ OutOfMemory, Canceled }!?[]const u8 {
    return std.Io.Dir.realPathFileAbsoluteAlloc(io, path, arena) catch |e| switch (e) {
        error.OutOfMemory, error.Canceled => |x| return x,
        else => null,
    };
}

/// `path` is `folder` or inside it, by the text.
pub fn below(path: []const u8, folder: []const u8) bool {
    return under(path, folder) != null;
}

/// `path` from the slash after `folder` on; empty for the folder itself; null when `path` is not
/// `folder` or inside it, by the text.
pub fn under(path: []const u8, folder: []const u8) ?[]const u8 {
    const f = std.mem.trimEnd(u8, folder, "/");
    if (!std.mem.startsWith(u8, path, f)) return null;
    const rest = path[f.len..];
    return if (rest.len == 0 or rest[0] == '/') rest else null;
}

pub fn projectHash(root: []const u8) [16]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(root, &digest, .{});
    return std.fmt.bytesToHex(digest[0..8].*, .lower);
}
/// MCP R14, M4a R6: `name` with a `/` resolves against `dir` (when relative); a bare name is looked up in
/// `path_value`, relative entries against `dir`, as the child's own lookup would. Only a
/// regular file that may be run counts. Null: not found.
pub fn resolveCommand(a: std.mem.Allocator, io: std.Io, name: []const u8, dir: []const u8, path_value: ?[]const u8) error{ OutOfMemory, Canceled }!?[]const u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        const full = if (std.fs.path.isAbsolute(name)) name else try joinClean(a, dir, name);
        return if (try runnable(io, full)) full else null;
    }
    var it = std.mem.splitScalar(u8, path_value orelse return null, ':');
    while (it.next()) |entry| {
        if (entry.len == 0) continue;
        const full = if (std.fs.path.isAbsolute(entry)) try std.fs.path.join(a, &.{ entry, name }) else try joinClean(a, dir, try std.fs.path.join(a, &.{ entry, name }));
        if (try runnable(io, full)) return full;
    }
    return null;
}

/// `dir` and the relative `rel` joined, without the `.` parts of `rel` (`./run.sh`). `..` is
/// kept: the system resolves it after any link, which text cannot.
fn joinClean(a: std.mem.Allocator, dir: []const u8, rel: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, std.mem.trimEnd(u8, dir, "/"));
    var it = std.mem.tokenizeScalar(u8, rel, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        try out.append(a, '/');
        try out.appendSlice(a, part);
    }
    return out.toOwnedSlice(a);
}

fn runnable(io: std.Io, path: []const u8) error{Canceled}!bool {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch |e| return if (e == error.Canceled) error.Canceled else false;
    if (st.kind != .file) return false;
    std.Io.Dir.cwd().access(io, path, .{ .execute = true }) catch |e| return if (e == error.Canceled) error.Canceled else false;
    return true;
}

test "R14: command[0] with a / resolves against the folder; a bare name through PATH; only runnable files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tio = std.testing.io;
    try tmp.dir.createDirPath(tio, "srv/bin");
    try tmp.dir.createDirPath(tio, "other");
    try tmp.dir.createDirPath(tio, "srv/dir-tool");
    (try tmp.dir.createFile(tio, "srv/run.sh", .{ .permissions = .executable_file })).close(tio);
    (try tmp.dir.createFile(tio, "srv/bin/tool", .{ .permissions = .executable_file })).close(tio);
    (try tmp.dir.createFile(tio, "other/tool", .{ .permissions = .executable_file })).close(tio);
    (try tmp.dir.createFile(tio, "srv/plain", .{})).close(tio);
    const base = try tmp.dir.realPathFileAlloc(tio, ".", a);
    const srv = try std.fs.path.join(a, &.{ base, "srv" });
    const bin = try std.fs.path.join(a, &.{ base, "srv/bin" });
    const other = try std.fs.path.join(a, &.{ base, "other" });
    const path_value = try std.mem.join(a, ":", &.{ "", bin, other });
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ srv, "run.sh" }), (try resolveCommand(a, tio, "./run.sh", srv, null)).?);
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ srv, "bin/tool" }), (try resolveCommand(a, tio, "bin/tool", srv, null)).?);
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ bin, "tool" }), (try resolveCommand(a, tio, "tool", "/", path_value)).?);
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ bin, "tool" }), (try resolveCommand(a, tio, "tool", srv, "bin:/usr/bin")).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try resolveCommand(a, tio, "run.sh", srv, path_value));
    try std.testing.expectEqual(@as(?[]const u8, null), try resolveCommand(a, tio, "./plain", srv, null));
    try std.testing.expectEqual(@as(?[]const u8, null), try resolveCommand(a, tio, "./dir-tool", srv, null));
    try std.testing.expectEqual(@as(?[]const u8, null), try resolveCommand(a, tio, "tool", srv, null));
    try std.testing.expectEqual(@as(?[]const u8, null), try resolveCommand(a, tio, "tool", srv, "/dev/null"));
    // M4a R6: an absolute name is used as it is, when it may be run.
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ other, "tool" }), (try resolveCommand(a, tio, try std.fs.path.join(a, &.{ other, "tool" }), "/", null)).?);
}

test "cxHome prefers CX_HOME then HOME/.cx" {
    const gpa = std.testing.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("HOME", "/home/u");
    const a = try cxHome(gpa, &env);
    defer gpa.free(a);
    try std.testing.expectEqualStrings("/home/u/.cx", a);
    try env.put("CX_HOME", "/tmp/cxh");
    const b = try cxHome(gpa, &env);
    defer gpa.free(b);
    try std.testing.expectEqualStrings("/tmp/cxh", b);
}

test "a relative CX_HOME stays the same folder when the current one is gone" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const cwd = try cwdAlloc(gpa, io);
    defer gpa.free(cwd);
    const up = try std.fs.path.join(gpa, &.{ std.fs.path.dirname(cwd).?, "home" });
    defer gpa.free(up);
    for ([_]struct { ?[]const u8, ?[]const u8 }{ .{ null, null }, .{ "", "" }, .{ "/none/../b", "/b" }, .{ "/none/./b", "/none/./b" }, .{ "../home", up } }) |c| {
        if (c[0]) |x| try env.put("CX_HOME", x);
        try makeHomeAbsolute(gpa, io, &env);
        if (c[1]) |want| try std.testing.expectEqualStrings(want, env.get("CX_HOME").?) else try std.testing.expectEqual(null, env.get("CX_HOME"));
    }
}

test "a CX_HOME with .. after a symlink is the folder that the system means" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "far/deep");
    try tmp.dir.symLink(io, "far/deep", "l", .{});
    try tmp.dir.symLink(io, "elsewhere", "far/home", .{});
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const cwd = try cwdAlloc(a, io);
    // The tests run above their temporary folders.
    const rel = base[cwd.len + 1 ..];
    var env: std.process.Environ.Map = .init(a);
    const want = try std.fs.path.join(a, &.{ base, "far/home" });
    for ([_][]const u8{ base, rel, try std.mem.concat(a, u8, &.{ rel, "/../", std.fs.path.basename(base) }) }) |from| for ([_][]const u8{ "l/../home", "l/../../far/./home", "l/../home/" }) |x| {
        try env.put("CX_HOME", try std.fs.path.join(a, &.{ from, x }));
        errdefer std.debug.print("{s}\n", .{env.get("CX_HOME").?});
        try makeHomeAbsolute(a, io, &env);
        // What the last name leads to is not looked at.
        try std.testing.expectEqualStrings(want, env.get("CX_HOME").?);
    };
}

test "projectRoot walks up to the directory holding .git" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/.git");
    try tmp.dir.createDirPath(io, "repo/a/b");
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const deep = try std.fs.path.join(gpa, &.{ base, "repo/a/b" });
    defer gpa.free(deep);
    const root = try projectRoot(gpa, io, deep);
    defer gpa.free(root);
    const want = try std.fs.path.join(gpa, &.{ base, "repo" });
    defer gpa.free(want);
    try std.testing.expectEqualStrings(want, root);
}

test "projectHash is 16 lowercase hex chars and stable" {
    const h = projectHash("/x/y");
    try std.testing.expectEqualSlices(u8, &h, &projectHash("/x/y"));
    for (h) |c| try std.testing.expect(std.ascii.isHex(c) and !std.ascii.isUpper(c));
}

test "R14: programPath drops empty, relative, unresolvable and project entries, and those of the extra folders" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/node_modules/.bin");
    try tmp.dir.createDirPath(io, "main/tools");
    try tmp.dir.createDirPath(io, "tools");
    try tmp.dir.createDirPath(io, "links");
    try tmp.dir.symLink(io, "../repo/node_modules", "links/n", .{});
    try tmp.dir.symLink(io, "loop", "links/loop", .{});
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const root = try std.fs.path.join(a, &.{ base, "repo" });
    const main = try std.fs.path.join(a, &.{ base, "main" });
    const C = struct { []const u8, ?[]const u8 };
    for ([_]C{
        .{ "ROOT/node_modules/.bin:/usr/bin:/bin", "/usr/bin:/bin" },
        .{ "/usr/bin:/bin:./node_modules/.bin", "/usr/bin:/bin" },
        .{ "node_modules/.bin:/bin", "/bin" },
        .{ "/usr/bin::/bin:", "/usr/bin:/bin" },
        .{ "BASE/links/n/.bin:/bin", "/bin" },
        .{ "BASE/tools/../repo:BASE/links/loop:/bin", "/bin" },
        .{ "BASE/missing:/bin", "/bin" },
        .{ "BASE/main/tools:BASE/tools:/bin", "BASE/tools:/bin" },
        .{ "ROOT/node_modules/.bin:.:", null },
        .{ "", null },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        const value = try std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, c[0], "ROOT", root), "BASE", base);
        const got = try programPath(a, io, value, root, &.{main});
        if (c[1]) |w| {
            const want = try std.mem.replaceOwned(u8, a, w, "BASE", base);
            try std.testing.expectEqualStrings(want, got.?);
        } else try std.testing.expectEqual(@as(?[]const u8, null), got);
    }
    try std.testing.expectEqual(@as(?[]const u8, null), try programPath(a, io, null, root, &.{}));
}

test "R14: worktreeMain finds the main folder of a linked worktree, and nothing for a plain repository" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "main/.git/worktrees/tree");
    try tmp.dir.createDirPath(io, "tree");
    try tmp.dir.createDirPath(io, "bare.git/worktrees/w");
    try tmp.dir.createDirPath(io, "w");
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/.git", .data = try std.fmt.allocPrint(a, "gitdir: {s}/main/.git/worktrees/tree\n", .{base}) });
    try tmp.dir.writeFile(io, .{ .sub_path = "w/.git", .data = "gitdir: ../bare.git/worktrees/w\n" });
    // C1 R23: each entry names the worktree's `.git` back.
    try tmp.dir.writeFile(io, .{ .sub_path = "main/.git/worktrees/tree/gitdir", .data = try std.fmt.allocPrint(a, "{s}/tree/.git\n", .{base}) });
    try tmp.dir.writeFile(io, .{ .sub_path = "bare.git/worktrees/w/gitdir", .data = "../../../w/.git\n" });
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ base, "main" }), (try worktreeMain(a, io, try std.fs.path.join(a, &.{ base, "tree" }))).?);
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ base, "bare.git" }), (try worktreeMain(a, io, try std.fs.path.join(a, &.{ base, "w" }))).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try worktreeMain(a, io, try std.fs.path.join(a, &.{ base, "main" })));
    try std.testing.expectEqual(@as(?[]const u8, null), try worktreeMain(a, io, base));
}

test "R14: worktreeMain does not open a .git that is a named pipe" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "fifo");
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const root = try std.fs.path.join(a, &.{ base, "fifo" });
    try regular_file.makePipe(try std.fs.path.join(a, &.{ root, ".git" }));
    // Opening a pipe for reading waits for a writer: without the check this never returns.
    try std.testing.expectEqual(@as(?[]const u8, null), try worktreeMain(a, io, root));
}

test "M3a R14: worktreeMain refuses a main folder that is / or holds the project, or is under /.resolve/" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, ".git/worktrees/x");
    for ([_][]const u8{ "root", "up", "dotdot", "self", "resolve" }) |d| try tmp.dir.createDirPath(io, d);
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    // `/`: every `PATH` entry would be dropped.
    try tmp.dir.writeFile(io, .{ .sub_path = "root/.git", .data = "gitdir: /.git/worktrees/x\n" });
    // The folder that holds the project, by an absolute and by a relative gitdir.
    try tmp.dir.writeFile(io, .{ .sub_path = "up/.git", .data = try std.fmt.allocPrint(a, "gitdir: {s}/.git/worktrees/x\n", .{base}) });
    try tmp.dir.writeFile(io, .{ .sub_path = "dotdot/.git", .data = "gitdir: ../.git/worktrees/x\n" });
    // The project itself.
    try tmp.dir.writeFile(io, .{ .sub_path = "self/.git", .data = "gitdir: .git/worktrees/x\n" });
    // macOS's `/.resolve/` paths are never given to the system to resolve.
    try tmp.dir.writeFile(io, .{ .sub_path = "resolve/.git", .data = "gitdir: /.resolve/1/2/.git/worktrees/x\n" });
    for ([_][]const u8{ "root", "up", "dotdot", "self" }) |d|
        try std.testing.expectEqual(@as(?[]const u8, null), try worktreeMain(a, io, try std.fs.path.join(a, &.{ base, d })));
    if (builtin.os.tag == .macos)
        try std.testing.expectEqual(@as(?[]const u8, null), try worktreeMain(a, io, try std.fs.path.join(a, &.{ base, "resolve" })));
}

/// C1 R23: `/bin/sh -c line` in `dir` with git kept from the user's settings, as `vcs.testing`
/// does it (`shared` cannot import `vcs`).
fn gitSh(a: std.mem.Allocator, home: []const u8, dir: []const u8, line: []const u8) !void {
    var env: std.process.Environ.Map = .init(a);
    for ([_][2][]const u8{ .{ "PATH", "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin" }, .{ "HOME", home }, .{ "GIT_CONFIG_GLOBAL", "/dev/null" }, .{ "GIT_CONFIG_NOSYSTEM", "1" } }) |v| try env.put(v[0], v[1]);
    const out = try @import("process.zig").run(a, std.testing.io, .{ .argv = &.{ "/bin/sh", "-c", line }, .cwd = dir, .env = &env, .timeout_ms = 60_000, .max_output_bytes = 1 << 16 });
    if (out.exit_code == null or out.exit_code.? != 0) {
        std.debug.print("{s}\n{s}\n", .{ line, out.output });
        return error.CommandFailed;
    }
}

const test_commit = "git -c user.name=a -c user.email=a@example.invalid commit -q";

test "C1 R23: worktreeMain gives the main folder of a worktree git made, and null for a .git file whose entry does not link back" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "main");
    try tmp.dir.createDirPath(io, "forged");
    try tmp.dir.createDirPath(io, "sys");
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const main = try std.fs.path.join(a, &.{ base, "main" });
    try gitSh(a, base, main, "git -c init.defaultBranch=main init -q && echo one > a && git add a && " ++ test_commit ++ " -m one && git worktree add -q ../tree && git worktree add -q ../other");
    // A worktree that `git worktree add` made: both links hold.
    try std.testing.expectEqualStrings(main, (try worktreeMain(a, io, try std.fs.path.join(a, &.{ base, "tree" }))).?);
    // A `.git` file that names another worktree's entry: that entry's `gitdir` names `other`.
    try tmp.dir.writeFile(io, .{ .sub_path = "forged/.git", .data = try std.fmt.allocPrint(a, "gitdir: {s}/main/.git/worktrees/other\n", .{base}) });
    try std.testing.expectEqual(@as(?[]const u8, null), try worktreeMain(a, io, try std.fs.path.join(a, &.{ base, "forged" })));
    // A `.git` file that names a system folder: nothing there names it back.
    try tmp.dir.writeFile(io, .{ .sub_path = "sys/.git", .data = "gitdir: /usr/.git/worktrees/x\n" });
    try std.testing.expectEqual(@as(?[]const u8, null), try worktreeMain(a, io, try std.fs.path.join(a, &.{ base, "sys" })));
}

test "C1 R23: worktreeMain gives <common> for a worktree of a bare repository" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try gitSh(a, base, base, "git -c init.defaultBranch=main init -q src && cd src && echo one > a && git add a && " ++ test_commit ++ " -m one && cd .. && git clone -q --bare src bare.git && git -C bare.git worktree add -q ../w");
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ base, "bare.git" }), (try worktreeMain(a, io, try std.fs.path.join(a, &.{ base, "w" }))).?);
}

test "C1 R23: worktreeMain gives null when the entry's gitdir is not a regular file" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "main/.git/worktrees/tree");
    try tmp.dir.createDirPath(io, "tree");
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/.git", .data = try std.fmt.allocPrint(a, "gitdir: {s}/main/.git/worktrees/tree\n", .{base}) });
    // Opening a pipe for reading waits for a writer: without the check this never returns.
    try regular_file.makePipe(try std.fs.path.join(a, &.{ base, "main/.git/worktrees/tree/gitdir" }));
    try std.testing.expectEqual(@as(?[]const u8, null), try worktreeMain(a, io, try std.fs.path.join(a, &.{ base, "tree" })));
}

test "C1 R23: parseGitFile takes one non-empty line, with gitdir: for a .git file" {
    try std.testing.expectEqualStrings("/r/.git/worktrees/x", parseGitFile("gitdir: /r/.git/worktrees/x\n", .dot_git).?);
    try std.testing.expectEqualStrings("../x", parseGitFile("  gitdir: ../x\r\n", .dot_git).?);
    try std.testing.expectEqualStrings("/r/tree/.git", parseGitFile("/r/tree/.git\n", .gitdir).?);
    try std.testing.expectEqual(@as(?[]const u8, null), parseGitFile("/r/tree/.git\n", .dot_git));
    try std.testing.expectEqual(@as(?[]const u8, null), parseGitFile("gitdir: \n", .dot_git));
    try std.testing.expectEqual(@as(?[]const u8, null), parseGitFile("\n", .gitdir));
    try std.testing.expectEqual(@as(?[]const u8, null), parseGitFile("/a\n/b\n", .gitdir));
    try std.testing.expectEqual(@as(?[]const u8, null), parseGitFile("/a\x00b", .gitdir));
}

test "fuzz: worktree_gitdir" {
    try std.testing.fuzz({}, struct {
        fn one(_: void, smith: *std.testing.Smith) !void {
            var buf: [4096]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            const lo = @intFromPtr(bytes.ptr);
            for ([_]GitFile{ .dot_git, .gitdir }) |kind| if (parseGitFile(bytes, kind)) |p| {
                // One non-empty line, and a piece of the input.
                try std.testing.expect(p.len > 0);
                try std.testing.expect(std.mem.indexOfAny(u8, p, "\r\n\x00") == null);
                try std.testing.expect(@intFromPtr(p.ptr) >= lo and @intFromPtr(p.ptr) + p.len <= lo + bytes.len);
                if (kind == .dot_git) try std.testing.expect(std.mem.indexOf(u8, bytes, "gitdir: ") != null);
            };
        }
    }.one, .{ .corpus = &(@import("fuzz_seed").slices(.{ "gitdir: /r/main/.git/worktrees/x\n", "/r/tree/.git\n", "gitdir: ../../x\r\n" }) ++ @import("fuzz_corpus").worktree_gitdir.*) });
}
