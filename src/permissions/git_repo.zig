//! Judges the bytes of a repository's settings and index: can `git status`, `git diff` and the
//! like start another program there? Reads nothing itself. What it does not know is refused.
const std = @import("std");

pub const max_config_bytes = 256 << 10;
pub const max_index_bytes = 32 << 20;
/// Of a file in the index.
pub const max_name_bytes = 4096;

pub const ObjectFormat = enum { sha1, sha256 };

/// `core.hooksPath` is harmless because `shell_tool.zig` turns hooks off for the commands that run
/// unasked.
const keys = [_]struct { section: []const u8, names: []const []const u8 }{
    .{ .section = "core", .names = &.{ "repositoryformatversion", "filemode", "bare", "logallrefupdates", "ignorecase", "precomposeunicode", "symlinks", "autocrlf", "eol", "safecrlf", "abbrev", "quotepath", "untrackedcache", "hookspath" } },
    .{ .section = "user", .names = &.{ "name", "email", "signingkey" } },
    .{ .section = "pull", .names = &.{ "rebase", "ff" } },
    .{ .section = "fetch", .names = &.{"prune"} },
    .{ .section = "push", .names = &.{ "default", "autosetupremote" } },
    .{ .section = "init", .names = &.{"defaultbranch"} },
    .{ .section = "merge", .names = &.{"conflictstyle"} },
    .{ .section = "diff", .names = &.{"algorithm"} },
    .{ .section = "color", .names = &.{"ui"} },
    .{ .section = "gc", .names = &.{"auto"} },
    .{ .section = "maintenance", .names = &.{ "auto", "strategy" } },
    .{ .section = "rerere", .names = &.{"enabled"} },
    .{ .section = "commit", .names = &.{"gpgsign"} },
    .{ .section = "tag", .names = &.{"gpgsign"} },
    .{ .section = "lfs", .names = &.{"repositoryformatversion"} },
    .{ .section = "extensions", .names = &.{ "objectformat", "worktreeconfig" } },
};
/// With a name in quotes after the section's.
const named_keys = [_]struct { section: []const u8, names: []const []const u8 }{
    .{ .section = "remote", .names = &.{ "url", "pushurl", "fetch", "tagopt", "prune", "gh-resolved" } },
    .{ .section = "branch", .names = &.{ "remote", "merge", "rebase", "description", "pushremote", "vscode-merge-base", "github-pr-owner-number", "gh-merge-base" } },
};

/// Whether git takes a folder with this `HEAD` for a repository.
pub fn head(bytes: []const u8) bool {
    const text = std.mem.trimEnd(u8, bytes, " \t\r\n");
    if (std.mem.startsWith(u8, text, "ref:")) return std.mem.startsWith(u8, std.mem.trimStart(u8, text["ref:".len..], " \t"), "refs/");
    if (text.len != 40 and text.len != 64) return false;
    for (text) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

/// The object format that the settings name, or null when one of them is not known to be harmless.
pub fn config(bytes: []const u8) ?ObjectFormat {
    if (bytes.len > max_config_bytes) return null;
    var format: ObjectFormat = .sha1;
    var allowed: []const []const u8 = &.{};
    var section: []const u8 = "";
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, if (std.mem.endsWith(u8, raw, "\r")) raw[0 .. raw.len - 1] else raw, " \t");
        for (line) |c| if ((c < 0x20 and c != '\t') or c == 0x7f) return null;
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        // The value would go on in the next line.
        if (line[line.len - 1] == '\\') return null;
        if (line[0] == '[') {
            const h = header(line) orelse return null;
            allowed = h.names;
            section = h.section;
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, line, '=');
        const key = std.mem.trimEnd(u8, line[0 .. eq orelse line.len], " \t");
        for (allowed) |n| {
            if (std.ascii.eqlIgnoreCase(n, key)) break;
        } else return null;
        const value = if (eq) |i| std.mem.trim(u8, line[i + 1 ..], " \t") else "";
        if (std.ascii.eqlIgnoreCase(key, "bare") and !std.mem.eql(u8, value, "false")) return null;
        if (std.ascii.eqlIgnoreCase(key, "objectformat")) format = std.meta.stringToEnum(ObjectFormat, value) orelse return null;
    }
    return format;
}

