//! Styled text and how it is written. Colours are the terminal's own 16 (R9); with colour off
//! only bold, dim, italic, underline and strikethrough are written.
const std = @import("std");

pub const Color = enum(u4) { default, red, green, yellow, blue, magenta, cyan, gray };

pub const Style = packed struct(u16) {
    fg: Color = .default,
    bold: bool = false,
    dim: bool = false,
    italic: bool = false,
    underline: bool = false,
    strike: bool = false,
    _: u7 = 0,

    pub fn eql(a: Style, b: Style) bool {
        return @as(u16, @bitCast(a)) == @as(u16, @bitCast(b));
    }

    /// `self` with everything that `over` sets.
    pub fn with(self: Style, over: Style) Style {
        var s: Style = @bitCast(@as(u16, @bitCast(self)) | (@as(u16, @bitCast(over)) & ~@as(u16, 0xf)));
        s.fg = if (over.fg == .default) self.fg else over.fg;
        return s;
    }
};

/// `text` is sanitized (`shared.sanitize`).
pub const Span = struct { text: []const u8, style: Style = .{} };

/// Writes the spans, each change of style as one SGR sequence, and ends in the default style.
pub fn writeSpans(w: *std.Io.Writer, spans: []const Span, color: bool) !void {
    var now: Style = .{};
    for (spans) |s| {
        if (s.text.len == 0) continue;
        try change(w, &now, s.style, color);
        try w.writeAll(s.text);
    }
    try change(w, &now, .{}, color);
}

fn change(w: *std.Io.Writer, now: *Style, wanted: Style, color: bool) !void {
    var to = wanted;
    if (!color) to.fg = .default;
    if (now.eql(to)) return;
    now.* = to;
    try w.writeAll("\x1b[0");
    if (to.bold) try w.writeAll(";1");
    if (to.dim) try w.writeAll(";2");
    if (to.italic) try w.writeAll(";3");
    if (to.underline) try w.writeAll(";4");
    if (to.strike) try w.writeAll(";9");
    switch (to.fg) {
        .default => {},
        .gray => try w.writeAll(";90"),
        else => |c| try w.print(";{d}", .{30 + @as(u8, @backingInt(c))}),
    }
    try w.writeByte('m');
}

test "R9: one sequence per change, and no colour when it is off" {
    var buf: [128]u8 = undefined;
    const spans = [_]Span{ .{ .text = "a" }, .{ .text = "b", .style = .{ .fg = .red, .bold = true } }, .{ .text = "" }, .{ .text = "c", .style = .{ .fg = .red, .bold = true } }, .{ .text = "d", .style = .{ .fg = .gray } } };
    var w: std.Io.Writer = .fixed(&buf);
    try writeSpans(&w, &spans, true);
    try std.testing.expectEqualStrings("a\x1b[0;1;31mbc\x1b[0;90md\x1b[0m", w.buffered());
    w = .fixed(&buf);
    try writeSpans(&w, &spans, false);
    try std.testing.expectEqualStrings("a\x1b[0;1mbc\x1b[0md", w.buffered());
}

test "with keeps what the other style does not set" {
    const s = (Style{ .fg = .red, .dim = true }).with(.{ .bold = true });
    try std.testing.expect(s.eql(.{ .fg = .red, .dim = true, .bold = true }));
    try std.testing.expectEqual(Color.blue, s.with(.{ .fg = .blue }).fg);
}
