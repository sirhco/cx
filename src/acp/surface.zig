//! One turn's `agent.Surface` in `cx acp` (M3c R6, R7, R11): the turn's text, tool cards, plan,
//! child lines and notes as `session/update`s; permission questions and the `question` tool's
//! choices as `session/request_permission`. `onToolFinish` and `onChild` run from several tasks,
//! so the surface's state is under `mutex`; a question is never asked while holding it.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const agent = @import("../agent/agent.zig");
const gateway = @import("../gateway/gateway.zig");
const tools = @import("../tools/tools.zig");
const wire = @import("wire.zig");
const kinds = @import("kinds.zig");
const permission = @import("permission.zig");
const server = @import("server.zig");
const chat = shared.chat;

pub const max_output_bytes = 64 * 1024;
pub const max_child_bytes = 16 * 1024;
/// The diffs kept for final updates, in all. Past it, a call's final update has no diff; its
/// question showed it.
pub const max_diff_bytes = 4 * 1024 * 1024;
const max_failure_bytes = 1024;

pub const Options = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    client: server.Client,
    /// stderr: warnings (R6, last item).
    diag: *server.Out,
    session_id: []const u8,
    /// The session's folder: relative paths in cards are taken from it.
    cwd: []const u8,
    /// The first part of every `toolCallId` (R6).
    turn_no: u32,
    /// The session's todo list (`plan`).
    todos: *tools.TodoList,
    /// The session's flag: set, questions deny or skip without being sent (R12).
    cancel: *std.atomic.Value(bool),
};

