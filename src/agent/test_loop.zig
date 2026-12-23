//! What the tests of turns share: a surface that counts, and all that a `Turn` needs.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const auth = @import("../auth/auth.zig");
const config = @import("../config/config.zig");
const gateway = @import("../gateway/gateway.zig");
const tools = @import("../tools/tools.zig");
const session = @import("../session/session.zig");
const permissions = @import("../permissions/permissions.zig");
const surface = @import("surface.zig");
const hooks = @import("../hooks/hooks.zig");
const skills = @import("../skills/skills.zig");
const Turn = @import("loop.zig").Turn;
const chat = shared.chat;

pub const RecordingSurface = struct {
    events: u32 = 0,
    tool_results: u32 = 0,
    decision: surface.Decision = .allow,
    asks: u32 = 0,
    previews: u32 = 0,
    last_failure: [256]u8 = undefined,
    last_failure_len: usize = 0,
    compactings: u32 = 0,
    compacted: u32 = 0,
    /// `retry` events, and whether text streamed before the first one.
    retries: u32 = 0,
    texts: u32 = 0,
    text_before_retry: bool = false,
    /// Of the last `onCompacted`.
    fallback: bool = false,
    compaction_charges: u32 = 0,
    last_notice: [256]u8 = undefined,
    last_notice_len: usize = 0,
    /// Every hook line (`onHookNotice`), each followed by "\n", as far as they fit.
    hook_lines: [8192]u8 = undefined,
    hook_lines_len: usize = 0,
    /// `ask` waits this long before it answers, as a person does.
    ask_delay_ms: u64 = 0,
    /// The `question` tool's asker; null: nobody answers.
    asker: ?tools.Asker = null,
    /// The reason of the last permission question, and whether it offered more than once.
    last_reason: [256]u8 = undefined,
    last_reason_len: usize = 0,
    offered: bool = false,
    /// The name of the last call that was asked about.
    asked_name: [128]u8 = undefined,
    asked_name_len: usize = 0,
    /// The name of the last call that started.
    started_name: [128]u8 = undefined,
    started_name_len: usize = 0,
    /// `Surface.interactive`: false as in `cx ask`.
    interactive: bool = true,
    /// M3b R24: children's calls that ended; from several tasks.
    children: std.atomic.Value(u32) = .init(0),
    last_label: [128]u8 = undefined,
    last_label_len: usize = 0,
    last_task_id: [64]u8 = undefined,
    last_task_id_len: usize = 0,
    /// C1 R20: when set, the first hook line sets this flag, as Esc would while a hook's
    /// system message is shown: after the hooks fired, before their outcome is used.
    cancel_on_hook_notice: ?*std.atomic.Value(bool) = null,
    /// When set, the first call that starts sets this flag: the cancel lands during that call.
    cancel_on_tool_start: ?*std.atomic.Value(bool) = null,
    pub fn onChild(ctx: *anyopaque, _: []const u8, _: chat.ToolCall, _: chat.ToolStatus) void {
        _ = of(ctx).children.fetchAdd(1, .monotonic);
    }
    pub fn label(self: *const RecordingSurface) []const u8 {
        return self.last_label[0..self.last_label_len];
    }
    pub fn taskId(self: *const RecordingSurface) []const u8 {
        return self.last_task_id[0..self.last_task_id_len];
    }
    pub fn onCompacting(ctx: *anyopaque) void {
        of(ctx).compactings += 1;
    }
    pub fn onCompacted(ctx: *anyopaque, c: surface.Compacted) void {
        of(ctx).compacted += 1;
        of(ctx).fallback = c.fallback != null;
    }
    pub fn onCompactionUsage(ctx: *anyopaque, _: []const u8, _: chat.Usage) void {
        of(ctx).compaction_charges += 1;
    }
    pub fn onNotice(ctx: *anyopaque, text: []const u8) void {
        const self = of(ctx);
        self.last_notice_len = @min(text.len, self.last_notice.len);
        @memcpy(self.last_notice[0..self.last_notice_len], text[0..self.last_notice_len]);
    }
    pub fn notice(self: *const RecordingSurface) []const u8 {
        return self.last_notice[0..self.last_notice_len];
    }
    pub fn onHookNotice(ctx: *anyopaque, text: []const u8) void {
        const self = of(ctx);
        if (self.cancel_on_hook_notice) |c| c.store(true, .release);
        const n = @min(text.len, self.hook_lines.len -| self.hook_lines_len -| 1);
        @memcpy(self.hook_lines[self.hook_lines_len..][0..n], text[0..n]);
        self.hook_lines_len += n;
        if (self.hook_lines_len < self.hook_lines.len) {
            self.hook_lines[self.hook_lines_len] = '\n';
            self.hook_lines_len += 1;
        }
    }
    pub fn hookLines(self: *const RecordingSurface) []const u8 {
        return self.hook_lines[0..self.hook_lines_len];
    }
    pub fn askedName(self: *const RecordingSurface) []const u8 {
        return self.asked_name[0..self.asked_name_len];
    }
    pub fn reason(self: *const RecordingSurface) []const u8 {
        return self.last_reason[0..self.last_reason_len];
    }
    pub fn of(ctx: *anyopaque) *RecordingSurface {
        return @ptrCast(@alignCast(ctx));
    }
    pub fn onEvent(ctx: *anyopaque, ev: gateway.Event) anyerror!void {
        const self = of(ctx);
        self.events += 1;
        if (ev == .text_delta) self.texts += 1;
        if (ev == .retry) {
            if (self.retries == 0) self.text_before_retry = self.texts > 0;
            self.retries += 1;
        }
        if (ev == .failure) {
            const n = @min(ev.failure.message.len, self.last_failure.len);
            @memcpy(self.last_failure[0..n], ev.failure.message[0..n]);
            self.last_failure_len = n;
        }
    }
    pub fn onToolStart(ctx: *anyopaque, call: chat.ToolCall) anyerror!void {
        if (of(ctx).cancel_on_tool_start) |c| c.store(true, .release);
        of(ctx).started_name_len = @min(call.name.len, of(ctx).started_name.len);
        @memcpy(of(ctx).started_name[0..of(ctx).started_name_len], call.name[0..of(ctx).started_name_len]);
    }
    pub fn startedName(self: *const RecordingSurface) []const u8 {
        return self.started_name[0..self.started_name_len];
    }
    pub fn onToolResult(ctx: *anyopaque, _: chat.ToolResult) anyerror!void {
        of(ctx).tool_results += 1;
    }
    pub fn ask(ctx: *anyopaque, q: surface.Ask) surface.Decision {
        of(ctx).asks += 1;
        of(ctx).previews += @intFromBool(q.preview != null);
        of(ctx).last_reason_len = @min(q.reason.len, of(ctx).last_reason.len);
        @memcpy(of(ctx).last_reason[0..of(ctx).last_reason_len], q.reason[0..of(ctx).last_reason_len]);
        of(ctx).offered = q.session != null or q.project != null;
        of(ctx).last_label_len = @min(q.label.len, of(ctx).last_label.len);
        @memcpy(of(ctx).last_label[0..of(ctx).last_label_len], q.label[0..of(ctx).last_label_len]);
        of(ctx).last_task_id_len = @min(q.task_id.len, of(ctx).last_task_id.len);
        @memcpy(of(ctx).last_task_id[0..of(ctx).last_task_id_len], q.task_id[0..of(ctx).last_task_id_len]);
        of(ctx).asked_name_len = @min(q.call.name.len, of(ctx).asked_name.len);
        @memcpy(of(ctx).asked_name[0..of(ctx).asked_name_len], q.call.name[0..of(ctx).asked_name_len]);
        if (of(ctx).ask_delay_ms > 0) std.testing.io.sleep(.fromMilliseconds(@intCast(of(ctx).ask_delay_ms)), .awake) catch {};
        return of(ctx).decision;
    }
    pub fn get(self: *RecordingSurface) surface.Surface {
        return .{ .ctx = self, .onEventFn = onEvent, .onToolStartFn = onToolStart, .onToolResultFn = onToolResult, .askPermissionFn = ask, .asker = self.asker, .onCompactingFn = onCompacting, .onCompactedFn = onCompacted, .onCompactionUsageFn = onCompactionUsage, .onNoticeFn = onNotice, .onHookNoticeFn = onHookNotice, .onChildFn = onChild, .interactive = self.interactive };
    }
    pub fn failure(self: *const RecordingSurface) []const u8 {
        return self.last_failure[0..self.last_failure_len];
    }
};

