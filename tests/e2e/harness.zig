//! Drives the built `cx` binary (env `CX_BIN`) in a throwaway project against the fake
//! provider. Std-only: the e2e module does not import cx sources.
//!
//! Hermetic: the child env is built from scratch (only `PATH` is copied), `HOME` and
//! `CX_HOME` point into the temp dir, `CX_NO_KEYCHAIN=1`, and the model is `fake/m`
//! (`providers.zig` uses real providers, with a `baseURL` on 127.0.0.1), so no run touches
//! the real Keychain, `~/.cx`, gcloud, or the internet. `initLive` (the
//! opt-in smoke tests only) also copies `HOME` and provider credentials; see its doc. Every child runs
//! under a watchdog that SIGKILLs it after `default_timeout_ms`.
const std = @import("std");

pub const Result = struct { code: u8, stdout: []u8, stderr: []u8, ms: i64 };

/// The longest any one cx run may take before the watchdog kills it.
pub const default_timeout_ms: i64 = 60_000;

const copied_env = [_][]const u8{"PATH"};
const copied_env_live = [_][]const u8{ "PATH", "HOME", "ANTHROPIC_API_KEY", "OPENAI_API_KEY", "GOOGLE_API_KEY", "SMOKE_API_KEY", "GOOGLE_CLOUD_PROJECT", "GOOGLE_CLOUD_LOCATION", "CLOUDSDK_CONFIG" };

/// Kills `pid` with SIGKILL unless `done` is set first, after a SIGTERM `grace_ms` earlier
/// when that is not 0. Runs on its own thread.
const Watchdog = struct {
    pid: std.posix.pid_t,
    timeout_ms: i64,
    grace_ms: i64,
    done: std.atomic.Value(bool) = .init(false),
    fired: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,

    fn start(w: *Watchdog) !void {
        w.thread = try std.Thread.spawn(.{}, loop, .{w});
    }

    fn loop(w: *Watchdog) void {
        const io = std.testing.io;
        const t0 = std.Io.Timestamp.now(io, .awake).toMilliseconds();
        while (!w.done.load(.acquire)) {
            const waited = std.Io.Timestamp.now(io, .awake).toMilliseconds() - t0;
            if (waited >= w.timeout_ms + w.grace_ms) {
                w.fired.store(true, .release);
                std.posix.kill(w.pid, .KILL) catch {};
                return;
            }
            // Once only: cx exits at once on a second signal.
            if (waited >= w.timeout_ms and !w.fired.load(.monotonic)) {
                w.fired.store(true, .release);
                std.posix.kill(w.pid, .TERM) catch {};
            }
            io.sleep(.fromMilliseconds(20), .awake) catch return;
        }
    }

    fn stop(w: *Watchdog) void {
        w.done.store(true, .release);
        if (w.thread) |t| t.join();
        w.thread = null;
    }
};

/// Waits for `child` for at most `timeout_ms`; past that it is SIGKILLed and
/// `error.ChildTimedOut` is returned.
pub fn waitBounded(child: *std.process.Child, timeout_ms: i64) !std.process.Child.Term {
    return waitGraceful(child, timeout_ms, 0) catch |e| {
        if (e == error.ChildTimedOut) reportTimeout(timeout_ms);
        return e;
    };
}

fn reportTimeout(timeout_ms: i64) void {
    std.debug.print("e2e: child did not exit within {d} ms; stopped\n", .{timeout_ms});
}

/// `waitBounded` without its message, and past `timeout_ms` the child gets a SIGTERM and `grace_ms` more to
/// exit before the SIGKILL. `error.ChildTimedOut` either way.
pub fn waitGraceful(child: *std.process.Child, timeout_ms: i64, grace_ms: i64) !std.process.Child.Term {
    var w: Watchdog = .{ .pid = child.id.?, .timeout_ms = timeout_ms, .grace_ms = grace_ms };
    try w.start();
    const term = child.wait(std.testing.io);
    w.stop();
    if (w.fired.load(.acquire)) return error.ChildTimedOut;
    return term;
}

/// Sends SIGTERM to `child` (if it is still running) and waits at most `timeout_ms`;
/// the watchdog SIGKILLs it past that. For defers: never blocks unboundedly.
pub fn stopBounded(child: *std.process.Child, timeout_ms: i64) void {
    const pid = child.id orelse return;
    std.posix.kill(pid, .TERM) catch {};
    _ = waitBounded(child, timeout_ms) catch {};
}

