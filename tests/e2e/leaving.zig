//! What is left behind when cx is told to end in a hurry: no command, and a terminal as it was.
const std = @import("std");
const H = @import("harness.zig");
const term = @import("term.zig");
const Term = term.Term;

const io = std.testing.io;
const expect = std.testing.expect;
const SIG = std.posix.SIG;

/// Ignores what a window that closes, and a polite cx, would send.
const command = "trap '' HUP TERM INT; echo $$ > pid; sleep 60 & wait";
const cancelled_call = &.{ "\"role\":\"tool\"", "\"status\":\"cancelled\"" };

const Runs = enum { background, foreground };

fn script(runs: Runs) []const u8 {
    return switch (runs) {
        .background => "{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"" ++ command ++ "\",\"background\":true}}]}\n{\"sleep_ms\":60000}\n",
        .foreground => "{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"" ++ command ++ "\"}}]}\n{\"text\":\"late\"}\n",
    };
}

/// The UI with a command that runs, and a turn that does not end by itself.
fn withCommand(p: *H.Project, runs: Runs) !*Term {
    const t = try Term.start(p, &.{});
    errdefer t.deinit();
    try t.see("fake/m · build · ask");
    try t.send("go\r");
    try t.see("Allow shell?");
    try io.sleep(.fromMilliseconds(1100), .awake); // until `y` answers
    try t.send("y");
    try p.waitForFile("pid", term.wait_ms);
    if (runs == .background) try t.see("waiting for the model");
    return t;
}

fn sendBoth(pid: std.posix.pid_t, sigs: [2]SIG, gap_us: i64) !void {
    try std.posix.kill(pid, sigs[0]);
    try io.sleep(.fromMicroseconds(gap_us), .awake);
    // It may have ended by now; it is not waited for yet, so the id is still its own.
    std.posix.kill(pid, sigs[1]) catch |e| if (e != error.ProcessNotFound) return e;
}

/// Its own end, or the second signal's when the old handlers were back by then.
fn expectEnd(end: std.process.Child.Term, second: SIG) !void {
    switch (end) {
        .exited => |code| try std.testing.expectEqual(@as(u8, 1), code),
        else => try std.testing.expectEqual(std.process.Child.Term{ .signal = second }, end),
    }
}

fn restored(t: *Term) !void {
    try expect(t.vt.cursor_shown and !t.vt.paste_mode and !t.vt.in_update);
    const s = try t.pty.settings();
    try expect(s.lflag.ECHO and s.lflag.ICANON and s.lflag.ISIG and s.oflag.OPOST);
    try expect(t.pty.blocking());
}

test "R4: two signals to the UI leave no command behind, and a second SIGHUP changes nothing" {
    for ([_]Runs{ .background, .foreground }) |runs| {
        for ([_][2]SIG{ .{ .HUP, .HUP }, .{ .HUP, .TERM }, .{ .INT, .INT } }) |sigs| for ([_]i64{ 300, 2000 }) |gap| {
            errdefer std.debug.print("{t} {t} {t} {d} us\n", .{ runs, sigs[0], sigs[1], gap });
            const p = try H.Project.init(script(runs));
            defer p.deinit();
            defer p.killGroupFromPidFile("pid");
            const t = try withCommand(p, runs);
            defer t.deinit();
            const group = try p.readPidFile("pid");
            try sendBoth(t.child.id.?, sigs, gap);
            if (t.exit()) |code| try std.testing.expectEqual(@as(u8, 1), code) else |e| if (e != error.KilledBySignal) return e;
            try expect(H.groupGoneWithin(group, 1000));
            try restored(t);
            if (sigs[1] != .HUP) continue; // ended at once
            // As after one signal.
            try expect(std.mem.indexOf(u8, try p.sessionLog(), "{\"turn_end\":{\"status\":\"cancelled\"}}") != null);
            if (runs == .foreground) try expect(try p.sessionLogHasLine(cancelled_call));
            try t.see("session: ");
        };
    }
}

