//! ACP front door (M3c): `cx acp` serves the Agent Client Protocol (v1, JSON-RPC 2.0 over stdio)
//! to an editor. Depends on the front doors of `shared`, `agent`, `config`, `gateway`,
//! `permissions`, `runtime`, `skills`, `subagent` and `tools`.
const std = @import("std");
const shared = @import("../shared/shared.zig");
pub const wire = @import("wire.zig");
pub const kinds = @import("kinds.zig");
pub const commands = @import("commands.zig");
pub const server = @import("server.zig");
pub const permission = @import("permission.zig");
pub const surface = @import("surface.zig");
pub const sessions = @import("sessions.zig");
pub const replay = @import("replay.zig");
const dispatch = @import("dispatch.zig");

pub const Options = dispatch.Options;
/// R13: the stdin reader's buffer: one 4 MiB line and its `\r\n`.
pub const line_buffer_bytes = shared.jsonrpc.max_message_bytes + 2;

/// R1: serves ACP on `in` and `out` until `in` ends; warnings go to `err`. 0, or 1 when `out`
/// failed. No I/O happens before the `initialize` reply but reading `in`.
pub const serve = dispatch.serve;

test {
    std.testing.refAllDecls(@This());
    _ = @import("wire.zig");
    _ = @import("kinds.zig");
    _ = @import("commands.zig");
    _ = @import("server.zig");
    _ = @import("permission.zig");
    _ = @import("surface.zig");
    _ = @import("sessions.zig");
    _ = @import("replay.zig");
    _ = @import("dispatch.zig");
}

test "M3c R13 (M5): the reader's buffer holds a 4 MiB line that ends in \\r\\n" {
    const max = shared.jsonrpc.max_message_bytes;
    const data = try std.testing.allocator.alloc(u8, max + 2);
    defer std.testing.allocator.free(data);
    @memset(data, 'x');
    data[max] = '\r';
    data[max + 1] = '\n';
    const buf = try std.testing.allocator.alloc(u8, line_buffer_bytes);
    defer std.testing.allocator.free(buf);
    var in: std.testing.Reader = .init(buf, &.{.{ .buffer = data }});
    try std.testing.expectEqual(max + 1, (try in.interface.takeDelimiter('\n')).?.len);
}
