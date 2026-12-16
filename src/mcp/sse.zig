// Ported from vercel-labs/fx src/mcp/protocol/sse.zig (Apache-2.0).
//! Server-Sent Events, the parts MCP uses (M3a R15, R16): `data` lines joined into one event,
//! which a blank line ends; the `event` field, the event's name ("message" when it has none);
//! the `id` field, which sets the stream's last event id; and `retry`, the reconnection time.
//! Comments (lines starting with `:`) are ignored. An event's data is at most 4 MiB.
//! The caller reads each line, without its ending, onto the end of the event's buffer
//! (`readLine`), which it owns, so a large event is read into one buffer once.
//! `endpointUrl` resolves the 2024-11-05 transport's `endpoint` event and keeps the origin.
const std = @import("std");

/// The most data one event may hold (R30).
pub const max_event_bytes = 4 << 20;
/// The most a buffer that `readLine` fills may hold: an event's data and the line after it.
pub const max_line_bytes = max_event_bytes + 64;
/// The most of an event's name that is kept.
const max_name_bytes = 64;

pub const Error = error{ OutOfMemory, TooLarge };

/// One dispatched event. `name` and `id` are valid until the next call.
pub const Event = struct {
    /// The joined `data` lines, the event's buffer; null when it had none.
    data: ?[]const u8,
    /// The `event` field, or "message" when the event had none.
    name: []const u8,
    /// The stream's last event id, when this event set it.
    id: ?[]const u8,
    /// The reconnection time, when this event set it.
    retry_ms: ?u32,
};

pub const Parser = struct {
    last_id: std.ArrayList(u8) = .empty,
    name: std.ArrayList(u8) = .empty,
    has_data: bool = false,
    set_id: bool = false,
    set_name: bool = false,
    retry_ms: ?u32 = null,

    pub fn deinit(p: *Parser, gpa: std.mem.Allocator) void {
        p.last_id.deinit(gpa);
        p.name.deinit(gpa);
    }

    /// Takes the line at the end of `buf`, from `mark`. A data line's value
    /// stays there, after a LF when data came before, so `buf` holds the
    /// event's data and nothing else; any other line is read and cut off.
    /// What is cut is wiped, so `buf` holds nothing past its items that it
    /// didn't before: an event can quote a credential.
    /// An empty line ends the event: when it carried data, an id, or a
    /// retry, returns it, its data `buf`'s items, which the caller then takes
    /// or clears. Data past `max_event_bytes` is `error.TooLarge`.
    pub fn line(p: *Parser, gpa: std.mem.Allocator, buf: *std.ArrayList(u8), mark: usize) Error!?Event {
        const text = buf.items[mark..];
        if (text.len == 0) {
            defer p.set_name = false;
            if (!p.has_data and !p.set_id and p.retry_ms == null) return null;
            const event: Event = .{
                .data = if (p.has_data) buf.items else null,
                .name = if (p.set_name) p.name.items else "message",
                .id = if (p.set_id) p.last_id.items else null,
                .retry_ms = p.retry_ms,
            };
            p.has_data = false;
            p.set_id = false;
            p.retry_ms = null;
            return event;
        }
        const colon = std.mem.indexOfScalar(u8, text, ':');
        const field = text[0 .. colon orelse text.len];
        var start = if (colon) |c| c + 1 else text.len;
        if (start < text.len and text[start] == ' ') start += 1;
        if (text[0] != ':' and std.mem.eql(u8, field, "data")) {
            const len = text.len - start;
            const at = mark + @intFromBool(p.has_data);
            if (p.has_data) buf.items[mark] = '\n';
            @memmove(buf.items[at..][0..len], buf.items[mark + start ..][0..len]);
            std.crypto.secureZero(u8, buf.items[at + len ..]);
            buf.shrinkRetainingCapacity(at + len);
            p.has_data = true;
            if (buf.items.len > max_event_bytes) return error.TooLarge;
            return null;
        }
        defer {
            std.crypto.secureZero(u8, buf.items[mark..]);
            buf.shrinkRetainingCapacity(mark);
        }
        if (text[0] == ':') return null;
        const value = text[start..];
        if (std.mem.eql(u8, field, "id")) {
            // The SSE standard ignores an id containing NUL.
            if (std.mem.indexOfScalar(u8, value, 0) != null) return null;
            p.last_id.clearRetainingCapacity();
            try p.last_id.appendSlice(gpa, value);
            p.set_id = true;
        } else if (std.mem.eql(u8, field, "event")) {
            p.name.clearRetainingCapacity();
            try p.name.appendSlice(gpa, value[0..@min(value.len, max_name_bytes)]);
            p.set_name = true;
        } else if (std.mem.eql(u8, field, "retry")) {
            // Only ASCII digits count; larger values saturate.
            if (value.len == 0) return null;
            var ms: u32 = 0;
            for (value) |c| {
                if (c < '0' or c > '9') return null;
                ms = std.math.mul(u32, ms, 10) catch std.math.maxInt(u32);
                ms = std.math.add(u32, ms, c - '0') catch std.math.maxInt(u32);
            }
            p.retry_ms = ms;
        }
        return null;
    }
};

