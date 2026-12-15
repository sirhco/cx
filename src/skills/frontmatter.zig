//! The front matter of a `SKILL.md` (M2c R26): a `---` block at the very top with `name` and
//! `description`, each a plain, single-quoted or double-quoted scalar, or a `>` / `|` block
//! scalar. Other keys are ignored. A file of a skill folder is outside bytes: nothing here fails
//! on any input but for memory.
const std = @import("std");
const repeat = @import("../shared/shared.zig").text.repeat;

pub const max_name_bytes = 64;
pub const max_description_chars = 1024;

pub const Front = struct {
    name: []const u8,
    description: []const u8,
    /// What follows the block.
    body: []const u8,
};

/// Either the skill's name and description, or why it has none that cx can use.
pub const Parsed = union(enum) { ok: Front, bad: []const u8 };

pub const no_block = "no front matter (a --- block at the top)";
pub const unclosed_block = "the front matter has no closing ---";
pub const no_name = "no name in the front matter";
pub const bad_name = "name must be 1 to 64 of a-z, 0-9 and -";
pub const no_description = "no description in the front matter";
pub const bad_description = "description must be 1 to 1,024 characters";
pub const unclosed_quote = "a quoted value is not closed";

/// The block's lines, and the body after it. Null when `text` has no closed block.
const Block = struct { lines: []const u8, body: []const u8 };

fn block(text: []const u8) union(enum) { none, unclosed, some: Block } {
    const first = firstLine(text);
    if (!std.mem.eql(u8, trimCr(first.line), "---")) return .none;
    var at = first.next;
    while (at < text.len) {
        const l = firstLine(text[at..]);
        if (std.mem.eql(u8, trimCr(l.line), "---")) return .{ .some = .{ .lines = text[first.next..at], .body = text[at + l.next ..] } };
        at += l.next;
    }
    return .unclosed;
}

const Line = struct { line: []const u8, next: usize };

fn firstLine(text: []const u8) Line {
    const end = std.mem.indexOfScalar(u8, text, '\n') orelse return .{ .line = text, .next = text.len };
    return .{ .line = text[0..end], .next = end + 1 };
}

fn trimCr(l: []const u8) []const u8 {
    return std.mem.trimEnd(u8, l, "\r");
}

/// The body of `text`: what follows a closed front matter block, else all of it. Leading blank
/// lines go.
pub fn body(text: []const u8) []const u8 {
    const rest = switch (block(text)) {
        .some => |b| b.body,
        else => text,
    };
    return std.mem.trimStart(u8, rest, "\r\n");
}

pub fn parse(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}!Parsed {
    const b = switch (block(text)) {
        .none => return .{ .bad = no_block },
        .unclosed => return .{ .bad = unclosed_block },
        .some => |x| x,
    };
    var name: ?[]const u8 = null;
    var description: ?[]const u8 = null;
    var at: usize = 0;
    while (at < b.lines.len) {
        const l = firstLine(b.lines[at..]);
        at += l.next;
        const line = trimCr(l.line);
        // A key of the top level starts at the first column; anything else belongs to another.
        if (line.len == 0 or line[0] == ' ' or line[0] == '\t' or line[0] == '#') continue;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = std.mem.trimEnd(u8, line[0..colon], " \t");
        const want = std.mem.eql(u8, key, "name") or std.mem.eql(u8, key, "description");
        if (!want) continue;
        // The lines that belong to the value: those that are indented, and blank ones.
        var more_end = at;
        while (more_end < b.lines.len) {
            const next = firstLine(b.lines[more_end..]);
            const nl = trimCr(next.line);
            if (nl.len > 0 and nl[0] != ' ' and nl[0] != '\t') break;
            more_end += next.next;
        }
        const value = try scalar(a, std.mem.trim(u8, line[colon + 1 ..], " \t"), b.lines[at..more_end]) orelse return .{ .bad = unclosed_quote };
        at = more_end;
        if (std.mem.eql(u8, key, "name")) name = value else description = value;
    }
    const n = name orelse return .{ .bad = no_name };
    if (!validName(n)) return .{ .bad = bad_name };
    const d = description orelse return .{ .bad = no_description };
    const chars = std.unicode.utf8CountCodepoints(d) catch return .{ .bad = bad_description };
    if (chars == 0 or chars > max_description_chars) return .{ .bad = bad_description };
    return .{ .ok = .{ .name = n, .description = d, .body = std.mem.trimStart(u8, b.body, "\r\n") } };
}

