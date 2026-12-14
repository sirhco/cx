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
//! history grows by one turn's messages per turn and is only bounded by the session
//! log cap (`session.max_log_bytes`) and the provider's context window, which fails the
//! step with `context_overflow`; compaction arrives in M2.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const config = @import("../config/config.zig");
const gateway = @import("../gateway/gateway.zig");
const tools = @import("../tools/tools.zig");
const session = @import("../session/session.zig");
const permissions = @import("../permissions/permissions.zig");
const prompt = @import("prompt.zig");
const gate = @import("gate.zig");
const surface = @import("surface.zig");
const chat = shared.chat;

pub const final_step_note = "This is the final step: tools are disabled. Summarize what you did and what remains.";
pub const cancelled_text = "cancelled before start";
pub const final_step_text = "denied by policy: tools are disabled on the final step (step limit reached), so this call did not run";
/// Most tool calls run per step; later calls get `too_many_calls_text`.
pub const max_calls_per_step = 128;
pub const too_many_calls_text = "not run: more than 128 tool calls in one step; make fewer calls at once";
/// After this many replies in a row that were cut off while calling tools, the turn fails.
pub const max_cut_off_replies = 3;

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
};

pub const TurnResult = struct {
    pub const Status = enum { done, cancelled, failed, denied_noninteractive };
    status: Status,
    steps: u32,
    usage: chat.Usage,
};

/// Runs one user turn. Writes `turn_start`, the messages, and `turn_end` to the session.
/// Returns an error only for session I/O, allocation, or a surface callback error.
///
/// A cancel of the task that runs the turn (`std.Io` cancellation) ends the turn the way
/// `Turn.cancel` does. `std.Io` reports such a cancel once, at whatever wait comes next, so
/// it is blocked here except at the places that turn it into `Turn.cancel`: `unblocked`
/// calls, `drain`, `pollCancel`, `Registry.execute` around a tool, and `tools.preview`.
/// Session writes are never interrupted.
pub fn runTurn(t: *Turn, user_text: []const u8) !TurnResult {
    const was = t.io.swapCancelProtection(.blocked);
    defer _ = t.io.swapCancelProtection(was);
    const ha = t.history_arena;
    const user: chat.Message = .{ .role = .user, .text = try ha.dupe(u8, user_text) };
    try t.history.append(ha, user);
    try t.session.append(.{ .turn_start = .{ .model = t.model_ref } });
    try t.session.append(.{ .message = user });

    var result: TurnResult = .{ .status = .done, .steps = 0, .usage = .{} };
    var turn_arena = std.heap.ArenaAllocator.init(t.gpa);
    defer turn_arena.deinit();
    const ta = turn_arena.allocator();
    var left_out: prompt.LeftOut = .{};
    const base_prompt = try prompt.build(ta, t.io, t.env, t.cfg, &.{ .user_rules = t.permissions.user_rules, .project_rules = t.permissions.project_rules, .places = t.permissions.places }, &t.tool_state.mounts, t.root, t.cwd, std.Io.Timestamp.now(t.io, .real).toMilliseconds(), &left_out);
    if (try left_out.text(ta, t.root)) |text| if (t.tool_state.isNew(text)) t.surface.onNotice(text);
    var cut_off_replies: u32 = 0;
    var step: u32 = 1;
    while (step <= t.cfg.max_steps) : (step += 1) {
        result.steps = step;
        if (try runStep(t, &result, base_prompt, step == t.cfg.max_steps, &cut_off_replies) == .stop) break;
        if (pollCancel(t)) break;
    }
    if (pollCancel(t) and result.status == .done) result.status = .cancelled;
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
    const specs: []const chat.ToolSpec = if (final) &.{} else try t.registry.specs(a);
    const system = if (final) try std.mem.concat(a, u8, &.{ base_prompt, "\n\n", final_step_note }) else base_prompt;

    var acc = gateway.Accumulator.init(t.gpa);
    defer acc.deinit();
    var tee: Tee = .{ .acc = &acc, .surface = t.surface };
    const req: gateway.Request = .{ .model = t.model_ref, .system = system, .messages = t.history.items, .tools = specs };
    const ran = ran: {
        const was = t.io.swapCancelProtection(.unblocked);
        defer _ = t.io.swapCancelProtection(was);
        break :ran t.gw.run(req, t.model_ref, tee.sink(), t.cancel);
    };
    const out = ran catch |err| out: {
        if (tee.surface_err) |e| if (e != error.Canceled) return e;
        const kind = runErrorKind(err, t.model_ref) orelse switch (err) {
            // The task itself was cancelled: end the turn like a user's cancel.
            error.Canceled => {
                t.cancel.store(true, .release);
                break :out .cancelled;
            },
            else => return err,
        };
        var buf: [512]u8 = undefined;
        try t.surface.onEvent(.{ .failure = .{ .kind = kind, .message = runErrorMessage(&buf, err, t.model_ref) } });
        result.status = .failed;
        return .stop;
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
        return .stop;
    }

    const results = if (cut_off) |why|
        try fixedResults(t, msg.tool_calls, .failed, try ha.print("not run: the reply was cut off before its end ({s}), so this call may be incomplete; call again, with less in one reply", .{why}))
    else if (final) try fixedResults(t, msg.tool_calls, .denied, final_step_text) else try runBatch(t, msg.tool_calls, result);
    // Persist the whole batch before reporting it, so a failing surface cannot leave
    // calls without results.
    for (results) |r| try persist(t, .{ .role = .tool, .tool_result = r });
    try t.session.sync();
    for (results) |r| try t.surface.onToolResult(r);
    if (t.cancel.load(.acquire)) {
        result.status = .cancelled;
        return .stop;
    }
    cut_off_replies.* = if (cut_off == null) 0 else cut_off_replies.* + 1;
    if (cut_off) |why| if (cut_off_replies.* >= max_cut_off_replies) {
        try failTurn(t, result, try a.print("{d} replies in a row were cut off while calling tools; the last one: {s}", .{ cut_off_replies.*, why }));
        return .stop;
    };
    return if (final) .stop else .next;
}

/// Records what a step used, its retried attempts included.
fn logUsage(t: *Turn, result: *TurnResult, tee: *const Tee, completed: bool) !void {
    const u = tee.acc.usage;
    try t.session.append(.{ .usage = u });
    addUsage(&result.usage, u);
    // A step that was cut off does not say how full the context is.
    t.surface.onUsage(u, if (completed) (u.input_tokens +| u.output_tokens) -| tee.retried_tokens else 0);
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
    /// Set when a call that runs in the group has ended.
    ended: std.Io.Event = .unset,
    in_group: bool = false,
    /// In `facts`. Null for a tool that cx does not know, and when `facts` is freed.
    judged: ?gate.Judged = null,

    fn freeFacts(s: *Slot) void {
        s.judged = null;
        _ = s.facts.reset(.free_all);
    }
};

/// Decides and runs `calls`, returning one result per call in call order, allocated in
/// the history arena.
fn runBatch(t: *Turn, calls: []const chat.ToolCall, result: *TurnResult) ![]chat.ToolResult {
    var batch_arena = std.heap.ArenaAllocator.init(t.gpa);
    defer batch_arena.deinit();
    const slots = try batch_arena.allocator().alloc(Slot, calls.len);
    for (slots) |*s| s.* = .{ .arena = .init(t.gpa), .facts = .init(t.gpa) };
    // Runs after the group is drained below (defers run in reverse).
    defer for (slots) |*s| {
        s.arena.deinit();
        s.facts.deinit();
    };

    var group: std.Io.Group = .init;
    // Every exit, error paths included, waits for running tools: they use the session
    // and the slot arenas. A no-op after a successful `await`.
    defer group.cancel(t.io);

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
        // Also before the question: what it shows may depend on those reads.
        if (alone) drain(t, &group, slots[0..i]);
        const judged = if (t.cancel.load(.acquire)) null else judge(t, tool, call, slot);
        if (judged != null and judged.?.verdict.decision == .ask and !t.yes) drain(t, &group, slots[0..i]);
        const denied = if (t.cancel.load(.acquire)) null else if (judged) |*j| ask(t, call, slot, j, result) else gate.out_of_memory_text;
        // First, because a cancelled permission prompt answers `deny`.
        if (t.cancel.load(.acquire)) {
            settle(t, call, slot, .cancelled, cancelled_text);
            continue;
        }
        if (denied) |text| {
            settle(t, call, slot, .denied, text);
            continue;
        }
        try t.surface.onToolStart(call);
        slot.judged = judged;
        if (alone) {
            runOne(t, call, slot);
            continue;
        }
        slot.in_group = true;
        group.concurrent(t.io, runInGroup, .{ t, call, slot }) catch runInGroup(t, call, slot);
    }
    drain(t, &group, slots);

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
    t.surface.onToolFinish(call, slot.result, 0);
}