pub const TurnSurface = struct {
    o: Options,
    mutex: std.Io.Mutex = .init,
    /// What lives for the turn: the maps' keys and values, and answers to questions.
    arena: std.heap.ArenaAllocator,
    /// `toolCallId`s whose `tool_call` was sent.
    announced: std.StringHashMapUnmanaged(void) = .empty,
    /// The diffs a question showed, by `toolCallId`, for the final update (R6). An entry goes
    /// when that update is sent; `diff_bytes` counts what they hold.
    diffs: std.StringHashMapUnmanaged(*Kept) = .empty,
    diff_bytes: usize = 0,
    /// The agent of each `task` call, by `toolCallId`.
    task_agents: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// The child lines of each `task` call, by `toolCallId`.
    child_lines: std.StringHashMapUnmanaged(std.ArrayList(u8)) = .empty,
    /// The `toolCallId` of the running `question` call (R11).
    question_id: ?[]const u8 = null,
    failure_buf: [max_failure_bytes]u8 = undefined,
    failure_len: usize = 0,
    failed: bool = false,

    pub fn init(o: Options) TurnSurface {
        return .{ .o = o, .arena = .init(o.gpa) };
    }

    pub fn deinit(s: *TurnSurface) void {
        var it = s.diffs.valueIterator();
        while (it.next()) |k| k.*.release(s.o.gpa);
        s.arena.deinit();
    }

    /// One call's remembered diffs and its key, in an arena of their own.
    const Kept = struct {
        arena: std.heap.ArenaAllocator,
        content: []const wire.Content = &.{},
        bytes: usize,

        fn release(k: *Kept, gpa: std.mem.Allocator) void {
            k.arena.deinit();
            gpa.destroy(k);
        }
    };

    pub fn get(s: *TurnSurface) agent.Surface {
        return .{
            .ctx = s,
            .onEventFn = onEvent,
            .onToolStartFn = onToolStart,
            .onToolResultFn = onToolResult,
            .onToolFinishFn = onToolFinish,
            .askPermissionFn = askPermission,
            .onNoticeFn = onNotice,
            .onHookNoticeFn = onNotice,
            .onHookWarningFn = onHookWarning,
            .onCompactingFn = onCompacting,
            .onCompactedFn = onCompacted,
            .onChildFn = onChild,
            .wants_previews = true,
            .interactive = true,
            .asker = .{ .ctx = s, .askFn = askQuestion, .free_text = false },
        };
    }

    /// R5: the last failure message the turn reported; null when there was none.
    pub fn failure(s: *TurnSurface) ?[]const u8 {
        return if (s.failed) s.failure_buf[0..s.failure_len] else null;
    }

    fn of(ctx: *anyopaque) *TurnSurface {
        return @ptrCast(@alignCast(ctx));
    }

    /// Sends one `session/update`. Out of memory drops it: the turn goes on.
    fn send(s: *TurnSurface, a: std.mem.Allocator, u: anytype) void {
        const params = wire.update(a, s.o.session_id, u) catch return;
        s.o.client.out.notify(a, "session/update", params) catch {};
    }

    fn note(s: *TurnSurface, text: []const u8) void {
        var tmp = std.heap.ArenaAllocator.init(s.o.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        const clean = shared.sanitize.line(a, text) catch return;
        const all = std.fmt.allocPrint(a, "_cx: {s}_", .{clean}) catch return;
        s.send(a, wire.chunk(.agent_message_chunk, all));
    }

    /// R6: `<turn>-<model call id>`, in `a`.
    fn callId(s: *TurnSurface, a: std.mem.Allocator, id: []const u8) error{OutOfMemory}![]const u8 {
        return std.fmt.allocPrint(a, "{d}-{s}", .{ s.o.turn_no, id });
    }

    /// Sends `tool_call` for `call` unless it was sent. Holds `mutex`. Returns the id, in `s.arena`.
    fn announceLocked(s: *TurnSurface, a: std.mem.Allocator, call: chat.ToolCall) error{OutOfMemory}![]const u8 {
        const keep = s.arena.allocator();
        const id = try s.callId(a, call.id);
        if (s.announced.getKey(id)) |k| return k;
        const kept = try keep.dupe(u8, id);
        try s.announced.put(keep, kept, {});
        const args = try kinds.parsed(a, call.args_json);
        s.send(a, wire.ToolCall{
            .toolCallId = kept,
            .title = try kinds.title(a, call.name, call.args_json),
            .kind = kinds.kind(call.name),
            .rawInput = if (args) |m| .{ .object = m } else null,
            .locations = try kinds.locations(a, call.name, call.args_json, s.o.cwd),
        });
        return kept;
    }

    fn announce(s: *TurnSurface, a: std.mem.Allocator, call: chat.ToolCall) error{OutOfMemory}![]const u8 {
        s.mutex.lockUncancelable(s.o.io);
        defer s.mutex.unlock(s.o.io);
        return s.announceLocked(a, call);
    }

    fn onEvent(ctx: *anyopaque, ev: gateway.Event) anyerror!void {
        const s = of(ctx);
        var tmp = std.heap.ArenaAllocator.init(s.o.gpa);
        defer tmp.deinit();
        switch (ev) {
            .text_delta => |t| s.send(tmp.allocator(), wire.chunk(.agent_message_chunk, t)),
            .reasoning_delta => |t| s.send(tmp.allocator(), wire.chunk(.agent_thought_chunk, t)),
            .retry => |r| {
                const text = try std.fmt.allocPrint(tmp.allocator(), "retrying (attempt {d}); the reply starts over", .{r.attempt});
                s.note(text);
            },
            .failure => |f| {
                s.mutex.lockUncancelable(s.o.io);
                defer s.mutex.unlock(s.o.io);
                const kept = kinds.cut(f.message, max_failure_bytes);
                @memcpy(s.failure_buf[0..kept.len], kept);
                s.failure_len = kept.len;
                s.failed = true;
            },
            else => {},
        }
    }

    fn onToolStart(ctx: *anyopaque, call: chat.ToolCall) anyerror!void {
        const s = of(ctx);
        var tmp = std.heap.ArenaAllocator.init(s.o.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        const id = id: {
            s.mutex.lockUncancelable(s.o.io);
            defer s.mutex.unlock(s.o.io);
            const id = try s.announceLocked(a, call);
            if (std.mem.eql(u8, call.name, "question")) s.question_id = id;
            if (std.mem.eql(u8, call.name, "task")) {
                const name = if (try kinds.parsed(a, call.args_json)) |o| (if (o.get("agent")) |v| (if (v == .string) v.string else null) else null) else null;
                try s.task_agents.put(s.arena.allocator(), id, try s.arena.allocator().dupe(u8, name orelse "agent"));
            }
            break :id id;
        };
        s.send(a, wire.ToolUpdate{ .toolCallId = id, .status = .in_progress });
    }

    fn onToolResult(_: *anyopaque, _: chat.ToolResult) anyerror!void {}

    fn status(st: chat.ToolStatus) wire.Status {
        return if (st == .ok) .completed else .failed;
    }

    fn onToolFinish(ctx: *anyopaque, call: chat.ToolCall, result: chat.ToolResult, _: u64, _: tools.Shown) void {
        const s = of(ctx);
        var tmp = std.heap.ArenaAllocator.init(s.o.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        var content: std.ArrayList(wire.Content) = .empty;
        // Freed once the final update is sent.
        var kept: ?*Kept = null;
        defer if (kept) |k| k.release(s.o.gpa);
        const id = id: {
            s.mutex.lockUncancelable(s.o.io);
            defer s.mutex.unlock(s.o.io);
            const id = s.announceLocked(a, call) catch return;
            if (s.diffs.fetchRemove(id)) |kv| {
                kept = kv.value;
                s.diff_bytes -= kv.value.bytes;
            }
            content.append(a, .text(kinds.cut(result.content, max_output_bytes))) catch return;
            if (kept) |k| content.appendSlice(a, k.content) catch return;
            if (std.mem.eql(u8, call.name, "question")) s.question_id = null;
            break :id id;
        };
        s.send(a, wire.ToolUpdate{ .toolCallId = id, .status = status(result.status), .content = content.items });
        if (std.mem.eql(u8, call.name, "todo") and result.status == .ok) s.sendPlan(a);
    }

    /// R6: every entry of the session's list.
    fn sendPlan(s: *TurnSurface, a: std.mem.Allocator) void {
        const todos = s.o.todos;
        todos.mutex.lockUncancelable(s.o.io);
        const entries = a.alloc(wire.PlanEntry, todos.items.items.len) catch {
            todos.mutex.unlock(s.o.io);
            return;
        };
        for (todos.items.items, entries) |item, *e| {
            const st: wire.PlanStatus = if (std.mem.eql(u8, item.status, "done")) .completed else if (std.mem.eql(u8, item.status, "in_progress")) .in_progress else .pending;
            e.* = .{ .content = a.dupe(u8, item.content) catch "", .status = st };
        }
        todos.mutex.unlock(s.o.io);
        s.send(a, wire.Plan{ .entries = entries });
    }

    /// R7: the diffs of a preview, paths as the editor opens them.
    fn previewDiffs(s: *TurnSurface, a: std.mem.Allocator, p: ?tools.Preview) error{OutOfMemory}![]const wire.Content {
        const preview = p orelse return &.{};
        if (!preview.texts) return &.{};
        var out: std.ArrayList(wire.Content) = .empty;
        for (preview.files) |file| {
            const path = try kinds.absolute(a, s.o.cwd, file.path);
            switch (file.kind) {
                .created => try out.append(a, .diff(path, null, file.new)),
                .changed => try out.append(a, .diff(path, file.old, file.new)),
                .deleted => try out.append(a, .diff(path, file.old, "")),
                .moved => {},
            }
        }
        return out.items;
    }

    fn askPermission(ctx: *anyopaque, q: agent.Ask) agent.Decision {
        const s = of(ctx);
        if (s.o.cancel.load(.acquire)) return .deny;
        var tmp = std.heap.ArenaAllocator.init(s.o.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        const child = q.task_id.len > 0;
        // R6: a child's question goes on the parent's `task` card and opens none of its own.
        const id = (if (child) s.callId(a, q.task_id) else s.announce(a, q.call)) catch return .deny;
        const plain_title = kinds.title(a, q.call.name, q.call.args_json) catch return .deny;
        const title = std.mem.concat(a, u8, &.{ q.label, plain_title }) catch return .deny;
        const diffs = s.previewDiffs(a, q.preview) catch return .deny;
        var content: std.ArrayList(wire.Content) = .empty;
        if (q.reason.len > 0) content.append(a, .text(q.reason)) catch return .deny;
        content.appendSlice(a, diffs) catch return .deny;
        const d = permission.ask(s.o.client, a, .{
            .session_id = s.o.session_id,
            .call = .{ .toolCallId = id, .title = kinds.cut(title, 2 * kinds.max_title_bytes), .kind = kinds.kind(q.call.name), .content = if (content.items.len > 0) content.items else null },
            .cancel = s.o.cancel,
        }, q) catch return .deny;
        const allowed = d == .allow or d == .allow_session or d == .allow_project;
        if (allowed and !child and diffs.len > 0) s.remember(id, diffs);
        return d;
    }

    /// R6: the diffs go with the call's final update, copied, while `max_diff_bytes` allows.
    fn remember(s: *TurnSurface, id: []const u8, diffs: []const wire.Content) void {
        var bytes = id.len;
        for (diffs) |d| bytes += d.path.?.len + (if (d.oldText) |t| t.len else 0) + d.newText.?.len;
        const gpa = s.o.gpa;
        const k = gpa.create(Kept) catch return;
        k.* = .{ .arena = .init(gpa), .bytes = bytes };
        var keep_it = false;
        defer if (!keep_it) k.release(gpa);
        const keep = k.arena.allocator();
        const copy = keep.alloc(wire.Content, diffs.len) catch return;
        for (diffs, copy) |d, *c| c.* = .diff(
            keep.dupe(u8, d.path.?) catch return,
            if (d.oldText) |t| keep.dupe(u8, t) catch return else null,
            keep.dupe(u8, d.newText.?) catch return,
        );
        k.content = copy;
        const key = keep.dupe(u8, id) catch return;
        s.mutex.lockUncancelable(s.o.io);
        defer s.mutex.unlock(s.o.io);
        if (s.diffs.fetchRemove(id)) |old| {
            s.diff_bytes -= old.value.bytes;
            old.value.release(gpa);
        }
        if (s.diff_bytes + bytes > max_diff_bytes) return;
        s.diffs.put(s.arena.allocator(), key, k) catch return;
        s.diff_bytes += bytes;
        keep_it = true;
    }

    fn onChild(ctx: *anyopaque, task_id: []const u8, call: chat.ToolCall, st: chat.ToolStatus) void {
        const s = of(ctx);
        var tmp = std.heap.ArenaAllocator.init(s.o.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        {
            // Sent under `mutex` (then `Out.mutex`), so two tasks' updates leave in the order
            // their lines were added: a later update never carries fewer lines.
            s.mutex.lockUncancelable(s.o.io);
            defer s.mutex.unlock(s.o.io);
            const keep = s.arena.allocator();
            const id = s.callId(a, task_id) catch return;
            const name = s.task_agents.get(id) orelse "agent";
            const line = std.fmt.allocPrint(a, "{s}: {s} {s}\n", .{ name, call.name, @tagName(st) }) catch return;
            const entry = s.child_lines.getOrPut(keep, id) catch return;
            if (!entry.found_existing) {
                entry.key_ptr.* = keep.dupe(u8, id) catch return;
                entry.value_ptr.* = .empty;
            }
            const lines = entry.value_ptr;
            // R6: past 16 KiB, later lines are dropped.
            if (lines.items.len + line.len > max_child_bytes) return;
            lines.appendSlice(keep, line) catch return;
            s.send(a, wire.ToolUpdate{ .toolCallId = entry.key_ptr.*, .content = &.{.text(lines.items)} });
        }
    }

    fn onNotice(ctx: *anyopaque, text: []const u8) void {
        of(ctx).note(text);
    }

    fn onHookWarning(ctx: *anyopaque, text: []const u8) void {
        const s = of(ctx);
        s.note(text);
        s.o.diag.warning(s.o.gpa, text);
    }

    fn onCompacting(ctx: *anyopaque) void {
        of(ctx).note("compacting…");
    }

    fn onCompacted(ctx: *anyopaque, c: agent.surface.Compacted) void {
        const s = of(ctx);
        var buf: [256]u8 = undefined;
        const text = if (c.fallback) |why|
            std.fmt.bufPrint(&buf, "compacted without a summary: {s}", .{kinds.cut(why, 200)}) catch return
        else
            std.fmt.bufPrint(&buf, "compacted: {d} → {d} tokens", .{ c.before, c.after }) catch return;
        s.note(text);
    }

    /// R11: the choices as buttons on the running `question` call's card. A child's question,
    /// whose call was never announced, uses `<turn>-question`. The answer lives for the turn.
    fn askQuestion(ctx: *anyopaque, question: []const u8, options: []const []const u8) anyerror![]const u8 {
        const s = of(ctx);
        if (options.len == 0 or s.o.cancel.load(.acquire)) return permission.skipped_text;
        var tmp = std.heap.ArenaAllocator.init(s.o.gpa);
        defer tmp.deinit();
        const a = tmp.allocator();
        const id = id: {
            s.mutex.lockUncancelable(s.o.io);
            defer s.mutex.unlock(s.o.io);
            break :id if (s.question_id) |q| try a.dupe(u8, q) else try std.fmt.allocPrint(a, "{d}-question", .{s.o.turn_no});
        };
        const title = kinds.cut(try shared.sanitize.line(a, question), 2 * kinds.max_title_bytes);
        const got = try permission.question(s.o.client, a, .{
            .session_id = s.o.session_id,
            .call = .{ .toolCallId = id, .title = title, .kind = .other },
            .cancel = s.o.cancel,
        }, options);
        s.mutex.lockUncancelable(s.o.io);
        defer s.mutex.unlock(s.o.io);
        return s.arena.allocator().dupe(u8, got);
    }
};

const T = std.testing;

const Fixture = struct {
    w: std.Io.Writer.Allocating,
    err: std.Io.Writer.Allocating,
    out: server.Out = undefined,
    diag: server.Out = undefined,
    pending: server.Pending,
    todos: tools.TodoList,
    flag: std.atomic.Value(bool) = .init(false),
    s: TurnSurface = undefined,

    fn init(f: *Fixture) void {
        f.* = .{ .w = .init(T.allocator), .err = .init(T.allocator), .pending = .init(T.allocator, T.io), .todos = .{ .arena = .init(T.allocator) } };
        f.out = .init(T.io, &f.w.writer);
        f.diag = .init(T.io, &f.err.writer);
        f.s = .init(.{
            .gpa = T.allocator,
            .io = T.io,
            .client = .{ .out = &f.out, .pending = &f.pending },
            .diag = &f.diag,
            .session_id = "s",
            .cwd = "/p",
            .turn_no = 3,
            .todos = &f.todos,
            .cancel = &f.flag,
        });
    }
    fn deinit(f: *Fixture) void {
        f.s.deinit();
        f.todos.arena.deinit();
        f.w.deinit();
        f.err.deinit();
    }
    /// The `update` objects sent so far, in order.
    fn updates(f: *Fixture, a: std.mem.Allocator) ![]const std.json.ObjectMap {
        var list: std.ArrayList(std.json.ObjectMap) = .empty;
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, f.w.written(), "\n"), '\n');
        while (lines.next()) |l| {
            if (l.len == 0) continue;
            const v = try std.json.parseFromSliceLeaky(std.json.Value, a, l, .{});
            const m = v.object.get("method") orelse continue;
            if (!std.mem.eql(u8, m.string, "session/update")) continue;
            try list.append(a, v.object.get("params").?.object.get("update").?.object);
        }
        return list.items;
    }
    fn kindOf(u: std.json.ObjectMap) []const u8 {
        return u.get("sessionUpdate").?.string;
    }
};

test "M3c R6: text and reasoning are chunks; a retry is a note; a failure is kept" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const s = f.s.get();
    try s.onEvent(.{ .text_delta = "Hel" });
    try s.onEvent(.{ .reasoning_delta = "hmm" });
    try s.onEvent(.{ .retry = .{ .attempt = 2, .delay_ms = 10, .reason = "529" } });
    try s.onEvent(.{ .failure = .{ .kind = .config, .message = "no credential for anthropic" } });
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const u = try f.updates(arena.allocator());
    try T.expectEqual(@as(usize, 3), u.len);
    try T.expectEqualStrings("agent_message_chunk", Fixture.kindOf(u[0]));
    try T.expectEqualStrings("Hel", u[0].get("content").?.object.get("text").?.string);
    try T.expectEqualStrings("agent_thought_chunk", Fixture.kindOf(u[1]));
    try T.expectEqualStrings("_cx: retrying (attempt 2); the reply starts over_", u[2].get("content").?.object.get("text").?.string);
    try T.expectEqualStrings("no credential for anthropic", f.s.failure().?);
}

test "M3c R6: a call is announced once, then in progress, then finished with its output and kind" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const s = f.s.get();
    const call: chat.ToolCall = .{ .id = "c1", .name = "read", .args_json = "{\"path\":\"a.txt\"}" };
    try s.onToolStart(call);
    s.onToolFinish(call, .{ .call_id = "c1", .name = "read", .content = "hello" }, 3, .{});
    const bad: chat.ToolCall = .{ .id = "c2", .name = "shell", .args_json = "{\"command\":\"false\"}" };
    s.onToolFinish(bad, .{ .call_id = "c2", .name = "shell", .content = "x", .status = .denied }, 0, .{});
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const u = try f.updates(arena.allocator());
    try T.expectEqual(@as(usize, 5), u.len);
    try T.expectEqualStrings("tool_call", Fixture.kindOf(u[0]));
    try T.expectEqualStrings("3-c1", u[0].get("toolCallId").?.string);
    try T.expectEqualStrings("read a.txt", u[0].get("title").?.string);
    try T.expectEqualStrings("read", u[0].get("kind").?.string);
    try T.expectEqualStrings("pending", u[0].get("status").?.string);
    try T.expectEqualStrings("/p/a.txt", u[0].get("locations").?.array.items[0].object.get("path").?.string);
    try T.expectEqualStrings("a.txt", u[0].get("rawInput").?.object.get("path").?.string);
    try T.expectEqualStrings("in_progress", u[1].get("status").?.string);
    try T.expectEqualStrings("completed", u[2].get("status").?.string);
    try T.expectEqualStrings("hello", u[2].get("content").?.array.items[0].object.get("content").?.object.get("text").?.string);
    try T.expectEqualStrings("tool_call", Fixture.kindOf(u[3]));
    try T.expectEqualStrings("execute", u[3].get("kind").?.string);
    try T.expectEqualStrings("failed", u[4].get("status").?.string);
}

test "M3c R6: output is capped at 64 KiB" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const big = try T.allocator.alloc(u8, max_output_bytes + 100);
    defer T.allocator.free(big);
    @memset(big, 'x');
    const call: chat.ToolCall = .{ .id = "c", .name = "read", .args_json = "{}" };
    f.s.get().onToolFinish(call, .{ .call_id = "c", .name = "read", .content = big }, 1, .{});
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const u = try f.updates(arena.allocator());
    try T.expectEqual(max_output_bytes, u[1].get("content").?.array.items[0].object.get("content").?.object.get("text").?.string.len);
}

