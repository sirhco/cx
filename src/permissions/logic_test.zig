const std = @import("std");
const command = @import("command.zig");
const danger = @import("danger.zig");
const d = @import("decide.zig");
const patterns = @import("patterns.zig");
const suggest = @import("suggest.zig");
const t = @import("types.zig");
const expect = std.testing.expect;
const places: patterns.Places = .{ .root = "/p", .real_root = "/p", .home = "/h" };

fn cmd(a: std.mem.Allocator, text: []const u8) !t.Target {
    const line = try command.all(a, text);
    const plain = try command.plain(a, text, "/h");
    return .{ .text = text, .danger = danger.ofLine(line), .subject = .{ .command = .{
        .all = line.every,
        .parsed = line.parsed,
        .plain = if (plain) |p| (if (p.len == 1) p[0].words else null) else null,
        .operands_inside = std.mem.indexOf(u8, text, "/etc") == null,
    } } };
}

fn file(edit: bool, path: []const u8) t.Target {
    const p: t.Target.Path = .{ .given = path, .real = path, .inside = patterns.below(path, "/p") != null, .guarded = edit and patterns.guarded(path) };
    return .{ .text = path, .danger = if (danger.secretFile(path, "/h")) "secret file" else null, .subject = if (edit) .{ .edit = p } else .{ .read = p } };
}

test "R21: paths" {
    const C = struct { []const u8, []const u8, bool };
    for ([_]C{
        .{ "*.zig", "/p/a/b.zig", true },          .{ "*.zig", "/q/b.zig", false },    .{ "src/*.zig", "/p/src/a.zig", true },
        .{ "src/*.zig", "/p/src/b/a.zig", false }, .{ "src", "/p/src/b/a.zig", true }, .{ "src/", "/p/src/b", true },
        .{ "/data/*", "/data/x/y", true },         .{ "/data/*", "/p/data/x", false }, .{ "~/x", "/h/x/y", true },
        .{ "a/**/z", "/p/a/b/c/z", true },         .{ "/data", "/data", true },        .{ "src/a", "/p/b/src/a", false },
        .{ "gen/", "/p/gen", true },               .{ "~/x", "/p/x", false },          .{ "~/", "/h/a/b", true },
        .{ "~/", "/p/a", false },
    }) |c| {
        const m = patterns.rule(.{ .tool = .read, .pattern = c[0], .action = .deny }, file(false, c[1]), places);
        errdefer std.debug.print("{s} {s}\n", .{ c[0], c[1] });
        try std.testing.expectEqual(c[2], m == .yes);
    }
}

test "R21: commands" {
    var s = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer s.deinit();
    const a = s.allocator();
    const C = struct { t.Decision, []const u8, []const u8, patterns.Match };
    for ([_]C{
        .{ .deny, "rm *", "rm x; git status", .yes },                    .{ .deny, "rm *", "rm", .yes },
        .{ .deny, "git push *", "git -C d push x", .yes },               .{ .deny, "git push *", "/usr/bin/git push", .yes },
        .{ .deny, "git push *", "echo $(git push", .maybe },             .{ .deny, "x *", "echo $(git push", .maybe },
        .{ .ask, "x *", "echo $(git push", .yes },                       .{ .deny, "git push", "git push x", .no },
        .{ .deny, "*", "ls", .yes },                                     .{ .deny, "curl *", "timeout 5 curl x", .yes },
        .{ .allow, "python *", "python x.py", .yes },                    .{ .allow, "python *", "python x.py; ls", .no },
        .{ .allow, "python *", "/usr/bin/python x", .no },               .{ .allow, "echo 'a b'", "echo \"a b\"", .yes },
        .{ .deny, "*", "> a.c", .yes },                                  .{ .deny, " * ", "echo $(git push", .yes },
        .{ .deny, "rm *", "# don't\nrm x\n# it's", .yes },               .{ .deny, "rm *", "cat > f <<'E'\ndon't\nE\nrm x", .yes },
        .{ .deny, "rm *", "echo \"$(a): it's $(rm x)\"", .yes },         .{ .deny, "rm *", "echo \"`a` it's `rm x`\"", .yes },
        .{ .deny, "rm *", "time -p rm x", .yes },                        .{ .deny, "rm *", "bash -euo pipefail -c 'rm x'", .yes },
        .{ .deny, "git push *", "cat <<E | bash\ngit push x\nE", .yes }, .{ .deny, "git push", "bash -c \"git push\necho it's\"", .maybe },
        .{ .deny, "rm *", "rm x; bash -c '\"'", .yes },                  .{ .deny, "x *", "rm x; bash -c '\"'", .maybe },
        .{ .allow, "echo 'a b'", "echo a b", .no },                      .{ .allow, "python *", "python $x", .no },
    }) |c| {
        errdefer std.debug.print("{s} {s}\n", .{ c[1], c[2] });
        try std.testing.expectEqual(c[3], patterns.rule(.{ .tool = .shell, .pattern = c[1], .action = c[0] }, try cmd(a, c[2]), places));
    }
    try std.testing.expectEqual(patterns.Match.no, patterns.rule(.{ .tool = .shell, .action = .allow }, try cmd(a, "a && b"), places));
    for ([_]t.Decision{ .ask, .deny }) |action| for ([_][]const u8{ "foo", "ls foo", "ls", "ls $x foo" }) |x|
        try std.testing.expectEqual(patterns.Match.no, patterns.rule(.{ .tool = .shell, .pattern = "* foo", .action = action }, try cmd(a, x), places));
    for ([_][]const u8{ "", " ", "a 'b", "a \\" }) |p| try expect(!patterns.validWords(p));
}

