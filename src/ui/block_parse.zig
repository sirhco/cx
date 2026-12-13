// Ported from vercel-labs/fx src/core/agent/presentation/block_parse.zig (Apache-2.0).
//! What a line of markdown starts. Only the block types that `markdown.zig` renders.
const std = @import("std");

const blanks = " \t";

pub const CodeFence = struct {
    marker: u8,
    /// Number of marker characters in the run; a closing fence needs at least this many.
    run: usize,
    /// Columns before the fence, stripped from the block's code lines.
    indent: usize,
};

pub fn isBlank(line: []const u8) bool {
    return std.mem.trim(u8, line, blanks).len == 0;
}

/// Bytes of blanks before the text.
fn indentBytes(line: []const u8) usize {
    return line.len - std.mem.trimStart(u8, line, blanks).len;
}

/// Columns of blanks before the text.
pub fn indentOf(line: []const u8) usize {
    return columnAt(line, indentBytes(line));
}

/// The column of byte `at`, where a tab goes to the next multiple of 4. Any other character
/// counts as one column: meant for blanks and list markers.
pub fn columnAt(line: []const u8, at: usize) usize {
    var n: usize = 0;
    for (line[0..at]) |b| {
        if (b == '\t') n += 4 - n % 4 else if (b & 0xc0 != 0x80) n += 1;
    }
    return n;
}

/// Parses an opening or closing fence of three or more backticks or tildes, allowing any
/// leading spaces so fences inside list items are recognized.
pub fn parseCodeFence(line: []const u8) ?CodeFence {
    const start = indentBytes(line);
    if (start >= line.len) return null;
    const marker = line[start];
    if (marker != '`' and marker != '~') return null;
    var i = start;
    while (i < line.len and line[i] == marker) i += 1;
    const run = i - start;
    if (run < 3) return null;
    // "```x```" is a code span, not a fence.
    if (marker == '`' and std.mem.indexOfScalar(u8, line[i..], '`') != null) return null;
    return .{ .marker = marker, .run = run, .indent = columnAt(line, start) };
}

/// True when `line` closes a block opened by `open`: same marker, a run at least as long, and
/// nothing but whitespace after it.
pub fn closesCodeFence(line: []const u8, open: CodeFence) bool {
    const fence = parseCodeFence(line) orelse return false;
    if (fence.marker != open.marker or fence.run < open.run) return false;
    return isBlank(line[indentBytes(line) + fence.run ..]);
}

pub fn codeFenceLanguage(line: []const u8, fence: CodeFence) []const u8 {
    const info = std.mem.trim(u8, line[indentBytes(line) + fence.run ..], blanks);
    return info[0 .. std.mem.indexOfAny(u8, info, " \t{,") orelse info.len];
}

/// Strips up to `indent` columns of leading blanks so code inside an indented list item renders
/// flush with the fence. A tab that starts before `indent` goes as a whole.
pub fn stripFenceIndent(line: []const u8, indent: usize) []const u8 {
    const end = indentBytes(line);
    var i: usize = 0;
    var cols: usize = 0;
    while (i < end and cols < indent) : (i += 1) cols += if (line[i] == '\t') 4 - cols % 4 else 1;
    return line[i..];
}

pub const Header = struct { level: usize, content: []const u8 };

/// ATX heading: up to three leading spaces, one to six `#`, a space, then content with any
/// closing `#` run removed.
pub fn parseHeader(line: []const u8) ?Header {
    if (indentOf(line) > 3) return null;
    const start = indentBytes(line);
    var level: usize = 0;
    while (level < 6 and start + level < line.len and line[start + level] == '#') level += 1;
    if (level == 0) return null;
    const marker_end = start + level;
    if (marker_end < line.len and line[marker_end] != ' ') return null;
    const content = std.mem.trim(u8, line[marker_end..], blanks);
    const open = std.mem.trimEnd(u8, content, "#");
    if (open.len == 0 or open.len == content.len) return .{ .level = level, .content = open };
    return .{ .level = level, .content = if (open[open.len - 1] == ' ') std.mem.trimEnd(u8, open, blanks) else content };
}

pub const ListItem = struct {
    /// Columns before the marker.
    indent: usize,
    /// The number with its `.` or `)`; empty for an unordered item.
    number: []const u8,
    content: []const u8,
};