test "M3c R6: a successful todo sends the session's whole plan" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const ta = f.todos.arena.allocator();
    try f.todos.items.append(ta, .{ .content = "one", .status = "done" });
    try f.todos.items.append(ta, .{ .content = "two", .status = "in_progress" });
    try f.todos.items.append(ta, .{ .content = "three", .status = "pending" });
    const call: chat.ToolCall = .{ .id = "t", .name = "todo", .args_json = "{\"todos\":[]}" };
    f.s.get().onToolFinish(call, .{ .call_id = "t", .name = "todo", .content = "ok" }, 1, .{});
    f.s.get().onToolFinish(call, .{ .call_id = "t", .name = "todo", .content = "bad", .status = .failed }, 1, .{});
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const u = try f.updates(arena.allocator());
    try T.expectEqual(@as(usize, 4), u.len);
    try T.expectEqualStrings("plan", Fixture.kindOf(u[2]));
    const e = u[2].get("entries").?.array.items;
    try T.expectEqual(@as(usize, 3), e.len);
    try T.expectEqualStrings("completed", e[0].object.get("status").?.string);
    try T.expectEqualStrings("in_progress", e[1].object.get("status").?.string);
    try T.expectEqualStrings("pending", e[2].object.get("status").?.string);
    try T.expectEqualStrings("medium", e[0].object.get("priority").?.string);
    try T.expectEqualStrings("tool_call_update", Fixture.kindOf(u[3]));
}

