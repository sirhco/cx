//! `apply_patch`: edits several files at once with a patch in the Codex format.
//!
//!     *** Begin Patch
//!     *** Add File: path          followed by `+` lines (the whole new file)
//!     *** Delete File: path
//!     *** Update File: path
//!     *** Move to: new/path       optional, right after Update File
//!     @@ optional context line    starts a hunk; ` ` keep, `-` remove, `+` add lines
//!     *** End of File             optional, after a hunk that must end at the file's end
//!     *** End Patch
//!
//! The patch text is model-supplied and untrusted: its size, line count, operation count,
//! and hunk count are capped, and the parser reports the first bad line instead of
//! guessing. A hunk applies only where its keep and remove lines match exactly one place
//! (exact first, then with trimmed whitespace), overlapping matches included; it never
//! picks the first of several. The search is linear in the file size per hunk (rolling
//! line hashes modulo the Mersenne prime 2^61 - 1).
//!
//! The tool validates every operation in memory (paths, read tracking, hunks, size caps)
//! before writing anything. Each file write is atomic (temp file + rename), but the patch
//! as a whole is not: if a write fails midway, the operations before it stay applied, and
//! the result lists which were applied and which were not.
const std = @import("std");
const builtin = @import("builtin");
const tool = @import("tool.zig");
const file_tools = @import("file_tools.zig");
const diagnose = @import("diagnose.zig");
const summary_mod = @import("summary.zig");

const Allocator = std.mem.Allocator;
const Context = tool.Context;
const Output = tool.Output;
const Tool = tool.Tool;

pub const Line = struct { kind: enum { keep, add, remove }, text: []const u8 };

pub const Hunk = struct {
    /// The `@@ <context>` text, or "" for a bare `@@`.
    context: []const u8,
    lines: []const Line,
    /// Followed by `*** End of File`: the hunk's keep and remove lines must end the file.
    end_of_file: bool = false,
};

pub const Op = union(enum) {
    add: struct { path: []const u8, content: []const u8 },
    delete: []const u8,
    update: struct { path: []const u8, move_to: ?[]const u8, hunks: []const Hunk },
};

/// Largest patch text accepted, in bytes.
pub const max_patch_bytes = 4 << 20;
/// Most lines in a patch.
pub const max_lines = 200_000;
/// Most file operations in a patch.
pub const max_ops = 256;
/// Most hunks in a patch, across all files. Each hunk scans the rest of its file once.
pub const max_hunks = 1024;
/// Largest patched file, in bytes: the `edit` limit, so the result can be read back.
pub const max_result_bytes = (10 << 20) - 1;
/// Most file content one `apply_patch` call holds in memory: the files it reads plus the
/// new contents it will write.
pub const max_plan_bytes = 64 << 20;
/// Longest diagnostic message, in bytes.
pub const max_message_bytes = 512;
/// Longest path or context echoed in a diagnostic, in bytes.
const max_echo_bytes = 120;

pub const ParseError = error{InvalidPatch} || Allocator.Error;
pub const ApplyError = error{ HunkNotFound, HunkAmbiguous, ContentTooLarge, ResultTooLarge } || Allocator.Error;

/// Why the last `parse` or `applyHunks` failed.
pub const Diag = struct {
    buf: [max_message_bytes]u8 = undefined,
    len: usize = 0,

    pub fn message(d: *const Diag) []const u8 {
        return d.buf[0..d.len];
    }

    fn set(d: *Diag, comptime fmt: []const u8, args: anytype) void {
        d.len = (std.fmt.bufPrint(&d.buf, fmt, args) catch blk: {
            d.buf[d.buf.len - 3 ..].* = "...".*;
            break :blk @as([]u8, &d.buf);
        }).len;
    }

    fn fail(d: *Diag, comptime fmt: []const u8, args: anytype) error{InvalidPatch} {
        d.set(fmt, args);
        return error.InvalidPatch;
    }
};

fn echo(s: []const u8) []const u8 {
    return s[0..@min(s.len, max_echo_bytes)];
}

/// Per-thread copy of the last `parse` / `applyHunks` diagnostics, for `lastError`. Code
/// that may run concurrently on one thread (fibers) passes its own `Diag` to `parseDiag`
/// and `applyHunksDiag` instead; the `apply_patch` tool does.
threadlocal var last: Diag = .{};

/// Why the last `parse` or `applyHunks` on this thread failed, e.g. "line 2: ..." or
/// "hunk 3: ...". Valid until the next call on this thread.
pub fn lastError() []const u8 {
    return last.message();
}

// ---------------------------------------------------------------- parse

/// `parseDiag` that keeps its diagnostics for `lastError`.
pub fn parse(arena: Allocator, text: []const u8) ParseError![]const Op {
    return parseDiag(arena, text, &last);
}

/// Parses a patch. The result points into `text` and `arena`. On `error.InvalidPatch`,
/// `diag` says which line and why.
pub fn parseDiag(arena: Allocator, text: []const u8, diag: *Diag) ParseError![]const Op {
    diag.len = 0;
    if (text.len > max_patch_bytes) return diag.fail("line 1: the patch is larger than {d} bytes", .{max_patch_bytes});
    if (std.mem.countScalar(u8, text, '\n') > max_lines)
        return diag.fail("line {d}: the patch has more than {d} lines", .{ max_lines + 1, max_lines });
    var p: Parser = .{ .arena = arena, .diag = diag };
    var it = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (it.next()) |raw| {
        if (it.index == null and raw.len == 0) break; // after the final newline
        n += 1;
        try p.line(n, raw);
    }
    return p.finish(n + 1);
}

/// A line that names a file.
pub const Header = struct {
    kind: enum { add, delete, update, move_to },
    /// The line's fixed part.
    prefix: []const u8,
    /// Empty when it is missing.
    path: []const u8,
};

/// Null for every other line. A blank after the colon is not needed.
pub fn header(line: []const u8) ?Header {
    if (!std.mem.startsWith(u8, line, "***")) return null;
    for ([_]Header{
        .{ .kind = .add, .prefix = "*** Add File:", .path = "" },
        .{ .kind = .delete, .prefix = "*** Delete File:", .path = "" },
        .{ .kind = .update, .prefix = "*** Update File:", .path = "" },
        .{ .kind = .move_to, .prefix = "*** Move to:", .path = "" },
    }) |h| if (std.mem.startsWith(u8, line, h.prefix)) {
        return .{ .kind = h.kind, .prefix = h.prefix, .path = std.mem.trim(u8, std.mem.trimEnd(u8, line[h.prefix.len..], " \t\r"), " \t") };
    };
    return null;
}

fn isHunkPrefix(c: u8) bool {
    return c == ' ' or c == '-' or c == '+';
}

/// The `@@` line's context. A unified-diff range header (`@@ -1,3 +1,4 @@ text`) keeps
/// only the text after it.
fn contextOf(after_at: []const u8) []const u8 {
    const t = std.mem.trim(u8, after_at, " \t\r");
    if (t.len > 0 and t[0] == '-') if (std.mem.indexOf(u8, t, "@@")) |e| {
        for (t[0..e]) |c| if (std.mem.indexOfScalar(u8, "-+0123456789, ", c) == null) return t;
        return std.mem.trim(u8, t[e + 2 ..], " \t\r");
    };
    return t;
}

