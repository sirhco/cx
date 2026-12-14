//! The UI's state: what keys, the turn's reports and the clock do to it, and how it looks.
//! Does no I/O and starts nothing: the loop in `run.zig` carries out `actions` and writes frames.
//! Times are milliseconds of a clock that only runs forward.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const gateway = @import("../gateway/gateway.zig");
const permissions = @import("../permissions/permissions.zig");
const runtime = @import("../runtime/runtime.zig");
const session = @import("../session/session.zig");
const bridge = @import("bridge.zig");
const cards = @import("cards.zig");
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
const Cursor = @import("live.zig").Cursor;
const Row = wrap_mod.Row;
const Size = @import("tty.zig").Size;
const Span = style.Span;

pub const no_model_text = "no model is set: choose one with /model, or set \"model\" in the config";
const min_size: Size = .{ .cols = 20, .rows = 6 };
const max_composer_rows = 10;
const max_picker_rows = 10;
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

    fn deinit(a: Action, gpa: std.mem.Allocator) void {
        switch (a) {
            .send, .read_output, .open_session => |t| gpa.free(t),
            .answer => |x| if (x.answer == .text) gpa.free(x.answer.text),
            .forget => |f| f.deinit(),
            .cancel, .quit, .abandon, .clear, .list_sessions, .set_mode, .list_permissions => {},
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
    doing: enum { waiting, thinking, writing } = .waiting,
    since: i64 = 0,
    /// Why and how the model request is tried again; owned.
    retry: ?[]u8 = null,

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
    /// Null while loading.
    mode: ?permissions.Mode = null,
    /// The open session's; borrowed.
    ledger: ?*runtime.Ledger = null,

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
        of: union(enum) { models, sessions: []const []const u8, modes, full_access, approvals: []const permission_commands.Entry },
        /// The user has seen the row that is chosen now.
        seen: bool = false,
    };
    const LastCall = struct {
        arena: std.heap.ArenaAllocator,
        title: []const u8,
        content: []const u8,
        handle: ?[]const u8,
    };

    pub fn init(gpa: std.mem.Allocator, size: Size) App {
        return .{ .gpa = gpa, .size = size, .out = .init(gpa), .md = .init(gpa), .editor = .init(gpa) };
    }

    pub fn deinit(app: *App) void {
        for (app.actions.items) |a| a.deinit(app.gpa);
        app.actions.deinit(app.gpa);
        app.out.deinit();
        app.md.deinit();
        app.clearTools();
        app.tools.deinit(app.gpa);
        app.setRetry(null);
        app.editor.deinit();
        app.closePrompt();
        app.closeList();
        if (app.last_call) |*l| l.arena.deinit();
        app.paste.deinit(app.gpa);
        if (app.queued) |q| app.gpa.free(q);
        if (app.model) |m| app.gpa.free(m);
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
        if (app.list != null and !(k.isCtrl('c') and app.saw_leave and app.stuck(now))) return app.listKey(k);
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
            // What it asks now is read before it is answered, so this key was no typing.
            .step => {
                if (p.step != .ask) app.text_at = t - prompt_mod.quiet_ms;
                return app.forgetEarly();
            },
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
        const text = std.mem.trimEnd(u8, try shared.sanitize.strip(a, bytes), "\n");
        try app.add(.note, try wrap_mod.wrap(a, &.{.{ .text = if (text.len > 0) text else "(none)" }}, .{
            .width = app.width(),
            .first = &.{.{ .text = "  " }},
            .rest = &.{.{ .text = "  " }},
            .mode = .exact,
        }));
        if (size > bytes.len) try app.noteFmt("only the first {d} of {d} bytes are shown", .{ bytes.len, size }, .{ .fg = .yellow });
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
        if (commands.parse(text)) |c| return app.command(c, now);
        if (app.phase != .idle) {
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
            .model, .clear, .@"resume" => {
                if (app.phase == .loading) return app.say("cx is still loading", now);
                if (app.phase == .running) return app.say(turn_runs_text, now);
            },
            .mode, .permissions => if (app.phase == .loading) return app.say("cx is still loading", now),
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
                try app.setModel(n);
            } else {
                const p = try picker.Picker.init(app.gpa, "Model", try commands.modelItems(a));
                app.list = .{ .picker = p, .of = .models };
            },
            .mode => |name| if (name) |n| {
                const m = permissions.Mode.parse(n) orelse return app.say(permission_commands.unknown_mode_text, now);
                try app.chooseMode(m);
            } else {
                app.list = .{ .picker = try .init(app.gpa, "Mode", try permission_commands.modeItems(a, app.mode.?)), .of = .modes };
                app.list.?.picker.selected = @backingInt(app.mode.?);
            },
            .permissions => try app.actions.append(app.gpa, .list_permissions),
            .clear => try app.actions.append(app.gpa, .clear),
            .@"resume" => try app.actions.append(app.gpa, .list_sessions),
            .cost => try app.note(try commands.costText(a, app.ledger), .{}),
            .help => try app.note(commands.help_text, .{}),
            .quit => try app.actions.append(app.gpa, .quit),
        }
        app.editor.clear();
        app.complete.update(&app.editor);
    }

    /// Only once cx has loaded, like everything that a list does.
    fn setModel(app: *App, name: []const u8) !void {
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

    /// Enter and Tab take only a row that the user has seen as the chosen one.
    fn listKey(app: *App, k: keys.Key) !void {
        const l = &app.list.?;
        if (k.isCtrl('c')) return app.closeList();
        if (k.code == .tab and !k.plain()) return; // Shift-Tab is for the mode
        if ((k.code == .enter or k.code == .tab) and !l.seen) return;
        switch (try l.picker.key(k)) {
            .open => l.seen = false, // another row may be the chosen one now
            .ignored => {},
            .closed => app.closeList(),
            .chosen => |i| {
                // Choosing a mode may open another list in its place.
                if (l.of == .modes) {
                    const m: permissions.Mode = @fromBackingInt(@intCast(i));
                    app.closeList();
                    return app.chooseMode(m);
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
                }
            },
        }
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
        const text = commands.message(typed);
        try app.actions.ensureUnusedCapacity(app.gpa, 1);
        const own = try app.gpa.dupe(u8, text);
        {
            errdefer app.gpa.free(own);
            try app.user(text);
        }
        app.actions.appendAssumeCapacity(.{ .send = own }); // owns it from here on
        app.phase = .running;
        app.stopping = null;
        app.saw_leave = false;
        app.step_written = false;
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
        if (app.queued == null) return;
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
            const own = try app.gpa.dupe(u8, conv.recorded_model);
            app.gpa.free(app.model.?);
            app.model = own;
        }
        try app.resumed(conv);
        app.editor.draftsFirst();
    }

    /// For the Up key: a message of an earlier run, as it would be typed.
    fn recall(app: *App, text: []const u8) !void {
        const t = try shared.sanitize.strip(app.gpa, text);
        defer app.gpa.free(t);
        if (!std.mem.startsWith(u8, t, "/")) return app.editor.remember(t);
        const typed = try std.mem.concat(app.gpa, u8, &.{ "/", t });
        defer app.gpa.free(typed);
        try app.editor.remember(typed);
    }

    /// Shows where a session that was opened again stands. The model gets all of its history.
    pub fn resumed(app: *App, conv: *runtime.Conversation) !void {
        app.ledger = &conv.ledger;
        const all = conv.history.items;
        var last_user: ?usize = null;
        for (all, 0..) |m, i| if (m.role == .user) {
            last_user = i;
            try app.recall(m.text);
        };
        const at = last_user orelse return app.note("the session is empty", faint);
        if (at > 0) try app.noteFmt("{d} earlier messages", .{at}, faint);
        const prompt = try shared.sanitize.strip(app.gpa, all[at].text);
        defer app.gpa.free(prompt);
        try app.user(prompt);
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
                try app.add(.card, try cards.card(app.out.allocator(), t.card, app.width()));
                try app.rememberCall(t);
            },
            .usage => |u| if (app.ledger) |l| try l.add(app.model.?, u.record, u.context_tokens),
            .permission, .question => {
                app.closePrompt();
                // A turn that was stopped does not wait for an answer.
                if (app.stopping == null) app.prompt = .init(app.gpa, item);
            },
        }
    }

    pub fn turnEnded(app: *App, o: bridge.Outcome, now: i64) !void {
        try app.endReply();
        app.clearTools();
        app.setRetry(null);
        app.closePrompt();
        app.phase = .idle;
        switch (o) {
            .status => |s| switch (s) {
                .done => if (app.stopping == null) return app.sendQueued(now),
                .cancelled => try app.note("cancelled", .{ .fg = .yellow }),
                .failed, .denied_noninteractive => {},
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
        const tools = try arena.alloc(Row, app.tools.items.len);
        for (tools, app.tools.items) |*r, t| r.* = try progress(arena, t.label, t.since, now, w);
        const composer = try app.editor.view(arena, w, max_composer_rows);
        const notice = app.noticeText(now);
        const open = app.prompt != null or app.list != null;

        // Few rows have no room for both, and the notice is the way out.
        const crowded = stuck_now and max_rows < 10;
        const h = view.fit(.{
            .reply = @min(reply.len, app.size.rows / 2),
            .space = @intFromBool(app.last != .none or reply.len > 0),
            .tools = if (open) 0 else tools.len, // the question itself
            .status = @intFromBool(!open and app.phase == .running and (tools.len == 0 or (app.retry != null and !crowded))),
            .queued = @intFromBool(!open and app.queued != null and !crowded),
            .notice = @intFromBool(app.prompt == null and notice != null),
            .prompt = if (app.prompt) |*p| (try p.rowsFor(w)).len else 0,
            .answer = if (app.prompt) |*p| @min(try p.answerHeight(arena, w), max_rows - 2) else 0,
            .composer = if (open) 0 else composer.rows.len,
            .list = if (app.prompt != null) 0 else if (app.list) |*l| @min(@max(l.picker.matches.items.len, 1) + 1, max_picker_rows) else app.complete.len,
            .footer = 1,
        }, max_rows);

        var rows: std.ArrayList(Row) = .empty;
        try rows.appendSlice(arena, reply[reply.len - h.reply ..]);
        if (h.space > 0) try rows.append(arena, blank);
        try rows.appendSlice(arena, tools[0..h.tools]);
        if (h.status > 0) try rows.append(arena, try progress(arena, app.retry orelse switch (app.doing) {
            .waiting => "waiting for the model",
            .thinking => "thinking",
            .writing => "writing",
        }, app.since, now, w));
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
                try footer.row(arena, app.model, app.mode, app.ledger, w));
            return .{ .finished = app.finished.items, .rows = rows.items, .cursor = at, .prompt = true };
        }
        if (app.list) |*l| {
            try rows.appendSlice(arena, try l.picker.rows(arena, w, h.list));
            app.shows_list = h.list > 1; // the first one is the title
            if (h.footer > 0) try rows.append(arena, try footer.row(arena, app.model, app.mode, app.ledger, w));
            return .{ .finished = app.finished.items, .rows = rows.items, .cursor = null };
        }
        const shown = if (h.composer < composer.rows.len) try app.editor.view(arena, w, h.composer) else composer;
        const cursor: Cursor = .{ .row = rows.items.len + shown.cursor.row, .col = shown.cursor.col };
        try rows.appendSlice(arena, shown.rows);
        if (h.list > 0) try rows.appendSlice(arena, try app.complete.rows(arena, w, h.list));
        if (h.footer > 0) try rows.append(arena, try footer.row(arena, app.model, app.mode, app.ledger, w));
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

    /// The last frame is on the terminal, and no key is left that was typed before.
    pub fn frameSeen(app: *App) void {
        app.saw_leave = app.says_leave;
        if (app.list) |*l| l.seen = app.shows_list;
        if (app.prompt == null and app.list == null) app.files_news = .none;
    }

    /// When the frame changes without any input: milliseconds from `now`, or null.
    pub fn nextChange(app: *const App, now: i64) ?u32 {
        var at: ?i64 = null;
        if (app.notice) |n| if (n.until > now) {
            at = n.until;
        };
        if (app.phase == .running) {
            at = @min(at orelse std.math.maxInt(i64), nextSecond(app.since, now));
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

/// `label` and the whole seconds since `since`; the seconds are never cut off.
fn progress(arena: std.mem.Allocator, label: []const u8, since: i64, now: i64, width: usize) !Row {
    const time = try std.fmt.allocPrint(arena, "  {d} s", .{@divFloor(@max(now - since, 0), 1000)});
    const left = try picker.cut(arena, &.{ .{ .text = "• ", .style = .{ .fg = .cyan } }, .{ .text = label, .style = faint } }, width - time.len);
    return picker.cut(arena, try std.mem.concat(arena, Span, &.{ left.spans, &.{.{ .text = time, .style = faint }} }), width);
}

// ---------------------------------------------------------------- tests

const Harness = @import("test_ui.zig").Harness;

test "R3, R10, R29: messages wait for loading and for the turn" {
    var h = Harness.init();
    defer h.deinit();
    try h.typed("one\r");
    try h.has("queued: one");
    try h.has("loading…");
    try std.testing.expectEqual(null, h.action());
    try h.app.loaded("fake/m", h.now);
    try h.sent("one");
    try h.typed("two\rthree\r");
    try h.has("a message is already queued\n> three\n");
    try h.app.turnEnded(.{ .status = .done }, h.now);
    try h.sent("two");
    try h.typed("\x7f\x7f\x7f\x7f\x7ffour\rdraft");
    try h.app.turnEnded(.{ .status = .cancelled }, h.now);
    try std.testing.expectEqualStrings("four\ndraft", h.app.editor.text.items);
    _ = try h.screen();
    try std.testing.expectEqualStrings("> one\n\n> two\n\ncancelled\n", h.transcript.items);

    var none = Harness.init();
    defer none.deinit();
    try none.typed("hi\r");
    try none.app.loaded("", none.now);
    try none.has(no_model_text[0..20]);
    try std.testing.expectEqualStrings("hi", none.app.editor.text.items);
    try none.typed("\r");
    try std.testing.expectEqual(null, none.action());
}

test "R12: Ctrl-C clears, then quits within two seconds; Ctrl-D quits; Esc stops a turn" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.typed("x\x03");
    try std.testing.expectEqual(@as(usize, 0), h.app.editor.text.items.len);
    try h.typed("\x03");
    try h.has("press Ctrl-C again to quit");
    h.now += 2001;
    try h.typed("\x03");
    try std.testing.expectEqual(null, h.action());
    h.now += 100;
    try h.typed("\x03");
    try std.testing.expect(h.action().? == .quit);
    try h.typed("\x04");
    try std.testing.expect(h.action().? == .quit);
    try h.typed("a\x04"); // not empty
    try std.testing.expectEqual(null, h.action());
    try h.typed("\r");
    try h.sent("a");
    try h.typed("\x1b");
    try std.testing.expect(h.action().? == .cancel);
    try h.typed("\x04");
    try std.testing.expectEqual(null, h.action());
}

test "R11: a stopped turn that does not end says how to leave; only from then on Ctrl-C leaves" {
    const notice = "still stopping · press Ctrl-C to quit";
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    for ([_][]const u8{ "\x03\x03", "\x1b" }) |keys_| {
        try h.typed("go\r");
        try h.sent("go");
        h.now += 200;
        try h.typed(keys_);
        h.now += 1499;
        // Pressing it again does not start the wait anew.
        try h.typed("\x03");
        while (h.action()) |a| try std.testing.expect(a == .cancel);
        try std.testing.expect(std.mem.indexOf(u8, try h.screen(), notice) == null);
        try std.testing.expectEqual(@as(?u32, 1), h.app.nextChange(h.now));
        h.now += 1;
        try h.has(notice);
        try std.testing.expectEqual(@as(?u32, 300), h.app.nextChange(h.now)); // the seconds
        h.now += 60_000;
        try h.has(notice);
        try h.typed("\x1b");
        try h.typed("\x04");
        try std.testing.expect(h.action().? == .cancel);
        try std.testing.expectEqual(null, h.action());
        try h.typed("\x03");
        try std.testing.expect(h.action().? == .abandon);
        // It ended after all: Ctrl-C has its usual meaning again.
        try h.app.turnEnded(.{ .status = .cancelled }, h.now);
        try std.testing.expect(std.mem.indexOf(u8, try h.screen(), notice) == null);
        try h.typed("\x03");
        try std.testing.expectEqual(null, h.action());
        h.now += 10_000;
    }
    // A new turn starts without the old one's stop.
    try h.typed("go\r");
    try h.sent("go");
    h.now += 10_000;
    try std.testing.expect(std.mem.indexOf(u8, try h.screen(), notice) == null);
    try h.typed("\x03");
    try std.testing.expect(h.action().? == .cancel);
}

test "R11: the notice about a stuck turn is in every frame, and Ctrl-C leaves only after one" {
    for ([_]Size{ .{ .cols = 60, .rows = 20 }, .{ .cols = 20, .rows = 6 }, .{ .cols = 40, .rows = 7 }, .{ .cols = 15, .rows = 5 } }) |size| {
        var h = Harness.init();
        defer h.deinit();
        try h.app.loaded("fake/m", h.now);
        try h.typed("go\r");
        try h.sent("go");
        for ([_][]const u8{ "1", "2", "3" }) |id| try h.event(.{ .tool_start = .{ .id = id, .name = "read", .arg = "ff" } });
        try h.event(.{ .retry = .{ .attempt = 1, .delay_ms = 1, .reason = "x" } });
        try h.typed("queued\r\x1b[200~a\rb\rc\rd\x1b[201~");
        h.app.size = size;
        _ = try h.screen();
        try h.typed("\x03");
        h.now += 1800; // the program stood still
        try h.typed("\x03");
        while (h.action()) |a| try std.testing.expect(a == .cancel);
        try h.has("still stopping");
        try h.typed("\x03");
        try std.testing.expect(h.action().? == .abandon);
    }
}

test "R21: progress counts whole seconds; a reply that starts over says so" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.typed("go\r");
    try h.sent("go");
    try h.has("waiting for the model  0 s");
    try std.testing.expectEqual(@as(?u32, 1000), h.app.nextChange(h.now));
    h.now += 999;
    try h.has("waiting for the model  0 s");
    try std.testing.expectEqual(@as(?u32, 1), h.app.nextChange(h.now));
    h.now += 1;
    try h.has("waiting for the model  1 s");
    try h.event(.thinking);
    try h.has("thinking  0 s");
    try h.text("First block.\n\nSecond");
    try h.has("Second\n\n• writing  0 s");
    try h.event(.{ .retry = .{ .attempt = 1, .delay_ms = 1500, .reason = "transport" } });
    try h.has("• retry 1 in 1.5 s: transport  0 s");
    try h.text("All of it.");
    try h.event(.{ .reply_end = null });
    try h.event(.{ .tool_start = .{ .id = "1", .name = "shell", .arg = "sleep 9" } });
    h.now += 3000;
    try h.has("• shell  sleep 9  3 s");
    try h.event(.{ .tool_end = .{ .id = "1", .handle = null, .card = .{ .name = "shell", .arg = "sleep 9", .status = .ok, .elapsed_ms = 3000, .content = "" } } });
    try h.event(.{ .failure = "no\x1b[2J more" });
    try h.app.turnEnded(.{ .status = .failed }, h.now);
    try std.testing.expectEqual(null, h.app.nextChange(h.now));
    _ = try h.screen();
    try std.testing.expectEqualStrings("> go\n\nFirst block.\n\nthe reply starts over\n\nAll of it.\n\n✓ shell  sleep 9  (3.0 s)\n\nerror: no more\n", h.transcript.items);
}

test "R10, R11: Esc keeps the queued message back, also when the turn was done by then" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.typed("one\r");
    try h.sent("one");
    try h.typed("two\r\x1b");
    try std.testing.expect(h.action().? == .cancel);
    try h.app.turnEnded(.{ .status = .done }, h.now);
    try std.testing.expectEqual(null, h.action());
    try std.testing.expectEqualStrings("two", h.app.editor.text.items);
    // Only that turn was stopped.
    try h.typed("\r");
    try h.sent("two");
    try h.typed("three\r");
    try h.app.turnEnded(.{ .status = .done }, h.now);
    try h.sent("three");
}

