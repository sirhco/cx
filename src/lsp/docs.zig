//! One language server's books (M4a R15, R22–R24): the files it was given, in the order of their
//! last giving, at most 256 open; and the errors of its last push per file, at most 1,000 files
//! with their first 20 errors. Its client keeps it under its mutex.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const report = @import("report.zig");

pub const max_open = 256;
pub const max_stored = 1000;

pub const Doc = struct {
    path: []u8,
    /// The last version sent.
    version: i64,
    /// When it was last given (`Book.tick`).
    given: u64,
    /// The read number of its last push, and that push's `version` (R22).
    push_read: u64 = 0,
    push_version: ?i64 = null,
};

pub const Stored = struct {
    errors: []report.Diag,
    count: usize,
    /// The manager's push number: a higher one is more recent (R24).
    seq: u64,
};

/// What `give` says: the version to send, whether it is a `didOpen`, and the file closed to make
/// room (in the caller's allocator).
pub const Given = struct { version: i64, opened: bool, closed: ?[]const u8 = null };

/// What a writer noted for its `didOpen` or `didChange`: the version, and the client's read
/// count just before the write began (R22).
pub const Sent = struct { version: i64, after: u64 };

/// A stored file for R24's "other files", with its push number.
pub const Found = struct { shown: report.Shown, seq: u64 };

