//! Language-server front door (M4a): after `edit`, `write` or `apply_patch`, the errors that the
//! file's language server reports, appended to the tool's result. Depends on `shared` and
//! `config` only; `runtime` holds the `Manager` and hands it to the tools as a `Diagnoser`.
const std = @import("std");
pub const servers = @import("servers.zig");
pub const frame = @import("frame.zig");
pub const report = @import("report.zig");
pub const docs = @import("docs.zig");
pub const client = @import("client.zig");
pub const manager = @import("manager.zig");
pub const Manager = manager.Manager;
pub const ManagerOptions = manager.Options;
pub const Written = manager.Written;
pub const File = manager.File;
pub const max_servers = manager.max_servers;
pub const max_events = manager.max_events;
pub const deadline_ms = manager.deadline_ms;
pub const quiet_ms = manager.quiet_ms;
pub const Server = servers.Server;
pub const Listed = servers.Listed;
pub const builtins = servers.builtins;
pub const resolve = servers.resolve;
pub const detect = servers.detect;

test {
    std.testing.refAllDecls(@This());
    _ = @import("servers.zig");
    _ = @import("frame.zig");
    _ = @import("report.zig");
    _ = @import("docs.zig");
    _ = @import("fuzz.zig");
    _ = @import("client_test.zig");
    _ = @import("manager.zig");
    _ = @import("manager_test.zig");
}
