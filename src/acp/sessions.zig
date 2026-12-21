//! `cx acp`'s sessions (M3c R3, R4, R13): a runtime for each project root, at most 4, and at
//! most 16 open sessions over them. Each session has its own permission state, tool state,
//! cancel flag, `cwd`, model and mode. Not locked: the server calls it under its mutex,
//! except `catalog`. Only the server's reader task uses `Sessions`.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const config = @import("../config/config.zig");
const gateway = @import("../gateway/gateway.zig");
const permissions = @import("../permissions/permissions.zig");
const runtime = @import("../runtime/runtime.zig");
const skills = @import("../skills/skills.zig");
const subagent = @import("../subagent/subagent.zig");
const tools = @import("../tools/tools.zig");
const server = @import("server.zig");
const chat = shared.chat;

pub const max_sessions = 16;
pub const max_projects = runtime.max_runtimes;
/// Closed sessions whose ids still reopen (R13).
pub const max_remembered = 256;
pub const no_model_text = "no model configured: start cx acp with --model provider/model or set \"model\" in ~/.cx/config.jsonc";

pub const Error = error{ OutOfMemory, Canceled, InvalidCwd, NotFound, Busy, TooManySessions, TooManyProjects, NoModel, StartFailed };

/// `waiting`: a prompt of the session is in line; `running`: its turn runs. Only `idle`
/// sessions close to make room.
pub const State = enum { idle, waiting, running };

pub const Project = struct {
    rt: *runtime.Runtime,
    /// R10: found once, when the runtime starts.
    skills: skills.Set,
    /// Open sessions over `rt`.
    sessions: usize = 0,

    fn close(p: *Project, gpa: std.mem.Allocator) void {
        p.skills.deinit();
        // M4a R20: a closing project's language servers end alongside its MCP servers.
        p.rt.shutdownServers();
        // C1 R33: a task or call may still use the runtime: it stays allocated, and `p` too.
        if (p.rt.leaked()) return;
        p.rt.deinit();
        gpa.destroy(p);
    }
};

pub const AcpSession = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    project: *Project,
    conv: *runtime.Conversation,
    /// Absolute; the session's tools work in it.
    cwd: []u8,
    permissions: permissions.State,
    tool_state: tools.State,
    /// `session/cancel` sets it; the next turn clears it.
    cancel: std.atomic.Value(bool) = .init(false),
    /// The model of the session's next turn.
    model: []u8,
    agent: *const subagent.Agent,
    /// The last turn's number: the first part of a `toolCallId` (R6). It only grows.
    turn_no: u32 = 0,
    state: State = .idle,
    last_used: u64 = 0,
    /// A model or mode chosen while a turn ran: the turn's end records it (R8, R9).
    meta_dirty: bool = false,

    pub fn id(s: *const AcpSession) []const u8 {
        return s.conv.sess.id;
    }
    pub fn rt(s: *const AcpSession) *runtime.Runtime {
        return s.project.rt;
    }
    pub fn modeName(s: *AcpSession) []const u8 {
        return s.permissions.getMode().name();
    }
    pub fn setMode(s: *AcpSession, mode: permissions.Mode) void {
        s.permissions.setMode(mode);
    }
    pub fn setModel(s: *AcpSession, model: []const u8) error{OutOfMemory}!void {
        const copy = try s.gpa.dupe(u8, model);
        s.gpa.free(s.model);
        s.model = copy;
    }

    fn destroy(s: *AcpSession) void {
        s.tool_state.deinit(s.io);
        s.permissions.deinit();
        s.conv.close();
        s.gpa.free(s.cwd);
        s.gpa.free(s.model);
        s.project.sessions -= 1;
        s.gpa.destroy(s);
    }
};

/// A closed session whose id still reopens, in the folder it had, and its last turn number:
/// turns whose user message never reached the history leave the count below it (R6).
const Remembered = struct { id: [20]u8, cwd: []u8, turn_no: u32 };

pub const Options = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    /// stderr.
    diag: *server.Out,
    /// `--model` and `--mode`.
    model: ?[]const u8 = null,
    mode: ?permissions.Mode = null,
};

/// R4: user messages that are not a compaction summary.
pub fn userTurns(history: []const chat.Message) u32 {
    var n: u32 = 0;
    for (history) |m| n += @intFromBool(m.role == .user and m.compacted == null);
    return n;
}

/// M3a R29: what the servers did since the last look, as `cx: warning:` lines.
pub fn mcpEvents(rt: *runtime.Runtime, diag: *server.Out) void {
    var arena = std.heap.ArenaAllocator.init(rt.gpa);
    defer arena.deinit();
    // Each source on its own: out of memory for one still drains the other.
    const lines = rt.mcp.takeEvents(arena.allocator()) catch &.{};
    for (lines) |l| diag.warning(rt.gpa, l);
    // M4a R19: and the language servers'.
    const more = rt.lsp.takeEvents(arena.allocator()) catch &.{};
    for (more) |l| diag.warning(rt.gpa, l);
}

