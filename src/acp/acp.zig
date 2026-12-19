//! ACP front door (M3c): `cx acp` serves the Agent Client Protocol (v1, JSON-RPC 2.0 over stdio)
//! to an editor. Depends on the front doors of `shared`, `agent`, `config`, `gateway`,
//! `permissions`, `runtime`, `skills`, `subagent` and `tools`.
const std = @import("std");
pub const wire = @import("wire.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("wire.zig");
}
