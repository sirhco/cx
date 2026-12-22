//! Which lines changed between two texts.
const std = @import("std");

/// Unchanged lines shown around a change.
pub const context_lines = 2;
/// With more changes than this between two common parts, all of it counts as replaced.
const max_edits = 1000;
/// And so it does when that part has more lines than this in one of the texts.
const max_lines = 1 << 18;

pub const Line = struct {
    kind: enum { same, removed, added, gap },
    /// In the old text for `removed`, else in the new one. From 1; 0 for a `gap`.
    number: usize = 0,
    text: []const u8 = "",
    /// The text ends here without a line break.
    open_end: bool = false,
};

/// Bounds the work of one or more comparisons, about one per byte looked at. A comparison that
/// uses it up gives a coarser result: the rest counts as replaced.
pub const Budget = struct { left: u64 = 1 << 26 };

/// The changed lines with some context, in order; a `gap` stands for unchanged lines left out.
/// Empty when the texts are the same: a missing line break at the end makes a line different.
/// Lines point into `old` and `new`.
pub fn lines(arena: std.mem.Allocator, old: []const u8, new: []const u8) ![]const Line {
    var budget: Budget = .{};
    var walk = try compare(arena, old, new, &budget);
    var out: std.ArrayList(Line) = .empty;
    while (walk.next()) |l| try out.append(arena, l);
    return out.items;
}

/// Like `lines`, one at a time. Takes at most about 10 MB of `arena`, in one piece.
pub fn compare(arena: std.mem.Allocator, old: []const u8, new: []const u8, budget: *Budget) !Walk {
    // The common lines at the start and the end.
    const same = std.mem.indexOfDiff(u8, old, new) orelse return .{ .old = .{ .text = old, .at = old.len, .end = old.len }, .new = .{ .text = new, .at = new.len, .end = new.len }, .changes = .all, .after = 0 };
    const head = if (std.mem.lastIndexOfScalar(u8, old[0..same], '\n')) |n| n + 1 else 0;
    const tail = commonEnd(old[head..], new[head..]);
    var walk: Walk = .{
        .old = .{ .text = old, .at = head, .end = old.len - tail },
        .new = .{ .text = new, .at = head, .end = new.len - tail },
        .changes = .all,
    };
    if (try middle(arena, old[head .. old.len - tail], new[head .. new.len - tail], budget)) |c| walk.changes = .{ .some = c };
    const before = std.mem.countScalar(u8, old[0..head], '\n');
    walk.before = @min(before, context_lines);
    walk.old.number = before + 1 - walk.before;
    walk.new.number = walk.old.number;
    for (0..walk.before) |_| {
        walk.new.at = if (std.mem.lastIndexOfScalar(u8, new[0 .. walk.new.at - 1], '\n')) |n| n + 1 else 0;
    }
    walk.old.at = walk.new.at;
    return walk;
}

/// The bytes of the lines that both texts end in.
fn commonEnd(a: []const u8, b: []const u8) usize {
    const most = @min(a.len, b.len);
    var n: usize = 0;
    while (n < most and a[a.len - 1 - n] == b[b.len - 1 - n]) n += 1;
    const starts = struct {
        fn f(t: []const u8, at: usize) bool {
            return at == 0 or t[at - 1] == '\n';
        }
    }.f;
    if (starts(a, a.len - n) and starts(b, b.len - n)) return n;
    return if (std.mem.indexOfScalar(u8, a[a.len - n ..], '\n')) |first| n - first - 1 else 0;
}