fn validId(id: []const u8) bool {
    if (id.len != 20) return false;
    for (id) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

pub const Sessions = struct {
    o: Options,
    projects: [max_projects]?*Project = @splat(null),
    open: std.ArrayList(*AcpSession) = .empty,
    remembered: std.ArrayList(Remembered) = .empty,
    clock: u64 = 0,
    why_buf: [256]u8 = undefined,
    /// Why the last call failed, for the error reply.
    why: []const u8 = "",
    /// How many `catalog` sweeps ran: a test counts them (I1).
    sweeps: u32 = 0,
    /// Test only: called inside each `catalog` sweep, so a test can see what is held then.
    on_sweep: ?*const fn (*Sessions) void = null,
    /// Test only: `rt.copilot.stop_wait_ms` for each project's runtime (ML R12). The ACP test
    /// homes raise it, as `TestUi` does: on a loaded machine the Copilot task may not have
    /// finished its credential check within 250 ms of `Project.close`, which would then leave
    /// the project (`leaked()`) and the testing allocator would report it.
    copilot_stop_wait_ms: ?u32 = null,

    pub fn init(o: Options) Sessions {
        return .{ .o = o };
    }

    /// R1: every session and runtime closes; MCP servers end.
    pub fn deinit(x: *Sessions) void {
        for (x.open.items) |s| s.destroy();
        x.open.deinit(x.o.gpa);
        for (x.remembered.items) |r| x.o.gpa.free(r.cwd);
        x.remembered.deinit(x.o.gpa);
        for (&x.projects) |*p| if (p.*) |proj| {
            proj.close(x.o.gpa);
            p.* = null;
        };
    }

    fn fail(x: *Sessions, e: Error, comptime fmt: []const u8, args: anytype) Error {
        x.why = std.fmt.bufPrint(&x.why_buf, fmt, args) catch "the session could not start";
        return e;
    }

    fn touch(x: *Sessions, s: *AcpSession) void {
        x.clock += 1;
        s.last_used = x.clock;
    }

    pub fn find(x: *Sessions, id: []const u8) ?*AcpSession {
        for (x.open.items) |s| if (std.mem.eql(u8, s.id(), id)) {
            x.touch(s);
            return s;
        };
        return null;
    }

    /// R13: a remembered id opens again in its folder; null when it is not remembered.
    pub fn reopen(x: *Sessions, id: []const u8) Error!?*AcpSession {
        const r = for (x.remembered.items) |r| {
            if (std.mem.eql(u8, &r.id, id)) break r;
        } else return null;
        // A copy: `load` may close a session to make room, and that can drop `r` from the list.
        const cwd = try x.o.gpa.dupe(u8, r.cwd);
        defer x.o.gpa.free(cwd);
        return try x.load(id, cwd);
    }

    /// Closes `s` (idle) and remembers its id.
    pub fn close(x: *Sessions, s: *AcpSession) void {
        std.debug.assert(s.state == .idle);
        for (x.open.items, 0..) |o, i| if (o == s) {
            _ = x.open.orderedRemove(i);
            break;
        };
        x.remember(s.id(), s.cwd, s.turn_no);
        s.destroy();
    }

    fn remember(x: *Sessions, id: []const u8, cwd: []const u8, turn_no: u32) void {
        if (id.len != 20) return;
        for (x.remembered.items) |r| if (std.mem.eql(u8, &r.id, id)) return;
        if (x.remembered.items.len == max_remembered) {
            x.o.gpa.free(x.remembered.orderedRemove(0).cwd);
        }
        var r: Remembered = .{ .id = undefined, .cwd = x.o.gpa.dupe(u8, cwd) catch return, .turn_no = turn_no };
        @memcpy(&r.id, id);
        x.remembered.append(x.o.gpa, r) catch x.o.gpa.free(r.cwd);
    }

    /// R6: the last turn number of remembered `id`; 0 when it is not remembered.
    fn rememberedTurn(x: *Sessions, id: []const u8) u32 {
        for (x.remembered.items) |r| if (std.mem.eql(u8, &r.id, id)) return r.turn_no;
        return 0;
    }

    fn forget(x: *Sessions, id: []const u8) void {
        for (x.remembered.items, 0..) |r, i| if (std.mem.eql(u8, &r.id, id)) {
            x.o.gpa.free(x.remembered.orderedRemove(i).cwd);
            return;
        };
    }

    /// R13: room for one more session: the least recently used idle one closes.
    fn makeRoom(x: *Sessions) Error!void {
        if (x.open.items.len < max_sessions) return;
        var oldest: ?*AcpSession = null;
        for (x.open.items) |s| if (s.state == .idle and (oldest == null or s.last_used < oldest.?.last_used)) {
            oldest = s;
        };
        x.close(oldest orelse return x.fail(error.TooManySessions, "too many sessions at work", .{}));
    }

    /// R3: `cwd`, resolved (`/p/`, `/p` and `/p/x/..` are one folder, so one project), in
    /// `gpa`; the caller frees it.
    fn checkCwd(x: *Sessions, cwd: []const u8) Error![]u8 {
        if (!std.fs.path.isAbsolute(cwd)) return x.fail(error.InvalidCwd, "cwd must be an absolute path", .{});
        const resolved = try std.fs.path.resolveAlloc(x.o.gpa, &.{cwd});
        errdefer x.o.gpa.free(resolved);
        // R3: it must be a folder: a file would pass `access`, and `projectRoot` would walk up.
        var dir = std.Io.Dir.cwd().openDir(x.o.io, resolved, .{}) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            else => return x.fail(error.InvalidCwd, "cwd is not a folder cx can open", .{}),
        };
        dir.close(x.o.io);
        return resolved;
    }

    /// R3, R13: the runtime of `cwd`'s project root, started when there is none.
    fn projectFor(x: *Sessions, cwd: []const u8) Error!*Project {
        const root = shared.paths.projectRoot(x.o.gpa, x.o.io, cwd) catch return error.OutOfMemory;
        defer x.o.gpa.free(root);
        for (x.projects) |p| if (p) |proj| if (std.mem.eql(u8, proj.rt.root, root)) return proj;
        const slot = for (&x.projects) |*p| {
            if (p.* == null) break p;
        } else for (&x.projects) |*p| {
            if (p.*.?.sessions == 0) {
                p.*.?.close(x.o.gpa);
                p.* = null;
                break p;
            }
        } else return x.fail(error.TooManyProjects, "too many projects open", .{});
        slot.* = try x.startProject(cwd);
        return slot.*.?;
    }

    /// R3: as `cx ask` starts: config, trust (never asked here), MCP servers, agents, skills.
    fn startProject(x: *Sessions, cwd: []const u8) Error!*Project {
        const gpa = x.o.gpa;
        var warn: std.Io.Writer.Allocating = .init(gpa);
        defer warn.deinit();
        const rt = runtime.Runtime.initWith(gpa, x.o.io, x.o.env, cwd, &warn.writer) catch |e| {
            x.o.diag.text(warn.written());
            return switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                error.Canceled => error.Canceled,
                error.ConfigInvalid => x.fail(error.StartFailed, "{s}", .{config.lastError()}),
                else => x.fail(error.StartFailed, "could not start: {t}", .{e}),
            };
        };
        x.o.diag.text(warn.written());
        errdefer {
            rt.shutdownServers();
            // C1 R33: as `Project.close`.
            if (!rt.leaked()) rt.deinit();
        }
        // R3: an editor cannot answer the trust question: only a stored "yes" runs the project's
        // hooks and servers, its language servers included (M4a R9).
        rt.hooks.setProjectRuns(x.o.io, rt.trust_answer == true);
        rt.lsp.setTrusted(rt.hooks.projectRuns(x.o.io));
        if (rt.hooks.hasProject() and !rt.hooks.projectRuns(x.o.io)) {
            var buf: [256]u8 = undefined;
            x.o.diag.warning(gpa, runtime.skippedLine(&buf, rt.hooks.project.len, rt.hooks.projectServers(), rt.hooks.projectLanguageServers()));
        }
        try rt.startMcp();
        mcpEvents(rt, x.o.diag);
        // ML R8: once the runtime has started. No I/O here, so the server mutex may be held;
        // `catalog` reads the result at the next sweep.
        if (x.copilot_stop_wait_ms) |ms| rt.copilot.stop_wait_ms = ms;
        rt.startCopilotList(null);
        try rt.findAgents();
        var lines = std.heap.ArenaAllocator.init(gpa);
        defer lines.deinit();
        for (try rt.agents.startLines(lines.allocator())) |l| x.o.diag.warning(gpa, l);
        var set = try skills.find(gpa, x.o.io, rt.home, rt.root);
        errdefer set.deinit();
        const p = try gpa.create(Project);
        p.* = .{ .rt = rt, .skills = set };
        return p;
    }

    /// The session's own state over `conv`. Takes `conv` and `model`, also on errors.
    fn adopt(x: *Sessions, project: *Project, conv: *runtime.Conversation, cwd: []const u8, model: []const u8, mode: permissions.Mode) Error!*AcpSession {
        const gpa = x.o.gpa;
        const rt = project.rt;
        errdefer conv.close();
        const s = try gpa.create(AcpSession);
        errdefer gpa.destroy(s);
        const cwd_copy = try gpa.dupe(u8, cwd);
        errdefer gpa.free(cwd_copy);
        const model_copy = try gpa.dupe(u8, model);
        errdefer gpa.free(model_copy);
        s.* = .{
            .gpa = gpa,
            .io = x.o.io,
            .project = project,
            .conv = conv,
            .cwd = cwd_copy,
            // R3, R7: rules and places are the runtime's; approvals and mode are the session's.
            .permissions = .init(gpa, x.o.io, .{
                .mode = mode,
                .user_rules = rt.loaded.user_rules,
                .project_rules = rt.loaded.project_rules,
                .places = rt.permissions.places,
                .home = rt.home,
            }),
            .tool_state = .init(gpa),
            .model = model_copy,
            .agent = subagent.choose(&rt.agents, null, conv.recorded_agent, rt.cfg.default_agent).agent,
            .turn_no = userTurns(conv.history.items),
        };
        // Its warning was printed when the runtime started; a turn loads again (R7).
        s.permissions.load() catch |e| switch (e) {
            error.Canceled, error.OutOfMemory => |y| {
                s.permissions.deinit();
                s.tool_state.deinit(x.o.io);
                return y;
            },
            else => {},
        };
        conv.skills = &project.skills;
        project.sessions += 1;
        x.open.append(gpa, s) catch |e| {
            project.sessions -= 1;
            s.permissions.deinit();
            s.tool_state.deinit(x.o.io);
            return e;
        };
        x.touch(s);
        return s;
    }

    /// R4, R9: a stored session's recorded model (`""` for a new one), then `--model`, the
    /// agent's model, config `model`, `CX_MODEL`. ML R14: `vertex/<m>` as `google-cloud/<m>`,
    /// in `a` (`adopt` copies it).
    fn defaultModel(x: *Sessions, a: std.mem.Allocator, rt: *runtime.Runtime, recorded: []const u8, agent: *const subagent.Agent) error{OutOfMemory}!?[]const u8 {
        const env = x.o.env.get("CX_MODEL") orelse "";
        const m = if (recorded.len > 0) recorded else x.o.model orelse agent.model orelse rt.cfg.model orelse (if (env.len > 0) env else return null);
        return try gateway.models.canonicalRef(a, m);
    }

    fn defaultMode(x: *Sessions, rt: *runtime.Runtime) permissions.Mode {
        return x.o.mode orelse rt.permissions.getMode();
    }

    /// R3: a new session in `cwd`.
    pub fn create(x: *Sessions, given_cwd: []const u8) Error!*AcpSession {
        const cwd = try x.checkCwd(given_cwd);
        defer x.o.gpa.free(cwd);
        try x.makeRoom();
        const project = try x.projectFor(cwd);
        const rt = project.rt;
        const first = subagent.choose(&rt.agents, null, "", rt.cfg.default_agent).agent;
        var arena = std.heap.ArenaAllocator.init(x.o.gpa);
        defer arena.deinit();
        const model = try x.defaultModel(arena.allocator(), rt, "", first) orelse return x.fail(error.NoModel, "{s}", .{no_model_text});
        var diag: runtime.conversation.Diag = .{};
        const conv = runtime.Conversation.open(&rt.store, rt.root, .{ .new = model }, &diag) catch |e| switch (e) {
            error.Reported => return x.fail(error.StartFailed, "{s}", .{diag.text}),
            error.OutOfMemory, error.Canceled => |y| return y,
        };
        return x.adopt(project, conv, cwd, model, x.defaultMode(rt));
    }

    /// R4: the open session `id`, or the stored one of `cwd`'s project, loaded.
    pub fn load(x: *Sessions, id: []const u8, given_cwd: []const u8) Error!*AcpSession {
        if (x.find(id)) |s| {
            if (s.state != .idle) return x.fail(error.Busy, "a prompt is running in this session", .{});
            return s;
        }
        if (!validId(id)) return x.fail(error.NotFound, "session not found", .{});
        const cwd = try x.checkCwd(given_cwd);
        defer x.o.gpa.free(cwd);
        // C1 R30: an id the project does not have closes no session and starts no runtime.
        if (!try x.stored(cwd, id)) return x.fail(error.NotFound, "session not found", .{});
        // R6: read before `makeRoom`, which may push `id` out of the remembered list.
        const last_turn = x.rememberedTurn(id);
        try x.makeRoom();
        const project = try x.projectFor(cwd);
        const rt = project.rt;
        var diag: runtime.conversation.Diag = .{};
        const conv = runtime.Conversation.open(&rt.store, rt.root, .{ .id = id }, &diag) catch |e| switch (e) {
            // R4: unknown here, a task's session, or in use by another cx: not loadable.
            error.Reported => return x.fail(error.NotFound, "{s}", .{diag.text}),
            error.OutOfMemory, error.Canceled => |y| return y,
        };
        conv.load(&diag) catch |e| {
            conv.close();
            return switch (e) {
                error.Reported => x.fail(error.StartFailed, "{s}", .{diag.text}),
                error.OutOfMemory, error.Canceled => |y| y,
            };
        };
        const agent = subagent.choose(&rt.agents, null, conv.recorded_agent, rt.cfg.default_agent).agent;
        var arena = std.heap.ArenaAllocator.init(x.o.gpa);
        defer arena.deinit();
        const found = x.defaultModel(arena.allocator(), rt, conv.recorded_model, agent) catch |e| {
            conv.close();
            return e;
        };
        const model = found orelse {
            conv.close();
            return x.fail(error.NoModel, "{s}", .{no_model_text});
        };
        // R4, R8: the recorded mode, else the default.
        const mode = permissions.Mode.parse(conv.recorded_mode) orelse x.defaultMode(rt);
        const s = try x.adopt(project, conv, cwd, model, mode);
        // R6: a reopened session's numbers go on from its last turn, never back. C1 R29: nor
        // from the last one another process took (the meta's `acp_turn`).
        const stored_turn: u32 = @intCast(@min(conv.recorded_acp_turn, std.math.maxInt(u32)));
        s.turn_no = @max(s.turn_no, last_turn, stored_turn);
        x.forget(id);
        return s;
    }

    /// C1 R30: whether `cwd`'s project has the stored session `id`, found as `projectFor` and
    /// the runtime's store find it, without starting either.
    fn stored(x: *Sessions, cwd: []const u8, id: []const u8) Error!bool {
        const gpa = x.o.gpa;
        const root = shared.paths.projectRoot(gpa, x.o.io, cwd) catch return error.OutOfMemory;
        defer gpa.free(root);
        const home = shared.paths.cxHome(gpa, x.o.env) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            // The runtime fails to start and says why.
            error.NoHome => return true,
        };
        defer gpa.free(home);
        return runtime.conversation.sessionExists(gpa, x.o.io, home, root, id);
    }

    /// R9 (ML R2): `runtime.model_list.catalog` of `s`'s runtime, counted in `sweeps`. A
    /// credential check may read the Keychain (a `security` process on macOS): once per
    /// provider, so a handler sweeps once and reuses the list. The server calls it without its
    /// mutex: it reads only `s.project`, fixed for the session's life, and the runtime's config
    /// and gateway, which turns read without the mutex too; `s` and its runtime are closed only
    /// by the task that calls this.
    pub fn catalog(x: *Sessions, a: std.mem.Allocator, s: *AcpSession) error{ OutOfMemory, Canceled }![]const []const u8 {
        x.sweeps += 1;
        if (x.on_sweep) |f| f(x);
        return runtime.model_list.catalog(a, s.rt());
    }

    /// R9: the model list: `current`, then `cat` (from `catalog`) without it.
    pub fn withCurrent(a: std.mem.Allocator, current: []const u8, cat: []const []const u8) error{OutOfMemory}![]const []const u8 {
        return runtime.model_list.withCurrent(a, current, cat);
    }

    /// R9: `s`'s model list, with a sweep of its own.
    pub fn models(x: *Sessions, a: std.mem.Allocator, s: *AcpSession) error{ OutOfMemory, Canceled }![]const []const u8 {
        return withCurrent(a, s.model, try x.catalog(a, s));
    }
};

