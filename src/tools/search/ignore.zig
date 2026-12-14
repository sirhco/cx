// Ported from vercel-labs/fx src/core/indexer/ignore.zig (Apache-2.0).
//! Gitignore pattern lists and exclusion decisions, ported from git's dir.c:
//! line parsing (BOM, CRLF, comments, escaped trailing spaces), negation,
//! directory-only patterns, basename versus anchored matching (including
//! git's literal-prefix split), and last-match precedence across sources.

const std = @import("std");
const wildmatch = @import("../../shared/shared.zig").wildmatch;

const Allocator = std.mem.Allocator;

/// Largest pattern file read, per source.
pub const max_pattern_file_bytes: usize = 1024 * 1024;

const Pattern = struct {
    /// Pattern bytes without a leading `!` or a trailing `/`; escapes kept.
    text: []const u8,
    /// Length of the leading part free of glob characters (git's
    /// `nowildcardlen`), never more than `text.len`.
    literal_len: usize,
    negative: bool,
    must_be_dir: bool,
    /// No slash in `text`: the pattern matches a basename at any depth.
    basename_only: bool,
    /// `*X` without a slash and with no other glob character, such as `*.o`: compared with
    /// the end of the name (cx addition). Decided once, while parsing: a pattern can be as
    /// long as its file, too long to scan again for every entry.
    suffix_only: bool,

    /// A plain file name, such as `node_modules`: found through `PatternList.names`.
    fn isName(self: Pattern) bool {
        return self.basename_only and self.literal_len == self.text.len;
    }
};

/// One distinct plain name, with the last pattern for it that applies to a file, and to a
/// directory, each as its position in `PatternList.patterns` plus one; 0 for none.
const Name = struct {
    text: []const u8,
    file: u32,
    dir: u32,

    fn lessThan(_: void, a: Name, b: Name) bool {
        return std.mem.lessThan(u8, a.text, b.text);
    }
};

pub const PatternList = struct {
    /// Directory the list belongs to, relative to the worktree root, ending
    /// in `/`; empty for root-level sources such as `info/exclude`.
    base: []const u8,
    patterns: []const Pattern,
    /// Positions in `patterns` of everything but plain names, in order (cx addition).
    globs: []const u32,
    /// The distinct plain names, sorted by text for `findName` (cx addition). Not a hash
    /// map: a repository could choose names that all collide.
    names: []const Name,
    /// `max_patterns` cut the list short.
    truncated: bool,

    /// Parses gitignore `contents` for the directory `base` (relative, empty
    /// or ending in `/`). All memory belongs to `arena`.
    pub fn parse(arena: Allocator, base: []const u8, contents: []const u8) Allocator.Error!PatternList {
        return parseCapped(arena, base, contents, std.math.maxInt(u32) - 1);
    }

    /// `parse` that keeps only the first `max_patterns` patterns.
    pub fn parseCapped(arena: Allocator, base: []const u8, contents: []const u8, max_patterns: usize) Allocator.Error!PatternList {
        std.debug.assert(base.len == 0 or base[base.len - 1] == '/');
        var patterns: std.ArrayList(Pattern) = .empty;
        var truncated = false;
        var rest = contents;
        if (std.mem.startsWith(u8, rest, "\xef\xbb\xbf")) rest = rest[3..];
        var lines = std.mem.splitScalar(u8, rest, '\n');
        while (lines.next()) |raw_line| {
            var line = raw_line;
            if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
            if (std.mem.findScalar(u8, line, 0)) |nul| line = line[0..nul];
            if (line.len == 0 or line[0] == '#') continue;
            line = trimTrailingSpaces(line);
            if (parsePattern(line)) |pattern| {
                if (patterns.items.len >= max_patterns) {
                    truncated = true;
                    break;
                }
                try patterns.append(arena, .{
                    .text = try arena.dupe(u8, pattern.text),
                    .literal_len = pattern.literal_len,
                    .negative = pattern.negative,
                    .must_be_dir = pattern.must_be_dir,
                    .basename_only = pattern.basename_only,
                    .suffix_only = pattern.suffix_only,
                });
            }
        }
        var globs: std.ArrayList(u32) = .empty;
        var names: std.ArrayList(Name) = .empty;
        for (patterns.items, 0..) |pattern, i| {
            const at: u32 = @intCast(i);
            if (!pattern.isName()) {
                try globs.append(arena, at);
                continue;
            }
            try names.append(arena, .{ .text = pattern.text, .file = if (pattern.must_be_dir) 0 else at + 1, .dir = at + 1 });
        }
        std.mem.sort(Name, names.items, {}, Name.lessThan);
        // Merge equal names, keeping the last positions.
        var distinct: usize = 0;
        for (names.items) |name| {
            if (distinct > 0 and std.mem.eql(u8, names.items[distinct - 1].text, name.text)) {
                const kept = &names.items[distinct - 1];
                kept.file = @max(kept.file, name.file);
                kept.dir = @max(kept.dir, name.dir);
            } else {
                names.items[distinct] = name;
                distinct += 1;
            }
        }
        names.shrinkRetainingCapacity(distinct);
        return .{
            .base = try arena.dupe(u8, base),
            .patterns = try patterns.toOwnedSlice(arena),
            .globs = try globs.toOwnedSlice(arena),
            .names = try names.toOwnedSlice(arena),
            .truncated = truncated,
        };
    }
};

