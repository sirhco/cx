//! What the UI does after its first paint: the runtime, the session to resume, the skills and
//! the agents (moved from `run.zig`, M3b phase 2).
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("../shared/shared.zig");
const config = @import("../config/config.zig");
const runtime = @import("../runtime/runtime.zig");
const skills_mod = @import("../skills/skills.zig");
const subagent = @import("../subagent/subagent.zig");
const run = @import("run.zig");
const Options = run.Options;
const Ui = run.Ui;
const Tty = @import("tty.zig").Tty;

/// Builds the runtime and opens a session if one was asked for.
pub const Load = struct {
    o: *const Options,
    arena: std.heap.ArenaAllocator,
    tty: ?*const Tty = null,
    done: std.atomic.Value(bool) = .init(false),
    // Valid once `done` is set:
    rt: ?*runtime.Runtime = null,
    conv: ?*runtime.Conversation = null,
    /// Found after the runtime and the conversation (R28); `finishLoading` takes them.
    skills: ?skills_mod.Set = null,
    /// Empty when none is set.
    model: []const u8 = "",
    /// ML R3: the model list (`runtime.model_list.catalog`), made last; in `arena`.
    models: ?[]const []const u8 = null,
    /// The start agent (M3b R9), and the skip and note lines of the agents (R5).
    chosen: ?subagent.Chosen = null,
    agent_lines: []const []const u8 = &.{},
    /// Lines for the transcript.
    warnings: []const u8 = "",
    /// Why cx cannot start.
    failure: ?[]const u8 = null,

    pub fn task(l: *Load) void {
        // A pipe to hold loading up in tests: opening it waits until somebody opens it for writing.
        if (builtin.mode == .debug) if (l.o.env.get("CX_TEST_LOAD_AFTER")) |pipe| if (std.Io.Dir.cwd().openFile(l.o.io, pipe, .{})) |f| f.close(l.o.io) else |_| {};
        l.o.load(l) catch |e| {
            l.failure = std.fmt.allocPrint(l.arena.allocator(), "could not start: {t}", .{e}) catch "out of memory";
        };
        l.done.store(true, .release);
        l.tty.?.wakeUp();
    }

    pub fn run(l: *Load) anyerror!void {
        const o = l.o;
        const a = l.arena.allocator();
        const cwd = o.cwd orelse try shared.paths.cwdAlloc(a, o.io);
        var warn: std.Io.Writer.Allocating = .init(a);
        const rt = runtime.Runtime.initWith(o.gpa, o.io, o.env, cwd, &warn.writer) catch |e| {
            if (e != error.ConfigInvalid) return e;
            // `lastError` belongs to this thread.
            l.failure = try a.dupe(u8, config.lastError());
            return;
        };
        l.rt = rt;
        if (o.mode) |m| rt.permissions.setMode(m);
        // M3a R8, R10: after the first paint, as everything here (on macOS, collecting the
        // provider secrets may run `security`). A dim line wakes the loop: the pipe's write end
        // is non-blocking, and `leave` shuts the servers down before it closes the pipe.
        rt.mcp.wake = .{ .ctx = @constCast(l.tty.?), .f = Ui.wake };
        try rt.startMcp();
        l.warnings = warn.written();
        var diag: runtime.conversation.Diag = .{};
        const choice: ?runtime.Conversation.Choice = if (o.cont) .newest else if (o.resume_id) |id| .{ .id = id } else null;
        if (choice) |c| l.conv = runtime.Conversation.start(&rt.store, rt.root, c, &diag) catch |e| {
            if (e != error.Reported) return e;
            l.failure = try a.dupe(u8, diag.text);
            return;
        };
        // R28: after the first paint, like everything here.
        l.skills = try skills_mod.find(o.gpa, o.io, rt.home, rt.root);
        // M3b R3–R5, R9: after the first paint, like everything here.
        try rt.findAgents();
        l.agent_lines = try rt.agents.startLines(a);
        const chosen = subagent.choose(&rt.agents, o.agent, if (l.conv) |c| c.recorded_agent else "", rt.cfg.default_agent);
        l.chosen = chosen;
        // C1 R10 (D2), as in `cx ask`: the option, `--agent`'s model, the session's, the model of
        // the agent in effect without `--agent`, the config, the environment.
        const recorded = if (l.conv) |c| c.recorded_model else "";
        const recorded_agent = if (l.conv) |c| c.recorded_agent else "";
        const start = subagent.startModel(&rt.agents, o.model, o.agent, recorded_agent, recorded, rt.cfg.default_agent, rt.cfg.model orelse o.env.get("CX_MODEL")) orelse "";
        // ML R14: `vertex/<m>` as `google-cloud/<m>`: `--model`, `CX_MODEL`, a resumed session's.
        l.model = try a.dupe(u8, try shared.model_ref.canonicalRef(a, start));
        // ML R3: last, so the session, the skills and the agents are ready first: on macOS a
        // provider's credential check may run `security`. Once per run; the UI loop never checks.
        l.models = try runtime.model_list.catalog(a, rt);
    }
};