test "M3c R6: a child's calls are lines on the parent task card, capped at 16 KiB" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const s = f.s.get();
    const task: chat.ToolCall = .{ .id = "k", .name = "task", .args_json = "{\"description\":\"Find x\",\"prompt\":\"p\",\"agent\":\"explore\"}" };
    try s.onToolStart(task);
    const child: chat.ToolCall = .{ .id = "z", .name = "grep", .args_json = "{}" };
    s.onChild("k", child, .ok);
    s.onChild("k", .{ .id = "y", .name = "read", .args_json = "{}" }, .failed);
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const u = try f.updates(arena.allocator());
    try T.expectEqual(@as(usize, 4), u.len);
    try T.expectEqualStrings("task Find x", u[0].get("title").?.string);
    try T.expectEqualStrings("3-k", u[3].get("toolCallId").?.string);
    try T.expectEqualStrings("explore: grep ok\nexplore: read failed\n", u[3].get("content").?.array.items[0].object.get("content").?.object.get("text").?.string);
    for (0..2000) |_| s.onChild("k", child, .ok);
    const last = (try f.updates(arena.allocator()));
    const text = last[last.len - 1].get("content").?.array.items[0].object.get("content").?.object.get("text").?.string;
    try T.expect(text.len <= max_child_bytes);
}

