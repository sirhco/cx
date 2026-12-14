const std = @import("std");

pub fn cxHome(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) ![]u8 {
    if (env.get("CX_HOME")) |h| if (h.len > 0) return gpa.dupe(u8, h);
    const home = env.get("HOME") orelse return error.NoHome;
    return std.fs.path.join(gpa, &.{ home, ".cx" });
}

/// Makes a relative `CX_HOME` absolute, once when cx starts: the folder that it is relative to can
/// disappear later, and commands run in another one. One with a `..`, which for the system is above
/// the folder that a symlink before it leads to, becomes the path of that folder without it: what
/// compares paths takes a `..` out by the text.
pub fn makeHomeAbsolute(gpa: std.mem.Allocator, io: std.Io, env: *std.process.Environ.Map) !void {
    const home = env.get("CX_HOME") orelse return;
    if (home.len == 0) return;
    const after = afterLastUp(home);
    if (after == 0 and std.fs.path.isAbsolute(home)) return;
    const from: ?[:0]u8 = std.Io.Dir.cwd().realPathFileAlloc(io, if (after == 0) "." else home[0..after], gpa) catch |e| switch (e) {
        // By the text, then: the system would not find it either.
        error.FileNotFound, error.NotDir => if (after == 0) return e else null,
        else => return e,
    };
    defer if (from) |f| gpa.free(f);
    const abs = if (from) |f| try std.fs.path.resolve(gpa, &.{ f, std.mem.trimStart(u8, home[after..], "/") }) else by_text: {
        if (std.fs.path.isAbsolute(home)) break :by_text try std.fs.path.resolve(gpa, &.{home});
        const cwd = try cwdAlloc(gpa, io);
        defer gpa.free(cwd);
        break :by_text try std.fs.path.resolve(gpa, &.{ cwd, home });
    };
    defer gpa.free(abs);
    try env.put("CX_HOME", abs);
}

/// Where the last `..` of `path` ends; 0 without one.
fn afterLastUp(path: []const u8) usize {
    var end = path.len;
    while (true) {
        const start = if (std.mem.lastIndexOfScalar(u8, path[0..end], '/')) |slash| slash + 1 else 0;
        if (std.mem.eql(u8, path[start..end], "..")) return end;
        if (start == 0) return 0;
        end = start - 1;
    }
}

pub fn cwdAlloc(gpa: std.mem.Allocator, io: std.Io) ![:0]u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(io, ".", gpa);
}

pub fn projectRoot(gpa: std.mem.Allocator, io: std.Io, cwd_abs: []const u8) ![]u8 {
    var dir: []const u8 = cwd_abs;
    while (true) {
        const probe = try std.fs.path.join(gpa, &.{ dir, ".git" });
        defer gpa.free(probe);
        if (std.Io.Dir.cwd().access(io, probe, .{})) |_| return gpa.dupe(u8, dir) else |_| {}
        dir = std.fs.path.dirname(dir) orelse return gpa.dupe(u8, cwd_abs);
    }
}

pub fn projectHash(root: []const u8) [16]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(root, &digest, .{});
    return std.fmt.bytesToHex(digest[0..8].*, .lower);
}
test "cxHome prefers CX_HOME then HOME/.cx" {
    const gpa = std.testing.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("HOME", "/home/u");
    const a = try cxHome(gpa, &env);
    defer gpa.free(a);
    try std.testing.expectEqualStrings("/home/u/.cx", a);
    try env.put("CX_HOME", "/tmp/cxh");
    const b = try cxHome(gpa, &env);
    defer gpa.free(b);
    try std.testing.expectEqualStrings("/tmp/cxh", b);
}

test "a relative CX_HOME stays the same folder when the current one is gone" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const cwd = try cwdAlloc(gpa, io);
    defer gpa.free(cwd);
    const up = try std.fs.path.join(gpa, &.{ std.fs.path.dirname(cwd).?, "home" });
    defer gpa.free(up);
    for ([_]struct { ?[]const u8, ?[]const u8 }{ .{ null, null }, .{ "", "" }, .{ "/none/../b", "/b" }, .{ "/none/./b", "/none/./b" }, .{ "../home", up } }) |c| {
        if (c[0]) |x| try env.put("CX_HOME", x);
        try makeHomeAbsolute(gpa, io, &env);
        if (c[1]) |want| try std.testing.expectEqualStrings(want, env.get("CX_HOME").?) else try std.testing.expectEqual(null, env.get("CX_HOME"));
    }
}

test "a CX_HOME with .. after a symlink is the folder that the system means" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "far/deep");
    try tmp.dir.symLink(io, "far/deep", "l", .{});
    try tmp.dir.symLink(io, "elsewhere", "far/home", .{});
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const cwd = try cwdAlloc(a, io);
    // The tests run above their temporary folders.
    const rel = base[cwd.len + 1 ..];
    var env: std.process.Environ.Map = .init(a);
    const want = try std.fs.path.join(a, &.{ base, "far/home" });
    for ([_][]const u8{ base, rel, try std.mem.concat(a, u8, &.{ rel, "/../", std.fs.path.basename(base) }) }) |from| for ([_][]const u8{ "l/../home", "l/../../far/./home", "l/../home/" }) |x| {
        try env.put("CX_HOME", try std.fs.path.join(a, &.{ from, x }));
        errdefer std.debug.print("{s}\n", .{env.get("CX_HOME").?});
        try makeHomeAbsolute(a, io, &env);
        // What the last name leads to is not looked at.
        try std.testing.expectEqualStrings(want, env.get("CX_HOME").?);
    };
}

test "projectRoot walks up to the directory holding .git" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/.git");
    try tmp.dir.createDirPath(io, "repo/a/b");
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const deep = try std.fs.path.join(gpa, &.{ base, "repo/a/b" });
    defer gpa.free(deep);
    const root = try projectRoot(gpa, io, deep);
    defer gpa.free(root);
    const want = try std.fs.path.join(gpa, &.{ base, "repo" });
    defer gpa.free(want);
    try std.testing.expectEqualStrings(want, root);
}

test "projectHash is 16 lowercase hex chars and stable" {
    const h = projectHash("/x/y");
    try std.testing.expectEqualSlices(u8, &h, &projectHash("/x/y"));
    for (h) |c| try std.testing.expect(std.ascii.isHex(c) and !std.ascii.isUpper(c));
}