/// git's trim_trailing_spaces: drops unescaped trailing spaces (not tabs).
fn trimTrailingSpaces(line: []const u8) []const u8 {
    var last_space: ?usize = null;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        switch (line[i]) {
            ' ' => {
                if (last_space == null) last_space = i;
            },
            '\\' => {
                i += 1;
                if (i >= line.len) return line;
                last_space = null;
            },
            else => last_space = null,
        }
    }
    return if (last_space) |cut| line[0..cut] else line;
}

/// git's parse_path_pattern. Returns null for a pattern that can never match.
fn parsePattern(line: []const u8) ?Pattern {
    var text = line;
    var negative = false;
    if (text.len > 0 and text[0] == '!') {
        negative = true;
        text = text[1..];
    }
    var must_be_dir = false;
    if (text.len > 0 and text[text.len - 1] == '/') {
        must_be_dir = true;
        text = text[0 .. text.len - 1];
    }
    if (text.len == 0) return null;
    const basename_only = std.mem.findScalar(u8, text, '/') == null;
    return .{
        .text = text,
        .literal_len = @min(literalLength(text), text.len),
        .negative = negative,
        .must_be_dir = must_be_dir,
        .basename_only = basename_only,
        .suffix_only = basename_only and isSuffixPattern(text),
    };
}

/// `*` and then only literal bytes. `text` holds no NUL, which would end the pattern in
/// `wildmatch`: `parseCapped` cuts each line at the first one.
fn isSuffixPattern(text: []const u8) bool {
    if (text[0] != '*') return false;
    const rest = text[1..];
    return literalLength(rest) == rest.len;
}

fn literalLength(text: []const u8) usize {
    for (text, 0..) |c, i| {
        if (c == '*' or c == '?' or c == '[' or c == '\\') return i;
    }
    return text.len;
}

pub const Decision = enum {
    /// No pattern matched.
    none,
    excluded,
    /// The last matching pattern was a negation.
    included,
};

/// Returns the decision of the last pattern that matches `path` (relative to
/// the worktree root, no leading or trailing slash). `lists` run from lowest
/// to highest precedence: the global excludes file, then `info/exclude`,
/// then `.gitignore` files from the root down. Lists whose `base` does not
/// contain `path` are skipped. This decides `path` alone; callers walking a
/// tree stop at excluded directories, as git does.
pub fn decide(lists: []const *const PatternList, path: []const u8, is_dir: bool, fold_case: bool) Decision {
    var work: u64 = 0;
    return decideCounted(lists, path, is_dir, fold_case, &work, std.math.maxInt(u64)).?;
}

