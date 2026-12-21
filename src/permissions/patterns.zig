//! What rules and approvals match. An answer is `maybe` when cx cannot tell.
const std = @import("std");
const command = @import("command.zig");
const danger = @import("danger.zig");
const lex = @import("command_lex.zig");
const types = @import("types.zig");
const globs = @import("globs.zig");
const fold = @import("../shared/shared.zig").fold;
const wildmatch = @import("../shared/shared.zig").wildmatch;
const Target = types.Target;

pub const Match = enum { no, maybe, yes };

pub const Places = struct {
    /// The project's root as given, and with symlinks resolved.
    root: []const u8,
    real_root: []const u8,
    home: ?[]const u8,
    real_home: ?[]const u8 = null,
    /// Where it really is could not be found out: `real_root` or `real_home` is only as given.
    root_unknown: bool = false,
    home_unknown: bool = false,
    /// Real paths of the folders of the skills that were found (M2c R32): what is in them is read
    /// without asking.
    skill_roots: []const []const u8 = &.{},
};

/// Fewer than the steps after which `wildmatch` gives up and says that nothing matches.
const max_work = 19_000;

pub fn rule(r_: types.Rule, t: Target, at: Places) Match {
    if (t.subject == .other and t.danger != null) return ofUnknown(r_);
    const reads = if (t.subject == .command) ofReads(r_, t.subject.command, at) else .no;
    if (reads == .yes) return .yes;
    const m = ofSubject(r_, t, at);
    return if (m == .no) reads else m;
}

/// For a call of which cx cannot tell what it touches.
fn ofUnknown(r: types.Rule) Match {
    if (r.action == .allow) return .no;
    const everything = r.tool == .any and !r.unclear and (r.pattern == null or onlyStar(r.pattern.?));
    return if (everything) .yes else .maybe;
}

/// Whether a command that reads a file can match `r`, too.
pub fn aboutReading(r: types.Rule) bool {
    return r.action != .allow and (r.tool == .read or r.tool == .any);
}

fn ofReads(r: types.Rule, c: Target.Command, at: Places) Match {
    if (!aboutReading(r)) return .no;
    var found: Match = if (c.reads_cut) .maybe else .no;
    if (r.unclear) return if (c.reads.len > 0) .maybe else found;
    for (c.reads) |x| switch (ofRead(r, x, at)) {
        .yes => if (x.guessed) {
            found = .maybe;
        } else return .yes,
        .maybe => found = .maybe,
        .no => {},
    };
    return found;
}

fn ofRead(r: types.Rule, x: Target.Read, at: Places) Match {
    const pattern = r.pattern orelse return .yes;
    const m = ofPath(r, x.path, at);
    if (m != .no) return m;
    const tail = x.tail orelse return .no;
    if (tailMayMatch(pattern, x, tail, at)) return .maybe;
    // C1 R16: the real spelling of an absolute pattern, too (never for an allow).
    if (r.action != .allow) if (r.real_pattern) |real| if (tailMayMatch(real, x, tail, at)) return .maybe;
    return .no;
}

/// Whether a path below `x`'s folder that fits `tail` may match `pattern`.
fn tailMayMatch(pattern: []const u8, x: Target.Read, tail: []const u8, at: Places) bool {
    const home = std.mem.startsWith(u8, pattern, "~/");
    const whole = pattern[0] == '/';
    const body = std.mem.trim(u8, if (home) pattern[2..] else pattern, "/");
    const bases = [_]?[]const u8{ if (whole) "/" else if (home) at.home else at.root, if (whole) null else if (home) at.real_home else at.real_root };
    const folders = [_][]const u8{ x.path.given, x.path.real };
    for (bases, 0..) |b, i| for (folders, 0..) |folder, k| {
        const base = b orelse continue;
        if (i == 1 and bases[0] != null and std.mem.eql(u8, base, bases[0].?)) continue;
        if (k == 1 and std.mem.eql(u8, folder, folders[0])) continue;
        if (globs.mayMatch(.{ .folder = folder, .tail = tail, .lists = x.lists }, .{
            .base = base,
            .body = body,
            .anchored = whole or home or std.mem.indexOfScalar(u8, body, '/') != null,
            .only_folders = pattern[pattern.len - 1] == '/',
        })) return true;
    };
    return false;
}

