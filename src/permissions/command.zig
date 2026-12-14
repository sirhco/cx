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
    /// Only in `Line.every`: the words when all that is expanded in them is empty. Null when
    /// nothing is. `rm $x-rf` can be `rm -rf`.
    bare: ?[]const []const u8 = null,
};

pub const Line = struct {
    /// Those written in the line itself.
    commands: []const Simple,
    /// The same, and what is behind wrappers such as `env` and in the text given to a shell.
    every: []const Simple,
    /// False: some of it could not be parsed, and commands from there are guesses. True only for
    /// what all shells read alike, see `command_scan.zig`.
    parsed: bool,
    /// There was more than `max_commands` or `max_bytes`, which is missing here.
    cut: bool,
};

/// All text that is read for one line, counted again for every time it is read.
const max_bytes = 1 << 20;

const opening = [_][]const u8{ "if", "then", "else", "elif", "do", "while", "until", "!" };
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
    if (r.aliases) try r.guess(text, false);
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
    /// `alias` can change how the next lines are read.
    aliases: bool = false,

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
                        // What it reads may be what a substitution printed: `sh < <(cat <<E`.
                        output = output or runs.output or runs.input;
                        if (runs.input) for (c.redirects) |x| if (std.mem.eql(u8, x.op, "<<<")) {
                            try r.read(x.target, depth + 1, false, false);
                        };
                    }
                    // Which of them belongs to the shell is not looked at: `(bash) <<E`, `cat <<E > >(sh)`.
                    if (p.documents.len > 0) for (p.substitutions) |b| {
                        input = input or namesShell(b);
                    };
                    if (input) for (p.documents) |d| try r.read(d, depth + 1, false, output);
                    for (p.substitutions) |b| try r.read(b, depth + 1, false, output);
                    return;
                }
            } else |e| if (e == error.OutOfMemory) return error.OutOfMemory;
        };
        r.parsed = false;
        try r.guess(text, piped);
    }

    /// For a line that cannot be parsed: a command may start at each piece. `\rm` is `rm`.
    fn guess(r: *Reader, text: []const u8, piped: bool) Error!void {
        const bare = try std.mem.replaceOwned(u8, r.arena, try std.mem.replaceOwned(u8, r.arena, text, "\\", ""), ":-", " ");
        const braces = std.mem.indexOfAny(u8, text, "{}") != null;
        // `{rm,-rf}` is two words.
        if (braces) std.mem.replaceScalar(u8, bare, ',', ' ');
        try r.pieces(bare, piped);
        // Once more without what can be inside of a word: `-r{f,}`, `r"m"`.
        if (!braces and !glued(text)) return;
        var joined: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            if (std.mem.startsWith(u8, text[i..], "\\\n")) {
                i += 1;
            } else if (std.mem.indexOfScalar(u8, "\\'\"", text[i]) == null and !(braces and std.mem.indexOfScalar(u8, "{},", text[i]) != null)) {
                try joined.append(r.arena, text[i]);
            }
        }
        try r.pieces(joined.items, piped);
    }

    fn pieces(r: *Reader, text: []const u8, piped: bool) Error!void {
        var list: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeAny(u8, text, between);
        // No more than `add` takes.
        while (it.next()) |p| {
            // zsh: `=a` is where the program `a` is, and `&!` one operator.
            try list.append(r.arena, if (p.len > 1 and (p[0] == '=' or p[0] == '!')) p[1..] else p);
            if (list.items.len > 2 * max_commands + max_guessed_words) break;
        }
        const pipe = if (std.mem.indexOfScalar(u8, text, '|')) |at| @intFromPtr(text.ptr) + at else std.math.maxInt(usize);
        for (list.items, 0..) |p, i| {
            if (r.cut) return;
            try r.add(.{ .words = window(list.items[i..]), .piped = piped or @intFromPtr(p.ptr) > pipe, .guessed = true });
        }
    }

    /// A command may start at each of `words`.
    fn guessWords(r: *Reader, words: []const []const u8, piped: bool) Error!void {
        if (words.len > 0) r.parsed = false;
        const bare = try allWithoutExpansions(r.arena, words);
        for (0..words.len) |i| {
            if (r.cut) return;
            try r.add(.{ .words = window(words[i..]), .piped = piped, .guessed = true, .bare = if (bare) |b| window(b[i..]) else null });
        }
    }

    /// Adds `c` and what is behind it.
    fn follow(r: *Reader, c_: Simple, depth: usize) Error!void {
        var c = c_;
        if (!c.guessed and !r.cut) c.bare = try allWithoutExpansions(r.arena, c.words);
        try r.add(c);
        // What is behind a guess is another guess.
        if (c.guessed or c.words.len == 0 or r.cut) return;
        if (std.mem.eql(u8, c.words[0], "alias")) {
            r.aliases = true;
            r.parsed = false;
            for (c.words[1..]) |w| if (std.mem.indexOfScalar(u8, w, '=')) |eq| try r.guess(w[eq + 1 ..], false);
            return;
        }
        // `xargs` reads the pipe itself.
        const piped = c.piped and !std.mem.eql(u8, baseName(c.words[0]), "xargs");
        // Too deep to follow: any word may be the program.
        if (depth == max_depth) return r.guessWords(c.words[1..], piped);
        if (textArgs(c.words)) |args| {
            // `sh -c '"$@"' _ a` runs `a`.
            if (args.text) |t| if (std.mem.indexOfScalar(u8, t, '$') != null) try r.guessWords(args.rest, c.piped);
        }
        var started: Started = .{ .words = c.words };
        while (started.next()) |w| {
            if (r.cut) return;
            try r.follow(.{ .words = w, .piped = c.piped }, depth + 1);
        }
        switch (try behind(r.arena, c.words)) {
            .none => {},
            .words => |w| try r.follow(.{ .words = w, .piped = piped }, depth + 1),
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

const between = " \t\r\n\x00'\"(){};&|<>$`";

/// Whether a quote or a joined line is inside of a word.
fn glued(text: []const u8) bool {
    for (text, 0..) |c, i| {
        if (i == 0 or std.mem.indexOfScalar(u8, "'\"\\", c) == null) continue;
        const to = if (c != '\\') i + 1 else if (std.mem.startsWith(u8, text[i..], "\\\n")) i + 2 else continue;
        if (to < text.len and std.mem.indexOfScalar(u8, " \t\n", text[i - 1]) == null and std.mem.indexOfScalar(u8, " \t\n", text[to]) == null) return true;
    }
    return false;
}

fn window(words: []const []const u8) []const []const u8 {
    return words[0..@min(max_guessed_words, words.len)];
}

fn namesShell(text: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, text, between);
    while (it.next()) |p| if (isShell(baseName(p))) return true;
    return false;
}

const Runs = struct { input: bool = false, output: bool = false };

/// `input`: a shell runs what it reads. `output`: what a substitution printed is run.
fn runsWhat(arena: std.mem.Allocator, words_: []const []const u8) std.mem.Allocator.Error!Runs {
    var words = words_;
    var output = false;
    for (0..max_depth) |_| {
        // `$(cat <<E` as the program
        if (words.len > 0 and std.mem.indexOf(u8, words[0], scan.placeholder) != null) output = true;
        // Which of the commands that `find` starts is the shell is not looked at.
        var started: Started = .{ .words = words };
        while (started.next()) |found| for (found) |w| if (namesShell(w)) return .{ .input = true, .output = true };
        switch (try behind(arena, words)) {
            .words => |w| words = w,
            .text => |t| {
                const expands = std.mem.indexOfScalar(u8, t, '$') != null;
                // `sh -c '"$@"' _ sh`
                const shell = namesShell(t) or (expands and for (words[1..]) |w| {
                    if (namesShell(w)) break true;
                } else false);
                return .{ .input = shell, .output = output or expands };
            },
            .none => {
                if (words.len == 0) return .{ .output = output };
                const shell = isShell(baseName(words[0]));
                // `bash <(cat <<E`: the script is what was printed.
                if (shell or isOneOf(&.{ ".", "source" }, words[0])) for (words[1..]) |w| {
                    if (std.mem.indexOf(u8, w, scan.placeholder) != null) output = true;
                };
                return .{ .input = shell and shellArgs(words[1..]).reads_input, .output = output };
            },
        }
    }
    // Too deep to tell.
    return .{ .input = true, .output = true };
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
        if (isOneOf(&compound, tok.raw) and words.items.len == 0) {
            const around = groups.items.len > 0 and groups.items[groups.items.len - 1].piped;
            try groups.append(arena, .{ .kind = .compound, .piped = piped or around });
        }
        if (words.items.len == 0) {
            if (isOneOf(&closing, tok.raw)) {
                if (groups.items.len > 0 and groups.items[groups.items.len - 1].kind == .compound) _ = groups.pop();
                continue;
            }
            if (isOneOf(&opening, tok.raw)) continue;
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
    /// The words after that, which it knows as `$0`, `$1` and so on.
    rest: []const []const u8 = &.{},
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
            if (std.mem.startsWith(u8, a, "--command=")) return .{ .text = a["--command=".len..], .rest = args[i + 1 ..] };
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
        if (runs_text) return .{ .text = args[i], .rest = args[i + 1 ..] };
        // A script, but `/dev/stdin` and the like are the input.
        return .{ .reads_input = reads or std.mem.startsWith(u8, args[i], "/dev/") };
    }
    return .{ .reads_input = !runs_text };
}

/// Null for a program that is not given text to run.
fn textArgs(words: []const []const u8) ?ShellArgs {
    const p = baseName(words[0]);
    if (isShell(p)) return shellArgs(words[1..]);
    return if (std.mem.eql(u8, p, "su")) suArgs(words[1..]) else null;
}

/// The options of `su` may also follow the user, and its last `-c` counts.
fn suArgs(args: []const []const u8) ShellArgs {
    var out: ShellArgs = .{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (a.len < 2 or a[0] != '-' or std.mem.eql(u8, a, "--")) continue;
        // Where the value is when it is in the same word.
        var joined: ?usize = null;
        var runs_it = false;
        if (a[1] == '-') {
            const eq = std.mem.indexOfScalar(u8, a, '=');
            const name = a[0 .. eq orelse a.len];
            for ([_][]const u8{ "--command", "--session-command" }) |l| runs_it = runs_it or std.mem.startsWith(u8, l, name);
            const takes = for ([_][]const u8{ "--shell", "--group", "--supp-group", "--whitelist-environment" }) |l| {
                if (std.mem.startsWith(u8, l, name)) break true;
            } else runs_it;
            if (!takes) continue;
            if (eq) |e| joined = e + 1;
        } else {
            const k = std.mem.indexOfAnyPos(u8, a, 1, "cgGsw") orelse continue;
            runs_it = a[k] == 'c';
            if (k + 1 < a.len) joined = k + 1;
        }
        if (joined == null) i += 1;
        if (!runs_it or i == args.len) continue;
        out = .{ .text = if (joined) |j| a[j..] else args[i], .rest = args[i + 1 ..] };
    }
    return out;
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
    if (textArgs(words)) |args| return if (args.text) |t| .{ .text = t } else .none;
    if (std.mem.eql(u8, p, "eval")) return .{ .text = try std.mem.join(arena, " ", words[if (std.mem.eql(u8, words[1], "--")) 2 else 1..]) };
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
        // `env -` is `env -i`.
        if (std.mem.eql(u8, a, "-")) continue;
        // `sudo A=1 -u b x`
        if (w.sets and isAssignment(a)) continue;
        if (std.mem.startsWith(u8, a, "--")) {
            const eq = std.mem.indexOfScalar(u8, a, '=');
            const name = a[0 .. eq orelse a.len];
            // Programs take any beginning of an option that is clear.
            for (w.prints_long) |l| if (name.len > 3 and std.mem.startsWith(u8, l, name)) return .none;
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

/// When word `i` of a `find` starts a command: where that ends, which is a `;`, a `+` after
/// `{}`, or the end.
pub fn findCommandEnd(words: []const []const u8, i: usize) ?usize {
    if (i >= words.len or !isOneOf(&.{ "-exec", "-execdir", "-ok", "-okdir" }, words[i])) return null;
    for (words[i + 1 ..], i + 1..) |w, k| {
        if (std.mem.eql(u8, w, ";") or (std.mem.eql(u8, w, "+") and std.mem.eql(u8, words[k - 1], "{}"))) return k;
    }
    return words.len;
}

/// The commands that `find` starts. The program is the first word.
const Started = struct {
    words: []const []const u8,
    i: usize = 1,

    fn next(s: *Started) ?[]const []const u8 {
        if (s.words.len == 0 or !std.mem.eql(u8, baseName(s.words[0]), "find")) return null;
        while (s.i < s.words.len) {
            s.i += 1;
            const start = s.i;
            s.i = findCommandEnd(s.words, start - 1) orelse continue;
            if (s.i > start) return s.words[start..s.i];
        }
        return null;
    }
};

/// Null when no word has an expansion. A word that is nothing else stays, as an empty one.
fn allWithoutExpansions(arena: std.mem.Allocator, words: []const []const u8) !?[]const []const u8 {
    for (words) |w| {
        if (std.mem.indexOfScalar(u8, w, '$') != null) break;
    } else return null;
    const out = try arena.dupe([]const u8, words);
    for (out) |*w| if (std.mem.indexOfScalar(u8, w.*, '$') != null) {
        w.* = try withoutExpansions(arena, w.*);
    };
    return out;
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
    prints_long: []const []const u8 = &.{},
    /// Options may follow assignments.
    sets: bool = false,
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
    .{
        .name = "sudo",
        .short = "ughpCDRrtTU",
        .long = &.{ "--user", "--group", "--host", "--prompt", "--close-from", "--chdir", "--chroot", "--role", "--type", "--command-timeout", "--other-user" },
        .prints = "el",
        .prints_long = &.{ "--edit", "--list" },
        .sets = true,
    },
    .{ .name = "doas", .short = "uCa" },
    // zsh
    .{ .name = "-" },
    .{ .name = "noglob" },
    .{ .name = "nocorrect" },
    .{ .name = "xargs", .short = "IELnPsdaJRS", .long = &.{ "--max-args", "--max-procs", "--max-chars", "--delimiter", "--arg-file", "--process-slot-var" } },
};

pub const max_plain_bytes = 8192;
const reserved = scan.reserved ++ scan.differing ++ [_][]const u8{"alias"};

/// The simple commands of a line that cx understands completely: short, on one line, joined by
/// `|`, `&&` or `;` only, without groups, variables, globs, assignments, reserved words, or
/// redirections but `2>&1` and `2>/dev/null`. An unquoted `~` becomes `home`. Else null.
pub fn plain(arena: std.mem.Allocator, text: []const u8, home: ?[]const u8) std.mem.Allocator.Error!?[]const Simple {
    if (text.len > max_plain_bytes or !literal(text) or try scan.parts(arena, text) == null) return null;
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
        // Also a quoted one, which would not be the same without its quotes.
        if (c.words.len == 0 or c.assignments.len > 0 or isOneOf(&reserved, c.words[0])) return null;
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
    return showList(a, l.commands, l.parsed);
}

fn showList(a: std.mem.Allocator, list: []const Simple, parsed: bool) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (list) |c| {
        if (c.piped) try out.append(a, '|');
        for (c.words, 0..) |w, i| try out.print(a, "{s}{s}", .{ if (i > 0) "," else "", w });
        for (c.redirects) |r| try out.print(a, "{s}{s}", .{ r.op, r.target });
        try out.append(a, ';');
    }
    if (!parsed) try out.append(a, '?');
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
        .{ "case x in a) rm y;; b | 'c') d; esac", "case,x,in;rm,y;d;" },
        .{ "a |\nb", "a;|b;" },
        .{ "a |& b", "a;|b;" },
        .{ "a | (b && c) ; d", "a;|b;|c;d;" },
        .{ "a | while b; do c; done; d", "a;|b;|c;d;" },
        .{ "a $((1+2)) b", "a,$-,b;" },
        .{ "rm ${d} -rf \"${e:-x y}\"", "rm,$d,-rf,$-x y;" },
        .{ "a $'it\\'s' b", "a,it,s,b;it,s,b;s,b;b;a,its,b;its,b;b;?" },
        .{ "cat <<E\nit's\n", "cat,E,it,s;E,it,s;it,s;s;cat,E,its;E,its;its;?" },
        .{ "echo ';' \\; x", "echo,;,;,x;" },
    }) |c| try std.testing.expectEqualStrings(c[1], try show(a, c[0]));
}

