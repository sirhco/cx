//! `cx acp`'s server (M3c R1–R5, R8–R10, R12–R14): the stdin reader, the method handlers, and
//! the one task that runs turns. The reader never waits on a turn or a permission answer.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const agent = @import("../agent/agent.zig");
const gateway = @import("../gateway/gateway.zig");
const permissions = @import("../permissions/permissions.zig");
const runtime = @import("../runtime/runtime.zig");
const skills = @import("../skills/skills.zig");
const wire = @import("wire.zig");
const commands = @import("commands.zig");
const server = @import("server.zig");
const surface = @import("surface.zig");
const sessions = @import("sessions.zig");
const replay = @import("replay.zig");
const jsonrpc = shared.jsonrpc;

pub const Options = struct {
    /// `--model` and `--mode`.
    model: ?[]const u8 = null,
    mode: ?permissions.Mode = null,
    /// `agentInfo.version`.
    version: []const u8,
};

/// A prompt in line (R14). Its arena holds the reply's id, the text and the model.
const Job = struct {
    arena: std.heap.ArenaAllocator,
    session: *sessions.AcpSession,
    id_json: []const u8,
    text: []const u8,
    /// R9: the session's model when the turn starts (`Server.next`).
    model: []const u8,

    fn create(gpa: std.mem.Allocator, s: *sessions.AcpSession, id_json: []const u8, blocks: []const wire.Block) error{OutOfMemory}!*Job {
        const j = try gpa.create(Job);
        j.arena = .init(gpa);
        errdefer j.destroy(gpa);
        const a = j.arena.allocator();
        j.session = s;
        j.id_json = try a.dupe(u8, id_json);
        j.text = try commands.promptText(a, blocks);
        j.model = try a.dupe(u8, s.model);
        return j;
    }

    fn destroy(j: *Job, gpa: std.mem.Allocator) void {
        j.arena.deinit();
        gpa.destroy(j);
    }

    fn of(s: *sessions.AcpSession, j: *Job) bool {
        return j.session == s;
    }
};

/// How a turn ends, for its `session/prompt` reply.
const Reply = union(enum) { stop: wire.StopReason, failed: []const u8 };