test "R8: pieces of one reply are one text, and cut messages are made whole" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.typed("go\r");
    try h.sent("go");
    for ([_][]const u8{ "One caf\xc3", "\xa9, \x1b[3", "1mno colour", ", one\n", "block.\n\nNext" }) |piece| try h.text(piece);
    try h.has("Next\n\n• writing");
    try h.event(.{ .retry = .{ .attempt = 2, .delay_ms = 61_000, .reason = "a\nb\x1b[2J caf\xc3" } });
    try h.has("• retry 2 in 1 min 01 s: a b caf\u{fffd}  0 s\n");
    try h.event(.{ .failure = "no caf\xc3" });
    _ = try h.screen();
    try std.testing.expectEqualStrings("> go\n\nOne café, no colour, one block.\n\nthe reply starts over\nerror: no caf\u{fffd}\n", h.transcript.items);
}

test "R28: prompts of an earlier run come back without what could steer the terminal" {
    const gpa = std.testing.allocator;
    var h = Harness.init();
    defer h.deinit();
    // `resumed` uses only these two.
    var conv: runtime.Conversation = undefined;
    conv.ledger = .init(gpa);
    defer conv.ledger.deinit();
    conv.history = .empty;
    defer conv.history.deinit(gpa);
    for ([_][]const u8{ "\x1b]0;title\x07first\u{202e}", "\x1b[31m/second\x9b" }) |text| try conv.history.append(gpa, .{ .role = .user, .text = text });
    try h.app.resumed(&conv);
    try h.app.loaded("fake/m", h.now);
    _ = try h.screen();
    try std.testing.expectEqualStrings("1 earlier messages\n\n> /second\u{fffd}\n", h.transcript.items);
    try h.typed("\x1b[A");
    try std.testing.expectEqualStrings("//second\u{fffd}", h.app.editor.text.items);
    try h.typed("\x1b[A");
    try std.testing.expectEqualStrings("first", h.app.editor.text.items);
}

