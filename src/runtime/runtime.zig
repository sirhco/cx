//! Runtime front door: everything one cx process needs to run agent turns, built once
//! from the cwd and the environment: config, HTTP client, credentials, model gateway,
//! session store, tool state and the tool registry.
//!
//! `Runtime` is heap-allocated because its parts point at each other (the gateway holds
//! `&cfg`, `&net` and `&creds`). `deinit` tears down in reverse, and the gateway always
//! goes before `net`, `creds`, `cfg` and `env`: abandoned model attempts still use them.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const config = @import("../config/config.zig");
const auth = @import("../auth/auth.zig");
const gateway = @import("../gateway/gateway.zig");
const session = @import("../session/session.zig");
const permissions = @import("../permissions/permissions.zig");
const tools = @import("../tools/tools.zig");
const hooks = @import("../hooks/hooks.zig");
const mcp = @import("../mcp/mcp.zig");
const lsp = @import("../lsp/lsp.zig");
const subagent = @import("../subagent/subagent.zig");
const agent = @import("../agent/agent.zig");
pub const conversation = @import("conversation.zig");
pub const Conversation = conversation.Conversation;
pub const Ledger = @import("ledger.zig").Ledger;
pub const TurnRig = @import("turn_rig.zig").TurnRig;
pub const TurnParts = @import("turn_rig.zig").Parts;
/// ML R1: the model list of `/model` and of the editor's model picker.
pub const model_list = @import("model_list.zig");
/// ML R8–R12: Copilot's own model list, fetched once per runtime in the background.
pub const copilot_list = @import("copilot_list.zig");
pub const CopilotView = copilot_list.View;
/// What `/mcp` shows of a server (M3a R28), and its state.
pub const McpView = mcp.manager.View;
pub const McpState = mcp.manager.State;

/// M3c R13, R14: the most runtimes (project roots) `cx acp` keeps at once.
pub const max_runtimes = 4;

/// M2c R10 (M3c R3, M4a R9): the stderr line for project hooks, MCP servers and language servers
/// that do not run, because nobody answered the trust question (`cx ask`, `cx acp`). A part
/// with a count of 0 is left out; the parts are joined by ", " and " and ".
pub fn skippedLine(buf: *[256]u8, hooks_: usize, servers: usize, language: usize) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    const parts = [_]struct { n: usize, what: []const u8 }{
        .{ .n = hooks_, .what = "project hook" },
        .{ .n = servers, .what = "project MCP server" },
        .{ .n = language, .what = "language server" },
    };
    var total: usize = 0;
    for (parts) |p| total += @intFromBool(p.n > 0);
    var shown: usize = 0;
    for (parts) |p| {
        if (p.n == 0) continue;
        if (shown > 0) w.writeAll(if (shown == total - 1) " and " else ", ") catch unreachable;
        w.print("{d} {s}{s}", .{ p.n, p.what, if (p.n == 1) "" else "s" }) catch unreachable;
        shown += 1;
    }
    w.writeAll(" skipped: this project is not trusted; answer the question in cx, or pass --trust-project") catch unreachable;
    return w.buffered();
}

