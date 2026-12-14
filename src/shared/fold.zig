//! Names as a file system without regard to letter case compares them (macOS volumes usually).
const std = @import("std");

/// What follows in `text` after `prefix`; null when `text` starts differently. Of the letters
/// outside ASCII only those are known that such a system takes for ASCII ones.
pub fn after(text: []const u8, prefix: []const u8) ?[]const u8 {
    var t: Fold = .{ .text = text };
    var p: Fold = .{ .text = prefix };
    while (p.next()) |c| if (t.next() != c) return null;
    return if (t.second == null) text[t.at..] else null;
}

pub fn eql(a: []const u8, b: []const u8) bool {
    const rest = after(a, b) orelse return false;
    return rest.len == 0;
}

const Fold = struct {
    text: []const u8,
    at: usize = 0,
    /// The second letter of a character that stands for two.
    second: ?u8 = null,

    const letters = [_][2][]const u8{
        .{ "\u{17f}", "s" },   .{ "\u{212a}", "k" },  .{ "\u{df}", "ss" },
        .{ "\u{1e9e}", "ss" }, .{ "\u{fb01}", "fi" },
    };

    fn next(self: *Fold) ?u8 {
        if (self.second) |c| {
            self.second = null;
            return c;
        }
        if (self.at == self.text.len) return null;
        for (letters) |l| if (std.mem.startsWith(u8, self.text[self.at..], l[0])) {
            self.at += l[0].len;
            if (l[1].len == 2) self.second = l[1][1];
            return l[1][0];
        };
        self.at += 1;
        return std.ascii.toLower(self.text[self.at - 1]);
    }
};

test "names without regard to letter case" {
    try std.testing.expectEqualStrings("/a", after("N/.CX/a", "n/.cx").?);
    try std.testing.expectEqual(null, after("\u{df}", "s")); // not half a character
    try std.testing.expect(eql("cx.j\u{17f}onc", "cx.jsonc") and eql("\u{212a}", "K") and !eql("cx.jsoncx", "cx.jsonc") and !eql("cx.json", "cx.jsonc"));
}
