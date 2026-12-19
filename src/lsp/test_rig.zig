//! What the `lsp` tests that spawn the fake language server share (M4a R28). Tests only.
const std = @import("std");
const Io = std.Io;
const posix = std.posix;
const client = @import("client.zig");
const fake_path = @import("mcp_test_options").fake_lsp_path;

pub const io = std.testing.io;
pub const gpa = std.testing.allocator;

pub fn nowMs() i64 {
    return Io.Timestamp.now(io, .awake).toMilliseconds();
}

/// The warnings a `client.Sink` got.
pub const Got = struct {
    mutex: Io.Mutex = .init,
    lines: std.ArrayList([]u8) = .empty,

    fn broken(ctx: *anyopaque, id: u32, line: []const u8) void {
        _ = id;
        const g: *Got = @ptrCast(@alignCast(ctx));
        g.mutex.lockUncancelable(io);
        defer g.mutex.unlock(io);
        const copy = gpa.dupe(u8, line) catch return;
        g.lines.append(gpa, copy) catch gpa.free(copy);
    }

    pub fn sink(g: *Got) client.Sink {
        return .{ .ctx = g, .broken = broken };
    }

    pub fn count(g: *Got) usize {
        g.mutex.lockUncancelable(io);
        defer g.mutex.unlock(io);
        return g.lines.items.len;
    }

    /// Waits up to `ms` for the first warning; a copy in `a`.
    pub fn first(g: *Got, a: std.mem.Allocator, ms: i64) ![]const u8 {
        const until = nowMs() + ms;
        while (nowMs() < until) : (try io.sleep(.fromMilliseconds(10), .awake)) {
            g.mutex.lockUncancelable(io);
            defer g.mutex.unlock(io);
            if (g.lines.items.len > 0) return a.dupe(u8, g.lines.items[0]);
        }
        return error.Timeout;
    }

    pub fn deinit(g: *Got) void {
        for (g.lines.items) |l| gpa.free(l);
        g.lines.deinit(gpa);
    }
};

/// A temp folder: scripts, the fake's log, and project files.
pub const Place = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    base: []const u8,

    pub fn init() !Place {
        var p: Place = .{ .tmp = std.testing.tmpDir(.{}), .arena = .init(gpa), .base = "" };
        p.base = try p.tmp.dir.realPathFileAlloc(io, ".", p.arena.allocator());
        return p;
    }

    pub fn deinit(p: *Place) void {
        p.arena.deinit();
        p.tmp.cleanup();
    }

    pub fn path(p: *Place, rel: []const u8) ![]const u8 {
        return std.fs.path.join(p.arena.allocator(), &.{ p.base, rel });
    }

    /// Writes `rel` (its folders made) and returns its absolute path.
    pub fn file(p: *Place, rel: []const u8, data: []const u8) ![]const u8 {
        if (std.fs.path.dirname(rel)) |d| try p.tmp.dir.createDirPath(io, d);
        try p.tmp.dir.writeFile(io, .{ .sub_path = rel, .data = data });
        return p.path(rel);
    }

    /// Writes a script (JSON where `LOG` stands for the log's path) and returns its path.
    pub fn script(p: *Place, name: []const u8, text: []const u8) ![]const u8 {
        const a = p.arena.allocator();
        return p.file(name, try std.mem.replaceOwned(u8, a, text, "LOG", try p.path("log")));
    }

    /// The fake with the script `text` (written as `name`).
    pub fn argv(p: *Place, name: []const u8, text: []const u8) ![]const []const u8 {
        const a = p.arena.allocator();
        return a.dupe([]const u8, &.{ try fakePath(a), try p.script(name, text) });
    }

    pub fn log(p: *Place) ![]const u8 {
        return p.tmp.dir.readFileAlloc(io, "log", p.arena.allocator(), .limited(64 << 20)) catch "";
    }

    /// Waits up to `ms` for `needle` in the log.
    pub fn waitLog(p: *Place, needle: []const u8, ms: i64) ![]const u8 {
        const until = nowMs() + ms;
        while (true) {
            const text = try p.log();
            if (std.mem.indexOf(u8, text, needle) != null) return text;
            if (nowMs() > until) {
                std.debug.print("log so far:\n{s}\n", .{text});
                return error.Timeout;
            }
            try io.sleep(.fromMilliseconds(10), .awake);
        }
    }

    /// The log's bodies with `method` (every line when it is ""), parsed, in order.
    pub fn received(p: *Place, method: []const u8) ![]std.json.Value {
        const a = p.arena.allocator();
        var out: std.ArrayList(std.json.Value) = .empty;
        var it = std.mem.splitScalar(u8, try p.log(), '\n');
        while (it.next()) |line| {
            const v = std.json.parseFromSliceLeaky(std.json.Value, a, line, .{}) catch continue;
            if (v != .object) continue;
            if (method.len > 0) {
                const m = v.object.get("method") orelse continue;
                if (m != .string or !std.mem.eql(u8, m.string, method)) continue;
            }
            try out.append(a, v);
        }
        return out.items;
    }
};

/// The fake server's path, absolute: the build gives it relative to the build root, which is
/// the folder the tests run in, and each server runs in a folder of its own.
pub fn fakePath(a: std.mem.Allocator) ![]const u8 {
    return Io.Dir.cwd().realPathFileAlloc(io, fake_path, a);
}

/// Whether the group `pid` leads is gone within `ms`. Only after the client's `shutdown`, which
/// reaps the leader.
pub fn groupGone(pid: posix.pid_t, ms: i64) !bool {
    const until = nowMs() + ms;
    while (nowMs() < until) {
        posix.kill(-pid, @fromBackingInt(@intCast(0))) catch |e| switch (e) {
            error.ProcessNotFound => return true,
            else => {},
        };
        try io.sleep(.fromMilliseconds(10), .awake);
    }
    return false;
}
