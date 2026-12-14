//! The files that a command line reads, as far as cx can tell: for rules about reading (R21).
//! Those of programs of the table in `read_only.zig`, without git, and what any program gets as
//! its input.
const std = @import("std");
const permissions = @import("../permissions/permissions.zig");
const targets_mod = @import("targets.zig");
const state_guard = @import("state_guard.zig");
const command = permissions.command;
const read_only = permissions.read_only;
const Collector = targets_mod.Collector;
const Target = permissions.Target;

/// Most files of a line that the rules are compared with. With more, each rule may match.
const max_reads = 1024;
/// Most folders that a relative name is looked for in.
const max_folders = 8;

pub const Reads = struct {
    c: *Collector,
    list: std.ArrayList(Target.Read) = .empty,
    /// There is more than `list` has.
    cut: bool,
    /// It is not known where one of `list` leads, so each rule may match.
    unresolved: bool = false,
    seen: std.StringHashMapUnmanaged(void) = .empty,
    /// Where the command runs that is looked at, and where an earlier one did.
    folders: std.ArrayList([]const u8) = .empty,
    past: std.ArrayList([]const u8) = .empty,
    /// `folders` has one, and it is that.
    sure: bool = true,
};

/// Where a word comes from.
const How = struct {
    /// A `*` or `$` in it is only that character.
    exact: bool,
    guessed: bool,
    /// As in `Target.Read`.
    lists: bool = false,
};

/// `plain`: the commands of `line` when cx understands the line completely.
pub fn collect(c: *Collector, text: []const u8, line: command.Line, plain: ?[]const command.Simple) !Reads {
    const a = c.ctx.arena;
    var out: Reads = .{ .c = c, .cut = line.cut };
    try out.folders.append(a, c.at.root);
    try out.past.append(a, c.at.root);
    const in_order = line.parsed and oneAfterTheOther(text);
    const exact = plain != null and plain.?.len == line.commands.len;
    var next: usize = 0;
    for (line.every) |x| {
        // Not one that is behind another, as in `sh -c`.
        const own = next < line.commands.len and x.words.ptr == line.commands[next].words.ptr and x.words.len == line.commands[next].words.len;
        const s = if (own and exact) plain.?[next] else x;
        if (own) next += 1;
        const how: How = .{ .exact = own and exact, .guessed = x.guessed };
        for (s.redirects) |r| if (command.isOneOf(&.{ "<", "<>" }, r.op)) try file(&out, r.target, how);
        if (s.words.len == 0) continue;
        if (command.isOneOf(&.{ "cd", "pushd", "popd" }, s.words[0])) {
            // In a pipe it changes the folder of nothing else, or it does.
            const in_pipe = x.piped or (next < line.commands.len and line.commands[next].piped);
            try enter(&out, s.words, how, own and in_order and !in_pipe);
        } else try program(&out, s.words, how);
    }
    if (!line.parsed) try withBraces(&out, text);
    return out;
}

/// Whether each command of `text` runs after the one before it in the same shell. In doubt not.
fn oneAfterTheOther(text: []const u8) bool {
    if (std.mem.indexOfAny(u8, text, "(`{") != null or std.mem.indexOf(u8, text, "||") != null) return false;
    for (text, 0..) |b, i| {
        if (b != '&') continue;
        const before = if (i > 0) text[i - 1] else ' ';
        const after = if (i + 1 < text.len) text[i + 1] else ' ';
        if (before != '&' and after != '&' and before != '>' and before != '<' and after != '>') return false;
    }
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n;&|");
    while (it.next()) |w| if (command.isOneOf(&.{ "if", "then", "else", "elif", "fi", "for", "while", "until", "do", "done", "case", "esac", "select", "function", "!" }, w)) return false;
    return true;
}

