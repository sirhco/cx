//! The test guard of `cx workflow tdd` (M4b-2 R9). The red commit's added lines are read from
//! `git diff -U0` into blocks: runs of `+` lines per file. Any bytes give blocks or none, never
//! an error but too many blocks: the diff is outside bytes. After a passing green check, the
//! guard looks for each block in its file in the tree, as whole consecutive lines, byte for
//! byte. It opens files without following symlinks, only regular ones of at most 4 MiB and
//! 262,144 lines, and only inside the tree; anything else counts as changed. C1 R34: it looks
//! at the run's cancel flag every 4,096 lines it splits and every 4,096 places it searches.
const std = @import("std");
const shared = @import("../shared/shared.zig");

/// R9: the most blocks kept; one more ends the task.
pub const max_blocks = 4096;
/// R9: the largest file the guard reads.
pub const max_file_bytes = 4 << 20;
/// R9: the most file names in the guard's message.
pub const max_names = 20;
/// C1 R34: the most lines the guard reads of a file; a file with more counts as changed.
pub const max_file_lines = 262_144;
/// C1 R34: lines split, or start positions searched, between two looks at the cancel flag.
pub const cancel_every = 4096;

pub const changed_text = "these test lines were changed or removed: put them back: ";

/// A run of added lines of one file, without their `+`. `path` and `lines` are slices of the
/// diff, or of `a` for a quoted path.
pub const Block = struct { path: []const u8, lines: []const []const u8 };

pub const Error = error{ OutOfMemory, TooManyBlocks };

/// R9: the blocks of `diff_text` (`git diff -U0` output), in diff order; their lists in `a`.
pub fn blocks(a: std.mem.Allocator, diff_text: []const u8) Error![]const Block {
    var p: Parser = .{ .a = a, .lines = std.mem.splitScalar(u8, diff_text, '\n') };
    try p.all();
    return p.out.items;
}

const Parser = struct {
    a: std.mem.Allocator,
    lines: std.mem.SplitIterator(u8, .scalar),
    out: std.ArrayList(Block) = .empty,
    /// The current file's path; null: its lines give no blocks.
    path: ?[]const u8 = null,
    /// A symlink or binary file: no blocks.
    skip: bool = false,
    /// Before the current file's first hunk.
    in_header: bool = false,
    /// The lines of the block being read.
    pending: std.ArrayList([]const u8) = .empty,

    fn all(p: *Parser) Error!void {
        while (p.lines.next()) |line| {
            if (std.mem.startsWith(u8, line, "diff --git ")) {
                p.path = null;
                p.skip = false;
                p.in_header = true;
            } else if (hunkCounts(line)) |count| {
                p.in_header = false;
                try p.hunk(count);
            } else if (p.in_header) {
                try p.header(line);
            }
        }
    }

    /// A line of a file's header, before its first `@@`.
    fn header(p: *Parser, line: []const u8) error{OutOfMemory}!void {
        const symlink = std.mem.eql(u8, line, "new file mode 120000") or std.mem.eql(u8, line, "new mode 120000") or
            (std.mem.startsWith(u8, line, "index ") and std.mem.endsWith(u8, line, " 120000"));
        if (symlink or std.mem.startsWith(u8, line, "Binary files ")) {
            p.skip = true;
        } else if (std.mem.startsWith(u8, line, "+++ ")) {
            p.path = try decodePath(p.a, line["+++ ".len..]);
        }
    }

    /// A hunk's body: the next `count` lines that start with `-` or `+`, and the
    /// `\ No newline at end of file` lines among and right after them. A line of another kind
    /// ends the hunk early and is read again as a header line.
    fn hunk(p: *Parser, count: u64) Error!void {
        var left = count;
        while (p.lines.peek()) |line| {
            if (std.mem.startsWith(u8, line, "\\ ")) {
                _ = p.lines.next();
                continue;
            }
            if (left == 0 or line.len == 0 or (line[0] != '+' and line[0] != '-')) break;
            _ = p.lines.next();
            left -= 1;
            if (line[0] == '+') try p.pending.append(p.a, line[1..]) else try p.close();
        }
        try p.close();
    }

    /// Ends the block being read: kept unless it is empty, blank only, or of a file without
    /// blocks.
    fn close(p: *Parser) Error!void {
        defer p.pending.clearRetainingCapacity();
        if (p.pending.items.len == 0 or p.skip) return;
        const path = p.path orelse return;
        if (allBlank(p.pending.items)) return;
        if (p.out.items.len == max_blocks) return error.TooManyBlocks;
        try p.out.append(p.a, .{ .path = path, .lines = try p.a.dupe([]const u8, p.pending.items) });
    }
};