pub const Server = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    opts: Options,
    out: server.Out,
    diag: server.Out,
    pending: server.Pending,
    /// Guards `line`, `active`, `current`, `sessions` (but not its `catalog` sweep: `sweep`),
    /// and each session's `state`, `model`, `turn_no` and `meta_dirty`. Taken before
    /// `Out.mutex`, never after.
    mutex: std.Io.Mutex = .init,
    line: server.Line(*Job) = .{},
    /// The drain task works through `line`.
    active: bool = false,
    drain: ?std.Io.Future(void) = null,
    /// The session whose turn runs.
    current: ?*sessions.AcpSession = null,
    /// Its cancel flag, for `stdoutGone`, which may not take `mutex`.
    current_cancel: std.atomic.Value(?*std.atomic.Value(bool)) = .init(null),
    sessions: sessions.Sessions,
    initialized: bool = false,

    pub fn init(x: *Server, gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, out: *std.Io.Writer, err: *std.Io.Writer, opts: Options) void {
        x.* = .{
            .gpa = gpa,
            .io = io,
            .opts = opts,
            .out = .init(io, out),
            .diag = .init(io, err),
            .pending = .init(gpa, io),
            .sessions = undefined,
        };
        x.sessions = .init(.{ .gpa = gpa, .io = io, .env = env, .diag = &x.diag, .model = opts.model, .mode = opts.mode });
        x.out.on_fail = .{ .ctx = x, .f = stdoutGone };
    }

    /// R14: stdout failed: the running turn and cx's open requests end now. The reader sees
    /// `out.failed` when it next wakes (a line or EOF), and `run` then returns 1.
    fn stdoutGone(ctx: *anyopaque) void {
        const x: *Server = @ptrCast(@alignCast(ctx));
        if (x.current_cancel.load(.seq_cst)) |flag| flag.store(true, .seq_cst);
        x.pending.cancelAll();
    }

    pub fn deinit(x: *Server) void {
        x.sessions.deinit();
    }

    /// R1, R13: reads lines until EOF, then stops the turn and the waiting prompts. 1 when stdout
    /// failed, else 0.
    pub fn run(x: *Server, in: *std.Io.Reader) u8 {
        while (!x.out.failed.load(.acquire)) {
            const got = in.takeDelimiter('\n') catch |e| switch (e) {
                error.StreamTooLong => {
                    // R13: the rest of the line goes; the server goes on.
                    _ = in.discardDelimiterInclusive('\n') catch break;
                    x.refuse(jsonrpc.invalid_request, "the message is larger than 4 MiB");
                    continue;
                },
                error.ReadFailed => break,
            } orelse break;
            const line = std.mem.trimEnd(u8, got, "\r");
            if (std.mem.trim(u8, line, " \t").len == 0) continue;
            x.handleLine(line) catch |e| switch (e) {
                error.OutOfMemory => x.out.failureNoMemory("null"),
                error.Canceled => break,
            };
        }
        x.shutdown();
        return if (x.out.failed.load(.acquire)) 1 else 0;
    }

    fn refuse(x: *Server, code_: i64, message: []const u8) void {
        // `allocPrint` grows its buffer by half again plus a cache line, so a 100-byte reply
        // needs more than 256 bytes here; 1 KiB leaves room for a longer message.
        var buf: [1024]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&buf);
        x.out.failure(fba.allocator(), "null", code_, message) catch x.out.failureNoMemory("null");
    }

    const HandleError = error{ OutOfMemory, Canceled };

    fn handleLine(x: *Server, bytes: []const u8) HandleError!void {
        var arena = std.heap.ArenaAllocator.init(x.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const m = jsonrpc.parse(a, bytes) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooLarge, error.Invalid => {
                const c = try jsonrpc.refusalCode(a, bytes);
                return x.out.failure(a, "null", c, if (c == jsonrpc.parse_error) "parse error" else "invalid request");
            },
        };
        switch (m) {
            .request => |r| x.request(a, r) catch |e| switch (e) {
                error.OutOfMemory => x.out.failureNoMemory(r.id_json),
                error.Canceled => return error.Canceled,
            },
            .notification => |n| try x.notification(a, n),
            // R13: a reply to an id cx never sent (or not an integer) is ignored.
            .result => |r| if (r.id) |id| try deliver(&x.pending, x.gpa, id, r.value),
            .failure => |f| if (f.id) |id| x.pending.resolve(id, .failed),
        }
    }

    const Handler = *const fn (*Server, std.mem.Allocator, jsonrpc.Request) HandleError!void;

    fn request(x: *Server, a: std.mem.Allocator, r: jsonrpc.Request) HandleError!void {
        const is_init = std.mem.eql(u8, r.method, "initialize");
        // R2: nothing before `initialize`.
        if (!x.initialized and !is_init) return x.out.failure(a, r.id_json, jsonrpc.invalid_request, "initialize first");
        const table = [_]struct { []const u8, Handler }{
            .{ "initialize", initialize },
            .{ "session/new", newSession },
            .{ "session/load", loadSession },
            .{ "session/prompt", prompt },
            .{ "session/set_mode", setMode },
            .{ "session/set_config_option", setConfig },
        };
        for (table) |t| if (std.mem.eql(u8, t[0], r.method)) return t[1](x, a, r);
        return x.out.failure(a, r.id_json, jsonrpc.method_not_found, "method not found");
    }

    /// R13: unknown notifications are ignored; so are any before `initialize`.
    fn notification(x: *Server, a: std.mem.Allocator, n: jsonrpc.Notification) HandleError!void {
        if (x.initialized and std.mem.eql(u8, n.method, "session/cancel")) try x.cancel(a, n);
    }

    fn initialize(x: *Server, a: std.mem.Allocator, r: jsonrpc.Request) HandleError!void {
        var why: []const u8 = "";
        _ = wire.decodeInitialize(r.params, &why) catch return x.out.failure(a, r.id_json, jsonrpc.invalid_params, why);
        x.initialized = true;
        try x.out.result(a, r.id_json, try wire.initializeResult(a, x.opts.version));
    }

    /// The JSON-RPC error of a `Sessions` failure.
    fn sessionFailure(x: *Server, a: std.mem.Allocator, id_json: []const u8, e: sessions.Error) HandleError!void {
        const c: i64 = switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            error.InvalidCwd => jsonrpc.invalid_params,
            error.NotFound => jsonrpc.resource_not_found,
            error.Busy => jsonrpc.invalid_request,
            error.TooManySessions, error.TooManyProjects, error.NoModel, error.StartFailed => jsonrpc.internal_error,
        };
        const text = shared.sanitize.line(a, x.sessions.why) catch return error.OutOfMemory;
        try x.out.failure(a, id_json, c, text);
    }

    /// R9: `cat` is the handler's one `catalog` sweep, taken without the server mutex
    /// (credential checks may read the Keychain). The caller holds the mutex: `s.model` is
    /// read here.
    fn choices(a: std.mem.Allocator, s: *sessions.AcpSession, cat: []const []const u8) HandleError!wire.Choices {
        return .{ .mode = s.modeName(), .model = s.model, .models = try sessions.Sessions.withCurrent(a, s.model, cat) };
    }

    fn sendUpdate(x: *Server, a: std.mem.Allocator, s: *sessions.AcpSession, u: anytype) HandleError!void {
        try x.out.notify(a, "session/update", try wire.update(a, s.id(), u));
    }

    /// R10.
    fn sendCommands(x: *Server, a: std.mem.Allocator, s: *sessions.AcpSession) HandleError!void {
        try x.sendUpdate(a, s, wire.Commands{ .availableCommands = try commands.available(a, &s.project.skills) });
    }

    /// R3: cx does not start the editor's MCP servers.
    fn warnServers(x: *Server, count: usize) void {
        if (count > 0) x.diag.warning(x.gpa, "the editor's MCP servers are not started; configure them for cx in ~/.cx/config.jsonc or cx.jsonc");
    }

    /// R9 (I1): the handler's one credential sweep, without the server mutex, so a slow
    /// Keychain read never stalls the drain task. Safe: only the reader (this task, through
    /// the handlers) creates, closes or destroys a session or a project, so `s` and its
    /// runtime live through the sweep; and `catalog` reads only `s.project`, the runtime's
    /// config and gateway, which turns already read without the mutex. `Sessions` itself is
    /// only touched by the reader. Call it with the mutex not held.
    fn sweep(x: *Server, a: std.mem.Allocator, s: *sessions.AcpSession) HandleError![]const []const u8 {
        return x.sessions.catalog(a, s);
    }

    fn newSession(x: *Server, a: std.mem.Allocator, r: jsonrpc.Request) HandleError!void {
        var why: []const u8 = "";
        const p = wire.decodeNew(r.params, &why) catch return x.out.failure(a, r.id_json, jsonrpc.invalid_params, why);
        const s = blk: {
            x.mutex.lockUncancelable(x.io);
            defer x.mutex.unlock(x.io);
            break :blk x.sessions.create(p.cwd) catch |e| return x.sessionFailure(a, r.id_json, e);
        };
        const cat = try x.sweep(a, s);
        x.mutex.lockUncancelable(x.io);
        defer x.mutex.unlock(x.io);
        x.warnServers(p.mcp_servers);
        try x.out.result(a, r.id_json, try wire.newResult(a, s.id(), try choices(a, s, cat)));
        try x.sendCommands(a, s);
    }

    fn loadSession(x: *Server, a: std.mem.Allocator, r: jsonrpc.Request) HandleError!void {
        var why: []const u8 = "";
        const p = wire.decodeLoad(r.params, &why) catch return x.out.failure(a, r.id_json, jsonrpc.invalid_params, why);
        const s = blk: {
            x.mutex.lockUncancelable(x.io);
            defer x.mutex.unlock(x.io);
            break :blk x.sessions.load(p.session_id, p.cwd) catch |e| return x.sessionFailure(a, r.id_json, e);
        };
        const cat = try x.sweep(a, s);
        x.mutex.lockUncancelable(x.io);
        defer x.mutex.unlock(x.io);
        x.warnServers(p.mcp_servers);
        // `s` is idle (`load` refuses a busy one), and only this task queues prompts: no turn
        // has touched its history since.
        try replay.send(&x.out, a, s.id(), s.conv.history.items, s.cwd);
        try x.out.result(a, r.id_json, try wire.loadResult(a, try choices(a, s, cat)));
        try x.sendCommands(a, s);
    }

    /// An open session, or a remembered one reopened (R13). Holds `mutex`.
    fn sessionOf(x: *Server, a: std.mem.Allocator, id_json: []const u8, id: []const u8) HandleError!?*sessions.AcpSession {
        if (x.sessions.find(id)) |s| return s;
        const s = x.sessions.reopen(id) catch |e| {
            try x.sessionFailure(a, id_json, e);
            return null;
        };
        if (s == null) try x.out.failure(a, id_json, jsonrpc.resource_not_found, "session not found");
        return s;
    }

    fn prompt(x: *Server, a: std.mem.Allocator, r: jsonrpc.Request) HandleError!void {
        var why: []const u8 = "";
        const p = wire.decodePrompt(a, r.params, &why) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidParams => return x.out.failure(a, r.id_json, jsonrpc.invalid_params, why),
        };
        x.mutex.lockUncancelable(x.io);
        defer x.mutex.unlock(x.io);
        const s = (try x.sessionOf(a, r.id_json, p.session_id)) orelse return;
        if (s.state != .idle) return x.out.failure(a, r.id_json, jsonrpc.invalid_request, "a prompt is already running in this session");
        const job = try Job.create(x.gpa, s, r.id_json, p.blocks);
        x.line.push(job) catch {
            job.destroy(x.gpa);
            return x.out.failure(a, r.id_json, jsonrpc.internal_error, "too many prompts waiting");
        };
        s.state = .waiting;
        if (x.active) return;
        // The old task has left the line (`active` is false): this await does not wait.
        if (x.drain) |*f| {
            f.await(x.io);
            x.drain = null;
        }
        x.active = true;
        x.drain = x.io.concurrent(drainLoop, .{x}) catch {
            x.active = false;
            _ = x.line.take(s, Job.of);
            s.state = .idle;
            job.destroy(x.gpa);
            return x.out.failure(a, r.id_json, jsonrpc.internal_error, "cx cannot run a turn here: no concurrency available");
        };
    }

    /// R12.
    fn cancel(x: *Server, a: std.mem.Allocator, n: jsonrpc.Notification) HandleError!void {
        var why: []const u8 = "";
        const c = wire.decodeCancel(n.params, &why) catch return;
        const waiting = w: {
            x.mutex.lockUncancelable(x.io);
            defer x.mutex.unlock(x.io);
            const s = x.sessions.find(c.session_id) orelse return;
            switch (s.state) {
                .idle => return,
                .running => {
                    // The flag first: a request opened after this sees it (`Client.call`).
                    s.cancel.store(true, .release);
                    x.pending.cancelSession(s.id());
                    return;
                },
                .waiting => {
                    const job = x.line.take(s, Job.of) orelse return;
                    s.state = .idle;
                    break :w job;
                },
            }
        };
        defer waiting.destroy(x.gpa);
        try x.out.result(a, waiting.id_json, try wire.stopResult(a, .cancelled));
    }

    /// R8: the mode, its updates, and the meta (now, or at the turn's end).
    fn applyMode(x: *Server, a: std.mem.Allocator, s: *sessions.AcpSession, mode: permissions.Mode, cat: []const []const u8) HandleError!void {
        s.setMode(mode);
        x.record(s, null, mode.name());
        try x.sendUpdate(a, s, wire.ModeUpdate{ .currentModeId = mode.name() });
        try x.sendUpdate(a, s, wire.ConfigUpdate{ .configOptions = try wire.configOptions(a, try choices(a, s, cat)) });
    }

    /// R8, R9: an idle session's meta is written now; a busy one's at its turn's end.
    fn record(x: *Server, s: *sessions.AcpSession, model: ?[]const u8, mode: ?[]const u8) void {
        if (s.state != .idle) {
            s.meta_dirty = true;
            return;
        }
        s.conv.recordChoice(model, mode) catch |e| {
            var buf: [128]u8 = undefined;
            x.diag.warning(x.gpa, std.fmt.bufPrint(&buf, "could not update the session meta: {t}", .{e}) catch "could not update the session meta");
        };
    }

    fn setMode(x: *Server, a: std.mem.Allocator, r: jsonrpc.Request) HandleError!void {
        var why: []const u8 = "";
        const p = wire.decodeSetMode(r.params, &why) catch return x.out.failure(a, r.id_json, jsonrpc.invalid_params, why);
        const mode = permissions.Mode.parse(p.mode_id) orelse return x.out.failure(a, r.id_json, jsonrpc.invalid_params, "unknown mode");
        const s = blk: {
            x.mutex.lockUncancelable(x.io);
            defer x.mutex.unlock(x.io);
            break :blk x.sessions.find(p.session_id) orelse return x.out.failure(a, r.id_json, jsonrpc.resource_not_found, "session not found");
        };
        const cat = try x.sweep(a, s);
        x.mutex.lockUncancelable(x.io);
        defer x.mutex.unlock(x.io);
        try x.applyMode(a, s, mode, cat);
        try x.out.result(a, r.id_json, "{}");
    }

    fn setConfig(x: *Server, a: std.mem.Allocator, r: jsonrpc.Request) HandleError!void {
        var why: []const u8 = "";
        const p = wire.decodeSetConfig(r.params, &why) catch return x.out.failure(a, r.id_json, jsonrpc.invalid_params, why);
        const is_mode = std.mem.eql(u8, p.config_id, "mode");
        const s = blk: {
            x.mutex.lockUncancelable(x.io);
            defer x.mutex.unlock(x.io);
            break :blk x.sessions.find(p.session_id) orelse return x.out.failure(a, r.id_json, jsonrpc.resource_not_found, "session not found");
        };
        if (!is_mode and !std.mem.eql(u8, p.config_id, "model")) return x.out.failure(a, r.id_json, jsonrpc.invalid_params, "unknown config option");
        const mode = if (is_mode) permissions.Mode.parse(p.value) orelse return x.out.failure(a, r.id_json, jsonrpc.invalid_params, "unknown mode") else null;
        // I1: one sweep for the check, the update and the reply.
        const cat = try x.sweep(a, s);
        x.mutex.lockUncancelable(x.io);
        defer x.mutex.unlock(x.io);
        if (mode) |m| {
            try x.applyMode(a, s, m, cat);
        } else {
            // ML R14: `vertex/<m>` is `google-cloud/<m>`, as the list names it; `setModel` copies it.
            const want = try gateway.models.canonicalRef(a, p.value);
            for (try sessions.Sessions.withCurrent(a, s.model, cat)) |m| {
                if (std.mem.eql(u8, m, want)) break;
            } else return x.out.failure(a, r.id_json, jsonrpc.invalid_params, "unknown model");
            try s.setModel(want);
            x.record(s, s.model, null);
            try x.sendUpdate(a, s, wire.ConfigUpdate{ .configOptions = try wire.configOptions(a, try choices(a, s, cat)) });
        }
        try x.out.result(a, r.id_json, try wire.configResult(a, try choices(a, s, cat)));
    }

    // ------------------------------------------------------------ the drain task

    /// R14: runs the prompts in line, one at a time, then ends. C1 R31: when the task is
    /// cancelled, it ends after the running prompt, and the prompts still in line end
    /// `cancelled`.
    fn drainLoop(x: *Server) void {
        while (x.next()) |job| if (!x.runJob(job)) {
            // The line's answers first, then the recancel: with the cancel pending again, a
            // write to a real stdout (a `File.Writer` on `Io.Threaded`) would fail with
            // `error.Canceled`, `Out` would mark itself failed and every later answer would be
            // lost.
            x.dropLine();
            x.io.recancel();
            return;
        };
    }

    /// C1 R31: answers every prompt still in line `cancelled`, and leaves the line, so a later
    /// prompt starts a new drain task.
    fn dropLine(x: *Server) void {
        x.mutex.lockUncancelable(x.io);
        defer x.mutex.unlock(x.io);
        x.answerLineCancelledLocked();
        x.active = false;
    }

    /// Answers every prompt in line `cancelled`, its session idle again, and frees it. Under
    /// `mutex` (`dropLine`, `shutdown`).
    fn answerLineCancelledLocked(x: *Server) void {
        while (x.line.pop()) |job| {
            job.session.state = .idle;
            const a = job.arena.allocator();
            x.out.result(a, job.id_json, wire.stopResult(a, .cancelled) catch "{\"stopReason\":\"cancelled\"}") catch {};
            job.destroy(x.gpa);
        }
    }

    /// The next prompt in line, its session now running; null (and not `active`) when none.
    fn next(x: *Server) ?*Job {
        x.mutex.lockUncancelable(x.io);
        defer x.mutex.unlock(x.io);
        const j = x.line.pop() orelse {
            x.active = false;
            return null;
        };
        // R9: a model chosen while the prompt waited runs it. Out of memory keeps the old one.
        if (j.arena.allocator().dupe(u8, j.session.model)) |m| j.model = m else |_| {}
        j.session.state = .running;
        j.session.cancel.store(false, .release);
        x.current = j.session;
        x.current_cancel.store(&j.session.cancel, .seq_cst);
        // Stdout went away while the job waited: it starts cancelled. Sequentially
        // consistent with `fail`/`stdoutGone`, so one side always sees the other.
        if (x.out.failed.load(.seq_cst)) j.session.cancel.store(true, .seq_cst);
        return j;
    }

    /// Runs `job`'s turn and answers it. False when the task was cancelled (C1 R31): the
    /// prompt is answered `cancelled`; the caller answers the line, then recancels.
    fn runJob(x: *Server, job: *Job) bool {
        defer job.destroy(x.gpa);
        const a = job.arena.allocator();
        var canceled = false;
        const reply: Reply = x.turn(job) catch |e| switch (e) {
            error.OutOfMemory => .{ .failed = "out of memory" },
            error.Canceled => r: {
                canceled = true;
                break :r .{ .stop = .cancelled };
            },
        };
        {
            x.mutex.lockUncancelable(x.io);
            defer x.mutex.unlock(x.io);
            job.session.state = .idle;
            x.current = null;
            x.current_cancel.store(null, .release);
        }
        // After idle: a client that prompts again on this answer is never refused as busy.
        switch (reply) {
            .stop => |why| x.out.result(a, job.id_json, wire.stopResult(a, why) catch return x.noMemory(canceled, job)) catch x.out.failureNoMemory(job.id_json),
            .failed => |text| x.out.failure(a, job.id_json, jsonrpc.internal_error, text) catch x.out.failureNoMemory(job.id_json),
        }
        // No recancel here: `drainLoop` answers the line first, then recancels.
        return !canceled;
    }

    /// `runJob`'s answer could not be made: out of memory, said with the request's id.
    fn noMemory(x: *Server, canceled: bool, job: *Job) bool {
        x.out.failureNoMemory(job.id_json);
        return !canceled;
    }

    /// R5: one turn of `job`'s session, as `cx ask` runs one.
    fn turn(x: *Server, job: *Job) error{ OutOfMemory, Canceled }!Reply {
        const s = job.session;
        const rt = s.rt();
        const a = job.arena.allocator();
        // R7: approvals another session of this project stored.
        s.permissions.load() catch |e| switch (e) {
            error.Canceled, error.OutOfMemory => |y| return y,
            else => {},
        };
        // R6: ids never repeat in a session. The number is taken before the turn runs, so an
        // early error return cannot reuse it; a compaction can make the count fall, so it only
        // grows.
        const turn_no = blk: {
            x.mutex.lockUncancelable(x.io);
            defer x.mutex.unlock(x.io);
            s.turn_no = @max(s.turn_no + 1, sessions.userTurns(s.conv.history.items) + 1);
            break :blk s.turn_no;
        };
        // C1 R29: the number goes into the meta before the turn runs, so a later process goes
        // on from it; blocked, `/compact`, cancelled and failed turns count too. After the
        // unlock: the write syncs.
        s.conv.recordTurn(turn_no) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            else => {
                var buf: [128]u8 = undefined;
                x.diag.warning(x.gpa, std.fmt.bufPrint(&buf, "could not update the session meta: {t}", .{e}) catch "could not update the session meta");
            },
        };
        var surf = surface.TurnSurface.init(.{
            .gpa = x.gpa,
            .io = x.io,
            .client = .{ .out = &x.out, .pending = &x.pending },
            .diag = &x.diag,
            .session_id = s.id(),
            .cwd = s.cwd,
            .turn_no = turn_no,
            .todos = &s.tool_state.todos,
            .cancel = &s.cancel,
        });
        defer surf.deinit();
        var rig: runtime.TurnRig = undefined;
        try rig.init(rt, .{
            .conv = s.conv,
            .surface = surf.get(),
            .model = job.model,
            .agent = s.agent,
            .cancel = &s.cancel,
            .cwd = s.cwd,
            .permissions = &s.permissions,
            .tool_state = &s.tool_state,
            .skills = &s.project.skills,
        });
        defer rig.deinit();

        const prepared = rig.prepare(a);
        sessions.mcpEvents(rt, &x.diag);
        const call = commands.call(job.text, &s.project.skills);
        const outcome: anyerror!agent.TurnResult = if (prepared) |line| run: {
            if (line) |t| {
                surf.get().onNotice(t);
                x.diag.warning(x.gpa, t);
            }
            break :run switch (call) {
                .text => agent.runTurn(&rig.turn, job.text),
                // R10: not a turn; the meta stays.
                .compact => |focus| agent.compactNow(&rig.turn, focus),
                .skill => |k| if (try expandSkill(a, x.io, &s.project.skills, k.name, k.text, surf.get())) |full| agent.runTurnShown(&rig.turn, full, job.text) else .{ .status = .failed, .steps = 0, .usage = .{} },
            };
        } else |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            error.Cancelled => .{ .status = .cancelled, .steps = 0, .usage = .{} },
        };
        // Cancelled while servers started: no request was sent, so the meta stays.
        const waited_out = if (prepared) |_| false else |_| true;
        // The turn is over: its background jobs end now.
        s.tool_state.shells.killRunning(x.io);
        sessions.mcpEvents(rt, &x.diag);

        const r = outcome catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => return .{ .failed = try std.fmt.allocPrint(a, "the turn stopped: {t}", .{e}) },
        };
        {
            x.mutex.lockUncancelable(x.io);
            defer x.mutex.unlock(x.io);
            // R5, R8: the turn's model and agent, and the session's mode.
            if (!waited_out and r.status != .blocked and call != .compact) s.conv.updateMeta(job.model, s.agent.name, s.modeName(), job.text) catch |e| {
                var buf: [128]u8 = undefined;
                x.diag.warning(x.gpa, std.fmt.bufPrint(&buf, "could not update the session meta: {t}", .{e}) catch "could not update the session meta");
            };
            // R8, R9: a choice made while the turn ran.
            if (s.meta_dirty) {
                s.meta_dirty = false;
                s.conv.recordChoice(s.model, s.modeName()) catch {};
            }
        }
        return switch (r.status) {
            .done => .{ .stop = if (r.capped) .max_turn_requests else .end_turn },
            .cancelled => .{ .stop = .cancelled },
            .blocked => .{ .stop = .refusal },
            .failed, .denied_noninteractive => .{ .failed = try failureText(a, rt, job.model, surf.failure() orelse "the turn failed") },
        };
    }

    /// R1: EOF: waiting prompts answer `cancelled`, the running turn is cancelled and awaited.
    fn shutdown(x: *Server) void {
        {
            x.mutex.lockUncancelable(x.io);
            defer x.mutex.unlock(x.io);
            x.answerLineCancelledLocked();
            if (x.current) |s| s.cancel.store(true, .release);
        }
        x.pending.cancelAll();
        if (x.drain) |*f| {
            f.await(x.io);
            x.drain = null;
        }
    }
};

