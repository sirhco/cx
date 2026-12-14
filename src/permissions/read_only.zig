//! Commands that only read: known programs with known options, spelled as in the tables. What
//! the table does not have is not read-only. The caller checks the files that `judge` names.
const std = @import("std");
const command = @import("command.zig");
const isOneOf = command.isOneOf;

pub const max_commands = 8;

pub const Path = struct {
    text: []const u8,
    folder_allowed: bool = false,
};

pub const Facts = struct {
    /// Must be in the project, not secret, and no folder unless that is allowed.
    paths: []const Path,
    /// Must not be found in the project.
    programs: []const []const u8,
    /// One of them is git: the repository has to be checked too.
    git: bool,
};

const Program = struct {
    name: []const u8,
    /// Short options without a value; they can be bundled.
    flags: []const u8 = "",
    /// Short options whose value is the next word.
    values: []const u8 = "",
    long: []const []const u8 = &.{},
    /// `-5`.
    number: bool = false,
    operands: enum { paths, text, none, pattern } = .paths,
    folders: bool = false,
};

pub const programs = [_]Program{
    .{ .name = "ls", .flags = "aAlh1trSFGRdinps", .folders = true },
    .{ .name = "pwd", .flags = "LP", .operands = .none },
    .{ .name = "cat", .flags = "nbstevAET" },
    .{ .name = "head", .flags = "qv", .values = "nc", .number = true },
    .{ .name = "tail", .flags = "qvr", .values = "nc", .number = true },
    .{ .name = "wc", .flags = "lwcmL" },
    .{ .name = "file", .flags = "bhiI", .long = &.{"--mime-type"}, .folders = true },
    .{ .name = "stat", .flags = "xL", .folders = true },
    .{ .name = "which", .flags = "a", .operands = .text },
    .{ .name = "echo", .flags = "ne", .operands = .text },
    .{ .name = "uname", .flags = "asmrnpv", .operands = .none },
    .{ .name = "basename", .operands = .text },
    .{ .name = "dirname", .operands = .text },
    .{ .name = "true", .operands = .none },
    .{ .name = "grep", .flags = "nivclLwxoqshHEFG", .values = "ABCme", .operands = .pattern },
};

/// Null when one of the commands may do more than read.
pub fn judge(arena: std.mem.Allocator, commands: []const command.Simple) std.mem.Allocator.Error!?Facts {
    if (commands.len == 0 or commands.len > max_commands) return null;
    var paths: std.ArrayList(Path) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    var git = false;
    for (commands) |c| {
        const name = c.words[0];
        try names.append(arena, name);
        if (std.mem.eql(u8, name, "git")) {
            if (!try readsGit(arena, c.words[1..], &paths)) return null;
            git = true;
            continue;
        }
        const p = for (programs) |p| {
            if (std.mem.eql(u8, p.name, name)) break p;
        } else return null;
        if (!try readsWith(arena, p, c.words[1..], &paths)) return null;
    }
    return .{ .paths = paths.items, .programs = names.items, .git = git };
}

fn readsWith(arena: std.mem.Allocator, p: Program, args: []const []const u8, paths: *std.ArrayList(Path)) !bool {
    // `grep` reads its first operand as the pattern only without `-e` anywhere.
    var pattern_due = p.operands == .pattern;
    if (pattern_due) for (args) |a| if (a.len > 1 and a[0] == '-' and a[1] != '-' and std.mem.indexOfScalar(u8, a, 'e') != null) {
        pattern_due = false;
    };
    var options = true;
    // Some systems read no options after the first operand: then they are files.
    var operands = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (options and operands and a.len > 1 and a[0] == '-' and (p.operands == .paths or p.operands == .pattern)) {
            try paths.append(arena, .{ .text = a, .folder_allowed = p.folders });
            const takes_next = a.len == 2 and std.mem.indexOfScalar(u8, p.values, a[1]) != null;
            if (takes_next and i + 1 < args.len) try paths.append(arena, .{ .text = args[i + 1], .folder_allowed = p.folders });
        }
        if (options and a.len > 1 and a[0] == '-') {
            if (std.mem.eql(u8, a, "--")) {
                options = false;
            } else if (a[1] == '-') {
                if (!isOneOf(p.long, a)) return false;
            } else if (p.number and isNumber(a[1..])) {
                // the number of lines
            } else if (a.len == 2 and std.mem.indexOfScalar(u8, p.values, a[1]) != null) {
                i += 1;
                if (i == args.len) return false;
                if (a[1] != 'e' and !isNumber(args[i])) return false;
            } else if (std.mem.indexOfNone(u8, a[1..], p.flags) != null) return false;
            continue;
        }
        if (a.len == 0) return false;
        operands = true;
        if (pattern_due) {
            pattern_due = false;
            continue;
        }
        switch (p.operands) {
            .text => {},
            .none => return false,
            // A lone `-` is the input only for these on all systems.
            .paths, .pattern => if (!std.mem.eql(u8, a, "-") or !isOneOf(&.{ "cat", "grep" }, p.name)) try paths.append(arena, .{ .text = a, .folder_allowed = p.folders }),
        }
    }
    return true;
}