pub fn validName(n: []const u8) bool {
    if (n.len == 0 or n.len > max_name_bytes) return false;
    for (n) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-')) return false;
    return true;
}

/// The value after `key:` on its line, with the indented lines that follow it. Null: a quote
/// that is not closed on its line.
fn scalar(a: std.mem.Allocator, head: []const u8, more: []const u8) error{OutOfMemory}!?[]const u8 {
    if (head.len > 0 and (head[0] == '>' or head[0] == '|')) return try blockScalar(a, head[0] == '>', more);
    if (head.len > 0 and head[0] == '\'') return try singleQuoted(a, head);
    if (head.len > 0 and head[0] == '"') return try doubleQuoted(a, head);
    // Plain: a comment after a space ends it; indented lines go on with a space between.
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, plainPart(head));
    var it = std.mem.splitScalar(u8, more, '\n');
    while (it.next()) |raw| {
        const l = std.mem.trim(u8, trimCr(raw), " \t");
        if (l.len == 0) continue;
        if (out.items.len > 0) try out.append(a, ' ');
        try out.appendSlice(a, plainPart(l));
    }
    return out.items;
}

fn plainPart(s: []const u8) []const u8 {
    if (std.mem.startsWith(u8, s, "#")) return "";
    const cut = std.mem.indexOf(u8, s, " #") orelse s.len;
    return std.mem.trimEnd(u8, s[0..cut], " \t");
}

fn singleQuoted(a: std.mem.Allocator, head: []const u8) error{OutOfMemory}!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    while (i < head.len) : (i += 1) {
        if (head[i] != '\'') {
            try out.append(a, head[i]);
            continue;
        }
        if (i + 1 < head.len and head[i + 1] == '\'') {
            try out.append(a, '\'');
            i += 1;
            continue;
        }
        return out.items;
    }
    return null;
}

fn doubleQuoted(a: std.mem.Allocator, head: []const u8) error{OutOfMemory}!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 1;
    while (i < head.len) : (i += 1) {
        const c = head[i];
        if (c == '"') return out.items;
        if (c != '\\' or i + 1 == head.len) {
            try out.append(a, c);
            continue;
        }
        i += 1;
        try out.append(a, switch (head[i]) {
            'n' => '\n',
            't' => '\t',
            else => |x| x, // \" \\ \/ and the rest as themselves
        });
    }
    return null;
}

/// `|` keeps the line breaks, `>` folds lines into one with a space, and a blank line into a line
/// break. The indentation of the first line that is not blank is taken off every line.
fn blockScalar(a: std.mem.Allocator, fold: bool, more: []const u8) error{OutOfMemory}![]const u8 {
    var indent: ?usize = null;
    var out: std.ArrayList(u8) = .empty;
    var blank_run: usize = 0;
    var it = std.mem.splitScalar(u8, more, '\n');
    while (it.next()) |raw| {
        const l = trimCr(raw);
        const trimmed = std.mem.trimStart(u8, l, " \t");
        if (trimmed.len == 0) {
            blank_run += 1;
            continue;
        }
        const ind = indent orelse l.len - trimmed.len;
        indent = ind;
        const text = if (l.len - trimmed.len >= ind) l[ind..] else trimmed;
        if (out.items.len > 0) {
            if (!fold) {
                try out.appendNTimes(a, '\n', blank_run + 1);
            } else if (blank_run > 0) {
                try out.appendNTimes(a, '\n', blank_run);
            } else try out.append(a, ' ');
        }
        blank_run = 0;
        try out.appendSlice(a, text);
    }
    return out.items;
}

