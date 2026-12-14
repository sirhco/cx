//! Modes, rules and remembered approvals, through `cx ask` and the interactive UI.
const std = @import("std");
const H = @import("harness.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const done = "{\"text\":\"Finished.\"}\n";

inline fn call(comptime name: []const u8, comptime args: []const u8) []const u8 {
    return "{\"tool_calls\":[{\"name\":\"" ++ name ++ "\",\"args\":" ++ args ++ "}]}\n";
}

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

test "R1, R3, R23: what runs in cx ask" {
    const ls = call("shell", "{\"command\":\"ls\"}");
    const edit = call("write", "{\"path\":\"new\",\"content\":\"x\"}");
    const hosts = call("read", "{\"path\":\"/etc/hosts\"}");
    const rm = call("shell", "{\"command\":\"rm -rf x\"}");
    const push = call("shell", "{\"command\":\"echo $(git push\"}");
    const deny_push = "{\"permissions\":[{\"tool\":\"shell\",\"pattern\":\"git push *\",\"action\":\"deny\"}]}";
    const Case = struct { script: []const u8, args: []const []const u8 = &.{}, code: u8, config: []const u8 = "{}", project: []const u8 = "{}" };
    for ([_]Case{
        .{ .script = ls, .code = 2 },
        .{ .script = ls, .args = &.{ "--mode", "auto" }, .code = 0 },
        .{ .script = ls, .config = "{\"permission_mode\":\"auto\"}", .code = 0 },
        .{ .script = ls, .config = "{\"permission_mode\":\"auto\"}", .args = &.{ "--mode", "ask" }, .code = 2 },
        .{ .script = ls, .project = "{\"permission_mode\":\"auto\",\"permissions\":[{\"tool\":\"shell\",\"action\":\"allow\"}]}", .code = 2 },
        .{ .script = edit, .args = &.{ "--mode", "accept-edits" }, .code = 0 },
        .{ .script = edit, .code = 2 },
        .{ .script = hosts, .code = 2 },
        .{ .script = hosts, .args = &.{"--yes"}, .code = 0 },
        .{ .script = rm, .args = &.{"--yes"}, .code = 2 },
        .{ .script = rm, .args = &.{ "--mode", "full-access" }, .code = 0 },
        .{ .script = push, .project = deny_push, .args = &.{"--yes"}, .code = 2 },
        .{ .script = push, .project = deny_push, .args = &.{ "--yes", "--mode", "full-access" }, .code = 2 },
    }, 0..) |c, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const script = try std.mem.concat(std.testing.allocator, u8, &.{ c.script, done });
        defer std.testing.allocator.free(script);
        const p = try H.Project.init(script);
        defer p.deinit();
        try p.tmp.dir.writeFile(p.io, .{ .sub_path = "home/config.jsonc", .data = c.config });
        try p.writeFile("cx.jsonc", c.project);
        try p.writeFile("x", "");
        const args = try std.mem.concat(p.arena.allocator(), []const u8, &.{ &.{"ask"}, c.args, &.{"go"} });
        const r = try p.run(args, null);
        try expectEqual(c.code, r.code);
        if (c.script.ptr == rm.ptr) try expectEqual(c.code == 2, try p.fileExists("x"));
        if (c.script.ptr == edit.ptr) try expectEqual(c.code == 0, try p.fileExists("new"));
    }
}

test "R3: an unknown mode" {
    const p = try H.Project.init(done);
    defer p.deinit();
    const usage = try p.run(&.{ "ask", "--mode", "nope", "x" }, null);
    try expectEqual(@as(u8, 1), usage.code);
    try expect(contains(usage.stderr, "usage: cx ask"));
    try p.tmp.dir.writeFile(p.io, .{ .sub_path = "home/config.jsonc", .data = "{\"permission_mode\":\"nope\"}" });
    const config = try p.run(&.{ "ask", "x" }, null);
    try expectEqual(@as(u8, 1), config.code);
    try expect(contains(config.stderr, "home/config.jsonc"));
}
