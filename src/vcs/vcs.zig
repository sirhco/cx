//! M3b R28–R31: git worktrees for cx: names, the git runner, `git worktree list` and the
//! worktrees in `<main>/.worktrees`. Depends on `shared` only: the caller gives the safety check
//! (`tools.git_files.checkAt`).
const std = @import("std");
pub const names = @import("names.zig");
pub const git = @import("git.zig");
pub const porcelain = @import("porcelain.zig");
pub const worktrees = @import("worktrees.zig");
/// M4b-1: the git steps of `cx workflow`.
pub const repo = @import("repo.zig");
pub const MergeResult = repo.MergeResult;
pub const Diff = repo.Diff;
pub const Worktrees = worktrees.Worktrees;
pub const Made = worktrees.Made;
pub const Listed = worktrees.Listed;
pub const State = worktrees.State;
pub const Changes = worktrees.Changes;
/// Temp repositories, for tests here and in `cli` and `subagent`.
pub const testing = @import("testing.zig");
pub const Git = git.Git;
pub const SafeCheck = git.SafeCheck;
pub const Error = git.Error;
pub const unsafe_text = git.unsafe_text;
pub const not_a_repository_text = git.not_a_repository_text;

test {
    std.testing.refAllDecls(@This());
    _ = @import("names.zig");
    _ = @import("git.zig");
    _ = @import("porcelain.zig");
    _ = @import("worktrees.zig");
    _ = @import("worktrees_test.zig");
    _ = @import("repo.zig");
    _ = @import("repo_test.zig");
    _ = @import("testing.zig");
}
