//! Opens files whose name others can choose: what tools and previews read, config files,
//! instruction files and cx's lock files (C1 R17). Only regular ones: opening or reading a named
//! pipe or a device can block for good, and no cancel ends that everywhere.
const std = @import("std");
const File = std.Io.File;

pub const Options = struct {
    /// False: a symlink at the end of the path gives `error.SymLinkLoop`.
    follow_symlinks: bool = true,
};

/// `error.IsDir` for a directory and `error.NotRegularFile` for anything else that is no
/// regular file. `path` is absolute.
pub fn open(io: std.Io, path: []const u8, o: Options) !File {
    // First, because opening a device can do something. A pipe can still take the file's place
    // before it is opened, so that does not wait either, and what was opened is looked at.
    if (std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = o.follow_symlinks })) |st| try check(st) else |e| switch (e) {
        error.Canceled => return e,
        else => {}, // opening says why more exactly
    }
    const fd = try std.posix.openat(std.posix.AT.FDCWD, path, .{
        .ACCMODE = .RDONLY,
        .CLOEXEC = true,
        .NOCTTY = true,
        .NONBLOCK = true, // means nothing for a regular file
        .NOFOLLOW = !o.follow_symlinks,
    }, 0);
    const file: File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    errdefer file.close(io);
    try check(try file.stat(io));
    return file;
}

fn check(st: File.Stat) error{ IsDir, NotRegularFile, SymLinkLoop }!void {
    switch (st.kind) {
        .file => {},
        .directory => return error.IsDir,
        .sym_link => return error.SymLinkLoop,
        else => return error.NotRegularFile,
    }
}

/// C1 R17: a lock file in a folder of cx's state: created 0600 (`permissions`) if missing,
/// never truncated, never followed through a symlink, opened without waiting (write-only with
/// `O_NONBLOCK`: a named pipe without a reader fails at once with `ENXIO`) and only kept when it
/// is a regular file; anything else, a symlink included, gives `error.NotRegularFile`. Write-only,
/// because an exclusive `flock` on NFS needs a writable descriptor. `path` is absolute.
pub fn openLock(io: std.Io, path: []const u8, permissions: File.Permissions) !File {
    // First, as in `open`: opening a device can do something.
    if (std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false })) |st| {
        if (st.kind != .file) return error.NotRegularFile;
    } else |e| switch (e) {
        error.Canceled => return e,
        else => {}, // opening says why more exactly
    }
    const file: File = .{ .handle = try openLockFd(path, permissions), .flags = .{ .nonblocking = false } };
    errdefer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.NotRegularFile;
    return file;
}

/// The open of `openLock`, after its look: what took the lock's place meanwhile is refused too.
fn openLockFd(path: []const u8, permissions: File.Permissions) !std.posix.fd_t {
    return std.posix.openat(std.posix.AT.FDCWD, path, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .CLOEXEC = true,
        .NOCTTY = true,
        .NONBLOCK = true,
        .NOFOLLOW = true,
    }, permissions.toMode()) catch |e| switch (e) {
        // `O_NOFOLLOW`: the lock is a symlink.
        error.SymLinkLoop => error.NotRegularFile,
        // `ENXIO`: a named pipe without a reader.
        error.NoDevice => error.NotRegularFile,
        else => e,
    };
}

/// Like `std.Io.Dir.readFileAlloc`: `error.StreamTooLong` for `limit` bytes or more.
pub fn readAlloc(io: std.Io, path: []const u8, gpa: std.mem.Allocator, limit: usize) ![]u8 {
    var file = try open(io, path, .{});
    defer file.close(io);
    return readOpenAlloc(io, file, gpa, limit);
}

/// Like `readAlloc`, for a file that `open` opened.
pub fn readOpenAlloc(io: std.Io, file: File, gpa: std.mem.Allocator, limit: usize) ![]u8 {
    var reader = file.reader(io, &.{});
    return reader.interface.allocRemainingAlignedSentinel(gpa, .limited(limit), .of(u8), null) catch |e| switch (e) {
        error.ReadFailed => reader.err.?,
        error.OutOfMemory, error.StreamTooLong => |x| x,
    };
}

/// A named pipe, for tests.
pub fn makePipe(path: []const u8) !void {
    const made = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "mkfifo", path } });
    std.testing.allocator.free(made.stdout);
    std.testing.allocator.free(made.stderr);
    try std.testing.expectEqual(std.process.Child.Term{ .exited = 0 }, made.term);
}

