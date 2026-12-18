//! M3b R32: the worktree of a `task` call. `start` makes it before the child's session, on the
//! parent's task in call order, so no two calls race for a name. `reopen` finds a resumed task's.
//! `end` looks at it after the child and removes it when the child left nothing there. `drop`
//! removes the one of a call that never ran.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const permissions = @import("../permissions/permissions.zig");
const tools = @import("../tools/tools.zig");
const vcs = @import("../vcs/vcs.zig");

pub const needs_repo_text = "worktree: true needs a git repository";
pub const cancelled_text = "the task was cancelled before it started";
/// R35: the most changed files in a result.
pub const max_files = 50;

/// A task's worktree. Its strings live as long as the runner.
pub const Tree = struct {
    name: []const u8,
    path: []const u8,
    /// The folder cx runs in had changes when the worktree was made (a new task only).
    dirty_source: bool = false,
    /// The child's project: the worktree.
    places: permissions.patterns.Places,
    /// Hidden from git's failure texts: the parent's and the child's provider secrets.
    secrets: []const []const u8,
};

pub const Started = union(enum) { tree: Tree, refused: []const u8 };

/// What git needs of the parent turn.
pub const Env = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    /// The parent's cancel: it stops making a worktree, never removing one (`end`, `drop`).
    cancel: *const std.atomic.Value(bool),
    /// The parent's project root: the folder cx runs in.
    root: []const u8,

    fn git(e: Env, secrets: []const []const u8, cancel: ?*const std.atomic.Value(bool)) vcs.Git {
        return .{ .gpa = e.gpa, .io = e.io, .env = e.env, .safe = tools.git_files.checkAt, .cancel = cancel, .secrets = secrets };
    }
};

/// R28, R29: a new worktree named after `description`. `ra` holds the tree, `a` a refusal's text.
pub fn start(e: Env, ra: std.mem.Allocator, a: std.mem.Allocator, description: []const u8, secrets: []const []const u8) error{OutOfMemory}!Started {
    var git = e.git(secrets, e.cancel);
    var w = vcs.Worktrees.open(a, &git, e.root) catch |err| return refusal(e, &git, err);
    const made = w.create(description) catch |err| return refusal(e, &git, err);
    const places = tools.targets.places(ra, e.io, e.env, made.path) catch |err| {
        // The new worktree goes again. A cancel that `std.Io` delivered, here or during the
        // removal, is put back once.
        const cancelled = if (w.remove(made.name, true)) |_| false else |x| x == error.Canceled;
        if (err == error.Canceled or cancelled) {
            e.io.recancel();
            return .{ .refused = cancelled_text };
        }
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .refused = try std.fmt.allocPrint(a, "the worktree {s} cannot be looked at: {t}", .{ made.path, err }) };
    };
    return .{ .tree = .{
        .name = try ra.dupe(u8, made.name),
        .path = try ra.dupe(u8, made.path),
        .dirty_source = made.dirty_source,
        .places = places,
        .secrets = secrets,
    } };
}

/// R32: a resumed task's recorded worktree, while its folder and branch are there.
pub fn reopen(e: Env, ra: std.mem.Allocator, a: std.mem.Allocator, id: []const u8, name: []const u8, path: []const u8, secrets: []const []const u8) error{OutOfMemory}!Started {
    const removed: Started = .{ .refused = try std.fmt.allocPrint(a, "the worktree of task {s} was removed; start a new task", .{id}) };
    var git = e.git(secrets, e.cancel);
    var w = vcs.Worktrees.open(a, &git, e.root) catch |err| return if (err == error.NotARepository) removed else refusal(e, &git, err);
    const l = (w.find(name) catch |err| return refusal(e, &git, err)) orelse return removed;
    if (l.state == .missing or !std.mem.eql(u8, l.path, path)) return removed;
    const places = tools.targets.places(ra, e.io, e.env, path) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (err == error.Canceled) {
            e.io.recancel();
            return .{ .refused = cancelled_text };
        }
        return .{ .refused = try std.fmt.allocPrint(a, "the worktree {s} cannot be looked at: {t}", .{ path, err }) };
    };
    return .{ .tree = .{ .name = try ra.dupe(u8, name), .path = try ra.dupe(u8, path), .places = places, .secrets = secrets } };
}