/// R9: `b + d` of a hunk line `@@ -<a>[,<b>] +<c>[,<d>] @@…`, a count left out being 1; null
/// for any other line.
fn hunkCounts(line: []const u8) ?u64 {
    if (!std.mem.startsWith(u8, line, "@@ -")) return null;
    var i: usize = "@@ -".len;
    const old = range(line, &i) orelse return null;
    if (!std.mem.startsWith(u8, line[i..], " +")) return null;
    i += " +".len;
    const new = range(line, &i) orelse return null;
    if (!std.mem.startsWith(u8, line[i..], " @@")) return null;
    return old +| new;
}

/// `<n>[,<m>]` at `i.*`: `m`, or 1 when it is left out; `i.*` moves past it.
fn range(line: []const u8, i: *usize) ?u64 {
    _ = number(line, i) orelse return null;
    if (i.* < line.len and line[i.*] == ',') {
        i.* += 1;
        return number(line, i);
    }
    return 1;
}

fn number(line: []const u8, i: *usize) ?u64 {
    const start = i.*;
    while (i.* < line.len and std.ascii.isDigit(line[i.*])) i.* += 1;
    if (i.* == start) return null;
    return std.fmt.parseInt(u64, line[start..i.*], 10) catch null;
}

/// R9: the path a `+++ ` line names (`rest`: what follows `+++ `), or null when the file gives
/// no blocks: `/dev/null`, a path not under `b/`, an empty one, or a quoted one that does not
/// decode. `b/<path>` loses one TAB and what follows it (git adds a TAB after a path with a
/// space). A decoded path is in `a`.
pub fn decodePath(a: std.mem.Allocator, rest: []const u8) error{OutOfMemory}!?[]const u8 {
    if (rest.len > 0 and rest[0] == '"') {
        const unquoted = try unquote(a, rest) orelse return null;
        if (!std.mem.startsWith(u8, unquoted, "b/") or unquoted.len == "b/".len) return null;
        return unquoted["b/".len..];
    }
    if (!std.mem.startsWith(u8, rest, "b/")) return null;
    const plain = rest["b/".len..];
    const end = std.mem.indexOfScalar(u8, plain, '\t') orelse plain.len;
    if (end == 0) return null;
    return plain[0..end];
}

/// Git's C-style quoting: the text between the first quote and the next unescaped one, its
/// escapes (`\\ \" \a \b \t \n \v \f \r` and `\` with three octal digits) decoded; null when it
/// does not close or has another escape.
fn unquote(a: std.mem.Allocator, quoted: []const u8) error{OutOfMemory}!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    while (i < quoted.len) : (i += 1) {
        const ch = quoted[i];
        if (ch == '"') return out.items;
        if (ch != '\\') {
            try out.append(a, ch);
            continue;
        }
        i += 1;
        if (i == quoted.len) return null;
        const byte: u8 = switch (quoted[i]) {
            '\\' => '\\',
            '"' => '"',
            'a' => 0x07,
            'b' => 0x08,
            't' => '\t',
            'n' => '\n',
            'v' => 0x0b,
            'f' => 0x0c,
            'r' => '\r',
            '0'...'7' => octal: {
                if (i + 2 >= quoted.len) return null;
                const digits = quoted[i .. i + 3];
                for (digits) |d| if (d < '0' or d > '7') return null;
                const v = (@as(u16, digits[0] - '0') << 6) | (@as(u16, digits[1] - '0') << 3) | @as(u16, digits[2] - '0');
                if (v > 0xff) return null;
                i += 2;
                break :octal @intCast(v);
            },
            else => return null,
        };
        try out.append(a, byte);
    }
    return null;
}

