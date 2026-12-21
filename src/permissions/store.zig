//! `<home>/permissions.json`: the approvals of each project. Every change is made under
//! `permissions.lock` to what the file has then, and replaces the file, so that two cx
//! processes keep each other's entries. A file that cannot be read is never overwritten.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const types = @import("types.zig");
const Approval = types.Approval;

pub const max_file_bytes = 1 << 20;
pub const max_per_project = 1000;
pub const file_name = "permissions.json";
const lock_name = "permissions.lock";
/// How long a change waits for another cx that holds the lock. It may be a stopped one.
const lock_wait_ms = 1000;
const lock_pause_ms = 20;

const Permissions = std.Io.File.Permissions;
const file_perm: Permissions = .fromMode(0o600);
const dir_perm: Permissions = .fromMode(0o700);

/// As in the file. One of the last five is set.
const Entry = struct {
    command: ?[]const []const u8 = null,
    /// Of `command`: more words may follow.
    start: bool = false,
    read: ?[]const u8 = null,
    edit: ?[]const u8 = null,
    site: ?[]const u8 = null,
    /// An MCP tool's offered name (M3a R24).
    tool: ?[]const u8 = null,
};
const File = struct { projects: std.json.ArrayHashMap([]const Entry) = .{} };

/// The approvals in the bytes of the file for the project `root`. All of it in `arena`.
pub fn parse(arena: std.mem.Allocator, bytes: []const u8, root: []const u8) error{ OutOfMemory, Corrupt }![]Approval {
    const f = try decode(arena, bytes);
    return approvals(arena, f.projects.map.get(root) orelse return &.{});
}

fn decode(arena: std.mem.Allocator, bytes: []const u8) error{ OutOfMemory, Corrupt }!File {
    // Another field may be one that a later cx needs: it must not get lost.
    return std.json.parseFromSliceLeaky(File, arena, bytes, .{ .allocate = .alloc_always }) catch |e| if (e == error.OutOfMemory) error.OutOfMemory else error.Corrupt;
}

fn approvals(arena: std.mem.Allocator, list: []const Entry) error{ OutOfMemory, Corrupt }![]Approval {
    if (list.len > max_per_project) return error.Corrupt;
    var out: std.ArrayList(Approval) = try .initCapacity(arena, list.len);
    for (list) |e| if (try fromEntry(e)) |a| out.appendAssumeCapacity(a);
    return out.items;
}

/// Null for an approval that is too wide or makes no sense, or is not UTF-8. It is not used, but
/// `change` keeps it in the file.
fn fromEntry(e: Entry) error{Corrupt}!?Approval {
    const set = @as(u8, @intFromBool(e.command != null)) + @intFromBool(e.read != null) + @intFromBool(e.edit != null) + @intFromBool(e.site != null) + @intFromBool(e.tool != null);
    if (set != 1 or (e.start and e.command == null)) return error.Corrupt;
    for ([_]?[]const u8{ e.read, e.edit, e.site }) |x| if (x) |t| if (!std.unicode.utf8ValidateSlice(t)) return null;
    if (e.tool) |n| return if (usableTool(n)) .{ .tool = n } else null;
    for (e.command orelse &.{}) |w| if (!std.unicode.utf8ValidateSlice(w)) return null;
    if (e.command) |w| return if (w.len > 0 and w[0].len > 0) .{ .command = .{ .words = w, .start = e.start } } else null;
    if (e.site) |s| return if (s.len > 0) .{ .site = s } else null;
    const path = e.read orelse e.edit.?;
    return if (usableFolder(path)) .{ .folder = .{ .path = path, .edit = e.edit != null } } else null;
}

/// Absolute, without `.` and `..`, and not `/`, however that is written.
fn usableFolder(path: []const u8) bool {
    if (path.len == 0 or path[0] != '/') return false;
    var names = std.mem.tokenizeScalar(u8, path, '/');
    if (names.peek() == null) return false;
    while (names.next()) |n| if (std.mem.eql(u8, n, ".") or std.mem.eql(u8, n, "..")) return false;
    return true;
}

/// An offered name: `mcp__`, at most 64 bytes of `[A-Za-z0-9_-]` (M3a R5).
fn usableTool(name: []const u8) bool {
    if (name.len > 64 or !std.mem.startsWith(u8, name, "mcp__")) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    return true;
}

