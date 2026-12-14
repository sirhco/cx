//! A shell command line as the simple commands in it. Nothing is run or expanded.
const std = @import("std");
const lex = @import("command_lex.zig");
const scan = @import("command_scan.zig");

pub const max_depth = 4;
/// Also the most that may be behind them.
pub const max_commands = 4096;
/// Most words of a guessed command.
const max_guessed_words = 64;

pub const Redirect = struct {
    /// The number right before the operator; empty without one.
    fd: []const u8 = "",
    op: []const u8,
    target: []const u8,
};

pub const Simple = struct {
    /// Without quotes, assignments, reserved words and redirections.
    words: []const []const u8,
    assignments: []const []const u8 = &.{},
    redirects: []const Redirect = &.{},
    /// It reads the pipe of the command before it.
    piped: bool = false,
    /// A guess, see `Line`. The words after the first are the first ones of other guesses.
    guessed: bool = false,
};

pub const Line = struct {
    /// Those written in the line itself.
    commands: []const Simple,
    /// The same, and what is behind wrappers such as `env` and in the text given to a shell.
    every: []const Simple,
    /// False: some of it could not be parsed, and commands from there are guesses.
    parsed: bool,
    /// There was more than `max_commands` or `max_bytes`, which is missing here.
    cut: bool,
};

/// All text that is read for one line, counted again for every time it is read.
const max_bytes = 1 << 20;

const opening = [_][]const u8{ "if", "then", "else", "elif", "do", "while", "until", "!", "coproc" };
const closing = [_][]const u8{ "fi", "done", "esac" };
const compound = [_][]const u8{ "if", "while", "until", "for", "case", "select" };

pub fn isOneOf(list: []const []const u8, word: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, word)) return true;
    return false;
}

