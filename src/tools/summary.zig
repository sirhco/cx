//! LA R1, R2: the short counts a tool's card shows (`+42 −7`, `120 lines`, `exit 0`). Every
//! summary is made here from numbers and fixed words, never from a file, a command's output, a
//! URL or the model's text. It goes to the terminal only: never to the model, never to the
//! session log.
const std = @import("std");
const tool = @import("tool.zig");
const line_diff = @import("../shared/shared.zig").line_diff;

/// `1 line`, `<n> lines`.
pub fn lines(arena: std.mem.Allocator, n: usize) error{OutOfMemory}![]const u8 {
    return plural(arena, n, "line", "lines");
}

/// `1 <one>`, else `<n> <many>`. The words are fixed at compile time.
pub fn plural(arena: std.mem.Allocator, n: usize, comptime one: []const u8, comptime many: []const u8) error{OutOfMemory}![]const u8 {
    if (n == 1) return "1 " ++ one;
    return std.fmt.allocPrint(arena, "{d} " ++ many, .{n});
}

/// `+<added> −<removed>`, the minus is U+2212.
pub fn addedRemoved(arena: std.mem.Allocator, added: u32, removed: u32) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "+{d} \u{2212}{d}", .{ added, removed });
}

/// `950 B`; whole kilobytes of 1000 bytes from 1000 B (`34 KB`); megabytes with one decimal
/// from 1,000,000 B (`1.2 MB`).
pub fn size(arena: std.mem.Allocator, bytes: u64) error{OutOfMemory}![]const u8 {
    if (bytes < 1000) return std.fmt.allocPrint(arena, "{d} B", .{bytes});
    if (bytes < 1_000_000) return std.fmt.allocPrint(arena, "{d} KB", .{bytes / 1000});
    const tenths = bytes / 100_000;
    return std.fmt.allocPrint(arena, "{d}.{d} MB", .{ tenths / 10, tenths % 10 });
}

/// `s` cut to at most `tool.max_summary_bytes`, never inside a UTF-8 sequence.
pub fn cut(s: []const u8) []const u8 {
    if (s.len <= tool.max_summary_bytes) return s;
    var n: usize = tool.max_summary_bytes;
    while (n > 0 and s[n] & 0xC0 == 0x80) n -= 1;
    return s[0..n];
}

/// LA R2: a file that a call changed, with its text before and after ("" for none). `old` is
/// null when it could not be had (unreadable, or past a cap): the call's summary is `changed`.
/// `moved_to`: a move's destination; the move changes both paths. Its lines are those of the
/// card's diff: the source's old text against the new one.
pub const File = struct { abs: []const u8, old: ?[]const u8, new: []const u8, moved_to: ?[]const u8 = null };

/// LA R2: which words the summary uses.
pub const How = enum { edit, created, patch };

/// LA R2: the `Shown` of an `ok` call that changed `files`: `+<a> −<r>` for `edit` (and a
/// `write` that replaced its file), `new, +<lines>` for a `write` that created it, `<n> files
/// +<a> −<r>` for `apply_patch`. The lines are those `line_diff.compare` finds, as for the
/// card's diff, under one budget for the call. Over the budget, or with an old text not known:
/// `changed`, with the paths and no counts. Out of memory: nothing (the result stands).
pub fn ofChange(ctx: *tool.Context, files: []const File, how: How) tool.Shown {
    var budget: line_diff.Budget = .{};
    return ofChangeWith(ctx, files, how, &budget);
}

/// `ofChange` with the caller's budget.
pub fn ofChangeWith(ctx: *tool.Context, files: []const File, how: How, budget: *line_diff.Budget) tool.Shown {
    return changeOf(ctx, files, how, budget) catch .{};
}

fn changeOf(ctx: *tool.Context, files: []const File, how: How, budget: *line_diff.Budget) error{OutOfMemory}!tool.Shown {
    var paths: std.ArrayList([]const u8) = .empty;
    for (files) |f| for ([_]?[]const u8{ f.abs, f.moved_to }) |path| {
        const abs = path orelse continue;
        if (paths.items.len == tool.max_change_paths) break;
        try paths.append(ctx.arena, projectPath(ctx.root, abs));
    };
    // A text that is not known cannot be counted: then the call's counts are not known either.
    for (files) |f| if (f.old == null) {
        budget.left = 0;
    };
    var added: u32 = 0;
    var removed: u32 = 0;
    for (files) |f| {
        if (budget.left == 0) break;
        const c = try count(ctx.gpa, f.old.?, f.new, budget);
        added +|= c.added;
        removed +|= c.removed;
    }
    if (budget.left == 0) return .{ .summary = "changed", .change = .{ .paths = paths.items } };
    const counts = try addedRemoved(ctx.arena, added, removed);
    return .{
        .summary = switch (how) {
            .edit => counts,
            .created => try std.fmt.allocPrint(ctx.arena, "new, +{d}", .{added}),
            .patch => try std.fmt.allocPrint(ctx.arena, "{s} {s}", .{ try plural(ctx.arena, files.len, "file", "files"), counts }),
        },
        .change = .{ .added = added, .removed = removed, .paths = paths.items },
    };
}

