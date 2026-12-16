//! MCP front door (M3a): MCP servers' tools as cx tools. Depends on `shared` and `config` only.
//! Pure parts: `names` (offered names), `content` (descriptions, schemas, results), `jsonrpc`.
const std = @import("std");
pub const names = @import("names.zig");
pub const content = @import("content.zig");
pub const jsonrpc = @import("jsonrpc.zig");
pub const stdio = @import("stdio.zig");
pub const sse = @import("sse.zig");
pub const http = @import("http.zig");
pub const client = @import("client.zig");
pub const manager = @import("manager.zig");
pub const Manager = manager.Manager;
pub const max_servers = manager.max_servers;

test {
    std.testing.refAllDecls(@This());
    _ = @import("names.zig");
    _ = @import("content.zig");
    _ = @import("jsonrpc.zig");
    _ = @import("stdio.zig");
    _ = @import("stdio_test.zig");
    _ = @import("client.zig");
    _ = @import("client_test.zig");
    _ = @import("manager.zig");
    _ = @import("manager_test.zig");
    _ = @import("sse.zig");
    _ = @import("http.zig");
    _ = @import("http_test.zig");
}