/// Every simple command of `text`, also in substitutions, groups, and here-documents that a
/// shell runs.
pub fn all(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!Line {
    var r: Reader = .{ .arena = arena };
    try r.read(text, 0, false, false);
    const commands = try arena.dupe(Simple, r.out.items);
    r.out.clearRetainingCapacity();
    for (commands) |c| try r.follow(c, 0);
    return .{ .commands = commands, .every = r.out.items, .parsed = r.parsed and !r.cut, .cut = r.cut };
}

/// One for a whole line, so that the limits hold however deep commands are in each other.
const Reader = struct {
    arena: std.mem.Allocator,
    out: std.ArrayList(Simple) = .empty,
    added: usize = 0,
    bytes: usize = 0,
    parsed: bool = true,
    cut: bool = false,

    const Error = std.mem.Allocator.Error;

    fn add(r: *Reader, c: Simple) Error!void {
        if (r.added == 2 * max_commands) {
            r.cut = true;
            return;
        }
        r.added += 1;
        try r.out.append(r.arena, c);
    }

    /// Adds the commands of `text`. `piped`: it runs where a pipe is read. `documents`: what
    /// it prints is run, so its here-documents count.
    fn read(r: *Reader, text: []const u8, depth: usize, piped: bool, documents: bool) Error!void {
        r.bytes += text.len;
        if (r.bytes > max_bytes) {
            r.cut = true;
            return;
        }
        if (depth <= max_depth) if (try scan.parts(r.arena, text)) |p| {
            if (lex.tokenize_argv(r.arena, p.text)) |argv| {
                var list: std.ArrayList(Simple) = .empty;
                if (try split(r.arena, &list, argv.tokens, p.text)) {
                    var input = documents;
                    var output = documents;
                    for (list.items) |c_| {
                        var c = c_;
                        c.piped = c.piped or piped;
                        try r.add(c);
                        const runs = try runsWhat(r.arena, c.words);
                        input = input or runs.input;
                        output = output or runs.output;
                        if (runs.input) for (c.redirects) |x| if (std.mem.eql(u8, x.op, "<<<")) {
                            if (std.mem.indexOfScalar(u8, x.target, '$') != null) output = true;
                            try r.read(x.target, depth + 1, false, false);
                        };
                    }
                    // Which of them belongs to the shell is not looked at: `(bash) <<E`.
                    if (input) for (p.documents) |d| try r.read(d, depth + 1, false, false);
                    for (p.substitutions) |b| try r.read(b, depth + 1, false, output);
                    return;
                }
            } else |e| if (e == error.OutOfMemory) return error.OutOfMemory;
        };
        r.parsed = false;
        // For a line that cannot be parsed: a command may start at each piece. `\rm` is `rm`.
        const bare = try std.mem.replaceOwned(u8, r.arena, try std.mem.replaceOwned(u8, r.arena, text, "\\", ""), ":-", " ");
        var pieces: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeAny(u8, bare, between);
        while (it.next()) |p| try pieces.append(r.arena, p);
        const pipe = if (std.mem.indexOfScalar(u8, bare, '|')) |at| @intFromPtr(bare.ptr) + at else std.math.maxInt(usize);
        for (pieces.items, 0..) |p, i| {
            if (r.cut) return;
            try r.add(.{ .words = window(pieces.items[i..]), .piped = piped or @intFromPtr(p.ptr) > pipe, .guessed = true });
        }
    }

    /// Adds `c` and what is behind it.
    fn follow(r: *Reader, c: Simple, depth: usize) Error!void {
        try r.add(c);
        // What is behind a guess is another guess.
        if (c.guessed or r.cut) return;
        if (depth == max_depth) {
            // Too deep to follow: any word may be the program.
            for (1..@max(1, c.words.len)) |i| {
                if (r.cut) return;
                try r.add(.{ .words = window(c.words[i..]), .piped = c.piped, .guessed = true });
            }
            return;
        }
        switch (try behind(r.arena, c.words)) {
            .none => {},
            .words => |w| try r.follow(.{ .words = w, .piped = c.piped }, depth + 1),
            .text => |t| {
                const before = r.out.items.len;
                try r.read(t, depth + 1, c.piped, false);
                const found = try r.arena.dupe(Simple, r.out.items[before..]);
                r.out.shrinkRetainingCapacity(before);
                for (found) |x| try r.follow(x, depth + 1);
            },
        }
    }
};

const between = " \t\r\n\x00'\"(){};&|$`";

fn window(words: []const []const u8) []const []const u8 {
    return words[0..@min(max_guessed_words, words.len)];
}

/// `input`: a shell runs what it reads. `output`: one runs what a substitution printed.
fn runsWhat(arena: std.mem.Allocator, words_: []const []const u8) std.mem.Allocator.Error!struct { input: bool = false, output: bool = false } {
    var words = words_;
    for (0..max_depth) |_| switch (try behind(arena, words)) {
        .words => |w| words = w,
        .text => |t| {
            var it = std.mem.tokenizeAny(u8, t, between);
            const shell = while (it.next()) |p| {
                if (isShell(baseName(p))) break true;
            } else false;
            return .{ .input = shell, .output = std.mem.indexOfScalar(u8, t, '$') != null };
        },
        .none => break,
    };
    return .{ .input = words.len > 0 and isShell(baseName(words[0])) and shellArgs(words[1..]).reads_input };
}

/// What a command is in, and whether that reads a pipe.
const Group = struct { kind: enum { parens, braces, compound }, piped: bool };

fn split(arena: std.mem.Allocator, out: *std.ArrayList(Simple), tokens: []const lex.ArgvToken, text: []const u8) !bool {
    var words: std.ArrayList([]const u8) = .empty;
    var sets: std.ArrayList([]const u8) = .empty;
    var redirects: std.ArrayList(Redirect) = .empty;
    var groups: std.ArrayList(Group) = .empty;
    var piped = false;
    var ok = true;
    var i: usize = 0;
    while (i <= tokens.len) : (i += 1) {
        const t = if (i < tokens.len) tokens[i] else null;
        const op: ?[]const u8 = if (t) |x| (if (!x.quoted and lex.isControlOperator(x.value) and isOperator(x.raw)) x.value else null) else null;
        if (t == null or op != null or lineBreakBefore(tokens, i, text)) {
            const around = groups.items.len > 0 and groups.items[groups.items.len - 1].piped;
            const some = words.items.len > 0 or redirects.items.len > 0 or sets.items.len > 0;
            if (some) {
                try out.append(arena, .{ .words = try words.toOwnedSlice(arena), .assignments = try sets.toOwnedSlice(arena), .redirects = try redirects.toOwnedSlice(arena), .piped = piped or around });
            }
            words = .empty;
            sets = .empty;
            redirects = .empty;
            if (t == null) break;
            if (op) |o| {
                if (std.mem.eql(u8, o, "(") or std.mem.eql(u8, o, "{")) {
                    // `x | (sh)` and `x | { sh; }`: all in the group reads the pipe.
                    try groups.append(arena, .{ .kind = if (o[0] == '(') .parens else .braces, .piped = piped or around });
                } else if (std.mem.eql(u8, o, ")") or std.mem.eql(u8, o, "}")) {
                    // Not the `)` of a pattern of `case`.
                    const kind: @FieldType(Group, "kind") = if (o[0] == ')') .parens else .braces;
                    if (groups.items.len > 0 and groups.items[groups.items.len - 1].kind == kind) _ = groups.pop();
                }
                // `|&` may be two tokens.
                const both = std.mem.eql(u8, o, "&") and i > 0 and std.mem.eql(u8, tokens[i - 1].raw, "|") and tokens[i - 1].end == t.?.start;
                piped = std.mem.eql(u8, o, "|") or std.mem.eql(u8, o, "|&") or both;
                continue;
            }
            // A line may break after `|`.
            if (some) piped = false;
        }
        const tok = t.?;
        if (!tok.quoted and lex.redirection_kind(tok.value) != null and tok.raw[0] != '\\') {
            // `2>`: the number belongs to the operator.
            const fd = if (words.items.len > 0 and tokens[i - 1].end == tok.start and isNumber(tokens[i - 1].raw)) words.pop().? else "";
            if (i + 1 < tokens.len and !lex.isControlOperator(tokens[i + 1].value)) {
                try redirects.append(arena, .{ .fd = fd, .op = tok.value, .target = tokens[i + 1].value });
                i += 1;
            } else ok = false;
            continue;
        }
        if (words.items.len == 0) {
            if (!tok.quoted and isOneOf(&compound, tok.value)) {
                const around = groups.items.len > 0 and groups.items[groups.items.len - 1].piped;
                try groups.append(arena, .{ .kind = .compound, .piped = piped or around });
            }
            if (!tok.quoted and isOneOf(&closing, tok.value)) {
                if (groups.items.len > 0 and groups.items[groups.items.len - 1].kind == .compound) _ = groups.pop();
                continue;
            }
            if (!tok.quoted and isOneOf(&opening, tok.value)) continue;
            if (isAssignment(tok.raw)) {
                try sets.append(arena, tok.value);
                continue;
            }
        }
        try words.append(arena, tok.value);
    }
    return ok;
}

fn isOperator(raw: []const u8) bool {
    return std.mem.indexOfScalar(u8, ";&|(){}", raw[0]) != null;
}

fn isNumber(raw: []const u8) bool {
    for (raw) |c| if (!std.ascii.isDigit(c)) return false;
    return raw.len > 0;
}

fn lineBreakBefore(tokens: []const lex.ArgvToken, i: usize, text: []const u8) bool {
    if (i == 0 or i >= tokens.len) return false;
    var at = tokens[i - 1].end;
    while (at < tokens[i].start) : (at += 1) {
        if (text[at] == '\\' and at + 1 < text.len and text[at + 1] == '\n') {
            at += 1;
        } else if (text[at] == '\n') return true;
    }
    return false;
}

pub fn isAssignment(raw: []const u8) bool {
    const eq = std.mem.indexOfScalar(u8, raw, '=') orelse return false;
    const name = raw[0..if (eq > 0 and raw[eq - 1] == '+') eq - 1 else eq];
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

const shells = [_][]const u8{ "sh", "bash", "zsh", "dash", "fish", "ksh" };

pub fn isShell(program: []const u8) bool {
    return isOneOf(&shells, program);
}

pub fn baseName(word: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, word, '/')) |i| word[i + 1 ..] else word;
}