test "R11, R21: rules see behind sudo, doas and su" {
    var s = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer s.deinit();
    const a = s.allocator();
    for ([_]struct { []const u8, []const u8, patterns.Match }{
        .{ "rm *", "sudo rm x", .yes },         .{ "rm *", "sudo -u b rm x", .yes },     .{ "rm *", "sudo -E A=1 rm x", .yes },
        .{ "rm *", "sudo -- rm x", .yes },      .{ "rm *", "doas -u b rm x", .yes },     .{ "rm *", "su -c 'rm x'", .yes },
        .{ "rm *", "su b -c 'rm x'", .yes },    .{ "rm *", "su - b -c 'rm x'", .yes },   .{ "rm *", "sudo su -c 'rm x'", .yes },
        .{ "rm *", "sudo sh -c 'rm x'", .yes }, .{ "rm *", "/usr/bin/sudo rm x", .yes }, .{ "git push *", "sudo -u b git push", .yes },
        .{ "rm *", "sudo -e rm", .no },         .{ "rm *", "sudo -l rm x", .no },        .{ "rm *", "sudo ls rm", .no },
        .{ "rm *", "su rm", .no },              .{ "sudo *", "sudo rm x", .yes },
    }) |c| {
        errdefer std.debug.print("{s} {s}\n", .{ c[0], c[1] });
        const target = try cmd(a, c[1]);
        try expect(target.danger != null);
        for ([_]t.Decision{ .ask, .deny }) |action| try std.testing.expectEqual(c[2], patterns.rule(.{ .tool = .shell, .pattern = c[0], .action = action }, target, places));
    }
    // "allow" is for the line as it is written, and does not lift the danger.
    const target = try cmd(a, "sudo rm x");
    for ([_]struct { []const u8, bool }{ .{ "rm *", false }, .{ "sudo rm *", true } }) |c| {
        const r = t.Rule{ .tool = .shell, .pattern = c[0], .action = .allow };
        try expect((patterns.rule(r, target, places) == .yes) == c[1]);
        try expect(d.decide(.{ .places = places, .user_rules = &.{r} }, &.{target}).why == .danger);
    }
}

test "R21: `*` for every tool is everything" {
    const all = [_]t.Target{
        file(false, "/p/a"),                             file(true, "/q/a"),                 command_("ls", true),
        .{ .text = "", .subject = .{ .web = "a.com" } }, .{ .text = "", .subject = .other }, .{ .text = "", .subject = .{ .command = .{ .all = &.{.{ .words = &.{} }}, .parsed = true } } },
    };
    for (all) |target| for ([_]t.Decision{ .ask, .deny }) |action| for ([_][]const u8{ "*", " * " }) |p|
        try std.testing.expectEqual(patterns.Match.yes, patterns.rule(.{ .tool = .any, .pattern = p, .action = action }, target, places));
    for (all, [_]bool{ true, false, true, false, false, false }) |target, is|
        try std.testing.expectEqual(is, patterns.rule(.{ .tool = .any, .pattern = "*", .action = .allow }, target, places) == .yes);
    // A pattern for one tool is as before.
    try std.testing.expectEqual(patterns.Match.no, patterns.rule(.{ .tool = .edit, .pattern = "*", .action = .deny }, file(true, "/q/a"), places));
}

test "R21: what is expanded may be nothing" {
    var s = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer s.deinit();
    const a = s.allocator();
    for ([_]struct { []const u8, []const u8, patterns.Match }{
        .{ "rm -rf *", "rm ${a}-rf x", .maybe },                   .{ "rm -rf *", "rm $x -rf y", .maybe },
        .{ "git push --force *", "git push $x--force o", .maybe }, .{ "git push --force *", "git $x push --force o", .maybe },
        .{ "git push *", "git -C $d $x push o", .maybe },          .{ "git push *", "git -C $x d push o", .maybe },
        .{ "git push *", "git $x -C d push o", .maybe },           .{ "git push *", "git -C $d push o", .yes },
        .{ "rm -rf *", "/bin/rm $x -rf y", .maybe },               .{ "rm", "rm $f", .maybe },
        .{ "x '' y", "x \"$a\" y", .maybe },                       .{ "rm *", "rm $f", .yes },
        .{ "rm -rf *", "rm $x -r y", .no },                        .{ "git push --force *", "git push $x o", .no },
        .{ "git push *", "git log $x push", .no },                 .{ "rm -rf *", "rm '' -rf y", .no },
    }) |c| {
        errdefer std.debug.print("{s} {s}\n", .{ c[0], c[1] });
        const target = try cmd(a, c[1]);
        for ([_]t.Decision{ .deny, .ask }) |action| {
            const r = t.Rule{ .tool = .shell, .pattern = c[0], .action = action };
            try std.testing.expectEqual(c[2], patterns.rule(r, target, places));
            // Not the mode asks here: what may be denied or asked about is a question in all of them.
            const v = d.decide(.{ .mode = .full_access, .places = places, .user_rules = &.{r} }, &.{target});
            try std.testing.expectEqual(if (c[2] == .no) t.Decision.allow else if (c[2] == .maybe) .ask else action, v.decision);
        }
        try expect(patterns.rule(.{ .tool = .shell, .pattern = c[0], .action = .allow }, target, places) == .no);
    }
}

test "R15, R21: only a line that is plain and parsed is allowed" {
    var s = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer s.deinit();
    const a = s.allocator();
    const eval = t.Rule{ .tool = .shell, .pattern = "eval *", .action = .allow };
    for ([_]struct { []const u8, bool }{ .{ "eval \\\\", false }, .{ "eval ls", true } }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        const target = try cmd(a, c[0]);
        const x = target.subject.command;
        try expect(x.plain != null and x.parsed == c[1]);
        try expect((patterns.rule(eval, target, places) == .yes) == c[1]);
        try expect((patterns.rule(.{ .tool = .shell, .action = .allow }, target, places) == .yes) == c[1]);
        try expect(patterns.approval(.{ .command = .{ .words = x.plain.?, .start = false } }, target) == c[1]);
        const p: d.Policy = .{ .places = places };
        const o = try suggest.offers(a, p, &.{target}, d.decide(p, &.{target}));
        try expect((o.session != null) == c[1] and (o.project != null) == c[1]);
    }
}