pub const Runtime = struct {
    /// Must be thread-safe: concurrent tools allocate from it (see `agent.Turn.gpa`).
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    loaded: config.Loaded,
    /// `loaded.value`; lives as long as the runtime.
    cfg: config.Config,
    /// Absolute cwd and its project root (nearest ancestor holding `.git`, else cwd).
    cwd: []u8,
    root: []u8,
    /// The state directory (`CX_HOME` or `~/.cx`).
    home: []u8,
    net: shared.net.Client,
    creds: auth.Credentials,
    gw: gateway.Gateway,
    store: session.Store,
    tool_state: tools.State,
    /// The mode, rules and approvals. The UI changes them while a turn runs.
    permissions: permissions.State,
    permissions_arena: std.heap.ArenaAllocator,
    registry: tools.Registry,
    /// The user's and the project's hooks, and whether the project's run (M2c R8). The UI
    /// changes that with the trust question and `/hooks`.
    hooks: hooks.Hooks,
    /// The stored answer for the project's hooks as they are now; null: none (M2c R7).
    trust_answer: ?bool,
    /// Set to stop the running turn (SIGINT).
    cancel: std.atomic.Value(bool),
    /// The MCP servers of the config (M3a). `startMcp` starts them.
    mcp: mcp.Manager,
    /// M4a R6: the listed language servers and their lines; as long as `lsp`.
    lsp_arena: std.heap.ArenaAllocator,
    /// M4a: the language servers, started by edits once the project is trusted.
    lsp: lsp.Manager,
    /// The agents (M3b R3): the built-ins until `findAgents` reads the rest.
    agents: subagent.Set,
    /// M3a R31: the provider secrets for `redactProviders`, in wiped memory. `secrets_mutex` is a
    /// leaf lock: nothing is called while it is held but `shared.secret.redact`.
    secrets_wiping: shared.secret.Wiping,
    secrets_mutex: std.Io.Mutex = .init,
    secrets_arena: ?std.heap.ArenaAllocator = null,
    secrets_list: []const []const u8 = &.{},
    /// ML R8–R12: Copilot's model list. `startCopilotList` starts it; `shutdownServers` stops it.
    copilot: copilot_list.CopilotList,

    comptime {
        // For the parent turn and each child that runs at once (M3b R35): background shell jobs
        // (two groups each), the foreground command, a wave of hooks and one more. Only one turn
        // runs at a time, also in `cx acp` (M3c R14). Then, for each runtime `cx acp` keeps, the
        // hooks of a conversation, one group per MCP server and one per language server (M4a R27).
        std.debug.assert(shared.process.max_groups >= (1 + subagent.max_children) * (2 * tools.max_shell_jobs + 1 + hooks.max_parallel + 1) + max_runtimes * (hooks.max_parallel + mcp.max_servers + lsp.max_servers));
    }

    /// Builds the runtime for the process cwd, printing config warnings to stderr.
    /// `init.gpa` is thread-safe (documented by `std.process.Init`).
    pub fn init(init_: std.process.Init) !*Runtime {
        const cwd = try shared.paths.cwdAlloc(init_.gpa, init_.io);
        defer init_.gpa.free(cwd);
        var buf: [512]u8 = undefined;
        var w = std.Io.File.stderr().writerStreaming(init_.io, &buf);
        defer w.interface.flush() catch {};
        return initWith(init_.gpa, init_.io, init_.environ_map, cwd, &w.interface);
    }

    /// `init` with every input explicit. `cwd_abs` must be absolute; it is copied.
    /// Config warnings go to `warn` as `cx: warning: <text>` lines. A broken config
    /// fails with `error.ConfigInvalid` (message in `config.lastError()`).
    pub fn initWith(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, cwd_abs: []const u8, warn: *std.Io.Writer) !*Runtime {
        var loaded = try config.load(gpa, io, env, cwd_abs);
        errdefer loaded.deinit();
        for (loaded.warnings) |text| writeWarning(gpa, warn, text) catch {};
        warn.flush() catch {};

        const rt = try gpa.create(Runtime);
        errdefer gpa.destroy(rt);
        const cwd = try gpa.dupe(u8, cwd_abs);
        errdefer gpa.free(cwd);
        const root = try shared.paths.projectRoot(gpa, io, cwd);
        errdefer gpa.free(root);
        const home = try shared.paths.cxHome(gpa, env);
        errdefer gpa.free(home);
        var parena = std.heap.ArenaAllocator.init(gpa);
        errdefer parena.deinit();
        // C1 R16: copies in the permissions arena, with the real spelling of absolute patterns.
        const user_rules = try permissions.resolveRules(parena.allocator(), io, loaded.user_rules);
        const project_rules = try permissions.resolveRules(parena.allocator(), io, loaded.project_rules);
        var state: permissions.State = .init(gpa, io, .{
            // `config.load` has checked it.
            .mode = if (loaded.value.permission_mode) |m| permissions.Mode.parse(m) orelse .ask else .ask,
            .user_rules = user_rules,
            .project_rules = project_rules,
            .places = try tools.targets.places(parena.allocator(), io, env, root),
            .home = home,
        });
        errdefer state.deinit();
        state.load() catch |e| switch (e) {
            error.Canceled, error.OutOfMemory => return e,
            else => {
                const text = try std.mem.concat(parena.allocator(), u8, &.{ "the remembered approvals are not used: ", permissions.storeErrorText(e) });
                writeWarning(gpa, warn, text) catch {};
                warn.flush() catch {};
            },
        };
        // M4a R6: the project's language servers; their lines are part of what trust covers.
        var larena = std.heap.ArenaAllocator.init(gpa);
        errdefer larena.deinit();
        const listed = try listServers(larena.allocator(), io, env, root, state.places.real_root, loaded.lsp);
        const lines = try larena.allocator().alloc([]const u8, listed.len);
        for (listed, lines) |l, *o| o.* = l.line;
        // M2c R6, R8 (M3a R6, M4a R7): read only when the project has hooks, MCP servers or
        // language servers. In the UI this runs after the first paint.
        var hook_lists = hooks.Hooks.init(loaded.user_hooks, loaded.project_hooks, loaded.project_mcp, lines, false);
        var trust_answer: ?bool = null;
        if (hook_lists.hasProject()) {
            const looked = try hooks.trust.lookup(parena.allocator(), io, home, state.places.real_root, &hook_lists.print);
            if (looked.warning) |text| {
                writeWarning(gpa, warn, text) catch {};
                warn.flush() catch {};
            }
            trust_answer = looked.answer;
            hook_lists.runs_project = looked.answer orelse false;
        }
        // Before `rt.*`: nothing is started yet, so it may move.
        var manager = try mcp.Manager.init(gpa, io, env, null, loaded.user_mcp, loaded.project_mcp);
        errdefer manager.deinit();
        rt.* = .{
            .gpa = gpa,
            .io = io,
            .env = env,
            .loaded = loaded,
            .cfg = loaded.value,
            .cwd = cwd,
            .root = root,
            .home = home,
            .net = try shared.net.Client.init(gpa, io, env),
            .creds = undefined,
            .gw = undefined,
            .store = session.Store.init(gpa, io, home),
            .tool_state = tools.State.init(gpa),
            .permissions = state,
            .permissions_arena = parena,
            .registry = undefined,
            .hooks = hook_lists,
            .trust_answer = trust_answer,
            .cancel = .init(false),
            .mcp = manager,
            .lsp_arena = larena,
            // R9: the stored answer; `cx ask` and `cx acp` set it again, the UI on Trust.
            .lsp = lsp.Manager.init(gpa, io, env, listed, hook_lists.runs_project, .{}),
            .agents = .builtinsOnly(gpa),
            .secrets_wiping = .init(gpa),
            .copilot = .init(gpa, io),
        };
        rt.creds = auth.Credentials.init(gpa, io, env, home, &rt.cfg, &rt.net);
        rt.gw = gateway.Gateway.init(gpa, io, env, &rt.cfg, &rt.net, &rt.creds);
        rt.registry = tools.Registry.init(tools.builtin(&rt.cfg));
        rt.mcp.net = &rt.net;
        rt.mcp.redactor = .{ .ctx = rt, .f = redactProviders };
        return rt;
    }

    /// M3a R31: what servers say, with every provider secret cx knows replaced, from the list
    /// `refreshSecrets` collected: no store read, no process, no cancel point. Runs under the
    /// manager's mutex and the transports' locks, so `secrets_mutex` is taken last and alone.
    fn redactProviders(ctx: *anyopaque, a: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
        const self: *Runtime = @ptrCast(@alignCast(ctx));
        self.secrets_mutex.lockUncancelable(self.io);
        defer self.secrets_mutex.unlock(self.io);
        return shared.secret.redact(a, text, self.secrets_list);
    }

    /// M3a R31: collects the provider secrets cx knows (the environment, the config, the auth
    /// store; never the network) into wiped memory, for `redactProviders`. Collects outside
    /// `secrets_mutex` and swaps under it.
    pub fn refreshSecrets(self: *Runtime) error{ Canceled, OutOfMemory }!void {
        var fresh = std.heap.ArenaAllocator.init(self.secrets_wiping.allocator());
        errdefer fresh.deinit();
        const list = try gateway.secrets.known(&self.gw, fresh.allocator(), &.{});
        self.secrets_mutex.lockUncancelable(self.io);
        var old = self.secrets_arena;
        self.secrets_arena = fresh;
        self.secrets_list = list;
        self.secrets_mutex.unlock(self.io);
        if (old) |*o| o.deinit();
    }

    /// M3a R8, R10, R14: starts the allowed servers, each on a task of its own, and returns at
    /// once. Call it once, after the first paint, when the trust answer is known. A user server's
    /// `PATH` is cx's without the project's folders (and a linked worktree's main folder).
    pub fn startMcp(self: *Runtime) error{ OutOfMemory, Canceled }!void {
        // Without a server nothing is redacted: no store read (on macOS, a `security` process).
        // A project server counts before the Trust answer, which may start it later.
        if (self.mcp.hasEnabled()) try self.refreshSecrets();
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const real_root = self.permissions.places.real_root;
        const main = try shared.paths.worktreeMain(a, self.io, real_root);
        const excluded: []const []const u8 = if (main) |m| try a.dupe([]const u8, &.{m}) else &.{};
        const path = self.env.get("PATH");
        const user_path = (try shared.paths.programPath(a, self.io, path, real_root, excluded)) orelse "/dev/null";
        const home: ?[]const u8 = if (self.env.get("HOME")) |h| (if (h.len > 0 and std.fs.path.isAbsolute(h)) h else null) else null;
        try self.mcp.start(.{ .home = home, .root = self.root, .user_path = user_path, .project_path = path }, self.hooks.projectRuns(self.io));
    }

    /// M4a R26: the turn's way to the language servers; `tools` never imports `lsp`.
    pub fn diagnoser(self: *Runtime) tools.Diagnoser {
        return .{ .ctx = self, .afterWriteFn = afterWrite };
    }

    fn afterWrite(ctx: *anyopaque, arena: std.mem.Allocator, w: tools.Written) error{ OutOfMemory, Canceled }![]const u8 {
        const self: *Runtime = @ptrCast(@alignCast(ctx));
        const files = try arena.alloc(lsp.File, w.files.len);
        for (w.files, files) |f, *o| o.* = .{ .abs = f.abs, .text = f.text };
        return self.lsp.afterWrite(arena, .{ .root = w.root, .files = files, .gone = w.gone, .cancel = w.cancel, .patch = w.patch });
    }

    /// M4a R20: the language servers end on a task of their own while the MCP servers end, so
    /// ending cx takes no longer than MCP's bound (M3a R17). The front ends call this where they
    /// called `mcp.shutdown()`. ML R12: first the Copilot list's wake goes and its request is
    /// told to stop; it ends alongside, and is waited for until `copilot.stop_wait_ms` after
    /// this call at most, else it is marked leaked.
    pub fn shutdownServers(self: *Runtime) void {
        const until = std.Io.Timestamp.now(self.io, .awake).toMilliseconds() + self.copilot.stop_wait_ms;
        self.copilot.stopBegin();
        defer self.copilot.stopEnd(until);
        var f = self.io.concurrent(lsp.Manager.shutdown, .{&self.lsp}) catch {
            self.mcp.shutdown();
            self.lsp.shutdown();
            return;
        };
        self.mcp.shutdown();
        f.await(self.io);
    }

    /// C1 R33: an MCP transport or a language server's client was left to a task or call that
    /// may still use this runtime; ML R12: or the Copilot list's request. Front ends check it
    /// after `shutdownServers` and end the process instead of calling `deinit`.
    pub fn leaked(self: *const Runtime) bool {
        return self.mcp.leaked() or self.lsp.leaked() or self.copilot.leaks.load(.acquire);
    }

    /// ML R8: starts this runtime's one Copilot model-list attempt on a task of its own and
    /// returns at once: no I/O, so the UI loop and ACP's server mutex may call it. Later calls do
    /// nothing. `wake`, when set, is called when the list is in or failed, until
    /// `shutdownServers`.
    pub fn startCopilotList(self: *Runtime, wake: ?mcp.manager.Wake) void {
        self.copilot.start(&self.gw, wake);
    }

    /// ML R10, R11: what the attempt has come to, read under the list's lock. A `ready` list and
    /// a `failed` reason stay valid until `deinit`.
    pub fn copilotList(self: *Runtime) CopilotView {
        return self.copilot.view();
    }

    /// M3a R12, R13: before the first turn of `conv`, waits until no allowed server is starting
    /// (`error.Cancelled` when `cancel` is set meanwhile), then fixes its set. Returns the line
    /// that names the servers that are not ready, or null. Does nothing more once the set is
    /// fixed; while a server may run, the secrets are collected again before every turn.
    pub fn prepareTools(self: *Runtime, a: std.mem.Allocator, conv: *Conversation) error{ OutOfMemory, Canceled, Cancelled }!?[]const u8 {
        return self.prepareToolsFor(a, conv, &self.cancel);
    }

    /// `prepareTools` for a turn with a cancel flag of its own (M3c R3: each `cx acp` session).
    pub fn prepareToolsFor(self: *Runtime, a: std.mem.Allocator, conv: *Conversation, cancel: *const std.atomic.Value(bool)) error{ OutOfMemory, Canceled, Cancelled }!?[]const u8 {
        // Every turn: a key stored since the last one (`cx auth login` in another terminal; cx
        // has no sign-in inside a running session) is redacted from this turn on. Only while a
        // server is allowed, which is when anything is redacted: else no store read at all.
        if (self.mcp.hasAllowed()) try self.refreshSecrets();
        if (conv.mcp != null) return null;
        try self.mcp.waitStarting(cancel);
        const snap = try self.mcp.snapshot(a);
        // M3b R14: the `task` tool joins here, its description fixed for the conversation.
        const ta = conv.tools_arena.allocator();
        const task = try subagent.task_tool.tool(ta, &self.agents);
        const list = try std.mem.concat(ta, tools.Tool, &.{ self.registry.list, &.{task} });
        conv.mcp = try tools.McpSet.create(self.gpa, &self.mcp, list, snap.ready);
        if (snap.missing.len == 0) return null;
        return try std.fmt.allocPrint(a, "MCP: going on without {s} (/mcp)", .{try std.mem.join(a, ", ", snap.missing)});
    }

    /// Whether a request that was stopped has not ended yet, so that `deinit` would wait.
    pub fn busy(self: *Runtime) bool {
        return self.gw.busy() or self.tool_state.fetches.busy(self.io);
    }

    /// Kills background shell jobs, waits for abandoned model attempts, then frees
    /// everything. Close any session first: tools that use it have ended by then.
    pub fn deinit(self: *Runtime) void {
        const gpa = self.gpa;
        // ML R12: first: the Copilot request uses the gateway, its credentials, net and the
        // config. Waits for both of its tasks with no bound.
        self.copilot.deinit();
        // Then: servers use env, net, the gateway (redaction) and the config's lists.
        self.mcp.deinit();
        // The language servers use env and `loaded`'s strings.
        self.lsp.deinit();
        self.lsp_arena.deinit();
        // It borrows the strings of `loaded`.
        self.agents.deinit();
        if (self.secrets_arena) |*s| s.deinit();
        self.tool_state.deinit(self.io);
        self.permissions.deinit();
        self.permissions_arena.deinit();
        // Before net, creds, cfg and env: orphaned attempts still use them.
        self.gw.deinit();
        self.creds.deinit();
        self.net.deinit();
        self.loaded.deinit();
        gpa.free(self.home);
        gpa.free(self.root);
        gpa.free(self.cwd);
        gpa.destroy(self);
    }

    /// M3b R3–R5: the agents of the user and of this project. Reads files: after the first
    /// paint. The old set goes only once the new one exists.
    pub fn findAgents(self: *Runtime) error{ OutOfMemory, Canceled }!void {
        const set = try subagent.find(self.gpa, self.io, self.home, self.root, self.loaded.user_agents, &self.cfg);
        self.agents.deinit();
        self.agents = set;
    }
};

