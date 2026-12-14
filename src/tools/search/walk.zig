//! Depth-first directory walker for `glob` and `grep`. It honors `.gitignore` files (and
//! `<root>/.git/info/exclude`) the way git does: lists load as the walk descends, deeper
//! lists win, and an excluded directory is never entered. `.git` is always skipped.
//!
//! Safety: symlinks are never followed (a symlinked file or directory is skipped), so the
//! walk cannot leave `root_abs/sub` or loop. Unreadable directories and `.gitignore` files
//! are skipped, not fatal. Each directory is listed in full and closed before its children
//! are visited, so a deep tree holds no open descriptors. At most `max_entries` names are
//! read; after that the walk ends with `truncated = true`. With a `guard`, entries that
//! are cx's private state are skipped (and never entered) and `skipped_private` is set.
const std = @import("std");
const ignore = @import("ignore.zig");
const regular_file = @import("../../shared/shared.zig").regular_file;
const state_guard = @import("../state_guard.zig");

/// Most directory entries read in one walk.
pub const max_entries: usize = 200_000;
/// Most ignore patterns loaded in one walk (an entry may be checked against every live one
/// but plain names, which are looked up); further `.gitignore` files are not loaded and
/// `ignore_truncated` is set.
pub const max_ignore_patterns: usize = 10_000;
/// Ignore-matching work one walk may spend (`ignore.decideCounted` units, each O(1)).
/// Measured worst case ~3.8 ns per unit (ReleaseSmall, Apple M-series, class-heavy
/// patterns; literal comparisons cost less), so ~2 s; a mixed 200-pattern `.gitignore` costs
/// about 430 units per entry, so `max_entries` of them use about a sixth. The check runs
/// inside matching, so a single hostile entry stops within a few units of the limit. When it
/// runs out the walk ends with `truncated` and `ignore_limit` set.
pub const max_ignore_work: u64 = 1 << 29;
/// Largest `.gitignore` read, as in fx.
pub const max_ignore_file_bytes = ignore.max_pattern_file_bytes;

pub const Kind = enum { file, dir };

/// `rel` is relative to `root_abs` (no leading or trailing slash). Both slices stay valid
/// only until the next call to `next`.
pub const Entry = struct { rel: []const u8, abs: []const u8, kind: Kind };

/// `private`: `guard` hides it.
const Child = struct { name: []const u8, kind: Kind, private: bool };

const Frame = struct {
    dir_rel: []const u8,
    children: []const Child,
    index: usize = 0,
    /// Live ignore lists when this directory was entered; restored when it is left.
    ignore_len: usize,
};