/// Read and bookkeeping tools may overlap. `question` talks to the user, so it runs alone.
fn concurrentSafe(tool: tools.Tool) bool {
    return (tool.effect == .read or tool.effect == .meta) and !std.mem.eql(u8, tool.name, "question");
}

/// Null when memory ran out. A cancel of the task meanwhile sets `Turn.cancel`, which the caller
/// looks at first, and stays pending, so that `drain` cancels the calls that still run.
fn judge(t: *Turn, tool: tools.Tool, call: chat.ToolCall, slot: *Slot) ?gate.Judged {
    const was = t.io.swapCancelProtection(.unblocked);
    defer _ = t.io.swapCancelProtection(was);
    var ctx = context(t, slot.facts.allocator());
    const j = gate.judge(t.permissions, &ctx, tool, call) catch |e| {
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
            return text;
        },
    }
}

/// Runs one call into `slot`. Never fails: the registry turns every error into a result.
fn runOne(t: *Turn, call: chat.ToolCall, slot: *Slot) void {
    var ctx = context(t, slot.arena.allocator());
    if (slot.judged) |*j| j.apply(&ctx);
    const start = nowMs(t.io);
    slot.result = t.registry.execute(&ctx, call);
    // `ctx` points into them, the result does not.
    slot.freeFacts();
    if (ctx.task_canceled) t.cancel.store(true, .release);
    t.surface.onToolFinish(call, slot.result, @intCast(@max(0, nowMs(t.io) - start)));
}

fn context(t: *Turn, arena: std.mem.Allocator) tools.Context {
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
        .asker = t.surface.asker,
    };
}

fn nowMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

fn fixed(call: chat.ToolCall, status: chat.ToolStatus, text: []const u8) chat.ToolResult {
    return .{ .call_id = call.id, .name = call.name, .content = text, .status = status };
}

fn fixedResults(t: *Turn, calls: []const chat.ToolCall, status: chat.ToolStatus, text: []const u8) ![]chat.ToolResult {
    const out = try t.history_arena.alloc(chat.ToolResult, calls.len);
    for (calls, out) |c, *r| {
        r.* = fixed(c, status, text);
        t.surface.onToolFinish(c, r.*, 0);
    }
    return out;
}

/// How an error from `Gateway.run` is reported, or null for the two that are not a failed
/// request: cancellation and running out of memory.
fn runErrorKind(err: anyerror, model_ref: []const u8) ?gateway.event.ErrorKind {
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
fn runErrorMessage(buf: []u8, err: anyerror, model_ref: []const u8) []const u8 {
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

fn persist(t: *Turn, msg: chat.Message) !void {
    try t.history.append(t.history_arena, msg);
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
    };
}

fn dupeResult(a: std.mem.Allocator, r: chat.ToolResult) !chat.ToolResult {
    return .{ .call_id = try a.dupe(u8, r.call_id), .name = try a.dupe(u8, r.name), .content = try a.dupe(u8, r.content), .status = r.status };
}

fn addUsage(sum: *chat.Usage, u: chat.Usage) void {
    sum.input_tokens +|= u.input_tokens;
    sum.output_tokens +|= u.output_tokens;
    sum.cache_read_tokens +|= u.cache_read_tokens;
    sum.cache_write_tokens +|= u.cache_write_tokens;
}

/// Feeds every event to the accumulator and the surface. Remembers a surface error so
/// it can be told apart from a gateway error.
const Tee = struct {
    acc: *gateway.Accumulator,
    surface: surface.Surface,
    surface_err: ?anyerror = null,
    /// Input plus output tokens of the attempts before the last retry.
    retried_tokens: u64 = 0,

    fn sink(self: *Tee) gateway.Sink {
        return .{ .ctx = self, .emitFn = emit };
    }

    fn emit(ctx: *anyopaque, ev: gateway.Event) anyerror!void {
        const self: *Tee = @ptrCast(@alignCast(ctx));
        try self.acc.add(ev);
        if (ev == .retry) self.retried_tokens = self.acc.usage.input_tokens +| self.acc.usage.output_tokens;
        self.surface.onEvent(ev) catch |e| {
            self.surface_err = e;
            return e;
        };
    }
};

// ---------------------------------------------------------------- tests

fn slowRead(ctx: *tools.Context, _: std.json.Value) anyerror!tools.Output {
    try ctx.io.sleep(.fromMilliseconds(200), .awake);
    return .{ .text = "r" };
}
fn slowExec(ctx: *tools.Context, _: std.json.Value) anyerror!tools.Output {
    try ctx.io.sleep(.fromMilliseconds(200), .awake);
    return .{ .text = "e" };
}
const test_tools = [_]tools.Tool{
    .{ .name = "sr", .description = "", .schema_json = "{}", .effect = .read, .run = slowRead },
    .{ .name = "se", .description = "", .schema_json = "{}", .effect = .exec, .run = slowExec },
};

const RecordingSurface = @import("test_loop.zig").RecordingSurface;
const LoopHarness = @import("test_loop.zig").LoopHarness;
const TestMemory = @import("test_loop.zig").TestMemory;

test "R12: stops at the step cap and the final request has no tools" {
    const h = try LoopHarness.init(
        "{\"tool_calls\":[{\"name\":\"sr\"}]}\n{\"tool_calls\":[{\"name\":\"sr\"}]}\n{\"text\":\"summary\",\"finish\":\"stop\"}\n",
        3,
        &test_tools,
    );
    defer h.deinit();
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(@as(u32, 3), r.steps);
    const log = try h.readFakeLog();
    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, log, "\n"), '\n');
    var last: []const u8 = "";
    while (lines.next()) |l| last = l;
    try std.testing.expect(std.mem.indexOf(u8, last, "\"tools\":[]") != null);
}

/// Counts how many calls of a tool run at the same time. No wall-clock limit decides the
/// result, so a slow machine cannot change it.
const Overlap = struct {
    var active: std.atomic.Value(u32) = .init(0);
    var most: std.atomic.Value(u32) = .init(0);

    fn enter() void {
        _ = most.fetchMax(active.fetchAdd(1, .acq_rel) + 1, .acq_rel);
    }
    fn leave() void {
        _ = active.fetchSub(1, .acq_rel);
    }
    /// Returns once three calls have met here; alone it gives up after 10 s.
    fn read(ctx: *tools.Context, _: std.json.Value) anyerror!tools.Output {
        enter();
        defer leave();
        for (0..1000) |_| {
            if (most.load(.acquire) >= 3) break;
            try ctx.io.sleep(.fromMilliseconds(10), .awake);
        }
        return .{ .text = "r" };
    }
    /// Stays long enough for a second call to show up, were it started meanwhile.
    fn exec(ctx: *tools.Context, _: std.json.Value) anyerror!tools.Output {
        enter();
        defer leave();
        try ctx.io.sleep(.fromMilliseconds(100), .awake);
        return .{ .text = "e" };
    }
    const list = [_]tools.Tool{
        .{ .name = "or", .description = "", .schema_json = "{}", .effect = .read, .run = read },
        .{ .name = "oe", .description = "", .schema_json = "{}", .effect = .exec, .run = exec },
    };
};

