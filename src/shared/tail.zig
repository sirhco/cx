//! The last bytes of a stream (M4b-1 R13): a ring buffer of a fixed size. What does not fit is
//! dropped from the front and counted.
const std = @import("std");

pub const Tail = struct {
    buf: []u8,
    start: usize = 0,
    len: usize = 0,
    /// Bytes dropped from the front so far.
    dropped: u64 = 0,

    pub fn init(gpa: std.mem.Allocator, cap: usize) error{OutOfMemory}!Tail {
        std.debug.assert(cap > 0);
        return .{ .buf = try gpa.alloc(u8, cap) };
    }

    pub fn deinit(t: *Tail, gpa: std.mem.Allocator) void {
        gpa.free(t.buf);
        t.* = undefined;
    }

    pub fn write(t: *Tail, bytes: []const u8) void {
        const cap = t.buf.len;
        if (bytes.len >= cap) {
            t.dropped += t.len + (bytes.len - cap);
            @memcpy(t.buf, bytes[bytes.len - cap ..]);
            t.start = 0;
            t.len = cap;
            return;
        }
        const room = cap - t.len;
        if (bytes.len > room) {
            const drop = bytes.len - room;
            t.start = (t.start + drop) % cap;
            t.len -= drop;
            t.dropped += drop;
        }
        const at = (t.start + t.len) % cap;
        const first = @min(bytes.len, cap - at);
        @memcpy(t.buf[at..][0..first], bytes[0..first]);
        @memcpy(t.buf[0 .. bytes.len - first], bytes[first..]);
        t.len += bytes.len;
    }

    /// The kept bytes in order. Caller owns them.
    pub fn toOwned(t: *const Tail, gpa: std.mem.Allocator) error{OutOfMemory}![]u8 {
        const out = try gpa.alloc(u8, t.len);
        const first = @min(t.len, t.buf.len - t.start);
        @memcpy(out[0..first], t.buf[t.start..][0..first]);
        @memcpy(out[first..], t.buf[0 .. t.len - first]);
        return out;
    }
};

const testing = std.testing;

fn expectTail(t: *const Tail, want: []const u8) !void {
    const got = try t.toOwned(testing.allocator);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
}

test "M4b-1 R13: the tail keeps the last bytes across the wrap and counts what it dropped" {
    var t = try Tail.init(testing.allocator, 8);
    defer t.deinit(testing.allocator);
    try expectTail(&t, "");
    t.write("abc");
    try expectTail(&t, "abc");
    t.write("defgh");
    try expectTail(&t, "abcdefgh");
    try testing.expectEqual(@as(u64, 0), t.dropped);
    t.write("ij");
    try expectTail(&t, "cdefghij");
    try testing.expectEqual(@as(u64, 2), t.dropped);
    // Across the end of the buffer, more than once.
    t.write("klmno");
    try expectTail(&t, "hijklmno");
    t.write("0123456789ABCDEF");
    try expectTail(&t, "89ABCDEF");
    try testing.expectEqual(@as(u64, 2 + 5 + 16), t.dropped);
    t.write("");
    try expectTail(&t, "89ABCDEF");
}

test "M4b-1 R13: a write as large as the buffer replaces it" {
    var t = try Tail.init(testing.allocator, 4);
    defer t.deinit(testing.allocator);
    t.write("ab");
    t.write("wxyz");
    try expectTail(&t, "wxyz");
    try testing.expectEqual(@as(u64, 2), t.dropped);
}
