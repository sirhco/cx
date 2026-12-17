//! `@` completion: finds the word at the cursor and lists the files that fit it. And `/`
//! completion of the first word: lists the commands that start with it.
const std = @import("std");
const keys = @import("keys.zig");
const picker = @import("picker.zig");
const Editor = @import("editor.zig").Editor;
const Row = @import("wrap.zig").Row;

pub const max_rows = 8;

/// The `@word` that ends at the cursor: the index of its `@`, and what follows it.
pub const Mention = struct { at: usize, query: []const u8 };

/// What `/` completes, in the order of `/help`.
pub const commands = [_][]const u8{ "/model", "/mode", "/agent", "/permissions", "/hooks", "/skills", "/mcp", "/compact", "/clear", "/resume", "/cost", "/help", "/quit" };

/// A skill that `/` completes after the commands (R30): its name without `/`, and its
/// description on one line.
pub const SkillItem = struct { name: []const u8, description: []const u8 };

/// The command word that the cursor is in: the first word, when it starts with `/` (not `//`)
/// and has a letter after it.
pub fn slash(text: []const u8, cursor: usize) ?[]const u8 {
    if (cursor < 2 or text[0] != '/' or text[1] == '/') return null;
    for (text[0..cursor]) |b| if (std.ascii.isWhitespace(b)) return null;
    return text[0..cursor];
}

pub fn mention(text: []const u8, cursor: usize) ?Mention {
    var i = cursor;
    while (i > 0 and !std.ascii.isWhitespace(text[i - 1])) i -= 1;
    if (i == cursor or text[i] != '@') return null;
    return .{ .at = i, .query = text[i + 1 .. cursor] };
}