test "R13: read calls overlap, exec calls do not" {
    const h = try LoopHarness.init(
        "{\"tool_calls\":[{\"name\":\"or\"},{\"name\":\"or\"},{\"name\":\"or\"}]}\n{\"text\":\"ok\"}\n" ++
            "{\"tool_calls\":[{\"name\":\"oe\"},{\"name\":\"oe\"}]}\n{\"text\":\"ok\"}\n",
        10,
        &Overlap.list,
    );
    defer h.deinit();
    h.yes = true;
    Overlap.most.store(0, .release);
    _ = try runTurn(h.turn(), "reads");
    try std.testing.expectEqual(@as(u32, 3), Overlap.most.load(.acquire));
    Overlap.most.store(0, .release);
    _ = try runTurn(h.turn(), "execs");
    try std.testing.expectEqual(@as(u32, 1), Overlap.most.load(.acquire));
}

test "R14: a 429 after tools ran does not re-run them" {
    const h = try LoopHarness.init(
        "{\"tool_calls\":[{\"name\":\"se\"}]}\n{\"fail\":{\"status\":429}}\n{\"text\":\"done\"}\n",
        10,
        &test_tools,
    );
    defer h.deinit();
    h.yes = true;
    h.gw.retry_scale = 0.001;
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(TurnResult.Status.done, r.status);
    try std.testing.expectEqual(@as(u32, 1), h.surface_state.tool_results);
}

test "headless ask without --yes denies writes and reports denied_noninteractive" {
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"se\"}]}\n{\"text\":\"ok\"}\n", 10, &test_tools);
    defer h.deinit();
    h.surface_state.decision = .deny_noninteractive;
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(TurnResult.Status.denied_noninteractive, r.status);
    try std.testing.expect(std.mem.indexOf(u8, try h.sessionLog(), "\"denied\"") != null);
}

test "cancel during a step yields cancelled results for unstarted calls" {
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"se\"},{\"name\":\"se\"}]}\n", 10, &test_tools);
    defer h.deinit();
    h.yes = true;
    h.cancelAfterMs(100);
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(TurnResult.Status.cancelled, r.status);
    try std.testing.expect(std.mem.indexOf(u8, try h.sessionLog(), "cancelled before start") != null);
    try h.expectReplayable();
}

test "deny_noninteractive continues the batch and outranks a later done" {
    // A denied exec, then a read in the same batch that still runs; the model then stops.
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"se\"},{\"name\":\"sr\"},{\"name\":\"se\"}]}\n{\"text\":\"ok\"}\n", 10, &test_tools);
    defer h.deinit();
    h.surface_state.decision = .deny_noninteractive;
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(TurnResult.Status.denied_noninteractive, r.status);
    try std.testing.expectEqual(@as(u32, 2), r.steps);
    try std.testing.expectEqual(@as(u32, 2), h.surface_state.asks);
    const items = h.history.items;
    // user, assistant, 3 results, assistant
    try std.testing.expectEqual(@as(usize, 6), items.len);
    const rs = [_]chat.ToolResult{ items[2].tool_result.?, items[3].tool_result.?, items[4].tool_result.? };
    try std.testing.expectEqual(chat.ToolStatus.denied, rs[0].status);
    try std.testing.expect(std.mem.indexOf(u8, rs[0].content, "denied by policy") != null);
    try std.testing.expect(std.mem.indexOf(u8, rs[0].content, "rerun with --yes") != null);
    try std.testing.expectEqual(chat.ToolStatus.ok, rs[1].status);
    try std.testing.expectEqualStrings("r", rs[1].content);
    try std.testing.expectEqual(chat.ToolStatus.denied, rs[2].status);
    // Results are in call order and match the assistant's calls.
    for (items[1].tool_calls, rs) |c, res| try std.testing.expectEqualStrings(c.id, res.call_id);
    try h.expectReplayable();
}

test "a user deny says so and the turn still ends done" {
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"se\"}]}\n{\"text\":\"ok\"}\n", 10, &test_tools);
    defer h.deinit();
    h.surface_state.decision = .deny;
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(TurnResult.Status.done, r.status);
    try std.testing.expect(std.mem.indexOf(u8, h.history.items[2].tool_result.?.content, "denied by user") != null);
}

test "cancel before the model answers leaves no tool call in the log" {
    const h = try LoopHarness.init("{\"text\":\"partial\",\"tool_calls\":[{\"name\":\"se\"}],\"sleep_ms\":2000}\n", 10, &test_tools);
    defer h.deinit();
    h.yes = true;
    h.cancelAfterMs(50);
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(TurnResult.Status.cancelled, r.status);
    try std.testing.expectEqual(@as(u32, 0), h.surface_state.tool_results);
    for (h.history.items) |m| try std.testing.expectEqual(@as(usize, 0), m.tool_calls.len);
    const log = try h.sessionLog();
    try std.testing.expect(std.mem.indexOf(u8, log, "\"turn_end\":{\"status\":\"cancelled\"}") != null);
    try h.expectReplayable();
}

test "concurrent todo calls in one batch keep the list whole" {
    const list = [_]tools.Tool{} ++ tools.meta_tools.list;
    const one = "{\"name\":\"todo\",\"args\":{\"todos\":[{\"content\":\"a\",\"status\":\"done\"}]}}";
    const two = "{\"name\":\"todo\",\"args\":{\"todos\":[{\"content\":\"b\",\"status\":\"pending\"},{\"content\":\"c\",\"status\":\"pending\"}]}}";
    const h = try LoopHarness.init("{\"tool_calls\":[" ++ one ++ "," ++ two ++ "," ++ one ++ "," ++ two ++ "]}\n{\"text\":\"ok\"}\n", 10, &list);
    defer h.deinit();
    const r = try runTurn(h.turn(), "plan");
    try std.testing.expectEqual(TurnResult.Status.done, r.status);
    const items = h.history.items;
    try std.testing.expectEqualStrings("- [x] a\n", items[2].tool_result.?.content);
    try std.testing.expectEqualStrings("- [ ] b\n- [ ] c\n", items[3].tool_result.?.content);
    try std.testing.expectEqualStrings("- [x] a\n", items[4].tool_result.?.content);
    try std.testing.expectEqualStrings("- [ ] b\n- [ ] c\n", items[5].tool_result.?.content);
    const n = h.tool_state.todos.items.items.len;
    try std.testing.expect(n == 1 or n == 2);
}

test "tool calls on the final step are refused, not run" {
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"se\"}]}\n", 1, &test_tools);
    defer h.deinit();
    h.yes = true;
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(TurnResult.Status.done, r.status);
    try std.testing.expectEqual(@as(u32, 1), r.steps);
    const res = h.history.items[2].tool_result.?;
    try std.testing.expectEqual(chat.ToolStatus.denied, res.status);
    try std.testing.expect(std.mem.indexOf(u8, res.content, "final step") != null);
    try h.expectReplayable();
}

test "gateway config errors fail the turn with a readable message" {
    const cases = [_]struct { ref: []const u8, want: []const u8 }{
        .{ .ref = "nope", .want = "invalid model \"nope\"" },
        .{ .ref = "ollama/llama", .want = "unknown provider \"ollama\"" },
    };
    for (cases) |c| {
        const h = try LoopHarness.init("", 10, &test_tools);
        defer h.deinit();
        h.model_ref = c.ref;
        const r = try runTurn(h.turn(), "go");
        try std.testing.expectEqual(TurnResult.Status.failed, r.status);
        try std.testing.expect(std.mem.startsWith(u8, h.surface_state.failure(), c.want));
    }
    // An exhausted fake script.
    const h = try LoopHarness.init("", 10, &test_tools);
    defer h.deinit();
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(TurnResult.Status.failed, r.status);
    try std.testing.expectEqualStrings("the fake provider script has no steps left", h.surface_state.failure());
    try std.testing.expect(std.mem.indexOf(u8, try h.sessionLog(), "\"turn_end\":{\"status\":\"failed\"}") != null);
}

test "unknown tools and the per-step call cap give failed results" {
    var script: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer script.deinit();
    try script.writer.writeAll("{\"tool_calls\":[{\"name\":\"nope\"}");
    for (0..max_calls_per_step) |_| try script.writer.writeAll(",{\"name\":\"todo\",\"args\":{\"todos\":[]}}");
    try script.writer.writeAll("]}\n{\"text\":\"ok\"}\n");
    const h = try LoopHarness.init(script.written(), 10, &tools.meta_tools.list);
    defer h.deinit();
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(TurnResult.Status.done, r.status);
    const items = h.history.items;
    try std.testing.expectEqual(chat.ToolStatus.failed, items[2].tool_result.?.status);
    try std.testing.expect(std.mem.indexOf(u8, items[2].tool_result.?.content, "unknown tool") != null);
    try std.testing.expectEqual(chat.ToolStatus.ok, items[3].tool_result.?.status);
    const last = items[2 + max_calls_per_step].tool_result.?;
    try std.testing.expectEqual(chat.ToolStatus.failed, last.status);
    try std.testing.expectEqualStrings(too_many_calls_text, last.content);
    try h.expectReplayable();
}