/// R9: every line is spaces and tabs only.
fn allBlank(lines: []const []const u8) bool {
    for (lines) |l| for (l) |ch| if (ch != ' ' and ch != '\t') return false;
    return true;
}

pub const Guard = struct {
    ok: bool,
    /// Why not, for the fix turn; "" when `ok`. In `a`.
    message: []const u8 = "",
};

/// R9: whether every block of `list` is in its file in the tree at `dir` (absolute), as whole
/// consecutive lines, byte for byte. Each file is read once per run of its blocks. C1 R34:
/// `error.Cancelled` once `cancel` is seen set, every `cancel_every` lines split or start
/// positions searched.
pub fn guard(a: std.mem.Allocator, io: std.Io, dir: []const u8, list: []const Block, cancel: *const std.atomic.Value(bool)) error{ OutOfMemory, Canceled, Cancelled }!Guard {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    var missing: std.ArrayList([]const u8) = .empty;
    var open_path: ?[]const u8 = null;
    var lines: ?[]const []const u8 = null;
    for (list) |b| {
        const same = if (open_path) |p| std.mem.eql(u8, p, b.path) else false;
        if (!same) {
            _ = scratch.reset(.retain_capacity);
            open_path = b.path;
            lines = try fileLines(scratch.allocator(), io, dir, b.path, cancel);
        }
        if (lines) |have| if (try containsRun(have, b.lines, cancel)) continue;
        if (!named(missing.items, b.path)) try missing.append(a, b.path);
    }
    if (missing.items.len == 0) return .{ .ok = true };
    return .{ .ok = false, .message = try messageOf(a, missing.items) };
}

/// The lines of the file `rel` in `dir`, split on `\n` (a last line without one counts); null
/// when the guard counts the file as changed: an absolute path, a `..` or empty component, a
/// symlink or non-folder on the way, a file that is a symlink, not regular, over 4 MiB, over
/// 262,144 lines (C1 R34), or not there. `error.Cancelled` when `cancel` is seen set.
fn fileLines(a: std.mem.Allocator, io: std.Io, dir: []const u8, rel: []const u8, cancel: *const std.atomic.Value(bool)) error{ OutOfMemory, Canceled, Cancelled }!?[]const []const u8 {
    if (rel.len == 0 or std.fs.path.isAbsolute(rel)) return null;
    var parts = std.mem.splitScalar(u8, rel, '/');
    while (parts.next()) |part| if (part.len == 0 or std.mem.eql(u8, part, "..")) return null;
    // Every folder on the way is a folder, not a symlink to one.
    var at: usize = 0;
    while (std.mem.indexOfScalarPos(u8, rel, at, '/')) |slash| {
        at = slash + 1;
        const sub = try std.fs.path.join(a, &.{ dir, rel[0..slash] });
        const st = std.Io.Dir.cwd().statFile(io, sub, .{ .follow_symlinks = false }) catch |e| {
            try orChanged(e);
            return null;
        };
        if (st.kind != .directory) return null;
    }
    const full = try std.fs.path.join(a, &.{ dir, rel });
    const file = shared.regular_file.open(io, full, .{ .follow_symlinks = false }) catch |e| {
        try orChanged(e);
        return null;
    };
    defer file.close(io);
    const bytes = shared.regular_file.readOpenAlloc(io, file, a, max_file_bytes + 1) catch |e| {
        try orChanged(e);
        return null;
    };
    // C1 R34: the count first: past `max_file_lines` the file counts as changed, and the list
    // is sized once. The empty piece after a final `\n` is no line.
    const open_end = bytes.len > 0 and bytes[bytes.len - 1] != '\n';
    const n = std.mem.count(u8, bytes, "\n") + @intFromBool(open_end);
    if (n > max_file_lines) return null;
    const out = try a.alloc([]const u8, n);
    var it = std.mem.splitScalar(u8, bytes, '\n');
    for (out, 0..) |*line, i| {
        if (i % cancel_every == 0 and cancel.load(.acquire)) return error.Cancelled;
        line.* = it.next().?;
    }
    return out;
}