pub const Complete = struct {
    /// Sanitized paths; null until the walk has ended.
    files: ?[]const []const u8 = null,
    matches: [max_rows]u32 = undefined,
    len: usize = 0,
    selected: usize = 0,
    /// The word and the selected path of the open list, as hashes: the files can be replaced, and
    /// their memory freed, between two updates.
    word: u64 = 0,
    path: u64 = 0,
    /// The `@` whose list the user closed.
    closed: ?usize = null,
    /// What `matches` index: `files`, or `commands` and then `skills`.
    source: enum { files, commands } = .files,
    /// Borrowed; never a built-in name (the `App` leaves those out).
    skills: []const SkillItem = &.{},
    /// The command word whose list the user closed (its first bytes). The list stays closed
    /// while the word still starts with it, and opens again for any other word.
    slash_closed_buf: [16]u8 = undefined,
    slash_closed: ?usize = null,

    /// Call after every change of the text or the files. With the same word the selected path
    /// stays selected, if it is still listed.
    pub fn update(c: *Complete, e: *const Editor) void {
        const was_open = c.isOpen();
        c.len = 0;
        c.selected = 0;
        if (slash(e.text.items, e.cursor)) |word| {
            c.source = .commands;
            if (c.slash_closed) |n| {
                if (std.mem.startsWith(u8, word, c.slash_closed_buf[0..n])) return;
                c.slash_closed = null;
            }
            const typed = word[1..];
            for (0..commands.len + c.skills.len) |i| {
                if (c.len == max_rows) break;
                const name = c.nameAt(i);
                if (std.mem.eql(u8, name, typed)) {
                    c.len = 0; // a whole name: nothing to complete
                    break;
                }
                if (std.mem.startsWith(u8, name, typed)) {
                    c.matches[c.len] = @intCast(i);
                    c.len += 1;
                }
            }
            return;
        }
        c.source = .files;
        c.slash_closed = null;
        const m = mention(e.text.items, e.cursor) orelse {
            c.closed = null;
            return;
        };
        if (c.closed == m.at) return;
        const files = c.files orelse return;
        c.len = picker.best(m.query, files, &c.matches).len;
        const word = std.hash.Wyhash.hash(m.at, m.query);
        if (was_open and word == c.word) for (c.matches[0..c.len], 0..) |f, i| {
            if (hash(files[f]) == c.path) c.selected = i;
        };
        c.word = word;
        c.select(c.selected);
    }

    /// A command's name without `/`, or a skill's: the commands come first.
    fn nameAt(c: *const Complete, i: usize) []const u8 {
        return if (i < commands.len) commands[i][1..] else c.skills[i - commands.len].name;
    }

    fn hash(path: []const u8) u64 {
        return std.hash.Wyhash.hash(0, path);
    }

    fn select(c: *Complete, i: usize) void {
        c.selected = i;
        if (c.source == .files and i < c.len) c.path = hash(c.files.?[c.matches[i]]);
    }

    pub fn isOpen(c: *const Complete) bool {
        return c.len > 0;
    }

    /// True when the open list used the key.
    pub fn key(c: *Complete, e: *Editor, k: keys.Key) !bool {
        if (!c.isOpen() or !k.plain()) return false;
        switch (k.code) {
            .up => c.select(c.selected -| 1),
            .down => c.select(@min(c.selected + 1, c.len - 1)),
            .esc => {
                if (c.source == .commands) {
                    const word = slash(e.text.items, e.cursor).?;
                    const n = @min(word.len, c.slash_closed_buf.len);
                    @memcpy(c.slash_closed_buf[0..n], word[0..n]);
                    c.slash_closed = n;
                } else c.closed = mention(e.text.items, e.cursor).?.at;
                c.update(e);
            },
            .enter, .tab => {
                if (c.source == .commands) {
                    try putCommand(e, c.nameAt(c.matches[c.selected]));
                } else {
                    // A path that itself starts with `@` is no word to complete.
                    if (try put(e, c.files.?[c.matches[c.selected]])) c.closed = if (mention(e.text.items, e.cursor)) |m| m.at else null;
                }
                c.update(e);
            },
            else => return false,
        }
        return true;
    }

    /// Puts `path` in place of the mention, in one step. The rest of the word behind the cursor
    /// goes too when the path has the whole word in one piece; anything else stays. False: too
    /// long for the composer, and nothing is put in.
    fn put(e: *Editor, path: []const u8) !bool {
        const t = e.text.items;
        const cursor = e.cursor;
        const m = mention(t, cursor).?;
        var end = cursor;
        while (end < t.len and !std.ascii.isWhitespace(t[end])) end += 1;
        while (end > cursor and isClosing(t[end - 1])) end -= 1;
        if (std.ascii.findIgnoreCase(path, t[m.at + 1 .. end]) == null) end = cursor;

        const apart = end < t.len and (std.ascii.isWhitespace(t[end]) or isClosing(t[end]));
        const text = try std.mem.concat(e.gpa, u8, &.{ path, if (apart) "" else " " });
        defer e.gpa.free(text);
        e.cursor = end;
        errdefer e.cursor = cursor;
        if (try e.replace(m.at, text) != .too_long) return true;
        e.cursor = cursor;
        return false;
    }

    /// Puts `/`, `name` and a space in place of the first word.
    fn putCommand(e: *Editor, name: []const u8) !void {
        const t = e.text.items;
        var end: usize = 0;
        while (end < t.len and !std.ascii.isWhitespace(t[end])) end += 1;
        const apart = end < t.len;
        const text = try std.mem.concat(e.gpa, u8, &.{ "/", name, if (apart) "" else " " });
        defer e.gpa.free(text);
        const cursor = e.cursor;
        e.cursor = end;
        if (try e.replace(0, text) == .too_long) e.cursor = cursor;
    }

    /// Punctuation that can end a word without being part of it.
    fn isClosing(b: u8) bool {
        return std.mem.indexOfScalar(u8, ")]}>,.;:!?'\"`", b) != null;
    }

    pub fn rows(c: *const Complete, arena: std.mem.Allocator, width: usize, limit: usize) ![]const Row {
        var items: [max_rows]picker.Item = undefined;
        for (c.matches[0..c.len], items[0..c.len]) |m, *i| i.* = if (c.source == .files) .{ .label = c.files.?[m] } else .{
            .label = try std.mem.concat(arena, u8, &.{ "/", c.nameAt(m) }),
            .detail = if (m < commands.len) "" else c.skills[m - commands.len].description,
        };
        return picker.listRows(arena, items[0..c.len], c.selected, width, limit);
    }
};