test "M3c R6: notices, hook lines and compaction are _cx: …_ notes; warnings also go to stderr" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const s = f.s.get();
    s.onNotice("nothing to compact");
    s.onHookNotice("hook added context (5 bytes)");
    s.onHookWarning("hook Stop (user): exit 2");
    s.onCompacting();
    s.onCompacted(.{ .before = 9000, .after = 1200, .model = "fake/m" });
    s.onCompacted(.{ .before = 9000, .after = 1200, .fallback = "no model" });
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const u = try f.updates(arena.allocator());
    const want = [_][]const u8{
        "_cx: nothing to compact_",
        "_cx: hook added context (5 bytes)_",
        "_cx: hook Stop (user): exit 2_",
        "_cx: compacting…_",
        "_cx: compacted: 9000 → 1200 tokens_",
        "_cx: compacted without a summary: no model_",
    };
    try T.expectEqual(want.len, u.len);
    for (want, u) |w, x| try T.expectEqualStrings(w, x.get("content").?.object.get("text").?.string);
    try T.expectEqualStrings("cx: warning: hook Stop (user): exit 2\n", f.err.written());
}

fn answerFirst(p: *server.Pending, reply: []const u8) void {
    for (0..10_000) |_| {
        if (p.firstOpen()) |id| {
            p.resolve(id, .{ .result = p.gpa.dupe(u8, reply) catch return });
            return;
        }
        T.io.sleep(.fromMilliseconds(1), .awake) catch return;
    }
}

