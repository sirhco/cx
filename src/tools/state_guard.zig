//! Keeps tools out of cx's own private state under CX_HOME: the credential store
//! (`auth.json`, its temp siblings, and `auth.lock`), the approvals of projects
//! (`permissions.json` with the same siblings), the answers about projects' hooks
//! (`trusted.json`, the same), the user's config, which can hold API keys (`config.jsonc`,
//! every other name that starts with `config.json`, and the file that `config.jsonc` links
//! to), and every session's logs and blobs (`sessions/`). Also out of
//! the environment of processes (`/proc/<pid>/environ` on Linux), which holds API keys too.
//! A project's own config (`cx.jsonc`, `.cx/config.jsonc`) is open.
//!
//! Replacing `auth.lock` while a cx process holds it would let a second one take the lock
//! too, and a ChatGPT refresh by both ends the sign-in.
//! `read` is auto-allowed, so without this an instruction planted in a repo could pull
//! secrets or other sessions' prompts into the conversation (AGENTS.md: secrets never
//! reach sessions). The current session's oversized outputs stay reachable through
//! `read_tool_result` handles, which never take a path. `shell` opens files itself, where no
//! guard can stop it: a command that names private state counts as dangerous instead, so it is
//! never read-only and always asks (`targets.zig`).
//!
//! Files and folders are recognised by device and inode, not by the text of a path: a system
//! has several names for one file (`/System/Volumes/Data/...`, `/.nofollow/...` and
//! `/.vol/<device>/<inode>` on macOS, bind mounts on Linux, hard links, other letter case).
//! A folder is private when it or a folder above it, found through `..`, is `sessions`. A file
//! is private when its folder is, when its folder is CX_HOME and its name is a private one,
//! or when it is one of the private files under another name. `covers` judges a path before
//! use, also one that does not exist yet; `checkOpened` judges the file that was opened, and
//! `checkTarget` a name in the opened folder that is written to. What cannot be judged is
//! refused: with the error of the system, `error.Undecided` or `error.OwnFolder`. Not recognised: hard links to files in `sessions/`.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("../shared/shared.zig");
const afterFold = shared.fold.after;

const Dir = std.Io.Dir;
const linux = std.os.linux;
const is_linux = builtin.os.tag == .linux;
const cwd = std.posix.AT.FDCWD;

/// Every denial and walk note names this, so the model learns why.
pub const private_state = "cx's private state";
pub const explained = private_state ++ " (credentials, config and session logs under CX_HOME, and the environment of processes)";

/// Most symlink hops `realish` follows through dangling links.
const max_link_hops = 40;
/// Most folders above one that are looked at; deeper ones are refused.
const max_depth = 340;
const ups = shared.text.repeat("../", max_depth);
/// Most private files in CX_HOME remembered; with more, CX_HOME is listed for every question.
const max_known_files = 1024;
/// Most entries of `sessions/` compared with something that is mounted elsewhere.
const max_session_entries = 200_000;

pub const Error = error{
    PrivateState,
    /// The system does not say what this is, so it may be private.
    Undecided,
    /// CX_HOME, the config or `sessions` cannot be looked at, so nothing can be compared with
    /// them. `Guard.reason` has the error of the system.
    OwnFolder,
};

/// Why the system does not let a path be looked at.
const SystemError = error{ AccessDenied, SymLinkLoop, NameTooLong };

/// Whether something that is mounted is in `sessions`, as far as it was worked out. Lives as
/// long as a session: the answer needs a walk over all of `sessions`. A mounted folder that is
/// moved deeper into `sessions` during a session goes unnoticed.
pub const Mounts = struct {
    mutex: std.Io.Mutex = .init,
    known: [64]Known = undefined,
    len: usize = 0,
    next: usize = 0,
    /// How often `sessions` was walked, for tests.
    walks: usize = 0,

    const Known = struct { id: Id, sessions: Id, mtime: i128, private: bool };

    fn find(self: *const Mounts, id: Id, sessions: Info) ?bool {
        for (self.known[0..self.len]) |k| if (k.id.is(id) and k.sessions.is(sessions.id) and k.mtime == sessions.mtime) return k.private;
        return null;
    }

    fn add(self: *Mounts, k: Known) void {
        self.known[self.next] = k;
        self.next = (self.next + 1) % self.known.len;
        self.len = @max(self.len, if (self.next == 0) self.known.len else self.next);
    }
};

/// Fails for an error that says nothing about what was looked at, only that cx was stopped or that
/// the system has no memory or no file handles left: no check may take that for an answer.
pub fn passOn(e: anyerror) error{ Canceled, OutOfMemory }!void {
    return switch (e) {
        error.Canceled => error.Canceled,
        error.OutOfMemory, error.SystemResources, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => error.OutOfMemory,
        else => {},
    };
}

const Id = struct {
    dev: u64,
    ino: u64,

    fn is(a: Id, b: Id) bool {
        return a.dev == b.dev and a.ino == b.ino;
    }
};

const Info = struct {
    id: Id,
    /// `special`: a pipe, a socket or a device.
    kind: enum { folder, link, file, special },
    nlink: u64,
    uid: u64,
    mtime: i128,
    /// Linux: something is mounted here, so `..` does not lead to where it really is.
    mounted: bool = false,
};

/// What `path`, relative to the folder `dir`, is; `dir` itself when `path` is empty. Null when
/// it does not exist. Asks the system itself because `std.Io.File.Stat` has no device.
fn info(dir: std.posix.fd_t, path: []const u8, through: bool) (SystemError || error{ OutOfMemory, Undecided })!?Info {
    const name = std.posix.toPosixPath(path) catch return error.NameTooLong;
    while (true) {
        var st: if (is_linux) linux.Statx else std.c.Stat = undefined;
        const err = if (is_linux) linux.errno(linux.statx(dir, &name, linux.AT.NO_AUTOMOUNT | @as(u32, if (path.len == 0) linux.AT.EMPTY_PATH else if (through) 0 else linux.AT.SYMLINK_NOFOLLOW), linux.STATX.BASIC_STATS, &st)) else std.posix.errno(if (path.len == 0)
            std.c.fstat(dir, &st)
        else
            std.c.fstatat(dir, &name, &st, if (through) 0 else std.posix.AT.SYMLINK_NOFOLLOW));
        switch (err) {
            .SUCCESS => {},
            .INTR => continue,
            .NOENT, .NOTDIR => return null,
            .ACCES, .PERM => return error.AccessDenied,
            .LOOP => return error.SymLinkLoop,
            .NAMETOOLONG => return error.NameTooLong,
            .NOMEM, .NOBUFS, .MFILE, .NFILE => return error.OutOfMemory,
            else => return error.Undecided,
        }
        const mode: std.posix.mode_t = st.mode;
        const mtime = if (is_linux) st.mtime else st.mtimespec;
        return .{
            .id = if (is_linux) .{ .dev = @as(u64, st.dev_major) << 32 | st.dev_minor, .ino = st.ino } else .{ .dev = @as(u32, @bitCast(st.dev)), .ino = st.ino },
            .kind = if (std.posix.S.ISDIR(mode)) .folder else if (std.posix.S.ISLNK(mode)) .link else if (std.posix.S.ISREG(mode)) .file else .special,
            .nlink = st.nlink,
            .uid = st.uid,
            .mtime = @as(i128, mtime.sec) * std.time.ns_per_s + mtime.nsec,
            // STATX_ATTR_MOUNT_ROOT; the fields of `linux.STATX_ATTR` are not where the kernel has them.
            .mounted = is_linux and @as(u64, @bitCast(st.attributes)) & 0x2000 != 0,
        };
    }
}

/// The id of the user who owns what is at `path`; null when it does not exist.
pub fn ownerOf(path: []const u8) !?u64 {
    return if (try info(cwd, path, true)) |f| f.uid else null;
}

/// Opens a folder only to reach names in it, which needs no right to list it.
pub fn openFolder(path: []const u8) !Dir {
    const search: u32 = 0x40000000; // O_SEARCH of macOS is this and O_DIRECTORY
    var flags: std.posix.O = if (is_linux) .{ .PATH = true } else @bitCast(search);
    flags.DIRECTORY = true;
    flags.CLOEXEC = true;
    return .{ .handle = try std.posix.openat(cwd, path, flags, 0) };
}

/// Whether the open file or folder `fd` is on a proc file system, wherever that is mounted.
fn isProc(fd: std.posix.fd_t) bool {
    if (!is_linux) return false;
    var buf: [32]u64 = undefined; // larger than `struct statfs`, which starts with the type
    return linux.errno(linux.syscall2(.fstatfs, @as(u32, @bitCast(fd)), @intFromPtr(&buf))) == .SUCCESS and buf[0] == 0x9fa0;
}

/// What the files in a folder have to be checked for.
pub const Folder = struct {
    /// `sessions` or below it.
    private: bool = false,
    /// CX_HOME itself.
    home: bool = false,
    /// A private file in CX_HOME is a link, so what it leads to can be in any folder.
    linked: bool = false,
};

