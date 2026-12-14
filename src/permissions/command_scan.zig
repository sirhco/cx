//! Takes out of a command line what hides or looks like other commands: comments, the text of
//! here-documents, the patterns of `case`, and `$(…)`, `` `…` ``, `<(…)` and `>(…)`. What is
//! left can be split into words.
//!
//! It reads only what sh, bash, dash, ksh and zsh all read alike, or refuse. Anything else is
//! unclear, also when it is right in one of them: a new form is added here only when it is the
//! same in all. Inside of quotes and here-documents any text is fine.
const std = @import("std");
const command = @import("command.zig");

/// How deep substitutions may be in each other, and groups in each other.
const max_nesting = 32;
const max_groups = 64;
const max_documents = 16;
/// What stands for a substitution: a name that no letter can continue.
pub const placeholder = "$-";

pub const Parts = struct {
    text: []const u8,
    substitutions: []const []const u8,
    /// The text of every here-document, as the command reads it but for substitutions.
    documents: []const []const u8,
};

/// Null when the line is not finished, or when shells may read it differently.
pub fn parts(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!?Parts {
    var s: Scan = .{ .arena = arena, .text = text };
    s.commands(false) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
    return .{ .text = s.out.items, .substitutions = s.substitutions.items, .documents = s.documents.items };
}

/// A command follows these.
const leading = [_][]const u8{ "if", "then", "else", "elif", "do", "while", "until" };
const closing = [_][]const u8{ "fi", "done" };
pub const reserved = leading ++ closing ++ [_][]const u8{ "!", "time", "for", "case", "esac", "in", "[[", "]]", "{", "}" };
/// Reserved in some shells only.
pub const differing = [_][]const u8{ "select", "function", "coproc", "repeat", "foreach", "end", "always", "namespace", "nocorrect", "noglob", "-" };

const blanks = " \t";
const delimiters = " \t\n;&|()<>";

const Scan = struct {
    arena: std.mem.Allocator,
    text: []const u8,
    i: usize = 0,
    /// How many substitutions are around.
    nesting: usize = 0,
    out: std.ArrayList(u8) = .empty,
    substitutions: std.ArrayList([]const u8) = .empty,
    documents: std.ArrayList([]const u8) = .empty,

    const Error = error{ OutOfMemory, Unclear };
    const Document = struct { end: []const u8, tabs: bool, literal: bool };
    const Word = struct {
        raw: []const u8,
        /// Where it starts in `out`.
        out: usize,
        /// Nothing in it is quoted or expanded.
        plain: bool,
        /// It has an unquoted `*`, `?` or `[`.
        glob: bool,
        /// It has `{}` or `{1}`, which is kept in quotes.
        pair: bool = false,

        fn is(w: Word, text: []const u8) bool {
            return std.mem.eql(u8, w.raw, text);
        }
    };
    const Position = enum {
        /// A command can start, and reserved words are known.
        start,
        /// After an assignment or a redirection: the program is still to come.
        prefix,
        /// The same after `time`, which has options.
        time,
        args,
        /// After `)`, `}`, `fi` and the like: only an operator or a redirection can follow.
        closed,
    };

    /// Keeps the next `n` bytes. What is in a substitution is read again later, as its own line.
    fn keep(s: *Scan, n: usize) Error!void {
        const to = @min(s.i + n, s.text.len);
        try s.put(s.text[s.i..to]);
        s.i = to;
    }

    fn put(s: *Scan, text: []const u8) Error!void {
        if (s.nesting == 0) try s.out.appendSlice(s.arena, text);
    }

    /// Drops what was kept after `to`.
    fn forget(s: *Scan, to: usize) void {
        if (s.nesting == 0) s.out.shrinkRetainingCapacity(to);
    }

    fn at(s: *const Scan, what: []const u8) bool {
        return std.mem.startsWith(u8, s.text[s.i..], what);
    }

    /// The byte `n` after this one; 0 at the end.
    fn peek(s: *const Scan, n: usize) u8 {
        return if (s.i + n < s.text.len) s.text[s.i + n] else 0;
    }

    /// Whether the text ends here or one of `bytes` follows.
    fn before(s: *const Scan, bytes: []const u8) bool {
        return s.i >= s.text.len or std.mem.indexOfScalar(u8, bytes, s.text[s.i]) != null;
    }

    fn keepBlanks(s: *Scan) Error!void {
        while (s.at(" ") or s.at("\t")) try s.keep(1);
    }

    /// To the end of the text, or past the `)` of a substitution.
    fn commands(s: *Scan, in_parens: bool) Error!void {
        var open: std.ArrayList(enum { parens, braces, case }) = .empty;
        var waiting: [max_documents]Document = undefined;
        var n_waiting: usize = 0;
        var waiting_from: usize = 0;
        var pos: Position = .start;
        // What `for` and `case` still need.
        var head: enum { none, for_name, for_in, case_word, case_in } = .none;
        var target: enum { none, input, other } = .none;
        var in_test = false; // between `[[` and `]]`
        var blank = false; // right after one
        var fresh = true; // a comment can start
        while (s.i < s.text.len) {
            const after_blank = blank;
            const can_comment = fresh;
            blank = false;
            fresh = false;
            const c = s.text[s.i];
            if (c == ' ' or c == '\t') {
                try s.keep(1);
                blank = true;
                fresh = true;
                continue;
            }
            if (s.at("\\\n")) {
                if (!after_blank) return error.Unclear;
                s.i += 2;
                try s.put(" ");
                if (s.at("#") or s.at("\\")) return error.Unclear;
                continue;
            }
            if (c == '#') {
                if (!can_comment or s.nesting > 0 or in_test or target != .none or head != .none) return error.Unclear;
                s.i = std.mem.indexOfScalarPos(u8, s.text, s.i, '\n') orelse s.text.len;
                continue;
            }
            const process = after_blank and s.peek(1) == '(' and (c == '<' or c == '>');
            if (std.mem.indexOfScalar(u8, delimiters, c) == null or process) {
                const w = try s.word();
                if (s.nesting > 0 and command.isOneOf(&.{ "case", "esac" }, w.raw)) return error.Unclear;
                if (w.pair) {
                    // Only in an operand: `xargs -I{} a {}`, `stash@{0}`.
                    if (pos != .args or target != .none or head != .none or in_test) return error.Unclear;
                    continue;
                }
                const brace = command.isOneOf(&.{ "{", "}" }, w.raw);
                if (brace and (pos != .start or target != .none or head != .none or in_test)) return error.Unclear;
                if (target != .none) {
                    // zsh: `<1-5>` is a pattern, `>! f` writes to `f`.
                    if (w.raw[0] == '!' or (target == .input and s.at(">"))) return error.Unclear;
                    target = .none;
                    if (pos == .start) pos = .prefix;
                    continue;
                }
                switch (head) {
                    .none => {},
                    .for_name => {
                        if (!isName(w.raw)) return error.Unclear;
                        head = .for_in;
                        continue;
                    },
                    .for_in => {
                        if (w.is("in")) {
                            pos = .args;
                        } else if (w.is("do")) {
                            s.forget(w.out);
                            try s.put("\ndo");
                            pos = .start;
                        } else return error.Unclear;
                        head = .none;
                        continue;
                    },
                    .case_word => {
                        head = .case_in;
                        continue;
                    },
                    .case_in => {
                        if (!w.is("in") or n_waiting > 0) return error.Unclear;
                        head = .none;
                        if (open.items.len == max_groups) return error.Unclear;
                        if (try s.pattern()) {
                            try open.append(s.arena, .case);
                            pos = .start;
                        } else pos = .closed;
                        continue;
                    },
                }
                if (in_test) {
                    if (w.is("]]")) {
                        in_test = false;
                        pos = .closed;
                    }
                    continue;
                }
                if (w.plain and isNumber(w.raw) and (s.at("<") or s.at(">"))) {
                    // The number of a redirection; dash knows only those of one digit.
                    if (w.raw.len > 1) return error.Unclear;
                    continue;
                }
                switch (pos) {
                    .args => continue,
                    .closed => return error.Unclear,
                    .prefix, .time => {
                        if (command.isOneOf(&reserved, w.raw)) return error.Unclear;
                        if (pos == .time and w.raw[0] == '-' and w.raw.len > 1) continue;
                    },
                    .start => {
                        if (command.isOneOf(&leading, w.raw)) continue;
                        if (command.isOneOf(&closing, w.raw)) {
                            pos = .closed;
                            continue;
                        }
                        if (command.isOneOf(&reserved, w.raw)) {
                            switch (w.raw[0]) {
                                '!' => if (!s.before(blanks)) return error.Unclear,
                                // Only with a simple command after it.
                                't' => pos = .time,
                                'f' => head = .for_name,
                                'c' => head = .case_word,
                                '[' => in_test = true,
                                '{' => {
                                    if (s.i == s.text.len or !s.before(" \t\n") or open.items.len == max_groups) return error.Unclear;
                                    try open.append(s.arena, .braces);
                                },
                                '}' => {
                                    if ((open.pop() orelse return error.Unclear) != .braces) return error.Unclear;
                                    pos = .closed;
                                },
                                'e' => {
                                    if ((open.pop() orelse return error.Unclear) != .case) return error.Unclear;
                                    pos = .closed;
                                },
                                else => return error.Unclear,
                            }
                            continue;
                        }
                    },
                }
                if (command.isAssignment(w.raw)) {
                    pos = .prefix;
                    continue;
                }
                // Which program a pattern finds is not known. `a[1]=x` is an assignment in some shells.
                if ((w.glob and !w.is("[")) or w.raw[0] == '!' or command.isOneOf(&differing, w.raw)) return error.Unclear;
                if (pos == .start and isFunctionName(w.raw)) if (try s.emptyParens()) {
                    s.forget(w.out);
                    continue;
                };
                pos = .args;
                continue;
            }
            if (target != .none) return error.Unclear;
            if (in_test and !s.at("&&") and !s.at("||")) return error.Unclear;
            if (head != .none and !(head == .for_in and (c == ';' or c == '\n'))) return error.Unclear;
            switch (c) {
                '\n' => {
                    // Not inside of quotes or a substitution, where not all shells start to read them.
                    if (n_waiting > 0 and std.mem.indexOfScalar(u8, s.text[waiting_from..s.i], '\n') != null) return error.Unclear;
                    try s.keep(1);
                    for (waiting[0..n_waiting]) |d| try s.document(d);
                    n_waiting = 0;
                    pos = .start;
                    head = .none;
                    fresh = true;
                },
                ';' => {
                    if (s.at(";&") or s.at(";|")) return error.Unclear;
                    pos = .start;
                    head = .none;
                    fresh = true;
                    if (!s.at(";;")) {
                        try s.keep(1);
                        continue;
                    }
                    if (open.items.len == 0 or open.items[open.items.len - 1] != .case or n_waiting > 0) return error.Unclear;
                    s.i += 2;
                    if (s.at(";") or s.at("&") or s.at("|")) return error.Unclear;
                    if (!try s.pattern()) {
                        _ = open.pop();
                        pos = .closed;
                    }
                    fresh = false;
                },
                '&', '|' => {
                    const both = s.at("&&") or s.at("||") or s.at("|&");
                    // `&>` is two things in dash, `&!` and `&|` one in zsh.
                    if (!both and c == '&' and (s.peek(1) == '>' or s.peek(1) == '!' or s.peek(1) == '|')) return error.Unclear;
                    try s.keep(if (both) 2 else 1);
                    if (s.at("&") or s.at("|")) return error.Unclear;
                    if (!in_test) pos = .start;
                    fresh = true;
                },
                '(' => {
                    if (pos != .start or open.items.len == max_groups) return error.Unclear;
                    if (s.peek(1) == '(' or s.peek(1) == '#' or try s.emptyParens()) return error.Unclear;
                    try open.append(s.arena, .parens);
                    try s.keep(1);
                },
                ')' => {
                    if (open.pop()) |o| {
                        if (o != .parens) return error.Unclear;
                        try s.keep(1);
                        pos = .closed;
                        continue;
                    }
                    if (!in_parens or n_waiting > 0) return error.Unclear;
                    s.i += 1;
                    return;
                },
                '<', '>' => {
                    if (s.at("<<") and !s.at("<<<")) {
                        if (n_waiting == max_documents) return error.Unclear;
                        if (n_waiting == 0) waiting_from = s.i;
                        waiting[n_waiting] = try s.documentStart();
                        n_waiting += 1;
                        if (pos == .start) pos = .prefix;
                        continue;
                    }
                    const op = for ([_][]const u8{ "<<<", "<&", "<>", "<", ">>", ">&", ">|", ">" }) |o| {
                        if (s.at(o)) break o;
                    } else unreachable;
                    try s.keep(op.len);
                    const from = s.i;
                    try s.keepBlanks();
                    if (s.at("<(") or s.at(">(")) {
                        if (s.i == from) return error.Unclear;
                        blank = true;
                    } else if (s.before(delimiters ++ "#!{}\\")) return error.Unclear;
                    target = if (op.len == 1 and c == '<') .input else .other;
                },
                else => unreachable,
            }
        }
        if (in_parens or open.items.len > 0 or n_waiting > 0 or target != .none or head != .none or in_test) return error.Unclear;
    }

    /// One word, to the delimiter after it.
    fn word(s: *Scan) Error!Word {
        const from = s.i;
        const out = s.out.items.len;
        var plain = true;
        var glob = false;
        var bracket = false;
        var pair = false;
        // zsh: `=a` is where the program `a` is.
        if (s.at("=") and !(s.peek(1) == '=' or std.mem.indexOfScalar(u8, " \t\n\x00", s.peek(1)) != null)) return error.Unclear;
        if (s.at("<(") or s.at(">(")) {
            s.i += 1;
            try s.parens();
            if (!s.before(delimiters)) return error.Unclear;
            return .{ .raw = s.text[from..s.i], .out = out, .plain = false, .glob = false };
        }
        while (!s.before(delimiters)) {
            switch (s.text[s.i]) {
                '\\' => {
                    if (s.peek(1) == '\n' or s.i + 1 == s.text.len) return error.Unclear;
                    plain = false;
                    try s.keep(2);
                },
                '\'' => {
                    const end = std.mem.indexOfScalarPos(u8, s.text, s.i + 1, '\'') orelse return error.Unclear;
                    plain = false;
                    try s.keep(end + 1 - s.i);
                },
                '"' => {
                    plain = false;
                    try s.double();
                },
                '`' => {
                    plain = false;
                    try s.backquotes(false);
                },
                '$' => {
                    plain = false;
                    try s.dollar(false);
                },
                '{', '}' => {
                    var to = s.i + 1;
                    while (to < s.text.len and std.ascii.isDigit(s.text[to])) to += 1;
                    if (!pair and s.at("{") and to < s.text.len and s.text[to] == '}') {
                        pair = true;
                        try s.put("'");
                        try s.keep(to + 1 - s.i);
                        try s.put("'");
                        continue;
                    }
                    try s.keep(1);
                    if (s.i - from > 1 or !s.before(delimiters)) return error.Unclear;
                },
                '[', ']', '*', '?' => |c| {
                    if (c == '[') bracket = true;
                    if (c == ']') bracket = false else glob = true;
                    try s.keep(1);
                },
                else => |c| {
                    if (c < 0x20 or c == 0x7f) return error.Unclear;
                    try s.keep(1);
                },
            }
        }
        const raw = s.text[from..s.i];
        // In `a[1 + 2]=x` and `a[1<<2]=x` the word is longer for some shells.
        if (bracket and !command.isOneOf(&.{ "[", "[[" }, raw)) return error.Unclear;
        return .{ .raw = raw, .out = out, .plain = plain, .glob = glob, .pair = pair };
    }

    /// Past the next pattern of a `case` and its `)`, of which nothing is kept. False: past `esac`.
    fn pattern(s: *Scan) Error!bool {
        const out = s.out.items.len;
        while (s.at(" ") or s.at("\t") or s.at("\n")) s.i += 1;
        var first = true;
        while (true) : (first = false) {
            if (s.before(delimiters ++ "#{}")) return error.Unclear;
            const w = try s.word();
            const last = std.mem.eql(u8, w.raw, "esac");
            s.forget(out);
            if (w.pair) return error.Unclear;
            if (last) {
                if (!first) return error.Unclear;
                try s.put("\nesac");
                return false;
            }
            while (s.at(" ") or s.at("\t")) s.i += 1;
            if (s.at(")")) {
                s.i += 1;
                try s.put("\n");
                return true;
            }
            if (!s.at("|")) return error.Unclear;
            s.i += 1;
            while (s.at(" ") or s.at("\t")) s.i += 1;
        }
    }

    /// Past `()`, when that is next.
    fn emptyParens(s: *Scan) Error!bool {
        var to = s.i;
        while (to < s.text.len and std.mem.indexOfScalar(u8, blanks, s.text[to]) != null) to += 1;
        if (to == s.text.len or s.text[to] != '(') return false;
        to += 1;
        while (to < s.text.len and std.mem.indexOfScalar(u8, blanks, s.text[to]) != null) to += 1;
        if (to == s.text.len or s.text[to] != ')') return false;
        s.i = to + 1;
        return true;
    }

    /// At `"`.
    fn double(s: *Scan) Error!void {
        try s.keep(1);
        while (s.i < s.text.len) switch (s.text[s.i]) {
            '"' => return s.keep(1),
            '\\' => {
                // `$\` and `(` on the next line are `$(`.
                if (s.peek(1) == '\n' and std.mem.indexOfScalar(u8, blanks, s.text[s.i - 1]) == null) return error.Unclear;
                try s.keep(2);
            },
            '`' => try s.backquotes(true),
            '$' => try s.dollar(true),
            else => try s.keep(1),
        };
        return error.Unclear;
    }

    /// At `$`.
    fn dollar(s: *Scan, quoted: bool) Error!void {
        const next = s.peek(1);
        switch (next) {
            '(' => {
                s.i += 1;
                return if (s.at("((")) s.arithmetic() else s.parens();
            },
            '{' => return s.variable(),
            '[' => return error.Unclear, // arithmetic in some
            '0'...'9', '@', '*', '#', '?', '-', '$', '!' => return s.keep(2),
            else => {},
        }
        if (!isNameByte(next)) {
            // Not every shell knows `$'…'` and `$"…"`.
            if (!quoted and s.i + 1 < s.text.len and std.mem.indexOfScalar(u8, " \t\n;&|)", next) == null) return error.Unclear;
            return s.keep(1);
        }
        var to = s.i + 1;
        while (to < s.text.len and isNameByte(s.text[to])) to += 1;
        if (s.ends(to, s.text[s.i + 1 .. to])) return s.keep(to - s.i);
        s.i = to;
        try s.put(placeholder);
    }

    /// At `${`. `${NAME}` becomes `$NAME` where that is the same, any other `${…}` a placeholder,
    /// with the text that `${NAME:-text}` may stand for.
    fn variable(s: *Scan) Error!void {
        const end = std.mem.indexOfScalarPos(u8, s.text, s.i, '}') orelse return error.Unclear;
        const in = s.text[s.i + 2 .. end];
        // Shells count quotes in there in different ways. `${ a; }` runs `a` in some.
        if (std.mem.indexOfAny(u8, in, "'\"`\\\n({") != null or std.mem.indexOf(u8, in, "$[") != null) return error.Unclear;
        var n: usize = 0;
        while (n < in.len and isNameByte(in[n])) n += 1;
        if (n == 0) return error.Unclear;
        var text: []const u8 = "";
        if (n < in.len) {
            if (std.mem.indexOfScalar(u8, ":-=+?#%", in[n]) == null) return error.Unclear;
            const op = if (in[n] == ':') n + 1 else n;
            if (op < in.len and std.mem.indexOfScalar(u8, "-=+", in[op]) != null) text = in[op + 1 ..];
            if (std.mem.indexOfAny(u8, text, ";&|<>)#") != null) return error.Unclear;
        }
        s.i = end + 1;
        if (n == in.len and s.ends(s.i, in)) {
            try s.put("$");
            return s.put(in);
        }
        try s.put(placeholder);
        try s.put(text);
    }

    /// Whether `$name` still stands alone when the quotes after it are gone.
    fn ends(s: *const Scan, to: usize, name: []const u8) bool {
        if (to == s.text.len) return true;
        const c = s.text[to];
        if (isNameByte(c)) return false;
        return std.mem.indexOfScalar(u8, "'\"\\", c) == null or std.mem.eql(u8, name, "HOME");
    }

    /// At the `((` of `$((`: only numbers, names and simple operators, on one line.
    fn arithmetic(s: *Scan) Error!void {
        const end = std.mem.indexOfScalarPos(u8, s.text, s.i, ')') orelse return error.Unclear;
        const in = s.text[s.i + 2 .. end];
        for (in) |c| if (!isNameByte(c) and std.mem.indexOfScalar(u8, " +-*/%", c) == null) return error.Unclear;
        s.i = end + 1;
        if (!s.at(")")) return error.Unclear;
        s.i += 1;
        try s.put(placeholder);
    }

    /// At the `(` of a substitution.
    fn parens(s: *Scan) Error!void {
        const from = s.i + 1;
        s.i = from;
        if (s.at("(") or s.at("#") or s.nesting == max_nesting) return error.Unclear;
        s.nesting += 1;
        try s.commands(true);
        s.nesting -= 1;
        try s.found(s.text[from .. s.i - 1]);
    }

    fn found(s: *Scan, body: []const u8) Error!void {
        if (s.nesting > 0) return;
        try s.substitutions.append(s.arena, body);
        try s.put(placeholder);
    }

    /// At `` ` ``. It ends at the next one without a backslash, whatever quotes are between.
    /// `quoted`: in double quotes or a here-document, where shells read a `"` in it differently.
    fn backquotes(s: *Scan, quoted: bool) Error!void {
        var body: std.ArrayList(u8) = .empty;
        s.i += 1;
        while (s.i < s.text.len) : (s.i += 1) {
            var c = s.text[s.i];
            if (c == '`') {
                s.i += 1;
                return s.found(body.items);
            }
            if (quoted and c == '"') return error.Unclear;
            if (c == '\\' and std.mem.indexOfScalar(u8, "`\\$", s.peek(1)) != null) {
                s.i += 1;
                c = s.text[s.i];
            }
            if (s.nesting == 0) try body.append(s.arena, c);
        }
        return error.Unclear;
    }

    /// At `<<`. The word after it is a name, bare or all of it quoted.
    fn documentStart(s: *Scan) Error!Document {
        try s.keep(2);
        const tabs = s.at("-");
        if (tabs) s.i += 1;
        try s.keepBlanks();
        const quote = s.peek(0);
        const literal = quote == '\'' or quote == '"';
        if (literal) try s.keep(1);
        const from = s.i;
        while (isNameByte(s.peek(0)) or (s.i > from and (s.at("-") or s.at(".")))) try s.keep(1);
        const end = s.text[from..s.i];
        if (end.len == 0) return error.Unclear;
        if (literal) {
            if (s.peek(0) != quote) return error.Unclear;
            try s.keep(1);
        }
        if (!s.before(delimiters) or s.at("(")) return error.Unclear;
        return .{ .end = end, .tabs = tabs, .literal = literal };
    }

    /// At the first line of a here-document.
    fn document(s: *Scan, d: Document) Error!void {
        const from = s.i;
        // The lines that backslashes join, without tabs, as far as it can still be the end.
        var run: std.ArrayList(u8) = .empty;
        var joins = false;
        while (s.i < s.text.len) {
            const start = s.i;
            const stop = std.mem.indexOfScalarPos(u8, s.text, start, '\n') orelse s.text.len;
            s.i = @min(stop + 1, s.text.len);
            const l = s.text[start..stop];
            const bare = if (d.tabs) std.mem.trimStart(u8, l, "\t") else l;
            const is_end = std.mem.eql(u8, bare, d.end);
            const continues = !d.literal and stop < s.text.len and endsInBackslash(l);
            // Tabs after a joined line are removed by some.
            if (joins and d.tabs and std.mem.startsWith(u8, l, "\t") and std.mem.indexOfScalar(u8, blanks, s.text[start - 3]) == null) return error.Unclear;
            if (joins or continues) {
                for (l[0 .. l.len - @intFromBool(continues)]) |c| {
                    if (run.items.len > d.end.len) break;
                    if (c != '\t') try run.append(s.arena, c);
                }
                // `EO\` and `F` on the next line are the end too, `x \` and `EOF` are not.
                if (joins and (std.mem.eql(u8, std.mem.trimStart(u8, l, "\t"), d.end) or std.mem.eql(u8, run.items, d.end))) return error.Unclear;
                if (!continues) run.clearRetainingCapacity();
                joins = continues;
                continue;
            }
            if (!is_end) {
                // Some end it at `E)`, where the `)` ends the substitution.
                if (s.nesting > 0 and std.mem.startsWith(u8, std.mem.trimStart(u8, l, "\t"), d.end)) return error.Unclear;
                continue;
            }
            const body = s.text[from..start];
            if (s.nesting > 0) return if (countable(body, s.text[s.i..])) {} else error.Unclear;
            const read = if (d.tabs) try s.withoutTabs(body) else body;
            if (d.literal) return s.documents.append(s.arena, read);
            return s.expanded(read);
        }
        return error.Unclear;
    }

    /// What `<<-` removes.
    fn withoutTabs(s: *Scan, body: []const u8) Error![]const u8 {
        var out: std.ArrayList(u8) = .empty;
        var lines = std.mem.splitScalar(u8, body, '\n');
        while (lines.next()) |l| {
            try out.appendSlice(s.arena, std.mem.trimStart(u8, l, "\t"));
            if (lines.index != null) try out.append(s.arena, '\n');
        }
        return out.items;
    }

    /// The text of a here-document in which quotes mean nothing, but substitutions do.
    fn expanded(s: *Scan, body: []const u8) Error!void {
        var in: Scan = .{ .arena = s.arena, .text = body };
        var read: std.ArrayList(u8) = .empty;
        while (in.i < body.len) {
            const from = in.i;
            switch (body[from]) {
                '\\' => {
                    const c = in.peek(1);
                    in.i = @min(from + 2, body.len);
                    if (c == '\n') {
                        // `$\` and `(` on the next line are `$(`.
                        if (from > 0 and body[from - 1] == '$') return error.Unclear;
                        continue;
                    }
                    if (c == '$' or c == '`' or c == '\\') {
                        try read.append(s.arena, c);
                        continue;
                    }
                },
                '`' => try in.backquotes(true),
                '$' => switch (in.peek(1)) {
                    '(' => try in.dollar(false),
                    '{' => {
                        if (std.mem.indexOfScalar(u8, " \t\n|", in.peek(2)) != null) return error.Unclear;
                        in.i += 2;
                    },
                    '$' => in.i += 2,
                    else => in.i += 1,
                },
                else => in.i += 1,
            }
            try read.appendSlice(s.arena, body[from..in.i]);
        }
        try s.documents.append(s.arena, read.items);
        try s.substitutions.appendSlice(s.arena, in.substitutions.items);
    }
};

fn isNameByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn isNumber(raw: []const u8) bool {
    for (raw) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn isName(raw: []const u8) bool {
    for (raw) |c| if (!isNameByte(c)) return false;
    return !std.ascii.isDigit(raw[0]);
}

fn isFunctionName(raw: []const u8) bool {
    for (raw) |c| if (!isNameByte(c) and c != '-' and c != '.') return false;
    return true;
}

/// Whether bash 3.2, the bash of macOS, finds the end of a substitution with this here-document
/// in it. It counts the quotes and parentheses in the text, and in some places knows comments.
fn countable(body: []const u8, rest: []const u8) bool {
    var quote: u8 = 0;
    var depth: usize = 0;
    var comment = false;
    for (body, 0..) |c, i| {
        if (c == '\n') comment = false;
        if (quote == 0 and c == '#' and (i == 0 or std.mem.indexOfScalar(u8, " \t\n", body[i - 1]) != null)) comment = true;
        if (std.mem.indexOfScalar(u8, "'\"`()\\$", c) == null) continue;
        if (comment) return false;
        if (c == quote) {
            quote = 0;
        } else if (quote == '\'') {
            continue;
        } else if (c == '\\' or c == '$' or (quote != 0 and c == '`')) {
            return false;
        } else if (quote != 0) {
            continue;
        } else switch (c) {
            '(' => depth += 1,
            ')' => depth = std.math.sub(usize, depth, 1) catch return false,
            else => quote = c,
        }
    }
    // With a quote that nothing ends, as in `don't`, it refuses the line.
    return if (quote == 0) depth == 0 else std.mem.indexOfScalar(u8, rest, quote) == null;
}

fn endsInBackslash(line: []const u8) bool {
    var n: usize = 0;
    while (n < line.len and line[line.len - 1 - n] == '\\') n += 1;
    return n % 2 == 1;
}
