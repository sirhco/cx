//! Hooks front door (M2c): the user's commands at fixed points of a session, in Claude Code's
//! format. Depends on `shared` and `config` only. `names` maps tool names and arguments,
//! `payload` builds what a hook reads on stdin, `verdict` reads what it answers and combines
//! several answers, `fingerprint` is what a project's trust is stored for.
const std = @import("std");
const config = @import("../config/config.zig");
pub const names = @import("names.zig");
pub const payload = @import("payload.zig");
pub const verdict = @import("verdict.zig");
pub const fingerprint = @import("fingerprint.zig").fingerprint;
pub const Hook = config.Hook;
pub const Event = config.HookEvent;

test {
    std.testing.refAllDecls(@This());
    _ = @import("names.zig");
    _ = @import("payload.zig");
    _ = @import("verdict.zig");
    _ = @import("fingerprint.zig");
}
