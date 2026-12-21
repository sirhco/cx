//! The MCP servers of one cx run (M3a R8, R10, R12, R17, R20, R29, R31). Each enabled server
//! that may run (a user server, or a project server of a trusted project) connects on a task of
//! its own; those whose task cannot start connect one after another on one follow-up task.
//! A failure is a state with a reason, never an error of the caller. Every text that comes from
//! a server leaves redacted: the server's own secrets and the provider secrets of `redactor`.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const shared = @import("../shared/shared.zig");
const config = @import("../config/config.zig");
const client = @import("client.zig");
const content = @import("content.zig");
const stdio = @import("stdio.zig");
const http = @import("http.zig");

pub const max_servers = config.mcp_rules.max_servers;
pub const max_events = 64;
const max_reason_bytes = 512;
const min_secret_bytes = 8;
const poll_ms = 50;

pub const State = enum {
    starting,
    ready,
    failed,
    unavailable,
    not_trusted,
    disabled,

    pub fn text(s: State) []const u8 {
        return switch (s) {
            .starting => "starting",
            .ready => "ready",
            .failed => "failed",
            .unavailable => "unavailable",
            .not_trusted => "not trusted",
            .disabled => "disabled",
        };
    }
};

/// R14: where servers run, worked out by the runtime.
pub const Places = struct {
    /// `HOME`; null when it is not set.
    home: ?[]const u8,
    /// The project root.
    root: []const u8,
    /// cx's `PATH` without the project's folders; "/dev/null" when nothing was left.
    user_path: []const u8,
    /// cx's `PATH` as it is.
    project_path: ?[]const u8,
};