fn ofSubject(r_: types.Rule, t: Target, at: Places) Match {
    var r = r_;
    const for_it = switch (r.tool) {
        .any => true,
        .read => t.subject == .read,
        .edit => t.subject == .edit,
        .shell => t.subject == .command,
        .web => t.subject == .web,
        .mcp => t.subject == .mcp,
    };
    if (!for_it) return .no;
    if (r.unclear) return .maybe;
    // `*` for every tool is everything, also sites and paths outside the project.
    if (r.tool == .any and r.action != .allow and r.pattern != null and onlyStar(r.pattern.?)) r.pattern = null;
    return switch (t.subject) {
        .other => if (r.pattern == null) .yes else .no,
        .read, .edit => |p| ofPath(r, p, at),
        .command => |c| ofCommand(r, c),
        .web => |site_| if (r.pattern) |p| ofSite(p, site_, t.text, r.action == .allow) else .yes,
        .mcp => |name| ofMcp(r, name),
    };
}

/// M3a R24: a rule of tool `*` covers MCP calls only without a pattern (a lone `*` of a
/// non-allow is gone by now); one of tool `mcp` by a glob over the offered name.
fn ofMcp(r: types.Rule, name: []const u8) Match {
    const pattern = r.pattern orelse return .yes;
    if (r.tool == .any) return .no;
    var work: u64 = 0;
    const m = wildmatch.matchCounted(pattern, name, .{}, &work, max_work) orelse return if (r.action == .allow) .no else .maybe;
    return yes(m);
}

fn yes(b: bool) Match {
    return if (b) .yes else .no;
}

// ---------------------------------------------------------------- paths

fn ofPath(r: types.Rule, p: Target.Path, at: Places) Match {
    const allow = r.action == .allow;
    if (allow and p.guarded and (r.pattern == null or hasGlob(r.pattern.?))) return .no;
    const pattern = r.pattern orelse return .yes;
    // C1 R16: a deny or ask matches by either form of the pattern, for the given and for the
    // real path. An allow matches only as written: a repository symlink must not widen it.
    const second = if (allow) null else r.real_pattern;
    const a = either(onePath(pattern, p.given, at, p, allow), if (second) |s| onePath(s, p.given, at, p, allow) else .no);
    const b = either(onePath(pattern, p.real, at, p, allow), if (second) |s| onePath(s, p.real, at, p, allow) else .no);
    if (allow) return yes(a == .yes and b == .yes);
    if (a == .yes or b == .yes) return .yes;
    if (a == .maybe or b == .maybe) return .maybe;
    // The real path may be in the folder that the pattern is about.
    const unknown = if (pattern[0] == '/') false else if (std.mem.startsWith(u8, pattern, "~/")) at.home_unknown else at.root_unknown;
    return if (unknown) .maybe else .no;
}

/// The stronger answer: yes over maybe over no.
fn either(x: Match, y: Match) Match {
    if (x == .yes or y == .yes) return .yes;
    if (x == .maybe or y == .maybe) return .maybe;
    return .no;
}

/// Whether `pattern` can be compared with what `tool` touches.
pub fn valid(tool: types.Tool, pattern: []const u8) bool {
    return problem(tool, pattern) == null;
}

/// Why `pattern` cannot be compared with what `tool` touches, to follow the word "pattern".
pub fn problem(tool: types.Tool, pattern: []const u8) ?[]const u8 {
    if (pattern.len > types.max_pattern_bytes) return std.fmt.comptimePrint("is longer than {d} bytes", .{types.max_pattern_bytes});
    if (pattern.len == 0) return "is empty";
    return switch (tool) {
        .read, .edit => pathProblem(pattern),
        .shell => wordsProblem(pattern),
        .web => siteProblem(pattern),
        .mcp => globProblem(pattern),
        .any => pathProblem(pattern) orelse wordsProblem(pattern),
    };
}

/// A glob over an offered name: no NUL, and no `\` at the end, where it would escape nothing.
fn globProblem(pattern: []const u8) ?[]const u8 {
    if (std.mem.indexOfScalar(u8, pattern, 0) != null) return "has a NUL byte";
    if (pattern[pattern.len - 1] == '\\') return "may not end with \\";
    return null;
}