const T = std.testing;

/// A temporary home with `~/.cx/config.jsonc`, and project folders `p0`…`p5`, each a git root.
const Home = struct {
    tmp: std.testing.TmpDir,
    base: [:0]u8,
    env: std.process.Environ.Map,
    err: std.Io.Writer.Allocating,
    diag: server.Out = undefined,
    s: Sessions = undefined,

    fn init(h: *Home, user_config: []const u8, o: struct { model: ?[]const u8 = null, mode: ?permissions.Mode = null }) !void {
        const io = T.io;
        h.* = .{ .tmp = std.testing.tmpDir(.{}), .base = undefined, .env = .init(T.allocator), .err = .init(T.allocator) };
        try h.tmp.dir.createDirPath(io, "home/.cx");
        for (0..6) |i| {
            var b: [32]u8 = undefined;
            try h.tmp.dir.createDirPath(io, try std.fmt.bufPrint(&b, "p{d}/.git", .{i}));
        }
        try h.tmp.dir.createDirPath(io, "p0/sub");
        try h.tmp.dir.writeFile(io, .{ .sub_path = "home/.cx/config.jsonc", .data = user_config });
        h.base = try h.tmp.dir.realPathFileAlloc(io, ".", T.allocator);
        var buf: [4096]u8 = undefined;
        try h.env.put("HOME", try std.fmt.bufPrint(&buf, "{s}/home", .{h.base}));
        try h.env.put("CX_HOME", try std.fmt.bufPrint(&buf, "{s}/home/.cx", .{h.base}));
        try h.env.put("CX_NO_KEYCHAIN", "1");
        try h.env.put("PATH", "/usr/bin:/bin");
        h.diag = .init(io, &h.err.writer);
        h.s = .init(.{ .gpa = T.allocator, .io = io, .env = &h.env, .diag = &h.diag, .model = o.model, .mode = o.mode });
        h.s.copilot_stop_wait_ms = 60_000;
    }
    fn deinit(h: *Home) void {
        h.s.deinit();
        h.err.deinit();
        h.env.deinit();
        T.allocator.free(h.base);
        h.tmp.cleanup();
    }
    fn dir(h: *Home, a: std.mem.Allocator, sub: []const u8) ![]const u8 {
        return std.fmt.allocPrint(a, "{s}/{s}", .{ h.base, sub });
    }
};