/// Runs turns in a throwaway project with the fake provider. Heap-allocated so the pointers between fields stay valid.
pub const LoopHarness = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    tmp: std.testing.TmpDir,
    base: [:0]u8,
    root: []u8,
    env: std.process.Environ.Map,
    cfg: config.Config,
    net: shared.net.Client,
    creds: auth.credentials.Credentials,
    gw: gateway.Gateway,
    store: session.Store,
    sess: *session.Session,
    history_arena: std.heap.ArenaAllocator,
    history: std.ArrayList(chat.Message),
    registry: tools.Registry,
    tool_state: tools.State,
    permissions: permissions.State,
    cancel: std.atomic.Value(bool),
    surface_state: RecordingSurface,
    yes: bool,
    t: Turn,
    canceller: ?std.Io.Future(void),
    model_ref: []const u8,
    gauge: chat.Gauge,
    /// Null: no hooks run. `addHook` sets it.
    hooks_state: ?hooks.Hooks,
    hook_session: hooks.Session,
    user_hooks: std.ArrayList(hooks.Hook),
    project_hooks: std.ArrayList(hooks.Hook),
    hook_files: u32,
    skills: ?*const skills.Set,
    /// The conversation's MCP set (M3a); its registry replaces `registry` when set.
    mcp: ?*const tools.McpSet,

    pub fn init(script: []const u8, max_steps: u32, list: []const tools.Tool) !*LoopHarness {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        const h = try gpa.create(LoopHarness);
        errdefer gpa.destroy(h);
        h.gpa = gpa;
        h.io = io;
        h.tmp = std.testing.tmpDir(.{});
        errdefer h.tmp.cleanup();
        try h.tmp.dir.createDirPath(io, "repo/.git");
        try h.tmp.dir.createDirPath(io, "home");
        try h.tmp.dir.writeFile(io, .{ .sub_path = "script.jsonl", .data = script });
        h.base = try h.tmp.dir.realPathFileAlloc(io, ".", gpa);
        h.root = try std.fs.path.join(gpa, &.{ h.base, "repo" });
        h.history_arena = std.heap.ArenaAllocator.init(gpa);
        const a = h.history_arena.allocator();
        const home = try std.fs.path.join(a, &.{ h.base, "home" });
        h.env = .init(gpa);
        try h.env.put("CX_HOME", home);
        try h.env.put("CX_NO_KEYCHAIN", "1");
        try h.env.put("CX_FAKE_SCRIPT", try std.fs.path.join(a, &.{ h.base, "script.jsonl" }));
        try h.env.put("CX_FAKE_LOG", try std.fs.path.join(a, &.{ h.base, "fake.log" }));
        h.cfg = .{ .model = "fake/m", .max_steps = max_steps };
        h.net = try shared.net.Client.init(gpa, io, &h.env);
        h.creds = auth.credentials.Credentials.init(gpa, io, &h.env, home, &h.cfg, &h.net);
        h.gw = gateway.Gateway.init(gpa, io, &h.env, &h.cfg, &h.net, &h.creds);
        h.store = session.Store.init(gpa, io, home);
        h.sess = try h.store.create(h.root, "fake/m");
        h.history = .empty;
        h.registry = tools.Registry.init(list);
        h.tool_state = tools.State.init(gpa);
        h.permissions = .init(gpa, io, .{ .home = home, .places = try tools.targets.places(a, io, &h.env, h.root) });
        h.cancel = std.atomic.Value(bool).init(false);
        h.surface_state = .{};
        h.yes = false;
        h.canceller = null;
        h.model_ref = "fake/m";
        h.gauge = .{};
        h.hooks_state = null;
        h.hook_session = .{};
        h.user_hooks = .empty;
        h.project_hooks = .empty;
        h.hook_files = 0;
        h.skills = null;
        h.mcp = null;
        return h;
    }

    pub fn deinit(h: *LoopHarness) void {
        if (h.canceller) |*f| f.cancel(h.io);
        h.permissions.deinit();
        h.tool_state.deinit(h.io);
        h.sess.close();
        h.gw.deinit();
        h.creds.deinit();
        h.net.deinit();
        h.env.deinit();
        h.history_arena.deinit();
        h.gpa.free(h.root);
        h.gpa.free(h.base);
        h.tmp.cleanup();
        h.gpa.destroy(h);
    }

    /// Rebuilds the Turn from the current harness fields (picks up `yes` and `surface_state.decision`).
    pub fn turn(h: *LoopHarness) *Turn {
        h.t = .{
            .gpa = h.gpa,
            .io = h.io,
            .env = &h.env,
            .cfg = &h.cfg,
            .gw = &h.gw,
            .registry = if (h.mcp) |s| &s.registry else &h.registry,
            .mcp = h.mcp,
            .session = h.sess,
            .history = &h.history,
            .history_arena = h.history_arena.allocator(),
            .surface = h.surface_state.get(),
            .cancel = &h.cancel,
            .model_ref = h.model_ref,
            .root = h.root,
            .cwd = h.root,
            .yes = h.yes,
            .tool_state = &h.tool_state,
            .permissions = &h.permissions,
            .net = &h.net,
            .gauge = &h.gauge,
            .hooks = if (h.hooks_state) |*x| x else null,
            .hook_session = &h.hook_session,
            .skills = h.skills,
        };
        return &h.t;
    }

    pub fn readFakeLog(h: *LoopHarness) ![]u8 {
        return h.tmp.dir.readFileAlloc(h.io, "fake.log", h.history_arena.allocator(), .limited(1 << 20));
    }

    /// Adds a hook that runs `script` with /bin/sh, to the project's list when `project` (which
    /// then runs, as if trusted). Hooks run in `repo`, so scripts write their marker files there.
    pub fn addHook(h: *LoopHarness, event: hooks.Event, matcher: []const u8, script: []const u8, project: bool) !void {
        const a = h.history_arena.allocator();
        h.hook_files += 1;
        const name = try std.fmt.allocPrint(a, "hook-{d}.sh", .{h.hook_files});
        try h.tmp.dir.writeFile(h.io, .{ .sub_path = name, .data = script });
        try h.env.put("PATH", "/usr/bin:/bin");
        const hook: hooks.Hook = .{
            .event = event,
            .matcher = matcher,
            .command = try std.fmt.allocPrint(a, "/bin/sh {s}/{s}", .{ h.base, name }),
            .timeout_s = 10,
            .source = if (project) "test-project" else "test-user",
        };
        try (if (project) &h.project_hooks else &h.user_hooks).append(a, hook);
        h.hooks_state = hooks.Hooks.init(h.user_hooks.items, h.project_hooks.items, &.{}, &.{}, true);
    }

    /// A file in the project, as a hook left it; `error.FileNotFound` when there is none.
    pub fn repoFile(h: *LoopHarness, rel: []const u8) ![]u8 {
        const path = try std.fs.path.join(h.history_arena.allocator(), &.{ "repo", rel });
        return h.tmp.dir.readFileAlloc(h.io, path, h.history_arena.allocator(), .limited(1 << 20));
    }

    pub fn sessionLog(h: *LoopHarness) ![]u8 {
        const bytes = try h.sess.logBytes(h.gpa);
        defer h.gpa.free(bytes);
        return h.history_arena.allocator().dupe(u8, bytes);
    }

    /// Sets the cancel flag once the fake provider has logged `n` requests, or after 30 s: the
    /// cancel lands while the n-th is answered, however slow the machine is.
    pub fn cancelAtRequest(h: *LoopHarness, n: usize) void {
        const Flip = struct {
            fn go(c: *std.atomic.Value(bool), dir: std.Io.Dir, i: std.Io, want: usize) void {
                var buf: [64 << 10]u8 = undefined;
                for (0..3000) |_| {
                    const log = dir.readFile(i, "fake.log", &buf) catch "";
                    if (std.mem.count(u8, log, "\n") >= want) break;
                    i.sleep(.fromMilliseconds(10), .awake) catch return;
                }
                c.store(true, .release);
            }
        };
        h.canceller = h.io.concurrent(Flip.go, .{ &h.cancel, h.tmp.dir, h.io, n }) catch null;
    }

    /// The session log replays to the in-memory history with nothing to repair.
    pub fn expectReplayable(h: *LoopHarness) !void {
        var arena = std.heap.ArenaAllocator.init(h.gpa);
        defer arena.deinit();
        const hist = try session.replay.load(arena.allocator(), try h.sessionLog());
        try std.testing.expectEqual(@as(usize, 0), hist.repaired);
        try std.testing.expectEqual(h.history.items.len, hist.messages.len);
    }
};

