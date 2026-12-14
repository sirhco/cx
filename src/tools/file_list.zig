//! The project's files by name, for the UI's `@` completion. Same rules as `glob`: ignored
//! files, `.git` and cx's private state are left out, and symlinks are not followed.
const std = @import("std");
const walk = @import("search/walk.zig");
const state_guard = @import("state_guard.zig");

pub const max_files = 50_000;
pub const max_path_bytes = 8 << 20;

/// Paths as a tool call from `cwd` would name them, in the order of the walk, at most
/// `max_files` and `max_path_bytes`. Ends early when `cancel` is set. All memory is `arena`'s, but `mounts`,
/// which is kept from one list to the next.
pub fn projectFiles(arena: std.mem.Allocator, gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, root: []const u8, cwd: []const u8, mounts: *state_guard.Mounts, cancel: *const std.atomic.Value(bool)) ![]const []const u8 {
    var guard = try state_guard.Guard.init(arena, io, env, mounts);
    guard.cancel = cancel;
    var w = walk.Walker.init(arena, gpa, io, root, "");
    w.guard = &guard;
    w.cancel = cancel;
    const inside = std.mem.startsWith(u8, cwd, root) and
        (cwd.len == root.len or cwd[root.len] == '/' or std.mem.endsWith(u8, root, "/"));
    const below = if (inside) std.mem.trim(u8, cwd[root.len..], "/") else "";
    var up: std.ArrayList(u8) = .empty;
    if (below.len > 0) for (0..std.mem.count(u8, below, "/") + 1) |_| try up.appendSlice(arena, "../");

    var files: std.ArrayList([]const u8) = .empty;
    var bytes: usize = 0;
    while (w.next() catch |e| if (e == error.Cancelled) null else return e) |e| {
        if (e.kind != .file) continue;
        const here = below.len == 0 or (std.mem.startsWith(u8, e.rel, below) and e.rel.len > below.len and e.rel[below.len] == '/');
        const path = if (below.len == 0) try arena.dupe(u8, e.rel) else if (here) try arena.dupe(u8, e.rel[below.len + 1 ..]) else try std.mem.concat(arena, u8, &.{ up.items, e.rel });
        bytes += path.len;
        if (files.items.len == max_files or bytes > max_path_bytes) break;
        try files.append(arena, path);
    }
    return files.items;
}

test "R26: files as seen from the cwd, without ignored and private ones" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "src/ui", "out", "home/sessions" }) |d| try tmp.dir.createDirPath(io, d);
    for ([_][]const u8{ "src/ui/a.zig", "src/main.zig", "top.md", "out/x", "home/auth.json", "home/sessions/s" }) |f| try tmp.dir.writeFile(io, .{ .sub_path = f, .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = "out/\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("CX_HOME", try std.fs.path.join(a, &.{ root, "home" }));
    var cancel: std.atomic.Value(bool) = .init(false);

    const has = struct {
        fn has(list: []const []const u8, want: []const u8) bool {
            for (list) |p| if (std.mem.eql(u8, p, want)) return true;
            return false;
        }
    }.has;
    var mounts: state_guard.Mounts = .{};
    const all = try projectFiles(a, gpa, io, &env, root, root, &mounts, &cancel);
    try std.testing.expect(all.len == 4 and has(all, "src/ui/a.zig") and has(all, "top.md") and has(all, ".gitignore"));
    const sub = try projectFiles(a, gpa, io, &env, root, try std.fs.path.join(a, &.{ root, "src" }), &mounts, &cancel);
    try std.testing.expect(sub.len == 4 and has(sub, "ui/a.zig") and has(sub, "main.zig") and has(sub, "../top.md"));
    cancel.store(true, .release);
    try std.testing.expectEqual(@as(usize, 0), (try projectFiles(a, gpa, io, &env, root, root, &mounts, &cancel)).len);
}

test "R26: a folder whose name starts like the root's is not below it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "re", "repo" }) |d| try tmp.dir.createDirPath(io, d);
    try tmp.dir.writeFile(io, .{ .sub_path = "re/f", .data = "" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("CX_HOME", try std.fs.path.join(a, &.{ base, "home" }));
    const cancel: std.atomic.Value(bool) = .init(false);
    const root = try std.fs.path.join(a, &.{ base, "re" });
    var mounts: state_guard.Mounts = .{};
    const files = try projectFiles(a, gpa, io, &env, root, try std.fs.path.join(a, &.{ base, "repo" }), &mounts, &cancel);
    try std.testing.expectEqual(@as(usize, 1), files.len);
    try std.testing.expectEqualStrings("f", files[0]);
}
