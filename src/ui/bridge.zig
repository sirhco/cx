//! Between the task that runs a turn and the main task, which owns the terminal. The turn's
//! task reports through an `agent.Surface`; the main task takes what was reported with `drain`
//! and answers questions with `answer`.
//!
//! The queue is bounded, and a full one makes the turn wait. So the main task must never wait
//! for the turn without draining. A report that waits for room is held besides the queue, one
//! for each task that reports; text waits before it is copied.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const agent = @import("../agent/agent.zig");
const gateway = @import("../gateway/gateway.zig");
const permissions = @import("../permissions/permissions.zig");
const tools = @import("../tools/tools.zig");
const cards = @import("cards.zig");
const task_cards = @import("task_cards.zig");
const picker = @import("picker.zig");
const chat = shared.chat;

pub const max_items = 1024;
/// Of everything that is allocated for the queue. A single item that does not fit may pass it, alone.
pub const max_bytes = 4 << 20;
/// Of a result whose whole output is stored in the session.
pub const max_stored_output_bytes = 64 << 10;
/// Of any other result; also the most that Ctrl-O prints.
pub const max_output_bytes = 8 << 20;
const max_message_bytes = 4096;
const wait_slice_ms = 50;
/// The least room in a text item, so that small deltas share one.
const text_block = 8 << 10;
/// The list of items is allocated once, in full.
const list_bytes = max_items * @sizeOf(Item);

pub const ToolEnd = struct {
    id: []const u8,
    card: cards.Finished,
    /// Where the session has the whole output, when `card.content` does not.
    handle: ?[]const u8,
};

pub const What = union(enum) {
    text: std.ArrayList(u8),
    /// The model sends reasoning.
    thinking,
    /// The model step's text is complete. Says why when it was cut off.
    reply_end: ?[]const u8,
    /// The reply starts over.
    retry: gateway.event.Retry,
    failure: []const u8,
    notice: []const u8,
    /// A dim line about hooks: added context, a system message, a stop, a warning (M2c R14, R15, R22).
    hook_notice: []const u8,
    tool_start: struct { id: []const u8, name: []const u8, arg: []const u8 },
    tool_end: ToolEnd,
    /// `model`: the summary model's, for a compaction's usage (context_tokens 0); null: the turn's.
    usage: struct { record: chat.Usage, context_tokens: u64, model: ?[]const u8 = null },
    /// A compaction started.
    compacting,
    /// A compaction ended. `fallback`: why there is no summary (R13).
    compacted: struct { before: u64, after: u64, model: []const u8, fallback: ?[]const u8 },
    /// Waits for `answer` with this `seq`.
    /// `reason`, `session` and `project` as in `agent.Ask`.
    /// `label`: a child's (M3b R23); "" for the parent's own calls.
    permission: struct { seq: u64, call: chat.ToolCall, preview: ?tools.Preview, reason: []const u8 = "", session: ?[]const u8 = null, project: ?[]const u8 = null, label: []const u8 = "" },
    /// A child's finished call, as a line of its task's card (M3b R24).
    child: struct { task_id: []const u8, line: []const u8 },
    question: struct { seq: u64, text: []const u8, options: []const []const u8 },
};

/// One report with everything it points to.
pub const Item = struct {
    arena: std.heap.ArenaAllocator,
    what: What,
    size: usize = 0,

    pub fn deinit(i: *Item) void {
        i.arena.deinit();
    }

    /// What the arena has allocated. `queryCapacity` leaves out the head of each block.
    fn allocated(i: *const Item) usize {
        var n = i.arena.queryCapacity();
        for ([_]@TypeOf(i.arena.state.used_list){ i.arena.state.used_list, i.arena.state.free_list }) |first| {
            var it = first;
            while (it) |node| : (it = node.next) n += @sizeOf(@TypeOf(node.*));
        }
        return n;
    }
};

pub const Outcome = union(enum) {
    status: agent.TurnResult.Status,
    /// `runTurn` failed: the session could not be written, or no memory.
    err: anyerror,
};

/// `allow_session` and `allow_project` also remember what the request offered.
pub const Answer = union(enum) { allow, deny, allow_session, allow_project, text: []const u8 };

pub const Wake = struct {
    ctx: *anyopaque,
    f: *const fn (*anyopaque) void,
};

