//! One child turn (M4b-1 R24): what `task`'s runner ran inline (M3b R15–R27), for the runner
//! and for `cx workflow`. The child has its own tool state, history and gauge, and reports
//! through the locked surface of `child_surface.Shared`. With a parent agent it is offered the
//! tools both agents allow and both agents' rules; without one, only its own agent's.
const std = @import("std");
const shared_mod = @import("../shared/shared.zig");
const agent = @import("../agent/agent.zig");
const config = @import("../config/config.zig");
const gateway = @import("../gateway/gateway.zig");
const hooks = @import("../hooks/hooks.zig");
const permissions = @import("../permissions/permissions.zig");
const session = @import("../session/session.zig");
const skills = @import("../skills/skills.zig");
const tools = @import("../tools/tools.zig");
const defs = @import("defs.zig");
const child_surface = @import("child_surface.zig");
const offer = @import("offer.zig");
const Running = @import("running.zig").Running;
const chat = shared_mod.chat;

/// What the child turn borrows; it outlives the call.
pub const ChildParts = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    cfg: *const config.Config,
    gw: *gateway.Gateway,
    registry: *const tools.Registry,
    net: *shared_mod.net.Client,
    mcp: ?*const tools.McpSet = null,
    hooks: ?*hooks.Hooks = null,
    skills: ?*const skills.Set = null,
    diagnoser: ?tools.Diagnoser = null,
    permissions: *permissions.State,
    yes: bool,
    cancel: *std.atomic.Value(bool),
    /// The locked surface every child of one parent (or one workflow) reports through.
    shared: *child_surface.Shared,
    /// The parent turn's agent; null for a workflow turn.
    parent: ?*const defs.Agent = null,
    parent_session_id: []const u8,
};

/// A worktree the child works in: its path is the turn's root and cwd, its places the turn's.
pub const ChildTree = struct {
    name: []const u8,
    path: []const u8,
    id: []const u8 = "",
    places: permissions.patterns.Places,
};

pub const ChildRun = struct {
    /// Holds `ChildResult`'s strings.
    out: std.mem.Allocator,
    agent: *const defs.Agent,
    model: []const u8,
    prompt: []const u8,
    /// The child's own session; the caller closes it.
    session: *session.Session,
    /// `ChildSurface.label` and `task_id`.
    label: []const u8,
    id: []const u8,
    root: []const u8,
    cwd: []const u8,
    tree: ?ChildTree = null,
    /// The config's `max_steps`.
    max_steps: u32,
    /// R18 of M3b: the session's history goes on.
    resumed: bool = false,
};

pub const ChildResult = struct {
    status: agent.TurnResult.Status,
    capped: bool = false,
    /// The last assistant text of this run that is not blank; "" for none.
    final: []const u8 = "",
    /// Why the turn failed, redacted; "" otherwise.
    reason: []const u8 = "",
    /// An `std.Io` cancel reached the call (the caller's task is being cancelled).
    io_canceled: bool = false,
};

/// The reason in place of one that could not be redacted after a cancel.
pub const cancelled_reason = "the reason is left out: the task was cancelled";

pub fn runChild(parts: ChildParts, run: ChildRun) error{OutOfMemory}!ChildResult {
    var history_arena = std.heap.ArenaAllocator.init(parts.gpa);
    defer history_arena.deinit();
    const ha = history_arena.allocator();
    var history: std.ArrayList(chat.Message) = .empty;
    var gauge: chat.Gauge = .{};
    if (run.resumed) {
        // M3b R18: the child's history goes on; its tool state starts empty.
        const bytes = run.session.logBytes(parts.gpa) catch |e| return failed(parts, run, e);
        defer parts.gpa.free(bytes);
        const loaded = session.replay.load(ha, bytes) catch |e| return failed(parts, run, e);
        history.appendSlice(ha, loaded.messages) catch |e| return failed(parts, run, e);
        for (loaded.messages) |m| gauge.added(m);
    }
    const start = history.items.len;
    var state = tools.State.init(parts.gpa);
    defer state.deinit(parts.io);
    var surface: child_surface.ChildSurface = .{ .gpa = parts.gpa, .io = parts.io, .shared = parts.shared, .task_id = run.id, .label = run.label, .model = run.model };
    defer surface.deinit();
    var running: Running = undefined;
    running.init(run.agent);
    // Must not move while the turn runs: `offered` points at `both`.
    var both: offer.Both = undefined;
    var offered: tools.Offered = undefined;
    var rules: [2]permissions.decide.AgentRules = undefined;
    var child: agent.Turn = .{
        .gpa = parts.gpa,
        .io = parts.io,
        .env = parts.env,
        .cfg = parts.cfg,
        .gw = parts.gw,
        .registry = parts.registry,
        .session = run.session,
        .history = &history,
        .history_arena = ha,
        .surface = surface.surface(),
        .cancel = parts.cancel,
        .model_ref = run.model,
        // M3b R32: a worktree is the child's project.
        .root = if (run.tree) |t| t.path else run.root,
        .cwd = if (run.tree) |t| t.path else run.cwd,
        .yes = parts.yes,
        .permissions = parts.permissions,
        .tool_state = &state,
        .net = parts.net,
        .gauge = &gauge,
        .skills = parts.skills,
        .mcp = parts.mcp,
        .hooks = parts.hooks,
        .hook_session = null,
        .child = .{ .parent_session_id = parts.parent_session_id, .agent = run.agent.name },
        // M4a R26: the parent's language servers; the worktree is the child's root.
        .diagnoser = parts.diagnoser,
    };
    running.apply(&child, run.max_steps);
    if (parts.parent) |p| {
        both = .{ .parent = p, .child = run.agent };
        offered = both.offered();
        rules = .{
            .{ .agent = p.name, .rules = p.rules },
            .{ .agent = run.agent.name, .rules = run.agent.rules },
        };
        child.offered = &offered;
        child.agent_rules = &rules;
    }
    child.places = if (run.tree) |t| t.places else null;
    const res = agent.runTurn(&child, run.prompt) catch |e| return failed(parts, run, e);
    // M3b R23: a call nobody could approve ends the parent's turn as the child's.
    if (res.status == .denied_noninteractive) parts.shared.nobody.store(true, .release);
    const final = try run.out.dupe(u8, finalText(history.items[start..]));
    const why = if (res.status == .failed) try clean(parts, run, surface.failure()) else Clean{};
    return .{ .status = res.status, .capped = res.capped, .final = final, .reason = why.text, .io_canceled = why.canceled };
}

