//! One agent turn's setup that `cx ask` and `cx acp` share (M3c, "Shared turn setup"): the
//! `agent.Turn` over a conversation, its primary agent (`subagent.Running`), its `task` runner,
//! and the tools the conversation fixes. The UI keeps its own copy in `ui/run.zig`.
const std = @import("std");
const agent = @import("../agent/agent.zig");
const permissions = @import("../permissions/permissions.zig");
const skills = @import("../skills/skills.zig");
const subagent = @import("../subagent/subagent.zig");
const tools = @import("../tools/tools.zig");
const Runtime = @import("runtime.zig").Runtime;
const Conversation = @import("conversation.zig").Conversation;

pub const Parts = struct {
    conv: *Conversation,
    surface: agent.Surface,
    model: []const u8,
    /// The turn's primary agent (`subagent.choose`).
    agent: *const subagent.Agent,
    cancel: *std.atomic.Value(bool),
    /// The folder the turn's tools work in.
    cwd: []const u8,
    permissions: *permissions.State,
    tool_state: *tools.State,
    skills: ?*const skills.Set = null,
    yes: bool = false,
};

/// Must not move between `init` and `deinit`: `turn` points into it, and the runner into `turn`.
pub const TurnRig = struct {
    rt: *Runtime,
    conv: *Conversation,
    turn: agent.Turn,
    running: subagent.Running,
    runner: subagent.Runner,

    pub fn init(rig: *TurnRig, rt: *Runtime, p: Parts) error{OutOfMemory}!void {
        rig.rt = rt;
        rig.conv = p.conv;
        rig.turn = .{
            .gpa = rt.gpa,
            .io = rt.io,
            .env = rt.env,
            .cfg = &rt.cfg,
            .gw = &rt.gw,
            .registry = &rt.registry,
            .session = p.conv.sess,
            .history = &p.conv.history,
            .history_arena = p.conv.arena.allocator(),
            .surface = p.surface,
            .cancel = p.cancel,
            .model_ref = p.model,
            .root = rt.root,
            .cwd = p.cwd,
            .yes = p.yes,
            .tool_state = p.tool_state,
            .permissions = p.permissions,
            .net = &rt.net,
            .gauge = &p.conv.gauge,
            .hooks = &rt.hooks,
            .hook_session = &p.conv.hook_session,
            .skills = p.skills,
            // M4a R26: `cx ask` and `cx acp` reach the language servers through it.
            .diagnoser = rt.diagnoser(),
        };
        // M3b R1, R6–R8: the agent's tools, rules, prompt and step limit.
        rig.running.init(p.agent);
        rig.running.apply(&rig.turn, rt.cfg.max_steps);
        // M3b R14–R27: the turn's `task` calls.
        try rig.runner.init(rt.gpa, &rig.turn, .{ .store = &rt.store, .agents = &rt.agents, .parent = p.agent, .max_steps = rt.cfg.max_steps });
    }

    pub fn deinit(rig: *TurnRig) void {
        rig.runner.deinit();
    }

    /// M3a R12, R13: waits for starting servers on the turn's own cancel flag (`error.Cancelled`
    /// when it is set meanwhile: no request was sent), then the turn uses the conversation's fixed
    /// set. The line names the servers that are not ready, or is null.
    pub fn prepare(rig: *TurnRig, a: std.mem.Allocator) error{ OutOfMemory, Canceled, Cancelled }!?[]const u8 {
        const line = try rig.rt.prepareToolsFor(a, rig.conv, rig.turn.cancel);
        rig.turn.registry = &rig.conv.mcp.?.registry;
        rig.turn.mcp = rig.conv.mcp;
        return line;
    }
};