/// A `cd`. When it may not have run, or cx cannot tell where it leads, the folders before it count,
/// too.
fn enter(out: *Reads, words: []const []const u8, how: How, sure: bool) !void {
    const c = out.c;
    const a = c.ctx.arena;
    var args = words[1..];
    while (args.len > 0 and args[0].len > 1 and args[0][0] == '-') args = args[1..];
    // A guess has the words of other commands, too.
    const to: ?[]const u8 = if (std.mem.eql(u8, words[0], "popd") or (args.len > 1 and !how.guessed)) null else if (args.len == 0) c.at.home else if (std.mem.eql(u8, args[0], "-")) null else switch (try meaning(c, args[0], how.exact)) {
        .path => |p| p,
        else => null,
    };
    const from = try a.dupe([]const u8, if (to == null) out.past.items else out.folders.items);
    var there = to != null;
    var now: std.ArrayList([]const u8) = .empty;
    if (to) |t| for (from) |f| {
        // The shell takes a `..` out by its text.
        const folder = try std.fs.path.resolvePosix(a, &.{ f, t });
        if (folder.len > std.Io.Dir.max_path_bytes or std.mem.indexOfScalar(u8, folder, 0) != null) {
            out.unresolved = true;
            there = false;
            continue;
        }
        const st = std.Io.Dir.cwd().statFile(c.ctx.io, folder, .{}) catch |e| failed: {
            try state_guard.passOn(e);
            break :failed null;
        };
        if (st == null or st.?.kind != .directory) there = false;
        try add(out, &now, folder);
        try add(out, &out.past, folder);
    };
    if (!sure or !there) {
        out.sure = false;
        for (from) |f| try add(out, &now, f);
    }
    out.folders = now;
}

fn add(out: *Reads, list: *std.ArrayList([]const u8), folder: []const u8) !void {
    for (list.items) |x| if (std.mem.eql(u8, x, folder)) return;
    if (list.items.len == max_folders) {
        out.cut = true;
        return;
    }
    try list.append(out.c.ctx.arena, folder);
}

fn program(out: *Reads, words_: []const []const u8, how_: How) !void {
    const a = out.c.ctx.arena;
    // `/bin/cat` reads the same files.
    const words = try a.dupe([]const u8, words_);
    words[0] = command.baseName(words[0]);
    const p = for (read_only.programs) |p| {
        if (std.mem.eql(u8, p.name, words[0])) break p;
    } else return;
    const grep = if (p.operands == .pattern) try targets_mod.grepFiles(a, words) else null;
    var how = how_;
    how.lists = if (grep) |g| g.recursive else std.mem.eql(u8, p.name, "ls");
    // Where no `cd` came before, the current folder is the project.
    const moved = out.folders.items.len != 1 or !std.mem.eql(u8, out.folders.items[0], out.c.at.root);
    if (how.lists and moved and (if (grep) |g| g.no_operand else onlyOptions(words))) try file(out, ".", how);
    if (try read_only.judge(a, &.{.{ .words = words }})) |f| {
        for (f.paths) |x| try file(out, x.text, how);
    } else if (grep) |g| {
        for (g.files) |w| try file(out, w, how);
    } else if (p.operands == .paths) {
        // An option that the table does not have: in doubt each word is a file.
        var i: usize = 1;
        while (i < words.len) : (i += 1) {
            const w = words[i];
            if (std.mem.startsWith(u8, w, "--")) {
                if (std.mem.indexOfScalar(u8, w, '=')) |eq| try file(out, w[eq + 1 ..], how);
            } else if (w.len > 1 and w[0] == '-') {
                // `-n 5`, `-qn "$n"`.
                if (std.mem.indexOfScalar(u8, p.values, w[w.len - 1]) != null) i += 1;
            } else try file(out, w, how);
        }
    }
}

/// Whether `ls` gets no file.
fn onlyOptions(words: []const []const u8) bool {
    for (words[1..], 1..) |w, i| {
        if (std.mem.eql(u8, w, "--")) return i + 1 == words.len;
        if (w.len < 2 or w[0] != '-') return false;
    }
    return true;
}

/// What the shell makes of a word.
const Meaning = union(enum) {
    path: []const u8,
    glob: struct { folder: []const u8, tail: []const u8 },
    /// Something in this folder.
    in: []const u8,
    /// Anything.
    unknown,
};

