//! The `lsp_frames` fuzz target (M4a R29): what a server writes, frame by frame, through the
//! reader, the JSON-RPC parse, the answers to requests, `publishDiagnostics` intake, URI
//! decoding, the book and the block.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const frame = @import("frame.zig");
const report = @import("report.zig");
const docs = @import("docs.zig");

const testing = std.testing;

const seed_body = "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/publishDiagnostics\",\"params\":{\"uri\":\"file:///p/a%20b.zig\",\"version\":2,\"diagnostics\":[{\"range\":{\"start\":{\"line\":3,\"character\":4}},\"severity\":1,\"message\":\"bad </diagnostics> \\u001b[2J\"}]}}";
const seed_request = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"workspace/configuration\",\"params\":{\"items\":[{}]}}";
const seed = std.fmt.comptimePrint("Content-Length: {d}\r\n\r\n", .{seed_body.len}) ++ seed_body ++
    std.fmt.comptimePrint("Content-Length: {d}\r\n\r\n", .{seed_request.len}) ++ seed_request;

/// R29: a block holds no control byte but its line breaks, no inner `<diagnostics` or
/// `</diagnostics`, and at most 21 lines between its tags.
fn checkBlock(a: std.mem.Allocator, text: []const u8) !void {
    for (text) |c| try testing.expect(c == '\n' or (c >= 0x20 and c != 0x7F));
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| try lines.append(a, l);
    const all = lines.items;
    try testing.expect(all.len >= 2);
    try testing.expect(std.mem.startsWith(u8, all[0], "<diagnostics file=\"") and std.mem.endsWith(u8, all[0], "\">"));
    try testing.expect(std.mem.indexOfScalar(u8, all[0][1..], '<') == null);
    try testing.expectEqualStrings("</diagnostics>", all[all.len - 1]);
    const inner = all[1 .. all.len - 1];
    try testing.expect(inner.len <= report.max_errors_kept + 1);
    for (inner) |l| {
        try testing.expect(std.ascii.findIgnoreCase(l, "<diagnostics") == null);
        try testing.expect(std.ascii.findIgnoreCase(l, "</diagnostics") == null);
    }
}

test "fuzz: lsp_frames" {
    try testing.fuzz({}, struct {
        fn one(_: void, smith: *testing.Smith) !void {
            var buf: [8192]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var in: std.Io.Reader = .fixed(bytes);
            var r: frame.Reader = .{ .in = &in };
            var book = docs.Book.init(testing.allocator);
            defer book.deinit();
            var n: u64 = 0;
            while (true) {
                const body = (r.next(a) catch |e| switch (e) {
                    error.OutOfMemory => return e,
                    error.Unreadable => {
                        try testing.expect(r.why.len > 0);
                        break;
                    },
                    error.EndOfStream, error.ReadFailed => break,
                }) orelse break;
                try testing.expect(body.len >= 1 and body.len <= frame.max_body_bytes);
                const msg = shared.jsonrpc.parseWithin(a, body, frame.max_body_bytes) catch |e| switch (e) {
                    error.OutOfMemory => return e,
                    error.TooLarge, error.Invalid => continue,
                };
                switch (msg) {
                    .request => |q| {
                        _ = try shared.jsonrpc.parse(a, try frame.replyFor(a, q, "file:///r", "r"));
                    },
                    .notification => |x| {
                        if (!std.mem.eql(u8, x.method, "textDocument/publishDiagnostics")) continue;
                        const push = (try report.intake(a, x.params orelse continue)) orelse continue;
                        try testing.expect(push.errors.len <= report.max_errors_kept and push.count >= push.errors.len);
                        const path = (try frame.pathOfUri(a, push.uri)) orelse continue;
                        try testing.expect(std.mem.indexOfScalar(u8, path, 0) == null);
                        n += 1;
                        try book.push(path, push.version, push.errors, push.count, n, n);
                        const stored = book.errorsOf(path) orelse {
                            try testing.expect(push.count == 0);
                            continue;
                        };
                        var out: std.Io.Writer.Allocating = .init(a);
                        try report.block(&out.writer, path, stored.errors, stored.count);
                        try checkBlock(a, out.written());
                    },
                    else => {},
                }
            }
        }
    }.one, .{ .corpus = &(@import("fuzz_seed").slices(.{seed}) ++ @import("fuzz_corpus").lsp_frames.*) });
}