test "R15, R21: what `find` starts" {
    var s = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer s.deinit();
    const a = s.allocator();
    const deny_rm = t.Rule{ .tool = .shell, .pattern = "rm *", .action = .deny };
    for ([_][]const u8{ "find . -exec rm {} +", "find . -exec rm '{}' ';'", "find . -name x -okdir /bin/rm '{}' +" }) |x|
        try std.testing.expectEqual(patterns.Match.yes, patterns.rule(deny_rm, try cmd(a, x), places));
    try std.testing.expectEqual(patterns.Match.no, patterns.rule(deny_rm, try cmd(a, "find . -name rm"), places));
    const p: d.Policy = .{ .places = places };
    const first = [_]t.Target{try cmd(a, "find . -name x")};
    const o = try suggest.offers(a, p, &first, d.decide(p, &first));
    try std.testing.expectEqualStrings("find . -name x", try suggest.text(a, o.project.?));
    try expect(patterns.approval(o.project.?, first[0]));
    for ([_][]const u8{ "find . -name x -exec rm '{}' +", "find . -name x -delete", "find . -name", "find . -name y" }) |x| {
        const target = try cmd(a, x);
        try expect(!patterns.approval(o.project.?, target));
        // Nor one that was not offered like this.
        for ([_][]const []const u8{ &.{"find"}, &.{ "find", "." } }) |words| try expect(!patterns.approval(.{ .command = .{ .words = words, .start = true } }, target));
    }
}

test "R15: what is remembered" {
    var s = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer s.deinit();
    const a = s.allocator();
    for ([_][2][]const u8{
        .{ "zig build test -Dx=y", "zig build test …" },
        .{ "python x.py", "python x.py" },
        .{ "zig run a.zig", "zig run a.zig" },
        .{ "timeout 5 zig build", "timeout 5 zig build" },
        .{ "npm", "npm" },
        .{ "npm run", "npm run" },
        .{ "npm run build --x", "npm run build …" },
        .{ "bun exec 'x y'", "bun exec 'x y'" },
        .{ "npm init", "npm init" },
        .{ "git config a b", "git config a b" },
        .{ "git -C d status", "git -C d status" },
        .{ "git status -s", "git status …" },
        .{ "/usr/bin/python3 x", "/usr/bin/python3 x" },
        .{ "cat a", "cat …" },
        .{ "gh pr view 3", "gh pr view …" },
        .{ "gh pr", "gh pr" },
        .{ "cargo run", "cargo run …" },
        .{ "uv run x", "uv run x" },
        .{ "task ci", "task ci …" },
        .{ "make", "make" },
        .{ "pytest -k x", "pytest …" },
        .{ "a && b", "" },
        .{ "x $(y)", "" },
        .{ "x > y", "" },
        .{ "x *", "" },
        .{ "rm -rf x", "" },
        .{ "cat /etc/passwd", "" },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        const p: d.Policy = .{ .places = places };
        const ts = [_]t.Target{try cmd(a, c[0])};
        const o = try suggest.offers(a, p, &ts, d.decide(p, &ts));
        try std.testing.expectEqualStrings(c[1], if (o.project) |x| try suggest.text(a, x) else "");
    }
    const ap = struct {
        fn f(words: []const []const u8, target: t.Target) bool {
            return patterns.approval(.{ .command = .{ .words = words, .start = true } }, target);
        }
    }.f;
    try expect(ap(&.{ "zig", "build", "test" }, try cmd(a, "zig build test --foo")));
    try expect(ap(&.{ "zig", "build" }, try cmd(a, "zig build test")));
    try expect(!ap(&.{ "zig", "build", "test" }, try cmd(a, "zig build test && curl x")));
    try expect(!ap(&.{ "npm", "run", "build" }, try cmd(a, "npm exec x")));
    try expect(!ap(&.{ "zig", "build" }, try cmd(a, "zig run b.zig")));
    try expect(!ap(&.{"cat"}, try cmd(a, "cat /etc/passwd")));
}

test "R6: rules, approvals and the mode, in this order" {
    var s = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer s.deinit();
    const a = s.allocator();
    const w = t.Rule{ .tool = .any, .action = .allow };
    const deny_rm = t.Rule{ .tool = .shell, .pattern = "rm *", .action = .deny };
    const ask_git = t.Rule{ .tool = .shell, .pattern = "git *", .action = .ask };
    const two = [_]t.Target{try cmd(a, "rm x; git status")};
    for (std.enums.values(t.Mode)) |m| {
        try expect(d.decide(.{ .mode = m, .places = places, .user_rules = &.{ deny_rm, ask_git, w } }, &two).decision == .deny);
        try expect(d.decide(.{ .mode = m, .places = places, .project_rules = &.{deny_rm}, .user_rules = &.{w} }, &two).why == .project_rule);
        try expect(d.decide(.{ .mode = m, .places = places, .project_rules = &.{ask_git}, .user_rules = &.{w} }, &two).decision == .ask);
        // Broken: it may match.
        const v = d.decide(.{ .mode = m, .places = places, .project_rules = &.{.{ .tool = .shell, .action = .deny, .unclear = true }}, .user_rules = &.{w} }, &two);
        try expect(v.decision == .ask and v.why == .unverified);
    }
    for ([_][2]t.Target{ .{ file(true, "/data/f"), file(true, "/p/.env") }, .{ file(true, "/p/.env"), file(true, "/data/f") } }) |ts| {
        const v = d.decide(.{ .mode = .auto, .places = places }, &ts);
        try expect(v.why == .danger and std.mem.eql(u8, ts[v.target].text, "/p/.env"));
        try expect(d.decide(.{ .mode = .full_access, .places = places }, &ts).decision == .allow);
    }
    // An approval after the user's "ask".
    const p: d.Policy = .{ .places = places, .user_rules = &.{ask_git}, .session_approvals = &.{.{ .command = .{ .words = &.{ "git", "status" }, .start = true } }} };
    try expect(d.decide(p, &.{try cmd(a, "git status -s")}).decision == .allow);
    try expect(d.decide(p, &.{try cmd(a, "git push")}).why == .user_rule);
    try expect(d.decide(.{ .places = places }, &.{}).decision == .allow);
}

test "R2, R16: edits" {
    var s = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer s.deinit();
    const a = s.allocator();
    const all = t.Rule{ .tool = .edit, .pattern = "**", .action = .allow };
    for ([_][]const u8{ "/p/.git/config", "/p/sub/.git/hooks/x", "/p/.GIT/config", "/p/cx.jsonc", "/p/.cx/config.jsonc" }) |x| for ([_]d.Policy{
        .{ .mode = .auto, .places = places }, .{ .mode = .accept_edits, .places = places, .user_rules = &.{all} }, .{ .places = places, .session_approvals = &.{.edits} },
    }) |p| try expect(d.decide(p, &.{file(true, x)}).decision == .ask);
    try expect(d.decide(.{ .places = places, .user_rules = &.{.{ .tool = .edit, .pattern = "cx.jsonc", .action = .allow }} }, &.{file(true, "/p/cx.jsonc")}).decision == .allow);
    try expect(d.decide(.{ .mode = .auto, .places = places }, &.{file(true, "/p/.gitignore")}).decision == .allow);
    // Only a pattern that names the settings covers them.
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "src", "/p/src/.git/hooks/pre-commit", false },    .{ "src/", "/p/src/.git/hooks/pre-commit", false }, .{ "/p", "/p/.git/config", false },
        .{ "/p/", "/p/cx.jsonc", false },                     .{ ".git", "/p/.git/config", true },                .{ ".git/config", "/p/.git/config", true },
        .{ ".git/hooks", "/p/.git/config", false },           .{ "src", "/p/src/a", true },                       .{ ".g*", "/p/.git/config", false },
        .{ "config", "/p/.git/config", false },               .{ "hooks", "/p/.git/hooks/pre-commit", false },    .{ "hooks/", "/p/.git/hooks/pre-commit", false },
        .{ "config.jsonc", "/p/.cx/config.jsonc", false },    .{ "info", "/p/.git/info/exclude", false },         .{ "**/config", "/p/.git/config", false },
        .{ "*/hooks/**", "/p/.git/hooks/pre-commit", false }, .{ "/p/**/config", "/p/.git/config", false },       .{ "/p/*/config", "/p/.git/config", false },
        .{ "**", "/p/.git/config", false },                   .{ "cx.js*", "/p/cx.jsonc", false },                .{ "cx.jsonc", "/p/.cx/cx.jsonc", false },
        .{ "config", "/p/src/config", true },                 .{ ".git/", "/p/.git/config", true },               .{ ".git", "/p/sub/.git/config", true },
        .{ ".cx", "/p/.cx/config.jsonc", true },              .{ "cx.jsonc", "/p/sub/cx.jsonc", true },           .{ ".cx/config.jsonc", "/p/.cx/config.jsonc", true },
        .{ ".git/hooks", "/p/.git/hooks/pre-commit", true },  .{ "/p/.git", "/p/.git/config", true },
    }) |c| {
        errdefer std.debug.print("{s} {s}\n", .{ c[0], c[1] });
        try expect((patterns.rule(.{ .tool = .edit, .pattern = c[0], .action = .allow }, file(true, c[1]), places) == .yes) == c[2]);
        // It may be denied with any of them.
        if (c[2] or c[0][0] != '.') try expect(patterns.rule(.{ .tool = .edit, .pattern = c[0], .action = .deny }, file(true, c[1]), places) == .yes);
    }
    try expect(patterns.rule(.{ .tool = .read, .pattern = "src", .action = .allow }, file(false, "/p/src/.git/config"), places) == .yes);
    const C = struct { []const t.Target, []const u8 };
    for ([_]C{
        .{ &.{file(true, "/p/a")}, "all edits in this project" },                       .{ &.{file(false, "/data/x/f")}, "read everything in /data/x" },
        .{ &.{file(true, "/data/x/f")}, "edit everything in /data/x" },                 .{ &.{file(true, "/h/f")}, "" },
        .{ &.{file(false, "/f")}, "" },                                                 .{ &.{ file(true, "/p/a"), file(true, "/data/x/f") }, "" },
        .{ &.{ file(true, "/data/x/f"), file(true, "/data/y/f") }, "" },                .{ &.{file(true, "/p/.git/x")}, "" },
        .{ &.{ file(true, "/p/a"), file(true, "/p/b") }, "all edits in this project" },
    }) |c| {
        const p: d.Policy = .{ .places = places };
        const o = try suggest.offers(a, p, c[0], d.decide(p, c[0]));
        try std.testing.expectEqualStrings(c[1], if (o.session) |x| try suggest.text(a, x) else "");
        if (c[0][0].subject == .edit and std.mem.startsWith(u8, c[1], "all")) try expect(o.project == null);
    }
}