fn isNumber(s: []const u8) bool {
    if (s.len == 0 or s.len > 9) return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

// ---------------------------------------------------------------- git

const status_options = [_][]const u8{ "-s", "--short", "-b", "--branch", "--long", "--porcelain", "--porcelain=v1", "--porcelain=v2", "-u", "-uno", "-unormal", "-uall", "--ignored", "--show-stash", "-z" };
const diff_options = [_][]const u8{ "-p", "-u", "--patch", "-s", "--no-patch", "--stat", "--shortstat", "--numstat", "--name-only", "--name-status", "--summary", "-w", "-b", "--word-diff", "--color", "--no-color", "-M", "-C", "--no-ext-diff", "--no-textconv", "-z", "-R" };
const diff_only = [_][]const u8{ "--cached", "--staged", "--merge-base" };
const show_options = [_][]const u8{ "--oneline", "--graph", "--decorate", "--no-decorate", "--abbrev-commit" };
const log_options = [_][]const u8{ "--all", "--branches", "--tags", "--remotes", "-i", "--merges", "--no-merges", "--first-parent", "--reverse", "--follow" };
const rev_parse_options = [_][]const u8{ "--abbrev-ref", "--short", "--verify", "-q", "--show-toplevel", "--show-prefix", "--git-dir", "--git-common-dir", "--is-inside-work-tree" };
const branch_options = [_][]const u8{ "-a", "-r", "-v", "-vv", "--list", "--show-current", "--no-color" };

/// An operand may be a revision, but when a file has that name, it counts.
fn readsGit(arena: std.mem.Allocator, args: []const []const u8, paths: *std.ArrayList(Path)) !bool {
    if (args.len == 0) return false;
    const sub = args[0];
    const known = isOneOf(&.{ "status", "diff", "show", "log", "rev-parse", "branch" }, sub);
    if (!known) return false;
    const is_log = std.mem.eql(u8, sub, "log");
    const is_branch = std.mem.eql(u8, sub, "branch");
    var options = true;
    var lists = false;
    var operands: usize = 0;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (options and std.mem.eql(u8, a, "--")) {
            options = false;
        } else if (options and a.len > 0 and a[0] == '-') {
            if (is_log and std.mem.eql(u8, a, "-n")) {
                i += 1;
                if (i == args.len or !isNumber(args[i])) return false;
            } else if (!gitOption(sub, a)) return false;
            if (std.mem.eql(u8, a, "--list")) lists = true;
        } else {
            if (!plainOperand(a)) return false;
            operands += 1;
            try paths.append(arena, .{ .text = a, .folder_allowed = true });
        }
    }
    return !is_branch or operands == 0 or lists;
}

fn gitOption(sub: []const u8, a: []const u8) bool {
    const is = std.mem.eql;
    if (is(u8, sub, "status")) return isOneOf(&status_options, a);
    if (is(u8, sub, "branch")) return isOneOf(&branch_options, a);
    if (is(u8, sub, "rev-parse")) return isOneOf(&rev_parse_options, a) or number(a, "--short=");
    if (isOneOf(&diff_options, a) or number(a, "-U") or number(a, "--unified=") or value(a, "--diff-filter=") != null) return true;
    if (is(u8, sub, "diff")) return isOneOf(&diff_only, a);
    if (isOneOf(&show_options, a) or value(a, "--date=") != null) return true;
    for ([_][]const u8{ "--format=", "--pretty=" }) |o| if (value(a, o)) |f| return plainFormat(f);
    if (!is(u8, sub, "log")) return false;
    if (isOneOf(&log_options, a) or number(a, "-") or number(a, "--max-count=") or number(a, "--skip=")) return true;
    for ([_][]const u8{ "--since=", "--until=", "--author=", "--grep=", "-S", "-G" }) |o| if (value(a, o) != null) return true;
    return false;
}