test "R14, R15, R25: early input goes to the draft, and the answer comes later" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.typed("go\r");
    try h.sent("go");
    const call: shared.chat.ToolCall = .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"rm \\u001b[8mx\"}" };
    try h.event(.{ .permission = .{ .seq = 9, .call = call, .preview = null } });
    try h.typed("y\r"); // before it is painted
    try h.has("Allow shell?\n  rm \\x1b[8mx\ny once");
    h.now += 299;
    try h.typed("y\r");
    try std.testing.expectEqual(null, h.action());
    // A paste that began in time to be early, cut everywhere.
    var d: keys.Decoder = .{};
    for ("\x1b[200~y\ry\x1b[201~", 0..) |b, i| {
        if (i == 8) h.now += 400;
        var one: []const u8 = &.{b};
        while (d.next(&one)) |ev| try h.app.input(ev, h.now);
    }
    try std.testing.expectEqual(null, h.action());
    try h.typed("\r\x1b[200~y\x1b[201~");
    try std.testing.expectEqual(null, h.action());
    h.now += 1000;
    try h.typed("y");
    const a = h.action().?.answer;
    try std.testing.expectEqual(@as(u64, 9), a.seq);
    try std.testing.expect(a.answer == .allow);
    try h.has("> yyy\n  yy\n");

    // Esc stops the turn at any time.
    try h.event(.{ .permission = .{ .seq = 10, .call = call, .preview = null } });
    try h.typed("\x1b");
    try std.testing.expect(h.action().? == .cancel);
    try h.has("> yyy\n");
}