/// Like `decide`, with metered work (cx addition): one unit per list, per pattern tried,
/// per plain name compared in a lookup, per `wildmatch.matchCounted` unit, and per
/// `bytes_per_unit` literal bytes compared, added to the running total `work.*`. Returns
/// null as soon as the total passes `limit` (mid-pattern, not only between entries). A
/// walker shares one total over every entry to cap the cost of repo-supplied patterns.
/// When the limit is not passed the result equals `decide`.
pub fn decideCounted(lists: []const *const PatternList, path: []const u8, is_dir: bool, fold_case: bool, work: *u64, limit: u64) ?Decision {
    const basename = if (std.mem.findScalarLast(u8, path, '/')) |slash| path[slash + 1 ..] else path;
    var result: Decision = .none;
    for (lists) |list| {
        work.* +|= 1 + list.base.len;
        if (work.* > limit) return null;
        if (list.base.len > 0) {
            if (path.len <= list.base.len or !eqlFold(path[0..list.base.len], list.base, fold_case)) continue;
        }
        // The last match wins: start from the last plain name that matches and look only
        // at the patterns after it, from the end.
        const last = (if (fold_case)
            lastMatchFold(list, path, basename, is_dir, work, limit)
        else
            lastMatch(list, path, basename, is_dir, work, limit)) orelse return null;
        if (last > 0) result = if (list.patterns[last - 1].negative) .included else .excluded;
    }
    if (work.* > limit) return null;
    return result;
}

/// Position plus one of the last pattern of `list` that matches, 0 for none, or null past
/// `limit`.
fn lastMatch(list: *const PatternList, path: []const u8, basename: []const u8, is_dir: bool, work: *u64, limit: u64) ?usize {
    const best = findName(list.names, basename, is_dir, work, limit) orelse return null;
    var i = list.globs.len;
    while (i > 0) {
        i -= 1;
        const at = list.globs[i];
        if (at < best) break;
        if (matchOne(&list.patterns[at], path, list.base, basename, is_dir, false, work, limit) orelse return null) return at + 1;
    }
    return best;
}

/// Binary search: position plus one of the last plain name equal to `basename` that applies,
/// 0 for none, or null past `limit`. Each comparison is charged for all it may read.
fn findName(names: []const Name, basename: []const u8, is_dir: bool, work: *u64, limit: u64) ?usize {
    var low: usize = 0;
    var high = names.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        const name = &names[mid];
        work.* +|= 1 + @min(name.text.len, basename.len) / bytes_per_unit;
        if (work.* > limit) return null;
        switch (std.mem.order(u8, basename, name.text)) {
            .eq => return if (is_dir) name.dir else name.file,
            .lt => high = mid,
            .gt => low = mid + 1,
        }
    }
    return 0;
}

/// `lastMatch` when case is folded, which the sorted names cannot do.
fn lastMatchFold(list: *const PatternList, path: []const u8, basename: []const u8, is_dir: bool, work: *u64, limit: u64) ?usize {
    var i = list.patterns.len;
    while (i > 0) {
        i -= 1;
        if (matchOne(&list.patterns[i], path, list.base, basename, is_dir, true, work, limit) orelse return null) return i + 1;
    }
    return 0;
}

fn matchOne(pattern: *const Pattern, path: []const u8, base: []const u8, basename: []const u8, is_dir: bool, fold_case: bool, work: *u64, limit: u64) ?bool {
    work.* +|= 1;
    if (work.* > limit) return null;
    if (pattern.must_be_dir and !is_dir) return false;
    return if (pattern.basename_only)
        matchBasename(pattern, basename, fold_case, work, limit)
    else
        matchPathname(pattern, path, base, fold_case, work, limit);
}

/// Reports whether `path` is excluded, including through an excluded
/// ancestor directory, which git never looks inside.
pub fn isPathExcluded(lists: []const *const PatternList, path: []const u8, is_dir: bool, fold_case: bool) bool {
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, path, i, '/')) |slash| : (i = slash + 1) {
        if (decide(lists, path[0..slash], true, fold_case) == .excluded) return true;
    }
    return decide(lists, path, is_dir, fold_case) == .excluded;
}