test "R26: the word at the cursor" {
    const cases = [_]struct { []const u8, ?usize, []const u8 }{
        .{ "@", 0, "" },       .{ "see @src/m", 4, "src/m" }, .{ "a@b", null, "" },
        .{ "@a b", null, "" }, .{ "x\n@y", 2, "y" },          .{ "", null, "" },
    };
    for (cases) |c| {
        const m = mention(c[0], c[0].len);
        try std.testing.expectEqual(c[1], if (m) |x| x.at else null);
        if (m) |x| try std.testing.expectEqualStrings(c[2], x.query);
    }
}

test "R26, R11: choose a file, close the list, and no list before the files are known" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    var c: Complete = .{};
    _ = try e.insert("read @mai");
    c.update(&e);
    try std.testing.expect(!c.isOpen() and !try c.key(&e, .{ .code = .tab }));
    c.files = &.{ "src/main.zig", "src/mainly.zig", "x" };
    c.update(&e);
    try std.testing.expectEqual(@as(usize, 2), c.len);
    try std.testing.expect(try c.key(&e, .{ .code = .esc }));
    try std.testing.expect(!c.isOpen());
    // Stays closed for this word.
    _ = try e.insert("n");
    c.update(&e);
    try std.testing.expect(!c.isOpen());
    _ = try e.insert(" @mai");
    c.update(&e);
    try std.testing.expect(try c.key(&e, .{ .code = .down }));
    try std.testing.expect(try c.key(&e, .{ .code = .tab }));
    try std.testing.expectEqualStrings("read @main src/mainly.zig ", e.text.items);
    try std.testing.expect(!c.isOpen());
}

test "R26: new files do not move the selection" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    var c: Complete = .{};
    _ = try e.insert("@mai");
    c.files = &.{ "a/main.zig", "b/main.zig" };
    c.update(&e);
    _ = try c.key(&e, .{ .code = .down });
    c.files = &.{ "main.zig", "a/main.zig", "b/main.zig" };
    c.update(&e);
    try std.testing.expectEqualStrings("b/main.zig", c.files.?[c.matches[c.selected]]);
    // Another query, or a file that is gone: the best one.
    _ = try e.insert("n");
    c.update(&e);
    try std.testing.expectEqualStrings("main.zig", c.files.?[c.matches[c.selected]]);
    _ = try c.key(&e, .{ .code = .down });
    c.files = &.{ "main.zig", "b/main.zig" };
    c.update(&e);
    try std.testing.expectEqual(@as(usize, 0), c.selected);
    _ = try c.key(&e, .{ .code = .tab });
    try std.testing.expectEqualStrings("main.zig ", e.text.items);
}

test "R26: a file replaces the whole word, or nothing when it is too long" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    var c: Complete = .{ .files = &.{"src/main.zig"} };
    _ = try e.insert("see @main.zig\nand");
    e.cursor = "see @mai".len;
    c.update(&e);
    try std.testing.expect(try c.key(&e, .{ .code = .tab }));
    try std.testing.expectEqualStrings("see src/main.zig\nand", e.text.items);
    try std.testing.expectEqual("see src/main.zig".len, e.cursor);

    // No room: the text and the cursor stay.
    const filler = try std.testing.allocator.alloc(u8, @import("editor.zig").max_bytes - "@mai ".len);
    defer std.testing.allocator.free(filler);
    @memset(filler, 'x');
    try e.set("@mai ");
    _ = try e.insert(filler);
    e.cursor = "@ma".len;
    c.update(&e);
    try std.testing.expect(try c.key(&e, .{ .code = .tab }));
    try std.testing.expect(std.mem.startsWith(u8, e.text.items, "@mai x"));
    try std.testing.expectEqual("@ma".len, e.cursor);
}