test "M3c R3: a new session has its own state, cwd and cancel flag over its project's runtime" {
    var h: Home = undefined;
    try h.init("{\"model\":\"fake/m\"}", .{});
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = try h.s.create(try h.dir(a, "p0"));
    const two = try h.s.create(try h.dir(a, "p0/sub"));
    try T.expect(one.project == two.project);
    try T.expectEqual(@as(usize, 2), one.project.sessions);
    try T.expect(&one.permissions != &two.permissions);
    try T.expect(&one.tool_state != &two.tool_state);
    try T.expect(!std.mem.eql(u8, one.id(), two.id()));
    try T.expectEqualStrings(try h.dir(a, "p0/sub"), two.cwd);
    try T.expectEqualStrings("fake/m", one.model);
    try T.expectEqualStrings("ask", one.modeName());
    try T.expectEqualStrings("build", one.agent.name);
    one.setMode(.auto);
    try T.expectEqualStrings("auto", one.modeName());
    try T.expectEqualStrings("ask", two.modeName());
    one.cancel.store(true, .release);
    try T.expect(!two.cancel.load(.acquire));
    try T.expect(h.s.find(one.id()) == one);
    try T.expect(h.s.find("00000000000000000000") == null);
}

test "M3c R3, R8: a bad cwd is refused; no model is refused; --model and --mode come first" {
    {
        var h: Home = undefined;
        try h.init("{}", .{});
        defer h.deinit();
        var arena = std.heap.ArenaAllocator.init(T.allocator);
        defer arena.deinit();
        try T.expectError(error.InvalidCwd, h.s.create("relative/path"));
        try T.expectEqualStrings("cwd must be an absolute path", h.s.why);
        try T.expectError(error.InvalidCwd, h.s.create(try h.dir(arena.allocator(), "missing")));
        try h.tmp.dir.writeFile(T.io, .{ .sub_path = "p0/afile", .data = "x" });
        try T.expectError(error.InvalidCwd, h.s.create(try h.dir(arena.allocator(), "p0/afile")));
        try T.expectEqualStrings("cwd is not a folder cx can open", h.s.why);
        try T.expectError(error.NoModel, h.s.create(try h.dir(arena.allocator(), "p0")));
    }
    {
        var h: Home = undefined;
        try h.init("{\"model\":\"fake/m\",\"permission_mode\":\"accept-edits\"}", .{ .model = "fake/n" });
        defer h.deinit();
        var arena = std.heap.ArenaAllocator.init(T.allocator);
        defer arena.deinit();
        const s = try h.s.create(try h.dir(arena.allocator(), "p0"));
        try T.expectEqualStrings("fake/n", s.model);
        try T.expectEqualStrings("accept-edits", s.modeName());
    }
    {
        var h: Home = undefined;
        try h.init("{\"model\":\"fake/m\",\"permission_mode\":\"accept-edits\"}", .{ .mode = .full_access });
        defer h.deinit();
        var arena = std.heap.ArenaAllocator.init(T.allocator);
        defer arena.deinit();
        try T.expectEqualStrings("full-access", (try h.s.create(try h.dir(arena.allocator(), "p0"))).modeName());
    }
}