/// As in `.gitignore`, without `!`, and either relative, absolute or with `~/` at its start.
fn pathProblem(pattern: []const u8) ?[]const u8 {
    if (pattern[0] == '!') return "may not start with !";
    if (pattern[pattern.len - 1] == '\\') return "may not end with \\";
    if (std.mem.indexOfScalar(u8, pattern, 0) != null) return "has a NUL byte";
    if (pattern[0] == '~' and !std.mem.startsWith(u8, pattern, "~/")) return "is a path, where a ~ at the start needs a / after it";
    const body = if (pattern[0] == '/') pattern[1..] else pattern;
    const inner = if (std.mem.endsWith(u8, body, "/")) body[0 .. body.len - 1] else body;
    // These would never match, as paths do not have them.
    var parts = std.mem.splitScalar(u8, inner, '/');
    while (parts.next()) |p| {
        if (p.len == 0) return "is a path, and a path may not have empty parts";
        if (command.isOneOf(&.{ ".", ".." }, p)) return "is a path, and a path may not have . or .. as a part, such as ./ or ../";
    }
    return null;
}

/// A host, with or without a port, or `*.` and a domain.
fn siteProblem(pattern: []const u8) ?[]const u8 {
    if (std.mem.indexOf(u8, pattern, "://") != null) return "is a site, which is a host without https://";
    const host = if (std.mem.startsWith(u8, pattern, "*.")) pattern[2..] else pattern;
    for (host) |c| switch (c) {
        '/', '?', '#' => return "is a site, which is a host without a path",
        '*' => return "may have a * only at the start of a site, as in *.example.com",
        0...0x20, 0x7f, '@' => return "is a site, which has no spaces, control characters or @",
        else => {},
    };
    if (host.len == 0 or host[0] == '.' or host[host.len - 1] == '.' or std.mem.indexOf(u8, host, "..") != null) return "is a site, whose host has an empty part";
    return null;
}

fn hasGlob(pattern: []const u8) bool {
    return std.mem.indexOfAny(u8, pattern, "*?[\\") != null;
}

fn onePath(pattern: []const u8, path: []const u8, at: Places, p: Target.Path, allow: bool) Match {
    if (pattern[0] == '/') return glob(pattern, path, true, p, allow);
    if (std.mem.startsWith(u8, pattern, "~/")) {
        const home = at.home orelse return .maybe;
        const rel = below(path, home) orelse below(path, at.real_home orelse home) orelse return .no;
        if (pattern.len == 2) return yes(!(allow and p.guarded));
        return glob(pattern[1..], rel, true, p, allow);
    }
    const rel = below(path, at.real_root) orelse below(path, at.root) orelse return .no;
    const body = std.mem.trimEnd(u8, pattern, "/");
    const anchored = std.mem.indexOfScalar(u8, body, '/') != null;
    return glob(pattern, if (anchored) rel[@min(1, rel.len)..] else rel, anchored, p, allow);
}

/// `path` from the slash after `folder` on; empty for the folder itself (`shared.paths.under`).
pub const below = @import("../shared/shared.zig").paths.under;

/// As in `.gitignore`: what matches a folder matches all that is in it, a pattern without a
/// slash matches a name at any depth, and one with a slash at its end only folders.
fn glob(pattern_: []const u8, path: []const u8, anchored: bool, p: Target.Path, allow: bool) Match {
    const only_folders = pattern_.len > 1 and pattern_[pattern_.len - 1] == '/';
    const pattern = if (only_folders) std.mem.trimEnd(u8, pattern_, "/") else pattern_;
    var work: u64 = 0;
    var end: usize = 0;
    while (end < path.len) {
        end = std.mem.indexOfScalarPos(u8, path, end + 1, '/') orelse path.len;
        // Whether the last part is a folder is not known for one that does not exist.
        if (end == path.len and only_folders and !p.folder and allow) return .no;
        const part = path[0..end];
        const text = if (anchored) part else command.baseName(part);
        if (!(wildmatch.matchCounted(pattern, text, .{ .pathname = true }, &work, max_work) orelse return .maybe)) continue;
        // `allow edit src` does not name `src/.git`, and `config` not `.git/config`.
        const unnamed = guarded(path[end..]) or (!anchored and guarded(part[0 .. part.len - text.len]));
        if (!(allow and p.guarded and unnamed)) return .yes;
    }
    return .no;
}

