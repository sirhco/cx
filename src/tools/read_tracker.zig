//! Stub until Task 23 replaces it (same `init`/`deinit` signatures).
pub const ReadTracker = struct {
    pub fn init(_: @import("std").mem.Allocator) ReadTracker {
        return .{};
    }
    pub fn deinit(_: *ReadTracker) void {}
};