/// M4a R6: the servers the config leaves, then the ones the project lists. A bare command is
/// looked up on `PATH` without the project's folders and a linked worktree's main folder.
fn listServers(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, root: []const u8, real_root: []const u8, rules: config.lsp_rules.Rules) error{ OutOfMemory, Canceled }![]const lsp.Listed {
    const list = try lsp.resolve(a, rules);
    if (list.len == 0) return &.{};
    const main = try shared.paths.worktreeMain(a, io, real_root);
    const excluded: []const []const u8 = if (main) |m| try a.dupe([]const u8, &.{m}) else &.{};
    return lsp.detect(a, io, env.get("PATH"), list, root, real_root, excluded);
}

/// `text` may quote a repository.
fn writeWarning(gpa: std.mem.Allocator, w: *std.Io.Writer, text: []const u8) !void {
    const safe = try shared.sanitize.line(gpa, text);
    defer gpa.free(safe);
    try w.print("cx: warning: {s}\n", .{safe});
}

test "initWith loads project config, finds the root, and deinit frees everything" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/.git");
    try tmp.dir.createDirPath(io, "repo/sub");
    try tmp.dir.createDirPath(io, "home");
    // A project layer may not set credentials: it is stripped with a warning.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/cx.jsonc", .data = "{ \"model\": \"fake/m\", \"max_steps\": 7, \"provider\": { \"x\": { \"apiKey\": \"sk-secret-value\" } } }" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const home = try std.fs.path.join(gpa, &.{ base, "home" });
    defer gpa.free(home);
    const sub = try std.fs.path.join(gpa, &.{ base, "repo", "sub" });
    defer gpa.free(sub);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("CX_HOME", home);
    try env.put("CX_NO_KEYCHAIN", "1");

    var warn_buf: [2048]u8 = undefined;
    var warn: std.Io.Writer = .fixed(&warn_buf);
    const rt = try Runtime.initWith(gpa, io, &env, sub, &warn);
    defer rt.deinit();
    try std.testing.expectEqualStrings("fake/m", rt.cfg.model.?);
    try std.testing.expectEqual(@as(u32, 7), rt.cfg.max_steps);
    try std.testing.expect(std.mem.endsWith(u8, rt.root, "/repo"));
    try std.testing.expectEqualStrings(sub, rt.cwd);
    try std.testing.expectEqualStrings(home, rt.home);
    try std.testing.expect(rt.registry.find("read") != null);
    try std.testing.expect(!rt.busy());
    try std.testing.expect(!rt.cancel.load(.acquire));
    try std.testing.expect(std.mem.indexOf(u8, warn.buffered(), "cx: warning: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, warn.buffered(), "sk-secret-value") == null);
    // Sessions land under the runtime's home.
    const s = try rt.store.create(rt.root, "fake/m");
    s.close();
}

test "R3, R18, R22: the mode, the rules and the approvals come from the files" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { store: ?[]const u8, approvals: usize, warning: ?[]const u8 }{
        .{ .store = null, .approvals = 0, .warning = null },
        .{ .store = "{\"projects\":{\"ROOT\":[{\"site\":\"a.com\"}],\"/other\":[{\"site\":\"b.com\"},{\"site\":\"c.com\"}]}}", .approvals = 1, .warning = null },
        .{ .store = "{broken", .approvals = 0, .warning = "cx: warning: the remembered approvals are not used: permissions.json cannot be read; correct or delete it\n" },
        .{ .store = shared.text.repeat(" ", 1 << 20), .approvals = 0, .warning = "cx: warning: the remembered approvals are not used: permissions.json is larger than 1 MiB; make it smaller or delete it\n" },
    }) |c| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        for ([_][]const u8{ "repo/.git", "home" }) |d| try tmp.dir.createDirPath(io, d);
        const base = try tmp.dir.realPathFileAlloc(io, ".", a);
        const root = try std.fs.path.join(a, &.{ base, "repo" });
        try tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = "{\"permission_mode\":\"auto\",\"permissions\":[{\"tool\":\"shell\",\"pattern\":\"x\",\"action\":\"allow\"}]}" });
        try tmp.dir.writeFile(io, .{ .sub_path = "repo/cx.jsonc", .data = "{\"permissions\":[{\"tool\":\"web\",\"action\":\"deny\"},{\"tool\":\"read\",\"action\":\"ask\"}]}" });
        if (c.store) |text| try tmp.dir.writeFile(io, .{ .sub_path = "home/permissions.json", .data = try std.mem.replaceOwned(u8, a, text, "ROOT", root) });
        var env: std.process.Environ.Map = .init(gpa);
        defer env.deinit();
        try env.put("CX_HOME", try std.fs.path.join(a, &.{ base, "home" }));
        try env.put("CX_NO_KEYCHAIN", "1");
        var warn: std.Io.Writer.Allocating = .init(a);
        const rt = try Runtime.initWith(gpa, io, &env, root, &warn.writer);
        defer rt.deinit();
        try std.testing.expectEqualStrings(c.warning orelse "", warn.written());
        const p = try rt.permissions.policy(a);
        try std.testing.expectEqual(permissions.Mode.auto, p.mode);
        try std.testing.expectEqual(@as(usize, 1), p.user_rules.len);
        try std.testing.expectEqual(permissions.RuleTool.shell, p.user_rules[0].tool);
        try std.testing.expectEqual(@as(usize, 2), p.project_rules.len);
        try std.testing.expectEqual(permissions.RuleTool.web, p.project_rules[0].tool);
        try std.testing.expectEqual(c.approvals, p.project_approvals.len);
    }
}