const Parser = struct {
    arena: Allocator,
    diag: *Diag,
    state: enum { start, top, add, update_start, in_hunk, after_eof, done } = .start,
    ops: std.ArrayList(Op) = .empty,
    op_count: usize = 0,
    hunk_count: usize = 0,
    path: []const u8 = "",
    op_line: usize = 0,
    add_buf: std.ArrayList(u8) = .empty,
    move_to: ?[]const u8 = null,
    hunks: std.ArrayList(Hunk) = .empty,
    h_context: []const u8 = "",
    h_line: usize = 0,
    h_lines: std.ArrayList(Line) = .empty,

    fn line(p: *Parser, n: usize, raw: []const u8) ParseError!void {
        const m = std.mem.trimEnd(u8, raw, " \t\r");
        switch (p.state) {
            .start => {
                const t = std.mem.trimStart(u8, m, " \t");
                if (t.len == 0) return;
                if (std.mem.eql(u8, t, "*** Begin Patch")) {
                    p.state = .top;
                    return;
                }
                return p.diag.fail("line {d}: expected *** Begin Patch", .{n});
            },
            .done => {
                if (m.len == 0) return;
                return p.diag.fail("line {d}: unexpected text after *** End Patch", .{n});
            },
            .top => return p.top(n, m),
            .add => {
                if (raw.len > 0 and raw[0] == '+') {
                    try p.add_buf.appendSlice(p.arena, raw[1..]);
                    try p.add_buf.append(p.arena, '\n');
                    return;
                }
                try p.ops.append(p.arena, .{ .add = .{ .path = p.path, .content = p.add_buf.items } });
                p.state = .top;
                return p.top(n, m);
            },
            .update_start => {
                if (header(m)) |h| if (h.kind == .move_to) {
                    if (p.move_to != null) return p.diag.fail("line {d}: a second *** Move to", .{n});
                    p.move_to = try p.pathOf(n, h);
                    return;
                };
                if (std.mem.startsWith(u8, raw, "@@")) return p.startHunk(n, contextOf(raw[2..]));
                if (raw.len > 0 and isHunkPrefix(raw[0])) {
                    // Codex accepts a first hunk without its `@@` line.
                    try p.startHunk(n, "");
                    return p.hunkLine(raw, m);
                }
                if (m.len == 0) return;
                try p.endUpdate();
                return p.top(n, m);
            },
            .in_hunk => {
                if (std.mem.startsWith(u8, raw, "@@")) {
                    try p.endHunk(false);
                    return p.startHunk(n, contextOf(raw[2..]));
                }
                if (std.mem.eql(u8, m, "*** End of File")) {
                    try p.endHunk(true);
                    p.state = .after_eof;
                    return;
                }
                if (m.len == 0 or isHunkPrefix(raw[0])) return p.hunkLine(raw, m);
                if (std.mem.startsWith(u8, m, "***")) {
                    try p.endHunk(false);
                    try p.endUpdate();
                    return p.top(n, m);
                }
                return p.diag.fail("line {d}: expected a hunk line starting with ' ', '-', or '+', or @@", .{n});
            },
            .after_eof => {
                if (std.mem.startsWith(u8, raw, "@@")) return p.startHunk(n, contextOf(raw[2..]));
                if (std.mem.startsWith(u8, m, "***") and !std.mem.eql(u8, m, "*** End of File")) {
                    try p.endUpdate();
                    return p.top(n, m);
                }
                return p.diag.fail("line {d}: expected @@ or a new file operation after *** End of File", .{n});
            },
        }
    }

    /// A line between file operations: the next operation, `*** End Patch`, or blank.
    fn top(p: *Parser, n: usize, m: []const u8) ParseError!void {
        if (std.mem.eql(u8, m, "*** End Patch")) {
            if (p.ops.items.len == 0) return p.diag.fail("line {d}: the patch has no operations", .{n});
            p.state = .done;
            return;
        }
        if (m.len == 0) return;
        const h = header(m);
        if (h == null or h.?.kind == .move_to)
            return p.diag.fail("line {d}: expected *** Add File:, *** Delete File:, *** Update File:, or *** End Patch", .{n});
        try p.startOp(n, try p.pathOf(n, h.?));
        switch (h.?.kind) {
            .add => {
                p.add_buf = .empty;
                p.state = .add;
            },
            .delete => try p.ops.append(p.arena, .{ .delete = p.path }),
            .update => {
                p.move_to = null;
                p.hunks = .empty;
                p.state = .update_start;
            },
            .move_to => unreachable,
        }
    }

    fn pathOf(p: *Parser, n: usize, h: Header) ParseError![]const u8 {
        if (h.path.len == 0) return p.diag.fail("line {d}: missing path after {s}", .{ n, h.prefix });
        return h.path;
    }

    fn startOp(p: *Parser, n: usize, path: []const u8) ParseError!void {
        if (p.op_count == max_ops) return p.diag.fail("line {d}: the patch has more than {d} operations", .{ n, max_ops });
        p.op_count += 1;
        p.path = path;
        p.op_line = n;
    }

    fn startHunk(p: *Parser, n: usize, context: []const u8) ParseError!void {
        if (p.hunk_count == max_hunks) return p.diag.fail("line {d}: the patch has more than {d} hunks", .{ n, max_hunks });
        p.hunk_count += 1;
        p.h_context = context;
        p.h_line = n;
        p.h_lines = .empty;
        p.state = .in_hunk;
    }

    fn hunkLine(p: *Parser, raw: []const u8, m: []const u8) ParseError!void {
        // An empty line is an empty context line (editors strip the lone space).
        const l: Line = if (m.len == 0) .{ .kind = .keep, .text = "" } else .{
            .kind = switch (raw[0]) {
                ' ' => .keep,
                '-' => .remove,
                else => .add,
            },
            .text = raw[1..],
        };
        try p.h_lines.append(p.arena, l);
    }

    fn endHunk(p: *Parser, end_of_file: bool) ParseError!void {
        if (p.h_lines.items.len == 0) return p.diag.fail("line {d}: empty hunk", .{p.h_line});
        try p.hunks.append(p.arena, .{ .context = p.h_context, .lines = p.h_lines.items, .end_of_file = end_of_file });
    }

    fn endUpdate(p: *Parser) ParseError!void {
        if (p.hunks.items.len == 0 and p.move_to == null)
            return p.diag.fail("line {d}: Update File {s} has no hunks", .{ p.op_line, echo(p.path) });
        try p.ops.append(p.arena, .{ .update = .{ .path = p.path, .move_to = p.move_to, .hunks = p.hunks.items } });
        p.state = .top;
    }

    fn finish(p: *Parser, end_line: usize) ParseError![]const Op {
        return switch (p.state) {
            .done => p.ops.items,
            .start => p.diag.fail("line {d}: expected *** Begin Patch", .{end_line}),
            else => p.diag.fail("line {d}: missing *** End Patch", .{end_line}),
        };
    }
};

// ---------------------------------------------------------------- apply

/// `applyHunksDiag` that keeps its diagnostics for `lastError`.
pub fn applyHunks(gpa: Allocator, content: []const u8, hunks: []const Hunk) ApplyError![]u8 {
    return applyHunksDiag(gpa, content, hunks, &last);
}

/// `content` with `hunks` applied in order; the result is owned by `gpa`. Each hunk's keep
/// and remove lines must match exactly one place at or after the end of the previous
/// hunk, first comparing lines exactly (ignoring a trailing CR), then with surrounding
/// whitespace trimmed. A `@@ <context>` line, when it matches one line, moves the search
/// past it; a hunk with only added lines is inserted after its context line, or at the
/// end when it has none. Kept lines keep the file's text; added lines get the file's line
/// ending. A final newline is kept if the original had one (or was empty), and not added
/// otherwise. On `error.HunkNotFound` / `error.HunkAmbiguous`, `diag` names the hunk.
pub fn applyHunksDiag(gpa: Allocator, content: []const u8, hunks: []const Hunk, diag: *Diag) ApplyError![]u8 {
    diag.len = 0;
    if (content.len > std.math.maxInt(u32)) return error.ContentTooLarge;
    var text = try Text.init(gpa, content);
    defer text.deinit(gpa);
    const eol: []const u8 = if (std.mem.indexOfScalar(u8, content, '\n')) |i| (if (i > 0 and content[i - 1] == '\r') "\r\n" else "\n") else "\n";

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var old: std.ArrayList([]const u8) = .empty;
    defer old.deinit(gpa);
    var cursor: usize = 0;
    for (hunks, 1..) |h, k| {
        old.clearRetainingCapacity();
        for (h.lines) |l| if (l.kind != .add) try old.append(gpa, l.text);
        const at = try locate(gpa, &text, h, old.items, cursor, k, diag);
        try emit(gpa, &out, eol, content[text.starts[cursor]..text.starts[at]]);
        var j = at;
        for (h.lines) |l| switch (l.kind) {
            .keep => {
                try emit(gpa, &out, eol, text.raw(j));
                j += 1;
            },
            .remove => j += 1,
            .add => {
                try emit(gpa, &out, eol, stripCr(l.text));
                try out.appendSlice(gpa, eol);
            },
        };
        cursor = at + old.items.len;
        if (out.items.len > max_result_bytes) return error.ResultTooLarge;
    }
    try emit(gpa, &out, eol, content[text.starts[cursor]..]);
    const had_final_newline = content.len == 0 or content[content.len - 1] == '\n';
    if (!had_final_newline and out.items.len > 0 and out.items[out.items.len - 1] == '\n') {
        out.items.len -= 1;
        if (eol.len == 2 and out.items.len > 0 and out.items[out.items.len - 1] == '\r') out.items.len -= 1;
    }
    if (out.items.len > max_result_bytes) return error.ResultTooLarge;
    return out.toOwnedSlice(gpa);
}

