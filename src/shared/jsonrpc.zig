//! JSON-RPC 2.0 framing that MCP (cx as a client) and ACP (cx as a server) share (M3c R15): one
//! message parsed, one written. Every message is at most 4 MiB and 128 levels deep.
const std = @import("std");

pub const max_message_bytes = 4 << 20;
/// Past this many levels of arrays and objects a message is invalid: `std.json.Stringify`
/// recurses once per level, and a 64-level schema inside a `tools/list` reply still fits.
pub const max_message_depth = 128;

pub const parse_error: i64 = -32700;
pub const invalid_request: i64 = -32600;
pub const method_not_found: i64 = -32601;
pub const invalid_params: i64 = -32602;
pub const internal_error: i64 = -32603;
/// ACP's "resource not found".
pub const resource_not_found: i64 = -32002;

pub const Request = struct {
    /// The id as JSON text (a string or a number), to answer with.
    id_json: []const u8,
    method: []const u8,
    params: ?std.json.Value,
};
pub const Notification = struct { method: []const u8, params: ?std.json.Value };
pub const Response = struct {
    /// Null when the id is not an integer: not one of cx's requests.
    id: ?i64,
    value: std.json.Value,
};
pub const Failure = struct { id: ?i64, code: i64, message: []const u8 };

pub const Message = union(enum) {
    request: Request,
    notification: Notification,
    result: Response,
    failure: Failure,
};

/// One message. `error.TooLarge` past 4 MiB; `error.Invalid` for anything that is not a JSON-RPC
/// 2.0 request, notification or response, or that is nested past 128 levels.
pub fn parse(a: std.mem.Allocator, bytes: []const u8) error{ OutOfMemory, TooLarge, Invalid }!Message {
    return parseWithin(a, bytes, max_message_bytes);
}

/// `parse` with another size limit: a language server's message may be up to 16 MiB (M4a R14).
pub fn parseWithin(a: std.mem.Allocator, bytes: []const u8, max_bytes: usize) error{ OutOfMemory, TooLarge, Invalid }!Message {
    if (bytes.len > max_bytes) return error.TooLarge;
    // `std.json.Stringify` recurses per level (the id below, schemas and results later).
    if (nestedOver(bytes, max_message_depth)) return error.Invalid;
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{ .duplicate_field_behavior = .use_last }) catch |e|
        return if (e == error.OutOfMemory) error.OutOfMemory else error.Invalid;
    if (v != .object) return error.Invalid;
    const o = v.object;
    const version = o.get("jsonrpc") orelse return error.Invalid;
    if (version != .string or !std.mem.eql(u8, version.string, "2.0")) return error.Invalid;
    const params = o.get("params");
    if (o.get("method")) |m| {
        if (m != .string or m.string.len == 0) return error.Invalid;
        const id = o.get("id") orelse return .{ .notification = .{ .method = m.string, .params = params } };
        if (id != .string and id != .integer) return error.Invalid;
        return .{ .request = .{ .id_json = try std.json.Stringify.valueAlloc(a, id, .{}), .method = m.string, .params = params } };
    }
    const id_value = o.get("id") orelse return error.Invalid;
    const id: ?i64 = if (id_value == .integer) id_value.integer else null;
    if (o.get("result")) |r| return .{ .result = .{ .id = id, .value = r } };
    const e = o.get("error") orelse return error.Invalid;
    if (e != .object) return error.Invalid;
    const code = e.object.get("code") orelse return error.Invalid;
    if (code != .integer) return error.Invalid;
    const message = if (e.object.get("message")) |msg| (if (msg == .string) msg.string else "") else "";
    return .{ .failure = .{ .id = id, .code = code.integer, .message = message } };
}

pub fn request(a: std.mem.Allocator, id: i64, method: []const u8, params_json: ?[]const u8) error{OutOfMemory}![]u8 {
    if (params_json) |p| return std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":{f},\"params\":{s}}}", .{ id, std.json.fmt(method, .{}), p });
    return std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":{f}}}", .{ id, std.json.fmt(method, .{}) });
}