fn value(a: []const u8, option: []const u8) ?[]const u8 {
    return if (a.len > option.len and std.mem.startsWith(u8, a, option)) a[option.len..] else null;
}

fn number(a: []const u8, option: []const u8) bool {
    return isNumber(value(a, option) orelse return false);
}

/// git's own names. Another one, or the start of one, can be a `pretty.<name>` of the user's
/// settings, which may check signatures.
const formats = [_][]const u8{ "oneline", "short", "medium", "full", "fuller", "reference", "email", "mboxrd", "raw" };

fn plainFormat(f: []const u8) bool {
    return isOneOf(&formats, f) or (std.mem.indexOfScalar(u8, f, '%') != null and !checksSignatures(f));
}

/// `%G?` and its like start gpg.
fn checksSignatures(format: []const u8) bool {
    var rest = format;
    while (std.mem.indexOfScalar(u8, rest, '%')) |i| {
        rest = rest[i + 1 ..];
        if (rest.len > 0 and rest[0] == '%') {
            rest = rest[1..];
            continue;
        }
        const at: usize = if (rest.len > 0 and std.mem.indexOfScalar(u8, "+- ", rest[0]) != null) 1 else 0;
        if (rest.len > at and rest[at] == 'G') return true;
    }
    return false;
}

/// A revision, a range, or a path that stays in the project by its text.
fn plainOperand(a: []const u8) bool {
    if (a.len == 0 or std.mem.indexOfScalar(u8, "/~:", a[0]) != null) return false;
    var parts = std.mem.splitAny(u8, a, "/:");
    while (parts.next()) |p| if (std.mem.eql(u8, p, "..")) return false;
    return true;
}

fn facts(a: std.mem.Allocator, text: []const u8) !?Facts {
    return judge(a, try command.plain(a, text, "/h") orelse return null);
}

test "R12, R13: what is read-only" {
    var s = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer s.deinit();
    const a = s.allocator();
    for (reading) |t| if (try facts(a, t) == null) {
        std.debug.print("should be read-only: {s}\n", .{t});
        return error.TestFailed;
    };
    for (other) |t| if (try facts(a, t) != null) {
        std.debug.print("should not be read-only: {s}\n", .{t});
        return error.TestFailed;
    };
    // The paths are for the caller to check.
    const f = (try facts(a, "grep -n x a.c -- -b && ls ~/s && cat - d")).?;
    for ([_][]const u8{ "a.c", "--", "-b", "/h/s", "d" }, f.paths) |want, p| try std.testing.expectEqualStrings(want, p.text);
    try std.testing.expect(f.paths[3].folder_allowed and !f.paths[0].folder_allowed and !f.git);
    const input = (try facts(a, "cat - && grep x - && head - && wc -l - && ls -")).?;
    try std.testing.expectEqual(3, input.paths.len);
    for (input.paths) |p| try std.testing.expectEqualStrings("-", p.text);
    const after = (try facts(a, "head a.c -n 5 && git diff HEAD lnk/x")).?;
    for ([_][]const u8{ "a.c", "-n", "5", "HEAD", "lnk/x" }, after.paths) |want, p| try std.testing.expectEqualStrings(want, p.text);
    const g = (try facts(a, "grep /etc/passwd -e root")).?;
    try std.testing.expectEqualStrings("/etc/passwd", g.paths[0].text);
    try std.testing.expect((try facts(a, "git status && ls")).?.git);
}