fn meaning(c: *Collector, text: []const u8, exact: bool) !Meaning {
    if (exact or text.len == 0) return .{ .path = text };
    var name = text;
    if (name[0] == '~') {
        if (name.len > 1 and name[1] != '/') return .unknown;
        name = try std.mem.concat(c.ctx.arena, u8, &.{ c.at.home orelse return .unknown, name[1..] });
    }
    // What comes after is not known; what is before it is a folder up to the last `/`.
    if (std.mem.indexOfAny(u8, name, "$`")) |at| {
        name = name[0 .. (std.mem.lastIndexOfScalar(u8, name[0..at], '/') orelse return .unknown) + 1];
        if (std.mem.indexOfAny(u8, name, "*?[") == null) return .{ .in = name };
    }
    const at = std.mem.indexOfAny(u8, name, "*?[") orelse return .{ .path = name };
    const cut = if (std.mem.lastIndexOfScalar(u8, name[0..at], '/')) |slash| slash + 1 else 0;
    return .{ .glob = .{ .folder = name[0..cut], .tail = name[cut..] } };
}

fn file(out: *Reads, text: []const u8, how: How) !void {
    const c = out.c;
    const a = c.ctx.arena;
    if (text.len == 0) return;
    const m = try meaning(c, text, how.exact);
    const name = switch (m) {
        .path, .in => |x| x,
        .glob => |g| g.folder,
        .unknown => return,
    };
    // Not a path that the system would open.
    if (name.len > std.Io.Dir.max_path_bytes or std.mem.indexOfScalar(u8, name, 0) != null) return;
    const tail: ?[]const u8 = if (m == .glob) m.glob.tail else null;
    for (out.folders.items) |folder| {
        const full = if ((name.len > 0 and name[0] == '/') or std.mem.eql(u8, folder, c.at.root)) name else try std.fs.path.join(a, &.{ folder, name });
        // The program is in that folder and opens the shorter `name`.
        if (full.len > std.Io.Dir.max_path_bytes) {
            out.unresolved = true;
            continue;
        }
        const guessed = how.guessed or !out.sure;
        const key = try std.mem.concat(a, u8, &.{ if (guessed) "g" else "s", if (how.lists) "l" else "n", full, "\x00", tail orelse "", if (m == .path) "p" else "f" });
        if ((try out.seen.getOrPut(a, key)).found_existing) continue;
        if (out.cut) return;
        if (out.list.items.len == max_reads) {
            out.cut = true;
            return;
        }
        const abs = try c.absolute(full);
        const opened = try c.openedBy(if (full.len == 0) "." else full);
        const real = if (opened) |o| try state_guard.realPath(a, c.ctx.io, o) else null;
        if (real == null) out.unresolved = true;
        var kind: ?std.Io.File.Kind = null;
        const in = try c.examine(if (full.len == 0) "." else full, &kind);
        try out.list.append(a, .{
            .path = .{ .given = abs, .real = real orelse abs, .inside = in, .folder = m != .path or kind == .directory },
            .tail = tail,
            .lists = how.lists,
            .guessed = guessed,
        });
    }
}

// ---------------------------------------------------------------- braces

/// Words with braces of a line that could not be parsed: its guesses do not have them.
fn withBraces(out: *Reads, text: []const u8) !void {
    const a = out.c.ctx.arena;
    var reads = false;
    var lists = false;
    var at: usize = 0;
    while (at < text.len) {
        const end = std.mem.indexOfAnyPos(u8, text, at, " \t\r\n;|&()<>") orelse text.len;
        const piece = text[at..end];
        if (piece.len > 0) {
            var bare: std.ArrayList(u8) = .empty;
            for (piece) |b| if (std.mem.indexOfScalar(u8, "'\"\\", b) == null) try bare.append(a, b);
            const name = command.baseName(bare.items);
            for (read_only.programs) |p| {
                if ((p.operands == .paths or p.operands == .pattern) and std.mem.eql(u8, p.name, name)) reads = true;
                // Whether this `grep` searches through folders is not known.
                if (reads and command.isOneOf(&.{ "ls", "grep" }, name)) lists = true;
            }
            if (reads and std.mem.indexOfScalar(u8, bare.items, '{') != null) for (try alternatives(out, bare.items)) |w| try file(out, w, .{ .exact = false, .guessed = true, .lists = lists });
        }
        if (end < text.len and std.mem.indexOfScalar(u8, ";|&()", text[end]) != null) {
            reads = false;
            lists = false;
        }
        at = end + 1;
    }
}

