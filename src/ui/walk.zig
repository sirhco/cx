//! Lists the project's files for `@`, on a task of its own. The loop learns through `done` and a
//! wake-up that the list is there, and nothing in the UI waits for it.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("../shared/shared.zig");
const tools = @import("../tools/tools.zig");
const Tty = @import("tty.zig").Tty;

pub const Walk = struct {
    /// All of it is borrowed until the task has ended.
    in: Input,
    arena: std.heap.ArenaAllocator,
    /// Valid once `done` is set; empty when the walk failed. In `arena`.
    files: []const []const u8 = &.{},
    cancel: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    future: std.Io.Future(void) = undefined,

    pub const Input = struct {
        /// Must be thread-safe.
        gpa: std.mem.Allocator,
        io: std.Io,
        env: *const std.process.Environ.Map,
        root: []const u8,
        cwd: []const u8,
        /// The same one for every list. Only one list runs at a time.
        mounts: *tools.Mounts,
        tty: *const Tty,
        /// `list`, unless a test replaces it.
        run: *const fn (*Walk) anyerror!void,
    };

    /// Null when there is no memory or no task for it: then there is nothing to complete, and
    /// nothing else is lost.
    pub fn start(in: Input) ?*Walk {
        const w = in.gpa.create(Walk) catch return null;
        w.* = .{ .in = in, .arena = .init(in.gpa) };
        w.future = in.io.concurrent(task, .{w}) catch {
            in.gpa.destroy(w);
            return null;
        };
        return w;
    }

    /// Waits for the task and frees `w`. The caller owns the result, which holds `files`.
    pub fn end(w: *Walk) std.heap.ArenaAllocator {
        w.future.await(w.in.io);
        defer w.in.gpa.destroy(w);
        return w.arena;
    }

    /// Nobody cancels it through `std.Io`, so there is no cancel to pass on.
    fn task(w: *Walk) void {
        if (builtin.mode == .debug and w.in.env.get("CX_TEST_HANG_WALK") != null) hang(w.in.io);
        w.in.run(w) catch {};
        w.done.store(true, .release);
        w.in.tty.wakeUp();
    }

    /// As on a disk that does not answer: for tests of how the UI goes on and is left then.
    fn hang(io: std.Io) noreturn {
        while (true) io.sleep(.fromSeconds(3600), .awake) catch {};
    }

    pub fn list(w: *Walk) anyerror!void {
        const a = w.arena.allocator();
        const all = try tools.projectFiles(a, w.in.gpa, w.in.io, w.in.env, w.in.root, w.in.cwd, w.in.mounts, &w.cancel);
        var kept: std.ArrayList([]const u8) = try .initCapacity(a, all.len);
        for (all) |f| if (try typeable(w.in.gpa, f)) kept.appendAssumeCapacity(f);
        w.files = kept.items;
    }
};

/// Whether the composer can show and hold the name as it is.
fn typeable(gpa: std.mem.Allocator, name: []const u8) !bool {
    if (std.mem.indexOfAny(u8, name, "\n\t") != null) return false;
    const safe = try shared.sanitize.strip(gpa, name);
    defer gpa.free(safe);
    return std.mem.eql(u8, safe, name);
}

// ---------------------------------------------------------------- tests

test "R26, R8: names that could steer the terminal or break the line are not offered" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const good = [_][]const u8{ "a b.txt", "日本.md", "@types/node.d.ts" };
    const bad = [_][]const u8{ "x\x1b[2J", "x\ny", "x\ty", "x\ry", "x\u{202e}y", "x\u{9b}31m", "x\x7f", "d\x1b[8m/inside" };
    for (good ++ bad) |name| {
        if (std.fs.path.dirname(name)) |d| try tmp.dir.createDirPath(io, d);
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
    }
    // macOS takes no name that is not UTF-8.
    tmp.dir.writeFile(io, .{ .sub_path = "x\xff", .data = "" }) catch {};
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env: std.process.Environ.Map = .init(a);
    try env.put("CX_HOME", try std.fs.path.join(a, &.{ root, "home" }));
    var mounts: tools.Mounts = .{};
    var w: Walk = .{
        .in = .{ .gpa = std.testing.allocator, .io = io, .env = &env, .root = root, .cwd = root, .mounts = &mounts, .tty = undefined, .run = Walk.list },
        .arena = .init(std.testing.allocator),
    };
    defer w.arena.deinit();
    try w.list();
    try std.testing.expectEqual(good.len, w.files.len);
    for (good) |name| {
        for (w.files) |f| {
            if (std.mem.eql(u8, f, name)) break;
        } else return error.NotListed;
    }
}

const TestUi = @import("test_ui.zig").TestUi;
const untilInput = @import("test_ui.zig").untilInput;
const expect = std.testing.expect;