fn showEvery(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    const l = try all(a, text);
    try std.testing.expect(!l.cut);
    return showList(a, l.every, l.parsed);
}

test "ordinary lines are parsed, without false commands" {
    var s = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer s.deinit();
    const a = s.allocator();
    for ([_][2][]const u8{
        .{ "git commit -m \"$(cat <<'EOF'\nfix: don't remove it\n\nIt's `rm -rf` safe (now)\nEOF\n)\"", "git,commit,-m,$-;cat<<EOF;" },
        .{ "git commit -m \"$(cat <<'EOF'\nfix: don't (closes #12)\nEOF\n)\" && git push", "git,commit,-m,$-;git,push;cat<<EOF;" },
        .{ "npm test 2>&1 | tail -20", "npm,test>&1;|tail,-20;" },
        .{ "for f in *.c; do echo \"$f\"; done", "for,f,in,*.c;echo,$-;" },
        .{ "if [ -f a ]; then cat a; else echo no; fi", "[,-f,a,];cat,a;echo,no;" },
        .{ "find . -name \"*.zig\" | xargs grep -n foo", "find,.,-name,*.zig;|xargs,grep,-n,foo;grep,-n,foo;" },
        .{ "PORT=${PORT:-80} node x.js", "node,x.js;" },
        .{ "echo ${f%.c} ${a#*/}", "echo,$-,$-;" },
        .{ "python3 - <<'EOF'\nprint('it')\nx = {1: 'a'}\nEOF", "python3,-<<EOF;" },
        .{ "awk '{print $1}' a | sort | uniq -c", "awk,{print $1},a;|sort;|uniq,-c;" },
        .{ "while read l; do echo $l; done < f", "read,l;echo,$l;<f;" },
        .{ "f() { echo hi; }; f", "echo,hi;f;" },
        .{ "echo $((1+2)) $((x * 2))", "echo,$-,$-;" },
        .{ "x=$(date +%s); echo $x", ";echo,$x;date,+%s;" },
        .{ "cat <<EOF > a\nhi $USER\ncurl x \\\n  -d y\nEOF", "cat<<EOF>a;" },
        .{ "[[ a == b ]] && x", "[[,a,==,b,]];x;" },
        .{ "echo a # it's done", "echo,a;" },
        .{ "make -j$(nproc) CC=\"$CC\"", "make,-j$-,CC=$-;nproc;" },
        .{ "zig build \\\n  test", "zig,build,test;" },
        .{ "case x in a) b;; esac", "case,x,in;b;" },
        .{ "find . -exec grep x {} \\;", "find,.,-exec,grep,x,{},;;grep,x,{};" },
        .{ "find . -name exec", "find,.,-name,exec;" },
        .{ "find a -exec b + {} + -ok c ';' -execdir env d \\; -okdir e", "find,a,-exec,b,+,{},+,-ok,c,;,-execdir,env,d,;,-okdir,e;b,+,{};c;env,d;d;e;" },
        .{ "a | find . -exec find b -exec c {} + \\;", "a;|find,.,-exec,find,b,-exec,c,{},+,;;|find,b,-exec,c,{};|c,{};" },
        .{ "find . -exec; find . -exec \\;", "find,.,-exec;find,.,-exec,;;" },
        .{ "xargs -I{} cp {} d", "xargs,-I{},cp,{},d;cp,{},d;" },
        .{ "git stash show stash@{0}", "git,stash,show,stash@{0};" },
        .{ "time -p make", "time,-p,make;make;" },
        .{ "sh -c 'echo $x'", "sh,-c,echo $x;echo,$x;" },
        .{ "git commit -m \"$(cat <<'E'\nrun bash\nE\n)\"", "git,commit,-m,$-;cat<<E;" },
        .{ "diff <(a) <(b) > c 2>/dev/null &", "diff,$-,$->c>/dev/null;a;b;" },
        .{ "{ a; (b); } | c", "a;b;|c;" },
        .{ "sudo rm x", "sudo,rm,x;rm,x;" },
        .{ "sudo -nu b -g c rm x", "sudo,-nu,b,-g,c,rm,x;rm,x;" },
        .{ "sudo -ub -p '' -C 3 rm x", "sudo,-ub,-p,,-C,3,rm,x;rm,x;" },
        .{ "sudo -h a -D b -R c -r d -t e -T f -U g rm x", "sudo,-h,a,-D,b,-R,c,-r,d,-t,e,-T,f,-U,g,rm,x;rm,x;" },
        .{ "sudo --user b --group=c --chdir d rm x", "sudo,--user,b,--group=c,--chdir,d,rm,x;rm,x;" },
        .{ "sudo --preserve-env=A --login rm x", "sudo,--preserve-env=A,--login,rm,x;rm,x;" },
        .{ "sudo -E A=1 rm x", "sudo,-E,A=1,rm,x;rm,x;" },
        .{ "sudo A=1 -u b rm x", "sudo,A=1,-u,b,rm,x;rm,x;" },
        .{ "sudo -- rm x", "sudo,--,rm,x;rm,x;" },
        .{ "sudo -e f; sudo -ne f; sudo --edit f", "sudo,-e,f;sudo,-ne,f;sudo,--edit,f;" },
        .{ "sudo -l; sudo -l rm x; sudo --list rm x", "sudo,-l;sudo,-l,rm,x;sudo,--list,rm,x;" },
        .{ "sudo; sudo -k; sudo -u b", "sudo;sudo,-k;sudo,-u,b;" },
        .{ "doas -n -u b -C c rm x", "doas,-n,-u,b,-C,c,rm,x;rm,x;" },
        .{ "su; su b; su - b", "su;su,b;su,-,b;" },
        .{ "su -c 'rm x; y'", "su,-c,rm x; y;rm,x;y;" },
        .{ "su b -c 'rm x'", "su,b,-c,rm x;rm,x;" },
        .{ "su - b -c 'rm x'", "su,-,b,-c,rm x;rm,x;" },
        .{ "su -lc 'rm x' b", "su,-lc,rm x,b;rm,x;" },
        .{ "su -s /bin/sh -c'rm x' b", "su,-s,/bin/sh,-crm x,b;rm,x;" },
        .{ "su --shell c --command='rm x'", "su,--shell,c,--command=rm x;rm,x;" },
        .{ "su --command 'rm x' b", "su,--command,rm x,b;rm,x;" },
        .{ "su -c a -c 'rm x'", "su,-c,a,-c,rm x;rm,x;" },
        .{ "sudo su -c 'rm x'", "sudo,su,-c,rm x;su,-c,rm x;rm,x;" },
        .{ "sudo sh -c 'rm x'", "sudo,sh,-c,rm x;sh,-c,rm x;rm,x;" },
        .{ "a | sudo -u b sh", "a;|sudo,-u,b,sh;|sh;" },
        .{ "sudo sh <<E\nrm x\nE", "sudo,sh<<E;sh;rm,x;" },
    }) |c| try std.testing.expectEqualStrings(c[1], try showEvery(a, c[0]));
}