/// `g{en,x}/b` is `gen/b` and `gx/b`. Of `{1..3}` only a `*` is made.
fn alternatives(out: *Reads, word: []const u8) ![]const []const u8 {
    const a = out.c.ctx.arena;
    var list: std.ArrayList([]const u8) = .empty;
    try list.append(a, word);
    var i: usize = 0;
    while (i < list.items.len) {
        const w = list.items[i];
        const open = std.mem.indexOfScalar(u8, w, '{') orelse {
            i += 1;
            continue;
        };
        var depth: usize = 0;
        var from = open + 1;
        var parts: std.ArrayList([]const u8) = .empty;
        const close = for (w[open..], open..) |b, k| switch (b) {
            '{' => depth += 1,
            ',', '}' => {
                if (depth == 1) {
                    try parts.append(a, w[from..k]);
                    from = k + 1;
                }
                if (b == '}') depth -= 1;
                if (depth == 0) break k;
            },
            else => {},
        } else {
            i += 1;
            continue;
        };
        if (parts.items.len == 1) parts.items[0] = "*";
        if (list.items.len + parts.items.len > 256) {
            out.cut = true;
            break;
        }
        _ = list.swapRemove(i);
        for (parts.items) |p| try list.append(a, try std.mem.concat(a, u8, &.{ w[0..open], p, w[close + 1 ..] }));
    }
    return list.items;
}

// ---------------------------------------------------------------- tests

const decide = permissions.decide;
const Fixture = targets_mod.Fixture;