/// R13: the editor's reply to request `id`, copied for its waiting request. When it cannot be
/// copied, the request ends as cancelled now, not at a cancel or EOF.
fn deliver(p: *server.Pending, gpa: std.mem.Allocator, id: i64, value: std.json.Value) error{OutOfMemory}!void {
    const bytes = std.json.Stringify.valueAlloc(gpa, value, .{}) catch {
        p.resolve(id, .cancelled);
        return error.OutOfMemory;
    };
    p.resolve(id, .{ .result = bytes });
}

/// R5: the failure message, redacted of the secrets cx knows and cleaned to one line.
fn failureText(a: std.mem.Allocator, rt: *runtime.Runtime, model: []const u8, text: []const u8) error{ OutOfMemory, Canceled }![]const u8 {
    const redacted = try gateway.secrets.redact(&rt.gw, a, &.{model}, text);
    return shared.sanitize.line(a, redacted) catch return error.OutOfMemory;
}

/// R10: the UI's `expandSkill`, copied: `acp` cannot import `ui`. Null when the skill could not
/// be read; the surface was told why.
fn expandSkill(a: std.mem.Allocator, io: std.Io, set: *const skills.Set, name: []const u8, text: []const u8, s: agent.Surface) error{ OutOfMemory, Canceled }!?[]const u8 {
    const why: []const u8 = blk: {
        const skill = set.get(name) orelse break :blk "it is no longer installed";
        switch (try skills.load(a, io, skill)) {
            .body => |body| return try skills.expand(a, name, body, text),
            .failed => |w| break :blk w,
        }
    };
    const msg = try std.fmt.allocPrint(a, "skill \"{s}\" could not be read: {s}", .{ name, why });
    s.onEvent(.{ .failure = .{ .kind = .internal, .message = msg } }) catch {};
    return null;
}

