//! M3b R15–R25, R27, R34: the `task` calls of one parent turn. `prepare` checks a call and
//! readies its child (session, ticket) on the parent's task, in call order. `run` waits for the
//! child's slot, runs the child's turn and gives R16's result.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const agent = @import("../agent/agent.zig");
const gateway = @import("../gateway/gateway.zig");
const permissions = @import("../permissions/permissions.zig");
const session = @import("../session/session.zig");
const tools = @import("../tools/tools.zig");
const defs = @import("defs.zig");
const discover = @import("discover.zig");
const task_tool = @import("task_tool.zig");
const TaskSlots = @import("slots.zig").TaskSlots;
const child_surface = @import("child_surface.zig");
const offer = @import("offer.zig");
const Running = @import("running.zig").Running;
const worktree_task = @import("worktree_task.zig");
const chat = shared.chat;

pub const Options = struct {
    store: *session.Store,
    agents: *const discover.Set,
    /// The parent turn's agent.
    parent: *const defs.Agent,
    /// The config's `max_steps`.
    max_steps: u32,
};

/// R17: a child's title, as `makeTitle` cuts one.
const title_chars = 60;

/// A call that `prepare` let through; its strings in `Runner.arena`.
const Pending = struct {
    call_id: []const u8,
    ticket: u32,
    child: *const defs.Agent,
    sess: *session.Session,
    label: []const u8,
    prompt: []const u8,
    model: []const u8,
    resumed: bool,
    /// M3b R32: the child's worktree, made or found by `prepare`.
    tree: ?worktree_task.Tree = null,
    taken: bool = false,
};

