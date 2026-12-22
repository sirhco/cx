//! One user turn: model steps until the model stops calling tools, the step cap, a
//! failure, or cancellation. Each step streams one model response through the gateway,
//! persists it, then runs its tool calls through the permission gate:
//! - consecutive read/meta calls run concurrently in an `std.Io.Group`, each with its own
//!   arena; any other call first waits for that group and runs alone, and so does a question;
//! - results are persisted in call order, one per call of the assistant message just
//!   written, so the session log always replays (see `session.replay.load`);
//! - tools run only after `gw.run` returned `.completed`, so a gateway retry never
//!   re-runs a tool (R14);
//! - calls of a reply that was cut off (output limit, content filter) do not run, as their
//!   arguments may be incomplete; `max_cut_off_replies` such replies in a row end the turn;
//! - every task in the group has ended before `runBatch` returns, on every path,
//!   because tools use the session, which the caller closes afterwards.
//!
//! Bounds: each step handles at most `max_calls_per_step` calls (the rest get a failed
//! result without running), and every tool result is capped by the registry. The
//! history grows by one turn's messages per turn and is bounded by the session log cap
//! (`session.max_log_bytes`) and by compaction (`compact.zig`): before a step whose estimate
//! reaches the limit, and once when the provider answers `context_overflow`; at most
//! `compact.max_per_turn` times per turn.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const config = @import("../config/config.zig");
const gateway = @import("../gateway/gateway.zig");
const tools = @import("../tools/tools.zig");
const session = @import("../session/session.zig");
const permissions = @import("../permissions/permissions.zig");
const skills = @import("../skills/skills.zig");
const prompt = @import("prompt.zig");
const gate = @import("gate.zig");
const surface = @import("surface.zig");
const compact = @import("compact.zig");
const hooks = @import("../hooks/hooks.zig");
const hooks_glue = @import("hooks_glue.zig");
const chat = shared.chat;

pub const final_step_note = "This is the final step: tools are disabled. Summarize what you did and what remains.";
pub const cancelled_text = "cancelled before start";
pub const final_step_text = "denied by policy: tools are disabled on the final step (step limit reached), so this call did not run";
/// Most tool calls run per step; later calls get `too_many_calls_text`.
pub const max_calls_per_step = 128;
pub const too_many_calls_text = "not run: more than 128 tool calls in one step; make fewer calls at once";
/// After this many replies in a row that were cut off while calling tools, the turn fails.
pub const max_cut_off_replies = 3;

/// M3b R19, R26: what a child's turn knows of its parent.
pub const Child = struct {
    parent_session_id: []const u8,
    agent: []const u8,
};

pub const Turn = struct {
    /// Must be thread-safe: concurrent read/meta tools and their per-call arenas
    /// allocate from it on several tasks at once (`std.process.Init.gpa` is).
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    cfg: *const config.Config,
    gw: *gateway.Gateway,
    registry: *const tools.Registry,
    session: *session.Session,
    /// Owned by the caller; messages and their strings live in `history_arena`.
    history: *std.ArrayList(chat.Message),
    history_arena: std.mem.Allocator,
    surface: surface.Surface,
    cancel: *std.atomic.Value(bool),
    model_ref: []const u8,
    root: []const u8,
    cwd: []const u8,
    /// Run what would ask, but for dangerous calls (`--yes`).
    yes: bool,
    permissions: *permissions.State,
    tool_state: *tools.State,
    /// `tools.Context.net`, for `web_fetch`.
    net: *shared.net.Client,
    /// What the estimate of context use starts from (compaction R1); the conversation's.
    gauge: *chat.Gauge,
    /// The conversation's skills (M2c R28); null: none.
    skills: ?*const skills.Set = null,
    /// The conversation's MCP set (M3a R13); `registry` is its registry. Null: none.
    mcp: ?*const tools.McpSet = null,
    /// The process's hooks; null: none run.
    hooks: ?*hooks.Hooks = null,
    /// The conversation's: whether SessionStart fired, and its context that waits for a message.
    hook_session: ?*hooks.Session = null,
    /// What hooks did in this turn.
    hook_turn: hooks_glue.TurnState = .{},
    /// What the turn's agent offers (M3b R6); null: every tool.
    offered: ?*const tools.Offered = null,
    /// The turn's agent's rules (M3b R7).
    agent_rules: []const permissions.decide.AgentRules = &.{},
    /// The turn's agent's prompt (M3b R8); null: none.
    agent_prompt: ?prompt.AgentPrompt = null,
    /// The step cap, `min(steps, max_steps)` (M3b R1); null: `cfg.max_steps`.
    max_steps: ?u32 = null,
    /// Starts this turn's `task` calls (M3b R14); null: `task` is an ordinary tool, which fails.
    spawner: ?tools.Spawner = null,
    /// The language servers (M4a R26), copied into each tool context and into a child's turn.
    diagnoser: ?tools.Diagnoser = null,
    /// Set on a child's turn (M3b R19, R26).
    child: ?Child = null,
    /// A worktree child's project (M3b R32): its permission decisions and prompt use these in
    /// place of `permissions.places`. Null: those.
    places: ?permissions.patterns.Places = null,
};