fn toEntry(a: Approval) ?Entry {
    return switch (a) {
        .edits => null, // only for a session
        .command => |c| .{ .command = c.words, .start = c.start },
        .site => |s| .{ .site = s },
        .tool => |n| .{ .tool = n },
        .folder => |f| if (f.edit) .{ .edit = f.path } else .{ .read = f.path },
    };
}

pub const Change = union(enum) { add: Approval, remove: Approval };

pub const Store = struct {
    io: std.Io,
    /// CX_HOME.
    home: []const u8,
    /// The project's root with symlinks resolved.
    root: []const u8,
    /// Once it is set, a change ends with `error.Canceled` and the file stays as it is.
    cancel: ?*const std.atomic.Value(bool) = null,

    pub fn load(s: Store, arena: std.mem.Allocator) ![]Approval {
        return approvals(arena, (try s.read(arena)).projects.map.get(s.root) orelse return &.{});
    }

    fn read(s: Store, arena: std.mem.Allocator) !File {
        const path = try std.fs.path.join(arena, &.{ s.home, file_name });
        const bytes = shared.regular_file.readAlloc(s.io, path, arena, max_file_bytes) catch |e| switch (e) {
            error.FileNotFound => return .{},
            else => return e,
        };
        return decode(arena, bytes);
    }

    /// Returns the approvals of the project after the change.
    /// Nothing of the result points into `c`, whose memory may end with the call it is about.
    pub fn change(s: Store, arena: std.mem.Allocator, c: Change) ![]Approval {
        // As a name in JSON it would make the file unreadable for every project.
        if (!std.unicode.utf8ValidateSlice(s.root)) return error.UnusableRoot;
        const cwd = std.Io.Dir.cwd();
        _ = try cwd.createDirPathStatus(s.io, s.home, dir_perm);
        // C1 R17: a pipe or a device in its place must not block.
        const lock = try shared.regular_file.openLock(s.io, try std.fs.path.join(arena, &.{ s.home, lock_name }), file_perm);
        defer lock.close(s.io);
        const began = s.now();
        while (!try lock.tryLock(s.io, .exclusive)) {
            try s.checkCancel();
            if (s.now() - began >= lock_wait_ms) return error.StoreBusy;
            try s.io.sleep(.fromMilliseconds(lock_pause_ms), .awake);
        }
        var f = try s.read(arena);
        const old = f.projects.map.get(s.root) orelse &.{};
        if (old.len > max_per_project) return error.Corrupt;
        var list: std.ArrayList(Entry) = .empty;
        const it = switch (c) {
            .add, .remove => |a| a,
        };
        for (old) |e| {
            if (try fromEntry(e)) |a| if (a.eql(it)) continue;
            try list.append(arena, e);
        }
        if (c == .add) {
            if (list.items.len >= max_per_project) return error.TooManyApprovals;
            const new = toEntry(try it.dupe(arena)) orelse return error.OnlyForSession;
            if (try fromEntry(new) == null) return error.UnusableApproval;
            try list.append(arena, new);
        }
        if (list.items.len > 0) try f.projects.map.put(arena, s.root, list.items) else _ = f.projects.map.orderedRemove(s.root);
        // Before the file is replaced: after that nothing may fail.
        const after = try approvals(arena, list.items);
        try s.write(arena, f);
        return after;
    }

    fn now(s: Store) i64 {
        return std.Io.Timestamp.now(s.io, .awake).toMilliseconds();
    }

    fn checkCancel(s: Store) error{Canceled}!void {
        if (s.cancel) |c| if (c.load(.acquire)) return error.Canceled;
    }

    fn write(s: Store, arena: std.mem.Allocator, f: File) !void {
        const data = try std.json.Stringify.valueAlloc(arena, f, .{ .emit_null_optional_fields = false, .whitespace = .indent_1 });
        // `readAlloc` refuses a file of just this size.
        if (data.len >= max_file_bytes) return error.TooManyApprovals;
        const cwd = std.Io.Dir.cwd();
        var rnd: [8]u8 = undefined;
        s.io.random(&rnd);
        const tmp = try std.fmt.allocPrint(arena, "{s}/" ++ file_name ++ ".{s}.tmp", .{ s.home, &std.fmt.bytesToHex(rnd, .lower) });
        {
            var file = try cwd.createFile(s.io, tmp, .{ .exclusive = true, .permissions = file_perm });
            defer file.close(s.io);
            errdefer s.discard(tmp);
            try file.writeStreamingAll(s.io, data);
            try file.sync(s.io);
        }
        errdefer s.discard(tmp);
        try s.checkCancel(); // last: writing can take a while
        try cwd.rename(tmp, cwd, try std.fs.path.join(arena, &.{ s.home, file_name }), s.io);
    }

    /// Does not take up a cancel that comes in meanwhile.
    fn discard(s: Store, tmp: []const u8) void {
        const was = s.io.swapCancelProtection(.blocked);
        defer _ = s.io.swapCancelProtection(was);
        std.Io.Dir.cwd().deleteFile(s.io, tmp) catch {};
    }
};

