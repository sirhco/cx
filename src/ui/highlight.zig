// Ported from vercel-labs/fx src/core/agent/presentation/code_highlight_languages.zig (Apache-2.0).
//! Colours for code, line by line. The keyword lists come from fx; the tokenizer is cx's own,
//! because cx colours lines as they arrive.
const std = @import("std");
const style = @import("style.zig");
const Span = style.Span;
const Style = style.Style;

const keyword: Style = .{ .fg = .magenta };
const literal: Style = .{ .fg = .yellow };
const string: Style = .{ .fg = .green };
const comment: Style = .{ .fg = .gray };
const name: Style = .{ .fg = .blue };
const variable: Style = .{ .fg = .cyan };

const Kind = enum { code, json, yaml, shell, markdown, diff };

pub const Lang = struct {
    /// Word lists are separated by spaces.
    names: []const u8,
    kind: Kind = .code,
    line_comment: []const u8 = "",
    /// `/* */`
    block_comment: bool = false,
    quotes: []const u8 = "\"'",
    /// A quote whose string may go over lines.
    long_quote: []const u8 = "",
    keywords: []const u8 = "",
    literals: []const u8 = "true false null",
};

const langs = [_]Lang{
    .{ .names = "zig zon", .line_comment = "//", .literals = "true false null undefined", .keywords = "const var fn pub return if else while for switch struct enum union error try catch orelse and or comptime defer errdefer inline extern export packed test break continue unreachable anytype void usize u8 u16 u32 u64 i32 i64 bool type" },
    .{ .names = "rust rs", .line_comment = "//", .block_comment = true, .quotes = "\"", .literals = "true false None Some Ok Err", .keywords = "fn let mut pub struct enum impl trait use mod crate return if else match for in while loop break continue async await move where self Self super const static ref dyn unsafe as type" },
    .{ .names = "go golang", .line_comment = "//", .block_comment = true, .long_quote = "`", .literals = "true false nil iota", .keywords = "package import func var const type struct interface return if else for range switch case default go defer select chan map break continue fallthrough" },
    .{ .names = "ts js jsx tsx mjs cjs javascript typescript", .line_comment = "//", .block_comment = true, .long_quote = "`", .literals = "true false null undefined NaN", .keywords = "const let var function class interface type enum export import from default return if else for of in while do switch case break continue try catch finally throw async await new extends implements public private protected readonly static this typeof instanceof as yield delete void" },
    .{ .names = "python py python3", .line_comment = "#", .long_quote = "\"\"\" '''", .literals = "True False None", .keywords = "def class return if elif else for while in is not and or import from as try except finally with lambda async await pass raise yield match case break continue global nonlocal del assert" },
    .{ .names = "c h cpp c++ cc cxx hpp", .line_comment = "//", .block_comment = true, .literals = "true false NULL nullptr", .keywords = "auto break case char class const constexpr continue default delete do double else enum explicit extern float for friend goto if inline int long namespace new operator override private protected public return short signed sizeof static struct switch template this throw try catch typedef typename union unsigned using virtual void volatile while bool" },
    .{ .names = "json jsonc json5", .kind = .json, .line_comment = "//", .quotes = "\"" },
    .{ .names = "yaml yml", .kind = .yaml, .line_comment = "#", .literals = "true false null yes no on off" },
    .{ .names = "sh bash zsh shell console shellscript", .kind = .shell, .line_comment = "#", .literals = "", .keywords = "if then elif else fi for in while until do done case esac function return export local" },
    .{ .names = "md markdown mdx", .kind = .markdown },
    .{ .names = "diff patch", .kind = .diff },
};

pub fn find(label: []const u8) ?*const Lang {
    var buf: [16]u8 = undefined;
    if (label.len == 0 or label.len > buf.len) return null;
    const lower = std.ascii.lowerString(&buf, label);
    for (&langs) |*l| if (hasWord(l.names, lower)) return l;
    return null;
}

/// What a line leaves open for the next one.
pub const State = union(enum) { none, block_comment, long_string: []const u8 };

/// The spans of one line without its line break. They point into `line`.
pub fn highlight(arena: std.mem.Allocator, lang: ?*const Lang, state: *State, line: []const u8) ![]const Span {
    var t: Tokens = .{ .arena = arena, .line = line };
    const l = lang orelse {
        try t.put(line.len, .{});
        return t.spans.items;
    };
    switch (l.kind) {
        .diff => {
            const s: Style = if (line.len == 0) .{} else switch (line[0]) {
                '+' => .{ .fg = .green },
                '-' => .{ .fg = .red },
                '@' => .{ .fg = .cyan },
                else => .{},
            };
            try t.put(line.len, s);
        },
        .markdown => try markdown(&t),
        else => try code(&t, l, state),
    }
    return t.spans.items;
}