pub const Bridge = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    wake: Wake,
    /// The turn's cancel flag.
    cancel: *std.atomic.Value(bool),
    mutex: std.Io.Mutex = .init,
    // Under `mutex`:
    items: std.ArrayList(Item) = .empty,
    /// Allocated by `items`, without the list itself.
    bytes: usize = 0,
    ended: ?Outcome = null,
    seq: u64 = 0,
    /// The request that waits for an answer.
    waiting: ?struct { seq: u64, kind: Kind } = null,
    given: ?Answer = null,
    // Of the turn's task:
    /// Reset only while nobody waits for it.
    answered: std.Io.Event = .unset,
    /// Kept for the tool that asked; freed at the next question.
    last_text: []u8 = &.{},
    /// The changes of the call that was allowed last, for its card.
    allowed: ?struct { id: []u8, arena: std.heap.ArenaAllocator, changes: cards.Changes } = null,

    const Kind = enum { permission, question };

    /// `cancel` and what `wake` points to must outlive the bridge.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, wake: Wake, cancel: *std.atomic.Value(bool)) Bridge {
        return .{ .gpa = gpa, .io = io, .wake = wake, .cancel = cancel };
    }

    /// After the turn's task has ended.
    pub fn deinit(b: *Bridge) void {
        for (b.items.items) |*i| i.deinit();
        b.items.deinit(b.gpa);
        b.dropGiven();
        b.gpa.free(b.last_text);
        b.forgetAllowed();
        b.* = undefined;
    }

    pub fn surface(b: *Bridge) agent.Surface {
        return .{
            .ctx = b,
            .onEventFn = onEvent,
            .onToolStartFn = onToolStart,
            .onToolResultFn = onToolResult,
            .onToolFinishFn = onToolFinish,
            .onUsageFn = onUsage,
            .askPermissionFn = askPermission,
            .onNoticeFn = onNotice,
            .onHookNoticeFn = onHookNotice,
            .onCompactingFn = onCompacting,
            .onCompactedFn = onCompacted,
            .onCompactionUsageFn = onCompactionUsage,
            .onChildFn = onChild,
            .asker = .{ .ctx = b, .askFn = askQuestion },
        };
    }

    // ------------------------------------------------------------ main task

    /// Moves everything reported so far to `out`, in order; the caller frees each item. Returns
    /// how the turn ended once it has, after its last item.
    pub fn drain(b: *Bridge, out: *std.ArrayList(Item)) !?Outcome {
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        try out.appendSlice(b.gpa, b.items.items);
        b.items.clearRetainingCapacity();
        b.bytes = 0;
        defer b.ended = null;
        return b.ended;
    }

    /// Answers the request `seq`. False when nobody waits for it any more, and for a `text` to
    /// a permission request, which goes on waiting.
    pub fn answer(b: *Bridge, seq: u64, a: Answer) !bool {
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        const w = b.waiting orelse return false;
        if (w.seq != seq or b.given != null) return false;
        if (w.kind == .permission and a == .text) return false;
        b.given = if (a == .text) .{ .text = try b.gpa.dupe(u8, a.text) } else a;
        b.answered.set(b.io);
        return true;
    }

    // ------------------------------------------------------------ turn's task

    /// The last call for a turn.
    pub fn turnEnded(b: *Bridge, o: Outcome) void {
        b.forgetAllowed(); // its call may not have ended
        b.mutex.lockUncancelable(b.io);
        b.ended = o;
        b.mutex.unlock(b.io);
        b.wake.f(b.wake.ctx);
    }

    fn of(ctx: *anyopaque) *Bridge {
        return @ptrCast(@alignCast(ctx));
    }

    fn onEvent(ctx: *anyopaque, ev: gateway.Event) anyerror!void {
        const b = of(ctx);
        var item = b.new();
        errdefer item.deinit();
        const a = item.arena.allocator();
        item.what = switch (ev) {
            .text_delta => |t| return b.pushText(t),
            .reasoning_delta => .thinking,
            .finish => |f| .{ .reply_end = if (f.cutOff()) |why| try a.dupe(u8, why) else null },
            .retry => |r| .{ .retry = .{ .attempt = r.attempt, .delay_ms = r.delay_ms, .reason = try dupeCut(a, r.reason) } },
            .failure => |f| .{ .failure = try dupeCut(a, f.message) },
            .tool_call_start, .tool_call_delta, .tool_call_end, .usage => return,
        };
        try b.push(&item);
    }

    fn onToolStart(ctx: *anyopaque, call: chat.ToolCall) anyerror!void {
        const b = of(ctx);
        var item = b.new();
        errdefer item.deinit();
        const a = item.arena.allocator();
        item.what = .{ .tool_start = .{ .id = try a.dupe(u8, call.id), .name = try dupeCut(a, call.name), .arg = try mainArg(b, a, call) } };
        try b.push(&item);
    }

    fn onToolResult(_: *anyopaque, _: chat.ToolResult) anyerror!void {}

    /// May run on several tasks at once. Out of memory, the card is missing; the result is safe.
    fn onToolFinish(ctx: *anyopaque, call: chat.ToolCall, r: chat.ToolResult, elapsed_ms: u64, shown: tools.Shown) void {
        const b = of(ctx);
        // Only calls that ask have changes, and those run alone. A later call may have the same
        // id, so they go with the first one that ends.
        const own = if (b.allowed) |x| std.mem.eql(u8, x.id, call.id) else false;
        defer if (own) b.forgetAllowed();
        var item = b.new();
        b.toolEnd(&item, call, r, elapsed_ms, shown) catch item.deinit();
    }

    fn toolEnd(b: *Bridge, item: *Item, call: chat.ToolCall, r: chat.ToolResult, elapsed_ms: u64, shown: tools.Shown) !void {
        const a = item.arena.allocator();
        const handle = tools.outputHandle(r.content);
        const most: usize = if (handle == null) max_output_bytes else max_stored_output_bytes;
        item.what = .{
            .tool_end = .{
                .id = try a.dupe(u8, call.id),
                .handle = if (handle) |h| try a.dupe(u8, h) else null,
                .card = .{
                    .name = try dupeCut(a, call.name),
                    .arg = try mainArg(b, a, call),
                    .status = r.status,
                    .elapsed_ms = elapsed_ms,
                    .content = try a.dupe(u8, r.content[0..@min(r.content.len, most)]),
                    // LA R1: one printable line of at most 64 bytes, and the paths, in the item.
                    .summary = try picker.oneLine(a, tools.summary.cut(shown.summary)),
                    .change = try dupeChange(a, shown.change),
                },
            },
        };
        if (b.allowed) |x| if (std.mem.eql(u8, x.id, call.id)) {
            const files = try a.alloc(cards.Changes.File, x.changes.files.len);
            for (files, x.changes.files) |*to, f| {
                const lines = try a.dupe(@TypeOf(f.lines[0]), f.lines);
                for (lines) |*l| l.text = try a.dupe(u8, l.text);
                to.* = .{ .title = try a.dupe(u8, f.title), .lines = lines };
            }
            item.what.tool_end.card.changes = .{ .files = files, .hidden = x.changes.hidden };
        };
        try b.push(item);
    }

    fn onUsage(ctx: *anyopaque, record: chat.Usage, context_tokens: u64) void {
        const b = of(ctx);
        var item = b.new();
        item.what = .{ .usage = .{ .record = record, .context_tokens = context_tokens } };
        b.push(&item) catch item.deinit();
    }

    fn onNotice(ctx: *anyopaque, text: []const u8) void {
        const b = of(ctx);
        var item = b.new();
        item.what = .{ .notice = dupeCut(item.arena.allocator(), text) catch return item.deinit() };
        b.push(&item) catch item.deinit();
    }

    fn onHookNotice(ctx: *anyopaque, text: []const u8) void {
        const b = of(ctx);
        var item = b.new();
        item.what = .{ .hook_notice = dupeCut(item.arena.allocator(), text) catch return item.deinit() };
        b.push(&item) catch item.deinit();
    }

    fn onCompacting(ctx: *anyopaque) void {
        const b = of(ctx);
        var item = b.new();
        item.what = .compacting;
        b.push(&item) catch item.deinit();
    }

    fn onCompacted(ctx: *anyopaque, c: agent.surface.Compacted) void {
        const b = of(ctx);
        var item = b.new();
        const a = item.arena.allocator();
        const model = dupeCut(a, c.model) catch return item.deinit();
        const fallback = if (c.fallback) |f| dupeCut(a, f) catch return item.deinit() else null;
        item.what = .{ .compacted = .{ .before = c.before, .after = c.after, .model = model, .fallback = fallback } };
        b.push(&item) catch item.deinit();
    }

    fn onCompactionUsage(ctx: *anyopaque, model: []const u8, record: chat.Usage) void {
        const b = of(ctx);
        var item = b.new();
        const own = dupeCut(item.arena.allocator(), model) catch return item.deinit();
        item.what = .{ .usage = .{ .record = record, .context_tokens = 0, .model = own } };
        b.push(&item) catch item.deinit();
    }

    /// M3b R24: may run on several children's tasks at once. Out of memory, the line is missing.
    fn onChild(ctx: *anyopaque, task_id: []const u8, call: chat.ToolCall, status: chat.ToolStatus) void {
        const b = of(ctx);
        var item = b.new();
        b.childItem(&item, task_id, call, status) catch item.deinit();
    }

    fn childItem(b: *Bridge, item: *Item, task_id: []const u8, call: chat.ToolCall, status: chat.ToolStatus) !void {
        const a = item.arena.allocator();
        item.what = .{ .child = .{ .task_id = try a.dupe(u8, task_id), .line = try task_cards.childLine(a, call.name, try mainArg(b, a, call), status) } };
        try b.push(item);
    }

    fn askPermission(ctx: *anyopaque, q: agent.Ask) agent.Decision {
        const b = of(ctx);
        // A cancel is reported once, and any wait uses it up, even an allocator's lock. Only
        // `wait` lets it through; one that comes later stays for the turn.
        const was = b.io.swapCancelProtection(.blocked);
        defer _ = b.io.swapCancelProtection(was);
        // M3b R23: a child's call may run beside others; `allowed` is for the parent's alone.
        const own = q.label.len == 0;
        if (own) b.forgetAllowed();
        const a = b.permission(q) catch |e| {
            // Without memory for the question nobody can allow the call.
            if (e == error.Canceled) b.cancel.store(true, .release);
            return .deny;
        };
        const decision: agent.Decision = switch (a) {
            .allow => .allow,
            .allow_session => .allow_session,
            .allow_project => .allow_project,
            .deny, .text => return .deny,
        };
        if (own) if (q.preview) |p| b.rememberAllowed(q.call.id, p) catch {};
        return decision;
    }

    fn permission(b: *Bridge, q: agent.Ask) !Answer {
        try b.pushPermission(q);
        return b.wait();
    }

    fn pushPermission(b: *Bridge, q: agent.Ask) !void {
        var item = b.new();
        errdefer item.deinit();
        const a = item.arena.allocator();
        item.what = .{ .permission = .{
            .seq = b.request(.permission),
            .call = .{ .id = try a.dupe(u8, q.call.id), .name = try a.dupe(u8, q.call.name), .args_json = try a.dupe(u8, q.call.args_json) },
            .reason = try a.dupe(u8, q.reason),
            .label = try a.dupe(u8, q.label),
            .session = if (q.session) |t| try a.dupe(u8, t) else null,
            .project = if (q.project) |t| try a.dupe(u8, t) else null,
            .preview = if (q.preview) |p| copy: {
                const files = try a.dupe(tools.preview_mod.File, p.files);
                for (files) |*f| inline for (.{ "path", "to", "real", "real_to", "old", "new" }) |n| {
                    @field(f, n) = try a.dupe(u8, @field(f, n));
                };
                break :copy .{ .files = files, .texts = p.texts };
            } else null,
        } };
        try b.push(&item);
    }

    fn askQuestion(ctx: *anyopaque, text: []const u8, options: []const []const u8) anyerror![]const u8 {
        const b = of(ctx);
        // As in `askPermission`.
        const was = b.io.swapCancelProtection(.blocked);
        defer _ = b.io.swapCancelProtection(was);
        try b.pushQuestion(text, options);
        const a = try b.wait();
        b.gpa.free(b.last_text);
        b.last_text = if (a == .text) @constCast(a.text) else &.{};
        return b.last_text;
    }

    fn pushQuestion(b: *Bridge, text: []const u8, options: []const []const u8) !void {
        var item = b.new();
        errdefer item.deinit();
        const a = item.arena.allocator();
        const list = try a.alloc([]const u8, options.len);
        for (list, options) |*to, o| to.* = try a.dupe(u8, o);
        item.what = .{ .question = .{ .seq = b.request(.question), .text = try a.dupe(u8, text), .options = list } };
        try b.push(&item);
    }

    /// The number of a new request. Only one waits at a time.
    fn request(b: *Bridge, kind: Kind) u64 {
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        b.answered.reset();
        b.seq += 1;
        b.waiting = .{ .seq = b.seq, .kind = kind };
        return b.seq;
    }

    /// The answer to the last `request`. `error.Canceled` when the turn was cancelled meanwhile.
    /// Unblocks the cancel of the task, only for the wait itself.
    fn wait(b: *Bridge) error{Canceled}!Answer {
        while (!b.cancel.load(.acquire)) {
            const was = b.io.swapCancelProtection(.unblocked);
            const got = b.answered.waitTimeout(b.io, .{ .duration = .{ .raw = .fromMilliseconds(wait_slice_ms), .clock = .awake } });
            _ = b.io.swapCancelProtection(was);
            got catch |e| switch (e) {
                error.Timeout => continue,
                error.Canceled => break,
            };
            // Under one lock, or a second answer could come in between.
            b.mutex.lockUncancelable(b.io);
            defer b.mutex.unlock(b.io);
            defer b.given = null;
            b.waiting = null;
            return b.given.?;
        }
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        b.waiting = null;
        b.dropGiven();
        return error.Canceled;
    }

    fn dropGiven(b: *Bridge) void {
        if (b.given) |g| if (g == .text) b.gpa.free(g.text);
        b.given = null;
    }

    fn rememberAllowed(b: *Bridge, id: []const u8, p: tools.Preview) !void {
        var arena = std.heap.ArenaAllocator.init(b.gpa);
        errdefer arena.deinit();
        const summary = try cards.changes(b.gpa, arena.allocator(), p);
        const own = try b.gpa.dupe(u8, id);
        b.allowed = .{ .id = own, .arena = arena, .changes = summary };
    }

    fn forgetAllowed(b: *Bridge) void {
        if (b.allowed) |*x| {
            x.arena.deinit();
            b.gpa.free(x.id);
        }
        b.allowed = null;
    }

    fn new(b: *Bridge) Item {
        return .{ .arena = .init(b.gpa), .what = .thinking };
    }

    /// Takes over `item` unless it fails. Waits while the queue is full, also after a cancel:
    /// the main task goes on draining.
    fn push(b: *Bridge, item: *Item) !void {
        // A wait here must not use up a cancel that the turn has to see.
        const was = b.io.swapCancelProtection(.blocked);
        defer _ = b.io.swapCancelProtection(was);
        item.size = item.allocated();
        while (!try b.tryPush(item)) b.pause();
        b.wake.f(b.wake.ctx);
    }

    /// Adds `text` to the last item if that has room, and else as an item of its own. Copies
    /// nothing while the queue is full.
    fn pushText(b: *Bridge, text: []const u8) !void {
        if (text.len == 0) return;
        const was = b.io.swapCancelProtection(.blocked);
        defer _ = b.io.swapCancelProtection(was);
        const block = @max(text.len, text_block);
        while (true) : (b.pause()) switch (b.joinText(text, block)) {
            .joined => return b.wake.f(b.wake.ctx),
            .new_item => break,
            .full => {},
        };
        var item = b.new();
        errdefer item.deinit();
        const a = item.arena.allocator();
        var list: std.ArrayList(u8) = try .initCapacity(a, block);
        // The arena allocates more than it is asked for; use that too.
        try list.ensureTotalCapacityPrecise(a, item.arena.queryCapacity());
        list.appendSliceAssumeCapacity(text);
        item.what = .{ .text = list };
        try b.push(&item);
    }

    /// Never allocates, so a joined item stays as large as it was counted.
    fn joinText(b: *Bridge, text: []const u8, block: usize) enum { joined, new_item, full } {
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        const n = b.items.items.len;
        if (n == 0) return .new_item;
        const last = &b.items.items[n - 1];
        if (last.what == .text) {
            const list = &last.what.text;
            if (list.capacity - list.items.len >= text.len) {
                list.appendSliceAssumeCapacity(text);
                return .joined;
            }
        }
        // An arena allocates half more than it needs, and a little for itself.
        return if (b.fits(block + block / 2 + 128)) .new_item else .full;
    }

    /// Whether another item of `size` has room. Under `mutex`.
    fn fits(b: *const Bridge, size: usize) bool {
        const n = b.items.items.len;
        return n == 0 or (n < max_items and list_bytes + b.bytes + size <= max_bytes);
    }

    /// Until the main task may have drained. The cancel of the task is blocked.
    fn pause(b: *Bridge) void {
        b.io.sleep(.fromMilliseconds(2), .awake) catch unreachable;
    }

    fn tryPush(b: *Bridge, item: *Item) !bool {
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        const n = b.items.items.len;
        if (n > 0 and item.what == .thinking and b.items.items[n - 1].what == .thinking) {
            item.deinit();
            return true;
        }
        if (!b.fits(item.size)) return false;
        try b.items.ensureTotalCapacityPrecise(b.gpa, max_items);
        b.items.appendAssumeCapacity(item.*);
        b.bytes += item.size;
        return true;
    }
};