fn header(line: []const u8) ?struct { section: []const u8, names: []const []const u8 } {
    if (line[line.len - 1] != ']') return null;
    const inner = line[1 .. line.len - 1];
    var end: usize = 0;
    while (end < inner.len and (std.ascii.isAlphanumeric(inner[end]) or inner[end] == '-')) end += 1;
    const name = inner[0..end];
    const rest = std.mem.trimStart(u8, inner[end..], " \t");
    if (rest.len == 0) {
        if (end != inner.len) return null;
        for (keys) |k| if (std.ascii.eqlIgnoreCase(k.section, name)) return .{ .section = k.section, .names = k.names };
        return null;
    }
    if (rest.len < 2 or rest[0] != '"' or rest[rest.len - 1] != '"') return null;
    if (std.mem.indexOfAny(u8, rest[1 .. rest.len - 1], "\"\\") != null) return null;
    for (named_keys) |k| if (std.ascii.eqlIgnoreCase(k.section, name)) return .{ .section = k.section, .names = k.names };
    return null;
}

/// Whether the index was read to its end and has only files and links of the project: no name that
/// leaves it, no submodule, whose settings git would use, and no part that is in another file.
pub fn index(bytes: []const u8, format: ObjectFormat) bool {
    const hash: usize = if (format == .sha1) 20 else 32;
    if (bytes.len > max_index_bytes or bytes.len < 12 + hash) return false;
    if (!std.mem.eql(u8, bytes[0..4], "DIRC")) return false;
    const version = std.mem.readInt(u32, bytes[4..8], .big);
    if (version < 2 or version > 4) return false;
    const count = std.mem.readInt(u32, bytes[8..12], .big);
    const end = bytes.len - hash;
    var at: usize = 12;
    // git compares what is under such a name with the index, and `git diff` shows it.
    var name_buf: [max_name_bytes]u8 = undefined;
    var name_len: usize = 0;
    for (0..count) |_| {
        const start = at;
        const fixed = 40 + hash + 2;
        if (end - at < fixed) return false;
        const mode = std.mem.readInt(u32, bytes[at + 24 ..][0..4], .big);
        switch (mode & 0o170000) {
            0o100000, 0o120000 => {},
            else => return false,
        }
        const flags = std.mem.readInt(u16, bytes[at + 40 + hash ..][0..2], .big);
        at += fixed;
        if (flags & 0x4000 != 0) {
            if (version < 3 or end - at < 2) return false;
            at += 2;
        }
        if (version == 4) {
            // How much of the end of the name before it goes. No index has names that need more.
            var gone: usize = 0;
            for (0..4) |i| {
                if (at == end) return false;
                const b = bytes[at];
                at += 1;
                gone = if (i == 0) b & 0x7f else ((gone + 1) << 7) | (b & 0x7f);
                if (b & 0x80 == 0) break;
            } else return false;
            if (gone > name_len) return false;
            name_len -= gone;
        } else name_len = 0;
        const nul = std.mem.indexOfScalarPos(u8, bytes[0..end], at, 0) orelse return false;
        const end_of_name = bytes[at..nul];
        if (end_of_name.len > max_name_bytes - name_len) return false;
        @memcpy(name_buf[name_len..][0..end_of_name.len], end_of_name);
        name_len += end_of_name.len;
        if (!staysInside(name_buf[0..name_len])) return false;
        // git goes by the length that the entry states, up to 0xfff.
        if (flags & 0xfff != @min(name_len, 0xfff)) return false;
        at = if (version == 4) nul + 1 else start + ((nul - start + 8) & ~@as(usize, 7));
        if (at > end) return false;
    }
    while (at < end) {
        if (end - at < 8) return false;
        // git must know an extension whose name starts with a small letter; `link` is a split index.
        if (!std.ascii.isUpper(bytes[at])) return false;
        // Where entries are, for threads: git may read them from there. Only written on request.
        for ([_][]const u8{ "EOIE", "IEOT" }) |name| if (std.mem.eql(u8, bytes[at..][0..4], name)) return false;
        const size = std.mem.readInt(u32, bytes[at + 4 ..][0..4], .big);
        at += 8;
        if (end - at < size) return false;
        at += size;
    }
    return true;
}

