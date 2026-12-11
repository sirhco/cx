//! Applies one `edit` call to file content. An exact substring match is tried first,
//! then line-window fallbacks, each comparing lines through its own normalizer. Every
//! strategy refuses to guess: when it matches more than one place, the result is
//! `error.Ambiguous` with the matching line numbers, never the first match.
//!
//! All inputs are model-supplied and untrusted. Sizes are capped, and every search is
//! linear in the content size (KMP for the exact search, rolling line hashes for the
//! windows), so adversarial text cannot stall a call.
const std = @import("std");

pub const Strategy = enum { exact, whitespace_normalized, indentation_insensitive, line_trimmed, unique_anchor };

pub const Applied = struct {
    /// Owned by the caller's `gpa`.
    text: []u8,
    strategy: Strategy,
    count: usize,
};

/// Longest `old` accepted, in bytes.
pub const max_old_bytes = 1 << 20;
/// Longest `new` accepted, in bytes.
pub const max_new_bytes = 4 << 20;
/// Largest edited result, in bytes: one below the 10 MiB `read` limit, so the edited
/// file can always be read back.
pub const max_result_bytes = (10 << 20) - 1;
/// Most match locations kept for an ambiguity report.
pub const max_reported_matches = 16;

pub const Error = error{ EmptyOld, NotFound, Ambiguous, OldTooLarge, NewTooLarge, ContentTooLarge, ResultTooLarge } || std.mem.Allocator.Error;

/// Where an ambiguous `old` matched: 1-based line numbers of the first
/// `max_reported_matches` matches, in order.
pub const Diagnostics = struct {
    buf: [max_reported_matches]usize = undefined,
    len: usize = 0,
    /// More matches exist than `lines()` lists.
    truncated: bool = false,
    /// The strategy that found more than one match.
    strategy: Strategy = .exact,

    pub fn lines(d: *const Diagnostics) []const usize {
        return d.buf[0..d.len];
    }

    /// Adds a match; returns false once the list is full (the caller stops scanning).
    fn add(d: *Diagnostics, line: usize) bool {
        if (d.len > 0 and d.buf[d.len - 1] == line) return true;
        if (d.len == max_reported_matches) {
            d.truncated = true;
            return false;
        }
        d.buf[d.len] = line;
        d.len += 1;
        return true;
    }
};

/// Per-thread copy of the last `apply` call's diagnostics, for `lastMatches`. Code that
/// may run concurrently on one thread (fibers) should call `applyDiag` with its own
/// `Diagnostics` instead; the `edit` tool does.
threadlocal var last: Diagnostics = .{};

/// The 1-based line numbers where the last `apply` on this thread found `old` when it
/// returned `error.Ambiguous`. Valid until the next `apply` on this thread.
pub fn lastMatches() []const usize {
    return last.lines();
}

/// `applyDiag` that keeps its diagnostics for `lastMatches`.
pub fn apply(gpa: std.mem.Allocator, content: []const u8, old: []const u8, new: []const u8, replace_all: bool) Error!Applied {
    return applyDiag(gpa, content, old, new, replace_all, &last);
}

/// Replaces `old` in `content` with `new`. Strategies are tried in `Strategy` order; the
/// first that matches exactly once wins. `replace_all` replaces every (non-overlapping)
/// exact occurrence; the fallbacks ignore it and always need a unique match. On
/// `error.Ambiguous`, `diag` holds the match lines.
pub fn applyDiag(gpa: std.mem.Allocator, content: []const u8, old: []const u8, new: []const u8, replace_all: bool, diag: *Diagnostics) Error!Applied {
    diag.* = .{};
    if (old.len == 0) return error.EmptyOld;
    if (old.len > max_old_bytes) return error.OldTooLarge;
    if (new.len > max_new_bytes) return error.NewTooLarge;
    if (content.len > std.math.maxInt(u32)) return error.ContentTooLarge;

    if (try exactMatch(gpa, content, old, new, replace_all, diag)) |a| return a;

    var lines = try Lines.init(gpa, content);
    defer lines.deinit(gpa);
    var old_lines: std.ArrayList([]const u8) = .empty;
    defer old_lines.deinit(gpa);
    var it = std.mem.splitScalar(u8, old, '\n');
    while (it.next()) |l| try old_lines.append(gpa, stripCr(l));
    if (old_lines.items.len > 1 and old_lines.items[old_lines.items.len - 1].len == 0) _ = old_lines.pop();

    inline for (.{ Strategy.whitespace_normalized, Strategy.indentation_insensitive, Strategy.line_trimmed, Strategy.unique_anchor }) |s| {
        if (try windowMatch(gpa, content, &lines, old_lines.items, new, s, diag)) |a| return a;
    }
    return error.NotFound;
}

