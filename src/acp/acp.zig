//! ACP front door (M3c): `cx acp` serves the Agent Client Protocol (v1, JSON-RPC 2.0 over stdio)
//! to an editor. Depends on the front doors of `shared`, `agent`, `config`, `gateway`,
//! `permissions`, `runtime`, `skills`, `subagent` and `tools`.
const std = @import("std");
pub const wire = @import("wire.zig");
pub const kinds = @import("kinds.zig");
pub const commands = @import("commands.zig");
pub const server = @import("server.zig");
pub const permission = @import("permission.zig");
pub const surface = @import("surface.zig");
pub const sessions = @import("sessions.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("wire.zig");
    _ = @import("kinds.zig");
    _ = @import("commands.zig");
    _ = @import("server.zig");
    _ = @import("permission.zig");
    _ = @import("surface.zig");
    _ = @import("sessions.zig");
}