test "R21: rules for reading hold for cat and the like in every mode" {
    const f = try Fixture.init();
    defer f.deinit();
    const a = f.t.ctx.arena;
    for ([_][]const u8{ "gen/b.txt", "a", "d/x", ".env", "src/Up.txt" }) |p| try f.t.writeProjectFile(p, "");
    try f.t.tmp.dir.createDirPath(std.testing.io, "user/x");
    try f.t.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "user/x/y", .data = "" });
    try f.link("gen/b.txt", "repo/lnk");
    try f.link("../gen", "repo/d/up");
    const modes = [_]permissions.Mode{ .ask, .accept_edits, .auto, .full_access };
    const C = struct { []const u8, []const []const u8 };
    for ([_]C{
        .{ ".env", &.{ "cat .env", "cat a .env", "cat a && cat .env", "grep x .env", "tail -f .env", "/bin/cat .env" } },
        .{ "~/x/", &.{ "cat ~/x/y", "ls ~/x", "cat ../user/x/y" } },
        .{ "gen/", &.{
            "cat gen/b.txt",            "cat lnk",               "cat d/up/../gen/b.txt", "head -n1 gen/b.txt",         "cat a gen/b.txt",      "cat a && cat gen/b.txt",                        "cat a | grep x gen/b.txt",
            "cat gen/new",              "ls gen",                "cat gen",               "grep -r x gen",              "grep -rf a gen",       "grep -f gen/b.txt a",                           "grep --file=gen/b.txt a",
            "grep --color x gen/b.txt", "grep -r x a gen/b.txt", "wc --files gen/b.txt",  "wc --files0-from=gen/b.txt", "stat -f %z gen/b.txt", "ls; ls; ls; ls; ls; ls; ls; ls; cat gen/b.txt",
        } },
    }) |c| for (c[1]) |t| {
        const targets = try f.line(t);
        for ([_]permissions.RuleTool{ .read, .any }) |of| for ([_]permissions.Decision{ .deny, .ask }) |action| for (modes) |mode| {
            errdefer std.debug.print("{s}: {t} {t} {t}\n", .{ t, of, action, mode });
            const rules: []const permissions.Rule = &.{.{ .tool = of, .pattern = c[0], .action = action }};
            for ([_]decide.Policy{ .{ .mode = mode, .user_rules = rules, .places = f.at }, .{ .mode = mode, .project_rules = rules, .places = f.at } }) |p| try std.testing.expectEqual(action, decide.decide(p, targets).decision);
        };
    };
    // What is no file, and programs that cx does not know to read.
    const deny: []const permissions.Rule = &.{.{ .tool = .read, .pattern = "gen", .action = .deny }};
    for ([_][]const u8{ "cat a", "echo gen", "grep gen a", "grep -r gen src", "grep --color -e gen a", "basename gen", "python gen/b.txt", "cp gen/b.txt x" }) |t| {
        errdefer std.debug.print("{s}\n", .{t});
        try std.testing.expectEqual(.allow, decide.decide(.{ .mode = .full_access, .user_rules = deny, .places = f.at }, try f.line(t)).decision);
    }
    // An approval comes after the user's rules, and before the project's (R6).
    const cat: permissions.Approval = .{ .command = .{ .words = &.{"cat"}, .start = true } };
    const ask: []const permissions.Rule = &.{.{ .tool = .read, .pattern = "gen/", .action = .ask }};
    const b = try f.line("cat gen/b.txt");
    try std.testing.expectEqual(.allow, decide.decide(.{ .user_rules = ask, .session_approvals = &.{cat}, .places = f.at }, b).decision);
    try std.testing.expectEqual(.ask, decide.decide(.{ .project_rules = ask, .session_approvals = &.{cat}, .places = f.at }, b).decision);
    // To allow reading allows no command, and to allow the command needs nothing else.
    const out = try f.line("cat ~/x/y");
    for ([_]permissions.RuleTool{ .read, .shell }) |of| {
        const p: decide.Policy = .{ .user_rules = &.{.{ .tool = of, .pattern = if (of == .read) "~/x/" else "cat *", .action = .allow }}, .places = f.at };
        try std.testing.expectEqual(if (of == .read) permissions.Decision.ask else .allow, decide.decide(p, out).decision);
    }
    const folder: permissions.Approval = .{ .folder = .{ .path = try std.fs.path.join(a, &.{ f.t.base, "user/x" }), .edit = false } };
    try std.testing.expectEqual(.ask, decide.decide(.{ .session_approvals = &.{folder}, .places = f.at }, out).decision);
    // Without a rule nothing is different.
    for ([_]struct { []const u8, bool, bool }{ .{ "cat a", true, true }, .{ "cat gen/new", true, true }, .{ "cat -", true, true }, .{ "cat ~/x/y", false, false }, .{ "cat a && cat gen/b.txt", true, false } }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        const targets = try f.line(c[0]);
        try std.testing.expectEqual(@as(usize, 1), targets.len);
        try std.testing.expectEqual(c[1], decide.decide(.{ .mode = .auto, .places = f.at }, targets).decision == .allow);
        try std.testing.expectEqual(.allow, decide.decide(.{ .mode = .full_access, .places = f.at }, targets).decision);
        const p: decide.Policy = .{ .places = f.at };
        const o = try permissions.suggest.offers(a, p, targets, decide.decide(p, targets));
        if (c[2]) try std.testing.expect(o.session.?.eql(cat) and o.project.?.eql(cat)) else try std.testing.expectEqual(permissions.suggest.Offers{}, o);
    }
    // Both spellings of what is read.
    const up = (try f.shell("cat d/up/../src/Up.txt")).subject.command.reads[0].path;
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ f.t.root, "d/src/Up.txt" }), up.given);
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ f.t.root, "src/Up.txt" }), up.real);
}