/// The front door's `serve`.
pub fn serve(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, in: *std.Io.Reader, out: *std.Io.Writer, err: *std.Io.Writer, opts: Options) u8 {
    const x = gpa.create(Server) catch return 1;
    defer gpa.destroy(x);
    x.init(gpa, io, env, out, err, opts);
    defer x.deinit();
    return x.run(in);
}

const T = std.testing;

const Run = struct {
    out: std.Io.Writer.Allocating,
    err: std.Io.Writer.Allocating,
    env: std.process.Environ.Map,
    code: u8 = 0,

    /// Serves `input` from memory. No session starts in these tests, so nothing reads a disk.
    fn init(r: *Run, input: []const u8) !void {
        r.* = .{ .out = .init(T.allocator), .err = .init(T.allocator), .env = .init(T.allocator) };
        try r.env.put("CX_HOME", "/nonexistent/cx-test-home");
        try r.env.put("CX_NO_KEYCHAIN", "1");
        var in: std.Io.Reader = .fixed(input);
        r.code = serve(T.allocator, T.io, &r.env, &in, &r.out.writer, &r.err.writer, .{ .version = "9.9.9" });
    }
    fn deinit(r: *Run) void {
        r.out.deinit();
        r.err.deinit();
        r.env.deinit();
    }
    /// The reply lines, parsed.
    fn replies(r: *Run, a: std.mem.Allocator) ![]const std.json.ObjectMap {
        var list: std.ArrayList(std.json.ObjectMap) = .empty;
        var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, r.out.written(), "\n"), '\n');
        while (lines.next()) |l| if (l.len > 0) try list.append(a, (try std.json.parseFromSliceLeaky(std.json.Value, a, l, .{})).object);
        return list.items;
    }
};