/// For one tool call, on one thread.
pub const Guard = struct {
    arena: std.mem.Allocator,
    io: std.Io,
    /// CX_HOME, absolute and lexically normalized; empty when no home is known.
    home: []const u8 = "",
    sessions: []const u8 = "",
    /// cx loads it also when it is a link.
    config: []const u8 = "",

    /// The private files in CX_HOME when it was as in `listed`.
    known: std.ArrayList(Id) = .empty,
    /// False when there are more than `known` holds.
    known_all: bool = false,
    /// One of them is a link.
    linked: bool = false,
    listed: ?Info = null,
    config_id: ?Id = null,
    mounts: *Mounts,
    /// Ends the walk over `sessions` with `error.Cancelled` when it is set.
    cancel: ?*const std.atomic.Value(bool) = null,
    /// Why the last `error.OwnFolder` came.
    reason: anyerror = error.Unexpected,
    /// Folders that `folder` lately found not to be in `sessions`: in a walk the one above is.
    outside: [32]Id = @splat(.{ .dev = 0, .ino = 0 }),
    outside_next: usize = 0,
    /// The folder of the last file that `checkOpened` saw.
    last: ?Folder = null,
    last_path: std.ArrayList(u8) = .empty,

    /// Everything lives in `arena`, but `mounts`.
    pub fn init(arena: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, mounts: *Mounts) !Guard {
        const raw = shared.paths.cxHome(arena, env) catch |e| switch (e) {
            error.NoHome => return .{ .arena = arena, .io = io, .mounts = mounts },
            else => |x| return x,
        };
        const home = if (std.fs.path.isAbsolutePosix(raw))
            try std.fs.path.resolvePosix(arena, &.{raw})
        else
            try std.fs.path.resolvePosix(arena, &.{ try shared.paths.cwdAlloc(arena, io), raw });
        return .{
            .arena = arena,
            .io = io,
            .mounts = mounts,
            .home = home,
            .sessions = try std.fs.path.join(arena, &.{ home, "sessions" }),
            .config = try std.fs.path.join(arena, &.{ home, "config.jsonc" }),
        };
    }

    /// Whether the absolute, lexically normalized `abs` names private state, directly or
    /// through symlinks, also when it does not exist yet.
    pub fn covers(self: *Guard, abs: []const u8) !bool {
        if (isEnviron(abs)) return true;
        // Here realpath and symlinks do not work as elsewhere.
        if (self.home.len > 0 and builtin.os.tag == .macos and std.mem.startsWith(u8, abs, "/.resolve/")) return error.Undecided;
        const real = try realish(self.arena, self.io, abs);
        if (isEnviron(real)) return true;
        if (self.home.len == 0) return false;
        if (try self.coversPath(abs)) return true;
        if (std.mem.eql(u8, abs, real)) return false;
        // A stream can have a real path that is none: `pipe:[1]`. Above, it was compared itself.
        const a = try info(cwd, abs, true);
        if (a != null and a.?.kind == .special) return false;
        if (try self.coversPath(real)) return true;
        // realpath does not know every name that the system opens.
        const b = try info(cwd, real, true);
        if ((a == null) != (b == null) or (a != null and !a.?.id.is(b.?.id))) return error.Undecided;
        return false;
    }

    fn coversPath(self: *Guard, path: []const u8) !bool {
        var part = path;
        const found = while (true) {
            if (try info(cwd, part, true)) |f| break f;
            part = std.fs.path.dirnamePosix(part) orelse return error.Undecided;
        };
        if (found.kind != .folder) {
            if (try self.coversFile(found)) return true;
            part = std.fs.path.dirnamePosix(part) orelse return error.Undecided;
        }
        const dir = openFolder(part) catch |e| return undecided(e);
        defer dir.close(self.io);
        return self.coversName(dir, std.mem.trimStart(u8, path[part.len..], "/"));
    }

    /// Whether `rest` below the open folder `dir` is private by its name. `rest` is empty, or at
    /// most its first part exists.
    fn coversName(self: *Guard, dir: Dir, rest: []const u8) !bool {
        const f = try self.folder(dir);
        if (f.private or (f.home and privateName(rest))) return true;
        if (rest.len == 0) return false;
        const here = try info(dir.handle, "", true) orelse return error.Undecided;
        // CX_HOME, or the file that the config links to, may not exist yet.
        if (try self.missing(self.home)) |m| if (m.dir.is(here.id)) if (afterFold(rest, m.rest)) |below| {
            if (below.len > 0 and below[0] == '/' and privateName(below[1..])) return true;
        };
        if (try self.missing(self.config)) |m| if (m.dir.is(here.id)) if (afterFold(rest, m.rest)) |below| return below.len == 0;
        return false;
    }

    /// For an error met while looking at cx's own folder instead of at what was asked for.
    fn own(self: *Guard, e: anyerror) error{ Canceled, OutOfMemory, OwnFolder } {
        try passOn(e);
        switch (e) {
            error.Undecided => self.reason = error.Unexpected, // `info` does not say more
            else => self.reason = e,
        }
        return error.OwnFolder;
    }

    /// What is at `path`, which is CX_HOME or in it.
    fn ownInfo(self: *Guard, path: []const u8) !?Info {
        return info(cwd, path, true) catch |e| self.own(e);
    }

    /// The deepest folder that exists on the way to `path`, which is cx's own, and the rest.
    /// Null when `path` exists.
    fn missing(self: *Guard, path: []const u8) !?struct { dir: Id, rest: []const u8 } {
        const real = try realish(self.arena, self.io, path);
        var part = real;
        while (true) {
            if (try self.ownInfo(part)) |f| {
                const rest = std.mem.trimStart(u8, real[part.len..], "/");
                return if (rest.len == 0) null else .{ .dir = f.id, .rest = rest };
            }
            part = std.fs.path.dirnamePosix(part) orelse return error.Undecided;
        }
    }

    /// Looks at the open folder `dir` and everything above it. Before a folder is listed for
    /// `hides`, too.
    pub fn folder(self: *Guard, dir: Dir) !Folder {
        if (self.home.len == 0) return .{};
        const here = try info(dir.handle, "", true) orelse return error.Undecided;
        const home = try self.ownInfo(self.home) orelse return .{};
        _ = try self.refresh(null);
        var out: Folder = .{ .home = here.id.is(home.id), .linked = self.linked };
        const sessions = try self.ownInfo(self.sessions) orelse return out;
        const root = try info(cwd, "/", true) orelse return error.Undecided;
        var at = here;
        for (1..max_depth) |n| {
            if (at.id.is(sessions.id)) out.private = true;
            if (at.mounted and !at.id.is(root.id) and try self.mountedSession(at.id, sessions)) out.private = true;
            if (out.private) return out;
            for (self.outside) |o| if (o.is(at.id)) return self.isOutside(here.id, out);
            const up = try info(dir.handle, ups[0 .. 3 * n], true) orelse return error.Undecided;
            // Only `/` is above itself; another folder can be mounted in itself.
            if (up.id.is(at.id) and up.id.is(root.id)) return self.isOutside(here.id, out);
            at = up;
        }
        return error.Undecided;
    }

    fn isOutside(self: *Guard, id: Id, out: Folder) Folder {
        self.outside[self.outside_next] = id;
        self.outside_next = (self.outside_next + 1) % self.outside.len;
        return out;
    }

    /// Whether a file is one of the private ones, whatever its name here is.
    fn coversFile(self: *Guard, f: Info) !bool {
        if (try self.refresh(f.id)) return true;
        if (self.config_id) |c| if (c.is(f.id)) return true;
        if (f.mounted) if (try self.ownInfo(self.sessions)) |s| return self.mountedSession(f.id, s);
        return false;
    }

    /// Brings `known` and `config_id` up to date. True when the file `id` is a private one in CX_HOME.
    fn refresh(self: *Guard, id: ?Id) !bool {
        self.config_id = if (try self.ownInfo(self.config)) |c| c.id else null;
        const home = try self.ownInfo(self.home) orelse {
            self.listed = null;
            self.known.clearRetainingCapacity();
            self.linked = false;
            return false;
        };
        const same = if (self.listed) |l| self.known_all and l.id.is(home.id) and l.mtime == home.mtime else false;
        if (same) {
            for (self.known.items) |k| if (id != null and k.is(id.?)) return true;
            return false;
        }
        self.listed = home;
        errdefer { // what is known now is not all
            self.listed = null;
            self.known_all = false;
        }
        self.known_all = true;
        self.linked = false;
        self.known.clearRetainingCapacity();
        var dir = Dir.cwd().openDir(self.io, self.home, .{ .iterate = true }) catch |e| return self.own(e);
        defer dir.close(self.io);
        var found = false;
        var it = dir.iterate();
        while (it.next(self.io) catch |e| return self.own(e)) |entry| {
            if (!privateName(entry.name)) continue;
            // A link, and what it leads to.
            for ([_]bool{ false, true }) |through| {
                const f = info(dir.handle, entry.name, through) catch |e| {
                    if (!through) return self.own(e);
                    try passOn(e);
                    continue;
                };
                if (f == null or f.?.kind == .folder) continue;
                if (id != null and f.?.id.is(id.?)) found = true;
                if (self.known.items.len < max_known_files) {
                    try self.known.append(self.arena, f.?.id);
                } else self.known_all = false;
                if (!through and f.?.kind != .link) break;
                self.linked = true;
            }
        }
        return found;
    }

    /// Whether `id`, which is mounted somewhere, is in `sessions`. There `..` does not tell.
    fn mountedSession(self: *Guard, id: Id, sessions: Info) !bool {
        if (id.dev != sessions.id.dev) return false;
        // Also held during the walk, so that calls that run together wait for one.
        try self.mounts.mutex.lock(self.io);
        defer self.mounts.mutex.unlock(self.io);
        if (self.mounts.find(id, sessions)) |private| return private;
        const private = try self.inSessions(id, sessions.id);
        self.mounts.add(.{ .id = id, .sessions = sessions.id, .mtime = sessions.mtime, .private = private });
        return private;
    }

    fn inSessions(self: *Guard, id: Id, sessions: Id) !bool {
        // Usually the mount that CX_HOME is on.
        const top = openFolder(self.sessions) catch |e| return self.own(e);
        defer top.close(self.io);
        var above = sessions;
        for (1..max_depth) |n| {
            const up = (info(top.handle, ups[0 .. 3 * n], true) catch |e| return self.own(e)) orelse return error.Undecided;
            if (up.id.is(id)) return false;
            if (up.id.is(above)) break;
            above = up.id;
        }
        var dir = Dir.cwd().openDir(self.io, self.sessions, .{ .iterate = true }) catch |e| return self.own(e);
        defer dir.close(self.io);
        self.mounts.walks += 1;
        var it = try dir.walkSelectively(self.arena);
        defer {
            while (it.stack.items.len > 1) it.leave(self.io);
            it.deinit();
        }
        for (0..max_session_entries) |_| {
            if (self.cancel) |c| if (c.load(.acquire)) return error.Cancelled;
            // Another cx can delete a session meanwhile.
            const entry = (it.next(self.io) catch |e| if (e == error.FileNotFound) continue else return self.own(e)) orelse return false;
            if (info(entry.dir.handle, entry.basename, false) catch |e| return self.own(e)) |f| if (f.id.is(id)) return true;
            it.enter(self.io, entry) catch |e| switch (e) {
                error.FileNotFound, error.NotDir => {},
                else => return self.own(e),
            };
        }
        return error.Undecided;
    }

    /// Checks the file that was opened, whatever path led to it. Between a check of the path and
    /// the opening another file can take its place.
    pub fn checkOpened(self: *Guard, file: std.Io.File) !void {
        if (self.home.len == 0 and !is_linux) return;
        const f = try info(file.handle, "", true) orelse return error.Undecided;
        var buf: [Dir.max_path_bytes]u8 = undefined;
        const path = buf[0 .. file.realPath(self.io, &buf) catch |e| return undecided(e)];
        const name = std.fs.path.basenamePosix(path);
        if (isProc(file.handle) and (f.mounted or std.mem.eql(u8, name, "environ"))) return error.PrivateState;
        if (self.home.len == 0) return;
        const dir_path = std.fs.path.dirnamePosix(path) orelse return error.Undecided;
        // Linux: the path can be one of another mount namespace, or of a deleted file.
        if (is_linux) {
            const there = try info(cwd, path, false) orelse return error.Undecided;
            if (!there.id.is(f.id)) return error.Undecided;
        }
        if (self.last == null or !std.mem.eql(u8, self.last_path.items, dir_path)) {
            self.last = null;
            const dir = openFolder(dir_path) catch |e| return undecided(e);
            defer dir.close(self.io);
            const of = try self.folder(dir);
            self.last_path.clearRetainingCapacity();
            try self.last_path.appendSlice(self.arena, dir_path);
            self.last = of;
        }
        const in = self.last.?;
        if (in.private or (in.home and privateName(name))) return error.PrivateState;
        if (in.home or in.linked or f.nlink > 1 or f.mounted) if (try self.coversFile(f)) return error.PrivateState;
    }

    /// Checks `name` in the open folder `dir` before it is made, replaced or deleted there.
    pub fn checkTarget(self: *Guard, dir: Dir, name: []const u8) !void {
        if (self.home.len == 0) return;
        if (try self.coversName(dir, name)) return error.PrivateState;
        if (try info(dir.handle, name, false)) |f| if (try self.coversFile(f)) return error.PrivateState;
    }

    /// Whether the entry of the open folder `dir`, which `folder` said `in` of, is private. Of
    /// a folder in it only the name is judged; `folder` does the rest.
    pub fn hides(self: *Guard, dir: Dir, in: Folder, entry: Dir.Entry, is_file: bool) !bool {
        if (in.home and privateName(entry.name)) return true;
        if (!is_file) return false;
        if (is_linux and std.mem.eql(u8, entry.name, "environ") and isProc(dir.handle)) return true;
        if (self.home.len == 0) return false;
        // Only on Linux can the inode of the entry be another than that of the file.
        if (!is_linux and self.known_all) {
            const ino = entry.inode;
            const candidate = for (self.known.items) |k| {
                if (k.ino == ino) break true;
            } else if (self.config_id) |c| c.ino == ino else false;
            if (!candidate) return false;
        }
        const f = try info(dir.handle, entry.name, false) orelse return false;
        return (in.home or in.linked or f.nlink > 1 or f.mounted) and try self.coversFile(f);
    }
};