/// As git checks a name before it takes it into the index, but not when it reads the index.
fn staysInside(name: []const u8) bool {
    var parts = std.mem.splitScalar(u8, name, '/');
    while (parts.next()) |p| {
        if (p.len == 0 or std.mem.eql(u8, p, ".") or std.mem.eql(u8, p, "..") or std.ascii.eqlIgnoreCase(p, ".git")) return false;
    }
    return true;
}

test "R13: settings" {
    const start = "[core]\n\trepositoryformatversion = 0\n\tfilemode = true\n\tbare = false\n\tlogallrefupdates = true\n";
    for ([_][]const u8{
        "",                                                                                                           start,                  start ++ "[remote \"origin\"]\n\turl = git@x:y.git\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n[branch \"main\"]\n\tremote = origin\n\tmerge = refs/heads/main\n",
        "# c\r\n[CORE]\r\n  IgnoreCase=true ; x\r\n",                                                                 "[user]\nname = a b\n", "[extensions]\nworktreeConfig = true\n",
        "[core]\nhooksPath = .husky/_\n[fetch]\nprune = true\n[maintenance]\nauto = false\nstrategy = incremental\n",
    }) |c| try std.testing.expect(config(c) == .sha1);
    try std.testing.expect(config("[extensions]\n\tobjectformat = sha256\n") == .sha256);
    for ([_][]const u8{
        "[core]\nfsmonitor = x\n",     "[include]\npath = x\n",                 "[includeIf \"x\"]\npath = x\n",      "[remote \"o\"]\npromisor = true\n", "[core]\nbare = true\n",  "[core]\nbare\n",
        "[core] fsmonitor = x\n",      "[core]\nabbrev = 7\\\nfsmonitor = x\n", "[core \"x\"]\nabbrev = 7\n",         "[core.x]\nabbrev = 7\n",            "[diff]\nexternal = x\n", "[diff \"x\"]\ntextconv = x\n",
        "[filter \"x\"]\nclean = x\n", "[alias]\nstatus = x\n",                 "[submodule \"x\"]\nurl = x\n",       "fsmonitor = x\n",                   "[core\nabbrev = 7\n",    "[remote \"a\\\"b\"]\nurl = x\n",
        "\xef\xbb\xbf[core]\n",        "[core]\nabbrev = \x00\n",               "[extensions]\nobjectformat = md5\n", "[extensions]\npartialclone = o\n",  "[gpg]\nprogram = x\n",   "[core]\npager = x\n",
        "[core]\nworktree = x\n",      "[core]\nsshcommand = x\n",              "[core]\nattributesfile = x\n",       "[core]\nexcludesfile = x\n",
    }) |c| try std.testing.expectEqual(null, config(c));
}

fn git(dir: std.Io.Dir, argv: []const []const u8) !void {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    for ([_][2][]const u8{ .{ "PATH", "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin" }, .{ "GIT_CONFIG_GLOBAL", "/dev/null" }, .{ "GIT_CONFIG_SYSTEM", "/dev/null" }, .{ "HOME", "/nonexistent" } }) |v| try env.put(v[0], v[1]);
    const r = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = argv, .cwd = .{ .dir = dir }, .environ_map = &env });
    defer std.testing.allocator.free(r.stdout);
    defer std.testing.allocator.free(r.stderr);
    if (r.term != .exited or r.term.exited != 0) {
        std.debug.print("{s}\n", .{r.stderr});
        return error.GitFailed;
    }
}

