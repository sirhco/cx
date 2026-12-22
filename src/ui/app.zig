//! The UI's state: what keys, the turn's reports and the clock do to it, and how it looks.
//! Does no I/O and starts nothing: the loop in `run.zig` carries out `actions` and writes frames.
//! Times are milliseconds of a clock that only runs forward.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const gateway = @import("../gateway/gateway.zig");
const permissions = @import("../permissions/permissions.zig");
const runtime = @import("../runtime/runtime.zig");
const session = @import("../session/session.zig");
const config = @import("../config/config.zig");
const skills = @import("../skills/skills.zig");
const bridge = @import("bridge.zig");
const extension_commands = @import("extension_commands.zig");
const mcp_commands = @import("mcp_commands.zig");
const cards = @import("cards.zig");
const task_cards = @import("task_cards.zig");
const turn_stats = @import("turn_stats.zig");
const commands = @import("commands.zig");
const editor_mod = @import("editor.zig");
const footer = @import("footer.zig");
const keys = @import("keys.zig");
const markdown = @import("markdown.zig");
const permission_commands = @import("permission_commands.zig");
const picker = @import("picker.zig");
const prompt_mod = @import("prompt.zig");
const style = @import("style.zig");
const view = @import("view.zig");
const wrap_mod = @import("wrap.zig");
const Complete = @import("complete.zig").Complete;
pub const SkillItem = @import("complete.zig").SkillItem;
const Cursor = @import("live.zig").Cursor;
const Row = wrap_mod.Row;
const Size = @import("tty.zig").Size;
const Span = style.Span;

pub const no_model_text = "no model is set: choose one with /model, or set \"model\" in the config";
const min_size: Size = .{ .cols = 20, .rows = 6 };
const max_composer_rows = 10;
const max_picker_rows = 10;

/// C1 R11: Ctrl-O wraps at most this much of an output (`Ui.readOutput` reads no more of a
/// stored one), and prints at most this many of the rows that gives.
pub const max_output_shown_bytes: usize = 256 * 1024;
pub const max_output_rows: usize = 2000;

/// C1 R11: the first `max` bytes of `bytes`, moved back to the start of a UTF-8 character that
/// the cut would split. Before sanitising.
fn utf8Head(bytes: []const u8, max: usize) []const u8 {
    if (bytes.len <= max) return bytes;
    var n = max;
    while (n > 0 and n + 3 > max and (bytes[n] & 0xC0) == 0x80) n -= 1;
    return bytes[0..n];
}
/// Most sessions that `/resume` offers.
pub const max_sessions = 50;
const notice_ms = 4000;
const quit_window_ms = 2000;
/// After this long a stopped turn counts as stuck, and Ctrl-C leaves without it.
const stuck_ms = 1500;
/// Raw bytes of one paste; with more it cannot fit the composer.
const max_paste_bytes = 2 * editor_mod.max_bytes;
/// Finished rows kept back while the terminal is too small.
const max_held_rows = 10_000;

const faint: style.Style = .{ .fg = .gray };
const blank: Row = .{ .spans = &.{}, .cols = 0 };

pub const Action = union(enum) {
    /// Run a turn. The text belongs to whoever takes the action.
    send: []u8,
    cancel,
    quit,
    /// Quit without waiting for the turn, which does not end.
    abandon,
    /// Text belongs to whoever takes the action.
    answer: struct { seq: u64, answer: bridge.Answer },
    /// Read this output from the session and pass it to `App.output`. Owned as well.
    read_output: []u8,
    /// Close the session; the next message starts a new one.
    clear,
    /// Pass the project's other sessions to `App.chooseSession`.
    list_sessions,
    /// Open this one instead of the current one. Owned.
    open_session: []u8,
    set_mode: permissions.Mode,
    /// Pass the permissions to `App.showPermissions`.
    list_permissions,
    /// Remove this approval. Owned.
    forget: permission_commands.Forget,
    /// Compact the conversation with this focus (`/compact`). Owned.
    compact: []u8,
    /// Run a turn with a skill: the line `/<name> [text]` as typed (M2c R30). Owned.
    skill: []u8,
    /// Apply and store this answer to "Trust this project's hooks?" (M2c R7, R9).
    trust: bool,
    /// Pass the hooks to `App.showHooks`.
    list_hooks,
    /// Pass the skills to `App.showSkills`.
    list_skills,
    /// Pass the MCP servers to `App.showMcp` (M3a R28).
    list_mcp,
    /// Pass this server's detail to `App.showMcpServer`. Owned.
    mcp_server: []u8,
    /// Connect this server again (M3a R20). Owned.
    reconnect: []u8,
    /// Pass the agents to `App.showAgents` (M3b R9).
    list_agents,
    /// Make this agent the primary one (M3b R9). Owned.
    choose_agent: []u8,

    fn deinit(a: Action, gpa: std.mem.Allocator) void {
        switch (a) {
            .send, .read_output, .open_session, .compact, .skill, .mcp_server, .reconnect, .choose_agent => |t| gpa.free(t),
            .answer => |x| if (x.answer == .text) gpa.free(x.answer.text),
            .forget => |f| f.deinit(),
            .cancel, .quit, .abandon, .clear, .list_sessions, .set_mode, .list_permissions, .trust, .list_hooks, .list_skills, .list_mcp, .list_agents => {},
        }
    }
};

pub const Frame = struct {
    finished: []const Row,
    rows: []const Row,
    cursor: ?Cursor,
    /// The prompt is on it.
    prompt: bool = false,
};

