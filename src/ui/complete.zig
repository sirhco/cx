//! `@` completion: finds the word at the cursor and lists the files that fit it.
const std = @import("std");
const keys = @import("keys.zig");
const picker = @import("picker.zig");
const Editor = @import("editor.zig").Editor;
const Row = @import("wrap.zig").Row;

pub const max_rows = 8;

/// The `@word` that ends at the cursor: the index of its `@`, and what follows it.
pub const Mention = struct { at: usize, query: []const u8 };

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

    /// Call after every change of the text or the files. With the same word the selected path
    /// stays selected, if it is still listed.
    pub fn update(c: *Complete, e: *const Editor) void {
        const was_open = c.isOpen();
        c.len = 0;
        c.selected = 0;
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

    fn hash(path: []const u8) u64 {
        return std.hash.Wyhash.hash(0, path);
    }

    fn select(c: *Complete, i: usize) void {
        c.selected = i;
        if (i < c.len) c.path = hash(c.files.?[c.matches[i]]);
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
                c.closed = mention(e.text.items, e.cursor).?.at;
                c.update(e);
            },
            .enter, .tab => {
                const m = mention(e.text.items, e.cursor).?;
                const path = c.files.?[c.matches[c.selected]];
                // All of the word, also what is behind the cursor.
                const cursor = e.cursor;
                const t = e.text.items;
                while (e.cursor < t.len and !std.ascii.isWhitespace(t[e.cursor])) e.cursor += 1;
                const result = e.replace(m.at, path) catch |err| {
                    e.cursor = cursor;
                    return err;
                };
                // Too long for the composer: nothing is put in.
                if (result == .handled) _ = try e.insert(" ") else e.cursor = cursor;
                c.update(e);
            },
            else => return false,
        }
        return true;
    }

    pub fn rows(c: *const Complete, arena: std.mem.Allocator, width: usize, limit: usize) ![]const Row {
        var items: [max_rows]picker.Item = undefined;
        for (c.matches[0..c.len], items[0..c.len]) |m, *i| i.* = .{ .label = c.files.?[m] };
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

test "R26: a file replaces the whole word" {
    var e = Editor.init(std.testing.allocator);
    defer e.deinit();
    var c: Complete = .{ .files = &.{"src/main.zig"} };
    _ = try e.insert("see @main.zig\nand");
    e.cursor = "see @mai".len;
    c.update(&e);
    try std.testing.expect(try c.key(&e, .{ .code = .tab }));
    try std.testing.expectEqualStrings("see src/main.zig \nand", e.text.items);
    try std.testing.expectEqual("see src/main.zig ".len, e.cursor);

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