/// Waits up to `timeout_ms` for process group `pgid` to have no members left
/// (`kill(-pgid, 0)` fails with ProcessNotFound). Returns whether it is gone.
pub fn groupGoneWithin(pgid: std.posix.pid_t, timeout_ms: i64) bool {
    const io = std.testing.io;
    const t0 = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    while (true) {
        std.posix.kill(-pgid, @fromBackingInt(@intCast(0))) catch |e| switch (e) {
            error.ProcessNotFound => return true,
            else => {},
        };
        if (std.Io.Timestamp.now(io, .awake).toMilliseconds() - t0 >= timeout_ms) return false;
        io.sleep(.fromMilliseconds(20), .awake) catch return false;
    }
}

pub const Project = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    base: []const u8,
    repo: []const u8,
    home: []const u8,
    bin: []const u8,
    env: std.process.Environ.Map,
    seq: u32,
    /// Time `run` gives a timed-out cx to exit on SIGTERM before the SIGKILL.
    term_grace_ms: i64,

    pub fn init(script_jsonl: []const u8) !*Project {
        return initWith(script_jsonl, true, null);
    }

    /// Live providers: no CX_FAKE_*, real credentials copied from the environment.
    /// `HOME` is the real one, so gcloud and its ADC file (`~/.config/gcloud`) are found.
    /// CX_HOME is still a temp dir and CX_NO_KEYCHAIN=1, so credentials stored with
    /// `cx auth login` are not visible and the real `~/.cx` is never written.
    /// Never print `env` or child output unredacted: it can hold API keys.
    pub fn initLive(extra_config: ?[]const u8) !*Project {
        return initWith("", false, extra_config);
    }

    fn initWith(script: []const u8, fake: bool, extra_config: ?[]const u8) !*Project {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        const bin = std.testing.environ.getPosix("CX_BIN") orelse {
            std.debug.print("set CX_BIN (task test:e2e does this)\n", .{});
            return error.CxBinNotSet;
        };
        const p = try gpa.create(Project);
        errdefer gpa.destroy(p);
        p.gpa = gpa;
        p.io = io;
        p.seq = 0;
        p.term_grace_ms = 0;
        p.tmp = std.testing.tmpDir(.{});
        errdefer p.tmp.cleanup();
        p.arena = std.heap.ArenaAllocator.init(gpa);
        errdefer p.arena.deinit();
        const a = p.arena.allocator();
        try p.tmp.dir.createDirPath(io, "repo/.git");
        try p.tmp.dir.createDirPath(io, "home");
        try p.tmp.dir.writeFile(io, .{ .sub_path = "script.jsonl", .data = script });
        p.base = try p.tmp.dir.realPathFileAlloc(io, ".", a);
        p.repo = try std.fs.path.join(a, &.{ p.base, "repo" });
        p.home = try std.fs.path.join(a, &.{ p.base, "home" });
        p.bin = try a.dupe(u8, bin);
        p.env = .init(gpa);
        errdefer p.env.deinit();
        const names: []const []const u8 = if (fake) &copied_env else &copied_env_live;
        for (names) |k| if (std.testing.environ.getPosix(k)) |v| try p.env.put(k, v);
        // Fake mode: HOME is the temp dir too, so nothing can reach the real ~/.cx or
        // ~/.config/gcloud. Live mode keeps the copied HOME (temp dir if unset).
        if (fake or p.env.get("HOME") == null) try p.env.put("HOME", p.base);
        try p.env.put("CX_HOME", p.home);
        try p.env.put("CX_NO_KEYCHAIN", "1");
        if (fake) {
            try p.env.put("CX_FAKE_SCRIPT", try std.fs.path.join(a, &.{ p.base, "script.jsonl" }));
            try p.env.put("CX_FAKE_STATE", try std.fs.path.join(a, &.{ p.base, "fake.state" }));
            try p.env.put("CX_FAKE_LOG", try std.fs.path.join(a, &.{ p.base, "fake.log" }));
            try p.env.put("CX_CONFIG_CONTENT", "{\"model\":\"fake/m\"}");
        } else {
            try p.env.put("CX_CONFIG_CONTENT", extra_config orelse "{}");
        }
        return p;
    }

    pub fn deinit(p: *Project) void {
        p.env.deinit();
        p.arena.deinit();
        p.tmp.cleanup();
        p.gpa.destroy(p);
    }

    fn argvWithBin(p: *Project, args: []const []const u8) ![]const []const u8 {
        const argv = try p.arena.allocator().alloc([]const u8, args.len + 1);
        argv[0] = p.bin;
        @memcpy(argv[1..], args);
        return argv;
    }

    /// Runs cx with `args` in the repo dir. stdout/stderr go to files so no pipe juggling is needed.
    pub fn run(p: *Project, args: []const []const u8, stdin: ?[]const u8) !Result {
        return p.runArgv(try p.argvWithBin(args), stdin);
    }

    /// Runs any argv (e.g. `unshare -rn …`) with the project env and cwd.
    pub fn runRaw(p: *Project, argv: []const []const u8) !Result {
        return p.runArgv(argv, null);
    }

    /// `run` with `dir` (absolute) as the folder cx runs in.
    pub fn runIn(p: *Project, dir: []const u8, args: []const []const u8, stdin: ?[]const u8) !Result {
        return p.runArgvIn(dir, try p.argvWithBin(args), stdin);
    }

    fn runArgv(p: *Project, argv: []const []const u8, stdin: ?[]const u8) !Result {
        return p.runArgvIn(p.repo, argv, stdin);
    }

    fn runArgvIn(p: *Project, cwd: []const u8, argv: []const []const u8, stdin: ?[]const u8) !Result {
        const io = p.io;
        const a = p.arena.allocator();
        p.seq += 1;
        const out_name = try std.fmt.allocPrint(a, "out-{d}.txt", .{p.seq});
        const err_name = try std.fmt.allocPrint(a, "err-{d}.txt", .{p.seq});
        const in_name = try std.fmt.allocPrint(a, "in-{d}.txt", .{p.seq});
        const out_f = try p.tmp.dir.createFile(io, out_name, .{});
        defer out_f.close(io);
        const err_f = try p.tmp.dir.createFile(io, err_name, .{});
        defer err_f.close(io);
        var in_f: ?std.Io.File = null;
        if (stdin) |data| {
            try p.tmp.dir.writeFile(io, .{ .sub_path = in_name, .data = data });
            in_f = try p.tmp.dir.openFile(io, in_name, .{});
        }
        defer if (in_f) |f| f.close(io);
        const t0 = std.Io.Timestamp.now(io, .awake).toMilliseconds();
        var child = try std.process.spawn(io, .{
            .argv = argv,
            .cwd = .{ .path = cwd },
            .environ_map = &p.env,
            .stdin = if (in_f) |f| .{ .file = f } else .ignore,
            .stdout = .{ .file = out_f },
            .stderr = .{ .file = err_f },
        });
        errdefer child.kill(io); // does nothing once the child has been waited for
        const term = waitGraceful(&child, default_timeout_ms, p.term_grace_ms) catch |e| {
            if (e == error.ChildTimedOut) reportTimeout(default_timeout_ms);
            return e;
        };
        const ms = std.Io.Timestamp.now(io, .awake).toMilliseconds() - t0;
        const r: Result = .{
            .code = switch (term) {
                .exited => |c| c,
                else => 255,
            },
            .stdout = try p.tmp.dir.readFileAlloc(io, out_name, a, .limited(64 << 20)),
            .stderr = try p.tmp.dir.readFileAlloc(io, err_name, a, .limited(64 << 20)),
            .ms = ms,
        };
        return r;
    }

    /// Starts cx in the background (stdio ignored). The caller waits (see `waitBounded`)
    /// or kills it.
    pub fn spawn(p: *Project, args: []const []const u8) !std.process.Child {
        return std.process.spawn(p.io, .{
            .argv = try p.argvWithBin(args),
            .cwd = .{ .path = p.repo },
            .environ_map = &p.env,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
    }

    /// The single session directory: <home>/sessions/<projhash>/<id>.
    pub fn sessionDir(p: *Project) ![]u8 {
        const io = p.io;
        const a = p.arena.allocator();
        var sessions = try p.tmp.dir.openDir(io, "home/sessions", .{ .iterate = true });
        defer sessions.close(io);
        var it = sessions.iterate();
        while (try it.next(io)) |e| {
            if (e.kind != .directory) continue;
            var proj = try sessions.openDir(io, e.name, .{ .iterate = true });
            defer proj.close(io);
            var it2 = proj.iterate();
            while (try it2.next(io)) |e2| {
                if (e2.kind == .directory) return std.fs.path.join(a, &.{ p.home, "sessions", e.name, e2.name });
            }
        }
        return error.NoSession;
    }

    pub fn sessionLog(p: *Project) ![]u8 {
        const dir = try p.sessionDir();
        const path = try std.fs.path.join(p.arena.allocator(), &.{ dir, "log.jsonl" });
        return std.Io.Dir.cwd().readFileAlloc(p.io, path, p.arena.allocator(), .limited(64 << 20));
    }

    /// True when one line of the session log contains every needle.
    pub fn sessionLogHasLine(p: *Project, needles: []const []const u8) !bool {
        var lines = std.mem.splitScalar(u8, try p.sessionLog(), '\n');
        next: while (lines.next()) |l| {
            for (needles) |n| if (std.mem.indexOf(u8, l, n) == null) continue :next;
            return true;
        }
        return false;
    }

    pub fn waitForSessionLogContaining(p: *Project, needle: []const u8, timeout_ms: i64) !void {
        const t0 = std.Io.Timestamp.now(p.io, .awake).toMilliseconds();
        while (std.Io.Timestamp.now(p.io, .awake).toMilliseconds() - t0 < timeout_ms) {
            if (p.sessionLog()) |log| {
                if (std.mem.indexOf(u8, log, needle) != null) return;
            } else |_| {}
            try p.io.sleep(.fromMilliseconds(50), .awake);
        }
        return error.Timeout;
    }

    /// Polls the session log until it holds `needle` exactly `n` times, and returns that log
    /// (C1 R3). A turn's end is written after its cards are painted.
    pub fn waitForSessionLogCount(p: *Project, needle: []const u8, n: usize, timeout_ms: i64) ![]u8 {
        const t0 = std.Io.Timestamp.now(p.io, .awake).toMilliseconds();
        var last: usize = 0;
        while (std.Io.Timestamp.now(p.io, .awake).toMilliseconds() - t0 < timeout_ms) {
            if (p.sessionLog()) |log| {
                last = std.mem.count(u8, log, needle);
                if (last == n) return log;
            } else |_| {}
            try p.io.sleep(.fromMilliseconds(50), .awake);
        }
        std.debug.print("the session log has {d} times, not {d}: {s}\n", .{ last, n, needle });
        return error.Timeout;
    }

    /// Waits until `rel` (relative to the repo) exists and is not empty.
    pub fn waitForFile(p: *Project, rel: []const u8, timeout_ms: i64) !void {
        const full = try std.fs.path.join(p.arena.allocator(), &.{ "repo", rel });
        const t0 = std.Io.Timestamp.now(p.io, .awake).toMilliseconds();
        while (std.Io.Timestamp.now(p.io, .awake).toMilliseconds() - t0 < timeout_ms) {
            if (p.tmp.dir.statFile(p.io, full, .{})) |st| {
                if (st.size > 0) return;
            } else |_| {}
            try p.io.sleep(.fromMilliseconds(50), .awake);
        }
        return error.Timeout;
    }

    /// Kills the process group whose leader wrote its pid to `rel` (a shell tool run as
    /// `echo $$ > rel && …`; cx starts shell tools in their own process group), so a
    /// test that kills cx does not leave the tool's processes running.
    pub fn killGroupFromPidFile(p: *Project, rel: []const u8) void {
        const pid = p.readPidFile(rel) catch return;
        std.posix.kill(-pid, .KILL) catch {};
    }

    /// The pid a shell tool wrote with `echo $$ > rel`; it leads its own process group.
    pub fn readPidFile(p: *Project, rel: []const u8) !std.posix.pid_t {
        const text = try p.readFile(rel);
        const pid = try std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, text, " \r\n"), 10);
        if (pid <= 1) return error.BadPid;
        return pid;
    }

    pub fn fakeLog(p: *Project) ![]u8 {
        return p.tmp.dir.readFileAlloc(p.io, "fake.log", p.arena.allocator(), .limited(16 << 20));
    }

    pub fn writeFile(p: *Project, rel: []const u8, data: []const u8) !void {
        const full = try std.fs.path.join(p.arena.allocator(), &.{ "repo", rel });
        if (std.fs.path.dirname(full)) |d| try p.tmp.dir.createDirPath(p.io, d);
        try p.tmp.dir.writeFile(p.io, .{ .sub_path = full, .data = data });
    }

    pub fn readFile(p: *Project, rel: []const u8) ![]u8 {
        const full = try std.fs.path.join(p.arena.allocator(), &.{ "repo", rel });
        return p.tmp.dir.readFileAlloc(p.io, full, p.arena.allocator(), .limited(64 << 20));
    }

    pub fn fileExists(p: *Project, rel: []const u8) !bool {
        const full = try std.fs.path.join(p.arena.allocator(), &.{ "repo", rel });
        if (p.tmp.dir.statFile(p.io, full, .{})) |_| return true else |e| switch (e) {
            error.FileNotFound => return false,
            else => return e,
        }
    }
};