test "a warning is one line without controls of the terminal" {
    var buf: [100]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeWarning(std.testing.allocator, &w, "a\u{9b}2Jb\u{202e}c\nd\te");
    try std.testing.expectEqualStrings("cx: warning: abc d e\n", w.buffered());
}

test "initWith reports a broken config as ConfigInvalid" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = "{ \"max_steps\": \"many\" }" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const home = try std.fs.path.join(gpa, &.{ base, "home" });
    defer gpa.free(home);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("CX_HOME", home);
    var warn_buf: [256]u8 = undefined;
    var warn: std.Io.Writer = .fixed(&warn_buf);
    try std.testing.expectError(error.ConfigInvalid, Runtime.initWith(gpa, io, &env, base, &warn));
    try std.testing.expect(std.mem.indexOf(u8, config.lastError(), "max_steps") != null);
}

test "M2c R6, R8: the project's hooks run only with a stored yes for their fingerprint" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "repo/.git", "home" }) |d| try tmp.dir.createDirPath(io, d);
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const root = try std.fs.path.join(a, &.{ base, "repo" });
    const home = try std.fs.path.join(a, &.{ base, "home" });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"echo user\"}]}]}}" });
    const project = "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"Bash\",\"hooks\":[{\"type\":\"command\",\"command\":\"echo project\"}]}]}}";
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/cx.jsonc", .data = project });
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("CX_HOME", home);
    try env.put("CX_NO_KEYCHAIN", "1");
    {
        var warn: std.Io.Writer.Allocating = .init(a);
        const rt = try Runtime.initWith(gpa, io, &env, root, &warn.writer);
        defer rt.deinit();
        try std.testing.expectEqual(@as(usize, 1), rt.hooks.user.len);
        try std.testing.expectEqual(@as(usize, 1), rt.hooks.project.len);
        try std.testing.expectEqual(null, rt.trust_answer);
        try std.testing.expect(!rt.hooks.projectRuns(io));
        try hooks.trust.store(a, io, home, rt.permissions.places.real_root, &rt.hooks.print, true, 1);
    }
    {
        var warn: std.Io.Writer.Allocating = .init(a);
        const rt = try Runtime.initWith(gpa, io, &env, root, &warn.writer);
        defer rt.deinit();
        try std.testing.expectEqual(@as(?bool, true), rt.trust_answer);
        try std.testing.expect(rt.hooks.projectRuns(io));
    }
    // Another command is another fingerprint: no answer for it.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/cx.jsonc", .data = "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"Bash\",\"hooks\":[{\"type\":\"command\",\"command\":\"echo changed\"}]}]}}" });
    {
        var warn: std.Io.Writer.Allocating = .init(a);
        const rt = try Runtime.initWith(gpa, io, &env, root, &warn.writer);
        defer rt.deinit();
        try std.testing.expectEqual(null, rt.trust_answer);
        try std.testing.expect(!rt.hooks.projectRuns(io));
        try std.testing.expectEqualStrings("", warn.written());
    }
    // A broken file holds no answers, and says so once.
    try tmp.dir.writeFile(io, .{ .sub_path = "home/trusted.json", .data = "{broken" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/cx.jsonc", .data = project });
    {
        var warn: std.Io.Writer.Allocating = .init(a);
        const rt = try Runtime.initWith(gpa, io, &env, root, &warn.writer);
        defer rt.deinit();
        try std.testing.expectEqual(null, rt.trust_answer);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, warn.written(), "trusted.json cannot be read"));
    }
}