pub const TurnResult = struct {
    /// `blocked`: a UserPromptSubmit hook blocked the message; nothing was logged (M2c R17).
    pub const Status = enum { done, cancelled, failed, denied_noninteractive, blocked };
    status: Status,
    steps: u32,
    usage: chat.Usage,
    /// Compactions in this turn (R4).
    compactions: u32 = 0,
    /// M3b R19: the last step still called tools (a child reports `step limit`).
    capped: bool = false,
};

/// Runs one user turn. Writes `turn_start`, the messages, and `turn_end` to the session.
/// Returns an error only for session I/O, allocation, or a surface callback error.
///
/// A cancel of the task that runs the turn (`std.Io` cancellation) ends the turn the way
/// `Turn.cancel` does. `std.Io` reports such a cancel once, at whatever wait comes next, so
/// it is blocked here except at the places that turn it into `Turn.cancel`: `unblocked`
/// calls, `drain`, `pollCancel`, `Registry.execute` around a tool, and `tools.preview`.
/// Session writes are never interrupted.
/// Hooks: see `runTurnShown`.
pub fn runTurn(t: *Turn, user_text: []const u8) !TurnResult {
    return runTurnShown(t, user_text, null);
}

/// `runTurn` for a message whose `text` is not what the user typed (`/<skill> text`, M2c R30):
/// `shown` is. Hooks fire first (R16, R17): SessionStart at a session's first turn, then
/// UserPromptSubmit, whose block ends the turn as `.blocked` with nothing logged.
pub fn runTurnShown(t: *Turn, user_text: []const u8, shown: ?[]const u8) !TurnResult {
    const was = t.io.swapCancelProtection(.blocked);
    defer _ = t.io.swapCancelProtection(was);
    const ha = t.history_arena;
    t.hook_turn = .{};
    var result: TurnResult = .{ .status = .done, .steps = 0, .usage = .{} };
    var turn_arena = std.heap.ArenaAllocator.init(t.gpa);
    defer turn_arena.deinit();
    const ta = turn_arena.allocator();
    const user = try hooks_glue.userMessage(t, ta, user_text, shown) orelse {
        result.status = .blocked;
        return result;
    };
    try t.history.append(ha, user);
    t.gauge.added(user);
    try t.session.append(.{ .turn_start = .{ .model = t.model_ref } });
    try t.session.append(.{ .message = user });

    var left_out: prompt.LeftOut = .{};
    const built = try prompt.build(ta, t.io, t.env, t.cfg, &.{ .user_rules = t.permissions.user_rules, .project_rules = t.permissions.project_rules, .agent_rules = t.agent_rules, .places = t.places orelse t.permissions.places }, &t.tool_state.mounts, t.root, t.cwd, std.Io.Timestamp.now(t.io, .real).toMilliseconds(), &left_out);
    // R28: the conversation's skills, every turn.
    // M3a R27: the servers' instructions after the skills. M3b R8: the agent's prompt last.
    const base_prompt = try prompt.withAgent(ta, try prompt.withMcp(ta, try prompt.withSkills(ta, built, t.skills), t.mcp), t.agent_prompt);
    if (try left_out.text(ta, t.root)) |text| if (t.tool_state.isNew(text)) t.surface.onNotice(text);
    var cut_off_replies: u32 = 0;
    var step: u32 = 1;
    const cap = t.max_steps orelse t.cfg.max_steps;
    while (step <= cap) : (step += 1) {
        result.steps = step;
        if (try runStep(t, &result, base_prompt, step == cap, &cut_off_replies) == .stop) break;
        if (pollCancel(t)) break;
    }
    if (pollCancel(t) and result.status == .done) result.status = .cancelled;
    // M3b R23: a child's question had nobody to answer it (a cancelled or failed turn stays so).
    if (result.status == .done) if (t.spawner) |s| if (s.nobodyAnswered()) {
        result.status = .denied_noninteractive;
    };
    try t.session.append(.{ .turn_end = .{ .status = @tagName(result.status) } });
    try t.session.sync();
    return result;
}

/// Turns a pending cancel of this task into `Turn.cancel`. Returns whether the turn is cancelled.
fn pollCancel(t: *Turn) bool {
    const was = t.io.swapCancelProtection(.unblocked);
    defer _ = t.io.swapCancelProtection(was);
    t.io.checkCancel() catch t.cancel.store(true, .release);
    return t.cancel.load(.acquire);
}

const Next = enum { next, stop };

