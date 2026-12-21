//! `<home>/trusted.json`: the user's answer to "Trust this project's hooks?" for each project
//! root (real path), with the fingerprint of the hooks it was given for (M2c R5, R6). Every
//! change is made under `trusted.lock` to what the file has then, and replaces the file
//! atomically, so that two cx processes keep each other's answers. At most 1,000 entries and
//! 1 MiB: a write drops the oldest `at` until both hold. A file that is missing holds no
//! answers; one that is unreadable, too large or invalid holds none either, with a warning,
//! and the next answer replaces it.
const std = @import("std");
const shared = @import("../shared/shared.zig");

pub const file_name = "trusted.json";
pub const lock_name = "trusted.lock";
pub const max_entries = 1000;
pub const max_file_bytes = 1 << 20;
/// How long a change waits for another cx that holds the lock. It may be a stopped one.
const lock_wait_ms = 1000;
const lock_pause_ms = 20;
/// More than the JSON around a root and its entry takes, for an estimate of what dropping it saves.
const entry_overhead = 160;

const Permissions = std.Io.File.Permissions;
const file_perm: Permissions = .fromMode(0o600);
const dir_perm: Permissions = .fromMode(0o700);

/// As in the file.
pub const Entry = struct {
    /// The fingerprint (R5) the answer was given for.
    hooks: []const u8,
    answer: []const u8,
    at: i64,
};
pub const File = struct { projects: std.json.ArrayHashMap(Entry) = .{} };

pub const Looked = struct { answer: ?bool = null, warning: ?[]const u8 = null };

/// The file's bytes, checked. All of it in `a`.
pub fn parse(a: std.mem.Allocator, bytes: []const u8) error{ OutOfMemory, Corrupt }!File {
    // As `permissions/store.zig` `decode`: an unknown field may be one a later cx needs, so the
    // file is broken (said so, then replaced at the next answer) rather than read without it.
    const f = std.json.parseFromSliceLeaky(File, a, bytes, .{ .allocate = .alloc_always }) catch |e|
        return if (e == error.OutOfMemory) error.OutOfMemory else error.Corrupt;
    if (f.projects.map.count() > max_entries) return error.Corrupt;
    for (f.projects.map.keys(), f.projects.map.values()) |k, e| if (!valid(k, e)) return error.Corrupt;
    return f;
}

fn valid(root: []const u8, e: Entry) bool {
    if (!std.unicode.utf8ValidateSlice(root)) return false;
    if (e.hooks.len != 64) return false;
    for (e.hooks) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return std.mem.eql(u8, e.answer, "yes") or std.mem.eql(u8, e.answer, "no");
}

fn answerOf(f: File, root: []const u8, print: *const [64]u8) ?bool {
    const e = f.projects.map.get(root) orelse return null;
    if (!std.mem.eql(u8, e.hooks, print)) return null;
    return std.mem.eql(u8, e.answer, "yes");
}

/// The stored answer for `root` (a real path) and `print`; a missing file holds none, a broken
/// one none with a warning.
pub fn lookup(a: std.mem.Allocator, io: std.Io, home: []const u8, root: []const u8, print: *const [64]u8) error{ OutOfMemory, Canceled }!Looked {
    const path = try std.fs.path.join(a, &.{ home, file_name });
    const f = read(a, io, path) catch |e| switch (e) {
        // NotDir: a regular file stands where the home folder would be.
        error.FileNotFound, error.NotDir => return .{},
        error.OutOfMemory, error.Canceled => |x| return x,
        else => return .{ .warning = try std.fmt.allocPrint(a, "{s} cannot be read; it holds no answers and is replaced at the next answer", .{path}) },
    };
    return .{ .answer = answerOf(f, root, print) };
}

fn read(a: std.mem.Allocator, io: std.Io, path: []const u8) !File {
    // One byte more than the cap, so that a file of exactly 1 MiB is read.
    const bytes = try shared.regular_file.readAlloc(io, path, a, max_file_bytes + 1);
    return parse(a, bytes);
}