/// Goes over a comparison line by line.
pub const Walk = struct {
    old: Side,
    new: Side,
    /// What changed between the common parts.
    changes: union(enum) { all, some: Changes },
    /// Lines of the common parts still to give.
    before: usize = 0,
    after: usize = context_lines,
    /// Unchanged lines in a row still to give, and whether some after them are left out.
    run: usize = 0,
    skip: usize = 0,

    const Side = struct {
        text: []const u8,
        /// The next line starts here and has this number.
        at: usize,
        number: usize = 1,
        /// Where the common end starts.
        end: usize,
        /// Of the lines between the common parts.
        index: usize = 0,

        fn take(s: *Side, kind: @TypeOf(@as(Line, undefined).kind)) Line {
            const stop = std.mem.indexOfScalarPos(u8, s.text, s.at, '\n');
            const line: Line = .{ .kind = kind, .number = s.number, .text = s.text[s.at .. stop orelse s.text.len], .open_end = stop == null };
            s.at = if (stop) |n| n + 1 else s.text.len;
            s.number += 1;
            s.index += 1;
            return line;
        }
    };

    pub fn next(w: *Walk) ?Line {
        if (w.before > 0) {
            w.before -= 1;
            const line = w.both();
            if (w.before == 0) {
                w.old.index = 0;
                w.new.index = 0;
            }
            return line;
        }
        if (w.run > 0) {
            w.run -= 1;
            return w.both();
        }
        if (w.skip > 0) {
            for (0..w.skip) |_| _ = w.both();
            w.skip = 0;
            w.run = context_lines;
            return .{ .kind = .gap };
        }
        if (w.old.at < w.old.end and (w.changes == .all or !w.changes.some.same_old.isSet(w.old.index))) return w.old.take(.removed);
        if (w.new.at < w.new.end and (w.changes == .all or !w.changes.some.same_new.isSet(w.new.index))) return w.new.take(.added);
        if (w.new.at < w.new.end) {
            const c = w.changes.some;
            var n: usize = 1;
            while (w.old.index + n < c.same_old.bit_length and w.new.index + n < c.same_new.bit_length and
                c.same_old.isSet(w.old.index + n) and c.same_new.isSet(w.new.index + n)) n += 1;
            w.run = n;
            if (n > 2 * context_lines) {
                w.run = context_lines;
                w.skip = n - 2 * context_lines;
            }
            return w.next();
        }
        if (w.after == 0 or w.new.at == w.new.text.len) return null;
        w.after -= 1;
        return w.both();
    }

    /// When every line between the common parts changed and the next one is there: the lines of
    /// the old text and of the new one that are still to come, which are passed over.
    pub fn skipChanged(w: *Walk) ?[2][]const u8 {
        if (w.changes != .all or w.before > 0) return null;
        var out: [2][]const u8 = undefined;
        for ([_]*Side{ &w.old, &w.new }, &out) |s, *o| {
            o.* = s.text[s.at..@max(s.at, s.end)];
            s.number += countLines(o.*);
            s.at += o.len;
        }
        return out;
    }

    fn both(w: *Walk) Line {
        _ = w.old.take(.same);
        return w.new.take(.same);
    }

    /// How many lines `next` has still to give.
    pub fn rest(w: Walk) usize {
        var c = w;
        var n: usize = 0;
        // Quick for long texts.
        if (c.skipChanged()) |sides| n = countLines(sides[0]) + countLines(sides[1]);
        while (c.next()) |_| n += 1;
        return n;
    }

    /// No line that is still to come has a higher number.
    pub fn lastNumber(w: Walk) usize {
        const old = w.old.number - 1 + countLines(w.old.text[w.old.at..@max(w.old.at, w.old.end)]);
        const new = w.new.number - 1 + countLines(w.new.text[w.new.at..@max(w.new.at, w.new.end)]);
        return @max(1, old, new + @min(context_lines, countLines(w.new.text[w.new.end..])));
    }
};

fn countLines(text: []const u8) usize {
    return std.mem.countScalar(u8, text, '\n') + @intFromBool(text.len > 0 and text[text.len - 1] != '\n');
}

/// For every line of both texts: is it in both?
const Changes = struct { same_old: std.DynamicBitSetUnmanaged, same_new: std.DynamicBitSetUnmanaged };

/// Lines with their line breaks, so that comparing them compares those too.
const Split = struct {
    text: []const u8,
    /// Where each line starts, and the end of the text.
    starts: []u32,
    hashes: []u64,

    fn init(arena: std.mem.Allocator, text: []const u8, count: usize) !Split {
        const s: Split = .{ .text = text, .starts = try arena.alloc(u32, count + 1), .hashes = try arena.alloc(u64, count) };
        var at: usize = 0;
        for (s.hashes, s.starts[0..count]) |*h, *start| {
            const end = if (std.mem.indexOfScalarPos(u8, text, at, '\n')) |n| n + 1 else text.len;
            start.* = @intCast(at);
            h.* = std.hash.Wyhash.hash(0, text[at..end]);
            at = end;
        }
        s.starts[count] = @intCast(text.len);
        return s;
    }

    fn line(s: Split, i: usize) []const u8 {
        return s.text[s.starts[i]..s.starts[i + 1]];
    }
};