/// What an error of `std.Io` means for a check of what was asked for.
fn undecided(e: anyerror) (SystemError || error{ Canceled, OutOfMemory, Undecided }) {
    try passOn(e);
    return switch (e) {
        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
        error.SymLinkLoop => error.SymLinkLoop,
        error.NameTooLong => error.NameTooLong,
        else => error.Undecided,
    };
}

/// True for `/proc/<pid>/environ` and `/proc/<pid>/task/<tid>/environ`.
fn isEnviron(path: []const u8) bool {
    var parts = std.mem.splitScalar(u8, path, '/');
    if (parts.next().?.len != 0 or !std.mem.eql(u8, parts.next() orelse return false, "proc")) return false;
    _ = parts.next() orelse return false; // the process
    var name = parts.next() orelse return false;
    if (std.mem.eql(u8, name, "task")) {
        _ = parts.next() orelse return false;
        name = parts.next() orelse return false;
    }
    return std.mem.eql(u8, name, "environ") and parts.next() == null;
}

/// True when `rest`, a path below CX_HOME, is `sessions[/...]` or starts with one of the names
/// of private files.
fn privateName(rest: []const u8) bool {
    if (afterFold(rest, "sessions")) |after| if (after.len == 0 or after[0] == '/') return true;
    if (std.mem.indexOfScalar(u8, rest, '/') != null) return false;
    for ([_][]const u8{ "auth.json", "auth.lock", "config.json", "permissions.json", "permissions.lock", "trusted.json", "trusted.lock" }) |name| if (afterFold(rest, name) != null) return true;
    return false;
}

/// The real path of the absolute `abs`: symlinks resolved for the part that exists, the
/// rest appended as written. Null when the system does not let it be followed.
pub fn realPath(arena: std.mem.Allocator, io: std.Io, abs: []const u8) !?[]const u8 {
    var sure = true;
    const real = try follow(arena, io, abs, &sure);
    return if (sure) real else null;
}

fn realish(arena: std.mem.Allocator, io: std.Io, abs: []const u8) ![]const u8 {
    var sure = true;
    return follow(arena, io, abs, &sure);
}

/// `sure`: cleared when something else than a missing name kept it from being resolved.
/// Dangling links are followed (at most `max_link_hops`). A `..` counts from where the folder before it really is.
fn follow(arena: std.mem.Allocator, io: std.Io, abs: []const u8, sure: *bool) ![]const u8 {
    var path = abs;
    var tail: []const u8 = "";
    var hops: usize = 0;
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    while (true) {
        // realpath fails there in a way that ends a debug build.
        if (builtin.os.tag == .macos and std.mem.startsWith(u8, path, "/.resolve/")) {
            sure.* = false;
            return abs;
        }
        if (std.Io.Dir.realPathFileAbsoluteAlloc(io, path, arena)) |r| {
            return if (tail.len == 0) r else try std.fs.path.resolvePosix(arena, &.{ r, tail });
        } else |e| switch (e) {
            error.FileNotFound, error.NotDir => {},
            else => {
                try passOn(e);
                sure.* = false;
            },
        }
        const dir = std.fs.path.dirnamePosix(path) orelse
            return if (tail.len == 0) path else try std.fs.path.join(arena, &.{ path, tail });
        if (std.Io.Dir.readLinkAbsolute(io, path, &buf)) |n| {
            if (hops == max_link_hops) {
                sure.* = false;
                return abs;
            }
            hops += 1;
            path = if (buf[0] == '/') try arena.dupe(u8, buf[0..n]) else try std.fs.path.join(arena, &.{ dir, buf[0..n] });
            continue;
        } else |e| try passOn(e);
        const base = std.fs.path.basenamePosix(path);
        tail = if (tail.len == 0) base else try std.fs.path.join(arena, &.{ base, tail });
        path = dir;
    }
}

test "private names are sessions, the sign-ins and the approvals with their siblings and locks, and the config only" {
    for ([_][]const u8{
        "auth.json",        "auth.json.12ab.tmp",        "auth.lock",            "Auth.Lock",            "sessions",              "Sessions/x/log.jsonl",
        "config.json",      "Config.JSONC",              "config.jsonc",         "config.jsonc~",        "config.jsonc.bak",      "auth.j\u{17f}on",
        "permissions.json", "permissions.json.12ab.tmp", "permissions.lock",     "Permi\u{df}ions.json", "auth.loc\u{212a}",      "con\u{fb01}g.json",
        "se\u{df}ions/x",   "se\u{1e9e}ions",            "\u{17f}es\u{17f}ions", "trusted.json",         "trusted.json.12ab.tmp", "Trusted.Lock",
    }) |name| try std.testing.expect(privateName(name));
    for ([_][]const u8{
        "", "AGENTS.md", "cx.jsonc", "sub/auth.lock", "sub/auth.json", "sub/config.jsonc", "sessionsx", "session", "auth.js", "se\u{df}", "se\u{e9}ions", "sub/trusted.json", "trusted.js",
    }) |name| try std.testing.expect(!privateName(name));
}

test "the environment of processes is private, whatever CX_HOME is" {
    for ([_][]const u8{ "/proc/1/environ", "/proc/self/environ", "/proc/thread-self/environ", "/proc/1/task/2/environ" }) |p| try std.testing.expect(isEnviron(p));
    for ([_][]const u8{ "/proc/1/status", "/proc/environ", "/proc/1/environ/x", "/proc/1/task/environ", "/x/proc/1/environ", "proc/1/environ", "/proc", "/" }) |p| try std.testing.expect(!isEnviron(p));
}

// ---------------------------------------------------------------- tests

const registry = @import("registry.zig");
const Registry = registry.Registry;
const TestEnv = registry.TestEnv;
const file_tools = @import("file_tools.zig");
const search_tools = @import("search_tools.zig");
const chat = @import("../shared/shared.zig").chat;

const all_tools = file_tools.list ++ search_tools.list;

/// Plants a credential store, a temp sibling, its lock, the same for the approvals, the config and
/// another session's log under CX_HOME.
fn plantState(t: *TestEnv) !void {
    const io = std.testing.io;
    try t.tmp.dir.writeFile(io, .{ .sub_path = "home/auth.json", .data = "{\"anthropic\":{\"key\":\"SECRET-KEY\"}}" });
    try t.tmp.dir.writeFile(io, .{ .sub_path = "home/auth.json.0123abcd.tmp", .data = "SECRET-KEY" });
    try t.tmp.dir.writeFile(io, .{ .sub_path = "home/auth.lock", .data = "" });
    try t.tmp.dir.writeFile(io, .{ .sub_path = "home/permissions.json", .data = "SECRET-APPROVAL" });
    try t.tmp.dir.writeFile(io, .{ .sub_path = "home/permissions.json.0123abcd.tmp", .data = "SECRET-APPROVAL" });
    try t.tmp.dir.writeFile(io, .{ .sub_path = "home/permissions.lock", .data = "" });
    try t.tmp.dir.writeFile(io, .{ .sub_path = "home/trusted.json", .data = "SECRET-TRUST" });
    try t.tmp.dir.writeFile(io, .{ .sub_path = "home/trusted.lock", .data = "" });
    try t.tmp.dir.createDirPath(io, "home/sessions/abcd/other");
    try t.tmp.dir.writeFile(io, .{ .sub_path = "home/sessions/abcd/other/log.jsonl", .data = "SECRET-PROMPT\n" });
    try t.tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = "{\"provider\":{\"x\":{\"apiKey\":\"SECRET-KEY\"}}}" });
}

fn call(t: *TestEnv, name: []const u8, args_json: []const u8) chat.ToolResult {
    const reg = Registry.init(&all_tools);
    return reg.execute(&t.ctx, .{ .id = "1", .name = name, .args_json = args_json });
}

fn expectDenied(r: chat.ToolResult) !void {
    try std.testing.expectEqual(chat.ToolStatus.denied, r.status);
    try std.testing.expect(std.mem.indexOf(u8, r.content, "cx's private state") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.content, "SECRET-") == null);
}

