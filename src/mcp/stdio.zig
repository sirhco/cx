//! A local MCP server (M3a R14, R17): one process in a process group of its own, JSON-RPC
//! messages one per line on its stdin and stdout, at most 4 MiB each, and the last 16 KiB of
//! its stderr. One task reads stdout and hands each line to the `Sink`; one keeps stderr; one
//! waits for the exit.
const std = @import("std");
const Io = std.Io;
const File = Io.File;
const posix = std.posix;
const shared = @import("../shared/shared.zig");
const config = @import("../config/config.zig");
const jsonrpc = @import("jsonrpc.zig");

pub const max_stderr_bytes = 16 * 1024;
/// R17: how long a server has to exit after its stdin is closed.
pub const exit_wait_ms = 500;

pub const Sink = struct {
    ctx: *anyopaque,
    /// One line that is not blank, at most 4 MiB. False: it is not a message cx can use, and the
    /// server fails with a protocol error.
    line: *const fn (ctx: *anyopaque, bytes: []const u8) bool,
    /// The server is gone: its output ended, or it broke the protocol. At most once, and never
    /// after `shutdown` began.
    closed: *const fn (ctx: *anyopaque, reason: []const u8) void,
};

pub const Options = struct {
    /// `argv[0]` is absolute: what `resolveCommand` found.
    argv: []const []const u8,
    cwd: []const u8,
    /// cx's environment.
    env: *const std.process.Environ.Map,
    /// R14: set as `PATH` before `extra`; null keeps cx's.
    path: ?[]const u8 = null,
    /// The entry's `env`, as written.
    extra: []const config.mcp_rules.Pair = &.{},
    /// R17: when it holds a time (awake clock, ms; 0: none), `shutdown` waits for the exit
    /// only until then instead of 500 ms. The manager sets it once for all its servers.
    deadline: ?*const std.atomic.Value(u64) = null,
};

