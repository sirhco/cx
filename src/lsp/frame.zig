//! The wire to a language server (M4a R13–R15): `Content-Length` framing, `file://` URIs, and
//! cx's answers to the requests a server sends. Pure.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const jsonrpc = shared.jsonrpc;

/// R14: a message's header block, and its body.
pub const max_header_bytes = 4096;
pub const max_body_bytes = 16 << 20;
/// The buffer of the reader under `Reader`: a header line longer than this fails as too long.
pub const read_buffer_bytes = 8192;

const bad_length = "a Content-Length that is not a number from 1 to 16 MiB";

pub const Reader = struct {
    in: *std.Io.Reader,
    /// Why the last `next` failed with `error.Unreadable`: the `<what>` of R17's warning.
    why: []const u8 = "",

    pub const Error = error{ OutOfMemory, Unreadable, EndOfStream, ReadFailed };

    /// One message's body, in `a`. Null at a clean end of the output (between messages);
    /// `error.EndOfStream` in the middle of a message.
    pub fn next(r: *Reader, a: std.mem.Allocator) Error!?[]u8 {
        if (r.in.peekByte()) |_| {} else |e| switch (e) {
            error.EndOfStream => return null,
            error.ReadFailed => return error.ReadFailed,
        }
        var total: usize = 0;
        var length: ?usize = null;
        while (true) {
            const raw = r.in.takeDelimiterInclusive('\n') catch |e| switch (e) {
                error.StreamTooLong => return r.unreadable("a header over 4 KiB"),
                error.EndOfStream => return error.EndOfStream,
                error.ReadFailed => return error.ReadFailed,
            };
            total += raw.len;
            if (total > max_header_bytes) return r.unreadable("a header over 4 KiB");
            var line = raw[0 .. raw.len - 1];
            if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
            if (line.len == 0) break;
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse return r.unreadable("a header line without a colon");
            if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, line[0..colon], " \t"), "content-length")) continue;
            if (length != null) return r.unreadable("two Content-Length headers");
            const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (value.len == 0 or value.len > 9) return r.unreadable(bad_length);
            for (value) |c| if (!std.ascii.isDigit(c)) return r.unreadable(bad_length);
            length = std.fmt.parseInt(usize, value, 10) catch return r.unreadable(bad_length);
        }
        const n = length orelse return r.unreadable("a header without Content-Length");
        if (n == 0 or n > max_body_bytes) return r.unreadable(bad_length);
        const body = try a.alloc(u8, n);
        r.in.readSliceAll(body) catch |e| switch (e) {
            error.EndOfStream => return error.EndOfStream,
            error.ReadFailed => return error.ReadFailed,
        };
        return body;
    }

    fn unreadable(r: *Reader, why: []const u8) error{Unreadable} {
        r.why = why;
        return error.Unreadable;
    }
};

/// R14: the frame of `body`. `error.TooLarge` for an empty body or one over 16 MiB.
pub fn encode(a: std.mem.Allocator, body: []const u8) error{ OutOfMemory, TooLarge }![]u8 {
    if (body.len == 0 or body.len > max_body_bytes) return error.TooLarge;
    return std.fmt.allocPrint(a, "Content-Length: {d}\r\n\r\n{s}", .{ body.len, body });
}

/// R15: `file://` and the absolute path, every byte outside `A-Z a-z 0-9 - . _ ~ /` as `%XX`.
pub fn fileUri(a: std.mem.Allocator, path: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "file://");
    for (path) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~' or c == '/') {
            try out.append(a, c);
        } else try out.print(a, "%{X:0>2}", .{c});
    }
    return out.toOwnedSlice(a);
}

