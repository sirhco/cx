//! M3b R28–R31: git worktrees for cx: names, the git runner, `git worktree list` and the
//! worktrees in `<main>/.worktrees`. Depends on `shared` only: the caller gives the safety check
//! (`tools.git_files.checkAt`).
const std = @import("std");
pub const names = @import("names.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("names.zig");
}