test "R21: rules for reading see every command of a line" {
    const f = try Fixture.init();
    defer f.deinit();
    const a = f.t.ctx.arena;
    for ([_][]const u8{ "gen/b.txt", "a", "other/x", "x.py", "src/a" }) |p| try f.t.writeProjectFile(p, "");
    const modes = [_]permissions.Mode{ .auto, .full_access };
    try f.t.tmp.dir.createDirPath(std.testing.io, "user/x");
    // Null: not different from what is decided without the rule.
    const C = struct { []const u8, ?permissions.Decision, []const []const u8 };
    const cases = [_]C{
        .{
            "gen/", .deny,
            &.{
                "cat gen/b.txt || true",                  "cat gen/b.txt > x",                   "cat gen/b.txt &",         "cat < gen/b.txt",                "python x.py < gen/b.txt",  "python x.py 0<> gen/b.txt",      "cat gen/*",                  "cat gen/$x",            "cat ./gen/b*",
                "X=1 cat gen/b.txt",                      "(cat gen/b.txt)",                     "sudo cat gen/b.txt",      "sh -c 'cat gen/b.txt'",          "sh -c 'cat gen/*'",        "find . -exec cat gen/b.txt \\;", "echo $(cat gen/b.txt)",      "< gen/b.txt",           "cat $x gen/b.txt",
                "while true; do cat a; done < gen/b.txt", "$x | /bin/cat gen/b.txt",             "grep $x gen/b.txt",       "cat gen/*/$x",                   "head -n \"$n\" gen/b.txt",
                // A `cd` before it.
                "cd gen && cat b.txt",            "cd src && cat ../gen/b.txt", "cd gen; cat b.txt > x", "cd ./gen && cat *",
                "cd src && cd ../gen && cat b.txt",       "cd src && cat a && cat ../gen/b.txt", "cat gen/b.txt && cd src", "cd -- gen && grep x b.txt",      "cd gen && ls",             "cd gen && ls -la",               "cd gen && ls --",            "cd gen && ls -I b",     "cd gen && grep -r --include b x",
                "cd gen && grep -r x",                    "cd gen && grep -rf ../a",             "cd gen && grep -R -e x",  "cd src && cd ../gen; ls | head", "cd gen && /bin/ls",
            },
        },
        .{ "gen/", .ask, &.{
            "ls *",                     "cat a *; ls *",        "grep -r x *",              "sh -c 'ls *'",                "ls -d {*,x}",                 "ls .{/*,x}",                "grep -r x {a,*}",                          "cat **",                "cd src && ls ../*",
            "cd gen && ls || true",     "sh -c 'cd gen && ls'", "cd $x; cd gen; ls",        "cat ../*/gen/b.txt",          "cat $'gen/b.txt'",            "cat \"gen/b.txt",           "cat g{en,x}/b.txt",                        "cat {gen/b.txt,a}",     "cat {x,g{en,a}}/b.txt",
            "cat g*/b.txt",             "cat g*/$x",            "cat other/g*/$x",          "ls */b.txt",                  "cd gen && cat b.txt || true", "cd nowhere; cat gen/b.txt", "cd src && cd - && cat gen/b.txt && cat a", "(cd gen && cat b.txt)", "if true; then cd gen; fi; cat b.txt",
            "cd $x; cd gen; cat b.txt", "cd gen | cat b.txt",   "echo | cd gen; cat b.txt", "sh -c 'cd gen && cat b.txt'", "(cd src); cat gen/b.txt",     "true || cd gen; cat b.txt",
        } },
        .{ "gen/", null, &.{
            "echo gen/b.txt",        "cat a || true",      "cat other/*",               "cat *",                            "cat ./*",                               "cat .{/*,x}",           "ls a; cat .{/*,x}",          "sh -c 'cat *'",                  "grep foo *",                               "wc -l *",             "head -20 *",                      "stat *",             "file *",              "cd src && cat ../*",
            "cd src && ls",          "cd gen && cat",      "cd gen && ls --color ../a", "cd gen && grep -r --color x ../a", "cd gen && grep x",                      "cd gen && cd .. && ls", "cd gen && grep -r x ../src", "cd gen && grep -rf ../a ../src", "ls",                                       "grep -r x",           "git commit -m \"cat gen/b.txt\"", "cat a > gen/b.txt",  "cat <<< gen/b.txt",   "cat <&3",
            "echo *",                "grep 'gen/*' a",     "cat '*'",                   "cat 'x$y'",                        "python gen/b.txt",                      "cat a # gen/b.txt",     "grep $x a",                  "cat /nowhere/*",                 "cat $x/b",                                 "cat *.txt",           "cat $x",                          "cat < $x",           "cat ~root/x",         "cat `echo gen`/b.txt",
            "find . -exec cat {} +", "cat $x/gen/b.txt",   "ls *.zig",                  "grep -c x *.log",                  "for f in *.zig; do wc -l \"$f\"; done", "wc -l $(git ls-files)", "cat a | head -n \"$n\"",     "cat x{en,y}/b.txt",              "while read l; do cat \"$l\"; done < list", "cd src && cat b.txt", "cd src && cat *.c",               "cd gen && cat ../a", "cd gen && ls ../src", "cd gen && cd .. && cat a",
            "(cd src && cat a)",     "cd $x && cat b.txt", "head -n gen a",             "tail -qn gen a -f",
        } },
        .{ ".env", .ask, &.{ "cat .e*", "cat other/.e*", "cat .??*", "cat .{env,x}", "cd src; cat $x ../.e*" } },
        .{ ".env", null, &.{
            "ls *", "cat *", "cat other/*", "ls *.zig", "grep -c x *.log", "for f in *.zig; do wc -l \"$f\"; done", "wc -l $(git ls-files)", "cat a | head -n \"$n\"", "cat \"$f\"", "cat $d/b", "cat ?env", "wc -l src/**/*.zig",
        } },
        .{ "*.key", .ask, &.{ "cat *", "cat other/*" } },
        .{ "*.key", null, &.{ "cat *.c", "cat $x" } },
        .{ "gen/b.txt", .ask, &.{"cat gen/*"} },
        // A name without a slash before it is one at any depth: `src/gen/b.txt`, as for the file tools.
        .{ "gen/", .deny, &.{ "cd src && cat gen/b.txt", "cat src/gen/b.txt" } },
        .{ "gen/b.txt", .deny, &.{ "cd gen && cat b.txt", "cd src && cat ../gen/b.txt" } },
        .{ "gen/b.txt", null, &.{ "cd src && cat gen/b.txt", "cd src && cat ../a", "cat other/*", "cat gen/c || true", "cat gen/$x", "cat gen/*.c" } },
        .{ "/nowhere/**/k", .ask, &.{ "cat /nowhere/x/*", "cat /*/x/k" } },
        .{ "~/x/", .deny, &.{ "cat ~/x/y || true", "cat ~/x/*", "cat < ~/x/y", "cd ~ && cat x/y", "cd && cat x/y", "cd ~/x && cat y" } },
        .{ "~/x/", .ask, &.{ "cat ~/*", "cat ~/*/y" } },
        .{ "~/x/", null, &.{ "cat ~/z || true", "cat gen/*" } },
    };
    for ([_][]const u8{ "/bin/sh", "/usr/bin/fish" }) |sh| {
        try f.t.env.put("SHELL", sh);
        for (cases) |c| for (c[2]) |t| {
            // cx cannot tell what fish does with quotes.
            if (std.mem.endsWith(u8, sh, "fish") and (std.mem.eql(u8, t, "cat '*'") or std.mem.eql(u8, t, "cat 'x$y'"))) continue;
            const targets = try f.line(t);
            try std.testing.expectEqual(@as(usize, 1), targets.len);
            for ([_]permissions.Decision{ .deny, .ask }) |action| for (modes) |mode| {
                errdefer std.debug.print("{s} {s}: {s} {t} {t}\n", .{ sh, c[0], t, action, mode });
                const rules: []const permissions.Rule = &.{.{ .tool = .read, .pattern = c[0], .action = action }};
                const without = decide.decide(.{ .mode = mode, .places = f.at }, targets);
                for ([_]decide.Policy{ .{ .mode = mode, .user_rules = rules, .places = f.at }, .{ .mode = mode, .project_rules = rules, .places = f.at } }) |p| {
                    const v = decide.decide(p, targets);
                    if (c[1]) |want| try std.testing.expectEqual(if (want == .deny) action else .ask, v.decision) else try std.testing.expectEqualDeep(without, v);
                }
                if (mode == .full_access) try std.testing.expectEqual(.allow, without.decision);
            };
        };
    }
    try f.t.env.put("SHELL", "/bin/sh");
    // A plain `ls` of the project names no file, for a rule about everything.
    for ([_]struct { []const u8, permissions.Decision }{ .{ "ls", .allow }, .{ "cd src && ls", .deny } }) |c| {
        const all: decide.Policy = .{ .mode = .full_access, .user_rules = &.{.{ .tool = .read, .action = .deny }}, .places = f.at };
        try std.testing.expectEqual(c[1], decide.decide(all, try f.line(c[0])).decision);
    }
    // More files than cx looks at.
    const deny: []const permissions.Rule = &.{.{ .tool = .read, .pattern = "gen/", .action = .deny }};
    const p: decide.Policy = .{ .mode = .full_access, .user_rules = deny, .places = f.at };
    for ([_]struct { usize, permissions.Decision }{ .{ 1000, .allow }, .{ 1100, .ask } }) |c| {
        var t: std.ArrayList(u8) = .empty;
        try t.appendSlice(a, "cat");
        for (0..c[0]) |i| try t.print(a, " {x}", .{i});
        const x = try f.line(t.items);
        try std.testing.expectEqual(c[1], decide.decide(p, x).decision);
        try std.testing.expect(x[0].subject.command.reads.len <= 1024);
        try std.testing.expectEqual(.allow, decide.decide(.{ .mode = .full_access, .places = f.at }, x).decision);
    }
    // Without a rule about reading there is nothing to look at.
    for ([_]struct { decide.Policy, bool }{
        .{ p, true },
        .{ .{ .places = f.at }, false },
        .{ .{ .places = f.at, .user_rules = &.{ .{ .tool = .read, .action = .allow }, .{ .tool = .shell, .action = .deny } } }, false },
        .{ .{ .places = f.at, .project_rules = &.{.{ .tool = .any, .action = .ask }} }, true },
    }) |c| {
        f.t.ctx.policy = &c[0];
        defer f.t.ctx.policy = null;
        try std.testing.expectEqual(c[1], (try f.shell("cat a || true")).subject.command.reads.len > 0);
    }
}

