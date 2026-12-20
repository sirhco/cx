//! C1 R4: times `<bin> --help` and `<bin> --version` without hyperfine. Each run starts the
//! binary directly (no shell, as `hyperfine -N`), with stdin, stdout and stderr on /dev/null,
//! and is timed with the monotonic clock from just before the start to just after the wait.
//! 10 untimed runs, then 50 timed ones, per command.
//!
//! Prints `<bin> <flag>: median <x.xx> ms` for each. Exit 0; 1 when a median is over 5.00 ms;
//! 2 when a run exits non-zero, is killed, or cannot start.
//! Built by `zig build bench-startup` as `zig-out/bin/cx-bench-startup`; run by
//! `scripts/bench-startup.sh`.
const std = @import("std");
const Io = std.Io;

const warmup_runs = 10;
const timed_runs = 50;
const budget_ns: i96 = 5 * std.time.ns_per_ms;
const flags = [_][]const u8{ "--help", "--version" };

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var it = init.minimal.args.iterate();
    _ = it.next();
    const bin = it.next() orelse {
        std.debug.print("usage: cx-bench-startup <bin>\n", .{});
        std.process.exit(2);
    };
    var over = false;
    for (flags) |flag| {
        const median = medianNs(io, bin, flag) catch |e| {
            std.debug.print("{s} {s}: {t}\n", .{ bin, flag, e });
            std.process.exit(2);
        };
        try report(io, bin, flag, median);
        if (median > budget_ns) over = true;
    }
    if (over) std.process.exit(1);
}

/// One run of `bin flag`; its time in nanoseconds. `error.RunFailed` when it did not exit 0.
fn once(io: Io, bin: []const u8, flag: []const u8) !i96 {
    const t0 = Io.Timestamp.now(io, .awake);
    var child = try std.process.spawn(io, .{ .argv = &.{ bin, flag }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    const term = try child.wait(io);
    const t1 = Io.Timestamp.now(io, .awake);
    if (!term.success()) return error.RunFailed;
    return t0.durationTo(t1).nanoseconds;
}

fn medianNs(io: Io, bin: []const u8, flag: []const u8) !i96 {
    for (0..warmup_runs) |_| _ = try once(io, bin, flag);
    var times: [timed_runs]i96 = undefined;
    for (&times) |*t| t.* = try once(io, bin, flag);
    std.mem.sort(i96, &times, {}, std.sort.asc(i96));
    return @divFloor(times[timed_runs / 2 - 1] + times[timed_runs / 2], 2);
}

fn report(io: Io, bin: []const u8, flag: []const u8, ns: i96) !void {
    // Hundredths of a millisecond, rounded.
    const hundredths: u64 = @intCast(@divFloor(ns + 5_000, 10_000));
    var buf: [std.fs.max_path_bytes + 64]u8 = undefined;
    const line = try std.fmt.bufPrint(&buf, "{s} {s}: median {d}.{d:0>2} ms\n", .{ bin, flag, hundredths / 100, hundredths % 100 });
    try Io.File.stdout().writeStreamingAll(io, line);
}