pub const Redactor = struct {
    ctx: *anyopaque,
    f: *const fn (ctx: *anyopaque, a: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8,
};

pub const Wake = struct { ctx: *anyopaque, f: *const fn (ctx: *anyopaque) void };

/// One server of the set a conversation fixes (R13), copied out of the manager.
pub const ReadyServer = struct {
    name: []const u8,
    /// Redacted; "" when the server sent none.
    instructions: []const u8,
    entries: []const client.Entry,
};

/// What `/mcp` shows of a server (R28). Never a header value or a bearer token.
pub const View = struct {
    name: []const u8,
    project: bool,
    source: []const u8,
    state: State,
    reason: []const u8,
    local: bool,
    command: []const []const u8 = &.{},
    /// Redacted.
    url: []const u8 = "",
    /// A user entry's values are "…".
    env: []const config.mcp_rules.Pair = &.{},
    cwd: ?[]const u8 = null,
    /// "" until it first started.
    folder: []const u8 = "",
    path_note: []const u8 = "",
    tools: []const []const u8 = &.{},
    notes: []const []const u8 = &.{},
    /// The last 16 KiB of its stderr, redacted.
    stderr: []const u8 = "",
    list_changed: bool = false,
};

/// C1 R21: how long `destroyConn` waits for calls to end after `close`.
pub const destroy_wait_ms = 5000;

const Conn = struct {
    m: *Manager,
    index: usize,
    gen: u64,
    arena: std.heap.ArenaAllocator,
    client: client.Client,
    stdio: ?*stdio.Stdio = null,
    http: ?*http.Http = null,
    catalog: ?client.Catalog = null,
    folder: []const u8 = "",
    path_note: []const u8 = "",
    /// Calls in progress; `destroyConn` waits for them. Under the manager's mutex.
    calls: usize = 0,
};

/// What `detachLocked` took from a server; `dispose` ends it, off the lock.
/// A connect task or the follow-up task; each ends with `error.Canceled` when cancelled.
const Task = Io.Future(Io.Cancelable!void);

const Detached = struct {
    task: ?Task = null,
    conn: ?*Conn = null,
    /// The follow-up task, when it was connecting this server.
    follow: ?Task = null,
};

const Server = struct {
    cfg: config.McpServer,
    secrets: []const []const u8,
    state: State,
    reason_buf: [max_reason_bytes]u8 = undefined,
    reason_len: usize = 0,
    /// Bumped by every `launch` and `retire`: a task whose number is old leaves no trace.
    gen: u64 = 0,
    conn: ?*Conn = null,
    task: ?Task = null,

    fn reason(s: *const Server) []const u8 {
        return s.reason_buf[0..s.reason_len];
    }
};

pub const Manager = struct {
    gpa: std.mem.Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    net: ?*shared.net.Client,
    arena: std.heap.ArenaAllocator,
    servers: []Server,
    wake: ?Wake = null,
    redactor: ?Redactor = null,
    /// Tests: this many connect tasks fail to start.
    fail_task_starts: usize = 0,
    /// Tests: runs in `start` after its lock and before its launches, where a Trust or Don't
    /// trust answered on another task can come in.
    in_start: ?Wake = null,
    mutex: Io.Mutex = .init,
    places: ?Places = null,
    started: bool = false,
    closing: bool = false,
    project_trusted: bool = false,
    /// `setProjectTrusted` ran before `start`: its answer wins over `start`'s stored one.
    trust_answered: bool = false,
    queue: std.ArrayList(usize) = .empty,
    follow_up: ?Task = null,
    follow_running: bool = false,
    /// Which follow-up task is the current one: one that `detachLocked` took may still run
    /// (until `dispose` has cancelled it) while a new one already started.
    follow_gen: u64 = 0,
    /// The server the follow-up task is connecting.
    follow_index: ?usize = null,
    events: std.ArrayList([]u8) = .empty,
    /// Reconnects and Don't-trust stops, off the caller's task; `shutdown` awaits them.
    chores: Io.Group = .init,
    /// R17: set by `shutdown`; every stdio shutdown waits for its process only until then.
    stop_deadline: std.atomic.Value(u64) = .init(0),
    /// R17: some transport had to leave a task that no cancel reached (`leaked`).
    leaks: std.atomic.Value(bool) = .init(false),

    pub fn init(gpa: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, net: ?*shared.net.Client, user: []const config.McpServer, project: []const config.McpServer) error{OutOfMemory}!Manager {
        var m: Manager = .{ .gpa = gpa, .io = io, .env = env, .net = net, .arena = .init(gpa), .servers = &.{} };
        errdefer m.arena.deinit();
        const a = m.arena.allocator();
        const all = try a.alloc(Server, user.len + project.len);
        var enabled: usize = 0;
        for (all, 0..) |*s, i| {
            var cfg = if (i < user.len) user[i] else project[i - user.len];
            // R30: config keeps at most 32 enabled servers in all (Task 2); one past that here
            // is kept disabled, so that every fixed-size list below holds them all.
            if (cfg.enabled) {
                if (enabled == max_servers) cfg.enabled = false else enabled += 1;
            }
            s.* = .{ .cfg = cfg, .secrets = try secretsOf(a, cfg, env), .state = if (!cfg.enabled) .disabled else if (cfg.project) .not_trusted else .starting };
        }
        m.servers = all;
        try m.queue.ensureTotalCapacity(gpa, all.len);
        errdefer m.queue.deinit(gpa);
        try m.events.ensureTotalCapacity(gpa, max_events);
        return m;
    }

    pub fn deinit(m: *Manager) void {
        m.shutdown();
        for (m.events.items) |e| m.gpa.free(e);
        m.events.deinit(m.gpa);
        m.queue.deinit(m.gpa);
        m.arena.deinit();
    }

    fn allowed(m: *const Manager, s: *const Server) bool {
        return s.cfg.enabled and (!s.cfg.project or m.project_trusted);
    }

    /// Whether any server is enabled: one that may run, now or after a Trust answer.
    pub fn hasEnabled(m: *const Manager) bool {
        for (m.servers) |*s| if (s.cfg.enabled) return true;
        return false;
    }

    /// Whether any server is enabled and allowed now (a project server: the project is trusted).
    pub fn hasAllowed(m: *Manager) bool {
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        for (m.servers) |*s| if (m.allowed(s)) return true;
        return false;
    }

    /// R10: every enabled, allowed server starts connecting; returns at once.
    pub fn start(m: *Manager, places: Places, trusted_project: bool) error{OutOfMemory}!void {
        const a = m.arena.allocator();
        const kept: Places = .{
            .home = if (places.home) |h| try a.dupe(u8, h) else null,
            .root = try a.dupe(u8, places.root),
            .user_path = try a.dupe(u8, places.user_path),
            .project_path = if (places.project_path) |p| try a.dupe(u8, p) else null,
        };
        // Which servers to launch, and the generation each had, decided under the lock: a
        // Trust answered meanwhile on another task (`setProjectTrusted`) launches the same
        // project servers with the same generation, and `launch` lets only the first through.
        var todo: [max_servers]Launch = undefined;
        var n: usize = 0;
        m.mutex.lockUncancelable(m.io);
        m.places = kept;
        m.started = true;
        if (!m.trust_answered) m.project_trusted = trusted_project;
        // Under the lock: a `waitStarting` right after `start` sees every allowed server starting.
        for (m.servers, 0..) |*s, i| if (m.allowed(s)) {
            s.state = .starting;
            todo[n] = .{ .i = i, .gen = s.gen };
            n += 1;
        };
        m.mutex.unlock(m.io);
        if (builtin.is_test) if (m.in_start) |w| w.f(w.ctx);
        for (todo[0..n]) |l| m.launch(l.i, l.gen);
    }

    /// A server to launch and the generation it had when that was decided.
    const Launch = struct { i: usize, gen: u64 };

    /// R8: Trust starts the project's servers; Don't trust stops them. The states change at
    /// once; the stopping runs on the manager's own tasks (`chores`), never on the caller's (the
    /// UI's): each stdio shutdown may wait 500 ms.
    pub fn setProjectTrusted(m: *Manager, yes: bool) void {
        // What no chore could take, ended here after the lock (at most `max_servers`: `init`).
        var inline_: [max_servers]Detached = undefined;
        var n: usize = 0;
        var todo: [max_servers]Launch = undefined;
        var k: usize = 0;
        m.mutex.lockUncancelable(m.io);
        const was = m.project_trusted;
        m.project_trusted = yes;
        if (!m.started) m.trust_answered = true;
        const started = m.started and !m.closing;
        // Trust: the project's servers and their generations, under the same lock as `was`.
        if (started and !was and yes) for (m.servers, 0..) |*s, i| if (s.cfg.project and s.cfg.enabled) {
            todo[k] = .{ .i = i, .gen = s.gen };
            k += 1;
        };
        if (started and was and !yes) for (m.servers, 0..) |*s, i| {
            if (!s.cfg.project or !s.cfg.enabled) continue;
            const d = m.detachLocked(i);
            s.state = .not_trusted;
            s.reason_len = 0;
            // Started under the lock: `shutdown` sets `closing` under it and then awaits every
            // chore, so none starts after that await.
            m.chores.concurrent(m.io, disposeTask, .{ m, d }) catch {
                inline_[n] = d;
                n += 1;
            };
        };
        m.mutex.unlock(m.io);
        for (inline_[0..n]) |d| m.dispose(d);
        for (todo[0..k]) |l| m.launch(l.i, l.gen);
    }

    /// `expect`: the server's generation when its launch was decided, under the lock. Another
    /// launch or a retire since then (Trust and `start` at once, Don't trust, another
    /// Reconnect, `shutdown`) makes this one do nothing, so a server never has two connect
    /// tasks, nor a place in the queue twice.
    fn launch(m: *Manager, i: usize, expect: u64) void {
        m.mutex.lockUncancelable(m.io);
        const s = &m.servers[i];
        // Rechecked under the lock: Don't trust or `shutdown` may have come in between. The
        // last three only guard: a server with a task, a place in the queue or the follow-up
        // task's attention has had its generation bumped by that launch.
        if (m.closing or !m.allowed(s) or expect != s.gen or s.task != null or m.follow_index == i or
            std.mem.indexOfScalar(usize, m.queue.items, i) != null)
        {
            m.mutex.unlock(m.io);
            return;
        }
        s.gen += 1;
        s.state = .starting;
        s.reason_len = 0;
        var failed = false;
        if (m.connectTask(i, s.gen)) |t| {
            s.task = t;
        } else |_| {
            m.queue.appendAssumeCapacity(i);
            failed = !m.startFollowUp();
        }
        m.mutex.unlock(m.io);
        if (failed) m.poke();
    }

    fn connectTask(m: *Manager, i: usize, gen: u64) Io.ConcurrentError!Task {
        if (builtin.is_test and m.fail_task_starts > 0) {
            m.fail_task_starts -= 1;
            return error.ConcurrencyUnavailable;
        }
        return m.io.concurrent(runConnect, .{ m, i, gen });
    }

    /// Holds the mutex. False: not even that task could start, and the queued servers failed
    /// (the caller pokes, off the lock).
    fn startFollowUp(m: *Manager) bool {
        if (m.follow_running) return true;
        // A follow-up task that ended by itself (its queue ran out): its own result, never a
        // cancel of this task.
        if (m.follow_up) |*f| f.await(m.io) catch {};
        m.follow_up = null;
        m.follow_gen += 1;
        m.follow_up = m.io.concurrent(followUp, .{ m, m.follow_gen }) catch {
            // R10: not even that task: these servers fail.
            for (m.queue.items) |i| {
                const s = &m.servers[i];
                s.state = .failed;
                m.setReason(s, "cx could not start a task for it");
                m.event("MCP {s} failed: {s} (/mcp)", .{ s.cfg.name, s.reason() });
            }
            m.queue.clearRetainingCapacity();
            return false;
        };
        m.follow_running = true;
        return true;
    }

    fn followUp(m: *Manager, mine: u64) Io.Cancelable!void {
        while (true) {
            m.mutex.lockUncancelable(m.io);
            if (!m.follow_running or m.follow_gen != mine) {
                // `detach` (or `shutdown`) took this task; `dispose` starts another one for the
                // rest of the queue, which may already run.
                m.mutex.unlock(m.io);
                return;
            }
            m.follow_index = null;
            if (m.queue.items.len == 0 or m.closing) {
                m.follow_running = false;
                m.mutex.unlock(m.io);
                return;
            }
            const i = m.queue.orderedRemove(0);
            const gen = m.servers[i].gen;
            m.follow_index = i;
            m.mutex.unlock(m.io);
            try m.connectOne(i, gen);
        }
    }

    fn runConnect(m: *Manager, i: usize, gen: u64) Io.Cancelable!void {
        return m.connectOne(i, gen);
    }

    fn connectOne(m: *Manager, i: usize, gen: u64) Io.Cancelable!void {
        const s = &m.servers[i];
        const conn = m.gpa.create(Conn) catch return m.finish(null, i, gen, null, "cx ran out of memory");
        conn.* = .{ .m = m, .index = i, .gen = gen, .arena = .init(m.gpa), .client = .init(m.gpa, m.io, s.cfg.name) };
        conn.client.on_closed = .{ .ctx = conn, .f = onClosed };
        var why: []const u8 = "";
        const catalog = m.open(conn, &why) catch |e| switch (e) {
            error.Canceled => {
                m.destroyConn(conn);
                return error.Canceled;
            },
            error.OutOfMemory => return m.finish(conn, i, gen, null, "cx ran out of memory"),
            error.Failed => return m.finish(conn, i, gen, null, why),
        };
        m.finish(conn, i, gen, catalog, "");
    }

    /// R14 for local servers; R4, R15 and R16 for remote ones.
    fn open(m: *Manager, conn: *Conn, why: *[]const u8) error{ Failed, OutOfMemory, Canceled }!client.Catalog {
        const s = &m.servers[conn.index];
        const a = conn.arena.allocator();
        const places = m.places.?;
        switch (s.cfg.kind) {
            .remote => |r| {
                // R4: checked before the transport exists, so nothing is sent without it.
                const bearer: ?[]const u8 = if (r.bearer_env) |name| blk: {
                    const value = m.env.get(name) orelse "";
                    if (value.len == 0) return give(why, try std.fmt.allocPrint(a, "{s} is not set", .{name}));
                    if (!http.headerSafe(value)) return give(why, try std.fmt.allocPrint(a, "{s} holds a line break or a NUL, which cannot be sent in a header", .{name}));
                    break :blk value;
                } else null;
                const net_client = m.net orelse return give(why, "cx has no HTTP client in this run");
                conn.http = try http.Http.create(m.gpa, m.io, net_client, &conn.client, .{ .url = r.url, .headers = r.headers, .bearer = bearer, .timeout_ms = s.cfg.timeout_ms });
                conn.client.attach(conn.http.?.transport());
                return conn.client.connect(a, s.cfg.timeout_ms, why);
            },
            .local => |l| {
                const folder = if (s.cfg.project)
                    s.cfg.dir orelse places.root
                else if (l.cwd) |c|
                    (if (std.fs.path.isAbsolute(c)) c else try std.fs.path.join(a, &.{ places.root, c }))
                else
                    places.home orelse return give(why, "HOME is not set; give the server a cwd");
                const env_path = for (l.env) |e| {
                    if (std.mem.eql(u8, e.name, "PATH")) break e.value;
                } else null;
                const path: ?[]const u8 = if (s.cfg.project) null else places.user_path;
                conn.folder = folder;
                conn.path_note = if (env_path != null) "PATH: as its env sets it" else if (s.cfg.project) "PATH: cx's PATH" else "PATH: cx's PATH without the project's folders";
                const lookup = env_path orelse path orelse places.project_path;
                const name = l.command[0];
                const exe = try stdio.resolveCommand(a, m.io, name, folder, lookup) orelse {
                    const text = if (std.mem.indexOfScalar(u8, name, '/') != null) "was not found or cannot be run" else "was not found in the server's PATH";
                    return give(why, try std.fmt.allocPrint(a, "{s} {s}", .{ name, text }));
                };
                const argv = try a.alloc([]const u8, l.command.len);
                argv[0] = exe;
                @memcpy(argv[1..], l.command[1..]);
                conn.stdio = stdio.Stdio.start(m.gpa, m.io, .{ .argv = argv, .cwd = folder, .env = m.env, .path = path, .extra = l.env, .deadline = &m.stop_deadline }, conn.client.sink()) catch |e| {
                    const any: anyerror = e;
                    if (any == error.Canceled) return error.Canceled;
                    if (any == error.OutOfMemory) return error.OutOfMemory;
                    return give(why, try std.fmt.allocPrint(a, "could not start {s}: {s}", .{ name, @errorName(e) }));
                };
                conn.client.attach(client.stdioTransport(conn.stdio.?));
                return conn.client.connect(a, s.cfg.timeout_ms, why);
            },
        }
    }

    /// The end of a connect: ready with `catalog`, or failed with `reason`. A task whose
    /// generation is old (the server was retired meanwhile) only cleans up.
    fn finish(m: *Manager, conn: ?*Conn, i: usize, gen: u64, catalog: ?client.Catalog, reason: []const u8) void {
        const s = &m.servers[i];
        // A failed process ends now; its stderr stays for `/mcp`.
        if (catalog == null) if (conn) |c| {
            if (c.stdio) |p| p.shutdown();
            if (c.http) |h| h.shutdown();
        };
        m.mutex.lockUncancelable(m.io);
        if (s.gen != gen or m.closing) {
            m.mutex.unlock(m.io);
            if (conn) |c| m.destroyConn(c);
            return;
        }
        const old = s.conn;
        s.conn = conn;
        var said = false;
        if (catalog) |cat| {
            conn.?.catalog = cat;
            if (conn.?.client.closedReason(m.gpa) catch null) |r| {
                defer m.gpa.free(r);
                s.state = .failed;
                m.setReason(s, r);
                said = true;
            } else {
                s.state = .ready;
                s.reason_len = 0;
            }
        } else {
            s.state = .failed;
            m.setReason(s, reason);
            said = true;
        }
        if (said) m.event("MCP {s} failed: {s} (/mcp)", .{ s.cfg.name, s.reason() });
        m.mutex.unlock(m.io);
        if (old) |o| m.destroyConn(o);
        if (said) m.poke();
    }

    fn onClosed(ctx: *anyopaque, reason: []const u8) void {
        const conn: *Conn = @ptrCast(@alignCast(ctx));
        const m = conn.m;
        m.mutex.lockUncancelable(m.io);
        const s = &m.servers[conn.index];
        const now = s.conn == conn and s.state == .ready;
        if (now) {
            s.state = .unavailable;
            m.setReason(s, reason);
            m.event("MCP {s} stopped: {s} (/mcp)", .{ s.cfg.name, s.reason() });
        }
        m.mutex.unlock(m.io);
        if (now) m.poke();
    }

    /// Holds the mutex. Bumps the server's generation (its tasks leave no trace) and takes its
    /// task, its joined connection, its place in the queue, and the follow-up task when that
    /// one is connecting this server.
    fn detachLocked(m: *Manager, i: usize) Detached {
        const s = &m.servers[i];
        s.gen += 1;
        var d: Detached = .{ .task = s.task, .conn = s.conn };
        s.task = null;
        s.conn = null;
        for (m.queue.items, 0..) |q, at| if (q == i) {
            _ = m.queue.orderedRemove(at);
            break;
        };
        if (m.follow_index == i) {
            d.follow = m.follow_up;
            m.follow_up = null;
            m.follow_running = false;
            m.follow_index = null;
        }
        return d;
    }

    /// Ends what `detachLocked` took, off the lock: cancels the tasks (each destroys the
    /// connection it had not joined) and destroys the joined connection. A cancelled follow-up
    /// task is started again for what is left in the queue.
    fn dispose(m: *Manager, d: Detached) void {
        var x = d;
        // Each ends with its own `error.Canceled` (or had ended): its result, not this task's.
        if (x.task) |*t| t.cancel(m.io) catch {};
        if (x.follow) |*f| f.cancel(m.io) catch {};
        if (x.conn) |c| m.destroyConn(c);
        if (d.follow == null) return;
        m.mutex.lockUncancelable(m.io);
        const failed = if (m.queue.items.len > 0 and !m.closing) !m.startFollowUp() else false;
        m.mutex.unlock(m.io);
        if (failed) m.poke();
    }

    fn disposeTask(m: *Manager, d: Detached) void {
        m.dispose(d);
    }

    /// Ends the server's connection and its tasks.
    fn retire(m: *Manager, i: usize) void {
        m.mutex.lockUncancelable(m.io);
        const d = m.detachLocked(i);
        m.mutex.unlock(m.io);
        m.dispose(d);
    }

    /// Off the lock. `close` first: it wakes every call waiting for a reply or stuck in a write
    /// (`Client.sendWatched` sees it), and refuses every later request, so that once `calls`
    /// is 0 nothing reaches the `Stdio` that `destroy` frees. C1 R21: a call that still holds
    /// the connection after `destroy_wait_ms` keeps it: the transport is shut down (the process
    /// group or the connection ends), the manager is marked leaked, and nothing is freed, so the
    /// call still has valid memory when it returns.
    fn destroyConn(m: *Manager, c: *Conn) void {
        const was = m.io.swapCancelProtection(.blocked);
        defer _ = m.io.swapCancelProtection(was);
        c.client.close("the server was shut down");
        const until = client.awakeMs(m.io) + destroy_wait_ms;
        const ended = while (true) {
            m.mutex.lockUncancelable(m.io);
            const n = c.calls;
            m.mutex.unlock(m.io);
            if (n == 0) break true;
            if (client.awakeMs(m.io) >= until) break false;
            m.io.sleep(.fromMilliseconds(10), .awake) catch {};
        };
        if (!ended) {
            if (c.stdio) |p| p.shutdown();
            if (c.http) |h| h.shutdown();
            m.leaks.store(true, .release);
            return;
        }
        // A transport that had to leave a stuck task keeps its memory; the process must then end
        // through `std.process.exit` (`leaked`).
        if (c.stdio) |p| {
            p.shutdown();
            if (p.leaked) m.leaks.store(true, .release);
            p.destroy();
        }
        if (c.http) |h| {
            h.shutdown();
            if (h.isLeaked()) m.leaks.store(true, .release);
            h.destroy();
        }
        c.client.deinit();
        c.arena.deinit();
        m.gpa.destroy(c);
    }

    /// R10, R20: connects the server again (not a disabled, not trusted or starting one). It is
    /// `starting` at once; the old connection ends on one of the manager's tasks.
    pub fn reconnect(m: *Manager, name: []const u8) bool {
        m.mutex.lockUncancelable(m.io);
        const i = m.find(name) orelse {
            m.mutex.unlock(m.io);
            return false;
        };
        const s = &m.servers[i];
        if (!m.started or m.closing or !m.allowed(s) or s.state == .starting) {
            m.mutex.unlock(m.io);
            return false;
        }
        const d = m.detachLocked(i);
        // Shown at once; a second Reconnect is refused until this one has connected.
        s.state = .starting;
        s.reason_len = 0;
        const gen = s.gen;
        // Under the lock, as in `setProjectTrusted`.
        const spawned = if (m.chores.concurrent(m.io, reconnectTask, .{ m, i, d, gen })) true else |_| false;
        m.mutex.unlock(m.io);
        if (!spawned) reconnectTask(m, i, d, gen);
        return true;
    }

    fn reconnectTask(m: *Manager, i: usize, d: Detached, gen: u64) void {
        m.dispose(d);
        m.launch(i, gen);
    }

    /// R17: every server at once. Every joined server's stdin is closed first, and every stdio
    /// shutdown waits only until one shared deadline 500 ms on (`stop_deadline`), so the whole
    /// is about 600 ms even when the retirements run one after another; a remote server's
    /// shutdown waits at most 1.4 s for its tasks and the DELETE (Task 15), so the whole stays within 1.5 s. Clears `wake` under the lock:
    /// no task pokes the UI after this. A second call does nothing.
    pub fn shutdown(m: *Manager) void {
        const was = m.io.swapCancelProtection(.blocked);
        defer _ = m.io.swapCancelProtection(was);
        m.mutex.lockUncancelable(m.io);
        if (m.closing) {
            m.mutex.unlock(m.io);
            return;
        }
        m.closing = true;
        m.wake = null;
        m.stop_deadline.store(client.awakeMs(m.io) + stdio.exit_wait_ms, .release);
        var follow = m.follow_up;
        m.follow_up = null;
        m.follow_running = false;
        m.follow_index = null;
        m.queue.clearRetainingCapacity();
        // Joined connections only: their `stdio` was set before they joined. Never blocks.
        for (m.servers) |*s| if (s.conn) |c| if (c.stdio) |p| p.closeInput();
        m.mutex.unlock(m.io);
        // The follow-up task's own result; under cancel protection none is this task's.
        if (follow) |*f| f.cancel(m.io) catch {};
        // Reconnects and Don't-trust stops in flight, bounded by the same deadline. Under
        // cancel protection: never `error.Canceled`.
        m.chores.await(m.io) catch {};
        var g: Io.Group = .init;
        for (m.servers, 0..) |_, i| {
            if (!m.hasWork(i)) continue;
            if (builtin.is_test and m.fail_task_starts > 0) {
                m.fail_task_starts -= 1;
                m.retire(i);
                continue;
            }
            g.concurrent(m.io, retireTask, .{ m, i }) catch m.retire(i);
        }
        // Under cancel protection: never `error.Canceled`.
        g.await(m.io) catch {};
    }

    /// Whether the server has a task or a connection to end. Once `closing` is set none is
    /// added, so the answer only goes from yes to no.
    fn hasWork(m: *Manager, i: usize) bool {
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        return m.servers[i].task != null or m.servers[i].conn != null;
    }

    fn retireTask(m: *Manager, i: usize) void {
        m.retire(i);
    }

    /// R17: whether a server's transport had to leave a task stuck where no cancel reaches it
    /// (a stdio write to a pipe a stray process holds open, an HTTP host lookup), or (C1 R21) a
    /// call still held a connection `destroy_wait_ms` after it was closed. Its memory is
    /// kept for it, and std's exit would wait for its thread: the caller then ends the process
    /// with `std.process.exit` after `shutdown`, once its output is flushed.
    pub fn leaked(m: *const Manager) bool {
        return m.leaks.load(.acquire);
    }

    /// R12: until no allowed server is starting. Each is bounded by its own `timeout_ms`.
    pub fn waitStarting(m: *Manager, cancel: ?*const std.atomic.Value(bool)) error{ Canceled, Cancelled }!void {
        while (true) {
            if (cancel) |c| if (c.load(.acquire)) return error.Cancelled;
            m.mutex.lockUncancelable(m.io);
            var busy = false;
            if (m.started) for (m.servers) |*s| {
                if (m.allowed(s) and s.state == .starting) busy = true;
            };
            m.mutex.unlock(m.io);
            if (!busy) return;
            try m.io.sleep(.fromMilliseconds(poll_ms), .awake);
        }
    }

    pub const Snapshot = struct { ready: []const ReadyServer, missing: []const []const u8 };

    /// R12, R13: `ready` and `notReady` under one lock: no server is in both, or in neither.
    pub fn snapshot(m: *Manager, a: std.mem.Allocator) error{OutOfMemory}!Snapshot {
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        return .{ .ready = try m.readyLocked(a), .missing = try m.notReadyLocked(a) };
    }

    /// R12: the enabled, allowed servers that are not ready.
    pub fn notReady(m: *Manager, a: std.mem.Allocator) error{OutOfMemory}![]const []const u8 {
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        return m.notReadyLocked(a);
    }

    fn notReadyLocked(m: *Manager, a: std.mem.Allocator) error{OutOfMemory}![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        if (m.started) for (m.servers) |*s| if (m.allowed(s) and s.state != .ready) try out.append(a, try a.dupe(u8, s.cfg.name));
        return out.items;
    }

    /// R13: a copy of every ready server's tools and instructions, in list order.
    pub fn ready(m: *Manager, a: std.mem.Allocator) error{OutOfMemory}![]const ReadyServer {
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        return m.readyLocked(a);
    }

    fn readyLocked(m: *Manager, a: std.mem.Allocator) error{OutOfMemory}![]const ReadyServer {
        var out: std.ArrayList(ReadyServer) = .empty;
        for (m.servers) |*s| {
            if (s.state != .ready) continue;
            const cat = (s.conn orelse continue).catalog orelse continue;
            var entries: std.ArrayList(client.Entry) = try .initCapacity(a, cat.entries.len);
            for (cat.entries) |e| switch (try m.redactEntry(a, s, e)) {
                .kept => |k| entries.appendAssumeCapacity(k),
                .dropped => {},
            };
            try out.append(a, .{ .name = try a.dupe(u8, s.cfg.name), .instructions = try m.redactIn(a, s, cat.instructions), .entries = entries.items });
        }
        return out.items;
    }

    /// R18, R20, R23: calls `tool` (the server's own name). Failures are failed results.
    pub fn call(m: *Manager, a: std.mem.Allocator, server: []const u8, tool: []const u8, args_json: []const u8, cancel: ?*const std.atomic.Value(bool)) error{ OutOfMemory, Canceled, Cancelled }!content.Result {
        m.mutex.lockUncancelable(m.io);
        const i = m.find(server) orelse {
            m.mutex.unlock(m.io);
            return .{ .text = try std.fmt.allocPrint(a, "MCP server {s} is not configured", .{server}), .failed = true };
        };
        const s = &m.servers[i];
        const conn = if (s.state == .ready) s.conn else null;
        const c = conn orelse {
            defer m.mutex.unlock(m.io);
            return .{ .text = try unavailable(a, s.cfg.name, s.state.text(), s.reason()), .failed = true };
        };
        const listed = for (c.catalog.?.entries) |e| {
            if (std.mem.eql(u8, e.tool, tool)) break true;
        } else false;
        if (!listed) {
            m.mutex.unlock(m.io);
            return .{ .text = try std.fmt.allocPrint(a, "MCP server {s} no longer has the tool {s}", .{ server, tool }), .failed = true };
        }
        c.calls += 1;
        m.mutex.unlock(m.io);
        defer {
            m.mutex.lockUncancelable(m.io);
            c.calls -= 1;
            m.mutex.unlock(m.io);
        }
        const r = c.client.call(a, tool, args_json, cancel) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            error.Cancelled => return error.Cancelled,
            error.TooManyWaiting => return .{ .text = "too many requests waiting", .failed = true },
            error.Closed => {
                const why = (try c.client.closedReason(a)) orelse "";
                const shown = try shared.sanitize.line(a, try m.redactIn(a, s, why));
                return .{ .text = try unavailable(a, s.cfg.name, State.unavailable.text(), shown), .failed = true };
            },
        };
        return .{ .text = try m.redactIn(a, s, r.text), .failed = r.failed };
    }

    pub fn views(m: *Manager, a: std.mem.Allocator) error{OutOfMemory}![]const View {
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        const out = try a.alloc(View, m.servers.len);
        for (m.servers, out) |*s, *v| {
            v.* = .{ .name = s.cfg.name, .project = s.cfg.project, .source = s.cfg.source, .state = s.state, .reason = try a.dupe(u8, s.reason()), .local = s.cfg.kind == .local };
            switch (s.cfg.kind) {
                .local => |l| {
                    v.command = l.command;
                    v.cwd = l.cwd;
                    const env = try a.alloc(config.mcp_rules.Pair, l.env.len);
                    for (l.env, env) |e, *d| d.* = .{ .name = e.name, .value = if (s.cfg.project) e.value else "…" };
                    v.env = env;
                },
                .remote => |r| v.url = try m.redactIn(a, s, r.url),
            }
            const c = s.conn orelse continue;
            v.folder = c.folder;
            v.path_note = c.path_note;
            v.list_changed = c.client.list_changed.load(.acquire);
            if (c.catalog) |cat| {
                // The tools `ready` copies out, and a note for each it leaves out (R31).
                var tools: std.ArrayList([]const u8) = try .initCapacity(a, cat.entries.len);
                var notes: std.ArrayList([]const u8) = .empty;
                // Notes name the server's tools: server text.
                for (cat.notes) |n| try notes.append(a, try m.redactIn(a, s, n));
                for (cat.entries) |e| switch (try m.redactEntry(a, s, e)) {
                    .kept => |k| tools.appendAssumeCapacity(k.name),
                    .dropped => |why| try notes.append(a, why),
                };
                v.tools = tools.items;
                v.notes = notes.items;
            }
            if (c.stdio) |p| v.stderr = try m.redactIn(a, s, try p.stderrTail(a));
        }
        return out;
    }

    /// R29: the lines queued since the last call, oldest first.
    pub fn takeEvents(m: *Manager, a: std.mem.Allocator) error{OutOfMemory}![]const []const u8 {
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        const out = try a.alloc([]const u8, m.events.items.len);
        for (m.events.items, out) |e, *o| o.* = try a.dupe(u8, e);
        for (m.events.items) |e| m.gpa.free(e);
        m.events.clearRetainingCapacity();
        return out;
    }

    fn find(m: *const Manager, name: []const u8) ?usize {
        for (m.servers, 0..) |s, i| if (std.mem.eql(u8, s.cfg.name, name)) return i;
        return null;
    }

    /// Holds the mutex.
    fn event(m: *Manager, comptime fmt: []const u8, args: anytype) void {
        if (m.events.items.len >= max_events) return;
        const line = std.fmt.allocPrint(m.gpa, fmt, args) catch return;
        m.events.appendAssumeCapacity(line);
    }

    /// Under the lock, so that it never runs after `shutdown` cleared `wake` (the UI closes its
    /// wake pipe right after). `Wake.f` only writes a byte to a pipe and takes no lock.
    fn poke(m: *Manager) void {
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        if (m.wake) |w| w.f(w.ctx);
    }

    /// R31: the server's secrets, then the provider secrets.
    fn redactIn(m: *const Manager, a: std.mem.Allocator, s: *const Server, text: []const u8) error{OutOfMemory}![]const u8 {
        const own = try shared.secret.redact(a, text, s.secrets);
        const r = m.redactor orelse return own;
        return r.f(r.ctx, a, own);
    }

    const Redacted = union(enum) {
        kept: client.Entry,
        /// The note for `/mcp`: plain words, the tool's name redacted.
        dropped: []const u8,
    };

    /// R31: `e` as it may leave the manager, copied into `a`: its description and schema
    /// redacted. A tool whose name would change is left out, and so is one whose schema is no
    /// longer one JSON object of type "object" once redacted (R21).
    fn redactEntry(m: *const Manager, a: std.mem.Allocator, s: *const Server, e: client.Entry) error{OutOfMemory}!Redacted {
        const tool = try m.redactIn(a, s, e.tool);
        const name = try m.redactIn(a, s, e.name);
        if (!std.mem.eql(u8, tool, e.tool) or !std.mem.eql(u8, name, e.name))
            return .{ .dropped = try std.fmt.allocPrint(a, "tool {s} is left out: its name holds a secret", .{content.cut(tool, 200)}) };
        const redacted = try m.redactIn(a, s, e.schema_json);
        const schema = if (std.mem.eql(u8, redacted, e.schema_json)) try a.dupe(u8, e.schema_json) else try reparsed(a, redacted) orelse
            return .{ .dropped = try std.fmt.allocPrint(a, "tool {s} is left out: its inputSchema holds a secret, and with it hidden it is not an object of type \"object\" of at most 64 KiB", .{content.cut(tool, 200)}) };
        return .{ .kept = .{ .name = name, .tool = tool, .description = try m.redactIn(a, s, e.description), .schema_json = schema } };
    }

    /// Holds the mutex. Redacted, on one line, cut to 512 bytes.
    fn setReason(m: *Manager, s: *Server, raw: []const u8) void {
        var arena = std.heap.ArenaAllocator.init(m.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const text = shared.sanitize.line(a, m.redactIn(a, s, raw) catch "cx ran out of memory") catch "cx ran out of memory";
        const kept = content.cut(text, max_reason_bytes);
        @memcpy(s.reason_buf[0..kept.len], kept);
        s.reason_len = kept.len;
    }
};

/// R21, R31: a schema that redaction changed, if it is still one JSON object of type "object"
/// of at most 64 KiB; as `content.schemaJson` writes it.
fn reparsed(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    if (text.len > content.max_schema_bytes or content.nestedOver(text, content.max_depth)) return null;
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
    return content.schemaJson(a, v);
}

fn give(why: *[]const u8, text: []const u8) error{Failed} {
    why.* = text;
    return error.Failed;
}

/// R20's text for a server that is not ready.
fn unavailable(a: std.mem.Allocator, name: []const u8, state: []const u8, reason: []const u8) error{OutOfMemory}![]const u8 {
    if (reason.len == 0) return std.fmt.allocPrint(a, "MCP server {s} is unavailable ({s}); the user can reconnect it with /mcp", .{ name, state });
    return std.fmt.allocPrint(a, "MCP server {s} is unavailable ({s}: {s}); the user can reconnect it with /mcp", .{ name, state, reason });
}

/// R31: what is hidden in every text that comes from `s`.
fn secretsOf(a: std.mem.Allocator, s: config.McpServer, env: *const std.process.Environ.Map) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    switch (s.kind) {
        .local => |l| {
            if (!s.project) for (l.env) |e| {
                if (e.value.len >= min_secret_bytes) try out.append(a, e.value);
            };
        },
        .remote => |r| {
            for (r.headers) |h| {
                if (std.ascii.eqlIgnoreCase(h.name, "authorization")) {
                    if (h.value.len > 0) try out.append(a, h.value);
                    // The token alone: a server may echo it without its scheme.
                    if (std.mem.indexOfScalar(u8, h.value, ' ')) |sp| if (sp + 1 < h.value.len) try out.append(a, h.value[sp + 1 ..]);
                } else if (h.value.len >= min_secret_bytes) try out.append(a, h.value);
            }
            if (r.bearer_env) |name| if (env.get(name)) |v| if (v.len > 0) try out.append(a, v);
            if (!s.project) if (std.mem.indexOfScalar(u8, r.url, '?')) |q| {
                const end = std.mem.indexOfScalar(u8, r.url, '#') orelse r.url.len;
                var it = std.mem.splitScalar(u8, r.url[q + 1 .. @max(q + 1, end)], '&');
                while (it.next()) |pair| if (std.mem.indexOfScalar(u8, pair, '=')) |eq| {
                    if (pair.len - eq - 1 >= min_secret_bytes) try out.append(a, pair[eq + 1 ..]);
                };
            };
        },
    }
    return out.items;
}
test "R31: the secret set of each kind of entry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("GH_TOKEN", "t0k");
    const user_local: config.McpServer = .{ .name = "u", .kind = .{ .local = .{ .command = &.{"x"}, .env = &.{ .{ .name = "A", .value = "12345678" }, .{ .name = "B", .value = "short" } } } }, .source = "s" };
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{"12345678"}), try secretsOf(a, user_local, &env));
    var project_local = user_local;
    project_local.project = true;
    try std.testing.expectEqual(@as(usize, 0), (try secretsOf(a, project_local, &env)).len);
    const remote: config.McpServer = .{ .name = "r", .kind = .{ .remote = .{
        .url = "https://h/mcp?key=abcdefgh123&x=1#frag",
        .headers = &.{ .{ .name = "Authorization", .value = "Basic xy" }, .{ .name = "X-Api", .value = "longvalue1" }, .{ .name = "X-Small", .value = "tiny" } },
        .bearer_env = "GH_TOKEN",
    } }, .source = "s" };
    try std.testing.expectEqualDeep(@as([]const []const u8, &.{ "Basic xy", "xy", "longvalue1", "t0k", "abcdefgh123" }), try secretsOf(a, remote, &env));
}

test "R10: a launch decided at an old generation, or for a server that has a task, does nothing" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    const remote: config.McpServer = .{ .name = "web", .kind = .{ .remote = .{ .url = "https://example.com/mcp" } }, .source = "s" };
    var m = try Manager.init(std.testing.allocator, std.testing.io, &env, null, &.{remote}, &.{});
    defer m.deinit();
    try m.start(.{ .home = "/", .root = "/", .user_path = "/dev/null", .project_path = null }, false);
    const gen = m.servers[0].gen;
    try std.testing.expect(m.servers[0].task != null);
    m.launch(0, gen - 1);
    try std.testing.expectEqual(gen, m.servers[0].gen);
    m.launch(0, gen);
    try std.testing.expectEqual(gen, m.servers[0].gen);
    try std.testing.expectEqual(@as(usize, 0), m.queue.items.len);
}