/// R32: the result's lines about the worktree, after the child. One without changes and new
/// commits is removed with its branch; otherwise it stays and the lines say what is in it. In `a`.
pub fn end(e: Env, a: std.mem.Allocator, t: Tree) error{ OutOfMemory, Canceled }![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (t.dirty_source) try out.print(a, "warning: the task started from the last commit; the uncommitted changes of {s} are not in its worktree\n", .{e.root});
    // Not stopped by the parent's cancel: a cancelled child's empty worktree goes too.
    var git = e.git(t.secrets, null);
    const kept = keep(a, &git, e.root, t.name) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |x| return x,
        error.Failed, error.NotARepository => {
            try out.print(a, "worktree: {s} (not removed: {s})\n", .{ t.path, git.why });
            return out.items;
        },
    };
    const ch = kept orelse return out.items;
    try out.print(a, "worktree: {s}\nbranch: cx/{s}\ncommits: {d}\nchanged files:\n", .{ t.path, t.name, ch.commits });
    for (ch.files[0..@min(ch.files.len, max_files)]) |f| try out.print(a, "  {s}\n", .{try shared.sanitize.line(a, f)});
    if (ch.files.len > max_files) try out.print(a, "  … {d} more\n", .{ch.files.len - max_files});
    return out.items;
}

/// The worktree of a call that never ran: removed when nothing is in it. Best effort.
pub fn drop(e: Env, t: Tree) void {
    var arena = std.heap.ArenaAllocator.init(e.gpa);
    defer arena.deinit();
    var git = e.git(t.secrets, null);
    if (keep(arena.allocator(), &git, e.root, t.name)) |_| {} else |err| if (err == error.Canceled) e.io.recancel();
}

/// The worktree's changes when it stays; null when it was removed.
fn keep(a: std.mem.Allocator, git: *vcs.Git, root: []const u8, name: []const u8) vcs.Error!?vcs.Changes {
    var w = try vcs.Worktrees.open(a, git, root);
    const ch = try w.changes(name);
    if (ch.files.len > 0 or ch.commits > 0) return ch;
    try w.remove(name, false);
    return null;
}

/// R32, R34: the text of a call that cannot start.
fn refusal(e: Env, git: *const vcs.Git, err: vcs.Error) error{OutOfMemory}!Started {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotARepository => .{ .refused = needs_repo_text },
        error.Failed => .{ .refused = git.why },
        // The parent's turn blocks such a cancel here; it stays pending.
        error.Canceled => c: {
            e.io.recancel();
            break :c .{ .refused = cancelled_text };
        },
    };
}

test "M3b R32, R35: a worktree with changes stays, with at most 50 files listed; an empty one goes" {
    const t = try vcs.testing.TestRepo.init(true);
    defer t.deinit();
    const a = t.arena.allocator();
    var flag = std.atomic.Value(bool).init(false);
    const e: Env = .{ .gpa = t.gpa, .io = std.testing.io, .env = &t.env, .cancel = &flag, .root = t.root };
    const tree = (try start(e, a, a, "Many files", &.{})).tree;
    try std.testing.expectEqualStrings("many-files", tree.name);
    try std.testing.expectEqualStrings(try t.path("repo/.worktrees/many-files"), tree.path);
    try std.testing.expectEqualStrings(tree.path, tree.places.root);
    try std.testing.expect(!tree.dirty_source);
    try t.sh(tree.path, "for i in $(seq 10 61); do echo x > f$i.txt; done");
    const lines = try end(e, a, tree);
    try std.testing.expect(std.mem.startsWith(u8, lines, try std.fmt.allocPrint(a, "worktree: {s}\nbranch: cx/many-files\ncommits: 0\nchanged files:\n  ?? f10.txt\n", .{tree.path})));
    try std.testing.expect(std.mem.endsWith(u8, lines, "  ?? f59.txt\n  … 2 more\n"));
    try std.testing.expectEqual(@as(usize, 4 + 50 + 1), std.mem.count(u8, lines, "\n"));
    try std.testing.expect(t.exists("repo/.worktrees/many-files"));
    try t.sh(tree.path, "rm f*.txt");
    try std.testing.expectEqualStrings("", try end(e, a, tree));
    try std.testing.expect(!t.exists("repo/.worktrees/many-files"));
    try std.testing.expectEqualStrings("", try t.shOut(t.root, "git branch --list cx/many-files"));
}

test "M3b R32, R34: what start refuses" {
    const t = try vcs.testing.TestRepo.init(false);
    defer t.deinit();
    const a = t.arena.allocator();
    var flag = std.atomic.Value(bool).init(false);
    const e: Env = .{ .gpa = t.gpa, .io = std.testing.io, .env = &t.env, .cancel = &flag, .root = t.root };
    try std.testing.expectEqualStrings(vcs.worktrees.no_commit_text, (try start(e, a, a, "x", &.{})).refused);
    var outside = e;
    outside.root = t.base;
    try std.testing.expectEqualStrings(needs_repo_text, (try start(outside, a, a, "x", &.{})).refused);
}