test "M3c R3 (M3): cwd is resolved: /p/, /p and /p/sub/.. are one folder and one project" {
    var h: Home = undefined;
    try h.init("{\"model\":\"fake/m\"}", .{});
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p0 = try h.dir(a, "p0");
    const one = try h.s.create(p0);
    const two = try h.s.create(try h.dir(a, "p0/"));
    const three = try h.s.create(try h.dir(a, "p0/sub/.."));
    try T.expect(one.project == two.project and two.project == three.project);
    try T.expectEqualStrings(p0, two.cwd);
    try T.expectEqualStrings(p0, three.cwd);
    var open: usize = 0;
    for (h.s.projects) |p| open += @intFromBool(p != null);
    try T.expectEqual(@as(usize, 1), open);
}

test "M3c R13: past 16 sessions the least recently used idle one closes, and its id reopens" {
    var h: Home = undefined;
    try h.init("{\"model\":\"fake/m\"}", .{});
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p0 = try h.dir(a, "p0");
    var ids: [max_sessions][]const u8 = undefined;
    for (&ids) |*id| id.* = try a.dupe(u8, (try h.s.create(p0)).id());
    // Used now: the oldest idle one is ids[1].
    _ = h.s.find(ids[0]);
    _ = try h.s.create(p0);
    try T.expect(h.s.find(ids[1]) == null);
    try T.expect(h.s.find(ids[0]) != null);
    const back = (try h.s.reopen(ids[1])).?;
    try T.expectEqualStrings(ids[1], back.id());
    try T.expectEqualStrings(p0, back.cwd);
    try T.expectEqual(@as(?*AcpSession, null), try h.s.reopen("ffffffffffffffffffff"));
}