/// git's match_basename. Basenames contain no slash, so WM_PATHNAME is moot.
fn matchBasename(pattern: *const Pattern, basename: []const u8, fold_case: bool, work: *u64, limit: u64) ?bool {
    if (pattern.literal_len == pattern.text.len) {
        work.* +|= @min(pattern.text.len, basename.len);
        return eqlFold(pattern.text, basename, fold_case);
    }
    if (pattern.suffix_only) {
        const suffix = pattern.text[1..];
        if (suffix.len > basename.len) return false;
        return eqlCounted(suffix, basename[basename.len - suffix.len ..], fold_case, work);
    }
    return wildmatch.matchCounted(pattern.text, basename, .{ .casefold = fold_case }, work, limit);
}

/// git's match_pathname, keeping its literal-prefix split: the literal head
/// is compared directly and only the remainder goes through wildmatch, so a
/// remainder that starts with `**` is treated as a leading `**`.
fn matchPathname(pattern: *const Pattern, path: []const u8, base: []const u8, fold_case: bool, work: *u64, limit: u64) ?bool {
    var text = pattern.text;
    var literal_len = pattern.literal_len;
    if (text.len > 0 and text[0] == '/') {
        text = text[1..];
        literal_len -|= 1;
    }
    // `base` ends in `/`, or is empty; `decide` already checked the prefix.
    var name = path[base.len..];
    if (literal_len > 0) {
        if (literal_len > name.len) return false;
        if (!eqlCounted(text[0..literal_len], name[0..literal_len], fold_case, work)) return false;
        text = text[literal_len..];
        name = name[literal_len..];
        if (text.len == 0 and name.len == 0) return true;
    }
    return wildmatch.matchCounted(text, name, .{ .pathname = true, .casefold = fold_case }, work, limit);
}

fn eqlFold(a: []const u8, b: []const u8, fold_case: bool) bool {
    return if (fold_case) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}

/// Literal bytes compared per unit of work.
const bytes_per_unit = 2;

/// `eqlFold` for slices of equal length, charged for the bytes up to the first difference,
/// since most literals differ from a name at once. Folded, it is charged for every byte.
fn eqlCounted(a: []const u8, b: []const u8, fold_case: bool, work: *u64) bool {
    std.debug.assert(a.len == b.len);
    if (fold_case) {
        work.* +|= a.len;
        return std.ascii.eqlIgnoreCase(a, b);
    }
    const same = std.mem.findDiff(u8, a, b) orelse a.len;
    work.* +|= same / bytes_per_unit;
    return same == a.len;
}

fn testList(arena: Allocator, base: []const u8, contents: []const u8) !*PatternList {
    const list = try arena.create(PatternList);
    list.* = try PatternList.parse(arena, base, contents);
    return list;
}

test "gitignore parsing handles comments, escapes, trailing spaces, BOM and CRLF" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const list = try testList(arena, "", "# comment\n\n\\#hash\n\\!bang\ntrail   \nkeep\\ \n!neg\ndir/\n/anchored\n  \n");
    const texts = [_][]const u8{ "\\#hash", "\\!bang", "trail", "keep\\ ", "neg", "dir", "/anchored" };
    try std.testing.expectEqual(texts.len, list.patterns.len);
    for (texts, list.patterns) |expected, pattern| try std.testing.expectEqualStrings(expected, pattern.text);
    try std.testing.expect(list.patterns[4].negative);
    try std.testing.expect(list.patterns[5].must_be_dir);
    try std.testing.expect(!list.patterns[6].basename_only);

    const crlf = try testList(arena, "", "\xef\xbb\xbfa.log\r\nb\r\n");
    try std.testing.expectEqual(@as(usize, 2), crlf.patterns.len);
    try std.testing.expectEqualStrings("a.log", crlf.patterns[0].text);
    try std.testing.expectEqualStrings("b", crlf.patterns[1].text);
}