const Tokens = struct {
    arena: std.mem.Allocator,
    line: []const u8,
    at: usize = 0,
    spans: std.ArrayList(Span) = .empty,

    /// Styles everything up to `end`.
    fn put(t: *Tokens, end: usize, s: Style) !void {
        if (end <= t.at) return;
        const text = t.line[t.at..end];
        t.at = end;
        if (t.spans.items.len > 0) {
            const last = &t.spans.items[t.spans.items.len - 1];
            if (last.style.eql(s)) {
                last.text.len += text.len;
                return;
            }
        }
        try t.spans.append(t.arena, .{ .text = text, .style = s });
    }
    fn rest(t: *const Tokens) []const u8 {
        return t.line[t.at..];
    }
};

fn code(t: *Tokens, l: *const Lang, state: *State) !void {
    switch (state.*) {
        .none => {},
        .block_comment => {
            const end = std.mem.indexOf(u8, t.line, "*/") orelse return t.put(t.line.len, comment);
            try t.put(end + 2, comment);
        },
        .long_string => |q| {
            const end = closing(t.line, 0, q) orelse return t.put(t.line.len, string);
            try t.put(end, string);
        },
    }
    state.* = .none;

    // The next word is a command (shell).
    var command = l.kind == .shell;
    while (t.at < t.line.len) {
        const r = t.rest();
        const b = r[0];
        const after_blank = t.at == 0 or t.line[t.at - 1] == ' ' or t.line[t.at - 1] == '\t';
        if (l.line_comment.len > 0 and std.mem.startsWith(u8, r, l.line_comment) and (l.line_comment[0] != '#' or after_blank)) {
            return t.put(t.line.len, comment);
        }
        if (l.block_comment and std.mem.startsWith(u8, r, "/*")) {
            const end = std.mem.indexOfPos(u8, t.line, t.at + 2, "*/") orelse {
                state.* = .block_comment;
                return t.put(t.line.len, comment);
            };
            try t.put(end + 2, comment);
            continue;
        }
        if (longQuote(l, r)) |q| {
            const end = closing(t.line, t.at + q.len, q) orelse {
                state.* = .{ .long_string = q };
                return t.put(t.line.len, string);
            };
            try t.put(end, string);
            continue;
        }
        if (std.mem.indexOfScalar(u8, l.quotes, b) != null) {
            const end = closing(t.line, t.at + 1, r[0..1]) orelse t.line.len;
            const is_key = l.kind == .json and std.mem.startsWith(u8, std.mem.trimStart(u8, t.line[end..], " \t"), ":");
            try t.put(end, if (is_key) name else string);
            command = false;
            continue;
        }
        if (l.kind == .shell) {
            if (b == '$') {
                try t.put(t.at + variableLen(r), variable);
                command = std.mem.startsWith(u8, r, "$(");
                continue;
            }
            if (std.mem.indexOfScalar(u8, "|;&(", b) != null) {
                try t.put(t.at + 1, .{});
                command = true;
                continue;
            }
            if (b == '-' and after_blank) {
                try t.put(t.at + wordLen(r, "-"), literal);
                continue;
            }
        }
        if (std.ascii.isDigit(b)) {
            try t.put(t.at + wordLen(r, "."), if (l.kind == .shell) .{} else literal);
            command = false;
            continue;
        }
        if (std.ascii.isAlphabetic(b) or b == '_' or b == '@') {
            const len = 1 + wordLen(r[1..], if (l.kind == .shell) "-./" else if (l.kind == .yaml) "-" else "");
            const word = r[0..len];
            const after = r[len..];
            const s: Style = if (l.kind == .yaml and std.mem.startsWith(u8, after, ":") and (after.len == 1 or after[1] == ' '))
                name
            else if (hasWord(l.keywords, word) and (l.kind != .shell or command))
                keyword
            else if (hasWord(l.literals, word))
                literal
            else if (command or (l.kind == .code and std.mem.startsWith(u8, after, "(")))
                name
            else
                .{};
            try t.put(t.at + len, s);
            command = command and s.eql(keyword);
            continue;
        }
        if (b != ' ' and b != '\t') command = false;
        try t.put(t.at + 1, .{});
    }
}