test "M3c R13: when every session is busy, a new one is refused" {
    var h: Home = undefined;
    try h.init("{\"model\":\"fake/m\"}", .{});
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const p0 = try h.dir(arena.allocator(), "p0");
    for (0..max_sessions) |_| (try h.s.create(p0)).state = .running;
    try T.expectError(error.TooManySessions, h.s.create(p0));
    try T.expectEqualStrings("too many sessions at work", h.s.why);
}

test "M3c R13: a fifth project replaces one with no open session, else it is refused" {
    var h: Home = undefined;
    try h.init("{\"model\":\"fake/m\"}", .{});
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var held: [max_projects]*AcpSession = undefined;
    for (&held, 0..) |*s, i| s.* = try h.s.create(try h.dir(a, try std.fmt.allocPrint(a, "p{d}", .{i})));
    for (held) |s| s.state = .running;
    try T.expectError(error.TooManyProjects, h.s.create(try h.dir(a, "p4")));
    try T.expectEqualStrings("too many projects open", h.s.why);
    held[2].state = .idle;
    h.s.close(held[2]);
    const fifth = try h.s.create(try h.dir(a, "p4"));
    try T.expectEqualStrings(try h.dir(a, "p4"), fifth.project.rt.root);
}

test "M3c R4: load restores the model, mode and turn count; an open one is reused; unknown ids are NotFound" {
    var h: Home = undefined;
    try h.init("{\"model\":\"fake/m\"}", .{});
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p0 = try h.dir(a, "p0");
    const s = try h.s.create(p0);
    const id = try a.dupe(u8, s.id());
    try s.conv.recordChoice("fake/n", "auto");
    try T.expect(try h.s.load(id, p0) == s);
    h.s.close(s);
    const back = try h.s.load(id, p0);
    try T.expectEqualStrings("fake/n", back.model);
    try T.expectEqualStrings("auto", back.modeName());
    try T.expectEqual(@as(u32, 0), back.turn_no);
    back.state = .running;
    try T.expectError(error.Busy, h.s.load(id, p0));
    try T.expectError(error.NotFound, h.s.load("ffffffffffffffffffff", p0));
    try T.expectError(error.NotFound, h.s.load("../../etc", p0));
}