test "gitignore decisions follow git's basename, anchoring and directory rules" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try testList(arena, "", "*.log\n/top.txt\nbuild/\ndocs/*.md\na/**/z\n\\#literal\nkeep\\ \n");
    const lists = [_]*const PatternList{root};
    const cases = [_]struct { path: []const u8, is_dir: bool, expected: Decision }{
        .{ .path = "x.log", .is_dir = false, .expected = .excluded },
        .{ .path = "deep/er/x.log", .is_dir = false, .expected = .excluded },
        .{ .path = "top.txt", .is_dir = false, .expected = .excluded },
        .{ .path = "sub/top.txt", .is_dir = false, .expected = .none },
        .{ .path = "build", .is_dir = true, .expected = .excluded },
        .{ .path = "build", .is_dir = false, .expected = .none },
        .{ .path = "sub/build", .is_dir = true, .expected = .excluded },
        .{ .path = "docs/a.md", .is_dir = false, .expected = .excluded },
        .{ .path = "docs/sub/a.md", .is_dir = false, .expected = .none },
        .{ .path = "a/z", .is_dir = false, .expected = .excluded },
        .{ .path = "a/b/c/z", .is_dir = false, .expected = .excluded },
        .{ .path = "#literal", .is_dir = false, .expected = .excluded },
        .{ .path = "keep ", .is_dir = false, .expected = .excluded },
        .{ .path = "keep", .is_dir = false, .expected = .none },
    };
    for (cases) |case| {
        const actual = decide(&lists, case.path, case.is_dir, false);
        if (actual != case.expected) {
            std.debug.print("path={s} dir={} expected={s} actual={s}\n", .{ case.path, case.is_dir, @tagName(case.expected), @tagName(actual) });
            return error.TestExpectedEqual;
        }
    }
}

test "gitignore precedence: deeper lists win, negation re-includes, excluded parents stay excluded" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const global = try testList(arena, "", "*.tmp\nsecret\n");
    const info = try testList(arena, "", "!keep.tmp\n");
    const root = try testList(arena, "", "logs/\n*.out\n!important.out\n");
    const sub = try testList(arena, "sub/", "!x.tmp\n/only-here\n");
    const lists = [_]*const PatternList{ global, info, root, sub };

    try std.testing.expectEqual(Decision.excluded, decide(&lists, "a.tmp", false, false));
    try std.testing.expectEqual(Decision.included, decide(&lists, "keep.tmp", false, false));
    try std.testing.expectEqual(Decision.included, decide(&lists, "sub/x.tmp", false, false));
    try std.testing.expectEqual(Decision.excluded, decide(&lists, "x.tmp", false, false));
    try std.testing.expectEqual(Decision.included, decide(&lists, "important.out", false, false));
    try std.testing.expectEqual(Decision.excluded, decide(&lists, "sub/only-here", false, false));
    // A sub list never applies to the directory that holds it.
    try std.testing.expectEqual(Decision.none, decide(&lists, "only-here", false, false));
    // Re-including a file inside an excluded directory does not work in git.
    const reinclude = try testList(arena, "", "logs/\n!logs/keep.txt\n");
    const reinclude_lists = [_]*const PatternList{reinclude};
    try std.testing.expect(isPathExcluded(&reinclude_lists, "logs/keep.txt", false, false));
    try std.testing.expect(isPathExcluded(&lists, "logs/a/b.txt", false, false));
    try std.testing.expect(!isPathExcluded(&lists, "src/a.txt", false, false));
}

test "gitignore case folding applies to patterns and list bases" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try testList(arena, "", "*.LOG\n/Build/\n");
    const sub = try testList(arena, "Sub/", "x\n");
    const lists = [_]*const PatternList{ root, sub };
    try std.testing.expectEqual(Decision.excluded, decide(&lists, "a.log", false, true));
    try std.testing.expectEqual(Decision.none, decide(&lists, "a.log", false, false));
    try std.testing.expectEqual(Decision.excluded, decide(&lists, "build", true, true));
    try std.testing.expectEqual(Decision.excluded, decide(&lists, "sub/x", false, true));
    try std.testing.expectEqual(Decision.none, decide(&lists, "sub/x", false, false));
}