fn dupeCut(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    return a.dupe(u8, text[0..@min(text.len, max_message_bytes)]);
}

/// LA R1: `c` with at most `tools.max_change_paths` paths, each in `a`.
fn dupeChange(a: std.mem.Allocator, c: ?tools.Change) !?tools.Change {
    const x = c orelse return null;
    const paths = try a.alloc([]const u8, @min(x.paths.len, tools.max_change_paths));
    for (paths, x.paths[0..paths.len]) |*to, p| to.* = try a.dupe(u8, p);
    return .{ .added = x.added, .removed = x.removed, .paths = paths };
}

/// Parses the arguments outside the item: they can be a whole file.
fn mainArg(b: *Bridge, a: std.mem.Allocator, call: chat.ToolCall) ![]const u8 {
    var scratch = std.heap.ArenaAllocator.init(b.gpa);
    defer scratch.deinit();
    return a.dupe(u8, try cards.mainArg(scratch.allocator(), call));
}

// ---------------------------------------------------------------- tests

const Harness = struct {
    b: Bridge,
    cancel: std.atomic.Value(bool) = .init(false),
    wakes: std.atomic.Value(u32) = .init(0),
    got: std.ArrayList(Item) = .empty,
    ended: ?Outcome = null,

    fn init() !*Harness {
        const h = try std.testing.allocator.create(Harness);
        h.* = .{ .b = undefined };
        h.b = .init(std.testing.allocator, std.testing.io, .{ .ctx = h, .f = wakeUp }, &h.cancel);
        return h;
    }
    fn deinit(h: *Harness) void {
        for (h.got.items) |*i| i.deinit();
        h.got.deinit(std.testing.allocator);
        h.b.deinit();
        std.testing.allocator.destroy(h);
    }
    fn wakeUp(ctx: *anyopaque) void {
        const h: *Harness = @ptrCast(@alignCast(ctx));
        _ = h.wakes.fetchAdd(1, .acq_rel);
    }
    /// Drains until there are `n` items.
    fn until(h: *Harness, n: usize) !void {
        for (0..1000) |_| {
            _ = try h.b.drain(&h.got);
            if (h.got.items.len >= n) return;
            try std.testing.io.sleep(.fromMilliseconds(5), .awake);
        }
        return error.NothingCame;
    }
    fn queued(h: *Harness) struct { items: usize, bytes: usize } {
        h.b.mutex.lockUncancelable(std.testing.io);
        defer h.b.mutex.unlock(std.testing.io);
        return .{ .items = h.b.items.items.len, .bytes = h.b.bytes };
    }
    /// Until the queue holds so much, and then long enough for more to come if it could.
    fn waitFor(h: *Harness, items: usize, bytes: usize) !void {
        for (0..10_000) |_| {
            const q = h.queued();
            if (q.items >= items and q.bytes >= bytes) break;
            try std.testing.io.sleep(.fromMilliseconds(2), .awake);
        } else return error.NeverFilled;
        try std.testing.io.sleep(.fromMilliseconds(100), .awake);
    }
    /// So that a failed test ends.
    fn drainUntilEnd(h: *Harness) void {
        while (h.ended == null) {
            h.ended = h.b.drain(&h.got) catch null;
            std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
        }
    }
};

