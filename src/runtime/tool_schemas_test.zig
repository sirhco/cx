//! C1 R35: Gemini gets a built-in tool's schema as `parameters`, its OpenAPI subset, which
//! refuses any other keyword (the whole request fails). Every built-in tool cx can offer a
//! model, `task` and `toolbox` included, keeps to that subset.
const std = @import("std");
const config = @import("../config/config.zig");
const tools = @import("../tools/tools.zig");
const mcp = @import("../mcp/mcp.zig");
const subagent = @import("../subagent/subagent.zig");

/// The keys of Gemini's `Schema` object.
const allowed = [_][]const u8{ "type", "format", "title", "description", "nullable", "enum", "maxItems", "minItems", "properties", "required", "minProperties", "maxProperties", "minLength", "maxLength", "pattern", "example", "anyOf", "propertyOrdering", "default", "items", "minimum", "maximum" };

/// The first key of the schema `v` (or of a schema inside it) that Gemini refuses, or null.
fn badKey(v: std.json.Value) ?[]const u8 {
    if (v != .object) return null;
    var it = v.object.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        for (allowed) |k| {
            if (std.mem.eql(u8, k, key)) break;
        } else return key;
        const val = kv.value_ptr.*;
        if (std.mem.eql(u8, key, "properties")) {
            if (val != .object) continue;
            var props = val.object.iterator();
            while (props.next()) |p| if (badKey(p.value_ptr.*)) |b| return b;
        } else if (std.mem.eql(u8, key, "items")) {
            if (badKey(val)) |b| return b;
        } else if (std.mem.eql(u8, key, "anyOf")) {
            if (val != .array) continue;
            for (val.array.items) |s| if (badKey(s)) |b| return b;
        }
    }
    return null;
}

test "C1 R35: built-in tool schemas use only Gemini parameters keywords" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cfg: config.Config = .{};
    var agents = subagent.Set.builtinsOnly(gpa);
    defer agents.deinit();
    const task = try subagent.task_tool.tool(a, &agents);
    const builtins = try std.mem.concat(a, tools.Tool, &.{ tools.builtin(&cfg), &.{task} });
    // More MCP tools than are listed one by one: `toolbox` is offered instead of them.
    const entries = try a.alloc(mcp.client.Entry, tools.mcp_tools.max_listed + 1);
    for (entries, 0..) |*e, i| {
        const n = try std.fmt.allocPrint(a, "t{d}", .{i});
        e.* = .{ .name = try std.fmt.allocPrint(a, "mcp__s__{s}", .{n}), .tool = n, .description = "", .schema_json = "{\"type\":\"object\"}" };
    }
    const set = try tools.McpSet.create(gpa, null, builtins, &.{.{ .name = "s", .instructions = "", .entries = entries }});
    defer set.destroy();
    try std.testing.expect(set.toolbox);
    var checked: usize = 0;
    for (set.list) |t| {
        if (t.json_schema) continue;
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, t.schema_json, .{});
        if (badKey(v)) |key| {
            std.debug.print("tool {s}: schema key {s} is not in Gemini's parameters subset\n", .{ t.name, key });
            return error.TestUnexpectedResult;
        }
        checked += 1;
    }
    // Every built-in, `task` and `toolbox`.
    try std.testing.expectEqual(tools.builtin(&cfg).len + 2, checked);
}
