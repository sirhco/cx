//! The loop's side of hooks (M2c R14–R24): payloads from the turn's state, and what hooks say
//! turned into messages, results and lines for the user; `hooks` runs them. Every text of a
//! hook that is shown or stored is redacted first. A hook that fails never fails the turn: out
//! of memory while firing one counts as a failed hook (a dim line, no opinion), except for
//! PreToolUse, where the call is denied (Task 10). Hooks fire only from `loop.runTurnShown`,
//! `loop.runStep`, `loop.runBatch` and `compact.run`: replaying a log runs none (R24).
const std = @import("std");
const shared = @import("../shared/shared.zig");
const gateway = @import("../gateway/gateway.zig");
const hooks = @import("../hooks/hooks.zig");
const tools = @import("../tools/tools.zig");
const loop = @import("loop.zig");
const chat = shared.chat;
const Turn = loop.Turn;
const Event = hooks.Event;
const Outcome = hooks.verdict.Outcome;
const gate = @import("gate.zig");

/// R21: Stop blocks that continue one turn.
pub const max_stop_continues = 3;

pub const TurnState = struct {
    /// Stop blocks that continued this turn.
    stop_continues: u32 = 0,
    /// `continue: false` came from PreToolUse, PostToolUse or Stop: the turn ends after the
    /// step's results are stored (R15).
    end: bool = false,
};

pub fn active(t: *const Turn) bool {
    return t.hooks != null;
}

pub fn ctx(t: *Turn) hooks.Ctx {
    return .{ .gpa = t.gpa, .io = t.io, .env = t.env, .root = t.root, .cancel = t.cancel };
}

/// R13's fields of every payload.
pub fn common(t: *Turn, a: std.mem.Allocator) error{OutOfMemory}!hooks.payload.Common {
    return .{
        .session_id = t.session.id,
        .transcript_path = try std.fs.path.join(a, &.{ t.session.dir_path, "log.jsonl" }),
        .cwd = t.cwd,
        .permission_mode = t.permissions.getMode().name(),
    };
}

/// `text` with the credentials cx holds replaced; nothing is fetched.
pub fn redacted(t: *Turn, a: std.mem.Allocator, text: []const u8) error{ Canceled, OutOfMemory }![]const u8 {
    return gateway.secrets.redact(t.gw, a, &.{t.model_ref}, text);
}

/// A dim line for the user. `text` holds nothing of a hook's.
pub fn note(t: *Turn, text: []const u8) void {
    t.surface.onHookNotice(text);
}

/// A dim line with a hook's words in it.
fn noteFrom(t: *Turn, a: std.mem.Allocator, text: []const u8) error{ Canceled, OutOfMemory }!void {
    note(t, try redacted(t, a, text));
}

/// A dim line that is a warning (`cx ask`: `cx: warning:`). `text` is redacted already.
fn warn(t: *Turn, text: []const u8) void {
    t.surface.onHookWarning(text);
}

/// "hook <Event>: <why>", a warning for what the glue itself says about a firing.
fn warnEvent(t: *Turn, event: Event, why: []const u8) void {
    var buf: [160]u8 = undefined;
    warn(t, std.fmt.bufPrint(&buf, "hook {t}: {s}", .{ event, why }) catch "hook: a line too long to show");
}

/// Fires `specific` for the user's hooks and, when they run, the project's; shows the
/// warnings and system messages. `cx_tool`: the tool, for matchers.
pub fn fire(t: *Turn, a: std.mem.Allocator, specific: hooks.payload.Specific, cx_tool: ?[]const u8) error{ Canceled, OutOfMemory }!Outcome {
    const h = t.hooks orelse return .{};
    const event = hooks.payload.eventOf(specific);
    const list = try h.select(t.io, a, event);
    if (list.len == 0) return .{};
    const payload = try hooks.payload.build(a, try common(t, a), specific);
    const out = try hooks.fire(ctx(t), a, event, payload, list, cx_tool);
    for (out.warnings) |w| warn(t, try redacted(t, a, w));
    for (out.system_messages) |m| try noteFrom(t, a, try std.fmt.allocPrint(a, "hook: {s}", .{m}));
    return out;
}