pub const Stdio = struct {
    gpa: std.mem.Allocator,
    io: Io,
    cmd: shared.process.Command,
    stdin: File,
    stdout: File,
    stderr: File,
    sink: Sink,
    deadline: ?*const std.atomic.Value(u64),
    write_mutex: Io.Mutex = .init,
    stdin_open: bool = true,
    err_mutex: Io.Mutex = .init,
    err_buf: [max_stderr_bytes]u8 = undefined,
    err_len: usize = 0,
    term: ?std.process.Child.Term = null,
    exited: Io.Event = .unset,
    stopping: std.atomic.Value(bool) = .init(false),
    reported: std.atomic.Value(bool) = .init(false),
    done: bool = false,
    /// Set by `shutdown` when the write lock stayed held past its grace; `destroy` then frees nothing.
    leaked: bool = false,
    wait_task: ?Io.Future(void) = null,
    out_task: ?Io.Future(void) = null,
    err_task: ?Io.Future(void) = null,

    pub fn start(gpa: std.mem.Allocator, io: Io, opts: Options, sink: Sink) !*Stdio {
        var env = try opts.env.clone(gpa);
        defer env.deinit();
        if (opts.path) |p| try env.put("PATH", p);
        for (opts.extra) |e| try env.put(e.name, e.value);
        try env.put("AI_AGENT", "cx");
        const self = try gpa.create(Stdio);
        errdefer gpa.destroy(self);
        const cmd = try shared.process.Command.spawn(io, .{
            .argv = opts.argv,
            .cwd = .{ .path = opts.cwd },
            .environ_map = &env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = 0,
        });
        self.* = .{ .gpa = gpa, .io = io, .cmd = cmd, .stdin = cmd.child.stdin.?, .stdout = cmd.child.stdout.?, .stderr = cmd.child.stderr.?, .sink = sink, .deadline = opts.deadline };
        self.cmd.child.stdin = null;
        self.cmd.child.stdout = null;
        self.cmd.child.stderr = null;
        // From here on every failure ends the process and reaps it.
        errdefer self.shutdown();
        self.wait_task = try io.concurrent(waitExit, .{self});
        self.out_task = try io.concurrent(readOut, .{self});
        self.err_task = try io.concurrent(readErr, .{self});
        return self;
    }

    pub fn pid(self: *const Stdio) posix.pid_t {
        return self.cmd.pid;
    }

    /// Whether the process exited within `ms` (or before). `waitExit` leaves the process
    /// unreaped until `shutdown`, so a test cannot ask the system whether its group is gone.
    pub fn exitedWithin(self: *Stdio, ms: i64) bool {
        self.exited.waitTimeout(self.io, .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } }) catch return false;
        return true;
    }

    /// One message and its line break. A cancel in the middle of it closes stdin and fails the
    /// server, as the next message would be joined to the half one.
    pub fn send(self: *Stdio, bytes: []const u8) error{ Closed, TooLarge, Canceled }!void {
        if (bytes.len > jsonrpc.max_message_bytes) return error.TooLarge;
        // Cancelable: a write that a full pipe holds keeps the lock, and a cancelled sender
        // must not wait behind it (nothing of this message was written yet).
        self.write_mutex.lock(self.io) catch return error.Canceled;
        defer self.write_mutex.unlock(self.io);
        if (!self.stdin_open) return error.Closed;
        self.writeLine(bytes) catch |e| switch (e) {
            error.Canceled => {
                self.closeStdinLocked();
                self.fail("cx stopped in the middle of a message");
                return error.Canceled;
            },
            else => return error.Closed,
        };
    }

    fn writeLine(self: *Stdio, bytes: []const u8) File.Writer.Error!void {
        try self.stdin.writeStreamingAll(self.io, bytes);
        try self.stdin.writeStreamingAll(self.io, "\n");
    }

    fn closeStdinLocked(self: *Stdio) void {
        if (!self.stdin_open) return;
        self.stdin_open = false;
        self.stdin.close(self.io);
    }

    /// The last 16 KiB of the server's stderr, as it wrote them.
    pub fn stderrTail(self: *Stdio, a: std.mem.Allocator) error{OutOfMemory}![]u8 {
        self.err_mutex.lockUncancelable(self.io);
        defer self.err_mutex.unlock(self.io);
        return a.dupe(u8, self.err_buf[0..self.err_len]);
    }

    /// R17's first step on its own: no report from here on, and stdin closed when no write
    /// holds it (otherwise `shutdown` deals with the stuck write). Never blocks.
    pub fn closeInput(self: *Stdio) void {
        self.stopping.store(true, .release);
        if (!self.write_mutex.tryLock()) return;
        defer self.write_mutex.unlock(self.io);
        self.closeStdinLocked();
    }

    /// How long `shutdown` waits for the exit: 500 ms, or until `Options.deadline`.
    fn graceMs(self: *const Stdio) i64 {
        const d = self.deadline orelse return exit_wait_ms;
        const until = d.load(.acquire);
        if (until == 0) return exit_wait_ms;
        const now: u64 = @intCast(Io.Timestamp.now(self.io, .awake).toMilliseconds());
        return @intCast(until -| now);
    }

    /// R17: closes stdin, gives the process 500 ms (or until `Options.deadline`) to exit, then
    /// ends its group, and waits for the tasks. Not interrupted by a cancel; a second call does
    /// nothing.
    pub fn shutdown(self: *Stdio) void {
        const io = self.io;
        if (self.done) return;
        self.done = true;
        const was = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(was);
        self.stopping.store(true, .release);
        if (self.write_mutex.tryLock()) {
            defer self.write_mutex.unlock(io);
            self.closeStdinLocked();
        } else {
            // A write holds the lock and may be stuck: the server stopped reading its stdin and
            // the pipe is full. Ending the group closes the pipe's other end, so that write fails
            // (EPIPE; Zig's start code ignores SIGPIPE); the output task, which may be the writer
            // (`Client.flushOutbox`), is cancelled too. Then the lock comes free.
            self.cmd.signal(.KILL);
            if (self.out_task) |*t| t.cancel(io);
            self.out_task = null;
            // A process that left the group can keep the pipe open, and the write stuck: wait
            // for the lock only until the grace ends, then leave this Stdio to that writer.
            if (!self.lockWithin(@max(self.graceMs(), 100))) {
                self.leaked = true;
                return;
            }
            defer self.write_mutex.unlock(io);
            self.closeStdinLocked();
        }
        const grace = self.graceMs();
        if (self.wait_task != null and grace > 0) self.exited.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(grace), .clock = .awake } }) catch {};
        self.cmd.signal(.KILL);
        if (self.wait_task) |*t| t.await(io);
        // The readers end when the group's pipes close; one held open by a process that left
        // the group is cut off.
        if (self.out_task) |*t| t.cancel(io);
        if (self.err_task) |*t| t.cancel(io);
        self.cmd.reap(io);
        self.stdout.close(io);
        self.stderr.close(io);
    }

    /// Frees the Stdio, unless `shutdown` had to leave it to a stuck writer (`leaked`): then its
    /// memory, its pipes and its two remaining tasks are leaked on purpose, as the writer may
    /// still touch them; the process group was killed. Rare: only a process that left the
    /// group and kept the server's stdin open causes it.
    pub fn destroy(self: *Stdio) void {
        self.shutdown();
        if (self.leaked) return;
        self.gpa.destroy(self);
    }

    /// Takes the write lock within `ms`, polling every 10 ms. Under `shutdown`'s cancel protection.
    fn lockWithin(self: *Stdio, ms: i64) bool {
        const until = Io.Timestamp.now(self.io, .awake).toMilliseconds() + ms;
        while (!self.write_mutex.tryLock()) {
            if (Io.Timestamp.now(self.io, .awake).toMilliseconds() >= until) return false;
            self.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        return true;
    }

    fn waitExit(self: *Stdio) void {
        self.term = self.cmd.waitExit();
        self.exited.set(self.io);
    }

    /// Reports `reason` once, unless `shutdown` began. A report that checked `stopping` just
    /// before `shutdown` set it may still run while `shutdown` runs; it runs on the output task
    /// (which `shutdown` cancels and awaits) or on a sender (which the manager awaits before it
    /// calls `destroy`), so it never runs after `shutdown` returns.
    fn report(self: *Stdio, reason: []const u8) void {
        if (self.stopping.load(.acquire)) return;
        if (self.reported.swap(true, .acq_rel)) return;
        self.sink.closed(self.sink.ctx, reason);
    }

    /// The server broke the protocol: it is ended at once. The reason is reported before the
    /// kill, so that the output task, which sees the output end, cannot report the exit first.
    fn fail(self: *Stdio, reason: []const u8) void {
        self.report(reason);
        self.cmd.signal(.KILL);
    }

    fn readOut(self: *Stdio) void {
        const buf = self.gpa.alloc(u8, jsonrpc.max_message_bytes + 1) catch return self.fail("cx ran out of memory");
        defer self.gpa.free(buf);
        var r = self.stdout.readerStreaming(self.io, buf);
        while (true) {
            const got = r.interface.takeDelimiter('\n') catch |e| switch (e) {
                error.StreamTooLong => return self.fail("protocol error: a message over 4 MiB"),
                error.ReadFailed => return self.ended(),
            };
            const line = std.mem.trimEnd(u8, got orelse return self.ended(), "\r");
            if (std.mem.trim(u8, line, " \t").len == 0) continue;
            if (!self.sink.line(self.sink.ctx, line)) return self.fail("protocol error: the server sent a line that is not a JSON-RPC message");
        }
    }

    /// Its output ended: says how the process ended, when it did within 500 ms.
    fn ended(self: *Stdio) void {
        if (self.stopping.load(.acquire)) return;
        self.exited.waitTimeout(self.io, .{ .duration = .{ .raw = .fromMilliseconds(exit_wait_ms), .clock = .awake } }) catch |e| switch (e) {
            error.Canceled => return,
            error.Timeout => return self.report("the server closed its output"),
        };
        var buf: [80]u8 = undefined;
        self.report(switch (self.term.?) {
            .exited => |code| std.fmt.bufPrint(&buf, "the server exited with code {d}", .{code}) catch "the server ended",
            .signal => |sig| std.fmt.bufPrint(&buf, "the server was ended by signal {d}", .{@backingInt(sig)}) catch "the server ended",
            else => "the server ended",
        });
    }

    fn readErr(self: *Stdio) void {
        var chunk: [4096]u8 = undefined;
        while (true) {
            const n = self.stderr.readStreaming(self.io, &.{&chunk}) catch return;
            self.keepErr(chunk[0..n]);
        }
    }

    fn keepErr(self: *Stdio, bytes: []const u8) void {
        self.err_mutex.lockUncancelable(self.io);
        defer self.err_mutex.unlock(self.io);
        if (bytes.len >= max_stderr_bytes) {
            @memcpy(&self.err_buf, bytes[bytes.len - max_stderr_bytes ..]);
            self.err_len = max_stderr_bytes;
            return;
        }
        const over = (self.err_len + bytes.len) -| max_stderr_bytes;
        if (over > 0) {
            std.mem.copyForwards(u8, self.err_buf[0 .. self.err_len - over], self.err_buf[over..self.err_len]);
            self.err_len -= over;
        }
        @memcpy(self.err_buf[self.err_len..][0..bytes.len], bytes);
        self.err_len += bytes.len;
    }
};