/// Stores the answer under the lock, atomically, mode 0600, dropping the oldest `at` past 1,000
/// entries or 1 MiB. A broken file is replaced.
pub fn store(a: std.mem.Allocator, io: std.Io, home: []const u8, root: []const u8, print: *const [64]u8, yes: bool, now_ms: i64) !void {
    // As a name in JSON it would make the file unreadable for every project.
    if (!std.unicode.utf8ValidateSlice(root)) return error.UnusableRoot;
    const cwd = std.Io.Dir.cwd();
    _ = try cwd.createDirPathStatus(io, home, dir_perm);
    // C1 R17: a pipe or a device in its place must not block.
    const lock = try shared.regular_file.openLock(io, try std.fs.path.join(a, &.{ home, lock_name }), file_perm);
    defer lock.close(io);
    const began = nowMs(io);
    while (!try lock.tryLock(io, .exclusive)) {
        if (nowMs(io) - began >= lock_wait_ms) return error.StoreBusy;
        try io.sleep(.fromMilliseconds(lock_pause_ms), .awake);
    }
    var f: File = read(a, io, try std.fs.path.join(a, &.{ home, file_name })) catch |e| switch (e) {
        error.OutOfMemory, error.Canceled => |x| return x,
        // Missing, or broken: replaced.
        else => .{},
    };
    try f.projects.map.put(a, try a.dupe(u8, root), .{ .hooks = try a.dupe(u8, print), .answer = if (yes) "yes" else "no", .at = now_ms });
    while (f.projects.map.count() > max_entries) _ = dropOldest(&f, root);
    var data = try encode(a, f);
    while (data.len > max_file_bytes) {
        // Drop about as much as is too much, then measure again.
        var saved: usize = 0;
        while (saved < data.len - max_file_bytes) {
            const n = dropOldest(&f, root);
            if (n == 0) return error.TooLarge;
            saved += n;
        }
        data = try encode(a, f);
    }
    try write(a, io, home, data);
}

/// C1 R17: the text for an error of `store` that is about a file of cx's state; null for the
/// rest, which are shown by name.
pub fn storeErrorText(e: anyerror) ?[]const u8 {
    return switch (e) {
        error.NotRegularFile => lock_name ++ " is not a regular file",
        else => null,
    };
}

/// Removes the entry with the oldest `at`, but never `keep`'s. Returns about how many bytes of
/// the file that saves; 0 when there was none to remove.
fn dropOldest(f: *File, keep: []const u8) usize {
    const keys = f.projects.map.keys();
    const values = f.projects.map.values();
    var oldest: ?usize = null;
    for (keys, values, 0..) |k, v, i| {
        if (std.mem.eql(u8, k, keep)) continue;
        if (oldest == null or v.at < values[oldest.?].at) oldest = i;
    }
    const i = oldest orelse return 0;
    const saved = keys[i].len + entry_overhead;
    f.projects.map.orderedRemoveAt(i);
    return saved;
}

fn encode(a: std.mem.Allocator, f: File) error{OutOfMemory}![]u8 {
    return std.json.Stringify.valueAlloc(a, f, .{ .whitespace = .indent_1 });
}

fn write(a: std.mem.Allocator, io: std.Io, home: []const u8, data: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    var rnd: [8]u8 = undefined;
    io.random(&rnd);
    const tmp = try std.fmt.allocPrint(a, "{s}/" ++ file_name ++ ".{s}.tmp", .{ home, &std.fmt.bytesToHex(rnd, .lower) });
    {
        var file = try cwd.createFile(io, tmp, .{ .exclusive = true, .permissions = file_perm });
        defer file.close(io);
        errdefer discard(io, tmp);
        try file.writeStreamingAll(io, data);
        try file.sync(io);
    }
    errdefer discard(io, tmp);
    try cwd.rename(tmp, cwd, try std.fs.path.join(a, &.{ home, file_name }), io);
}

/// Does not take up a cancel that comes in meanwhile.
fn discard(io: std.Io, tmp: []const u8) void {
    const was = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(was);
    std.Io.Dir.cwd().deleteFile(io, tmp) catch {};
}

fn nowMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

// ---------------------------------------------------------------- tests

const TestHome = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    home: []const u8,

    fn init() !TestHome {
        var t: TestHome = .{ .tmp = std.testing.tmpDir(.{}), .arena = .init(std.testing.allocator), .home = undefined };
        t.home = try t.tmp.dir.realPathFileAlloc(std.testing.io, ".", t.arena.allocator());
        return t;
    }
    fn deinit(t: *TestHome) void {
        t.arena.deinit();
        t.tmp.cleanup();
    }
    fn answer(t: *TestHome, root: []const u8, print: *const [64]u8) !?bool {
        const l = try lookup(t.arena.allocator(), std.testing.io, t.home, root, print);
        try std.testing.expectEqual(null, l.warning);
        return l.answer;
    }
    fn put(t: *TestHome, root: []const u8, print: *const [64]u8, yes: bool, at: i64) !void {
        try store(t.arena.allocator(), std.testing.io, t.home, root, print, yes, at);
    }
    /// What the file holds now.
    fn file(t: *TestHome) !File {
        const a = t.arena.allocator();
        return parse(a, try t.tmp.dir.readFileAlloc(std.testing.io, file_name, a, .limited(max_file_bytes + 1)));
    }
    /// A file of `n` entries `<prefix><i>` with `at` = i, for i in 1..n.
    fn seed(t: *TestHome, n: usize, prefix: []const u8) !void {
        const a = t.arena.allocator();
        var f: File = .{};
        for (1..n + 1) |i| try f.projects.map.put(a, try std.fmt.allocPrint(a, "{s}{d}", .{ prefix, i }), .{ .hooks = &print_a, .answer = "yes", .at = @intCast(i) });
        try t.tmp.dir.writeFile(std.testing.io, .{ .sub_path = file_name, .data = try encode(a, f) });
    }
};