/// R15: the path of an incoming URI: `file://` (any case), an empty or `localhost` authority,
/// then the path, percent-decoded. Null for another scheme or host, a query or fragment, a bad
/// escape or a NUL.
pub fn pathOfUri(a: std.mem.Allocator, uri: []const u8) error{OutOfMemory}!?[]u8 {
    const scheme = "file://";
    if (uri.len < scheme.len or !std.ascii.eqlIgnoreCase(uri[0..scheme.len], scheme)) return null;
    const rest = uri[scheme.len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    const host = rest[0..slash];
    if (host.len > 0 and !std.ascii.eqlIgnoreCase(host, "localhost")) return null;
    const raw = rest[slash..];
    if (std.mem.indexOfAny(u8, raw, "?#") != null) return null;
    const out = try a.alloc(u8, raw.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < raw.len) : (n += 1) {
        if (raw[i] != '%') {
            out[n] = raw[i];
            i += 1;
            continue;
        }
        if (i + 2 >= raw.len) return null;
        const hi = std.fmt.charToDigit(raw[i + 1], 16) catch return null;
        const lo = std.fmt.charToDigit(raw[i + 2], 16) catch return null;
        const b = hi * 16 + lo;
        if (b == 0) return null;
        out[n] = b;
        i += 3;
    }
    return out[0..n];
}

pub const Folder = struct { uri: []const u8, name: []const u8 };

/// R13: cx's whole answer to a request from a server: `workspace/configuration` gets one
/// `null` per item; `workspace/workspaceFolders` the root's folder; the capability and progress
/// requests `null`; any other `-32601`.
pub fn replyFor(a: std.mem.Allocator, req: jsonrpc.Request, root_uri: []const u8, root_name: []const u8) error{OutOfMemory}![]u8 {
    const m = req.method;
    if (std.mem.eql(u8, m, "workspace/configuration")) {
        var out: std.ArrayList(u8) = .empty;
        try out.append(a, '[');
        for (0..itemCount(req.params)) |i| try out.appendSlice(a, if (i == 0) "null" else ",null");
        try out.append(a, ']');
        return jsonrpc.response(a, req.id_json, out.items);
    }
    if (std.mem.eql(u8, m, "workspace/workspaceFolders")) {
        const folders = [_]Folder{.{ .uri = root_uri, .name = root_name }};
        return jsonrpc.response(a, req.id_json, try std.json.Stringify.valueAlloc(a, folders, .{}));
    }
    for ([_][]const u8{ "client/registerCapability", "client/unregisterCapability", "window/workDoneProgress/create" }) |x|
        if (std.mem.eql(u8, m, x)) return jsonrpc.response(a, req.id_json, "null");
    return jsonrpc.errorResponse(a, req.id_json, jsonrpc.method_not_found, "method not found");
}

fn itemCount(params: ?std.json.Value) usize {
    const p = params orelse return 0;
    if (p != .object) return 0;
    const items = p.object.get("items") orelse return 0;
    return if (items == .array) items.array.items.len else 0;
}

const testing = std.testing;

test "M4a R14: either line end, other headers, any case, split reads; two frames, then a clean end" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = "Content-Type: application/vscode-jsonrpc\r\ncontent-LENGTH:  2 \r\n\r\n{}" ++ "Content-Length: 3\n\n[1]";
    // One byte per read: headers and bodies arrive split.
    var buf: [read_buffer_bytes]u8 = undefined;
    const calls = [_]std.testing.Reader.Call{.{ .buffer = bytes }};
    var t = std.testing.Reader.init(&buf, &calls);
    t.artificial_limit = .limited(1);
    var r: Reader = .{ .in = &t.interface };
    try testing.expectEqualStrings("{}", (try r.next(a)).?);
    try testing.expectEqualStrings("[1]", (try r.next(a)).?);
    try testing.expectEqual(@as(?[]u8, null), try r.next(a));
}

test "M4a R14: the header and body caps; a missing, doubled or bad length; a short body at the end" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long_header = "X-Pad: " ++ shared.text.repeat("p", 4090) ++ "\r\nContent-Length: 2\r\n\r\n{}";
    const long_line = "X-Pad: " ++ shared.text.repeat("p", 9000) ++ "\r\n";
    for ([_]struct { bytes: []const u8, why: []const u8 }{
        .{ .bytes = long_header, .why = "a header over 4 KiB" },
        .{ .bytes = long_line, .why = "a header over 4 KiB" },
        .{ .bytes = "Content-Type: x\r\n\r\n{}", .why = "a header without Content-Length" },
        .{ .bytes = "Content-Length 2\r\n\r\n{}", .why = "a header line without a colon" },
        .{ .bytes = "Content-Length: 2\r\nContent-Length: 2\r\n\r\n{}", .why = "two Content-Length headers" },
        .{ .bytes = "Content-Length: 0\r\n\r\n", .why = "a Content-Length that is not a number from 1 to 16 MiB" },
        .{ .bytes = "Content-Length: 16777217\r\n\r\n", .why = "a Content-Length that is not a number from 1 to 16 MiB" },
        .{ .bytes = "Content-Length: 12a\r\n\r\n", .why = "a Content-Length that is not a number from 1 to 16 MiB" },
        .{ .bytes = "Content-Length: +5\r\n\r\n", .why = "a Content-Length that is not a number from 1 to 16 MiB" },
        .{ .bytes = "Content-Length: 9999999999\r\n\r\n", .why = "a Content-Length that is not a number from 1 to 16 MiB" },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c.why});
        var in: std.Io.Reader = .fixed(c.bytes);
        var r: Reader = .{ .in = &in };
        try testing.expectError(error.Unreadable, r.next(a));
        try testing.expectEqualStrings(c.why, r.why);
    }
    for ([_][]const u8{ "Content-Length: 5\r\n\r\n{}", "Content-Length: 5\r\n", "Content-Len" }) |bytes| {
        var in: std.Io.Reader = .fixed(bytes);
        var r: Reader = .{ .in = &in };
        try testing.expectError(error.EndOfStream, r.next(a));
    }
    // Exactly 16 MiB is a body.
    const big = try a.alloc(u8, 32 + max_body_bytes);
    const head = try std.fmt.bufPrint(big, "Content-Length: {d}\r\n\r\n", .{max_body_bytes});
    @memset(big[head.len..][0..max_body_bytes], ' ');
    var in: std.Io.Reader = .fixed(big[0 .. head.len + max_body_bytes]);
    var r: Reader = .{ .in = &in };
    try testing.expectEqual(max_body_bytes, (try r.next(a)).?.len);
}