test "R13: the index, as git writes it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "sha1", "sha256" }) |format| for ([_][]const u8{ "2", "3", "4" }) |version| {
        const name = try std.mem.concat(gpa, u8, &.{ format, version });
        defer gpa.free(name);
        try tmp.dir.createDirPath(io, name);
        var d = try tmp.dir.openDir(io, name, .{});
        defer d.close(io);
        const fmt = try std.mem.concat(gpa, u8, &.{ "--object-format=", format });
        defer gpa.free(fmt);
        const want: ObjectFormat = std.meta.stringToEnum(ObjectFormat, format).?;
        try git(d, &.{ "git", "init", "-q", fmt });
        for ([_][]const u8{ "a", "ab", "a-file-with-a-longer-name", "abcdefgh" }) |f| try d.writeFile(io, .{ .sub_path = f, .data = f });
        try git(d, &.{ "git", "add", "." });
        try git(d, &.{ "git", "update-index", "--index-version", version });
        if (version[0] != '2') try git(d, &.{ "git", "update-index", "--skip-worktree", "a" });
        const cfg = try d.readFileAlloc(io, ".git/config", gpa, .limited(max_config_bytes));
        defer gpa.free(cfg);
        try std.testing.expectEqual(want, config(cfg).?);
        const one = try d.readFileAlloc(io, ".git/index", gpa, .limited(max_index_bytes));
        defer gpa.free(one);
        try std.testing.expect(index(one, want));
        const hash: usize = if (want == .sha1) 20 else 32;
        // The last name is `abcdefgh`, of which version 4 has only the end.
        const last = std.mem.lastIndexOf(u8, one, "cdefgh").? + "cdefgh".len;
        for (0..one.len) |n| {
            const whole = index(one[0..n], want);
            if (n <= last + hash) try std.testing.expect(!whole);
        }
        // Another length of the first name, `a`, than where its NUL is.
        const flags = 12 + 40 + hash;
        for ([_]u8{ 0, 2, 9, 66 }) |len| {
            one[flags + 1] = len;
            try std.testing.expect(!index(one, want));
        }
        one[flags + 1] = 1;
        one[flags] |= 0x0f;
        try std.testing.expect(!index(one, want));
        one[flags] &= 0xf0;
        try std.testing.expect(index(one, want));
        if (version[0] == '4') {
            // It takes more from the name before it than there is.
            const number = flags + 4;
            try std.testing.expectEqual(0, one[number]);
            one[number] = 1;
            try std.testing.expect(!index(one, want));
        }
        const other: ObjectFormat = if (want == .sha1) .sha256 else .sha1;
        try std.testing.expect(!index(one, other));
        const link = if (want == .sha1) "160000,1111111111111111111111111111111111111111,sub" else "160000,1111111111111111111111111111111111111111111111111111111111111111,sub";
        try git(d, &.{ "git", "update-index", "--add", "--cacheinfo", link });
        const two = try d.readFileAlloc(io, ".git/index", gpa, .limited(max_index_bytes));
        defer gpa.free(two);
        try std.testing.expect(!index(two, want));
        try git(d, &.{ "git", "rm", "-q", "--cached", "sub" });
        // A name that is longer than the length has room for.
        const long: [4800]u8 = comptime @splat('x');
        try git(d, &.{ "git", "update-index", "--add", "--cacheinfo", if (want == .sha1) "100644,1111111111111111111111111111111111111111," ++ long else "100644,1111111111111111111111111111111111111111111111111111111111111111," ++ long });
        const with_long = try d.readFileAlloc(io, ".git/index", gpa, .limited(max_index_bytes));
        defer gpa.free(with_long);
        try std.testing.expect(!index(with_long, want));
        try git(d, &.{ "git", "rm", "-q", "--cached", &long });
        // Only written when the user asks for it.
        try git(d, &.{ "git", "-c", "index.recordEndOfIndexEntries=true", "update-index", "--force-write-index" });
        const offsets = try d.readFileAlloc(io, ".git/index", gpa, .limited(max_index_bytes));
        defer gpa.free(offsets);
        try std.testing.expect(std.mem.indexOf(u8, offsets, "EOIE") != null and !index(offsets, want));
        try git(d, &.{ "git", "update-index", "--split-index" });
        const three = try d.readFileAlloc(io, ".git/index", gpa, .limited(max_index_bytes));
        defer gpa.free(three);
        try std.testing.expect(!index(three, want));
    };
}