/// A cancel and running out of memory go up; any other failure to reach a file counts as a
/// change.
fn orChanged(e: anyerror) error{ OutOfMemory, Canceled }!void {
    if (e == error.Canceled) return error.Canceled;
    if (e == error.OutOfMemory) return error.OutOfMemory;
}

/// `want` is in `lines` as whole consecutive lines. C1 R34: `error.Cancelled` when `cancel` is
/// seen set, looked at every `cancel_every` start positions.
fn containsRun(lines: []const []const u8, want: []const []const u8, cancel: *const std.atomic.Value(bool)) error{Cancelled}!bool {
    if (want.len > lines.len) return false;
    var i: usize = 0;
    while (i + want.len <= lines.len) : (i += 1) {
        if (i % cancel_every == 0 and cancel.load(.acquire)) return error.Cancelled;
        for (want, lines[i..][0..want.len]) |x, y| {
            if (!std.mem.eql(u8, x, y)) break;
        } else return true;
    }
    return false;
}

fn named(names: []const []const u8, path: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, path)) return true;
    return false;
}

/// R9: `changed_text`, then at most 20 names, cleaned for a terminal, then `and <n> more`.
fn messageOf(a: std.mem.Allocator, names: []const []const u8) error{OutOfMemory}![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    w.writeAll(changed_text) catch return error.OutOfMemory;
    for (names[0..@min(names.len, max_names)], 0..) |n, i| {
        if (i > 0) w.writeAll(", ") catch return error.OutOfMemory;
        shared.sanitize.writeLine(w, n, '?') catch return error.OutOfMemory;
    }
    if (names.len > max_names) w.print(" and {d} more", .{names.len - max_names}) catch return error.OutOfMemory;
    return out.written();
}

const testing = std.testing;

/// The guard's cancel flag, never set.
const no_cancel: std.atomic.Value(bool) = .init(false);

/// `n` lines of `x`, each ending in `\n`, in `a`.
fn xLines(a: std.mem.Allocator, n: usize) ![]u8 {
    const out = try a.alloc(u8, 2 * n);
    @memset(out, '\n');
    var i: usize = 0;
    while (i < out.len) : (i += 2) out[i] = 'x';
    return out;
}

fn expectBlock(b: Block, path: []const u8, lines: []const []const u8) !void {
    try testing.expectEqualStrings(path, b.path);
    try testing.expectEqual(lines.len, b.lines.len);
    for (lines, b.lines) |want, got| try testing.expectEqualStrings(want, got);
}

const two_files =
    \\diff --git a/src/a_test.zig b/src/a_test.zig
    \\index 1111111..2222222 100644
    \\--- a/src/a_test.zig
    \\+++ b/src/a_test.zig
    \\@@ -3,0 +4,2 @@ fn x() void {
    \\+test "one" {
    \\+}
    \\@@ -9 +11 @@
    \\-old
    \\+new
    \\diff --git a/b.txt b/b.txt
    \\new file mode 100644
    \\index 0000000..3333333
    \\--- /dev/null
    \\+++ b/b.txt
    \\@@ -0,0 +1,3 @@
    \\+one
    \\+
    \\+three
    \\
;

test "M4b-2 R9: blocks of a diff of two files and three hunks, in diff order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const got = try blocks(arena.allocator(), two_files);
    try testing.expectEqual(@as(usize, 3), got.len);
    try expectBlock(got[0], "src/a_test.zig", &.{ "test \"one\" {", "}" });
    try expectBlock(got[1], "src/a_test.zig", &.{"new"});
    try expectBlock(got[2], "b.txt", &.{ "one", "", "three" });
}