/// `fire`, with out of memory as a failed hook: a dim line, and no opinion.
pub fn fireOrNote(t: *Turn, a: std.mem.Allocator, specific: hooks.payload.Specific, cx_tool: ?[]const u8) error{Canceled}!Outcome {
    return fire(t, a, specific, cx_tool) catch |e| switch (e) {
        error.Canceled => error.Canceled,
        error.OutOfMemory => {
            warnEvent(t, hooks.payload.eventOf(specific), "out of memory");
            return .{};
        },
    };
}

/// R15: SessionStart, PreCompact and Notification cannot stop anything.
fn ignoreStop(t: *Turn, event: Event, out: Outcome) void {
    if (out.stop == null) return;
    var buf: [96]u8 = undefined;
    warnEvent(t, event, std.fmt.bufPrint(&buf, "continue: false is ignored for {t}", .{event}) catch "continue: false is ignored");
}

/// R15: `continue: false` from PreToolUse, PostToolUse or Stop.
pub fn stopTurn(t: *Turn, a: std.mem.Allocator, reason: []const u8) error{ Canceled, OutOfMemory }!void {
    t.hook_turn.end = true;
    if (reason.len == 0) return note(t, "stopped by hook");
    try noteFrom(t, a, try std.fmt.allocPrint(a, "stopped by hook: {s}", .{reason}));
}

/// R22: the context, redacted and wrapped, and the dim line that says it came.
pub fn added(t: *Turn, a: std.mem.Allocator, event: Event, context: []const u8) error{ Canceled, OutOfMemory }![]const u8 {
    const clean = try redacted(t, a, context);
    note(t, try std.fmt.allocPrint(a, "hook added context ({d} bytes)", .{clean.len}));
    return hooks.verdict.wrap(a, event, clean);
}

/// R16, R17, R22: the user message to store for `typed`, with what SessionStart and
/// UserPromptSubmit add; null when UserPromptSubmit blocks it (nothing is stored then, and the
/// reason is told). Its strings are in the history arena; `a` is scratch.
pub fn userMessage(t: *Turn, a: std.mem.Allocator, typed: []const u8, shown: ?[]const u8) error{ Canceled, OutOfMemory }!?chat.Message {
    const ha = t.history_arena;
    // M3b R26: a child fires neither SessionStart nor UserPromptSubmit.
    if (!active(t) or t.child != null) return .{ .role = .user, .text = try ha.dupe(u8, typed), .shown = if (shown) |s| try ha.dupe(u8, s) else null };
    if (t.hook_session) |s| if (!s.started) {
        // Set first: a block of this message does not fire it again (R16).
        s.started = true;
        const start = try fireOrNote(t, a, .{ .session_start = .{ .source = @tagName(s.source) } }, null);
        ignoreStop(t, .SessionStart, start);
        if (start.context.len > 0) s.pending_context = try ha.dupe(u8, try added(t, a, .SessionStart, start.context));
    };
    const out = try fireOrNote(t, a, .{ .user_prompt_submit = .{ .prompt = typed } }, null);
    if (out.decision == .block or out.decision == .deny or out.stop != null) {
        const why = if (out.stop) |r| r else out.reason;
        if (why.len == 0 or std.mem.eql(u8, why, "blocked by hook")) {
            t.surface.onNotice("blocked by hook");
        } else t.surface.onNotice(try redacted(t, a, try std.fmt.allocPrint(a, "blocked by hook: {s}", .{why})));
        return null;
    }
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, typed);
    var attached = false;
    if (t.hook_session) |s| if (s.pending_context.len > 0) {
        try text.print(a, "\n\n{s}", .{s.pending_context});
        attached = true;
    };
    if (out.context.len > 0) {
        try text.print(a, "\n\n{s}", .{try added(t, a, .UserPromptSubmit, out.context)});
        attached = true;
    }
    if (t.hook_session) |s| s.pending_context = "";
    // What was typed, in the UI's form: a typed `//x` became the text `/x` (`commands.message`).
    const typed_form = if (std.mem.startsWith(u8, typed, "/")) try std.mem.concat(a, u8, &.{ "/", typed }) else typed;
    const shown_now: ?[]const u8 = shown orelse if (attached) typed_form else null;
    return .{ .role = .user, .text = try ha.dupe(u8, text.items), .shown = if (shown_now) |x| try ha.dupe(u8, x) else null };
}