/// Myers' shortest edit script. Null: every line counts as changed.
fn middle(arena: std.mem.Allocator, old: []const u8, new: []const u8, budget: *Budget) !?Changes {
    const counts = [2]usize{ countLines(old), countLines(new) };
    if (counts[0] == 0 or counts[1] == 0 or @max(counts[0], counts[1]) > max_lines) return null;
    if (@max(old.len, new.len) > std.math.maxInt(u32) or !spend(budget, old.len + new.len)) return null;
    const limit: usize = @min(counts[0] + counts[1], max_edits);
    // One piece, so that an arena that is used again for the next texts has no gaps.
    const size = (counts[0] + counts[1]) * (@sizeOf(u32) + @sizeOf(u64) + 1) + (limit + 2) * (limit + 2) * @sizeOf(u32) + (2 * limit + 3) * @sizeOf(u32) + (limit + 1) * @sizeOf([]const u32) + 1024;
    var piece: std.heap.FixedBufferAllocator = .init(try arena.alloc(u8, size));
    const mem = piece.allocator();
    const a = try Split.init(mem, old, counts[0]);
    const b = try Split.init(mem, new, counts[1]);
    const n: isize = @intCast(counts[0]);
    const m: isize = @intCast(counts[1]);
    const mid: isize = @intCast(limit + 1);
    // Furthest x on each diagonal k = x - y, and its history per number of edits.
    const v = try mem.alloc(u32, 2 * limit + 3);
    @memset(v, 0);
    var trace: std.ArrayList([]const u32) = try .initCapacity(mem, limit + 1);
    const edits = search: for (0..limit + 1) |d| {
        const di: isize = @intCast(d);
        if (!spend(budget, 16 * (d + 1))) return null;
        trace.appendAssumeCapacity(try mem.dupe(u32, v[@intCast(mid - di)..@intCast(mid + di + 1)]));
        var k = -di;
        while (k <= di) : (k += 2) {
            const down = k == -di or (k != di and reach(v, mid + k - 1) < reach(v, mid + k + 1));
            var x: isize = if (down) reach(v, mid + k + 1) else reach(v, mid + k - 1) + 1;
            while (x < n and x - k < m and a.hashes[@intCast(x)] == b.hashes[@intCast(x - k)]) : (x += 1) {
                const line = a.line(@intCast(x));
                if (!spend(budget, 16 + line.len)) return null;
                if (!std.mem.eql(u8, line, b.line(@intCast(x - k)))) break;
            }
            v[@intCast(mid + k)] = @intCast(x);
            if (x >= n and x - k >= m) break :search d;
        }
    } else return null;

    var same: Changes = .{ .same_old = try .initEmpty(mem, counts[0]), .same_new = try .initEmpty(mem, counts[1]) };
    var x = n;
    var y = m;
    var d = edits;
    while (true) : (d -= 1) {
        const di: isize = @intCast(d);
        // `trace[d]` holds the diagonals -d..d as they were before step d.
        const t = trace.items[d];
        const k = x - y;
        const down = k == -di or (k != di and reach(t, di + k - 1) < reach(t, di + k + 1));
        const from: isize = if (d == 0) 0 else if (down) reach(t, di + k + 1) else reach(t, di + k - 1) + 1;
        while (x > from) {
            x -= 1;
            y -= 1;
            same.same_old.set(@intCast(x));
            same.same_new.set(@intCast(y));
        }
        if (d == 0) return same;
        if (down) y -= 1 else x -= 1;
    }
}

fn spend(budget: *Budget, work: usize) bool {
    if (work > budget.left) {
        budget.left = 0;
        return false;
    }
    budget.left -= work;
    return true;
}

