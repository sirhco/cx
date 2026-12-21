//! One compaction (R9–R15): stores old outputs, asks the summary model, writes the record and
//! swaps the history. The only part of `compactor` that does I/O.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const config = @import("../config/config.zig");
const gateway = @import("../gateway/gateway.zig");
const session = @import("../session/session.zig");
const budget = @import("budget.zig");
const plan_mod = @import("plan.zig");
const prompt = @import("prompt.zig");
const model = @import("model.zig");
const chat = shared.chat;
const compact_apply = session.compact_apply;

/// Outputs up to this size are not stored as blobs (R9).
pub const stored_min_bytes = 1_024;
/// The most handles one summary request lists.
pub const max_handles = 1_000;

/// Where a line for the scrollback goes that is not the result (R20's warning).
pub const Notice = struct {
    ctx: *anyopaque,
    sayFn: *const fn (ctx: *anyopaque, text: []const u8) void,

    pub fn say(n: Notice, text: []const u8) void {
        n.sayFn(n.ctx, text);
    }
};

/// A call without arguments.
pub const Hook = struct {
    ctx: *anyopaque,
    f: *const fn (ctx: *anyopaque) void,

    pub fn call(h: Hook) void {
        h.f(h.ctx);
    }
};

pub const Ctx = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    cfg: *const config.Config,
    gw: *gateway.Gateway,
    session: *session.Session,
    /// Replaced on success; its messages and strings live in `history_arena`.
    history: *std.ArrayList(chat.Message),
    history_arena: std.mem.Allocator,
    gauge: *chat.Gauge,
    cancel: *std.atomic.Value(bool),
    /// The conversation's model: the limit's, and the summary model of the second attempt.
    model_ref: []const u8,
    notice: ?Notice = null,
    /// Called once there is something to compact, before anything is stored or sent (the
    /// spinner of R21).
    on_start: ?Hook = null,
};

/// What one summary request cost.
pub const Charge = struct { model: []const u8, usage: chat.Usage };

pub const Done = struct {
    /// Estimates in tokens.
    before: u64,
    after: u64,
    /// `summarised`: the model that wrote the summary.
    model: []const u8 = "",
    /// `stubbed`: why there is no summary.
    reason: []const u8 = "",
    /// Each is in the log already, as a usage record with its model.
    charges: []const Charge,
};

/// Neither a summary nor a stub: the history is as it was.
pub const Failed = struct {
    /// Why there is no summary.
    reason: []const u8,
    /// Each is in the log already, as a usage record with its model.
    charges: []const Charge,
};

/// `cancelled`: the requests made before the cancel; each is in the log already, as a usage
/// record with its model (C1 R18). Empty when the cancel came before any request.
pub const Outcome = union(enum) { nothing, summarised: Done, stubbed: Done, failed: Failed, cancelled: []const Charge };