pub const reading = [_][]const u8{
    "ls",                     "ls -la src && pwd",            "ls -1 -t",                      "pwd",                              "pwd -P",
    "cat a.c",                "cat -n a.c b.c",               "cat a.c | head -n 5",           "cat -- -n",                        "head -5 a.c",
    "head -n 5 -q a.c",       "tail -n 20 a.c",               "tail -c 9 a.c",                 "wc -l a.c",                        "file a.c",
    "file --mime-type a.c",   "stat a.c",                     "which zig",                     "which -a zig",                     "echo hello",
    "echo -n 'a b'",          "echo '$HOME'",                 "uname -a",                      "uname -sm",                        "basename a/b .c",
    "dirname a/b",            "true",                         "grep 'foo$' a.c",               "grep -in x a.c",                   "grep -A 3 x a.c",
    "grep -e a -e b a.c",     "grep -E 'a|b' a.c",            "cat a.c 2>/dev/null",           "cat a.c 2>&1 | wc -l",             "ls; pwd",
    "git status",             "git status -s -b",             "git status --porcelain=v2",     "git diff",                         "git diff --cached --stat",
    "git diff HEAD~1 -- a.c", "git diff a..b",                "git diff a...b",                "git diff -U5",                     "git show",
    "git show HEAD:a.c",      "git show --format=%H",         "git log --format=oneline",      "git log --pretty=short",           "git log --pretty=medium",
    "git log --pretty=full",  "git log --pretty=fuller",      "git log --pretty=reference",    "git log --pretty=email",           "git log --pretty=mboxrd",
    "git show --pretty=raw",  "git log '--format=format:%h'", "git show '--format=%%G'",       "git log",                          "git log --oneline -n 5",
    "git log -5",             "git log --max-count=3 a.c",    "git log -Sfoo",                 "git log --author=x --since=1.day", "git log '--pretty=%h %s'",
    "git rev-parse HEAD",     "git rev-parse --short=7 HEAD", "git rev-parse --show-toplevel", "git branch",                       "git branch -vv",
    "git branch --list 'a'",  "git branch --show-current",    "git status | head -n 3",        "git log --all --graph --decorate",
};

pub const other = [_][]const u8{
    "",                                   "rm x",                               "ls > x",                         "ls *.c",                   "echo $HOME",                    "echo \"$(id)\"",
    "tail -f x",                          "tail -F x",                          "grep -r x .",                    "grep -f p a",              "grep --file=p a",               "file -C",
    "file -f x",                          "file -m x a",                        "wc --files0-from=x",             "/bin/ls",                  "./ls",                          "ls --color",
    "ls -Z",                              "cat < x",                            "cat a &",                        "cat a || b",               "A=1 ls",                        "head -n",
    "head -n x a",                        "head -n5x a",                        "sort a",                         "find . -delete",           "sed -i x a",                    "awk x",
    "env",                                "xargs ls",                           "ls | xargs rm",                  "ls && rm x",               "pwd x",                         "uname x",
    "true x",                             "echo a > b",                         "echo a 2>b",                     "cat ~root/x",              "date",                          "tee x",
    "ls; ls; ls; ls; ls; ls; ls; ls; ls", "python x",                           "zig build",                      "cat ''",                   "git",                           "git push",
    "git commit -m x",                    "git -C d status",                    "git -c a=b status",              "git --no-pager log",       "git status -x",                 "git diff --output=x",
    "git diff --ext-diff",                "git diff --textconv",                "git diff --no-index a b",        "git diff /etc/passwd",     "git diff ../x",                 "git diff a/../../x",
    "git diff ~/x",                       "git diff :x",                        "git log --format=%GK",           "git log '--format=%+G?'",  "git log '--format=%-GS'",       "git log '--pretty=% G?'",
    "git log --show-signature",           "git log --format=mine",              "git log --pretty=mine",          "git show --format=m",      "git show --pretty=format:x",    "git log --format=onelin",
    "git log --format=Oneline",           "git log '--format=format:%G?'",      "git log '--format=tformat:%G?'", "git log '--format=%+%G?'", "git log --pretty",              "git log --format=",
    "git branch --format=x",              "git branch '--format=%(signature)'", "git branch --sort=signature",    "git log --output=x",       "git log -n",                    "git log -O x",
    "git branch x",                       "git branch -d x",                    "git branch -D x",                "git branch -m a b",        "git branch --edit-description", "git show --output=x",
    "git rev-parse --parseopt",           "git rev-parse --git-path x",         "git stash",                      "git fetch",                "git checkout x",                "git config a b",
    "git grep -O x",                      "git blame a",                        "git archive x",                  "git diff --cached=x",      "git status --cached",           "git rev-parse --short=x",
    "git show a:../x",                    "git bisect",                         "git branch x -- --list",         "git branch -- x --list",
};