test "R26: front matter in every form cx reads, and what it refuses" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Ok = struct { []const u8, []const u8, []const u8 };
    for ([_]Ok{
        .{ "---\nname: pdf\ndescription: Fill PDF forms\n---\nBody\n", "pdf", "Fill PDF forms" },
        .{ "---\r\nname: pdf\r\ndescription: Fill#forms # a comment\r\n---\r\n", "pdf", "Fill#forms" },
        .{ "---\nname: 'it-s'\ndescription: 'it''s quoted'\n---\n", "it-s", "it's quoted" },
        .{ "---\nname: \"a1\"\ndescription: \"line\\none \\\"q\\\"\"\n---\n", "a1", "line\none \"q\"" },
        .{ "---\nname: x\ndescription: >\n  folded\n  into one\n\n  and two\nallowed-tools: Bash\n---\n", "x", "folded into one\nand two" },
        .{ "---\nname: x\ndescription: |-\n  kept\n    indented\n  lines\n---\n", "x", "kept\n  indented\nlines" },
        .{ "---\ndescription: plain\n  goes on\nname: y-2\nmetadata:\n  name: other\n---\n", "y-2", "plain goes on" },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        const p = try parse(a, c[0]);
        try std.testing.expectEqualStrings(c[1], p.ok.name);
        try std.testing.expectEqualStrings(c[2], p.ok.description);
    }
    const Bad = struct { []const u8, []const u8 };
    for ([_]Bad{
        .{ "name: x\ndescription: y\n", no_block },
        .{ "\n---\nname: x\ndescription: y\n---\n", no_block },
        .{ "---\nname: x\ndescription: y\n", unclosed_block },
        .{ "---\ndescription: y\n---\n", no_name },
        .{ "---\nname: Big\ndescription: y\n---\n", bad_name },
        .{ "---\nname: " ++ repeat("a", 65) ++ "\ndescription: y\n---\n", bad_name },
        .{ "---\nname: ''\ndescription: y\n---\n", bad_name },
        .{ "---\nname: x\n---\n", no_description },
        .{ "---\nname: x\ndescription:\n---\n", bad_description },
        .{ "---\nname: x\ndescription: " ++ repeat("d", 1025) ++ "\n---\n", bad_description },
        .{ "---\nname: x\ndescription: 'open\n---\n", unclosed_quote },
        .{ "---\nname: x\ndescription: \"\xff\"\n---\n", bad_description },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        try std.testing.expectEqualStrings(c[1], (try parse(a, c[0])).bad);
    }
    // 1,024 characters of more than one byte each are fine.
    const wide = "---\nname: w\ndescription: " ++ repeat("é", 1024) ++ "\n---\n";
    try std.testing.expectEqual(@as(usize, 2048), (try parse(a, wide)).ok.description.len);
}

test "R29: the body is what follows the front matter" {
    try std.testing.expectEqualStrings("Body\nmore\n", body("---\nname: x\n---\n\nBody\nmore\n"));
    try std.testing.expectEqualStrings("no block\n", body("no block\n"));
    try std.testing.expectEqualStrings("---\nopen\n", body("---\nopen\n"));
}

test "fuzz: skill_frontmatter" {
    try std.testing.fuzz({}, struct {
        fn one(_: void, smith: *std.testing.Smith) !void {
            var buf: [4096]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const b = body(bytes);
            try std.testing.expect(std.mem.endsWith(u8, bytes, b));
            switch (try parse(arena.allocator(), bytes)) {
                .ok => |f| {
                    try std.testing.expect(validName(f.name));
                    const n = try std.unicode.utf8CountCodepoints(f.description);
                    try std.testing.expect(n >= 1 and n <= max_description_chars);
                    try std.testing.expectEqualStrings(b, f.body);
                },
                .bad => |why| try std.testing.expect(why.len > 0),
            }
        }
    }.one, .{ .corpus = &.{@import("fuzz_seed").slice("---\nname: pdf\ndescription: >\n  Fill PDF\n  forms\nother: 'x'\n---\nBody\n")} });
}
