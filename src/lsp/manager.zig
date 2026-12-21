//! The language servers of one runtime (M4a R9–R11, R16–R25): at most 4 clients, one per
//! (server, root); whether the project is trusted; the wait after a write and the text it
//! gives; the warnings for the front ends; shutdown.
//!
//! `mutex` guards the places, the broken names, the events and the trust state, and is held
//! only for that bookkeeping: never across a spawn, a send, a wait or a shutdown.
const std = @import("std");
const Io = std.Io;
const shared = @import("../shared/shared.zig");
const config = @import("../config/config.zig");
const servers = @import("servers.zig");
const client_mod = @import("client.zig");
const report = @import("report.zig");
const docs = @import("docs.zig");

const Client = client_mod.Client;

/// R16: servers alive per runtime.
pub const max_servers = 4;
/// R19: lines waiting for a front end.
pub const max_events = 64;
/// R21: from the call to the end of the wait.
pub const deadline_ms: i64 = 3_000;
/// R22: quiet after the last fresh push.
pub const quiet_ms: i64 = 150;
const poll_ms = 10;
/// R20: how long a retired place waits, from the start of its shutdown, for the calls that
/// use it to let go; then it frees and its client is left to them (an orphan).
pub const release_wait_ms: i64 = 1_500;
/// Clients whose place freed while calls still held them; the last call to let go destroys
/// one. Past this many, a client is left to its calls for good.
pub const max_orphans = 2 * max_servers;
/// The built-ins and every user server (`config.lsp_rules.max_servers`).
const max_listed = servers.builtins.len + config.lsp_rules.max_servers;

pub const File = struct { abs: []const u8, text: []const u8 };

/// What a tool wrote (R21): `lsp`'s own copy of `tools.Written`, which `runtime` converts.
pub const Written = struct {
    /// `Context.root`: the project, or a worktree child's worktree.
    root: []const u8,
    files: []const File,
    /// Deleted files, and moved files' old paths.
    gone: []const []const u8 = &.{},
    /// The turn's cancel flag (R25).
    cancel: *const std.atomic.Value(bool),
    /// From `apply_patch`: a heading per file (R24).
    patch: bool = false,
};

pub const Options = struct {
    deadline_ms: i64 = deadline_ms,
    init_timeout_ms: i64 = client_mod.init_timeout_ms,
};

const Slot = struct {
    /// Null while `Call.use` starts it (`started`), without the manager's lock.
    client: ?*Client,
    id: u32,
    /// An index into `Manager.listed`.
    server: usize,
    root: []u8,
    /// Calls of `afterWrite` that use it now: it is in a wait (R16).
    refs: u32 = 0,
    /// `Manager.tick` when a call last took it.
    used: u64 = 0,
    /// Being shut down; still counted until that ends (R16, R27).
    retired: bool = false,
    /// Its shutdown runs on `chores`.
    on_task: bool = false,
};

/// A place a call uses, with its reference.
const Use = struct { id: u32, client: *Client };

/// A client whose place freed while `refs` calls still held it (`retire`, `shutdown`).
const Orphan = struct { id: u32, client: *Client, refs: u32 };