test "R26: after a path that starts with @ was chosen the list is closed" {
    for ([_][]const u8{ "@node", "see @node" }) |before| for ([_][]const u8{ "", " b", ", b", "\nb" }) |after| {
        errdefer std.debug.print("text: {s}|{s}\n", .{ before, after });
        var e = Editor.init(std.testing.allocator);
        defer e.deinit();
        var c: Complete = .{ .files = &.{ "@types/node.d.ts", "a/@types/node.d.ts" } };
        _ = try e.insert(before);
        _ = try e.insert(after);
        e.cursor = before.len;
        c.update(&e);
        try std.testing.expectEqualStrings("@types/node.d.ts", c.files.?[c.matches[c.selected]]);
        try std.testing.expect(try c.key(&e, .{ .code = .enter }));
        try std.testing.expect(!c.isOpen());
        try std.testing.expect(!try c.key(&e, .{ .code = .enter })); // sends
        try std.testing.expect(std.mem.indexOf(u8, e.text.items, "@types/node.d.ts") != null);
        // The next one opens as always.
        e.clear();
        c.update(&e);
        _ = try e.insert("@");
        c.update(&e);
        try std.testing.expect(c.isOpen());
    };
}

test "R26: text behind the cursor goes only when the path has it" {
    const cases = [_]struct { in: []const u8, want: []const u8 }{
        .{ .in = "see @mai|foo bar", .want = "see src/main.zig |foo bar" },
        .{ .in = "(see @mai|) ok", .want = "(see src/main.zig|) ok" },
        .{ .in = "see @mai|, then", .want = "see src/main.zig|, then" },
        .{ .in = "a @mai|https://x.y/very/long", .want = "a src/main.zig |https://x.y/very/long" },
        .{ .in = "@mai|n.zig", .want = "src/main.zig |" },
        .{ .in = "(see @mai|n.zig), then", .want = "(see src/main.zig|), then" },
        .{ .in = "@mai|nice", .want = "src/main.zig |nice" },
        .{ .in = "@MAI|N.zig\tx", .want = "src/main.zig|\tx" },
        .{ .in = "@mai| bar", .want = "src/main.zig| bar" },
        .{ .in = "@mai|\nbar", .want = "src/main.zig|\nbar" },
        .{ .in = "`@mai`|", .want = "`@mai`|" },
        .{ .in = "@mai|\"}]>`'!?;:.", .want = "src/main.zig|\"}]>`'!?;:." },
        .{ .in = "@srcma|in.zig", .want = "src/main.zig |in.zig" },
        .{ .in = "@|main", .want = "src/main.zig |" },
    };
    for (cases) |case| {
        errdefer std.debug.print("text: {s}\n", .{case.in});
        var e = Editor.init(std.testing.allocator);
        defer e.deinit();
        var c: Complete = .{ .files = &.{"src/main.zig"} };
        const bar = std.mem.indexOfScalar(u8, case.in, '|').?;
        _ = try e.insert(case.in[0..bar]);
        _ = try e.insert(case.in[bar + 1 ..]);
        e.cursor = bar;
        c.update(&e);
        _ = try c.key(&e, .{ .code = .tab });
        var buf: [128]u8 = undefined;
        const got = try std.fmt.bufPrint(&buf, "{s}|{s}", .{ e.text.items[0..e.cursor], e.text.items[e.cursor..] });
        try std.testing.expectEqualStrings(case.want, got);
    }
}

