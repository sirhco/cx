//! What an MCP call touches, for a decision (M3a R24, R25): one `.mcp` target with the offered
//! name. A `toolbox` `search` touches nothing; a `toolbox` `call` is the tool it names.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const permissions = @import("../permissions/permissions.zig");
const tool = @import("tool.zig");
const targets = @import("targets.zig");
const mcp_tools = @import("mcp_tools.zig");
const chat = shared.chat;

/// Null for a call that is neither one of the conversation's MCP tools nor its `toolbox`.
pub fn collect(ctx: *tool.Context, t: tool.Tool, call: chat.ToolCall) error{OutOfMemory}!?targets.Facts {
    const set = ctx.mcp orelse return null;
    if (set.adapter(t.name) != null) return try one(ctx.arena, t.name);
    if (!set.toolbox or !std.mem.eql(u8, t.name, mcp_tools.toolbox_name)) return null;
    if (try mcp_tools.realCall(set, ctx.arena, call)) |r| return try one(ctx.arena, r.tool.name);
    // R25: a call that names no tool of the set, or has other arguments, fails when it runs.
    return if (try mcp_tools.isSearch(ctx.arena, call.args_json)) .{ .without = .books } else .{ .without = .refused };
}

fn one(a: std.mem.Allocator, name: []const u8) error{OutOfMemory}!targets.Facts {
    return .{ .targets = try a.dupe(permissions.Target, &.{.{ .text = name, .subject = .{ .mcp = name } }}) };
}

test "M3a R24, R25: an MCP tool is one .mcp target; toolbox search none; a toolbox call the tool it names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const entries = try a.alloc(@import("../mcp/mcp.zig").client.Entry, 41);
    for (entries, 0..) |*e, i| {
        const name = try std.fmt.allocPrint(a, "t{d}", .{i});
        e.* = .{ .name = try std.fmt.allocPrint(a, "mcp__s__{s}", .{name}), .tool = name, .description = "[MCP s] x", .schema_json = "{\"type\":\"object\"}" };
    }
    const set = try mcp_tools.McpSet.create(std.testing.allocator, null, &.{}, &.{.{ .name = "s", .instructions = "", .entries = entries }});
    defer set.destroy();
    var ctx: tool.Context = undefined;
    ctx.arena = a;
    ctx.mcp = set;
    const box = set.list[0];
    const C = struct { tool.Tool, []const u8, ?[]const u8, @FieldType(targets.Facts, "without") };
    for ([_]C{
        .{ set.adapter("mcp__s__t3").?, "{}", "mcp__s__t3", .none },
        .{ box, "{\"action\":\"call\",\"name\":\"mcp__s__t4\",\"arguments\":{}}", "mcp__s__t4", .none },
        .{ box, "{\"action\":\"search\",\"query\":\"x\"}", null, .books },
        .{ box, "{\"action\":\"call\",\"name\":\"mcp__s__nope\"}", null, .refused },
        .{ box, "{\"action\":\"call\",\"name\":\"mcp__s__t4\",\"arguments\":[]}", null, .refused },
        .{ box, "[]", null, .refused },
    }) |c| {
        const f = (try collect(&ctx, c[0], .{ .id = "1", .name = c[0].name, .args_json = c[1] })).?;
        try std.testing.expectEqual(c[3], f.without);
        if (c[2]) |name| {
            try std.testing.expectEqual(@as(usize, 1), f.targets.len);
            try std.testing.expectEqualStrings(name, f.targets[0].subject.mcp);
            try std.testing.expectEqualStrings(name, f.targets[0].text);
        } else try std.testing.expectEqual(@as(usize, 0), f.targets.len);
    }
    const read: tool.Tool = .{ .name = "read", .description = "", .schema_json = "{}", .effect = .read, .run = undefined };
    try std.testing.expect(try collect(&ctx, read, .{ .id = "1", .name = "read", .args_json = "{}" }) == null);
    ctx.mcp = null;
    try std.testing.expect(try collect(&ctx, set.adapter("mcp__s__t3").?, .{ .id = "1", .name = "mcp__s__t3", .args_json = "{}" }) == null);
}