/// R14: `name` with a `/` resolves against `dir` (when relative); a bare name is looked up in
/// `path_value`, relative entries against `dir`, as the child's own lookup would. Only a
/// regular file that may be run counts. Null: not found.
pub fn resolveCommand(a: std.mem.Allocator, io: Io, name: []const u8, dir: []const u8, path_value: ?[]const u8) error{ OutOfMemory, Canceled }!?[]const u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        const full = if (std.fs.path.isAbsolute(name)) name else try joinClean(a, dir, name);
        return if (try runnable(io, full)) full else null;
    }
    var it = std.mem.splitScalar(u8, path_value orelse return null, ':');
    while (it.next()) |entry| {
        if (entry.len == 0) continue;
        const full = if (std.fs.path.isAbsolute(entry)) try std.fs.path.join(a, &.{ entry, name }) else try joinClean(a, dir, try std.fs.path.join(a, &.{ entry, name }));
        if (try runnable(io, full)) return full;
    }
    return null;
}

/// `dir` and the relative `rel` joined, without the `.` parts of `rel` (`./run.sh`). `..` is
/// kept: the system resolves it after any link, which text cannot.
fn joinClean(a: std.mem.Allocator, dir: []const u8, rel: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, std.mem.trimEnd(u8, dir, "/"));
    var it = std.mem.tokenizeScalar(u8, rel, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        try out.append(a, '/');
        try out.appendSlice(a, part);
    }
    return out.toOwnedSlice(a);
}