/// A walk that takes as long as the test wants.
const Slow = struct {
    var go: std.atomic.Value(bool) = .init(false);
    var names: []const []const u8 = &.{};

    fn run(w: *Walk) anyerror!void {
        while (!go.load(.acquire)) try w.in.io.sleep(.fromMilliseconds(1), .awake);
        w.in.mounts.walks += 1;
        const a = w.arena.allocator();
        const files = try a.alloc([]const u8, names.len);
        for (files, names) |*f, n| f.* = if (n.len > 0) try a.dupe(u8, n) else return error.DiskFailed;
        w.files = files;
    }

    fn start(t: *TestUi, n: []const []const u8) void {
        go.store(false, .release);
        names = n;
        t.ui.o.walk = run;
        t.ui.startWalk();
    }

    /// Lets it end, and waits for that.
    fn end(t: *TestUi) !void {
        go.store(true, .release);
        for (0..10_000) |_| {
            if (t.ui.walk.?.done.load(.acquire)) return;
            try std.testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        return error.WalkNeverEnded;
    }
};

fn untilTurnEnds(t: *TestUi) !void {
    for (0..10_000) |_| {
        try t.ui.drain();
        if (t.ui.turn == null) return;
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.TurnNeverEnded;
}

test "R26: typing, a turn and the wait on the way out go on while the walk does not end" {
    const t = try TestUi.init("{\"text\":\"Finished.\"}\n");
    defer t.deinit();
    const ui = &t.ui;
    Slow.start(t, &.{"src/main.zig"});
    defer Slow.go.store(true, .release);
    try t.typed("see @ma", 0);
    ui.takeFiles();
    try ui.paint();
    try expect(std.mem.indexOf(u8, try t.written(), "see @ma") != null);
    try t.typed("\r", 1); // there is no list, so this sends
    try ui.act();
    try expect(ui.turn != null);
    try untilTurnEnds(t);
    ui.startWalk(); // as the loop does now: one at a time
    try ui.paint();
    try expect(std.mem.indexOf(u8, try t.written(), "Finished.") != null);

    try expect(!ui.walk.?.done.load(.acquire) and ui.walk_again);
    // Time that the exit has spent on the turn counts for the walk too.
    const began = ui.now();
    try expect(!ui.waitForWalk(began - 1));
    try expect(ui.now() - began < 1000);
    try expect(!ui.waitForWalk(began + 50));
    try expect(ui.now() - began >= 50);

    try Slow.end(t);
    ui.takeFiles();
    try t.typed("@ma", 2);
    try expect(ui.app.complete.isOpen());
    try expect(ui.walk != null and !ui.walk_again); // for what the turn made
}

test "R26: a list that comes while keys wait is not what they choose from" {
    const t = try TestUi.init("{\"text\":\"Finished.\"}\n");
    defer t.deinit();
    const ui = &t.ui;
    Slow.start(t, &.{"src/main.zig"});
    try t.typed("see @ma", 0);
    try ui.paint();
    try Slow.end(t);
    try t.pty.write("\r");
    try untilInput(ui);
    ui.takeFiles();
    try expect(ui.walk != null and !ui.app.complete.isOpen());
    try t.typed("", 1); // reads the Enter
    try ui.act();
    try expect(ui.turn != null);
    try untilTurnEnds(t);
    ui.takeFiles();
    try expect(ui.walk == null);
    try t.typed("@ma\t", 2);
    try std.testing.expectEqualStrings("src/main.zig ", ui.app.editor.text.items);
}

test "R26: new files, or none after a failed walk, take the place of the old ones, which are freed" {
    const t = try TestUi.init("");
    defer t.deinit();
    const ui = &t.ui;
    try t.typed("@ma", 0);
    for ([_][]const []const u8{ &.{ "main", "mail" }, &.{ "a/main", "mail" }, &.{ "main", "" }, &.{"ma"} }, [_][]const u8{ "main", "mail", "", "ma" }) |names, want| {
        Slow.start(t, names);
        try Slow.end(t);
        ui.takeFiles();
        try ui.paint();
        _ = try t.written();
        const c = &ui.app.complete;
        try std.testing.expectEqualStrings(want, if (c.isOpen()) c.files.?[c.matches[c.selected]] else "");
        if (c.len > 1) try t.typed("\x1b[B\x1b[A\x1b[B", 1);
        try ui.paint();
        _ = try t.written();
    }
}

test "R26: every list of the UI gets the same memory of mounts" {
    const t = try TestUi.init("");
    defer t.deinit();
    for (1..4) |n| {
        Slow.start(t, &.{"main"});
        try Slow.end(t);
        t.ui.takeFiles();
        try std.testing.expectEqual(n, t.ui.mounts.walks);
    }
}