/// Compacts `ctx.history` for the limit of `ctx.model_ref`, with `focus` (the text of
/// `/compact`) in the request. Strings of the outcome live in `arena`. History and log change
/// only for `summarised` and `stubbed`; for `failed` and `cancelled` the log gains only the
/// usage records of the requests made, and the outcome carries them. Old outputs stored as
/// blobs (R9) stay on disk whatever the outcome. Run it with the task's cancellation blocked:
/// the summary request is the one wait that is unblocked, and a cancel there gives `.cancelled`.
pub fn compact(ctx: Ctx, arena: std.mem.Allocator, focus: []const u8) !Outcome {
    if (ctx.cancel.load(.acquire)) return .{ .cancelled = &.{} };
    const lim = budget.limit(ctx.model_ref, ctx.cfg.compaction);
    const p = switch (try plan_mod.plan(arena, ctx.history.items, lim)) {
        .nothing => return .nothing,
        .some => |s| s,
    };
    if (ctx.on_start) |h| h.call();
    const before = budget.estimate(ctx.gauge.*, ctx.history.items);
    const summarised = ctx.history.items[0..p.keep_from];
    const handles = try storeOutputs(ctx, arena, summarised);
    const input: prompt.Input = .{ .summarised = summarised, .previous = p.previous, .handles = handles, .focus = focus };

    var charges: std.ArrayList(Charge) = .empty;
    const chosen = try chooseModel(ctx, arena);
    var reason: []const u8 = "the conversation is too long to summarise";
    for ([_][]const u8{ chosen, ctx.model_ref }) |m| {
        const raw = try requestFor(arena, input, m, std.mem.eql(u8, m, ctx.model_ref)) orelse continue;
        // R15: the summarised history may go to another provider.
        const text = try gateway.secrets.redact(ctx.gw, arena, &.{ m, ctx.model_ref }, raw);
        switch (try send(ctx, arena, m, text, &charges)) {
            .cancelled => {
                try logCharges(ctx, charges.items);
                return .{ .cancelled = charges.items };
            },
            .failed => |why| reason = why,
            .summary => |s| {
                const clean = try gateway.secrets.redact(ctx.gw, arena, &.{ m, ctx.model_ref }, try prompt.cutSummary(arena, s));
                try commit(ctx, .{ .keep_from = p.keep_from, .summary = clean, .unquoted_users = p.unquoted_users, .model = m, .quotes_typed = true }, charges.items);
                return .{ .summarised = .{ .before = before, .after = budget.estimate(ctx.gauge.*, ctx.history.items), .model = m, .charges = charges.items } };
            },
        }
    }
    if (!try commitStubs(ctx, arena, handles, charges.items)) return .{ .failed = .{ .reason = reason, .charges = charges.items } };
    return .{ .stubbed = .{ .before = before, .after = budget.estimate(ctx.gauge.*, ctx.history.items), .reason = reason, .charges = charges.items } };
}

/// R10, R20.
fn chooseModel(ctx: Ctx, arena: std.mem.Allocator) ![]const u8 {
    const configured = ctx.cfg.compaction.model;
    const usable = configured.len > 0 and try gateway.secrets.hasCredential(ctx.gw, configured);
    if (configured.len > 0 and !usable) if (ctx.notice) |n|
        n.say(try std.fmt.allocPrint(arena, "compaction.model {s} is not used: its provider has no credential", .{configured}));
    return model.pick(arena, ctx.model_ref, configured, usable);
}

/// R11: the request for `m`, or null when it is too long for `m`.
fn requestFor(arena: std.mem.Allocator, input: prompt.Input, m: []const u8, is_current: bool) !?[]const u8 {
    if (try prompt.request(arena, input, prompt.cap(m, false))) |t| return t;
    if (!is_current) return null;
    return prompt.request(arena, input, prompt.cap(m, true));
}

const Sent = union(enum) { summary: []const u8, failed: []const u8, cancelled };

fn send(ctx: Ctx, arena: std.mem.Allocator, m: []const u8, text: []const u8, charges: *std.ArrayList(Charge)) !Sent {
    var acc = gateway.Accumulator.init(ctx.gpa);
    defer acc.deinit();
    const msgs = [_]chat.Message{.{ .role = .user, .text = text }};
    const req: gateway.Request = .{ .model = m, .system = prompt.system_prompt, .messages = &msgs, .tools = &.{}, .max_output_tokens = prompt.max_output_tokens };
    // Nothing of this stream reaches a surface: the accumulator is the only sink.
    const ran = ran: {
        const was = ctx.io.swapCancelProtection(.unblocked);
        defer _ = ctx.io.swapCancelProtection(was);
        break :ran ctx.gw.run(req, m, acc.sink(), ctx.cancel);
    };
    if (!std.meta.eql(acc.usage, chat.Usage{})) try charges.append(arena, .{ .model = m, .usage = acc.usage });
    const out = ran catch |err| {
        const any: anyerror = err;
        if (any == error.Canceled) {
            ctx.cancel.store(true, .release);
            return .cancelled;
        }
        if (any == error.OutOfMemory) return error.OutOfMemory;
        return .{ .failed = try std.fmt.allocPrint(arena, "the request to {s} failed ({t})", .{ m, err }) };
    };
    switch (out) {
        .cancelled => return .cancelled,
        .failed => return .{ .failed = try failedReason(arena, m, acc.failure) },
        .completed => {},
    }
    if (chat.isBlank(acc.text.items)) return .{ .failed = "the answer was empty" };
    return .{ .summary = try arena.dupe(u8, acc.text.items) };
}

