//! Takes out of a command line what hides or looks like other commands: comments, the text of
//! here-documents, and `$(…)`, `` `…` ``, `<(…)` and `>(…)`. Quotes count as a shell counts
//! them, anew in every substitution. What is left can be split into words.
const std = @import("std");
const command = @import("command.zig");

/// How deep substitutions and quotes may be in each other.
const max_nesting = 32;
const max_documents = 16;
/// What stands for a substitution: a name that no letter can continue.
const placeholder = "$-";

pub const Parts = struct {
    text: []const u8,
    substitutions: []const []const u8,
    /// The text of every here-document.
    documents: []const []const u8,
};

/// Null when the line is not finished, or when shells read it differently.
pub fn parts(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!?Parts {
    var s: Scan = .{ .arena = arena, .text = text };
    s.commands(false) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
    return .{ .text = s.out.items, .substitutions = s.substitutions.items, .documents = s.documents.items };
}

const Scan = struct {
    arena: std.mem.Allocator,
    text: []const u8,
    i: usize = 0,
    nesting: usize = 0,
    out: std.ArrayList(u8) = .empty,
    substitutions: std.ArrayList([]const u8) = .empty,
    documents: std.ArrayList([]const u8) = .empty,

    const Error = error{ OutOfMemory, Unclear };
    const Document = struct { end: []const u8, tabs: bool, literal: bool };

    /// Keeps the next `n` bytes. What is in a substitution is read again later, as its own line.
    fn keep(s: *Scan, n: usize) Error!void {
        const to = @min(s.i + n, s.text.len);
        if (s.nesting == 0) try s.out.appendSlice(s.arena, s.text[s.i..to]);
        s.i = to;
    }

    fn at(s: *const Scan, what: []const u8) bool {
        return std.mem.startsWith(u8, s.text[s.i..], what);
    }

    /// To the end of the text, or past the `)` of a substitution.
    fn commands(s: *Scan, in_parens: bool) Error!void {
        const from = s.i;
        var open: std.ArrayList(enum { parens, case }) = .empty;
        var waiting: [max_documents]Document = undefined;
        var n_waiting: usize = 0;
        var word = true; // one can start here
        var first = true; // and would be a program or a reserved word
        while (s.i < s.text.len) {
            switch (s.text[s.i]) {
                ' ', '\t' => {
                    try s.keep(1);
                    word = true;
                    continue;
                },
                '\n' => {
                    try s.keep(1);
                    for (waiting[0..n_waiting]) |d| try s.document(d);
                    n_waiting = 0;
                    word = true;
                    first = true;
                    continue;
                },
                ';', '&', '|' => {
                    try s.keep(1);
                    word = true;
                    first = true;
                    continue;
                },
                '(' => {
                    if (first and s.shifts()) return error.Unclear;
                    try open.append(s.arena, .parens);
                    try s.keep(1);
                    word = true;
                    first = true;
                    continue;
                },
                ')' => {
                    if (open.items.len == 0) {
                        if (in_parens) {
                            // `$((1<<2))` has none, but cx cannot tell in `$(cat <<E)`.
                            if (n_waiting > 0 and s.text[from] != '(') return error.Unclear;
                            s.i += 1;
                            return;
                        }
                    } else if (open.items[open.items.len - 1] == .parens) _ = open.pop();
                    try s.keep(1);
                    word = true;
                    first = true;
                    continue;
                },
                '<', '>' => {
                    if (s.at("<(") or s.at(">(")) {
                        s.i += 1;
                        try s.parens();
                    } else if (s.at("<<<")) {
                        try s.keep(3);
                        word = true;
                        continue;
                    } else if (s.at("<<")) {
                        if (n_waiting == max_documents) return error.Unclear;
                        waiting[n_waiting] = try s.documentStart();
                        n_waiting += 1;
                    } else {
                        try s.keep(1);
                        word = true;
                        continue;
                    }
                },
                '#' => if (word) {
                    s.i = std.mem.indexOfScalarPos(u8, s.text, s.i, '\n') orelse s.text.len;
                    continue;
                } else try s.keep(1),
                '\\' => {
                    const joins = s.at("\\\n");
                    try s.keep(2);
                    if (joins) continue;
                },
                '\'' => {
                    const end = std.mem.indexOfScalarPos(u8, s.text, s.i + 1, '\'') orelse return error.Unclear;
                    try s.keep(end + 1 - s.i);
                },
                '"' => try s.double(),
                '`' => try s.backquotes(.no),
                '$' => if (s.at("$(")) {
                    s.i += 1;
                    try s.parens();
                } else if (s.at("$\"")) {
                    s.i += 1;
                    try s.double();
                } else if (s.at("$'")) {
                    // Not every shell knows this form, where `\'` does not end it.
                    const end = std.mem.indexOfScalarPos(u8, s.text, s.i + 2, '\'') orelse return error.Unclear;
                    if (std.mem.indexOfScalar(u8, s.text[s.i..end], '\\') != null) return error.Unclear;
                    s.i += 1;
                    try s.keep(end + 1 - s.i);
                } else try s.variable(),
                else => {
                    const end = std.mem.indexOfAnyPos(u8, s.text, s.i, " \t\n;&|()<>\\'\"`$") orelse s.text.len;
                    const w = s.text[s.i..end];
                    const whole = word and (end == s.text.len or std.mem.indexOfScalar(u8, " \t\n;&|()", s.text[end]) != null);
                    try s.keep(w.len);
                    if (whole and first) {
                        if (std.mem.eql(u8, w, "case")) try open.append(s.arena, .case);
                        if (std.mem.eql(u8, w, "esac") and open.items.len > 0 and open.items[open.items.len - 1] == .case) _ = open.pop();
                        word = false;
                        first = command.isOneOf(&.{ "if", "then", "else", "elif", "do", "while", "until", "!", "time", "{" }, w);
                        continue;
                    }
                },
            }
            word = false;
            first = false;
        }
        if (in_parens) return error.Unclear;
    }

    /// At `"`.
    fn double(s: *Scan) Error!void {
        try s.keep(1);
        while (s.i < s.text.len) switch (s.text[s.i]) {
            '"' => return s.keep(1),
            '\\' => try s.keep(2),
            '`' => try s.backquotes(.yes),
            '$' => if (s.at("$(")) {
                s.i += 1;
                try s.parens();
            } else try s.variable(),
            else => try s.keep(1),
        };
        return error.Unclear;
    }

    /// At `$`. `${NAME}` becomes `$NAME` where that is the same, any other `${…}` a placeholder,
    /// with the text that `${NAME:-text}` may stand for.
    fn variable(s: *Scan) Error!void {
        if (!s.at("${")) {
            var to = s.i + 1;
            while (to < s.text.len and isNameByte(s.text[to])) to += 1;
            const name = s.text[s.i + 1 .. to];
            if (name.len == 0 or std.ascii.isDigit(name[0]) or s.ends(to, name)) return s.keep(1);
            s.i = to;
            if (s.nesting == 0) try s.out.appendSlice(s.arena, placeholder);
            return;
        }
        const end = std.mem.indexOfScalarPos(u8, s.text, s.i, '}') orelse return error.Unclear;
        const in = s.text[s.i + 2 .. end];
        // Shells count quotes in there in different ways.
        if (std.mem.indexOfAny(u8, in, "'\"`\\\n({") != null) return error.Unclear;
        var n: usize = 0;
        while (n < in.len and isNameByte(in[n])) n += 1;
        if (n == 0 and in.len > 0) n = 1; // `${@}`
        var word: []const u8 = "";
        if (n < in.len) {
            const op = if (in[n] == ':') n + 1 else n;
            if (op < in.len and std.mem.indexOfScalar(u8, "-=+", in[op]) != null) word = in[op + 1 ..];
            if (std.mem.indexOfAny(u8, word, ";&|<>)#") != null) return error.Unclear;
        }
        s.i = end + 1;
        const same = n == in.len and s.ends(s.i, in);
        if (s.nesting == 0) try s.out.print(s.arena, "{s}{s}", if (same) .{ "$", in } else .{ placeholder, word });
    }

    /// Whether `$name` still stands alone when the quotes after it are gone.
    fn ends(s: *const Scan, to: usize, name: []const u8) bool {
        if (to == s.text.len) return true;
        const c = s.text[to];
        if (isNameByte(c)) return false;
        return std.mem.indexOfScalar(u8, "'\"\\", c) == null or std.mem.eql(u8, name, "HOME");
    }

    fn isNameByte(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_';
    }

    /// At `(`: whether it starts arithmetic with `<<`, which is no here-document.
    fn shifts(s: *const Scan) bool {
        if (!s.at("((")) return false;
        const end = std.mem.indexOfPos(u8, s.text, s.i, "))") orelse s.text.len;
        return std.mem.indexOf(u8, s.text[s.i..end], "<<") != null;
    }

    /// At the `(` of a substitution.
    fn parens(s: *Scan) Error!void {
        if (s.shifts()) if (std.mem.indexOfPos(u8, s.text, s.i, "))")) |end| {
            if (std.mem.indexOfAny(u8, s.text[s.i..end], "\n'\"`$") != null) return error.Unclear;
        };
        const from = s.i + 1;
        s.i = from;
        if (s.nesting == max_nesting) return error.Unclear;
        s.nesting += 1;
        try s.commands(true);
        s.nesting -= 1;
        try s.found(s.text[from .. s.i - 1]);
    }

    fn found(s: *Scan, body: []const u8) Error!void {
        if (s.nesting > 0) return;
        try s.substitutions.append(s.arena, body);
        try s.out.appendSlice(s.arena, placeholder);
    }

    /// At `` ` ``. It ends at the next one without a backslash, whatever quotes are between.
    /// `double`: inside `"`, where `\"` in it is `"`.
    fn backquotes(s: *Scan, double_: enum { no, yes, unclear }) Error!void {
        var body: std.ArrayList(u8) = .empty;
        s.i += 1;
        while (s.i < s.text.len) : (s.i += 1) {
            var c = s.text[s.i];
            if (c == '`') {
                s.i += 1;
                return s.found(body.items);
            }
            const quote = c == '\\' and s.i + 1 < s.text.len and s.text[s.i + 1] == '"';
            if (quote and double_ == .unclear) return error.Unclear;
            if (quote and double_ == .yes) {
                s.i += 1;
                c = '"';
            } else if (c == '\\' and s.i + 1 < s.text.len and std.mem.indexOfScalar(u8, "`\\$", s.text[s.i + 1]) != null) {
                s.i += 1;
                c = s.text[s.i];
            }
            if (s.nesting == 0) try body.append(s.arena, c);
        }
        return error.Unclear;
    }

    /// At `<<`.
    fn documentStart(s: *Scan) Error!Document {
        try s.keep(2);
        const tabs = s.at("-");
        if (tabs) s.i += 1;
        while (s.at(" ") or s.at("\t")) try s.keep(1);
        const from = s.i;
        var end: std.ArrayList(u8) = .empty;
        var quote: u8 = 0;
        var literal = false;
        var to = s.i;
        while (to < s.text.len) : (to += 1) {
            const c = s.text[to];
            if (quote != 0) {
                if (c == quote) {
                    quote = 0;
                    continue;
                }
                if (c == '\\') return error.Unclear;
            } else switch (c) {
                ' ', '\t', '\n', ';', '&', '|', '<', '>', '(', ')' => break,
                '\'', '"' => {
                    quote = c;
                    literal = true;
                    continue;
                },
                '\\' => {
                    literal = true;
                    to += 1;
                    if (to == s.text.len or s.text[to] == '\n') return error.Unclear;
                    try end.append(s.arena, s.text[to]);
                    continue;
                },
                '$', '`' => return error.Unclear,
                else => {},
            }
            if (c == '\n') return error.Unclear;
            try end.append(s.arena, c);
        }
        if (quote != 0 or to == from) return error.Unclear;
        try s.keep(to - from);
        return .{ .end = end.items, .tabs = tabs, .literal = literal };
    }

    /// At the first line of a here-document.
    fn document(s: *Scan, d: Document) Error!void {
        const from = s.i;
        while (s.i < s.text.len) {
            const start = s.i;
            const end = std.mem.indexOfScalarPos(u8, s.text, start, '\n') orelse s.text.len;
            s.i = @min(end + 1, s.text.len);
            const l = s.text[start..end];
            if (!d.literal and start > from and joined(s.text[from .. start - 1])) {
                // `EO\` and `F` on the next line are the end too, `x \` and `EOF` are not.
                var whole: std.ArrayList(u8) = .empty;
                var at_ = start;
                while (at_ > from and joined(s.text[from .. at_ - 1])) {
                    at_ = if (std.mem.lastIndexOfScalar(u8, s.text[from .. at_ - 1], '\n')) |k| from + k + 1 else from;
                }
                for (s.text[at_..end], at_..) |c, k| {
                    if (c != '\n' and !(c == '\\' and k + 1 < end and s.text[k + 1] == '\n')) try whole.append(s.arena, c);
                }
                const bare = std.mem.trimStart(u8, l, "\t");
                if (std.mem.eql(u8, std.mem.trimStart(u8, whole.items, "\t"), d.end) or std.mem.eql(u8, bare, d.end)) return error.Unclear;
                continue;
            }
            if (!std.mem.eql(u8, if (d.tabs) std.mem.trimStart(u8, l, "\t") else l, d.end)) continue;
            if (s.nesting > 0) return;
            const body = s.text[from..start];
            try s.documents.append(s.arena, body);
            if (d.literal) return;
            // Quotes mean nothing here, substitutions do.
            var in: Scan = .{ .arena = s.arena, .text = body };
            while (in.i < body.len) switch (body[in.i]) {
                '\\' => in.i += 2,
                '`' => try in.backquotes(.unclear),
                '$' => if (in.at("$(")) {
                    in.i += 1;
                    try in.parens();
                } else {
                    in.i += 1;
                },
                else => in.i += 1,
            };
            try s.substitutions.appendSlice(s.arena, in.substitutions.items);
            return;
        }
        return error.Unclear;
    }
};

/// Whether a line break after `text` is taken away by a backslash.
fn joined(text: []const u8) bool {
    var n: usize = 0;
    while (n < text.len and text[text.len - 1 - n] == '\\') n += 1;
    return n % 2 == 1;
}
