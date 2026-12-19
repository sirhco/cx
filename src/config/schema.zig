const std = @import("std");
const types = @import("types.zig");

/// Draft-07 JSON Schema for `types.Config`, derived from the struct at comptime.
pub fn generate(gpa: std.mem.Allocator) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("{\"$schema\":\"http://json-schema.org/draft-07/schema#\",\"title\":\"cx config\",");
    try writeTypeBody(w, types.Config);
    try w.writeAll("}\n");
    return out.toOwnedSlice();
}

fn writeTypeBody(w: *std.Io.Writer, comptime T: type) !void {
    switch (@typeInfo(T)) {
        .bool => try w.writeAll("\"type\":\"boolean\""),
        .float => try w.writeAll("\"type\":\"number\""),
        .@"enum" => |e| {
            try w.writeAll("\"enum\":[");
            inline for (e.field_names, 0..) |name, i| try w.print("{s}\"{s}\"", .{ if (i > 0) "," else "", name });
            try w.writeByte(']');
        },
        .int => try w.writeAll("\"type\":\"integer\",\"minimum\":0"),
        .optional => |o| try writeTypeBody(w, o.child),
        .pointer => |p| if (p.child == u8) try w.writeAll("\"type\":\"string\"") else {
            try w.writeAll("\"type\":\"array\",\"items\":{");
            try writeTypeBody(w, p.child);
            try w.writeByte('}');
        },
        .@"struct" => |s| {
            if (@hasDecl(T, "schema_bool_or_map")) { // M4a R5: `false`, `true` or an object of entries
                try w.writeAll("\"anyOf\":[{\"type\":\"boolean\"},{\"type\":\"object\",\"additionalProperties\":{");
                try writeTypeBody(w, T.schema_bool_or_map);
                try w.print("}},\"maxProperties\":{d},\"propertyNames\":{{\"pattern\":\"^[a-z0-9][a-z0-9-]{{0,31}}$\"}}}}]", .{T.schema_max_entries});
                return;
            }
            if (@hasField(T, "map")) { // std.json.ArrayHashMap(V)
                try w.writeAll("\"type\":\"object\",\"additionalProperties\":{");
                try writeTypeBody(w, MapValue(T));
                try w.writeByte('}');
                return;
            }
            try w.writeAll("\"type\":\"object\",\"additionalProperties\":false,\"properties\":{");
            inline for (s.field_names, s.field_types, 0..) |name, FT, i| {
                if (i > 0) try w.writeByte(',');
                try w.print("\"{s}\":{{", .{name});
                const more = comptime if (@hasDecl(T, "schema_more") and @hasDecl(T.schema_more, name)) @field(T.schema_more, name) else "";
                // An integer with its own minimum does not also get the default one.
                if (@typeInfo(FT) == .int and comptime std.mem.indexOf(u8, more, "\"minimum\"") != null)
                    try w.writeAll("\"type\":\"integer\"")
                else
                    try writeTypeBody(w, FT);
                if (more.len > 0) try w.writeAll("," ++ more);
                try w.writeByte('}');
            }
            try w.writeByte('}');
            var required: usize = 0;
            inline for (s.field_names, s.field_attrs) |name, attrs| if (attrs.default_value_ptr == null) {
                try w.print("{s}\"{s}\"", .{ if (required == 0) ",\"required\":[" else ",", name });
                required += 1;
            };
            if (required > 0) try w.writeByte(']');
        },
        else => @compileError("schema: unsupported type " ++ @typeName(T)),
    }
}

/// Value type of a `std.json.ArrayHashMap(V)`: its `map` is `std.array_hash_map.String(V)`,
/// whose `KV` struct has a `value: V` field.
fn MapValue(comptime M: type) type {
    return @FieldType(@FieldType(M, "map").KV, "value");
}

test "schema covers every top-level Config field" {
    const s = try generate(std.testing.allocator);
    defer std.testing.allocator.free(s);
    const v = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, s, .{});
    defer v.deinit();
    const props = v.value.object.get("properties").?.object;
    inline for (@typeInfo(types.Config).@"struct".field_names) |name| try std.testing.expect(props.get(name) != null);
}

test "R29: the schema has the modes, what a rule needs, and its limits" {
    const s = try generate(std.testing.allocator);
    defer std.testing.allocator.free(s);
    const v = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, s, .{});
    defer v.deinit();
    for ([_][]const u8{
        "\"permission_mode\":{\"type\":\"string\",\"enum\":[\"ask\",\"accept-edits\",\"auto\",\"full-access\"]}",
        "\"required\":[\"tool\",\"action\"]",
        "\"pattern\":{\"type\":\"string\",\"maxLength\":1024}",
        "\"maxItems\":500}",
    }) |part| {
        errdefer std.debug.print("{s}\n", .{part});
        try std.testing.expect(std.mem.indexOf(u8, s, part) != null);
    }
    // One for a permission rule; two for each of the 8 events of `hooks` (a group, a command);
    // one for an `mcp` entry; one for an agent's rule.
    try std.testing.expectEqual(@as(usize, 1 + 2 * 8 + 1 + 1), std.mem.count(u8, s, "\"required\""));
}