/// The `params` of the first `session/request_permission` sent.
fn asked(f: *Fixture, a: std.mem.Allocator) !std.json.ObjectMap {
    var lines = std.mem.splitScalar(u8, f.w.written(), '\n');
    while (lines.next()) |l| {
        if (l.len == 0) continue;
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, l, .{});
        const m = v.object.get("method") orelse continue;
        if (std.mem.eql(u8, m.string, permission.method)) return v.object.get("params").?.object;
    }
    return error.TestUnexpectedResult;
}

test "M3c R6, R7: a question announces the card, carries the reason and the diff; an allowed edit's final update has the diff" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const s = f.s.get();
    const call: chat.ToolCall = .{ .id = "w", .name = "write", .args_json = "{\"path\":\"a.txt\",\"content\":\"new\"}" };
    const files = [_]tools.PreviewFile{.{ .kind = .changed, .path = "a.txt", .old = "old", .new = "new" }};
    var editor = try T.io.concurrent(answerFirst, .{ &f.pending, "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"allow\"}}" });
    const d = s.askPermission(.{ .call = call, .reason = "edits need approval in ask mode", .preview = .{ .files = &files }, .session = "all edits in this project" });
    editor.await(T.io);
    try T.expectEqual(agent.Decision.allow, d);
    try s.onToolStart(call);
    s.onToolFinish(call, .{ .call_id = "w", .name = "write", .content = "wrote a.txt" }, 1, .{});
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try asked(&f, a);
    const tc = p.get("toolCall").?.object;
    try T.expectEqualStrings("3-w", tc.get("toolCallId").?.string);
    try T.expectEqualStrings("edit", tc.get("kind").?.string);
    const content = tc.get("content").?.array.items;
    try T.expectEqualStrings("edits need approval in ask mode", content[0].object.get("content").?.object.get("text").?.string);
    try T.expectEqualStrings("diff", content[1].object.get("type").?.string);
    try T.expectEqualStrings("/p/a.txt", content[1].object.get("path").?.string);
    try T.expectEqualStrings("old", content[1].object.get("oldText").?.string);
    try T.expectEqual(@as(usize, 3), p.get("options").?.array.items.len);
    const u = try f.updates(a);
    try T.expectEqualStrings("tool_call", Fixture.kindOf(u[0]));
    try T.expectEqual(@as(usize, 3), u.len);
    const final = u[2].get("content").?.array.items;
    try T.expectEqual(@as(usize, 2), final.len);
    try T.expectEqualStrings("diff", final[1].object.get("type").?.string);
    try T.expectEqualStrings("new", final[1].object.get("newText").?.string);
}

