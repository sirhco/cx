//! What the UI's tests share: an `App` without a terminal, and a `Ui` on a pseudo-terminal.
const std = @import("std");
const app_mod = @import("app.zig");
const bridge = @import("bridge.zig");
const copilot_list_ui = @import("copilot_list_ui.zig");
const keys = @import("keys.zig");
const run = @import("run.zig");
const session = @import("../session/session.zig");
const App = app_mod.App;
const Pty = @import("pty").Pty;
const Row = @import("wrap.zig").Row;

/// An `App` on a small screen, with a clock that tests set.
pub const Harness = struct {
    app: App,
    arena: std.heap.ArenaAllocator,
    now: i64 = 1_000_000,
    /// Everything that was finished, one line per row.
    transcript: std.ArrayList(u8) = .empty,

    pub fn init() Harness {
        return .{ .app = .init(std.testing.allocator, .{ .cols = 60, .rows = 20 }), .arena = .init(std.testing.allocator) };
    }
    pub fn deinit(h: *Harness) void {
        h.app.deinit();
        h.arena.deinit();
    }
    pub fn typed(h: *Harness, input: []const u8) !void {
        var d: keys.Decoder = .{};
        var left = input;
        while (d.next(&left)) |ev| {
            h.app.together = d.textFollows(left) == .text;
            try h.app.input(ev, h.now);
        }
        while (d.escPending()) if (d.flush()) |ev| {
            h.app.together = d.textFollows("") == .text;
            try h.app.input(ev, h.now);
        };
    }
    pub fn event(h: *Harness, what: bridge.What) !void {
        var item: bridge.Item = .{ .arena = .init(std.testing.allocator), .what = what };
        defer item.deinit();
        // As from the bridge: nothing of the item may be used after it is freed.
        if (what == .tool_end) {
            const c = &item.what.tool_end.card;
            c.arg = try item.arena.allocator().dupe(u8, c.arg);
            c.content = try item.arena.allocator().dupe(u8, c.content);
        }
        try h.app.report(&item, h.now);
    }
    pub fn text(h: *Harness, t: []const u8) !void {
        var list: std.ArrayList(u8) = .empty;
        try list.appendSlice(h.arena.allocator(), t);
        try h.event(.{ .text = list });
    }
    /// The live region, after moving finished rows to `transcript`.
    pub fn screen(h: *Harness) ![]const u8 {
        const a = h.arena.allocator();
        const f = try h.app.frame(a, h.now);
        for (f.finished) |r| try line(a, &h.transcript, r);
        if (f.finished.len > 0) h.app.wroteFinished();
        h.app.frameSeen(h.now);
        if (f.prompt) _ = h.app.promptShown(h.now);
        var out: std.ArrayList(u8) = .empty;
        for (f.rows) |r| try line(a, &out, r);
        for (f.rows) |r| try std.testing.expect(r.cols < h.app.size.cols);
        try std.testing.expect(f.rows.len < h.app.size.rows);
        if (f.cursor) |c| try std.testing.expect(c.col <= f.rows[c.row].cols);
        return out.items;
    }
    fn line(a: std.mem.Allocator, out: *std.ArrayList(u8), r: Row) !void {
        for (r.spans) |s| try out.appendSlice(a, s.text);
        try out.append(a, '\n');
    }
    pub fn has(h: *Harness, text_: []const u8) !void {
        const s = try h.screen();
        if (std.mem.indexOf(u8, s, text_) != null) return;
        std.debug.print("not on screen: {s}\n{s}", .{ text_, s });
        return error.NotOnScreen;
    }
    pub fn action(h: *Harness) ?app_mod.Action {
        return if (h.app.actions.items.len > 0) h.app.actions.orderedRemove(0) else null;
    }
    pub fn sent(h: *Harness, want: []const u8) !void {
        const a = h.action() orelse return error.NothingSent;
        defer std.testing.allocator.free(a.send);
        try std.testing.expectEqualStrings(want, a.send);
    }
};