fn runnable(io: Io, path: []const u8) error{Canceled}!bool {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch |e| return if (e == error.Canceled) error.Canceled else false;
    if (st.kind != .file) return false;
    Io.Dir.cwd().access(io, path, .{ .execute = true }) catch |e| return if (e == error.Canceled) error.Canceled else false;
    return true;
}

test "R14: command[0] with a / resolves against the folder; a bare name through PATH; only runnable files" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tio = std.testing.io;
    try tmp.dir.createDirPath(tio, "srv/bin");
    try tmp.dir.createDirPath(tio, "other");
    try tmp.dir.createDirPath(tio, "srv/dir-tool");
    (try tmp.dir.createFile(tio, "srv/run.sh", .{ .permissions = .executable_file })).close(tio);
    (try tmp.dir.createFile(tio, "srv/bin/tool", .{ .permissions = .executable_file })).close(tio);
    (try tmp.dir.createFile(tio, "other/tool", .{ .permissions = .executable_file })).close(tio);
    (try tmp.dir.createFile(tio, "srv/plain", .{})).close(tio);
    const base = try tmp.dir.realPathFileAlloc(tio, ".", a);
    const srv = try std.fs.path.join(a, &.{ base, "srv" });
    const bin = try std.fs.path.join(a, &.{ base, "srv/bin" });
    const other = try std.fs.path.join(a, &.{ base, "other" });
    const path_value = try std.mem.join(a, ":", &.{ "", bin, other });
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ srv, "run.sh" }), (try resolveCommand(a, tio, "./run.sh", srv, null)).?);
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ srv, "bin/tool" }), (try resolveCommand(a, tio, "bin/tool", srv, null)).?);
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ bin, "tool" }), (try resolveCommand(a, tio, "tool", "/", path_value)).?);
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ bin, "tool" }), (try resolveCommand(a, tio, "tool", srv, "bin:/usr/bin")).?);
    try std.testing.expectEqual(@as(?[]const u8, null), try resolveCommand(a, tio, "run.sh", srv, path_value));
    try std.testing.expectEqual(@as(?[]const u8, null), try resolveCommand(a, tio, "./plain", srv, null));
    try std.testing.expectEqual(@as(?[]const u8, null), try resolveCommand(a, tio, "./dir-tool", srv, null));
    try std.testing.expectEqual(@as(?[]const u8, null), try resolveCommand(a, tio, "tool", srv, null));
    try std.testing.expectEqual(@as(?[]const u8, null), try resolveCommand(a, tio, "tool", srv, "/dev/null"));
}