/// Appends `bytes`, first ending a previous last line that had no line ending.
fn emit(gpa: Allocator, out: *std.ArrayList(u8), eol: []const u8, bytes: []const u8) !void {
    if (bytes.len == 0) return;
    if (out.items.len > 0 and out.items[out.items.len - 1] != '\n') try out.appendSlice(gpa, eol);
    try out.appendSlice(gpa, bytes);
}

/// The line index where hunk `k` applies.
fn locate(gpa: Allocator, text: *Text, h: Hunk, old: []const []const u8, cursor: usize, k: usize, diag: *Diag) ApplyError!usize {
    var from = cursor;
    if (h.context.len > 0) {
        const m = try text.search(gpa, &.{h.context}, cursor, false);
        switch (m.n) {
            0 => if (old.len == 0) {
                diag.set("hunk {d}: the @@ context line '{s}' was not found", .{ k, echo(h.context) });
                return error.HunkNotFound;
            },
            1 => from = m.at[0] + 1,
            else => if (old.len == 0) {
                diag.set("hunk {d}: the @@ context line '{s}' matches more than one place (lines {d}, {d}{s}); include unchanged lines around the insertion", .{ k, echo(h.context), m.at[0] + 1, m.at[1] + 1, if (m.more) ", ..." else "" });
                return error.HunkAmbiguous;
            },
        }
    }
    if (old.len == 0) return if (h.context.len > 0 and !h.end_of_file) from else text.count();
    const m = try text.search(gpa, old, from, h.end_of_file);
    switch (m.n) {
        0 => {
            diag.set("hunk {d}: the lines were not found; read the file again and copy them exactly", .{k});
            return error.HunkNotFound;
        },
        1 => return m.at[0],
        else => {
            diag.set("hunk {d}: the lines match more than one place (lines {d}, {d}{s}); add context lines to make it unique", .{ k, m.at[0] + 1, m.at[1] + 1, if (m.more) ", ..." else "" });
            return error.HunkAmbiguous;
        },
    }
}

fn stripCr(l: []const u8) []const u8 {
    return if (l.len > 0 and l[l.len - 1] == '\r') l[0 .. l.len - 1] else l;
}

const Pass = enum { exact, trimmed };

fn norm(comptime pass: Pass, l: []const u8) []const u8 {
    return switch (pass) {
        .exact => stripCr(l),
        .trimmed => std.mem.trim(u8, l, " \t\r\x0b\x0c"),
    };
}

// Polynomial hashing modulo the Mersenne prime 2^61 - 1 (unlike hashing modulo 2^64, it
// has no generic collision family such as Thue-Morse sequences).
const prime: u64 = (1 << 61) - 1;
const base: u64 = 0x1d3f_84a5_b6c7_e921 % prime;

fn mulMod(a: u64, b: u64) u64 {
    const x = @as(u128, a) * b;
    var r: u64 = @as(u64, @truncate(x & prime)) + @as(u64, @truncate(x >> 61));
    while (r >= prime) r -= prime;
    return r;
}

fn addMod(a: u64, b: u64) u64 {
    const r = a + b;
    return if (r >= prime) r - prime else r;
}

fn powMod(b: u64, e: usize) u64 {
    var r: u64 = 1;
    var x = b;
    var k = e;
    while (k > 0) : (k >>= 1) {
        if (k & 1 == 1) r = mulMod(r, x);
        x = mulMod(x, x);
    }
    return r;
}

fn lineHash(comptime pass: Pass, l: []const u8) u64 {
    return std.hash.Wyhash.hash(0x6378_7061_7463_68, norm(pass, l)) % prime;
}

/// Up to two match positions, and whether there were more.
const Matches = struct { n: usize = 0, at: [2]usize = undefined, more: bool = false };

/// The content's lines. Line `i` spans `starts[i]..starts[i + 1]`, including its line
/// ending; a final empty segment after a trailing newline is not a line.
const Text = struct {
    content: []const u8,
    starts: []u32,
    /// Per pass, lazily: `prefix[i]` is the rolling hash of lines `0..i`.
    prefix: [2]?[]u64 = .{ null, null },

    fn init(gpa: Allocator, content: []const u8) !Text {
        const nl = std.mem.countScalar(u8, content, '\n');
        const partial: usize = @intFromBool(content.len > 0 and content[content.len - 1] != '\n');
        const starts = try gpa.alloc(u32, nl + partial + 1);
        starts[0] = 0;
        var k: usize = 1;
        for (content, 0..) |c, i| if (c == '\n') {
            starts[k] = @intCast(i + 1);
            k += 1;
        };
        if (partial == 1) starts[k] = @intCast(content.len);
        return .{ .content = content, .starts = starts };
    }

    fn deinit(t: *Text, gpa: Allocator) void {
        for (t.prefix) |p| if (p) |s| gpa.free(s);
        gpa.free(t.starts);
    }

    fn count(t: *const Text) usize {
        return t.starts.len - 1;
    }

    /// Line `i` with its line ending, if any.
    fn raw(t: *const Text, i: usize) []const u8 {
        return t.content[t.starts[i]..t.starts[i + 1]];
    }

    /// Line `i` without its `\n` or `\r\n`.
    fn text(t: *const Text, i: usize) []const u8 {
        const r = t.raw(i);
        return stripCr(if (r.len > 0 and r[r.len - 1] == '\n') r[0 .. r.len - 1] else r);
    }

    fn prefixFor(t: *Text, gpa: Allocator, comptime pass: Pass) ![]const u64 {
        if (t.prefix[@backingInt(pass)]) |p| return p;
        const p = try gpa.alloc(u64, t.count() + 1);
        p[0] = 0;
        for (0..t.count()) |i| p[i + 1] = addMod(mulMod(p[i], base), lineHash(pass, t.text(i)));
        t.prefix[@backingInt(pass)] = p;
        return p;
    }

    /// Where `needle` matches at or after line `from` (only ending at the last line when
    /// `at_end`): the exact pass if it matches anywhere, else the trimmed pass.
    fn search(t: *Text, gpa: Allocator, needle: []const []const u8, from: usize, at_end: bool) !Matches {
        inline for (.{ Pass.exact, Pass.trimmed }) |pass| {
            const m = try t.searchPass(gpa, needle, from, at_end, pass);
            if (m.n > 0) return m;
        }
        return .{};
    }

    fn searchPass(t: *Text, gpa: Allocator, needle: []const []const u8, from: usize, at_end: bool, comptime pass: Pass) !Matches {
        var out: Matches = .{};
        const n = t.count();
        const len = needle.len;
        if (len == 0 or len > n or from > n - len) return out;
        const pre = try t.prefixFor(gpa, pass);
        var want: u64 = 0;
        for (needle) |l| want = addMod(mulMod(want, base), lineHash(pass, l));
        const top = powMod(base, len);
        var i = if (at_end) n - len else from;
        while (i <= n - len) : (i += 1) {
            const h = addMod(pre[i + len], prime - mulMod(pre[i], top));
            if (h != want or !t.windowEql(pass, i, needle)) continue;
            if (out.n == 2) {
                out.more = true;
                break;
            }
            out.at[out.n] = i;
            out.n += 1;
        }
        return out;
    }

    fn windowEql(t: *const Text, comptime pass: Pass, start: usize, needle: []const []const u8) bool {
        for (needle, start..) |l, i| if (!std.mem.eql(u8, norm(pass, t.text(i)), norm(pass, l))) return false;
        return true;
    }
};

// ---------------------------------------------------------------- tool

const schema =
    \\{"type":"object","properties":{"patch":{"type":"string","description":"The whole patch, from *** Begin Patch to *** End Patch"}},"required":["patch"]}
;

pub const apply_patch: Tool = .{
    .name = "apply_patch",
    .description =
    \\Add, delete, update, or move files with one patch:
    \\*** Begin Patch
    \\*** Add File: path/new.txt
    \\+first line of the new file
    \\*** Delete File: path/old.txt
    \\*** Update File: path/file.txt
    \\*** Move to: path/renamed.txt   (optional)
    \\@@ an unchanged line just above the change (optional)
    \\ unchanged line
    \\-removed line
    \\+added line
    \\*** End Patch
    \\Each hunk's unchanged and removed lines must match exactly one place in the file, after the previous hunk; add unchanged lines until they do. Files you update, delete, or overwrite must be read first. Every operation is checked before any file is written. One operation per file.
    ,
    .schema_json = schema,
    .effect = .write,
    .run = runApplyPatch,
};

const Args = struct { patch: []const u8 };