test "M4a R14: encode frames a body, and refuses an empty one or one over 16 MiB" {
    const got = try encode(testing.allocator, "{\"a\":1}");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("Content-Length: 7\r\n\r\n{\"a\":1}", got);
    try testing.expectError(error.TooLarge, encode(testing.allocator, ""));
    const big = try testing.allocator.alloc(u8, max_body_bytes + 1);
    defer testing.allocator.free(big);
    try testing.expectError(error.TooLarge, encode(testing.allocator, big));
}

test "M4a R15: URIs: encoding, decoding, localhost, other schemes and bad escapes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("file:///a%20b/%C3%BC~x_y-z.zig", try fileUri(a, "/a b/ü~x_y-z.zig"));
    try testing.expectEqualStrings("file:///p/%25%3F%23%3A", try fileUri(a, "/p/%?#:"));
    try testing.expectEqualStrings("/a b/ü~x_y-z.zig", (try pathOfUri(a, "file:///a%20b/%C3%BC~x_y-z.zig")).?);
    try testing.expectEqualStrings("/a b", (try pathOfUri(a, "file:///a%20b")).?);
    try testing.expectEqualStrings("/x/y", (try pathOfUri(a, "file://localhost/x/y")).?);
    try testing.expectEqualStrings("/x", (try pathOfUri(a, "FILE://LocalHost/x")).?);
    try testing.expectEqualStrings("/a:b", (try pathOfUri(a, "file:///a%3ab")).?);
    for ([_][]const u8{ "file://host/x", "http:///x", "file:/x", "file:x", "file:///x?y", "file:///x#y", "file:///x%2", "file:///x%zz", "file:///x%+1", "file:///x%00", "file://", "" }) |uri| {
        errdefer std.debug.print("{s}\n", .{uri});
        try testing.expectEqual(@as(?[]u8, null), try pathOfUri(a, uri));
    }
    // Every byte but NUL goes there and back.
    var all: [256]u8 = undefined;
    all[0] = '/';
    for (1..256) |i| all[i] = @intCast(i);
    try testing.expectEqualSlices(u8, &all, (try pathOfUri(a, try fileUri(a, &all))).?);
}

test "M4a R13: the answers to server requests" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ask = struct {
        fn f(al: std.mem.Allocator, body: []const u8) !jsonrpc.Message {
            const req = (try jsonrpc.parse(al, body)).request;
            return jsonrpc.parse(al, try replyFor(al, req, "file:///p/r%20x", "r x"));
        }
    }.f;
    const conf = try ask(a, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"workspace/configuration\",\"params\":{\"items\":[{\"section\":\"a\"},{}]}}");
    try testing.expectEqual(@as(?i64, 7), conf.result.id);
    try testing.expectEqualStrings("[null,null]", try std.json.Stringify.valueAlloc(a, conf.result.value, .{}));
    const none = try ask(a, "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"workspace/configuration\"}");
    try testing.expectEqualStrings("[]", try std.json.Stringify.valueAlloc(a, none.result.value, .{}));
    const folders = try ask(a, "{\"jsonrpc\":\"2.0\",\"id\":\"f\",\"method\":\"workspace/workspaceFolders\"}");
    try testing.expectEqualStrings("[{\"uri\":\"file:///p/r%20x\",\"name\":\"r x\"}]", try std.json.Stringify.valueAlloc(a, folders.result.value, .{}));
    for ([_][]const u8{ "client/registerCapability", "client/unregisterCapability", "window/workDoneProgress/create" }) |m| {
        const got = try ask(a, try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"{s}\",\"params\":{{}}}}", .{m}));
        try testing.expect(got.result.value == .null);
    }
    const other = try ask(a, "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"window/showMessageRequest\",\"params\":{}}");
    try testing.expectEqual(jsonrpc.method_not_found, other.failure.code);
}