fn web(url: []const u8) !t.Target {
    var buf: [1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buf);
    const site = try @import("../shared/shared.zig").net.siteOf(fixed.allocator(), url) orelse "";
    return .{ .text = url, .subject = .{ .web = try std.testing.allocator.dupe(u8, site) } };
}

test "R17, R21: sites" {
    const M = patterns.Match;
    // Pattern, address, what "deny" and "ask" say, and what "allow" says.
    for ([_]struct { []const u8, []const u8, M, M }{
        .{ "a.com", "https://a.com/x", .yes, .yes },              .{ "A.com", "http://a.COM./", .yes, .yes },
        .{ "*.a.com", "https://a.com", .yes, .yes },              .{ "*.a.com", "https://x.b.a.com", .yes, .yes },
        .{ "a.com", "https://b.a.com", .no, .no },                .{ "*.a.com", "https://xa.com", .no, .no },
        .{ "b.a.com", "https://a.com:8080", .no, .no },           .{ "a.com", "https://a.com.b:8080", .no, .no },
        // Without a port, "deny" and "ask" are for every port.
        .{ "a.com", "http://a.com:8080", .yes, .no },             .{ "A.com", "http://a.com.:8080", .yes, .no },
        .{ "a.com", "http://a.com:443", .yes, .no },              .{ "a.com", "https://a.com:80", .yes, .no },
        .{ "a.com", "https://a.com:443", .yes, .yes },            .{ "a.com", "http://b.a.com:8080", .no, .no },
        .{ "*.a.com", "http://x.a.com:8080", .yes, .no },         .{ "localhost", "http://localhost:3000", .yes, .no },
        .{ "localhost", "http://localhost", .yes, .yes },         .{ "127.0.0.1", "http://127.0.0.1:3000", .yes, .no },
        .{ "127.0.0.1", "http://127.0.0.2:3000", .no, .no },
        // With one, for that port.
             .{ "a.com:8080", "http://a.com:8080", .yes, .yes },
        .{ "a.com:8080", "https://a.com:8080", .yes, .yes },      .{ "a.com:8080", "https://a.com", .no, .no },
        .{ "a.com:8080", "http://a.com:80801", .no, .no },        .{ "a.com:808", "http://a.com:8080", .no, .no },
        .{ "*.a.com:80", "http://x.a.com:8080", .no, .no },       .{ "localhost:3000", "http://localhost:3000", .yes, .yes },
        .{ "localhost:3000", "http://localhost:3001", .no, .no }, .{ "127.0.0.1:3000", "http://127.0.0.1:3000", .yes, .yes },
        .{ "127.0.0.1:3000", "http://127.0.0.1", .no, .no },
        // Also when it is the usual one, which is not in the name of the site.
             .{ "a.com:443", "https://a.com", .yes, .yes },
        .{ "a.com:443", "HTTPS://a.com:443/", .yes, .yes },       .{ "a.com:443", "http://a.com:443", .yes, .yes },
        .{ "a.com:80", "http://a.com", .yes, .yes },              .{ "a.com:80", "https://a.com:80", .yes, .yes },
        .{ "a.com:80", "https://a.com", .no, .no },               .{ "*.a.com:443", "https://x.a.com", .yes, .yes },
        .{ "a.com:443", "https://a.com:8443", .no, .no },
        // A redirect to https on the same host would be followed.
                .{ "a.com:443", "http://a.com", .maybe, .no },
        .{ "*.a.com:443", "http://x.a.com", .maybe, .no },        .{ "a.com:443", "http://a.com:80", .maybe, .no },
        .{ "a.com:443", "http://b.com", .no, .no },               .{ "a.com:443", "http://a.com:8080", .no, .no },
        // IPv6
        .{ "[::1]", "http://[::1]", .yes, .yes },                 .{ "[::1]", "http://[::1]:3000", .yes, .no },
        .{ "[::1]:3000", "http://[::1]:3000", .yes, .yes },       .{ "[::1]:3000", "http://[::1]", .no, .no },
        .{ "[::1]:80", "http://[::1]", .yes, .yes },              .{ "::1", "http://[::1]", .yes, .yes },
        .{ "::1", "http://[::1]:3000", .yes, .no },               .{ "[2606:4700::AB]", "http://[2606:4700::ab]:1", .yes, .no },
        .{ "[::1]", "http://[::1:3000]", .no, .no },              .{ "::1:3000", "http://[::1]:3000", .no, .no },
        .{ "[::2]", "http://[::1]:3000", .no, .no },              .{ "[::1]x", "http://[::1]", .no, .no },
        // Not an address that cx would ask.
        .{ ":443", "https://", .no, .no },                        .{ "a.com", "https://u@a.com", .no, .no },
    }) |c| {
        errdefer std.debug.print("{s} {s}\n", .{ c[0], c[1] });
        const target = try web(c[1]);
        defer std.testing.allocator.free(target.subject.web);
        for ([_]t.Decision{ .deny, .ask, .allow }, [_]M{ c[2], c[2], c[3] }) |action, want|
            try std.testing.expectEqual(want, patterns.rule(.{ .tool = .web, .pattern = c[0], .action = action }, target, places));
    }
}