/// M3b R34: an error of the child's turn is its failure; the caller goes on.
fn failed(parts: ChildParts, run: ChildRun, e: anyerror) error{OutOfMemory}!ChildResult {
    if (e == error.Canceled) return .{ .status = .cancelled, .io_canceled = true };
    const why = try clean(parts, run, if (e == error.OutOfMemory) "out of memory" else @errorName(e));
    return .{ .status = .failed, .reason = why.text, .io_canceled = why.canceled };
}

const Clean = struct { text: []const u8 = "", canceled: bool = false };

/// M3b R16: `err` without the secrets of the child's model, in `run.out`.
fn clean(parts: ChildParts, run: ChildRun, err: []const u8) error{OutOfMemory}!Clean {
    if (err.len == 0) return .{};
    const text = gateway.secrets.redact(parts.gw, run.out, &.{run.model}, err) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return .{ .text = cancelled_reason, .canceled = true },
    };
    return .{ .text = text };
}

/// M3b R16: the last assistant text of this run that is not blank; "" for none.
pub fn finalText(messages: []const chat.Message) []const u8 {
    var i = messages.len;
    while (i > 0) {
        i -= 1;
        const m = messages[i];
        if (m.role == .assistant and !chat.isBlank(m.text)) return m.text;
    }
    return "";
}

test "M4b-1 R24: a child in a tree with no parent agent: its agent's tools only, its final text, its session" {
    const LoopHarness = agent.test_loop.LoopHarness;
    const h = try LoopHarness.init("{\"text\":\"looked\"}\n", 10, &.{});
    defer h.deinit();
    const a = h.history_arena.allocator();
    h.registry = tools.Registry.init(tools.builtin(&h.cfg));
    try h.tmp.dir.createDirPath(h.io, "tree");
    const tree_path = try std.fs.path.join(a, &.{ h.base, "tree" });
    var shared_state: child_surface.Shared = .{ .parent = h.turn().surface, .parent_session = h.sess };
    const explore = &defs.builtins[2];
    try std.testing.expectEqualStrings("explore", explore.name);
    const sess = try h.store.createChildIn(h.root, "fake/m", .{ .parent = h.sess.id, .agent = "explore", .title = "look" });
    defer sess.close();
    const res = try runChild(.{
        .gpa = h.gpa,
        .io = h.io,
        .env = &h.env,
        .cfg = &h.cfg,
        .gw = &h.gw,
        .registry = &h.registry,
        .net = &h.net,
        .permissions = &h.permissions,
        .yes = false,
        .cancel = &h.cancel,
        .shared = &shared_state,
        .parent_session_id = h.sess.id,
    }, .{
        .out = a,
        .agent = explore,
        .model = "fake/m",
        .prompt = "look around",
        .session = sess,
        .label = "explore: ",
        .id = sess.id,
        .root = h.root,
        .cwd = h.root,
        .tree = .{ .name = "tree", .path = tree_path, .places = try tools.targets.places(a, h.io, &h.env, tree_path) },
        .max_steps = 10,
    });
    try std.testing.expectEqual(agent.TurnResult.Status.done, res.status);
    try std.testing.expectEqualStrings("looked", res.final);
    try std.testing.expectEqualStrings("", res.reason);
    // Only `explore`'s tools are offered: no parent agent widens or narrows them.
    const log = try h.readFakeLog();
    try std.testing.expect(std.mem.indexOf(u8, log, "\"read\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, log, "\"write\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, log, "\"shell\"") == null);
    // The turn is in the child's session.
    const bytes = try sess.logBytes(h.gpa);
    defer h.gpa.free(bytes);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "look around") != null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "looked") != null);
}

test "M4b-1 R24: a failing child's reason is redacted" {
    const LoopHarness = agent.test_loop.LoopHarness;
    const h = try LoopHarness.init("{\"fail\":{\"status\":400,\"body\":\"bad request\"}}\n", 10, &.{});
    defer h.deinit();
    const a = h.history_arena.allocator();
    h.registry = tools.Registry.init(tools.builtin(&h.cfg));
    var shared_state: child_surface.Shared = .{ .parent = h.turn().surface, .parent_session = h.sess };
    const sess = try h.store.createChildIn(h.root, "fake/m", .{ .parent = h.sess.id, .agent = "general", .title = "x" });
    defer sess.close();
    const res = try runChild(.{ .gpa = h.gpa, .io = h.io, .env = &h.env, .cfg = &h.cfg, .gw = &h.gw, .registry = &h.registry, .net = &h.net, .permissions = &h.permissions, .yes = false, .cancel = &h.cancel, .shared = &shared_state, .parent_session_id = h.sess.id }, .{ .out = a, .agent = &defs.builtins[3], .model = "fake/m", .prompt = "go", .session = sess, .label = "", .id = sess.id, .root = h.root, .cwd = h.root, .max_steps = 10 });
    try std.testing.expectEqual(agent.TurnResult.Status.failed, res.status);
    try std.testing.expect(res.reason.len > 0);
}
