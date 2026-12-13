//! Between the task that runs a turn and the main task, which owns the terminal. The turn's
//! task reports through an `agent.Surface`; the main task takes what was reported with `drain`
//! and answers questions with `answer`.
//!
//! The queue is bounded, and a full one makes the turn wait. So the main task must never wait
//! for the turn without draining.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const agent = @import("../agent/agent.zig");
const gateway = @import("../gateway/gateway.zig");
const tools = @import("../tools/tools.zig");
const cards = @import("cards.zig");
const chat = shared.chat;

pub const max_items = 1024;
pub const max_bytes = 4 << 20;
/// Of a result whose whole output is stored in the session.
pub const max_stored_output_bytes = 64 << 10;
/// Of any other result; also the most that Ctrl-O prints.
pub const max_output_bytes = 8 << 20;
const max_message_bytes = 4096;
const wait_slice_ms = 50;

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
    tool_start: struct { id: []const u8, name: []const u8, arg: []const u8 },
    tool_end: ToolEnd,
    usage: struct { record: chat.Usage, context_tokens: u64 },
    /// Waits for `answer` with this `seq`.
    permission: struct { seq: u64, call: chat.ToolCall, preview: ?tools.Preview },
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
};

pub const Outcome = union(enum) {
    status: agent.TurnResult.Status,
    /// `runTurn` failed: the session could not be written, or no memory.
    err: anyerror,
};