fn code(m: std.json.ObjectMap) i64 {
    return m.get("error").?.object.get("code").?.integer;
}

test "M3c R2: requests before initialize are refused; initialize answers; EOF exits 0" {
    var r: Run = undefined;
    try r.init(
        \\{"jsonrpc":"2.0","id":1,"method":"session/new","params":{"cwd":"/tmp","mcpServers":[]}}
        \\{"jsonrpc":"2.0","id":2,"method":"initialize","params":{"protocolVersion":3,"clientCapabilities":{}}}
        \\{"jsonrpc":"2.0","id":3,"method":"initialize","params":[]}
        \\
    );
    defer r.deinit();
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const got = try r.replies(arena.allocator());
    try T.expectEqual(@as(u8, 0), r.code);
    try T.expectEqual(@as(usize, 3), got.len);
    try T.expectEqual(jsonrpc.invalid_request, code(got[0]));
    try T.expectEqual(@as(i64, 1), got[0].get("id").?.integer);
    const result = got[1].get("result").?.object;
    try T.expectEqual(@as(i64, 1), result.get("protocolVersion").?.integer);
    try T.expectEqualStrings("9.9.9", result.get("agentInfo").?.object.get("version").?.string);
    try T.expectEqual(jsonrpc.invalid_params, code(got[2]));
}