/// Tests set this to act between the two halves of a move.
var test_before_remove: ?*const fn (std.Io) void = null;

/// One validated operation, ready to write.
pub const Step = struct {
    op: Op,
    abs: []const u8,
    /// For a move: the destination.
    abs_dest: []const u8 = "",
    /// The new content (add, update, move), owned by `ctx.gpa` for updates.
    content: []const u8 = "",
    owned: bool = false,
    /// The file before a delete or update, in `ctx.arena`.
    old: []const u8 = "",
    /// The file to add, or the destination of a move, exists and is overwritten.
    replaces: bool = false,
    /// Bytes read from disk to validate the step.
    read_len: usize = 0,
};

pub const Plan = union(enum) { failed: Output, ok: []Step };

/// Parses the patch and checks every operation without writing. Also used by `preview`.
/// Free the steps with `freeSteps`.
pub fn plan(ctx: *Context, args: std.json.Value) !Plan {
    const a = try tool.decodeArgs(Args, ctx, args);
    if (a.patch.len > max_patch_bytes)
        return tool.invalid(ctx, "invalid arguments: patch is larger than {d} bytes", .{max_patch_bytes});
    var diag: Diag = .{};
    const ops = parseDiag(ctx.arena, a.patch, &diag) catch |e| switch (e) {
        error.InvalidPatch => return .{ .failed = try file_tools.failed(ctx, "invalid patch: {s}", .{diag.message()}) },
        else => return e,
    };

    // Resolve every path, and refuse two operations on one file: the second would be
    // validated against content the first replaces.
    const steps = try ctx.arena.alloc(Step, ops.len);
    var seen: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (ops, steps) |op, *s| {
        s.* = .{ .op = op, .abs = try file_tools.resolve(ctx, opPath(op)) };
        if (try claim(ctx, &seen, s.abs, opPath(op))) |o| return .{ .failed = o };
        if (op == .update) if (op.update.move_to) |dest| {
            s.abs_dest = try file_tools.resolve(ctx, dest);
            if (try claim(ctx, &seen, s.abs_dest, dest)) |o| return .{ .failed = o };
        };
    }

    var keep = false;
    defer if (!keep) freeSteps(ctx, steps);
    var held: usize = 0;
    for (steps) |*s| {
        if (try validate(ctx, s, &diag)) |o| return .{ .failed = o };
        held += s.read_len + s.content.len;
        if (held > max_plan_bytes)
            return .{ .failed = try file_tools.failed(ctx, "the patch touches more than {d} MiB of file content; split it into smaller patches", .{max_plan_bytes >> 20}) };
    }
    keep = true;
    return .{ .ok = steps };
}

pub fn freeSteps(ctx: *Context, steps: []const Step) void {
    for (steps) |s| if (s.owned) ctx.gpa.free(s.content);
}

fn runApplyPatch(ctx: *Context, args: std.json.Value) anyerror!Output {
    const steps = switch (try plan(ctx, args)) {
        .failed => |o| return o,
        .ok => |x| x,
    };
    defer freeSteps(ctx, steps);
    // LA R2: before the writes, while every old text can be had.
    const changed = try changedFiles(ctx, steps);

    var out: std.Io.Writer.Allocating = .init(ctx.arena);
    for (steps, 0..) |*s, i| {
        writeStep(ctx, s) catch |e| return stopped(ctx, steps, i, e, false);
        if (builtin.is_test and s.abs_dest.len > 0) if (test_before_remove) |hook| hook(ctx.io);
        if (s.abs_dest.len > 0) removeMoved(ctx, s.abs) catch |e| return stopped(ctx, steps, i, e, true);
        if (i > 0) try out.writer.writeByte('\n');
        try summary(&out.writer, s.op);
    }
    // M4a R21: every step was written. Before the deferred `freeSteps`.
    var files: std.ArrayList(tool.WrittenFile) = .empty;
    var gone: std.ArrayList([]const u8) = .empty;
    patchWritten(ctx.arena, steps, &files, &gone) catch return .{ .text = out.written(), .shown = shownOf(ctx, changed) };
    var result = diagnose.append(ctx, out.written(), files.items, gone.items, true);
    result.shown = shownOf(ctx, changed);
    return result;
}

/// LA R2: the most bytes one call holds for its counts: the plan's texts and the files its Adds
/// replace, together. The same cap as the plan's.
pub const max_replaced_bytes = max_plan_bytes;

/// LA R2: each step's file with its text before and after, as the card's diff has them (a
/// move: its source, with the text it gets; a deleted symlink: no lines). Null when out of
/// memory.
fn changedFiles(ctx: *Context, steps: []const Step) error{Canceled}!?[]const summary_mod.File {
    return changedFilesWith(ctx, steps, max_replaced_bytes);
}

/// `changedFiles` under `limit` bytes. The plan does not hold the text of a file that an Add
/// replaces, so that one is read here, but only while the plan's bytes and those read stay
/// within `limit`; past it, and for a file that cannot be read, `old` is null (the summary
/// is then `changed`).
pub fn changedFilesWith(ctx: *Context, steps: []const Step, limit: usize) error{Canceled}!?[]const summary_mod.File {
    var held: usize = 0;
    for (steps) |s| held +|= s.read_len + s.content.len;
    const files = ctx.arena.alloc(summary_mod.File, steps.len) catch return null;
    for (steps, files) |s, *f| {
        const old: ?[]const u8 = switch (s.op) {
            .add => if (!s.replaces) "" else if (held >= limit) null else try file_tools.replacedText(ctx, s.abs, opPath(s.op), limit - held),
            .delete => if (try removesLinkOnly(ctx, s.abs)) "" else s.old,
            .update => s.old,
        };
        if (s.op == .add) if (old) |o| {
            held += o.len;
        };
        f.* = .{ .abs = s.abs, .old = old, .new = s.content, .moved_to = if (s.abs_dest.len > 0) s.abs_dest else null };
    }
    return files;
}

/// A Delete of a symlink removes the link, not the file it leads to (as `preview.ofStep`).
fn removesLinkOnly(ctx: *Context, abs: []const u8) error{Canceled}!bool {
    const st = std.Io.Dir.cwd().statFile(ctx.io, abs, .{ .follow_symlinks = false }) catch |e| {
        if (e == error.Canceled) return error.Canceled;
        return false;
    };
    return st.kind == .sym_link;
}

/// LA R2: `<n> files +a −r` for the written steps; nothing when they could not be listed.
fn shownOf(ctx: *Context, changed: ?[]const summary_mod.File) tool.Shown {
    return summary_mod.ofChange(ctx, changed orelse return .{}, .patch);
}

/// M4a R21: the files `steps` wrote, in order (a move's destination with its text), and the
/// paths they removed (deleted files, moved sources).
fn patchWritten(a: std.mem.Allocator, steps: []const Step, files: *std.ArrayList(tool.WrittenFile), gone: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
    for (steps) |s| switch (s.op) {
        .add => try files.append(a, .{ .abs = s.abs, .text = s.content }),
        .delete => try gone.append(a, s.abs),
        .update => if (s.abs_dest.len > 0) {
            try files.append(a, .{ .abs = s.abs_dest, .text = s.content });
            try gone.append(a, s.abs);
        } else try files.append(a, .{ .abs = s.abs, .text = s.content }),
    };
}

fn opPath(op: Op) []const u8 {
    return switch (op) {
        .add => |x| x.path,
        .delete => |p| p,
        .update => |x| x.path,
    };
}

/// Fails if another operation already uses the file at `abs`. Paths are compared after
/// resolving symlinks (of the file, or of its parent directory when it does not exist).
fn claim(ctx: *Context, seen: *std.StringHashMapUnmanaged([]const u8), abs: []const u8, shown: []const u8) !?Output {
    const key = identity(ctx, abs) catch |e| switch (e) {
        error.OutOfMemory, error.Canceled => return e,
        else => abs,
    };
    const gop = try seen.getOrPut(ctx.arena, key);
    if (gop.found_existing)
        return try file_tools.failed(ctx, "invalid patch: {s} is the same file as {s}; use one operation per file", .{ shown, gop.value_ptr.* });
    gop.value_ptr.* = shown;
    return null;
}

fn identity(ctx: *Context, abs: []const u8) ![]const u8 {
    if (std.Io.Dir.realPathFileAbsoluteAlloc(ctx.io, abs, ctx.arena)) |r| return r else |e| switch (e) {
        error.OutOfMemory, error.Canceled => return e,
        else => {},
    }
    const dir = std.fs.path.dirnamePosix(abs) orelse return abs;
    const real_dir = try std.Io.Dir.realPathFileAbsoluteAlloc(ctx.io, dir, ctx.arena);
    return std.fs.path.join(ctx.arena, &.{ real_dir, std.fs.path.basenamePosix(abs) });
}