/// R21: the model finished. True when a Stop hook's block continues the turn: its reason was
/// stored as a user message of hook feedback, shown as nothing. On the `final` step, or after a
/// cancel while the hooks ran (C1 R20), a block stores nothing.
pub fn stopContinues(t: *Turn, a: std.mem.Allocator, final: bool) !bool {
    if (!active(t) or t.hook_turn.end or t.cancel.load(.acquire)) return false;
    const st = &t.hook_turn;
    const again = st.stop_continues > 0;
    // M3b R26: a child fires SubagentStop where Stop would fire.
    const event: Event = if (t.child != null) .SubagentStop else .Stop;
    const specific: hooks.payload.Specific = if (t.child) |c|
        .{ .subagent_stop = .{ .stop_hook_active = again, .parent_session_id = c.parent_session_id, .agent = c.agent } }
    else
        .{ .stop = .{ .stop_hook_active = again } };
    const out = try fireOrNote(t, a, specific, null);
    // C1 R20: Esc while the hooks ran: the turn ends cancelled, so a block stores no feedback.
    if (t.cancel.load(.acquire)) return false;
    if (out.stop) |r| {
        try stopTurn(t, a, r);
        return false;
    }
    if (out.decision != .block and out.decision != .deny) return false;
    if (st.stop_continues >= max_stop_continues) {
        warnEvent(t, event, if (t.child != null)
            std.fmt.comptimePrint("the task continued {d} times after SubagentStop; this block is ignored", .{max_stop_continues})
        else
            std.fmt.comptimePrint("the turn continued {d} times after Stop; this block is ignored", .{max_stop_continues}));
        return false;
    }
    if (final) {
        warnEvent(t, event, "no step is left; this block is ignored");
        return false;
    }
    st.stop_continues += 1;
    const reason = try redacted(t, a, if (out.reason.len > 0) out.reason else "blocked by hook");
    const ha = t.history_arena;
    try loop.persist(t, .{ .role = .user, .text = try ha.dupe(u8, try hooks.verdict.wrap(a, event, reason)), .shown = "" });
    try t.session.sync();
    return true;
}

/// R20: before a compaction, once there is something to compact. Its outcome never stops it;
/// Esc kills the hooks through `Turn.cancel`, and the compaction then ends as cancelled. Out
/// of memory is a failed hook (`fireOrNote`).
pub fn preCompact(t: *Turn, manual: bool, focus: []const u8) error{Canceled}!void {
    if (!active(t)) return;
    var arena = std.heap.ArenaAllocator.init(t.gpa);
    defer arena.deinit();
    const out = try fireOrNote(t, arena.allocator(), .{ .pre_compact = .{ .trigger = if (manual) "manual" else "auto", .custom_instructions = focus } }, null);
    ignoreStop(t, .PreCompact, out);
}

/// Notification hooks that run while a question waits (R23).
pub const Notice = struct {
    arena: std.heap.ArenaAllocator,
    cancel: std.atomic.Value(bool) = .init(false),
    task: ?std.Io.Future(void) = null,

    /// The question was answered: kills the hooks that still run, and frees everything.
    pub fn end(n: *Notice, io: std.Io) void {
        n.cancel.store(true, .release);
        if (n.task) |*f| {
            const was = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(was);
            f.await(io);
        }
        n.arena.deinit();
    }
};

/// R23: starts the Notification hooks for `message` and returns at once. Their outcome is not
/// used, and their warnings are dropped (`Surface` callbacks never run concurrently). Call
/// `n.end` when the question was answered.
pub fn notify(t: *Turn, n: *Notice, message: []const u8) void {
    n.* = .{ .arena = .init(t.gpa) };
    if (!active(t)) return;
    // One that cannot start is no reason to hold the question back.
    startNotice(t, n, message) catch {};
}

fn startNotice(t: *Turn, n: *Notice, message: []const u8) !void {
    const a = n.arena.allocator();
    const list = try t.hooks.?.select(t.io, a, .Notification);
    if (list.len == 0) return;
    const payload = try hooks.payload.build(a, try common(t, a), .{ .notification = .{ .message = message } });
    var c = ctx(t);
    c.cancel = &n.cancel;
    n.task = try t.io.concurrent(runNotice, .{ c, a, payload, list });
}

fn runNotice(c: hooks.Ctx, a: std.mem.Allocator, payload: []const u8, list: []const hooks.Selected) void {
    _ = hooks.fire(c, a, .Notification, payload, list, null) catch {};
}

/// The first line of `text`.
pub fn firstLine(text: []const u8) []const u8 {
    return text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
}