test "R15: a paste belongs to the question that was open when it began" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.typed("go\r");
    try h.sent("go");
    const options = [_][]const u8{ "red", "blue" };
    var d: keys.Decoder = .{};
    const feed = struct {
        fn f(x: *Harness, dec: *keys.Decoder, bytes: []const u8) !void {
            var left = bytes;
            while (dec.next(&left)) |ev| try x.app.input(ev, x.now);
        }
    }.f;
    try feed(&h, &d, "\x1b[200~1"); // before there is a question
    for ([_]u64{ 1, 2 }) |seq| {
        try h.event(.{ .question = .{ .seq = seq, .text = "Which?", .options = &options } });
        _ = try h.screen();
        h.now += 1000;
        try feed(&h, &d, "\x1b[201~\r");
        try std.testing.expectEqual(null, h.action());
        try std.testing.expectEqual(null, h.app.prompt.?.selected);
        if (seq == 1) try feed(&h, &d, "\x1b[200~1"); // for the first question, ends in the second
    }
    try std.testing.expectEqualStrings("11", h.app.editor.text.items);
    try feed(&h, &d, "\x1b[200~2\x1b[201~\r");
    const a = h.action().?.answer;
    defer std.testing.allocator.free(a.answer.text);
    try std.testing.expectEqualStrings("blue", a.answer.text);
}