/// The settings of git and cx, whose change could start programs or lift questions: `.git` and
/// `.cx` with all that is in them, and `cx.jsonc`, in any folder.
pub fn guarded(path: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |p| {
        for ([_][]const u8{ ".git", ".cx", "cx.jsonc" }) |name| if (fold.eql(p, name)) return true;
    }
    return false;
}

// ---------------------------------------------------------------- commands

fn ofCommand(r: types.Rule, c: Target.Command) Match {
    if (r.action == .allow) {
        const words = understood(c) orelse return .no;
        return yes(r.pattern == null or wordsMatch(r.pattern.?, words));
    }
    const pattern = r.pattern orelse return .yes;
    // Also `> x`, which has no words.
    if (onlyStar(pattern)) return .yes;
    var found: Match = .no;
    for (c.all) |x| if (x.words.len > 0 and !x.guessed) {
        if (wordsMatch(pattern, x.words) or namedMatches(pattern, x.words)) return .yes;
        // What is expanded may also be something.
        if (x.bare) |w| if (bareMatches(pattern, w)) {
            found = .maybe;
        };
    };
    if (c.parsed) return found;
    // The rest are guesses.
    return if (r.action == .ask) .yes else .maybe;
}

/// The words of the line when it is one command that cx understands completely. `plain` alone
/// does not say so: `eval \\` is plain, but what `eval` runs is not parsed.
fn understood(c: Target.Command) ?[]const []const u8 {
    return if (c.parsed) c.plain else null;
}

/// Without the folder of the program and the options between git and its subcommand.
fn namedMatches(pattern: []const u8, words: []const []const u8) bool {
    const name = command.baseName(words[0]);
    const args = if (std.mem.eql(u8, name, "git")) danger.gitSubcommand(words[1..]) else words[1..];
    var it: Words = .{ .text = pattern };
    const first = it.next() orelse return false;
    return first.is(name) and it.rest(args);
}

fn onlyStar(pattern: []const u8) bool {
    var it: Words = .{ .text = pattern };
    const first = it.next() orelse return false;
    return first.only_star and it.atEnd();
}

fn wordsMatch(pattern: []const u8, words: []const []const u8) bool {
    var it: Words = .{ .text = pattern };
    return it.rest(words);
}

/// `words`: a command's `bare`, whose empty words may be there or not.
fn bareMatches(pattern: []const u8, words: []const []const u8) bool {
    var whole: Words = .{ .text = pattern, .skips_empty = true };
    if (whole.rest(words)) return true;
    const name = command.baseName(words[0]);
    var it: Words = .{ .text = pattern, .skips_empty = true };
    const first = it.next() orelse return false;
    if (!first.is(name)) return false;
    if (!std.mem.eql(u8, name, "git")) return it.rest(words[1..]);
    // In `git -C $x d push` the value of `-C` is `$x`, or `d` when `$x` is nothing.
    for ([_]bool{ false, true }) |gone| {
        var rest = it;
        if (rest.rest(bareSubcommand(words[1..], gone))) return true;
    }
    return false;
}

/// As `danger.gitSubcommand`, with empty words between the options. `gone`: an empty word is not
/// the value of an option.
fn bareSubcommand(args: []const []const u8, gone: bool) []const []const u8 {
    var i: usize = 0;
    while (i < args.len and (args[i].len == 0 or (args[i].len > 1 and args[i][0] == '-'))) : (i += 1) {
        if (!danger.gitOptionTakesWord(args[i])) continue;
        i += 1;
        while (gone and i < args.len and args[i].len == 0) i += 1;
    }
    return args[@min(i, args.len)..];
}

/// Whether `text` can be read as the words of a rule.
pub fn validWords(text: []const u8) bool {
    return wordsProblem(text) == null;
}

fn wordsProblem(text: []const u8) ?[]const u8 {
    var it: Words = .{ .text = text };
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    return it.broken orelse if (n == 0) "has no words" else null;
}

pub const Glued = struct {
    /// The pattern with a word of its own for the `*`.
    apart: []const u8,
    /// The pattern is one word, or a `/` is in the last one.
    path_like: bool,
};