test "a provider failure fails the turn and reaches the surface" {
    const h = try LoopHarness.init("{\"fail\":{\"status\":400}}\n", 10, &test_tools);
    defer h.deinit();
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(TurnResult.Status.failed, r.status);
    try std.testing.expectEqualStrings("HTTP 400", h.surface_state.failure());
    try std.testing.expectEqual(@as(usize, 1), h.history.items.len);
    try h.expectReplayable();
}

test "an empty completed response is not persisted and the next turn encodes cleanly" {
    // A stream with only a stop reason completes with no text and no tool calls.
    const h = try LoopHarness.init("{\"finish\":\"stop\"}\n{\"text\":\"two\"}\n", 10, &test_tools);
    defer h.deinit();
    const r1 = try runTurn(h.turn(), "one");
    try std.testing.expectEqual(TurnResult.Status.done, r1.status);
    const r2 = try runTurn(h.turn(), "again");
    try std.testing.expectEqual(TurnResult.Status.done, r2.status);
    for (h.history.items) |m| try std.testing.expect(chat.sendable(m));
    try std.testing.expectEqual(@as(usize, 3), h.history.items.len); // one, again, two
    try h.expectReplayable();
    const body = try gateway.protocols.anthropic.buildRequest(h.gpa, .{ .model = "claude-sonnet-5-5", .system = "", .messages = h.history.items, .tools = &.{} });
    defer h.gpa.free(body);
    try std.testing.expect(std.mem.indexOf(u8, body, "\"content\":[]") == null);
}

test "a log holding an empty assistant message replays and encodes for every protocol" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    // Written by builds before the fix: the assistant message has no content.
    const log =
        "{\"turn_start\":{\"model\":\"anthropic/claude-sonnet-5-5\"}}\n" ++
        "{\"message\":{\"role\":\"user\",\"text\":\"hi\"}}\n" ++
        "{\"message\":{\"role\":\"assistant\",\"text\":\"\",\"reasoning\":\"\",\"tool_calls\":[],\"tool_result\":null}}\n" ++
        "{\"turn_end\":{\"status\":\"done\"}}\n";
    const hist = try session.replay.load(arena.allocator(), log);
    var msgs: std.ArrayList(chat.Message) = .empty;
    try msgs.appendSlice(arena.allocator(), hist.messages);
    try msgs.append(arena.allocator(), .{ .role = .user, .text = "continue" });
    const req: gateway.Request = .{ .model = "m", .system = "", .messages = msgs.items, .tools = &.{} };
    const P = gateway.protocols;
    const bodies = [_][]u8{ try P.anthropic.buildRequest(gpa, req), try P.openai_chat.buildRequest(gpa, req), try P.gemini.buildRequest(gpa, req) };
    defer for (bodies) |b| gpa.free(b);
    for (bodies, [_][]const u8{ "messages", "messages", "contents" }) |b, key| {
        const v = try std.json.parseFromSlice(std.json.Value, gpa, b, .{});
        defer v.deinit();
        const items = v.value.object.get(key).?.array.items;
        try std.testing.expectEqual(@as(usize, 2), items.len); // hi, continue
        for (items) |it| try std.testing.expect(!std.mem.eql(u8, it.object.get("role").?.string, "assistant") and !std.mem.eql(u8, it.object.get("role").?.string, "model"));
    }
}

test "gateway errors are config only when the user can fix them in config" {
    const Kind = gateway.event.ErrorKind;
    for ([_]anyerror{ error.UnknownProvider, error.MissingProject, error.InvalidBaseUrl, error.InvalidModelId }) |e|
        try std.testing.expectEqual(@as(?Kind, .config), runErrorKind(e, "openai/gpt-5.5"));
    try std.testing.expectEqual(@as(?Kind, .internal), runErrorKind(error.ConcurrencyUnavailable, "openai/gpt-5.5"));
    try std.testing.expectEqual(@as(?Kind, .config), runErrorKind(error.FileNotFound, "fake/m"));
    try std.testing.expectEqual(@as(?Kind, null), runErrorKind(error.Canceled, "openai/gpt-5.5"));
    try std.testing.expectEqual(@as(?Kind, null), runErrorKind(error.OutOfMemory, "openai/gpt-5.5"));
    var buf: [128]u8 = undefined;
    try std.testing.expectEqualStrings("cx could not run the request to the model (ConcurrencyUnavailable)", runErrorMessage(&buf, error.ConcurrencyUnavailable, "openai/gpt-5.5"));
}

test "cancelling the task that runs the turn ends it as cancelled, not failed" {
    const h = try LoopHarness.init("{\"text\":\"late\",\"sleep_ms\":10000}\n", 10, &test_tools);
    defer h.deinit();
    const Task = struct {
        fn run(t: *Turn) anyerror!TurnResult {
            return runTurn(t, "go");
        }
    };
    var fut = try h.io.concurrent(Task.run, .{h.turn()});
    errdefer _ = fut.cancel(h.io) catch {};
    // The fake provider creates its log first, so from here on the task is in `gw.run`.
    var waited: u32 = 0;
    while (true) : (waited += 1) {
        if (h.tmp.dir.access(h.io, "fake.log", .{})) |_| break else |_| {}
        if (waited == 500) return error.TurnNeverStarted;
        try h.io.sleep(.fromMilliseconds(10), .awake);
    }
    const r = try fut.cancel(h.io);
    try std.testing.expectEqual(TurnResult.Status.cancelled, r.status);
    try std.testing.expectEqualStrings("", h.surface_state.failure());
    try std.testing.expectEqual(@as(usize, 1), h.history.items.len);
    try std.testing.expect(std.mem.indexOf(u8, try h.sessionLog(), "\"turn_end\":{\"status\":\"cancelled\"}") != null);
    try h.expectReplayable();
}

test "calls of a cut-off reply are not run, and the model gets to try again" {
    for ([_]struct { finish: []const u8, want: []const u8 }{
        .{ .finish = "length", .want = "output token limit" },
        .{ .finish = "content_filter", .want = "content filter" },
    }) |c| {
        var buf: [512]u8 = undefined;
        // The second call's arguments were cut off.
        const script = try std.fmt.bufPrint(&buf, "{{\"text\":\"so\",\"tool_calls\":[{{\"name\":\"se\",\"args\":{{\"a\":1}}}},{{\"name\":\"sr\",\"args\":\"{{cut\"}}],\"finish\":\"{s}\"}}\n{{\"text\":\"ok\"}}\n", .{c.finish});
        const h = try LoopHarness.init(script, 10, &test_tools);
        defer h.deinit();
        const r = try runTurn(h.turn(), "go");
        try std.testing.expectEqual(TurnResult.Status.done, r.status);
        try std.testing.expectEqual(@as(u32, 2), r.steps);
        try std.testing.expectEqual(@as(u32, 0), h.surface_state.asks);
        try std.testing.expectEqual(@as(u32, 2), h.surface_state.tool_results);
        const items = h.history.items;
        try std.testing.expectEqual(@as(usize, 5), items.len); // user, assistant, 2 results, assistant
        for (items[1].tool_calls, items[2..4]) |call, m| {
            try std.testing.expectEqualStrings(call.id, m.tool_result.?.call_id);
            try std.testing.expectEqual(chat.ToolStatus.failed, m.tool_result.?.status);
            try std.testing.expect(std.mem.startsWith(u8, m.tool_result.?.content, "not run: "));
            try std.testing.expect(std.mem.indexOf(u8, m.tool_result.?.content, c.want) != null);
        }
        // Some servers refuse a history whose arguments are not JSON.
        try std.testing.expectEqualStrings("{\"a\":1}", items[1].tool_calls[0].args_json);
        try std.testing.expectEqualStrings("{}", items[1].tool_calls[1].args_json);
        try h.expectReplayable();
    }
}

