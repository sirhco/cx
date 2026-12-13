//! Which lines changed between two texts.
const std = @import("std");

/// Unchanged lines shown around a change.
pub const context_lines = 2;
/// With more changes than this between two common parts, all of it counts as replaced.
const max_edits = 1000;
/// And so it is after this many equal lines were compared: a file of nothing but line breaks
/// would hold up the UI.
const max_compared = 10_000_000;

pub const Line = struct {
    kind: enum { same, removed, added, gap },
    /// In the old text for `removed`, else in the new one. From 1; 0 for a `gap`.
    number: usize = 0,
    text: []const u8 = "",
    /// The text ends here without a line break.
    open_end: bool = false,
};

/// The changed lines with some context, in order; a `gap` stands for unchanged lines left out.
/// Empty when the texts are the same: a missing line break at the end makes a line different.
/// Lines point into `old` and `new`.
pub fn lines(arena: std.mem.Allocator, old: []const u8, new: []const u8) ![]const Line {
    const a = try split(arena, old);
    const b = try split(arena, new);
    var head: usize = 0;
    while (head < a.len and head < b.len and std.mem.eql(u8, a[head], b[head])) head += 1;
    var tail: usize = 0;
    while (tail < a.len - head and tail < b.len - head and std.mem.eql(u8, a[a.len - 1 - tail], b[b.len - 1 - tail])) tail += 1;

    // For every line of `a` and `b`: is it in both?
    const same_a = try arena.alloc(bool, a.len);
    const same_b = try arena.alloc(bool, b.len);
    @memset(same_a, true);
    @memset(same_b, true);
    try middle(arena, a[head .. a.len - tail], b[head .. b.len - tail], same_a[head .. a.len - tail], same_b[head .. b.len - tail]);

    var all: std.ArrayList(Line) = .empty;
    var i: usize = 0;
    var j: usize = 0;
    while (i < a.len or j < b.len) {
        if (i < a.len and !same_a[i]) {
            try all.append(arena, .{ .kind = .removed, .number = i + 1, .text = bare(a[i]), .open_end = open(a[i]) });
            i += 1;
        } else if (j < b.len and !same_b[j]) {
            try all.append(arena, .{ .kind = .added, .number = j + 1, .text = bare(b[j]), .open_end = open(b[j]) });
            j += 1;
        } else {
            try all.append(arena, .{ .kind = .same, .number = j + 1, .text = bare(b[j]), .open_end = open(b[j]) });
            i += 1;
            j += 1;
        }
    }
    return withoutFar(arena, all.items);
}

fn withoutFar(arena: std.mem.Allocator, all: []const Line) ![]const Line {
    const near = try arena.alloc(bool, all.len);
    @memset(near, false);
    for (all, 0..) |l, i| if (l.kind != .same) {
        @memset(near[i -| context_lines..@min(all.len, i + context_lines + 1)], true);
    };
    var out: std.ArrayList(Line) = .empty;
    for (all, near, 0..) |l, n, i| {
        if (n) {
            if (i > 0 and !near[i - 1] and out.items.len > 0) try out.append(arena, .{ .kind = .gap });
            try out.append(arena, l);
        }
    }
    return out.items;
}

/// Lines with their line breaks, so that comparing them compares those too.
fn split(arena: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const end = if (std.mem.indexOfScalarPos(u8, text, i, '\n')) |n| n + 1 else text.len;
        try out.append(arena, text[i..end]);
        i = end;
    }
    return out.items;
}

fn open(line: []const u8) bool {
    return line[line.len - 1] != '\n';
}

fn bare(line: []const u8) []const u8 {
    return if (open(line)) line else line[0 .. line.len - 1];
}