/// The `question` tool's asker: it notifies (R23), then asks as the surface's own does.
pub fn asker(t: *Turn) ?tools.Asker {
    const inner = t.surface.asker orelse return null;
    // M3c R11: the wrapper takes typed answers only if the asker it wraps does.
    return if (active(t)) .{ .ctx = t, .askFn = askNotified, .free_text = inner.free_text } else inner;
}

fn askNotified(ctx_: *anyopaque, question: []const u8, options: []const []const u8) anyerror![]const u8 {
    const t: *Turn = @ptrCast(@alignCast(ctx_));
    var n: Notice = undefined;
    notify(t, &n, firstLine(question));
    defer n.end(t.io);
    return t.surface.asker.?.ask(question, options);
}

/// What PreToolUse said about a call (R18). Strings in the allocator given to `preToolUse`.
pub const Pre = struct {
    /// The text of its denied result.
    deny: ?[]const u8 = null,
    /// A hook asks; the source of the first one, for `Why.hook`.
    ask_source: ?[]const u8 = null,
    /// A user hook allows it, and nothing stronger came: a one-time approval. A project
    /// hook's allow is no opinion (`verdict.combine`), so it never sets this.
    user_allows: bool = false,
};

/// R18: before the call is judged. Never fails: out of memory denies the call with the gate's
/// text; a cancel sets `Turn.cancel`, which the loop looks at next. `a` must outlive the call's
/// result (the slot's arena).
pub fn preToolUse(t: *Turn, a: std.mem.Allocator, call: chat.ToolCall) Pre {
    if (!active(t)) return .{};
    return pre(t, a, call) catch |e| switch (e) {
        error.OutOfMemory => .{ .deny = gate.out_of_memory_text },
        error.Canceled => {
            t.cancel.store(true, .release);
            return .{};
        },
    };
}

fn pre(t: *Turn, a: std.mem.Allocator, call: chat.ToolCall) error{ Canceled, OutOfMemory }!Pre {
    const out = try fire(t, a, .{ .pre_tool_use = .{ .cx_name = call.name, .args_json = call.args_json, .id = call.id } }, call.name);
    if (out.stop) |r| try stopTurn(t, a, r);
    if (out.updated_input) saidUpdatedInput(t);
    switch (out.decision) {
        .deny, .block => {
            const why = try redacted(t, a, if (out.reason.len > 0) out.reason else "blocked by hook");
            return .{ .deny = try std.fmt.allocPrint(a, "denied by hook: {s}", .{why}) };
        },
        .ask => return .{ .ask_source = try a.dupe(u8, out.ask_source) },
        .allow => return .{ .user_allows = out.user_allows },
        .none => return .{},
    }
}

/// Once a session (once a turn without a conversation).
fn saidUpdatedInput(t: *Turn) void {
    if (t.hook_session) |s| {
        if (s.said_updated_input) return;
        s.said_updated_input = true;
    }
    warnEvent(t, .PreToolUse, "updatedInput is ignored");
}

/// R19: after a call ran, before its result is stored: what PostToolUse hooks say is
/// appended to the result the model gets. The tool's effect stays. `a` must live until the
/// result is copied into the history. Out of memory is a failed hook: a dim line, and the
/// result as the tool gave it.
pub fn postToolUse(t: *Turn, a: std.mem.Allocator, call: chat.ToolCall, result: *chat.ToolResult) error{Canceled}!void {
    if (!active(t)) return;
    post(t, a, call, result) catch |e| switch (e) {
        error.Canceled => return error.Canceled,
        error.OutOfMemory => warnEvent(t, .PostToolUse, "out of memory"),
    };
}

fn post(t: *Turn, a: std.mem.Allocator, call: chat.ToolCall, result: *chat.ToolResult) error{ Canceled, OutOfMemory }!void {
    const out = try fireOrNote(t, a, .{ .post_tool_use = .{
        .tool = .{ .cx_name = call.name, .args_json = call.args_json, .id = call.id },
        .content = result.content,
        .ok = result.status == .ok,
    } }, call.name);
    if (out.stop) |r| try stopTurn(t, a, r);
    // `verdict` already puts a block's reason into `context`, before any `additionalContext` (Task 4).
    if (out.context.len == 0) return;
    const wrapped = try added(t, a, .PostToolUse, out.context);
    // Set last: out of memory before it leaves the result whole.
    result.content = try std.mem.concat(a, u8, &.{ result.content, "\n\n", wrapped });
}