test "gitignore keeps git's literal-prefix split before double asterisks" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Literal head `a`, remainder `**/b` matched as a leading `**/`, so the
    // pattern crosses a slash that a plain wildmatch of `a**/b` would not.
    // Verified against git 2.50: both paths below are ignored.
    const root = try testList(arena, "", "a**/b\nfoo/**\n");
    const lists = [_]*const PatternList{root};
    try std.testing.expectEqual(Decision.excluded, decide(&lists, "a/x/b", false, false));
    try std.testing.expectEqual(Decision.excluded, decide(&lists, "ax/b", false, false));
    try std.testing.expectEqual(Decision.excluded, decide(&lists, "foo/x/y", false, false));
    try std.testing.expectEqual(Decision.none, decide(&lists, "foo", true, false));
    try std.testing.expect(!wildmatch.match("a**/b", "a/x/b", .{ .pathname = true }));
}

/// `decide` without the sorted names or the suffix shortcut: git's plain loop.
fn decideSlowly(lists: []const *const PatternList, path: []const u8, is_dir: bool) Decision {
    const basename = if (std.mem.findScalarLast(u8, path, '/')) |slash| path[slash + 1 ..] else path;
    var work: u64 = 0;
    var result: Decision = .none;
    for (lists) |list| {
        if (list.base.len > 0 and (path.len <= list.base.len or !std.mem.startsWith(u8, path, list.base))) continue;
        for (list.patterns) |*p| {
            if (p.must_be_dir and !is_dir) continue;
            const hit = if (p.basename_only)
                (if (p.literal_len == p.text.len) std.mem.eql(u8, p.text, basename) else wildmatch.match(p.text, basename, .{}))
            else
                matchPathname(p, path, list.base, false, &work, std.math.maxInt(u64)).?;
            if (hit) result = if (p.negative) .included else .excluded;
        }
    }
    return result;
}

/// For the fuzz target: the shortcuts must never change a decision. A path with a NUL is
/// not compared: `wildmatch` ends the text there and the shortcuts do not, but `Walker`
/// takes names from directory entries, which cannot hold one.
pub fn expectShortcutsAgree(lists: []const *const PatternList, path: []const u8, is_dir: bool) !void {
    if (std.mem.indexOfScalar(u8, path, 0) != null) return;
    try std.testing.expectEqual(decideSlowly(lists, path, is_dir), decide(lists, path, is_dir, false));
}

test "plain names and suffixes keep git's last-match order" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const list = try testList(arena, "", "build\n!build/\n*.o\n!keep.o\nkeep.o/\n*\n!src\n*x\n!*x\nsrc/\n*y\n");
    const lists = [_]*const PatternList{list};
    for ([_][]const u8{ "build", "a/build", "a.o", "keep.o", "src", "a/src", "box", "x", ".o", "other", "why" }) |path| {
        for ([_]bool{ false, true }) |is_dir| try expectShortcutsAgree(&lists, path, is_dir);
    }
    try std.testing.expectEqual(Decision.included, decide(&lists, "src", false, false));
    try std.testing.expectEqual(Decision.excluded, decide(&lists, "src", true, false));
}

test "parseCapped drops the patterns past the cap from every index" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const list = try PatternList.parseCapped(arena_state.allocator(), "", "a\n*.b\nc\n*.d\n", 2);
    try std.testing.expect(list.truncated);
    const lists = [_]*const PatternList{&list};
    try std.testing.expectEqual(Decision.excluded, decide(&lists, "a", false, false));
    try std.testing.expectEqual(Decision.excluded, decide(&lists, "x.b", false, false));
    try std.testing.expectEqual(Decision.none, decide(&lists, "c", false, false));
    try std.testing.expectEqual(Decision.none, decide(&lists, "x.d", false, false));
}