/// Checks one operation without writing, filling in its new content. Returns the failure
/// to report, or null.
fn validate(ctx: *Context, s: *Step, diag: *Diag) !?Output {
    switch (s.op) {
        .add => |x| {
            if (try checkTarget(ctx, s.abs, x.path, &s.replaces)) |o| return o;
            s.content = x.content;
        },
        .delete => |p| {
            const bytes = switch (try readExisting(ctx, s.abs, p)) {
                .bytes => |b| b,
                .failed => |o| return o,
            };
            s.read_len = bytes.len;
            s.old = bytes;
            ctx.reads.checkContent(ctx.io, s.abs, bytes) catch |e| return try file_tools.refusal(ctx, "delete", p, e);
        },
        .update => |x| {
            const bytes = switch (try readExisting(ctx, s.abs, x.path)) {
                .bytes => |b| b,
                .failed => |o| return o,
            };
            s.read_len = bytes.len;
            s.old = bytes;
            ctx.reads.checkContent(ctx.io, s.abs, bytes) catch |e| return try file_tools.refusal(ctx, "edit", x.path, e);
            if (x.move_to) |dest| if (try checkTarget(ctx, s.abs_dest, dest, &s.replaces)) |o| return o;
            if (x.hunks.len == 0) {
                s.content = bytes;
            } else {
                s.content = applyHunksDiag(ctx.gpa, bytes, x.hunks, diag) catch |e| switch (e) {
                    error.HunkNotFound, error.HunkAmbiguous => return try file_tools.failed(ctx, "{s}: {s}", .{ x.path, diag.message() }),
                    error.ResultTooLarge, error.ContentTooLarge => return try file_tools.failed(ctx, "the patched {s} would be 10 MiB or larger", .{x.path}),
                    else => return e,
                };
                s.owned = true;
            }
        },
    }
    return null;
}

const Existing = union(enum) { bytes: []const u8, failed: Output };

/// The content of a file to update or delete, read with the `edit` size cap.
fn readExisting(ctx: *Context, abs: []const u8, shown: []const u8) !Existing {
    const bytes = file_tools.readAlloc(ctx, abs, shown) catch |e| return .{ .failed = try switch (e) {
        error.StreamTooLong => file_tools.failed(ctx, "file too large to patch (>10 MiB): {s}", .{shown}),
        error.FileNotFound => file_tools.failed(ctx, "file not found: {s}", .{shown}),
        error.IsDir => file_tools.failed(ctx, "{s} is a directory, not a file", .{shown}),
        error.NotRegularFile => file_tools.notRegular(ctx, shown),
        error.NotDir => file_tools.failed(ctx, "file not found: {s} (a parent is not a directory)", .{shown}),
        else => return e,
    } };
    return .{ .bytes = bytes };
}

/// Checks a file about to be created or replaced (Add File, Move to): fine when missing;
/// when it exists it must have been read and be unchanged, like `write`. Directories and
/// dangling symlinks are refused here so the write phase does not fail on them. Sets
/// `replaces` when a file is there.
fn checkTarget(ctx: *Context, abs: []const u8, shown: []const u8, replaces: *bool) !?Output {
    const st = std.Io.Dir.cwd().statFile(ctx.io, abs, .{}) catch |e| switch (e) {
        error.FileNotFound => return file_tools.missingLink(ctx, abs, shown),
        error.NotDir => return try file_tools.failed(ctx, "cannot create {s}: a parent is not a directory", .{shown}),
        else => return e,
    };
    if (st.kind == .directory) return try file_tools.failed(ctx, "{s} is a directory, not a file", .{shown});
    if (st.kind != .file) return try file_tools.notRegular(ctx, shown);
    ctx.reads.check(ctx.io, abs) catch |e| return try file_tools.refusal(ctx, "write", shown, e);
    replaces.* = true;
    return null;
}

/// Writes one validated step (for a move, the destination; the caller removes the source).
/// Written files are recorded as read, so a follow-up patch needs no re-read.
fn writeStep(ctx: *Context, s: *const Step) !void {
    switch (s.op) {
        .delete => try file_tools.deleteFile(ctx, s.abs),
        .add, .update => {
            const target = if (s.abs_dest.len > 0) s.abs_dest else s.abs;
            try file_tools.writeFileAtomic(ctx, target, s.content);
            try ctx.reads.record(ctx.io, target, s.content);
        },
    }
}

/// Removes the source of a move whose destination is written. A cancel waits until it is done,
/// so that it never leaves both files; the next wait reports it.
fn removeMoved(ctx: *Context, abs: []const u8) !void {
    const was = ctx.io.swapCancelProtection(.blocked);
    defer _ = ctx.io.swapCancelProtection(was);
    return file_tools.deleteFile(ctx, abs);
}

fn summary(w: *std.Io.Writer, op: Op) !void {
    switch (op) {
        .add => |x| try w.print("A {s}", .{x.path}),
        .delete => |p| try w.print("D {s}", .{p}),
        .update => |x| if (x.move_to) |dest| try w.print("R {s} -> {s}", .{ x.path, dest }) else try w.print("M {s}", .{x.path}),
    }
}

/// The result when the write phase fails at step `i`. Earlier steps stay applied (each
/// was atomic on its own); nothing is rolled back. `moved` means step `i` wrote its move
/// destination but could not remove the source. A cancel of the task gives a cancelled result
/// that still lists what was applied.
fn stopped(ctx: *Context, steps: []const Step, i: usize, err: anyerror, moved: bool) !Output {
    var out: std.Io.Writer.Allocating = .init(ctx.arena);
    const w = &out.writer;
    const refused = err == error.PathDenied;
    const why = if (refused and ctx.arg_error.len > 0) ctx.arg_error else @errorName(err);
    try w.print("apply_patch stopped at operation {d} ({s}): ", .{ i + 1, opPath(steps[i].op) });
    if (moved) {
        try w.print("wrote {s} but could not remove the original ({s})", .{ steps[i].op.update.move_to.?, why });
    } else {
        try w.writeAll(why);
    }
    try w.writeAll("; earlier operations stay applied (no rollback)\napplied:");
    const done = if (moved) i + 1 else i;
    if (done == 0) try w.writeAll("\n(none)");
    for (steps[0..done], 0..) |s, k| {
        try w.writeByte('\n');
        try summary(w, s.op);
        if (moved and k == i) try w.print(" (copy only; {s} remains)", .{opPath(s.op)});
    }
    try w.writeAll("\nnot applied:");
    if (done == steps.len) try w.writeAll("\n(none)");
    for (steps[done..]) |s| {
        try w.writeByte('\n');
        try summary(w, s.op);
    }
    if (err != error.Canceled) return .{ .text = out.written(), .status = if (refused) .denied else .failed };
    ctx.task_canceled = true;
    return .{ .text = out.written(), .status = .cancelled };
}

// ---------------------------------------------------------------- tests

const registry = @import("registry.zig");
const TestEnv = registry.TestEnv;
const Registry = registry.Registry;
const chat = @import("../shared/shared.zig").chat;

test "parse and apply an update with two hunks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ops = try parse(arena.allocator(),
        \\*** Begin Patch
        \\*** Update File: a.txt
        \\@@
        \\ one
        \\-two
        \\+TWO
        \\@@
        \\ four
        \\+five
        \\*** End Patch
    );
    try std.testing.expectEqual(@as(usize, 1), ops.len);
    const out = try applyHunks(std.testing.allocator, "one\ntwo\nthree\nfour\n", ops[0].update.hunks);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("one\nTWO\nthree\nfour\nfive\n", out);
}

test "add and delete ops parse; malformed patch reports a line" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ops = try parse(arena.allocator(), "*** Begin Patch\n*** Add File: n.txt\n+hi\n*** Delete File: old.txt\n*** End Patch\n");
    try std.testing.expectEqualStrings("hi\n", ops[0].add.content);
    try std.testing.expectEqualStrings("old.txt", ops[1].delete);
    try std.testing.expectError(error.InvalidPatch, parse(arena.allocator(), "*** Begin Patch\n*** Frobnicate: x\n*** End Patch\n"));
    try std.testing.expect(std.mem.indexOf(u8, lastError(), "line 2") != null);
}