// ---------------------------------------------------------------- exact

fn exactMatch(gpa: std.mem.Allocator, content: []const u8, old: []const u8, new: []const u8, replace_all: bool, diag: *Diagnostics) Error!?Applied {
    var kmp = try Kmp.init(gpa, old);
    defer kmp.deinit(gpa);
    if (replace_all) {
        var count: usize = 0;
        var s: Kmp.Search = .{ .kmp = &kmp, .hay = content, .overlapping = false };
        while (s.next()) |_| count += 1;
        if (count == 0) return null;
        const removed = count * old.len; // <= content.len
        const added = std.math.mul(usize, count, new.len) catch return error.ResultTooLarge;
        const total = std.math.add(usize, content.len - removed, added) catch return error.ResultTooLarge;
        if (total > max_result_bytes) return error.ResultTooLarge;
        const out = try gpa.alloc(u8, total);
        var w: usize = 0;
        var prev: usize = 0;
        s = .{ .kmp = &kmp, .hay = content, .overlapping = false };
        while (s.next()) |p| {
            @memcpy(out[w..][0 .. p - prev], content[prev..p]);
            w += p - prev;
            @memcpy(out[w..][0..new.len], new);
            w += new.len;
            prev = p + old.len;
        }
        @memcpy(out[w..], content[prev..]);
        return .{ .text = out, .strategy = .exact, .count = count };
    }
    // Uniqueness counts overlapping occurrences: "a\na" occurs twice in "a\na\na".
    var s: Kmp.Search = .{ .kmp = &kmp, .hay = content, .overlapping = true };
    const first = s.next() orelse return null;
    if (s.next()) |second| {
        var line: usize = 1;
        var at: usize = 0;
        var pos: ?usize = first;
        var next_pos: ?usize = second;
        while (pos) |p| {
            line += std.mem.countScalar(u8, content[at..p], '\n');
            at = p;
            if (!diag.add(line)) break;
            pos = next_pos;
            next_pos = s.next();
        }
        diag.strategy = .exact;
        return error.Ambiguous;
    }
    const total = content.len - old.len + new.len;
    if (total > max_result_bytes) return error.ResultTooLarge;
    const out = try std.mem.concat(gpa, u8, &.{ content[0..first], new, content[first + old.len ..] });
    return .{ .text = out, .strategy = .exact, .count = 1 };
}

/// Knuth–Morris–Pratt search: linear in the haystack whatever the needle.
const Kmp = struct {
    needle: []const u8,
    fail: []u32,

    fn init(gpa: std.mem.Allocator, needle: []const u8) !Kmp {
        const fail = try gpa.alloc(u32, needle.len);
        fail[0] = 0;
        var k: u32 = 0;
        for (needle[1..], 1..) |c, i| {
            while (k > 0 and c != needle[k]) k = fail[k - 1];
            if (c == needle[k]) k += 1;
            fail[i] = k;
        }
        return .{ .needle = needle, .fail = fail };
    }

    fn deinit(self: *Kmp, gpa: std.mem.Allocator) void {
        gpa.free(self.fail);
    }

    const Search = struct {
        kmp: *const Kmp,
        hay: []const u8,
        /// After a match, continue inside it (true) or after it (false).
        overlapping: bool,
        pos: usize = 0,
        state: u32 = 0,

        fn next(s: *Search) ?usize {
            const needle = s.kmp.needle;
            while (s.pos < s.hay.len) {
                const c = s.hay[s.pos];
                s.pos += 1;
                while (s.state > 0 and c != needle[s.state]) s.state = s.kmp.fail[s.state - 1];
                if (c == needle[s.state]) s.state += 1;
                if (s.state == needle.len) {
                    s.state = if (s.overlapping) s.kmp.fail[needle.len - 1] else 0;
                    return s.pos - needle.len;
                }
            }
            return null;
        }
    };
};