const Counts = struct { added: u32 = 0, removed: u32 = 0 };

/// The added and removed lines between `old` and `new`. The comparison's memory (up to about
/// 10 MB) is `gpa`'s and is given back.
fn count(gpa: std.mem.Allocator, old: []const u8, new: []const u8, budget: *line_diff.Budget) error{OutOfMemory}!Counts {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var walk = try line_diff.compare(scratch.allocator(), old, new, budget);
    var c: Counts = .{};
    while (walk.next()) |l| switch (l.kind) {
        .added => c.added +|= 1,
        .removed => c.removed +|= 1,
        .same, .gap => {},
    };
    return c;
}

/// `abs` from `root` when it is below it, else `abs`. A trailing `/` on `root` does not count.
pub fn projectPath(root_in: []const u8, abs: []const u8) []const u8 {
    const root = std.mem.trimEnd(u8, root_in, "/");
    if (abs.len > root.len + 1 and std.mem.startsWith(u8, abs, root) and abs[root.len] == '/') return abs[root.len + 1 ..];
    return abs;
}

/// LA R2: the lines of `text`; a last one without a line break counts.
pub fn lineCount(text: []const u8) usize {
    return std.mem.countScalar(u8, text, '\n') + @intFromBool(text.len > 0 and text[text.len - 1] != '\n');
}

/// LA R2: `read_tool_result`'s page: `empty`, `binary` (it has a NUL byte), or its lines.
pub fn ofPage(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    if (text.len == 0) return "empty";
    if (std.mem.indexOfScalar(u8, text, 0) != null) return "binary";
    return lines(arena, lineCount(text));
}

/// LA R2: `grep`'s `no matches`, `1 match`, `<n> matches`; `stopped` (a limit cut the
/// search short, as its output says) adds `, stopped`.
pub fn grepped(arena: std.mem.Allocator, n: usize, stopped: bool) error{OutOfMemory}![]const u8 {
    const found = if (n == 0) "no matches" else try plural(arena, n, "match", "matches");
    return cutShort(arena, found, stopped);
}

/// LA R2: `glob`'s `no files`, `1 file`, `<n> files`; `stopped` adds `, stopped`.
pub fn globbed(arena: std.mem.Allocator, n: usize, stopped: bool) error{OutOfMemory}![]const u8 {
    const found = if (n == 0) "no files" else try plural(arena, n, "file", "files");
    return cutShort(arena, found, stopped);
}

fn cutShort(arena: std.mem.Allocator, found: []const u8, stopped: bool) error{OutOfMemory}![]const u8 {
    if (!stopped) return found;
    return std.fmt.allocPrint(arena, "{s}, stopped", .{found});
}

/// LA R2: a shell command's `exit <code>`.
pub fn exited(arena: std.mem.Allocator, code: u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "exit {d}", .{code});
}

/// LA R2: `job <id> <state>`; `state` is a fixed word (`started`, `running`, `stopped`, `killed`).
pub fn job(arena: std.mem.Allocator, id: u32, comptime state: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "job {d} " ++ state, .{id});
}

/// LA R2: `job <id> exit <code>`.
pub fn jobExited(arena: std.mem.Allocator, id: u32, code: u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "job {d} exit {d}", .{ id, code });
}

/// LA R2: `web_fetch`'s `<http status> · <size>`.
pub fn fetched(arena: std.mem.Allocator, status: u16, bytes: u64) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{d} \u{00b7} {s}", .{ status, try size(arena, bytes) });
}

const T = std.testing;