/// Accepts `-`, `*` and `+` plus a literal bullet, and numbers of at most nine digits.
pub fn parseListItem(line: []const u8) ?ListItem {
    const start = indentBytes(line);
    const rest = line[start..];
    if (rest.len == 0) return null;
    var len: usize = 0;
    if (rest[0] == '-' or rest[0] == '*' or rest[0] == '+') {
        len = 1;
    } else if (std.mem.startsWith(u8, rest, "•")) {
        len = "•".len;
    } else {
        while (len < rest.len and std.ascii.isDigit(rest[len])) len += 1;
        if (len == 0 or len > 9 or len == rest.len or (rest[len] != '.' and rest[len] != ')')) return null;
        len += 1;
    }
    if (len >= rest.len or (rest[len] != ' ' and rest[len] != '\t')) return null;
    return .{ .indent = columnAt(line, start), .number = if (std.ascii.isDigit(rest[0])) rest[0..len] else "", .content = std.mem.trimStart(u8, rest[len..], blanks) };
}

pub const Task = struct { done: bool, content: []const u8 };

pub fn parseTask(content: []const u8) ?Task {
    if (content.len < 4 or content[0] != '[' or content[2] != ']' or content[3] != ' ') return null;
    return switch (content[1]) {
        ' ' => .{ .done = false, .content = content[4..] },
        'x', 'X' => .{ .done = true, .content = content[4..] },
        else => null,
    };
}

/// The line without one `>` and the space after it, or null.
pub fn stripQuote(line: []const u8) ?[]const u8 {
    const rest = std.mem.trimStart(u8, line, " ");
    if (rest.len == 0 or rest[0] != '>') return null;
    return if (rest.len > 1 and rest[1] == ' ') rest[2..] else rest[1..];
}

pub fn isHorizontalRule(line: []const u8) bool {
    const trimmed = std.mem.trim(u8, line, blanks);
    if (trimmed.len < 3 or std.mem.indexOfScalar(u8, "-*_", trimmed[0]) == null) return false;
    var count: usize = 0;
    for (trimmed) |c| {
        if (c == trimmed[0]) count += 1 else if (c != ' ' and c != '\t') return false;
    }
    return count >= 3;
}

pub fn isPipeLine(line: []const u8) bool {
    for (line, 0..) |c, i| if (c == '|' and (i == 0 or line[i - 1] != '\\')) return true;
    return false;
}

/// The line between a table's head and its rows.
pub fn isSeparatorLine(line: []const u8) bool {
    var dash = false;
    for (line) |c| switch (c) {
        '-' => dash = true,
        '|', ':', ' ', '\t' => {},
        else => return false,
    };
    return dash and isPipeLine(line);
}

test "a tab goes to the next multiple of four" {
    const t = std.testing;
    try t.expectEqual(@as(usize, 8), indentOf("  \t\tx"));
    try t.expectEqual(@as(usize, 4), parseListItem(" \t- x").?.indent);
    try t.expectEqual(CodeFence{ .marker = '~', .run = 3, .indent = 4 }, parseCodeFence("\t~~~ zig").?);
    try t.expectEqualStrings("zig", codeFenceLanguage("\t~~~ zig", parseCodeFence("\t~~~ zig").?));
    try t.expect(closesCodeFence("\t~~~", parseCodeFence("~~~").?));
    try t.expectEqualStrings("\tx", stripFenceIndent("\t\tx", 3));
    try t.expectEqualStrings(" x", stripFenceIndent("    x", 3));
    try t.expect(parseHeader("\t# x") == null);
}

test "fences, headings, items, tasks, quotes, rules, tables" {
    const t = std.testing;
    const f = parseCodeFence("  ```zig title").?;
    try t.expectEqual(CodeFence{ .marker = '`', .run = 3, .indent = 2 }, f);
    try t.expectEqualStrings("zig", codeFenceLanguage("  ```zig title", f));
    try t.expect(closesCodeFence("````  ", f) and !closesCodeFence("``` x", f) and !closesCodeFence("~~~", f));
    try t.expect(parseCodeFence("```a```") == null and parseCodeFence("``") == null);
    try t.expectEqualStrings("Title", parseHeader("## Title ##").?.content);
    try t.expectEqualStrings("C#", parseHeader("# C#").?.content);
    try t.expect(parseHeader("#no") == null and parseHeader("#######") == null);
    try t.expectEqualStrings("12)", parseListItem("  12) x").?.number);
    try t.expectEqualStrings("x", parseListItem("* x").?.content);
    try t.expect(parseListItem("-x") == null and parseListItem("1.") == null and parseListItem("1234567890. x") == null);
    try t.expect(parseTask("[x] a").?.done and !parseTask("[ ] a").?.done and parseTask("[a] b") == null);
    try t.expectEqualStrings("> b", stripQuote("> > b").?);
    try t.expect(isHorizontalRule("- - -") and isHorizontalRule("***") and !isHorizontalRule("--") and !isHorizontalRule("-a-"));
    try t.expect(isSeparatorLine("|:--|--:|") and !isSeparatorLine("---") and !isSeparatorLine("| a |"));
    try t.expect(isPipeLine("a | b") and !isPipeLine("a \\| b"));
}
