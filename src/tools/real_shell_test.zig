//! What `permissions` says about command lines, compared with the shells that run them.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const permissions = @import("../permissions/permissions.zig");
const Repo = @import("git_files.zig").Repo;
const Registry = @import("registry.zig").Registry;
const shell = @import("shell_tool.zig").tool;
const targets = @import("targets.zig");

const io = std.testing.io;
const shells = [_][]const u8{ "/bin/sh", "/bin/bash", "/bin/dash", "/bin/ksh", "/bin/zsh" };

fn exists(path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// Every file below `dir` with its kind, size, time and bytes.
fn snapshot(arena: std.mem.Allocator, dir: std.Io.Dir) ![]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var it = try dir.walk(arena);
    defer it.deinit();
    while (try it.next(io)) |e| {
        const st = try e.dir.statFile(io, e.basename, .{ .follow_symlinks = false });
        const bytes = if (e.kind == .file) try e.dir.readFileAlloc(io, e.basename, arena, .unlimited) else "";
        try list.append(arena, try std.fmt.allocPrint(arena, "{s} {t} {d} {d} {x}", .{ e.path, e.kind, st.size, st.mtime.nanoseconds, std.hash.Wyhash.hash(0, bytes) }));
    }
    std.mem.sort([]const u8, list.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return std.mem.join(arena, "\n", list.items);
}

test "R12: what is called read-only changes nothing, in every shell" {
    const r = try Repo.init();
    defer r.deinit();
    try r.sh("echo x > a.c && cp a.c b.c && cp a.c ./-n && mkdir src && git add . && git commit -qm two && sleep 1 && touch a.c");
    const ctx = &r.t.ctx;
    const reg = Registry.init(&.{shell});
    var dir = try r.t.tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    const before = try snapshot(r.a, dir);
    for (shells) |sh| if (exists(sh)) {
        try r.t.env.put("SHELL", sh);
        const at = try targets.places(r.a, io, &r.t.env, r.t.root);
        for (permissions.read_only.reading) |line| {
            if (std.mem.startsWith(u8, line, "file ") and !exists("/usr/bin/file")) continue; // not on every Linux
            errdefer std.debug.print("{s}: {s}\n", .{ sh, line });
            const call: shared.chat.ToolCall = .{ .id = "1", .name = "shell", .args_json = try std.json.Stringify.valueAlloc(r.a, .{ .command = line }, .{}) };
            const facts = try targets.collect(ctx, at, shell, call);
            try std.testing.expect(facts.targets[0].subject.command.read_only);
            ctx.git_dir = facts.git_dir;
            _ = reg.execute(ctx, call);
            try std.testing.expectEqualStrings(before, try snapshot(r.a, dir));
        }
    };
}

test "R12: the words of a line are those that every shell makes of it" {
    const t = try @import("registry.zig").TestEnv.init(32768);
    defer t.deinit();
    const a = t.ctx.arena;
    try t.env.put("HOME", "/h");
    for ([_][]const u8{
        "x",               "x a  b\tc",         "x 'a b' \"c d\"", "x a\\ b",           "x a'b'\"c\"d", "x '' \"\"",       "x 'a\\b'",
        "x \"a\\b\"",      "x \"a\\\\b\"",      "x \"a\\\"b\"",    "x \"a\\$b\"",       "x a\\$b",      "x \\\\",          "x '$a' '`b`'",
        "x ~",             "x ~/a",             "x a~ '~' \\~",    "x a#b '#'",         "x a=b '=c'",   "x '*' \\* \"?\"", "x -- -a",
        "x \"a\\`b\"",     "x 'a;b' \\; \"|\"", "x a\\'b",         "x \"'\" '\"'",      "x \\-a",       "x '{a,b}' \\{",   "x a 2>&1",
        "x a 2>/dev/null", "x a!b",             "x \"a!b\"",       "x 'a\tb'",          "x %s",         "x a,b:c@d+e%",    "x '\xc3\xa9' \xc3\xa9",
        "x 2 2>/dev/null", "x \"\\a\\n\\t\"",   "x '\\n' \\n",     "x \"a b\"' c'\\ d", "x a-b_c.d/e",
    }) |line| {
        const words = (try permissions.command.plain(a, line, "/h") orelse {
            std.debug.print("not plain: {s}\n", .{line});
            return error.NotPlain;
        })[0].words;
        var want: std.ArrayList(u8) = .empty;
        for (words[1..]) |w| try want.print(a, "<{s}>", .{w});
        for (shells) |sh| if (exists(sh)) {
            errdefer std.debug.print("{s}: {s}\n", .{ sh, line });
            const script = try std.fmt.allocPrint(a, "x() {{ for w in \"$@\"; do printf '<%s>' \"$w\"; done; }}\n{s}", .{line});
            const out = try shared.process.run(a, io, .{ .argv = &.{ sh, "-c", script }, .cwd = t.root, .env = &t.env, .timeout_ms = 60_000, .cancel = &t.cancel, .max_output_bytes = 1 << 16 });
            try std.testing.expectEqualStrings(want.items, out.output);
        };
    }
}