/// For the user: why approvals could not be read or stored, for every error of `State`. Follows
/// `<what happened>: `.
pub fn errorText(e: anyerror) []const u8 {
    return switch (e) {
        error.OutOfMemory => "out of memory",
        error.Canceled => "cancelled",
        error.Corrupt => "permissions.json cannot be read; correct or delete it",
        error.StreamTooLong => "permissions.json is larger than 1 MiB; make it smaller or delete it",
        error.NotRegularFile, error.IsDir, error.SymLinkLoop => "permissions.json or permissions.lock is not a regular file",
        error.StoreBusy => "another cx is using permissions.json",
        error.TooManyApprovals => "there are too many approvals; remove some with /permissions",
        error.UnusableRoot => "the path of this project is not valid UTF-8, which permissions.json cannot hold",
        error.UnusableApproval => "permissions.json cannot hold this approval",
        error.OnlyForSession => "this can be allowed for the session only",
        error.AccessDenied, error.PermissionDenied => "cx has no permission to read or change permissions.json in its folder",
        error.ReadOnlyFileSystem => "the folder of permissions.json is on a read-only disk",
        error.NoSpaceLeft, error.DiskQuota => "there is no space left on the disk for permissions.json",
        else => "permissions.json could not be read or written because of a system error",
    };
}

test "every error of the store has a text that says what is wrong" {
    const State = @import("state.zig").State;
    const S = struct {
        fn check(comptime f: anytype) !void {
            const result = @typeInfo(@TypeOf(f)).@"fn".return_type.?;
            inline for (@typeInfo(@typeInfo(result).error_union.error_set).error_set.error_names.?) |name| {
                const text = errorText(@field(anyerror, name));
                errdefer std.debug.print("{s}: {s}\n", .{ name, text });
                try std.testing.expect(std.mem.indexOf(u8, text, name) == null);
                // Reading the file can fail with it too.
                try std.testing.expect(std.mem.indexOf(u8, text, "instead") == null);
                // Only a file with mistakes in it can be corrected.
                const wrong = std.mem.indexOf(u8, text, "correct or delete it") != null;
                try std.testing.expectEqual(std.mem.eql(u8, name, "Corrupt"), wrong);
            }
        }
    };
    try S.check(State.load);
    try S.check(State.remember);
    try S.check(State.forget);
    // Neither what was removed nor the call that ran can be tried again from here.
    try std.testing.expectEqualStrings("another cx is using permissions.json", errorText(error.StoreBusy));
    const general = errorText(error.Unexpected);
    for ([_]anyerror{ error.UnusableRoot, error.UnusableApproval, error.OnlyForSession, error.StreamTooLong, error.NotRegularFile, error.TooManyApprovals, error.AccessDenied, error.StoreBusy }) |e| try std.testing.expect(!std.mem.eql(u8, general, errorText(e)));
}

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
    fn store(t: *TestHome, root: []const u8) Store {
        return .{ .io = std.testing.io, .home = t.home, .root = root };
    }
};