/// Counts what is allocated.
const CountingAllocator = struct {
    held: std.atomic.Value(usize) = .init(0),
    most: std.atomic.Value(usize) = .init(0),

    fn allocator(c: *CountingAllocator) std.mem.Allocator {
        return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const c: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const p = std.testing.allocator.rawAlloc(len, alignment, ra) orelse return null;
        _ = c.most.fetchMax(c.held.fetchAdd(len, .acq_rel) + len, .acq_rel);
        return p;
    }
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const c: *CountingAllocator = @ptrCast(@alignCast(ctx));
        _ = c.held.fetchSub(memory.len, .acq_rel);
        std.testing.allocator.rawFree(memory, alignment, ra);
    }
};

test "reports come in order; text and reasoning are joined; the end comes last" {
    const h = try Harness.init();
    defer h.deinit();
    const s = h.b.surface();
    for ([_]gateway.Event{ .{ .reasoning_delta = "a" }, .{ .reasoning_delta = "b" }, .{ .text_delta = "x" }, .{ .text_delta = "" }, .{ .text_delta = "y" }, .{ .usage = .{} }, .{ .finish = .length } }) |ev| try s.onEvent(ev);
    const long = try std.testing.allocator.alloc(u8, max_stored_output_bytes + 10);
    defer std.testing.allocator.free(long);
    @memset(long, 'a');
    s.onToolFinish(.{ .id = "1", .name = "read", .args_json = "{\"path\":\"p\"}" }, .{ .call_id = "1", .name = "read", .content = long, .status = .ok }, 7, .{});
    h.b.turnEnded(.{ .status = .done });
    const end = try h.b.drain(&h.got);
    try std.testing.expectEqual(agent.TurnResult.Status.done, end.?.status);
    try std.testing.expectEqual(null, try h.b.drain(&h.got));
    const i = h.got.items;
    try std.testing.expectEqual(@as(usize, 4), i.len);
    try std.testing.expect(i[0].what == .thinking);
    try std.testing.expectEqualStrings("xy", i[1].what.text.items);
    try std.testing.expect(i[2].what.reply_end != null);
    const t = i[3].what.tool_end;
    try std.testing.expectEqualStrings("p", t.card.arg);
    try std.testing.expectEqual(long.len, t.card.content.len); // not stored elsewhere, so whole
    try std.testing.expectEqual(@as(u64, 7), t.card.elapsed_ms);
    try std.testing.expect(h.wakes.load(.acquire) > 0);
}

