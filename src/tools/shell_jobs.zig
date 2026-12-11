//! Stub until Task 26 replaces it (same `init`/`deinit` signatures).
pub const ShellJobs = struct {
    pub fn init(_: @import("std").mem.Allocator) ShellJobs {
        return .{};
    }
    pub fn deinit(_: *ShellJobs, _: @import("std").Io) void {}
};