test "M3c R4 (I2): a loaded session keeps its recorded model over --model; a new one takes --model" {
    var h: Home = undefined;
    try h.init("{\"model\":\"fake/m\"}", .{ .model = "fake/flag" });
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p0 = try h.dir(a, "p0");
    const s = try h.s.create(p0);
    try T.expectEqualStrings("fake/flag", s.model);
    const id = try a.dupe(u8, s.id());
    try s.conv.recordChoice("fake/n", null);
    h.s.close(s);
    try T.expectEqualStrings("fake/n", (try h.s.load(id, p0)).model);
    h.s.close(h.s.find(id).?);
    try T.expectEqualStrings("fake/n", (try h.s.reopen(id)).?.model);
}

test "M3c R6, R13: a closed session's turn number survives eviction, reopen and load" {
    var h: Home = undefined;
    try h.init("{\"model\":\"fake/m\"}", .{});
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p0 = try h.dir(a, "p0");
    const s = try h.s.create(p0);
    const id = try a.dupe(u8, s.id());
    // Numbers were taken by turns whose user message never reached the history.
    s.turn_no = 5;
    try T.expectEqual(@as(u32, 0), userTurns(s.conv.history.items));
    // Evicted: the 16 sessions after it push it out.
    for (0..max_sessions) |_| _ = try h.s.create(p0);
    try T.expect(h.s.find(id) == null);
    const back = (try h.s.reopen(id)).?;
    try T.expect(back.turn_no >= 5);
    // Closed again, then loaded by id in the same process: still not lower.
    back.turn_no = 7;
    h.s.close(back);
    try T.expect((try h.s.load(id, p0)).turn_no >= 7);
}

test "M3c R4: turn numbers count user messages that are not a compaction summary" {
    const msgs = [_]chat.Message{
        .{ .role = .user, .text = "a" },
        .{ .role = .assistant, .text = "b" },
        .{ .role = .user, .text = "summary", .compacted = .{} },
        .{ .role = .user, .text = "c" },
    };
    try T.expectEqual(@as(u32, 2), userTurns(&msgs));
}

test "M3c R9: the model list: the current model, providers with a credential, and config providers' models" {
    var h: Home = undefined;
    try h.init("{\"model\":\"fake/m\",\"provider\":{\"fake\":{\"models\":[\"m\",\"n\"]}}}", .{});
    defer h.deinit();
    try h.env.put("ANTHROPIC_API_KEY", "sk-ant-test-secret-1234567890");
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try h.s.create(try h.dir(a, "p0"));
    const list = try h.s.models(a, s);
    try T.expectEqualStrings("fake/m", list[0]);
    var anthropic: usize = 0;
    var openai: usize = 0;
    var fake_n = false;
    for (list) |m| {
        if (std.mem.startsWith(u8, m, "anthropic/")) anthropic += 1;
        if (std.mem.startsWith(u8, m, "openai/")) openai += 1;
        if (std.mem.eql(u8, m, "fake/n")) fake_n = true;
    }
    try T.expect(anthropic >= 3);
    try T.expectEqual(@as(usize, 0), openai);
    try T.expect(fake_n);
    // Listed once.
    var seen: usize = 0;
    for (list) |m| seen += @intFromBool(std.mem.eql(u8, m, "fake/m"));
    try T.expectEqual(@as(usize, 1), seen);
}

test "M3c R3: an untrusted project with hooks gets the skipped line on stderr" {
    var h: Home = undefined;
    try h.init("{\"model\":\"fake/m\"}", .{});
    defer h.deinit();
    try h.tmp.dir.writeFile(T.io, .{ .sub_path = "p0/cx.jsonc", .data = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"true\"}]}]}}" });
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    _ = try h.s.create(try h.dir(arena.allocator(), "p0"));
    try T.expect(std.mem.indexOf(u8, h.err.written(), "cx: warning: 1 project hook skipped: this project is not trusted") != null);
}