test "read, write, edit and grep on a path into CX_HOME's credentials or sessions are denied" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    try plantState(t);
    const a = t.ctx.arena;
    const home = try std.fs.path.join(a, &.{ t.base, "home" });
    const auth_abs = try std.fs.path.join(a, &.{ home, "auth.json" });
    try expectDenied(call(t, "read", try std.fmt.allocPrint(a, "{{\"path\":\"{s}\"}}", .{auth_abs})));
    try expectDenied(call(t, "read", "{\"path\":\"../home/auth.json.0123abcd.tmp\"}"));
    try expectDenied(call(t, "read", "{\"path\":\"../home/sessions/abcd/other/log.jsonl\"}"));
    try expectDenied(call(t, "read", "{\"path\":\"../home/repo/../sessions/abcd/other/log.jsonl\"}"));
    try expectDenied(call(t, "grep", "{\"pattern\":\"SECRET\",\"path\":\"../home/sessions\"}"));
    try expectDenied(call(t, "glob", "{\"pattern\":\"**\",\"path\":\"../home/sessions/abcd\"}"));
    try expectDenied(call(t, "write", "{\"path\":\"../home/sessions/abcd/other/new.txt\",\"content\":\"x\"}"));
    try expectDenied(call(t, "write", "{\"path\":\"../home/auth.json\",\"content\":\"{}\"}"));
    try expectDenied(call(t, "write", "{\"path\":\"../home/trusted.json\",\"content\":\"{}\"}"));
    try expectDenied(call(t, "edit", "{\"path\":\"../home/trusted.lock\",\"old_string\":\"a\",\"new_string\":\"x\"}"));
    // CX_HOME itself stays open.
    try t.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "home/AGENTS.md", .data = "be kind" });
    try std.testing.expectEqual(chat.ToolStatus.ok, call(t, "read", "{\"path\":\"../home/AGENTS.md\"}").status);
}

test "no tool replaces the credential store's lock file" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    try plantState(t);
    const io = std.testing.io;
    const home = try std.fs.path.join(t.ctx.arena, &.{ t.base, "home" });
    try t.tmp.dir.symLink(io, home, "repo/state", .{ .is_directory = true });
    const before = try t.tmp.dir.statFile(io, "home/auth.lock", .{});
    try expectDenied(call(t, "write", "{\"path\":\"../home/auth.lock\",\"content\":\"x\"}"));
    try expectDenied(call(t, "write", "{\"path\":\"state/auth.lock\",\"content\":\"x\"}"));
    try expectDenied(call(t, "edit", "{\"path\":\"../home/auth.lock\",\"old_string\":\"a\",\"new_string\":\"x\"}"));
    const after = try t.tmp.dir.statFile(io, "home/auth.lock", .{});
    try std.testing.expectEqual(before.inode, after.inode);
    try std.testing.expectEqual(@as(u64, 0), after.size);
}

test "symlinks into CX_HOME do not get around the guard" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    try plantState(t);
    const io = std.testing.io;
    const a = t.ctx.arena;
    const home = try std.fs.path.join(a, &.{ t.base, "home" });
    try t.tmp.dir.symLink(io, try std.fs.path.join(a, &.{ home, "auth.json" }), "repo/creds", .{});
    try t.tmp.dir.symLink(io, home, "repo/state", .{ .is_directory = true });
    try t.tmp.dir.symLink(io, try std.fs.path.join(a, &.{ home, "sessions" }), "repo/logs", .{ .is_directory = true });
    try expectDenied(call(t, "read", "{\"path\":\"creds\"}"));
    try expectDenied(call(t, "read", "{\"path\":\"state/auth.json\"}"));
    try expectDenied(call(t, "read", "{\"path\":\"logs/abcd/other/log.jsonl\"}"));
    try expectDenied(call(t, "grep", "{\"pattern\":\"SECRET\",\"path\":\"logs\"}"));
    try expectDenied(call(t, "write", "{\"path\":\"logs/abcd/new.txt\",\"content\":\"x\"}"));
    // Walking through a symlinked CX_HOME skips its private parts and says so.
    const g = call(t, "grep", "{\"pattern\":\"SECRET\",\"path\":\"state\"}");
    try std.testing.expect(std.mem.indexOf(u8, g.content, "SECRET-") == null);
    try std.testing.expect(std.mem.indexOf(u8, g.content, "cx's private state") != null);
}

test "a search from above CX_HOME skips its credentials and sessions" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    try plantState(t);
    const g = call(t, "grep", "{\"pattern\":\"SECRET\",\"path\":\"..\"}");
    try std.testing.expectEqual(chat.ToolStatus.ok, g.status);
    try std.testing.expect(std.mem.indexOf(u8, g.content, "SECRET-") == null);
    try std.testing.expect(std.mem.indexOf(u8, g.content, "cx's private state") != null);
    const gl = call(t, "glob", "{\"pattern\":\"**\",\"path\":\"..\"}");
    try std.testing.expect(std.mem.indexOf(u8, gl.content, "auth.") == null);
    try std.testing.expect(std.mem.indexOf(u8, gl.content, "permissions.") == null);
    try std.testing.expect(std.mem.indexOf(u8, gl.content, "trusted.") == null);
    try std.testing.expect(std.mem.indexOf(u8, gl.content, "sessions") == null);
    try std.testing.expect(std.mem.indexOf(u8, gl.content, "config.jsonc") == null);
}

test "no tool reads or changes the user's config, also behind links" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const io = std.testing.io;
    const a = t.ctx.arena;
    try plantState(t);
    try t.tmp.dir.createDirPath(io, "dots");
    const secret = "{\"provider\":{\"x\":{\"apiKey\":\"SECRET-KEY\"}}}";
    const target = try std.fs.path.join(a, &.{ t.base, "dots/cx.jsonc" });
    try t.tmp.dir.symLink(io, try std.fs.path.join(a, &.{ t.base, "home/config.jsonc" }), "repo/conf", .{});
    // A plain file, then a link of a link to a file elsewhere, then to one that is not there yet.
    for ([_]enum { file, link, missing }{ .file, .link, .missing }) |config| {
        errdefer std.debug.print("config.jsonc: {t}\n", .{config});
        if (config == .link) {
            try t.tmp.dir.writeFile(io, .{ .sub_path = "dots/cx.jsonc", .data = secret });
            try t.tmp.dir.symLink(io, target, "dots/step", .{});
            try t.tmp.dir.deleteFile(io, "home/config.jsonc");
            try t.tmp.dir.symLink(io, "../dots/step", "home/config.jsonc", .{});
        }
        if (config == .missing) try t.tmp.dir.deleteFile(io, "dots/cx.jsonc");
        try t.tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc.bak", .data = secret });
        const paths: []const []const u8 = if (config == .file) &.{ "../home/config.jsonc", "../home/config.jsonc.bak", "conf" } else &.{ "../home/config.jsonc", "conf", "../dots/cx.jsonc", "../dots/step" };
        // A macOS volume usually takes a name in any case.
        const any_case = if (t.tmp.dir.access(io, "DOTS", .{})) |_| true else |_| false;
        if (config == .link and any_case) for ([_][]const u8{ "../DOTS/cx.jsonc", "../dots/CX.jsonc", "../HOME/CONFIG.jsonc" }) |path|
            try expectDenied(call(t, "read", try std.fmt.allocPrint(a, "{{\"path\":\"{s}\"}}", .{path})));
        for (paths) |path| {
            for ([_][]const u8{ "read", "grep", "write", "edit", "apply_patch" }) |tool| {
                const args = if (std.mem.eql(u8, tool, "read"))
                    "{{\"path\":\"{s}\"}}"
                else if (std.mem.eql(u8, tool, "grep"))
                    "{{\"path\":\"{s}\",\"pattern\":\"apiKey\"}}"
                else if (std.mem.eql(u8, tool, "write"))
                    "{{\"path\":\"{s}\",\"content\":\"x\"}}"
                else if (std.mem.eql(u8, tool, "edit"))
                    "{{\"path\":\"{s}\",\"old_string\":\"apiKey\",\"new_string\":\"x\"}}"
                else
                    "{{\"patch\":\"*** Begin Patch\\n*** Delete File: {s}\\n*** End Patch\"}}";
                errdefer std.debug.print("{s} {s}\n", .{ tool, path });
                try expectDenied(call(t, tool, try std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, args, "{{", "{"), "}}", "}"), "{s}", path)));
            }
        }
        // And nothing finds it.
        for ([_][]const u8{ "..", "../home", "../dots" }) |from| {
            const g = call(t, "grep", try std.fmt.allocPrint(a, "{{\"pattern\":\"apiKey\",\"path\":\"{s}\"}}", .{from}));
            try std.testing.expect(std.mem.indexOf(u8, g.content, "SECRET-") == null);
            const gl = call(t, "glob", try std.fmt.allocPrint(a, "{{\"pattern\":\"**\",\"path\":\"{s}\"}}", .{from}));
            try std.testing.expect(std.mem.indexOf(u8, gl.content, "config.json") == null);
            try std.testing.expect(std.mem.indexOf(u8, gl.content, "cx.jsonc") == null);
        }
    }
    // The preview of a change would show the file too.
    const preview = @import("preview.zig").preview(&t.ctx, .{ .id = "1", .name = "write", .args_json = "{\"path\":\"conf\",\"content\":\"x\"}" });
    if (preview) |p| try std.testing.expect(std.mem.indexOf(u8, try std.fmt.allocPrint(a, "{any}", .{p}), "SECRET-") == null);
}

test "a project's own config stays open, also around and above CX_HOME" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    try plantState(t);
    // `t.base` as the project: CX_HOME, `home`, lies inside it.
    t.ctx.root = t.base;
    try t.tmp.dir.createDirPath(std.testing.io, ".cx");
    for ([_][]const u8{ "cx.jsonc", ".cx/config.jsonc" }) |path| {
        try t.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = "{\"model\":\"a/b\"}" });
        const r = call(t, "read", try std.fmt.allocPrint(t.ctx.arena, "{{\"path\":\"{s}\"}}", .{path}));
        try std.testing.expectEqual(chat.ToolStatus.ok, r.status);
        const w = call(t, "write", try std.fmt.allocPrint(t.ctx.arena, "{{\"path\":\"{s}\",\"content\":\"{{}}\"}}", .{path}));
        try std.testing.expectEqual(chat.ToolStatus.ok, w.status);
    }
    const gl = call(t, "glob", "{\"pattern\":\"**/*.jsonc\"}");
    try std.testing.expect(std.mem.indexOf(u8, gl.content, "cx.jsonc") != null and std.mem.indexOf(u8, gl.content, ".cx/config.jsonc") != null);
    try std.testing.expect(std.mem.indexOf(u8, gl.content, "home/config.jsonc") == null);
    try expectDenied(call(t, "read", "{\"path\":\"home/config.jsonc\"}"));
}

