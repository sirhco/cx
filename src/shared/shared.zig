const std = @import("std");
pub const secret = @import("secret.zig");
pub const text = @import("text.zig");
pub const ids = @import("ids.zig");
pub const paths = @import("paths.zig");
pub const chat = @import("chat.zig");
pub const net = @import("net.zig");
pub const deadlines = @import("deadlines.zig");
pub const process = @import("process.zig");
pub const sanitize = @import("sanitize.zig");
pub const regular_file = @import("regular_file.zig");
pub const debug_io = @import("debug_io.zig");
pub const wildmatch = @import("wildmatch.zig");
pub const fold = @import("fold.zig");
pub const regex = @import("regex.zig");
pub const git_env = @import("git_env.zig");
pub const jsonrpc = @import("jsonrpc.zig");
pub const tail = @import("tail.zig");
pub const model_ref = @import("model_ref.zig");
/// Which lines changed between two texts: the cards' diff and the tools' counts (LA R1).
pub const line_diff = @import("line_diff.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("secret.zig");
    _ = @import("text.zig");
    _ = @import("ids.zig");
    _ = @import("paths.zig");
    _ = @import("chat.zig");
    _ = @import("net.zig");
    _ = @import("net_test.zig");
    _ = @import("deadlines.zig");
    _ = @import("process.zig");
    _ = @import("spawn.zig");
    _ = @import("spawn_test.zig");
    _ = @import("sanitize.zig");
    _ = @import("regular_file.zig");
    _ = @import("debug_io.zig");
    _ = @import("wildmatch.zig");
    _ = @import("fold.zig");
    _ = @import("regex.zig");
    _ = @import("git_env.zig");
    _ = @import("jsonrpc.zig");
    _ = @import("tail.zig");
    _ = @import("model_ref.zig");
    _ = @import("line_diff.zig");
}
