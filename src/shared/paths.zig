const std = @import("std");

pub fn cxHome(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) ![]u8 {
    if (env.get("CX_HOME")) |h| if (h.len > 0) return gpa.dupe(u8, h);
    const home = env.get("HOME") orelse return error.NoHome;
    return std.fs.path.join(gpa, &.{ home, ".cx" });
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