test "a full queue makes the turn wait, and nothing is lost" {
    const h = try Harness.init();
    defer h.deinit();
    const Producer = struct {
        fn run(b: *Bridge) anyerror!void {
            const big = try std.testing.allocator.alloc(u8, max_bytes + 1);
            defer std.testing.allocator.free(big);
            @memset(big, 'b');
            const s = b.surface();
            try s.onEvent(.{ .text_delta = big }); // larger than the limit: alone
            for (0..3 * max_items) |i| {
                try s.onEvent(.{ .finish = .stop });
                if (i == 10) b.cancel.store(true, .release); // goes on after a cancel
            }
            b.turnEnded(.{ .status = .cancelled });
        }
    };
    var fut = try std.testing.io.concurrent(Producer.run, .{&h.b});
    defer fut.cancel(std.testing.io) catch {};
    defer h.drainUntilEnd(); // a turn that waits for room needs it to end
    // Larger than `max_bytes`, so nothing joins it, and the turn waits.
    try h.waitFor(1, 0);
    try std.testing.expectEqual(@as(usize, 1), h.queued().items);
    _ = try h.b.drain(&h.got);
    try h.waitFor(max_items, 0);
    try std.testing.expectEqual(@as(usize, max_items), h.queued().items);
    for (0..5000) |_| {
        if (try h.b.drain(&h.got)) |o| {
            h.ended = o;
            break;
        }
        try std.testing.io.sleep(.fromMilliseconds(2), .awake);
    } else return error.NeverEnded;
    try std.testing.expectEqual(@as(usize, 3 * max_items + 1), h.got.items.len);
    try std.testing.expectEqual(@as(usize, max_bytes + 1), h.got.items[0].what.text.items.len);
}