test "R14, R15: a prompt that went off the screen cannot be answered" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.typed("go\r");
    try h.sent("go");
    try h.event(.{ .permission = .{ .seq = 1, .call = .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"" ++ shared.text.repeat("l\\n", 60) ++ "\"}" }, .preview = null } });
    _ = try h.screen();
    h.now += 1000;
    h.app.size = .{ .cols = 10, .rows = 20 };
    _ = try h.screen();
    try h.typed("y");
    try std.testing.expectEqual(null, h.action());
    h.app.size = .{ .cols = 20, .rows = 6 };
    try h.has("Allow shell?\n  l\n60 more lines, Ctrl\ntoo small · n no\n");
    h.now += 1000;
    try h.typed("\x0f"); // Ctrl-O
    _ = try h.screen();
    try std.testing.expectEqual(@as(usize, 60), std.mem.count(u8, h.transcript.items, "\n  l"));
    // It is there, but with too little of the command.
    try h.typed("y");
    try std.testing.expectEqual(null, h.action());
    h.app.size = .{ .cols = 20, .rows = 7 };
    try h.has("Allow shell?\n  l\n  l\n59 more lines, Ctrl\ny once");
    h.now += 299;
    try h.typed("y");
    try std.testing.expectEqual(null, h.action());
    h.now += 1000;
    h.app.size = .{ .cols = 20, .rows = 6 };
    _ = try h.screen();
    try h.typed("n");
    try std.testing.expect(h.action().?.answer.answer == .deny);
    try std.testing.expectEqualStrings("yyy", h.app.editor.text.items);
}

