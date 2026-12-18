//! `cx worktree list | create [name] | remove <name> [--force]` (M3b R33): cx's worktrees of the
//! repository of the folder cx runs in. No network, no credentials, no config.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const tools = @import("../tools/tools.zig");
const vcs = @import("../vcs/vcs.zig");

pub const usage_text = "usage: cx worktree list | create [name] | remove <name> [--force]\n";

pub const Cmd = union(enum) {
    list,
    /// Null: `task`.
    create: ?[]const u8,
    remove: struct { name: []const u8, force: bool },
};

/// Null for a wrong argument. A first argument that starts with `-` is not a name.
pub fn parse(args: []const []const u8) ?Cmd {
    if (args.len == 0) return null;
    const rest = args[1..];
    if (std.mem.eql(u8, args[0], "list")) return if (rest.len == 0) .list else null;
    if (std.mem.eql(u8, args[0], "create")) {
        if (rest.len == 0) return .{ .create = null };
        if (rest.len == 1 and !isFlag(rest[0])) return .{ .create = rest[0] };
        return null;
    }
    if (std.mem.eql(u8, args[0], "remove")) {
        if (rest.len == 0 or isFlag(rest[0])) return null;
        if (rest.len == 1) return .{ .remove = .{ .name = rest[0], .force = false } };
        if (rest.len == 2 and std.mem.eql(u8, rest[1], "--force")) return .{ .remove = .{ .name = rest[0], .force = true } };
        return null;
    }
    return null;
}

fn isFlag(arg: []const u8) bool {
    return arg.len > 0 and arg[0] == '-';
}

pub fn run(init: std.process.Init, args: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    const cmd = parse(args) orelse {
        try err.writeAll(usage_text);
        return 1;
    };
    const cwd = try shared.paths.cwdAlloc(init.gpa, init.io);
    defer init.gpa.free(cwd);
    return runIn(init.gpa, init.io, init.environ_map, cwd, cmd, out, err);
}

/// `cmd` for the repository of `cwd`. 1 with `cx: <message>` for anything R28–R31 refuse.
pub fn runIn(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, cwd: []const u8, cmd: Cmd, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try shared.paths.projectRoot(a, io, cwd);
    // No credentials are loaded here: git's arguments hold none, so there is nothing to redact.
    var git: vcs.Git = .{ .gpa = gpa, .io = io, .env = env, .safe = tools.git_files.checkAt };
    act(a, &git, root, cmd, out) catch |e| switch (e) {
        error.Failed, error.NotARepository => {
            try err.print("cx: {s}\n", .{git.why});
            return 1;
        },
        else => |x| return x,
    };
    try out.flush();
    return 0;
}

fn act(a: std.mem.Allocator, git: *vcs.Git, root: []const u8, cmd: Cmd, out: *std.Io.Writer) !void {
    var w = try vcs.Worktrees.open(a, git, root);
    switch (cmd) {
        .list => try printList(a, out, try w.list()),
        .create => |name| try out.print("{s}\n", .{try shared.sanitize.visible(a, (try w.create(name orelse "task")).path)}),
        .remove => |r| try w.remove(r.name, r.force),
    }
}

/// R33: `<name>  cx/<name>  <path>  <state>`, the first three columns padded.
fn printList(a: std.mem.Allocator, out: *std.Io.Writer, rows: []const vcs.Listed) !void {
    if (rows.len == 0) return out.writeAll("no cx worktrees\n");
    const paths = try a.alloc([]const u8, rows.len);
    var name_w: usize = 0;
    var branch_w: usize = 0;
    var path_w: usize = 0;
    for (rows, paths) |r, *p| {
        p.* = try shared.sanitize.visible(a, r.path);
        name_w = @max(name_w, r.name.len);
        branch_w = @max(branch_w, r.branch.len);
        path_w = @max(path_w, p.*.len);
    }
    for (rows, paths) |r, p| {
        try pad(out, r.name, name_w);
        try pad(out, r.branch, branch_w);
        try pad(out, p, path_w);
        try out.print("{s}\n", .{@tagName(r.state)});
    }
}

/// `text`, spaces up to `width`, and two more.
fn pad(out: *std.Io.Writer, text: []const u8, width: usize) !void {
    try out.writeAll(text);
    try out.splatByteAll(' ', width - text.len + 2);
}

const Out = struct { code: u8, out: []const u8, err: []const u8 };

/// As `cx worktree <args>` would run in `cwd`.
fn runCmd(a: std.mem.Allocator, env: *const std.process.Environ.Map, cwd: []const u8, args: []const []const u8) !Out {
    var out: std.Io.Writer.Allocating = .init(a);
    var err: std.Io.Writer.Allocating = .init(a);
    const cmd = parse(args) orelse {
        try err.writer.writeAll(usage_text);
        return .{ .code = 1, .out = "", .err = err.written() };
    };
    const code = try runIn(std.testing.allocator, std.testing.io, env, cwd, cmd, &out.writer, &err.writer);
    return .{ .code = code, .out = out.written(), .err = err.written() };
}