pub const Manager = struct {
    gpa: std.mem.Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    listed: []const servers.Listed,
    opts: Options,
    mutex: Io.Mutex = .init,
    trusted: bool,
    slots: [max_servers]?Slot = @splat(null),
    orphans: [max_orphans]?Orphan = @splat(null),
    /// R17: servers (indexes into `listed`) that broke; none of these names starts again.
    broken: std.bit_set.StaticBitSet(max_listed) = .empty,
    events: std.ArrayList([]u8) = .empty,
    warned_untrusted: bool = false,
    tick: u64 = 0,
    next_id: u32 = 0,
    /// Numbers every push of every client (R24's "most recently pushed").
    seq: std.atomic.Value(u64) = .init(0),
    /// The shutdowns of retired places.
    chores: Io.Group = .init,
    closed: bool = false,
    /// C1 R33: a client was left to calls that may still `letGo` through this manager
    /// (`leaked`).
    leaks: std.atomic.Value(bool) = .init(false),

    /// `listed`: what `servers.detect` gave, alive as long as the manager. `trusted`: the
    /// stored answer (R9).
    pub fn init(gpa: std.mem.Allocator, io: Io, env: *const std.process.Environ.Map, listed: []const servers.Listed, trusted: bool, opts: Options) Manager {
        std.debug.assert(listed.len <= max_listed);
        return .{ .gpa = gpa, .io = io, .env = env, .listed = listed, .trusted = trusted, .opts = opts };
    }

    /// Ends every server (R20), if `shutdown` has not, and frees the events.
    pub fn deinit(m: *Manager) void {
        m.shutdown();
        for (m.events.items) |e| m.gpa.free(e);
        m.events.deinit(m.gpa);
    }

    /// R9, R11: whether this project's servers may start. On false, every server shuts down at
    /// once, without warnings.
    pub fn setTrusted(m: *Manager, yes: bool) void {
        var ending: [max_servers]?*Client = @splat(null);
        {
            m.mutex.lockUncancelable(m.io);
            defer m.mutex.unlock(m.io);
            m.trusted = yes;
            if (yes) return;
            for (&m.slots, &ending) |*s, *e| if (s.*) |*slot| {
                m.retireLocked(slot);
                e.* = m.reclaimLocked(slot);
            };
        }
        for (ending) |e| if (e) |c| c.destroy();
    }

    /// R19: the waiting lines, in order, copied into `a`; the list is then empty.
    pub fn takeEvents(m: *Manager, a: std.mem.Allocator) error{OutOfMemory}![]const []const u8 {
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        const out = try a.alloc([]const u8, m.events.items.len);
        for (m.events.items, out) |e, *o| o.* = try a.dupe(u8, e);
        for (m.events.items) |e| m.gpa.free(e);
        m.events.clearRetainingCapacity();
        return out;
    }

    /// R20: every server shut down at once, each on a task of `chores`; returns when all are
    /// done, within about `release_wait_ms`. Later calls of `afterWrite` start nothing. A second
    /// call, even one concurrent with the first, returns at once without waiting.
    pub fn shutdown(m: *Manager) void {
        const was = m.io.swapCancelProtection(.blocked);
        defer _ = m.io.swapCancelProtection(was);
        const until = nowMs(m.io) + release_wait_ms;
        {
            m.mutex.lockUncancelable(m.io);
            defer m.mutex.unlock(m.io);
            if (m.closed) return;
            for (&m.slots) |*s| if (s.*) |*slot| m.retireLocked(slot);
            // From here on `retireLocked` adds no task: `await` must not race `concurrent`.
            m.closed = true;
        }
        m.chores.await(m.io) catch {};
        // Places whose shutdown found no task (their groups were killed), and places that a
        // call was still starting (`started` ends those itself). A client is freed only once
        // no call uses it; past `until`, a client still used is left to its calls.
        var left: [max_servers]?*Client = @splat(null);
        while (true) {
            var busy = false;
            const late = nowMs(m.io) >= until;
            {
                m.mutex.lockUncancelable(m.io);
                defer m.mutex.unlock(m.io);
                for (&m.slots, &left) |*s, *l| if (s.*) |slot| {
                    if (!late and (slot.client == null or slot.refs > 0)) {
                        busy = true;
                        continue;
                    }
                    if (slot.refs == 0) l.* = slot.client else if (slot.client) |c| m.orphanLocked(slot.id, c, slot.refs);
                    m.gpa.free(slot.root);
                    s.* = null;
                };
            }
            if (!busy) break;
            m.io.sleep(.fromMilliseconds(poll_ms), .awake) catch {};
        }
        for (left) |l| if (l) |c| c.destroy();
        // C1 R33: a call still holds a client, now or from an earlier retire, and its `letGo`
        // will lock `mutex`: the manager must outlive it, so its owner ends the process instead
        // of freeing (`leaked`).
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        for (m.orphans) |o| if (o != null) m.leaks.store(true, .release);
    }

    /// R21–R25: the text to append to a tool's result after its writes; "" for none. Out of
    /// memory loses only the diagnostics; `error.Canceled` is Io cancellation (R25).
    pub fn afterWrite(m: *Manager, arena: std.mem.Allocator, w: Written) error{ OutOfMemory, Canceled }![]const u8 {
        var call: Call = .{ .m = m, .a = arena, .w = w, .deadline = nowMs(m.io) + m.opts.deadline_ms };
        defer call.release();
        return call.run() catch |e| switch (e) {
            error.Stopped => "",
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled => error.Canceled,
        };
    }

    /// R10: true when trusted; otherwise false, with one warning per runtime.
    fn allowed(m: *Manager, name: []const u8) bool {
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        if (m.trusted) return true;
        if (m.warned_untrusted) return false;
        m.warned_untrusted = true;
        var buf: [256]u8 = undefined;
        m.pushEventLocked(std.fmt.bufPrint(&buf, "language server {s} not started: this project is not trusted; answer the trust question in cx (/hooks), or pass --trust-project to cx ask", .{name}) catch return false);
        return false;
    }

    /// R19: a line for the front ends; the 65th waiting line is dropped.
    fn pushEventLocked(m: *Manager, line: []const u8) void {
        if (m.events.items.len >= max_events) return;
        const copy = m.gpa.dupe(u8, line) catch return;
        m.events.append(m.gpa, copy) catch m.gpa.free(copy);
    }

    fn sink(m: *Manager) client_mod.Sink {
        return .{ .ctx = m, .broken = onBroken };
    }

    /// R17: the server's name is broken for this runtime, its warning waits for the front ends,
    /// and its place frees once its shutdown ends.
    fn onBroken(ctx: *anyopaque, id: u32, line: []const u8) void {
        const m: *Manager = @ptrCast(@alignCast(ctx));
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        if (m.slotById(id)) |slot| {
            m.broken.set(slot.server);
            m.retireLocked(slot);
        }
        m.pushEventLocked(line);
    }

    /// Starts `slot`'s shutdown on `chores`. The place stays taken until it ends, so that at
    /// most 4 groups are ever alive (R16, R27).
    fn retireLocked(m: *Manager, slot: *Slot) void {
        slot.retired = true;
        if (slot.on_task) return;
        const c = slot.client orelse return; // `started` retires it once it is spawned
        if (!m.closed) {
            slot.on_task = true;
            m.chores.concurrent(m.io, retire, .{ m, slot.id, c }) catch {
                slot.on_task = false;
            };
            if (slot.on_task) return;
        }
        // No task to run it on: its group ends now, quietly, and `reclaimLocked` (or
        // `shutdown`) frees it once no call uses it.
        c.kill();
    }

    /// A retired place with no task of its own and no call using it, freed; its client is
    /// returned for the caller to destroy once it has let go of `mutex`. Never called on a
    /// client's own task (`onBroken`): its `destroy` would wait for that task.
    fn reclaimLocked(m: *Manager, slot: *Slot) ?*Client {
        if (m.closed or !slot.retired or slot.on_task or slot.refs > 0) return null;
        const c = slot.client orelse return null;
        m.freeSlotLocked(slot.id);
        return c;
    }

    /// A retired place's shutdown (R20); once no call uses it, the place frees and its client
    /// with it. A call that still holds it after `release_wait_ms` (a send stuck on a pipe
    /// that an escaped process holds open, or a wait for another server) gets the client left
    /// to it as an orphan, which the last call to let go destroys: the place frees all the
    /// same, so neither eviction nor `shutdown` waits on it.
    fn retire(m: *Manager, id: u32, c: *Client) void {
        const was = m.io.swapCancelProtection(.blocked);
        defer _ = m.io.swapCancelProtection(was);
        const until = nowMs(m.io) + release_wait_ms;
        c.shutdown();
        while (true) {
            m.mutex.lockUncancelable(m.io);
            const refs = if (m.slotById(id)) |slot| slot.refs else 0;
            const free = refs == 0 or nowMs(m.io) >= until;
            if (free) {
                if (refs > 0) m.orphanLocked(id, c, refs);
                m.freeSlotLocked(id);
            }
            m.mutex.unlock(m.io);
            if (free) {
                if (refs == 0) c.destroy();
                return;
            }
            m.io.sleep(.fromMilliseconds(poll_ms), .awake) catch {};
        }
    }

    /// Keeps `c` for the calls that still hold it; with no room, it is left to them for good,
    /// and the manager counts as leaked (C1 R33).
    fn orphanLocked(m: *Manager, id: u32, c: *Client, refs: u32) void {
        for (&m.orphans) |*o| if (o.* == null) {
            o.* = .{ .id = id, .client = c, .refs = refs };
            return;
        };
        m.leaks.store(true, .release);
    }

    /// One call lets go of place `id`: a retired place with no task frees with its last call,
    /// and an orphan is destroyed by its last call. A client is destroyed here, without
    /// `mutex`; one that `Client.shutdown` left to a stuck send stays leaked (`destroy`).
    pub fn letGo(m: *Manager, id: u32) void {
        const ending: ?*Client = ending: {
            m.mutex.lockUncancelable(m.io);
            defer m.mutex.unlock(m.io);
            if (m.slotById(id)) |slot| {
                slot.refs -= 1;
                break :ending m.reclaimLocked(slot);
            }
            for (&m.orphans) |*o| if (o.*) |*orphan| if (orphan.id == id) {
                orphan.refs -= 1;
                if (orphan.refs > 0) break :ending null;
                const c = orphan.client;
                o.* = null;
                break :ending c;
            };
            break :ending null;
        };
        if (ending) |c| c.destroy();
    }

    /// C1 R33: true when `shutdown` left a client to the calls that hold it, or a client was
    /// left to its calls with no orphan place. A call may then still `letGo`, which locks
    /// `mutex`: the owner ends the process instead of calling `deinit`, as for MCP's leak.
    pub fn leaked(m: *const Manager) bool {
        return m.leaks.load(.acquire);
    }

    fn slotById(m: *Manager, id: u32) ?*Slot {
        for (&m.slots) |*s| if (s.*) |*slot| if (slot.id == id) return slot;
        return null;
    }

    /// R16: with no free place, the place that no call uses and that was taken least recently
    /// is retired. `.coming` while a place is being freed; `.none` when all 4 are in waits. A
    /// place it frees at once leaves its client in `ending`, for the caller to destroy.
    fn makeRoomLocked(m: *Manager, ending: *?*Client) Room {
        var pick: ?*Slot = null;
        for (&m.slots) |*s| if (s.*) |*slot| {
            if (slot.retired) {
                ending.* = m.reclaimLocked(slot);
                return .coming;
            }
            if (slot.refs > 0 or slot.client == null) continue;
            if (pick == null or slot.used < pick.?.used) pick = slot;
        };
        const slot = pick orelse return .none;
        m.retireLocked(slot);
        ending.* = m.reclaimLocked(slot);
        return .coming;
    }

    /// The spawned client for a reserved place, or why there is none: a refused spawn marks the
    /// server broken (R17); a manager closed meanwhile ends the client at once. A cancel frees
    /// the place and is returned; out of memory frees the place and loses only these
    /// diagnostics (null): the server is not marked broken and no warning waits.
    fn started(m: *Manager, id: u32, si: usize, root: []const u8) error{Canceled}!?Use {
        const l = m.listed[si];
        const c = Client.start(m.gpa, m.io, .{
            .id = id,
            .name = l.server.name,
            .argv = l.argv,
            .root = root,
            .env = m.env,
            .seq = &m.seq,
            .sink = m.sink(),
            .init_timeout_ms = m.opts.init_timeout_ms,
        }) catch |e| {
            m.mutex.lockUncancelable(m.io);
            defer m.mutex.unlock(m.io);
            m.freeSlotLocked(id);
            if (e == error.Canceled) return error.Canceled;
            if (e == error.OutOfMemory) return null;
            m.broken.set(si);
            var buf: [256]u8 = undefined;
            m.pushEventLocked(std.fmt.bufPrint(&buf, "language server {s} could not start: it could not be run ({t}); edits go on without its diagnostics until cx restarts", .{ l.server.name, e }) catch "language server could not start");
            return null;
        };
        m.mutex.lockUncancelable(m.io);
        // `shutdown` may have taken the place meanwhile.
        if (!m.closed) if (m.slotById(id)) |slot| {
            slot.client = c;
            if (slot.retired) {
                // Don't trust came while it started: this call lets it go.
                slot.refs -= 1;
                m.retireLocked(slot);
                const ending = m.reclaimLocked(slot);
                m.mutex.unlock(m.io);
                if (ending) |e| e.destroy();
                return null;
            }
            m.mutex.unlock(m.io);
            return .{ .id = id, .client = c };
        };
        m.freeSlotLocked(id);
        m.mutex.unlock(m.io);
        c.destroy();
        return null;
    }

    fn freeSlotLocked(m: *Manager, id: u32) void {
        for (&m.slots) |*s| if (s.*) |slot| if (slot.id == id) {
            m.gpa.free(slot.root);
            s.* = null;
            return;
        };
    }
};