// ---------------------------------------------------------------- line windows

/// Line boundaries of the content. Line `i` spans `starts[i]..starts[i + 1]`, including
/// its line ending; a final empty segment after a trailing newline is not a line.
const Lines = struct {
    content: []const u8,
    starts: []u32,

    fn init(gpa: std.mem.Allocator, content: []const u8) !Lines {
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

    fn deinit(self: *Lines, gpa: std.mem.Allocator) void {
        gpa.free(self.starts);
    }

    fn count(self: *const Lines) usize {
        return self.starts.len - 1;
    }

    /// Line `i` without its `\n` or `\r\n`.
    fn text(self: *const Lines, i: usize) []const u8 {
        var e: usize = self.starts[i + 1];
        const s: usize = self.starts[i];
        if (e > s and self.content[e - 1] == '\n') e -= 1;
        return stripCr(self.content[s..e]);
    }
};

fn stripCr(l: []const u8) []const u8 {
    return if (l.len > 0 and l[l.len - 1] == '\r') l[0 .. l.len - 1] else l;
}

const blanks = " \t\r\x0b\x0c";

fn isBlank(c: u8) bool {
    return std.mem.indexOfScalar(u8, blanks, c) != null;
}

fn isSpaceTab(c: u8) bool {
    return c == ' ' or c == '\t';
}

/// The line as compared by strategy `s`, for the strategies that only trim.
fn trimmed(comptime s: Strategy, l: []const u8) []const u8 {
    return switch (s) {
        .indentation_insensitive => std.mem.trimStart(u8, l, blanks),
        .line_trimmed, .unique_anchor => std.mem.trim(u8, l, blanks),
        else => l,
    };
}

/// Whether `a` and `b` are equal under strategy `s`'s normalizer.
fn normEql(comptime s: Strategy, a: []const u8, b: []const u8) bool {
    if (s != .whitespace_normalized) return std.mem.eql(u8, trimmed(s, a), trimmed(s, b));
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len and j < b.len) {
        const sa = isSpaceTab(a[i]);
        const sb = isSpaceTab(b[j]);
        if (sa != sb) return false;
        if (sa) {
            while (i < a.len and isSpaceTab(a[i])) i += 1;
            while (j < b.len and isSpaceTab(b[j])) j += 1;
        } else {
            if (a[i] != b[j]) return false;
            i += 1;
            j += 1;
        }
    }
    return i == a.len and j == b.len;
}

/// A hash of the line's normalized form: equal under `normEql` implies equal hashes.
fn normHash(comptime s: Strategy, l: []const u8) u64 {
    var h = std.hash.Wyhash.init(0x6378_6564_6974); // "cxedit"
    if (s != .whitespace_normalized) {
        h.update(trimmed(s, l));
        return h.final();
    }
    var i: usize = 0;
    while (i < l.len) {
        if (isSpaceTab(l[i])) {
            while (i < l.len and isSpaceTab(l[i])) i += 1;
            h.update(" ");
        } else {
            const start = i;
            while (i < l.len and !isSpaceTab(l[i])) i += 1;
            h.update(l[start..i]);
        }
    }
    return h.final();
}

fn allBlank(old_lines: []const []const u8) bool {
    for (old_lines) |l| for (l) |c| if (!isBlank(c)) return false;
    return true;
}