pub fn notification(a: std.mem.Allocator, method: []const u8, params_json: ?[]const u8) error{OutOfMemory}![]u8 {
    if (params_json) |p| return std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"method\":{f},\"params\":{s}}}", .{ std.json.fmt(method, .{}), p });
    return std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"method\":{f}}}", .{std.json.fmt(method, .{})});
}

pub fn response(a: std.mem.Allocator, id_json: []const u8, result_json: []const u8) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{s}}}", .{ id_json, result_json });
}

pub fn errorResponse(a: std.mem.Allocator, id_json: []const u8, code: i64, message: []const u8) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":{d},\"message\":{f}}}}}", .{ id_json, code, std.json.fmt(message, .{}) });
}

/// M3c R13: the code for a line that `parse` refused: -32700 when it is not JSON at all; -32600
/// when it is JSON but not a JSON-RPC 2.0 message, or too large, or too deep.
pub fn refusalCode(gpa: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!i64 {
    if (bytes.len > max_message_bytes or nestedOver(bytes, max_message_depth)) return invalid_request;
    return if (try std.json.validate(gpa, bytes)) invalid_request else parse_error;
}

/// C1 R22: for bytes that `parse` refused, the id's JSON text when they are a request
/// (`jsonrpc` "2.0", a non-empty string `method`, an `id`) whose id is neither a string nor an
/// integer; null for anything else. The caller answers `invalid_request` with a null id, and
/// judges the id's size by the text.
pub fn badIdRequest(a: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!?[]const u8 {
    if (bytes.len > max_message_bytes or nestedOver(bytes, max_message_depth)) return null;
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{ .duplicate_field_behavior = .use_last }) catch |e|
        return if (e == error.OutOfMemory) error.OutOfMemory else null;
    if (v != .object) return null;
    const o = v.object;
    const version = o.get("jsonrpc") orelse return null;
    if (version != .string or !std.mem.eql(u8, version.string, "2.0")) return null;
    const m = o.get("method") orelse return null;
    if (m != .string or m.string.len == 0) return null;
    const id = o.get("id") orelse return null;
    if (id == .string or id == .integer) return null;
    return try std.json.Stringify.valueAlloc(a, id, .{});
}

/// Whether `bytes` opens more than `max` arrays and objects at once. Iterative; brackets inside
/// strings do not count. Bytes that are not JSON give an answer that does not matter: the parser
/// refuses them next.
pub fn nestedOver(bytes: []const u8, max: usize) bool {
    var depth: usize = 0;
    var in_string = false;
    var i: usize = 0;
    while (i < bytes.len) : (i += 1) {
        const c = bytes[i];
        if (in_string) {
            if (c == '\\') {
                i += 1;
            } else if (c == '"') {
                in_string = false;
            }
            continue;
        }
        switch (c) {
            '"' => in_string = true,
            '[', '{' => {
                depth += 1;
                if (depth > max) return true;
            },
            ']', '}' => depth -|= 1,
            else => {},
        }
    }
    return false;
}

const testing = std.testing;
const repeat = @import("fuzz_seed").repeat;

test "M3c R15: the error codes" {
    try testing.expectEqual(@as(i64, -32700), parse_error);
    try testing.expectEqual(@as(i64, -32600), invalid_request);
    try testing.expectEqual(@as(i64, -32601), method_not_found);
    try testing.expectEqual(@as(i64, -32602), invalid_params);
    try testing.expectEqual(@as(i64, -32603), internal_error);
    try testing.expectEqual(@as(i64, -32002), resource_not_found);
}

test "M3c R13: a refused line is -32700 when it is not JSON, else -32600" {
    const gpa = testing.allocator;
    try testing.expectEqual(parse_error, try refusalCode(gpa, "not json"));
    try testing.expectEqual(parse_error, try refusalCode(gpa, "{\"jsonrpc\":"));
    try testing.expectEqual(invalid_request, try refusalCode(gpa, "{}"));
    try testing.expectEqual(invalid_request, try refusalCode(gpa, "[1,2]"));
    try testing.expectEqual(invalid_request, try refusalCode(gpa, "{\"jsonrpc\":\"1.0\",\"id\":1,\"method\":\"m\"}"));
    const deep = repeat("[", 200) ++ repeat("]", 200);
    try testing.expectEqual(invalid_request, try refusalCode(gpa, deep));
    const big = try gpa.alloc(u8, max_message_bytes + 1);
    defer gpa.free(big);
    @memset(big, ' ');
    try testing.expectEqual(invalid_request, try refusalCode(gpa, big));
}

test "M3c R15: nestedOver counts brackets outside strings only" {
    try testing.expect(!nestedOver("[[[]]]", 3));
    try testing.expect(nestedOver("[[[[]]]]", 3));
    try testing.expect(!nestedOver("[\"[[[[[[\"]", 2));
    try testing.expect(!nestedOver("[\"\\\"[[[[\"]", 2));
    try testing.expect(nestedOver("{\"a\":{\"b\":{\"c\":{}}}}", 3));
}

test "M3c R15: parse and the writers round-trip a request, a result and an error" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const req = try parse(a, try request(a, 9, "session/request_permission", "{\"x\":1}"));
    try testing.expectEqualStrings("9", req.request.id_json);
    try testing.expectEqualStrings("session/request_permission", req.request.method);
    const res = try parse(a, try response(a, "9", "{\"ok\":true}"));
    try testing.expectEqual(@as(?i64, 9), res.result.id);
    const err = try parse(a, try errorResponse(a, "null", invalid_request, "bad"));
    try testing.expectEqual(@as(?i64, null), err.failure.id);
    try testing.expectEqual(invalid_request, err.failure.code);
    const note = try parse(a, try notification(a, "session/update", "{}"));
    try testing.expectEqualStrings("session/update", note.notification.method);
}