test "parse: move, context, end of file, a first hunk without @@, and errors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ops = try parse(a, "\n*** Begin Patch\r\n*** Update File: a\n*** Move to: b\n@@ fn main\n-x\n+y\n*** End of File\n*** Update File: c\n -k\n+z\n\n*** End Patch\n\n");
    try std.testing.expectEqual(@as(usize, 2), ops.len);
    try std.testing.expectEqualStrings("b", ops[0].update.move_to.?);
    try std.testing.expectEqualStrings("fn main", ops[0].update.hunks[0].context);
    try std.testing.expect(ops[0].update.hunks[0].end_of_file);
    try std.testing.expectEqual(@as(usize, 1), ops[1].update.hunks.len);
    // An empty line inside a hunk is an empty context line, as in Codex.
    try std.testing.expectEqual(@as(usize, 3), ops[1].update.hunks[0].lines.len);

    var d: Diag = .{};
    const cases = [_]struct { text: []const u8, want: []const u8 }{
        .{ .text = "", .want = "line 1: expected *** Begin Patch" },
        .{ .text = "*** Begin Patch\n*** Add File: x\n+a\n", .want = "line 4: missing *** End Patch" },
        .{ .text = "*** Begin Patch\n*** End Patch\n", .want = "line 2: the patch has no operations" },
        .{ .text = "*** Begin Patch\n*** Update File: x\n*** End Patch\n", .want = "line 2: Update File x has no hunks" },
        .{ .text = "*** Begin Patch\n*** Update File: x\n@@\n*** End Patch\n", .want = "line 3: empty hunk" },
        .{ .text = "*** Begin Patch\n*** Add File: \n*** End Patch\n", .want = "line 2: missing path" },
        .{ .text = "*** Begin Patch\n*** Update File: x\n@@\n?x\n*** End Patch\n", .want = "line 4: expected a hunk line" },
        .{ .text = "*** Begin Patch\n*** Delete File: x\n*** End Patch\ntrailing\n", .want = "line 4: unexpected text after *** End Patch" },
        .{ .text = "*** Begin Patch\n*** Update File: x\n@@\n-a\n*** End of File\n-b\n*** End Patch\n", .want = "line 6: expected @@ or a new file operation after *** End of File" },
    };
    for (cases) |c| {
        try std.testing.expectError(error.InvalidPatch, parseDiag(a, c.text, &d));
        try std.testing.expect(std.mem.startsWith(u8, d.message(), c.want));
    }
}

test "parse caps size, lines, and operations" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: Diag = .{};
    const big = try a.alloc(u8, max_patch_bytes + 1);
    @memset(big, '\n');
    try std.testing.expectError(error.InvalidPatch, parseDiag(a, big, &d));
    try std.testing.expect(std.mem.indexOf(u8, d.message(), "larger than") != null);
    var text: std.Io.Writer.Allocating = .init(a);
    try text.writer.writeAll("*** Begin Patch\n");
    for (0..max_ops + 1) |i| try text.writer.print("*** Delete File: f{d}\n", .{i});
    try text.writer.writeAll("*** End Patch\n");
    try std.testing.expectError(error.InvalidPatch, parseDiag(a, text.written(), &d));
    try std.testing.expect(std.mem.indexOf(u8, d.message(), "operations") != null);
    const many = try a.alloc(u8, (max_lines + 1) * 2);
    for (many, 0..) |*c, i| c.* = if (i % 2 == 0) '+' else '\n';
    const lines = try std.mem.concat(a, u8, &.{ "*** Begin Patch\n*** Add File: x\n", many, "*** End Patch\n" });
    try std.testing.expectError(error.InvalidPatch, parseDiag(a, lines, &d));
    try std.testing.expect(std.mem.indexOf(u8, d.message(), "lines") != null);
}

fn applyText(content: []const u8, patch_text: []const u8) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const ops = try parse(arena.allocator(), patch_text);
    return applyHunks(std.testing.allocator, content, ops[0].update.hunks);
}

fn expectApplied(content: []const u8, patch_text: []const u8, want: []const u8) !void {
    const out = try applyText(content, patch_text);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings(want, out);
}

test "applyHunks: insertion after context and at the end, end of file, trimmed fallback" {
    try expectApplied("a\nb\nc\n", "*** Begin Patch\n*** Update File: f\n@@ b\n+new\n*** End Patch\n", "a\nb\nnew\nc\n");
    try expectApplied("a\nb\n", "*** Begin Patch\n*** Update File: f\n@@\n+z\n*** End Patch\n", "a\nb\nz\n");
    try expectApplied("x\ny\nx\n", "*** Begin Patch\n*** Update File: f\n@@\n-x\n+X\n*** End of File\n*** End Patch\n", "x\ny\nX\n");
    // Whitespace differences match through the trimmed pass; kept lines keep the file's text.
    try expectApplied("  if a {\n    b();\n  }\n", "*** Begin Patch\n*** Update File: f\n@@\n if a {\n-b();\n+c();\n }\n*** End Patch\n", "  if a {\nc();\n  }\n");
    // The context narrows the search: `x` is unique after `fn two`.
    try expectApplied("fn one\nx\nfn two\nx\n", "*** Begin Patch\n*** Update File: f\n@@ fn two\n-x\n+y\n*** End Patch\n", "fn one\nx\nfn two\ny\n");
    // The second hunk searches after the first.
    try expectApplied("a\nx\nb\nx\n", "*** Begin Patch\n*** Update File: f\n@@\n a\n-x\n+X\n@@\n-x\n+Y\n*** End Patch\n", "a\nX\nb\nY\n");
}

test "applyHunks: line endings and the final newline are kept" {
    try expectApplied("a\r\nb\r\nc\r\n", "*** Begin Patch\n*** Update File: f\n@@\n a\n-b\n+B\n+B2\n*** End Patch\n", "a\r\nB\r\nB2\r\nc\r\n");
    try expectApplied("a\nb", "*** Begin Patch\n*** Update File: f\n@@\n-b\n+c\n*** End Patch\n", "a\nc");
    try expectApplied("a", "*** Begin Patch\n*** Update File: f\n@@\n+b\n*** End Patch\n", "a\nb");
    try expectApplied("", "*** Begin Patch\n*** Update File: f\n@@\n+b\n*** End Patch\n", "b\n");
    try expectApplied("a\n", "*** Begin Patch\n*** Update File: f\n@@\n-a\n*** End Patch\n", "");
}

test "applyHunks: misses and ambiguity, overlapping included, are errors with the hunk number" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.HunkNotFound, applyText("a\nb\n", "*** Begin Patch\n*** Update File: f\n@@\n a\n@@\n-zzz\n*** End Patch\n"));
    try std.testing.expect(std.mem.startsWith(u8, lastError(), "hunk 2: "));
    // "a\na" occurs twice (overlapping) in "a\na\na": never the first.
    try std.testing.expectError(error.HunkAmbiguous, applyText("a\na\na\n", "*** Begin Patch\n*** Update File: f\n@@\n-a\n-a\n+b\n*** End Patch\n"));
    try std.testing.expectEqualStrings("hunk 1: the lines match more than one place (lines 1, 2); add context lines to make it unique", lastError());
    // Ambiguous in the trimmed pass too.
    try std.testing.expectError(error.HunkAmbiguous, applyText(" a\na \n", "*** Begin Patch\n*** Update File: f\n@@\n-a\n*** End Patch\n"));
    try std.testing.expectError(error.HunkNotFound, applyText("a\n", "*** Begin Patch\n*** Update File: f\n@@ nope\n+b\n*** End Patch\n"));
    try std.testing.expect(std.mem.indexOf(u8, lastError(), "context") != null);
    try std.testing.expectError(error.HunkAmbiguous, applyText("c\nc\n", "*** Begin Patch\n*** Update File: f\n@@ c\n+b\n*** End Patch\n"));
    var d: Diag = .{};
    try std.testing.expectError(error.HunkNotFound, applyHunksDiag(gpa, "a\n", &.{.{ .context = "", .lines = &.{.{ .kind = .remove, .text = "q" }} }}, &d));
    try std.testing.expectEqualStrings("hunk 1: the lines were not found; read the file again and copy them exactly", d.message());
}

test "applyHunks: adversarial content stays linear" {
    const gpa = std.testing.allocator;
    // 1 MiB of "a\n" against a 32k-line hunk that matches every window but the last line.
    const content = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(content);
    for (content, 0..) |*c, i| c.* = if (i % 2 == 0) 'a' else '\n';
    const lines = try gpa.alloc(Line, 32 << 10);
    defer gpa.free(lines);
    for (lines) |*l| l.* = .{ .kind = .remove, .text = "a" };
    lines[lines.len - 1].text = "b";
    var d: Diag = .{};
    try std.testing.expectError(error.HunkNotFound, applyHunksDiag(gpa, content, &.{.{ .context = "", .lines = lines }}, &d));
}

