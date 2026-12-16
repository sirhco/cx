//! JSON-RPC 2.0 as MCP uses it (M3a R10, R11, R15, R19): what cx sends, what it reads, and the
//! shapes of `initialize` and `tools/list` results. Every message is at most 4 MiB (R30).
const std = @import("std");
const content = @import("content.zig");

pub const max_message_bytes = 4 << 20;
/// Past this many levels of arrays and objects a message is invalid: `std.json.Stringify`
/// recurses once per level, and a 64-level schema inside a `tools/list` reply still fits.
pub const max_message_depth = 128;
pub const protocol_version = "2025-06-18";
pub const accepted_versions = [_][]const u8{ "2025-06-18", "2025-03-26", "2024-11-05" };
pub const method_not_found: i64 = -32601;
/// The version cx reports in `clientInfo`.
pub const client_version = "0.1.0";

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
    if (bytes.len > max_message_bytes) return error.TooLarge;
    // `std.json.Stringify` recurses per level (the id below, schemas and results later).
    if (content.nestedOver(bytes, max_message_depth)) return error.Invalid;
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

/// R10: `initialize`'s params: the version, no capabilities, and who cx is.
pub fn initializeParams(a: std.mem.Allocator, version: []const u8) error{OutOfMemory}![]u8 {
    return std.fmt.allocPrint(a, "{{\"protocolVersion\":{f},\"capabilities\":{{}},\"clientInfo\":{{\"name\":\"cx\",\"version\":\"{s}\"}}}}", .{ std.json.fmt(version, .{}), client_version });
}

pub const Initialized = struct {
    /// One of `accepted_versions`.
    version: []const u8,
    /// As the server sent it; "" when none.
    instructions: []const u8,
};

pub fn parseInitialize(v: std.json.Value) error{ Invalid, UnsupportedVersion }!Initialized {
    if (v != .object) return error.Invalid;
    const ver = v.object.get("protocolVersion") orelse return error.Invalid;
    if (ver != .string) return error.Invalid;
    const known = for (accepted_versions) |k| {
        if (std.mem.eql(u8, k, ver.string)) break k;
    } else return error.UnsupportedVersion;
    const instructions = if (v.object.get("instructions")) |i| (if (i == .string) i.string else "") else "";
    return .{ .version = known, .instructions = instructions };
}

pub const RawTool = struct {
    /// "" when the entry is not an object or has no string name.
    name: []const u8,
    description: []const u8 = "",
    schema: ?std.json.Value = null,
};

pub const Page = struct { tools: []const RawTool, next_cursor: ?[]const u8 };

/// R11: one `tools/list` result.
pub fn parseToolsPage(a: std.mem.Allocator, v: std.json.Value) error{ OutOfMemory, Invalid }!Page {
    if (v != .object) return error.Invalid;
    const list = v.object.get("tools") orelse return error.Invalid;
    if (list != .array) return error.Invalid;
    const tools = try a.alloc(RawTool, list.array.items.len);
    for (list.array.items, tools) |item, *t| {
        t.* = .{ .name = "" };
        if (item != .object) continue;
        if (stringField(item.object, "name")) |n| t.name = n;
        if (stringField(item.object, "description")) |d| t.description = d;
        t.schema = item.object.get("inputSchema");
    }
    return .{ .tools = tools, .next_cursor = stringField(v.object, "nextCursor") };
}