test "M4b-2 R9: a path with a space loses git's TAB; a quoted path is decoded; other +++ forms give no blocks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("my test.txt", (try decodePath(a, "b/my test.txt\t")).?);
    try testing.expectEqualStrings("q\ttab\xc3\xa9.txt", (try decodePath(a, "\"b/q\\ttab\\303\\251.txt\"")).?);
    try testing.expectEqualStrings("a\\b\"c\x07\x08\n\x0b\x0c\r", (try decodePath(a, "\"b/a\\\\b\\\"c\\a\\b\\n\\v\\f\\r\"")).?);
    for ([_][]const u8{ "/dev/null", "t.txt", "c/t.txt", "b/", "\"b/x", "\"b/\\q\"", "\"b/\\40\"", "\"b/\\400\"", "\"a/x\"", "" }) |rest| {
        errdefer std.debug.print("{s}\n", .{rest});
        try testing.expect(try decodePath(a, rest) == null);
    }
    const got = try blocks(a, "diff --git \"a/q\\tx\" \"b/q\\tx\"\n--- \"a/q\\tx\"\n+++ \"b/q\\tx\"\n@@ -0,0 +1 @@\n+y\n" ++
        "diff --git a/s p b/s p\n--- a/s p\n+++ b/s p\t\n@@ -0,0 +1 @@\n+z\n");
    try testing.expectEqual(@as(usize, 2), got.len);
    try expectBlock(got[0], "q\tx", &.{"y"});
    try expectBlock(got[1], "s p", &.{"z"});
}

test "M4b-2 R9: --- and +++ in a body are body lines; a count left out is 1; no-newline lines are skipped; a short body ends its hunk" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\diff --git a/c.sql b/c.sql
        \\--- a/c.sql
        \\+++ b/c.sql
        \\@@ -1 +1 @@
        \\--- comment
        \\+++ x
        \\@@ -5 +5,2 @@
        \\-a
        \\\ No newline at end of file
        \\+a
        \\+b
        \\\ No newline at end of file
        \\@@ -9,0 +10 @@
        \\+c
        \\
    ;
    const got = try blocks(a, text);
    try testing.expectEqual(@as(usize, 3), got.len);
    try expectBlock(got[0], "c.sql", &.{"++ x"});
    try expectBlock(got[1], "c.sql", &.{ "a", "b" });
    try expectBlock(got[2], "c.sql", &.{"c"});
    const short = try blocks(a, "diff --git a/s b/s\n--- a/s\n+++ b/s\n@@ -0,0 +3 @@\n+a\ndiff --git a/t b/t\n--- a/t\n+++ b/t\n@@ -0,0 +1 @@\n+b\n");
    try testing.expectEqual(@as(usize, 2), short.len);
    try expectBlock(short[0], "s", &.{"a"});
    try expectBlock(short[1], "t", &.{"b"});
}

test "M4b-2 R9: deleted, binary and symlink files, blank-only blocks and garbage give no blocks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\diff --git a/gone.txt b/gone.txt
        \\deleted file mode 100644
        \\--- a/gone.txt
        \\+++ /dev/null
        \\@@ -1 +0,0 @@
        \\-x
        \\diff --git a/img.png b/img.png
        \\new file mode 100644
        \\index 0000000..4444444
        \\Binary files /dev/null and b/img.png differ
        \\diff --git a/link b/link
        \\new file mode 120000
        \\index 0000000..5555555
        \\--- /dev/null
        \\+++ b/link
        \\@@ -0,0 +1 @@
        \\+target
        \\\ No newline at end of file
        \\diff --git a/l2 b/l2
        \\index 1111111..2222222 120000
        \\--- a/l2
        \\+++ b/l2
        \\@@ -1 +1 @@
        \\-old
        \\+new
        \\diff --git a/m b/m
        \\old mode 100644
        \\new mode 120000
        \\--- a/m
        \\+++ b/m
        \\@@ -1 +1 @@
        \\-p
        \\+q
        \\diff --git a/blank.txt b/blank.txt
        \\--- a/blank.txt
        \\+++ b/blank.txt
        \\@@ -0,0 +1,3 @@
        \\
    ++ "+ \n+\t\n+\n";
    try testing.expectEqual(@as(usize, 0), (try blocks(a, text)).len);
    for ([_][]const u8{
        "hello\n@@ -0,0 +1 @@\n+x\n",
        "diff --git a b\n+++ c/x\n@@ -0,0 +1 @@\n+y\n",
        "diff --git a/x b/x\n+++ b/x\n@@ broken\n+y\n@@ -a +1 @@\n+z\n@@ -1 +1\n+w\n",
        "",
        "\n\n\n",
    }) |junk| {
        errdefer std.debug.print("{s}\n", .{junk});
        try testing.expectEqual(@as(usize, 0), (try blocks(a, junk)).len);
    }
}