fn readAll(t: *TestEnv, reg: *const Registry, paths: []const []const u8) void {
    for (paths) |p| {
        const args = std.fmt.allocPrint(t.ctx.arena, "{{\"path\":\"{s}\"}}", .{p}) catch unreachable;
        _ = reg.execute(&t.ctx, .{ .id = "r", .name = "read", .args_json = args });
    }
}

fn runPatch(t: *TestEnv, reg: *const Registry, comptime p: []const u8) chat.ToolResult {
    return reg.execute(&t.ctx, .{ .id = "p", .name = "apply_patch", .args_json = "{\"patch\":\"" ++ p ++ "\"}" });
}

fn exists(t: *TestEnv, rel: []const u8) bool {
    const full = std.fs.path.join(t.ctx.arena, &.{ "repo", rel }) catch unreachable;
    _ = t.tmp.dir.statFile(std.testing.io, full, .{}) catch return false;
    return true;
}

test "apply_patch tool is atomic: a failing hunk writes nothing" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    try t.writeProjectFile("a.txt", "x\n");
    try t.writeProjectFile("b.txt", "y\n");
    const reg = Registry.init(&file_tools.list);
    _ = reg.execute(&t.ctx, .{ .id = "1", .name = "read", .args_json = "{\"path\":\"a.txt\"}" });
    _ = reg.execute(&t.ctx, .{ .id = "2", .name = "read", .args_json = "{\"path\":\"b.txt\"}" });
    const p = "*** Begin Patch\\n*** Update File: a.txt\\n@@\\n-x\\n+X\\n*** Update File: b.txt\\n@@\\n-nomatch\\n+Z\\n*** End Patch\\n";
    const r = reg.execute(&t.ctx, .{ .id = "3", .name = "apply_patch", .args_json = "{\"patch\":\"" ++ p ++ "\"}" });
    try std.testing.expectEqual(chat.ToolStatus.failed, r.status);
    try std.testing.expectEqualStrings("x\n", try t.readProjectFile("a.txt"));
}

test "apply_patch adds, deletes, updates, and moves, one line per op" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const reg = Registry.init(&file_tools.list);
    try t.writeProjectFile("old.txt", "bye\n");
    try t.writeProjectFile("m.txt", "1\n2\n");
    try t.writeProjectFile("src.txt", "s\n");
    readAll(t, &reg, &.{ "old.txt", "m.txt", "src.txt" });
    const r = runPatch(t, &reg, "*** Begin Patch\\n*** Add File: d/new.txt\\n+hi\\n*** Delete File: old.txt\\n*** Update File: m.txt\\n@@\\n-2\\n+two\\n*** Update File: src.txt\\n*** Move to: dst/moved.txt\\n@@\\n-s\\n+S\\n*** End Patch");
    try std.testing.expectEqual(chat.ToolStatus.ok, r.status);
    try std.testing.expectEqualStrings("A d/new.txt\nD old.txt\nM m.txt\nR src.txt -> dst/moved.txt", r.content);
    try std.testing.expectEqualStrings("hi\n", try t.readProjectFile("d/new.txt"));
    try std.testing.expect(!exists(t, "old.txt"));
    try std.testing.expect(!exists(t, "src.txt"));
    try std.testing.expectEqualStrings("1\ntwo\n", try t.readProjectFile("m.txt"));
    try std.testing.expectEqualStrings("S\n", try t.readProjectFile("dst/moved.txt"));
    // Written files count as read: a follow-up patch needs no re-read.
    const r2 = runPatch(t, &reg, "*** Begin Patch\\n*** Update File: d/new.txt\\n@@\\n-hi\\n+ho\\n*** Update File: dst/moved.txt\\n@@\\n-S\\n+T\\n*** End Patch");
    try std.testing.expectEqual(chat.ToolStatus.ok, r2.status);
    try std.testing.expectEqualStrings("ho\n", try t.readProjectFile("d/new.txt"));
}

test "apply_patch refuses unread, stale, and existing targets; nothing is written" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const reg = Registry.init(&file_tools.list);
    try t.writeProjectFile("a.txt", "a\n");
    try t.writeProjectFile("b.txt", "b\n");
    const add_ok = "*** Add File: fresh.txt\\n+f\\n";
    // Update of an unread file: the same message as edit.
    const r1 = runPatch(t, &reg, "*** Begin Patch\\n" ++ add_ok ++ "*** Update File: a.txt\\n@@\\n-a\\n+A\\n*** End Patch");
    try std.testing.expectEqualStrings("refusing to edit a.txt: read it first", r1.content);
    // Delete of an unread file.
    const r2 = runPatch(t, &reg, "*** Begin Patch\\n" ++ add_ok ++ "*** Delete File: a.txt\\n*** End Patch");
    try std.testing.expectEqualStrings("refusing to delete a.txt: read it first", r2.content);
    // Add onto an existing, unread file.
    const r3 = runPatch(t, &reg, "*** Begin Patch\\n" ++ add_ok ++ "*** Add File: b.txt\\n+x\\n*** End Patch");
    try std.testing.expectEqualStrings("refusing to write b.txt: read it first", r3.content);
    // Move onto an existing, unread file.
    readAll(t, &reg, &.{"a.txt"});
    const r4 = runPatch(t, &reg, "*** Begin Patch\\n" ++ add_ok ++ "*** Update File: a.txt\\n*** Move to: b.txt\\n*** End Patch");
    try std.testing.expectEqualStrings("refusing to write b.txt: read it first", r4.content);
    // Stale: changed since read.
    try t.writeProjectFile("a.txt", "changed\n");
    const r5 = runPatch(t, &reg, "*** Begin Patch\\n" ++ add_ok ++ "*** Update File: a.txt\\n@@\\n-changed\\n+A\\n*** End Patch");
    try std.testing.expectEqualStrings("refusing to edit a.txt: it changed on disk since you read it; read it again", r5.content);
    // Missing files and directories.
    const r6 = runPatch(t, &reg, "*** Begin Patch\\n" ++ add_ok ++ "*** Delete File: nope.txt\\n*** End Patch");
    try std.testing.expectEqualStrings("file not found: nope.txt", r6.content);
    try t.writeProjectFile("dir/x", "");
    const r7 = runPatch(t, &reg, "*** Begin Patch\\n" ++ add_ok ++ "*** Add File: dir\\n+x\\n*** End Patch");
    try std.testing.expectEqualStrings("dir is a directory, not a file", r7.content);
    try std.testing.expect(!exists(t, "fresh.txt"));
    try std.testing.expectEqualStrings("b\n", try t.readProjectFile("b.txt"));
    // Once read, an existing file can be replaced by Add File and be a Move target.
    readAll(t, &reg, &.{ "a.txt", "b.txt" });
    const r8 = runPatch(t, &reg, "*** Begin Patch\\n*** Update File: a.txt\\n*** Move to: b.txt\\n*** End Patch");
    try std.testing.expectEqualStrings("R a.txt -> b.txt", r8.content);
    try std.testing.expectEqualStrings("changed\n", try t.readProjectFile("b.txt"));
}

test "apply_patch rejects two ops on one file and invalid patches" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const reg = Registry.init(&file_tools.list);
    try t.writeProjectFile("a.txt", "a\n");
    readAll(t, &reg, &.{"a.txt"});
    const r1 = runPatch(t, &reg, "*** Begin Patch\\n*** Update File: a.txt\\n@@\\n-a\\n+b\\n*** Update File: ./x/../a.txt\\n@@\\n-b\\n+c\\n*** End Patch");
    try std.testing.expectEqualStrings("invalid patch: ./x/../a.txt is the same file as a.txt; use one operation per file", r1.content);
    const r2 = runPatch(t, &reg, "*** Begin Patch\\n*** Add File: n.txt\\n+n\\n*** Update File: a.txt\\n*** Move to: n.txt\\n*** End Patch");
    try std.testing.expectEqual(chat.ToolStatus.failed, r2.status);
    try std.testing.expect(std.mem.indexOf(u8, r2.content, "same file") != null);
    const r3 = runPatch(t, &reg, "*** Begin Patch\\n*** Update File: a.txt\\n*** Move to: a.txt\\n*** End Patch");
    try std.testing.expect(std.mem.indexOf(u8, r3.content, "same file") != null);
    const r4 = runPatch(t, &reg, "*** Begin Patch\\n*** Bogus\\n*** End Patch");
    try std.testing.expect(std.mem.startsWith(u8, r4.content, "invalid patch: line 2: "));
    const r5 = runPatch(t, &reg, "*** Begin Patch\\n*** Update File: a.txt\\n@@\\n-zz\\n+b\\n*** End Patch");
    try std.testing.expectEqualStrings("a.txt: hunk 1: the lines were not found; read the file again and copy them exactly", r5.content);
    try std.testing.expectEqualStrings("a\n", try t.readProjectFile("a.txt"));
    try std.testing.expect(!exists(t, "n.txt"));
}