pub const Book = struct {
    gpa: std.mem.Allocator,
    docs: std.ArrayList(Doc) = .empty,
    store: std.StringArrayHashMapUnmanaged(Stored) = .empty,
    tick: u64 = 0,

    pub fn init(gpa: std.mem.Allocator) Book {
        return .{ .gpa = gpa };
    }

    pub fn deinit(b: *Book) void {
        for (b.docs.items) |d| b.gpa.free(d.path);
        b.docs.deinit(b.gpa);
        var it = b.store.iterator();
        while (it.next()) |e| b.freeStored(e.key_ptr.*, e.value_ptr.*);
        b.store.deinit(b.gpa);
    }

    /// R15: the next version of `path`, 1 when it opens. Before a 257th open file, the one given
    /// least recently closes; its path comes back in `a`, for a `didClose`.
    pub fn give(b: *Book, a: std.mem.Allocator, path: []const u8) error{OutOfMemory}!Given {
        b.tick += 1;
        if (b.find(path)) |i| {
            const d = &b.docs.items[i];
            d.version += 1;
            d.given = b.tick;
            return .{ .version = d.version, .opened = false };
        }
        try b.docs.ensureUnusedCapacity(b.gpa, 1);
        const own = try b.gpa.dupe(u8, path);
        errdefer b.gpa.free(own);
        var closed: ?[]const u8 = null;
        if (b.docs.items.len >= max_open) {
            var lru: usize = 0;
            for (b.docs.items, 0..) |d, i| if (d.given < b.docs.items[lru].given) {
                lru = i;
            };
            closed = try a.dupe(u8, b.docs.items[lru].path);
            b.gpa.free(b.docs.items[lru].path);
            _ = b.docs.swapRemove(lru);
        }
        b.docs.appendAssumeCapacity(.{ .path = own, .version = 1, .given = b.tick });
        return .{ .version = 1, .opened = true, .closed = closed };
    }

    /// R15: `path` is gone (deleted, or a move's source): its errors go, and it closes. True when
    /// it was open, for a `didClose`.
    pub fn close(b: *Book, path: []const u8) bool {
        if (b.store.fetchSwapRemove(path)) |kv| b.freeStored(kv.key, kv.value);
        const i = b.find(path) orelse return false;
        b.gpa.free(b.docs.items[i].path);
        _ = b.docs.swapRemove(i);
        return true;
    }

    /// R22, R23: a push for `path`, the client's `read`-th, numbered `seq` by the manager. An
    /// empty one forgets the file's errors; a file past the 1,000th is not stored.
    pub fn push(b: *Book, path: []const u8, version: ?i64, errors: []const report.Diag, count: usize, seq: u64, read: u64) error{OutOfMemory}!void {
        if (b.find(path)) |i| {
            b.docs.items[i].push_read = read;
            b.docs.items[i].push_version = version;
        }
        if (count == 0) {
            if (b.store.fetchSwapRemove(path)) |kv| b.freeStored(kv.key, kv.value);
            return;
        }
        const known = b.store.getIndex(path);
        if (known == null and b.store.count() >= max_stored) return;
        const copy = try b.gpa.alloc(report.Diag, errors.len);
        var done: usize = 0;
        errdefer {
            for (copy[0..done]) |d| b.gpa.free(d.message);
            b.gpa.free(copy);
        }
        for (errors, copy) |d, *c| {
            c.* = .{ .line = d.line, .character = d.character, .message = try b.gpa.dupe(u8, d.message) };
            done += 1;
        }
        const value: Stored = .{ .errors = copy, .count = count, .seq = seq };
        if (known) |i| {
            b.freeErrors(b.store.values()[i]);
            b.store.values()[i] = value;
            return;
        }
        const key = try b.gpa.dupe(u8, path);
        errdefer b.gpa.free(key);
        try b.store.put(b.gpa, key, value);
    }

    /// R22: the last push for `path` has a `version` at least the version sent, or has none and
    /// was read after the writer noted `after`, just before its write began (a push read while
    /// the write was still returning counts).
    pub fn fresh(b: *const Book, path: []const u8, s: Sent) bool {
        const i = b.find(path) orelse return false;
        const d = b.docs.items[i];
        if (d.push_version) |v| return v >= s.version;
        return d.push_read > s.after;
    }

    pub fn errorsOf(b: *const Book, path: []const u8) ?Stored {
        return b.store.get(path);
    }

    /// `path`'s stored errors, copied into `a`, with the path as `report.shownPath` gives it.
    pub fn copyOf(b: *const Book, a: std.mem.Allocator, root: []const u8, path: []const u8) error{OutOfMemory}!?report.Shown {
        const s = b.store.get(path) orelse return null;
        return try shownCopy(a, root, path, s);
    }

    /// R24: up to `max` stored files inside `root` and not in `skip`, most recently pushed
    /// first, copied into `a`.
    pub fn others(b: *const Book, a: std.mem.Allocator, root: []const u8, skip: []const []const u8, max: usize) error{OutOfMemory}![]Found {
        var picks: std.ArrayList(usize) = .empty;
        next: for (b.store.keys(), 0..) |k, i| {
            if (!shared.paths.below(k, root)) continue;
            for (skip) |s| if (std.mem.eql(u8, s, k)) continue :next;
            try picks.append(a, i);
        }
        const values: []const Stored = b.store.values();
        std.mem.sort(usize, picks.items, values, newer);
        const out = try a.alloc(Found, @min(max, picks.items.len));
        for (out, picks.items[0..out.len]) |*o, i| o.* = .{ .shown = try shownCopy(a, root, b.store.keys()[i], values[i]), .seq = values[i].seq };
        return out;
    }

    fn newer(values: []const Stored, x: usize, y: usize) bool {
        return values[x].seq > values[y].seq;
    }

    fn find(b: *const Book, path: []const u8) ?usize {
        for (b.docs.items, 0..) |d, i| if (std.mem.eql(u8, d.path, path)) return i;
        return null;
    }

    fn freeStored(b: *Book, key: []const u8, s: Stored) void {
        b.gpa.free(key);
        b.freeErrors(s);
    }

    fn freeErrors(b: *Book, s: Stored) void {
        for (s.errors) |d| b.gpa.free(d.message);
        b.gpa.free(s.errors);
    }
};

fn shownCopy(a: std.mem.Allocator, root: []const u8, path: []const u8, s: Stored) error{OutOfMemory}!report.Shown {
    const errors = try a.alloc(report.Diag, s.errors.len);
    for (s.errors, errors) |d, *c| c.* = .{ .line = d.line, .character = d.character, .message = try a.dupe(u8, d.message) };
    return .{ .path = try a.dupe(u8, report.shownPath(root, path)), .errors = errors, .count = s.count };
}

const testing = std.testing;

const one_error = [_]report.Diag{.{ .line = 1, .character = 2, .message = "bad" }};