test "M3c R13: bad lines are refused with a null id and the server goes on; unknown methods; replies to unknown ids" {
    const big = try T.allocator.alloc(u8, jsonrpc.max_message_bytes + 10);
    defer T.allocator.free(big);
    @memset(big, ' ');
    big[0] = '[';
    big[big.len - 1] = ']';
    const input = try std.mem.concat(T.allocator, u8, &.{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1}}\n",
        "not json\n",
        "\n",
        "{\"jsonrpc\":\"1.0\",\"id\":2,\"method\":\"x\"}\n",
        big,
        "\n",
        "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/fly\",\"params\":{}}\n",
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/fly\",\"params\":{}}\n",
        "{\"jsonrpc\":\"2.0\",\"id\":77,\"result\":{\"outcome\":{\"outcome\":\"cancelled\"}}}\n",
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{\"sessionId\":\"nope\"}}\n",
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"session/set_mode\",\"params\":{\"sessionId\":\"nope\",\"modeId\":\"auto\"}}\n",
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"session/set_mode\",\"params\":{\"sessionId\":\"nope\",\"modeId\":\"yolo\"}}\n",
        "{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"ffffffffffffffffffff\",\"prompt\":[{\"type\":\"text\",\"text\":\"hi\"}]}}\n",
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"s\",\"prompt\":[{\"type\":\"image\",\"data\":\"\",\"mimeType\":\"image/png\"}]}}\n",
        "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"session/new\",\"params\":{\"cwd\":\"relative\",\"mcpServers\":[]}}\n",
        "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"session/load\",\"params\":{\"sessionId\":\"../x\",\"cwd\":\"/tmp\",\"mcpServers\":[]}}\n",
    });
    defer T.allocator.free(input);
    var r: Run = undefined;
    try r.init(input);
    defer r.deinit();
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const got = try r.replies(arena.allocator());
    try T.expectEqual(@as(u8, 0), r.code);
    const want = [_]struct { ?i64, i64 }{
        .{ null, jsonrpc.parse_error },
        .{ null, jsonrpc.invalid_request },
        .{ null, jsonrpc.invalid_request },
        .{ 3, jsonrpc.method_not_found },
        .{ 4, jsonrpc.resource_not_found },
        .{ 5, jsonrpc.invalid_params },
        .{ 6, jsonrpc.resource_not_found },
        .{ 7, jsonrpc.invalid_params },
        .{ 8, jsonrpc.invalid_params },
        .{ 9, jsonrpc.resource_not_found },
    };
    try T.expectEqual(want.len + 1, got.len);
    for (want, got[1..]) |w, g| {
        const id = g.get("id").?;
        if (w[0]) |n| try T.expectEqual(n, id.integer) else try T.expect(id == .null);
        try T.expectEqual(w[1], code(g));
    }
}

test "M3c R13: a line longer than the reader's buffer is refused with -32600 and the next line is read" {
    // The reader's buffer is smaller than the line, as stdin's 4 MiB buffer is for a longer one.
    const long = "[" ++ @as([400]u8, @splat(' ')) ++ "]";
    var buf: [256]u8 = undefined;
    var in: std.testing.Reader = .init(&buf, &.{
        .{ .buffer = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1}}\n" },
        .{ .buffer = long ++ "\n" },
        .{ .buffer = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/fly\",\"params\":{}}\n" },
    });
    var r: Run = .{ .out = .init(T.allocator), .err = .init(T.allocator), .env = .init(T.allocator) };
    defer r.deinit();
    r.code = serve(T.allocator, T.io, &r.env, &in.interface, &r.out.writer, &r.err.writer, .{ .version = "1" });
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const got = try r.replies(arena.allocator());
    try T.expectEqual(@as(u8, 0), r.code);
    try T.expectEqual(@as(usize, 3), got.len);
    try T.expect(got[1].get("id").? == .null);
    try T.expectEqual(jsonrpc.invalid_request, code(got[1]));
    try T.expectEqualStrings("the message is larger than 4 MiB", got[1].get("error").?.object.get("message").?.string);
    try T.expectEqual(@as(i64, 2), got[2].get("id").?.integer);
    try T.expectEqual(jsonrpc.method_not_found, code(got[2]));
}

test "M3c R14: when stdout fails, serve ends with 1" {
    var env: std.process.Environ.Map = .init(T.allocator);
    defer env.deinit();
    var tiny: [16]u8 = undefined;
    var out: std.Io.Writer = .fixed(&tiny);
    var err: std.Io.Writer.Allocating = .init(T.allocator);
    defer err.deinit();
    var in: std.Io.Reader = .fixed("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}\n{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"initialize\",\"params\":{}}\n");
    try T.expectEqual(@as(u8, 1), serve(T.allocator, T.io, &env, &in, &out, &err.writer, .{ .version = "1" }));
}

