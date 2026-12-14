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
const tools = @import("../tools/tools.zig");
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
    registry: tools.Registry,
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
            .registry = undefined,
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

/// Warnings quote repo-sourced text (keys, instruction paths): control bytes become '?'.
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

test {
    std.testing.refAllDecls(@This());
}

test {
    _ = @import("conversation.zig");
    _ = @import("ledger.zig");
}