test "M4b-2 R9: 4,096 blocks are kept; one more is error.TooManyBlocks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, "diff --git a/t b/t\n--- a/t\n+++ b/t\n");
    for (0..max_blocks) |i| try text.print(a, "@@ -{d} +{d} @@\n-a\n+b\n", .{ i + 1, i + 1 });
    try testing.expectEqual(@as(usize, max_blocks), (try blocks(a, text.items)).len);
    try text.appendSlice(a, "@@ -9999 +9999 @@\n-a\n+b\n");
    try testing.expectError(error.TooManyBlocks, blocks(a, text.items));
}

test "M4b-2 R9: the guard passes when every block is in its file as whole lines, moved or not" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    try tmp.dir.createDirPath(testing.io, "src");
    // The test block moved below new code, in the same file as the code (as in Zig).
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/t.zig", .data = "const x = 1;\n\nfn f() !void {}\n\ntest \"one\" {\n    try f();\n}\n" });
    // A last line without `\n` counts as a line.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "last.txt", .data = "a\nb" });
    const list = [_]Block{
        .{ .path = "src/t.zig", .lines = &.{ "test \"one\" {", "    try f();", "}" } },
        .{ .path = "src/t.zig", .lines = &.{"fn f() !void {}"} },
        .{ .path = "last.txt", .lines = &.{ "a", "b" } },
    };
    const g = try guard(a, testing.io, dir, &list, &no_cancel);
    try testing.expect(g.ok);
    try testing.expectEqualStrings("", g.message);
    try testing.expect((try guard(a, testing.io, dir, &.{}, &no_cancel)).ok);
    // Part of a line is not a line.
    try testing.expect(!(try guard(a, testing.io, dir, &.{.{ .path = "src/t.zig", .lines = &.{"try f();"} }}, &no_cancel)).ok);
}

test "M4b-2 R9: the guard fails for a changed line, a missing file, one over 4 MiB, a symlink, a symlinked folder, a folder and a path out of the tree" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "t.zig", .data = "test \"one\" {\n} \n" });
    try tmp.dir.createDirPath(testing.io, "real");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "real/u.zig", .data = "keep\n" });
    try tmp.dir.symLink(testing.io, "real/u.zig", "link.zig", .{});
    try tmp.dir.symLink(testing.io, "real", "sub", .{ .is_directory = true });
    const big = try a.alloc(u8, max_file_bytes + 1);
    @memset(big, 'x');
    @memcpy(big[0.."keep\n".len], "keep\n");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "big.txt", .data = big });
    // The file itself, by its real folder, is fine.
    try testing.expect((try guard(a, testing.io, dir, &.{.{ .path = "real/u.zig", .lines = &.{"keep"} }}, &no_cancel)).ok);
    for ([_]Block{
        .{ .path = "t.zig", .lines = &.{ "test \"one\" {", "}" } },
        .{ .path = "gone.zig", .lines = &.{"keep"} },
        .{ .path = "big.txt", .lines = &.{"keep"} },
        .{ .path = "link.zig", .lines = &.{"keep"} },
        .{ .path = "sub/u.zig", .lines = &.{"keep"} },
        .{ .path = "real", .lines = &.{"keep"} },
        .{ .path = "../t.zig", .lines = &.{"keep"} },
        .{ .path = "real/../real/u.zig", .lines = &.{"keep"} },
        .{ .path = "real//u.zig", .lines = &.{"keep"} },
        .{ .path = "/etc/hosts", .lines = &.{"localhost"} },
    }) |b| {
        errdefer std.debug.print("{s}\n", .{b.path});
        const g = try guard(a, testing.io, dir, &.{b}, &no_cancel);
        try testing.expect(!g.ok);
        try testing.expectEqualStrings(try std.fmt.allocPrint(a, changed_text ++ "{s}", .{b.path}), g.message);
    }
}