pub const App = struct {
    gpa: std.mem.Allocator,
    size: Size,
    phase: enum { loading, idle, running } = .loading,
    /// Taken by the loop after every call.
    actions: std.ArrayList(Action) = .empty,

    // The transcript: rows that the next frame writes for good.
    out: std.heap.ArenaAllocator,
    finished: std.ArrayList(Row) = .empty,
    /// What the last finished row belongs to, for the empty rows between parts.
    last: Kind = .none,

    // The reply that arrives.
    md: markdown.Stream,
    clean: shared.sanitize.Stream = .{},
    /// A block of this step is in the transcript.
    step_written: bool = false,

    // What runs.
    tools: std.ArrayList(Running) = .empty,
    /// The finished calls of the tasks that run (M3b R24).
    task_lines: task_cards.Store = .{},
    doing: enum { waiting, thinking, writing, compacting } = .waiting,
    since: i64 = 0,
    /// Why and how the model request is tried again; owned.
    retry: ?[]u8 = null,
    /// LA R4: the turn (or `/compact`) that runs; null while none does. Its `since` is the turn's
    /// start; `since` above is the activity's.
    turn: ?turn_stats.Turn = null,

    editor: editor_mod.Editor,
    complete: Complete = .{},
    /// What `setFiles` did to the completion list since the user last saw it.
    files_news: enum { none, opened, moved } = .none,
    paste: std.ArrayList(u8) = .empty,
    paste_too_long: bool = false,
    /// Sent when the turn, or loading, ends; owned.
    queued: ?[]u8 = null,
    /// When the user first stopped the turn that runs. It can still end as `done`.
    stopping: ?i64 = null,
    /// The last frame, and the last one that the user could see, say that Ctrl-C leaves.
    says_leave: bool = false,
    saw_leave: bool = false,
    /// The last frame has the chosen row of `list`.
    shows_list: bool = false,
    notice: ?Notice = null,
    /// When the last printable key or a piece of a paste was read, wherever it went.
    text_at: i64 = std.math.minInt(i64) / 2,
    /// When the last permission prompt was answered.
    answered_at: i64 = std.math.minInt(i64) / 2,
    /// Takes the composer's place while the turn waits.
    prompt: ?prompt_mod.Prompt = null,
    /// What `/model` or `/resume` opened. It takes the composer's place too, behind a prompt.
    list: ?List = null,
    /// The question that was open, and could be answered, when the paste that is coming in began.
    /// Null: the paste goes to the composer, whatever is open when it ends.
    paste_to: ?u64 = null,
    /// Set by the loop: the input may have been typed as early as this, though it is read later.
    typed_from: i64 = std.math.maxInt(i64),
    /// Set by the loop: more text came right behind this key, so it is part of a word.
    together: bool = false,
    /// The call that ended last, for Ctrl-O.
    last_call: ?LastCall = null,
    /// What Ctrl-O asked for is not on the terminal yet. Until then it does nothing, so that a
    /// key held down does not pile up output.
    printing: bool = false,
    /// Set by the loop: a paste has begun, and nothing of it came for a while.
    paste_stalled: bool = false,
    /// Until then a second Ctrl-C quits.
    quit_until: i64 = std.math.minInt(i64),

    /// Null while loading; owned.
    model: ?[]u8 = null,
    /// ML R10: Copilot's own model list once it is in, for the details of `/model`; borrowed from
    /// the runtime, which outlives the `App`.
    copilot: []const gateway.copilot_models.Entry = &.{},
    /// Null while loading.
    mode: ?permissions.Mode = null,
    /// The primary agent of the next turn (M3b R9); borrowed from the runtime; empty while loading.
    agent: []const u8 = "",
    /// The open session's; borrowed.
    ledger: ?*runtime.Ledger = null,
    /// ML R3: the load task's model list (`runtime.model_list.catalog`) for `/model`. Null while
    /// loading, and in tests that never load. Borrowed from the load arena, which lasts as long
    /// as the `Ui`.
    catalog: ?[]const []const u8 = null,
    /// The trust question of the start is open: nothing is sent until it is answered (M2c R7).
    trusting: bool = false,
    /// Holds `complete.skills`.
    skills_arena: std.heap.ArenaAllocator,

    const Kind = enum { none, user, reply, card, note };
    const Running = struct { id: []u8, label: []u8, since: i64 };
    const Notice = struct {
        text: []const u8,
        until: i64,
        /// About a key that did not answer the prompt: goes when one does.
        early: bool = false,
    };
    const List = struct {
        picker: picker.Picker,
        /// Lists in the order of the items; before `approvals` there is one to keep all.
        of: union(enum) {
            models,
            sessions: []const []const u8,
            modes,
            full_access,
            approvals: []const permission_commands.Entry,
            trust,
            /// The servers' names, in the order of the rows; a row after them is the trust choice,
            /// which opens at `runs` (M3a R28).
            mcp_servers: struct { names: []const []const u8, runs: bool },
            /// The server whose `Reconnect`/`Back` this is.
            mcp_actions: []const u8,
            /// The rows' labels are the agents' names (M3b R9).
            agents,
        },
        /// The user has seen the row that is chosen now.
        seen: bool = false,
        /// The first frame that showed the list was on the terminal then.
        seen_at: ?i64 = null,
        /// An Enter came too early for the trust question then.
        early_at: i64 = std.math.minInt(i64) / 2,
    };
    const LastCall = struct {
        arena: std.heap.ArenaAllocator,
        title: []const u8,
        content: []const u8,
        handle: ?[]const u8,
    };

    pub fn init(gpa: std.mem.Allocator, size: Size) App {
        return .{ .gpa = gpa, .size = size, .out = .init(gpa), .md = .init(gpa), .editor = .init(gpa), .skills_arena = .init(gpa) };
    }

    pub fn deinit(app: *App) void {
        for (app.actions.items) |a| a.deinit(app.gpa);
        app.actions.deinit(app.gpa);
        app.out.deinit();
        app.md.deinit();
        app.clearTools();
        app.tools.deinit(app.gpa);
        app.setRetry(null);
        app.endTurn();
        app.editor.deinit();
        app.closePrompt();
        app.closeList();
        if (app.last_call) |*l| l.arena.deinit();
        app.paste.deinit(app.gpa);
        if (app.queued) |q| app.gpa.free(q);
        if (app.model) |m| app.gpa.free(m);
        app.skills_arena.deinit();
        app.* = undefined;
    }

    // ------------------------------------------------------------ input

    pub fn input(app: *App, ev: keys.Event, now: i64) !void {
        switch (ev) {
            .key => |k| try app.key(k, now),
            .paste_start => {
                app.paste.clearRetainingCapacity();
                app.paste_too_long = false;
                app.paste_to = if (app.prompt) |*p| (if (p.ask == .question and p.armed(@min(now, app.typed_from))) p.seq else null) else null;
            },
            .paste => |bytes| {
                app.text_at = now;
                if (app.paste.items.len + bytes.len > max_paste_bytes) app.paste_too_long = true;
                if (!app.paste_too_long) try app.paste.appendSlice(app.gpa, bytes);
            },
            .paste_end => {
                defer app.paste.clearAndFree(app.gpa);
                if (app.paste_too_long) return app.say(too_long_text, now);
                const text = try editor_mod.cleanPaste(app.gpa, app.paste.items);
                defer app.gpa.free(text);
                if (app.prompt) |*p| if (app.paste_to == p.seq) {
                    if (try p.paste(text) == .too_long) app.say(too_long_text, now);
                    return;
                };
                if (app.prompt != null or app.list != null) app.say("the paste went to your draft, which comes back after this", now);
                try app.edited(try app.editor.insert(text), now);
            },
        }
    }

    fn key(app: *App, k: keys.Key, now: i64) !void {
        // Judged by the key before this one, and as if this one was typed as early as it can be.
        const t = @min(now, app.typed_from);
        const quiet = !app.together and t - app.text_at >= prompt_mod.quiet_ms;
        if (prompt_mod.isPrintable(k)) app.text_at = now;
        if (app.prompt != null) return app.promptKey(k, t, quiet, now);
        // It was meant to confirm the answer. The draft that came back may be half a sentence.
        if (k.code == .enter and k.plain() and t - app.answered_at < prompt_mod.guard_ms) return;
        // It takes back an answer that is not given yet, whatever has the prompt's place by now.
        if ((k.code == .esc or k.isCtrl('c')) and app.hasAnswer()) return app.stop(now);
        // A stuck turn says that Ctrl-C leaves, also while a list is open.
        if (app.list != null and !(k.isCtrl('c') and app.saw_leave and app.stuck(now))) return app.listKey(k, t, now);
        if (try app.completeKey(k)) return;
        if (k.code == .tab and k.shift and !k.ctrl and !k.alt) {
            if (app.mode) |m| if (!app.complete.isOpen() and !app.tooSmall()) try app.setMode(m.next());
            return;
        }
        if (k.code == .esc) return app.stop(now);
        if (k.isCtrl('c')) return app.interrupt(now);
        if (k.isCtrl('o')) return app.showOutput(now);
        if (k.isCtrl('d') and app.editor.text.items.len == 0) {
            if (app.phase != .running) try app.actions.append(app.gpa, .quit);
            return;
        }
        if (k.code == .enter and k.plain()) return app.submit(now);
        try app.edited(try app.editor.key(k), now);
    }

    /// True when the completion list used the key. One that was typed before the user could see
    /// what new files did to the list does not choose from it.
    fn completeKey(app: *App, k: keys.Key) !bool {
        const chooses = k.plain() and (k.code == .enter or k.code == .tab);
        switch (app.files_news) {
            .none => {},
            .opened => return false,
            .moved => if (chooses) return true,
        }
        return app.complete.key(&app.editor, k);
    }

    fn hasAnswer(app: *const App) bool {
        for (app.actions.items) |a| if (a == .answer) return true;
        return false;
    }

    /// What does not answer is part of the draft. The key was typed at `t`; `quiet`: some time
    /// after any other.
    fn promptKey(app: *App, k: keys.Key, t: i64, quiet: bool, now: i64) !void {
        const p = &app.prompt.?;
        if (k.code == .esc and p.step != .ask) {
            app.forgetEarly();
            return p.goTo(.ask);
        }
        if (k.code == .esc or k.isCtrl('c')) {
            // Too early for the prompt, so it was meant for the list that was there before.
            const early = !p.used and if (p.shown_at) |since| t - since < prompt_mod.guard_ms else true;
            return if (app.list != null and early) app.closeList() else app.stop(now);
        }
        if (!p.takes(k, t, quiet)) {
            p.early_at = now;
            if (!prompt_mod.isPrintable(k)) return;
            if (p.meant(k)) |c| {
                const text = switch (c) {
                    inline 'y', 'n', 'a', 'p' => |x| [_]u8{x} ++ " went to the draft · wait a second, press it again",
                    else => unreachable,
                };
                app.notice = .{ .text = text, .until = now + notice_ms, .early = true };
            }
            return app.edited(try app.editor.key(k), now); // that it does not fit matters more
        }
        const answer: bridge.Answer = switch (try p.key(k)) {
            .nothing => return,
            .step => return app.forgetEarly(),
            .too_long => return app.say(too_long_text, now),
            .show_all => {
                if (app.printing) return;
                try app.add(.note, try p.body(app.out.allocator(), app.width()));
                app.printing = true;
                return;
            },
            .allow => .allow,
            .deny => .deny,
            .allow_session => .allow_session,
            .allow_project => .allow_project,
            .text => |text| .{ .text = try shared.sanitize.strip(app.gpa, text) },
        };
        errdefer if (answer == .text) app.gpa.free(answer.text);
        if (answer == .text) try app.user(answer.text);
        try app.actions.append(app.gpa, .{ .answer = .{ .seq = p.seq, .answer = answer } });
        if (answer != .text or app.list != null) app.answered_at = now;
        app.closePrompt();
        app.forgetEarly();
    }

    /// The notice about a key that came too early is about what was asked then.
    fn forgetEarly(app: *App) void {
        if (app.notice) |n| if (n.early) {
            app.notice = null;
        };
    }

    fn closePrompt(app: *App) void {
        if (app.prompt) |*p| p.deinit();
        app.prompt = null;
    }

    /// Ctrl-O: all of the last call's output. What the card has is not all when it is stored.
    fn showOutput(app: *App, now: i64) !void {
        const l = if (app.last_call) |*l| l else return app.say("no tool has run yet", now);
        if (app.printing) return;
        if (l.handle) |h| {
            const own = try app.gpa.dupe(u8, h);
            errdefer app.gpa.free(own);
            try app.actions.append(app.gpa, .{ .read_output = own });
        } else try app.output(l.content, l.content.len);
        app.printing = true;
    }

    /// Prints the output of the last call; `size` is what the session has of it.
    pub fn output(app: *App, bytes: []const u8, size: u64) !void {
        const l = if (app.last_call) |*l| l else return;
        const a = app.out.allocator();
        try app.noteFmt("output of {s}:", .{l.title}, .{ .bold = true });
        const shown = utf8Head(bytes, max_output_shown_bytes);
        const text = std.mem.trimEnd(u8, try shared.sanitize.strip(a, shown), "\n");
        const got = try wrap_mod.wrapSome(a, &.{.{ .text = if (text.len > 0) text else "(none)" }}, .{
            .width = app.width(),
            .first = &.{.{ .text = "  " }},
            .rest = &.{.{ .text = "  " }},
            .mode = .exact,
        }, max_output_rows);
        try app.add(.note, got.rows);
        if (got.more > 0) try app.noteFmt("only the first {d} rows are shown; {d} more rows", .{ max_output_rows, got.more }, .{ .fg = .yellow });
        if (size > shown.len) try app.noteFmt("only the first {d} of {d} bytes are shown", .{ shown.len, size }, .{ .fg = .yellow });
    }

    fn rememberCall(app: *App, t: bridge.ToolEnd) !void {
        var arena = std.heap.ArenaAllocator.init(app.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const call: LastCall = .{
            .title = try std.fmt.allocPrint(a, "{s}  {s}", .{ try picker.oneLine(a, t.card.name), t.card.arg }),
            .content = if (t.handle == null) try a.dupe(u8, t.card.content) else "",
            .handle = if (t.handle) |h| try a.dupe(u8, h) else null,
            .arena = arena, // last: with all that it has allocated
        };
        if (app.last_call) |*l| l.arena.deinit();
        app.last_call = call;
    }

    const turn_runs_text = "not while a turn runs; Esc stops it";
    const too_long_text = "that does not fit: the composer holds 256 KiB";

    fn edited(app: *App, r: editor_mod.Result, now: i64) !void {
        if (r == .too_long) app.say(too_long_text, now);
        app.complete.update(&app.editor);
    }

    /// Esc: ends the turn. Before cx has loaded, takes the waiting message back. From here on
    /// nothing is allowed: the turn stops waiting by itself, and an answer that was not given
    /// yet is not given any more.
    fn stop(app: *App, now: i64) !void {
        switch (app.phase) {
            .running => {
                app.stopping = app.stopping orelse now;
                app.closePrompt();
                app.dropActions(.answer);
                try app.actions.append(app.gpa, .cancel);
            },
            .loading => try app.takeBack(),
            .idle => {},
        }
    }

    /// The turn was stopped long enough ago to have ended.
    fn stuck(app: *const App, now: i64) bool {
        return app.phase == .running and if (app.stopping) |since| now - since >= stuck_ms else false;
    }

    fn interrupt(app: *App, now: i64) !void {
        if (app.saw_leave and app.stuck(now)) return app.actions.append(app.gpa, .abandon);
        if (app.phase == .running or app.queued != null) return app.stop(now);
        if (app.editor.text.items.len > 0) {
            app.editor.clear();
            app.complete.update(&app.editor);
            return;
        }
        if (now < app.quit_until) return app.actions.append(app.gpa, .quit);
        app.quit_until = now + quit_window_ms;
        app.notice = .{ .text = "press Ctrl-C again to quit", .until = app.quit_until };
    }

    fn submit(app: *App, now: i64) !void {
        const text = app.editor.text.items;
        if (shared.chat.isBlank(text)) return;
        if (commands.parse(text)) |c| {
            // `/<skill>` is a message (R30). While loading the skills are not known: it waits, and
            // `sendQueued` checks it then.
            const message = c == .unknown and (app.phase == .loading or extension_commands.skillCall(text, app.complete.skills) != null);
            if (!message) return app.command(c, now);
        }
        if (app.phase != .idle or app.trusting) {
            if (app.queued != null) return app.say("a message is already queued", now);
            app.queued = try app.gpa.dupe(u8, text);
        } else {
            if (app.model.?.len == 0) return app.say(no_model_text, now);
            try app.start(text, now);
        }
        try app.editor.remember(text);
        app.editor.clear();
        app.complete.update(&app.editor);
    }

    /// What it refuses stays in the composer. Commands are not remembered for the Up key.
    fn command(app: *App, c: commands.Command, now: i64) !void {
        switch (c) {
            .unknown => return app.say(commands.unknown_text, now),
            .model, .clear, .@"resume", .compact, .agent => {
                if (app.phase == .loading) return app.say("cx is still loading", now);
                if (app.phase == .running) return app.say(turn_runs_text, now);
            },
            .mode, .permissions, .hooks, .skills, .mcp => if (app.phase == .loading) return app.say("cx is still loading", now),
            .cost, .help, .quit => {},
        }
        var arena = std.heap.ArenaAllocator.init(app.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        switch (c) {
            .unknown => unreachable,
            .model => |name| if (name) |n| {
                const bad = if (gateway.models.splitRef(n)) |_| false else |_| true;
                if (bad) return app.say("a model is named provider/model, for example anthropic/claude-sonnet-5-5", now);
                // ML R14: `vertex/<m>` is `google-cloud/<m>`; `setModel` copies it.
                try app.setModel(try gateway.models.canonicalRef(a, n));
            } else {
                // ML R4, R6: the current model, then the load task's list; with nothing to list,
                // what to do instead. R5's "cx is still loading" comes first, above.
                const items = try commands.modelItems(a, app.model, app.catalog, app.copilot);
                if (items.len == 0) return app.say(commands.no_models_text, now);
                const p = try picker.Picker.init(app.gpa, "Model", items);
                app.list = .{ .picker = p, .of = .models };
            },
            .mode => |name| if (name) |n| {
                const m = permissions.Mode.parse(n) orelse return app.say(permission_commands.unknown_mode_text, now);
                try app.chooseMode(m);
            } else {
                // Not in one step: when that fails, `app.list` can be set with no picker in it.
                var p = try picker.Picker.init(app.gpa, "Mode", try permission_commands.modeItems(a, app.mode.?));
                p.selected = @backingInt(app.mode.?);
                app.list = .{ .picker = p, .of = .modes };
            },
            .permissions => try app.actions.append(app.gpa, .list_permissions),
            .hooks => try app.actions.append(app.gpa, .list_hooks),
            .skills => try app.actions.append(app.gpa, .list_skills),
            .mcp => try app.actions.append(app.gpa, .list_mcp),
            .agent => |name| if (name) |n| {
                const own = try app.gpa.dupe(u8, n);
                errdefer app.gpa.free(own);
                try app.actions.append(app.gpa, .{ .choose_agent = own });
            } else try app.actions.append(app.gpa, .list_agents),
            .clear => try app.actions.append(app.gpa, .clear),
            .@"resume" => try app.actions.append(app.gpa, .list_sessions),
            .compact => |focus| {
                if (app.model.?.len == 0) return app.say(no_model_text, now);
                const own = try app.gpa.dupe(u8, focus);
                errdefer app.gpa.free(own);
                try app.actions.append(app.gpa, .{ .compact = own });
                app.phase = .running;
                app.stopping = null;
                app.saw_leave = false;
                app.step_written = false;
                app.newTurn(now);
                app.working(.compacting, now);
            },
            .cost => try app.note(try commands.costText(a, app.ledger), .{}),
            .help => try app.note(commands.help_text, .{}),
            .quit => try app.actions.append(app.gpa, .quit),
        }
        app.editor.clear();
        app.complete.update(&app.editor);
    }

    /// Only once cx has loaded, like everything that a list does.
    pub fn setModel(app: *App, name: []const u8) !void {
        const own = try app.gpa.dupe(u8, name);
        app.gpa.free(app.model.?);
        app.model = own;
        try app.noteFmt("model: {s}", .{name}, faint);
    }

    /// `full_access` only after a second question.
    fn chooseMode(app: *App, m: permissions.Mode) !void {
        if (m != .full_access or app.mode.? == .full_access) return app.setMode(m);
        var p = try picker.Picker.init(app.gpa, "Run everything without asking?", &permission_commands.confirm_items);
        p.filters = false;
        app.closeList();
        app.list = .{ .picker = p, .of = .full_access };
    }

    fn setMode(app: *App, m: permissions.Mode) !void {
        try app.actions.append(app.gpa, .{ .set_mode = m });
        app.mode = m;
    }

    /// What `/permissions` shows; the approvals also as a list to remove one.
    pub fn showPermissions(app: *App, p: permissions.decide.Policy) !void {
        var arena = std.heap.ArenaAllocator.init(app.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        try app.add(.note, try permission_commands.rows(app.out.allocator(), p, app.width()));
        const list = try permission_commands.entries(a, p);
        if (list.len == 0) return;
        var pick = try picker.Picker.init(app.gpa, "Remove an approval", try permission_commands.entryItems(a, list));
        errdefer pick.deinit();
        pick.keeps_first = true; // a letter and Enter remove nothing
        const own = try pick.arena.allocator().alloc(permission_commands.Entry, list.len);
        for (own, list) |*to, e| to.* = .{ .scope = e.scope, .approval = try e.approval.dupe(pick.arena.allocator()) };
        app.closeList();
        app.list = .{ .picker = pick, .of = .{ .approvals = own } };
    }

    /// Opens the list of `/resume`. `now_ms` is wall clock time.
    pub fn chooseSession(app: *App, list: []const session.Summary, now_ms: i64, now: i64) !void {
        // A message that came right behind the command has started a turn, which uses the session.
        if (app.phase != .idle) return app.say(turn_runs_text, now);
        if (list.len == 0) return app.say("this project has no other session", now);
        var arena = std.heap.ArenaAllocator.init(app.gpa);
        defer arena.deinit();
        var p = try picker.Picker.init(app.gpa, "Session", try commands.sessionItems(arena.allocator(), list, now_ms));
        errdefer p.deinit();
        const ids = try p.arena.allocator().alloc([]const u8, list.len);
        for (ids, list) |*id, s| id.* = try p.arena.allocator().dupe(u8, s.id);
        app.closeList(); // `/model` can have come right behind as well
        app.list = .{ .picker = p, .of = .{ .sessions = ids } };
    }

    /// Enter and Tab take only a row that the user has seen as the chosen one. The key was typed
    /// at `t`.
    fn listKey(app: *App, k: keys.Key, t: i64, now: i64) !void {
        const l = &app.list.?;
        if (k.isCtrl('c')) return app.dropList(now);
        if (k.code == .tab and !k.plain()) return; // Shift-Tab is for the mode
        if ((k.code == .enter or k.code == .tab) and !l.seen) return;
        // R7: the trust question can open while a message is typed. As with a permission, an
        // Enter answers only `guard_ms` after it was shown, after the last letter, and after an
        // Enter that came too early.
        if (l.of == .trust and (k.code == .enter or k.code == .tab)) {
            const since = l.seen_at orelse return;
            if (t - @max(since, app.text_at, l.early_at) < prompt_mod.guard_ms) {
                l.early_at = now;
                return;
            }
        }
        switch (try l.picker.key(k)) {
            .open => {
                l.seen = false; // another row may be the chosen one now
                // C1 R12: on the trust question an arrow is an early key: an Enter or Tab within
                // `guard_ms` after it does not answer.
                if (l.of == .trust and (k.code == .up or k.code == .down)) l.early_at = now;
            },
            // The question takes no letters: they are part of the draft, which comes back after.
            .ignored => if (l.of == .trust and !k.ctrl and !k.alt and (prompt_mod.isPrintable(k) or k.code == .backspace)) {
                try app.edited(try app.editor.key(k), now);
            },
            .closed => try app.dropList(now),
            .chosen => |i| {
                // Choosing a mode may open another list in its place.
                if (l.of == .modes) {
                    const m: permissions.Mode = @fromBackingInt(@intCast(i));
                    app.closeList();
                    return app.chooseMode(m);
                }
                // M3a R28: the trust row of `/mcp` opens the question in the list's place.
                if (l.of == .mcp_servers and i >= l.of.mcp_servers.names.len) {
                    const runs = l.of.mcp_servers.runs;
                    app.closeList();
                    return app.openTrust(if (runs) 0 else 1);
                }
                defer app.closeList();
                switch (l.of) {
                    .modes => unreachable,
                    .models => try app.setModel(l.picker.items[i].label),
                    .full_access => if (i == 1) try app.setMode(.full_access),
                    .sessions => |ids| {
                        const own = try app.gpa.dupe(u8, ids[i]);
                        errdefer app.gpa.free(own);
                        try app.actions.append(app.gpa, .{ .open_session = own });
                    },
                    .approvals => |list| {
                        if (i == 0) return; // "keep all"
                        const f = try permission_commands.Forget.init(app.gpa, list[i - 1]);
                        errdefer f.deinit();
                        try app.actions.append(app.gpa, .{ .forget = f });
                    },
                    .agents => {
                        const own = try app.gpa.dupe(u8, l.picker.items[i].label);
                        errdefer app.gpa.free(own);
                        try app.actions.append(app.gpa, .{ .choose_agent = own });
                    },
                    .mcp_servers => |s| {
                        const own = try app.gpa.dupe(u8, s.names[i]);
                        errdefer app.gpa.free(own);
                        try app.actions.append(app.gpa, .{ .mcp_server = own });
                    },
                    .mcp_actions => |name| if (std.mem.eql(u8, l.picker.items[i].label, mcp_commands.actions[0].label)) {
                        const own = try app.gpa.dupe(u8, name);
                        errdefer app.gpa.free(own);
                        try app.actions.append(app.gpa, .{ .reconnect = own });
                    } else try app.actions.append(app.gpa, .list_mcp),
                    .trust => {
                        try app.actions.append(app.gpa, .{ .trust = i == 0 });
                        if (app.trusting) {
                            app.trusting = false;
                            try app.sendQueued(now);
                        }
                    },
                }
            },
        }
    }

    /// Closes the list without a choice. The trust question of the start then has no answer:
    /// the project's hooks do not run, and what waited is sent.
    fn dropList(app: *App, now: i64) !void {
        const was_trust = app.list.?.of == .trust;
        app.closeList();
        if (!was_trust or !app.trusting) return;
        app.trusting = false;
        try app.note(extension_commands.no_answer_text, faint);
        try app.sendQueued(now);
    }

    /// R7: lists the project's hooks and asks whether they may run.
    pub fn askTrust(app: *App, project: []const config.Hook, servers: []const config.McpServer, lsp_lines: []const []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(app.gpa);
        defer arena.deinit();
        try app.note(try extension_commands.trustTextWith(arena.allocator(), project, servers, lsp_lines), .{});
        try app.openTrust(1); // "Don't trust": a stray Enter must not trust
        app.trusting = true;
    }

    pub fn openTrust(app: *App, selected: usize) !void {
        var p = try picker.Picker.init(app.gpa, extension_commands.trust_title, &extension_commands.trust_items);
        p.filters = false;
        p.selected = selected;
        app.closeList();
        app.list = .{ .picker = p, .of = .trust };
    }

    /// R9: every hook; with project hooks, the question again, at the current answer.
    pub fn showHooks(app: *App, v: extension_commands.HookView) !void {
        var arena = std.heap.ArenaAllocator.init(app.gpa);
        defer arena.deinit();
        try app.note(try extension_commands.hooksText(arena.allocator(), v), .{});
        if (v.project.len > 0 or v.has_servers or v.lsp_lines.len > 0) try app.openTrust(if (v.runs_project) 0 else 1);
    }

    /// R31.
    pub fn showSkills(app: *App, set: *const skills.Set) !void {
        var arena = std.heap.ArenaAllocator.init(app.gpa);
        defer arena.deinit();
        try app.note(try extension_commands.skillsText(arena.allocator(), set), .{});
    }

    /// M3a R28: the servers, and the trust choice when the project has hooks or servers.
    pub fn showMcp(app: *App, views: []const runtime.McpView, trust: ?bool) !void {
        if (views.len == 0 and trust == null) return app.note(mcp_commands.no_servers_text, .{});
        var arena = std.heap.ArenaAllocator.init(app.gpa);
        defer arena.deinit();
        var p = try picker.Picker.init(app.gpa, mcp_commands.title, try mcp_commands.serverItems(arena.allocator(), views, trust != null));
        errdefer p.deinit();
        const names = try p.arena.allocator().alloc([]const u8, views.len);
        for (names, views) |*n, v| n.* = try p.arena.allocator().dupe(u8, v.name);
        app.closeList();
        app.list = .{ .picker = p, .of = .{ .mcp_servers = .{ .names = names, .runs = trust orelse false } } };
    }

    /// M3b R9: the agents' list, at the current one.
    pub fn showAgents(app: *App, items: []const picker.Item, current: usize) !void {
        var p = try picker.Picker.init(app.gpa, "Agent", items);
        p.selected = current;
        app.closeList();
        app.list = .{ .picker = p, .of = .agents };
    }

    /// M3a R28: one server's detail, then `Reconnect` (when it is offered) and `Back`.
    pub fn showMcpServer(app: *App, text: []const u8, name: []const u8, reconnect: bool) !void {
        try app.note(text, .{});
        var p = try picker.Picker.init(app.gpa, mcp_commands.title, if (reconnect) &mcp_commands.actions else mcp_commands.actions[1..]);
        errdefer p.deinit();
        p.filters = false;
        const own = try p.arena.allocator().dupe(u8, name);
        app.closeList();
        app.list = .{ .picker = p, .of = .{ .mcp_actions = own } };
    }

    /// The skills that `/` completes and `/<name>` sends (R28, R30). A built-in command of the
    /// same name wins, so such a skill is left out.
    pub fn setSkills(app: *App, list: []const SkillItem) !void {
        app.complete.skills = &.{};
        _ = app.skills_arena.reset(.free_all);
        const a = app.skills_arena.allocator();
        var own: std.ArrayList(SkillItem) = .empty;
        for (list) |s| {
            if (extension_commands.isBuiltin(s.name)) continue;
            try own.append(a, .{ .name = try a.dupe(u8, s.name), .description = try shared.sanitize.line(a, s.description) });
        }
        app.complete.skills = own.items;
        app.complete.update(&app.editor);
    }

    fn closeList(app: *App) void {
        if (app.list) |*l| l.picker.deinit();
        app.list = null;
    }

    /// The session was closed, and `jobs` background jobs with it. What was typed and not sent
    /// is still there: in the composer, or with the Up key.
    pub fn sessionClosed(app: *App, jobs: usize) !void {
        app.closeList(); // it can be about that session
        app.ledger = null;
        app.editor.forgetSent();
        app.complete.update(&app.editor);
        if (app.last_call) |*l| l.arena.deinit();
        app.last_call = null;
        // Ctrl-O right behind the command asked for an output of that session.
        app.dropActions(.read_output);
        app.printing = false;
        if (jobs > 0) try app.noteFmt("{d} background job{s} stopped", .{ jobs, if (jobs == 1) "" else "s" }, faint);
    }

    /// What is typed from now on is for another session, so the loop changes it before it goes on.
    pub fn changesSession(app: *const App) bool {
        for (app.actions.items) |a| if (a == .clear or a == .open_session) return true;
        return false;
    }

    fn dropActions(app: *App, kind: std.meta.Tag(Action)) void {
        var i: usize = 0;
        while (i < app.actions.items.len) {
            if (app.actions.items[i] == kind) app.actions.orderedRemove(i).deinit(app.gpa) else i += 1;
        }
    }

    /// Starts a turn with a copy of the message.
    fn start(app: *App, typed: []const u8, now: i64) !void {
        const is_skill = extension_commands.skillCall(typed, app.complete.skills) != null;
        const text = commands.message(typed);
        try app.actions.ensureUnusedCapacity(app.gpa, 1);
        const own = try app.gpa.dupe(u8, text);
        {
            errdefer app.gpa.free(own);
            try app.user(text);
        }
        // Owns it from here on. A skill's line is shown as typed; `run.zig` sends the body (R30).
        app.actions.appendAssumeCapacity(if (is_skill) .{ .skill = own } else .{ .send = own });
        app.phase = .running;
        app.stopping = null;
        app.saw_leave = false;
        app.step_written = false;
        app.newTurn(now);
        app.working(.waiting, now);
    }

    /// The queued message goes back into the composer, before what was typed since.
    fn takeBack(app: *App) !void {
        const q = app.queued orelse return;
        app.queued = null;
        defer app.gpa.free(q);
        const draft = app.editor.text.items;
        if (q.len + 1 + draft.len > editor_mod.max_bytes) {
            try app.editor.notSent(q);
            return app.note("the queued message was not sent; the Up key brings it back", .{ .fg = .yellow });
        }
        const both = try std.mem.concat(app.gpa, u8, if (draft.len > 0) &.{ q, "\n", draft } else &.{q});
        defer app.gpa.free(both);
        try app.editor.set(both);
        app.complete.update(&app.editor);
    }

    /// `text` is static.
    fn say(app: *App, text: []const u8, now: i64) void {
        app.notice = .{ .text = text, .until = now + notice_ms };
    }

    // ------------------------------------------------------------ what happened

    /// cx has loaded; `model` is empty when none is set.
    pub fn loaded(app: *App, model: []const u8, now: i64) !void {
        app.model = try app.gpa.dupe(u8, model);
        app.mode = app.mode orelse .ask;
        app.phase = .idle;
        if (app.queued == null or app.trusting) return;
        if (model.len == 0) {
            try app.takeBack();
            return app.say(no_model_text, now);
        }
        try app.sendQueued(now);
    }

    /// The project's files for `@`; they stay valid until the next call.
    pub fn setFiles(app: *App, files: []const []const u8) void {
        const c = &app.complete;
        const was_open = c.isOpen();
        const path = c.path;
        c.files = files;
        c.update(&app.editor);
        if (app.files_news != .none) return;
        if (!was_open and c.isOpen()) app.files_news = .opened;
        if (was_open and (!c.isOpen() or c.path != path)) app.files_news = .moved;
    }

    /// `resumed`, for a session that takes the place of another one. Its model goes on with it.
    pub fn sessionOpened(app: *App, conv: *runtime.Conversation) !void {
        if (conv.recorded_model.len > 0) {
            // ML R14: a recorded `vertex/<m>` goes on as `google-cloud/<m>`.
            var arena = std.heap.ArenaAllocator.init(app.gpa);
            defer arena.deinit();
            const own = try app.gpa.dupe(u8, try gateway.models.canonicalRef(arena.allocator(), conv.recorded_model));
            app.gpa.free(app.model.?);
            app.model = own;
        }
        try app.resumed(conv);
        app.editor.draftsFirst();
    }

    /// For the Up key: a message of an earlier run, as it would be typed. `as_typed`: it is what
    /// the user typed (`Message.shown`, or a quote in typed form), so a `/` at its start stays one.
    fn recall(app: *App, text: []const u8, as_typed: bool) !void {
        const t = try shared.sanitize.strip(app.gpa, text);
        defer app.gpa.free(t);
        if (as_typed or !std.mem.startsWith(u8, t, "/")) return app.editor.remember(t);
        const typed = try std.mem.concat(app.gpa, u8, &.{ "/", t });
        defer app.gpa.free(typed);
        try app.editor.remember(typed);
    }

    /// Shows where a session that was opened again stands. The model gets all of its history.
    pub fn resumed(app: *App, conv: *runtime.Conversation) !void {
        app.ledger = &conv.ledger;
        const all = conv.history.items;
        var last_user: ?usize = null;
        // The prompt shown: the last user message, or the last one a summary quotes.
        var shown: ?[]const u8 = null;
        for (all, 0..) |m, i| if (m.role == .user) {
            // A Stop hook's feedback is no prompt of the user's (M2c R22).
            if (m.shown) |typed| if (typed.len == 0) continue;
            last_user = i;
            if (m.compacted) |c| {
                // A summary is no prompt of the user's; the messages it quotes are (R5). Quotes of
                // M2c's compactor are in typed form; older ones are sent texts (M2c R22).
                for (c.quoted) |q| try app.recall(q, c.quotes_typed);
                const last = if (c.quoted.len > 0) c.quoted[c.quoted.len - 1] else null;
                shown = if (last) |q| (if (c.quotes_typed) commands.message(q) else q) else null;
            } else {
                // Of a message with skill or hook text, what the user typed (M2c R22), shown as
                // `start` shows it live: a typed `//x` is `/x`.
                try app.recall(m.shown orelse m.text, m.shown != null);
                shown = if (m.shown) |typed| commands.message(typed) else m.text;
            }
        };
        const at = last_user orelse return app.note("the session is empty", faint);
        if (at > 0) try app.noteFmt("{d} earlier messages", .{at}, faint);
        if (shown) |text| {
            const prompt = try shared.sanitize.strip(app.gpa, text);
            defer app.gpa.free(prompt);
            try app.user(prompt);
        }
        var i = all.len;
        while (i > at) : (i -= 1) if (all[i - 1].role == .assistant and !shared.chat.isBlank(all[i - 1].text)) {
            var rows: std.ArrayList(Row) = .empty;
            const text = try shared.sanitize.strip(app.gpa, all[i - 1].text);
            defer app.gpa.free(text);
            try app.md.feed(app.out.allocator(), text, app.width(), &rows);
            try app.md.finish(app.out.allocator(), app.width(), &rows);
            return app.add(.reply, rows.items);
        };
    }

    fn sendQueued(app: *App, now: i64) !void {
        const q = app.queued orelse return;
        // Typed while loading: only now is it known whether `/<word>` is a skill.
        if (commands.parse(q)) |c| if (c == .unknown and extension_commands.skillCall(q, app.complete.skills) == null) {
            try app.takeBack();
            return app.say(commands.unknown_text, now);
        };
        if (app.model.?.len == 0) {
            try app.takeBack();
            return app.say(no_model_text, now);
        }
        app.queued = null;
        defer app.gpa.free(q);
        try app.start(q, now);
    }

    /// Something the turn reported. Takes what it keeps of `item`; the caller frees it afterwards.
    pub fn report(app: *App, item: *bridge.Item, now: i64) !void {
        switch (item.what) {
            .thinking => app.working(.thinking, now),
            .text => |t| {
                app.working(.writing, now);
                var text: std.ArrayList(u8) = .empty;
                defer text.deinit(app.gpa);
                try app.clean.feed(app.gpa, &text, t.items);
                var rows: std.ArrayList(Row) = .empty;
                try app.md.feed(app.out.allocator(), text.items, app.width(), &rows);
                try app.replyRows(rows.items);
            },
            .reply_end => |why| {
                try app.endReply();
                if (why) |w| try app.noteFmt("the reply is incomplete: {s}", .{w}, .{ .fg = .yellow });
                app.working(.waiting, now);
            },
            .retry => |r| {
                app.md.reset();
                app.clean = .{};
                if (app.step_written) try app.note("the reply starts over", .{ .fg = .yellow });
                app.step_written = false;
                app.working(.waiting, now);
                var arena = std.heap.ArenaAllocator.init(app.gpa);
                defer arena.deinit();
                const a = arena.allocator();
                app.setRetry(try std.fmt.allocPrint(app.gpa, "retry {d} in {s}: {s}", .{ r.attempt, try cards.duration(a, r.delay_ms), try picker.oneLine(a, r.reason) }));
            },
            .failure => |text| {
                try app.endReply();
                try app.noteFmt("error: {s}", .{text}, .{ .fg = .red });
            },
            .notice => |text| try app.note(text, .{ .fg = .yellow }),
            .hook_notice => |text| try app.note(text, faint),
            .tool_start => |t| {
                var arena = std.heap.ArenaAllocator.init(app.gpa);
                defer arena.deinit();
                const name = try picker.oneLine(arena.allocator(), t.name);
                const id = try app.gpa.dupe(u8, t.id);
                errdefer app.gpa.free(id);
                const label = try std.fmt.allocPrint(app.gpa, "{s}  {s}", .{ name, t.arg });
                errdefer app.gpa.free(label);
                try app.tools.append(app.gpa, .{ .id = id, .label = label, .since = now });
            },
            .tool_end => |t| {
                for (app.tools.items, 0..) |r, i| if (std.mem.eql(u8, r.id, t.id)) {
                    app.gpa.free(r.id);
                    app.gpa.free(r.label);
                    _ = app.tools.orderedRemove(i);
                    break;
                };
                if (app.tools.items.len == 0) app.working(.waiting, now);
                // LA R8: every finished call; a task's children come as `.child`, not here.
                if (app.turn) |*turn| try turn.toolEnded(t.card);
                const is_task = std.mem.eql(u8, t.card.name, "task");
                try app.add(.card, if (is_task) try task_cards.card(app.out.allocator(), &app.task_lines, t.id, t.card, app.width()) else try cards.card(app.out.allocator(), t.card, app.width()));
                if (is_task) app.task_lines.drop(app.gpa, t.id);
                try app.rememberCall(t);
            },
            .child => |c| try app.task_lines.add(app.gpa, c.task_id, c.line),
            .usage => |u| {
                // LA R4, R8: a compaction's usage (with its own model) counts toward the turn.
                if (app.turn) |*turn| turn.usage(u.model orelse app.model.?, u.record);
                if (app.ledger) |l| try l.add(u.model orelse app.model.?, u.record, u.context_tokens);
            },
            .compacting => app.working(.compacting, now),
            .compacted => |c| {
                // R18: until the next response says otherwise.
                if (app.ledger) |l| l.context_tokens = c.after;
                app.working(.waiting, now);
                if (c.fallback) |why|
                    try app.noteFmt("couldn't summarise: {s}; dropped old tool output instead", .{why}, .{ .fg = .yellow })
                else
                    try app.noteFmt("compacted: {d}k → {d}k tokens (summary by {s})", .{ kilo(c.before), kilo(c.after), modelId(c.model) }, faint);
            },
            .permission, .question => {
                app.closePrompt();
                // A turn that was stopped does not wait for an answer.
                if (app.stopping == null) app.prompt = .init(app.gpa, item);
            },
        }
    }

    pub fn turnEnded(app: *App, o: bridge.Outcome, now: i64) !void {
        try app.endReply();
        try app.closeTurn(o, now);
        app.clearTools();
        app.setRetry(null);
        app.closePrompt();
        app.phase = .idle;
        switch (o) {
            .status => |s| switch (s) {
                .done => if (app.stopping == null) return app.sendQueued(now),
                .cancelled => try app.note("cancelled", .{ .fg = .yellow }),
                .failed, .denied_noninteractive, .blocked => {},
            },
            .err => |e| try app.noteFmt("error: the turn stopped: {t}", .{e}, .{ .fg = .red }),
        }
        try app.takeBack();
    }

    fn working(app: *App, doing: @TypeOf(app.doing), now: i64) void {
        app.setRetry(null);
        if (app.doing == doing and doing != .waiting) return;
        app.doing = doing;
        app.since = now;
    }

    /// LA R4: a turn, or a compaction, starts now.
    fn newTurn(app: *App, now: i64) void {
        app.endTurn();
        app.turn = turn_stats.Turn.start(app.gpa, now);
    }

    fn endTurn(app: *App) void {
        if (app.turn) |*turn| turn.deinit();
        app.turn = null;
    }

    /// LA R7: after the turn's last output, one dim line when it ran a tool; the turn is over
    /// either way. Before the queued message starts the next turn, and before cx's own
    /// `cancelled` or error line.
    fn closeTurn(app: *App, o: bridge.Outcome, now: i64) !void {
        var turn = app.turn orelse return;
        app.turn = null;
        defer turn.deinit();
        var arena = std.heap.ArenaAllocator.init(app.gpa);
        defer arena.deinit();
        if (try turn_stats.doneLine(arena.allocator(), &turn, turn_stats.endOf(o), now)) |text| try app.note(text, faint);
    }

    fn setRetry(app: *App, text: ?[]u8) void {
        if (app.retry) |r| app.gpa.free(r);
        app.retry = text;
    }

    fn clearTools(app: *App) void {
        for (app.tools.items) |t| {
            app.gpa.free(t.id);
            app.gpa.free(t.label);
        }
        app.tools.clearRetainingCapacity();
        app.task_lines.deinit(app.gpa);
    }

    /// Tokens in thousands, rounded.
    fn kilo(tokens: u64) u64 {
        return (tokens +| 500) / 1000;
    }

    /// "provider/model" without the provider.
    fn modelId(ref: []const u8) []const u8 {
        return if (std.mem.indexOfScalar(u8, ref, '/')) |i| ref[i + 1 ..] else ref;
    }

    // ------------------------------------------------------------ transcript

    fn add(app: *App, kind: Kind, rows: []const Row) !void {
        if (rows.len == 0) return;
        const a = app.out.allocator();
        if (app.last != .none and (app.last != kind or kind == .user)) try app.finished.append(a, blank);
        try app.finished.appendSlice(a, rows);
        app.last = kind;
    }

    fn replyRows(app: *App, rows: []const Row) !void {
        try app.add(.reply, rows);
        if (rows.len > 0) app.step_written = true;
    }

    /// The step's text is complete, or as complete as it gets.
    fn endReply(app: *App) !void {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(app.gpa);
        try app.clean.finish(app.gpa, &text);
        app.clean = .{};
        var rows: std.ArrayList(Row) = .empty;
        const a = app.out.allocator();
        try app.md.feed(a, text.items, app.width(), &rows);
        try app.md.finish(a, app.width(), &rows);
        try app.replyRows(rows.items);
        app.step_written = false;
    }

    fn user(app: *App, text: []const u8) !void {
        const a = app.out.allocator();
        try app.add(.user, try wrap_mod.wrap(a, &.{.{ .text = try a.dupe(u8, text), .style = .{ .bold = true } }}, .{
            .width = app.width(),
            .first = &.{.{ .text = "> ", .style = .{ .fg = .cyan } }},
            .rest = &.{.{ .text = "  " }},
        }));
    }

    /// A line from cx itself. `text` may hold anything.
    pub fn note(app: *App, text: []const u8, s: style.Style) !void {
        const a = app.out.allocator();
        try app.add(.note, try wrap_mod.wrap(a, &.{.{ .text = try shared.sanitize.strip(a, text), .style = s }}, .{ .width = app.width() }));
    }

    pub fn noteFmt(app: *App, comptime fmt: []const u8, args: anytype, s: style.Style) !void {
        const text = try std.fmt.allocPrint(app.gpa, fmt, args);
        defer app.gpa.free(text);
        try app.note(text, s);
    }

    // ------------------------------------------------------------ drawing

    /// One column stays free, so that the terminal never wraps a row.
    fn width(app: *const App) usize {
        return @max(app.size.cols, min_size.cols) - 1;
    }

    fn tooSmall(app: *const App) bool {
        return app.size.cols < min_size.cols or app.size.rows < min_size.rows;
    }

    /// What to show now. Rows live in `arena` or until `wroteFinished`.
    pub fn frame(app: *App, arena: std.mem.Allocator, now: i64) !Frame {
        const stuck_now = app.stuck(now);
        app.says_leave = stuck_now and !app.paste_stalled;
        app.shows_list = false;
        if (app.tooSmall()) {
            // Nobody can answer what is not there.
            if (app.prompt) |*p| p.hidden();
            const rows = try wrap_mod.wrap(arena, &.{.{ .text = if (app.says_leave) stuck_text else "cx: terminal too small" }}, .{ .width = app.size.cols -| 1 });
            return .{ .finished = if (app.finished.items.len > max_held_rows) app.finished.items else &.{}, .rows = rows[0..@min(rows.len, @max(app.size.rows, 2) - 1)], .cursor = null };
        }
        const w = app.width();
        const max_rows = app.size.rows - 1;
        var reply: []const Row = &.{};
        if (app.phase == .running) {
            reply = try app.md.open(arena, w);
            if (reply.len > 0 and app.last != .none and app.last != .reply) reply = try std.mem.concat(arena, Row, &.{ &.{blank}, reply });
        }
        // LA R5: the running tools, a task with its last finished call (M3b R24).
        const tools = try arena.alloc(turn_stats.Running, app.tools.items.len);
        for (app.tools.items, tools) |t, *r| r.* = .{ .label = t.label, .since = t.since, .line = app.task_lines.last(t.id) };
        const composer = try app.editor.view(arena, w, max_composer_rows);
        const notice = app.noticeText(now);
        const open = app.prompt != null or app.list != null;

        // Few rows have no room for both, and the notice is the way out.
        const crowded = stuck_now and max_rows < 10;
        const h = view.fit(.{
            .reply = @min(reply.len, app.size.rows / 2),
            .space = @intFromBool(app.last != .none or reply.len > 0),
            .tools = if (open) 0 else turn_stats.toolRowsWanted(tools, now, w, max_rows), // the question itself
            // LA R4: always while a turn runs; only a stuck turn with tools in few rows leaves the room to the notice.
            .status = @intFromBool(!open and app.phase == .running and app.turn != null and !(crowded and tools.len > 0)),
            .queued = @intFromBool(!open and app.queued != null and !crowded),
            .notice = @intFromBool(app.prompt == null and notice != null),
            .prompt = if (app.prompt) |*p| (try p.rowsFor(w)).len else 0,
            .answer = if (app.prompt) |*p| @min(try p.answerHeight(arena, w), max_rows - 2) else 0,
            .composer = if (open) 0 else composer.rows.len,
            .list = if (app.prompt != null) 0 else if (app.list) |*l| @min(@max(l.picker.matches.items.len, 1) + try l.picker.titleRows(arena, w), max_picker_rows) else app.complete.len,
            .footer = 1,
        }, max_rows);

        var rows: std.ArrayList(Row) = .empty;
        try rows.appendSlice(arena, reply[reply.len - h.reply ..]);
        if (h.space > 0) try rows.append(arena, blank);
        if (h.status > 0) try rows.append(arena, try turn_stats.statusRow(arena, &app.turn.?, app.retry orelse switch (app.doing) {
            .waiting => "waiting for the model",
            .thinking => "thinking",
            .writing => "writing",
            .compacting => "compacting…",
        }, now, w));
        // LA R5, R6: under the status row.
        try rows.appendSlice(arena, try turn_stats.toolRows(arena, tools, now, w, max_rows, h.tools));
        if (h.queued > 0) try rows.append(arena, try picker.cut(arena, &.{ .{ .text = "queued: ", .style = .{ .fg = .yellow } }, .{ .text = try picker.oneLine(arena, app.queued.?), .style = faint } }, w));
        if (h.notice > 0) try rows.append(arena, try picker.cut(arena, &.{.{ .text = notice.?, .style = .{ .fg = .yellow } }}, w));
        if (app.prompt) |*p| {
            try rows.appendSlice(arena, try p.shown(arena, w, h.prompt));
            const answer = try p.answer(arena, w, h.answer);
            const at: ?Cursor = if (answer.cursor) |c| .{ .row = rows.items.len + c.row, .col = c.col } else null;
            try rows.appendSlice(arena, answer.rows);
            // In the last row, so that a notice that comes or goes changes nothing for the prompt.
            try rows.append(arena, if (notice) |text|
                try picker.cut(arena, &.{.{ .text = text, .style = .{ .fg = .yellow } }}, w)
            else
                try footer.row(arena, app.model, app.agent, app.mode, app.ledger, w));
            return .{ .finished = app.finished.items, .rows = rows.items, .cursor = at, .prompt = true };
        }
        if (app.list) |*l| {
            try rows.appendSlice(arena, try l.picker.rows(arena, w, h.list));
            app.shows_list = h.list > 1; // the first one is the title
            if (h.footer > 0) try rows.append(arena, try footer.row(arena, app.model, app.agent, app.mode, app.ledger, w));
            return .{ .finished = app.finished.items, .rows = rows.items, .cursor = null };
        }
        const shown = if (h.composer < composer.rows.len) try app.editor.view(arena, w, h.composer) else composer;
        const cursor: Cursor = .{ .row = rows.items.len + shown.cursor.row, .col = shown.cursor.col };
        try rows.appendSlice(arena, shown.rows);
        if (h.list > 0) try rows.appendSlice(arena, try app.complete.rows(arena, w, h.list));
        if (h.footer > 0) try rows.append(arena, try footer.row(arena, app.model, app.agent, app.mode, app.ledger, w));
        return .{ .finished = app.finished.items, .rows = rows.items, .cursor = cursor };
    }

    const stuck_text = "still stopping · press Ctrl-C to quit";

    /// What Ctrl-C does now comes first.
    fn noticeText(app: *const App, now: i64) ?[]const u8 {
        if (app.paste_stalled) return "the paste has not ended · press Ctrl-C to end it";
        if (app.stuck(now)) return stuck_text;
        const n = app.notice orelse return null;
        return if (n.until > now) n.text else null;
    }

    /// The terminal has changed its rows, so the next frame has to show the prompt again.
    pub fn resized(app: *App, size: Size) void {
        app.size = size;
        if (app.prompt) |*p| p.hidden();
        if (app.list) |*l| l.seen = false;
    }

    /// The last frame, with the prompt, is on the terminal. True when the prompt begins to wait:
    /// what was typed until now does not answer it.
    pub fn promptShown(app: *App, now: i64) bool {
        return if (app.prompt) |*p| p.seen(now) else false;
    }

    /// The `finished` rows of the last frame are on the terminal.
    pub fn wroteFinished(app: *App) void {
        app.finished = .empty;
        app.printing = false;
        _ = app.out.reset(.{ .retain_with_limit = 1 << 20 });
    }

    /// The last frame is on the terminal at `now`, and no key is left that was typed before.
    pub fn frameSeen(app: *App, now: i64) void {
        app.saw_leave = app.says_leave;
        if (app.list) |*l| {
            l.seen = app.shows_list;
            if (l.seen and l.seen_at == null) l.seen_at = now;
        }
        if (app.prompt == null and app.list == null) app.files_news = .none;
    }

    /// When the frame changes without any input: milliseconds from `now`, or null.
    pub fn nextChange(app: *const App, now: i64) ?u32 {
        var at: ?i64 = null;
        if (app.notice) |n| if (n.until > now) {
            at = n.until;
        };
        if (app.phase == .running) {
            // LA R4: the status row shows the turn's seconds, not the activity's.
            const shown_since = if (app.turn) |turn| turn.since else app.since;
            at = @min(at orelse std.math.maxInt(i64), nextSecond(shown_since, now));
            for (app.tools.items) |t| at = @min(at.?, nextSecond(t.since, now));
            if (app.stopping) |since| if (!app.stuck(now)) {
                at = @min(at.?, since + stuck_ms);
            };
        }
        return if (at) |t| std.math.lossyCast(u32, t - now) else null;
    }
};

fn nextSecond(since: i64, now: i64) i64 {
    return since + (@divFloor(now - since, 1000) + 1) * 1000;
}