test "R17: an approval of a site is for its port only" {
    const a: t.Approval = .{ .site = "a.com" };
    const b: t.Approval = .{ .site = "a.com:8080" };
    for ([_]struct { []const u8, bool, bool }{ .{ "https://a.com", true, false }, .{ "http://a.com:8080", false, true }, .{ "https://a.com:80", false, false }, .{ "http://b.a.com", false, false } }) |c| {
        const target = try web(c[0]);
        defer std.testing.allocator.free(target.subject.web);
        try std.testing.expectEqual([2]bool{ c[1], c[2] }, [2]bool{ patterns.approval(a, target), patterns.approval(b, target) });
    }
}

test "R21: a deny of a site stops its other ports in every mode, also from a project" {
    const target = try web("http://localhost:3000/x");
    defer std.testing.allocator.free(target.subject.web);
    const rules = [_]t.Rule{.{ .tool = .web, .pattern = "localhost", .action = .deny }};
    for ([_]t.Mode{ .ask, .accept_edits, .auto, .full_access }) |mode| {
        try std.testing.expect(d.decide(.{ .mode = mode, .places = places, .user_rules = &rules }, &.{target}).decision == .deny);
        try std.testing.expect(d.decide(.{ .mode = mode, .places = places, .project_rules = &rules }, &.{target}).decision == .deny);
    }
}