test {
    std.testing.refAllDecls(@This());
}

test {
    _ = @import("conversation.zig");
    _ = @import("ledger.zig");
    _ = @import("turn_rig.zig");
    _ = @import("tool_schemas_test.zig");
    _ = @import("model_list.zig");
    _ = @import("copilot_list.zig");
    _ = @import("copilot_list_test.zig");
}

const McpRig = struct {
    tmp: std.testing.TmpDir,
    base: [:0]u8,
    env: std.process.Environ.Map,
    rt: *Runtime = undefined,
    conv: *Conversation = undefined,

    fn init(user_config: []const u8) !*McpRig {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        const r = try gpa.create(McpRig);
        r.* = .{ .tmp = std.testing.tmpDir(.{}), .base = undefined, .env = .init(gpa) };
        try r.tmp.dir.createDirPath(io, "repo/.git");
        try r.tmp.dir.createDirPath(io, "home/.cx");
        r.base = try r.tmp.dir.realPathFileAlloc(io, ".", gpa);
        // M4a: `BASE` in the config stands for the temp folder.
        const filled = try std.mem.replaceOwned(u8, gpa, user_config, "BASE", r.base);
        defer gpa.free(filled);
        try r.tmp.dir.writeFile(io, .{ .sub_path = "home/.cx/config.jsonc", .data = filled });
        var buf: [4096]u8 = undefined;
        try r.env.put("HOME", try std.fmt.bufPrint(&buf, "{s}/home", .{r.base}));
        try r.env.put("CX_HOME", try std.fmt.bufPrint(&buf, "{s}/home/.cx", .{r.base}));
        try r.env.put("CX_NO_KEYCHAIN", "1");
        try r.env.put("PATH", "/usr/bin:/bin");
        try r.env.put("ANTHROPIC_API_KEY", "sk-ant-test-secret-1234567890");
        var warn_buf: [2048]u8 = undefined;
        var warn: std.Io.Writer = .fixed(&warn_buf);
        r.rt = try Runtime.initWith(gpa, io, &r.env, try std.fmt.bufPrint(&buf, "{s}/repo", .{r.base}), &warn);
        var diag: conversation.Diag = .{};
        r.conv = try Conversation.start(&r.rt.store, r.rt.root, .{ .new = "fake/m" }, &diag);
        return r;
    }

    fn deinit(r: *McpRig) void {
        const gpa = std.testing.allocator;
        r.conv.close();
        r.rt.deinit();
        r.env.deinit();
        gpa.free(r.base);
        r.tmp.cleanup();
        gpa.destroy(r);
    }
};

test "M3a R12, R13: the first turn's set waits, names the servers that are not ready, and is fixed once" {
    const r = try McpRig.init("{\"model\":\"fake/m\",\"mcp\":{\"gone\":{\"type\":\"local\",\"command\":[\"/nonexistent/cx-test-server\"]}}}");
    defer r.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try r.rt.startMcp();
    try std.testing.expectEqualStrings("MCP: going on without gone (/mcp)", (try r.rt.prepareTools(a, r.conv)).?);
    const set = r.conv.mcp.?;
    try std.testing.expect(set.registry.find("read") != null);
    try std.testing.expect(!set.toolbox);
    try std.testing.expectEqual(@as(?[]const u8, null), try r.rt.prepareTools(a, r.conv));
    try std.testing.expect(r.conv.mcp.? == set);
}