/// A server over a temporary home and a project `p` (a git root), fed lines by hand.
const Live = struct {
    gpa: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    base: [:0]u8,
    env: std.process.Environ.Map,
    out: std.Io.Writer.Allocating,
    err: std.Io.Writer.Allocating,
    x: *Server,

    fn init(l: *Live) !void {
        return l.initWith("{\"model\":\"fake/m\",\"provider\":{\"fake\":{\"models\":[\"m\",\"n\"]}}}", T.allocator);
    }

    /// `user_config` is `~/.cx/config.jsonc`, with `BASE` replaced by the temp folder. `gpa`
    /// is the server's: a test that cancels the drain task passes `std.heap.smp_allocator`,
    /// as the testing allocator can swallow a cancel (it takes a lock).
    fn initWith(l: *Live, user_config: []const u8, gpa: std.mem.Allocator) !void {
        l.gpa = gpa;
        l.tmp = std.testing.tmpDir(.{});
        try l.tmp.dir.createDirPath(T.io, "home/.cx");
        try l.tmp.dir.createDirPath(T.io, "p/.git");
        l.base = try l.tmp.dir.realPathFileAlloc(T.io, ".", gpa);
        const config_text = try std.mem.replaceOwned(u8, gpa, user_config, "BASE", l.base);
        defer gpa.free(config_text);
        try l.tmp.dir.writeFile(T.io, .{ .sub_path = "home/.cx/config.jsonc", .data = config_text });
        l.env = .init(gpa);
        var buf: [4096]u8 = undefined;
        try l.env.put("HOME", try std.fmt.bufPrint(&buf, "{s}/home", .{l.base}));
        try l.env.put("CX_HOME", try std.fmt.bufPrint(&buf, "{s}/home/.cx", .{l.base}));
        try l.env.put("CX_NO_KEYCHAIN", "1");
        try l.env.put("PATH", "/usr/bin:/bin");
        l.out = .init(gpa);
        l.err = .init(gpa);
        l.x = try gpa.create(Server);
        l.x.init(gpa, T.io, &l.env, &l.out.writer, &l.err.writer, .{ .version = "1" });
        l.x.sessions.copilot_stop_wait_ms = 60_000; // as `Home.init` in sessions.zig
        try l.x.handleLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1}}");
    }
    fn deinit(l: *Live) void {
        l.x.deinit();
        l.gpa.destroy(l.x);
        l.out.deinit();
        l.err.deinit();
        l.env.deinit();
        l.gpa.free(l.base);
        l.tmp.cleanup();
    }
    fn send(l: *Live, comptime fmt: []const u8, args: anytype) !void {
        var buf: [1024]u8 = undefined;
        try l.x.handleLine(try std.fmt.bufPrint(&buf, fmt, args));
    }
    /// A new session in `p`.
    fn open(l: *Live) !*sessions.AcpSession {
        try l.send("{{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"session/new\",\"params\":{{\"cwd\":\"{s}/p\",\"mcpServers\":[]}}}}", .{l.base});
        return l.x.sessions.open.items[l.x.sessions.open.items.len - 1];
    }
    /// The last line written, parsed.
    fn last(l: *Live, a: std.mem.Allocator) !std.json.ObjectMap {
        const all = std.mem.trimEnd(u8, l.out.written(), "\n");
        const at = if (std.mem.lastIndexOfScalar(u8, all, '\n')) |i| i + 1 else 0;
        return (try std.json.parseFromSliceLeaky(std.json.Value, a, all[at..], .{})).object;
    }
};

test "M3c R9 (I1): new, set_mode and set_config_option each check the credentials once" {
    var l: Live = undefined;
    try l.init();
    defer l.deinit();
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try l.open();
    try T.expectEqual(@as(u32, 1), l.x.sessions.sweeps);
    try l.send("{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/set_config_option\",\"params\":{{\"sessionId\":\"{s}\",\"configId\":\"model\",\"value\":\"fake/n\"}}}}", .{s.id()});
    try T.expectEqual(@as(u32, 2), l.x.sessions.sweeps);
    const got = (try l.last(a)).get("result").?.object.get("configOptions").?.array.items[1].object;
    try T.expectEqualStrings("fake/n", got.get("currentValue").?.string);
    try T.expectEqualStrings("fake/n", got.get("options").?.array.items[0].object.get("value").?.string);
    try l.send("{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"session/set_mode\",\"params\":{{\"sessionId\":\"{s}\",\"modeId\":\"auto\"}}}}", .{s.id()});
    try T.expectEqual(@as(u32, 3), l.x.sessions.sweeps);
    try l.send("{{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"session/set_config_option\",\"params\":{{\"sessionId\":\"{s}\",\"configId\":\"mode\",\"value\":\"ask\"}}}}", .{s.id()});
    try T.expectEqual(@as(u32, 4), l.x.sessions.sweeps);
    // Refused before any sweep.
    try l.send("{{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"session/set_config_option\",\"params\":{{\"sessionId\":\"{s}\",\"configId\":\"color\",\"value\":\"red\"}}}}", .{s.id()});
    try l.send("{{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"session/set_config_option\",\"params\":{{\"sessionId\":\"{s}\",\"configId\":\"mode\",\"value\":\"yolo\"}}}}", .{s.id()});
    try T.expectEqual(@as(u32, 4), l.x.sessions.sweeps);
    try T.expectEqual(jsonrpc.invalid_params, code(try l.last(a)));
}

test "M3c R9 (M2): a model chosen while a prompt waits runs that prompt" {
    var l: Live = undefined;
    try l.init();
    defer l.deinit();
    const s = try l.open();
    const job = try Job.create(T.allocator, s, "9", &.{.{ .text = "hi" }});
    try l.x.line.push(job);
    s.state = .waiting;
    try s.setModel("fake/n");
    const got = l.x.next().?;
    defer got.destroy(T.allocator);
    try T.expect(got == job);
    try T.expectEqualStrings("fake/n", got.model);
    try T.expectEqual(sessions.State.running, s.state);
    try T.expect(l.x.next() == null);
    s.state = .idle;
    l.x.current = null;
}

test "M3c R13 (M4): an editor reply that cannot be copied ends its request at once" {
    var p: server.Pending = .init(T.allocator, T.io);
    const t = p.open("s").?;
    try T.expectError(error.OutOfMemory, deliver(&p, T.failing_allocator, t.id, .{ .integer = 1 }));
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    try T.expect(p.wait(t, arena.allocator()) == .cancelled);
}

/// Counts, for the test below, whether `Server.mutex` was free during each sweep.
const SweepProbe = struct {
    var free: u32 = 0;
    var held: u32 = 0;

    fn check(x: *sessions.Sessions) void {
        const srv: *Server = @fieldParentPtr("sessions", x);
        if (srv.mutex.tryLock()) {
            srv.mutex.unlock(srv.io);
            free += 1;
        } else held += 1;
    }
};

test "M3c R9: the credential sweep runs without the server mutex in new, load, set_mode and set_config_option" {
    var l: Live = undefined;
    try l.init();
    defer l.deinit();
    SweepProbe.free = 0;
    SweepProbe.held = 0;
    l.x.sessions.on_sweep = SweepProbe.check;
    const s = try l.open();
    try l.send("{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/load\",\"params\":{{\"sessionId\":\"{s}\",\"cwd\":\"{s}/p\",\"mcpServers\":[]}}}}", .{ s.id(), l.base });
    try l.send("{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"session/set_mode\",\"params\":{{\"sessionId\":\"{s}\",\"modeId\":\"auto\"}}}}", .{s.id()});
    try l.send("{{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"session/set_config_option\",\"params\":{{\"sessionId\":\"{s}\",\"configId\":\"model\",\"value\":\"fake/n\"}}}}", .{s.id()});
    try l.send("{{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"session/set_config_option\",\"params\":{{\"sessionId\":\"{s}\",\"configId\":\"mode\",\"value\":\"ask\"}}}}", .{s.id()});
    try T.expectEqual(@as(u32, 5), l.x.sessions.sweeps);
    try T.expectEqual(@as(u32, 0), SweepProbe.held);
    try T.expectEqual(@as(u32, 5), SweepProbe.free);
    // The last one still answered with a result.
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    try T.expect((try l.last(arena.allocator())).get("result") != null);
}

