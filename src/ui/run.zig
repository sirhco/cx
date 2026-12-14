//! Runs the UI: one loop owns the terminal and the `App`. Loading and each turn run on tasks of
//! their own, which reach the loop through `Load` and the `Bridge`, and wake it.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("../shared/shared.zig");
const config = @import("../config/config.zig");
const agent = @import("../agent/agent.zig");
const permissions = @import("../permissions/permissions.zig");
const runtime = @import("../runtime/runtime.zig");
const session = @import("../session/session.zig");
const app_mod = @import("app.zig");
const bridge = @import("bridge.zig");
const keys = @import("keys.zig");
const permission_commands = @import("permission_commands.zig");
const picker = @import("picker.zig");
const App = app_mod.App;
const Bridge = bridge.Bridge;
const Live = @import("live.zig").Live;
const tty_mod = @import("tty.zig");
const Tty = tty_mod.Tty;
const tools = @import("../tools/tools.zig");
const Walk = @import("walk.zig").Walk;

/// At most 60 frames a second; what the user types is shown at once.
const frame_ms = 16;
/// How long the exit waits for loading to end, and for the list of files.
const grace_ms = 500;
/// After a pause this long inside a paste, its end may never come.
const paste_stall_ms = 1000;

pub const Options = struct {
    /// Must be thread-safe.
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    cont: bool = false,
    resume_id: ?[]const u8 = null,
    model: ?[]const u8 = null,
    mode: ?permissions.Mode = null,
    in: std.posix.fd_t = 0,
    out: std.posix.fd_t = 1,
    /// `err` is a terminal, so as good as always the one of `out`. Messages then go to `out`,
    /// because only there the exit does not wait for a terminal that takes nothing.
    err_is_terminal: bool = false,
    /// Null: the process's.
    cwd: ?[]const u8 = null,
    /// Does what needs the disk, after the first frame. Tests replace it.
    load: *const fn (*Load) anyerror!void = Load.run,
    /// Lists the files for `@`. Tests replace it; null: there is no list.
    walk: ?*const fn (*Walk) anyerror!void = Walk.list,
};

/// Opens the UI and returns the exit code. Messages for after the UI go to `err`.
pub fn run(o: Options, err: *std.Io.Writer) !u8 {
    const ui = try o.gpa.create(Ui);
    defer o.gpa.destroy(ui);
    ui.init(o) catch |e| {
        // A signal came while the terminal took nothing. It would not take a message either.
        if (e == error.TerminalBusy) return 1;
        try err.print("cx: could not set up the terminal: {t}\n", .{e});
        return 1;
    };
    ui.main() catch |e| {
        ui.code = 1;
        switch (e) {
            error.TerminalGone => ui.terminal_gone = true,
            error.TerminalBusy => {}, // a signal came while a write waited
            else => ui.failed = e,
        }
    };
    return ui.leave(err);
}

/// Builds the runtime and opens a session if one was asked for.
pub const Load = struct {
    o: *const Options,
    arena: std.heap.ArenaAllocator,
    tty: ?*const Tty = null,
    done: std.atomic.Value(bool) = .init(false),
    // Valid once `done` is set:
    rt: ?*runtime.Runtime = null,
    conv: ?*runtime.Conversation = null,
    /// Empty when none is set.
    model: []const u8 = "",
    /// Lines for the transcript.
    warnings: []const u8 = "",
    /// Why cx cannot start.
    failure: ?[]const u8 = null,

    pub fn task(l: *Load) void {
        // A pipe to hold loading up in tests: opening it waits until somebody opens it for writing.
        if (builtin.mode == .debug) if (l.o.env.get("CX_TEST_LOAD_AFTER")) |pipe| if (std.Io.Dir.cwd().openFile(l.o.io, pipe, .{})) |f| f.close(l.o.io) else |_| {};
        l.o.load(l) catch |e| {
            l.failure = std.fmt.allocPrint(l.arena.allocator(), "could not start: {t}", .{e}) catch "out of memory";
        };
        l.done.store(true, .release);
        l.tty.?.wakeUp();
    }

    pub fn run(l: *Load) anyerror!void {
        const o = l.o;
        const a = l.arena.allocator();
        const cwd = o.cwd orelse try shared.paths.cwdAlloc(a, o.io);
        var warn: std.Io.Writer.Allocating = .init(a);
        const rt = runtime.Runtime.initWith(o.gpa, o.io, o.env, cwd, &warn.writer) catch |e| {
            if (e != error.ConfigInvalid) return e;
            // `lastError` belongs to this thread.
            l.failure = try a.dupe(u8, config.lastError());
            return;
        };
        l.rt = rt;
        if (o.mode) |m| rt.permissions.setMode(m);
        l.warnings = warn.written();
        var diag: runtime.conversation.Diag = .{};
        const choice: ?runtime.Conversation.Choice = if (o.cont) .newest else if (o.resume_id) |id| .{ .id = id } else null;
        if (choice) |c| l.conv = runtime.Conversation.start(&rt.store, rt.root, c, &diag) catch |e| {
            if (e != error.Reported) return e;
            l.failure = try a.dupe(u8, diag.text);
            return;
        };
        // As in `cx ask`: the option, the session's model, the config, the environment.
        const recorded = if (l.conv) |c| c.recorded_model else "";
        l.model = try a.dupe(u8, o.model orelse if (recorded.len > 0) recorded else rt.cfg.model orelse o.env.get("CX_MODEL") orelse "");
    }
};