pub const Answer = union(enum) { allow, deny, text: []const u8 };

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
    bytes: usize = 0,
    ended: ?Outcome = null,
    seq: u64 = 0,
    /// The request that waits for an answer.
    waiting: ?u64 = null,
    given: ?Answer = null,
    // Of the turn's task:
    /// Reset only while nobody waits for it.
    answered: std.Io.Event = .unset,
    /// Kept for the tool that asked; freed at the next question.
    last_text: []u8 = &.{},
    /// The changes of the call that was allowed last, for its card.
    allowed: ?struct { id: []u8, arena: std.heap.ArenaAllocator, changes: cards.Changes } = null,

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

    /// Answers the request `seq`. False when nobody waits for it any more.
    pub fn answer(b: *Bridge, seq: u64, a: Answer) !bool {
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        if (b.waiting != seq or b.given != null) return false;
        b.given = if (a == .text) .{ .text = try b.gpa.dupe(u8, a.text) } else a;
        b.answered.set(b.io);
        return true;
    }

    // ------------------------------------------------------------ turn's task

    /// The last call for a turn.
    pub fn turnEnded(b: *Bridge, o: Outcome) void {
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
            .text_delta => |t| if (t.len == 0) return else text: {
                var list: std.ArrayList(u8) = .empty;
                try list.appendSlice(a, t);
                break :text .{ .text = list };
            },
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
    fn onToolFinish(ctx: *anyopaque, call: chat.ToolCall, r: chat.ToolResult, elapsed_ms: u64) void {
        const b = of(ctx);
        var item = b.new();
        b.toolEnd(&item, call, r, elapsed_ms) catch item.deinit();
    }

    fn toolEnd(b: *Bridge, item: *Item, call: chat.ToolCall, r: chat.ToolResult, elapsed_ms: u64) !void {
        const a = item.arena.allocator();
        const handle = tools.outputHandle(r.content);
        const most: usize = if (handle == null) max_output_bytes else max_stored_output_bytes;
        item.what = .{ .tool_end = .{
            .id = try a.dupe(u8, call.id),
            .handle = if (handle) |h| try a.dupe(u8, h) else null,
            .card = .{
                .name = try dupeCut(a, call.name),
                .arg = try mainArg(b, a, call),
                .status = r.status,
                .elapsed_ms = elapsed_ms,
                .content = try a.dupe(u8, r.content[0..@min(r.content.len, most)]),
            },
        } };
        // Only calls that ask have one, and those run alone.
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

    fn askPermission(ctx: *anyopaque, call: chat.ToolCall, preview: ?tools.Preview) agent.Decision {
        const b = of(ctx);
        // A cancel is reported once, and any wait uses it up, even an allocator's lock. Only
        // `wait` lets it through; one that comes later stays for the turn.
        const was = b.io.swapCancelProtection(.blocked);
        defer _ = b.io.swapCancelProtection(was);
        b.forgetAllowed();
        const a = b.permission(call, preview) catch |e| {
            // Without memory for the question nobody can allow the call.
            if (e == error.Canceled) b.cancel.store(true, .release);
            return .deny;
        };
        if (a != .allow) return .deny;
        if (preview) |p| b.rememberAllowed(call.id, p) catch {};
        return .allow;
    }

    fn permission(b: *Bridge, call: chat.ToolCall, preview: ?tools.Preview) !Answer {
        try b.pushPermission(call, preview);
        return b.wait();
    }

    fn pushPermission(b: *Bridge, call: chat.ToolCall, preview: ?tools.Preview) !void {
        var item = b.new();
        errdefer item.deinit();
        const a = item.arena.allocator();
        item.what = .{ .permission = .{
            .seq = b.request(),
            .call = .{ .id = try a.dupe(u8, call.id), .name = try a.dupe(u8, call.name), .args_json = try a.dupe(u8, call.args_json) },
            .preview = if (preview) |p| copy: {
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
        item.what = .{ .question = .{ .seq = b.request(), .text = try a.dupe(u8, text), .options = list } };
        try b.push(&item);
    }

    /// The number of a new request. Only one waits at a time.
    fn request(b: *Bridge) u64 {
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        b.answered.reset();
        b.seq += 1;
        b.waiting = b.seq;
        return b.seq;
    }

    /// The answer to the last `request`. `error.Canceled` when the turn was cancelled meanwhile.
    /// Unblocks the cancel of the task, only for the wait itself.
    fn wait(b: *Bridge) error{Canceled}!Answer {
        defer {
            b.mutex.lockUncancelable(b.io);
            b.waiting = null;
            b.dropGiven();
            b.mutex.unlock(b.io);
        }
        while (!b.cancel.load(.acquire)) {
            const was = b.io.swapCancelProtection(.unblocked);
            const got = b.answered.waitTimeout(b.io, .{ .duration = .{ .raw = .fromMilliseconds(wait_slice_ms), .clock = .awake } });
            _ = b.io.swapCancelProtection(was);
            got catch |e| switch (e) {
                error.Timeout => continue,
                error.Canceled => return error.Canceled,
            };
            b.mutex.lockUncancelable(b.io);
            defer b.mutex.unlock(b.io);
            defer b.given = null;
            return b.given.?;
        }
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
        item.size = item.arena.queryCapacity();
        while (!try b.tryPush(item)) b.io.sleep(.fromMilliseconds(2), .awake) catch unreachable; // blocked
        b.wake.f(b.wake.ctx);
    }

    fn tryPush(b: *Bridge, item: *Item) !bool {
        b.mutex.lockUncancelable(b.io);
        defer b.mutex.unlock(b.io);
        const n = b.items.items.len;
        if (n > 0 and b.bytes + item.size > max_bytes) return false;
        if (n > 0) {
            const last = &b.items.items[n - 1];
            if (item.what == .thinking and last.what == .thinking) {
                item.deinit();
                return true;
            }
            if (item.what == .text and last.what == .text) {
                const before = last.arena.queryCapacity();
                try last.what.text.appendSlice(last.arena.allocator(), item.what.text.items);
                b.bytes += last.arena.queryCapacity() - before;
                item.deinit();
                return true;
            }
        }
        if (n == max_items) return false;
        try b.items.append(b.gpa, item.*);
        b.bytes += item.size;
        return true;
    }
};

fn dupeCut(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    return a.dupe(u8, text[0..@min(text.len, max_message_bytes)]);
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
};

test "reports come in order; text and reasoning are joined; the end comes last" {
    const h = try Harness.init();
    defer h.deinit();
    const s = h.b.surface();
    for ([_]gateway.Event{ .{ .reasoning_delta = "a" }, .{ .reasoning_delta = "b" }, .{ .text_delta = "x" }, .{ .text_delta = "" }, .{ .text_delta = "y" }, .{ .usage = .{} }, .{ .finish = .length } }) |ev| try s.onEvent(ev);
    const long = try std.testing.allocator.alloc(u8, max_stored_output_bytes + 10);
    defer std.testing.allocator.free(long);
    @memset(long, 'a');
    s.onToolFinish(.{ .id = "1", .name = "read", .args_json = "{\"path\":\"p\"}" }, .{ .call_id = "1", .name = "read", .content = long, .status = .ok }, 7);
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
    for (0..5000) |_| {
        if (try h.b.drain(&h.got)) |_| break;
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

    var ask = try io.concurrent(agent.Surface.askPermission, .{ s, call, preview });
    try h.until(1);
    const p = h.got.items[0].what.permission;
    try std.testing.expectEqualStrings("b\n", p.preview.?.files[0].new);
    try std.testing.expectEqualStrings("/r", p.preview.?.files[0].real);
    try std.testing.expect(p.preview.?.files[0].replaces and p.preview.?.files[0].link_only);
    try std.testing.expect(!try h.b.answer(p.seq + 1, .allow));
    try std.testing.expect(try h.b.answer(p.seq, .allow));
    try std.testing.expectEqual(agent.Decision.allow, ask.await(io));
    try std.testing.expect(!try h.b.answer(p.seq, .deny)); // too late
    s.onToolFinish(call, .{ .call_id = "7", .name = "edit", .content = "ok", .status = .ok }, 1);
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

test "R11: a cancel ends the wait for an answer" {
    const h = try Harness.init();
    defer h.deinit();
    const s = h.b.surface();
    const io = std.testing.io;
    var ask = try io.concurrent(agent.Surface.askPermission, .{ s, chat.ToolCall{ .id = "1", .name = "shell", .args_json = "{}" }, null });
    try h.until(1);
    h.cancel.store(true, .release);
    try std.testing.expectEqual(agent.Decision.deny, ask.await(io));
    try std.testing.expect(!try h.b.answer(h.got.items[0].what.permission.seq, .allow));
    try std.testing.expectError(error.Canceled, s.asker.?.ask("q", &.{}));

    // The task itself is cancelled: the turn has to hear of it.
    h.cancel.store(false, .release);
    var again = try io.concurrent(agent.Surface.askPermission, .{ s, chat.ToolCall{ .id = "1", .name = "shell", .args_json = "{}" }, null });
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
            _ = h.b.surface().askPermission(.{ .id = "1", .name = "edit", .args_json = "{}" }, preview);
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