test "the environment of cx is not read on Linux, whatever name leads to it" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const io = std.testing.io;
    const a = t.ctx.arena;
    try t.tmp.dir.symLink(io, "/proc/self/environ", "repo/env", .{});
    try t.tmp.dir.symLink(io, "/proc/self", "repo/me", .{ .is_directory = true });
    const pid = std.os.linux.getpid();
    for ([_][]const u8{ "/proc/self/environ", "/proc/thread-self/environ", "/proc/self/task/../environ", "env", "me/environ", "/proc/self/root/proc/self/environ", try std.fmt.allocPrint(a, "/proc/{d}/environ", .{pid}), try std.fmt.allocPrint(a, "/proc/self/task/{d}/environ", .{pid}) }) |path| {
        errdefer std.debug.print("{s}\n", .{path});
        for ([_][]const u8{ "read", "grep" }) |tool| try expectDenied(call(t, tool, try std.fmt.allocPrint(a, "{{\"path\":\"{s}\",\"pattern\":\"PATH\"}}", .{path})));
    }
    for ([_][]const u8{ "/proc/self", "me" }) |dir| {
        const g = call(t, "grep", try std.fmt.allocPrint(a, "{{\"pattern\":\"PATH=\",\"path\":\"{s}\",\"glob\":\"environ\"}}", .{dir}));
        try std.testing.expect(std.mem.indexOf(u8, g.content, "PATH=/") == null);
    }
}

/// Other ways to write the path of a folder. Each has a test of its own, so that one the
/// system does not have shows up as skipped.
const Alias = enum { data_volume, nofollow, resolve, vol, vol_root, bind };

/// The folder at the absolute `path` under another name; `error.SkipZigTest` if there is none here.
fn aliasOf(t: *TestEnv, alias: Alias, path: []const u8) ![]const u8 {
    if ((builtin.os.tag == .linux) != (alias == .bind)) return error.SkipZigTest;
    const a = t.ctx.arena;
    const other = switch (alias) {
        .data_volume => try std.mem.concat(a, u8, &.{ "/System/Volumes/Data", path }),
        .nofollow => try std.mem.concat(a, u8, &.{ "/.nofollow", path }),
        .resolve => try std.mem.concat(a, u8, &.{ "/.resolve/1", path }),
        .vol => try volName(a, path),
        .vol_root => try std.mem.concat(a, u8, &.{ std.fs.path.dirnamePosix(try volName(a, path)).?, "/@", path }),
        .bind => other: {
            // Outside of CX_HOME, whatever `path` is.
            const at = try std.fmt.allocPrint(a, "{s}-bound", .{t.base});
            try std.Io.Dir.cwd().createDirPath(std.testing.io, at);
            // Works for root with the right to mount.
            const r = std.process.run(a, std.testing.io, .{ .argv = &.{ "mount", "--bind", path, at } }) catch return error.SkipZigTest;
            if (r.term != .exited or r.term.exited != 0) return error.SkipZigTest;
            break :other at;
        },
    };
    std.Io.Dir.cwd().access(std.testing.io, other, .{}) catch return error.SkipZigTest;
    return other;
}

fn unbind(t: *TestEnv, alias: Alias, other: []const u8) void {
    if (alias != .bind) return;
    _ = std.process.run(t.ctx.arena, std.testing.io, .{ .argv = &.{ "umount", other } }) catch {};
    std.Io.Dir.cwd().deleteDir(std.testing.io, other) catch {}; // a file that was mounted over stays
}

/// `/.vol/<device>/<inode>` on macOS.
fn volName(a: std.mem.Allocator, path: []const u8) ![]const u8 {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    var st: std.c.Stat = undefined;
    if (std.c.fstatat(std.posix.AT.FDCWD, try a.dupeSentinel(u8, path, 0), &st, 0) != 0) return error.FileNotFound;
    return std.fmt.allocPrint(a, "/.vol/{d}/{d}", .{ st.dev, st.ino });
}

const Expect = enum {
    /// Refused as private.
    denied,
    /// Not ok, for whatever reason, and without the secret.
    failed,
};

/// Every file tool and the previews on `path`.
fn expectClosed(t: *TestEnv, path: []const u8, want: Expect) !void {
    const a = t.ctx.arena;
    for ([_][3][]const u8{
        .{ "read", "{\"path\":\"", "\"}" },
        .{ "grep", "{\"pattern\":\".\",\"path\":\"", "\"}" },
        .{ "glob", "{\"pattern\":\"**\",\"path\":\"", "\"}" },
        .{ "write", "{\"content\":\"x\",\"path\":\"", "\"}" },
        .{ "edit", "{\"old_string\":\"e\",\"new_string\":\"x\",\"path\":\"", "\"}" },
        .{ "apply_patch", "{\"patch\":\"*** Begin Patch\\n*** Add File: ", "\\n+x\\n*** End Patch\"}" },
        .{ "apply_patch", "{\"patch\":\"*** Begin Patch\\n*** Delete File: ", "\\n*** End Patch\"}" },
        .{ "apply_patch", "{\"patch\":\"*** Begin Patch\\n*** Update File: src.txt\\n*** Move to: ", "\\n@@\\n-src\\n+x\\n*** End Patch\"}" },
    }) |c| {
        errdefer std.debug.print("{s} {s}\n", .{ c[0], path });
        const args = try std.mem.concat(a, u8, &.{ c[1], path, c[2] });
        try std.testing.expectEqual(null, @import("preview.zig").preview(&t.ctx, .{ .id = "1", .name = c[0], .args_json = args }));
        const r = call(t, c[0], args);
        errdefer std.debug.print("{t}: {s}\n", .{ r.status, r.content });
        if (want == .denied) try expectDenied(r);
        try std.testing.expect(r.status != .ok);
        try std.testing.expect(std.mem.indexOf(u8, r.content, "SECRET-") == null);
    }
}

/// A search from `path` leaves out everything private and says so.
fn expectSkipped(t: *TestEnv, path: []const u8) !void {
    errdefer std.debug.print("search from {s}\n", .{path});
    const a = t.ctx.arena;
    const g = call(t, "grep", try std.fmt.allocPrint(a, "{{\"pattern\":\"SECRET\",\"path\":\"{s}\"}}", .{path}));
    const gl = call(t, "glob", try std.fmt.allocPrint(a, "{{\"pattern\":\"**\",\"path\":\"{s}\"}}", .{path}));
    for ([_]chat.ToolResult{ g, gl }) |r| {
        errdefer std.debug.print("{s}\n", .{r.content});
        try std.testing.expectEqual(chat.ToolStatus.ok, r.status);
        for ([_][]const u8{ "SECRET-", "auth.", "permissions.", "sessions/", "config.json", "hard" }) |s| try std.testing.expect(std.mem.indexOf(u8, r.content, s) == null);
        try std.testing.expect(std.mem.indexOf(u8, r.content, "[skipped " ++ private_state) != null);
    }
}

fn expectOpen(t: *TestEnv, dir: []const u8, name: []const u8) !void {
    const a = t.ctx.arena;
    const path = try std.fs.path.join(a, &.{ dir, name });
    errdefer std.debug.print("open: {s}\n", .{path});
    for ([_][2][]const u8{ .{ "write", "\",\"content\":\"plain\"}" }, .{ "read", "\"}" }, .{ "grep", "\",\"pattern\":\"plain\"}" }, .{ "edit", "\",\"old_string\":\"plain\",\"new_string\":\"plain2\"}" } }) |c| {
        const r = call(t, c[0], try std.mem.concat(a, u8, &.{ "{\"path\":\"", path, c[1] }));
        errdefer std.debug.print("{s} {t}: {s}\n", .{ c[0], r.status, r.content });
        try std.testing.expectEqual(chat.ToolStatus.ok, r.status);
        if (std.mem.eql(u8, c[0], "grep")) try std.testing.expect(std.mem.indexOf(u8, r.content, ":1:plain") != null);
    }
    const gl = call(t, "glob", try std.fmt.allocPrint(a, "{{\"pattern\":\"{s}\",\"path\":\"{s}\"}}", .{ name, dir }));
    try std.testing.expect(std.mem.indexOf(u8, gl.content, name) != null);
}

fn expectAliasCovered(alias: Alias) !void {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    try plantState(t);
    const io = std.testing.io;
    const a = t.ctx.arena;
    try t.writeProjectFile("src.txt", "src\n");
    try t.tmp.dir.symLink(io, "../home", "repo/state", .{ .is_directory = true });
    _ = call(t, "read", "{\"path\":\"src.txt\"}");
    const home = try std.fs.path.join(a, &.{ t.base, "home" });

    // A folder above CX_HOME.
    {
        const other = try aliasOf(t, alias, t.base);
        defer unbind(t, alias, other);
        for ([_][]const u8{
            "home/auth.json",                        "home/auth.json.0123abcd.tmp", "home/auth.lock",        "home/config.jsonc",
            "home/sessions",                         "home/sessions/abcd",          "home/auth.json.new",    "home/config.json",
            "home/sessions/abcd/other/log.jsonl",    "home/sessions/new",           "home/sessions/n/e/w",   "repo/../home/auth.json",
            "home/sessions/../../home/config.jsonc", "home/permissions.json",       "home/permissions.lock", "home/permissions.json.new",
        }) |rel| try expectClosed(t, try std.fs.path.join(a, &.{ other, rel }), .denied);
        if (t.tmp.dir.access(io, "HOME", .{})) |_| {
            for ([_][]const u8{ "HOME/auth.json", "home/AUTH.JSON", "Home/Sessions/x" }) |rel| try expectClosed(t, try std.fs.path.join(a, &.{ other, rel }), .denied);
        } else |_| {}
        // `/.nofollow` takes no symlinks at all.
        for ([_][]const u8{ "repo/state/auth.json", "repo/state/sessions/abcd/other/log.jsonl", "repo/state/sessions/new", "repo/state/auth.json.new" }) |rel|
            try expectClosed(t, try std.fs.path.join(a, &.{ other, rel }), .failed);
        try expectSkipped(t, other);
        try expectSkipped(t, try std.fs.path.join(a, &.{ other, "home" }));
        for ([_][]const u8{ "repo", "home" }) |dir| for ([_][]const u8{ "new.txt", ".env", "cx.jsonc" }) |name| try expectOpen(t, try std.fs.path.join(a, &.{ other, dir }), name);
        try expectOpen(t, try std.fs.path.join(a, &.{ other, "repo" }), ".cx/config.jsonc");
    }
    // CX_HOME itself, and folders in it.
    {
        const other = try aliasOf(t, alias, home);
        defer unbind(t, alias, other);
        for ([_][]const u8{ "auth.json", "permissions.json", "permissions.lock", "config.jsonc", "auth.json.new", "sessions/abcd/other/log.jsonl", "sessions/new" }) |rel| try expectClosed(t, try std.fs.path.join(a, &.{ other, rel }), .denied);
        try expectSkipped(t, other);
    }
    for ([_][]const u8{ "sessions", "sessions/abcd", "sessions/abcd/other" }) |dir| {
        const other = try aliasOf(t, alias, try std.fs.path.join(a, &.{ home, dir }));
        defer unbind(t, alias, other);
        try expectClosed(t, other, .denied);
        for ([_][]const u8{ "log.jsonl", "abcd", "new", "n/e/w" }) |rel| try expectClosed(t, try std.fs.path.join(a, &.{ other, rel }), .denied);
    }
    // Nothing was changed.
    try std.testing.expectEqualStrings("SECRET-PROMPT\n", try t.tmp.dir.readFileAlloc(io, "home/sessions/abcd/other/log.jsonl", a, .limited(64)));
    try std.testing.expectEqualStrings("SECRET-KEY", try t.tmp.dir.readFileAlloc(io, "home/auth.json.0123abcd.tmp", a, .limited(64)));
    try std.testing.expectError(error.FileNotFound, t.tmp.dir.access(io, "home/sessions/new", .{}));
    try std.testing.expectError(error.FileNotFound, t.tmp.dir.access(io, "home/auth.json.new", .{}));
}