fn runStep(t: *Turn, result: *TurnResult, base_prompt: []const u8, final: bool, cut_off_replies: *u32) !Next {
    const ha = t.history_arena;
    var arena = std.heap.ArenaAllocator.init(t.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const specs: []const chat.ToolSpec = if (final) &.{} else try toolSpecs(t, a);
    const system = if (final) try std.mem.concat(a, u8, &.{ base_prompt, "\n\n", final_step_note }) else base_prompt;

    t.gauge.system_bytes = system.len;
    // R1: before the request, when the estimate reaches the limit.
    if (compact.due(t) and try compact.run(t, result, .auto, "") == .stop) return .stop;

    var acc = gateway.Accumulator.init(t.gpa);
    defer acc.deinit();
    var tee: Tee = .{ .acc = &acc, .surface = t.surface };
    var overflowed = false;
    const out = while (true) {
        const req: gateway.Request = .{ .model = t.model_ref, .system = system, .messages = t.history.items, .tools = specs };
        const ran = ran: {
            const was = t.io.swapCancelProtection(.unblocked);
            defer _ = t.io.swapCancelProtection(was);
            break :ran t.gw.run(req, t.model_ref, tee.sink(), t.cancel);
        };
        const got = ran catch |err| got: {
            if (tee.surface_err) |e| if (e != error.Canceled) return e;
            const kind = runErrorKind(err, t.model_ref) orelse switch (err) {
                // The task itself was cancelled: end the turn like a user's cancel.
                error.Canceled => {
                    t.cancel.store(true, .release);
                    break :got .cancelled;
                },
                else => return err,
            };
            var buf: [512]u8 = undefined;
            try t.surface.onEvent(.{ .failure = .{ .kind = kind, .message = runErrorMessage(&buf, err, t.model_ref) } });
            result.status = .failed;
            return .stop;
        };
        if (got != .failed or !tee.held) break got;
        // R3: the overflow was held back. Compact once and send the step again.
        if (overflowed) {
            try compact.fail(t, result, try a.print(compact.too_long_fmt, .{t.model_ref}));
            break got; // the attempt's usage is logged below
        }
        switch (try compact.run(t, result, .overflow, "")) {
            .stop => {
                if (!std.meta.eql(acc.usage, chat.Usage{})) try logUsage(t, result, &tee, false);
                return .stop;
            },
            .nothing => {
                try t.surface.onEvent(.{ .failure = acc.failure.? });
                break got;
            },
            .go => {},
        }
        overflowed = true;
        if (!std.meta.eql(acc.usage, chat.Usage{})) try logUsage(t, result, &tee, false);
        acc.deinit();
        acc = gateway.Accumulator.init(t.gpa);
        tee = .{ .acc = &acc, .surface = t.surface };
        // What streamed before the overflow goes, as before a gateway retry: the surface
        // clears the partial reply on `retry`.
        try t.surface.onEvent(.{ .retry = .{ .attempt = 1, .delay_ms = 0, .reason = "compacted; sending again" } });
    };
    if (out != .completed and !std.meta.eql(acc.usage, chat.Usage{})) try logUsage(t, result, &tee, false);
    switch (out) {
        .cancelled => {
            // Partial text only: a partial tool call must never reach the log.
            const partial = try acc.message();
            if (!chat.isBlank(partial.text)) try persist(t, .{ .role = .assistant, .text = try ha.dupe(u8, partial.text) });
            try t.session.sync();
            result.status = .cancelled;
            return .stop;
        },
        .failed => {
            result.status = .failed;
            return .stop;
        },
        .completed => {},
    }

    const finish = acc.finish orelse .stop;
    const cut_off = finish.cutOff();
    var reply = try acc.message();
    if (cut_off != null) reply.tool_calls = try withWholeArgs(a, reply.tool_calls);
    const msg = try dupeMessage(ha, reply);
    // A response with no text and no tool calls (only a stop reason) carries nothing a
    // provider accepts back; persisting it would make every later request fail. Replay
    // does not need it: the next user message simply follows the previous one.
    if (chat.sendable(msg) or msg.reasoning.len > 0) try persist(t, msg);
    try logUsage(t, result, &tee, true);
    try t.session.sync();
    if (msg.tool_calls.len == 0) {
        // Incomplete text is kept; the surface knows from the finish event.
        if (chat.isBlank(msg.text) and (cut_off != null or finish == .other))
            try failTurn(t, result, try a.print("the model sent no answer: {s}", .{cut_off orelse "it stopped for a reason cx does not know"}));
        // R21: a Stop hook may keep the turn going with its feedback.
        if (result.status == .done and try hooks_glue.stopContinues(t, a, final)) return .next;
        return .stop;
    }

    const results = if (cut_off) |why| cut: {
        // C1 R28: the step cap came while the model still calls tools, also in a reply cut off.
        if (final) result.capped = true;
        break :cut try fixedResults(t, msg.tool_calls, .failed, try ha.print("not run: the reply was cut off before its end ({s}), so this call may be incomplete; call again, with less in one reply", .{why}));
    } else if (final) final: {
        // M3b R19: the step cap came while the model still calls tools.
        result.capped = true;
        break :final try fixedResults(t, msg.tool_calls, .denied, final_step_text);
    } else try runBatch(t, msg.tool_calls, result);
    // Persist the whole batch before reporting it, so a failing surface cannot leave
    // calls without results.
    for (results) |r| try persist(t, .{ .role = .tool, .tool_result = r });
    try t.session.sync();
    for (results) |r| try t.surface.onToolResult(r);
    if (t.cancel.load(.acquire)) {
        result.status = .cancelled;
        return .stop;
    }
    // M2c R15: a hook said `continue: false`; the step's results are stored.
    if (t.hook_turn.end) return .stop;
    cut_off_replies.* = if (cut_off == null) 0 else cut_off_replies.* + 1;
    if (cut_off) |why| if (cut_off_replies.* >= max_cut_off_replies) {
        try failTurn(t, result, try a.print("{d} replies in a row were cut off while calling tools; the last one: {s}", .{ cut_off_replies.*, why }));
        return .stop;
    };
    return if (final) .stop else .next;
}

/// The tools offered: `skill` only when the conversation has a skill (M2c R29), `task` only when
/// the turn can start an agent (M3b R14), and only what the turn's agent offers (M3b R6).
fn toolSpecs(t: *const Turn, a: std.mem.Allocator) ![]const chat.ToolSpec {
    const all = try t.registry.specs(a);
    const with_skills = if (t.skills) |s| s.skills.len > 0 else false;
    const with_task = offersTask(t);
    if (with_skills and with_task and t.offered == null) return all;
    var out: std.ArrayList(chat.ToolSpec) = try .initCapacity(a, all.len);
    for (all) |s| {
        if (!with_skills and std.mem.eql(u8, s.name, "skill")) continue;
        if (!with_task and std.mem.eql(u8, s.name, "task")) continue;
        if (!tools.offered.offers(t.offered, t.mcp, s.name)) continue;
        out.appendAssumeCapacity(s);
    }
    return out.items;
}

/// M3b R14: the turn has a spawner with an agent to start.
fn offersTask(t: *const Turn) bool {
    const s = t.spawner orelse return false;
    return s.startable.len > 0;
}

/// M3b R6: the failed result's text for a call of a tool the turn's agent does not offer (for
/// a `toolbox` call, also of the tool it names); null when it is offered.
fn notOffered(t: *Turn, slot: *Slot, call: chat.ToolCall) ?[]const u8 {
    const o = t.offered orelse return null;
    const name = if (!tools.offered.offers(o, t.mcp, call.name))
        call.name
    else if (!std.mem.eql(u8, slot.hooked.name, call.name) and !o.allows(slot.hooked.name))
        slot.hooked.name
    else
        return null;
    return tools.offered.notAvailable(slot.arena.allocator(), name, o.agent) catch gate.out_of_memory_text;
}

/// Records what a step used, its retried attempts included.
pub fn logUsage(t: *Turn, result: *TurnResult, tee: *const Tee, completed: bool) !void {
    const u = tee.acc.usage;
    try t.session.append(.{ .usage = .of(u, null) });
    addUsage(&result.usage, u);
    // A step that was cut off does not say how full the context is.
    const context_tokens = if (completed) (u.input_tokens +| u.output_tokens) -| tee.retried_tokens else 0;
    if (context_tokens > 0) t.gauge.report(context_tokens);
    t.surface.onUsage(u, context_tokens);
}

/// Ends the turn as failed over a reply that completed but is of no use.
fn failTurn(t: *Turn, result: *TurnResult, message: []const u8) !void {
    try t.surface.onEvent(.{ .failure = .{ .kind = .stream_malformed, .message = message } });
    result.status = .failed;
}

/// `calls`, with arguments that were cut off as `{}`: servers that parse the arguments in a
/// history would refuse every later request.
fn withWholeArgs(a: std.mem.Allocator, calls: []const chat.ToolCall) ![]const chat.ToolCall {
    const out = try a.dupe(chat.ToolCall, calls);
    for (out) |*c| if (!try gateway.protocols.rawjson.isObject(a, c.args_json)) {
        c.args_json = "{}";
    };
    return out;
}

const Slot = struct {
    /// For the result.
    arena: std.heap.ArenaAllocator,
    /// For `judged`, which can be megabytes: freed when the call has its result.
    facts: std.heap.ArenaAllocator,
    result: chat.ToolResult = undefined,
    /// LA R1: what the tool gave the terminal, in `arena`; never in the history or the session.
    shown: tools.Shown = .{},
    /// Set when a call that runs in the group has ended.
    ended: std.Io.Event = .unset,
    in_group: bool = false,
    /// The tool ran (M2c R19: PostToolUse fires for it).
    ran: bool = false,
    /// In `facts`. Null for a tool that cx does not know, and when `facts` is freed.
    judged: ?gate.Judged = null,
    /// The call as hooks and the question see it: for a `toolbox` call, the tool it names (M3a
    /// R25); else the call. Set before PreToolUse; in `arena`.
    hooked: chat.ToolCall,

    fn freeFacts(s: *Slot) void {
        s.judged = null;
        _ = s.facts.reset(.free_all);
    }
};

/// Decides and runs `calls`, returning one result per call in call order, allocated in
/// the history arena.
pub fn runBatch(t: *Turn, calls: []const chat.ToolCall, result: *TurnResult) ![]chat.ToolResult {
    // C1 R27: a `task` call id is a duplicate only among the calls of this reply.
    if (t.spawner) |s| s.beginReply();
    var batch_arena = std.heap.ArenaAllocator.init(t.gpa);
    defer batch_arena.deinit();
    const slots = try batch_arena.allocator().alloc(Slot, calls.len);
    for (slots, calls) |*s, call| s.* = .{ .arena = .init(t.gpa), .facts = .init(t.gpa), .hooked = call };
    // Runs after the group is drained below (defers run in reverse).
    defer for (slots) |*s| {
        s.arena.deinit();
        s.facts.deinit();
    };

    var group: std.Io.Group = .init;
    // Every exit, error paths included, waits for running tools: they use the session
    // and the slot arenas. A no-op after a successful `await`.
    defer group.cancel(t.io);
    // Runs first: an error return stops the calls still running as a cancel does, flag first,
    // so a child waiting to ask records a cancel and not a denial (M3b R25).
    errdefer for (slots) |s| {
        if (s.in_group) t.cancel.store(true, .release);
    };
    // M3b R22: what runs in `group`. A group of tasks never runs alongside other calls.
    var kind: enum { none, reads, tasks } = .none;

    for (calls, slots, 0..) |call, *slot, i| {
        if (i >= max_calls_per_step) {
            settle(t, call, slot, .failed, too_many_calls_text);
            continue;
        }
        if (t.cancel.load(.acquire)) {
            settle(t, call, slot, .cancelled, cancelled_text);
            continue;
        }
        // Unknown tool: the registry produces the failed result.
        const tool = t.registry.find(call.name) orelse {
            runOne(t, call, slot);
            continue;
        };
        const alone = !concurrentSafe(tool);
        const is_task = t.spawner != null and std.mem.eql(u8, tool.name, "task");
        // Also before the question: what it shows may depend on those reads. M3b R22: tasks wait
        // for the reads before them, and every other call waits for the tasks before it.
        if (alone or (is_task and kind == .reads) or (!is_task and kind == .tasks)) {
            drain(t, &group, slots[0..i]);
            kind = .none;
        }
        // M3a R25: a `toolbox` call is hooked and asked about as the tool it names. The decision
        // takes the call and the listed tool as they are: `targets.collect` finds the named tool.
        slot.hooked = hookedCall(t, slot, call);
        // M3b R6: before hooks and the decision.
        if (notOffered(t, slot, call)) |text| {
            settle(t, call, slot, .failed, text);
            continue;
        }
        // M2c R18: before the decision, which takes what the hooks say.
        const pre = if (t.cancel.load(.acquire)) hooks_glue.Pre{} else hooks_glue.preToolUse(t, slot.arena.allocator(), slot.hooked);
        if (t.cancel.load(.acquire)) {
            settle(t, call, slot, .cancelled, cancelled_text);
            continue;
        }
        if (pre.deny) |text| {
            settle(t, call, slot, .denied, text);
            continue;
        }
        const judged = if (t.cancel.load(.acquire)) null else judge(t, tool, call, slot, pre);
        if (judged != null and judged.?.verdict.decision == .ask and !t.yes) {
            drain(t, &group, slots[0..i]);
            kind = .none;
        }
        const denied = if (t.cancel.load(.acquire)) null else if (judged) |*j| ask(t, slot.hooked, slot, j, result) else gate.out_of_memory_text;
        // First, because a cancelled permission prompt answers `deny`.
        if (t.cancel.load(.acquire)) {
            settle(t, call, slot, .cancelled, cancelled_text);
            continue;
        }
        if (denied) |text| {
            settle(t, call, slot, .denied, text);
            continue;
        }
        // M3b R15, R18, R22: on this task, in call order, once it may run: its checks, its child
        // session and its ticket. A refused task never starts (R34: the turn goes on).
        if (is_task) {
            const refused = t.spawner.?.prepare(slot.arena.allocator(), call) catch @as(?[]const u8, gate.out_of_memory_text);
            if (refused) |text| {
                settle(t, call, slot, .failed, text);
                continue;
            }
        }
        // M3a R25: a `toolbox` call's card names the tool it calls.
        try t.surface.onToolStart(slot.hooked);
        slot.judged = judged;
        slot.ran = true;
        if (alone) {
            runOne(t, call, slot);
            continue;
        }
        slot.in_group = true;
        kind = if (is_task) .tasks else .reads;
        group.concurrent(t.io, runInGroup, .{ t, call, slot }) catch runInGroup(t, call, slot);
    }
    drain(t, &group, slots);
    // M2c R19: one after the other on this task, before the results are stored. A cancel
    // stays pending and sets `Turn.cancel`: every call still gets its result stored.
    for (slots) |*s| if (s.ran and s.result.status != .cancelled and !t.cancel.load(.acquire))
        hooks_glue.postToolUse(t, batch_arena.allocator(), s.hooked, &s.result) catch keepCanceled(t);

    const out = try t.history_arena.alloc(chat.ToolResult, calls.len);
    for (slots, out) |s, *r| r.* = try dupeResult(t.history_arena, s.result);
    return out;
}

/// Waits for the group's calls. A cancel of this task meanwhile first sets `Turn.cancel`,
/// which the tools poll, and then cancels the group; `Group.await` would cancel it without
/// setting the flag.
fn drain(t: *Turn, group: *std.Io.Group, slots: []Slot) void {
    const was = t.io.swapCancelProtection(.unblocked);
    defer _ = t.io.swapCancelProtection(was);
    for (slots) |*s| {
        if (!s.in_group) continue;
        s.ended.wait(t.io) catch {
            t.cancel.store(true, .release);
            group.cancel(t.io); // returns when every call has ended
        };
        s.in_group = false;
    }
    _ = t.io.swapCancelProtection(.blocked);
    group.await(t.io) catch unreachable; // blocked
}

/// `runOne` for a call in the group. Blocks the cancel of its task except while the tool runs
/// (`Registry.execute`): any wait uses it up, even the lock that the debug allocator takes to
/// record a stack trace, and the tool would then not hear of it.
fn runInGroup(t: *Turn, call: chat.ToolCall, slot: *Slot) void {
    const was = t.io.swapCancelProtection(.blocked);
    defer _ = t.io.swapCancelProtection(was);
    runOne(t, call, slot);
    slot.ended.set(t.io);
}

/// Gives a call that does not run its result. `text`: not in `Slot.facts`.
fn settle(t: *Turn, call: chat.ToolCall, slot: *Slot, status: chat.ToolStatus, text: []const u8) void {
    slot.freeFacts();
    slot.result = fixed(call, status, text);
    t.surface.onToolFinish(call, slot.result, 0, .{});
}

/// Read and bookkeeping tools may overlap. `question` talks to the user, so it runs alone.
fn concurrentSafe(tool: tools.Tool) bool {
    return (tool.effect == .read or tool.effect == .meta) and !std.mem.eql(u8, tool.name, "question");
}

/// M3a R25: for a `toolbox` call, the call of the tool it names; else `call`. Out of memory, it
/// is `call`: the decision then fails the same way and denies it.
fn hookedCall(t: *Turn, slot: *Slot, call: chat.ToolCall) chat.ToolCall {
    const set = t.mcp orelse return call;
    const real = tools.mcp_tools.realCall(set, slot.arena.allocator(), call) catch return call;
    return if (real) |r| r.call else call;
}

/// Null when memory ran out. A cancel of the task meanwhile sets `Turn.cancel`, which the caller
/// looks at first, and stays pending, so that `drain` cancels the calls that still run. `pre`:
/// what PreToolUse hooks said (M2c R18); its strings live in the slot's arena.
fn judge(t: *Turn, tool: tools.Tool, call: chat.ToolCall, slot: *Slot, pre: hooks_glue.Pre) ?gate.Judged {
    const was = t.io.swapCancelProtection(.unblocked);
    defer _ = t.io.swapCancelProtection(was);
    var ctx = context(t, slot.facts.allocator());
    const j = gate.judge(t.permissions, &ctx, tool, call, .{
        .skill_roots = if (t.skills) |s| s.dirs else &.{},
        .hook_allows = pre.user_allows,
        .hook_asks = pre.ask_source,
        .agent_rules = t.agent_rules,
        .places = t.places,
    }) catch |e| {
        if (e == error.Canceled) keepCanceled(t);
        return null;
    };
    // Deciding can take seconds without a wait that notices a cancel.
    t.io.checkCancel() catch keepCanceled(t);
    return j;
}

fn keepCanceled(t: *Turn) void {
    t.cancel.store(true, .release);
    t.io.recancel();
}

/// Null when the call may run, or when `Turn.cancel` is set; otherwise the text of its denied
/// result, in the arena of the slot or static.
fn ask(t: *Turn, call: chat.ToolCall, slot: *Slot, j: *const gate.Judged, result: *TurnResult) ?[]const u8 {
    // Previews hold whole files, and an offer the whole command: freed when the question is answered.
    var arena = std.heap.ArenaAllocator.init(t.gpa);
    defer arena.deinit();
    var ctx = context(t, arena.allocator());
    j.apply(&ctx);
    const preview = if (j.verdict.decision == .ask and !t.yes and t.surface.wants_previews) tools.preview(&ctx, call) else null;
    if (ctx.task_canceled) {
        t.cancel.store(true, .release);
        return null; // the caller looks at the flag first
    }
    // R23: Notification hooks start before the question is shown, and end with its answer.
    // Permission questions go through `askPermission`; `asker` is the `question` tool's. A
    // surface that is not interactive (`cx ask`) answers at once, and nobody waits.
    const asks = j.verdict.decision == .ask and !t.yes and t.surface.interactive and !(j.facts.without == .refused and t.surface.asker != null);
    var notice: hooks_glue.Notice = undefined;
    if (asks) hooks_glue.notify(t, &notice, std.fmt.allocPrint(arena.allocator(), "cx needs your permission to use {s}", .{call.name}) catch call.name);
    defer if (asks) notice.end(t.io);
    const answer = answer: {
        const was = t.io.swapCancelProtection(.unblocked);
        defer _ = t.io.swapCancelProtection(was);
        break :answer gate.settle(arena.allocator(), t.permissions, t.surface, t.yes, j, call, preview, t.cancel) catch |e| {
            if (e == error.OutOfMemory) return gate.out_of_memory_text;
            t.cancel.store(true, .release);
            return null;
        };
    };
    switch (answer) {
        .run => return null,
        .denied => |text| return slot.arena.allocator().dupe(u8, text) catch gate.out_of_memory_text,
        .nobody => |text| {
            result.status = .denied_noninteractive;
            // An agent's text (M3b R7) lives in `arena`, which ends here.
            return slot.arena.allocator().dupe(u8, text) catch gate.out_of_memory_text;
        },
    }
}

/// Runs one call into `slot`. Never fails: the registry turns every error into a result.
fn runOne(t: *Turn, call: chat.ToolCall, slot: *Slot) void {
    var ctx = context(t, slot.arena.allocator());
    if (slot.judged) |*j| j.apply(&ctx);
    const start = nowMs(t.io);
    const ran = t.registry.executeShown(&ctx, call);
    slot.result = ran.result;
    slot.shown = ran.shown;
    // M3b R22: a prepared task that the registry refused before `run` gives back its ticket here.
    if (t.spawner) |s| if (std.mem.eql(u8, call.name, "task")) s.finished(call.id);
    // `ctx` points into them, the result does not.
    slot.freeFacts();
    if (ctx.task_canceled) t.cancel.store(true, .release);
    t.surface.onToolFinish(call, slot.result, @intCast(@max(0, nowMs(t.io) - start)), slot.shown);
}

pub fn context(t: *Turn, arena: std.mem.Allocator) tools.Context {
    return .{
        .gpa = t.gpa,
        .io = t.io,
        .arena = arena,
        .env = t.env,
        .root = t.root,
        .cfg = t.cfg,
        .session = t.session,
        .reads = &t.tool_state.reads,
        .todos = &t.tool_state.todos,
        .cancel = t.cancel,
        .net = t.net,
        .shells = &t.tool_state.shells,
        .fetches = &t.tool_state.fetches,
        .mounts = &t.tool_state.mounts,
        .asker = hooks_glue.asker(t),
        .skills = t.skills,
        .mcp = t.mcp,
        .offered = t.offered,
        .spawner = t.spawner,
        .diagnoser = t.diagnoser,
    };
}

pub fn nowMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

fn fixed(call: chat.ToolCall, status: chat.ToolStatus, text: []const u8) chat.ToolResult {
    return .{ .call_id = call.id, .name = call.name, .content = text, .status = status };
}

fn fixedResults(t: *Turn, calls: []const chat.ToolCall, status: chat.ToolStatus, text: []const u8) ![]chat.ToolResult {
    const out = try t.history_arena.alloc(chat.ToolResult, calls.len);
    for (calls, out) |c, *r| {
        r.* = fixed(c, status, text);
        t.surface.onToolFinish(c, r.*, 0, .{});
    }
    return out;
}

/// How an error from `Gateway.run` is reported, or null for the two that are not a failed
/// request: cancellation and running out of memory.
pub fn runErrorKind(err: anyerror, model_ref: []const u8) ?gateway.event.ErrorKind {
    return switch (err) {
        error.Canceled, error.OutOfMemory => null,
        error.InvalidModelRef,
        error.UnknownProvider,
        error.MissingProject,
        error.InvalidProject,
        error.InvalidLocation,
        error.InvalidModelId,
        error.InvalidBaseUrl,
        error.NoFakeScript,
        error.FakeScriptExhausted,
        => .config,
        // Whatever else the fake provider reports is about its script file.
        else => if (std.mem.startsWith(u8, model_ref, "fake/")) .config else .internal,
    };
}

/// User-facing text for an error `gw.run` returned instead of an outcome.
pub fn runErrorMessage(buf: []u8, err: anyerror, model_ref: []const u8) []const u8 {
    var ref_buf: [96]u8 = undefined;
    var provider_buf: [64]u8 = undefined;
    const ref = printable(&ref_buf, model_ref);
    const provider = if (gateway.models.splitRef(model_ref)) |r| printable(&provider_buf, r.provider) else |_| "";
    const msg: anyerror![]const u8 = switch (err) {
        error.InvalidModelRef => std.fmt.bufPrint(buf, "invalid model \"{s}\": use provider/model, for example anthropic/claude-sonnet-5-5", .{ref}),
        error.UnknownProvider => std.fmt.bufPrint(buf, "unknown provider \"{s}\": add provider.{s}.baseURL to ~/.cx/config.jsonc, or use a built-in provider", .{ provider, provider }),
        error.MissingProject => "google-cloud needs a project: set provider.google-cloud.project in ~/.cx/config.jsonc or GOOGLE_CLOUD_PROJECT",
        error.InvalidProject => "the google-cloud project is not a valid project id",
        error.InvalidLocation => "provider.google-cloud.location is not a valid location name",
        error.InvalidModelId => std.fmt.bufPrint(buf, "\"{s}\" is not a valid model id for this provider", .{ref}),
        error.InvalidBaseUrl => std.fmt.bufPrint(buf, "provider.{s}.baseURL must start with https:// or http://", .{provider}),
        error.NoFakeScript => "the fake provider needs CX_FAKE_SCRIPT to name a script file",
        error.FakeScriptExhausted => "the fake provider script has no steps left",
        else => if (std.mem.eql(u8, provider, "fake"))
            "the fake provider could not read or parse its script (CX_FAKE_SCRIPT)"
        else
            std.fmt.bufPrint(buf, "cx could not run the request to the model ({t})", .{err}),
    };
    return msg catch "the model request failed";
}

/// `s` with control bytes as '?', cut to fit `buf`.
fn printable(buf: []u8, s: []const u8) []const u8 {
    const n = @min(s.len, buf.len);
    for (s[0..n], buf[0..n]) |c, *o| o.* = if (c < 0x20 or c == 0x7f) '?' else c;
    return buf[0..n];
}

pub fn persist(t: *Turn, msg: chat.Message) !void {
    try t.history.append(t.history_arena, msg);
    t.gauge.added(msg);
    try t.session.append(.{ .message = msg });
}

fn dupeMessage(a: std.mem.Allocator, m: chat.Message) !chat.Message {
    const calls = try a.alloc(chat.ToolCall, m.tool_calls.len);
    for (m.tool_calls, calls) |c, *o| o.* = .{
        .id = try a.dupe(u8, c.id),
        .name = try a.dupe(u8, c.name),
        .args_json = try a.dupe(u8, c.args_json),
        .signature = try a.dupe(u8, c.signature),
    };
    return .{
        .role = m.role,
        .text = try a.dupe(u8, m.text),
        .reasoning = try a.dupe(u8, m.reasoning),
        .tool_calls = calls,
        .tool_result = if (m.tool_result) |r| try dupeResult(a, r) else null,
        .shown = if (m.shown) |s| try a.dupe(u8, s) else null,
    };
}

fn dupeResult(a: std.mem.Allocator, r: chat.ToolResult) !chat.ToolResult {
    return .{ .call_id = try a.dupe(u8, r.call_id), .name = try a.dupe(u8, r.name), .content = try a.dupe(u8, r.content), .status = r.status };
}

pub fn addUsage(sum: *chat.Usage, u: chat.Usage) void {
    sum.input_tokens +|= u.input_tokens;
    sum.output_tokens +|= u.output_tokens;
    sum.cache_read_tokens +|= u.cache_read_tokens;
    sum.cache_write_tokens +|= u.cache_write_tokens;
}

/// Feeds every event to the accumulator and the surface. Remembers a surface error so
/// it can be told apart from a gateway error.
pub const Tee = struct {
    acc: *gateway.Accumulator,
    surface: surface.Surface,
    surface_err: ?anyerror = null,
    /// Input plus output tokens of the attempts before the last retry.
    retried_tokens: u64 = 0,
    /// Set when a `context_overflow` failure was kept from the surface (R3): the step may be
    /// compacted and sent again.
    held: bool = false,

    pub fn sink(self: *Tee) gateway.Sink {
        return .{ .ctx = self, .emitFn = emit };
    }

    fn emit(ctx: *anyopaque, ev: gateway.Event) anyerror!void {
        const self: *Tee = @ptrCast(@alignCast(ctx));
        try self.acc.add(ev);
        if (ev == .retry) self.retried_tokens = self.acc.usage.input_tokens +| self.acc.usage.output_tokens;
        if (ev == .failure and ev.failure.kind == .context_overflow) {
            self.held = true;
            return;
        }
        self.surface.onEvent(ev) catch |e| {
            self.surface_err = e;
            return e;
        };
    }
};