pub const Behind = union(enum) {
    none,
    /// The words of the command that a wrapper starts.
    words: []const []const u8,
    /// Text that a shell runs.
    text: []const u8,
};

pub const ShellArgs = struct {
    /// What `-c` runs.
    text: ?[]const u8 = null,
    /// It runs what it reads from its input.
    reads_input: bool = false,
};

pub fn shellArgs(args: []const []const u8) ShellArgs {
    var runs_text = false;
    var reads = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (a.len > 0 and (a[0] == '-' or a[0] == '+')) {
            if (std.mem.startsWith(u8, a, "--command=")) return .{ .text = a["--command=".len..] };
            if (std.mem.eql(u8, a, "-") or std.mem.eql(u8, a, "--")) {
                i += 1;
                if (i == args.len) break;
            } else if (std.mem.startsWith(u8, a, "--")) {
                if (std.mem.eql(u8, a, "--command")) runs_text = true;
                if (isOneOf(&.{ "--rcfile", "--init-file" }, a)) i += 1;
                continue;
            } else {
                for (a[1..]) |c| switch (c) {
                    'c' => runs_text = runs_text or a[0] == '-',
                    's' => reads = reads or a[0] == '-',
                    // Their value is a word of its own.
                    'o', 'O' => i += 1,
                    else => {},
                };
                continue;
            }
        }
        if (runs_text) return .{ .text = args[i] };
        // A script, but `/dev/stdin` and the like are the input.
        return .{ .reads_input = reads or std.mem.startsWith(u8, args[i], "/dev/") };
    }
    return .{ .reads_input = !runs_text };
}