fn reach(v: []const u32, i: isize) isize {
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

fn splitAll(arena: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    const s = try Split.init(arena, text, countLines(text));
    const out = try arena.alloc([]const u8, s.hashes.len);
    for (out, 0..) |*l, i| l.* = s.line(i);
    return out;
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
        const old = try splitAll(a, texts[0].items);
        const new = try splitAll(a, texts[1].items);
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

/// `old` with the changes of `walk` made, which must fit it.
fn apply(arena: std.mem.Allocator, old: []const u8, start: Walk) ![]const u8 {
    var walk = start;
    var out: std.ArrayList(u8) = .empty;
    // Lines of `old` used and lines written, and where in `old`.
    var used: usize = 0;
    var written: usize = 0;
    var i: usize = 0;
    const digits = walk.lastNumber();
    const total = walk.rest();
    var count: usize = 0;
    while (walk.next()) |l| {
        count += 1;
        try std.testing.expectEqual(total - count, walk.rest());
        if (l.kind == .gap) continue;
        try std.testing.expect(l.number <= digits);
        const done = if (l.kind == .removed) &used else &written;
        // Lines left out are the same in both.
        while (done.* < l.number - 1) {
            const end = std.mem.indexOfScalarPos(u8, old, i, '\n').? + 1;
            try out.appendSlice(arena, old[i..end]);
            i = end;
            used += 1;
            written += 1;
        }
        const line = if (l.open_end) l.text else try std.mem.concat(arena, u8, &.{ l.text, "\n" });
        if (l.kind != .removed) {
            try out.appendSlice(arena, line);
            written += 1;
        }
        if (l.kind != .added) {
            try std.testing.expectEqualStrings(line, old[i..][0..line.len]);
            i += line.len;
            used += 1;
        }
    }
    try out.appendSlice(arena, old[i..]);
    return out.items;
}

test "R19: the changes turn the old text into the new one, with any budget" {
    var prng = std.Random.DefaultPrng.init(11);
    const r = prng.random();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var coarse: usize = 0;
    const some = [_][]const u8{ "\n", "a\n", "b\n", "c\r\n", "a", "dd\n" };
    for (0..20_000) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        var old: std.ArrayList(u8) = .empty;
        var new: std.ArrayList(u8) = .empty;
        const kinds = r.intRangeAtMost(u8, 1, 6);
        for (0..r.uintLessThan(usize, 24)) |_| {
            const line = some[r.uintLessThan(u8, kinds)];
            // Mostly common lines, with some changes.
            const where = r.uintLessThan(u8, 8);
            if (where != 0) try old.appendSlice(a, line);
            if (where != 1) try new.appendSlice(a, line);
        }
        errdefer std.debug.print("old: {x}\nnew: {x}\n", .{ old.items, new.items });
        var full: Budget = .{};
        var small: Budget = .{ .left = r.uintLessThan(u64, 400) };
        for ([_]*Budget{ &full, &small }) |budget| {
            const walk = try compare(a, old.items, new.items, budget);
            try std.testing.expectEqualStrings(new.items, try apply(a, old.items, walk));
        }
        coarse += @intFromBool(small.left == 0);
    }
    try std.testing.expect(coarse > 2000);
}

test "R19: the work and the memory of a comparison are bounded" {
    const size = 1 << 20;
    const a = std.testing.allocator;
    const texts = try a.alloc(u8, 2 * size);
    defer a.free(texts);
    const old = texts[0..size];
    const new = texts[size..];
    // 512-byte lines that differ near their ends; line breaks only; two letters in any order.
    var prng = std.Random.DefaultPrng.init(5);
    for (0..4) |case| {
        for (texts, 0..) |*t, i| t.* = switch (case) {
            0 => if (i % 512 == 511) '\n' else if (i % 512 == 500) prng.random().intRangeAtMost(u8, 'a', 'z') else 'x',
            1 => if (i < size or i % 2 == 1) '\n' else 'x',
            2 => if (i % 2 == 1) '\n' else prng.random().intRangeAtMost(u8, 'a', 'b'),
            else => if (i % 8 == 7) '\n' else if (i % 8 == 6) prng.random().intRangeAtMost(u8, 'a', 'b') else 'x',
        };
        new[0] = '1';
        new[size - 2] = '2';
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        var budget: Budget = .{};
        var walk = try compare(arena.allocator(), old, new, &budget);
        try std.testing.expect(walk.next() != null);
        try std.testing.expect(arena.queryCapacity() <= 18 << 20);
        // Later comparisons with the same budget do less.
        while (budget.left > 0) {
            const before = budget.left;
            _ = arena.reset(.retain_capacity);
            _ = try compare(arena.allocator(), old, new, &budget);
            if (budget.left == before) break;
        }
    }
}
