//! Fuzz targets `permission_command`, `permission_patterns`, `git_config` and `git_index`
//! (tests/fuzz/targets.json). Commands come from the model, patterns and git's files from the
//! project.
const std = @import("std");
const command = @import("command.zig");
const danger = @import("danger.zig");
const git_repo = @import("git_repo.zig");
const lex = @import("command_lex.zig");
const patterns = @import("patterns.zig");
const types = @import("types.zig");
const fuzz_seed = @import("fuzz_seed");
const testing = std.testing;

test "fuzz: permission_command" {
    const seeds = fuzz_seed.slices([_][]const u8{
        "cat a.c | head -n 5 && ls -la 'b c' 2>/dev/null; pwd",
        "for i in a; do rm -rf \"$(x `y`)\"; done; { sudo x; } |& sh",
        "echo 'x\\' ~/y \"a\\\"b\" c\\ d 2>&1",
        "env A=1 timeout 5 bash -c 'git push -f' <<EOF\nx\nEOF",
    });
    try testing.fuzz({}, oneCommand, .{ .corpus = &(seeds ++ @import("fuzz_corpus").permission_command.*) });
}

fn oneCommand(_: void, smith: *testing.Smith) !void {
    var buf: [1024]u8 = undefined;
    const text = buf[0..smith.slice(&buf)];
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line = try command.all(a, text);
    _ = danger.ofLine(line);
    try testing.expect(line.cut or line.every.len >= line.commands.len);
    try testing.expect(line.every.len <= 2 * command.max_commands);
    // A line that is understood has the same commands for both readers, and its words, quoted
    // one by one, are read as the same words again.
    const plain = try command.plain(a, text, "/h") orelse return;
    // What `sh -c` is given may still be unclear, so not `line.parsed`.
    try testing.expectEqual(line.commands.len, plain.len);
    for (plain, line.commands) |p, l| {
        try testing.expectEqual(l.words.len, p.words.len);
        var again: std.ArrayList(u8) = .empty;
        for (p.words) |w| try again.print(a, "{s} ", .{try lex.quoteWord(a, w)});
        const read = try command.plain(a, again.items, "/h") orelse {
            // Only for a word that is no plain word in any spelling.
            if (again.items.len > command.max_plain_bytes) return;
            return error.NotPlainAgain;
        };
        try testing.expectEqual(1, read.len);
        try testing.expectEqual(p.words.len, read[0].words.len);
        for (p.words, read[0].words) |x, y| try testing.expectEqualStrings(x, y);
    }
}

test "fuzz: permission_patterns" {
    const seeds = fuzz_seed.slices([_][]const u8{
        "git push *\ngit push -f origin",
        "**/*.env\n/p/a/b.env",
        "*.a.com\nb.a.com",
        "~/x/[a-z]?\n/h/x/ab",
        "mcp__github__*\nmcp__github__list_issues",
        "mcp__g[a-z]?__*\nmcp__githubx__y",
    });
    try testing.fuzz({}, onePattern, .{ .corpus = &(seeds ++ @import("fuzz_corpus").permission_patterns.*) });
}

/// A pattern and, after the first line break, what it is compared with.
fn onePattern(_: void, smith: *testing.Smith) !void {
    var buf: [2048]u8 = undefined;
    const bytes = buf[0..smith.slice(&buf)];
    const cut = std.mem.indexOfScalar(u8, bytes, '\n') orelse return;
    const pattern = bytes[0..cut];
    const text = bytes[cut + 1 ..];
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const at: patterns.Places = .{ .root = "/p", .real_root = "/p", .home = "/h", .real_home = "/h" };
    const path = try std.mem.concat(a, u8, &.{ "/p/", text });
    const words = if (try command.plain(a, text, "/h")) |l| (if (l.len == 1) l[0].words else null) else null;
    const line = try command.all(a, text);
    const targets = [_]types.Target{
        .{ .text = "", .subject = .{ .read = .{ .given = path, .real = path, .inside = true } } },
        .{ .text = "", .subject = .{ .edit = .{ .given = text, .real = path, .inside = true } } },
        .{ .text = "", .subject = .{ .web = text } },
        .{ .text = "", .subject = .{ .command = .{ .all = line.every, .parsed = line.parsed, .plain = words, .read_only = false } } },
        .{ .text = "", .subject = .{ .mcp = text } },
    };
    for ([_]types.Tool{ .read, .edit, .web, .shell, .mcp }, targets) |tool, t| {
        if (!patterns.valid(tool, pattern)) continue;
        const deny = patterns.rule(.{ .tool = tool, .pattern = pattern, .action = .deny }, t, at);
        const allow = patterns.rule(.{ .tool = tool, .pattern = pattern, .action = .allow }, t, at);
        // What may run by a rule can be refused by the same pattern.
        if (allow == .yes) try testing.expect(deny != .no);
    }
    // C1 R16: a second form only widens what a deny or an ask matches; an allow ignores it, so
    // what it allows is what it allows as written, and a deny of the same forms refuses it.
    if (pattern.len > 0 and pattern[0] == '/') {
        const real = try std.mem.concat(a, u8, &.{ "/q", pattern });
        for ([_]types.Tool{ .read, .edit }, targets[0..2]) |tool, t| {
            if (!patterns.valid(tool, pattern)) continue;
            const one = patterns.rule(.{ .tool = tool, .pattern = pattern, .action = .deny }, t, at);
            const two = patterns.rule(.{ .tool = tool, .pattern = pattern, .real_pattern = real, .action = .deny }, t, at);
            if (one == .yes) try testing.expect(two == .yes);
            const allow = patterns.rule(.{ .tool = tool, .pattern = pattern, .real_pattern = real, .action = .allow }, t, at);
            if (allow == .yes) try testing.expect(two != .no);
            try testing.expectEqual(patterns.rule(.{ .tool = tool, .pattern = pattern, .action = .allow }, t, at), allow);
        }
    }
    // M3a R24: an approval of one MCP tool covers exactly that offered name.
    try testing.expect(patterns.approval(.{ .tool = text }, targets[4]));
    try testing.expectEqual(std.mem.eql(u8, pattern, text), patterns.approval(.{ .tool = pattern }, targets[4]));
    // What is remembered for a command covers that command, if cx understands it completely.
    if (words) |w| {
        const f = patterns.form(w);
        var t = targets[3];
        t.subject.command.operands_inside = true;
        try testing.expectEqual(line.parsed, patterns.approval(.{ .command = .{ .words = w[0..f.words], .start = f.start } }, t));
    }
}

