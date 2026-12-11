const std = @import("std");
pub const secret = @import("secret.zig");
pub const text = @import("text.zig");
pub const ids = @import("ids.zig");
pub const paths = @import("paths.zig");
pub const chat = @import("chat.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("secret.zig");
    _ = @import("text.zig");
    _ = @import("ids.zig");
    _ = @import("paths.zig");
    _ = @import("chat.zig");
}
