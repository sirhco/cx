//! The `Io` that `std.debug` uses in cx and in its tests.
//!
//! In a Debug build every allocation records a stack trace. On macOS that takes a lock of the
//! debug info (`std/debug/SelfInfo/MachO.zig`, Zig 0.17.1) with a wait that can be canceled, and
//! the trace drops the error. So an allocation of a canceled task, while another thread
//! allocates, took the cancel away and the task ran on. Here that wait cannot be canceled.
//!
//! Imports only `std`: the build also copies this file next to the test runner (`build.zig`).
const std = @import("std");

const base = std.Io.Threaded.global_single_threaded.io();

const vtable: std.Io.VTable = blk: {
    var v = base.vtable.*;
    v.futexWait = futexWait;
    break :blk v;
};

/// For `std_options_debug_io` of a root file.
pub const io: std.Io = .{ .userdata = base.userdata, .vtable = &vtable };

fn futexWait(userdata: ?*anyopaque, ptr: *const u32, expected: u32, timeout: std.Io.Timeout) std.Io.Cancelable!void {
    // Without a timeout only: a wait that ends by itself is not one of a lock.
    if (timeout != .none) return base.vtable.futexWait(userdata, ptr, expected, timeout);
    base.vtable.futexWaitUncancelable(userdata, ptr, expected);
}

test "a cancel is still pending after allocations that wait for the lock of the debug info" {
    const T = std.testing;
    const S = struct {
        var stop: std.atomic.Value(bool) = .init(false);

        fn allocate(n: usize) void {
            for (0..n) |_| T.allocator.free(T.allocator.alloc(u8, 16) catch return);
        }
        fn contend() void {
            while (!stop.load(.acquire)) allocate(50);
        }
        fn canceled(ready: *std.Io.Event) std.Io.Cancelable!void {
            const was = T.io.swapCancelProtection(.blocked);
            ready.set(T.io);
            T.io.sleep(.fromMilliseconds(50), .awake) catch {};
            _ = T.io.swapCancelProtection(was);
            allocate(2000);
            try T.io.checkCancel();
        }
    };
    S.stop.store(false, .release);
    var threads: [3]std.Thread = undefined;
    var started: usize = 0;
    defer {
        S.stop.store(true, .release);
        for (threads[0..started]) |t| t.join();
    }
    for (&threads) |*t| {
        t.* = try std.Thread.spawn(.{}, S.contend, .{});
        started += 1;
    }
    for (0..5) |_| {
        var ready: std.Io.Event = .unset;
        var task = try T.io.concurrent(S.canceled, .{&ready});
        ready.waitUncancelable(T.io);
        try T.expectError(error.Canceled, task.cancel(T.io));
    }
}