/// Whether `zap`, or `rm` with `-rf`, is among the commands of the line.
fn findsZap(l: Line) bool {
    for (l.every) |c| {
        if (c.words.len == 0) continue;
        const p = baseName(c.words[0]);
        if (std.mem.eql(u8, p, "zap")) return true;
        if (std.mem.eql(u8, p, "rm")) for (c.words[1..]) |w| if (std.mem.startsWith(u8, w, "-rf")) return true;
    }
    return false;
}

test "the commands of a line that shells read differently are found" {
    var s = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer s.deinit();
    const a = s.allocator();
    for ([_][]const u8{
        // Reserved words and wrappers
        "for x do zap -rf y; done",
        "select x do zap -rf y; done",
        "time for x do zap; done",
        "env - zap -rf x",
        "eval -- zap -rf x",
        "env env env env env bash <<E\nzap -rf x\nE",
        "coproc zap",
        "time -p for x do zap -rf y; done",
        "time -- for x do zap -rf y; done",
        "time -p coproc zap -rf y",
        "sh -c '\"$@\"' _ zap -rf y",
        "su b -c '\"$@\"' _ zap -rf y",
        "sudo sudo sudo sudo sudo sudo zap -rf y",
        "xargs sh -c 'a; \"$@\"' _ rm -rf",
        "sh -c '\"$@\"' _ sh <<E\nzap\nE",
        "\\alias g='zap -rf y'\ng",
        "command alias g='zap -rf y'\ng",
        "eval alias g=zap\ng",
        "alias g='a \"'\ng; zap \"",
        "noglob zap",
        "$x - zap",
        "function f { zap; }; f",
        "A=1 case x in x) zap;; esac",
        "\\case x in; zap",
        // Braces
        "rm build/{a,b} -rf",
        "rm -r{f,} x",
        "zap {-rf,y}",
        "{zap,-rf,y}",
        "z{ap,} y",
        "{rm,-rf,x}",
        "r{m,} -rf x",
        "r\"m\" -rf 'x",
        "r\\\nm -rf 'x",
        "${ zap; }",
        "cat <<E\n${ zap; }\nE",
        // `<<` in arithmetic
        "echo $[1<<2]\nzap -rf y\n2]",
        "echo $((1<<2))\nzap -rf y\n2))",
        "for ((i=1<<2;i<5;i++)); do\nzap -rf y\ndone\n2",
        "(( ((1))<<2 ))\nzap -rf y\n2",
        "a[1<<2]=x\nzap -rf y\n2]=x",
        "a[1 + 2]=x zap",
        "a[1]=x zap",
        // Joined lines
        "echo \"$\\\n(zap -rf y)\"",
        "cat <<E\n$\\\n(zap -rf y)\nE",
        "cat <\\\n<E\n'\nE\nzap -rf y\n#'",
        "echo \"$(case\\\n x in x) zap -rf y;; esac)\"",
        "cat <<E\nE\\\n\nzap\nE",
        "cat <<EF\nE\\\nF\nzap\nEF",
        "z\\\nap",
        // `case` and `#`
        "echo \"$(>case)\"; zap -rf y; echo \";esac)\"",
        "echo \"$(case x in a) ;; case) ;; esac)\"; zap -rf y; echo \";esac)\"",
        "echo \"$(coproc case x in x) zap -rf y;; esac; wait)\"",
        "echo \"$(case x in a)\"; zap -rf y; echo \";esac)\"",
        "echo \"$(case x in a) zap;; esac)\"",
        "[[ a == @(#|a) ]]; zap -rf y",
        "((#x)); zap -rf y",
        "echo *(#qN); zap -rf y",
        "echo $(# )\nzap\n)",
        // What else differs
        "a &> f zap",
        "a &>f; zap>g -rf y",
        "a{b,c}; zap>g -rf y",
        "echo $((1<<2)); zap>g -rf y",
        "a=(1 2); zap>g -rf y",
        "a &>f; =zap -rf y",
        "a &!zap",
        ">! f zap",
        "echo $'\\''; zap #'",
        "=zap x",
        "echo \\\r#; zap",
        "cat <<E $(a\nzap)\nE",
        // bash 3.2 ends a substitution at the first `)` of a here-document.
        "echo $(cat <<'E'\n); zap; echo $(a\nE\n)",
        "echo \"$(cat <<'E'\n# (\n )$(zap)\nE\n)\"",
        "echo $(cat <<E\nE)\nzap\nE\n)",
        "echo \"$(cat <<'E'\ndon't\nE\n)\"; echo ')\"; zap #'",
        // Here-documents that a shell runs
        "bash <(cat <<'E'\nzap -rf x\nE\n)",
        "bash <<E\n$(cat <<'F'\nzap -rf x\nF\n)\nE",
        "{ echo $(sh); } <<'E'\nzap -rf y\nE",
        "{ echo `sh`; } <<'E'\nzap -rf y\nE",
        "( echo $(sh) ) <<'E'\nzap -rf y\nE",
        "if echo $(sh); then a; fi <<'E'\nzap -rf y\nE",
        "cat <<'E' > >(sh)\nzap -rf y\nE",
        "tee >(sh) <<'E'\nzap -rf y\nE",
        "sh <<'E' | sh\ncat <<F\nzap -rf y\nF\nE",
        // `<<-` removes tabs, also those that a document in it would keep.
        "sh <<-'E'\ncat <<F\n\tF\nzap -rf y\nF\nE",
        "sh <<-E\ncat <<F\n\tF\nzap -rf y\nF\nE",
        "sh <(cat <<-E\ncat <<F\n\tF\nzap -rf y\nF\nE\n)",
        "eval \"$(cat <<-'E'\ncat <<F\n\tF\nzap -rf y\nF\nE\n)\"",
        "sh <<-E\nz\\\n\tap\nE\nzap",
        "sh <<E\n\\$(zap)\nE",
        "find . -exec sh -c \"$(cat <<'E'\nzap -rf x\nE\n)\" \\;",
        "$(cat <<'E'\nzap -rf x\nE\n)",
        "cat <(cat <<'E'\nzap\nE\n) | sh",
    }) |t| {
        errdefer std.debug.print("hidden: {s}\n", .{t});
        try std.testing.expect(findsZap(try all(a, t)));
    }
    // Not found, but the line does not count as parsed.
    for ([_][]const u8{
        "/bin/z[a]p", // which files there are is not looked at
        "z$'\\x61'p", // escapes of `$'…'` are not read
    }) |t| {
        const l = try all(a, t);
        try std.testing.expect(!l.parsed and !findsZap(l));
    }
    // A command that may be one is a guess.
    for ([_][]const u8{ "sh -c '\"$@\"' _ zap", "env env env env env zap", "command alias g=zap" }) |t|
        try std.testing.expect(!(try all(a, t)).parsed);
}