test "R16, R20: a question keeps the draft, and Ctrl-O prints a call's output" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.typed("\x0f");
    try h.has("no tool has run yet");
    try h.typed("go\rdraft");
    try h.sent("go");
    const options = [_][]const u8{ "red", "blue" };
    try h.event(.{ .question = .{ .seq = 4, .text = "Which?", .options = &options } });
    try h.has("Which?\n  1. red\n  2. blue\n> \n");
    h.now += 300;
    try h.typed("2");
    try h.has("❯ 2. blue\n> 2\n");
    try h.typed("\r");
    const a = h.action().?.answer;
    defer std.testing.allocator.free(a.answer.text);
    try std.testing.expectEqualStrings("blue", a.answer.text);
    try h.has("> draft");
    try h.event(.{ .tool_end = .{ .id = "1", .handle = null, .card = .{ .name = "shell", .arg = "ls", .status = .ok, .elapsed_ms = 1, .content = "1\n2\n3\n4\n5\n6\n7" } } });
    try h.typed("\x0f");
    _ = try h.screen();
    try std.testing.expect(std.mem.endsWith(u8, h.transcript.items, "output of shell  ls:\n  1\n  2\n  3\n  4\n  5\n  6\n  7\n"));
    try h.event(.{ .tool_end = .{ .id = "1", .handle = "b0123456789abcdef", .card = .{ .name = "shell", .arg = "ls", .status = .ok, .elapsed_ms = 1, .content = "cut" } } });
    try h.typed("\x0f");
    const r = h.action().?.read_output;
    defer std.testing.allocator.free(r);
    try std.testing.expectEqualStrings("b0123456789abcdef", r);
}

