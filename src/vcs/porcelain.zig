//! M3b R31, R36: `git worktree list --porcelain`, parsed. Git prints it for a repository that a
//! project may have prepared, so nothing in it is trusted: `Worktrees` keeps only the entries of
//! its own names.
const std = @import("std");

/// R35: git's output is cut there already (`Git`); this holds for any caller.
pub const max_bytes = 1 << 20;
pub const max_entries = 10_000;

pub const Entry = struct {
    path: []const u8,
    head: []const u8 = "",
    /// `refs/heads/…`; empty when detached or bare.
    branch: []const u8 = "",
    bare: bool = false,
    detached: bool = false,
    locked: bool = false,
    /// Its folder is gone, git says.
    prunable: bool = false,
};

pub const ParseError = error{ OutOfMemory, TooLarge };

/// The worktrees in `bytes`, in their order. The strings are slices of `bytes`.
pub fn parse(arena: std.mem.Allocator, bytes: []const u8) ParseError![]Entry {
    if (bytes.len > max_bytes) return error.TooLarge;
    var out: std.ArrayList(Entry) = .empty;
    // Whether the lines go to the last entry: from its `worktree` line to a blank line.
    var open = false;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) {
            open = false;
            continue;
        }
        const sp = std.mem.indexOfScalar(u8, line, ' ');
        const key = if (sp) |i| line[0..i] else line;
        const value = if (sp) |i| line[i + 1 ..] else "";
        if (std.mem.eql(u8, key, "worktree")) {
            if (out.items.len == max_entries) return error.TooLarge;
            try out.append(arena, .{ .path = value });
            open = true;
            continue;
        }
        if (!open) continue;
        const e = &out.items[out.items.len - 1];
        if (std.mem.eql(u8, key, "HEAD")) {
            e.head = value;
        } else if (std.mem.eql(u8, key, "branch")) {
            e.branch = value;
        } else if (std.mem.eql(u8, key, "bare")) {
            e.bare = true;
        } else if (std.mem.eql(u8, key, "detached")) {
            e.detached = true;
        } else if (std.mem.eql(u8, key, "locked")) {
            e.locked = true;
        } else if (std.mem.eql(u8, key, "prunable")) {
            e.prunable = true;
        }
    }
    return out.items;
}

const seed = @import("fuzz_seed");

const sample =
    \\worktree /r/main
    \\HEAD acd8f94f2af23f42caa7de94502f1f6de1e92639
    \\branch refs/heads/main
    \\
    \\worktree /r/main/.worktrees/x
    \\HEAD 11371e70b5d88e25723f59e4c57cba64514dd739
    \\branch refs/heads/cx/x
    \\locked on a stick
    \\
    \\worktree /r/main/.worktrees/y
    \\HEAD acd8f94f2af23f42caa7de94502f1f6de1e92639
    \\detached
    \\prunable gitdir file points to non-existent location
    \\
    \\
;

test "M3b R31: worktree list --porcelain" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try parse(a, sample);
    try std.testing.expectEqual(@as(usize, 3), got.len);
    try std.testing.expectEqualStrings("/r/main", got[0].path);
    try std.testing.expectEqualStrings("refs/heads/main", got[0].branch);
    try std.testing.expectEqualStrings("acd8f94f2af23f42caa7de94502f1f6de1e92639", got[0].head);
    try std.testing.expect(!got[0].locked and !got[0].prunable and !got[0].detached);
    try std.testing.expectEqualStrings("refs/heads/cx/x", got[1].branch);
    try std.testing.expect(got[1].locked);
    try std.testing.expect(got[2].detached and got[2].prunable);
    try std.testing.expectEqualStrings("", got[2].branch);
    // A bare repository, keys before any entry and after a blank line, an unknown key.
    const odd = try parse(a, "branch refs/heads/cx/stray\n\nworktree /b\nbare\nfuture x\n\nbranch refs/heads/cx/after\n");
    try std.testing.expectEqual(@as(usize, 1), odd.len);
    try std.testing.expect(odd[0].bare);
    try std.testing.expectEqualStrings("", odd[0].branch);
    try std.testing.expectEqual(@as(usize, 0), (try parse(a, "")).len);
}

test "M3b R35: more than 1 MiB is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const big = try arena.allocator().alloc(u8, max_bytes + 1);
    @memset(big, '\n');
    try std.testing.expectError(error.TooLarge, parse(arena.allocator(), big));
}

test "fuzz: git_worktree_list" {
    try std.testing.fuzz({}, struct {
        fn one(_: void, smith: *std.testing.Smith) !void {
            var buf: [4096]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const entries = try parse(arena.allocator(), bytes);
            // One entry for each line whose key is `worktree`, and none for any other.
            var want: usize = 0;
            var lines = std.mem.splitScalar(u8, bytes, '\n');
            while (lines.next()) |l| {
                if (std.mem.eql(u8, l, "worktree") or std.mem.startsWith(u8, l, "worktree ")) want += 1;
            }
            try std.testing.expectEqual(want, entries.len);
            const lo = @intFromPtr(bytes.ptr);
            for (entries) |e| for ([_][]const u8{ e.path, e.head, e.branch }) |s| {
                // Each a piece of one line of the input.
                try std.testing.expect(std.mem.indexOfScalar(u8, s, '\n') == null);
                if (s.len > 0) try std.testing.expect(@intFromPtr(s.ptr) >= lo and @intFromPtr(s.ptr) + s.len <= lo + bytes.len);
            };
        }
    }.one, .{ .corpus = &.{seed.slice(sample)} });
}