/// Null, unless the last word of `pattern` ends with a `*` that is glued to it, such as
/// `git push*`, and so is only that character.
pub fn starApart(a: std.mem.Allocator, pattern: []const u8) error{OutOfMemory}!?Glued {
    var it: Words = .{ .text = pattern };
    var last: Words.Word = .{ .raw = "", .only_star = false };
    var end: usize = 0;
    var n: usize = 0;
    while (it.next()) |w| : (n += 1) {
        last = w;
        end = it.at;
    }
    if (last.only_star or it.broken != null) return null;
    var word = std.mem.trimEnd(u8, last.raw, "*");
    const escaped = (word.len - std.mem.trimEnd(u8, word, "\\").len) % 2 == 1;
    if (escaped and word.len < last.raw.len) word = last.raw[0 .. word.len + 1];
    if (word.len == last.raw.len) return null;
    const before = pattern[0 .. end - last.raw.len];
    const path_like = n == 1 or std.mem.indexOfScalar(u8, last.raw, '/') != null;
    if (word.len == 0) return .{ .apart = try std.mem.concat(a, u8, &.{ before, "*" }), .path_like = path_like };
    // `npm run test:*` is how other agents write `npm run test *`.
    if (word.len > 1 and word[word.len - 1] == ':' and word[word.len - 2] != '\\') word.len -= 1;
    return .{ .apart = try std.mem.concat(a, u8, &.{ before, word, " *" }), .path_like = path_like };
}

/// The words of a pattern, with quotes as in a shell.
const Words = struct {
    text: []const u8,
    at: usize = 0,
    /// What is wrong with the text, as `problem` says it.
    broken: ?[]const u8 = null,
    /// `rest` passes over empty words that the pattern does not have.
    skips_empty: bool = false,

    const Word = struct {
        raw: []const u8,
        only_star: bool,

        fn is(w: Word, text: []const u8) bool {
            var i: usize = 0;
            var quote: u8 = 0;
            var k: usize = 0;
            while (k < w.raw.len) : (k += 1) {
                var c = w.raw[k];
                if (quote == 0 and (c == '\'' or c == '"')) {
                    quote = c;
                    continue;
                }
                if (quote != 0 and c == quote) {
                    quote = 0;
                    continue;
                }
                if (c == '\\' and quote != '\'' and k + 1 < w.raw.len) {
                    const next_ = w.raw[k + 1];
                    if (quote == 0 or std.mem.indexOfScalar(u8, "$`\"\\", next_) != null) {
                        k += 1;
                        c = next_;
                    }
                }
                if (i == text.len or text[i] != c) return false;
                i += 1;
            }
            return i == text.len;
        }
    };

    fn next(it: *Words) ?Word {
        while (it.at < it.text.len and lex.is_whitespace(it.text[it.at])) it.at += 1;
        if (it.at == it.text.len) return null;
        const from = it.at;
        var quote: u8 = 0;
        while (it.at < it.text.len) : (it.at += 1) {
            const c = it.text[it.at];
            if (c == '\\' and quote != '\'') {
                if (it.at + 1 == it.text.len) it.broken = "may not end with \\" else it.at += 1;
            } else if (quote != 0) {
                if (c == quote) quote = 0;
            } else if (c == '\'' or c == '"') {
                quote = c;
            } else if (lex.is_whitespace(c)) break;
        }
        if (quote != 0) it.broken = "has a quote that is not closed";
        const raw = it.text[from..it.at];
        return .{ .raw = raw, .only_star = std.mem.eql(u8, raw, "*") };
    }

    fn rest(it: *Words, words: []const []const u8) bool {
        for (words) |w| {
            const before = it.at;
            const may_skip = it.skips_empty and w.len == 0;
            const p = it.next() orelse if (may_skip) continue else return false;
            if (p.only_star and it.atEnd()) return true;
            if (p.is(w)) continue;
            if (!may_skip) return false;
            it.at = before;
        }
        const p = it.next() orelse return true;
        return p.only_star and it.atEnd();
    }

    fn atEnd(it: *const Words) bool {
        for (it.text[it.at..]) |c| if (!lex.is_whitespace(c)) return false;
        return true;
    }
};

// ---------------------------------------------------------------- sites