test "R18: approvals are kept for each project, and removed" {
    var t = try TestHome.init();
    defer t.deinit();
    const a = t.arena.allocator();
    const one = t.store("/one");
    try std.testing.expectEqual(@as(usize, 0), (try one.load(a)).len);
    const all = [_]Approval{ .{ .command = .{ .words = &.{ "zig", "build" }, .start = true } }, .{ .command = .{ .words = &.{ "x", "a b" }, .start = false } }, .{ .folder = .{ .path = "/data", .edit = false } }, .{ .folder = .{ .path = "/data", .edit = true } }, .{ .site = "a.com" } };
    for (all) |x| _ = try one.change(a, .{ .add = x });
    _ = try one.change(a, .{ .add = all[0] }); // not twice
    const got = try one.load(a);
    try std.testing.expectEqual(all.len, got.len);
    for (all) |x| {
        for (got) |g| {
            if (g.eql(x)) break;
        } else return error.Missing;
    }
    try std.testing.expectEqual(@as(usize, 0), (try t.store("/two").load(a)).len);
    _ = try t.store("/two").change(a, .{ .add = all[4] });
    for (all) |x| _ = try one.change(a, .{ .remove = x });
    try std.testing.expectEqual(@as(usize, 0), (try one.load(a)).len);
    try std.testing.expectEqual(@as(usize, 1), (try t.store("/two").load(a)).len);
    const st = try t.tmp.dir.statFile(std.testing.io, file_name, .{});
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(st.permissions.toMode() & 0o777)));
    try std.testing.expectError(error.OnlyForSession, one.change(a, .{ .add = .edits }));
}

test "R18: a broken file stays as it is, and a pipe holds up nothing" {
    const io = std.testing.io;
    for ([_][]const u8{ "", "{", "[]", "{\"projects\":{\"/one\":[{}]}}", "{\"projects\":{\"/one\":[{\"site\":\"a\",\"read\":\"/x\"}]}}", "{\"other\":1}" }) |text| {
        var t = try TestHome.init();
        defer t.deinit();
        const a = t.arena.allocator();
        try t.tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = text });
        try std.testing.expectError(error.Corrupt, t.store("/one").load(a));
        try std.testing.expectError(error.Corrupt, t.store("/one").change(a, .{ .add = .{ .site = "b" } }));
        try std.testing.expectEqualStrings(text, try t.tmp.dir.readFileAlloc(io, file_name, a, .limited(1000)));
    }
    var t = try TestHome.init();
    defer t.deinit();
    const a = t.arena.allocator();
    try shared.regular_file.makePipe(try std.fs.path.join(a, &.{ t.home, file_name }));
    try std.testing.expectError(error.NotRegularFile, t.store("/one").load(a));
    try std.testing.expectError(error.NotRegularFile, t.store("/one").change(a, .{ .add = .{ .site = "b" } }));
}

test "R18: an entry that is too wide or makes no sense is not used, but stays in the file" {
    const io = std.testing.io;
    const bad = [_][]const u8{
        "{\"command\":[]}",  "{\"command\":[],\"start\":true}", "{\"command\":[\"\",\"x\"],\"start\":true}", "{\"site\":\"\"}",
        "{\"read\":\"\"}",   "{\"read\":\"x\"}",                "{\"read\":\"/\"}",                          "{\"edit\":\"//\"}",
        "{\"read\":\"/.\"}", "{\"read\":\"/a/../..\"}",         "{\"edit\":\"/a/..\"}",
    };
    for (bad) |entry| {
        var t = try TestHome.init();
        defer t.deinit();
        const a = t.arena.allocator();
        const text = try std.fmt.allocPrint(a, "{{\"projects\":{{\"/one\":[{{\"site\":\"a\"}},{s},{{\"read\":\"/a..b/\"}}]}}}}", .{entry});
        try t.tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = text });
        const got = try t.store("/one").load(a);
        try std.testing.expectEqual(@as(usize, 2), got.len);
        try std.testing.expectEqualStrings("a", got[0].site);
        try std.testing.expectEqualStrings("/a..b/", got[1].folder.path);
        // Changes to this project and to another one keep it.
        _ = try t.store("/two").change(a, .{ .add = .{ .site = "b" } });
        _ = try t.store("/one").change(a, .{ .add = .{ .site = "b" } });
        for (got) |x| _ = try t.store("/one").change(a, .{ .remove = x });
        const left = try t.store("/one").change(a, .{ .remove = .{ .site = "b" } });
        try std.testing.expectEqual(@as(usize, 0), left.len);
        const f = try t.store("/one").read(a);
        const want = try std.json.parseFromSliceLeaky(Entry, a, entry, .{});
        try std.testing.expectEqual(@as(usize, 1), f.projects.map.get("/one").?.len);
        try std.testing.expectEqualDeep(want, f.projects.map.get("/one").?[0]);
    }
}