/// A `Ui` on a pseudo-terminal in a throwaway project with the fake provider, without its loop
/// and without a list of files.
pub const TestUi = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    pty: Pty,
    ui: run.Ui,
    left: bool = false,

    /// Loads with one turn's `script`.
    pub fn init(script: []const u8) !*TestUi {
        return initWith(script, "{\"model\":\"fake/m\"}", null);
    }

    /// The same with another config and `--mode`.
    pub fn initWith(script: []const u8, config: []const u8, mode: @FieldType(run.Options, "mode")) !*TestUi {
        return initFiles(script, config, mode, &.{});
    }

    /// The same, with `files` (a path relative to the temp folder, such as `repo/cx.jsonc` or
    /// `home/skills/x/SKILL.md`, and its bytes) written before loading.
    pub fn initFiles(script: []const u8, config: []const u8, mode: @FieldType(run.Options, "mode"), files: []const [2][]const u8) !*TestUi {
        return initExtra(script, config, files, .{ .mode = mode });
    }

    /// Options of the command line.
    pub const Extra = struct {
        mode: @FieldType(run.Options, "mode") = null,
        agent: ?[]const u8 = null,
        model: ?[]const u8 = null,
        /// Written to `title.jsonl` and named by `CX_FAKE_TITLE_SCRIPT` (M3b R12).
        title_script: ?[]const u8 = null,
        /// `CX_FAKE_LOG` is `fake.log` in the temp folder.
        log: bool = false,
        /// `-c` (C1 R10).
        cont: bool = false,
        /// A session with this recorded model is made in the project before loading (C1 R10).
        session_model: ?[]const u8 = null,
        /// ML R11: the Copilot list's deadline, set before loading ends starts the list.
        copilot_deadline_ms: ?u32 = null,
        /// ML R8: `initExtra` returns once the Copilot list that loading started is no longer
        /// pending, without the UI looking at it. A task still running into the test would
        /// allocate alongside it, and with the testing allocator that can lose a cancel: each
        /// allocation captures a stack trace, and on macOS the unwinder takes a debug-info lock
        /// with a cancelable wait, which takes a pending cancel when the lock is held by another
        /// thread and drops the error (Zig 0.17.1). False only for a test that needs it pending.
        settle_copilot: bool = true,
        /// More environment variables, put before loading (ML R14).
        env: []const [2][]const u8 = &.{},
    };

    /// The same, with `extra`.
    pub fn initExtra(script: []const u8, config: []const u8, files: []const [2][]const u8, extra: Extra) !*TestUi {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        const t = try gpa.create(TestUi);
        errdefer gpa.destroy(t);
        t.* = .{ .tmp = std.testing.tmpDir(.{}), .arena = .init(gpa), .env = .init(gpa), .pty = undefined, .ui = undefined };
        errdefer t.tmp.cleanup();
        errdefer t.arena.deinit();
        errdefer t.env.deinit();
        const a = t.arena.allocator();
        try t.tmp.dir.createDirPath(io, "repo/.git");
        try t.tmp.dir.createDirPath(io, "home");
        try t.tmp.dir.writeFile(io, .{ .sub_path = "script.jsonl", .data = script });
        for (files) |f| {
            if (std.fs.path.dirname(f[0])) |d| try t.tmp.dir.createDirPath(io, d);
            try t.tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
        }
        const base = try t.tmp.dir.realPathFileAlloc(io, ".", a);
        for ([_][2][]const u8{
            .{ "HOME", base },
            .{ "CX_HOME", try std.fs.path.join(a, &.{ base, "home" }) },
            .{ "CX_NO_KEYCHAIN", "1" },
            .{ "CX_FAKE_SCRIPT", try std.fs.path.join(a, &.{ base, "script.jsonl" }) },
            .{ "CX_CONFIG_CONTENT", config },
        }) |v| try t.env.put(v[0], v[1]);
        for (extra.env) |v| try t.env.put(v[0], v[1]);
        if (extra.title_script) |s| {
            try t.tmp.dir.writeFile(io, .{ .sub_path = "title.jsonl", .data = s });
            try t.env.put("CX_FAKE_TITLE_SCRIPT", try std.fs.path.join(a, &.{ base, "title.jsonl" }));
        }
        if (extra.log) try t.env.put("CX_FAKE_LOG", try std.fs.path.join(a, &.{ base, "fake.log" }));
        if (extra.session_model) |m| {
            var store = session.Store.init(gpa, io, try std.fs.path.join(a, &.{ base, "home" }));
            (try store.create(try std.fs.path.join(a, &.{ base, "repo" }), m)).close();
        }
        t.pty = try Pty.open(80, 24);
        errdefer t.pty.close();
        try t.ui.init(.{ .gpa = gpa, .io = io, .env = &t.env, .in = t.pty.slave, .out = t.pty.slave, .cwd = try std.fs.path.join(a, &.{ base, "repo" }), .walk = null, .mode = extra.mode, .agent = extra.agent, .model = extra.model, .cont = extra.cont });
        errdefer _ = t.leave();
        t.ui.load.tty = &t.ui.tty;
        run.Load.task(&t.ui.load);
        if (extra.copilot_deadline_ms) |ms| if (t.ui.load.rt) |rt| {
            rt.copilot.deadline_ms = ms;
        };
        try t.ui.finishLoading();
        // A request or turn left behind on a busy machine would make `leave` end the test program.
        t.ui.rt.?.gw.abandon_grace_ms = 60_000;
        t.ui.turn_grace_ms = 60_000;
        t.ui.walk_grace_ms = 60_000;
        // The same for the Copilot list's request (ML R12): `leave` would end the test program.
        t.ui.rt.?.copilot.stop_wait_ms = 60_000;
        if (extra.settle_copilot) try t.untilCopilotEnded(5000);
        return t;
    }

    pub fn leave(t: *TestUi) u8 {
        if (t.left) return t.ui.code;
        t.left = true;
        var none: std.Io.Writer.Discarding = .init(&.{});
        return t.ui.leave(&none.writer);
    }

    pub fn deinit(t: *TestUi) void {
        _ = t.leave();
        t.pty.close();
        t.env.deinit();
        t.arena.deinit();
        t.tmp.cleanup();
        std.testing.allocator.destroy(t);
    }

    /// All that cx wrote since the last call.
    pub fn written(t: *TestUi) ![]const u8 {
        return t.pty.output(t.arena.allocator());
    }

    /// Typed, and then a pause.
    pub fn typed(t: *TestUi, bytes: []const u8, at: i64) !void {
        try t.piece(bytes, at);
        if (!t.ui.decoder.escPending()) try t.ui.release(false);
    }

    /// The same, but more may follow at once.
    pub fn piece(t: *TestUi, bytes: []const u8, at: i64) !void {
        try t.pty.write(bytes);
        while ((try t.ui.tty.poll(0)).input) try t.ui.readInput(at, at);
    }

    /// Drains until the turn has ended, and returns how.
    pub fn end(t: *TestUi, items: *std.ArrayList(bridge.Item)) !bridge.Outcome {
        for (0..2000) |_| {
            if (try t.ui.bridge.?.drain(items)) |o| return o;
            try std.testing.io.sleep(.fromMilliseconds(5), .awake);
        }
        return error.TurnNeverEnded;
    }

    /// ML R10, R11: waits (at most `ms`) until the Copilot list is no longer pending, then lets
    /// the UI look at it, as the loop would.
    pub fn waitCopilotList(t: *TestUi, ms: i64) !void {
        const io = std.testing.io;
        const rt = t.ui.rt.?;
        const until = std.Io.Timestamp.now(io, .awake).toMilliseconds() + ms;
        while (rt.copilotList() == .pending) {
            if (std.Io.Timestamp.now(io, .awake).toMilliseconds() >= until) return error.CopilotListPending;
            try io.sleep(.fromMilliseconds(5), .awake);
        }
        try copilot_list_ui.pollCopilotList(&t.ui);
    }

    /// `Extra.settle_copilot`: waits (at most `ms`) until the Copilot list's task, and so its
    /// request task, has ended (`done`), not only until the list is published.
    fn untilCopilotEnded(t: *TestUi, ms: i64) !void {
        const io = std.testing.io;
        const l = &t.ui.rt.?.copilot;
        if (!l.started) return;
        const until = std.Io.Timestamp.now(io, .awake).toMilliseconds() + ms;
        while (!l.done.isSet()) {
            if (std.Io.Timestamp.now(io, .awake).toMilliseconds() >= until) return error.CopilotListPending;
            try io.sleep(.fromMilliseconds(5), .awake);
        }
    }
};

/// Until the terminal has passed on what was typed.
pub fn untilInput(ui: *run.Ui) !void {
    for (0..2000) |_| {
        if (ui.tty.hasInput()) return;
        try std.testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.NoInput;
}