test "M3a R12: Esc while a server starts ends the wait, and the conversation has no set" {
    const r = try McpRig.init("{\"mcp\":{\"slow\":{\"type\":\"local\",\"command\":[\"/bin/sleep\",\"30\"],\"timeout_ms\":60000}}}");
    defer r.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try r.rt.startMcp();
    r.rt.cancel.store(true, .release);
    try std.testing.expectError(error.Cancelled, r.rt.prepareTools(arena.allocator(), r.conv));
    try std.testing.expect(r.conv.mcp == null);
}

test "M3a R31: the manager's redactor replaces the provider secrets that cx knows" {
    const r = try McpRig.init("{}");
    defer r.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try r.rt.refreshSecrets();
    const red = r.rt.mcp.redactor.?;
    try std.testing.expectEqualStrings("key [REDACTED] x", try red.f(red.ctx, arena.allocator(), "key sk-ant-test-secret-1234567890 x"));
}

test "M3a R31: a stored key is redacted from the list collected once; redacting reads no store" {
    const r = try McpRig.init("{}");
    defer r.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var st = auth.store.Store.init(std.testing.allocator, std.testing.io, &r.env, r.rt.gw.creds.home);
    try st.put("copilot", .{ .oauth = .{ .refresh_token = "copilot-refresh-fake-1", .access_token = "copilot-access-fake-1" } });
    try r.rt.refreshSecrets();
    // The store is empty now: a redactor that read it again (and, on macOS, spawned
    // `security` for its key) would leave the token.
    _ = try st.remove("copilot");
    const red = r.rt.mcp.redactor.?;
    try std.testing.expectEqualStrings("t [REDACTED] [REDACTED]", try red.f(red.ctx, arena.allocator(), "t copilot-access-fake-1 copilot-refresh-fake-1"));
    // The next conversation's refresh sees the store as it is.
    try r.rt.refreshSecrets();
    try std.testing.expectEqualStrings("t copilot-access-fake-1", try red.f(red.ctx, arena.allocator(), "t copilot-access-fake-1"));
}

test "M3a R31: a key stored while a conversation runs (cx auth login elsewhere) is redacted from its next turn" {
    // A server that fails at once: it is enabled and allowed, so secrets are collected.
    const r = try McpRig.init("{\"mcp\":{\"gone\":{\"type\":\"local\",\"command\":[\"/nonexistent/cx-test-server\"]}}}");
    defer r.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try r.rt.startMcp();
    _ = try r.rt.prepareTools(arena.allocator(), r.conv);
    try std.testing.expect(r.conv.mcp != null);
    const red = r.rt.mcp.redactor.?;
    try std.testing.expectEqualStrings("t copilot-access-fake-2", try red.f(red.ctx, arena.allocator(), "t copilot-access-fake-2"));
    var st = auth.store.Store.init(std.testing.allocator, std.testing.io, &r.env, r.rt.gw.creds.home);
    try st.put("copilot", .{ .oauth = .{ .refresh_token = "copilot-refresh-fake-2", .access_token = "copilot-access-fake-2" } });
    // The second turn of the same conversation: its set is kept, its secrets are not.
    _ = try r.rt.prepareTools(arena.allocator(), r.conv);
    try std.testing.expectEqualStrings("t [REDACTED]", try red.f(red.ctx, arena.allocator(), "t copilot-access-fake-2"));
}

test "M3a R31: without MCP servers no turn reads the auth store" {
    const r = try McpRig.init("{}");
    defer r.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var st = auth.store.Store.init(std.testing.allocator, std.testing.io, &r.env, r.rt.gw.creds.home);
    try st.put("copilot", .{ .oauth = .{ .refresh_token = "copilot-refresh-fake-3", .access_token = "copilot-access-fake-3" } });
    const before = auth.store.test_reads.load(.monotonic);
    try r.rt.startMcp();
    _ = try r.rt.prepareTools(arena.allocator(), r.conv);
    _ = try r.rt.prepareTools(arena.allocator(), r.conv);
    try std.testing.expectEqual(before, auth.store.test_reads.load(.monotonic));
    try std.testing.expect(r.conv.mcp != null);
}

test "M3a R31: with a server, each refresh reads the auth store once and hides a stored key" {
    const r = try McpRig.init("{\"mcp\":{\"gone\":{\"type\":\"local\",\"command\":[\"/nonexistent/cx-test-server\"]}}}");
    defer r.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var st = auth.store.Store.init(std.testing.allocator, std.testing.io, &r.env, r.rt.gw.creds.home);
    try st.put("copilot", .{ .oauth = .{ .refresh_token = "copilot-refresh-fake-4", .access_token = "copilot-access-fake-4" } });
    try st.put("openai", .{ .api_key = "sk-openai-stored-fake-4" });
    var before = auth.store.test_reads.load(.monotonic);
    try r.rt.startMcp();
    try std.testing.expectEqual(before + 1, auth.store.test_reads.load(.monotonic));
    before = auth.store.test_reads.load(.monotonic);
    _ = try r.rt.prepareTools(arena.allocator(), r.conv);
    try std.testing.expectEqual(before + 1, auth.store.test_reads.load(.monotonic));
    const red = r.rt.mcp.redactor.?;
    try std.testing.expectEqualStrings("[REDACTED] [REDACTED] [REDACTED] [REDACTED]", try red.f(red.ctx, arena.allocator(), "copilot-access-fake-4 copilot-refresh-fake-4 sk-openai-stored-fake-4 sk-ant-test-secret-1234567890"));
}

test "M3b R3: the runtime starts with the built-ins and finds the agents when asked" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/.git");
    try tmp.dir.createDirPath(io, "repo/.cx/agents");
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.cx/agents/foo.md", .data = "---\ndescription: Foo\n---\n" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const home = try std.fs.path.join(gpa, &.{ base, "home" });
    defer gpa.free(home);
    const repo = try std.fs.path.join(gpa, &.{ base, "repo" });
    defer gpa.free(repo);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("CX_HOME", home);
    try env.put("CX_NO_KEYCHAIN", "1");
    try env.put("CX_CONFIG_CONTENT", "{\"agent\":{\"rev\":{\"description\":\"Reviews\"}}}");
    var warn_buf: [2048]u8 = undefined;
    var warn: std.Io.Writer = .fixed(&warn_buf);
    const rt = try Runtime.initWith(gpa, io, &env, repo, &warn);
    defer rt.deinit();
    try std.testing.expect(rt.agents.get("build") != null and rt.agents.get("foo") == null);
    try rt.findAgents();
    try std.testing.expect(rt.agents.get("foo") != null and rt.agents.get("rev") != null);
    try rt.findAgents(); // again: the old set is freed
    try std.testing.expectEqual(@as(usize, 8), rt.agents.agents.len);
}