test "R21: a path that is too long only with its folder is still compared" {
    const f = try Fixture.init();
    defer f.deinit();
    const a = f.t.ctx.arena;
    for ([_][]const u8{ "gen/b", "sub/gen/b" }) |p| try f.t.writeProjectFile(p, "");
    const max = std.Io.Dir.max_path_bytes;
    const slow = @import("../shared/shared.zig").text.repeat("./", max / 2 - 10);
    const deep = @import("../shared/shared.zig").text.repeat("x/", max / 2 - 10);
    const too_long = @import("../shared/shared.zig").text.repeat("./", max / 2 + 10);
    const rules: []const permissions.Rule = &.{.{ .tool = .read, .pattern = "gen/", .action = .deny }};
    for ([_]struct { []const []const u8, permissions.Decision }{
        .{ &.{ "cat ", slow, "gen/b" }, .deny },
        .{ &.{ "cd sub && cat ", slow, "gen/b" }, .ask },
        .{ &.{ "cd ", deep, "; cat gen/b" }, .ask },
        .{ &.{ "cd ", deep, "x; cat gen/b" }, .ask },
        // The system opens neither.
        .{ &.{ "cat ", too_long, "gen/b" }, .allow },
        .{ &.{ "cd sub && cat ", too_long, "gen/b" }, .allow },
    }) |c| {
        errdefer std.debug.print("{s} {s}\n", .{ c[0][0], c[0][2] });
        const v = decide.decide(.{ .mode = .full_access, .user_rules = rules, .places = f.at }, try f.line(try std.mem.concat(a, u8, c[0])));
        try std.testing.expectEqual(c[1], v.decision);
    }
}