test "fuzz: git_config" {
    const seeds = fuzz_seed.slices([_][]const u8{
        "[core]\n\trepositoryformatversion = 0\n\tbare = false\n[remote \"o\"]\n\turl = x\n",
        "[core]\n\tfsmonitor = x\n[include]\n\tpath = y\n",
    });
    try testing.fuzz({}, struct {
        fn one(_: void, smith: *testing.Smith) !void {
            var buf: [2048]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            if (git_repo.config(bytes) == null) return;
            // Nothing that starts a program is in settings that were accepted as harmless.
            var lines = std.mem.splitScalar(u8, bytes, '\n');
            while (lines.next()) |l| {
                const t = std.mem.trim(u8, l, " \t\r");
                for ([_][]const u8{ "fsmonitor", "textconv", "sshcommand", "[include", "external" }) |bad| try testing.expect(!std.ascii.startsWithIgnoreCase(t, bad));
            }
        }
    }.one, .{ .corpus = &(seeds ++ @import("fuzz_corpus").git_config.*) });
}

/// The start of an index with one file.
fn entry(comptime version: u8, comptime name: *const [3]u8) []const u8 {
    const zero: [24]u8 = @splat(0);
    return "DIRC\x00\x00\x00" ++ [_]u8{version} ++ "\x00\x00\x00\x01" ++ zero ++ "\x00\x00\x81\xa4" ++ zero[0..12] ++ zero[0..20] ++ "\x00\x03" ++
        (if (version == 4) "\x00" else "") ++ name ++ (if (version == 4) "\x00" else zero[0..7]);
}

test "fuzz: git_index" {
    const hash: [20]u8 = @splat(0);
    const seeds = fuzz_seed.slices([_][]const u8{ "DIRC\x00\x00\x00\x02\x00\x00\x00\x00" ++ hash, "DIRC\x00\x00\x00\x02\x00\x00\x00\x00link\x00\x00\x00\x00" ++ hash, entry(2, "a/b") ++ hash, entry(4, "a/b") ++ hash, entry(2, "../") ++ hash, entry(4, "../") ++ hash });
    try testing.fuzz({}, struct {
        fn one(_: void, smith: *testing.Smith) !void {
            var buf: [2048]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            for ([_]git_repo.ObjectFormat{ .sha1, .sha256 }) |f| if (git_repo.index(bytes, f)) {
                try testing.expectEqualStrings("DIRC", bytes[0..4]);
                try namesStay(bytes, if (f == .sha1) 20 else 32);
            };
        }

        /// Reads the names once more, in another way.
        fn namesStay(bytes: []const u8, hash_len: usize) !void {
            var r: std.Io.Reader = .fixed(bytes);
            _ = try r.take(4);
            const version = try r.takeInt(u32, .big);
            const count = try r.takeInt(u32, .big);
            var name: std.ArrayList(u8) = .empty;
            defer name.deinit(testing.allocator);
            for (0..count) |_| {
                const start = r.seek;
                _ = try r.take(40 + hash_len);
                if (try r.takeInt(u16, .big) & 0x4000 != 0) _ = try r.take(2);
                if (version == 4) {
                    var b = try r.takeByte();
                    var gone: usize = b & 0x7f;
                    while (b & 0x80 != 0) {
                        b = try r.takeByte();
                        gone = ((gone + 1) << 7) | (b & 0x7f);
                    }
                    name.shrinkRetainingCapacity(name.items.len - gone);
                } else name.clearRetainingCapacity();
                try name.appendSlice(testing.allocator, (try r.takeDelimiter(0)).?);
                if (version != 4) while ((r.seek - start) % 8 != 0) {
                    _ = try r.takeByte();
                };
                try testing.expect(name.items.len <= 4096);
                const clean = try std.fs.path.resolvePosix(testing.allocator, &.{ "/p", name.items });
                defer testing.allocator.free(clean);
                try testing.expect(clean.len == "/p/".len + name.items.len and std.mem.endsWith(u8, clean, name.items));
                var lower: [4096]u8 = undefined;
                for ([_][]const u8{ "/.git/", "/.git" }, [_]bool{ false, true }) |part, at_end| {
                    const low = std.ascii.lowerString(&lower, clean[2..][0..@min(clean.len - 2, lower.len)]);
                    try testing.expect(!(if (at_end) std.mem.endsWith(u8, low, part) else std.mem.indexOf(u8, low, part) != null));
                }
            }
        }
    }.one, .{ .corpus = &(seeds ++ @import("fuzz_corpus").git_index.*) });
}