/// Counts what is held, and fails one allocation, the one after `left` others. Nothing grows in place, so
/// that all that needs more memory allocates.
pub const TestMemory = struct {
    child: std.mem.Allocator,
    left: usize = std.math.maxInt(usize),
    failed: bool = false,
    held: usize = 0,
    /// The most that was held at one time.
    peak: usize = 0,
    mutex: std.Io.Mutex = .init,

    pub fn allocator(self: *TestMemory) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn of(ctx: *anyopaque) *TestMemory {
        return @ptrCast(@alignCast(ctx));
    }
    fn alloc(ctx: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self = of(ctx);
        {
            self.mutex.lockUncancelable(std.testing.io);
            defer self.mutex.unlock(std.testing.io);
            if (self.left == 0 and !self.failed) {
                self.failed = true;
                return null;
            }
            self.left -|= 1;
            self.held += len;
            self.peak = @max(self.peak, self.held);
        }
        return self.child.rawAlloc(len, a, ra);
    }
    fn resize(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        const self = of(ctx);
        if (n > m.len or !self.child.rawResize(m, a, n, ra)) return false;
        self.less(m.len - n);
        return true;
    }
    fn remap(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const self = of(ctx);
        const at = if (n <= m.len) self.child.rawRemap(m, a, n, ra) orelse return null else return null;
        self.less(m.len - n);
        return at;
    }
    fn free(ctx: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const self = of(ctx);
        self.child.rawFree(m, a, ra);
        self.less(m.len);
    }
    fn less(self: *TestMemory, n: usize) void {
        self.mutex.lockUncancelable(std.testing.io);
        defer self.mutex.unlock(std.testing.io);
        self.held -= n;
    }
};