test "M3b R33: wrong arguments" {
    for ([_][]const []const u8{ &.{}, &.{"frob"}, &.{ "list", "x" }, &.{ "create", "a", "b" }, &.{ "create", "--force" }, &.{"remove"}, &.{ "remove", "--force", "x" }, &.{ "remove", "x", "-f" }, &.{ "remove", "x", "--force", "y" } }) |args| {
        try std.testing.expectEqual(null, parse(args));
    }
    try std.testing.expectEqualDeep(Cmd{ .remove = .{ .name = "x", .force = true } }, parse(&.{ "remove", "x", "--force" }).?);
    try std.testing.expectEqualDeep(Cmd{ .remove = .{ .name = "x", .force = false } }, parse(&.{ "remove", "x" }).?);
    try std.testing.expectEqualDeep(Cmd{ .create = null }, parse(&.{"create"}).?);
    try std.testing.expectEqualDeep(Cmd{ .create = "Fix it" }, parse(&.{ "create", "Fix it" }).?);
    try std.testing.expectEqualDeep(@as(Cmd, .list), parse(&.{"list"}).?);
    try std.testing.expectEqualStrings("usage: cx worktree list | create [name] | remove <name> [--force]\n", usage_text);
}

test "M3b R28, R30, R33: create, list and remove, through cx's own safety check" {
    const t = try vcs.testing.TestRepo.init(true);
    defer t.deinit();
    const a = t.arena.allocator();
    const fix = try t.path("repo/.worktrees/fix-it");
    const task = try t.path("repo/.worktrees/task");
    const made = try runCmd(a, &t.env, t.root, &.{ "create", "Fix it" });
    try std.testing.expectEqual(@as(u8, 0), made.code);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}\n", .{fix}), made.out);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}\n", .{task}), (try runCmd(a, &t.env, t.root, &.{"create"})).out);
    const listed = try runCmd(a, &t.env, t.root, &.{"list"});
    try std.testing.expectEqual(@as(u8, 0), listed.code);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "fix-it  cx/fix-it  {s}  clean\ntask    cx/task    {s}    clean\n", .{ fix, task }), listed.out);
    try t.sh(fix, "echo x > new.txt");
    const refused = try runCmd(a, &t.env, t.root, &.{ "remove", "fix-it" });
    try std.testing.expectEqual(@as(u8, 1), refused.code);
    try std.testing.expectEqualStrings("cx: worktree fix-it has 1 changed files and 0 new commits; pass --force to remove it\n", refused.err);
    for ([_][]const []const u8{ &.{ "remove", "fix-it", "--force" }, &.{ "remove", "task" } }) |args| {
        const r = try runCmd(a, &t.env, t.root, args);
        try std.testing.expectEqual(@as(u8, 0), r.code);
        try std.testing.expectEqualStrings("", r.out);
        try std.testing.expectEqualStrings("", r.err);
    }
    try std.testing.expectEqualStrings("no cx worktrees\n", (try runCmd(a, &t.env, t.root, &.{"list"})).out);
    // R30: settings that could make git start a program.
    try t.sh(t.root, "git config core.sshCommand x");
    const unsafe = try runCmd(a, &t.env, t.root, &.{"list"});
    try std.testing.expectEqual(@as(u8, 1), unsafe.code);
    try std.testing.expectEqualStrings("cx: " ++ vcs.unsafe_text ++ "\n", unsafe.err);
}

test "M3b R33: outside a git repository" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The test's temporary folder is inside this repository's checkout, so this one is made in
    // /tmp; skipped when that has a .git above it too.
    var rnd: [8]u8 = undefined;
    io.random(&rnd);
    const name = try std.fmt.allocPrint(a, "cx-worktree-{x}", .{rnd});
    var sys_tmp = std.Io.Dir.openDirAbsolute(io, "/tmp", .{}) catch return error.SkipZigTest;
    defer sys_tmp.close(io);
    try sys_tmp.createDirPath(io, name);
    defer sys_tmp.deleteTree(io, name) catch {};
    const dir = try sys_tmp.realPathFileAlloc(io, name, a);
    if (!std.mem.eql(u8, try shared.paths.projectRoot(a, io, dir), dir)) return error.SkipZigTest;
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin");
    for ([_][]const []const u8{ &.{"list"}, &.{ "create", "x" }, &.{ "remove", "x" } }) |args| {
        const r = try runCmd(a, &env, dir, args);
        try std.testing.expectEqual(@as(u8, 1), r.code);
        try std.testing.expectEqualStrings("cx: not in a git repository\n", r.err);
        try std.testing.expectEqualStrings("", r.out);
    }
}

test "M3b R31, R33: list shows a worktree whose folder is gone as missing" {
    const t = try vcs.testing.TestRepo.init(true);
    defer t.deinit();
    const a = t.arena.allocator();
    const gone = try t.path("repo/.worktrees/gone");
    try std.testing.expectEqual(@as(u8, 0), (try runCmd(a, &t.env, t.root, &.{ "create", "gone" })).code);
    try t.sh(t.root, "rm -rf .worktrees/gone");
    const listed = try runCmd(a, &t.env, t.root, &.{"list"});
    try std.testing.expectEqual(@as(u8, 0), listed.code);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "gone  cx/gone  {s}  missing\n", .{gone}), listed.out);
}