/// What a wrapper such as `env`, or a shell with `-c`, starts.
pub fn behind(arena: std.mem.Allocator, words: []const []const u8) !Behind {
    if (words.len == 0) return .none;
    // What `$x` and `$(x)` stand for may be nothing, and then the rest is the command.
    if (std.mem.indexOfScalar(u8, words[0], '$') != null) {
        const rest = try withoutExpansions(arena, words[0]);
        if (rest.len == 0) {
            for (words[1..], 1..) |w, i| if ((try withoutExpansions(arena, w)).len > 0) return .{ .words = words[i..] };
            return .none;
        }
        if (rest.len < words[0].len) return .{ .words = try std.mem.concat(arena, []const u8, &.{ &.{rest}, words[1..] }) };
    }
    if (words.len < 2) return .none;
    const p = baseName(words[0]);
    if (isShell(p)) return if (shellArgs(words[1..]).text) |t| .{ .text = t } else .none;
    if (std.mem.eql(u8, p, "eval")) return .{ .text = try std.mem.join(arena, " ", words[1..]) };
    const w = for (wrappers) |w| {
        if (std.mem.eql(u8, w.name, p)) break w;
    } else return .none;
    var i: usize = 1;
    while (i < words.len) : (i += 1) {
        const a = words[i];
        if (std.mem.eql(u8, a, "--")) {
            i += 1;
            break;
        }
        if (std.mem.startsWith(u8, a, "--")) {
            const eq = std.mem.indexOfScalar(u8, a, '=');
            const name = a[0 .. eq orelse a.len];
            // Programs take any beginning of an option that is clear.
            if (w.text != 0 and std.mem.startsWith(u8, "--split-string", name) and name.len > 3)
                return textAnd(arena, if (eq) |e| a[e + 1 ..] else "", words[i + 1 ..]);
            if (eq == null) for (w.long) |l| if (std.mem.startsWith(u8, l, name)) {
                i += 1;
                break;
            };
            continue;
        }
        if (a.len > 1 and a[0] == '-') {
            for (a[1..], 1..) |c, k| {
                if (std.mem.indexOfScalar(u8, w.prints, c) != null) return .none;
                if (w.text != 0 and c == w.text) return textAnd(arena, a[k + 1 ..], words[i + 1 ..]);
                if (std.mem.indexOfScalar(u8, w.short, c) == null) continue;
                // `-n 5`, not `-n5`: the value is a word of its own.
                if (k + 1 == a.len) i += 1;
                break;
            }
            continue;
        }
        break;
    }
    if (std.mem.eql(u8, p, "timeout")) i += 1;
    // `env A=1 x`, `time while x; do …`
    while (i < words.len and (isOneOf(&opening, words[i]) or isAssignment(words[i]))) i += 1;
    return if (i < words.len) .{ .words = words[i..] } else .none;
}

