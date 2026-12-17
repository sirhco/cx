//! `cx agent list` (M3b R11): every agent, where it comes from, and what was skipped. No
//! network, no credentials; outside a git repository the folder is the project.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const config = @import("../config/config.zig");
const subagent = @import("../subagent/subagent.zig");
const sinks = @import("sinks.zig");

pub const usage_text = "usage: cx agent list\n";

pub fn run(init: std.process.Init, args: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    if (args.len != 1 or !std.mem.eql(u8, args[0], "list")) {
        try err.writeAll(usage_text);
        return 1;
    }
    const cwd = try shared.paths.cwdAlloc(init.gpa, init.io);
    defer init.gpa.free(cwd);
    return list(init.gpa, init.io, init.environ_map, cwd, out, err);
}

pub fn list(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, cwd: []const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var loaded = config.load(gpa, io, env, cwd) catch |e| {
        if (e != error.ConfigInvalid) return e;
        try err.print("cx: {s}\n", .{try shared.sanitize.line(a, config.lastError())});
        return 1;
    };
    defer loaded.deinit();
    for (loaded.warnings) |w| sinks.warning(err, w) catch {};
    const home = try shared.paths.cxHome(a, env);
    const root = try shared.paths.projectRoot(a, io, cwd);
    var set = try subagent.find(gpa, io, home, root, loaded.user_agents, &loaded.value);
    defer set.deinit();
    try out.writeAll(try subagent.list_cmd.text(a, &set));
    try out.flush();
    return 0;
}

const Out = struct { code: u8, out: []const u8, err: []const u8 };

fn runList(a: std.mem.Allocator, env: *const std.process.Environ.Map, cwd: []const u8) !Out {
    var out: std.Io.Writer.Allocating = .init(a);
    var err: std.Io.Writer.Allocating = .init(a);
    const code = try list(std.testing.allocator, std.testing.io, env, cwd, &out.writer, &err.writer);
    return .{ .code = code, .out = out.written(), .err = err.written() };
}

test "M3b R11: cx agent list shows the project's agent with its path, and exits 0; outside a repository too" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.createDirPath(io, "repo/.git");
    try tmp.dir.createDirPath(io, "repo/.cx/agents");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.cx/agents/foo.md", .data = "---\ndescription: Foo agent\n---\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/cx.jsonc", .data = "{\"default_agent\":\"foo\"}" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("CX_HOME", try std.fs.path.join(a, &.{ base, "home" }));
    try env.put("CX_CONFIG_CONTENT", "{\"agent\":{\"plan\":{\"steps\":3},\"x\":1}}");
    const r = try runList(a, &env, try std.fs.path.join(a, &.{ base, "repo" }));
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try std.testing.expect(std.mem.indexOf(u8, r.out, ".cx/agents/foo.md") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "CX_CONFIG_CONTENT (overrides built-in)") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "skipped CX_CONFIG_CONTENT: agent x: expected an object of its fields\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "cx: warning: ") != null and std.mem.indexOf(u8, r.err, "ignored default_agent") != null);
    // Outside a git repository: the test's temporary folder is inside this repository's
    // checkout, so this folder is made in /tmp; skipped when that has a .git above it too.
    var rnd: [8]u8 = undefined;
    io.random(&rnd);
    const name = try std.fmt.allocPrint(a, "cx-agent-list-{x}", .{rnd});
    var sys_tmp = std.Io.Dir.openDirAbsolute(io, "/tmp", .{}) catch return error.SkipZigTest;
    defer sys_tmp.close(io);
    try sys_tmp.createDirPath(io, try std.fs.path.join(a, &.{ name, ".cx/agents" }));
    defer sys_tmp.deleteTree(io, name) catch {};
    try sys_tmp.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ name, ".cx/agents/bar.md" }), .data = "---\ndescription: Bar agent\n---\n" });
    const plain_dir = try sys_tmp.realPathFileAlloc(io, name, a);
    if (!std.mem.eql(u8, try shared.paths.projectRoot(a, io, plain_dir), plain_dir)) return error.SkipZigTest;
    const plain = try runList(a, &env, plain_dir);
    try std.testing.expectEqual(@as(u8, 0), plain.code);
    try std.testing.expect(std.mem.indexOf(u8, plain.out, ".cx/agents/bar.md") != null);
}

test "M3b R11: a config error exits 1 with its message" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.createDirPath(io, "repo/.git");
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("CX_HOME", try std.fs.path.join(a, &.{ base, "home" }));
    try env.put("CX_CONFIG_CONTENT", "{\"max_steps\": \"many\"}");
    const r = try runList(a, &env, try std.fs.path.join(a, &.{ base, "repo" }));
    try std.testing.expectEqual(@as(u8, 1), r.code);
    try std.testing.expect(std.mem.startsWith(u8, r.err, "cx: "));
    try std.testing.expect(std.mem.indexOf(u8, r.err, "max_steps") != null);
    try std.testing.expectEqualStrings("", r.out);
}