test "R18: an approval that would not be used is not stored" {
    var t = try TestHome.init();
    defer t.deinit();
    const a = t.arena.allocator();
    for ([_]Approval{ .{ .command = .{ .words = &.{}, .start = true } }, .{ .command = .{ .words = &.{""}, .start = false } }, .{ .folder = .{ .path = "/", .edit = false } }, .{ .site = "" } }) |x| {
        try std.testing.expectError(error.UnusableApproval, t.store("/one").change(a, .{ .add = x }));
    }
    try std.testing.expectError(error.FileNotFound, t.tmp.dir.access(std.testing.io, file_name, .{}));
}

test "R18: text that is not UTF-8 is refused, and the file stays as it was" {
    const io = std.testing.io;
    var t = try TestHome.init();
    defer t.deinit();
    const a = t.arena.allocator();
    const good: Approval = .{ .site = "a.com" };
    try std.testing.expectError(error.UnusableRoot, t.store("/o\xffne").change(a, .{ .add = good }));
    try std.testing.expectError(error.FileNotFound, t.tmp.dir.access(io, file_name, .{}));
    _ = try t.store("/one").change(a, .{ .add = good });
    const before = try t.tmp.dir.readFileAlloc(io, file_name, a, .limited(1000));
    for ([_]Approval{
        .{ .command = .{ .words = &.{"\xff"}, .start = false } },
        .{ .command = .{ .words = &.{ "x", "a\xc3" }, .start = true } },
        .{ .folder = .{ .path = "/a\xff", .edit = false } },
        .{ .folder = .{ .path = "/a\xed\xa0\x80", .edit = true } },
        .{ .site = "\x80.com" },
    }) |x| try std.testing.expectError(error.UnusableApproval, t.store("/one").change(a, .{ .add = x }));
    for ([_]Change{ .{ .add = good }, .{ .remove = good } }) |c| try std.testing.expectError(error.UnusableRoot, t.store("/o\xffne").change(a, c));
    try std.testing.expectEqualStrings(before, try t.tmp.dir.readFileAlloc(io, file_name, a, .limited(1000)));
}

test "R18: what is stored is read back as it was" {
    var t = try TestHome.init();
    defer t.deinit();
    const a = t.arena.allocator();
    var ascii: [128]u8 = undefined;
    for (&ascii, 0..) |*c, i| c.* = @intCast(i);
    const odd = [_][]const u8{ &ascii, "\"", "\\", "\\u0000", "\\\"", "\n\r\t\x00\x1b\x7f", "é \u{2028}\u{feff}\u{fffd}\u{10ffff}", "{\"projects\":{}}" };
    for (odd) |text| {
        const path = try std.mem.concat(a, u8, &.{ "/d", text });
        const one = t.store(path);
        const all = [_]Approval{
            .{ .command = .{ .words = &.{ text, "", text }, .start = true } },
            .{ .command = .{ .words = &.{text}, .start = false } },
            .{ .folder = .{ .path = path, .edit = false } },
            .{ .folder = .{ .path = path, .edit = true } },
            .{ .site = text },
        };
        for (all) |x| _ = try one.change(a, .{ .add = x });
        try std.testing.expectEqualDeep(@as([]const Approval, &all), try one.load(a));
    }
}