pub const ReadError = error{ ReadFailed, OutOfMemory, TooLarge };

/// Reads the next line onto the end of `buf`, without its LF (or CRLF), and returns where it
/// starts; null at the end of the stream. A last line without a LF counts. `buf` never grows
/// past `max_line_bytes`.
pub fn readLine(r: *std.Io.Reader, gpa: std.mem.Allocator, buf: *std.ArrayList(u8)) ReadError!?usize {
    const mark = buf.items.len;
    var any = false;
    while (true) {
        const got = r.peekGreedy(1) catch |e| switch (e) {
            error.EndOfStream => break,
            error.ReadFailed => return error.ReadFailed,
        };
        any = true;
        const lf = std.mem.indexOfScalar(u8, got, '\n');
        const part = got[0 .. lf orelse got.len];
        if (buf.items.len + part.len > max_line_bytes) return error.TooLarge;
        try buf.appendSlice(gpa, part);
        r.toss(part.len + @intFromBool(lf != null));
        if (lf != null) break;
    }
    if (!any) return null;
    if (buf.items.len > mark and buf.items[buf.items.len - 1] == '\r') buf.shrinkRetainingCapacity(buf.items.len - 1);
    return mark;
}

pub const EndpointError = error{ OutOfMemory, Invalid, OtherOrigin };

/// R16: the `endpoint` event's data resolved against `base`, without a fragment. It must keep
/// `base`'s scheme, host and port (a missing port is the scheme's usual one) and carry no user
/// name or password: else `error.OtherOrigin`.
pub fn endpointUrl(a: std.mem.Allocator, base: []const u8, data: []const u8) EndpointError![]const u8 {
    const text = std.mem.trim(u8, data, " \t\r\n");
    if (text.len == 0 or text.len > 4096) return error.Invalid;
    // Only visible ASCII: no space, control character or byte past 0x7E reaches a request line.
    for (text) |c| if (c < 0x21 or c > 0x7e) return error.Invalid;
    const base_uri = std.Uri.parse(base) catch return error.Invalid;
    const aux = try a.alloc(u8, 2 * text.len + base.len + 16);
    @memcpy(aux[0..text.len], text);
    var rest: []u8 = aux;
    const got = std.Uri.resolveInPlace(base_uri, text.len, &rest) catch return error.Invalid;
    if (got.user != null or got.password != null) return error.OtherOrigin;
    if (!std.ascii.eqlIgnoreCase(got.scheme, base_uri.scheme)) return error.OtherOrigin;
    var b1: [256]u8 = undefined;
    var b2: [256]u8 = undefined;
    const h1 = (base_uri.host orelse return error.Invalid).toRaw(&b1) catch return error.Invalid;
    const h2 = (got.host orelse return error.OtherOrigin).toRaw(&b2) catch return error.OtherOrigin;
    if (!std.ascii.eqlIgnoreCase(h1, h2)) return error.OtherOrigin;
    if (portOf(base_uri) != portOf(got)) return error.OtherOrigin;
    return std.fmt.allocPrint(a, "{f}", .{got.fmt(.{ .scheme = true, .authority = true, .path = true, .query = true })});
}

fn portOf(u: std.Uri) ?u16 {
    if (u.port) |p| return p;
    if (std.ascii.eqlIgnoreCase(u.scheme, "https")) return 443;
    if (std.ascii.eqlIgnoreCase(u.scheme, "http")) return 80;
    return null;
}

const testing = std.testing;

const Seen = struct { data: ?[]const u8, name: []const u8, id: ?[]const u8, retry_ms: ?u32 };