test "the cursor is never past the end of its row's text" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.typed("\x1b[200~ab \t界界界 e\u{301}\r\r👩‍👩‍👧 long words that wrap around the edge\t\r界\x1b[201~");
    for ([_]u16{ 20, 21, 22, 23, 60 }) |cols| for ([_]u16{ 6, 20 }) |rows| {
        h.app.size = .{ .cols = cols, .rows = rows };
        for (0..80) |_| {
            _ = try h.screen(); // checks the cursor
            try h.typed("\x1b[D");
        }
        try h.typed(shared.text.repeat("\x1b[B", 12) ++ "\x05");
        _ = try h.screen();
    };
}

test "R7, R24: small terminals, and a composer of many lines" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.app.note("kept", .{});
    h.app.size = .{ .cols = 15, .rows = 20 };
    try std.testing.expectEqualStrings("cx: terminal \ntoo small\n", try h.screen());
    try std.testing.expectEqual(@as(usize, 0), h.transcript.items.len);
    h.app.size = .{ .cols = 30, .rows = 8 };
    try h.typed("\x1b[200~" ++ shared.text.repeat("line\r", 100) ++ "\x1b[201~");
    _ = try h.screen(); // checks the height
    try std.testing.expectEqualStrings("kept\n", h.transcript.items);
    try std.testing.expectEqual(null, h.action());
    try h.typed("\x1b[200~" ++ shared.text.repeat("x", editor_mod.max_bytes) ++ "\x1b[201~");
    try h.has("that does not fit");
}