test "LA R2: the summary helpers write counts, plurals and sizes" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try T.expectEqualStrings("1 line", try lines(a, 1));
    try T.expectEqualStrings("0 lines", try lines(a, 0));
    try T.expectEqualStrings("120 lines", try lines(a, 120));
    try T.expectEqualStrings("1 file", try plural(a, 1, "file", "files"));
    try T.expectEqualStrings("3 files", try plural(a, 3, "file", "files"));
    try T.expectEqualStrings("+42 \u{2212}7", try addedRemoved(a, 42, 7));
    try T.expectEqualStrings("+0 \u{2212}0", try addedRemoved(a, 0, 0));
    for ([_]struct { u64, []const u8 }{
        .{ 0, "0 B" },            .{ 950, "950 B" },        .{ 999, "999 B" },
        .{ 1000, "1 KB" },        .{ 34_500, "34 KB" },     .{ 999_999, "999 KB" },
        .{ 1_000_000, "1.0 MB" }, .{ 1_234_567, "1.2 MB" }, .{ 10_500_000, "10.5 MB" },
    }) |c| try T.expectEqualStrings(c[1], try size(a, c[0]));
}

test "LA R1: a summary is cut to 64 bytes, never inside a character" {
    // 3 bytes, then 30 three-byte characters: 93 bytes.
    var long: [93]u8 = undefined;
    @memcpy(long[0..3], "+1 ");
    for (0..30) |k| @memcpy(long[3 + k * 3 ..][0..3], "\u{2212}");
    const c = cut(&long);
    try T.expect(std.unicode.utf8ValidateSlice(c));
    // 3 + 20 × 3; one more character would make 66.
    try T.expectEqual(@as(usize, 63), c.len);
    try T.expectEqualStrings("short", cut("short"));
    try T.expectEqual(@as(usize, 64), cut(&@as([70]u8, @splat('x'))).len);
}

test "LA R2: a comparison over its budget gives changed, with the paths and no counts" {
    const t = try @import("registry.zig").TestEnv.init(32768);
    defer t.deinit();
    const abs = try std.fs.path.join(t.ctx.arena, &.{ t.root, "src/a.zig" });
    const files = [_]File{.{ .abs = abs, .old = "a\nb\nc\n", .new = "a\nx\nc\n" }};
    var small: line_diff.Budget = .{ .left = 10 };
    const over = ofChangeWith(&t.ctx, &files, .edit, &small);
    try T.expectEqualStrings("changed", over.summary);
    try T.expectEqual(@as(u32, 0), over.change.?.added);
    try T.expectEqual(@as(u32, 0), over.change.?.removed);
    try T.expectEqualStrings("src/a.zig", over.change.?.paths[0]);
    // With the whole budget: the counts.
    try T.expectEqualStrings("+1 \u{2212}1", ofChange(&t.ctx, &files, .edit).summary);
    try T.expectEqualStrings("/elsewhere/b.zig", projectPath(t.root, "/elsewhere/b.zig"));
    // A root given with a trailing slash names the same paths.
    try T.expectEqualStrings("src/a.zig", projectPath("/p/", "/p/src/a.zig"));
    try T.expectEqualStrings("src/a.zig", projectPath("/p", "/p/src/a.zig"));
    try T.expectEqualStrings("/pq/a.zig", projectPath("/p/", "/pq/a.zig"));
    try T.expectEqualStrings("etc/x", projectPath("/", "/etc/x"));
}

test "LA R2: the words of read, grep, glob, shell and web_fetch" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try T.expectEqual(@as(usize, 0), lineCount(""));
    try T.expectEqual(@as(usize, 2), lineCount("a\nb"));
    try T.expectEqual(@as(usize, 2), lineCount("a\nb\n"));
    try T.expectEqualStrings("empty", try ofPage(a, ""));
    try T.expectEqualStrings("binary", try ofPage(a, "a\x00b"));
    try T.expectEqualStrings("1 line", try ofPage(a, "a\n"));
    try T.expectEqualStrings("no matches", try grepped(a, 0, false));
    try T.expectEqualStrings("1 match", try grepped(a, 1, false));
    try T.expectEqualStrings("12 matches", try grepped(a, 12, false));
    try T.expectEqualStrings("no matches, stopped", try grepped(a, 0, true));
    try T.expectEqualStrings("200 matches, stopped", try grepped(a, 200, true));
    try T.expectEqualStrings("no files", try globbed(a, 0, false));
    try T.expectEqualStrings("1 file", try globbed(a, 1, false));
    try T.expectEqualStrings("7 files", try globbed(a, 7, false));
    try T.expectEqualStrings("no files, stopped", try globbed(a, 0, true));
    try T.expectEqualStrings("1 file, stopped", try globbed(a, 1, true));
    try T.expectEqualStrings("exit 0", try exited(a, 0));
    try T.expectEqualStrings("job 2 started", try job(a, 2, "started"));
    try T.expectEqualStrings("job 2 exit 3", try jobExited(a, 2, 3));
    try T.expectEqualStrings("200 \u{00b7} 34 KB", try fetched(a, 200, 34_500));
}
