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
const hooks_mod = @import("../hooks/hooks.zig");
const skills_mod = @import("../skills/skills.zig");
const subagent = @import("../subagent/subagent.zig");
const agent_commands = @import("agent_commands.zig");
const app_mod = @import("app.zig");
const bridge = @import("bridge.zig");
const copilot_list_ui = @import("copilot_list_ui.zig");
const extension_commands = @import("extension_commands.zig");
const mcp_commands = @import("mcp_commands.zig");
const keys = @import("keys.zig");
const permission_commands = @import("permission_commands.zig");
const picker = @import("picker.zig");
const prompt_mod = @import("prompt.zig");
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
pub const grace_ms = 500;
/// After a pause this long inside a paste, its end may never come.
pub const paste_stall_ms = 1000;
/// How long a `y` waits for the rest of a word: a paste without marks can come in pieces.
pub const hold_ms = 50;

pub const Options = struct {
    /// Must be thread-safe.
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    cont: bool = false,
    resume_id: ?[]const u8 = null,
    model: ?[]const u8 = null,
    mode: ?permissions.Mode = null,
    /// `--agent` (M3b R9).
    agent: ?[]const u8 = null,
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
pub const Load = @import("load.zig").Load;

pub const Ui = struct {
    o: Options,
    tty: Tty,
    app: App,
    live: Live,
    frame_arena: std.heap.ArenaAllocator,
    decoder: keys.Decoder = .{},
    /// When the last byte of input came.
    input_at: i64 = 0,
    /// A `y` for a permission and the line breaks right behind it, read at `held_at`, see `hold_ms`.
    held: [4]keys.Key = undefined,
    held_len: usize = 0,
    held_at: i64 = 0,
    held_from: i64 = 0,
    /// When no input waited for the last time, and since when the input that `wait` reports may
    /// have been waiting. Set by `init`: input that waits at the first look counts as typed when
    /// cx started, before anything was shown, and not at a time that the `App` uses for "never".
    clear_at: i64 = 0,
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
    /// ML R10, R11: what the UI did with Copilot's model list.
    copilot: copilot_list_ui.State = .{},

    /// Both set once loaded.
    rt: ?*runtime.Runtime = null,
    bridge: ?Bridge = null,
    /// The open session. While a turn runs, its task may set it before its first report
    /// (atomic, for an exit that does not wait for that task).
    conv: ?*runtime.Conversation = null,
    turn: ?std.Io.Future(void) = null,
    /// The agent of the turn that runs (M3b R9); `startTurn` sets it.
    turn_agent: ?*const subagent.Agent = null,
    /// How long the title request may take (M3b R12); tests shorten it.
    title_timeout_ms: u64 = subagent.title.timeout_ms,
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
    /// The open conversation's skills (R28), found again on `/clear` and `/resume`.
    skills: skills_mod.Set,
    /// Tests only: the next `findSkills` fails with this.
    skills_fault: if (builtin.is_test) ?error{ OutOfMemory, Canceled } else void = if (builtin.is_test) null else {},
    /// The SessionStart source of the conversation that the next message creates (R16).
    fresh_source: hooks_mod.Source = .startup,
    /// The turn that runs was asked for by a `/<skill>` line (R30).
    turn_skill: bool = false,
    /// C1 R9: the turn that ran made its session, and a hook blocked its first message. Set by
    /// the turn's task; read by the loop after it awaited the task.
    discard_conv: bool = false,

    pub fn init(ui: *Ui, o: Options) !void {
        ui.* = .{
            .o = o,
            .tty = try Tty.open(o.in, o.out),
            .app = undefined,
            .live = .init(o.gpa, if (o.env.get("NO_COLOR")) |v| v.len == 0 else true),
            .frame_arena = .init(o.gpa),
            .load = .{ .o = &ui.o, .arena = .init(o.gpa) },
            .skills = .empty(o.gpa),
        };
        ui.app = .init(o.gpa, ui.tty.size());
        ui.clear_at = ui.now();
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
            if (try ui.releaseHeld()) typed = true;
            if (ui.decoder.escPending() and ui.now() - ui.input_at >= keys.esc_wait_ms) {
                try ui.flushKeys();
                typed = true;
            }
            if (!ui.loaded and ui.load.done.load(.acquire)) try ui.finishLoading();
            // ML R10, R11: reads the list's state under its lock; no I/O.
            if (ui.loaded) try copilot_list_ui.pollCopilotList(ui);
            if (ui.bridge != null) {
                const ran = ui.turn != null;
                try ui.drain();
                try ui.takeMcpEvents();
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

    pub fn notePaste(ui: *Ui, t: i64) void {
        ui.app.paste_stalled = ui.decoder.pasting() and t - ui.input_at >= paste_stall_ms;
    }

    /// How long nothing happens without input.
    fn timeout(ui: *Ui, dirty: bool) ?u32 {
        const t = ui.now();
        var ms = ui.app.nextChange(t);
        if (ui.decoder.escPending()) ms = @min(ms orelse keys.esc_wait_ms, keys.esc_wait_ms);
        if (ui.held_len > 0) {
            const left: u32 = @intCast(std.math.clamp(ui.held_at + hold_ms - t, 0, hold_ms));
            ms = @min(ms orelse left, left);
        }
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
    pub fn wait(ui: *Ui, timeout_ms: ?u32) !tty_mod.Ready {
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
        const first = ui.decoder.textFollows(buf[0..n]);
        if (first != .nothing) try ui.release(first == .text);
        ui.app.typed_from = from;
        // Ctrl-C ends a paste whose end got lost. What came of it stays.
        if (ui.decoder.pasting() and pause >= paste_stall_ms and n == 1 and buf[0] == 0x03) {
            if (ui.decoder.abandonPaste()) |ev| try ui.app.input(ev, t);
            return ui.app.input(.paste_end, t);
        }
        var left: []const u8 = buf[0..n];
        while (ui.decoder.next(&left)) |ev| {
            try ui.give(ev, ui.decoder.textFollows(left), t);
            if (ui.app.changesSession()) try ui.act();
        }
    }

    /// Passes on an event that came at `t`, or keeps it until it is known what follows.
    fn give(ui: *Ui, ev: keys.Event, follows: keys.Follows, t: i64) !void {
        const waits = follows == .nothing and ev == .key and ui.held_len < ui.held.len and
            if (ui.held_len > 0) ev.key.breaksLine() else if (ui.app.prompt) |*p| p.ask == .permission and prompt_mod.isChar(ev.key, 'y') else false;
        if (waits) {
            if (ui.held_len == 0) {
                ui.held_at = t;
                ui.held_from = ui.app.typed_from;
            }
            ui.held[ui.held_len] = ev.key;
            ui.held_len += 1;
            return;
        }
        try ui.release(false);
        ui.app.together = follows == .text;
        try ui.app.input(ev, t);
    }

    /// Passes on what is held. `together`: text came right behind it.
    pub fn release(ui: *Ui, together: bool) !void {
        const list = ui.held[0..ui.held_len];
        ui.held_len = 0;
        const from = ui.app.typed_from;
        defer ui.app.typed_from = from;
        if (list.len > 0) ui.app.typed_from = ui.held_from;
        for (list) |k| {
            ui.app.together = together;
            try ui.app.input(.{ .key = k }, ui.held_at);
        }
    }

    /// Passes on what was held long enough, unless more came meanwhile: that is read first.
    /// Returns whether it did.
    pub fn releaseHeld(ui: *Ui) !bool {
        if (ui.held_len == 0) return false;
        // Before the look, or what comes between the two would be too late.
        const t = ui.now();
        if (ui.tty.hasInput()) return false;
        try ui.releaseAfter(t);
        return ui.held_len == 0;
    }

    pub fn releaseAfter(ui: *Ui, t: i64) !void {
        if (t - ui.held_at >= hold_ms) try ui.release(false);
    }

    /// Nothing came after an `ESC`: all that waits for more was typed, and not only now.
    pub fn flushKeys(ui: *Ui) !void {
        while (ui.decoder.escPending()) if (ui.decoder.flush()) |ev| try ui.give(ev, ui.decoder.textFollows(""), ui.now());
    }

    pub fn paint(ui: *Ui) !void {
        errdefer ui.live.invalidate(); // the screen may not have the frame
        ui.painted_at = ui.now();
        defer _ = ui.frame_arena.reset(.retain_capacity);
        const f = try ui.app.frame(ui.frame_arena.allocator(), ui.painted_at);
        if (try ui.live.frame(f.finished, f.rows, f.cursor, ui.app.size)) |bytes| try ui.tty.write(bytes);
        if (f.finished.len > 0) ui.app.wroteFinished();
        // What was typed by now was typed before the user could see this frame.
        if (!ui.tty.hasInput()) ui.app.frameSeen(ui.now());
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
        const rt = l.rt.?;
        ui.bridge = .init(ui.o.gpa, ui.o.io, .{ .ctx = &ui.tty, .f = wake }, &rt.cancel);
        if (l.skills) |s| {
            ui.skills.deinit();
            ui.skills = s;
            l.skills = null;
        }
        try ui.giveSkills();
        var lines = std.mem.tokenizeScalar(u8, l.warnings, '\n');
        while (lines.next()) |line| try ui.app.note(line, .{ .fg = .yellow });
        for (l.agent_lines) |line| try ui.app.note(line, .{ .fg = .gray });
        if (l.chosen) |c| try ui.useAgent(c);
        if (ui.conv) |c| {
            c.skills = &ui.skills;
            try ui.app.resumed(c);
        }
        ui.app.mode = rt.permissions.getMode();
        // R7: before anything that was typed is sent.
        if (rt.hooks.hasProject() and rt.trust_answer == null) try ui.app.askTrust(rt.hooks.project, rt.hooks.servers, rt.hooks.lsp_lines);
        ui.app.catalog = l.models;
        try ui.app.loaded(l.model, ui.now());
        // ML R8: once loading is done; it does no I/O here. Then a first look (R10, R11).
        copilot_list_ui.startCopilotList(ui);
        try copilot_list_ui.pollCopilotList(ui);
        ui.startWalk();
    }

    /// M3b R9: the agent of the next turns, and what was said about the names that could not be.
    fn useAgent(ui: *Ui, c: subagent.Chosen) !void {
        var arena = std.heap.ArenaAllocator.init(ui.o.gpa);
        defer arena.deinit();
        if (c.refused) |n| try ui.app.note(try subagent.discover.refusedText(arena.allocator(), n), .{ .fg = .red });
        if (c.fell_back) |n| try ui.app.note(try subagent.discover.fellBackText(arena.allocator(), n), .{ .fg = .yellow });
        ui.app.agent = c.agent.name;
    }

    fn listAgents(ui: *Ui) !void {
        var arena = std.heap.ArenaAllocator.init(ui.o.gpa);
        defer arena.deinit();
        const r = try agent_commands.rows(arena.allocator(), &ui.rt.?.agents, ui.app.agent);
        try ui.app.showAgents(r.items, r.current);
    }

    /// M3b R9: `/agent <name>`. Its model replaces the conversation's unless `--model` named one.
    fn chooseAgent(ui: *Ui, name: []const u8) !void {
        const x = ui.rt.?.agents.primary(name) orelse return ui.useAgent(.{ .agent = ui.rt.?.agents.primary(ui.app.agent) orelse ui.rt.?.agents.get("build").?, .refused = name });
        ui.app.agent = x.name;
        try ui.app.noteFmt("agent: {s}", .{x.name}, .{ .fg = .gray });
        if (x.model) |m| if (ui.o.model == null) try ui.app.setModel(m);
    }

    /// The skills for `/` completion and `/<name>`.
    fn giveSkills(ui: *Ui) !void {
        var arena = std.heap.ArenaAllocator.init(ui.o.gpa);
        defer arena.deinit();
        const list = try arena.allocator().alloc(app_mod.SkillItem, ui.skills.skills.len);
        for (ui.skills.skills, list) |s, *item| item.* = .{ .name = s.name, .description = s.description };
        try ui.app.setSkills(list);
    }

    /// R28: the skills again, for the conversation that comes next. No turn runs.
    fn findSkills(ui: *Ui) !void {
        const rt = ui.rt.?;
        if (builtin.is_test) if (ui.skills_fault) |e| {
            ui.skills_fault = null;
            return e;
        };
        const fresh = try skills_mod.find(ui.o.gpa, ui.o.io, rt.home, rt.root);
        ui.skills.deinit();
        ui.skills = fresh;
        try ui.giveSkills();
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

    pub fn wake(ctx: *anyopaque) void {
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
            if (ui.discard_conv) try ui.discardSession();
        }
    }

    /// The turn left calls without results in the history, or messages that its log lacks. The
    /// session goes on from the log, so that the model is sent what is said here.
    pub fn reloadSession(ui: *Ui) !void {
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

    /// C1 R9: removes the session that a blocked first message made, folder and all. No job,
    /// tool or approval belongs to it yet. `fresh_source` stays, so the next message makes a
    /// session with the same SessionStart source. A failed delete leaves the empty session and
    /// says so; it is never an error of the turn.
    fn discardSession(ui: *Ui) !void {
        ui.discard_conv = false;
        const conv = ui.conv orelse return;
        const rt = ui.rt.?;
        const id = conv.sess.id_buf;
        ui.app.ledger = null; // it points into the conversation
        @atomicStore(?*runtime.Conversation, &ui.conv, null, .release);
        conv.close();
        rt.store.discard(rt.root, &id) catch |e| {
            if (e == error.Canceled) return e;
            try ui.app.noteFmt("the empty session could not be removed: {t}", .{e}, .{ .fg = .gray });
        };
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
            .send => |prompt| try ui.startTurn(prompt, false),
            .skill => |line| try ui.startTurn(line, true),
            .trust => |yes| try ui.trust(yes),
            .list_hooks => {
                const rt = ui.rt.?;
                try ui.app.showHooks(.{ .user = rt.hooks.user, .project = rt.hooks.project, .runs_project = rt.hooks.projectRuns(ui.o.io), .has_servers = rt.hooks.projectServers() > 0, .lsp_lines = rt.hooks.lsp_lines });
            },
            .list_skills => try ui.app.showSkills(&ui.skills),
            .list_mcp => try ui.showMcp(),
            .list_agents => try ui.listAgents(),
            .choose_agent => |name| {
                defer ui.o.gpa.free(name);
                try ui.chooseAgent(name);
            },
            .mcp_server => |name| {
                defer ui.o.gpa.free(name);
                try ui.showMcpServer(name);
            },
            .reconnect => |name| {
                defer ui.o.gpa.free(name);
                if (ui.rt.?.mcp.reconnect(name))
                    try ui.app.noteFmt("MCP {s}: connecting again", .{name}, .{ .fg = .gray })
                else
                    try ui.app.noteFmt("MCP {s} cannot be reconnected now", .{name}, .{ .fg = .yellow });
            },
            .compact => |focus| try ui.startCompact(focus),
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
                ui.fresh_source = .clear;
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
        // R16: a session made after this one is a `startup` one, unless `/clear` says otherwise
        // right after this call. So a session that `reloadSession` closed, or one after
        // `/resume`, never inherits an earlier `/clear`'s source.
        ui.fresh_source = .startup;
        if (next) |c| c.skills = &ui.skills;
        // First: the footer must not read the closed conversation's ledger, whatever fails next.
        try ui.app.sessionClosed(jobs);
        ui.findSkills() catch |e| {
            if (e == error.Canceled) return e;
            ui.skills.deinit();
            ui.skills = .empty(ui.o.gpa);
            try ui.app.setSkills(&.{});
            try ui.app.noteFmt("skills could not be found ({t}): this session has none", .{e}, .{ .fg = .red });
        };
    }

    /// R7, R9: from the next hook that fires, and stored for these hooks' fingerprint.
    fn trust(ui: *Ui, yes: bool) !void {
        const rt = ui.rt.?;
        rt.hooks.setProjectRuns(ui.o.io, yes);
        rt.trust_answer = yes;
        // M3a R8: Trust starts the project's servers; Don't trust stops them. The only caller.
        rt.mcp.setProjectTrusted(yes);
        // M4a R11: language servers start from the next edit; Don't trust stops them at once.
        rt.lsp.setTrusted(yes);
        var arena = std.heap.ArenaAllocator.init(ui.o.gpa);
        defer arena.deinit();
        const what = try extension_commands.trustNote(arena.allocator(), yes, rt.hooks.projectServers() > 0, rt.hooks.projectLanguageServers() > 0);
        const now_ms = std.Io.Timestamp.now(ui.o.io, .real).toMilliseconds();
        hooks_mod.trust.store(arena.allocator(), ui.o.io, rt.home, rt.permissions.places.real_root, &rt.hooks.print, yes, now_ms) catch |e| {
            if (e == error.Canceled) return e;
            // C1 R17: name the file when it is the problem.
            if (hooks_mod.trust.storeErrorText(e)) |text| return ui.app.noteFmt("{s} until cx ends, but the answer could not be stored: {s}", .{ what, text }, .{ .fg = .red });
            return ui.app.noteFmt("{s} until cx ends, but the answer could not be stored: {t}", .{ what, e }, .{ .fg = .red });
        };
        try ui.app.note(what, .{ .fg = .gray });
    }

    /// M3a R28: the servers, and the trust choice when the project has hooks or servers.
    fn showMcp(ui: *Ui) !void {
        const rt = ui.rt.?;
        var arena = std.heap.ArenaAllocator.init(ui.o.gpa);
        defer arena.deinit();
        const runs: ?bool = if (rt.hooks.hasProject()) rt.hooks.projectRuns(ui.o.io) else null;
        try ui.app.showMcp(try rt.mcp.views(arena.allocator()), runs);
    }

    fn showMcpServer(ui: *Ui, name: []const u8) !void {
        const rt = ui.rt.?;
        var arena = std.heap.ArenaAllocator.init(ui.o.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        for (try rt.mcp.views(a)) |v| if (std.mem.eql(u8, v.name, name))
            return ui.app.showMcpServer(try mcp_commands.detailText(a, v), name, mcp_commands.canReconnect(v));
    }

    /// M3a R29, M4a R19: the MCP servers' and the language servers' lines since the last look,
    /// dim.
    pub fn takeMcpEvents(ui: *Ui) !void {
        const rt = ui.rt orelse return;
        var arena = std.heap.ArenaAllocator.init(ui.o.gpa);
        defer arena.deinit();
        for (try rt.mcp.takeEvents(arena.allocator())) |line| try ui.app.note(line, .{ .fg = .gray });
        for (try rt.lsp.takeEvents(arena.allocator())) |line| try ui.app.note(line, .{ .fg = .gray });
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
        // M3b R10: the session's agent goes on with it.
        try ui.useAgent(subagent.choose(&rt.agents, null, conv.recorded_agent, rt.cfg.default_agent));
    }

    fn readOutput(ui: *Ui, handle: []const u8) !void {
        const sess = (ui.conv orelse return ui.failure(unreadable, error.NoSession)).sess;
        const got = readStored(ui.o.gpa, sess, handle) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            // A cancel is never turned into a note: it goes on to the loop.
            error.Canceled => return error.Canceled,
            else => return ui.failure(unreadable, e),
        };
        defer ui.o.gpa.free(got.bytes);
        try ui.app.output(got.bytes, got.size);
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

    /// Takes over `prompt`. `skill`: it is a `/<name> [text]` line (R30).
    fn startTurn(ui: *Ui, prompt: []u8, skill: bool) !void {
        errdefer ui.o.gpa.free(prompt);
        const model = try ui.o.gpa.dupe(u8, ui.app.model.?);
        errdefer ui.o.gpa.free(model);
        ui.rt.?.cancel.store(false, .release);
        ui.cancelled_at = null;
        ui.turn_broke = false;
        ui.turn_skill = skill;
        ui.turn_agent = ui.rt.?.agents.primary(ui.app.agent);
        ui.turn = ui.o.io.concurrent(turnTask, .{ ui, prompt, model }) catch |e| {
            try ui.app.turnEnded(.{ .err = e }, ui.now());
            ui.o.gpa.free(prompt);
            ui.o.gpa.free(model);
            return;
        };
    }

    pub fn turnTask(ui: *Ui, prompt: []u8, model: []u8) void {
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
        var arena = std.heap.ArenaAllocator.init(ui.o.gpa);
        defer arena.deinit();
        // R30: the skill's body with the text after its name; the log and the UI show the line.
        const text: []const u8 = if (!ui.turn_skill) prompt else (try ui.expandSkill(arena.allocator(), surface, prompt)) orelse return .{ .status = .failed };
        // M3b R12: a session this turn creates gets a title from the title agent.
        const created = ui.conv == null;
        if (ui.conv == null) {
            // M3a R12: before the session exists, so that Esc leaves none behind.
            rt.mcp.waitStarting(&rt.cancel) catch |e| switch (e) {
                error.Canceled => return e,
                error.Cancelled => return .{ .status = .cancelled },
            };
            var diag: runtime.conversation.Diag = .{};
            const conv = runtime.Conversation.start(&rt.store, rt.root, .{ .new = model }, &diag) catch |e| switch (e) {
                error.Canceled, error.OutOfMemory => |x| return x, // `diag` has no text
                error.Reported => {
                    try surface.onEvent(.{ .failure = .{ .kind = .internal, .message = diag.text } });
                    return .{ .status = .failed };
                },
            };
            conv.skills = &ui.skills;
            conv.hook_session.source = ui.fresh_source;
            @atomicStore(?*runtime.Conversation, &ui.conv, conv, .release);
        }
        const conv = ui.conv.?;
        // M3a R12, R13: the set of a new or a resumed conversation is fixed at its first turn,
        // on this task, after `startMcp` (the `Load` task ran it before any turn could start).
        const going_on = rt.prepareTools(arena.allocator(), conv) catch |e| switch (e) {
            error.OutOfMemory, error.Canceled => |x| return x,
            error.Cancelled => return .{ .status = .cancelled },
        };
        if (going_on) |line| surface.onHookWarning(line);
        var turn = ui.turnFor(conv, surface, model);
        // M3b R1, R6–R8: next to `turn`, which points into it.
        const who = ui.turn_agent orelse rt.agents.get("build").?;
        var running: subagent.Running = undefined;
        running.init(who);
        running.apply(&turn, rt.cfg.max_steps);
        // M3b R14–R27: the turn's `task` calls; Esc and Ctrl-C set `rt.cancel`, the children's too.
        var runner: subagent.Runner = undefined;
        try runner.init(ui.o.gpa, &turn, .{ .store = &rt.store, .agents = &rt.agents, .parent = who, .max_steps = rt.cfg.max_steps });
        defer runner.deinit();
        const r = agent.runTurnShown(&turn, text, if (ui.turn_skill) prompt else null);
        if (r) |res| {
            // R17: nothing was logged, so the session's title and time stay. C1 R9: a session
            // this turn made holds nothing; the loop removes it once the turn has ended.
            if (res.status == .blocked) {
                ui.discard_conv = created;
                return .{ .status = .blocked };
            }
        } else |_| ui.turn_broke = true;
        try updateMeta(conv, surface, model, who.name, prompt);
        const status = (try r).status;
        if (created and status == .done) try ui.writeTitle(conv, surface, model, prompt);
        return .{ .status = status };
    }

    /// M3b R12: before the turn is reported ended; silent when it fails.
    fn writeTitle(ui: *Ui, conv: *runtime.Conversation, surface: agent.Surface, model: []const u8, first: []const u8) error{Canceled}!void {
        const rt = ui.rt.?;
        const x = rt.agents.get("title") orelse return;
        if (x.disabled) return;
        var arena = std.heap.ArenaAllocator.init(ui.o.gpa);
        defer arena.deinit();
        const t = try subagent.title.write(.{
            .gpa = ui.o.gpa,
            .io = ui.o.io,
            .cfg = &rt.cfg,
            .gw = &rt.gw,
            .session = conv.sess,
            .cancel = &rt.cancel,
            .model_ref = model,
            .surface = surface,
            .timeout_ms = ui.title_timeout_ms,
        }, arena.allocator(), first, subagent.title.lastReply(conv.history.items)) orelse return;
        conv.setTitle(t) catch |e| if (e == error.Canceled) return error.Canceled;
    }

    /// `/<name> [text]` with the skill's body, read fresh (R30); null when it cannot be read,
    /// which is reported.
    fn expandSkill(ui: *Ui, a: std.mem.Allocator, surface: agent.Surface, line: []const u8) !?[]const u8 {
        const call = extension_commands.splitCall(line).?;
        const why: []const u8 = blk: {
            const skill = ui.skills.get(call.name) orelse break :blk "it is no longer installed";
            switch (try skills_mod.load(a, ui.o.io, skill)) {
                .body => |body| return try skills_mod.expand(a, call.name, body, call.text),
                .failed => |w| break :blk w,
            }
        };
        const msg = try std.fmt.allocPrint(a, "skill \"{s}\" could not be read: {s}", .{ call.name, why });
        try surface.onEvent(.{ .failure = .{ .kind = .internal, .message = msg } });
        return null;
    }

    fn turnFor(ui: *Ui, conv: *runtime.Conversation, surface: agent.Surface, model: []const u8) agent.Turn {
        const rt = ui.rt.?;
        return .{
            .gpa = ui.o.gpa,
            .io = ui.o.io,
            .env = ui.o.env,
            .cfg = &rt.cfg,
            .gw = &rt.gw,
            // M3a R13: both from the conversation's set, together.
            .registry = if (conv.mcp) |s| &s.registry else &rt.registry,
            .mcp = conv.mcp,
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
            .gauge = &conv.gauge,
            .hooks = &rt.hooks,
            .hook_session = &conv.hook_session,
            .skills = conv.skills,
            // M4a R26.
            .diagnoser = rt.diagnoser(),
        };
    }

    /// Takes over `focus`. `/compact` runs as its own task, as a turn does (R2).
    fn startCompact(ui: *Ui, focus: []u8) !void {
        if (ui.conv == null) {
            ui.o.gpa.free(focus);
            try ui.app.note(agent.compact.nothing_text, .{ .fg = .yellow });
            return ui.app.turnEnded(.{ .status = .done }, ui.now());
        }
        errdefer ui.o.gpa.free(focus);
        const model = try ui.o.gpa.dupe(u8, ui.app.model.?);
        errdefer ui.o.gpa.free(model);
        ui.rt.?.cancel.store(false, .release);
        ui.cancelled_at = null;
        ui.turn_broke = false;
        ui.turn = ui.o.io.concurrent(compactTask, .{ ui, focus, model }) catch |e| {
            try ui.app.turnEnded(.{ .err = e }, ui.now());
            ui.o.gpa.free(focus);
            ui.o.gpa.free(model);
            return;
        };
    }

    fn compactTask(ui: *Ui, focus: []u8, model: []u8) void {
        defer ui.o.gpa.free(focus);
        defer ui.o.gpa.free(model);
        const b = &ui.bridge.?;
        b.turnEnded(ui.runCompact(b, focus, model) catch |e| switch (e) {
            error.Canceled => .{ .status = .cancelled },
            else => .{ .err = e },
        });
    }

    fn runCompact(ui: *Ui, b: *Bridge, focus: []const u8, model: []const u8) !bridge.Outcome {
        var turn = ui.turnFor(ui.conv.?, b.surface(), model);
        const r = agent.compactNow(&turn, focus);
        if (r) |_| {} else |_| ui.turn_broke = true;
        return .{ .status = (try r).status };
    }

    /// Without it the turn is still good, so a failure is only reported.
    pub fn updateMeta(conv: *runtime.Conversation, surface: agent.Surface, model: []const u8, agent_name: []const u8, prompt: []const u8) !void {
        conv.updateMeta(model, agent_name, null, prompt) catch |e| {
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
        // M3a R17: the servers end before `closeTty` closes the wake pipe that `rt.mcp.wake`
        // writes to; `shutdown` clears `wake` under the manager's lock, so a connect or reader
        // task that still runs never writes to a closed or reused descriptor. About 600 ms.
        // M4a R20: the language servers end alongside, within the same bound.
        if (ui.rt) |rt| rt.shutdownServers();
        // A transport left a task stuck where no cancel reaches it (std's exit would wait for
        // it), or a language server's client was left to a call (C1 R33): no freeing.
        const leaked = if (ui.rt) |rt| rt.leaked() else false;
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
        if (!walk_ended or leaked) ui.endProcess();

        if (ui.bridge) |*b| b.deinit();
        ui.app.deinit();
        copilot_list_ui.deinit(ui);
        if (ui.files) |*f| f.deinit();
        ui.live.deinit();
        ui.frame_arena.deinit();
        ui.load.arena.deinit();
        ui.skills.deinit();
        if (ui.load.skills) |*s| s.deinit();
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
    pub fn waitForLoad(ui: *Ui) bool {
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
    pub fn waitForTurn(ui: *Ui) bool {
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
pub fn message(gpa: std.mem.Allocator, err: *std.Io.Writer, text: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try err.print("cx: {s}\n", .{try picker.oneLine(arena.allocator(), text)});
}

/// C1 R11: what Ctrl-O gets of a stored output.
pub const Stored = struct { bytes: []u8, size: u64 };

/// C1 R11: at most `app.max_output_shown_bytes` of stored output `handle`, and its whole size.
/// The caller frees `bytes`.
pub fn readStored(gpa: std.mem.Allocator, sess: *session.Session, handle: []const u8) !Stored {
    const size = try sess.blobSize(handle);
    const most = app_mod.max_output_shown_bytes;
    var all: std.ArrayList(u8) = .empty;
    errdefer all.deinit(gpa);
    while (all.items.len < @min(size, most)) {
        const part = try sess.readBlob(gpa, handle, all.items.len, most - all.items.len);
        defer gpa.free(part);
        if (part.len == 0) break;
        try all.appendSlice(gpa, part);
    }
    return .{ .bytes = try all.toOwnedSlice(gpa), .size = size };
}