test "M3c R6, R7: a child's question uses the parent's card and puts its label first; a cancel denies at once" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const s = f.s.get();
    const task: chat.ToolCall = .{ .id = "k", .name = "task", .args_json = "{\"description\":\"Find x\",\"prompt\":\"p\",\"agent\":\"explore\"}" };
    try s.onToolStart(task);
    const child: chat.ToolCall = .{ .id = "z", .name = "shell", .args_json = "{\"command\":\"ls\"}" };
    var editor = try T.io.concurrent(answerFirst, .{ &f.pending, "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"deny\"}}" });
    try T.expectEqual(agent.Decision.deny, s.askPermission(.{ .call = child, .label = "explore · Find x: ", .task_id = "k" }));
    editor.await(T.io);
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const tc = (try asked(&f, arena.allocator())).get("toolCall").?.object;
    try T.expectEqualStrings("3-k", tc.get("toolCallId").?.string);
    try T.expectEqualStrings("explore · Find x: shell ls", tc.get("title").?.string);
    // No card of its own: only the task's tool_call and in_progress.
    try T.expectEqual(@as(usize, 2), (try f.updates(arena.allocator())).len);
    f.flag.store(true, .release);
    try T.expectEqual(agent.Decision.deny, s.askPermission(.{ .call = child }));
}