test "M3b R14: the conversation's set has the task tool, its description lists the agents, and it outlives the set" {
    const r = try McpRig.init("{\"model\":\"fake/m\"}");
    defer r.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(@as(?[]const u8, null), try r.rt.prepareTools(arena.allocator(), r.conv));
    const t = r.conv.mcp.?.registry.find("task").?;
    try std.testing.expect(std.mem.indexOf(u8, t.description, "\n- explore: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, t.description, "\n- general: ") != null);
    try std.testing.expect(r.conv.mcp.?.registry.find("read") != null);
    // `r.deinit` closes the conversation: the testing allocator finds a leak or a double free.
}

test "M3c R14, M4a R27: the process table holds one turn and the hooks, MCP and language servers of four runtimes" {
    try std.testing.expectEqual(@as(usize, 512), shared.process.max_groups);
    try std.testing.expectEqual(@as(usize, 4), max_runtimes);
    try std.testing.expectEqual(@as(usize, 4), lsp.max_servers);
    const one_turn = (1 + subagent.max_children) * (2 * tools.max_shell_jobs + 1 + hooks.max_parallel + 1);
    try std.testing.expect(one_turn + max_runtimes * (hooks.max_parallel + mcp.max_servers + lsp.max_servers) <= shared.process.max_groups);
}

test "M3c R3: prepareToolsFor waits on the caller's cancel flag, not the runtime's" {
    const r = try McpRig.init("{\"mcp\":{\"slow\":{\"type\":\"local\",\"command\":[\"/bin/sleep\",\"30\"],\"timeout_ms\":60000}}}");
    defer r.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try r.rt.startMcp();
    var mine: std.atomic.Value(bool) = .init(true);
    try std.testing.expectError(error.Cancelled, r.rt.prepareToolsFor(arena.allocator(), r.conv, &mine));
    try std.testing.expect(!r.rt.cancel.load(.acquire));
    try std.testing.expect(r.conv.mcp == null);
}

test "M3c R3: the trust line is cx ask's" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("1 project hook and 2 project MCP servers skipped: this project is not trusted; answer the question in cx, or pass --trust-project", skippedLine(&buf, 1, 2, 0));
}

test "M3c: TurnRig builds the turn with the caller's state and cancel, and prepare fixes the tools" {
    const r = try McpRig.init("{\"model\":\"fake/m\"}");
    defer r.deinit();
    try r.rt.findAgents();
    var state = tools.State.init(std.testing.allocator);
    defer state.deinit(std.testing.io);
    var flag: std.atomic.Value(bool) = .init(false);
    var rec: agent.test_loop.RecordingSurface = .{};
    var rig: TurnRig = undefined;
    try rig.init(r.rt, .{
        .conv = r.conv,
        .surface = rec.get(),
        .model = "fake/m",
        .agent = r.rt.agents.get("build").?,
        .cancel = &flag,
        .cwd = "/elsewhere",
        .permissions = &r.rt.permissions,
        .tool_state = &state,
    });
    defer rig.deinit();
    try std.testing.expect(rig.turn.cancel == &flag);
    try std.testing.expect(rig.turn.tool_state == &state);
    try std.testing.expect(rig.turn.diagnoser.?.ctx == @as(*anyopaque, r.rt));
    try std.testing.expectEqualStrings("/elsewhere", rig.turn.cwd);
    try std.testing.expectEqualStrings(r.rt.root, rig.turn.root);
    try std.testing.expectEqualStrings("fake/m", rig.turn.model_ref);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(@as(?[]const u8, null), try rig.prepare(arena.allocator()));
    try std.testing.expect(rig.turn.mcp == r.conv.mcp);
    try std.testing.expect(rig.turn.registry == &r.conv.mcp.?.registry);
}

/// The fake language server's absolute path (`mcp_test_options` gives it relative to the build
/// root, where unit tests run).
fn fakeLsp(a: std.mem.Allocator) ![]const u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(std.testing.io, @import("mcp_test_options").fake_lsp_path, a);
}

/// A user config with the fake as the user-added server `fake` for `.zig`, its script at
/// `BASE/lsp.json`.
fn fakeLspConfig(a: std.mem.Allocator) ![]const u8 {
    return std.fmt.allocPrint(a, "{{\"model\":\"fake/m\",\"lsp\":{{\"fake\":{{\"command\":[{f},\"BASE/lsp.json\"],\"extensions\":[\".zig\"]}}}}}}", .{std.json.fmt(try fakeLsp(a), .{})});
}

test "M4a R6, R7, R9: a listed server's line reaches the hooks; without an answer nothing is trusted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try McpRig.init(try fakeLspConfig(a));
    defer r.deinit();
    try std.testing.expectEqual(@as(usize, 1), r.rt.hooks.lsp_lines.len);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "LSP fake: {s} {s}/lsp.json", .{ try fakeLsp(a), r.base }), r.rt.hooks.lsp_lines[0]);
    try std.testing.expect(r.rt.hooks.hasProject());
    try std.testing.expectEqual(@as(?bool, null), r.rt.trust_answer);
    try std.testing.expect(!r.rt.lsp.trusted);
    // `lsp: false` lists nothing, and the fingerprint is M3a's.
    const off = try McpRig.init("{\"model\":\"fake/m\",\"lsp\":false}");
    defer off.deinit();
    try std.testing.expectEqual(@as(usize, 0), off.rt.hooks.lsp_lines.len);
    try std.testing.expect(!off.rt.hooks.hasProject());
}

/// Builds a runtime in `base/<sub>` and returns its lsp lines' count and its fingerprint.
fn listedFrom(base: []const u8, env: *const std.process.Environ.Map, sub: []const u8) !struct { lines: usize, print: [64]u8 } {
    var buf: [4096]u8 = undefined;
    var warn_buf: [2048]u8 = undefined;
    var warn: std.Io.Writer = .fixed(&warn_buf);
    const rt = try Runtime.initWith(std.testing.allocator, std.testing.io, env, try std.fmt.bufPrint(&buf, "{s}/{s}", .{ base, sub }), &warn);
    defer rt.deinit();
    return .{ .lines = rt.hooks.lsp_lines.len, .print = rt.hooks.print };
}