test "M4a R15: versions count from 1; before a 257th file the one given least recently closes; gone files close" {
    var b = Book.init(testing.allocator);
    defer b.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const first = try b.give(a, "/p/f0");
    try testing.expect(first.opened and first.version == 1 and first.closed == null);
    const again = try b.give(a, "/p/f0");
    try testing.expect(!again.opened and again.version == 2);
    for (1..max_open) |i| _ = try b.give(a, try std.fmt.allocPrint(a, "/p/f{d}", .{i}));
    _ = try b.give(a, "/p/f0"); // f1 is now the least recently given
    const more = try b.give(a, "/p/new");
    try testing.expect(more.opened);
    try testing.expectEqualStrings("/p/f1", more.closed.?);
    try testing.expectEqual(@as(usize, max_open), b.docs.items.len);
    try testing.expect(b.close("/p/f0"));
    try testing.expect(!b.close("/p/f0"));
    try testing.expect(!b.close("/p/never"));
}

test "M4a R22: a push is fresh when read after the write, with no version or one at least the sent" {
    var b = Book.init(testing.allocator);
    defer b.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    _ = try b.give(arena.allocator(), "/p/a");
    const sent: Sent = .{ .version = 2, .after = 5 };
    try testing.expect(!b.fresh("/p/a", sent));
    try b.push("/p/a", null, &one_error, 1, 1, 5);
    try testing.expect(!b.fresh("/p/a", sent)); // read before the write ended
    try b.push("/p/a", 1, &one_error, 1, 2, 6);
    try testing.expect(!b.fresh("/p/a", sent)); // an older version
    try b.push("/p/a", 2, &one_error, 1, 3, 4);
    try testing.expect(b.fresh("/p/a", sent)); // its version says it is newer than the write
    try b.push("/p/a", null, &.{}, 0, 4, 8);
    try testing.expect(b.fresh("/p/a", sent));
    try testing.expect(b.errorsOf("/p/a") == null); // an empty push forgets the errors
    try testing.expect(!b.fresh("/p/other", sent));
}

test "M4a R23: errors of at most 1,000 files are kept; a further file's push is dropped; a gone file's errors go" {
    var b = Book.init(testing.allocator);
    defer b.deinit();
    var buf: [32]u8 = undefined;
    for (0..max_stored) |i| try b.push(try std.fmt.bufPrint(&buf, "/p/f{d}", .{i}), null, &one_error, 1, i + 1, i + 1);
    try b.push("/p/over", null, &one_error, 1, 5000, 5000);
    try testing.expect(b.errorsOf("/p/over") == null);
    // A known file's push still replaces its errors.
    const two = [_]report.Diag{ .{ .line = 0, .character = 0, .message = "x" }, .{ .line = 3, .character = 0, .message = "y" } };
    try b.push("/p/f0", 9, &two, 7, 5001, 5001);
    try testing.expectEqual(@as(usize, 7), b.errorsOf("/p/f0").?.count);
    try testing.expectEqualStrings("y", b.errorsOf("/p/f0").?.errors[1].message);
    // An empty push makes room.
    try b.push("/p/f1", null, &.{}, 0, 5002, 5002);
    try b.push("/p/over", null, &one_error, 1, 5003, 5003);
    try testing.expect(b.errorsOf("/p/over") != null);
    try testing.expect(!b.close("/p/over")); // never given, but its errors go
    try testing.expect(b.errorsOf("/p/over") == null);
}

test "M4a R24: other files: inside the root, not skipped, most recently pushed first, at most max" {
    var b = Book.init(testing.allocator);
    defer b.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try b.push("/r/a.zig", null, &one_error, 1, 10, 1);
    try b.push("/r/b.zig", null, &one_error, 1, 30, 2);
    try b.push("/r/c.zig", null, &one_error, 1, 20, 3);
    try b.push("/elsewhere/d.zig", null, &one_error, 1, 40, 4);
    try b.push("/r/written.zig", null, &one_error, 1, 50, 5);
    const got = try b.others(a, "/r", &.{"/r/written.zig"}, 2);
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqualStrings("b.zig", got[0].shown.path);
    try testing.expectEqual(@as(u64, 30), got[0].seq);
    try testing.expectEqualStrings("c.zig", got[1].shown.path);
    const mine = (try b.copyOf(a, "/r", "/r/written.zig")).?;
    try testing.expectEqualStrings("written.zig", mine.path);
    try testing.expectEqualStrings("bad", mine.errors[0].message);
    try testing.expect(try b.copyOf(a, "/r", "/r/none.zig") == null);
}
