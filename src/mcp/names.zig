//! The name cx offers for an MCP server's tool (M3a R5): `mcp__<server>__<tool>`. A server
//! name has no `_`, so the server is always the text between `mcp__` and the next `_`.
const std = @import("std");

pub const prefix = "mcp__";
/// Providers accept tool names of at most 64 characters.
pub const max_name_bytes = 64;
/// `_` and 8 hex digits end a name that was cut.
const hash_part = 9;

/// Each character of `tool` outside `[A-Za-z0-9_-]` (and each byte that is not UTF-8) becomes
/// `_`. Past 64 bytes the `mcp__<server>__` part stays whole and the tool part is cut so that
/// the name ends with `_` and the first 8 hex digits of SHA-256 of `<server>/<tool>`.
pub fn offered(a: std.mem.Allocator, server: []const u8, tool: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(a, prefix.len + server.len + 2 + tool.len);
    out.appendSliceAssumeCapacity(prefix);
    out.appendSliceAssumeCapacity(server);
    out.appendSliceAssumeCapacity("__");
    var i: usize = 0;
    while (i < tool.len) {
        const c = tool[i];
        if (c < 0x80) {
            out.appendAssumeCapacity(if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-') c else '_');
            i += 1;
            continue;
        }
        const n: usize = std.unicode.utf8ByteSequenceLength(c) catch 1;
        const whole = n > 1 and i + n <= tool.len and std.unicode.utf8ValidateSlice(tool[i .. i + n]);
        out.appendAssumeCapacity('_');
        i += if (whole) n else 1;
    }
    if (out.items.len <= max_name_bytes) return out.items;
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    h.update(server);
    h.update("/");
    h.update(tool);
    var digest: [32]u8 = undefined;
    h.final(&digest);
    const hex = std.fmt.bytesToHex(digest[0..4].*, .lower);
    out.shrinkRetainingCapacity(max_name_bytes - hash_part);
    out.appendAssumeCapacity('_');
    out.appendSliceAssumeCapacity(&hex);
    return out.items;
}

pub const Split = struct { server: []const u8, tool: []const u8 };

/// The server and the (offered) tool part of an offered name; null for any other name.
pub fn split(name: []const u8) ?Split {
    if (!std.mem.startsWith(u8, name, prefix)) return null;
    const rest = name[prefix.len..];
    const end = std.mem.indexOfScalar(u8, rest, '_') orelse return null;
    if (end == 0 or !std.mem.startsWith(u8, rest[end..], "__") or rest.len == end + 2) return null;
    return .{ .server = rest[0..end], .tool = rest[end + 2 ..] };
}

const repeat = @import("fuzz_seed").repeat;

test "R5: offered names clean the tool's name, keep the server boundary and cut past 64 with a hash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("mcp__s__a_b_c", try offered(a, "s", "a.b c"));
    try std.testing.expectEqualStrings("mcp__s__caf__x", try offered(a, "s", "café x"));
    try std.testing.expectEqualStrings("mcp__s__a_b", try offered(a, "s", "a\xffb"));
    const nested = try offered(a, "a", "b__c");
    try std.testing.expectEqualStrings("mcp__a__b__c", nested);
    const sp = split(nested).?;
    try std.testing.expectEqualStrings("a", sp.server);
    try std.testing.expectEqualStrings("b__c", sp.tool);
    const long_tool = repeat("t", 70);
    const cut_name = try offered(a, "srv", long_tool);
    try std.testing.expectEqual(@as(usize, 64), cut_name.len);
    try std.testing.expect(std.mem.startsWith(u8, cut_name, "mcp__srv__ttt"));
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash("srv/" ++ long_tool, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..4].*, .lower);
    try std.testing.expectEqual(@as(u8, '_'), cut_name[55]);
    try std.testing.expectEqualStrings(&hex, cut_name[56..]);
    try std.testing.expectEqualStrings("mcp__srv__" ++ repeat("t", 45), cut_name[0..55]);
    try std.testing.expectEqual(@as(usize, 64), (try offered(a, "s", repeat("t", 59))).len);
    try std.testing.expectEqualStrings("mcp__s__" ++ repeat("t", 56), try offered(a, "s", repeat("t", 56)));
    for ([_][]const u8{ "read", "mcp_x", "mcp__", "mcp__a", "mcp__a_b", "mcp____t" }) |n| try std.testing.expectEqual(@as(?Split, null), split(n));
    try std.testing.expectEqualStrings("github", split("mcp__github__x").?.server);
}
