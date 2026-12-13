//! Remembers what the model has read, so `write`/`edit` can refuse to overwrite a file the
//! model never read or that changed on disk since. Stores a SHA-256 of each file's full
//! content, keyed by its absolute normalized path. Safe for concurrent tool calls.
const std = @import("std");
const regular_file = @import("../shared/shared.zig").regular_file;

const Sha256 = std.crypto.hash.sha2.Sha256;

/// Largest file content hashed, in bytes: the `read` tool's limit. A file at or above it
/// cannot have been recorded, so `check` reports it as changed without reading it all.
pub const max_file_bytes = 10 << 20;
/// Most paths remembered. Past it, an arbitrary entry is forgotten (the model re-reads).
pub const max_entries = 10_000;

pub const ReadTracker = struct {
    gpa: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    /// Keys are owned by `gpa`.
    map: std.StringHashMapUnmanaged([Sha256.digest_length]u8) = .empty,

    pub fn init(gpa: std.mem.Allocator) ReadTracker {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *ReadTracker) void {
        var it = self.map.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        self.map.deinit(self.gpa);
        self.* = undefined;
    }

    /// Records that `abs_path` was read (or written) with full content `bytes`.
    pub fn record(self: *ReadTracker, io: std.Io, abs_path: []const u8, bytes: []const u8) !void {
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(bytes, &digest, .{});
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.map.getPtr(abs_path)) |v| {
            v.* = digest;
            return;
        }
        if (self.map.count() >= max_entries) {
            var it = self.map.iterator();
            const victim = it.next().?.key_ptr.*;
            _ = self.map.remove(victim);
            self.gpa.free(victim);
        }
        const key = try self.gpa.dupe(u8, abs_path);
        errdefer self.gpa.free(key);
        try self.map.put(self.gpa, key, digest);
    }

    /// `error.NotRead` if `abs_path` was never recorded; `error.ChangedSinceRead` if its
    /// current content (read with the same 10 MiB cap) hashes differently, or it is gone.
    /// `error.NotRegularFile` if something else that is no directory is there now.
    pub fn check(self: *ReadTracker, io: std.Io, abs_path: []const u8) !void {
        const want = self.lookup(io, abs_path) orelse return error.NotRead;
        var file = regular_file.open(io, abs_path, .{}) catch |e| switch (e) {
            error.FileNotFound => return error.ChangedSinceRead,
            else => return e,
        };
        defer file.close(io);
        var h = Sha256.init(.{});
        var buf: [16 << 10]u8 = undefined;
        var total: usize = 0;
        while (true) {
            const n = file.readStreaming(io, &.{&buf}) catch |e| switch (e) {
                error.EndOfStream => break,
                else => return e,
            };
            total += n;
            if (total >= max_file_bytes) return error.ChangedSinceRead;
            h.update(buf[0..n]);
        }
        if (!std.mem.eql(u8, &h.finalResult(), &want)) return error.ChangedSinceRead;
    }

    /// Like `check`, comparing against `bytes` the caller already read from `abs_path`.
    pub fn checkContent(self: *ReadTracker, io: std.Io, abs_path: []const u8, bytes: []const u8) !void {
        const want = self.lookup(io, abs_path) orelse return error.NotRead;
        var digest: [Sha256.digest_length]u8 = undefined;
        Sha256.hash(bytes, &digest, .{});
        if (!std.mem.eql(u8, &digest, &want)) return error.ChangedSinceRead;
    }

    fn lookup(self: *ReadTracker, io: std.Io, abs_path: []const u8) ?[Sha256.digest_length]u8 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.map.get(abs_path);
    }
};

test "record, check, and change detection" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(base);
    const path = try std.fs.path.join(std.testing.allocator, &.{ base, "f.txt" });
    defer std.testing.allocator.free(path);
    try tmp.dir.writeFile(io, .{ .sub_path = "f.txt", .data = "one" });

    var t = ReadTracker.init(std.testing.allocator);
    defer t.deinit();
    try std.testing.expectError(error.NotRead, t.check(io, path));
    try t.record(io, path, "one");
    try t.check(io, path);
    try t.checkContent(io, path, "one");
    try tmp.dir.writeFile(io, .{ .sub_path = "f.txt", .data = "two" });
    try std.testing.expectError(error.ChangedSinceRead, t.check(io, path));
    try std.testing.expectError(error.ChangedSinceRead, t.checkContent(io, path, "two"));
    try t.record(io, path, "two");
    try t.check(io, path);
    try tmp.dir.deleteFile(io, "f.txt");
    try std.testing.expectError(error.ChangedSinceRead, t.check(io, path));
}

test "the entry cap forgets old paths instead of growing" {
    const io = std.testing.io;
    var t = ReadTracker.init(std.testing.allocator);
    defer t.deinit();
    var name: [32]u8 = undefined;
    for (0..max_entries + 5) |i| try t.record(io, try std.fmt.bufPrint(&name, "/p/{d}", .{i}), "x");
    try std.testing.expectEqual(@as(usize, max_entries), t.map.count());
}