/// Tries one fallback strategy. Returns null when it finds no match.
fn windowMatch(gpa: std.mem.Allocator, content: []const u8, lines: *const Lines, old_lines: []const []const u8, new: []const u8, comptime s: Strategy, diag: *Diagnostics) Error!?Applied {
    const n = old_lines.len;
    const total = lines.count();
    // Text made only of blank lines would match any blank run; never guess with it.
    if (n == 0 or n > total + (if (s == .unique_anchor) @max(1, n / 4) else 0) or allBlank(old_lines)) return null;

    var found: Diagnostics = .{ .strategy = s };
    var match_start: usize = 0;
    var match_len: usize = 0;
    var matches: usize = 0;

    if (s == .unique_anchor) {
        if (n < 3) return null;
        const first = std.mem.trim(u8, old_lines[0], blanks);
        const last_l = std.mem.trim(u8, old_lines[n - 1], blanks);
        if (first.len == 0 or last_l.len == 0) return null;
        const d = @max(1, n / 4);
        const w_min = n - d;
        const w_max = n + d;
        // Lines equal to the last anchor, and a running count of them in the range of
        // possible window ends, so a start whose range holds none costs O(1).
        var ends = try std.DynamicBitSetUnmanaged.initEmpty(gpa, total);
        defer ends.deinit(gpa);
        for (0..total) |j| if (normEql(.line_trimmed, lines.text(j), last_l)) ends.set(j);
        var in_range: usize = 0;
        // Range of window-end lines for start i: [i + w_min - 1, i + w_max - 1].
        for (0..@min(total, w_max - 1)) |j| {
            if (j >= w_min - 1 and ends.isSet(j)) in_range += 1;
        }
        scan: for (0..total) |i| {
            if (i > 0) {
                const drop = i - 1 + w_min - 1;
                if (drop < total and ends.isSet(drop)) in_range -= 1;
            }
            const add_j = i + w_max - 1;
            if (add_j < total and ends.isSet(add_j)) in_range += 1;
            if (in_range == 0 or !normEql(.line_trimmed, lines.text(i), first)) continue;
            var w = w_min;
            while (w <= w_max and i + w <= total) : (w += 1) {
                if (!ends.isSet(i + w - 1)) continue;
                matches += 1;
                if (matches == 1) {
                    match_start = i;
                    match_len = w;
                }
                if (!found.add(i + 1)) break :scan;
            }
        }
    } else {
        if (n > total) return null;
        const base: u64 = 0x100000001b3;
        var top: u64 = 1; // base^(n-1)
        for (1..n) |_| top *%= base;
        var want: u64 = 0;
        for (old_lines) |l| want = want *% base +% normHash(s, l);
        var h: u64 = 0;
        for (0..n) |k| h = h *% base +% normHash(s, lines.text(k));
        var i: usize = 0;
        while (true) : (i += 1) {
            if (h == want and windowEql(s, lines, i, old_lines)) {
                matches += 1;
                if (matches == 1) {
                    match_start = i;
                    match_len = n;
                }
                if (!found.add(i + 1)) break;
            }
            if (i + n >= total) break;
            h = (h -% normHash(s, lines.text(i)) *% top) *% base +% normHash(s, lines.text(i + n));
        }
    }

    if (matches == 0) return null;
    if (matches > 1) {
        diag.* = found;
        return error.Ambiguous;
    }
    return try replaceWindow(gpa, content, lines, match_start, match_len, new, s);
}

fn windowEql(comptime s: Strategy, lines: *const Lines, start: usize, old_lines: []const []const u8) bool {
    for (old_lines, start..) |l, k| if (!normEql(s, lines.text(k), l)) return false;
    return true;
}

/// `content` with lines `start..start + len` replaced by `new`. When the window ended
/// with a line ending and a non-empty `new` lacks one, the window's ending is kept.
fn replaceWindow(gpa: std.mem.Allocator, content: []const u8, lines: *const Lines, start: usize, len: usize, new: []const u8, s: Strategy) Error!Applied {
    const ws: usize = lines.starts[start];
    const we: usize = lines.starts[start + len];
    var ending: []const u8 = "";
    if (new.len > 0 and new[new.len - 1] != '\n' and we > ws and content[we - 1] == '\n') {
        ending = if (we - ws >= 2 and content[we - 2] == '\r') "\r\n" else "\n";
    }
    const total = ws + new.len + ending.len + (content.len - we);
    if (total > max_result_bytes) return error.ResultTooLarge;
    const out = try std.mem.concat(gpa, u8, &.{ content[0..ws], new, ending, content[we..] });
    return .{ .text = out, .strategy = s, .count = 1 };
}