pub const Ui = struct {
    o: Options,
    tty: Tty,
    app: App,
    live: Live,
    frame_arena: std.heap.ArenaAllocator,
    decoder: keys.Decoder = .{},
    /// When the last byte of input came.
    input_at: i64 = 0,
    /// When no input waited for the last time, and since when the input that `wait` reports may
    /// have been waiting.
    clear_at: i64 = std.math.minInt(i64) / 2,
    typed_from: i64 = 0,
    /// Input was read outside of the loop: do not wait for more before acting on it.
    recheck: bool = false,
    painted_at: i64 = std.math.minInt(i64) / 2,
    quitting: bool = false,
    /// Leave without waiting for the turn.
    abandoned: bool = false,
    code: u8 = 0,
    failed: ?anyerror = null,
    terminal_gone: bool = false,

    load: Load,
    loading: ?std.Io.Future(void) = null,
    loaded: bool = false,

    /// Both set once loaded.
    rt: ?*runtime.Runtime = null,
    bridge: ?Bridge = null,
    /// The open session. While a turn runs, its task may set it before its first report
    /// (atomic, for an exit that does not wait for that task).
    conv: ?*runtime.Conversation = null,
    turn: ?std.Io.Future(void) = null,
    /// The turn failed with an error: see `reloadSession`. Its task sets it.
    turn_broke: bool = false,
    /// When the turn that runs was first cancelled.
    cancelled_at: ?i64 = null,
    /// How long after its cancel the exit waits for a turn to end.
    turn_grace_ms: i64 = 2000,

    walk: ?*Walk = null,
    /// What the lists found out about mounts. Here and not in the runtime: while a walk hangs,
    /// `ui` is not freed, because the process ends instead.
    mounts: tools.Mounts = .{},
    /// A turn has ended since it began.
    walk_again: bool = false,
    /// How long the exit in all may have taken while it still waits for the walk.
    walk_grace_ms: i64 = grace_ms,
    /// What the completion list points into.
    files: ?std.heap.ArenaAllocator = null,

    pub fn init(ui: *Ui, o: Options) !void {
        ui.* = .{
            .o = o,
            .tty = try Tty.open(o.in, o.out),
            .app = undefined,
            .live = .init(o.gpa, if (o.env.get("NO_COLOR")) |v| v.len == 0 else true),
            .frame_arena = .init(o.gpa),
            .load = .{ .o = &ui.o, .arena = .init(o.gpa) },
        };
        ui.app = .init(o.gpa, ui.tty.size());
    }

    pub fn now(ui: *const Ui) i64 {
        return std.Io.Timestamp.now(ui.o.io, .awake).toMilliseconds();
    }

    fn main(ui: *Ui) !void {
        try ui.paint();
        if (builtin.mode == .debug and std.mem.eql(u8, ui.o.env.get("CX_TEST_PANIC") orelse "", "1")) @panic("test");
        ui.load.tty = &ui.tty;
        ui.loading = ui.o.io.concurrent(Load.task, .{&ui.load}) catch none: {
            Load.task(&ui.load);
            break :none null;
        };
        var typed = false;
        var dirty = false;
        while (true) {
            const ready = try ui.wait(if (ui.recheck) 0 else ui.timeout(dirty));
            if (ui.recheck) typed = true;
            ui.recheck = false;
            if (ui.tty.stopRequested()) {
                ui.code = 1;
                return;
            }
            if (ready.closed) return error.TerminalGone;
            // First, because the screen no longer has what was painted.
            if (ui.tty.takeResized()) {
                ui.app.resized(ui.tty.size());
                ui.live.invalidate();
                typed = true;
            }
            if (ready.input) {
                try ui.readInput(ui.now(), ui.typed_from);
                typed = true;
            }
            if (ui.decoder.escPending() and ui.now() - ui.input_at >= keys.esc_wait_ms) {
                try ui.flushKeys();
                typed = true;
            }
            if (!ui.loaded and ui.load.done.load(.acquire)) try ui.finishLoading();
            if (ui.bridge != null) {
                const ran = ui.turn != null;
                try ui.drain();
                if (ran and ui.turn == null) ui.startWalk(); // it may have made files
            }
            try ui.act();
            // `leave` paints, and does not wait for a terminal that takes nothing.
            if (ui.quitting) return;
            // The rest of a paste comes first.
            const said = ui.app.paste_stalled;
            ui.notePaste(ui.now());
            dirty = (ui.decoder.pasting() and !ui.app.paste_stalled and !said) or (!typed and ui.now() - ui.painted_at < frame_ms);
            if (dirty) continue;
            typed = false;
            ui.takeFiles();
            try ui.paint();
        }
    }

    fn notePaste(ui: *Ui, t: i64) void {
        ui.app.paste_stalled = ui.decoder.pasting() and t - ui.input_at >= paste_stall_ms;
    }

    /// How long nothing happens without input.
    fn timeout(ui: *Ui, dirty: bool) ?u32 {
        const t = ui.now();
        var ms = ui.app.nextChange(t);
        if (ui.decoder.escPending()) ms = @min(ms orelse keys.esc_wait_ms, keys.esc_wait_ms);
        // A paste that stalls is something to show.
        if (ui.decoder.pasting() and !ui.app.paste_stalled) {
            const left: u32 = @intCast(std.math.clamp(ui.input_at + paste_stall_ms - t, 0, paste_stall_ms));
            ms = @min(ms orelse left, left);
        }
        if (dirty) ms = @min(ms orelse frame_ms, frame_ms);
        return ms;
    }

    /// `Tty.poll`, and finds out since when the input may have been waiting: the loop can have
    /// been busy, or the machine.
    fn wait(ui: *Ui, timeout_ms: ?u32) !tty_mod.Ready {
        const waits = ui.inputWaits();
        const ready = try ui.tty.poll(timeout_ms);
        ui.typed_from = if (waits) ui.clear_at else ui.now();
        if (!ready.input) _ = ui.inputWaits();
        return ready;
    }

    fn inputWaits(ui: *Ui) bool {
        const t = ui.now();
        if (ui.tty.hasInput()) return true;
        ui.clear_at = t;
        return false;
    }

    /// `t` is when the input came, and it counts as typed at `from` for a prompt, see
    /// `App.typed_from`.
    pub fn readInput(ui: *Ui, t: i64, from: i64) !void {
        var buf: [16 << 10]u8 = undefined;
        const n = ui.tty.read(&buf) catch |e| switch (e) {
            error.WouldBlock => return,
        };
        if (n == 0) return error.TerminalGone;
        const pause = t - ui.input_at;
        ui.input_at = t;
        ui.app.typed_from = from;
        // Ctrl-C ends a paste whose end got lost. What came of it stays.
        if (ui.decoder.pasting() and pause >= paste_stall_ms and n == 1 and buf[0] == 0x03) {
            if (ui.decoder.abandonPaste()) |ev| try ui.app.input(ev, t);
            return ui.app.input(.paste_end, t);
        }
        var left: []const u8 = buf[0..n];
        while (ui.decoder.next(&left)) |ev| {
            ui.app.together = ui.decoder.textFollows(left);
            try ui.app.input(ev, t);
            if (ui.app.changesSession()) try ui.act();
        }
    }

    /// Nothing came after an `ESC`: all that waits for more was typed, and not only now.
    fn flushKeys(ui: *Ui) !void {
        while (ui.decoder.escPending()) if (ui.decoder.flush()) |ev| try ui.app.input(ev, ui.now());
    }

    pub fn paint(ui: *Ui) !void {
        errdefer ui.live.invalidate(); // the screen may not have the frame
        ui.painted_at = ui.now();
        defer _ = ui.frame_arena.reset(.retain_capacity);
        const f = try ui.app.frame(ui.frame_arena.allocator(), ui.painted_at);
        if (try ui.live.frame(f.finished, f.rows, f.cursor, ui.app.size)) |bytes| try ui.tty.write(bytes);
        if (f.finished.len > 0) ui.app.wroteFinished();
        // What was typed by now was typed before the user could see this frame.
        if (!ui.tty.hasInput()) ui.app.frameSeen();
        if (!f.prompt) return;
        // Nor was it meant for the prompt, so read it before time goes on.
        const t = ui.now();
        if (ui.app.promptShown(t)) while (ui.inputWaits() and !ui.tty.stopRequested()) {
            ui.recheck = true;
            try ui.readInput(t, t);
        };
    }

    pub fn finishLoading(ui: *Ui) !void {
        ui.loaded = true;
        if (ui.loading) |*f| f.await(ui.o.io);
        const l = &ui.load;
        ui.rt = l.rt;
        ui.conv = l.conv;
        if (l.failure != null) {
            ui.code = 1;
            ui.quitting = true;
            return;
        }
        ui.bridge = .init(ui.o.gpa, ui.o.io, .{ .ctx = &ui.tty, .f = wake }, &l.rt.?.cancel);
        var lines = std.mem.tokenizeScalar(u8, l.warnings, '\n');
        while (lines.next()) |line| try ui.app.note(line, .{ .fg = .yellow });
        if (ui.conv) |c| try ui.app.resumed(c);
        ui.app.mode = l.rt.?.permissions.getMode();
        try ui.app.loaded(l.model, ui.now());
        ui.startWalk();
    }

    pub fn startWalk(ui: *Ui) void {
        ui.walk_again = ui.walk != null;
        if (ui.walk_again) return;
        const rt = ui.rt.?;
        ui.walk = Walk.start(.{ .gpa = ui.o.gpa, .io = ui.o.io, .env = ui.o.env, .root = rt.root, .cwd = rt.cwd, .mounts = &ui.mounts, .tty = &ui.tty, .run = ui.o.walk orelse return });
    }

    /// Right before a frame that shows them, and not while keys wait that were typed for the
    /// last one: the loop comes back when it has read those.
    pub fn takeFiles(ui: *Ui) void {
        const w = ui.walk orelse return;
        if (!w.done.load(.acquire) or ui.tty.hasInput()) return;
        ui.finishWalk();
        if (ui.walk_again) ui.startWalk();
    }

    fn finishWalk(ui: *Ui) void {
        const w = ui.walk.?;
        ui.walk = null;
        const files = w.files;
        const arena = w.end();
        ui.app.setFiles(files);
        if (ui.files) |*old| old.deinit(); // nothing points there any more
        ui.files = arena;
    }

    fn wake(ctx: *anyopaque) void {
        const t: *const Tty = @ptrCast(@alignCast(ctx));
        t.wakeUp();
    }

    pub fn drain(ui: *Ui) !void {
        var items: std.ArrayList(bridge.Item) = .empty;
        defer {
            for (items.items) |*i| i.deinit();
            items.deinit(ui.o.gpa);
        }
        const ended = try ui.bridge.?.drain(&items);
        // First, because the bridge says it only once, and leaving waits for a turn that runs.
        if (ended != null) {
            ui.turn.?.await(ui.o.io);
            ui.turn = null;
        }
        for (items.items) |*i| {
            if (ui.conv) |c| ui.app.ledger = &c.ledger;
            try ui.app.report(i, ui.now());
        }
        if (ended) |o| {
            try ui.app.turnEnded(o, ui.now());
            if (ui.turn_broke) try ui.reloadSession();
        }
    }

    /// The turn left calls without results in the history, or messages that its log lacks. The
    /// session goes on from the log, so that the model is sent what is said here.
    fn reloadSession(ui: *Ui) !void {
        ui.turn_broke = false;
        const conv = ui.conv orelse return;
        const prompt_saved = conv.reload() catch |e| {
            if (e == error.OutOfMemory) return e;
            try ui.failure("the session was closed, because its log cannot be read; /resume opens it again", e);
            return ui.replaceSession(null);
        };
        try ui.app.note(if (prompt_saved)
            "the session goes on from what was saved; a call without a saved result counts as interrupted"
        else
            "your message was not saved, and the model will not see it; Up brings it back", .{ .fg = .yellow });
    }

    pub fn act(ui: *Ui) !void {
        while (ui.app.actions.items.len > 0) {
            // The `ESC` behind it can be the Esc key, which takes the answer back.
            if (ui.app.actions.items[0] == .answer and ui.decoder.escPending()) return;
            try ui.perform(ui.app.actions.orderedRemove(0));
        }
    }

    fn perform(ui: *Ui, action: app_mod.Action) !void {
        switch (action) {
            .send => |prompt| try ui.startTurn(prompt),
            .cancel => ui.cancelTurn(),
            .quit => ui.quitting = true,
            .abandon => {
                ui.quitting = true;
                ui.abandoned = true;
            },
            .answer => |a| {
                defer if (a.answer == .text) ui.o.gpa.free(a.answer.text);
                _ = try ui.bridge.?.answer(a.seq, a.answer);
            },
            .read_output => |handle| {
                defer ui.o.gpa.free(handle);
                try ui.readOutput(handle);
            },
            // `App` gives these only while no turn runs, which would use the session.
            .clear => if (ui.turn == null) {
                try ui.replaceSession(null);
                try ui.app.note("new session", .{ .fg = .gray });
            },
            .list_sessions => if (ui.turn == null) try ui.listSessions(),
            .open_session => |id| {
                defer ui.o.gpa.free(id);
                if (ui.turn == null) try ui.openSession(id);
            },
            .set_mode => |m| ui.rt.?.permissions.setMode(m),
            .list_permissions => {
                var arena = std.heap.ArenaAllocator.init(ui.o.gpa);
                defer arena.deinit();
                try ui.app.showPermissions(try ui.rt.?.permissions.policy(arena.allocator()));
            },
            .forget => |f| {
                defer f.deinit();
                try ui.forget(f);
            },
        }
    }

    fn forget(ui: *Ui, f: permission_commands.Forget) !void {
        const state = &ui.rt.?.permissions;
        var arena = std.heap.ArenaAllocator.init(ui.o.gpa);
        defer arena.deinit();
        state.forget(f.entry.scope, f.entry.approval) catch |e| {
            if (e == error.Canceled) return e;
            const what = if (try permission_commands.isStored(ui.o.gpa, state, f.entry.approval)) "it is still in permissions.json" else "permissions.json could not be changed";
            return ui.app.noteFmt("removed until this cx ends, but {s}: {s}", .{ what, agent.storeErrorText(e) }, .{ .fg = .red });
        };
        try ui.app.noteFmt("removed: {s}", .{try permission_commands.entryText(arena.allocator(), f.entry)}, .{ .fg = .gray });
    }

    /// Ends the open session with its jobs and all that tools remember of it. Takes over `next`.
    fn replaceSession(ui: *Ui, next: ?*runtime.Conversation) !void {
        const jobs = ui.rt.?.tool_state.resetSession(ui.o.io); // they write into its folder
        if (ui.conv) |c| c.close();
        ui.rt.?.permissions.endSession();
        ui.conv = next;
        try ui.app.sessionClosed(jobs);
    }

    fn listSessions(ui: *Ui) !void {
        var arena = std.heap.ArenaAllocator.init(ui.o.gpa);
        defer arena.deinit();
        const rt = ui.rt.?;
        // One more, because the open session is not offered.
        const all = rt.store.list(arena.allocator(), rt.root, app_mod.max_sessions + 1) catch |e| return ui.failure("could not list the sessions", e);
        var others: std.ArrayList(session.Summary) = .empty;
        for (all) |s| {
            if (ui.conv) |c| if (std.mem.eql(u8, s.id, c.sess.id)) continue;
            if (others.items.len < app_mod.max_sessions) try others.append(arena.allocator(), s);
        }
        try ui.app.chooseSession(others.items, std.Io.Timestamp.now(ui.o.io, .real).toMilliseconds(), ui.now());
    }

    /// The current session stays as it is unless the other one could be opened.
    fn openSession(ui: *Ui, id: []const u8) !void {
        const rt = ui.rt.?;
        var diag: runtime.conversation.Diag = .{};
        const conv = runtime.Conversation.start(&rt.store, rt.root, .{ .id = id }, &diag) catch |e| switch (e) {
            error.Canceled, error.OutOfMemory => |x| return x, // `diag` has no text
            error.Reported => return ui.app.note(diag.text, .{ .fg = .red }),
        };
        try ui.replaceSession(conv);
        try ui.app.sessionOpened(conv);
    }

    fn readOutput(ui: *Ui, handle: []const u8) !void {
        const sess = (ui.conv orelse return ui.failure(unreadable, error.NoSession)).sess;
        var all: std.ArrayList(u8) = .empty;
        defer all.deinit(ui.o.gpa);
        const size = sess.blobSize(handle) catch |e| return ui.failure(unreadable, e);
        while (all.items.len < @min(size, bridge.max_output_bytes)) {
            const part = sess.readBlob(ui.o.gpa, handle, all.items.len, bridge.max_output_bytes - all.items.len) catch |e| return ui.failure(unreadable, e);
            defer ui.o.gpa.free(part);
            if (part.len == 0) break;
            try all.appendSlice(ui.o.gpa, part);
        }
        try ui.app.output(all.items, size);
    }

    const unreadable = "could not read the stored output";

    fn failure(ui: *Ui, what: []const u8, e: anyerror) !void {
        if (e == error.Canceled) return e;
        var buf: [200]u8 = undefined;
        try ui.app.note(std.fmt.bufPrint(&buf, "{s}: {t}", .{ what, e }) catch what, .{ .fg = .red });
    }

    fn cancelTurn(ui: *Ui) void {
        ui.rt.?.cancel.store(true, .release);
        ui.cancelled_at = ui.cancelled_at orelse ui.now();
    }

    /// Takes over `prompt`.
    fn startTurn(ui: *Ui, prompt: []u8) !void {
        errdefer ui.o.gpa.free(prompt);
        const model = try ui.o.gpa.dupe(u8, ui.app.model.?);
        errdefer ui.o.gpa.free(model);
        ui.rt.?.cancel.store(false, .release);
        ui.cancelled_at = null;
        ui.turn_broke = false;
        ui.turn = ui.o.io.concurrent(turnTask, .{ ui, prompt, model }) catch |e| {
            try ui.app.turnEnded(.{ .err = e }, ui.now());
            ui.o.gpa.free(prompt);
            ui.o.gpa.free(model);
            return;
        };
    }

    fn turnTask(ui: *Ui, prompt: []u8, model: []u8) void {
        defer ui.o.gpa.free(prompt);
        defer ui.o.gpa.free(model);
        const b = &ui.bridge.?;
        b.turnEnded(ui.runTurn(b, prompt, model) catch |e| switch (e) {
            error.Canceled => .{ .status = .cancelled },
            else => .{ .err = e },
        });
    }

    fn runTurn(ui: *Ui, b: *Bridge, prompt: []const u8, model: []const u8) !bridge.Outcome {
        const rt = ui.rt.?;
        const surface = b.surface();
        if (ui.conv == null) {
            var diag: runtime.conversation.Diag = .{};
            const conv = runtime.Conversation.start(&rt.store, rt.root, .{ .new = model }, &diag) catch |e| switch (e) {
                error.Canceled, error.OutOfMemory => |x| return x, // `diag` has no text
                error.Reported => {
                    try surface.onEvent(.{ .failure = .{ .kind = .internal, .message = diag.text } });
                    return .{ .status = .failed };
                },
            };
            @atomicStore(?*runtime.Conversation, &ui.conv, conv, .release);
        }
        const conv = ui.conv.?;
        var turn: agent.Turn = .{
            .gpa = ui.o.gpa,
            .io = ui.o.io,
            .env = ui.o.env,
            .cfg = &rt.cfg,
            .gw = &rt.gw,
            .registry = &rt.registry,
            .session = conv.sess,
            .history = &conv.history,
            .history_arena = conv.arena.allocator(),
            .surface = surface,
            .cancel = &rt.cancel,
            .model_ref = model,
            .root = rt.root,
            .cwd = rt.cwd,
            .yes = false,
            .tool_state = &rt.tool_state,
            .permissions = &rt.permissions,
            .net = &rt.net,
        };
        const r = agent.runTurn(&turn, prompt);
        if (r) |_| {} else |_| ui.turn_broke = true;
        try updateMeta(conv, surface, model, prompt);
        return .{ .status = (try r).status };
    }

    /// Without it the turn is still good, so a failure is only reported.
    fn updateMeta(conv: *runtime.Conversation, surface: agent.Surface, model: []const u8, prompt: []const u8) !void {
        conv.updateMeta(model, prompt) catch |e| {
            if (e == error.Canceled) return e;
            var buf: [160]u8 = undefined;
            const text = std.fmt.bufPrint(&buf, "could not update the session's title and time: {t}", .{e}) catch "could not update the session's title and time";
            try surface.onEvent(.{ .failure = .{ .kind = .internal, .message = text } });
        };
    }

    /// Stops what runs, puts the terminal back and frees everything. Returns the exit code.
    /// Ends the process instead when something does not stop in time.
    pub fn leave(ui: *Ui, err: *std.Io.Writer) u8 {
        if (!ui.waitForLoad()) {
            // It may hang on the disk for good. It wrote nothing that must be completed, and its
            // session lock ends with the process.
            ui.closeTty(null, .process_ends);
            ui.lastWords(err);
            ui.endProcess(); // a return would wait for the task that hangs
        }
        const began = ui.now();
        if (ui.rt != null) ui.cancelTurn();
        if (ui.walk) |w| w.cancel.store(true, .release);
        if (ui.turn != null) {
            ui.app.stopping = ui.app.stopping orelse ui.now(); // a queued message is not sent
            if (!ui.waitForTurn()) ui.leaveTurn(err);
        }
        // Before the old handlers are back: from then on a signal ends cx at once.
        if (ui.rt) |rt| rt.tool_state.shells.killRunning(ui.o.io);
        // It may hang on the disk, and uses the runtime.
        const walk_ended = ui.waitForWalk(began + ui.walk_grace_ms);
        ui.lastPaint();
        var id_buf: [32]u8 = undefined;
        var id: ?[]const u8 = null;
        if (ui.conv) |c| {
            if (ui.load.failure == null) id = std.fmt.bufPrint(&id_buf, "{s}", .{c.sess.id}) catch null;
            c.close();
        }
        ui.closeTty(id, if (walk_ended) .all_ended else .process_ends);
        ui.lastWords(err);
        if (!walk_ended) ui.endProcess();

        if (ui.bridge) |*b| b.deinit();
        ui.app.deinit();
        if (ui.files) |*f| f.deinit();
        ui.live.deinit();
        ui.frame_arena.deinit();
        ui.load.arena.deinit();
        if (ui.rt) |rt| {
            _ = rt.tool_state.resetSession(ui.o.io);
            if (rt.busy()) ui.endProcess();
            rt.deinit();
        }
        return ui.code;
    }

    /// Ends the process while the turn's task still runs, in a tool that takes no notice of the
    /// cancel. So nothing that task may use is closed or freed. The log has every record up to
    /// the tool's call: a session that goes on gives it an `interrupted` result.
    fn leaveTurn(ui: *Ui, err: *std.Io.Writer) noreturn {
        // Before the old handlers are back, and also a command that was told to end just now.
        shared.process.killAll();
        ui.app.turnEnded(.{ .status = .cancelled }, ui.now()) catch {};
        ui.lastPaint();
        ui.closeTty(if (@atomicLoad(?*runtime.Conversation, &ui.conv, .acquire)) |c| c.sess.id else null, .process_ends);
        ui.lastWords(err);
        ui.endProcess();
    }

    /// Without waiting for the tasks that still run, but not for a command of theirs to go on.
    fn endProcess(ui: *Ui) noreturn {
        shared.process.killAll();
        std.process.exit(ui.code);
    }

    /// Puts what finished since the last frame into the scrollback, as far as the terminal
    /// takes it in a short time. Once on each way out, so that its new limit is the last one.
    fn lastPaint(ui: *Ui) void {
        if (ui.terminal_gone) return;
        ui.tty.renewLimit();
        ui.paint() catch {};
    }

    /// Nobody can be told when stderr fails, and the exit goes on.
    fn lastWords(ui: *Ui, err: *std.Io.Writer) void {
        if (!ui.o.err_is_terminal) ui.messages(err) catch {};
        err.flush() catch {};
    }

    fn messages(ui: *Ui, w: *std.Io.Writer) !void {
        // Until it is done, its task may write `failure`.
        if (ui.load.done.load(.acquire)) if (ui.load.failure) |text| try message(ui.o.gpa, w, text);
        if (ui.failed) |e| try w.print("cx: the UI stopped: {t}\n", .{e});
    }

    fn messagesToTerminal(ui: *Ui) !void {
        var text: std.Io.Writer.Allocating = .init(ui.o.gpa);
        defer text.deinit();
        try ui.messages(&text.writer);
        var lines = std.mem.tokenizeScalar(u8, text.written(), '\n');
        while (lines.next()) |line| {
            try ui.tty.write(line);
            try ui.tty.write("\r\n");
        }
    }

    /// `process_ends`: a task that can still wake the loop runs on until the process ends.
    fn closeTty(ui: *Ui, session_id: ?[]const u8, tasks: enum { all_ended, process_ends }) void {
        ui.tty.limitOutput();
        if (ui.live.erase(ui.tty.size())) |bytes| ui.tty.write(bytes) catch {} else |_| {}
        ui.tty.recover();
        if (session_id) |id| {
            var buf: [64]u8 = undefined;
            ui.tty.write(std.fmt.bufPrint(&buf, "session: {s}\r\n", .{id}) catch "") catch {};
        }
        if (ui.o.err_is_terminal) ui.messagesToTerminal() catch {};
        switch (tasks) {
            .all_ended => ui.tty.close(),
            .process_ends => ui.tty.restore(),
        }
    }

    /// False when loading does not end in time.
    fn waitForLoad(ui: *Ui) bool {
        if (ui.loaded or ui.load.tty == null) return true;
        const end = ui.now() + grace_ms;
        while (!ui.load.done.load(.acquire)) {
            if (ui.now() >= end) return false;
            ui.nap();
        }
        if (ui.loading) |*f| f.await(ui.o.io);
        ui.rt = ui.load.rt;
        ui.conv = ui.load.conv;
        return true;
    }

    /// False when the turn does not end in time. Its task can wait for room in the queue, so
    /// this goes on draining.
    fn waitForTurn(ui: *Ui) bool {
        const end = if (ui.abandoned) 0 else ui.cancelled_at.? + ui.turn_grace_ms;
        while (true) {
            ui.drain() catch {}; // no memory for a row: the exit matters more
            if (ui.turn == null) return true;
            if (ui.now() >= end) return false;
            ui.nap();
        }
    }

    /// False when the walk has not ended at `end`.
    pub fn waitForWalk(ui: *Ui, end: i64) bool {
        while (ui.walk) |w| {
            if (w.done.load(.acquire)) {
                ui.finishWalk();
                break;
            }
            if (ui.now() >= end) return false;
            ui.nap();
        }
        return true;
    }

    /// Not with the terminal's `poll`, which returns at once while input is unread.
    fn nap(ui: *Ui) void {
        ui.o.io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
};

/// `text` may quote a config file.
fn message(gpa: std.mem.Allocator, err: *std.Io.Writer, text: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try err.print("cx: {s}\n", .{try picker.oneLine(arena.allocator(), text)});
}

// ---------------------------------------------------------------- tests

const pty_mod = @import("pty");
const Pty = pty_mod.Pty;
const TestUi = @import("test_ui.zig").TestUi;
const untilInput = @import("test_ui.zig").untilInput;
const guard_ms = @import("prompt.zig").guard_ms;
const quiet_ms = @import("prompt.zig").quiet_ms;

test "R8: a message about the config has no control or direction characters" {
    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try message(std.testing.allocator, &out.writer, "provider a\u{9b}31mRED\u{202e}b\x1b[2J:\nbad");
    try std.testing.expectEqualStrings("cx: provider aREDb: bad\n", out.written());
}

test "R3: the first frame is on the terminal before anything is loaded" {
    const Fake = struct {
        var pty: Pty = undefined;
        var seen: bool = false;
        fn load(l: *Load) anyerror!void {
            std.testing.allocator.free(try pty.until(std.testing.allocator, "loading"));
            seen = true;
            l.failure = "stop here";
        }
    };
    const pty = try Pty.open(80, 24);
    defer pty.close();
    Fake.pty = pty;
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    var buf: [200]u8 = undefined;
    var err: std.Io.Writer = .fixed(&buf);
    const code = try run(.{ .gpa = std.testing.allocator, .io = std.testing.io, .env = &env, .in = pty.slave, .out = pty.slave, .load = Fake.load }, &err);
    try std.testing.expectEqual(@as(u8, 1), code);
    try std.testing.expect(Fake.seen);
    try std.testing.expectEqualStrings("cx: stop here\n", err.buffered());
}

test "keys that were held back come out together" {
    const t = try TestUi.init("");
    defer t.deinit();
    try t.typed("\x1b]abc", 0); // Alt-] and three keys, or the start of a reply
    try std.testing.expectEqualStrings("", t.ui.app.editor.text.items);
    try t.ui.flushKeys();
    try std.testing.expectEqualStrings("abc", t.ui.app.editor.text.items);
}

test "input that another program took is not the end of the terminal" {
    const t = try TestUi.init("");
    defer t.deinit();
    const posix = std.posix;
    const flags = posix.system.fcntl(t.pty.slave, posix.F.GETFL, @as(usize, 0));
    _ = posix.system.fcntl(t.pty.slave, posix.F.SETFL, @as(usize, @intCast(flags)) | @as(u32, @bitCast(posix.O{ .NONBLOCK = true })));
    try t.ui.readInput(0, 0);
    try t.typed("x", 1);
    try std.testing.expectEqualStrings("x", t.ui.app.editor.text.items);
}

test "R25: Ctrl-C after a pause ends a paste whose end got lost, and keeps its text" {
    const t = try TestUi.init("");
    defer t.deinit();
    const text = &t.ui.app.editor.text;
    try t.typed("\x1b[200~one", 5000);
    try t.typed("\x03", 5999); // too early: a part of the paste
    try t.typed("\x03\x03", 7000); // more than that key
    try std.testing.expect(t.ui.decoder.pasting());
    try t.typed(" two\x1b[20", 9000);
    try t.typed("\x03", 10_000);
    try std.testing.expect(!t.ui.decoder.pasting());
    try std.testing.expectEqualStrings("one two", text.items);
    // Everything works as before.
    try t.typed("!", 10_001);
    try std.testing.expectEqualStrings("one two!", text.items);
    try t.typed("\x1b[200~ a\rb\x1b[201~", 10_002);
    try std.testing.expectEqualStrings("one two! a\nb", text.items);
    try t.typed("\x03", 20_000);
    try std.testing.expectEqualStrings("", text.items);
}

test "R5: a frame that could not be built is painted again" {
    const t = try TestUi.init("");
    defer t.deinit();
    try t.ui.paint();
    try std.testing.expect(std.mem.indexOf(u8, try t.written(), "fake/m") != null);
    try t.ui.paint();
    try std.testing.expectEqualStrings("", try t.written()); // nothing changed
    const good = t.ui.frame_arena;
    t.ui.frame_arena = .init(std.testing.failing_allocator);
    const failed = t.ui.paint();
    t.ui.frame_arena = good;
    try std.testing.expectError(error.OutOfMemory, failed);
    try t.ui.paint();
    try std.testing.expect(std.mem.indexOf(u8, try t.written(), "fake/m") != null);
}

/// Runs `f` on a task whose next wait says that it was cancelled.
fn cancelled(comptime f: anytype, args: anytype) !void {
    const Task = struct {
        fn run(a: @TypeOf(args)) void {
            std.testing.io.sleep(.fromSeconds(60), .awake) catch std.testing.io.recancel();
            @call(.auto, f, a);
        }
    };
    var future = try std.testing.io.concurrent(Task.run, .{args});
    future.cancel(std.testing.io);
}

test "R13: a turn whose task is cancelled before its session exists is cancelled, not failed" {
    const gpa = std.testing.allocator;
    const t = try TestUi.init("{\"text\":\"never\"}\n");
    defer t.deinit();
    try cancelled(Ui.turnTask, .{ &t.ui, try gpa.dupe(u8, "go"), try gpa.dupe(u8, "fake/m") });
    var items: std.ArrayList(bridge.Item) = .empty;
    defer items.deinit(gpa);
    defer for (items.items) |*i| i.deinit();
    try std.testing.expectEqual(bridge.Outcome{ .status = .cancelled }, try t.end(&items));
    try std.testing.expectEqual(null, t.ui.conv);
    try std.testing.expectEqual(@as(usize, 0), items.items.len); // no message about it
}

test "R13: a cancel while the session's title is written is passed on" {
    const t = try TestUi.init("");
    defer t.deinit();
    const ui = &t.ui;
    var diag: runtime.conversation.Diag = .{};
    ui.conv = try runtime.Conversation.start(&ui.rt.?.store, ui.rt.?.root, .{ .new = "fake/m" }, &diag);
    const Task = struct {
        var got: anyerror!void = {};
        fn run(u: *Ui) void {
            got = Ui.updateMeta(u.conv.?, u.bridge.?.surface(), "fake/m", "go");
        }
    };
    try cancelled(Task.run, .{ui});
    try std.testing.expectError(error.Canceled, Task.got);
    var items: std.ArrayList(bridge.Item) = .empty;
    defer items.deinit(std.testing.allocator);
    try std.testing.expectEqual(null, try ui.bridge.?.drain(&items));
    try std.testing.expectEqual(@as(usize, 0), items.items.len);
}

test "after a record that could not be written, the session goes on from what its log has" {
    const script = "{\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"a\"}},{\"name\":\"read\",\"args\":{\"path\":\"b\"}}]}\n" ++
        "{\"text\":\"Done.\"}\n{\"text\":\"More.\"}\n";
    const Case = struct {
        /// Runs a turn while the log takes `room` bytes.
        fn turn(t: *TestUi, prompt: []const u8, room: ?u64) !void {
            const sess = t.ui.conv.?.sess;
            sess.max_log_bytes = if (room) |r| r else session.max_log_bytes;
            try t.typed(prompt, 0);
            try t.ui.act();
            try std.testing.expect(t.ui.turn != null);
            for (0..4000) |_| {
                try t.ui.drain();
                if (t.ui.turn == null) return;
                try std.testing.io.sleep(.fromMilliseconds(5), .awake);
            }
            return error.TurnNeverEnded;
        }
        fn open() !*TestUi {
            const t = try TestUi.init(script);
            errdefer t.deinit();
            for ([_][]const u8{ "repo/a", "repo/b" }) |f| try t.tmp.dir.writeFile(std.testing.io, .{ .sub_path = f, .data = "text\n" });
            var diag: runtime.conversation.Diag = .{};
            t.ui.conv = try runtime.Conversation.start(&t.ui.rt.?.store, t.ui.rt.?.root, .{ .new = "fake/m" }, &diag);
            return t;
        }
    };
    var ends: std.ArrayList(u64) = .empty;
    defer ends.deinit(std.testing.allocator);
    {
        const t = try Case.open();
        defer t.deinit();
        try Case.turn(t, "first\r", null);
        const log = try t.ui.conv.?.sess.logBytes(std.testing.allocator);
        defer std.testing.allocator.free(log);
        for (log, 0..) |c, i| if (c == '\n') try ends.append(std.testing.allocator, i);
        try std.testing.expectEqual(@as(usize, 9), ends.items.len); // two results among them
    }
    // The log is full at each record in turn.
    for (ends.items, 0..) |room, record| {
        errdefer std.debug.print("record {d} is not written\n", .{record});
        const t = try Case.open();
        defer t.deinit();
        try Case.turn(t, "first\r", room);
        try t.ui.paint();
        const said = try t.written();
        try std.testing.expect(std.mem.indexOf(u8, said, "the turn stopped: SessionFull") != null);
        const unseen = std.mem.indexOf(u8, said, "your message was not saved") != null;
        try std.testing.expectEqual(record < 2, unseen);
        try std.testing.expectEqual(!unseen, std.mem.indexOf(u8, said, "goes on from what was saved") != null);

        try Case.turn(t, "second\r", null);
        const sent = t.ui.conv.?.history.items;
        try std.testing.expectEqualStrings(if (unseen) "second" else "first", sent[0].text);
        // Every call has its result, which every provider asks for.
        for (sent, 0..) |m, i| for (m.tool_calls, 1..) |call, n| {
            try std.testing.expect(i + n < sent.len and sent[i + n].role == .tool);
            try std.testing.expectEqualStrings(call.id, sent[i + n].tool_result.?.call_id);
        };
        // And the log has the same.
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const logged = try session.replay.load(arena.allocator(), try t.ui.conv.?.sess.logBytes(arena.allocator()));
        try std.testing.expectEqualDeep(@as([]const shared.chat.Message, sent), @as([]const shared.chat.Message, logged.messages));
    }
    // A log that cannot be read any more: the next message starts a new session.
    const t = try Case.open();
    defer t.deinit();
    try Case.turn(t, "first\r", null);
    try t.ui.conv.?.sess.log.setLength(std.testing.io, 1);
    try t.ui.reloadSession();
    try std.testing.expectEqual(null, t.ui.conv);
    try t.ui.paint();
    try std.testing.expect(std.mem.indexOf(u8, try t.written(), "the session was closed") != null);
    try t.typed("second\r", 0);
    try t.ui.act();
    while (t.ui.turn != null) {
        try t.ui.drain();
        try std.testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    try std.testing.expectEqualStrings("second", t.ui.conv.?.history.items[0].text);
}

test "the turn's task has ended before the bridge and the terminal go" {
    const Slow = struct {
        var started: std.atomic.Value(u32) = .init(0);
        var ended: std.atomic.Value(u32) = .init(0);
        fn wake(_: *anyopaque) void {
            _ = started.fetchAdd(1, .acq_rel);
            std.testing.io.sleep(.fromMilliseconds(50), .awake) catch {};
            _ = ended.fetchAdd(1, .acq_rel);
        }
    };
    // Left while the turn runs, and after it ended.
    for ([_]bool{ true, false }) |early| {
        const t = try TestUi.init(if (early) "{\"sleep_ms\":60000}\n" else "{\"text\":\"Done.\"}\n");
        defer t.deinit();
        const ui = &t.ui;
        ui.bridge.?.wake.f = Slow.wake;
        const before = Slow.started.load(.acquire);
        try t.typed("go\r", 0);
        try ui.act();
        try std.testing.expect(ui.turn != null);
        if (early) {
            _ = t.leave();
        } else while (ui.turn != null) {
            try ui.drain();
            try std.testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        const n = Slow.started.load(.acquire);
        try std.testing.expect(n > before);
        try std.testing.expectEqual(n, Slow.ended.load(.acquire));
        try std.testing.io.sleep(.fromMilliseconds(100), .awake);
        try std.testing.expectEqual(n, Slow.started.load(.acquire));
    }
}

test "what ended since the last frame is in the scrollback on every way out, and the queued message is not sent" {
    for ([_]enum { runs, ended, note }{ .runs, .ended, .note }) |case| {
        const t = try TestUi.init(if (case == .runs) "{\"sleep_ms\":60000}\n" else "{\"text\":\"All done.\"}\n");
        defer t.deinit();
        const ui = &t.ui;
        if (case == .note) try ui.app.note("by itself", .{}) else {
            try t.typed("go\rsecond\r", 0);
            try ui.act();
        }
        if (case == .ended) { // and the loop has not noticed
            const b = &ui.bridge.?;
            for (0..2000) |_| {
                b.mutex.lockUncancelable(b.io);
                const ended = b.ended != null;
                b.mutex.unlock(b.io);
                if (ended) break;
                try std.testing.io.sleep(.fromMilliseconds(5), .awake);
            }
        }
        _ = try t.written();
        _ = t.leave();
        const out = try t.written();
        const want = switch (case) {
            .runs => "cancelled",
            .ended => "All done.",
            .note => "by itself",
        };
        try std.testing.expect(std.mem.indexOf(u8, out, want) != null);
        // As sent, it would be bold after its prompt; back in the composer it is plain.
        try std.testing.expectEqual(@as(usize, @intFromBool(case != .note)), std.mem.count(u8, out, "second"));
        try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[0;1msecond") == null);
    }
}

test "R11: leaving a stuck turn does not wait for it" {
    const t = try TestUi.init("{\"sleep_ms\":60000}\n");
    defer t.deinit();
    const ui = &t.ui;
    try t.typed("go\r", 0);
    try ui.act();
    try ui.app.actions.append(std.testing.allocator, .abandon);
    try ui.act();
    try std.testing.expect(ui.quitting);
    // Both with a limit that is never reached here.
    const began = ui.now();
    ui.cancelled_at = began;
    try std.testing.expect(!ui.waitForTurn());
    try std.testing.expect(ui.now() - began < ui.turn_grace_ms);
    ui.abandoned = false;
    ui.cancelled_at = began - ui.turn_grace_ms;
    try std.testing.expect(!ui.waitForTurn());
    ui.cancelled_at = null;
}

test "R4: a terminal that takes no output, or only a little, does not hold up the exit and is put back" {
    for ([_]enum { none, few_bytes, part }{ .none, .few_bytes, .part }) |room| {
        const t = try TestUi.init("");
        defer t.deinit();
        const ui = &t.ui;
        // Far more than any terminal buffers.
        for (0..4000) |_| try ui.app.note("a row of the last frame, which is long", .{ .fg = .red });
        if (room != .part) try t.pty.fill();
        if (room == .few_bytes) {
            var few: [40]u8 = undefined;
            while ((try t.pty.read(&few)).len == 0) try std.testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        const began = ui.now();
        _ = t.leave(); // nobody reads
        try std.testing.expect(ui.now() - began < 1500);
        const s = try t.pty.settings();
        try std.testing.expect(s.lflag.ICANON and s.lflag.ECHO and s.oflag.OPOST);
        try std.testing.expect(t.pty.blocking());
        // When the terminal reads again, it is put back as well.
        try std.testing.expect(std.mem.endsWith(u8, try t.written(), "\x1b[?2026l\x1b[?2004l\x1b[0m\x1b[?25h"));
    }
}

test "R4: the loop ends within a short time while the terminal takes nothing, whatever ends it" {
    const io = std.testing.io;
    const Case = struct {
        t: *TestUi,
        bytes_free: bool,
        way: enum { quit, signal, failure },
        began: std.atomic.Value(i64) = .init(0),
        ended: std.atomic.Value(bool) = .init(false),
        failed: ?anyerror = null,

        /// More than fits, also after output was dropped.
        const too_long: [5000]u8 = @splat('w');
        var fail_now: std.atomic.Value(bool) = .init(false);
        fn loadFails(l: *Load) anyerror!void {
            while (!fail_now.load(.acquire)) try l.o.io.sleep(.fromMilliseconds(1), .awake);
            l.failure = &too_long;
        }
        /// The user, the terminal, and who sends the signal.
        fn act(c: *@This()) void {
            c.steps() catch |e| {
                c.failed = e;
                c.t.pty.write("\x03\x03") catch {};
            };
            fail_now.store(true, .release);
            // A loop that hangs fails the test instead of holding it up.
            for (0..5000) |_| {
                if (c.ended.load(.acquire)) return;
                io.sleep(.fromMilliseconds(1), .awake) catch {};
            }
            var buf: [4096]u8 = undefined;
            while (!c.ended.load(.acquire)) _ = c.t.pty.read(&buf) catch {};
        }
        fn steps(c: *@This()) !void {
            const p = c.t.pty;
            _ = try p.until(c.t.arena.allocator(), if (c.way == .failure) "loading" else "ask");
            try io.sleep(.fromMilliseconds(100), .awake); // the loop waits for input now
            try p.fill();
            if (c.bytes_free) {
                var left: [100]u8 = undefined;
                while ((try p.read(&left)).len == 0) try io.sleep(.fromMilliseconds(1), .awake);
            }
            c.began.store(std.Io.Timestamp.now(io, .awake).toMilliseconds(), .release);
            switch (c.way) {
                .quit => try p.write("\x03\x03"),
                .signal => {
                    try p.write("x"); // a frame that the terminal does not take
                    try io.sleep(.fromMilliseconds(100), .awake);
                    // The main thread gets it, which runs the loop here as in cx.
                    try std.posix.kill(std.posix.system.getpid(), .TERM);
                },
                .failure => {},
            }
        }
    };
    for ([_]bool{ false, true }) |bytes_free| for ([_]@FieldType(Case, "way"){ .quit, .signal, .failure }) |way| {
        const t = try TestUi.init("");
        defer t.deinit();
        _ = t.leave(); // only its project and terminal are used
        _ = try t.written();
        var o = t.ui.o;
        o.err_is_terminal = true; // and without a walk, as `t`: one that is slow ends the process
        Case.fail_now.store(false, .release);
        if (way == .failure) o.load = Case.loadFails;
        var err_buf: [256]u8 = undefined;
        // As when cx starts in a terminal.
        var err = (std.Io.File{ .handle = t.pty.slave, .flags = .{ .nonblocking = false } }).writerStreaming(io, &err_buf);
        var c: Case = .{ .t = t, .bytes_free = bytes_free, .way = way };
        var other = try io.concurrent(Case.act, .{&c});
        const code = run(o, &err.interface);
        const ended = std.Io.Timestamp.now(io, .awake).toMilliseconds();
        c.ended.store(true, .release);
        other.await(io);
        if (c.failed) |e| return e;
        try std.testing.expectEqual(@as(u8, if (way == .quit) 0 else 1), try code);
        try std.testing.expect(ended - c.began.load(.acquire) < 1500);
        const s = try t.pty.settings();
        try std.testing.expect(s.lflag.ICANON and s.lflag.ECHO and s.oflag.OPOST);
        try std.testing.expect(t.pty.blocking());
        const out = try t.written();
        try std.testing.expect(std.mem.indexOf(u8, out, "the UI stopped") == null);
        try std.testing.expect(std.mem.endsWith(u8, out, "\x1b[?2026l\x1b[?2004l\x1b[0m\x1b[?25h"));
    };
}

test "R4: a signal while the terminal is set up and takes nothing ends cx without a message" {
    const cx = run;
    const child = struct {
        fn start(p: Pty) !void {
            var env: std.process.Environ.Map = .init(std.testing.allocator);
            var buf: [200]u8 = undefined;
            var err: std.Io.Writer = .fixed(&buf);
            const code = try cx(.{ .gpa = std.testing.allocator, .io = std.testing.io, .env = &env, .in = p.slave, .out = p.slave }, &err);
            if (code != 1) return error.WrongCode;
            if (err.end > 0) return error.Message; // the same terminal would hold it up
        }
    };
    const pty = try Pty.open(80, 24);
    defer pty.close();
    try pty.fill();
    const pid = try pty_mod.fork(child.start, .{pty});
    const sent = pty_mod.signalHeldUp(pty, pid, .TERM);
    try std.testing.expectEqual(pty_mod.End{ .exit = 0 }, try pty_mod.wait(pid));
    try sent;
}

test "R4: what finished while cx waited for the turn is written, also when a signal hit a write before" {
    const Reader = struct {
        pty: Pty,
        got: std.ArrayList(u8) = .empty,
        stop: std.atomic.Value(bool) = .init(false),

        /// The signal, and shortly after it the terminal reads again.
        fn start(r: *@This()) void {
            for (0..100) |_| pty_mod.pause();
            // For the main thread, which then waits in `paint`.
            std.posix.kill(std.posix.system.getpid(), .TERM) catch return;
            for (0..50) |_| pty_mod.pause();
            var buf: [4096]u8 = undefined;
            while (!r.stop.load(.acquire)) {
                var fds = [_]std.posix.pollfd{.{ .fd = r.pty.master, .events = std.posix.POLL.IN, .revents = 0 }};
                _ = std.posix.poll(&fds, 10) catch return;
                r.got.appendSlice(std.testing.allocator, r.pty.read(&buf) catch return) catch return;
            }
        }
    };
    const rows = 1500; // more than a terminal holds at once
    const t = try TestUi.init("");
    defer t.deinit();
    const ui = &t.ui;
    try t.pty.fill();
    var reader: Reader = .{ .pty = t.pty };
    defer reader.got.deinit(std.testing.allocator);
    {
        const thread = try std.Thread.spawn(.{}, Reader.start, .{&reader});
        defer thread.join();
        defer reader.stop.store(true, .release);
        try ui.paint(); // held up, but not for long
        try std.testing.expect(ui.tty.deadline != null and !ui.tty.cut);
        for (0..rows) |_| try ui.app.note("a finished row, which is long enough to fill the terminal", .{});
        try std.testing.io.sleep(.fromMilliseconds(400), .awake); // as for a turn that ends slowly
        _ = t.leave();
    }
    try reader.got.appendSlice(std.testing.allocator, try t.written());
    try std.testing.expectEqual(@as(usize, rows), std.mem.count(u8, reader.got.items, "a finished row"));
}

test "why the UI stopped is said also when loading hangs" {
    const child = struct {
        fn start(p: Pty, err_pty: Pty) !void {
            const gpa = std.testing.allocator;
            var env: std.process.Environ.Map = .init(gpa);
            const ui = try gpa.create(Ui);
            try ui.init(.{ .gpa = gpa, .io = std.testing.io, .env = &env, .in = p.slave, .out = p.slave });
            ui.load.tty = &ui.tty; // loading has begun, and never ends
            ui.code = 1;
            ui.failed = error.OutOfMemory;
            var buf: [200]u8 = undefined;
            var err = (std.Io.File{ .handle = err_pty.slave, .flags = .{ .nonblocking = false } }).writerStreaming(std.testing.io, &buf);
            _ = ui.leave(&err.interface);
            return error.StillRuns;
        }
    };
    const pty = try Pty.open(80, 24);
    defer pty.close();
    const err = try Pty.open(80, 24); // stands for a file: not the UI's terminal
    defer err.close();
    const pid = try pty_mod.fork(child.start, .{ pty, err });
    try std.testing.expectEqual(pty_mod.End{ .exit = 1 }, try pty_mod.wait(pid));
    const out = try err.output(std.testing.allocator);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("cx: the UI stopped: OutOfMemory\r\n", out);
}

test "R11: Ctrl-C that was pressed before the notice was on screen does not leave" {
    const t = try TestUi.init("{\"sleep_ms\":60000}\n");
    defer t.deinit();
    const ui = &t.ui;
    try t.typed("go\r", 0);
    try ui.act();
    try t.typed("\x1b", 0);
    try ui.flushKeys();
    try ui.act();
    ui.app.stopping = ui.now() - 60_000;
    defer ui.abandoned = false; // or `deinit` would end the test program
    // While the frame with the notice is on its way.
    try t.pty.write("\x03");
    for (0..1000) |_| {
        if ((try ui.tty.poll(10)).input) break;
    }
    try ui.paint();
    try std.testing.expect(std.mem.indexOf(u8, try t.written(), "press Ctrl-C to quit") != null);
    try ui.readInput(ui.now(), ui.now());
    try ui.act();
    try std.testing.expect(!ui.quitting);
    try ui.paint(); // nothing new to write, but now the user could see it
    try t.typed("\x03", ui.now());
    try ui.act();
    try std.testing.expect(ui.quitting and ui.abandoned);
}

/// What the bridge would bring.
fn ask(ui: *Ui, what: bridge.What) !void {
    var item: bridge.Item = .{ .arena = .init(std.testing.allocator), .what = what };
    defer item.deinit();
    ui.app.phase = .running;
    try ui.app.report(&item, ui.now());
}

const may_run: bridge.What = .{ .permission = .{ .seq = 1, .call = .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"ls\"}" }, .preview = null } };

test "R15: what was typed by the time the prompt is on the terminal is read at once, for the draft" {
    const t = try TestUi.init("");
    defer t.deinit();
    const ui = &t.ui;
    try ask(ui, may_run);
    try t.pty.write("y\x1b]y"); // the second one waits for more
    try untilInput(ui);
    try ui.paint();
    try std.testing.expect(ui.recheck); // or an Esc in it would wait for the next input
    try std.testing.expectEqualStrings("y", ui.app.editor.text.items);
    // However long it takes until the loop goes on.
    const back = guard_ms + 100;
    ui.app.prompt.?.shown_at.? -= back;
    ui.app.prompt.?.legible_at.? -= back;
    ui.app.prompt.?.early_at -= back;
    ui.app.typed_from -= back;
    try ui.flushKeys();
    try std.testing.expectEqualStrings("yy", ui.app.editor.text.items);
    try std.testing.expectEqual(@as(usize, 0), ui.app.actions.items.len);
    ui.app.phase = .idle;
}

test "R15: a key that waited while the loop was busy does not answer; one that came while it waited does" {
    const t = try TestUi.init("");
    defer t.deinit();
    const ui = &t.ui;
    try ask(ui, may_run);
    try ui.paint();
    try t.pty.write("y"); // 0 ms after the prompt, and read long after it
    try untilInput(ui);
    try std.testing.io.sleep(.fromMilliseconds(guard_ms + 50), .awake);
    try std.testing.expect((try ui.wait(0)).input);
    try ui.readInput(ui.now(), ui.typed_from);
    try std.testing.expectEqual(@as(usize, 0), ui.app.actions.items.len);
    try std.testing.expectEqualStrings("y", ui.app.editor.text.items);

    try std.testing.expect(!(try ui.wait(quiet_ms + 50)).input);
    try t.pty.write("y");
    try untilInput(ui);
    try std.testing.expect((try ui.wait(0)).input);
    try ui.readInput(ui.now(), ui.typed_from);
    try std.testing.expect(ui.app.actions.items[0].answer.answer == .allow);
    ui.app.phase = .idle;
}

test "R11, R15: an Esc right behind the answer takes it back, any other sequence does not" {
    const t = try TestUi.init("");
    defer t.deinit();
    const ui = &t.ui;
    for ([_]bool{ true, false }) |esc| {
        ui.app.stopping = null;
        try ask(ui, may_run);
        try ui.paint();
        const at = ui.now() + @as(i64, if (esc) guard_ms else guard_ms + 2 * quiet_ms);
        try t.typed("y\x1b", at);
        try ui.act(); // the loop goes on before it is clear what the `ESC` is
        try std.testing.expectEqual(@as(usize, 1), ui.app.actions.items.len);
        if (esc) try ui.flushKeys() else try t.typed("[C", at);
        try std.testing.expectEqual(@as(usize, 1), ui.app.actions.items.len);
        try std.testing.expect(ui.app.actions.items[0] == @as(std.meta.Tag(app_mod.Action), if (esc) .cancel else .answer));
        try ui.act();
        try std.testing.expectEqual(@as(usize, 0), ui.app.actions.items.len);
    }
    ui.app.phase = .idle;
}

test "R16, R25: a paste that stalls at a question and is ended by Ctrl-C answers nothing and is not lost" {
    const t = try TestUi.init("");
    defer t.deinit();
    const ui = &t.ui;
    const which: bridge.What = .{ .question = .{ .seq = 1, .text = "Which?", .options = &.{ "red", "blue" } } };
    for ([_]bool{ false, true }) |closes| {
        try ask(ui, which);
        try ui.paint();
        const at = ui.now() + 1000;
        try t.typed("\x1b[200~2", at);
        ui.notePaste(at + paste_stall_ms);
        _ = try t.written();
        try ui.paint();
        try std.testing.expect(std.mem.indexOf(u8, try t.written(), "press Ctrl-C to end it") != null);
        if (closes) try ui.app.turnEnded(.{ .status = .failed }, at); // the question has gone
        try t.typed("\x03", at + paste_stall_ms);
        try std.testing.expect(!ui.decoder.pasting());
        try std.testing.expectEqual(null, ui.app.stopping);
        try std.testing.expectEqual(@as(usize, 0), ui.app.actions.items.len);
        if (closes) {
            try std.testing.expectEqualStrings("2", ui.app.editor.text.items);
        } else {
            ui.notePaste(at + paste_stall_ms);
            try ui.paint();
            try std.testing.expect(std.mem.indexOf(u8, try t.written(), "❯ 2. ") != null);
            try t.typed("\r", at + paste_stall_ms + 1); // the user sends it
            try std.testing.expectEqualStrings("blue", ui.app.actions.items[0].answer.answer.text);
            try ui.act();
        }
    }
    ui.app.phase = .idle;
}

test "R25: the loop says that Ctrl-C ends a paste that has stalled" {
    const t = try TestUi.init("");
    defer t.deinit();
    try t.typed("\x1b[200~half", 5000);
    t.ui.notePaste(5000 + paste_stall_ms - 1);
    try std.testing.expect(!t.ui.app.paste_stalled);
    t.ui.notePaste(5000 + paste_stall_ms);
    try std.testing.expect(t.ui.app.paste_stalled);
    try t.typed(" more", 7000);
    t.ui.notePaste(7000);
    try std.testing.expect(!t.ui.app.paste_stalled);
    try t.typed("\x1b[201~", 7001);
    t.ui.notePaste(9000);
    try std.testing.expect(!t.ui.app.paste_stalled);
}

test "waiting for loading to end does not spin, whatever the terminal has" {
    const t = try TestUi.init("");
    defer t.deinit();
    const ui = &t.ui;
    ui.loaded = false;
    ui.load.done.store(false, .release);
    defer {
        ui.loaded = true;
        ui.load.done.store(true, .release);
    }
    try t.pty.write("nobody reads this");
    const cpu = struct {
        fn ms() i64 {
            return std.Io.Timestamp.now(std.testing.io, .cpu_thread).toMilliseconds();
        }
    }.ms;
    const before = cpu();
    const began = ui.now();
    try std.testing.expect(!ui.waitForLoad());
    try std.testing.expect(ui.now() - began >= grace_ms);
    try std.testing.expect(cpu() - before < grace_ms / 4);
}