/// Reads each line onto the buffer, as `readLine` does, and takes each event's data as the
/// HTTP transport does.
fn feed(p: *Parser, text: []const u8, out: *std.ArrayList(Seen)) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| {
        const mark = buf.items.len;
        try buf.appendSlice(testing.allocator, l);
        if (try p.line(testing.allocator, &buf, mark)) |e| {
            try out.append(testing.allocator, .{
                .data = if (e.data) |d| try testing.allocator.dupe(u8, d) else null,
                .name = try testing.allocator.dupe(u8, e.name),
                .id = if (e.id) |i| try testing.allocator.dupe(u8, i) else null,
                .retry_ms = e.retry_ms,
            });
            buf.clearRetainingCapacity();
        }
    }
}

fn freeAll(events: *std.ArrayList(Seen)) void {
    for (events.items) |e| {
        if (e.data) |d| testing.allocator.free(d);
        testing.allocator.free(e.name);
        if (e.id) |i| testing.allocator.free(i);
    }
    events.deinit(testing.allocator);
}

test "joins data lines into events, names them, and ignores comments" {
    var p: Parser = .{};
    defer p.deinit(testing.allocator);
    var events: std.ArrayList(Seen) = .empty;
    defer freeAll(&events);
    try feed(&p, ":\n: keep-alive\nevent: message\ndata: {\"a\":1}\n\n\n" ++
        "data:{\"b\":\ndata:  2}\n\ndata\n\ndatum: x\n\n" ++
        "event: endpoint\ndata: /messages?s=1\n\nevent: unused\n\ndata: after\n\n", &events);
    try testing.expectEqual(@as(usize, 5), events.items.len);
    try testing.expectEqualStrings("{\"a\":1}", events.items[0].data.?);
    try testing.expectEqualStrings("message", events.items[0].name);
    try testing.expectEqualStrings("{\"b\":\n 2}", events.items[1].data.?);
    try testing.expectEqualStrings("", events.items[2].data.?);
    try testing.expectEqualStrings("endpoint", events.items[3].name);
    try testing.expectEqualStrings("/messages?s=1", events.items[3].data.?);
    // A name without data dispatches nothing and does not carry over.
    try testing.expectEqualStrings("message", events.items[4].name);
}

test "reports ids and retry values, including a priming event" {
    var p: Parser = .{};
    defer p.deinit(testing.allocator);
    var events: std.ArrayList(Seen) = .empty;
    defer freeAll(&events);
    try feed(&p, "id: e-1\nretry: 500\ndata: \n\n" ++ // priming: an id and empty data
        "data: {\"x\":1}\n\n" ++ // no id: the last one stays, but this event didn't set it
        "id: e-2\n\n" ++ // an id alone is still an event
        "retry: 5x\nid: bad\x00\n\n" ++ // ignored: non-digit retry, an id with NUL
        "retry: 99999999999\n\n", &events);
    try testing.expectEqual(@as(usize, 4), events.items.len);
    try testing.expectEqualStrings("", events.items[0].data.?);
    try testing.expectEqualStrings("e-1", events.items[0].id.?);
    try testing.expectEqual(@as(?u32, 500), events.items[0].retry_ms);
    try testing.expectEqual(@as(?[]const u8, null), events.items[1].id);
    try testing.expectEqual(@as(?[]const u8, null), events.items[2].data);
    try testing.expectEqualStrings("e-2", events.items[2].id.?);
    try testing.expectEqual(@as(?u32, std.math.maxInt(u32)), events.items[3].retry_ms);
}

test "the buffer keeps only the event's data: comments, ids, names and retries are cut off" {
    var p: Parser = .{};
    defer p.deinit(testing.allocator);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    for ([_][]const u8{ "data: ab", ": a comment between data lines", "id: 7", "retry: 10", "data:c", "event: x" }) |l| {
        const mark = buf.items.len;
        try buf.appendSlice(testing.allocator, l);
        try testing.expect(try p.line(testing.allocator, &buf, mark) == null);
    }
    try testing.expectEqualStrings("ab\nc", buf.items);
    const e = (try p.line(testing.allocator, &buf, buf.items.len)).?;
    try testing.expectEqualStrings("ab\nc", e.data.?);
    try testing.expectEqualStrings("x", e.name);
    try testing.expectEqualStrings("7", e.id.?);
    try testing.expectEqual(@as(?u32, 10), e.retry_ms);
}