fn stringField(o: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = o.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

/// R15: 1–1,024 bytes, each 0x21–0x7E (no space, no control, nothing that could end a header).
pub fn checkSessionId(id: []const u8) bool {
    if (id.len == 0 or id.len > 1024) return false;
    for (id) |c| if (c < 0x21 or c > 0x7e) return false;
    return true;
}

pub const ReplyKind = enum { json, sse, other };

/// R15: a reply is JSON or an SSE stream, by its `Content-Type` (parameters ignored).
pub fn replyKind(content_type: []const u8) ReplyKind {
    const media = std.mem.trim(u8, content_type[0 .. std.mem.indexOfScalar(u8, content_type, ';') orelse content_type.len], " \t");
    if (std.ascii.eqlIgnoreCase(media, "application/json")) return .json;
    if (std.ascii.eqlIgnoreCase(media, "text/event-stream")) return .sse;
    return .other;
}

const testing = std.testing;
const repeat = @import("fuzz_seed").repeat;

test "JSON-RPC: requests, notifications, results and errors; anything else is invalid; 4 MiB + 1 is too large" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const req = try parse(a, "{\"jsonrpc\":\"2.0\",\"id\":\"r-1\",\"method\":\"ping\"}");
    try testing.expectEqualStrings("\"r-1\"", req.request.id_json);
    try testing.expectEqualStrings("ping", req.request.method);
    const num = try parse(a, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"sampling/createMessage\",\"params\":{}}");
    try testing.expectEqualStrings("7", num.request.id_json);
    try testing.expect(num.request.params != null);
    const note = try parse(a, "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"}");
    try testing.expectEqualStrings("notifications/tools/list_changed", note.notification.method);
    const res = try parse(a, "{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"x\":1}}");
    try testing.expectEqual(@as(?i64, 3), res.result.id);
    const odd = try parse(a, "{\"jsonrpc\":\"2.0\",\"id\":\"3\",\"result\":{}}");
    try testing.expectEqual(@as(?i64, null), odd.result.id);
    const err = try parse(a, "{\"jsonrpc\":\"2.0\",\"id\":4,\"error\":{\"code\":-32602,\"message\":\"bad args\"}}");
    try testing.expectEqual(@as(i64, -32602), err.failure.code);
    try testing.expectEqualStrings("bad args", err.failure.message);
    for ([_][]const u8{ "", "[]", "1", "{}", "{\"jsonrpc\":\"1.0\",\"id\":1,\"result\":{}}", "{\"jsonrpc\":\"2.0\",\"id\":1}", "{\"jsonrpc\":\"2.0\",\"method\":3}", "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":\"x\"}}", "{\"jsonrpc\":\"2.0\",\"id\":{},\"method\":\"m\"}", "not json" }) |bad| {
        errdefer std.debug.print("{s}\n", .{bad});
        try testing.expectError(error.Invalid, parse(a, bad));
    }
    const big = try a.alloc(u8, max_message_bytes + 1);
    @memset(big, ' ');
    try testing.expectError(error.TooLarge, parse(a, big));
}

test "R30: a message nested past 128 levels is invalid before it is parsed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":";
    _ = try parse(a, head ++ repeat("[", 127) ++ repeat("]", 127) ++ "}");
    try testing.expectError(error.Invalid, parse(a, head ++ repeat("[", 128) ++ repeat("]", 128) ++ "}"));
    try testing.expectError(error.Invalid, parse(a, head ++ repeat("[", 300) ++ repeat("]", 300) ++ "}"));
    try testing.expectError(error.Invalid, parse(a, "{\"jsonrpc\":\"2.0\",\"id\":" ++ repeat("[", 300) ++ repeat("]", 300) ++ ",\"method\":\"m\"}"));
}

test "JSON-RPC: what cx sends" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\",\"params\":{\"cursor\":\"c\"}}", try request(a, 1, "tools/list", "{\"cursor\":\"c\"}"));
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"ping\"}", try request(a, 2, "ping", null));
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}", try notification(a, "notifications/initialized", null));
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":\"r-1\",\"result\":{}}", try response(a, "\"r-1\"", "{}"));
    try testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":7,\"error\":{\"code\":-32601,\"message\":\"Method not found\"}}", try errorResponse(a, "7", method_not_found, "Method not found"));
    const init = try initializeParams(a, protocol_version);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, init, .{});
    try testing.expectEqualStrings("2025-06-18", v.object.get("protocolVersion").?.string);
    try testing.expectEqualStrings("cx", v.object.get("clientInfo").?.object.get("name").?.string);
    try testing.expectEqual(@as(usize, 0), v.object.get("capabilities").?.object.count());
}

