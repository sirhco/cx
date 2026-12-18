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
    /// R32: its identity (`cx-id`), recorded in the child's meta; "" for one made before cx had it.
    id: []const u8 = "",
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
    return startWith(e, ra, a, description, secrets, tools.targets.places);
}

/// `start` with the function that gives the worktree's places (a test's may fail).
fn startWith(e: Env, ra: std.mem.Allocator, a: std.mem.Allocator, description: []const u8, secrets: []const []const u8, comptime placesOf: @TypeOf(tools.targets.places)) error{OutOfMemory}!Started {
    var git = e.git(secrets, e.cancel);
    var w = vcs.Worktrees.open(a, &git, e.root) catch |err| return refusal(e, &git, err);
    const made = w.create(description) catch |err| return refusal(e, &git, err);
    const places = placesOf(ra, e.io, e.env, made.path) catch |err| {
        // The new worktree goes again, whatever the parent's cancel flag says (as in `end`). A
        // cancel that `std.Io` delivered, here or during the removal, is put back once.
        git.cancel = null;
        const cancelled = if (w.remove(made.name, true)) |_| false else |x| x == error.Canceled;
        if (err == error.Canceled or cancelled) {
            e.io.recancel();
            return .{ .refused = cancelled_text };
        }
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .refused = try std.fmt.allocPrint(a, "the worktree {s} cannot be looked at: {t}", .{ try shared.sanitize.visible(a, made.path), err }) };
    };
    return .{ .tree = .{
        .name = try ra.dupe(u8, made.name),
        .path = try ra.dupe(u8, made.path),
        .id = try ra.dupe(u8, made.id),
        .dirty_source = made.dirty_source,
        .places = places,
        .secrets = secrets,
    } };
}

/// The worktree a task was made with, as its meta records it.
pub const Recorded = struct {
    name: []const u8,
    path: []const u8,
    /// Its `cx-id`; "" in a meta of a cx without it.
    id: []const u8,
};

/// R32: a resumed task's recorded worktree, while its folder and branch are there and it is the
/// same worktree: names and git's entry ids are reused, its `cx-id` is not. A meta without an id
/// takes only a worktree without one, made by a cx without it too.
pub fn reopen(e: Env, ra: std.mem.Allocator, a: std.mem.Allocator, id: []const u8, rec: Recorded, secrets: []const []const u8) error{OutOfMemory}!Started {
    const removed: Started = .{ .refused = try std.fmt.allocPrint(a, "the worktree of task {s} was removed; start a new task", .{id}) };
    const name = rec.name;
    const path = rec.path;
    var git = e.git(secrets, e.cancel);
    var w = vcs.Worktrees.open(a, &git, e.root) catch |err| return if (err == error.NotARepository) removed else refusal(e, &git, err);
    const l = (w.find(name) catch |err| return refusal(e, &git, err)) orelse return removed;
    if (l.state == .missing or !std.mem.eql(u8, l.path, path)) return removed;
    const have = (w.idOf(path) catch |err| return refusal(e, &git, err)) orelse "";
    if (!std.mem.eql(u8, have, rec.id)) return removed;
    const places = tools.targets.places(ra, e.io, e.env, path) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (err == error.Canceled) {
            e.io.recancel();
            return .{ .refused = cancelled_text };
        }
        return .{ .refused = try std.fmt.allocPrint(a, "the worktree {s} cannot be looked at: {t}", .{ try shared.sanitize.visible(a, path), err }) };
    };
    return .{ .tree = .{ .name = try ra.dupe(u8, name), .path = try ra.dupe(u8, path), .id = try ra.dupe(u8, rec.id), .places = places, .secrets = secrets } };
}

/// R32: the result's lines about the worktree, after the child. One without changes and new
/// commits is removed with its branch; otherwise it stays and the lines say what is in it. In `a`.
pub fn end(e: Env, a: std.mem.Allocator, t: Tree) error{ OutOfMemory, Canceled }![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    // Paths as `cx worktree` prints them: control characters written out.
    const shown = try shared.sanitize.visible(a, t.path);
    if (t.dirty_source) try out.print(a, "warning: the task started from the last commit; the uncommitted changes of {s} are not in its worktree\n", .{try shared.sanitize.visible(a, e.root)});
    // Not stopped by the parent's cancel: a cancelled child's empty worktree goes too.
    var git = e.git(t.secrets, null);
    const kept = keep(a, &git, e.root, t.name) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |x| return x,
        error.Failed, error.NotARepository => {
            try out.print(a, "worktree: {s} (not removed: {s})\n", .{ shown, git.why });
            return out.items;
        },
    };
    const ch = kept orelse return out.items;
    try out.print(a, "worktree: {s}\nbranch: cx/{s}\ncommits: {d}\nchanged files:\n", .{ shown, t.name, ch.commits });
    // One line each: `visible` keeps line breaks, which a file's name may have.
    for (ch.files[0..@min(ch.files.len, max_files)]) |f| try out.print(a, "  {s}\n", .{try shared.sanitize.line(a, try shared.sanitize.visible(a, f))});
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