test "M4a R9: without a stored yes, a project's language server is skipped and not trusted" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fake = try std.Io.Dir.cwd().realPathFileAlloc(T.io, @import("mcp_test_options").fake_lsp_path, a);
    var h: Home = undefined;
    try h.init(try std.fmt.allocPrint(a, "{{\"model\":\"fake/m\",\"lsp\":{{\"fake\":{{\"command\":[{f}],\"extensions\":[\".zig\"]}}}}}}", .{std.json.fmt(fake, .{})}), .{});
    defer h.deinit();
    _ = try h.s.create(try h.dir(a, "p0"));
    try T.expect(std.mem.indexOf(u8, h.err.written(), "cx: warning: 1 language server skipped: this project is not trusted") != null);
    const p = for (h.s.projects) |x| {
        if (x) |proj| break proj;
    } else return error.NoProject;
    try T.expect(!p.rt.lsp.trusted);
    try T.expectEqual(@as(usize, 1), p.rt.hooks.projectLanguageServers());
}

test "C1 R29: load goes on from the meta's acp_turn when it is greater than the count and the remembered number" {
    var h: Home = undefined;
    try h.init("{\"model\":\"fake/m\"}", .{});
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p0 = try h.dir(a, "p0");
    const s = try h.s.create(p0);
    const id = try a.dupe(u8, s.id());
    // As another process left it: 7 turns taken, none of them in this process's memory.
    try s.conv.recordTurn(7);
    h.s.close(s);
    try T.expectEqual(@as(u32, 0), h.s.rememberedTurn(id));
    try T.expectEqual(@as(u32, 7), (try h.s.load(id, p0)).turn_no);
}

test "C1 R30: loading an id this project does not have closes no session and starts no runtime" {
    var h: Home = undefined;
    try h.init("{\"model\":\"fake/m\"}", .{});
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p0 = try h.dir(a, "p0");
    var ids: [max_sessions][]const u8 = undefined;
    for (&ids) |*id| id.* = try a.dupe(u8, (try h.s.create(p0)).id());
    // A valid id, in another project: p1 has no runtime yet.
    try T.expectError(error.NotFound, h.s.load("ffffffffffffffffffff", try h.dir(a, "p1")));
    try T.expectEqualStrings("session not found", h.s.why);
    // And in p0, whose runtime is open: still no session closes.
    try T.expectError(error.NotFound, h.s.load("ffffffffffffffffffff", p0));
    try T.expectEqual(@as(usize, max_sessions), h.s.open.items.len);
    for (ids) |id| try T.expect(h.s.find(id) != null);
    var open: usize = 0;
    for (h.s.projects) |p| open += @intFromBool(p != null);
    try T.expectEqual(@as(usize, 1), open);
}

test "C1 R33: a project whose runtime leaked is left allocated: no rt.deinit, no destroy" {
    var h: Home = undefined;
    try h.init("{\"model\":\"fake/m\"}", .{});
    defer h.deinit();
    // The leaking project lives in an arena of its own, freed here at the end, so that
    // `std.testing.allocator` sees none of it.
    var own = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer own.deinit();
    const oa = own.allocator();
    const p0 = try h.dir(oa, "p0");
    var warn: std.Io.Writer.Allocating = .init(oa);
    const rt = try runtime.Runtime.initWith(oa, T.io, &h.env, p0, &warn.writer);
    const set = try skills.find(oa, T.io, rt.home, rt.root);
    const p = try oa.create(Project);
    p.* = .{ .rt = rt, .skills = set };
    rt.lsp.leaks.store(true, .release);
    p.close(oa);
    // `rt.deinit` would have freed `rt.cwd` (its bytes overwritten in a debug build).
    try T.expectEqualStrings(p0, rt.cwd);
    try T.expect(rt.leaked());
    // The servers did end.
    try T.expect(rt.lsp.closed);
}

test "ML R14: --model vertex/<m> gives a new session google-cloud/<m>" {
    var h: Home = undefined;
    try h.init("{}", .{ .model = "vertex/gemini-2.5-pro" });
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const s = try h.s.create(try h.dir(arena.allocator(), "p0"));
    try T.expectEqualStrings("google-cloud/gemini-2.5-pro", s.model);
}

test "ML R8, R10: a project's runtime asks Copilot once; the next sweep lists Copilot's models" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cl = runtime.copilot_list;
    const copilot = try cl.TestServer.start(T.allocator, T.io, try cl.response(a, "200 OK", cl.test_reply_body), false);
    defer copilot.deinit();
    var h: Home = undefined;
    try h.init(try copilot.config(a), .{});
    defer h.deinit();
    try h.tmp.dir.writeFile(T.io, .{ .sub_path = "home/.cx/auth.json", .data = cl.test_auth_json });
    const s = try h.s.create(try h.dir(a, "p0"));
    for (0..2000) |_| {
        if (s.rt().copilotList() != .pending) break;
        try T.io.sleep(.fromMilliseconds(5), .awake);
    }
    try T.expect(s.rt().copilotList() == .ready);
    const list = try h.s.models(a, s);
    var fetched_only = false;
    for (list) |m| {
        try T.expect(!std.mem.eql(u8, m, "copilot/claude-sonnet-5"));
        if (std.mem.eql(u8, m, "copilot/o9-copilot-only")) fetched_only = true;
    }
    try T.expect(fetched_only);
    try T.expectEqual(@as(u32, 1), copilot.requests.load(.acquire));
}