// ---------------------------------------------------------------- tests

test "exact single and replace_all" {
    const gpa = std.testing.allocator;
    const a = try apply(gpa, "a b a", "b", "c", false);
    defer gpa.free(a.text);
    try std.testing.expectEqualStrings("a c a", a.text);
    try std.testing.expectError(error.Ambiguous, apply(gpa, "a b a", "a", "z", false));
    const r = try apply(gpa, "a b a", "a", "z", true);
    defer gpa.free(r.text);
    try std.testing.expectEqualStrings("z b z", r.text);
    try std.testing.expectEqual(@as(usize, 2), r.count);
}

test "fallbacks: indentation, trimmed, whitespace, anchor" {
    const gpa = std.testing.allocator;
    const src = "fn f() {\n    if (x) {\n        y();\n    }\n}\n";
    const ind = try apply(gpa, src, "if (x) {\n    y();\n}", "if (x) {\n        z();\n    }", false);
    defer gpa.free(ind.text);
    try std.testing.expectEqual(Strategy.indentation_insensitive, ind.strategy);
    try std.testing.expect(std.mem.indexOf(u8, ind.text, "z();") != null);
    const ws = try apply(gpa, "let  x =\t1;\n", "let x = 1;", "let x = 2;", false);
    defer gpa.free(ws.text);
    try std.testing.expectEqual(Strategy.whitespace_normalized, ws.strategy);
    const anchor = try apply(gpa, "start\nold1\nold2\nend\n", "start\nOLD-DIFFERENT\nend", "start\nnew\nend", false);
    defer gpa.free(anchor.text);
    try std.testing.expectEqual(Strategy.unique_anchor, anchor.strategy);
    try std.testing.expectEqualStrings("start\nnew\nend\n", anchor.text);
}

test "not found and ambiguous report lines" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.NotFound, apply(gpa, "abc", "zzz", "y", false));
    try std.testing.expectError(error.Ambiguous, apply(gpa, "x\ny\nx\n", "x", "q", false));
    try std.testing.expectEqualSlices(usize, &.{ 1, 3 }, lastMatches());
}

test "line_trimmed matches trailing-whitespace differences; CRLF endings are kept" {
    const gpa = std.testing.allocator;
    const r = try apply(gpa, "a\r\n  b  \r\nc\r\n", "b\n", "B", false);
    defer gpa.free(r.text);
    try std.testing.expectEqual(Strategy.line_trimmed, r.strategy);
    try std.testing.expectEqualStrings("a\r\nB\r\nc\r\n", r.text);
}

test "overlapping exact occurrences are ambiguous, never the first" {
    const gpa = std.testing.allocator;
    var d: Diagnostics = .{};
    try std.testing.expectError(error.Ambiguous, applyDiag(gpa, "a\na\na\n", "a\na", "q", false, &d));
    try std.testing.expectEqualSlices(usize, &.{ 1, 2 }, d.lines());
    // replace_all replaces non-overlapping occurrences left to right.
    const r = try apply(gpa, "aaa", "aa", "b", true);
    defer gpa.free(r.text);
    try std.testing.expectEqualStrings("ba", r.text);
}

test "fuzzy strategies are ambiguous on two matches, with or without replace_all" {
    const gpa = std.testing.allocator;
    const src = "  if (x) {\n  y();\n  }\nmid\n\tif (x) {\n\ty();\n\t}\n";
    const old = "if (x) {\ny();\n}";
    for ([_]bool{ false, true }) |all| {
        var d: Diagnostics = .{};
        try std.testing.expectError(error.Ambiguous, applyDiag(gpa, src, old, "z", all, &d));
        try std.testing.expectEqual(Strategy.indentation_insensitive, d.strategy);
        try std.testing.expectEqualSlices(usize, &.{ 1, 5 }, d.lines());
    }
    // With one fuzzy match, replace_all still replaces exactly that one window.
    const one = try apply(gpa, "  if (x) {\n  y();\n  }\nmid\n", old, "z", true);
    defer gpa.free(one.text);
    try std.testing.expectEqual(Strategy.indentation_insensitive, one.strategy);
    try std.testing.expectEqual(@as(usize, 1), one.count);
    try std.testing.expectEqualStrings("z\nmid\n", one.text);
}

