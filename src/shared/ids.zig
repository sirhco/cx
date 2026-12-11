const std = @import("std");

pub fn format(ms: u64, rand: u32, buf: *[20]u8) []const u8 {
    _ = std.fmt.bufPrint(buf, "{x:0>12}{x:0>8}", .{ ms & 0xffff_ffff_ffff, rand }) catch unreachable;
    return buf;
}

pub fn newId(io: std.Io, buf: *[20]u8) []const u8 {
    var r: [4]u8 = undefined;
    io.random(&r);
    const ms: u64 = @intCast(std.Io.Timestamp.now(io, .real).toMilliseconds());
    return format(ms, std.mem.readInt(u32, &r, .little), buf);
}

test "ids sort by time and have fixed width" {
    var a: [20]u8 = undefined;
    var b: [20]u8 = undefined;
    const x = format(1000, 0xffffffff, &a);
    const y = format(1001, 0, &b);
    try std.testing.expectEqual(@as(usize, 20), x.len);
    try std.testing.expect(std.mem.lessThan(u8, x, y));
    try std.testing.expectEqualStrings("0000000003e8ffffffff", x);
}