/// Waits until `s`'s prompt has left the line and its turn runs.
fn waitRunning(l: *Live, s: *sessions.AcpSession) !void {
    for (0..1000) |_| {
        {
            l.x.mutex.lockUncancelable(T.io);
            defer l.x.mutex.unlock(T.io);
            if (s.state == .running) return;
        }
        try T.io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.Timeout;
}

/// The `stopReason` of the reply to request `id` in `written`; null without one.
fn stopOf(a: std.mem.Allocator, written: []const u8, id: i64) !?[]const u8 {
    var lines = std.mem.splitScalar(u8, written, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const m = (try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{})).object;
        if (m.get("method") != null) continue;
        const got = m.get("id") orelse continue;
        if (got != .integer or got.integer != id) continue;
        const result = m.get("result") orelse return null;
        return result.object.get("stopReason").?.string;
    }
    return null;
}

test "C1 R29: a blocked prompt and a prompt cancelled while servers start each advance acp_turn in the meta" {
    var l: Live = undefined;
    try l.initWith("{\"model\":\"fake/m\",\"hooks\":{\"UserPromptSubmit\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"exit 2\"}]}]}}", T.allocator);
    defer l.deinit();
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try l.open();
    // A UserPromptSubmit hook blocks it: no message reaches the history.
    const blocked = try Job.create(T.allocator, s, "9", &.{.{ .text = "hi" }});
    defer blocked.destroy(T.allocator);
    try T.expectEqual(wire.StopReason.refusal, (try l.x.turn(blocked)).stop);
    try T.expectEqual(@as(u64, 1), (try runtime.conversation.readMeta(a, T.io, s.conv.sess)).?.acp_turn);
    // Cancelled while the servers start: a fresh session, whose tool set is not fixed yet
    // (`conv.mcp == null`), so `prepareToolsFor` reaches `Manager.waitStarting`, which sees the
    // flag and gives `error.Cancelled` before anything is sent. (On `s` the set is fixed after
    // its first turn and `prepareToolsFor` returns at once, never looking at the flag.)
    const s2 = try l.open();
    try T.expect(s2.conv.mcp == null);
    s2.cancel.store(true, .release);
    const cancelled = try Job.create(T.allocator, s2, "10", &.{.{ .text = "hi" }});
    defer cancelled.destroy(T.allocator);
    try T.expectEqual(wire.StopReason.cancelled, (try l.x.turn(cancelled)).stop);
    try T.expectEqual(@as(u64, 1), (try runtime.conversation.readMeta(a, T.io, s2.conv.sess)).?.acp_turn);
    try T.expectEqual(@as(u64, 1), s2.conv.recorded_acp_turn);
    // No user message: the turn ended in `prepare`, before `runTurn`.
    try T.expectEqual(@as(u32, 0), sessions.userTurns(s2.conv.history.items));
    // The first session's number is its own.
    try T.expectEqual(@as(u64, 1), (try runtime.conversation.readMeta(a, T.io, s.conv.sess)).?.acp_turn);
}

test "C1 R31: a cancel of the drain task answers the running prompt and those in line cancelled, and the drain stops" {
    const gpa = std.heap.smp_allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const fake = try std.Io.Dir.cwd().realPathFileAlloc(T.io, @import("mcp_test_options").fake_mcp_path, a);
    // A user MCP server that never answers: each turn waits for it in `prepare`, where a
    // cancel of the task is `error.Canceled`.
    var l: Live = undefined;
    try l.initWith(try std.fmt.allocPrint(a, "{{\"model\":\"fake/m\",\"mcp\":{{\"slow\":{{\"type\":\"local\",\"command\":[{f},\"BASE/mute.json\"],\"timeout_ms\":20000}}}}}}", .{std.json.fmt(fake, .{})}), gpa);
    defer l.deinit();
    try l.tmp.dir.writeFile(T.io, .{ .sub_path = "mute.json", .data = "{\"mute\":true}" });
    const s1 = try l.open();
    const s2 = try l.open();
    const s3 = try l.open();
    const start = std.Io.Timestamp.now(T.io, .awake).toMilliseconds();
    for ([_]*sessions.AcpSession{ s1, s2, s3 }, [_]i64{ 11, 12, 13 }) |s, id|
        try l.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"session/prompt\",\"params\":{{\"sessionId\":\"{s}\",\"prompt\":[{{\"type\":\"text\",\"text\":\"hi\"}}]}}}}", .{ id, s.id() });
    try waitRunning(&l, s1);
    // The reader is this test: nobody else touches `drain`.
    if (l.x.drain) |*f| f.cancel(T.io);
    l.x.drain = null;
    // Long before the server's 20 s start limit: nothing waited for it after the cancel.
    try T.expect(std.Io.Timestamp.now(T.io, .awake).toMilliseconds() - start < 10_000);
    for ([_]i64{ 11, 12, 13 }) |id| {
        errdefer std.debug.print("reply {d}\n{s}\n", .{ id, l.out.written() });
        try T.expectEqualStrings("cancelled", (try stopOf(a, l.out.written(), id)) orelse "no stop reply");
    }
    try T.expect(!l.x.active);
    try T.expect(l.x.line.pop() == null);
    for ([_]*sessions.AcpSession{ s1, s2, s3 }) |s| try T.expectEqual(sessions.State.idle, s.state);
    // The prompts in line never ran a turn: the cancel stayed pending and the loop stopped.
    try T.expectEqual(@as(u32, 0), s2.turn_no);
    try T.expectEqual(@as(u32, 0), s3.turn_no);
}

test "ML R14: set_config_option takes vertex/<m> and stores google-cloud/<m>" {
    var l: Live = undefined;
    try l.initWith("{\"model\":\"fake/m\",\"provider\":{\"google-cloud\":{\"models\":[\"m\"]}}}", T.allocator);
    defer l.deinit();
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try l.open();
    try l.send("{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/set_config_option\",\"params\":{{\"sessionId\":\"{s}\",\"configId\":\"model\",\"value\":\"vertex/m\"}}}}", .{s.id()});
    const got = (try l.last(a)).get("result").?.object.get("configOptions").?.array.items[1].object;
    try T.expectEqualStrings("google-cloud/m", got.get("currentValue").?.string);
    try T.expectEqualStrings("google-cloud/m", s.model);
}