pub const Walker = struct {
    arena: std.mem.Allocator,
    /// Temporary buffers (`.gitignore` contents), freed before `next` returns.
    gpa: std.mem.Allocator,
    io: std.Io,
    root_abs: []const u8,
    sub: []const u8,
    /// Checked before each entry; when set, `next` returns null and `cancelled` is set.
    cancel: ?*const std.atomic.Value(bool) = null,
    /// Lowered by tests.
    max_entries: usize = max_entries,
    max_ignore_work: u64 = max_ignore_work,
    ignore_work: u64 = 0,
    /// The walk stopped because `max_ignore_work` ran out.
    ignore_limit: bool = false,
    /// Skips cx's private state; see `state_guard`.
    guard: ?*state_guard.Guard = null,
    /// An entry was skipped because `guard` hides it.
    skipped_private: bool = false,
    /// An entry was skipped because `guard` could not tell whether it is private.
    skipped_unknown: bool = false,

    stack: std.ArrayList(Frame) = .empty,
    lists: std.ArrayList(*const ignore.PatternList) = .empty,
    rel_buf: std.ArrayList(u8) = .empty,
    abs_buf: std.ArrayList(u8) = .empty,
    started: bool = false,
    listed: usize = 0,
    patterns_loaded: usize = 0,
    truncated: bool = false,
    cancelled: bool = false,
    ignore_truncated: bool = false,

    /// Walks `root_abs/sub` (`sub` relative, "" for the root itself, no `..`). Ignore files
    /// in `root_abs` and in each directory between it and `sub` apply. Lasting memory
    /// comes from `arena`; `gpa` holds only short-lived buffers.
    pub fn init(arena: std.mem.Allocator, gpa: std.mem.Allocator, io: std.Io, root_abs: []const u8, sub: []const u8) Walker {
        return .{ .arena = arena, .gpa = gpa, .io = io, .root_abs = root_abs, .sub = std.mem.trim(u8, sub, "/") };
    }

    /// The next file or directory below `sub`, or null at the end, after `max_entries`
    /// names, or on cancel.
    pub fn next(self: *Walker) !?Entry {
        if (!self.started) try self.start();
        while (self.stack.items.len > 0) {
            if (self.cancel) |c| if (c.load(.monotonic)) {
                self.cancelled = true;
                self.stack.clearRetainingCapacity();
                return null;
            };
            const top = &self.stack.items[self.stack.items.len - 1];
            if (top.index == top.children.len) {
                self.lists.shrinkRetainingCapacity(top.ignore_len);
                _ = self.stack.pop();
                continue;
            }
            const child = top.children[top.index];
            top.index += 1;
            const dir_rel = top.dir_rel;

            self.rel_buf.clearRetainingCapacity();
            if (dir_rel.len > 0) {
                try self.rel_buf.appendSlice(self.arena, dir_rel);
                try self.rel_buf.append(self.arena, '/');
            }
            try self.rel_buf.appendSlice(self.arena, child.name);
            const rel = self.rel_buf.items;
            const decision = ignore.decideCounted(self.lists.items, rel, child.kind == .dir, false, &self.ignore_work, self.max_ignore_work) orelse {
                self.ignore_limit = true;
                self.truncated = true;
                self.stack.clearRetainingCapacity();
                return null;
            };
            if (decision == .excluded) continue;
            if (self.root_abs.len + 1 + rel.len > std.Io.Dir.max_path_bytes) continue;
            if (child.private) {
                self.skipped_private = true;
                continue;
            }
            if (child.kind == .dir) {
                const owned = try self.arena.dupe(u8, rel);
                if (!try self.enterDir(owned)) continue;
                // `enterDir` reuses `abs_buf`, so the path is built after it.
                return .{ .rel = owned, .abs = try self.absOf(owned), .kind = .dir };
            }
            return .{ .rel = rel, .abs = try self.absOf(rel), .kind = .file };
        }
        return null;
    }

    fn start(self: *Walker) !void {
        self.started = true;
        try self.loadIgnore(".git/info/exclude", "");
        // Lists run from lowest to highest precedence: info/exclude, then the root and each
        // directory down to `sub` (whose own list `enterDir` loads).
        if (self.sub.len > 0) {
            try self.loadDirIgnore("");
            var i: usize = 0;
            while (std.mem.indexOfScalarPos(u8, self.sub, i, '/')) |slash| : (i = slash + 1) {
                try self.loadDirIgnore(self.sub[0..slash]);
            }
        }
        // `decide` is used per entry rather than `isPathExcluded`: excluded directories are
        // never entered, so it gives the same answer, and an explicitly requested `sub` is
        // still searched when an ancestor rule excludes it.
        _ = try self.enterDir(try self.arena.dupe(u8, self.sub));
    }

    fn absOf(self: *Walker, rel: []const u8) ![]const u8 {
        self.abs_buf.clearRetainingCapacity();
        try self.abs_buf.appendSlice(self.arena, self.root_abs);
        if (rel.len > 0) {
            if (self.root_abs.len == 0 or self.root_abs[self.root_abs.len - 1] != '/') try self.abs_buf.append(self.arena, '/');
            try self.abs_buf.appendSlice(self.arena, rel);
        }
        return self.abs_buf.items;
    }

    /// Loads `<dir_rel>/.gitignore`, if any.
    fn loadDirIgnore(self: *Walker, dir_rel: []const u8) !void {
        const path = if (dir_rel.len == 0) ".gitignore" else try std.fmt.allocPrint(self.arena, "{s}/.gitignore", .{dir_rel});
        const base = if (dir_rel.len == 0) "" else try std.fmt.allocPrint(self.arena, "{s}/", .{dir_rel});
        try self.loadIgnore(path, base);
    }

    fn loadIgnore(self: *Walker, rel_path: []const u8, base: []const u8) !void {
        if (self.patterns_loaded >= max_ignore_patterns) {
            self.ignore_truncated = true;
            return;
        }
        const abs = try self.arena.dupe(u8, try self.absOf(rel_path));
        const contents = (readFileNoFollow(self.io, abs, self.gpa, max_ignore_file_bytes, self.guard) catch |e| switch (e) {
            error.OutOfMemory, error.Canceled => return e,
            else => return,
        }) orelse return;
        defer self.gpa.free(contents);
        const list = try self.arena.create(ignore.PatternList);
        list.* = try ignore.PatternList.parseCapped(self.arena, base, contents, max_ignore_patterns - self.patterns_loaded);
        if (list.truncated) self.ignore_truncated = true;
        self.patterns_loaded += list.patterns.len;
        try self.lists.append(self.arena, list);
    }

    /// Lists `dir_rel` (sorted by name), loads its `.gitignore`, and pushes a frame. An
    /// unreadable directory gets an empty frame. False, and no frame, for a private one.
    fn enterDir(self: *Walker, dir_rel: []const u8) !bool {
        const ignore_len = self.lists.items.len;
        try self.loadDirIgnore(dir_rel);
        var children: std.ArrayList(Child) = .empty;
        list: {
            const abs = try self.absOf(dir_rel);
            // The starting directory was named by the caller and may be a symlink; below it
            // nothing is followed.
            const is_start = std.mem.eql(u8, dir_rel, self.sub);
            var dir = std.Io.Dir.cwd().openDir(self.io, abs, .{ .iterate = true, .follow_symlinks = is_start }) catch |e| switch (e) {
                error.Canceled => return error.Canceled,
                else => break :list,
            };
            defer dir.close(self.io);
            const in = if (self.guard) |g| g.folder(dir) catch |e| switch (e) {
                error.OutOfMemory, error.Canceled, error.Cancelled => return e,
                error.Undecided, error.OwnFolder => {
                    self.skipped_unknown = true;
                    self.lists.shrinkRetainingCapacity(ignore_len);
                    return false;
                },
                else => break :list, // unreadable
            } else state_guard.Folder{};
            if (in.private) {
                self.skipped_private = true;
                self.lists.shrinkRetainingCapacity(ignore_len);
                return false;
            }
            var it = dir.iterate();
            while (true) {
                const e = (it.next(self.io) catch |err| switch (err) {
                    error.Canceled => return error.Canceled,
                    else => break,
                }) orelse break;
                if (std.mem.eql(u8, e.name, ".git")) continue;
                if (self.listed >= self.max_entries) {
                    self.truncated = true;
                    break;
                }
                self.listed += 1;
                const kind: Kind = switch (e.kind) {
                    .file => .file,
                    .directory => .dir,
                    .unknown => switch ((dir.statFile(self.io, e.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                        error.Canceled => return error.Canceled,
                        else => continue,
                    }).kind) {
                        .file => .file,
                        .directory => .dir,
                        else => continue,
                    },
                    else => continue, // symlinks, devices, pipes, sockets
                };
                const private = if (self.guard) |g| g.hides(dir, in, e, kind == .file) catch |err| switch (err) {
                    error.OutOfMemory, error.Canceled, error.Cancelled => return err,
                    error.Undecided, error.OwnFolder => {
                        self.skipped_unknown = true;
                        continue;
                    },
                    else => continue, // unreadable
                } else false;
                try children.append(self.arena, .{ .name = try self.arena.dupe(u8, e.name), .kind = kind, .private = private });
            }
        }
        std.mem.sort(Child, children.items, {}, struct {
            fn lt(_: void, a: Child, b: Child) bool {
                return std.mem.lessThan(u8, a.name, b.name);
            }
        }.lt);
        try self.stack.append(self.arena, .{ .dir_rel = dir_rel, .children = children.items, .ignore_len = ignore_len });
        return true;
    }
};

