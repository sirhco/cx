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
    };
    for ([_]types.Tool{ .read, .edit, .web, .shell }, targets) |tool, t| {
        if (!patterns.valid(tool, pattern)) continue;
        const deny = patterns.rule(.{ .tool = tool, .pattern = pattern, .action = .deny }, t, at);
        const allow = patterns.rule(.{ .tool = tool, .pattern = pattern, .action = .allow }, t, at);
        // What may run by a rule can be refused by the same pattern.
        if (allow == .yes) try testing.expect(deny != .no);
    }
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

test "fuzz: git_index" {
    const hash: [20]u8 = @splat(0);
    const seeds = fuzz_seed.slices([_][]const u8{ "DIRC\x00\x00\x00\x02\x00\x00\x00\x00" ++ hash, "DIRC\x00\x00\x00\x02\x00\x00\x00\x00link\x00\x00\x00\x00" ++ hash });
    try testing.fuzz({}, struct {
        fn one(_: void, smith: *testing.Smith) !void {
            var buf: [2048]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            for ([_]git_repo.ObjectFormat{ .sha1, .sha256 }) |f| if (git_repo.index(bytes, f)) try testing.expectEqualStrings("DIRC", bytes[0..4]);
        }
    }.one, .{ .corpus = &(seeds ++ @import("fuzz_corpus").git_index.*) });
}