fn withoutExpansions(arena: std.mem.Allocator, word: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < word.len) {
        if (word[i] != '$' or i + 1 == word.len) {
            try out.append(arena, word[i]);
            i += 1;
            continue;
        }
        i += 1;
        const named = std.ascii.isAlphabetic(word[i]) or word[i] == '_';
        i += 1;
        while (named and i < word.len and (std.ascii.isAlphanumeric(word[i]) or word[i] == '_')) i += 1;
    }
    return out.items;
}

/// `env -S 'x y' z` starts `x y z`.
fn textAnd(arena: std.mem.Allocator, text: []const u8, rest: []const []const u8) !Behind {
    return .{ .text = try std.mem.join(arena, " ", &.{ text, try std.mem.join(arena, " ", rest) }) };
}

const Wrapper = struct {
    name: []const u8,
    /// The options that take the next word.
    short: []const u8 = "",
    long: []const []const u8 = &.{},
    /// The option whose value is split into words.
    text: u8 = 0,
    /// With one of these it starts nothing.
    prints: []const u8 = "",
};

const wrappers = [_]Wrapper{
    .{ .name = "env", .short = "uCP", .long = &.{ "--unset", "--chdir" }, .text = 'S' },
    .{ .name = "command", .prints = "vV" },
    .{ .name = "exec", .short = "a" },
    .{ .name = "nohup" },
    .{ .name = "nice", .short = "n", .long = &.{"--adjustment"} },
    .{ .name = "time", .short = "fo", .long = &.{ "--format", "--output" } },
    .{ .name = "timeout", .short = "ks", .long = &.{ "--signal", "--kill-after" } },
    .{ .name = "setsid" },
    .{ .name = "xargs", .short = "IELnPsdaJRS", .long = &.{ "--max-args", "--max-procs", "--max-chars", "--delimiter", "--arg-file", "--process-slot-var" } },
};

pub const max_plain_bytes = 8192;
const reserved = opening ++ closing ++ [_][]const u8{ "time", "for", "case", "select", "function", "repeat", "foreach", "coproc", "nocorrect", "noglob", "[[", "in" };