test "M3b R32: a resumed task runs only in the worktree it was made with, not a later one of its name" {
    const t = try vcs.testing.TestRepo.init(true);
    defer t.deinit();
    const a = t.arena.allocator();
    var flag = std.atomic.Value(bool).init(false);
    const e: Env = .{ .gpa = t.gpa, .io = std.testing.io, .env = &t.env, .cancel = &flag, .root = t.root };
    const first = (try start(e, a, a, "Fix auth", &.{})).tree;
    const rec_a: Recorded = .{ .name = first.name, .path = first.path, .id = first.id };
    // Task A's worktree ends empty and goes; task B gets its name, path and git entry id.
    try std.testing.expectEqualStrings("", try end(e, a, first));
    const second = (try start(e, a, a, "Fix auth", &.{})).tree;
    try std.testing.expectEqualStrings(first.path, second.path);
    try t.sh(second.path, "echo b > b.txt");
    try std.testing.expectEqualStrings("the worktree of task A1 was removed; start a new task", (try reopen(e, a, a, "A1", rec_a, &.{})).refused);
    // B's worktree is left alone, and B itself resumes there.
    try std.testing.expectEqualStrings("b\n", try t.read("repo/.worktrees/fix-auth/b.txt"));
    try std.testing.expectEqualStrings("cx/fix-auth\n", try t.shOut(t.root, "git branch --list --format='%(refname:short)' cx/fix-auth"));
    const back = (try reopen(e, a, a, "B1", .{ .name = second.name, .path = second.path, .id = second.id }, &.{})).tree;
    try std.testing.expectEqualStrings(second.id, back.id);
    // A meta from before identities takes only a worktree without one.
    try std.testing.expectEqualStrings("the worktree of task O1 was removed; start a new task", (try reopen(e, a, a, "O1", .{ .name = second.name, .path = second.path, .id = "" }, &.{})).refused);
    try t.sh(t.root, "rm .git/worktrees/fix-auth/cx-id");
    _ = (try reopen(e, a, a, "O1", .{ .name = second.name, .path = second.path, .id = "" }, &.{})).tree;
}

/// The test's cancel flag, set by `failingPlaces` as a cancel during `start` would be.
var places_flag: ?*std.atomic.Value(bool) = null;

fn failingPlaces(arena: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, root: []const u8) @typeInfo(@TypeOf(tools.targets.places)).@"fn".return_type.? {
    _ = .{ arena, io, env, root };
    places_flag.?.store(true, .release);
    return error.OutOfMemory;
}

test "M3b R32: a worktree whose places fail goes again, also with the parent's cancel flag set" {
    const t = try vcs.testing.TestRepo.init(true);
    defer t.deinit();
    const a = t.arena.allocator();
    var flag = std.atomic.Value(bool).init(false);
    places_flag = &flag;
    defer places_flag = null;
    const e: Env = .{ .gpa = t.gpa, .io = std.testing.io, .env = &t.env, .cancel = &flag, .root = t.root };
    try std.testing.expectError(error.OutOfMemory, startWith(e, a, a, "gone", &.{}, failingPlaces));
    try std.testing.expect(flag.load(.acquire));
    try std.testing.expect(!t.exists("repo/.worktrees/gone"));
    try std.testing.expectEqualStrings("", try t.shOut(t.root, "git branch --list 'cx/*'"));
}

test "M3b R32: the result's paths have their control characters written out" {
    const t = try vcs.testing.TestRepo.init(true);
    defer t.deinit();
    const a = t.arena.allocator();
    var flag = std.atomic.Value(bool).init(false);
    const e: Env = .{ .gpa = t.gpa, .io = std.testing.io, .env = &t.env, .cancel = &flag, .root = t.root };
    const tree: Tree = .{ .name = "nope", .path = "/x/\x1b[31mred", .dirty_source = true, .places = undefined, .secrets = &.{} };
    const lines = try end(e, a, tree);
    try std.testing.expect(std.mem.indexOfScalar(u8, lines, 0x1b) == null);
    try std.testing.expect(std.mem.indexOf(u8, lines, "\nworktree: /x/\\x1b[31mred (not removed: no cx worktree named nope)\n") != null);
}