/// An index as git writes it, with a file for each name, all with the content `blob`. For tests.
pub fn testIndex(a: std.mem.Allocator, version: u32, blob: [20]u8, names: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "DIRC");
    for ([_]u32{ version, @intCast(names.len) }) |n| try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToBig(u32, n)));
    var before: []const u8 = "";
    for (names) |name| {
        const start = out.items.len;
        try out.appendNTimes(a, 0, 24);
        try out.appendSlice(a, &.{ 0, 0, 0x81, 0xa4 });
        try out.appendNTimes(a, 0, 12);
        try out.appendSlice(a, &blob);
        try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToBig(u16, @intCast(@min(name.len, 0xfff)))));
        if (version == 4) {
            const same = std.mem.indexOfDiff(u8, before, name) orelse name.len;
            const gone = before.len - same;
            if (gone > 127) try out.append(a, @intCast(0x80 | ((gone >> 7) - 1)));
            try out.append(a, @intCast(gone & 0x7f));
            try out.appendSlice(a, name[same..]);
            try out.append(a, 0);
        } else {
            try out.appendSlice(a, name);
            try out.appendNTimes(a, 0, 8 - (out.items.len - start) % 8);
        }
        before = name;
    }
    var sum: [20]u8 = undefined;
    std.crypto.hash.Sha1.hash(out.items, &sum, .{});
    try out.appendSlice(a, &sum);
    return out.items;
}

test "R13: names in the index that leave the project" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const blob: [20]u8 = @splat(0x11);
    const long: [4096]u8 = @splat('x');
    for ([_]u32{ 2, 4 }) |version| {
        for ([_][]const []const u8{ &.{}, &.{"a"}, &.{ "...", "..a", ".a", ".gitignore", "a..", "a/b", "a/b.git", "a/bc" }, &.{&long}, &.{ &long, "y" } }) |names| {
            errdefer std.debug.print("{d}: {s}\n", .{ version, if (names.len > 0) names[0] else "" });
            try std.testing.expect(index(try testIndex(a, version, blob, names), .sha1));
        }
        for ([_][]const u8{
            "../a",       "..",    "a/../../b", "/etc/passwd", "a//b",   "a/",              "",         ".",
            "./a",        "a/./b", "a/.",       ".git/config", ".GIT/x", "sub/.Git/config", "sub/.git", "a/..",
            &long ++ "x",
        }) |name| {
            errdefer std.debug.print("{d}: {s}\n", .{ version, name });
            try std.testing.expect(!index(try testIndex(a, version, blob, &.{name}), .sha1));
        }
        // In version 4 the second name is stored as `./b`, one letter after the first one.
        for ([_][]const []const u8{ &.{ ".-", "../b" }, &.{ ".g", ".git/x" }, &.{ "a/.-", "a/../../b" } }) |names|
            try std.testing.expect(!index(try testIndex(a, version, blob, names), .sha1));
    }
}

test "R13: a submodule behind a NUL in a name" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // Up to the NULs these are the files `a` and `yyy…` and an extension `ABCD`. With the length
    // that the first one states, the second one starts at 148 and is the submodule `sub`.
    var bytes: [240]u8 = @splat(0);
    @memcpy(bytes[0..12], "DIRC\x00\x00\x00\x02\x00\x00\x00\x02");
    const file = [_]u8{ 0, 0, 0x81, 0xa4 };
    bytes[12 + 24 ..][0..4].* = file;
    @memset(bytes[12 + 40 ..][0..20], 0x11);
    bytes[12 + 61] = 66;
    bytes[12 + 62] = 'a';
    bytes[76 + 24 ..][0..4].* = file;
    @memset(bytes[76 + 40 ..][0..20], 0x11);
    bytes[76 + 61] = 34;
    @memset(bytes[76 + 62 .. 172], 'y');
    bytes[148 + 24 ..][0..4].* = .{ 0, 0, 0xe0, 0 };
    @memcpy(bytes[180..188], "ABCD\x00\x00\x00\x20");
    @memset(bytes[148 + 40 ..][0..20], 0x11);
    bytes[148 + 61] = 3;
    @memcpy(bytes[148 + 62 ..][0..3], "sub");
    std.crypto.hash.Sha1.hash(bytes[0..220], bytes[220..], .{});

    try git(tmp.dir, &.{ "git", "init", "-q", "--object-format=sha1" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".git/index", .data = &bytes });
    try git(tmp.dir, &.{ "git", "ls-files", "--error-unmatch", "sub" });
    const same = try tmp.dir.readFileAlloc(io, ".git/index", gpa, .limited(max_index_bytes));
    defer gpa.free(same);
    try std.testing.expectEqualSlices(u8, &bytes, same);
    try std.testing.expect(!index(&bytes, .sha1));
}