/// The simple commands of a line that cx understands completely: short, on one line, joined by
/// `|`, `&&` or `;` only, without groups, variables, globs, assignments, reserved words, or
/// redirections but `2>&1` and `2>/dev/null`. An unquoted `~` becomes `home`. Else null.
pub fn plain(arena: std.mem.Allocator, text: []const u8, home: ?[]const u8) std.mem.Allocator.Error!?[]const Simple {
    if (text.len > max_plain_bytes or !literal(text)) return null;
    const argv = lex.tokenize_argv(arena, text) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
    for (argv.tokens) |*t| {
        if (!t.quoted and isOperator(t.raw) and !isOneOf(&.{ "|", "&&", ";" }, t.value)) return null;
        if (t.raw[0] != '~') continue;
        const h = home orelse return null;
        if (t.raw.len > 1 and t.raw[1] != '/') return null;
        t.value = try std.mem.concat(arena, u8, &.{ h, t.value[1..] });
    }
    var out: std.ArrayList(Simple) = .empty;
    if (!try split(arena, &out, argv.tokens, text)) return null;
    var joins: usize = 0;
    for (argv.tokens) |t| joins += @intFromBool(!t.quoted and isOperator(t.raw));
    // One command between any two operators, so none is empty.
    if (out.items.len != joins + 1) return null;
    for (argv.tokens, 0..) |t, i| {
        const first = i == 0 or (!argv.tokens[i - 1].quoted and isOperator(argv.tokens[i - 1].raw));
        if (first and !t.quoted and isOneOf(&reserved, t.raw)) return null;
    }
    for (out.items) |c| {
        if (c.words.len == 0 or c.assignments.len > 0) return null;
        for (c.redirects) |r| {
            if (!std.mem.eql(u8, r.fd, "2")) return null;
            const same = std.mem.eql(u8, r.op, ">&") and std.mem.eql(u8, r.target, "1");
            const none = std.mem.eql(u8, r.op, ">") and std.mem.eql(u8, r.target, "/dev/null");
            if (!same and !none) return null;
        }
    }
    return out.items;
}

/// Whether nothing in `text` is expanded by a shell, but `~`.
fn literal(text: []const u8) bool {
    // Also behind a backslash, where a line break joins two lines.
    for (text) |c| if ((c < 0x20 and c != '\t') or c == 0x7f) return false;
    var single = false;
    var double = false;
    var start = true; // of a word
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (single) {
            if (c == '\'') single = false;
            continue;
        }
        if (c == '$' or c == '`') return false;
        if (double) {
            if (c == '"') double = false;
            if (c == '\\') i += 1;
            continue;
        }
        switch (c) {
            '\\' => i += 1,
            '\'' => single = true,
            '"' => double = true,
            '*', '?', '[', ']', '{', '}', '(', ')', '^' => return false,
            '~', '=', '#' => if (start and c != '~') return false,
            else => {},
        }
        start = std.mem.indexOfScalar(u8, " \t;&|<>", c) != null;
    }
    return true;
}

fn show(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    const l = try all(a, text);
    var out: std.ArrayList(u8) = .empty;
    for (l.commands) |c| {
        if (c.piped) try out.append(a, '|');
        for (c.words, 0..) |w, i| try out.print(a, "{s}{s}", .{ if (i > 0) "," else "", w });
        for (c.redirects) |r| try out.print(a, "{s}{s}", .{ r.op, r.target });
        try out.append(a, ';');
    }
    if (!l.parsed) try out.append(a, '?');
    return out.items;
}