test "calls of a reply with an unknown finish reason run" {
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"sr\"}],\"finish\":\"other\"}\n{\"text\":\"ok\"}\n", 10, &test_tools);
    defer h.deinit();
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(TurnResult.Status.done, r.status);
    try std.testing.expectEqual(chat.ToolStatus.ok, h.history.items[2].tool_result.?.status);
}

test "three cut-off replies with calls in a row fail the turn" {
    const cut = "{\"tool_calls\":[{\"name\":\"sr\"}],\"finish\":\"length\"}\n";
    const good = "{\"tool_calls\":[{\"name\":\"sr\"}]}\n";
    {
        const h = try LoopHarness.init(cut ++ cut ++ cut ++ "{\"text\":\"never\"}\n", 10, &test_tools);
        defer h.deinit();
        const r = try runTurn(h.turn(), "go");
        try std.testing.expectEqual(TurnResult.Status.failed, r.status);
        try std.testing.expectEqual(@as(u32, 3), r.steps);
        try std.testing.expect(std.mem.indexOf(u8, h.surface_state.failure(), "3 replies in a row") != null);
        try std.testing.expect(std.mem.indexOf(u8, h.surface_state.failure(), "output token limit") != null);
        try std.testing.expectEqual(@as(usize, 1 + 3 * 2), h.history.items.len);
        try h.expectReplayable();
    }
    {
        const h = try LoopHarness.init(cut ++ cut ++ good ++ cut ++ cut ++ "{\"text\":\"ok\"}\n", 10, &test_tools);
        defer h.deinit();
        const r = try runTurn(h.turn(), "go");
        try std.testing.expectEqual(TurnResult.Status.done, r.status);
        try std.testing.expectEqual(@as(u32, 6), r.steps);
    }
}

test "a cut-off reply without calls: text is kept, none fails the turn" {
    for ([_]struct { script: []const u8, want: []const u8 }{
        .{ .script = "{\"reasoning\":\"hm\",\"finish\":\"length\"}\n", .want = "output token limit" },
        .{ .script = "{\"text\":\" \\n\",\"finish\":\"length\"}\n", .want = "output token limit" },
        .{ .script = "{\"finish\":\"content_filter\"}\n", .want = "content filter" },
        .{ .script = "{\"finish\":\"other\"}\n", .want = "no answer" },
    }) |c| {
        const h = try LoopHarness.init(c.script, 10, &test_tools);
        defer h.deinit();
        const r = try runTurn(h.turn(), "go");
        try std.testing.expectEqual(TurnResult.Status.failed, r.status);
        try std.testing.expect(std.mem.indexOf(u8, h.surface_state.failure(), c.want) != null);
        try std.testing.expect(std.mem.indexOf(u8, try h.sessionLog(), "\"turn_end\":{\"status\":\"failed\"}") != null);
        try h.expectReplayable();
    }
    for ([_][]const u8{ "length", "content_filter", "other" }) |finish| {
        var buf: [64]u8 = undefined;
        const h = try LoopHarness.init(try std.fmt.bufPrint(&buf, "{{\"text\":\"half an\",\"finish\":\"{s}\"}}\n", .{finish}), 10, &test_tools);
        defer h.deinit();
        const r = try runTurn(h.turn(), "go");
        try std.testing.expectEqual(TurnResult.Status.done, r.status);
        try std.testing.expectEqualStrings("", h.surface_state.failure());
        try std.testing.expectEqualStrings("half an", h.history.items[1].text);
    }
}

test "a cut-off final step still ends the turn with its summary" {
    for ([_][]const u8{
        "{\"text\":\"did half\",\"finish\":\"length\"}\n",
        "{\"text\":\"did half\",\"tool_calls\":[{\"name\":\"se\"}],\"finish\":\"length\"}\n",
    }) |last| {
        var buf: [256]u8 = undefined;
        const script = try std.fmt.bufPrint(&buf, "{{\"tool_calls\":[{{\"name\":\"sr\"}}]}}\n{s}", .{last});
        const h = try LoopHarness.init(script, 2, &test_tools);
        defer h.deinit();
        const r = try runTurn(h.turn(), "go");
        try std.testing.expectEqual(TurnResult.Status.done, r.status);
        try std.testing.expectEqual(@as(u32, 2), r.steps);
        try std.testing.expectEqual(@as(u32, 0), h.surface_state.asks);
        try std.testing.expectEqualStrings("did half", h.history.items[3].text);
        try h.expectReplayable();
    }
}

