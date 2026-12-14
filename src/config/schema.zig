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
                try writeTypeBody(w, FT);
                try w.writeByte('}');
            }
            try w.writeByte('}');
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