/// `pattern`: a site, or `*.` and a domain, which stands for the domain and all below it.
/// Without a port, "deny" and "ask" are for every port, and "allow" for the one that is usual
/// for the scheme of `url`.
fn ofSite(pattern: []const u8, site_: []const u8, url: []const u8, allow: bool) Match {
    const below_too = std.mem.startsWith(u8, pattern, "*.");
    const want: Site = .of(if (below_too) pattern[2..] else pattern);
    const got: Site = .of(site_);
    if (site_.len == 0 or !std.ascii.endsWithIgnoreCase(got.host, want.host)) return .no;
    const before = got.host[0 .. got.host.len - want.host.len];
    if (before.len > 0 and !(below_too and before[before.len - 1] == '.')) return .no;
    const port = want.port orelse return yes(!allow or got.port == null);
    const plain = std.ascii.startsWithIgnoreCase(url, "http:");
    if (std.mem.eql(u8, port, got.port orelse if (plain) "80" else "443")) return .yes;
    // `web_fetch` follows a redirect to https on the same host.
    return if (!allow and plain and got.port == null and std.mem.eql(u8, port, "443")) .maybe else .no;
}

const Site = struct {
    /// An IPv6 address without its brackets.
    host: []const u8,
    port: ?[]const u8 = null,

    fn of(text: []const u8) Site {
        const colon = std.mem.lastIndexOfScalar(u8, text, ':') orelse return .{ .host = text };
        if (text[0] == '[') {
            if (text[text.len - 1] == ']') return .{ .host = text[1 .. text.len - 1] };
            if (text[colon - 1] == ']') return .{ .host = text[1 .. colon - 1], .port = text[colon + 1 ..] };
        }
        // More than one: an IPv6 address.
        if (std.mem.indexOfScalar(u8, text, ':') != colon) return .{ .host = text };
        return .{ .host = text[0..colon], .port = text[colon + 1 ..] };
    }
};

// ---------------------------------------------------------------- approvals

pub fn approval(a: types.Approval, t: Target) bool {
    return switch (a) {
        .edits => t.subject == .edit and t.subject.edit.inside and !t.subject.edit.guarded,
        .folder => |f| switch (t.subject) {
            .read => |p| !f.edit and below(p.real, f.path) != null,
            .edit => |p| f.edit and !p.inside and !p.guarded and below(p.real, f.path) != null,
            else => false,
        },
        .site => |s| t.subject == .web and std.mem.eql(u8, s, t.subject.web),
        .tool => |n| t.subject == .mcp and std.mem.eql(u8, n, t.subject.mcp),
        .command => |c| t.subject == .command and ofApproval(c, t.subject.command),
    };
}

fn ofApproval(a: types.Approval.Command, c: Target.Command) bool {
    const words = understood(c) orelse return false;
    if (words.len < a.words.len or (!a.start and words.len != a.words.len)) return false;
    for (a.words, words[0..a.words.len]) |x, w| if (!std.mem.eql(u8, x, w)) return false;
    if (!a.start) return true;
    const f = form(words);
    return f.start and (!f.files or c.operands_inside);
}

pub const Form = struct {
    /// How many words an approval remembers.
    words: usize,
    /// Any arguments may follow.
    start: bool = false,
    /// The operands are files, which have to be in the project.
    files: bool = false,
};

const subcommands = [_]struct { programs: []const []const u8, names: []const []const u8 }{
    .{ .programs = &.{"git"}, .names = &.{ "add", "commit", "push", "pull", "fetch", "status", "log", "diff", "show", "branch", "checkout", "switch", "merge", "stash", "tag", "restore", "rev-parse" } },
    .{ .programs = &.{ "npm", "pnpm", "yarn", "bun" }, .names = &.{ "install", "ci", "add", "remove", "test", "run" } },
    .{ .programs = &.{"cargo"}, .names = &.{ "build", "test", "check", "clippy", "fmt", "doc", "bench", "run" } },
    .{ .programs = &.{"go"}, .names = &.{ "build", "test", "vet", "fmt", "mod" } },
    .{ .programs = &.{"zig"}, .names = &.{ "build", "fmt" } },
    .{ .programs = &.{"uv"}, .names = &.{ "sync", "add", "remove", "lock" } },
    .{ .programs = &.{"pip"}, .names = &.{ "install", "list", "show" } },
    .{ .programs = &.{"dotnet"}, .names = &.{ "build", "test", "restore" } },
    .{ .programs = &.{"swift"}, .names = &.{ "build", "test" } },
    .{ .programs = &.{"gh"}, .names = &.{ "pr", "issue", "run", "repo" } },
};
const any_word = [_][]const u8{ "task", "make", "just", "gradle" };
const alone = [_][]const u8{ "pytest", "jest", "vitest", "tsc", "eslint", "prettier", "ruff", "mypy", "rustfmt", "gofmt" };
const on_files = [_][]const u8{ "ls", "cat", "head", "tail", "wc", "file", "stat", "grep", "du", "df", "mkdir", "touch" };