/// Cancels the task running a turn at a chosen moment and checks what R13 promises.
const TaskCancel = struct {
    /// Set by the tool, the surface or the script when the moment has come.
    var reached: std.Io.Event = .unset;

    fn run(t: *Turn) anyerror!TurnResult {
        return runTurn(t, "go");
    }
    fn block(ctx: *tools.Context, _: std.json.Value) anyerror!tools.Output {
        reached.set(ctx.io);
        try ctx.io.sleep(.fromSeconds(20), .awake);
        return .{ .text = "late" };
    }
    /// Ends by itself just after the cancel, without a wait that could notice it.
    fn spin(ctx: *tools.Context, _: std.json.Value) anyerror!tools.Output {
        reached.set(ctx.io);
        const was = ctx.io.swapCancelProtection(.blocked);
        defer _ = ctx.io.swapCancelProtection(was);
        ctx.io.sleep(.fromMilliseconds(150), .awake) catch {};
        return .{ .text = "ok" };
    }
    fn fetchBlock(_: *shared.net.Client, _: std.mem.Allocator, _: []const u8, _: shared.net.WebOptions) anyerror!shared.net.WebResponse {
        reached.set(std.testing.io);
        try std.testing.io.sleep(.fromSeconds(20), .awake);
        return error.Late;
    }
    /// Waits like the UI does: a cancel of the task sets the flag and denies.
    fn askBlock(ctx: *anyopaque, _: surface.Ask) surface.Decision {
        const h: *LoopHarness = @ptrCast(@alignCast(ctx));
        reached.set(h.io);
        h.io.sleep(.fromSeconds(20), .awake) catch h.cancel.store(true, .release);
        return .deny;
    }
    /// The last event of a reply, on the turn's own task with the fake provider.
    fn finishSeen(_: *anyopaque, ev: gateway.Event) anyerror!void {
        if (ev != .finish) return;
        const io = std.testing.io;
        reached.set(io);
        const was = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(was);
        io.sleep(.fromMilliseconds(150), .awake) catch {};
    }

    /// The cancel is pending before the tool starts.
    fn startSeen(_: *anyopaque, _: chat.ToolCall) anyerror!void {
        const io = std.testing.io;
        reached.set(io);
        io.sleep(.fromMilliseconds(150), .awake) catch {}; // the loop blocks cancels here
    }
    /// Holds the read tracker, so that a patch stays in its first operation until the cancel is pending.
    fn holdFirstWrite(h: *LoopHarness) void {
        while (true) {
            if (h.tmp.dir.access(h.io, "repo/p0.txt", .{})) |_| break else |_| {}
            h.io.sleep(.fromMilliseconds(1), .awake) catch break;
        }
        reached.set(h.io);
        h.io.sleep(.fromMilliseconds(150), .awake) catch {};
        h.tool_state.reads.mutex.unlock(h.io);
    }
    /// Holds the rules and the mode until the judge of a call waits for them and the cancel is pending.
    fn holdJudge(h: *LoopHarness) void {
        hold(h, &h.permissions.mutex);
    }
    var first: *LoopHarness = undefined;
    /// `holdJudge` for the call after the first.
    fn holdSecond(_: *anyopaque, _: chat.ToolCall) anyerror!void {
        first.permissions.mutex.lockUncancelable(first.io);
    }
    /// The same for what stores an approval.
    fn holdStore(h: *LoopHarness) void {
        hold(h, &h.permissions.changing);
    }
    fn hold(h: *LoopHarness, mutex: *std.Io.Mutex) void {
        while (mutex.state.load(.acquire) != .contended) h.io.sleep(.fromMilliseconds(1), .awake) catch break;
        reached.set(h.io);
        h.io.sleep(.fromMilliseconds(150), .awake) catch {};
        mutex.unlock(h.io);
    }
    fn askProject(_: *anyopaque, q: surface.Ask) surface.Decision {
        return if (q.project != null) .allow_project else .deny;
    }
    /// Holds the read tracker until the preview of an edit waits for it and the cancel is pending.
    fn holdPreview(h: *LoopHarness) void {
        const reads = &h.tool_state.reads;
        while (reads.mutex.state.load(.acquire) != .contended) h.io.sleep(.fromMilliseconds(1), .awake) catch break;
        reached.set(h.io);
        h.io.sleep(.fromMilliseconds(150), .awake) catch {};
        reads.mutex.unlock(h.io);
    }

    const list = [_]tools.Tool{
        .{ .name = "block_read", .description = "", .schema_json = "{}", .effect = .read, .run = block },
        .{ .name = "block_exec", .description = "", .schema_json = "{}", .effect = .exec, .run = block },
        .{ .name = "spin_exec", .description = "", .schema_json = "{}", .effect = .exec, .run = spin },
        .{ .name = "spin_read", .description = "", .schema_json = "{}", .effect = .read, .run = spin },
        tools.web_tools.web_fetch,
        tools.shell_tool.tool,
    } ++ tools.file_tools.list;

    const Case = struct {
        script: []const u8,
        calls: usize = 0,
        cancelled: usize = 0,
        hook: enum { none, permission, finish, fetch, start, patch, preview, judge, second, store } = .none,
        /// Part of the one result.
        text: []const u8 = "",
        /// A file in the project that must not be there afterwards.
        absent: []const u8 = "never",
    };

    fn check(c: Case) !void {
        const h = try LoopHarness.init(c.script, 10, &list);
        defer h.deinit();
        reached = .unset;
        h.yes = switch (c.hook) {
            .permission, .preview, .judge, .store => false,
            else => true,
        };
        _ = h.turn();
        switch (c.hook) {
            .none => {},
            .permission => h.t.surface = .{ .ctx = h, .onEventFn = quietEvent, .onToolStartFn = RecordingSurface.onToolStart, .onToolResultFn = quietResult, .askPermissionFn = askBlock, .asker = null },
            .finish => h.t.surface.onEventFn = finishSeen,
            .fetch => h.tool_state.fetches.fetchFn = fetchBlock,
            .start => h.t.surface.onToolStartFn = startSeen,
            .patch => h.tool_state.reads.mutex.lockUncancelable(h.io),
            .preview => {
                try h.tmp.dir.writeFile(h.io, .{ .sub_path = "repo/f.txt", .data = "a" });
                const abs = try std.fs.path.join(h.history_arena.allocator(), &.{ h.root, "f.txt" });
                try h.tool_state.reads.record(h.io, abs, "a");
                h.tool_state.reads.mutex.lockUncancelable(h.io);
            },
            .judge => h.permissions.mutex.lockUncancelable(h.io),
            .second => {
                first = h;
                h.t.surface.onToolStartFn = holdSecond;
            },
            .store => {
                h.t.surface.askPermissionFn = askProject;
                h.permissions.changing.lockUncancelable(h.io);
            },
        }
        var holder = switch (c.hook) {
            .patch => try h.io.concurrent(holdFirstWrite, .{h}),
            .preview => try h.io.concurrent(holdPreview, .{h}),
            .judge, .second => try h.io.concurrent(holdJudge, .{h}),
            .store => try h.io.concurrent(holdStore, .{h}),
            else => null,
        };
        defer if (holder) |*f| f.cancel(h.io);
        var fut = try h.io.concurrent(run, .{&h.t});
        reached.waitTimeout(h.io, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } }) catch |e| {
            _ = fut.cancel(h.io) catch {};
            return e;
        };
        const t0 = nowMs(h.io);
        const r = try fut.cancel(h.io);
        try std.testing.expect(nowMs(h.io) - t0 < 5_000);
        try std.testing.expectEqual(TurnResult.Status.cancelled, r.status);
        var results: usize = 0;
        var cancelled: usize = 0;
        for (h.history.items) |m| if (m.tool_result) |res| {
            results += 1;
            if (res.status == .cancelled) cancelled += 1;
            try std.testing.expect(res.status != .denied);
            try std.testing.expect(std.mem.indexOf(u8, res.content, c.text) != null);
        };
        const absent = try std.fs.path.join(h.history_arena.allocator(), &.{ "repo", c.absent });
        try std.testing.expectError(error.FileNotFound, h.tmp.dir.access(h.io, absent, .{}));
        try std.testing.expectEqual(c.calls, results);
        try std.testing.expectEqual(c.cancelled, cancelled);
        try std.testing.expectEqual(@as(u32, 0), h.surface_state.asks);
        try std.testing.expectError(error.FileNotFound, h.tmp.dir.access(h.io, "home/permissions.json", .{}));
        try std.testing.expect(std.mem.endsWith(u8, try h.sessionLog(), "{\"turn_end\":{\"status\":\"cancelled\"}}\n"));
        try h.expectReplayable();
    }
    fn quietEvent(_: *anyopaque, _: gateway.Event) anyerror!void {}
    fn quietResult(_: *anyopaque, _: chat.ToolResult) anyerror!void {}
};

fn callsScript(names: []const []const u8) []const u8 {
    {
        var s: []const u8 = "{\"tool_calls\":[";
        for (names, 0..) |n, i| s = s ++ (if (i == 0) "" else ",") ++ "{\"name\":\"" ++ n ++ "\"}";
        return s ++ "]}\n{\"text\":\"must not be asked for\"}\n";
    }
}

test "R13: a task cancelled during a concurrent batch" {
    try TaskCancel.check(.{ .script = comptime callsScript(&.{ "block_read", "block_read", "block_exec" }), .calls = 3, .cancelled = 3 });
}
test "R13: a task cancelled during a tool that runs alone" {
    try TaskCancel.check(.{ .script = comptime callsScript(&.{ "block_exec", "block_exec" }), .calls = 2, .cancelled = 2 });
}
test "R13: a task cancelled during web_fetch" {
    try TaskCancel.check(.{ .script = "{\"tool_calls\":[{\"name\":\"web_fetch\",\"args\":{\"url\":\"http://x.invalid/\"}}]}\n{\"text\":\"no\"}\n", .calls = 1, .cancelled = 1, .hook = .fetch });
}
test "R13: a task cancelled at a permission prompt" {
    try TaskCancel.check(.{ .script = comptime callsScript(&.{ "block_exec", "block_read" }), .calls = 2, .cancelled = 2, .hook = .permission });
}
test "R13: a task cancelled while the preview of a change is worked out" {
    try TaskCancel.check(.{ .script = "{\"tool_calls\":[{\"name\":\"edit\",\"args\":{\"path\":\"f.txt\",\"old_string\":\"a\",\"new_string\":\"b\"}}]}\n{\"text\":\"no\"}\n", .calls = 1, .cancelled = 1, .hook = .preview });
}
test "a task cancelled while a call is judged: the call does not run" {
    try TaskCancel.check(.{ .script = "{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"touch new.txt\"}}]}\n{\"text\":\"no\"}\n", .calls = 1, .cancelled = 1, .hook = .judge, .absent = "new.txt" });
    // One before it still runs, and only a cancel of its task ends it.
    for ([_][]const u8{ comptime callsScript(&.{ "block_read", "spin_read" }), "{\"tool_calls\":[{\"name\":\"block_read\"},{\"name\":\"read\",\"args\":{\"path\":\"a\"}}]}\n{\"text\":\"no\"}\n" }) |script|
        try TaskCancel.check(.{ .script = script, .calls = 2, .cancelled = 2, .hook = .second });
    // Nothing that is found out about this one waits for anything.
    try TaskCancel.check(.{ .script = comptime callsScript(&.{"spin_read"}), .calls = 1, .cancelled = 1, .hook = .judge });
}
test "R18: a task cancelled while an approval is stored: nothing is stored, and the call does not run" {
    try TaskCancel.check(.{ .script = "{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"touch new.txt\"}}]}\n{\"text\":\"no\"}\n", .calls = 1, .cancelled = 1, .hook = .store, .absent = "new.txt" });
}
test "R13: a task cancelled where no wait notices it, between steps" {
    try TaskCancel.check(.{ .script = comptime callsScript(&.{"spin_exec"}), .calls = 1, .cancelled = 0 });
    try TaskCancel.check(.{ .script = comptime callsScript(&.{"spin_read"}), .calls = 1, .cancelled = 0 });
}
test "R13: a task cancelled just before a file tool starts" {
    try TaskCancel.check(.{ .script = "{\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"new.txt\",\"content\":\"x\"}}]}\n{\"text\":\"no\"}\n", .calls = 1, .cancelled = 1, .hook = .start, .absent = "new.txt" });
    try TaskCancel.check(.{ .script = "{\"tool_calls\":[{\"name\":\"apply_patch\",\"args\":{\"patch\":\"*** Begin Patch\\n*** Add File: new.txt\\n+x\\n*** End Patch\"}}]}\n{\"text\":\"no\"}\n", .calls = 1, .cancelled = 1, .hook = .start, .absent = "new.txt" });
}
test "R13: a task cancelled in the middle of a patch says what was applied" {
    try TaskCancel.check(.{ .script = "{\"tool_calls\":[{\"name\":\"apply_patch\",\"args\":{\"patch\":\"*** Begin Patch\\n*** Add File: p0.txt\\n+x\\n*** Add File: p1.txt\\n+x\\n*** End Patch\"}}]}\n{\"text\":\"no\"}\n", .calls = 1, .cancelled = 1, .hook = .patch, .text = "applied:\nA p0.txt\nnot applied:\nA p1.txt", .absent = "p1.txt" });
}
test "R13: a task cancelled after the last step" {
    try TaskCancel.check(.{ .script = "{\"text\":\"all\"}\n", .hook = .finish });
}

