//! How many rows each part of the live region gets.
const std = @import("std");

/// From top to bottom.
pub const Heights = struct {
    /// The open block of the reply. Loses its first rows.
    reply: usize = 0,
    /// An empty row under the transcript.
    space: usize = 0,
    /// LA R4: the turn's status row, with the running tools' rows under it (R5).
    status: usize = 0,
    tools: usize = 0,
    queued: usize = 0,
    notice: usize = 0,
    /// What a permission or question prompt says, and the row or rows that take the answer.
    prompt: usize = 0,
    answer: usize = 0,
    composer: usize = 0,
    /// A picker or the completion list.
    list: usize = 0,
    footer: usize = 0,

    pub fn total(h: Heights) usize {
        var n: usize = 0;
        inline for (comptime std.meta.fieldNames(Heights)) |f| n += @field(h, f);
        return n;
    }
};

/// `want`, made smaller until it has at most `max` rows. `max` is at least 2.
pub fn fit(want: Heights, max: usize) Heights {
    var h = want;
    const steps = [_]struct { []const u8, usize }{
        .{ "space", 0 },  .{ "reply", 0 },    .{ "tools", 1 },  .{ "list", 1 },
        .{ "prompt", 1 }, .{ "composer", 1 }, .{ "notice", 0 }, .{ "queued", 0 },
        .{ "tools", 0 },  .{ "list", 0 },     .{ "prompt", 0 }, .{ "status", 0 },
        .{ "footer", 0 }, .{ "answer", 1 },
    };
    inline for (steps) |s| {
        const over = h.total() -| max;
        const field = &@field(h, s[0]);
        field.* -= @min(over, field.* -| s[1]);
    }
    return h;
}

test "R6: parts shrink in order and the composer and footer stay" {
    const want: Heights = .{ .reply = 12, .space = 1, .tools = 3, .status = 1, .queued = 1, .composer = 10, .list = 8, .footer = 1 };
    try std.testing.expectEqual(want, fit(want, 37));
    try std.testing.expectEqual(@as(usize, 2), fit(want, 26).reply);
    const h = fit(want, 8);
    try std.testing.expectEqual(Heights{ .tools = 1, .status = 1, .queued = 1, .composer = 3, .list = 1, .footer = 1 }, h);
    const tiny = fit(want, 5);
    try std.testing.expectEqual(Heights{ .tools = 1, .status = 1, .composer = 1, .list = 1, .footer = 1 }, tiny);
    const prompt: Heights = .{ .reply = 4, .space = 1, .tools = 1, .status = 1, .queued = 1, .notice = 1, .prompt = 60, .answer = 2, .footer = 1 };
    try std.testing.expectEqual(Heights{ .prompt = 1, .answer = 2, .status = 1, .footer = 1 }, fit(prompt, 5));
    for (2..70) |max| try std.testing.expect(fit(prompt, max).total() <= max and fit(want, max).total() <= max);
}

test "LA R6: four tools in eight rows: the composer and the footer keep theirs, the status row stays, the tools get three" {
    const want: Heights = .{ .space = 1, .status = 1, .tools = 4, .composer = 3, .footer = 1 };
    try std.testing.expectEqual(Heights{ .status = 1, .tools = 3, .composer = 3, .footer = 1 }, fit(want, 8));
}