test "M3c R11: the asker shows choices on the running question's card; it takes no typed answer" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const s = f.s.get();
    try T.expect(!s.asker.?.free_text);
    const q: chat.ToolCall = .{ .id = "q", .name = "question", .args_json = "{\"question\":\"Which?\",\"options\":[\"a\",\"b\"]}" };
    try s.onToolStart(q);
    var editor = try T.io.concurrent(answerFirst, .{ &f.pending, "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"choice-1\"}}" });
    const got = try s.asker.?.ask("Which?", &.{ "a", "b" });
    editor.await(T.io);
    try T.expectEqualStrings("b", got);
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const tc = (try asked(&f, arena.allocator())).get("toolCall").?.object;
    try T.expectEqualStrings("3-q", tc.get("toolCallId").?.string);
    try T.expectEqualStrings("Which?", tc.get("title").?.string);
    s.onToolFinish(q, .{ .call_id = "q", .name = "question", .content = "b" }, 1, .{});
    var e2 = try T.io.concurrent(answerFirst, .{ &f.pending, "{\"outcome\":{\"outcome\":\"cancelled\"}}" });
    try T.expectEqualStrings(permission.skipped_text, try s.asker.?.ask("Child asks", &.{"x"}));
    e2.await(T.io);
}

test "M3c R6, R13: a tool result with invalid UTF-8 goes out as a valid UTF-8 line" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const call: chat.ToolCall = .{ .id = "h", .name = "shell", .args_json = "{\"command\":\"ls\"}" };
    f.s.get().onToolFinish(call, .{ .call_id = "h", .name = "shell", .content = "denied by hook: \xff no", .status = .denied }, 0, .{});
    try T.expect(std.unicode.utf8ValidateSlice(f.w.written()));
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const u = try f.updates(arena.allocator());
    try T.expectEqualStrings("denied by hook: \u{fffd} no", u[1].get("content").?.array.items[0].object.get("content").?.object.get("text").?.string);
}

fn childLines(s: agent.Surface, name: []const u8) void {
    for (0..200) |_| s.onChild("k", .{ .id = "z", .name = name, .args_json = "{}" }, .ok);
}

test "M3c R6 (M1): child lines from two tasks reach the card in order: each update has more lines" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    const s = f.s.get();
    try s.onToolStart(.{ .id = "k", .name = "task", .args_json = "{\"description\":\"d\",\"prompt\":\"p\"}" });
    var one = try T.io.concurrent(childLines, .{ s, "grep" });
    var two = try T.io.concurrent(childLines, .{ s, "read" });
    one.await(T.io);
    two.await(T.io);
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const u = try f.updates(arena.allocator());
    try T.expectEqual(@as(usize, 2 + 400), u.len);
    var last: usize = 0;
    for (u[2..]) |x| {
        const n = x.get("content").?.array.items[0].object.get("content").?.object.get("text").?.string.len;
        try T.expect(n > last);
        last = n;
    }
}

test "M3c R6 (M7): remembered diffs are capped in all and released by the final update" {
    var f: Fixture = undefined;
    f.init();
    defer f.deinit();
    f.s.remember("3-a", &.{.diff("/p/a.txt", "old", "new")});
    try T.expectEqual(@as(u32, 1), f.s.diffs.count());
    try T.expectEqual(@as(usize, "3-a".len + "/p/a.txt".len + 6), f.s.diff_bytes);
    const call: chat.ToolCall = .{ .id = "a", .name = "write", .args_json = "{}" };
    f.s.get().onToolFinish(call, .{ .call_id = "a", .name = "write", .content = "ok" }, 1, .{});
    try T.expectEqual(@as(u32, 0), f.s.diffs.count());
    try T.expectEqual(@as(usize, 0), f.s.diff_bytes);
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const u = try f.updates(arena.allocator());
    try T.expectEqualStrings("diff", u[1].get("content").?.array.items[1].object.get("type").?.string);
    // Past the cap: not kept, and nothing else changes.
    const big = try T.allocator.alloc(u8, max_diff_bytes);
    defer T.allocator.free(big);
    @memset(big, 'x');
    f.s.remember("3-b", &.{.diff("/p/b.txt", null, "small")});
    const kept = f.s.diff_bytes;
    f.s.remember("3-c", &.{.diff("/p/c.txt", null, big)});
    try T.expectEqual(@as(u32, 1), f.s.diffs.count());
    try T.expectEqual(kept, f.s.diff_bytes);
    // A second question on one call replaces its diffs.
    f.s.remember("3-b", &.{.diff("/p/b.txt", null, "other")});
    try T.expectEqual(@as(u32, 1), f.s.diffs.count());
    try T.expectEqual(kept, f.s.diff_bytes);
}