test "R10: initialize accepts three protocol versions and keeps the instructions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (accepted_versions) |ver| {
        const text = try std.fmt.allocPrint(a, "{{\"protocolVersion\":\"{s}\",\"capabilities\":{{}},\"serverInfo\":{{\"name\":\"f\"}},\"instructions\":\"Use it.\"}}", .{ver});
        const got = try parseInitialize(try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}));
        try testing.expectEqualStrings(ver, got.version);
        try testing.expectEqualStrings("Use it.", got.instructions);
    }
    try testing.expectError(error.UnsupportedVersion, parseInitialize(try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"protocolVersion\":\"1999-01-01\"}", .{})));
    try testing.expectError(error.Invalid, parseInitialize(try std.json.parseFromSliceLeaky(std.json.Value, a, "[]", .{})));
}

test "R11: a tools/list page gives its tools, with empty names for entries that are not objects, and its cursor" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const page = try parseToolsPage(a, try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"tools\":[{\"name\":\"echo\",\"description\":\"E\",\"inputSchema\":{\"type\":\"object\"}},3,{\"name\":\"x\"}],\"nextCursor\":\"p2\"}", .{}));
    try testing.expectEqual(@as(usize, 3), page.tools.len);
    try testing.expectEqualStrings("echo", page.tools[0].name);
    try testing.expect(page.tools[0].schema != null);
    try testing.expectEqualStrings("", page.tools[1].name);
    try testing.expectEqual(@as(?std.json.Value, null), page.tools[2].schema);
    try testing.expectEqualStrings("p2", page.next_cursor.?);
    const last = try parseToolsPage(a, try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"tools\":[]}", .{}));
    try testing.expectEqual(@as(?[]const u8, null), last.next_cursor);
    try testing.expectError(error.Invalid, parseToolsPage(a, try std.json.parseFromSliceLeaky(std.json.Value, a, "{}", .{})));
}

test "R15: session ids are 1–1,024 bytes of 0x21–0x7E; replies are JSON or SSE by Content-Type" {
    try testing.expect(checkSessionId("abc-123_XYZ.~!"));
    try testing.expect(checkSessionId(repeat("x", 1024)));
    for ([_][]const u8{ "", "a b", "a\nb", "a\rb", "\x00", "é", repeat("x", 1025) }) |bad| try testing.expect(!checkSessionId(bad));
    try testing.expectEqual(ReplyKind.json, replyKind("application/json"));
    try testing.expectEqual(ReplyKind.json, replyKind("Application/JSON; charset=utf-8"));
    try testing.expectEqual(ReplyKind.sse, replyKind("text/event-stream"));
    try testing.expectEqual(ReplyKind.other, replyKind("text/html"));
    try testing.expectEqual(ReplyKind.other, replyKind(""));
}

test "fuzz: mcp_messages" {
    try testing.fuzz({}, struct {
        fn one(_: void, smith: *testing.Smith) !void {
            var buf: [4096]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            _ = checkSessionId(bytes);
            _ = replyKind(bytes);
            const m = parse(a, bytes) catch |e| return testing.expect(e == error.Invalid);
            switch (m) {
                .request => |r| {
                    try testing.expect(r.method.len > 0);
                    const back = try response(a, r.id_json, "{}");
                    _ = try parse(a, back);
                },
                .notification => |n| try testing.expect(n.method.len > 0),
                .result => |r| {
                    _ = parseInitialize(r.value) catch {};
                    _ = parseToolsPage(a, r.value) catch {};
                    _ = content.callResult(a, r.value) catch {};
                },
                .failure => |f| _ = f.code,
            }
        }
    }.one, .{ .corpus = &(@import("fuzz_seed").slices(.{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-06-18\",\"instructions\":\"i\",\"tools\":[{\"name\":\"a\",\"inputSchema\":{\"type\":\"object\"}}],\"nextCursor\":\"c\",\"content\":[{\"type\":\"text\",\"text\":\"t\"}]}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"content\":[],\"structuredContent\":" ++ repeat("[", 120) ++ repeat("]", 120) ++ "}}",
    }) ++ @import("fuzz_corpus").mcp_messages.*) });
}