test "R19: the schema has the compaction keys with their ranges" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeTypeBody(&out.writer, @import("types.zig").Compaction);
    const s = out.written();
    try std.testing.expect(std.mem.indexOf(u8, s, "\"threshold\":{\"type\":\"number\",\"minimum\":0.3,\"maximum\":0.95}") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "\"max_tokens\":{\"type\":\"integer\",\"minimum\":20000}") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "\"auto\":{\"type\":\"boolean\"}") != null);
    try std.testing.expect(std.mem.indexOf(u8, s, "\"model\":{\"type\":\"string\"}") != null);
}

test "M2c R1, R33: the schema has hooks in Claude Code's shape, with their limits" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeTypeBody(&out.writer, @import("types.zig").Hooks);
    const s = out.written();
    for ([_][]const u8{ "SessionStart", "UserPromptSubmit", "PreToolUse", "PostToolUse", "PreCompact", "Stop", "Notification", "SubagentStop" }) |e| {
        var buf: [64]u8 = undefined;
        const key = try std.fmt.bufPrint(&buf, "\"{s}\":{{\"type\":\"array\"", .{e});
        errdefer std.debug.print("{s}\n", .{key});
        try std.testing.expect(std.mem.indexOf(u8, s, key) != null);
    }
    for ([_][]const u8{
        "\"matcher\":{\"type\":\"string\"}",
        "\"type\":{\"enum\":[\"command\"]}",
        "\"command\":{\"type\":\"string\",\"maxLength\":4096}",
        "\"timeout\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":600}",
        "\"required\":[\"type\",\"command\"]",
        "\"required\":[\"hooks\"]",
    }) |part| {
        errdefer std.debug.print("{s}\n", .{part});
        try std.testing.expect(std.mem.indexOf(u8, s, part) != null);
    }
}

test "M3a R1, R33: the schema has the mcp entry with its type and limits" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeTypeBody(&out.writer, @import("types.zig").McpEntry);
    const s = out.written();
    for ([_][]const u8{
        "\"type\":{\"enum\":[\"local\",\"remote\"]}",
        "\"command\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"minItems\":1,\"maxItems\":256}",
        "\"timeout_ms\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":60000}",
        "\"url\":{\"type\":\"string\",\"maxLength\":2048}",
        "\"bearer_env\":{\"type\":\"string\",\"pattern\":\"^[A-Za-z_][A-Za-z0-9_]*$\",\"maxLength\":256}",
        "\"headers\":{\"type\":\"object\",\"additionalProperties\":{\"type\":\"string\"},\"maxProperties\":32}",
        "\"required\":[\"type\"]",
    }) |part| {
        errdefer std.debug.print("{s}\n", .{part});
        try std.testing.expect(std.mem.indexOf(u8, s, part) != null);
    }
}

test "M3b R1, R37: the schema has agent, default_agent and an agent's fields with their limits" {
    const s = try generate(std.testing.allocator);
    defer std.testing.allocator.free(s);
    for ([_][]const u8{
        "\"default_agent\":{\"type\":\"string\"}",
        "\"maxProperties\":200,\"propertyNames\":{\"pattern\":\"^[a-z0-9][a-z0-9-]{0,31}$\"}",
        "\"mode\":{\"enum\":[\"primary\",\"subagent\",\"all\"]}",
        "\"steps\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":10000}",
        "\"tools\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"maxItems\":256}",
        "\"action\":{\"enum\":[\"ask\",\"deny\"]}",
        "\"prompt\":{\"type\":\"string\",\"maxLength\":65536}",
        "\"description\":{\"type\":\"string\",\"maxLength\":1024}",
        "\"disable\":{\"type\":\"boolean\"}",
    }) |part| {
        errdefer std.debug.print("{s}\n", .{part});
        try std.testing.expect(std.mem.indexOf(u8, s, part) != null);
    }
}

test "M4a R5: the schema has lsp as a boolean or an object of at most 32 entries, with their limits" {
    const s = try generate(std.testing.allocator);
    defer std.testing.allocator.free(s);
    const want = "\"lsp\":{\"anyOf\":[{\"type\":\"boolean\"},{\"type\":\"object\",\"additionalProperties\":{\"type\":\"object\",\"additionalProperties\":false,\"properties\":{" ++
        "\"disabled\":{\"type\":\"boolean\"}," ++
        "\"command\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"minItems\":1,\"maxItems\":64}," ++
        "\"extensions\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"minItems\":1,\"maxItems\":32}}}," ++
        "\"maxProperties\":32,\"propertyNames\":{\"pattern\":\"^[a-z0-9][a-z0-9-]{0,31}$\"}}]}";
    errdefer std.debug.print("{s}\n", .{s});
    try std.testing.expect(std.mem.indexOf(u8, s, want) != null);
    // It parses, and lsp has no "required": every key of an entry is optional.
    const v = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, s, .{});
    defer v.deinit();
}

test "M4b-1 R14: the schema has the workflow key with its limits" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try writeTypeBody(&out.writer, @import("types.zig").Workflow);
    try std.testing.expectEqualStrings("\"type\":\"object\",\"additionalProperties\":false,\"properties\":{\"check\":{\"type\":\"string\",\"minLength\":1},\"check_timeout_s\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":86400}}", out.written());
}