pub const Runner = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    opts: Options,
    parent: *agent.Turn,
    /// Only `prepare` (the parent turn's task) allocates from it.
    arena: std.heap.ArenaAllocator,
    slots: TaskSlots = .{},
    shared: child_surface.Shared,
    /// The turn's surface while the runner is attached: the parent's reports under the lock
    /// that children's reports take (Task 8).
    locked: child_surface.LockedSurface = undefined,
    mutex: std.Io.Mutex = .init,
    /// Under `mutex`.
    pending: [defs.max_tasks_per_turn]Pending = undefined,
    pending_len: usize = 0,
    /// M3b R30, R32: one worktree command of this runner at a time. A removal deletes folders
    /// under `.git` that another command's safety check would be walking.
    tree_mutex: std.Io.Mutex = .init,

    pub fn init(r: *Runner, gpa: std.mem.Allocator, turn: *agent.Turn, opts: Options) error{OutOfMemory}!void {
        r.* = .{
            .gpa = gpa,
            .io = turn.io,
            .opts = opts,
            .parent = turn,
            .arena = .init(gpa),
            .shared = .{ .parent = turn.surface, .parent_session = turn.session },
        };
        errdefer r.arena.deinit();
        // Children forward to `shared.parent`, the raw surface; the turn reports through the lock.
        r.locked = .{ .shared = &r.shared, .io = turn.io };
        const startable = try task_tool.startable(r.arena.allocator(), opts.agents, opts.parent);
        turn.surface = r.locked.surface();
        turn.spawner = .{
            .ctx = r,
            .prepareFn = prepare,
            .runFn = run,
            .nobodyAnsweredFn = nobodyAnswered,
            .finishedFn = finished,
            .startable = startable,
        };
    }

    /// Closes the sessions of calls that never ran, and gives back their tickets.
    pub fn deinit(r: *Runner) void {
        for (r.pending[0..r.pending_len]) |p| if (!p.taken) {
            r.slots.forget(r.io, p.ticket);
            p.sess.close();
            if (p.tree) |t| r.dropTree(t);
        };
        r.pending_len = 0;
        r.arena.deinit();
    }

    fn of(ctx: *anyopaque) *Runner {
        return @ptrCast(@alignCast(ctx));
    }

    fn nobodyAnswered(ctx: *anyopaque) bool {
        return of(ctx).shared.nobody.load(.acquire);
    }

    /// R22: a prepared call whose `run` never happened (the registry refused it) gives back its
    /// ticket at once, so the calls after it do not wait for it. Nothing for a call that ran.
    fn finished(ctx: *anyopaque, call_id: []const u8) void {
        const r = of(ctx);
        const p = r.take(call_id) orelse return;
        r.slots.forget(r.io, p.ticket);
        // The child session stays, empty: nothing names it.
        p.sess.close();
        if (p.tree) |t| r.dropTree(t);
    }

    /// `worktree_task.drop` under `tree_mutex`.
    fn dropTree(r: *Runner, t: worktree_task.Tree) void {
        r.tree_mutex.lockUncancelable(r.io);
        defer r.tree_mutex.unlock(r.io);
        worktree_task.drop(r.treeEnv(), t);
    }

    fn treeEnv(r: *Runner) worktree_task.Env {
        const pt = r.parent;
        return .{ .gpa = r.gpa, .io = r.io, .env = pt.env, .cancel = pt.cancel, .root = pt.root };
    }

    /// R30: the provider secrets that git's failure texts hide, of the parent's and the child's
    /// models; in the runner's arena. Null after a cancel of the task, which stays pending.
    fn secretsFor(r: *Runner, model: []const u8) error{OutOfMemory}!?[]const []const u8 {
        const known = gateway.secrets.known(r.parent.gw, r.arena.allocator(), &.{ r.parent.model_ref, model }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => {
                r.io.recancel();
                return null;
            },
        };
        return known;
    }

    fn prepare(ctx: *anyopaque, a: std.mem.Allocator, call: chat.ToolCall) error{OutOfMemory}!?[]const u8 {
        const r = of(ctx);
        // `take` and `finished` find a prepared call by its id: a second one would cross them.
        if (r.has(call.id)) return task_tool.same_id_text;
        const ok = switch (try task_tool.check(a, call.args_json, r.opts.agents, r.opts.parent)) {
            .refused => |why| return why,
            .ok => |o| o,
        };
        // R15: the count comes after every other check (the `task_id` ones below included), and
        // before a ticket is taken: `TaskSlots.take` holds at most `max_tasks_per_turn`.
        const full = r.pending_len == defs.max_tasks_per_turn;
        const ra = r.arena.allocator();
        const pt = r.parent;
        const model = ok.child.model orelse pt.model_ref;
        var resumed = false;
        var tree: ?worktree_task.Tree = null;
        const sess = if (ok.args.task_id) |id| s: {
            const meta = r.opts.store.childMeta(a, pt.root, id) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
            const fits = if (meta) |m| std.mem.eql(u8, m.parent, pt.session.id) and std.mem.eql(u8, m.agent, ok.child.name) else false;
            if (!fits) {
                const valid = r.opts.store.children(a, pt.root, pt.session.id, ok.child.name, session.max_task_ids) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => &.{},
                };
                return try task_tool.notATaskText(a, id, ok.child.name, valid);
            }
            resumed = true;
            const opened = r.opts.store.open(pt.root, id) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.SessionInUse => return try task_tool.runningText(a, id),
                else => return try std.fmt.allocPrint(a, "task {s} cannot be opened: {s}", .{ id, @errorName(e) }),
            };
            if (full) {
                opened.close();
                return task_tool.too_many_text;
            }
            // R32: a resumed task runs in its recorded worktree, whatever `worktree` says.
            const m = meta.?;
            if (m.worktree_path.len > 0) {
                const secrets = try r.secretsFor(model) orelse {
                    opened.close();
                    return worktree_task.cancelled_text;
                };
                r.tree_mutex.lockUncancelable(r.io);
                const got = worktree_task.reopen(r.treeEnv(), ra, a, id, .{ .name = m.worktree, .path = m.worktree_path, .id = m.worktree_id }, secrets);
                r.tree_mutex.unlock(r.io);
                switch (try got) {
                    .refused => |why| {
                        opened.close();
                        return why;
                    },
                    .tree => |t| tree = t,
                }
            }
            break :s opened;
        } else n: {
            if (full) return task_tool.too_many_text;
            // R32: the worktree first, so that a failure refuses the call before it has a session.
            if (ok.args.worktree) {
                const secrets = try r.secretsFor(model) orelse return worktree_task.cancelled_text;
                r.tree_mutex.lockUncancelable(r.io);
                const got = worktree_task.start(r.treeEnv(), ra, a, ok.args.description, secrets);
                r.tree_mutex.unlock(r.io);
                switch (try got) {
                    .refused => |why| return why,
                    .tree => |t| tree = t,
                }
            }
            break :n r.opts.store.createChildIn(pt.root, model, .{
                .parent = pt.session.id,
                .agent = ok.child.name,
                .title = title(ok.args.description),
                .worktree = if (tree) |t| t.name else "",
                .worktree_path = if (tree) |t| t.path else "",
                .worktree_id = if (tree) |t| t.id else "",
            }) catch |e| {
                if (tree) |t| r.dropTree(t);
                return switch (e) {
                    error.OutOfMemory => error.OutOfMemory,
                    else => try std.fmt.allocPrint(a, "the task's session cannot be created: {s}", .{@errorName(e)}),
                };
            };
        };
        errdefer sess.close();
        errdefer if (!resumed) if (tree) |t| r.dropTree(t);
        const p: Pending = .{
            .call_id = try ra.dupe(u8, call.id),
            .ticket = undefined,
            .child = ok.child,
            .sess = sess,
            // Shown in the parent's UI: cleaned again, though both parts are clean already.
            .label = try shared.sanitize.line(ra, try std.fmt.allocPrint(a, "{s} · {s}: ", .{ ok.child.name, ok.args.description })),
            .prompt = try ra.dupe(u8, ok.args.prompt),
            .model = try ra.dupe(u8, model),
            .resumed = resumed,
            .tree = tree,
        };
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        r.pending[r.pending_len] = p;
        r.pending[r.pending_len].ticket = r.slots.take(r.io);
        r.pending_len += 1;
        return null;
    }

    /// Whether a call of this turn was prepared with `call_id`, run or not.
    fn has(r: *Runner, call_id: []const u8) bool {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        for (r.pending[0..r.pending_len]) |p| if (std.mem.eql(u8, p.call_id, call_id)) return true;
        return false;
    }

    /// The prepared call `call_id`, now owned by the caller (who closes its session).
    fn take(r: *Runner, call_id: []const u8) ?Pending {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        for (r.pending[0..r.pending_len]) |*p| if (!p.taken and std.mem.eql(u8, p.call_id, call_id)) {
            p.taken = true;
            return p.*;
        };
        return null;
    }

    fn run(ctx: *anyopaque, tctx: *tools.Context) anyerror!tools.Output {
        const r = of(ctx);
        const p = r.take(tctx.call_id) orelse return .{ .text = "task: this call was not prepared", .status = .failed };
        defer p.sess.close();
        const started = r.slots.acquire(r.io, p.ticket, r.parent.cancel) catch |e| switch (e) {
            error.Canceled => blk: {
                tctx.task_canceled = true;
                break :blk false;
            },
        };
        if (!started) {
            // R25: the child's log says it was cancelled before it began.
            logCancelled(p) catch |e| if (e == error.Canceled) {
                tctx.task_canceled = true;
            };
            return r.result(tctx, p, .cancelled, "", "");
        }
        defer r.slots.release(r.io);
        return r.runChild(tctx, p);
    }

    /// Best effort: a log that cannot be written leaves the child's session without this turn.
    fn logCancelled(p: Pending) !void {
        try p.sess.append(.{ .turn_start = .{ .model = p.model } });
        try p.sess.append(.{ .message = .{ .role = .user, .text = p.prompt } });
        try p.sess.append(.{ .turn_end = .{ .status = "cancelled" } });
        try p.sess.sync();
    }

    fn runChild(r: *Runner, tctx: *tools.Context, p: Pending) anyerror!tools.Output {
        const pt = r.parent;
        var history_arena = std.heap.ArenaAllocator.init(r.gpa);
        defer history_arena.deinit();
        const ha = history_arena.allocator();
        var history: std.ArrayList(chat.Message) = .empty;
        var gauge: chat.Gauge = .{};
        if (p.resumed) {
            // R18: the child's history goes on; its tool state starts empty.
            const bytes = p.sess.logBytes(r.gpa) catch |e| return r.failed(tctx, p, e);
            defer r.gpa.free(bytes);
            const loaded = session.replay.load(ha, bytes) catch |e| return r.failed(tctx, p, e);
            history.appendSlice(ha, loaded.messages) catch |e| return r.failed(tctx, p, e);
            for (loaded.messages) |m| gauge.added(m);
        }
        const start = history.items.len;
        var state = tools.State.init(r.gpa);
        defer state.deinit(r.io);
        var surface: child_surface.ChildSurface = .{ .gpa = r.gpa, .io = r.io, .shared = &r.shared, .task_id = p.call_id, .label = p.label, .model = p.model };
        defer surface.deinit();
        var running: Running = undefined;
        running.init(p.child);
        const both: offer.Both = .{ .parent = r.opts.parent, .child = p.child };
        const offered = both.offered();
        const rules = [2]permissions.decide.AgentRules{
            .{ .agent = r.opts.parent.name, .rules = r.opts.parent.rules },
            .{ .agent = p.child.name, .rules = p.child.rules },
        };
        var child: agent.Turn = .{
            .gpa = pt.gpa,
            .io = pt.io,
            .env = pt.env,
            .cfg = pt.cfg,
            .gw = pt.gw,
            .registry = pt.registry,
            .session = p.sess,
            .history = &history,
            .history_arena = ha,
            .surface = surface.surface(),
            .cancel = pt.cancel,
            .model_ref = p.model,
            // R32: a worktree is the child's project.
            .root = if (p.tree) |t| t.path else pt.root,
            .cwd = if (p.tree) |t| t.path else pt.cwd,
            .yes = pt.yes,
            .permissions = pt.permissions,
            .tool_state = &state,
            .net = pt.net,
            .gauge = &gauge,
            .skills = pt.skills,
            .mcp = pt.mcp,
            .hooks = pt.hooks,
            .hook_session = null,
            .child = .{ .parent_session_id = pt.session.id, .agent = p.child.name },
            // M4a R26: the parent's language servers; the worktree is the child's root (R12).
            .diagnoser = pt.diagnoser,
        };
        running.apply(&child, r.opts.max_steps);
        child.offered = &offered;
        child.agent_rules = &rules;
        child.places = if (p.tree) |t| t.places else null;
        const res = agent.runTurn(&child, p.prompt) catch |e| return r.failed(tctx, p, e);
        // R23: a call nobody could approve (`--yes` refuses danger without asking) ends the
        // parent's turn as the child's; the runner is the one place that sees every such end.
        if (res.status == .denied_noninteractive) r.shared.nobody.store(true, .release);
        const final = finalText(history.items[start..]);
        const status: task_tool.Status = switch (res.status) {
            .cancelled => .cancelled,
            .failed => .failed,
            .done, .denied_noninteractive, .blocked => if (res.capped) .step_limit else .done,
        };
        return r.result(tctx, p, status, if (status == .failed) surface.failure() else "", final);
    }

    /// R34: an error of the child's turn is its failure; the parent's turn goes on.
    fn failed(r: *Runner, tctx: *tools.Context, p: Pending, e: anyerror) anyerror!tools.Output {
        if (e == error.Canceled) tctx.task_canceled = true;
        const why = if (e == error.OutOfMemory) "out of memory" else @errorName(e);
        return r.result(tctx, p, if (e == error.Canceled) .cancelled else .failed, why, "");
    }

    /// R16. `err` is redacted here.
    fn result(r: *Runner, tctx: *tools.Context, p: Pending, status: task_tool.Status, err: []const u8, final: []const u8) error{OutOfMemory}!tools.Output {
        const a = tctx.arena;
        const clean = if (err.len == 0) "" else gateway.secrets.redact(r.parent.gw, a, &.{p.model}, err) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => c: {
                tctx.task_canceled = true;
                break :c "the reason is left out: the task was cancelled";
            },
        };
        // R32: the worktree after the child, whatever its end.
        // A1: one worktree command at a time in this runner (see `tree_mutex`).
        if (p.tree != null) r.tree_mutex.lockUncancelable(r.io);
        defer if (p.tree != null) r.tree_mutex.unlock(r.io);
        const head: []const u8 = if (p.tree) |t| worktree_task.end(r.treeEnv(), a, t) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => c: {
                tctx.task_canceled = true;
                break :c try std.fmt.allocPrint(a, "worktree: {s} (not removed: the task was cancelled)\n", .{try shared.sanitize.visible(a, t.path)});
            },
        } else "";
        const text = try task_tool.resultText(a, p.sess.id, p.child.name, status, clean, head, final);
        return .{ .text = text, .status = status.toolStatus() };
    }
};