test "R14, R16: answers reach the one that asked, and only that one" {
    const h = try Harness.init();
    defer h.deinit();
    const s = h.b.surface();
    const io = std.testing.io;
    const call: chat.ToolCall = .{ .id = "7", .name = "edit", .args_json = "{\"path\":\"f\"}" };
    const preview: tools.Preview = .{ .files = &.{.{ .kind = .changed, .path = "f", .real = "/r", .old = "a\n", .new = "b\n", .replaces = true, .link_only = true }} };

    var ask = try io.concurrent(agent.Surface.askPermission, .{ s, agent.Ask{ .call = call, .preview = preview } });
    try h.until(1);
    const p = h.got.items[0].what.permission;
    try std.testing.expectEqualStrings("b\n", p.preview.?.files[0].new);
    try std.testing.expectEqualStrings("/r", p.preview.?.files[0].real);
    try std.testing.expect(p.preview.?.files[0].replaces and p.preview.?.files[0].link_only);
    try std.testing.expect(!try h.b.answer(p.seq + 1, .allow));
    try std.testing.expect(try h.b.answer(p.seq, .allow));
    try std.testing.expectEqual(agent.Decision.allow, ask.await(io));
    try std.testing.expect(!try h.b.answer(p.seq, .deny)); // too late
    s.onToolFinish(call, .{ .call_id = "7", .name = "edit", .content = "ok", .status = .ok }, 1, .{});
    try h.until(2);
    try std.testing.expectEqual(@as(usize, 2), h.got.items[1].what.tool_end.card.changes.?.files[0].lines.len);

    for ([_][]const u8{ "blue", "red" }) |text| {
        const n = h.got.items.len;
        var q = try io.concurrent(tools.Asker.ask, .{ s.asker.?, "which?", &[_][]const u8{ "red", "blue" } });
        try h.until(n + 1);
        const it = h.got.items[n].what.question;
        try std.testing.expectEqualStrings("blue", it.options[1]);
        try std.testing.expect(try h.b.answer(it.seq, .{ .text = text }));
        try std.testing.expectEqualStrings(text, try q.await(io));
    }
}

test "R14, R18: what would be remembered is shown, its answers reach the turn, and so do notices" {
    const h = try Harness.init();
    defer h.deinit();
    const s = h.b.surface();
    const io = std.testing.io;
    const q: agent.Ask = .{ .call = .{ .id = "1", .name = "shell", .args_json = "{}" }, .reason = "why", .session = "one", .project = "two" };
    for ([_]Answer{ .allow_session, .allow_project }, [_]agent.Decision{ .allow_session, .allow_project }, 0..) |answer, decision, n| {
        var ask = try io.concurrent(agent.Surface.askPermission, .{ s, q });
        try h.until(n + 1);
        const p = h.got.items[n].what.permission;
        try std.testing.expectEqualStrings("why", p.reason);
        try std.testing.expectEqualStrings("one", p.session.?);
        try std.testing.expectEqualStrings("two", p.project.?);
        try std.testing.expect(try h.b.answer(p.seq, answer));
        try std.testing.expectEqual(decision, ask.await(io));
    }
    s.onNotice("told");
    try h.until(3);
    try std.testing.expectEqualStrings("told", h.got.items[2].what.notice);
}

test "R11: a cancel ends the wait for an answer" {
    const h = try Harness.init();
    defer h.deinit();
    const s = h.b.surface();
    const io = std.testing.io;
    var ask = try io.concurrent(agent.Surface.askPermission, .{ s, agent.Ask{ .call = .{ .id = "1", .name = "shell", .args_json = "{}" } } });
    try h.until(1);
    h.cancel.store(true, .release);
    try std.testing.expectEqual(agent.Decision.deny, ask.await(io));
    try std.testing.expect(!try h.b.answer(h.got.items[0].what.permission.seq, .allow));
    try std.testing.expectError(error.Canceled, s.asker.?.ask("q", &.{}));

    // The task itself is cancelled: the turn has to hear of it.
    h.cancel.store(false, .release);
    var again = try io.concurrent(agent.Surface.askPermission, .{ s, agent.Ask{ .call = .{ .id = "1", .name = "shell", .args_json = "{}" } } });
    try h.until(3);
    try std.testing.expectEqual(agent.Decision.deny, again.cancel(io));
    try std.testing.expect(h.cancel.load(.acquire));
}

/// Waits, when armed, in the next allocation, as a debug allocator can; that uses up a cancel of
/// the task when it is not blocked.
const WaitingAllocator = struct {
    armed: std.atomic.Value(bool) = .init(false),
    reached: std.Io.Event = .unset,

    fn allocator(w: *WaitingAllocator) std.mem.Allocator {
        return .{ .ptr = w, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = free } };
    }
    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const w: *WaitingAllocator = @ptrCast(@alignCast(ctx));
        if (w.armed.swap(false, .acq_rel)) {
            w.reached.set(std.testing.io);
            std.testing.io.sleep(.fromMilliseconds(100), .awake) catch {};
        }
        return std.testing.allocator.rawAlloc(len, alignment, ra);
    }
    fn free(_: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
        std.testing.allocator.rawFree(memory, alignment, ra);
    }
};