test "M4a R6: detection looks at the project root only, so the list and the fingerprint do not depend on the cwd" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/.git");
    try tmp.dir.createDirPath(io, "repo/sub");
    try tmp.dir.createDirPath(io, "home/.cx");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.cx/config.jsonc", .data = "{\"model\":\"fake/m\"}" });
    // The fake as `zls`, outside the project, first on PATH: the built-in `zls` resolves.
    try std.Io.Dir.cwd().copyFile(@import("mcp_test_options").fake_lsp_path, tmp.dir, "bin/zls", io, .{ .make_path = true });
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("HOME", try std.fmt.allocPrint(a, "{s}/home", .{base}));
    try env.put("CX_HOME", try std.fmt.allocPrint(a, "{s}/home/.cx", .{base}));
    try env.put("CX_NO_KEYCHAIN", "1");
    try env.put("PATH", try std.fmt.allocPrint(a, "{s}/bin:/usr/bin:/bin", .{base}));
    // A marker only below the root lists nothing, from the root or from that folder.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/sub/build.zig", .data = "" });
    const below_root = try listedFrom(base, &env, "repo");
    const below_sub = try listedFrom(base, &env, "repo/sub");
    try std.testing.expectEqual(@as(usize, 0), below_root.lines);
    try std.testing.expectEqual(@as(usize, 0), below_sub.lines);
    try std.testing.expectEqualSlices(u8, &below_root.print, &below_sub.print);
    // A marker in the root lists `zls` from either folder, with one fingerprint.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/build.zig", .data = "" });
    const at_root = try listedFrom(base, &env, "repo");
    const at_sub = try listedFrom(base, &env, "repo/sub");
    try std.testing.expectEqual(@as(usize, 1), at_root.lines);
    try std.testing.expectEqual(@as(usize, 1), at_sub.lines);
    try std.testing.expectEqualSlices(u8, &at_root.print, &at_sub.print);
    try std.testing.expect(!std.mem.eql(u8, &at_root.print, &below_root.print));
}

test "M4a R20, R26: the runtime's diagnoser reaches the manager; shutdownServers ends the servers" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try McpRig.init(try fakeLspConfig(a));
    defer r.deinit();
    try r.tmp.dir.writeFile(io, .{ .sub_path = "lsp.json", .data = try std.fmt.allocPrint(a, "{{\"log\":\"{s}/lsp.log\",\"rules\":[{{\"contains\":\"bad\",\"message\":\"no\"}}]}}", .{r.base}) });
    try r.tmp.dir.writeFile(io, .{ .sub_path = "repo/a.zig", .data = "bad" });
    r.rt.lsp.setTrusted(true);
    var cancel: std.atomic.Value(bool) = .init(false);
    const abs = try std.fs.path.join(a, &.{ r.rt.root, "a.zig" });
    const got = try r.rt.diagnoser().afterWrite(a, .{ .root = r.rt.root, .files = &.{.{ .abs = abs, .text = "bad" }}, .cancel = &cancel });
    try std.testing.expectEqualStrings("\n\nLSP errors detected in this file, please fix:\n<diagnostics file=\"a.zig\">\nERROR [1:1] no\n</diagnostics>", got);
    const log = try r.tmp.dir.readFileAlloc(io, "lsp.log", a, .limited(1 << 20));
    const start = try std.json.parseFromSliceLeaky(std.json.Value, a, log[0..std.mem.indexOfScalar(u8, log, '\n').?], .{});
    const pid: std.posix.pid_t = @intCast(start.object.get("pid").?.integer);
    const t0 = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    r.rt.shutdownServers();
    // The fake answers `shutdown` at once and ends in milliseconds; the bound, past R20's
    // 1 s for a server that ignores it and the 1.5 s release wait, only catches a hang and
    // leaves room for a loaded machine.
    try std.testing.expect(std.Io.Timestamp.now(io, .awake).toMilliseconds() - t0 < 3000);
    try std.testing.expectError(error.ProcessNotFound, std.posix.kill(-pid, @fromBackingInt(@intCast(0))));
}

test "C1 R16: the user's and the project's absolute rule patterns get the real spelling of their folder" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "repo/.git", "home", "real" }) |d| try tmp.dir.createDirPath(io, d);
    try tmp.dir.writeFile(io, .{ .sub_path = "real/x", .data = "" });
    try tmp.dir.symLink(io, "real", "link", .{});
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const root = try std.fs.path.join(a, &.{ base, "repo" });
    const home = try std.fs.path.join(a, &.{ base, "home" });
    const link_x = try std.fs.path.join(a, &.{ base, "link", "x" });
    const real_x = try std.fs.path.join(a, &.{ base, "real", "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = try std.fmt.allocPrint(a, "{{\"permissions\":[{{\"tool\":\"read\",\"pattern\":\"{s}\",\"action\":\"deny\"}}]}}", .{link_x}) });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/cx.jsonc", .data = try std.fmt.allocPrint(a, "{{\"permissions\":[{{\"tool\":\"edit\",\"pattern\":\"{s}\",\"action\":\"ask\"}}]}}", .{link_x}) });
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("CX_HOME", home);
    try env.put("CX_NO_KEYCHAIN", "1");
    var warn: std.Io.Writer.Allocating = .init(a);
    const rt = try Runtime.initWith(gpa, io, &env, root, &warn.writer);
    defer rt.deinit();
    try std.testing.expectEqual(@as(usize, 1), rt.permissions.user_rules.len);
    try std.testing.expectEqualStrings(link_x, rt.permissions.user_rules[0].pattern.?);
    try std.testing.expectEqualStrings(real_x, rt.permissions.user_rules[0].real_pattern.?);
    try std.testing.expectEqualStrings(real_x, rt.permissions.project_rules[0].real_pattern.?);
}

test "C1 R33: Runtime.leaked is true when either manager leaked" {
    const r = try McpRig.init("{\"model\":\"fake/m\"}");
    defer r.deinit();
    try std.testing.expect(!r.rt.leaked());
    r.rt.lsp.leaks.store(true, .release);
    try std.testing.expect(r.rt.leaked());
    r.rt.lsp.leaks.store(false, .release);
    r.rt.mcp.leaks.store(true, .release);
    try std.testing.expect(r.rt.leaked());
    // Nothing really leaked: `r.deinit` frees as usual.
    r.rt.mcp.leaks.store(false, .release);
    try std.testing.expect(!r.rt.leaked());
}