test "R18: a list that could not be read back is not written" {
    const io = std.testing.io;
    var t = try TestHome.init();
    defer t.deinit();
    const a = t.arena.allocator();
    const one = t.store("/one");
    // Each byte takes six in the file.
    const long = try a.alloc(u8, max_file_bytes / 6 / 2);
    @memset(long, 1);
    _ = try one.change(a, .{ .add = .{ .site = long } });
    const before = try t.tmp.dir.readFileAlloc(io, file_name, a, .limited(max_file_bytes));
    for ([_][]const u8{ "/one", "/two" }) |root| try std.testing.expectError(error.TooManyApprovals, t.store(root).change(a, .{ .add = .{ .command = .{ .words = &.{long}, .start = false } } }));
    try std.testing.expectEqualStrings(before, try t.tmp.dir.readFileAlloc(io, file_name, a, .limited(max_file_bytes)));
    try std.testing.expectEqual(@as(usize, 1), (try one.load(a)).len);

    // More than cx writes: broken, so a removal does not write it either.
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, "{\"projects\":{\"/one\":[");
    for (0..max_per_project + 2) |i| try text.print(a, "{s}{{\"site\":\"{d}\"}}", .{ if (i > 0) "," else "", i });
    try text.appendSlice(a, "]}}");
    try t.tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = text.items });
    try std.testing.expectError(error.Corrupt, one.load(a));
    try std.testing.expectError(error.Corrupt, one.change(a, .{ .remove = .{ .site = "0" } }));
    try std.testing.expectEqualStrings(text.items, try t.tmp.dir.readFileAlloc(io, file_name, a, .limited(max_file_bytes)));
}

test "R18: the number of approvals and the size of the file are limited" {
    var t = try TestHome.init();
    defer t.deinit();
    const a = t.arena.allocator();
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, "{\"projects\":{\"/one\":[");
    for (0..max_per_project) |i| try text.print(a, "{s}{{\"site\":\"{d}\"}}", .{ if (i > 0) "," else "", i });
    try text.appendSlice(a, "]}}");
    try t.tmp.dir.writeFile(std.testing.io, .{ .sub_path = file_name, .data = text.items });
    try std.testing.expectEqual(@as(usize, max_per_project), (try t.store("/one").load(a)).len);
    try std.testing.expectError(error.TooManyApprovals, t.store("/one").change(a, .{ .add = .{ .site = "x" } }));
    const long = try a.alloc(u8, max_file_bytes);
    @memset(long, 'a');
    try std.testing.expectError(error.TooManyApprovals, t.store("/two").change(a, .{ .add = .{ .site = long } }));
}

test "R18: processes that store at once keep each other's approvals" {
    var t = try TestHome.init();
    defer t.deinit();
    const io = std.testing.io;
    const S = struct {
        fn go(s: Store, n: usize) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            for (0..10) |i| _ = try s.change(arena.allocator(), .{ .add = .{ .site = try std.fmt.allocPrint(arena.allocator(), "{d}-{d}", .{ n, i }) } });
        }
    };
    var tasks: [4]std.Io.Future(anyerror!void) = undefined;
    for (&tasks, 0..) |*x, n| x.* = try io.concurrent(S.go, .{ t.store("/one"), n });
    for (&tasks) |*x| try x.await(io);
    try std.testing.expectEqual(@as(usize, 40), (try t.store("/one").load(t.arena.allocator())).len);
}

test "R18: a lock that another cx holds is waited for, but not for long, and a cancel ends the wait" {
    const io = std.testing.io;
    var t = try TestHome.init();
    defer t.deinit();
    const a = t.arena.allocator();
    const one = t.store("/one");
    const S = struct {
        fn now() i64 {
            return std.Io.Timestamp.now(std.testing.io, .awake).toMilliseconds();
        }
        fn hold(f: std.Io.File) void {
            std.testing.io.sleep(.fromMilliseconds(200), .awake) catch {};
            f.close(std.testing.io);
        }
        fn go(s: Store, arena: std.mem.Allocator) anyerror!void {
            _ = try s.change(arena, .{ .add = .{ .site = "never" } });
        }
    };
    const options: std.Io.Dir.CreateFileOptions = .{ .truncate = false, .lock = .exclusive };
    const held = try t.tmp.dir.createFile(io, lock_name, options);
    var began = S.now();
    try std.testing.expectError(error.StoreBusy, one.change(a, .{ .add = .{ .site = "a" } }));
    const took = S.now() - began;
    try std.testing.expect(took >= 950 and took < 5000);
    try std.testing.expectError(error.FileNotFound, t.tmp.dir.access(io, file_name, .{}));
    began = S.now();
    var task = try io.concurrent(S.go, .{ one, a });
    io.sleep(.fromMilliseconds(100), .awake) catch {};
    try std.testing.expectError(error.Canceled, task.cancel(io));
    try std.testing.expect(S.now() - began < 900);
    var holder = try io.concurrent(S.hold, .{held});
    defer holder.await(io);
    try std.testing.expectEqual(@as(usize, 1), (try one.change(a, .{ .add = .{ .site = "a" } })).len);
    // And it holds the lock itself, until it is done.
    const free = try t.tmp.dir.createFile(io, lock_name, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true });
    free.close(io);
}

