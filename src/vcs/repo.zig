//! M4b-1: the git steps of `cx workflow` on `Git`: what R5 refuses on, R9's commits, R11's
//! top-level files, R17's merges and R26's diff. Each runs one git command at a time in `dir`.
//! Commits and merges get R9's settings: unsigned (`vcs.Git` points the signing programs at
//! /dev/null, so a signed commit would fail), and no automatic gc, maintenance or rerere.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const git_mod = @import("git.zig");
const Git = git_mod.Git;
const Error = git_mod.Error;

/// R9: before `add`, `commit` and `merge`.
pub const commit_settings = [_][]const u8{ "-c", "commit.gpgsign=false", "-c", "gc.auto=0", "-c", "maintenance.auto=false", "-c", "rerere.enabled=false" };

/// R9: a commit message's most characters.
pub const max_message_chars = 72;

/// R26: the most bytes of a diff a reviewer gets.
pub const max_diff_bytes = 64 * 1024;

/// The commit `HEAD` names, or null when there is none yet.
pub fn head(g: *Git, a: std.mem.Allocator, dir: []const u8) Error!?[]const u8 {
    const out = try g.exec(a, dir, &.{ "rev-parse", "--verify", "-q", "HEAD" }, .read, &.{ 0, 1 });
    if (out.code != 0) return null;
    return std.mem.trimEnd(u8, out.stdout, "\r\n");
}

/// No changes and no untracked files.
pub fn isClean(g: *Git, a: std.mem.Allocator, dir: []const u8) Error!bool {
    return (try g.run(a, dir, &.{ "status", "--porcelain=v1" }, .read)).len == 0;
}

/// R5: git has an author and a committer identity for commits in `dir`.
pub fn hasIdentity(g: *Git, a: std.mem.Allocator, dir: []const u8) Error!bool {
    for ([_][]const u8{ "GIT_AUTHOR_IDENT", "GIT_COMMITTER_IDENT" }) |v| {
        _ = g.run(a, dir, &.{ "var", v }, .read) catch |e| switch (e) {
            error.Failed => if (g.exited) return false else return e,
            else => return e,
        };
    }
    return true;
}

/// R11: the names at the top level of `HEAD`'s tree (`--full-tree`: whatever folder `dir` is).
pub fn topFiles(g: *Git, a: std.mem.Allocator, dir: []const u8) Error![]const []const u8 {
    const out = try g.run(a, dir, &.{ "ls-tree", "--full-tree", "--name-only", "HEAD" }, .read);
    var list: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.tokenizeScalar(u8, out, '\n');
    while (lines.next()) |l| try list.append(a, l);
    return list.items;
}

/// R9: `task N: Title` on one line, cut to 72 characters; `task N` without a title.
pub fn message(a: std.mem.Allocator, number: u32, title: []const u8) error{OutOfMemory}![]const u8 {
    const one = try shared.sanitize.line(a, std.mem.trim(u8, title, " \t"));
    const full = if (one.len == 0) try std.fmt.allocPrint(a, "task {d}", .{number}) else try std.fmt.allocPrint(a, "task {d}: {s}", .{ number, one });
    var i: usize = 0;
    var chars: usize = 0;
    while (i < full.len and chars < max_message_chars) : (chars += 1) {
        i += std.unicode.utf8ByteSequenceLength(full[i]) catch 1;
    }
    return full[0..@min(i, full.len)];
}

fn withSettings(a: std.mem.Allocator, args: []const []const u8) error{OutOfMemory}![]const []const u8 {
    return std.mem.concat(a, []const u8, &.{ &commit_settings, args });
}

/// R9: `git add -A` and `git commit` in `dir`. The short hash of the new commit, or null when
/// there was nothing to commit.
pub fn commitAll(g: *Git, a: std.mem.Allocator, dir: []const u8, msg: []const u8) Error!?[]const u8 {
    _ = try g.run(a, dir, try withSettings(a, &.{ "add", "-A" }), .write);
    const staged = try g.exec(a, dir, &.{ "diff", "--cached", "--quiet" }, .read, &.{ 0, 1 });
    if (staged.code == 0) return null;
    _ = try g.run(a, dir, try withSettings(a, &.{ "commit", "-q", "--no-verify", "-m", msg }), .write);
    return std.mem.trimEnd(u8, try g.run(a, dir, &.{ "rev-parse", "--short", "HEAD" }, .read), "\r\n");
}

pub const MergeResult = enum { merged, conflict };

/// R17: `git merge --no-ff -m msg branch` in `dir`. A conflict is aborted, which leaves `dir` as
/// it was. Any other failure is git's, with its reason in `g.why`.
pub fn merge(g: *Git, a: std.mem.Allocator, dir: []const u8, branch: []const u8, msg: []const u8) Error!MergeResult {
    _ = g.run(a, dir, try withSettings(a, &.{ "merge", "--no-ff", "--no-edit", "-m", msg, branch }), .write) catch |e| {
        if (e != error.Failed or !g.exited) return e;
        // The probe runs git again: the merge's own failure is put back for the caller.
        const why = g.why;
        const exited = g.exited;
        const pending = try g.exec(a, dir, &.{ "rev-parse", "-q", "--verify", "MERGE_HEAD" }, .read, &.{ 0, 1 });
        if (pending.code != 0) {
            g.why = why;
            g.exited = exited;
            return error.Failed;
        }
        _ = try g.run(a, dir, &.{ "merge", "--abort" }, .write);
        return .conflict;
    };
    return .merged;
}

pub const Diff = struct {
    text: []const u8,
    /// Why `text` is not the whole diff; "" when it is.
    note: []const u8 = "",
};

/// R26: `git diff <base>..HEAD` in `dir`, cut to `cap` bytes at a character boundary with a
/// note; past `vcs.Git`'s 1 MiB, `git diff --stat` with a note.
pub fn diff(g: *Git, a: std.mem.Allocator, dir: []const u8, base: []const u8, cap: usize) Error!Diff {
    const range = try std.fmt.allocPrint(a, "{s}..HEAD", .{base});
    const full = g.run(a, dir, &.{ "diff", "--no-ext-diff", "--no-textconv", "--no-color", range }, .read) catch |e| {
        if (e == error.Failed and !g.exited and std.mem.endsWith(u8, g.why, "wrote more than 1 MiB")) {
            const stat = try g.run(a, dir, &.{ "diff", "--no-ext-diff", "--no-color", "--stat", range }, .read);
            return .{ .text = stat, .note = "the full diff is over 1 MiB, so this is `git diff --stat`" };
        }
        return e;
    };
    if (full.len <= cap) return .{ .text = full };
    var n = cap;
    while (n > 0 and full[n] & 0xC0 == 0x80) n -= 1;
    return .{ .text = full[0..n], .note = try std.fmt.allocPrint(a, "the diff is cut: {d} of its {d} bytes are left out", .{ full.len - n, full.len }) };
}