fn markdown(t: *Tokens) !void {
    const trimmed = std.mem.trimStart(u8, t.line, " ");
    if (trimmed.len > 0 and trimmed[0] == '#') return t.put(t.line.len, keyword);
    if (trimmed.len > 0 and trimmed[0] == '>') return t.put(t.line.len, comment);
    if (trimmed.len > 1 and trimmed[1] == ' ' and std.mem.indexOfScalar(u8, "-*+", trimmed[0]) != null) try t.put(t.line.len - trimmed.len + 1, name);
    while (std.mem.indexOfScalarPos(u8, t.line, t.at, '`')) |open| {
        const close = std.mem.indexOfScalarPos(u8, t.line, open + 1, '`') orelse break;
        try t.put(open, .{});
        try t.put(close + 1, string);
    }
    try t.put(t.line.len, .{});
}

fn longQuote(l: *const Lang, r: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeScalar(u8, l.long_quote, ' ');
    while (it.next()) |q| if (std.mem.startsWith(u8, r, q)) return q;
    return null;
}

/// The index after the next `q` that has no backslash before it.
fn closing(line: []const u8, from: usize, q: []const u8) ?usize {
    var i = from;
    while (i + q.len <= line.len) : (i += 1) {
        if (line[i] == '\\') i += 1 else if (std.mem.startsWith(u8, line[i..], q)) return i + q.len;
    }
    return null;
}

/// `$name`, `${name}`, `$1`, or the `$` alone.
fn variableLen(r: []const u8) usize {
    if (r.len < 2) return 1;
    if (r[1] == '{') return if (std.mem.indexOfScalar(u8, r, '}')) |e| e + 1 else r.len;
    if (std.mem.indexOfScalar(u8, "(?#@*!$", r[1]) != null) return 2;
    return 1 + wordLen(r[1..], "");
}

/// Letters, digits, `_` and `extra`.
fn wordLen(r: []const u8, extra: []const u8) usize {
    for (r, 0..) |b, i| if (!std.ascii.isAlphanumeric(b) and b != '_' and std.mem.indexOfScalar(u8, extra, b) == null) return i;
    return r.len;
}

fn hasWord(list: []const u8, word: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, list, ' ');
    while (it.next()) |w| if (std.mem.eql(u8, w, word)) return true;
    return false;
}

// ---------------------------------------------------------------- tests

test "R18: every language has at least two token classes and keeps the text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_][2][]const u8{
        .{ "zig", "pub fn main() void { return 1; } // end" },
        .{ "rust", "let mut x = \"a\";" },
        .{ "go", "func main() { x := `raw` }" },
        .{ "ts", "const a = 'b';" },
        .{ "JS", "return null;" },
        .{ "python", "def f(): return None  # no" },
        .{ "c", "int x = 0x1F; /* y */" },
        .{ "cpp", "class A { bool b = true; };" },
        .{ "json", "{\"key\": \"value\", \"n\": 1}" },
        .{ "yaml", "key: \"value\" # why" },
        .{ "bash", "git commit -m \"x\" | grep $HOME" },
        .{ "markdown", "- some `code` here" },
        .{ "diff", "+a" },
    };
    for (cases) |c| {
        errdefer std.debug.print("language: {s}\n", .{c[0]});
        var st: State = .none;
        const spans = try highlight(arena.allocator(), find(c[0]).?, &st, c[1]);
        var classes: std.EnumSet(style.Color) = .empty;
        var at: usize = 0;
        for (spans) |s| {
            if (s.style.fg != .default) classes.insert(s.style.fg);
            try std.testing.expect(s.text.ptr == c[1].ptr + at);
            at += s.text.len;
        }
        try std.testing.expectEqual(c[1].len, at);
        try std.testing.expect(classes.count() >= @as(usize, if (std.mem.eql(u8, c[0], "diff")) 1 else 2));
    }
    var st: State = .none;
    const plain = try highlight(arena.allocator(), find("cobol"), &st, "MOVE 1 TO X");
    try std.testing.expect(plain.len == 1 and plain[0].style.eql(.{}));
}

test "comments and strings go on over lines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var st: State = .none;
    _ = try highlight(a, find("c"), &st, "x /* a");
    try std.testing.expect(st == .block_comment);
    const mid = try highlight(a, find("c"), &st, "int b */ int c");
    try std.testing.expect(mid[0].style.eql(comment) and mid[2].style.eql(keyword) and st == .none);
    _ = try highlight(a, find("py"), &st, "x = '''a");
    const end = try highlight(a, find("py"), &st, "def ''' + 1");
    try std.testing.expectEqualStrings("def '''", end[0].text);
}