test "M4b-2 R9: the guard's message names each file once, in diff order, at most 20, then how many more" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    var list: std.ArrayList(Block) = .empty;
    for (0..22) |i| {
        const path = try std.fmt.allocPrint(a, "f{d}.txt", .{i});
        try list.append(a, .{ .path = path, .lines = &.{"x"} });
        try list.append(a, .{ .path = path, .lines = &.{"y"} });
    }
    const g = try guard(a, testing.io, dir, list.items, &no_cancel);
    try testing.expect(!g.ok);
    var want: std.ArrayList(u8) = .empty;
    try want.appendSlice(a, changed_text);
    for (0..max_names) |i| try want.print(a, "{s}f{d}.txt", .{ if (i == 0) "" else ", ", i });
    try want.appendSlice(a, " and 2 more");
    try testing.expectEqualStrings(want.items, g.message);
}

test "C1 R34: the guard reads at most 262,144 lines of a file; one more counts as changed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    try testing.expectEqual(@as(usize, 262_144), max_file_lines);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "cap.txt", .data = try xLines(a, max_file_lines) });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "over.txt", .data = try xLines(a, max_file_lines + 1) });
    try testing.expect((try guard(a, testing.io, dir, &.{.{ .path = "cap.txt", .lines = &.{"x"} }}, &no_cancel)).ok);
    const g = try guard(a, testing.io, dir, &.{.{ .path = "over.txt", .lines = &.{"x"} }}, &no_cancel);
    try testing.expect(!g.ok);
    try testing.expectEqualStrings(changed_text ++ "over.txt", g.message);
}

test "C1 R34: a set cancel flag ends the guard within 100 ms, while splitting and while searching" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "big.txt", .data = try xLines(a, max_file_lines) });
    var cancel: std.atomic.Value(bool) = .init(true);
    const t0 = std.Io.Timestamp.now(testing.io, .awake).toMilliseconds();
    try testing.expectError(error.Cancelled, guard(a, testing.io, dir, &.{.{ .path = "big.txt", .lines = &.{ "x", "y" } }}, &cancel));
    try testing.expect(std.Io.Timestamp.now(testing.io, .awake).toMilliseconds() - t0 < 100);
    // Each loop looks at the flag on its own.
    try testing.expectError(error.Cancelled, fileLines(a, testing.io, dir, "big.txt", &cancel));
    cancel.store(false, .release);
    const lines = (try fileLines(a, testing.io, dir, "big.txt", &cancel)).?;
    try testing.expectEqual(@as(usize, max_file_lines), lines.len);
    cancel.store(true, .release);
    try testing.expectError(error.Cancelled, containsRun(lines, &.{ "x", "y" }, &cancel));
    // Unset, the search goes through every start position and finds no run.
    cancel.store(false, .release);
    try testing.expect(!(try containsRun(lines, &.{ "x", "y" }, &cancel)));
}

test "C1 R34: the line count matches the split: a last line without a newline counts, a final newline adds none" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const Case = struct { data: []const u8, lines: []const []const u8 };
    for ([_]Case{
        .{ .data = "", .lines = &.{} },
        .{ .data = "\n", .lines = &.{""} },
        .{ .data = "a", .lines = &.{"a"} },
        .{ .data = "a\n", .lines = &.{"a"} },
        .{ .data = "a\nb", .lines = &.{ "a", "b" } },
        .{ .data = "a\n\n", .lines = &.{ "a", "" } },
    }) |x| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "f.txt", .data = x.data });
        const got = (try fileLines(a, testing.io, dir, "f.txt", &no_cancel)).?;
        try testing.expectEqual(x.lines.len, got.len);
        for (x.lines, got) |want, have| try testing.expectEqualStrings(want, have);
    }
}