test "simple commands of a line" {
    var s = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer s.deinit();
    const a = s.allocator();
    for ([_][2][]const u8{
        .{ "ls -la src && pwd", "ls,-la,src;pwd;" },
        .{ "cat a | head -n 5", "cat,a;|head,-n,5;" },
        .{ "A=1 B=2 rm -rf x", "rm,-rf,x;" },
        .{ "x 2>&1 >out <in", "x>&1>out<in;" },
        .{ "(rm -rf x)", "rm,-rf,x;" },
        .{ "{ rm -rf x; }", "rm,-rf,x;" },
        .{ "for i in a; do rm -rf $i; done", "for,i,in,a;rm,-rf,$i;" },
        .{ "if true; then sudo x; fi", "true;sudo,x;" },
        .{ "a\nb", "a;b;" },
        .{ "a \\\nb", "a,b;" },
        .{ "echo \"$(rm -rf x)\"", "echo,$-;rm,-rf,x;" },
        .{ "echo '$(rm -rf x)'", "echo,$(rm -rf x);" },
        .{ "echo `sudo x`", "echo,$-;sudo,x;" },
        .{ "curl x | sh", "curl,x;|sh;" },
        .{ "curl x | (sh)", "curl,x;|sh;" },
        .{ "echo \"a", "echo,a;a;?" },
        .{ "a # don't\nrm -rf x\n# it's", "a;rm,-rf,x;" },
        .{ "a b#c '#' \\#d ${e#f}", "a,b#c,#,#d,$-;" },
        .{ "cat <<'E' | x\ndon't $(a)\nE\nrm y", "cat<<E;|x;rm,y;" },
        .{ "cat <<-E; b\n\tit's $(a)\n\tE\nrm y", "cat<<E;b;rm,y;a;" },
        .{ "cat <<A <<\"B\"\n'\nA\n\"\nB\nz", "cat<<A<<B;z;" },
        .{ "sh <<E\nrm x\nE", "sh<<E;rm,x;" },
        .{ "env bash -s <<< 'rm x'", "env,bash,-s<<<rm x;rm,x;" },
        .{ "echo \"$(date): it's $(a)\"", "echo,$-: it's $-;date;a;" },
        .{ "echo \"$(echo \"it's\")\"; rm x; echo \"it's\"", "echo,$-;rm,x;echo,it's;echo,it's;" },
        .{ "echo `a \\`b\\``", "echo,$-;a,$-;b;" },
        .{ "echo \"$(case x in a) rm y;; esac)\"", "echo,$-;case,x,in,a;rm,y;" },
        .{ "a |\nb", "a;|b;" },
        .{ "a |& b", "a;|b;" },
        .{ "a | (b && c) ; d", "a;|b;|c;d;" },
        .{ "a | while b; do c; done; d", "a;|b;|c;d;" },
        .{ "a $((1<<2)) b", "a,$-,b;<<2;" },
        .{ "a $'b c'", "a,b c;" },
        .{ "rm ${d} -rf \"${e:-x y}\"", "rm,$d,-rf,$-x y;" },
        .{ "a $'it\\'s' b", "a,it,s,b;it,s,b;s,b;b;?" },
        .{ "cat <<E\nit's\n", "cat,<<E,it,s;<<E,it,s;it,s;s;?" },
        .{ "echo ';' \\; x", "echo,;,;,x;" },
    }) |c| try std.testing.expectEqualStrings(c[1], try show(a, c[0]));
}

test "plain lines" {
    var s = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer s.deinit();
    const a = s.allocator();
    for ([_][]const u8{ "ls -la src && pwd", "grep 'foo$' a.c", "cat a | head -n 5", "x 2>&1", "x 2>/dev/null; y", "cat ~/x", "cat \\$x", "git show HEAD~1", "a --b=c" }) |t| {
        if (try plain(a, t, "/h") == null) {
            std.debug.print("not plain: {s}\n", .{t});
            return error.TestFailed;
        }
    }
    for ([_][]const u8{ "", "a &", "a || b", "a |& b", "(a)", "{ a; }", "a $x", "a \"$x\"", "a `b`", "a > x", "a 2>x", "a 1>&2", "a >&2", "a *.c", "a ?", "a [b]", "a {b,c}", "A=1 b", "a ~root", "a =ls", "a #b", "a\nb", "a \\\nb", "if a; then b; fi", "! a", "time a", "a ;; b", "a; ", "a 'b", "a <x", "[[ a ]]", "a\rb" }) |t| {
        if (try plain(a, t, "/h") != null) {
            std.debug.print("plain: {s}\n", .{t});
            return error.TestFailed;
        }
    }
    try std.testing.expectEqualStrings("/h/x", (try plain(a, "cat ~/x", "/h")).?[0].words[1]);
    try std.testing.expectEqualStrings("~/x", (try plain(a, "cat '~/x'", "/h")).?[0].words[1]);
}