test "M3a R30: an event's data over 4 MiB is an error" {
    var p: Parser = .{};
    defer p.deinit(testing.allocator);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    try buf.appendSlice(testing.allocator, "data: ");
    try buf.appendNTimes(testing.allocator, 'x', max_event_bytes);
    try testing.expect(try p.line(testing.allocator, &buf, 0) == null);
    const mark = buf.items.len;
    try buf.appendSlice(testing.allocator, "data:");
    try testing.expectError(error.TooLarge, p.line(testing.allocator, &buf, mark));
}

test "M3a R15: readLine reads LF and CRLF lines onto the buffer, the last one without an ending, and stops at the cap" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var r: std.Io.Reader = .fixed("data: a\r\n\nlast");
    try testing.expectEqual(@as(?usize, 0), try readLine(&r, testing.allocator, &buf));
    try testing.expectEqualStrings("data: a", buf.items);
    try testing.expectEqual(@as(?usize, 7), try readLine(&r, testing.allocator, &buf));
    try testing.expectEqualStrings("data: a", buf.items);
    try testing.expectEqual(@as(?usize, 7), try readLine(&r, testing.allocator, &buf));
    try testing.expectEqualStrings("data: alast", buf.items);
    try testing.expectEqual(@as(?usize, null), try readLine(&r, testing.allocator, &buf));
    const big = try testing.allocator.alloc(u8, max_line_bytes + 1);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    var huge: std.Io.Reader = .fixed(big);
    buf.clearRetainingCapacity();
    try testing.expectError(error.TooLarge, readLine(&huge, testing.allocator, &buf));
}

test "M3a R16: endpointUrl resolves the endpoint against the URL and refuses another origin" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = "http://127.0.0.1:8080/mcp/sse?x=1";
    try testing.expectEqualStrings("http://127.0.0.1:8080/messages?session=1", try endpointUrl(a, base, "/messages?session=1"));
    try testing.expectEqualStrings("http://127.0.0.1:8080/mcp/messages", try endpointUrl(a, base, "messages"));
    try testing.expectEqualStrings("http://127.0.0.1:8080/m", try endpointUrl(a, base, " http://127.0.0.1:8080/m#frag\n"));
    try testing.expectEqualStrings("https://mcp.example.com:443/m", try endpointUrl(a, "https://MCP.example.com/sse", "https://mcp.example.com:443/m"));
    for ([_][]const u8{
        "http://127.0.0.1:8081/messages", // another port
        "//evil.example/messages", // another host
        "https://127.0.0.1:8080/messages", // another scheme
        "http://user:pw@127.0.0.1:8080/messages", // a user name
        "http://localhost:8080/messages", // another spelling is another host
    }) |data| try testing.expectError(error.OtherOrigin, endpointUrl(a, base, data));
    try testing.expectError(error.Invalid, endpointUrl(a, base, ""));
    try testing.expectError(error.Invalid, endpointUrl(a, "not a url", "/m"));
    // A byte outside 0x21-0x7E is refused, not sent on in a request line.
    for ([_][]const u8{ "/messages?a=b c", "/messages\x00", "/messages\x7f", "/m\xc3\xa9", "/m\tx" }) |data|
        try testing.expectError(error.Invalid, endpointUrl(a, base, data));
}

test "fuzz: mcp_sse" {
    try testing.fuzz({}, struct {
        fn one(_: void, smith: *testing.Smith) !void {
            var bytes_buf: [4096]u8 = undefined;
            const bytes = bytes_buf[0..smith.slice(&bytes_buf)];
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var r: std.Io.Reader = .fixed(bytes);
            var p: Parser = .{};
            var buf: std.ArrayList(u8) = .empty;
            while (try readLine(&r, a, &buf)) |mark| {
                if (try p.line(a, &buf, mark)) |e| {
                    if (e.data) |d| _ = endpointUrl(a, "https://mcp.example.com/sse", d) catch {};
                    buf.clearRetainingCapacity();
                }
            }
            _ = endpointUrl(a, "http://127.0.0.1:8080/sse?x=1", bytes) catch {};
        }
    }.one, .{ .corpus = &(@import("fuzz_seed").slices(.{
        "event: endpoint\ndata: /messages?session=1\n\n: c\nid: 1\nevent: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n\n",
        "data: a\r\ndata: b\r\n\r\nretry: 99999999999\nid: x\x00\n\n",
    }) ++ @import("fuzz_corpus").mcp_sse.*) });
}