test "out of memory at any point of input and turns frees everything once" {
    const run = struct {
        fn run(gpa: std.mem.Allocator) !void {
            var app: App = .init(gpa, .{ .cols = 60, .rows = 20 });
            defer app.deinit();
            var conv_ledger: runtime.Ledger = .init(gpa);
            defer conv_ledger.deinit();
            app.ledger = &conv_ledger;
            const type_ = struct {
                fn type_(a: *App, text: []const u8, now: i64) !void {
                    var d: keys.Decoder = .{};
                    var left = text;
                    while (d.next(&left)) |ev| try a.input(ev, now);
                    while (d.escPending()) if (d.flush()) |ev| try a.input(ev, now);
                }
            }.type_;
            try type_(&app, "early\r", 0);
            try app.loaded("fake/m", 1); // sends it
            try type_(&app, "\x1b[200~two\rlines\x1b[201~\r", 2); // queued
            var item: bridge.Item = .{ .arena = .init(std.testing.allocator), .what = .{ .tool_start = .{ .id = "1", .name = "read", .arg = "a" } } };
            defer item.deinit();
            try app.report(&item, 3);
            item.what = .{ .retry = .{ .attempt = 1, .delay_ms = 10, .reason = "http 503" } };
            try app.report(&item, 3);
            item.what = .{ .tool_end = .{ .id = "1", .handle = null, .card = .{ .name = "read", .arg = "a", .status = .ok, .elapsed_ms = 1, .content = "x" } } };
            try app.report(&item, 4);
            // One answer of each kind, and all that Ctrl-O prints.
            var asked: bridge.Item = .{ .arena = .init(std.testing.allocator), .what = .{ .permission = .{ .seq = 1, .call = .{ .id = "2", .name = "shell", .args_json = "{\"command\":\"a\"}" }, .preview = null } } };
            defer asked.deinit();
            try app.report(&asked, 5);
            asked.what = .{ .question = .{ .seq = 2, .text = "Which?", .options = &.{ "red", "blue" } } };
            var frames = std.heap.ArenaAllocator.init(gpa);
            defer frames.deinit();
            _ = try app.frame(frames.allocator(), 5);
            _ = app.promptShown(5);
            try type_(&app, "e\x1b[200~arly\x1b[201~", 5);
            try type_(&app, "\x0fy", 400);
            try app.report(&asked, 400);
            _ = try app.frame(frames.allocator(), 400);
            _ = app.promptShown(400);
            try type_(&app, "\x1b[200~2\x1b[201~\r", 800);
            app.wroteFinished();
            try type_(&app, "\x0f", 800);
            item.what = .{ .tool_end = .{ .id = "1", .handle = "b0123456789abcdef", .card = .{ .name = "read", .arg = "a", .status = .ok, .elapsed_ms = 1, .content = "x" } } };
            try app.report(&item, 800);
            app.wroteFinished();
            try type_(&app, "\x0f", 800);
            try std.testing.expect(app.actions.getLast() == .read_output);
            try app.turnEnded(.{ .status = .done }, 800); // sends the queued one
            try type_(&app, "three\rdraft\x1b", 6);
            try app.turnEnded(.{ .status = .cancelled }, 7); // takes it back
            try type_(&app, "\x03\x1b[A\x03\x03\x03", 8);
            try std.testing.expect(app.actions.getLast() == .quit);
        }
    }.run;
    try std.testing.checkAllAllocationFailures(std.testing.allocator, run, .{});
}
