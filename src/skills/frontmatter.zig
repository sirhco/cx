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

/// One key of the top level: the value on its line, trimmed, and the lines that belong to it.
pub const Field = struct {
    key: []const u8,
    head: []const u8,
    more: []const u8,

    /// The value as a scalar (plain, quoted, or a `>`/`|` block). Null: a quote not closed on
    /// its line.
    pub fn value(f: Field, a: std.mem.Allocator) error{OutOfMemory}!?[]const u8 {
        return scalar(a, f.head, f.more);
    }
};

/// The keys of a block in order. A key starts at the first column. The lines that belong to
/// it are the indented and the blank ones, and with `dash_items` (agent files, M3b R4), `- `
/// lines at the first column below a key whose value is empty, as YAML's block lists allow.
pub const Fields = struct {
    lines: []const u8,
    at: usize = 0,
    dash_items: bool = false,

    pub fn next(f: *Fields) ?Field {
        while (f.at < f.lines.len) {
            const l = firstLine(f.lines[f.at..]);
            f.at += l.next;
            const line = trimCr(l.line);
            if (line.len == 0 or line[0] == ' ' or line[0] == '\t' or line[0] == '#') continue;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const head = std.mem.trim(u8, line[colon + 1 ..], " \t");
            const start = f.at;
            while (f.at < f.lines.len) {
                const n = firstLine(f.lines[f.at..]);
                const nl = trimCr(n.line);
                const item = f.dash_items and head.len == 0 and nl.len > 0 and nl[0] == '-';
                if (nl.len > 0 and nl[0] != ' ' and nl[0] != '\t' and !item) break;
                f.at += n.next;
            }
            return .{ .key = std.mem.trimEnd(u8, line[0..colon], " \t"), .head = head, .more = f.lines[start..f.at] };
        }
        return null;
    }
};

/// A block's fields and the body after it (leading blank lines removed).
pub const Opened = union(enum) { none, unclosed, some: struct { fields: Fields, body: []const u8 } };

pub fn open(text: []const u8) Opened {
    return switch (block(text)) {
        .none => .none,
        .unclosed => .unclosed,
        .some => |b| .{ .some = .{ .fields = .{ .lines = b.lines }, .body = std.mem.trimStart(u8, b.body, "\r\n") } },
    };
}

pub fn parse(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}!Parsed {
    var s = switch (open(text)) {
        .none => return .{ .bad = no_block },
        .unclosed => return .{ .bad = unclosed_block },
        .some => |x| x,
    };
    var name: ?[]const u8 = null;
    var description: ?[]const u8 = null;
    while (s.fields.next()) |f| {
        const is_name = std.mem.eql(u8, f.key, "name");
        if (!is_name and !std.mem.eql(u8, f.key, "description")) continue;
        const v = try f.value(a) orelse return .{ .bad = unclosed_quote };
        if (is_name) name = v else description = v;
    }
    const n = name orelse return .{ .bad = no_name };
    if (!validName(n)) return .{ .bad = bad_name };
    const d = description orelse return .{ .bad = no_description };
    const chars = std.unicode.utf8CountCodepoints(d) catch return .{ .bad = bad_description };
    if (chars == 0 or chars > max_description_chars) return .{ .bad = bad_description };
    return .{ .ok = .{ .name = n, .description = d, .body = s.body } };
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

test "M3b R4: Fields gives every top-level key with the lines that belong to it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "---\nname: x\n# note\ntools:\n- read\n- Bash\ndescription: >\n  two\n  lines\ncolor: red\n---\n\n\nBody.\n";
    var s = switch (open(text)) {
        .some => |s| s,
        else => return error.NoBlock,
    };
    try std.testing.expectEqualStrings("Body.\n", s.body);
    s.fields.dash_items = true;
    const keys = [_][]const u8{ "name", "tools", "description", "color" };
    for (keys) |k| {
        const f = s.fields.next().?;
        try std.testing.expectEqualStrings(k, f.key);
        if (std.mem.eql(u8, k, "tools")) {
            try std.testing.expectEqualStrings("", f.head);
            try std.testing.expectEqualStrings("- read\n- Bash\n", f.more);
        }
        if (std.mem.eql(u8, k, "description")) try std.testing.expectEqualStrings("two lines", (try f.value(a)).?);
    }
    try std.testing.expectEqual(null, s.fields.next());
    // Without `dash_items` (skills), a `- ` line at the first column is no part of a key.
    var plain = open(text).some.fields;
    _ = plain.next();
    try std.testing.expectEqualStrings("", plain.next().?.more);
    try std.testing.expect(open("no block") == .none);
    try std.testing.expect(open("---\nname: x\n") == .unclosed);
}