/// Myers' shortest edit script: clears `same_a` and `same_b` where a line is not in both.
fn middle(arena: std.mem.Allocator, a: []const []const u8, b: []const []const u8, same_a: []bool, same_b: []bool) !void {
    @memset(same_a, false);
    @memset(same_b, false);
    if (a.len == 0 or b.len == 0) return;
    const limit: usize = @min(a.len + b.len, max_edits);
    const mid: isize = @intCast(limit + 1);
    // Furthest x on each diagonal k = x - y, and its history per number of edits.
    const v = try arena.alloc(u32, 2 * limit + 3);
    @memset(v, 0);
    var trace: std.ArrayList([]const u32) = .empty;
    const n: isize = @intCast(a.len);
    const m: isize = @intCast(b.len);
    var compared: usize = 0;
    const edits = search: for (0..limit + 1) |d| {
        const di: isize = @intCast(d);
        try trace.append(arena, try arena.dupe(u32, v[@intCast(mid - di)..@intCast(mid + di + 1)]));
        var k = -di;
        while (k <= di) : (k += 2) {
            const down = k == -di or (k != di and at(v, mid + k - 1) < at(v, mid + k + 1));
            var x: isize = if (down) at(v, mid + k + 1) else at(v, mid + k - 1) + 1;
            while (x < n and x - k < m and std.mem.eql(u8, a[@intCast(x)], b[@intCast(x - k)])) : (x += 1) compared += 1;
            v[@intCast(mid + k)] = @intCast(x);
            if (x >= n and x - k >= m) break :search d;
            if (compared > max_compared) return;
        }
    } else return; // too different: everything stays marked as changed

    var x = n;
    var y = m;
    var d = edits;
    while (true) : (d -= 1) {
        const di: isize = @intCast(d);
        // `trace[d]` holds the diagonals -d..d as they were before step d.
        const t = trace.items[d];
        const k = x - y;
        const down = k == -di or (k != di and at(t, di + k - 1) < at(t, di + k + 1));
        const from: isize = if (d == 0) 0 else if (down) at(t, di + k + 1) else at(t, di + k - 1) + 1;
        while (x > from) {
            x -= 1;
            y -= 1;
            same_a[@intCast(x)] = true;
            same_b[@intCast(y)] = true;
        }
        if (d == 0) return;
        if (down) y -= 1 else x -= 1;
    }
}

fn at(v: []const u32, i: isize) isize {
    return if (i < 0 or i >= v.len) -1 else v[@intCast(i)];
}

// ---------------------------------------------------------------- tests

fn show(arena: std.mem.Allocator, old: []const u8, new: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (try lines(arena, old, new)) |l| {
        try out.append(arena, switch (l.kind) {
            .same => ' ',
            .removed => '-',
            .added => '+',
            .gap => '~',
        });
        if (l.number > 0) try out.print(arena, "{d}{s}", .{ l.number, l.text });
        if (l.open_end) try out.append(arena, '$');
        try out.append(arena, '|');
    }
    return out.items;
}

test "R19: changes with context and numbers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_][3][]const u8{
        .{ "a\nb\n", "a\nb\n", "" },
        .{ "", "x\ny\n", "+1x|+2y|" },
        .{ "x\n", "", "-1x|" },
        .{ "a\nb\nc\nd\ne\nf\n", "a\nb\nc\nX\ne\nf\n", " 2b| 3c|-4d|+4X| 5e| 6f|" },
        .{ "1\n2\n3\n4\n5\n6\n7\n8\n9\n", "0\n1\n2\n3\n4\n5\n6\n7\n8\n", "+10| 21| 32|~| 87| 98|-99|" },
        .{ "a\nb\nc\na\nb\nb\na\n", "c\nb\na\nb\na\nc\n", "-1a|-2b| 1c|+2b| 3a| 4b|-6b| 5a|+6c|" },
        .{ "no break", "no break\n", "-1no break$|+1no break|" },
        .{ "x\ny\n", "a\nz\ny", "-1x|-2y|+1a|+2z|+3y$|" },
        .{ "a\nb", "c\nb", "-1a|+1c| 2b$|" },
        .{ "", "\n", "+1|" },
    };
    for (cases) |c| try std.testing.expectEqualStrings(c[2], try show(arena.allocator(), c[0], c[1]));
}

test "the result gives both texts back, for random and for very different texts" {
    var prng = std.Random.DefaultPrng.init(7);
    const r = prng.random();
    for (0..300) |round| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var texts: [2]std.ArrayList(u8) = .{ .empty, .empty };
        const big = round == 0;
        for (&texts, 0..) |*t, which| for (0..if (big) 3000 else r.uintLessThan(usize, 20)) |i| {
            if (big) try t.print(a, "{d}-{d}\n", .{ which, i }) else try t.print(a, "{d}\n", .{r.uintLessThan(u8, 4)});
        };
        const old = try split(a, texts[0].items);
        const new = try split(a, texts[1].items);
        var i: usize = 0;
        var j: usize = 0;
        for (try lines(a, texts[0].items, texts[1].items)) |l| switch (l.kind) {
            .gap => {},
            .removed => {
                while (i < l.number - 1) : (i += 1) {
                    try std.testing.expectEqualStrings(old[i], new[j]);
                    j += 1;
                }
                i += 1;
            },
            .added, .same => {
                while (j < l.number - 1) : (j += 1) {
                    try std.testing.expectEqualStrings(old[i], new[j]);
                    i += 1;
                }
                if (l.kind == .same) i += 1;
                j += 1;
            },
        };
        try std.testing.expectEqual(old.len - i, new.len - j);
    }
}