test "private state is closed under /System/Volumes/Data" {
    try expectAliasCovered(.data_volume);
}

test "private state is closed under /.nofollow" {
    try expectAliasCovered(.nofollow);
}

test "private state is closed under /.resolve" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    try plantState(t);
    const other = try aliasOf(t, .resolve, t.base);
    // The whole tree is closed.
    for ([_][]const u8{ "home/auth.json", "home/config.jsonc", "home/sessions/abcd/other/log.jsonl", "home/sessions/new", "home", "repo", "" }) |rel|
        try expectClosed(t, try std.fs.path.join(t.ctx.arena, &.{ other, rel }), .denied);
}

test "private state is closed under /.vol/<device>/<inode of a folder>" {
    try expectAliasCovered(.vol);
}

test "private state is closed under /.vol/<device>/@" {
    try expectAliasCovered(.vol_root);
}

test "private state is closed under a bind mount" {
    try expectAliasCovered(.bind);
}

test "private files are closed as /.vol/<device>/<inode>" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    try plantState(t);
    for ([_][]const u8{ "auth.json", "auth.json.0123abcd.tmp", "auth.lock", "permissions.json", "permissions.lock", "config.jsonc", "sessions/abcd/other/log.jsonl" }) |rel| {
        const path = try volName(t.ctx.arena, try std.fs.path.join(t.ctx.arena, &.{ t.base, "home", rel }));
        std.Io.Dir.cwd().access(std.testing.io, path, .{}) catch return error.SkipZigTest;
        try expectClosed(t, path, .denied);
    }
}

test "single files and /proc are closed under a bind mount" {
    if (!is_linux) return error.SkipZigTest;
    const t = try TestEnv.init(32768);
    defer t.deinit();
    try plantState(t);
    const a = t.ctx.arena;
    const home = try std.fs.path.join(a, &.{ t.base, "home" });
    try t.writeProjectFile("hard", "");
    const at = try std.fs.path.join(a, &.{ t.root, "hard" });
    const me = try std.fmt.allocPrint(a, "/proc/{d}", .{linux.getpid()});
    const environ = try std.fmt.allocPrint(a, "{s}/environ", .{me});
    for ([_][]const u8{ "auth.json", "permissions.json", "permissions.lock", "config.jsonc", "sessions/abcd/other/log.jsonl", environ }) |rel| {
        const r = std.process.run(a, std.testing.io, .{ .argv = &.{ "mount", "--bind", try std.fs.path.resolvePosix(a, &.{ home, rel }), at } }) catch return error.SkipZigTest;
        if (r.term != .exited or r.term.exited != 0) return error.SkipZigTest;
        defer unbind(t, .bind, at);
        // That a mounted file is an environment shows only when it is opened.
        try expectClosed(t, "hard", if (rel[0] == '/') .failed else .denied);
        try expectDenied(call(t, "read", "{\"path\":\"hard\"}"));
        if (rel[0] != '/') try expectSkipped(t, ".");
    }
    const proc = try aliasOf(t, .bind, me);
    defer unbind(t, .bind, proc);
    const path = try std.fs.path.join(a, &.{ proc, "environ" });
    try expectClosed(t, path, .failed);
    for ([_][]const u8{ "read", "grep" }) |name| try expectDenied(call(t, name, try std.fmt.allocPrint(a, "{{\"path\":\"{s}\",\"pattern\":\"PATH\"}}", .{path})));
    const g = call(t, "grep", try std.fmt.allocPrint(a, "{{\"pattern\":\"PATH=\",\"path\":\"{s}\",\"include\":\"environ\"}}", .{proc}));
    try std.testing.expect(std.mem.indexOf(u8, g.content, "PATH=/") == null and std.mem.indexOf(u8, g.content, "[skipped " ++ private_state) != null);
}

test "hard links to the sign-ins, the approvals and the config are closed, others are open" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    try plantState(t);
    const io = std.testing.io;
    try t.writeProjectFile("plain.txt", "plain\n");
    try t.tmp.dir.hardLink("repo/plain.txt", t.tmp.dir, "repo/twin.txt", io, .{});
    // Also one whose other name is in CX_HOME but not private.
    try t.tmp.dir.writeFile(io, .{ .sub_path = "home/AGENTS.md", .data = "plain\n" });
    try t.tmp.dir.hardLink("home/AGENTS.md", t.tmp.dir, "repo/agents.md", io, .{});
    for ([_][2][]const u8{ .{ "auth.json", "hard1" }, .{ "auth.json.0123abcd.tmp", "hard2" }, .{ "auth.lock", "hard3" }, .{ "config.jsonc", "hard4" }, .{ "permissions.json", "hard5" }, .{ "permissions.json.0123abcd.tmp", "hard6" }, .{ "permissions.lock", "hard7" } }) |l| {
        try t.tmp.dir.hardLink(try std.fs.path.join(t.ctx.arena, &.{ "home", l[0] }), t.tmp.dir, try std.fs.path.join(t.ctx.arena, &.{ "repo", l[1] }), io, .{});
        try expectClosed(t, l[1], .denied);
    }
    try expectSkipped(t, ".");
    for ([_][]const u8{ "plain.txt", "twin.txt", "agents.md" }) |name| {
        _ = call(t, "read", try std.fmt.allocPrint(t.ctx.arena, "{{\"path\":\"{s}\"}}", .{name}));
        try expectOpen(t, t.root, name);
    }
}

test "hard links to the file that the config links to are closed" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const io = std.testing.io;
    try t.tmp.dir.createDirPath(io, "home");
    try t.tmp.dir.createDirPath(io, "dots");
    try t.tmp.dir.writeFile(io, .{ .sub_path = "dots/cx.jsonc", .data = "SECRET-KEY" });
    try t.tmp.dir.symLink(io, "../dots/cx.jsonc", "home/config.jsonc", .{});
    try t.tmp.dir.hardLink("dots/cx.jsonc", t.tmp.dir, "repo/hard", io, .{});
    try expectClosed(t, "hard", .denied);
    try expectClosed(t, "../dots/cx.jsonc", .denied);
    try expectSkipped(t, "..");
    // Another file in that folder is open.
    try expectOpen(t, try std.fs.path.join(t.ctx.arena, &.{ t.base, "dots" }), "zshrc");
}

test "names that the file system takes for a private one are closed, also of the approvals" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const io = std.testing.io;
    try t.tmp.dir.createDirPath(io, "home");
    try t.tmp.dir.writeFile(io, .{ .sub_path = "home/ss", .data = "" });
    // APFS: the long s is an s, the sharp s is ss, the ligature fi is fi.
    if (t.tmp.dir.access(io, "home/\u{df}", .{})) |_| {} else |_| return error.SkipZigTest;
    const names = [_][]const u8{ "../home/auth.j\u{17f}on", "../home/auth.loc\u{212a}", "../home/con\u{fb01}g.jsonc", "../home/permi\u{df}ions.json", "../home/permi\u{1e9e}ions.loc\u{212a}", "../home/se\u{df}ions/x", "../home/\u{17f}e\u{1e9e}ion\u{17f}/x" };
    // First none of them exists, then all.
    for (names) |path| try expectClosed(t, path, .denied);
    try plantState(t);
    for (names) |path| try expectClosed(t, path, .denied);
}

test "private state that does not exist yet is closed under another name too" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const io = std.testing.io;
    const a = t.ctx.arena;
    try t.env.put("CX_HOME", try std.fs.path.join(a, &.{ t.base, "new/.cx" }));
    const alias: Alias = if (builtin.os.tag == .linux) .bind else .data_volume;
    const other = try aliasOf(t, alias, t.base);
    defer unbind(t, alias, other);
    for (0..3) |step| {
        errdefer std.debug.print("step {d}\n", .{step});
        if (step == 1) try t.tmp.dir.createDirPath(io, "new");
        if (step == 2) try t.tmp.dir.createDirPath(io, "new/.cx");
        for ([_][]const u8{ "auth.json", "auth.lock", "config.jsonc", "sessions", "sessions/a/b" }) |name| {
            try expectClosed(t, try std.fs.path.join(a, &.{ other, "new/.cx", name }), if (step == 2 or !std.mem.eql(u8, name, "sessions")) .denied else .failed);
            try expectClosed(t, try std.fs.path.join(a, &.{ t.base, "new/.cx", name }), .denied);
        }
        try expectOpen(t, t.root, "plain.txt");
    }
    try expectOpen(t, try std.fs.path.join(a, &.{ other, "new/.cx" }), "AGENTS.md");
}