const Room = enum { free, coming, none };

/// One call of `afterWrite`.
const Call = struct {
    m: *Manager,
    a: std.mem.Allocator,
    w: Written,
    deadline: i64,
    uses: std.ArrayList(Use) = .empty,
    given: std.ArrayList(Given) = .empty,

    const Given = struct { file: usize, use: usize, sent: docs.Sent };
    const Error = error{ OutOfMemory, Canceled, Stopped };

    fn run(c: *Call) Error![]const u8 {
        const m = c.m;
        if (c.w.gone.len > 0) try c.closeGone();
        for (c.w.files, 0..) |f, i| {
            try c.check();
            // R12: nothing outside `Context.root`.
            if (!shared.paths.below(f.abs, c.w.root)) continue;
            const si = servers.serverFor(m.listed, f.abs) orelse continue;
            const server = m.listed[si].server;
            if (!m.allowed(server.name)) continue;
            const root = try servers.rootFor(c.a, m.io, server, f.abs, c.w.root);
            const u = (try c.use(si, root)) orelse continue;
            const client = c.uses.items[u].client;
            if (!try c.waitReady(client)) continue;
            // A send whose deadline has passed would have the client's watch end the server.
            if (nowMs(m.io) >= c.deadline) continue;
            const language = servers.languageId(server.builtin, std.fs.path.extension(f.abs));
            const sent = (try client.give(c.a, f.abs, f.text, language, c.deadline)) orelse continue;
            try c.given.append(c.a, .{ .file = i, .use = u, .sent = sent });
        }
        if (c.given.items.len == 0) return "";
        try c.waitFresh();
        return c.format();
    }

    /// R15: a gone path is closed, and its errors dropped, in every server alive.
    fn closeGone(c: *Call) Error!void {
        const m = c.m;
        {
            m.mutex.lockUncancelable(m.io);
            defer m.mutex.unlock(m.io);
            try c.uses.ensureUnusedCapacity(c.a, max_servers);
            for (&m.slots) |*s| if (s.*) |*slot| if (slot.client) |client| {
                if (slot.retired) continue;
                slot.refs += 1;
                c.uses.appendAssumeCapacity(.{ .id = slot.id, .client = client });
            };
        }
        for (c.w.gone) |path| for (c.uses.items) |u| {
            // As in `run`: no send with a deadline that has passed.
            if (nowMs(m.io) >= c.deadline) return;
            try u.client.close(c.a, path, c.deadline);
        };
    }

    /// The index in `uses` of the client for (server, root), found or started (R12, R16).
    /// Null when the server broke, the manager closed, or no place frees in time.
    fn use(c: *Call, si: usize, root: []const u8) Error!?usize {
        const m = c.m;
        while (true) {
            var reserved: ?u32 = null;
            var ending: ?*Client = null;
            defer if (ending) |e| e.destroy();
            {
                m.mutex.lockUncancelable(m.io);
                defer m.mutex.unlock(m.io);
                if (m.closed or m.broken.isSet(si)) return null;
                m.tick += 1;
                for (&m.slots) |*s| if (s.*) |*slot| {
                    if (slot.retired or slot.server != si or !std.mem.eql(u8, slot.root, root)) continue;
                    const client = slot.client orelse return null; // another call is starting it
                    for (c.uses.items, 0..) |u, i| if (u.id == slot.id) return i;
                    try c.uses.ensureUnusedCapacity(c.a, 1);
                    slot.refs += 1;
                    slot.used = m.tick;
                    c.uses.appendAssumeCapacity(.{ .id = slot.id, .client = client });
                    return c.uses.items.len - 1;
                };
                const room: Room = for (m.slots) |s| {
                    if (s == null) break .free;
                } else m.makeRoomLocked(&ending);
                switch (room) {
                    .none => return null,
                    .coming => {},
                    .free => {
                        try c.uses.ensureUnusedCapacity(c.a, 1);
                        const own = try m.gpa.dupe(u8, root);
                        for (&m.slots) |*s| if (s.* == null) {
                            s.* = .{ .client = null, .id = m.next_id, .server = si, .root = own, .refs = 1, .used = m.tick };
                            break;
                        };
                        reserved = m.next_id;
                        m.next_id += 1;
                    },
                }
            }
            if (reserved) |id| {
                const u = (try m.started(id, si, root)) orelse return null;
                c.uses.appendAssumeCapacity(u);
                return c.uses.items.len - 1;
            }
            // R16: a place frees when an evicted server's shutdown ends.
            if (nowMs(m.io) >= c.deadline) return null;
            try c.pause();
        }
    }

    /// R21: waits until `client` is ready, it broke, or the deadline passed.
    fn waitReady(c: *Call, client: *Client) Error!bool {
        while (true) {
            switch (client.stateNow()) {
                .ready => return true,
                .broken, .stopped => return false,
                .starting => {},
            }
            if (nowMs(c.m.io) >= c.deadline) return false;
            try c.pause();
        }
    }

    /// R22: until every given file has a fresh push and then 150 ms pass without a push from
    /// their servers, or the deadline. A server that broke or stopped sends no more.
    fn waitFresh(c: *Call) Error!void {
        const io = c.m.io;
        while (nowMs(io) < c.deadline) {
            var all = true;
            var last: i64 = 0;
            for (c.given.items) |g| {
                const client = c.uses.items[g.use].client;
                last = @max(last, client.lastPushMs());
                if (client.stateNow() != .ready) continue;
                if (!client.fresh(c.w.files[g.file].abs, g.sent)) all = false;
            }
            if (all and nowMs(io) - last >= quiet_ms) return;
            try c.pause();
        }
    }

    /// R23, R24: the blocks of the given files with a fresh push, then the other files of the
    /// servers used. "" when no given file has a fresh push.
    fn format(c: *Call) error{OutOfMemory}![]const u8 {
        var written: std.ArrayList(report.Shown) = .empty;
        var any = false;
        for (c.given.items) |g| {
            const client = c.uses.items[g.use].client;
            const path = c.w.files[g.file].abs;
            if (!client.fresh(path, g.sent)) continue;
            any = true;
            if (try client.copyOf(c.a, c.w.root, path)) |s| try written.append(c.a, s);
        }
        if (!any) return "";
        const skip = try c.a.alloc([]const u8, c.w.files.len);
        for (c.w.files, skip) |f, *s| s.* = f.abs;
        var found: std.ArrayList(docs.Found) = .empty;
        const counted = try c.a.alloc(bool, c.uses.items.len);
        @memset(counted, false);
        for (c.given.items) |g| {
            if (counted[g.use]) continue;
            counted[g.use] = true;
            try found.appendSlice(c.a, try c.uses.items[g.use].client.others(c.a, c.w.root, skip, report.max_others));
        }
        std.mem.sort(docs.Found, found.items, {}, newer);
        const others = try c.a.alloc(report.Shown, @min(found.items.len, report.max_others));
        for (others, found.items[0..others.len]) |*o, f| o.* = f.shown;
        return report.text(c.a, written.items, others, c.w.patch);
    }

    fn newer(_: void, x: docs.Found, y: docs.Found) bool {
        return x.seq > y.seq;
    }

    /// R25: the turn's cancel flag, at every step of a wait.
    fn check(c: *Call) error{Stopped}!void {
        if (c.w.cancel.load(.acquire)) return error.Stopped;
    }

    /// 10 ms, a cancel point (R25).
    fn pause(c: *Call) Error!void {
        try c.check();
        try c.m.io.sleep(.fromMilliseconds(poll_ms), .awake);
        try c.check();
    }

    /// Lets go of every place used (`Manager.letGo`).
    fn release(c: *Call) void {
        for (c.uses.items) |u| c.m.letGo(u.id);
    }
};

fn nowMs(io: Io) i64 {
    return Io.Timestamp.now(io, .awake).toMilliseconds();
}

test "M4a R19: the 65th waiting line is dropped; taking empties the list" {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    var m = Manager.init(std.testing.allocator, std.testing.io, &env, &.{}, true, .{});
    defer m.deinit();
    var buf: [16]u8 = undefined;
    for (0..max_events + 1) |i| m.pushEventLocked(try std.fmt.bufPrint(&buf, "line {d}", .{i}));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const got = try m.takeEvents(arena.allocator());
    try std.testing.expectEqual(@as(usize, max_events), got.len);
    try std.testing.expectEqualStrings("line 63", got[63]);
    try std.testing.expectEqual(@as(usize, 0), (try m.takeEvents(arena.allocator())).len);
}