/// R16: the last assistant text of this run that is not blank; "" for none.
fn finalText(messages: []const chat.Message) []const u8 {
    var i = messages.len;
    while (i > 0) {
        i -= 1;
        const m = messages[i];
        if (m.role == .assistant and !chat.isBlank(m.text)) return m.text;
    }
    return "";
}

/// R17: the description's first 60 characters (it is one clean line already).
fn title(description: []const u8) []const u8 {
    var i: usize = 0;
    var chars: usize = 0;
    while (i < description.len and chars < title_chars) : (chars += 1) {
        i += std.unicode.utf8ByteSequenceLength(description[i]) catch 1;
    }
    return description[0..@min(i, description.len)];
}

const repeat = @import("fuzz_seed").repeat;

test "M3b R16, R17: the final text and the title" {
    const msgs = [_]chat.Message{
        .{ .role = .assistant, .text = "first" },
        .{ .role = .tool, .tool_result = .{ .call_id = "c", .name = "read", .content = "x", .status = .ok } },
        .{ .role = .assistant, .text = " \n" },
    };
    try std.testing.expectEqualStrings("first", finalText(&msgs));
    try std.testing.expectEqualStrings("", finalText(msgs[1..]));
    try std.testing.expectEqualStrings(repeat("a", 60), title(repeat("a", 70)));
    try std.testing.expectEqualStrings(repeat("é", 60), title(repeat("é", 61)));
    try std.testing.expectEqualStrings("short", title("short"));
}
