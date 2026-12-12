//! A loopback HTTP server for end-to-end tests: answers each request with the next of
//! `replies` as an SSE stream and keeps what it received. Further requests get a 400, which
//! cx does not retry, so a test that sends too many fails at once. So does a malformed
//! request, which is not counted. Std-only.
const std = @import("std");

const io = std.testing.io;

pub const max_requests = 8;

pub const Mock = struct {
    server: std.Io.net.Server,
    replies: []const []const u8,
    arena: std.heap.ArenaAllocator,
    /// Request line, headers and body of each request that got one of `replies`, in order.
    requests: [max_requests][]const u8 = @splat(""),
    /// All well-formed requests, the refused ones too.
    count: std.atomic.Value(usize) = .init(0),
    stopping: std.atomic.Value(bool) = .init(false),
    fut: ?std.Io.Future(void) = null,

    /// The result must not move: the server task points into it.
    pub fn start(replies: []const []const u8) !*Mock {
        std.debug.assert(replies.len <= max_requests);
        const gpa = std.testing.allocator;
        const m = try gpa.create(Mock);
        errdefer gpa.destroy(m);
        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
        m.* = .{ .server = try addr.listen(io, .{}), .replies = replies, .arena = .init(gpa) };
        errdefer m.server.deinit(io);
        m.fut = try io.concurrent(serve, .{m});
        return m;
    }

    pub fn stop(m: *Mock) void {
        m.stopping.store(true, .release);
        if (m.fut) |*f| f.cancel(io);
        m.server.deinit(io);
        m.arena.deinit();
        std.testing.allocator.destroy(m);
    }

    pub fn port(m: *const Mock) u16 {
        return m.server.socket.address.getPort();
    }

    fn serve(m: *Mock) void {
        // A cancel is reported once, possibly as a read or write error below; `stopping` is set
        // before it, so the loop ends then too.
        while (!m.stopping.load(.acquire)) {
            const stream = m.server.accept(io) catch return;
            defer stream.close(io);
            const request = m.readRequest(stream) catch {
                respond(stream, "400 Bad Request", "malformed request") catch {};
                continue;
            };
            const i = m.count.load(.monotonic);
            const known = i < m.replies.len;
            if (known) m.requests[i] = request;
            m.count.store(i + 1, .release);
            if (known) respond(stream, "200 OK", m.replies[i]) catch {} else respond(stream, "400 Bad Request", "the mock has no reply left") catch {};
        }
    }

    fn respond(stream: std.Io.net.Stream, status: []const u8, reply: []const u8) !void {
        var buf: [1024]u8 = undefined;
        var w = stream.writer(io, &buf);
        try w.interface.print("HTTP/1.1 {s}\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ status, reply.len, reply });
        try w.interface.flush();
    }

    fn readRequest(m: *Mock, stream: std.Io.net.Stream) ![]const u8 {
        const a = m.arena.allocator();
        var buf: [16 * 1024]u8 = undefined;
        var r = stream.reader(io, &buf);
        var got: std.ArrayList(u8) = .empty;
        var length: usize = 0;
        while (true) {
            const raw = (try r.interface.takeDelimiter('\n')) orelse return error.EndOfStream;
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0) break;
            try got.appendSlice(a, line);
            try got.append(a, '\n');
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            if (std.ascii.eqlIgnoreCase(line[0..colon], "content-length"))
                length = try std.fmt.parseInt(usize, std.mem.trim(u8, line[colon + 1 ..], " "), 10);
        }
        if (length > 8 << 20) return error.StreamTooLong;
        try got.appendSlice(a, try r.interface.readAlloc(a, length));
        return got.items;
    }
};