test "R20: a call reports its end while a slower one of the same step still runs" {
    const Seen = struct {
        var order: [4][]const u8 = undefined;
        var n: std.atomic.Value(u32) = .init(0);
        fn finish(_: *anyopaque, call: chat.ToolCall, r: chat.ToolResult, _: u64) void {
            std.debug.assert(std.mem.eql(u8, call.id, r.call_id));
            order[n.fetchAdd(1, .acq_rel)] = switch (r.status) {
                .ok => if (std.mem.eql(u8, r.name, "slow")) "slow" else "fast",
                .failed => "unknown",
                else => "other",
            };
        }
        fn slow(ctx: *tools.Context, _: std.json.Value) anyerror!tools.Output {
            for (0..1000) |_| {
                if (n.load(.acquire) >= 2) return .{ .text = "s" };
                try ctx.io.sleep(.fromMilliseconds(10), .awake);
            }
            return error.FastNeverReported;
        }
        fn fast(_: *tools.Context, _: std.json.Value) anyerror!tools.Output {
            return .{ .text = "f" };
        }
        const list = [_]tools.Tool{
            .{ .name = "slow", .description = "", .schema_json = "{}", .effect = .read, .run = slow },
            .{ .name = "fast", .description = "", .schema_json = "{}", .effect = .read, .run = fast },
        };
    };
    const h = try LoopHarness.init(comptime callsScript(&.{ "slow", "fast", "nope" }), 10, &Seen.list);
    defer h.deinit();
    Seen.n.store(0, .release);
    _ = h.turn();
    h.t.surface.onToolFinishFn = Seen.finish;
    _ = try runTurn(&h.t, "go");
    try std.testing.expectEqual(@as(u32, 3), Seen.n.load(.acquire));
    try std.testing.expectEqualStrings("slow", Seen.order[2]);
}

test "R20: calls of a reply that was cut off report their end" {
    const Seen = struct {
        var n: usize = 0;
        fn finish(_: *anyopaque, _: chat.ToolCall, r: chat.ToolResult, _: u64) void {
            if (r.status == .failed) n += 1;
        }
    };
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"a\"},{\"name\":\"b\"}],\"finish\":\"length\"}\n{\"text\":\"ok\"}\n", 10, &test_tools);
    defer h.deinit();
    Seen.n = 0;
    _ = h.turn();
    h.t.surface.onToolFinishFn = Seen.finish;
    _ = try runTurn(&h.t, "go");
    try std.testing.expectEqual(@as(usize, 2), Seen.n);
}

test "a failed step that reported no usage logs none" {
    const h = try LoopHarness.init("{\"fail\":{\"status\":400}}\n", 10, &test_tools);
    defer h.deinit();
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(TurnResult.Status.failed, r.status);
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, try h.sessionLog(), "\"usage\""));
}

test "R22: usage is reported per step, with the context of its last attempt" {
    const h = try LoopHarness.init("", 10, &test_tools);
    defer h.deinit();
    const Seen = struct {
        var step_context: u64 = 0;
        fn usage(_: *anyopaque, _: chat.Usage, tokens: u64) void {
            step_context = tokens;
        }
    };
    _ = h.turn();
    h.t.surface.onUsageFn = Seen.usage;
    var acc = gateway.Accumulator.init(h.gpa);
    defer acc.deinit();
    var tee: Tee = .{ .acc = &acc, .surface = h.t.surface };
    try tee.sink().emit(.{ .usage = .{ .input_tokens = 100, .output_tokens = 1 } });
    try tee.sink().emit(.{ .retry = .{ .attempt = 1, .delay_ms = 0, .reason = "x" } });
    try tee.sink().emit(.{ .usage = .{ .input_tokens = 100, .output_tokens = 7 } });
    var r: TurnResult = .{ .status = .failed, .steps = 1, .usage = .{} };
    try logUsage(&h.t, &r, &tee, false);
    try std.testing.expectEqual(@as(u64, 0), Seen.step_context);
    r.usage = .{};
    try logUsage(&h.t, &r, &tee, true);
    try std.testing.expectEqual(@as(u64, 107), Seen.step_context);
    try std.testing.expectEqual(@as(u64, 200), r.usage.input_tokens);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, try h.sessionLog(), "\"usage\""));
}

test "R14: an edit of a file read in the same step is asked with its diff" {
    const script = "{\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"a.txt\"}},{\"name\":\"edit\",\"args\":{\"path\":\"a.txt\",\"old_string\":\"1\",\"new_string\":\"2\"}}]}\n{\"text\":\"ok\"}\n";
    for (0..20) |_| {
        const h = try LoopHarness.init(script, 10, &tools.file_tools.list);
        defer h.deinit();
        try h.tmp.dir.writeFile(h.io, .{ .sub_path = "repo/a.txt", .data = "1\n" });
        _ = try runTurn(h.turn(), "go");
        try std.testing.expectEqual(@as(u32, 1), h.surface_state.previews);
        try std.testing.expectEqual(chat.ToolStatus.ok, h.history.items[3].tool_result.?.status);
    }
}

test "a surface that wants no previews gets none" {
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"new.txt\",\"content\":\"x\"}}]}\n{\"text\":\"ok\"}\n", 10, &tools.file_tools.list);
    defer h.deinit();
    const t = h.turn();
    t.surface.wants_previews = false;
    _ = try runTurn(t, "go");
    try std.testing.expectEqual(@as(u32, 1), h.surface_state.asks);
    try std.testing.expectEqual(@as(u32, 0), h.surface_state.previews);
}

test "R21: the files that a command reads are looked up only when a rule is about reading" {
    const h = try LoopHarness.init("", 10, &test_tools);
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(h.gpa);
    defer arena.deinit();
    const rule = [_]permissions.Rule{.{ .tool = .read, .pattern = "other", .action = .deny }};
    for ([_][]const permissions.Rule{ &.{}, &rule }) |rules| {
        h.permissions.user_rules = rules;
        var ctx = context(h.turn(), arena.allocator());
        const j = try gate.judge(&h.permissions, &ctx, tools.shell_tool.tool, .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"cat a\"}" });
        try std.testing.expectEqual(rules.len, j.facts.targets[0].subject.command.reads.len);
    }
}

