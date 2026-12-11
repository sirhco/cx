//! Embeds model-produced JSON text into a request body only when it is a JSON object.
const std = @import("std");

/// Writes `text` raw if it parses as a JSON object, otherwise `{}`. Text over
/// the 64 KiB parse buffer fails to parse and becomes `{}` (hard cap).
pub fn writeObjectOrEmpty(js: *std.json.Stringify, text: []const u8) !void {
    var fba_buf: [64 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&fba_buf);
    const ok = blk: {
        const v = std.json.parseFromSliceLeaky(std.json.Value, fba.allocator(), text, .{}) catch break :blk false;
        break :blk v == .object;
    };
    if (ok) try js.print("{s}", .{text}) else try js.print("{{}}", .{});
}

test "valid object kept, anything else becomes {}" {
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var js: std.json.Stringify = .{ .writer = &w };
    try js.beginArray();
    try writeObjectOrEmpty(&js, "{\"a\":1}");
    try writeObjectOrEmpty(&js, "[1]");
    try writeObjectOrEmpty(&js, "nope");
    try js.endArray();
    try std.testing.expectEqualStrings("[{\"a\":1},{},{}]", w.buffered());
}