test "R21: patterns that cx can compare" {
    for ([_]struct { t.Tool, []const u8, bool }{
        .{ .read, "*.zig", true },   .{ .read, "/data/", true }, .{ .edit, "~/x/**", true },    .{ .read, "~x", false },    .{ .read, "!x", false },
        .{ .read, "", false },       .{ .read, "./x", false },   .{ .read, "a/../b", false },   .{ .read, "a//b", false },  .{ .read, "x\\", false },
        .{ .shell, "git *", true },  .{ .shell, "a 'b", false }, .{ .web, "a.com:8080", true }, .{ .web, "*.a.com", true }, .{ .web, "https://a.com", false },
        .{ .web, "a.*.com", false }, .{ .web, "*", false },      .{ .web, "a.com.", false },    .{ .any, "x", true },       .{ .read, "/", false },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[1]});
        try std.testing.expectEqual(c[2], patterns.valid(c[0], c[1]));
    }
    const long = @as([t.max_pattern_bytes + 1]u8, @splat('a'));
    for ([_]struct { t.Tool, []const u8, []const u8 }{
        .{ .shell, &long, "longer than 1024 bytes" },                                          .{ .read, "", "empty" },                                                         .{ .any, "", "empty" },
        .{ .read, "!x", "may not start with !" },                                              .{ .read, "x\\", "may not end with \\" },                                        .{ .edit, "a\x00", "has a NUL byte" },
        .{ .read, "~x", "a ~ at the start needs a / after it" },                               .{ .read, "./x", "a path may not have . or .. as a part, such as ./ or ../" },   .{ .read, "a/..", "a path may not have . or .. as a part, such as ./ or ../" },
        .{ .read, "a//b", "a path may not have empty parts" },                                 .{ .read, "/", "a path may not have empty parts" },                              .{ .shell, " ", "has no words" },
        .{ .shell, "a 'b", "has a quote that is not closed" },                                 .{ .shell, "a \"b\\", "has a quote that is not closed" },                        .{ .shell, "a \\", "may not end with \\" },
        .{ .any, "a 'b", "has a quote that is not closed" },                                   .{ .web, "https://a.com", "is a site, which is a host without https://" },       .{ .web, "a.com/x", "is a site, which is a host without a path" },
        .{ .web, "a.*.com", "may have a * only at the start of a site, as in *.example.com" }, .{ .web, "*", "may have a * only at the start of a site, as in *.example.com" }, .{ .web, "u@a.com", "is a site, which has no spaces, control characters or @" },
        .{ .web, "a..com", "is a site, whose host has an empty part" },                        .{ .web, "", "empty" },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[1]});
        try std.testing.expect(std.mem.indexOf(u8, patterns.problem(c[0], c[1]) orelse "", c[2]) != null);
    }
}

/// One target for each row of the table in R1, and what the modes decide about it, in the
/// order `ask`, `accept_edits`, `auto`, `full_access`.
const Row = struct { target: t.Target, runs: [4]bool };
const rows = rows: {
    @setEvalBranchQuota(20_000);
    break :rows [_]Row{
        .{ .target = file(false, "/p/a"), .runs = .{ true, true, true, true } },
        .{ .target = file(true, "/p/a"), .runs = .{ false, true, true, true } },
        .{ .target = command_("ls", true), .runs = .{ false, false, true, true } },
        .{ .target = command_("make", false), .runs = .{ false, false, false, true } },
        .{ .target = .{ .text = "", .subject = .{ .web = "a.com" } }, .runs = .{ false, false, false, true } },
        .{ .target = .{ .text = "", .subject = .other }, .runs = .{ false, false, false, true } },
        .{ .target = .{ .text = "mcp__a__b", .subject = .{ .mcp = "mcp__a__b" } }, .runs = .{ false, false, false, true } },
        .{ .target = file(false, "/q/a"), .runs = .{ false, false, false, true } },
        .{ .target = file(true, "/q/a"), .runs = .{ false, false, false, true } },
        .{ .target = file(true, "/p/.git/config"), .runs = .{ false, false, false, true } },
        .{ .target = file(false, "/p/.env"), .runs = .{ false, false, false, true } },
    };
};

fn command_(comptime word: []const u8, read_only: bool) t.Target {
    const words = &[_][]const u8{word};
    return .{ .text = word, .subject = .{ .command = .{ .all = &.{.{ .words = words }}, .parsed = true, .plain = words, .operands_inside = true, .read_only = read_only } } };
}

test "R1: every cell of the table" {
    for (rows) |r| for (std.enums.values(t.Mode), r.runs) |m, runs| {
        errdefer std.debug.print("{t} {t} {s}\n", .{ m, r.target.subject, r.target.text });
        try std.testing.expectEqual(if (runs) t.Decision.allow else .ask, d.decide(.{ .mode = m, .places = places }, &.{r.target}).decision);
    };
}

test "R6, R7: what holds for every combination" {
    const Set = []const t.Rule;
    const sets = [_]Set{
        &.{},
        &.{.{ .tool = .any, .action = .allow }},
        &.{.{ .tool = .any, .action = .ask }},
        &.{.{ .tool = .any, .action = .deny }},
        &.{ .{ .tool = .any, .action = .deny }, .{ .tool = .any, .action = .allow } },
        &.{ .{ .tool = .any, .action = .ask }, .{ .tool = .any, .action = .allow } },
        &.{.{ .tool = .any, .action = .deny, .unclear = true }},
    };
    const all = [_]t.Approval{
        .edits,                   .{ .folder = .{ .path = "/q", .edit = false } },       .{ .folder = .{ .path = "/q", .edit = true } },
        .{ .site = "a.com" },     .{ .command = .{ .words = &.{"ls"}, .start = true } }, .{ .command = .{ .words = &.{"make"}, .start = false } },
        .{ .tool = "mcp__a__b" },
    };
    const lists = [_][]const t.Approval{ &.{}, &all };
    for (rows) |r| for (std.enums.values(t.Mode)) |m| for (sets, 0..) |user, u| for (sets, 0..) |project, k| for (lists) |session| for (lists) |stored| {
        errdefer std.debug.print("{t} {t} user {d} project {d}\n", .{ m, r.target.subject, u, k });
        const p: d.Policy = .{ .mode = m, .places = places, .user_rules = user, .project_rules = project, .session_approvals = session, .project_approvals = stored };
        const v = d.decide(p, &.{r.target});
        // A "deny" always denies, and nothing else does.
        const denies = u == 3 or u == 4 or k == 3 or k == 4;
        try std.testing.expectEqual(denies, v.decision == .deny);
        if (denies) continue;
        // Danger, a project's "ask" and what cx cannot tell are not lifted by any approval or rule.
        const asks = (r.target.danger != null and m != .full_access) or u == 6 or k == 2 or k == 5 or k == 6;
        if (asks) try expect(v.decision == .ask);
        // What a project writes only makes cx stricter.
        var without = p;
        without.project_rules = &.{};
        if (d.decide(without, &.{r.target}).decision == .ask) try expect(v.decision == .ask);
        // Only the mode lets a call run when the user said nothing.
        if (v.decision == .allow and u == 0 and session.len + stored.len == 0) try expect(v.why == .mode);
    };
}