test "a NUL ends a pattern line before it is classified" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const list = try testList(arena_state.allocator(), "", "*y\x00z\nname\x00*\n");
    const lists = [_]*const PatternList{list};
    for ([_][]const u8{ "why", "name" }) |path| {
        try std.testing.expectEqual(Decision.excluded, decide(&lists, path, false, false));
        try expectShortcutsAgree(&lists, path, false);
    }
    try std.testing.expectEqual(Decision.none, decide(&lists, "xyz", false, false));
}

test "a plain-name lookup charges a few comparisons however the names are chosen" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const count = @import("walk.zig").max_ignore_patterns;
    const len = 96;
    // Long shared prefixes: the costliest names to compare. Even numbers only, so that odd
    // ones are looked up in vain. Reversed and repeated, so that parsing has to sort them.
    var text: std.Io.Writer.Allocating = .init(arena);
    var i: usize = count / 2;
    while (i > 0) {
        i -= 1;
        try text.writer.print("{d:0>96}/\n{d:0>96}\n", .{ i * 2, i * 2 });
    }
    const list = try testList(arena, "", text.written());
    try std.testing.expectEqual(count, list.patterns.len);
    try std.testing.expectEqual(count / 2, list.names.len);
    const distinct = try arena.dupe(u8, text.written());
    // Turn each `name/` line into a distinct plain name: the full cap of them.
    for (0..count / 2) |pair| distinct[pair * (2 * len + 3)] = 'x';
    const full = try testList(arena, "", distinct);
    try std.testing.expectEqual(count, full.names.len);

    // One unit for the list, then at most 14 comparisons, since 2^14 > 10,000.
    const most = 1 + 14 * (1 + len / bytes_per_unit);
    var buf: [len]u8 = undefined;
    for ([_]*const PatternList{ list, full }) |l| {
        const lists = [_]*const PatternList{l};
        for (0..count) |n| {
            const path = try std.fmt.bufPrint(&buf, "{d:0>96}", .{n});
            var work: u64 = 0;
            const decision = decideCounted(&lists, path, false, false, &work, std.math.maxInt(u64)).?;
            try std.testing.expectEqual(if (n % 2 == 0) Decision.excluded else Decision.none, decision);
            try std.testing.expect(work <= most);
        }
        // Past the limit it gives up inside the lookup.
        var work: u64 = 0;
        const path = try std.fmt.bufPrint(&buf, "{d:0>96}", .{count - 1});
        try std.testing.expectEqual(null, decideCounted(&lists, path, false, false, &work, 100));
        try std.testing.expect(work > 100 and work <= 100 + 1 + len / bytes_per_unit);
    }
}

test "a 200-pattern .gitignore over 100k entries uses under a tenth of the walk budget" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var text: std.Io.Writer.Allocating = .init(arena);
    // The mix of a large real file: names, extensions, anchored paths, and a few globs.
    for (0..100) |i| try text.writer.print("generated_dir_{d}/\n", .{i});
    for (0..60) |i| try text.writer.print("*.ext{d}\n", .{i});
    for (0..35) |i| try text.writer.print("/packages/app{d}/dist\n", .{i});
    for (0..5) |i| try text.writer.print("*cache-{d}*.tmp\n", .{i});
    const list = try testList(arena, "", text.written());
    try std.testing.expectEqual(@as(usize, 200), list.patterns.len);
    const lists = [_]*const PatternList{list};
    var work: u64 = 0;
    var buf: [96]u8 = undefined;
    for (0..100_000) |i| {
        const path = try std.fmt.bufPrint(&buf, "packages/lib{d}/src/component_{d}.ts", .{ i % 50, i });
        try std.testing.expectEqual(Decision.none, decideCounted(&lists, path, false, false, &work, std.math.maxInt(u64)).?);
    }
    const budget = @import("walk.zig").max_ignore_work;
    if (work >= budget / 10) {
        std.debug.print("work {d} of budget {d}\n", .{ work, budget });
        return error.TooMuchWork;
    }
}