test "unique_anchor needs 3+ lines, distinct non-blank anchors, and one window" {
    const gpa = std.testing.allocator;
    // Two lines: no anchor fallback.
    try std.testing.expectError(error.NotFound, apply(gpa, "start\nx\nend\n", "start\nend", "n", false));
    // Width 2..4 for n = 3; a 5-line window is out of range.
    try std.testing.expectError(error.NotFound, apply(gpa, "s\n1\n2\n3\ne\n", "s\nX\ne", "n", false));
    // Two windows (widths 3 and 4 from the same start) are ambiguous.
    try std.testing.expectError(error.Ambiguous, apply(gpa, "s\n1\ne\ne\n", "s\nX\ne", "n", false));
    // Blank anchors never match.
    try std.testing.expectError(error.NotFound, apply(gpa, "\n1\n2\n\n", "\nX\n", "n", false));
    // All-blank old text never matches through a fallback.
    try std.testing.expectError(error.NotFound, apply(gpa, "a\n\t\nb\n", " \n", "n", false));
}

test "size caps and empty old" {
    const gpa = std.testing.allocator;
    try std.testing.expectError(error.EmptyOld, apply(gpa, "abc", "", "x", false));
    const big_old = try gpa.alloc(u8, max_old_bytes + 1);
    defer gpa.free(big_old);
    @memset(big_old, 'a');
    try std.testing.expectError(error.OldTooLarge, apply(gpa, "abc", big_old, "x", false));
    const big_new = try gpa.alloc(u8, max_new_bytes);
    defer gpa.free(big_new);
    @memset(big_new, 'n');
    // Three replacements of 4 MiB each exceed the result cap.
    try std.testing.expectError(error.ResultTooLarge, apply(gpa, "a a a", "a", big_new, true));
}

test "adversarial content stays linear" {
    const gpa = std.testing.allocator;
    // 1 MiB of "a\n" with an old text that matches every line but the last: a naive
    // window or substring search would do ~10^11 comparisons here.
    const content = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(content);
    for (content, 0..) |*c, i| c.* = if (i % 2 == 0) 'a' else '\n';
    const old = try gpa.alloc(u8, 64 << 10);
    defer gpa.free(old);
    for (old, 0..) |*c, i| c.* = if (i % 2 == 0) 'a' else '\n';
    old[old.len - 2] = 'b';
    try std.testing.expectError(error.NotFound, apply(gpa, content, old, "x", false));
}

test "fuzz: edit_apply" {
    const Probe = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var c: [256]u8 = undefined;
            var o: [64]u8 = undefined;
            var n: [64]u8 = undefined;
            const cl = smith.slice(&c);
            const ol = smith.slice(&o);
            const nl = smith.slice(&n);
            const all = smith.value(bool);
            const gpa = std.testing.allocator;
            var d: Diagnostics = .{};
            const r = applyDiag(gpa, c[0..cl], o[0..ol], n[0..nl], all, &d) catch |e| {
                if (e == error.Ambiguous) try std.testing.expect(d.len >= 1);
                return;
            };
            defer gpa.free(r.text);
            // Property: a successful edit always contains the replacement text.
            try std.testing.expect(std.mem.indexOf(u8, r.text, n[0..nl]) != null);
            try std.testing.expect(r.count >= 1);
            if (r.strategy != .exact or !all) try std.testing.expectEqual(@as(usize, 1), r.count);
        }
    };
    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{"a b a"}) ++ @import("fuzz_corpus").edit_apply.*) });
}