test "a long line takes little memory, and what is too long is cut" {
    const C = struct { start: []const u8 = "", again: []const u8, end: []const u8 = "", parsed: bool = false };
    for ([_]C{
        .{ .start = "cat <<E\n", .again = "x \\\n", .end = "y\nE", .parsed = true },
        .{ .start = "cat <<E\n", .again = "x\\\n", .end = "y\nE", .parsed = true },
        .{ .start = "cat <<-E\n", .again = "\t\\\n", .end = "y\nE", .parsed = true },
        .{ .again = "(" },
        .{ .again = "( " },
        .{ .again = "$((" },
        .{ .again = "$(" },
        .{ .again = "((1))<<2 " },
        .{ .again = "{a," },
        .{ .start = "'", .again = "a;" },
        .{ .again = "a $(b '(' <<'E'\n(\nE\n);" },
    }) |c| {
        var s = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer s.deinit();
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(std.testing.allocator);
        try text.appendSlice(std.testing.allocator, c.start);
        while (text.items.len < 64 << 10) try text.appendSlice(std.testing.allocator, c.again);
        try text.appendSlice(std.testing.allocator, c.end);
        const l = try all(s.allocator(), text.items);
        errdefer std.debug.print("{s}{s}… {d} bytes\n", .{ c.start, c.again, s.queryCapacity() });
        try std.testing.expectEqual(c.parsed, l.parsed);
        try std.testing.expect(s.queryCapacity() < 64 << 20);
        try std.testing.expect(l.every.len <= 2 * max_commands);
    }
    var s = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer s.deinit();
    const a = s.allocator();
    const many = try a.alloc(u8, 18000);
    for (many, 0..) |*c, i| c.* = if (i % 2 == 0) 'a' else ';';
    const cut = try all(a, many);
    try std.testing.expect(cut.cut and !cut.parsed);
    const few = try all(a, many[0..200]);
    try std.testing.expect(!few.cut and few.parsed and few.every.len == 100);
    const long = try a.alloc(u8, max_bytes + 1);
    @memset(long, 'x');
    try std.testing.expect((try all(a, long)).cut and !(try all(a, long[1..])).cut);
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
    for ([_][]const u8{ "", "a &", "a || b", "a |& b", "(a)", "{ a; }", "a $x", "a \"$x\"", "a `b`", "a > x", "a 2>x", "a 1>&2", "a >&2", "a *.c", "a ?", "a [b]", "a {b,c}", "A=1 b", "a ~root", "a =ls", "a #b", "a\nb", "a \\\nb", "if a; then b; fi", "! a", "time a", "a ;; b", "a; ", "a 'b", "a <x", "[[ a ]]", "a\rb", "'if' a", "\\alias a", "noglob a", "2>&1 \\case a", "a &!b" }) |t| {
        if (try plain(a, t, "/h") != null) {
            std.debug.print("plain: {s}\n", .{t});
            return error.TestFailed;
        }
    }
    try std.testing.expectEqualStrings("/h/x", (try plain(a, "cat ~/x", "/h")).?[0].words[1]);
    try std.testing.expectEqualStrings("~/x", (try plain(a, "cat '~/x'", "/h")).?[0].words[1]);
}
