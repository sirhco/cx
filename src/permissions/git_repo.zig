//! Judges the bytes of a repository's settings and index: can `git status`, `git diff` and the
//! like start another program there? Reads nothing itself. What it does not know is refused.
const std = @import("std");

pub const max_config_bytes = 256 << 10;
pub const max_index_bytes = 32 << 20;

pub const ObjectFormat = enum { sha1, sha256 };

const keys = [_]struct { section: []const u8, names: []const []const u8 }{
    .{ .section = "core", .names = &.{ "repositoryformatversion", "filemode", "bare", "logallrefupdates", "ignorecase", "precomposeunicode", "symlinks", "autocrlf", "eol", "safecrlf", "abbrev", "quotepath", "untrackedcache" } },
    .{ .section = "user", .names = &.{ "name", "email", "signingkey" } },
    .{ .section = "pull", .names = &.{ "rebase", "ff" } },
    .{ .section = "push", .names = &.{ "default", "autosetupremote" } },
    .{ .section = "init", .names = &.{"defaultbranch"} },
    .{ .section = "merge", .names = &.{"conflictstyle"} },
    .{ .section = "diff", .names = &.{"algorithm"} },
    .{ .section = "color", .names = &.{"ui"} },
    .{ .section = "gc", .names = &.{"auto"} },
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

/// Whether the index was read to its end and has only files and links: no submodule, whose
/// settings git would use, and no part that is in another file.
pub fn index(bytes: []const u8, format: ObjectFormat) bool {
    const hash: usize = if (format == .sha1) 20 else 32;
    if (bytes.len > max_index_bytes or bytes.len < 12 + hash) return false;
    if (!std.mem.eql(u8, bytes[0..4], "DIRC")) return false;
    const version = std.mem.readInt(u32, bytes[4..8], .big);
    if (version < 2 or version > 4) return false;
    const count = std.mem.readInt(u32, bytes[8..12], .big);
    const end = bytes.len - hash;
    var at: usize = 12;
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
            // How much of the name before it goes; only its length matters here.
            for (0..10) |_| {
                if (at == end) return false;
                at += 1;
                if (bytes[at - 1] & 0x80 == 0) break;
            } else return false;
        }
        const nul = std.mem.indexOfScalarPos(u8, bytes[0..end], at, 0) orelse return false;
        at = if (version == 4) nul + 1 else start + ((nul - start + 8) & ~@as(usize, 7));
        if (at > end) return false;
    }
    while (at < end) {
        if (end - at < 8) return false;
        // git must know an extension whose name starts with a small letter; `link` is a split index.
        if (!std.ascii.isUpper(bytes[at])) return false;
        const size = std.mem.readInt(u32, bytes[at + 4 ..][0..4], .big);
        at += 8;
        if (end - at < size) return false;
        at += size;
    }
    return true;
}

test "R13: settings" {
    const start = "[core]\n\trepositoryformatversion = 0\n\tfilemode = true\n\tbare = false\n\tlogallrefupdates = true\n";
    for ([_][]const u8{
        "",                                           start,                  start ++ "[remote \"origin\"]\n\turl = git@x:y.git\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n[branch \"main\"]\n\tremote = origin\n\tmerge = refs/heads/main\n",
        "# c\r\n[CORE]\r\n  IgnoreCase=true ; x\r\n", "[user]\nname = a b\n", "[extensions]\nworktreeConfig = true\n",
    }) |c| try std.testing.expect(config(c) == .sha1);
    try std.testing.expect(config("[extensions]\n\tobjectformat = sha256\n") == .sha256);
    for ([_][]const u8{
        "[core]\nfsmonitor = x\n",     "[include]\npath = x\n",                 "[includeIf \"x\"]\npath = x\n",      "[remote \"o\"]\npromisor = true\n", "[core]\nbare = true\n",      "[core]\nbare\n",
        "[core] fsmonitor = x\n",      "[core]\nabbrev = 7\\\nfsmonitor = x\n", "[core \"x\"]\nabbrev = 7\n",         "[core.x]\nabbrev = 7\n",            "[diff]\nexternal = x\n",     "[diff \"x\"]\ntextconv = x\n",
        "[filter \"x\"]\nclean = x\n", "[alias]\nstatus = x\n",                 "[submodule \"x\"]\nurl = x\n",       "fsmonitor = x\n",                   "[core\nabbrev = 7\n",        "[remote \"a\\\"b\"]\nurl = x\n",
        "\xef\xbb\xbf[core]\n",        "[core]\nabbrev = \x00\n",               "[extensions]\nobjectformat = md5\n", "[extensions]\npartialclone = o\n",  "[gpg]\nprogram = x\n",       "[core]\npager = x\n",
        "[core]\nworktree = x\n",      "[core]\nhookspath = x\n",               "[core]\nsshcommand = x\n",           "[core]\nattributesfile = x\n",      "[core]\nexcludesfile = x\n",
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
        for (0..one.len) |n| _ = index(one[0..n], want);
        const other: ObjectFormat = if (want == .sha1) .sha256 else .sha1;
        try std.testing.expect(!index(one, other));
        const link = if (want == .sha1) "160000,1111111111111111111111111111111111111111,sub" else "160000,1111111111111111111111111111111111111111111111111111111111111111,sub";
        try git(d, &.{ "git", "update-index", "--add", "--cacheinfo", link });
        const two = try d.readFileAlloc(io, ".git/index", gpa, .limited(max_index_bytes));
        defer gpa.free(two);
        try std.testing.expect(!index(two, want));
        try git(d, &.{ "git", "rm", "-q", "--cached", "sub" });
        try git(d, &.{ "git", "update-index", "--split-index" });
        const three = try d.readFileAlloc(io, ".git/index", gpa, .limited(max_index_bytes));
        defer gpa.free(three);
        try std.testing.expect(!index(three, want));
    };
}