const print_a: [64]u8 = @splat('a');
const print_b: [64]u8 = @splat('b');

test "R6: an answer is kept per project root and fingerprint, in a private file" {
    var t = try TestHome.init();
    defer t.deinit();
    const io = std.testing.io;
    try std.testing.expectEqual(null, try t.answer("/one", &print_a));
    try t.put("/one", &print_a, true, 10);
    try t.put("/two", &print_a, false, 11);
    try std.testing.expectEqual(true, try t.answer("/one", &print_a));
    try std.testing.expectEqual(false, try t.answer("/two", &print_a));
    try std.testing.expectEqual(null, try t.answer("/one", &print_b));
    try std.testing.expectEqual(null, try t.answer("/three", &print_a));
    // A new fingerprint replaces the root's answer.
    try t.put("/one", &print_b, false, 12);
    try std.testing.expectEqual(false, try t.answer("/one", &print_b));
    try std.testing.expectEqual(null, try t.answer("/one", &print_a));
    try std.testing.expectEqual(@as(usize, 2), (try t.file()).projects.map.count());
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), (try t.tmp.dir.statFile(io, file_name, .{})).permissions.toMode() & 0o777);
    // No temp file is left behind.
    var dir = try t.tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| try std.testing.expect(std.mem.eql(u8, e.name, file_name) or std.mem.eql(u8, e.name, lock_name));
}

test "R6: past 1,000 entries the oldest answer goes, and a file with more is broken" {
    var t = try TestHome.init();
    defer t.deinit();
    try t.seed(max_entries, "/p");
    try std.testing.expectEqual(true, try t.answer("/p1", &print_a));
    try t.put("/new", &print_a, true, 5000);
    const f = try t.file();
    try std.testing.expectEqual(@as(usize, max_entries), f.projects.map.count());
    try std.testing.expectEqual(null, f.projects.map.get("/p1"));
    try std.testing.expect(f.projects.map.get("/p2") != null);
    try std.testing.expectEqual(true, try t.answer("/new", &print_a));
    // The root just answered stays, even with the oldest time.
    try t.put("/old", &print_a, true, 0);
    try std.testing.expectEqual(true, try t.answer("/old", &print_a));
    try std.testing.expectEqual(null, (try t.file()).projects.map.get("/p2"));

    var over = try TestHome.init();
    defer over.deinit();
    try over.seed(max_entries + 1, "/p");
    const l = try lookup(over.arena.allocator(), std.testing.io, over.home, "/p1", &print_a);
    try std.testing.expectEqual(null, l.answer);
    try std.testing.expect(l.warning != null);
}

test "R6: past 1 MiB the oldest answers go until the file fits" {
    var t = try TestHome.init();
    defer t.deinit();
    const long = "/" ++ shared.text.repeat("r", 3990);
    try t.seed(240, long);
    try std.testing.expect((try t.tmp.dir.statFile(std.testing.io, file_name, .{})).size <= max_file_bytes);
    const a = t.arena.allocator();
    for (0..30) |i| {
        const root = try std.fmt.allocPrint(a, "{s}new{d}", .{ long, i });
        try t.put(root, &print_a, true, @intCast(1000 + i));
        try std.testing.expect((try t.tmp.dir.statFile(std.testing.io, file_name, .{})).size <= max_file_bytes);
        try std.testing.expectEqual(true, try t.answer(root, &print_a));
    }
    const f = try t.file();
    try std.testing.expect(f.projects.map.count() < 270);
    try std.testing.expectEqual(null, f.projects.map.get(try std.fmt.allocPrint(a, "{s}1", .{long})));
}