test "R18: after a cancel the file stays as it is, and nobody waits for the lock" {
    const io = std.testing.io;
    var t = try TestHome.init();
    defer t.deinit();
    const a = t.arena.allocator();
    var flag: std.atomic.Value(bool) = .init(true);
    var one = t.store("/one");
    one.cancel = &flag;
    try std.testing.expectError(error.Canceled, one.change(a, .{ .add = .{ .site = "a" } }));
    var dir = try std.Io.Dir.cwd().openDir(io, t.home, .{ .iterate = true });
    defer dir.close(io);
    var names = dir.iterate();
    while (try names.next(io)) |e| try std.testing.expectEqualStrings(lock_name, e.name);
    flag.store(false, .release);
    _ = try one.change(a, .{ .add = .{ .site = "a" } });
    const before = try t.tmp.dir.readFileAlloc(io, file_name, a, .limited(1000));
    const held = try t.tmp.dir.createFile(io, lock_name, .{ .truncate = false, .lock = .exclusive });
    defer held.close(io);
    const S = struct {
        fn set(f: *std.atomic.Value(bool)) void {
            std.testing.io.sleep(.fromMilliseconds(100), .awake) catch {};
            f.store(true, .release);
        }
    };
    var setting = try io.concurrent(S.set, .{&flag});
    defer setting.await(io);
    const began = one.now();
    try std.testing.expectError(error.Canceled, one.change(a, .{ .add = .{ .site = "b" } }));
    try std.testing.expect(one.now() - began < 900);
    try std.testing.expectEqualStrings(before, try t.tmp.dir.readFileAlloc(io, file_name, a, .limited(1000)));
}

test "M3a R24: an approval of one MCP tool is stored as {\"tool\": …} and read back; a name that is not one is kept and not used" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try parse(a, "{\"projects\":{\"/r\":[{\"tool\":\"mcp__github__list_issues\"},{\"tool\":\"not a name\"},{\"tool\":\"\"}]}}", "/r");
    try std.testing.expectEqual(@as(usize, 1), got.len);
    try std.testing.expectEqualStrings("mcp__github__list_issues", got[0].tool);
    try std.testing.expectError(error.Corrupt, parse(a, "{\"projects\":{\"/r\":[{\"tool\":\"mcp__a__b\",\"site\":\"a.com\"}]}}", "/r"));
    const entry = toEntry(.{ .tool = "mcp__a__b" }).?;
    // As `write` writes entries: `start` is not optional, so it is always there.
    try std.testing.expectEqualStrings("{\"start\":false,\"tool\":\"mcp__a__b\"}", try std.json.Stringify.valueAlloc(a, entry, .{ .emit_null_optional_fields = false }));
}

test "fuzz: permission_store" {
    try std.testing.fuzz({}, struct {
        fn one(_: void, smith: *std.testing.Smith) !void {
            var buf: [2048]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const got = parse(arena.allocator(), bytes, "/r") catch return;
            for (got) |x| try std.testing.expect(x != .edits and try fromEntry(toEntry(x).?) != null);
        }
    }.one, .{ .corpus = &.{@import("fuzz_seed").slice("{\"projects\":{\"/r\":[{\"command\":[\"zig\",\"build\"],\"start\":true},{\"read\":\"/data\"},{\"edit\":\"/d\"},{\"site\":\"a.com\"}]}}")} });
}

test "C1 R17: a pipe in the place of permissions.lock is an error, not a hang" {
    var t = try TestHome.init();
    defer t.deinit();
    const a = t.arena.allocator();
    try shared.regular_file.makePipe(try std.fs.path.join(a, &.{ t.home, lock_name }));
    try std.testing.expectError(error.NotRegularFile, t.store("/one").change(a, .{ .add = .{ .site = "a" } }));
    try std.testing.expectEqualStrings("permissions.json or permissions.lock is not a regular file", errorText(error.NotRegularFile));
}