test "R26: without memory nothing changes, and the list still takes keys" {
    const gpa = std.testing.allocator;
    var failed: usize = 0;
    // However much room the text has, and whichever allocation fails.
    for (0..40) |room| for (0..4) |fail_index| for ([_]keys.Code{ .tab, .esc, .down }) |next| {
        var e = Editor.init(gpa);
        defer e.deinit();
        try e.text.ensureTotalCapacityPrecise(gpa, "a @mai, b".len + room);
        _ = try e.insert("a @mai, b");
        e.cursor = "a @mai".len;
        var c: Complete = .{ .files = &.{ "src/main.zig", "src/mainly.zig" } };
        c.update(&e);
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index, .resize_fail_index = 0 });
        e.gpa = failing.allocator();
        defer e.gpa = gpa;
        if (c.key(&e, .{ .code = .tab })) |_| {
            try std.testing.expectEqualStrings("a src/main.zig, b", e.text.items);
            continue;
        } else |err| try std.testing.expectEqual(error.OutOfMemory, err);
        failed += 1;
        try std.testing.expectEqualStrings("a @mai, b", e.text.items);
        try std.testing.expectEqual("a @mai".len, e.cursor);
        e.gpa = gpa;
        try std.testing.expect(try c.key(&e, .{ .code = next }));
    };
    try std.testing.expect(failed > 0);
}

test "R22: slash commands complete, /compact among them" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    var c: Complete = .{};
    _ = try e.insert("/co");
    c.update(&e);
    try std.testing.expectEqual(@as(usize, 2), c.len);
    try std.testing.expectEqualStrings("/compact", commands[c.matches[0]]);
    try std.testing.expectEqualStrings("/cost", commands[c.matches[1]]);
    try std.testing.expect(try c.key(&e, .{ .code = .tab }));
    try std.testing.expectEqualStrings("/compact ", e.text.items);
    try std.testing.expect(!c.isOpen());

    for ([_][]const u8{ "/compact", "/", "//co", "x /co", "/co x" }) |t| {
        e.clear();
        _ = try e.insert(t);
        c.update(&e);
        errdefer std.debug.print("{s}\n", .{t});
        try std.testing.expect(!c.isOpen());
    }
    e.clear();
    _ = try e.insert("/m");
    c.update(&e);
    try std.testing.expectEqual(@as(usize, 3), c.len); // /model, /mode, /mcp
    try std.testing.expect(try c.key(&e, .{ .code = .down }));
    try std.testing.expect(try c.key(&e, .{ .code = .enter }));
    try std.testing.expectEqualStrings("/mode ", e.text.items);
    // Esc closes it for the word.
    e.clear();
    _ = try e.insert("/c");
    c.update(&e);
    try std.testing.expect(c.isOpen());
    try std.testing.expect(try c.key(&e, .{ .code = .esc }));
    _ = try e.insert("o");
    c.update(&e);
    try std.testing.expect(!c.isOpen());
    // Another word, typed without an update in between (as after a sent prompt), opens it again.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    e.clear();
    _ = try e.insert("/he");
    c.update(&e);
    try std.testing.expectEqual(@as(usize, 1), (try c.rows(arena.allocator(), 40, 8)).len);
}

test "R30: skills complete after the commands, with their descriptions" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    var c: Complete = .{ .skills = &.{ .{ .name = "deploy", .description = "Deploys the app" }, .{ .name = "cleanup", .description = "Removes build output" } } };
    _ = try e.insert("/c");
    c.update(&e);
    try std.testing.expectEqual(@as(usize, 4), c.len); // /compact, /clear, /cost, /cleanup
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const rows_ = try c.rows(arena.allocator(), 60, 8);
    var last: std.ArrayList(u8) = .empty;
    for (rows_[rows_.len - 1].spans) |s| try last.appendSlice(arena.allocator(), s.text);
    try std.testing.expect(std.mem.indexOf(u8, last.items, "/cleanup") != null);
    try std.testing.expect(std.mem.indexOf(u8, last.items, "Removes build output") != null);
    for (0..3) |_| try std.testing.expect(try c.key(&e, .{ .code = .down }));
    try std.testing.expect(try c.key(&e, .{ .code = .tab }));
    try std.testing.expectEqualStrings("/cleanup ", e.text.items);
    e.clear();
    _ = try e.insert("/deploy");
    c.update(&e);
    try std.testing.expect(!c.isOpen()); // a whole name
    e.clear();
    _ = try e.insert("/ho");
    c.update(&e);
    try std.testing.expectEqualStrings("/hooks", commands[c.matches[0]]);
}