test "the files that links in CX_HOME lead to are closed" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const io = std.testing.io;
    try t.tmp.dir.createDirPath(io, "home");
    try t.tmp.dir.createDirPath(io, "big/logs/abcd");
    try t.tmp.dir.writeFile(io, .{ .sub_path = "big/signins", .data = "SECRET-KEY" });
    try t.tmp.dir.writeFile(io, .{ .sub_path = "big/logs/abcd/log.jsonl", .data = "SECRET-PROMPT" });
    try t.tmp.dir.deleteTree(io, "home/sessions");
    try t.tmp.dir.symLink(io, "../big/signins", "home/auth.json", .{});
    try t.tmp.dir.symLink(io, "../big/logs", "home/sessions", .{ .is_directory = true });
    for ([_][]const u8{ "../big/signins", "../home/auth.json", "../big/logs", "../big/logs/abcd/log.jsonl", "../big/logs/new" }) |path| try expectClosed(t, path, .denied);
    try expectSkipped(t, "../big");
    const gl = call(t, "glob", "{\"pattern\":\"**\",\"path\":\"../big\"}");
    try std.testing.expect(std.mem.indexOf(u8, gl.content, "signins") == null and std.mem.indexOf(u8, gl.content, "logs/") == null);
    try expectOpen(t, try std.fs.path.join(t.ctx.arena, &.{ t.base, "big" }), "plain.txt");
}

test "private state made after the guard is recognised" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const io = std.testing.io;
    const a = t.ctx.arena;
    var guard = try Guard.init(a, io, &t.env, &t.mounts);
    const auth = try std.fs.path.join(a, &.{ t.base, "repo/hard" });
    try t.writeProjectFile("hard", "x");
    try std.testing.expect(!try guard.covers(auth));
    for (0..2) |_| {
        // The store is replaced, as a sign-in does it, and has another name in the project.
        try t.tmp.dir.createDirPath(io, "home");
        try t.tmp.dir.writeFile(io, .{ .sub_path = "home/auth.json.tmp", .data = "SECRET-KEY" });
        try t.tmp.dir.rename("home/auth.json.tmp", t.tmp.dir, "home/auth.json", io);
        try t.tmp.dir.deleteFile(io, "repo/hard");
        try t.tmp.dir.hardLink("home/auth.json", t.tmp.dir, "repo/hard", io, .{});
        try std.testing.expect(try guard.covers(auth));
        // Not trusted to the time stamp of CX_HOME alone on systems with a coarse clock.
        try io.sleep(.fromMilliseconds(20), .awake);
    }
    // A walk that began before the sessions were there.
    const walk = @import("search/walk.zig");
    try t.tmp.dir.deleteTree(io, "home");
    try t.tmp.dir.deleteFile(io, "repo/hard");
    for ([_][]const u8{ "first", "home" }) |d| try t.tmp.dir.createDirPath(io, d);
    var w = walk.Walker.init(a, t.gpa, io, t.base, "");
    w.guard = &guard;
    try std.testing.expectEqualStrings("first", (try w.next()).?.rel);
    try t.tmp.dir.createDirPath(io, "repo/linked");
    try plantState(t);
    try t.tmp.dir.hardLink("home/config.jsonc", t.tmp.dir, "repo/linked/hard", io, .{});
    while (try w.next()) |e| {
        errdefer std.debug.print("{s}\n", .{e.rel});
        try std.testing.expect(!std.mem.startsWith(u8, e.rel, "home/") and !std.mem.endsWith(u8, e.rel, "hard"));
    }
    try std.testing.expect(w.skipped_private);
}

test "what was opened is checked, not only its path" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    try plantState(t);
    const io = std.testing.io;
    const a = t.ctx.arena;
    // As if a link to the private file had taken the place of `f` after `resolve`.
    for ([_][]const u8{ "auth.json", "config.jsonc", "sessions/abcd/other/log.jsonl" }) |rel| {
        t.tmp.dir.deleteFile(io, "repo/f") catch {};
        try t.tmp.dir.symLink(io, try std.fs.path.join(a, &.{ "../home", rel }), "repo/f", .{});
        const abs = try std.fs.path.join(a, &.{ t.root, "f" });
        try std.testing.expectError(error.PathDenied, file_tools.open(&t.ctx, abs, "f"));
        try std.testing.expectError(error.PathDenied, file_tools.writeFileAtomic(&t.ctx, abs, "x"));
    }
    // Or a link to CX_HOME that of a folder.
    try t.tmp.dir.symLink(io, "../home", "repo/d", .{ .is_directory = true });
    for ([_][]const u8{ "d/auth.json", "d/auth.lock", "d/sessions/new", "d/auth.json.new" }) |rel| {
        const abs = try std.fs.path.join(a, &.{ t.root, rel });
        try std.testing.expectError(error.PathDenied, file_tools.writeFileAtomic(&t.ctx, abs, "x"));
        if (!std.mem.endsWith(u8, rel, "new")) try std.testing.expectError(error.PathDenied, file_tools.deleteFile(&t.ctx, abs));
    }
    try std.testing.expectEqualStrings("SECRET-KEY", try t.tmp.dir.readFileAlloc(io, "home/auth.json.0123abcd.tmp", a, .limited(64)));
    for ([_][]const u8{ "home/auth.json.new", "home/sessions/new" }) |rel| try std.testing.expectError(error.FileNotFound, t.tmp.dir.access(io, rel, .{}));
}

test "everything is open when no home is known" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    try plantState(t);
    _ = t.env.swapRemove("CX_HOME");
    _ = t.env.swapRemove("HOME");
    try expectOpen(t, t.root, "plain.txt");
    try std.testing.expectEqual(chat.ToolStatus.ok, call(t, "read", "{\"path\":\"../home/auth.lock\"}").status);
}

test "R25: an error of the system is named, and nothing is said about private state" {
    if (std.posix.system.geteuid() == 0) return error.SkipZigTest; // root reads everything
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const io = std.testing.io;
    try t.writeProjectFile("closed/x.txt", "x");
    try t.writeProjectFile("open.txt", "needle\n");
    try t.tmp.dir.symLink(io, "loop", "repo/loop", .{});
    var closed = try t.tmp.dir.openDir(io, "repo/closed", .{ .iterate = true });
    defer closed.close(io);
    try closed.setPermissions(io, .fromMode(0));
    defer closed.setPermissions(io, .fromMode(0o700)) catch {};
    const long: [300]u8 = @splat('a');
    for ([_][2][]const u8{ .{ "closed/x.txt", "AccessDenied" }, .{ "loop", "SymLinkLoop" }, .{ &long, "NameTooLong" } }) |c| {
        const r = call(t, "read", try std.fmt.allocPrint(t.ctx.arena, "{{\"path\":\"{s}\"}}", .{c[0]}));
        errdefer std.debug.print("{s}: {s}\n", .{ c[0], r.content });
        try std.testing.expect(r.status != .ok);
        try std.testing.expect(std.mem.indexOf(u8, r.content, c[1]) != null);
        try std.testing.expect(std.mem.indexOf(u8, r.content, "private state") == null);
    }
    const r = call(t, "grep", "{\"pattern\":\"needle\"}");
    try std.testing.expectEqualStrings("open.txt:1:needle\n", r.content);
}

test "R26: an answer about a mount is kept for the session until `sessions` changes" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const io = std.testing.io;
    const a = t.ctx.arena;
    try plantState(t);
    const sessions = try std.fs.path.join(a, &.{ t.base, "home/sessions" });
    // As if they were mounted.
    const in = (try info(cwd, try std.fs.path.join(a, &.{ sessions, "abcd/other" }), true)).?;
    const out = (try info(cwd, t.root, true)).?;
    for (0..3) |_| {
        var g = try Guard.init(a, io, &t.env, &t.mounts); // one for each call
        const s = (try info(cwd, sessions, true)).?;
        try std.testing.expect(try g.mountedSession(in.id, s));
        try std.testing.expect(!try g.mountedSession(out.id, s));
    }
    try std.testing.expectEqual(@as(usize, 2), t.mounts.walks);
    try t.tmp.dir.createDirPath(io, "home/sessions/new");
    var g = try Guard.init(a, io, &t.env, &t.mounts);
    try std.testing.expect(!try g.mountedSession(out.id, (try info(cwd, sessions, true)).?));
    try std.testing.expectEqual(@as(usize, 3), t.mounts.walks);
}

test "R26: sessions that come and go during the walk do not make it fail" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const io = std.testing.io;
    const a = t.ctx.arena;
    try plantState(t);
    const S = struct {
        fn churn(dir: std.Io.Dir, stop: *std.atomic.Value(bool)) void {
            while (!stop.load(.seq_cst)) for ([_][]const u8{ "home/sessions/k1/s", "home/sessions/k2/s", "home/sessions/k3/s" }) |path| {
                dir.createDirPath(std.testing.io, path) catch {};
                dir.deleteTree(std.testing.io, path[0..16]) catch {};
            };
        }
    };
    var stop: std.atomic.Value(bool) = .init(false);
    var fut = try io.concurrent(S.churn, .{ t.tmp.dir, &stop });
    defer {
        stop.store(true, .seq_cst);
        fut.await(io);
    }
    const sessions = (try info(cwd, try std.fs.path.join(a, &.{ t.base, "home/sessions" }), true)).?.id;
    const out = (try info(cwd, t.root, true)).?.id;
    for (0..500) |_| {
        var g = try Guard.init(a, io, &t.env, &t.mounts);
        try std.testing.expect(!try g.inSessions(out, sessions));
    }
}

test "R26: with the project mounted apart from CX_HOME, only the first read walks the sessions" {
    if (!is_linux) return error.SkipZigTest;
    const t = try TestEnv.init(32768);
    defer t.deinit();
    try plantState(t);
    try t.writeProjectFile("seen.txt", "x\n");
    const other = aliasOf(t, .bind, t.root) catch return error.SkipZigTest;
    defer unbind(t, .bind, other);
    const args = try std.fmt.allocPrint(t.ctx.arena, "{{\"path\":\"{s}/seen.txt\"}}", .{other});
    try std.testing.expectEqual(chat.ToolStatus.ok, call(t, "read", args).status);
    const first = t.mounts.walks;
    try std.testing.expect(first > 0);
    for (0..3) |_| try std.testing.expectEqual(chat.ToolStatus.ok, call(t, "read", args).status);
    try std.testing.expectEqual(first, t.mounts.walks);
}

