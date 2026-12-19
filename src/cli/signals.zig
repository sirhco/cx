//! SIGINT, SIGTERM and SIGHUP for the commands without a UI (`cx ask`, `cx workflow`; M4b-1
//! R20), moved from `ask_cmd.zig`.
//!
//! The first of these signals sets the runtime's cancel flag, which the turns poll, so a
//! running tool's process group is stopped before cx exits (dying on the default action
//! would leave it running). A SIGINT or SIGTERM after that ends all commands and exits at
//! once with code 1. A further SIGHUP does not: when a window closes, the terminal and the
//! shell both send one, and the turn is to log its results. The handler only touches
//! atomics, `kill` and `_exit`.
const std = @import("std");
const shared = @import("../shared/shared.zig");

pub const cancel_signals = [_]std.posix.SIG{ .INT, .TERM, .HUP };

var cancel_requested = std.atomic.Value(bool).init(false);
var cancel_flag = std.atomic.Value(?*std.atomic.Value(bool)).init(null);
var saved_actions: [cancel_signals.len]std.posix.Sigaction = undefined;

fn onCancelSignal(sig: std.posix.SIG) callconv(.c) void {
    if (cancel_requested.swap(true, .seq_cst) and sig != .HUP) shared.process.endNow(nothing);
    if (cancel_flag.load(.acquire)) |c| c.store(true, .release);
}

fn nothing() void {}

pub fn installCancelSignals(flag: *std.atomic.Value(bool)) void {
    cancel_requested.store(false, .monotonic);
    cancel_flag.store(flag, .release);
    const act: std.posix.Sigaction = .{ .handler = .{ .handler = onCancelSignal }, .mask = std.posix.sigemptyset(), .flags = 0 };
    for (cancel_signals, &saved_actions) |sig, *saved| std.posix.sigaction(sig, &act, saved);
}

/// Puts back the handlers `installCancelSignals` replaced, then forgets the flag.
pub fn restoreCancelSignals() void {
    for (cancel_signals, &saved_actions) |sig, *saved| std.posix.sigaction(sig, saved, null);
    cancel_flag.store(null, .release);
    cancel_requested.store(false, .monotonic);
}

test "SIGINT, SIGTERM and SIGHUP set the cancel flag once installed, and restore puts the old handlers back" {
    var before: [cancel_signals.len]std.posix.Sigaction = undefined;
    for (cancel_signals, &before) |sig, *b| std.posix.sigaction(sig, null, b);
    for (cancel_signals) |sig| {
        var flag = std.atomic.Value(bool).init(false);
        installCancelSignals(&flag);
        defer restoreCancelSignals();
        try std.posix.raise(sig);
        try std.testing.expect(flag.load(.acquire));
        try std.testing.expect(cancel_requested.load(.monotonic));
    }
    for (cancel_signals, before) |sig, b| {
        var after: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, null, &after);
        try std.testing.expectEqual(b.handler.handler, after.handler.handler);
    }
    try std.testing.expect(cancel_flag.load(.acquire) == null);
}