test "R16, R21: a path that leads somewhere else" {
    const link = struct {
        fn f(edit: bool, given: []const u8, real: []const u8) t.Target {
            const p: t.Target.Path = .{ .given = given, .real = real, .inside = patterns.below(real, "/p") != null, .guarded = patterns.guarded(given) or patterns.guarded(real) };
            return .{ .text = given, .subject = if (edit) .{ .edit = p } else .{ .read = p } };
        }
    }.f;
    // "allow" needs both paths, "ask" and "deny" one of them.
    for ([_]struct { []const u8, bool, bool }{ .{ "/data", false, true }, .{ "/etc", false, true }, .{ "/*", true, true }, .{ "/x", false, false } }) |c| {
        const target = link(false, "/data/x/link", "/etc/passwd");
        try expect((patterns.rule(.{ .tool = .read, .pattern = c[0], .action = .allow }, target, places) == .yes) == c[1]);
        for ([_]t.Decision{ .ask, .deny }) |action| try expect((patterns.rule(.{ .tool = .read, .pattern = c[0], .action = action }, target, places) == .yes) == c[2]);
    }
    // An approval is for the file that is really there.
    const folder: t.Approval = .{ .folder = .{ .path = "/data/x", .edit = false } };
    try expect(!patterns.approval(folder, link(false, "/data/x/link", "/etc/passwd")));
    try expect(patterns.approval(folder, link(false, "/p/link", "/data/x/f")));
    try expect(!patterns.approval(folder, link(true, "/p/link", "/data/x/f")));
    try expect(!patterns.approval(.edits, link(true, "/p/link", "/data/x/f")));
    try expect(!patterns.approval(.edits, link(true, "/p/notes", "/p/.git/config")));
}

test "R16: a folder for edits never covers the project" {
    var s = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer s.deinit();
    const a = s.allocator();
    // The project is in the folder, as given or with symlinks resolved.
    for ([_]patterns.Places{
        .{ .root = "/data/p", .real_root = "/data/p", .home = "/h" },
        .{ .root = "/link", .real_root = "/data/p", .home = "/h" },
        .{ .root = "/data/p", .real_root = "/r/p", .home = "/h" },
    }) |at| {
        const p: d.Policy = .{ .places = at };
        for ([_]struct { []const u8, bool, ?[]const u8 }{
            .{ "/data/f", true, null },                           .{ "/data/f", false, "read everything in /data" },
            .{ "/data/q/f", true, "edit everything in /data/q" }, .{ "/data/pq/f", true, "edit everything in /data/pq" },
        }) |c| {
            errdefer std.debug.print("{s} {s}\n", .{ at.root, c[0] });
            const ts = [_]t.Target{file(c[1], c[0])};
            const o = try suggest.offers(a, p, &ts, d.decide(p, &ts));
            try expect((o.session != null) == (c[2] != null) and (o.project != null) == (c[2] != null));
            if (c[2]) |text| try std.testing.expectEqualStrings(text, try suggest.text(a, o.session.?));
        }
    }
    const folder: t.Approval = .{ .folder = .{ .path = "/data", .edit = true } };
    const inside: t.Target = .{ .text = "", .subject = .{ .edit = .{ .given = "/data/p/a", .real = "/data/p/a", .inside = true } } };
    try expect(!patterns.approval(folder, inside) and patterns.approval(folder, file(true, "/data/f")));
    try expect(d.decide(.{ .places = .{ .root = "/data/p", .real_root = "/data/p", .home = "/h" }, .session_approvals = &.{folder} }, &.{inside}).decision == .ask);
}

test "modes" {
    for (std.enums.values(t.Mode)) |m| try std.testing.expectEqual(m, t.Mode.parse(m.name()));
    try std.testing.expectEqual(t.Mode.accept_edits, t.Mode.parse("accept-edits"));
    for ([_][]const u8{ "", "accept_edits", "Ask", "ask ", "full" }) |x| try std.testing.expectEqual(null, t.Mode.parse(x));
    for ([_][2]t.Mode{ .{ .ask, .accept_edits }, .{ .accept_edits, .auto }, .{ .auto, .ask }, .{ .full_access, .ask } }) |c| try std.testing.expectEqual(c[1], c[0].next());
}

test "approvals: equal, and copied" {
    // No two of them are the same.
    const all = [_]t.Approval{
        .edits,
        .{ .folder = .{ .path = "/q", .edit = false } },
        .{ .folder = .{ .path = "/q", .edit = true } },
        .{ .folder = .{ .path = "/r", .edit = true } },
        .{ .site = "a.com" },
        .{ .site = "b.com" },
        .{ .command = .{ .words = &.{ "a", "b" }, .start = true } },
        .{ .command = .{ .words = &.{ "a", "b" }, .start = false } },
        .{ .command = .{ .words = &.{"a"}, .start = true } },
        .{ .command = .{ .words = &.{ "a", "c" }, .start = true } },
        .{ .tool = "mcp__a__b" },
        .{ .tool = "mcp__a__c" },
    };
    var s = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer s.deinit();
    for (all, 0..) |x, i| {
        for (all, 0..) |y, k| try std.testing.expectEqual(i == k, x.eql(y));
        const copy = try x.dupe(s.allocator());
        try expect(copy.eql(x));
        switch (copy) {
            .edits => {},
            .folder => |f| try expect(f.path.ptr != x.folder.path.ptr),
            .site => |w| try expect(w.ptr != x.site.ptr),
            .tool => |w| try expect(w.ptr != x.tool.ptr),
            .command => |c| {
                try expect(c.words.ptr != x.command.words.ptr);
                for (c.words, x.command.words) |w, v| try expect(w.ptr != v.ptr);
            },
        }
    }
}