test "M4a R14: parseWithin takes its own limit, and parse keeps 4 MiB" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head = "{\"jsonrpc\":\"2.0\",\"method\":\"m\",\"params\":\"";
    const msg = try a.alloc(u8, max_message_bytes + 64);
    @memset(msg, 'x');
    @memcpy(msg[0..head.len], head);
    @memcpy(msg[msg.len - 2 ..], "\"}");
    try testing.expectError(error.TooLarge, parse(a, msg));
    const got = try parseWithin(a, msg, 16 << 20);
    try testing.expectEqualStrings("m", got.notification.method);
    try testing.expectError(error.TooLarge, parseWithin(a, msg, msg.len - 1));
    try testing.expectError(error.Invalid, parseWithin(a, "{}", 16 << 20));
}

test "C1 R22: badIdRequest gives the id of a request whose id is not a string or an integer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("1.5", (try badIdRequest(a, "{\"jsonrpc\":\"2.0\",\"id\":1.5,\"method\":\"ping\"}")).?);
    try testing.expectEqualStrings("true", (try badIdRequest(a, "{\"jsonrpc\":\"2.0\",\"id\":true,\"method\":\"m\"}")).?);
    try testing.expectEqualStrings("null", (try badIdRequest(a, "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"m\"}")).?);
    try testing.expectEqualStrings("{}", (try badIdRequest(a, "{\"jsonrpc\":\"2.0\",\"id\":{},\"method\":\"m\"}")).?);
    for ([_][]const u8{
        // Good ids: `parse` takes these.
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"m\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":\"s\",\"method\":\"m\"}",
        // Not requests.
        "{\"jsonrpc\":\"2.0\",\"method\":\"m\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":1.5,\"result\":{}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1.5,\"method\":\"\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":1.5,\"method\":3}",
        "{\"jsonrpc\":\"1.0\",\"id\":1.5,\"method\":\"m\"}",
        "{\"id\":1.5,\"method\":\"m\"}",
        "[1]",
        "not json",
        "",
        "{\"jsonrpc\":\"2.0\",\"id\":" ++ repeat("[", 200) ++ repeat("]", 200) ++ ",\"method\":\"m\"}",
    }) |bytes| {
        errdefer std.debug.print("{s}\n", .{bytes});
        try testing.expect(try badIdRequest(a, bytes) == null);
    }
}