test "only regular files are opened, also behind a symlink" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const at = struct {
        fn at(arena_: std.mem.Allocator, dir: []const u8, name: []const u8) ![]const u8 {
            return std.fs.path.join(arena_, &.{ dir, name });
        }
    }.at;
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "12345" });
    try makePipe(try at(a, base, "pipe"));
    for ([_][2][]const u8{ .{ "f", "to_f" }, .{ "pipe", "to_pipe" }, .{ ".", "to_dir" } }) |l| try tmp.dir.symLink(io, l[0], l[1], .{});

    for ([_][]const u8{ "f", "to_f" }) |name| try std.testing.expectEqualStrings("12345", try readAlloc(io, try at(a, base, name), a, 6));
    try std.testing.expectError(error.StreamTooLong, readAlloc(io, try at(a, base, "f"), a, 5));
    for ([_]struct { []const u8, anyerror }{
        .{ "pipe", error.NotRegularFile }, .{ "to_pipe", error.NotRegularFile },
        .{ ".", error.IsDir },             .{ "to_dir", error.IsDir },
        .{ "none", error.FileNotFound },   .{ "f/x", error.NotDir },
    }) |c| try std.testing.expectError(c[1], open(io, try at(a, base, c[0]), .{}));
    try std.testing.expectError(error.NotRegularFile, open(io, "/dev/null", .{}));
    try std.testing.expectError(error.SymLinkLoop, open(io, try at(a, base, "to_f"), .{ .follow_symlinks = false }));
}

test "a pipe that takes the place of a file is refused without waiting" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(base);
    const f = try std.fs.path.join(std.testing.allocator, &.{ base, "f" });
    defer std.testing.allocator.free(f);
    const pipe = try std.fs.path.join(std.testing.allocator, &.{ base, "pipe" });
    defer std.testing.allocator.free(pipe);
    const Swapper = struct {
        var stop: std.atomic.Value(bool) = .init(false);
        /// `f` is a pipe and a file by turns.
        fn run(dir: std.Io.Dir) void {
            while (!stop.load(.acquire)) {
                dir.writeFile(std.testing.io, .{ .sub_path = "file", .data = "x" }) catch return;
                dir.rename("file", dir, "f", std.testing.io) catch return;
                dir.hardLink("pipe", dir, "link", std.testing.io, .{}) catch return;
                dir.rename("link", dir, "f", std.testing.io) catch return;
            }
        }
    };
    try makePipe(pipe);
    try tmp.dir.writeFile(io, .{ .sub_path = "f", .data = "x" });
    Swapper.stop.store(false, .release);
    const thread = try std.Thread.spawn(.{}, Swapper.run, .{tmp.dir});
    defer thread.join();
    defer Swapper.stop.store(true, .release);
    var files: usize = 0;
    for (0..3000) |_| {
        const file = open(io, f, .{}) catch |e| switch (e) {
            error.NotRegularFile => continue,
            else => return e,
        };
        defer file.close(io);
        files += 1;
        try std.testing.expectEqual(File.Kind.file, (try file.stat(io)).kind);
    }
    try std.testing.expect(files > 0);
}

test "C1 R17: openLock creates a missing lock 0600 and keeps what it holds; a pipe or a symlink is refused at once" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const lock = try std.fs.path.join(a, &.{ base, "x.lock" });
    const perm: File.Permissions = .fromMode(0o600);
    {
        const f = try openLock(io, lock, perm);
        defer f.close(io);
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), (try f.stat(io)).permissions.toMode() & 0o777);
        try std.testing.expect(try f.tryLock(io, .exclusive));
        // Write-only (C1 R17 fix): an exclusive flock on NFS needs a writable descriptor.
        try f.writeStreamingAll(io, "w");
    }
    try std.testing.expectEqualStrings("w", try tmp.dir.readFileAlloc(io, "x.lock", a, .limited(10)));
    try tmp.dir.writeFile(io, .{ .sub_path = "x.lock", .data = "kept" });
    (try openLock(io, lock, perm)).close(io);
    try std.testing.expectEqualStrings("kept", try tmp.dir.readFileAlloc(io, "x.lock", a, .limited(10)));
    const pipe = try std.fs.path.join(a, &.{ base, "pipe" });
    try makePipe(pipe);
    const began = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    try std.testing.expectError(error.NotRegularFile, openLock(io, pipe, perm));
    try std.testing.expect(std.Io.Timestamp.now(io, .awake).toMilliseconds() - began < 100);
    // A pipe that takes the lock's place after the look: ENXIO, at once.
    try std.testing.expectError(error.NotRegularFile, openLockFd(pipe, perm));
    try std.testing.expect(std.Io.Timestamp.now(io, .awake).toMilliseconds() - began < 100);
    try tmp.dir.symLink(io, "x.lock", "to_lock", .{});
    try std.testing.expectError(error.NotRegularFile, openLock(io, try std.fs.path.join(a, &.{ base, "to_lock" }), perm));
}