/// Reads a regular file without following a symlink at `abs`. Returns null if the file is
/// larger than `max_bytes`; the caller frees the result with `gpa`. `guard` checks the opened file.
pub fn readFileNoFollow(io: std.Io, abs: []const u8, gpa: std.mem.Allocator, max_bytes: usize, guard: ?*state_guard.Guard) !?[]u8 {
    var file = try regular_file.open(io, abs, .{ .follow_symlinks = false });
    defer file.close(io);
    return readOpenFile(io, file, gpa, max_bytes, guard);
}

/// `readFileNoFollow` for a file that `regular_file.open` opened.
pub fn readOpenFile(io: std.Io, file: std.Io.File, gpa: std.mem.Allocator, max_bytes: usize, guard: ?*state_guard.Guard) !?[]u8 {
    if (guard) |g| try g.checkOpened(file);
    const st = try file.stat(io);
    if (st.size > max_bytes) return null;
    var reader = file.reader(io, &.{});
    return reader.interface.allocRemaining(gpa, .limited(max_bytes + 1)) catch |e| switch (e) {
        error.StreamTooLong => null, // grew since the stat
        error.ReadFailed => reader.err.?,
        error.OutOfMemory => error.OutOfMemory,
    };
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

/// Every `rel` the walk yields, as "f:path" / "d:path", joined by spaces.
fn collect(arena: std.mem.Allocator, w: *Walker) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    while (try w.next()) |e| {
        try testing.expect(std.mem.startsWith(u8, e.abs, w.root_abs) and std.mem.endsWith(u8, e.abs, e.rel));
        try testing.expectEqual(w.root_abs.len + 1 + e.rel.len, e.abs.len);
        if (out.items.len > 0) try out.append(arena, ' ');
        try out.print(arena, "{s}:{s}", .{ if (e.kind == .file) "f" else "d", e.rel });
    }
    return out.items;
}

