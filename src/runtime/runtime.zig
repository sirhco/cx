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
pub const conversation = @import("conversation.zig");
pub const Conversation = conversation.Conversation;
pub const Ledger = @import("ledger.zig").Ledger;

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
        var state: permissions.State = .init(gpa, io, .{
            // `config.load` has checked it.
            .mode = if (loaded.value.permission_mode) |m| permissions.Mode.parse(m) orelse .ask else .ask,
            .user_rules = loaded.user_rules,
            .project_rules = loaded.project_rules,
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
        // M2c R6, R8 (M3a R6): read only when the project has hooks or MCP servers. In the UI
        // this runs after the first paint.
        var hook_lists = hooks.Hooks.init(loaded.user_hooks, loaded.project_hooks, loaded.project_mcp, false);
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
        };
        rt.creds = auth.Credentials.init(gpa, io, env, home, &rt.cfg, &rt.net);
        rt.gw = gateway.Gateway.init(gpa, io, env, &rt.cfg, &rt.net, &rt.creds);
        rt.registry = tools.Registry.init(tools.builtin(&rt.cfg));
        return rt;
    }

    /// Whether a request that was stopped has not ended yet, so that `deinit` would wait.
    pub fn busy(self: *Runtime) bool {
        return self.gw.busy() or self.tool_state.fetches.busy(self.io);
    }

    /// Kills background shell jobs, waits for abandoned model attempts, then frees
    /// everything. Close any session first: tools that use it have ended by then.
    pub fn deinit(self: *Runtime) void {
        const gpa = self.gpa;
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
};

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
}
