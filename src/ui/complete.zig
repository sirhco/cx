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
    /// The `@` whose list the user closed.
    closed: ?usize = null,

    /// Call after every change of the text or the files.
    pub fn update(c: *Complete, e: *const Editor) void {
        c.len = 0;
        c.selected = 0;
        const m = mention(e.text.items, e.cursor) orelse {
            c.closed = null;
            return;
        };
        if (c.closed == m.at) return;
        const files = c.files orelse return;
        c.len = picker.best(m.query, files, &c.matches).len;
    }

    pub fn isOpen(c: *const Complete) bool {
        return c.len > 0;
    }

    /// True when the open list used the key.
    pub fn key(c: *Complete, e: *Editor, k: keys.Key) !bool {
        if (!c.isOpen() or !k.plain()) return false;
        switch (k.code) {
            .up => c.selected -|= 1,
            .down => c.selected = @min(c.selected + 1, c.len - 1),
            .esc => {
                c.closed = mention(e.text.items, e.cursor).?.at;
                c.update(e);
            },
            .enter, .tab => {
                const m = mention(e.text.items, e.cursor).?;
                const path = c.files.?[c.matches[c.selected]];
                // Too long for the composer: nothing is put in.
                if (try e.replace(m.at, path) == .handled) _ = try e.insert(" ");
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
