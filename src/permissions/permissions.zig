//! Permissions front door. M1 has only the built-in default; rulesets arrive in M2.
const std = @import("std");
pub const command = @import("command.zig");
pub const danger = @import("danger.zig");
pub const git_repo = @import("git_repo.zig");
pub const read_only = @import("read_only.zig");

pub const Effect = enum { read, write, exec, net, meta };
pub const Decision = enum { allow, ask, deny };

/// M1 default before rulesets (M2): reads and bookkeeping run; everything else asks.
pub fn m1Default(effect: Effect) Decision {
    return switch (effect) {
        .read, .meta => .allow,
        .write, .exec, .net => .ask,
    };
}

test {
    std.testing.refAllDecls(@This());
}
