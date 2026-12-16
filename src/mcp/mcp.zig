//! MCP front door (M3a): MCP servers' tools as cx tools. Depends on `shared` and `config` only.
//! Pure parts: `names` (offered names), `content` (descriptions, schemas, results), `jsonrpc`.
const std = @import("std");
pub const names = @import("names.zig");
pub const content = @import("content.zig");
pub const jsonrpc = @import("jsonrpc.zig");
pub const stdio = @import("stdio.zig");
pub const client = @import("client.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("names.zig");
    _ = @import("content.zig");
    _ = @import("jsonrpc.zig");
    _ = @import("stdio.zig");
    _ = @import("stdio_test.zig");
    _ = @import("client.zig");
    _ = @import("client_test.zig");
}