test "R11: a cancel that comes while a question is prepared or its answer is kept is not lost" {
    const io = std.testing.io;
    const Asks = struct {
        /// Whether the turn hears of the cancel.
        fn permission(h: *Harness) bool {
            const preview: tools.Preview = .{ .files = &.{.{ .kind = .changed, .path = "f", .old = "a\n", .new = "b\n" }} };
            _ = h.b.surface().askPermission(.{ .call = .{ .id = "1", .name = "edit", .args_json = "{}" }, .preview = preview });
            io.checkCancel() catch return true;
            return h.cancel.load(.acquire);
        }
        fn question(h: *Harness) bool {
            _ = h.b.surface().asker.?.ask("q", &.{"a"}) catch |e| return e == error.Canceled;
            return false;
        }
        /// Ends a wait that has lost the cancel, so that the test fails instead of hanging.
        fn giveUp(b: *Bridge) void {
            io.sleep(.fromSeconds(5), .awake) catch return;
            _ = b.answer(1, .deny) catch {};
        }
    };
    inline for (.{ .{ Asks.permission, false }, .{ Asks.permission, true }, .{ Asks.question, false } }) |case| {
        const ask, const answered = case;
        var w: WaitingAllocator = .{};
        const h = try Harness.init();
        defer h.deinit();
        h.b.gpa = w.allocator();
        w.armed.store(!answered, .release);
        var fut = try io.concurrent(ask, .{h});
        defer _ = fut.cancel(io);
        if (answered) {
            while (true) {
                _ = try h.b.drain(&h.got);
                if (h.got.items.len > 0) break;
                try io.sleep(.fromMilliseconds(1), .awake);
            }
            w.armed.store(true, .release);
            try std.testing.expect(try h.b.answer(1, .allow));
        }
        try w.reached.wait(io);
        var late = try io.concurrent(Asks.giveUp, .{&h.b});
        defer late.cancel(io);
        try std.testing.expect(fut.cancel(io));
    }
}

test "joined text stays within max_bytes, counted as allocated" {
    const total = max_bytes + (1 << 20);
    const Producer = struct {
        fn letter(i: usize) u8 {
            return @intCast('a' + i % 23);
        }
        fn run(b: *Bridge, step: usize) anyerror!void {
            defer b.turnEnded(.{ .status = .done });
            const text = try std.testing.allocator.alloc(u8, step);
            defer std.testing.allocator.free(text);
            var sent: usize = 0;
            while (sent < total) : (sent += text.len) {
                for (text, sent..) |*c, i| c.* = letter(i);
                try b.surface().onEvent(.{ .text_delta = text });
            }
        }
    };
    for ([_]usize{ 1, 4096, 100_000 }) |step| {
        var count: CountingAllocator = .{};
        const h = try Harness.init();
        defer h.deinit();
        h.b.gpa = count.allocator();
        var fut = try std.testing.io.concurrent(Producer.run, .{ &h.b, step });
        defer fut.cancel(std.testing.io) catch {};
        defer h.drainUntilEnd();
        try h.waitFor(1, max_bytes - 2 * max_items * @sizeOf(Item) - 200_000);
        errdefer std.debug.print("deltas of {d}: {d} bytes allocated, {d} items\n", .{ step, count.most.load(.acquire), h.queued().items });
        try std.testing.expect(count.most.load(.acquire) <= max_bytes);
        h.drainUntilEnd();
        var n: usize = 0;
        for (h.got.items) |i| for (i.what.text.items) |c| {
            if (c != Producer.letter(n)) return error.WrongText;
            n += 1;
        };
        try std.testing.expectEqual((total + step - 1) / step * step, n);
    }
}

test "a call that uses an earlier call's id does not get its diff" {
    const io = std.testing.io;
    const preview: tools.Preview = .{ .files = &.{.{ .kind = .changed, .path = "f", .old = "a\n", .new = "b\n" }} };
    const edit: chat.ToolCall = .{ .id = "call_0", .name = "edit", .args_json = "{}" };
    const read: chat.ToolCall = .{ .id = "call_0", .name = "read", .args_json = "{}" };
    const End = enum { done, cancelled, turn_failed };
    for (std.enums.values(End)) |end| {
        const h = try Harness.init();
        defer h.deinit();
        const s = h.b.surface();
        var ask = try io.concurrent(agent.Surface.askPermission, .{ s, agent.Ask{ .call = edit, .preview = preview } });
        try h.until(1);
        try std.testing.expect(try h.b.answer(1, .allow));
        try std.testing.expectEqual(agent.Decision.allow, ask.await(io));
        switch (end) {
            .done => s.onToolFinish(edit, .{ .call_id = "call_0", .name = "edit", .content = "ok", .status = .ok }, 1, .{}),
            .cancelled => s.onToolFinish(edit, .{ .call_id = "call_0", .name = "edit", .content = "", .status = .cancelled }, 0, .{}),
            // The allowed call never reports its end.
            .turn_failed => h.b.turnEnded(.{ .err = error.OutOfMemory }),
        }
        s.onToolFinish(read, .{ .call_id = "call_0", .name = "read", .content = "text", .status = .ok }, 1, .{});
        _ = try h.b.drain(&h.got);
        const last = h.got.items[h.got.items.len - 1].what.tool_end.card;
        try std.testing.expectEqualStrings("read", last.name);
        try std.testing.expectEqual(null, last.changes);
    }
}

test "a permission request takes no text" {
    const h = try Harness.init();
    defer h.deinit();
    const io = std.testing.io;
    var ask = try io.concurrent(agent.Surface.askPermission, .{ h.b.surface(), agent.Ask{ .call = .{ .id = "1", .name = "shell", .args_json = "{}" } } });
    defer _ = ask.cancel(io);
    try h.until(1);
    try std.testing.expect(!try h.b.answer(1, .{ .text = "yes" }));
    try std.testing.expect(try h.b.answer(1, .allow)); // still waits
    try std.testing.expectEqual(agent.Decision.allow, ask.await(io));
}

test "a request takes one answer, also while it ends" {
    const h = try Harness.init();
    defer h.deinit();
    const io = std.testing.io;
    const Ask = struct {
        fn go(s: agent.Surface, done: *std.atomic.Value(bool)) agent.Decision {
            defer done.store(true, .release);
            return s.askPermission(.{ .call = .{ .id = "1", .name = "shell", .args_json = "{}" } });
        }
    };
    for (1..200) |seq| {
        var done: std.atomic.Value(bool) = .init(false);
        var ask = try io.concurrent(Ask.go, .{ h.b.surface(), &done });
        defer _ = ask.cancel(io);
        try h.until(seq);
        try std.testing.expect(try h.b.answer(seq, .allow));
        while (!done.load(.acquire)) try std.testing.expect(!try h.b.answer(seq, .deny));
    }
}