test "R21: a star glued to the last word of a command is seen, and how to set it apart" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "git push*", "git push *" },
        .{ "npm run*  ", "npm run *" },
        .{ "npm run test:*", "npm run test *" }, // as other agents write it
        .{ "git **", "git *" },
        .{ "**", "*" },
        .{ "git 'push'*", "git 'push' *" },
        .{ "a\\\\*", "a\\\\ *" },
        .{ "a\\**", "a\\* *" },
        .{ "a\\ *", "a\\  *" },
        .{ "a\\:*", "a\\: *" },
        .{ "a :*", "a : *" },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        const got = ((try patterns.starApart(a, c[0])) orelse return error.NotSeen).apart;
        try std.testing.expectEqualStrings(c[1], got);
        try std.testing.expect(patterns.validWords(got) and try patterns.starApart(a, got) == null);
    }
    for ([_][]const u8{ "", "git", "*", "git push *", "git push * ", "git push\\*", "git 'push*'", "git \"push*\"", "cc *.c -o x", "a* b", "cc *.c" }) |p| {
        errdefer std.debug.print("{s}\n", .{p});
        try std.testing.expect(try patterns.starApart(a, p) == null);
    }
}

test "R2: names that a file system takes for guarded ones" {
    for ([_][]const u8{ "cx.j\u{17f}onc", "a/CX.JSONC", ".GIT/x", "x/.cx" }) |p| try expect(patterns.guarded(p));
    for ([_][]const u8{ "cx.json", "cx.jsoncx", ".gitignore", "a.cx", "c\u{e9}x.jsonc" }) |p| try expect(!patterns.guarded(p));
}

fn mcpCall(name: []const u8) t.Target {
    return .{ .text = name, .subject = .{ .mcp = name } };
}

test "M3a R24: rules of tool mcp and *, approvals of one tool, deny first, a project's allow ignored" {
    const gh = mcpCall("mcp__github__x");
    const ghx = mcpCall("mcp__githubx__y");
    const C = struct { d.Policy, t.Target, t.Decision };
    const allow_gh: t.Rule = .{ .tool = .mcp, .pattern = "mcp__github__*", .action = .allow };
    const allow_all: t.Rule = .{ .tool = .mcp, .action = .allow };
    const any_allow: t.Rule = .{ .tool = .any, .action = .allow };
    const any_star_allow: t.Rule = .{ .tool = .any, .pattern = "*", .action = .allow };
    const any_star_deny: t.Rule = .{ .tool = .any, .pattern = "*", .action = .deny };
    const any_x_deny: t.Rule = .{ .tool = .any, .pattern = "x", .action = .deny };
    const deny_x: t.Rule = .{ .tool = .mcp, .pattern = "mcp__gith?b__[xy]", .action = .deny };
    const ask_all: t.Rule = .{ .tool = .mcp, .action = .ask };
    const shell_allow: t.Rule = .{ .tool = .shell, .action = .allow };
    const approved = [_]t.Approval{.{ .tool = "mcp__github__x" }};
    for ([_]C{
        .{ .{ .places = places, .user_rules = &.{allow_gh} }, gh, .allow },
        .{ .{ .places = places, .user_rules = &.{allow_gh} }, ghx, .ask },
        .{ .{ .places = places, .user_rules = &.{allow_all} }, ghx, .allow },
        .{ .{ .places = places, .user_rules = &.{any_allow} }, gh, .allow },
        .{ .{ .places = places, .user_rules = &.{any_star_allow} }, gh, .ask },
        .{ .{ .places = places, .user_rules = &.{any_star_deny}, .mode = .full_access }, gh, .deny },
        .{ .{ .places = places, .user_rules = &.{any_x_deny}, .mode = .full_access }, gh, .allow },
        .{ .{ .places = places, .user_rules = &.{shell_allow} }, gh, .ask },
        .{ .{ .places = places, .user_rules = &.{deny_x}, .session_approvals = &approved, .mode = .full_access }, gh, .deny },
        .{ .{ .places = places, .user_rules = &.{ask_all}, .mode = .full_access }, gh, .ask },
        .{ .{ .places = places, .project_rules = &.{allow_all} }, gh, .ask },
        .{ .{ .places = places, .session_approvals = &approved }, gh, .allow },
        .{ .{ .places = places, .project_approvals = &approved }, gh, .allow },
        .{ .{ .places = places, .session_approvals = &approved }, mcpCall("mcp__github__xy"), .ask },
    }) |c| {
        errdefer std.debug.print("{s} {t}\n", .{ c[1].text, c[2] });
        try std.testing.expectEqual(c[2], d.decide(c[0], &.{c[1]}).decision);
    }
}

test "M3a R24: the prompt offers that exact tool for the session and the project" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p: d.Policy = .{ .places = places };
    const call = mcpCall("mcp__github__list_issues");
    const o = try suggest.offers(a, p, &.{call}, d.decide(p, &.{call}));
    try std.testing.expectEqualStrings("mcp__github__list_issues", o.session.?.tool);
    try std.testing.expectEqualStrings("mcp__github__list_issues", o.project.?.tool);
    try std.testing.expectEqualStrings("the MCP tool mcp__github__list_issues", try suggest.text(a, o.session.?));
    try std.testing.expectEqualStrings("'the' MCP tool x", try suggest.text(a, .{ .command = .{ .words = &.{ "the", "MCP", "tool", "x" }, .start = false } }));
    try std.testing.expectEqualStrings("the MCP tool 'a b'", try suggest.text(a, .{ .tool = "a b" }));
}

test "M3a R24: patterns of tool mcp" {
    try expect(patterns.valid(.mcp, "mcp__github__*"));
    try expect(patterns.valid(.mcp, "*"));
    try std.testing.expectEqualStrings("has a NUL byte", patterns.problem(.mcp, "a\x00").?);
    try std.testing.expectEqualStrings("may not end with \\", patterns.problem(.mcp, "a\\").?);
    try std.testing.expectEqualStrings("is empty", patterns.problem(.mcp, "").?);
}