/// What an approval of the plain command `words` remembers.
pub fn form(words: []const []const u8) Form {
    const exact: Form = .{ .words = words.len };
    const p = words[0];
    if (command.isOneOf(&alone, p)) return .{ .words = 1, .start = true };
    if (command.isOneOf(&on_files, p)) return .{ .words = 1, .start = true, .files = true };
    var n: usize = 1;
    while (n < words.len and n < 3 and subcommandWord(words[n])) n += 1;
    if (n < 2) return exact;
    const start: Form = .{ .words = n, .start = true };
    if (command.isOneOf(&any_word, p)) return start;
    for (subcommands) |s| if (command.isOneOf(s.programs, p)) {
        if (!command.isOneOf(s.names, words[1])) return exact;
        const needs_third = std.mem.eql(u8, p, "gh") or (std.mem.eql(u8, words[1], "run") and !std.mem.eql(u8, p, "cargo"));
        return if (needs_third and n < 3) exact else start;
    };
    return exact;
}

fn subcommandWord(w: []const u8) bool {
    if (w.len == 0 or !std.ascii.isAlphabetic(w[0])) return false;
    for (w) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-_:", c) == null) return false;
    return true;
}

test "C1 R16: a rule's second form matches the real spelling of its folder" {
    const at: Places = .{ .root = "/p", .real_root = "/p", .home = "/h" };
    const edit = struct {
        fn of(given: []const u8, real: []const u8) Target {
            return .{ .text = given, .subject = .{ .edit = .{ .given = given, .real = real, .inside = false } } };
        }
    }.of;
    const expectEqual = std.testing.expectEqual;
    for ([_]types.Decision{ .deny, .ask }) |action| {
        const r: types.Rule = .{ .tool = .edit, .pattern = "/l/x", .real_pattern = "/r/x", .action = action };
        try expectEqual(Match.yes, rule(r, edit("/r/x", "/r/x"), at));
        try expectEqual(Match.yes, rule(r, edit("/l/x", "/r/x"), at));
        try expectEqual(Match.no, rule(r, edit("/r/y", "/r/y"), at));
        // One form only: the real spelling is not covered.
        try expectEqual(Match.no, rule(.{ .tool = .edit, .pattern = "/l/x", .action = action }, edit("/r/x", "/r/x"), at));
    }
    // An allow matches only as written, even with a second form set: both the given and the
    // real path must fit it, and a repository symlink cannot widen it.
    const allow: types.Rule = .{ .tool = .edit, .pattern = "/l/*", .real_pattern = "/r/*", .action = .allow };
    try expectEqual(Match.no, rule(allow, edit("/r/y", "/r/y"), at));
    try expectEqual(Match.no, rule(allow, edit("/l/y", "/r/y"), at));
    try expectEqual(Match.no, rule(allow, edit("/q/y", "/r/y"), at));
    try expectEqual(Match.yes, rule(allow, edit("/l/y", "/l/y"), at));
    try expectEqual(Match.no, rule(.{ .tool = .edit, .pattern = "/l/*", .action = .allow }, edit("/l/y", "/r/y"), at));
    // A command's read with a glob tail (`cat /r/*`) meets the second form too.
    const read: Target.Read = .{ .path = .{ .given = "/r", .real = "/r", .inside = false }, .tail = "*" };
    try expectEqual(Match.maybe, ofRead(.{ .tool = .read, .pattern = "/l/x", .real_pattern = "/r/x", .action = .deny }, read, at));
    try expectEqual(Match.no, ofRead(.{ .tool = .read, .pattern = "/l/x", .action = .deny }, read, at));
}