test "R6: a broken, too large or unreadable file holds no answers, says so, and is replaced" {
    const hex = shared.text.repeat("0", 64);
    for ([_][]const u8{
        "{broken",
        "[]",
        "{\"projects\":{\"/one\":{\"hooks\":\"x\",\"answer\":\"yes\",\"at\":1}}}",
        "{\"projects\":{\"/one\":{\"hooks\":\"" ++ hex ++ "\",\"answer\":\"maybe\",\"at\":1}}}",
        "{\"projects\":{\"/one\":{\"hooks\":\"" ++ shared.text.repeat("A", 64) ++ "\",\"answer\":\"yes\",\"at\":1}}}",
        // Unknown fields, at the top and in an entry.
        "{\"projects\":{},\"version\":2}",
        "{\"projects\":{\"/one\":{\"hooks\":\"" ++ hex ++ "\",\"answer\":\"yes\",\"at\":1,\"why\":\"x\"}}}",
        shared.text.repeat(" ", max_file_bytes + 1),
    }) |bytes| {
        var t = try TestHome.init();
        defer t.deinit();
        const a = t.arena.allocator();
        try t.tmp.dir.writeFile(std.testing.io, .{ .sub_path = file_name, .data = bytes });
        const l = try lookup(a, std.testing.io, t.home, "/one", &print_a);
        errdefer std.debug.print("{s}\n", .{bytes[0..@min(bytes.len, 80)]});
        try std.testing.expectEqual(null, l.answer);
        try std.testing.expect(std.mem.endsWith(u8, l.warning.?, "/" ++ file_name ++ " cannot be read; it holds no answers and is replaced at the next answer"));
        try t.put("/one", &print_a, true, 1);
        try std.testing.expectEqual(true, try t.answer("/one", &print_a));
    }
    // A folder of that name cannot be read either; nothing waits.
    var t = try TestHome.init();
    defer t.deinit();
    try t.tmp.dir.createDirPath(std.testing.io, file_name);
    try std.testing.expect((try lookup(t.arena.allocator(), std.testing.io, t.home, "/one", &print_a)).warning != null);
}

test "R6: two writers under the lock lose no entry" {
    var t = try TestHome.init();
    defer t.deinit();
    const io = std.testing.io;
    const S = struct {
        fn go(home: []const u8, n: usize) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            for (0..10) |i| try store(a, std.testing.io, home, try std.fmt.allocPrint(a, "/r{d}-{d}", .{ n, i }), &print_a, true, @intCast(n * 10 + i));
        }
    };
    var tasks: [4]std.Io.Future(anyerror!void) = undefined;
    for (&tasks, 0..) |*x, n| x.* = try io.concurrent(S.go, .{ t.home, n });
    for (&tasks) |*x| try x.await(io);
    try std.testing.expectEqual(@as(usize, 40), (try t.file()).projects.map.count());
}

test "R6: a lock that another cx holds is waited for, but not for long" {
    var t = try TestHome.init();
    defer t.deinit();
    const io = std.testing.io;
    const lock = try t.tmp.dir.createFile(io, lock_name, .{ .truncate = false, .lock = .exclusive });
    defer lock.close(io);
    const t0 = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    try std.testing.expectError(error.StoreBusy, store(t.arena.allocator(), io, t.home, "/one", &print_a, true, 1));
    const waited = std.Io.Timestamp.now(io, .awake).toMilliseconds() - t0;
    // It waited its second (less a step's rounding), and not much more.
    try std.testing.expect(waited >= 950);
    try std.testing.expect(waited < 3000);
    try std.testing.expectError(error.FileNotFound, t.tmp.dir.access(io, file_name, .{}));
}

test "C1 R17: a pipe in the place of trusted.lock is an error, not a hang, and its text names it" {
    var t = try TestHome.init();
    defer t.deinit();
    try shared.regular_file.makePipe(try std.fs.path.join(t.arena.allocator(), &.{ t.home, lock_name }));
    try std.testing.expectError(error.NotRegularFile, t.put("/one", &print_a, true, 1));
    try std.testing.expectEqualStrings("trusted.lock is not a regular file", storeErrorText(error.NotRegularFile).?);
    try std.testing.expectEqual(null, storeErrorText(error.StoreBusy));
}

test "R6: a root that is not UTF-8 is not stored" {
    var t = try TestHome.init();
    defer t.deinit();
    try std.testing.expectError(error.UnusableRoot, t.put("/a\xff", &print_a, true, 1));
}

test "fuzz: trust_store" {
    try std.testing.fuzz({}, struct {
        fn one(_: void, smith: *std.testing.Smith) !void {
            var buf: [4096]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const f = parse(a, bytes) catch return;
            try std.testing.expect(f.projects.map.count() <= max_entries);
            for (f.projects.map.keys(), f.projects.map.values()) |k, e| {
                try std.testing.expect(valid(k, e));
                try std.testing.expectEqual(std.mem.eql(u8, e.answer, "yes"), answerOf(f, k, e.hooks[0..64]).?);
            }
            // What was read is written back so that it reads the same.
            const again = try parse(a, try encode(a, f));
            try std.testing.expectEqual(f.projects.map.count(), again.projects.map.count());
        }
    }.one, .{ .corpus = &.{@import("fuzz_seed").slice("{\"projects\":{\"/r\":{\"hooks\":\"" ++ @import("fuzz_seed").repeat("0", 64) ++ "\",\"answer\":\"yes\",\"at\":1}}}")} });
}