test "R4: a signal at any moment of the way out leaves no job and no changed terminal" {
    // Into the wait for the turn, the last frame, and the time when the old handlers are back.
    var gap: i64 = 0;
    while (gap <= 24_000) : (gap += 3000) {
        const second: SIG = if (@mod(gap, 2000) == 0) .HUP else .TERM;
        errdefer std.debug.print("{t} after {d} us\n", .{ second, gap });
        const p = try H.Project.init(script(.background));
        defer p.deinit();
        defer p.killGroupFromPidFile("pid");
        const t = try withCommand(p, .background);
        defer t.deinit();
        const group = try p.readPidFile("pid");
        try sendBoth(t.child.id.?, .{ .HUP, second }, gap);
        // With its old handlers, cx dies of the second one.
        if (t.exit()) |code| try std.testing.expectEqual(@as(u8, 1), code) else |e| if (e != error.KilledBySignal) return e;
        try expect(H.groupGoneWithin(group, 1000));
        try restored(t);
    }
}

test "R4: a signal while commands are being started leaves none behind" {
    // Each writes its pid in a file of its own.
    const eight = comptime calls: {
        const call = "{\"name\":\"shell\",\"args\":{\"command\":\"echo $$ > $$.pid; sleep 60\",\"background\":true}}";
        var all: []const u8 = call;
        for (1..8) |_| all = all ++ "," ++ call;
        break :calls all;
    };
    for (0..12) |i| {
        const p = try H.Project.init("{\"tool_calls\":[" ++ eight ++ "]}\n{\"sleep_ms\":60000}\n");
        defer p.deinit();
        var child = try p.spawn(&.{ "ask", "--yes", "go" });
        defer H.stopBounded(&child, 10_000);
        try p.waitForSessionLogContaining("tool_calls", 10_000);
        try io.sleep(.fromMicroseconds(@intCast(i * 1500)), .awake);
        try sendBoth(child.id.?, .{ .INT, .INT }, 300);
        _ = try H.waitBounded(&child, 10_000);
        try io.sleep(.fromMilliseconds(100), .awake); // a survivor has written its file by then
        var dir = try p.tmp.dir.openDir(io, "repo", .{ .iterate = true });
        defer dir.close(io);
        var left: usize = 0;
        var it = dir.iterate();
        while (try it.next(io)) |e| if (std.mem.endsWith(u8, e.name, ".pid")) {
            const pid = p.readPidFile(e.name) catch continue; // it ended before it had written
            if (H.groupGoneWithin(pid, 500)) continue;
            p.killGroupFromPidFile(e.name);
            left += 1;
        };
        try std.testing.expectEqual(@as(usize, 0), left);
    }
}

test "R4: a panic leaves no command behind" {
    const p = try H.Project.init("{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"" ++ command ++ "\",\"background\":true}},{\"name\":\"shell\",\"args\":{\"command\":\"while [ ! -s pid ]; do sleep 0.01; done\"}}]}\n{\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"pid\"}}]}\n");
    defer p.deinit();
    defer p.killGroupFromPidFile("pid");
    try p.env.put("CX_TEST_PANIC", "read");
    var child = try p.spawn(&.{ "ask", "--yes", "go" });
    defer H.stopBounded(&child, 10_000);
    try std.testing.expectEqual(std.process.Child.Term{ .signal = .ABRT }, try H.waitBounded(&child, 10_000));
    try expect(H.groupGoneWithin(try p.readPidFile("pid"), 1000));
}

test "R15: two signals to cx ask leave no command behind" {
    for ([_]Runs{ .background, .foreground }) |runs| {
        for ([_][2]SIG{ .{ .INT, .INT }, .{ .HUP, .HUP }, .{ .HUP, .TERM } }) |sigs| for ([_]i64{ 300, 3000 }) |gap| {
            errdefer std.debug.print("{t} {t} {t} {d} us\n", .{ runs, sigs[0], sigs[1], gap });
            const p = try H.Project.init(script(runs));
            defer p.deinit();
            defer p.killGroupFromPidFile("pid");
            var child = try p.spawn(&.{ "ask", "--yes", "go" });
            defer H.stopBounded(&child, 10_000);
            try p.waitForFile("pid", 10_000);
            const group = try p.readPidFile("pid");
            if (runs == .background) try p.waitForSessionLogContaining("started job", 10_000);
            try sendBoth(child.id.?, sigs, gap);
            try expectEnd(try H.waitBounded(&child, 10_000), sigs[1]);
            try expect(H.groupGoneWithin(group, 1000));
            if (sigs[1] == .HUP and runs == .foreground) try expect(try p.sessionLogHasLine(cancelled_call));
        };
    }
}