/// A plain sentence; provider bodies are never shown.
fn failedReason(arena: std.mem.Allocator, m: []const u8, failure: ?gateway.event.Failure) ![]const u8 {
    const f = failure orelse return "the request failed";
    return switch (f.kind) {
        .transport => "the network failed",
        .http_status => if (f.status != 0) try std.fmt.allocPrint(arena, "{s} answered HTTP {d}", .{ m, f.status }) else "the provider refused",
        .context_overflow => try std.fmt.allocPrint(arena, "the conversation is too long for {s}", .{m}),
        .auth_expired => try std.fmt.allocPrint(arena, "{s} did not accept the credential", .{m}),
        .deadline => "the provider did not answer in time",
        .stream_malformed => "the answer was malformed",
        .cancelled => "cancelled",
        .config => try std.fmt.allocPrint(arena, "{s} is not configured", .{m}),
        .internal => "an internal error",
    };
}

/// R9: the handles of the summarised outputs, storing those over `stored_min_bytes` that have none.
fn storeOutputs(ctx: Ctx, arena: std.mem.Allocator, summarised: []const chat.Message) ![]const prompt.Handle {
    var out: std.ArrayList(prompt.Handle) = .empty;
    for (summarised) |m| {
        if (out.items.len == max_handles) break;
        const r = m.tool_result orelse continue;
        const handle = session.outputHandle(r.content) orelse stored: {
            if (r.content.len <= stored_min_bytes) continue;
            const h = ctx.session.putBlob(r.content) catch |e| switch (e) {
                error.TooManyBlobs => continue,
                else => return e,
            };
            break :stored try arena.dupe(u8, h);
        };
        try out.append(arena, .{ .call_id = r.call_id, .handle = handle });
    }
    return out.items;
}

/// Builds the new history, then appends the record and swaps; then the charges.
fn commit(ctx: Ctx, rec: compact_apply.Compaction, charges: []const Charge) !void {
    // `plan` and `commitStubs` give records that fit, so `error.BadRecord` would be a bug here.
    const next = try compact_apply.apply(ctx.history_arena, ctx.history.items, rec);
    try ctx.session.append(.{ .compaction = rec });
    ctx.history.* = .fromOwnedSlice(next);
    ctx.gauge.reset();
    for (charges) |c| try ctx.session.append(.{ .usage = .of(c.usage, c.model) });
    try ctx.session.sync();
}

/// The usage records of a compaction that changed nothing.
fn logCharges(ctx: Ctx, charges: []const Charge) !void {
    if (charges.len == 0) return;
    for (charges) |c| try ctx.session.append(.{ .usage = .of(c.usage, c.model) });
    try ctx.session.sync();
}

/// R13's fallback: every output before the last 2 turns that is longer than its stub. False
/// when there is none: then only the charges are logged.
fn commitStubs(ctx: Ctx, arena: std.mem.Allocator, handles: []const prompt.Handle, charges: []const Charge) !bool {
    const k = lastTwoTurns(ctx.history.items);
    var stubs: std.ArrayList(compact_apply.Stub) = .empty;
    for (ctx.history.items[0..k]) |m| {
        const r = m.tool_result orelse continue;
        const handle = session.outputHandle(r.content) orelse for (handles) |h| {
            if (std.mem.eql(u8, h.call_id, r.call_id)) break h.handle;
        } else null;
        const text = if (handle) |h| try std.fmt.allocPrint(arena, compact_apply.stub_handle_fmt, .{h}) else compact_apply.stub_text;
        if (r.content.len <= text.len) continue;
        try stubs.append(arena, .{ .call_id = r.call_id, .text = text });
    }
    if (stubs.items.len == 0) {
        try logCharges(ctx, charges);
        return false;
    }
    try commit(ctx, .{ .keep_from = k, .summary = null, .stubs = stubs.items }, charges);
    return true;
}

/// Where the last 2 turns start, or 0.
fn lastTwoTurns(history: []const chat.Message) usize {
    var seen: u32 = 0;
    var i = history.len;
    while (i > 0) {
        i -= 1;
        if (history[i].role != .user) continue;
        seen += 1;
        if (seen == 2) return i;
    }
    return 0;
}