const Tree = struct {
    tmp: testing.TmpDir,
    root: []u8,
    arena: std.heap.ArenaAllocator,

    fn init(files: []const [2][]const u8) !Tree {
        const io = testing.io;
        var t: Tree = .{ .tmp = testing.tmpDir(.{}), .root = undefined, .arena = .init(testing.allocator) };
        errdefer t.tmp.cleanup();
        for (files) |f| {
            if (std.fs.path.dirname(f[0])) |d| try t.tmp.dir.createDirPath(io, d);
            try t.tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
        }
        t.root = try t.tmp.dir.realPathFileAlloc(io, ".", t.arena.allocator());
        return t;
    }

    fn deinit(t: *Tree) void {
        t.arena.deinit();
        t.tmp.cleanup();
    }

    fn walk(t: *Tree, sub: []const u8) !Walker {
        return Walker.init(t.arena.allocator(), testing.allocator, testing.io, t.root, sub);
    }
};

test "walker yields sorted entries, skips .git, and applies nested .gitignore and info/exclude" {
    var t = try Tree.init(&.{
        .{ ".git/info/exclude", "secret.txt\n" },
        .{ ".git/HEAD", "x" },
        .{ ".gitignore", "*.log\nout/\n" },
        .{ "a.txt", "" },
        .{ "b.log", "" },
        .{ "secret.txt", "" },
        .{ "out/o.txt", "" },
        .{ "src/.gitignore", "gen.zig\n!keep.log\n" },
        .{ "src/gen.zig", "" },
        .{ "src/keep.log", "" },
        .{ "src/main.zig", "" },
    });
    defer t.deinit();
    var w = try t.walk("");
    try testing.expectEqualStrings(
        "f:.gitignore f:a.txt d:src f:src/.gitignore f:src/keep.log f:src/main.zig",
        try collect(t.arena.allocator(), &w),
    );
    try testing.expect(!w.truncated);
}

test "walker starting below the root applies ancestor .gitignore files" {
    var t = try Tree.init(&.{
        .{ ".gitignore", "*.tmp\n" },
        .{ "a/.gitignore", "skip/\n" },
        .{ "a/b/x.tmp", "" },
        .{ "a/b/y.zig", "" },
        .{ "a/b/skip/z.zig", "" },
    });
    defer t.deinit();
    var w = try t.walk("a/b");
    try testing.expectEqualStrings("f:a/b/y.zig", try collect(t.arena.allocator(), &w));
}

test "walker never follows symlinks, so it cannot leave the tree or loop" {
    var t = try Tree.init(&.{ .{ "in/a.txt", "" }, .{ "outside/secret.txt", "" } });
    defer t.deinit();
    const io = testing.io;
    try t.tmp.dir.symLink(io, "../outside", "in/escape", .{ .is_directory = true });
    try t.tmp.dir.symLink(io, "../outside/secret.txt", "in/link.txt", .{});
    try t.tmp.dir.symLink(io, ".", "in/loop", .{ .is_directory = true });
    var w = try t.walk("in");
    try testing.expectEqualStrings("f:in/a.txt", try collect(t.arena.allocator(), &w));
    const abs = try std.fs.path.join(t.arena.allocator(), &.{ t.root, "in/link.txt" });
    try testing.expectError(error.SymLinkLoop, readFileNoFollow(io, abs, testing.allocator, 100, null));
}