test "R5: a mode that changes while the facts are collected counts" {
    const h = try LoopHarness.init("", 10, &test_tools);
    defer h.deinit();
    // Changes the mode at its second use: `collect` is the first to need more than the policy.
    const Alloc = struct {
        arena: std.heap.ArenaAllocator,
        state: *permissions.State,
        n: usize = 0,

        fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.n += 1;
            if (self.n == 2) self.state.setMode(.accept_edits);
            return self.arena.allocator().rawAlloc(len, a, ra);
        }
    };
    var own: Alloc = .{ .arena = .init(h.gpa), .state = &h.permissions };
    defer own.arena.deinit();
    var ctx = context(h.turn(), .{ .ptr = &own, .vtable = &.{ .alloc = Alloc.alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = std.mem.Allocator.noFree } });
    const j = try gate.judge(&h.permissions, &ctx, tools.file_tools.write, .{ .id = "1", .name = "write", .args_json = "{\"path\":\"a\",\"content\":\"\"}" });
    try std.testing.expectEqual(permissions.Decision.allow, j.verdict.decision);
    try std.testing.expectEqual(permissions.Mode.accept_edits, j.policy.mode);
}

test "an allocation that fails once never makes a call run that asks or is denied" {
    const h = try LoopHarness.init("", 10, &test_tools);
    defer h.deinit();
    for ([_][]const u8{ "repo/.env", "repo/a" }) |p| try h.tmp.dir.writeFile(h.io, .{ .sub_path = p, .data = "x" });
    const deny = [_]permissions.Rule{ .{ .tool = .shell, .pattern = "touch *", .action = .deny }, .{ .tool = .read, .pattern = "a", .action = .deny }, .{ .tool = .web, .pattern = "a.com", .action = .deny } };
    const C = struct { []const u8, []const u8, permissions.Decision };
    for ([_]C{
        .{ "shell", "{\"command\":\"rm -rf x\"}", .ask },
        .{ "shell", "{\"command\":\"echo \\\"$(git status)\\\" && make -C d\"}", .ask },
        .{ "shell", "{\"command\":\"git status\"}", .ask },
        .{ "shell", "{\"command\":\"make\",\"background\":true}", .ask },
        .{ "read", "{\"path\":\".env\"}", .ask },
        .{ "read", "{\"path\":\"../home/../b\"}", .ask },
        .{ "grep", "{\"path\":\"/etc\",\"pattern\":\"x\"}", .ask },
        .{ "glob", "{\"path\":\"/etc\",\"pattern\":\"x\"}", .ask },
        .{ "write", "{\"path\":\"../out\",\"content\":\"x\"}", .ask },
        .{ "edit", "{\"path\":\"a\",\"old_string\":\"x\",\"new_string\":\"y\"}", .ask },
        .{ "web_fetch", "{\"url\":\"https://a.com/x\"}", .ask },
        .{ "apply_patch", "{\"patch\":\"*** Begin Patch\\n*** Update File: a\\n*** Move to: ../b\\n@@\\n-x\\n+y\\n*** End Patch\"}", .ask },
        .{ "shell", "{\"command\":\"A=1 touch x; ls\"}", .deny },
        .{ "shell", "{\"command\":\"cat a\"}", .deny },
        .{ "read", "{\"path\":\"a\"}", .deny },
        .{ "grep", "{\"path\":\"a\",\"pattern\":\"x\"}", .deny },
        .{ "web_fetch", "{\"url\":\"https://a.com/x\"}", .deny },
    }) |c| {
        h.permissions.user_rules = if (c[2] == .deny) &deny else &.{};
        h.permissions.setMode(if (c[2] == .deny) .full_access else .ask);
        const tool = for (tools.builtin(&h.cfg)) |x| {
            if (std.mem.eql(u8, x.name, c[0])) break x;
        } else unreachable;
        var n: usize = 0;
        while (true) : (n += 1) {
            errdefer std.debug.print("{s} {s}: allocation {d}\n", .{ c[0], c[1], n });
            var arena = std.heap.ArenaAllocator.init(h.gpa);
            defer arena.deinit();
            var mem: TestMemory = .{ .child = arena.allocator(), .left = n };
            var ctx = context(h.turn(), mem.allocator());
            const j = gate.judge(&h.permissions, &ctx, tool, .{ .id = "1", .name = c[0], .args_json = c[1] }) catch |e| {
                try std.testing.expectEqual(error.OutOfMemory, e);
                continue;
            };
            try std.testing.expectEqual(c[2], j.verdict.decision);
            if (!mem.failed) break;
        }
        try std.testing.expect(n > 5);
    }
}

test "an allocation that fails once during a turn makes no command run that the user denies" {
    // An arena asks for more memory only when it is full. What another argument takes decides how
    // much room is left for the second copy of the command, which is what `decodeArgs` makes.
    for ([_]usize{ 0, 1000, 2000, 3000, 3500, 4000, 4500, 5000, 8000 }) |pad| {
        const xs: [8000]u8 = @splat('x');
        const script = try std.fmt.allocPrint(std.testing.allocator, "{{\"tool_calls\":[{{\"name\":\"shell\",\"args\":{{\"command\":\"touch ran #{s}\",\"unused\":\"{s}\"}}}}]}}\n{{\"text\":\"ok\"}}\n", .{ xs[0..4000], xs[0..pad] });
        defer std.testing.allocator.free(script);
        var n: usize = 0;
        while (true) : (n += 1) {
            errdefer std.debug.print("{d} bytes unused, allocation {d}\n", .{ pad, n });
            const h = try LoopHarness.init(script, 10, tools.builtin(&.{}));
            defer h.deinit();
            h.surface_state.decision = .deny;
            var mem: TestMemory = .{ .child = h.gpa, .left = n };
            const t = h.turn();
            t.gpa = mem.allocator();
            const ended = runTurn(t, "go");
            try std.testing.expectError(error.FileNotFound, h.tmp.dir.access(h.io, "repo/ran", .{}));
            if (!mem.failed) {
                try std.testing.expectEqual(TurnResult.Status.done, (try ended).status);
                try std.testing.expectEqual(@as(u32, 1), h.surface_state.asks);
                break;
            }
        }
    }
}

test "what was found out about a call is freed when it has its result" {
    const line = "{\"command\":\"" ++ shared.text.repeat("x y;", 1000) ++ "\"}";
    const S = struct {
        fn run(_: *tools.Context, _: std.json.Value) anyerror!tools.Output {
            return .{ .text = "ran" };
        }
        fn fail(_: *tools.Context, _: std.json.Value) anyerror!tools.Output {
            return error.Broken;
        }
    };
    const rules = [_]permissions.Rule{.{ .tool = .shell, .pattern = "x *", .action = .deny }};
    const C = struct { surface.Decision, []const permissions.Rule, *const fn (*tools.Context, std.json.Value) anyerror!tools.Output, []const u8 };
    for ([_]C{
        .{ .deny, &.{}, S.run, gate.denied_by_user_text },
        .{ .deny_noninteractive, &.{}, S.run, gate.denied_noninteractive_text },
        .{ .allow, &rules, S.run, "permission denied by a rule in this project's config (deny shell: x *): this call did not run" },
        .{ .allow, &.{}, S.run, "ran" },
        .{ .allow, &.{}, S.fail, "shell failed: Broken" },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[3]});
        const h = try LoopHarness.init("", 10, &.{.{ .name = "shell", .description = "", .schema_json = "{}", .effect = .exec, .run = c[2] }});
        defer h.deinit();
        h.surface_state.decision = c[0];
        h.permissions.project_rules = c[1];
        const t = h.turn();
        var peaks: [2]usize = undefined;
        for (&peaks, [_]usize{ 2, 12 }) |*peak, n| {
            var mem: TestMemory = .{ .child = h.gpa };
            t.gpa = mem.allocator();
            const calls: [12]chat.ToolCall = @splat(.{ .id = "1", .name = "shell", .args_json = line });
            var result: TurnResult = .{ .status = .done, .steps = 0, .usage = .{} };
            for (try runBatch(t, calls[0..n], &result)) |r| try std.testing.expectEqualStrings(c[3], r.content);
            try std.testing.expectEqual(@as(usize, 0), mem.held);
            peak.* = mem.peak;
        }
        errdefer std.debug.print("{d} bytes with 2 calls, {d} with 12\n", .{ peaks[0], peaks[1] });
        try std.testing.expect(peaks[0] > 300_000);
        try std.testing.expect(peaks[1] < peaks[0] + peaks[0] / 2);
    }
}