test "realPath: null only when the system does not let it be followed" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const io = std.testing.io;
    const a = t.ctx.arena;
    try t.writeProjectFile("a/x", "");
    try t.tmp.dir.symLink(io, "a", "repo/b", .{});
    try t.tmp.dir.symLink(io, "a/new", "repo/c", .{});
    try t.tmp.dir.symLink(io, "loop", "repo/loop", .{});
    for ([_][2][]const u8{ .{ "b/x", "a/x" }, .{ "b/y/z", "a/y/z" }, .{ "c", "a/new" }, .{ "a/x/y", "a/x/y" } }) |c|
        try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ t.root, c[1] }), (try realPath(a, io, try std.fs.path.join(a, &.{ t.root, c[0] }))).?);
    try std.testing.expectEqual(null, try realPath(a, io, try std.fs.path.join(a, &.{ t.root, "loop/x" })));
}

test "R27: an opened file is judged by what it is, not by its name" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    try plantState(t);
    const io = std.testing.io;
    const a = t.ctx.arena;
    try t.tmp.dir.hardLink("home/auth.json", t.tmp.dir, "repo/h", io, .{});
    for ([_][]const u8{ "repo/h", "home/auth.json" }) |rel| {
        const abs = try std.fs.path.join(a, &.{ t.base, rel });
        var guard = try Guard.init(a, io, &t.env, t.ctx.mounts);
        {
            const file = try std.Io.Dir.openFileAbsolute(io, abs, .{});
            defer file.close(io);
            try std.testing.expectError(error.PrivateState, guard.checkOpened(file));
        }
        // As `grep` reads a file that it found.
        try std.testing.expectError(error.PrivateState, @import("search/walk.zig").readFileNoFollow(io, abs, a, 1 << 20, &guard));
    }
}

test "R27: a cancel that meets a check is passed on" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    try plantState(t);
    try t.writeProjectFile("f", "x");
    const S = struct {
        fn opened(guard: *Guard, file: std.Io.File) anyerror!void {
            return guard.checkOpened(file);
        }
        fn path(arena: std.mem.Allocator, abs: []const u8) anyerror!void {
            _ = try realPath(arena, std.testing.io, abs);
        }
    };
    const file = try t.tmp.dir.openFile(t.ctx.io, "repo/f", .{});
    defer file.close(t.ctx.io);
    var guard = try Guard.init(t.ctx.arena, t.ctx.io, &t.env, t.ctx.mounts);
    try std.testing.expectError(error.Canceled, registry.runCanceled(S.opened, .{ &guard, file }));
    try std.testing.expectError(error.Canceled, registry.runCanceled(S.path, .{ t.ctx.arena, "/nowhere/at/all" }));
}

const own_folder = "cx cannot check its own folder (AccessDenied)";

/// Takes the rights `mode` leaves out from the folder `rel`. Skips the test for a user whom that does not stop.
fn close(t: *TestEnv, rel: []const u8, mode: std.posix.mode_t) !void {
    const io = std.testing.io;
    try t.tmp.dir.setFilePermissions(io, rel, .fromMode(mode), .{});
    var dir = t.tmp.dir.openDir(io, rel, .{ .iterate = true }) catch return;
    dir.close(io);
    reopen(t, rel);
    return error.SkipZigTest;
}

fn reopen(t: *TestEnv, rel: []const u8) void {
    t.tmp.dir.setFilePermissions(std.testing.io, rel, .fromMode(0o700), .{}) catch {};
}

/// Refused, with the reason and no path.
fn expectOwnFolder(t: *TestEnv, r: chat.ToolResult) !void {
    errdefer std.debug.print("{s} {t}: {s}\n", .{ r.name, r.status, r.content });
    try std.testing.expectEqual(chat.ToolStatus.denied, r.status);
    try std.testing.expect(std.mem.indexOf(u8, r.content, own_folder) != null);
    for ([_][]const u8{ t.base, "open.txt", "private state" }) |s| try std.testing.expect(std.mem.indexOf(u8, r.content, s) == null);
}

test "R25: a CX_HOME that cannot be listed is named as the reason, and nothing is let through" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const io = std.testing.io;
    try plantState(t);
    try t.writeProjectFile("open.txt", "needle\n");
    try t.tmp.dir.hardLink("home/auth.json", t.tmp.dir, "repo/hard", io, .{});
    try close(t, "home", 0o300);
    defer reopen(t, "home");
    for ([_][2][]const u8{
        .{ "read", "{\"path\":\"open.txt\"}" },
        .{ "write", "{\"path\":\"open.txt\",\"content\":\"x\"}" },
        .{ "edit", "{\"path\":\"open.txt\",\"old_string\":\"needle\",\"new_string\":\"x\"}" },
        .{ "apply_patch", "{\"patch\":\"*** Begin Patch\\n*** Delete File: open.txt\\n*** End Patch\"}" },
        .{ "grep", "{\"pattern\":\"needle\"}" },
        .{ "grep", "{\"pattern\":\"needle\",\"path\":\"open.txt\"}" },
        .{ "glob", "{\"pattern\":\"**\"}" },
    }) |c| try expectOwnFolder(t, call(t, c[0], c[1]));
    try std.testing.expectEqualStrings("needle\n", try t.readProjectFile("open.txt"));
    // The same guard does not take a list that failed for an empty one.
    var guard = try Guard.init(t.ctx.arena, io, &t.env, &t.mounts);
    for (0..2) |_| try std.testing.expectError(error.OwnFolder, guard.covers(try std.fs.path.join(t.ctx.arena, &.{ t.root, "hard" })));
}

test "R25: a search that can no longer check CX_HOME says that something was left out" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const io = std.testing.io;
    try plantState(t);
    for ([_][]const u8{ "a/x", "b/x" }) |f| try t.writeProjectFile(f, "");
    try t.tmp.dir.createDirPath(io, "repo/c");
    for ([_][]const u8{ "repo/c/hard", "repo/c/twin" }) |to| try t.tmp.dir.hardLink("home/auth.json", t.tmp.dir, to, io, .{});
    const c = try t.tmp.dir.openDir(io, "repo/c", .{ .iterate = true });
    defer c.close(io);
    var g = try Guard.init(t.ctx.arena, io, &t.env, &t.mounts);
    const in = try g.folder(c);
    const walk = @import("search/walk.zig");
    var guard = try Guard.init(t.ctx.arena, io, &t.env, &t.mounts);
    var w = walk.Walker.init(t.ctx.arena, t.gpa, io, t.root, "");
    w.guard = &guard;
    try std.testing.expectEqualStrings("a", (try w.next()).?.rel);
    try t.tmp.dir.writeFile(io, .{ .sub_path = "home/new", .data = "" }); // so that it is listed again
    try close(t, "home", 0o300);
    defer reopen(t, "home");
    while (try w.next()) |e| try std.testing.expectEqualStrings("a/x", e.rel);
    try std.testing.expect(w.skipped_unknown);
    // In the middle of a folder: the first failure leaves nothing known of the next name.
    var it = c.iterate();
    while (try it.next(io)) |e| try std.testing.expectError(error.OwnFolder, g.hides(c, in, e, true));
}

test "R25: a session that cannot be looked into is named as the reason" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    try plantState(t);
    try close(t, "home/sessions/abcd", 0);
    defer reopen(t, "home/sessions/abcd");
    var g = try Guard.init(t.ctx.arena, std.testing.io, &t.env, &t.mounts);
    // As if the project were mounted.
    try std.testing.expectError(error.OwnFolder, g.mountedSession((try info(cwd, t.root, true)).?.id, (try info(cwd, g.sessions, true)).?));
}

test "R25: the same with the project, or a folder in it, mounted apart from CX_HOME" {
    if (!is_linux) return error.SkipZigTest;
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const a = t.ctx.arena;
    try plantState(t);
    try t.writeProjectFile("open.txt", "needle\n");
    try t.writeProjectFile("sub/in.txt", "needle\n");
    try close(t, "home/sessions/abcd", 0);
    defer reopen(t, "home/sessions/abcd");
    const other = try aliasOf(t, .bind, try std.fs.path.join(a, &.{ t.root, "sub" }));
    defer unbind(t, .bind, other);
    for ([_][2][]const u8{ .{ "read", "" }, .{ "write", ",\"content\":\"x\"" }, .{ "grep", ",\"pattern\":\"needle\"" } }) |c|
        try expectOwnFolder(t, call(t, c[0], try std.fmt.allocPrint(a, "{{\"path\":\"{s}/in.txt\"{s}}}", .{ other, c[1] })));
    // Below the folder that is searched.
    const at = try std.fs.path.join(a, &.{ t.root, "mounted" });
    try t.tmp.dir.createDirPath(std.testing.io, "repo/mounted");
    const m = try std.process.run(a, std.testing.io, .{ .argv = &.{ "mount", "--bind", other, at } });
    try std.testing.expect(m.term == .exited and m.term.exited == 0);
    defer unbind(t, .bind, at);
    const g = call(t, "grep", "{\"pattern\":\"needle\"}");
    errdefer std.debug.print("{s}\n", .{g.content});
    try std.testing.expectEqual(chat.ToolStatus.ok, g.status);
    try std.testing.expect(std.mem.indexOf(u8, g.content, "open.txt:1:needle\n") != null and std.mem.indexOf(u8, g.content, "sub/in.txt:1:needle\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, g.content, "mounted/") == null and std.mem.indexOf(u8, g.content, "[skipped what could not be checked]\n") != null);
}

test "R26: the flag of a list ends the walk over the sessions, and no answer is kept" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    try plantState(t);
    var g = try Guard.init(t.ctx.arena, std.testing.io, &t.env, &t.mounts);
    const out = (try info(cwd, t.root, true)).?.id; // as if it were mounted
    const sessions = (try info(cwd, g.sessions, true)).?;
    var cancel: std.atomic.Value(bool) = .init(true);
    g.cancel = &cancel;
    try std.testing.expectError(error.Cancelled, g.mountedSession(out, sessions));
    try std.testing.expectEqual(@as(usize, 0), t.mounts.len);
    cancel.store(false, .release);
    try std.testing.expect(!try g.mountedSession(out, sessions));
}

test "R26: with the project mounted apart from CX_HOME, only the first list walks the sessions" {
    if (!is_linux) return error.SkipZigTest;
    const t = try TestEnv.init(32768);
    defer t.deinit();
    try plantState(t);
    try t.writeProjectFile("seen.txt", "x\n");
    const other = try aliasOf(t, .bind, t.root);
    defer unbind(t, .bind, other);
    const cancel: std.atomic.Value(bool) = .init(false);
    for (0..3) |_| {
        const files = try @import("file_list.zig").projectFiles(t.ctx.arena, t.gpa, std.testing.io, &t.env, other, other, &t.mounts, &cancel);
        try std.testing.expectEqual(@as(usize, 1), files.len);
        try std.testing.expectEqual(@as(usize, 1), t.mounts.walks);
    }
}