test "apply_patch reports which ops were applied when a write fails midway" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const io = std.testing.io;
    const reg = Registry.init(&file_tools.list);
    try t.writeProjectFile("ro/keep", "");
    // Without `iterate` Linux opens the directory O_PATH, where fchmod fails.
    var d = try t.tmp.dir.openDir(io, "repo/ro", .{ .iterate = true });
    try d.setPermissions(io, .fromMode(0o555));
    d.close(io);
    defer if (t.tmp.dir.openDir(io, "repo/ro", .{ .iterate = true })) |dd| {
        var dm = dd;
        dm.setPermissions(io, .fromMode(0o755)) catch {};
        dm.close(io);
    } else |_| {};
    // Running as root ignores the mode; nothing to test then.
    if (t.tmp.dir.createFile(io, "repo/ro/probe", .{})) |f| {
        f.close(io);
        return;
    } else |_| {}
    const r = runPatch(t, &reg, "*** Begin Patch\\n*** Add File: ok.txt\\n+ok\\n*** Add File: ro/new.txt\\n+x\\n*** Add File: later.txt\\n+l\\n*** End Patch");
    try std.testing.expectEqual(chat.ToolStatus.failed, r.status);
    try std.testing.expect(std.mem.startsWith(u8, r.content, "apply_patch stopped at operation 2 (ro/new.txt): "));
    try std.testing.expect(std.mem.indexOf(u8, r.content, "\napplied:\nA ok.txt\nnot applied:\nA ro/new.txt\nA later.txt") != null);
    try std.testing.expectEqualStrings("ok\n", try t.readProjectFile("ok.txt"));
    try std.testing.expect(!exists(t, "later.txt"));
}

test "apply_patch caps the file content one patch holds in memory" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const reg = Registry.init(&file_tools.list);
    // Four 9 MiB files, each read and rewritten: 72 MiB held, over the 64 MiB cap.
    const big = try t.ctx.arena.alloc(u8, 9 << 20);
    @memset(big, 'x');
    big[0] = '\n';
    const names = [_][]const u8{ "b0", "b1", "b2", "b3" };
    for (names) |n| try t.writeProjectFile(n, big);
    readAll(t, &reg, &names);
    const r = runPatch(t, &reg, "*** Begin Patch\\n*** Update File: b0\\n@@\\n+a\\n*** Update File: b1\\n@@\\n+a\\n*** Update File: b2\\n@@\\n+a\\n*** Update File: b3\\n@@\\n+a\\n*** End Patch");
    try std.testing.expectEqualStrings("the patch touches more than 64 MiB of file content; split it into smaller patches", r.content);
    try std.testing.expectEqual(big.len, (try t.readProjectFile("b3")).len);
}

test "apply_patch caps the patch size" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const reg = Registry.init(&file_tools.list);
    const body = try t.ctx.arena.alloc(u8, max_patch_bytes + 1);
    @memset(body, 'a');
    const args = try std.mem.concat(t.ctx.arena, u8, &.{ "{\"patch\":\"", body, "\"}" });
    const r = reg.execute(&t.ctx, .{ .id = "1", .name = "apply_patch", .args_json = args });
    try std.testing.expectEqual(chat.ToolStatus.failed, r.status);
    try std.testing.expect(std.mem.indexOf(u8, r.content, "larger than") != null);
}

test "fuzz: patch_apply" {
    const Probe = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var p: [512]u8 = undefined;
            var c: [128]u8 = undefined;
            const pl = smith.slice(&p);
            const cl = smith.slice(&c);
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            var d: Diag = .{};
            const ops = parseDiag(arena.allocator(), p[0..pl], &d) catch {
                try std.testing.expect(d.message().len > 0);
                return;
            };
            try std.testing.expect(ops.len >= 1);
            for (ops) |op| if (op == .update) {
                const out = applyHunksDiag(std.testing.allocator, c[0..cl], op.update.hunks, &d) catch {
                    try std.testing.expect(d.message().len > 0);
                    continue;
                };
                std.testing.allocator.free(out);
            };
        }
    };
    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{"*** Begin Patch\n*** Update File: a\n@@\n-a\n+b\n*** End Patch\n"}) ++ @import("fuzz_corpus").patch_apply.*) });
}

test "a cancel in the middle of a move finishes the move, then stops the patch" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const io = std.testing.io;
    try t.writeProjectFile("a.txt", "one\n");
    const S = struct {
        var half: std.Io.Event = .unset;
        fn wait(i: std.Io) void {
            half.set(i);
            const was = i.swapCancelProtection(.blocked);
            defer _ = i.swapCancelProtection(was);
            i.sleep(.fromMilliseconds(150), .awake) catch {};
        }
        fn go(env: *TestEnv) chat.ToolResult {
            const reg = Registry.init(&file_tools.list);
            _ = reg.execute(&env.ctx, .{ .id = "1", .name = "read", .args_json = "{\"path\":\"a.txt\"}" });
            return reg.execute(&env.ctx, .{ .id = "2", .name = "apply_patch", .args_json =
                \\{"patch":"*** Begin Patch\n*** Update File: a.txt\n*** Move to: b.txt\n@@\n-one\n+two\n*** Add File: c.txt\n+c\n*** End Patch"}
            });
        }
    };
    S.half = .unset;
    test_before_remove = S.wait;
    defer test_before_remove = null;
    var fut = try io.concurrent(S.go, .{t});
    S.half.waitUncancelable(io);
    const r = fut.cancel(io);
    try std.testing.expectEqual(chat.ToolStatus.cancelled, r.status);
    try std.testing.expect(t.ctx.task_canceled);
    try std.testing.expect(std.mem.indexOf(u8, r.content, "applied:\nR a.txt -> b.txt\nnot applied:\nA c.txt") != null);
    try std.testing.expectEqualStrings("two\n", try t.readProjectFile("b.txt"));
    try std.testing.expectError(error.FileNotFound, t.readProjectFile("a.txt"));
    try std.testing.expectError(error.FileNotFound, t.readProjectFile("c.txt"));
}

test "LA R2: apply_patch reads replaced files only within its byte cap; past it the summary is changed" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const reg = Registry.init(&file_tools.list);
    try t.writeProjectFile("a.txt", "1\n2\n");
    try t.writeProjectFile("b.txt", "3\n");
    _ = reg.execute(&t.ctx, .{ .id = "1", .name = "read", .args_json = "{\"path\":\"a.txt\"}" });
    _ = reg.execute(&t.ctx, .{ .id = "2", .name = "read", .args_json = "{\"path\":\"b.txt\"}" });
    const args = try std.json.parseFromSliceLeaky(std.json.Value, t.ctx.arena, "{\"patch\":\"*** Begin Patch\\n*** Add File: a.txt\\n+x\\n*** Add File: b.txt\\n+y\\n*** End Patch\"}", .{});
    const steps = switch (try plan(&t.ctx, args)) {
        .failed => return error.PlanFailed,
        .ok => |x| x,
    };
    defer freeSteps(&t.ctx, steps);
    try std.testing.expect(steps[0].replaces and steps[1].replaces);
    // The plan holds 4 bytes (the two new texts); a.txt's 4 fit in 9, b.txt's 2 do not.
    const cut_off = (try changedFilesWith(&t.ctx, steps, 9)).?;
    try std.testing.expect(cut_off[0].old != null and cut_off[1].old == null);
    const over = shownOf(&t.ctx, cut_off);
    try std.testing.expectEqualStrings("changed", over.summary);
    try std.testing.expectEqual(@as(u32, 0), over.change.?.added);
    try std.testing.expectEqualStrings("a.txt", over.change.?.paths[0]);
    try std.testing.expectEqualStrings("b.txt", over.change.?.paths[1]);
    // Within the cap: a.txt −2 +1, b.txt −1 +1.
    try std.testing.expectEqualStrings("2 files +2 \u{2212}3", shownOf(&t.ctx, try changedFiles(&t.ctx, steps)).summary);
}