test "R16: each of two questions in one reply keeps its own answer" {
    const auth = @import("../auth/auth.zig");
    const config = @import("../config/config.zig");
    const session = @import("../session/session.zig");
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "script.jsonl", .data =
        \\{"tool_calls":[{"name":"question","args":{"question":"first?"}},{"name":"question","args":{"question":"second?"}}]}
        \\{"text":"done"}
        \\
    });
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env: std.process.Environ.Map = .init(a);
    try env.put("CX_HOME", base);
    try env.put("CX_NO_KEYCHAIN", "1");
    try env.put("CX_FAKE_SCRIPT", try std.fs.path.join(a, &.{ base, "script.jsonl" }));
    try env.put("CX_FAKE_LOG", try std.fs.path.join(a, &.{ base, "fake.log" }));
    const cfg: config.Config = .{ .model = "fake/m" };
    var net = try shared.net.Client.init(gpa, io, &env);
    defer net.deinit();
    var creds = auth.credentials.Credentials.init(gpa, io, &env, base, &cfg, &net);
    defer creds.deinit();
    var gw = gateway.Gateway.init(gpa, io, &env, &cfg, &net, &creds);
    defer gw.deinit();
    var store = session.Store.init(gpa, io, base);
    const sess = try store.create(base, "fake/m");
    defer sess.close();
    var state = tools.State.init(gpa);
    defer state.deinit(io);
    const registry = tools.Registry.init(&tools.meta_tools.list);
    var perms: permissions.State = .init(gpa, io, .{ .home = base, .places = try tools.targets.places(a, io, &env, base) });
    defer perms.deinit();
    var history: std.ArrayList(chat.Message) = .empty;
    var gauge: chat.Gauge = .{};

    const h = try Harness.init();
    defer h.deinit();
    var t: agent.Turn = .{
        .gpa = gpa,
        .io = io,
        .env = &env,
        .cfg = &cfg,
        .gw = &gw,
        .registry = &registry,
        .session = sess,
        .history = &history,
        .history_arena = a,
        .surface = h.b.surface(),
        .cancel = &h.cancel,
        .model_ref = "fake/m",
        .root = base,
        .cwd = base,
        .yes = false,
        .tool_state = &state,
        .permissions = &perms,
        .net = &net,
        .gauge = &gauge,
    };
    const answers = [_][]const u8{ "the-first-answer-is-blue", "the-second-answer-is-red" };
    var fut = try io.concurrent(agent.runTurn, .{ &t, "go" });
    defer _ = fut.cancel(io) catch {};
    for (answers) |text| {
        const seq = asked: for (0..2000) |_| {
            _ = try h.b.drain(&h.got);
            for (h.got.items) |*i| if (i.what == .question) {
                const seq = i.what.question.seq;
                i.what = .thinking; // seen
                break :asked seq;
            };
            try io.sleep(.fromMilliseconds(5), .awake);
        } else return error.NothingAsked;
        try std.testing.expect(try h.b.answer(seq, .{ .text = text }));
    }
    try std.testing.expectEqual(agent.TurnResult.Status.done, (try fut.await(io)).status);

    var n: usize = 0;
    for (history.items) |m| if (m.tool_result) |r| {
        try std.testing.expectEqualStrings(answers[n], r.content);
        n += 1;
    };
    try std.testing.expectEqual(answers.len, n);
    const sent = try tmp.dir.readFileAlloc(io, "fake.log", a, .limited(1 << 20));
    for (answers) |text| try std.testing.expect(std.mem.indexOf(u8, sent, text) != null);
}

test "M3b R24: a child's finished call is a line for its task" {
    const h = try Harness.init();
    defer h.deinit();
    const s = h.b.surface();
    s.onChild("call_1", .{ .id = "x", .name = "read", .args_json = "{\"path\":\"a.zig\"}" }, .ok);
    try h.until(1);
    const c = h.got.items[0].what.child;
    try std.testing.expectEqualStrings("call_1", c.task_id);
    try std.testing.expectEqualStrings("✓ read  a.zig", c.line);
}

test "M3b R23: two children ask one after the other, each with its label, and leave allowed alone" {
    const subagent = @import("../subagent/subagent.zig");
    const ChildSurface = subagent.child_surface.ChildSurface;
    const h = try Harness.init();
    defer h.deinit();
    const io = std.testing.io;
    var shared_: subagent.child_surface.Shared = .{ .parent = h.b.surface(), .parent_session = undefined };
    var one: ChildSurface = .{ .gpa = std.testing.allocator, .io = io, .shared = &shared_, .task_id = "c1", .label = "explore · One: ", .model = "fake/m" };
    defer one.deinit();
    var two: ChildSurface = .{ .gpa = std.testing.allocator, .io = io, .shared = &shared_, .task_id = "c2", .label = "general · Two: ", .model = "fake/m" };
    defer two.deinit();
    const call: chat.ToolCall = .{ .id = "1", .name = "shell", .args_json = "{}" };
    var a1 = try io.concurrent(agent.Surface.askPermission, .{ one.surface(), agent.Ask{ .call = call } });
    var a2 = try io.concurrent(agent.Surface.askPermission, .{ two.surface(), agent.Ask{ .call = call } });
    try h.until(1);
    // The other one waits for the lock: no second question until the first is answered.
    try std.testing.expectEqual(@as(usize, 1), h.got.items.len);
    const first = h.got.items[0].what.permission;
    try std.testing.expect(try h.b.answer(first.seq, .allow));
    try h.until(2);
    const second = h.got.items[1].what.permission;
    try std.testing.expect(!std.mem.eql(u8, first.label, second.label));
    try std.testing.expect(try h.b.answer(second.seq, .deny));
    const d1 = a1.await(io);
    const d2 = a2.await(io);
    // Whichever asked first got `allow`.
    try std.testing.expect((d1 == .allow) != (d2 == .allow));
    try std.testing.expect(h.b.allowed == null);
}