test "walker skips unreadable directories" {
    var t = try Tree.init(&.{ .{ "locked/x.txt", "" }, .{ "open/y.txt", "" } });
    defer t.deinit();
    const io = testing.io;
    try t.tmp.dir.setFilePermissions(io, "locked", .fromMode(0), .{});
    defer t.tmp.dir.setFilePermissions(io, "locked", .fromMode(0o755), .{}) catch {};
    var w = try t.walk("");
    const got = try collect(t.arena.allocator(), &w);
    // Root may read through mode 0; everyone else must see the directory but not its file.
    try testing.expect(std.mem.indexOf(u8, got, "d:locked") != null);
    try testing.expect(std.mem.indexOf(u8, got, "f:open/y.txt") != null);
}

test "walker stops at max_entries and on cancel" {
    var t = try Tree.init(&.{ .{ "a", "" }, .{ "b", "" }, .{ "c", "" }, .{ "d/e", "" } });
    defer t.deinit();
    var w = try t.walk("");
    w.max_entries = 2;
    // Which two names are read first depends on the filesystem's listing order.
    const got = try collect(t.arena.allocator(), &w);
    try testing.expectEqual(@as(usize, 1), std.mem.countScalar(u8, got, ' '));
    try testing.expect(w.truncated);

    var cancel = std.atomic.Value(bool).init(false);
    var w2 = try t.walk("");
    w2.cancel = &cancel;
    try testing.expectEqualStrings("a", (try w2.next()).?.rel);
    cancel.store(true, .monotonic);
    try testing.expectEqual(@as(?Entry, null), try w2.next());
    try testing.expect(w2.cancelled);
}

test "readFileNoFollow returns null for files over the limit" {
    var t = try Tree.init(&.{.{ "big", "0123456789" }});
    defer t.deinit();
    const abs = try std.fs.path.join(t.arena.allocator(), &.{ t.root, "big" });
    try testing.expectEqual(@as(?[]u8, null), try readFileNoFollow(testing.io, abs, testing.allocator, 9, null));
    const got = (try readFileNoFollow(testing.io, abs, testing.allocator, 10, null)).?;
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("0123456789", got);
}

test "walker stops with ignore_limit when hostile .gitignore patterns exhaust the matching budget" {
    // Each pattern backtracks until wildmatch's per-match step limit; together they would
    // cost seconds per entry without the shared budget.
    const line = "a/**/**/**/**/**/**/**/**/**/**/**/**/**/**/**/[c]\n";
    var contents: std.ArrayList(u8) = .empty;
    defer contents.deinit(testing.allocator);
    for (0..2000) |_| try contents.appendSlice(testing.allocator, line);
    var t = try Tree.init(&.{.{ "a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/a/x", "" }});
    defer t.deinit();
    try t.tmp.dir.writeFile(testing.io, .{ .sub_path = ".gitignore", .data = contents.items });
    var w = try t.walk("");
    w.max_ignore_work = 5_000_000;
    _ = try collect(t.arena.allocator(), &w);
    try testing.expect(w.ignore_limit and w.truncated);
    // Stops mid-entry, within one wildmatch scan of the limit, not after a whole entry
    // (which costs ~20x this budget here).
    try testing.expect(w.ignore_work > w.max_ignore_work);
    try testing.expect(w.ignore_work < w.max_ignore_work + 1000);
}

test "a cancel that meets an ignore file ends the walk" {
    var t = try Tree.init(&.{.{ "a.txt", "" }});
    defer t.deinit();
    const S = struct {
        fn go(tree: *Tree) anyerror!void {
            var w = Walker.init(tree.arena.allocator(), testing.allocator, testing.io, tree.root, "");
            _ = try collect(tree.arena.allocator(), &w);
        }
    };
    try testing.expectError(error.Canceled, @import("../registry.zig").runCanceled(S.go, .{&t}));
}
