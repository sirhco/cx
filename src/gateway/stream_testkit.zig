//! Shared by the gateway's stream tests: a `Gateway` on a temp home, and loopback HTTP
//! servers. No test contacts a real provider.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const config = @import("../config/config.zig");
const auth = @import("../auth/auth.zig");
const event = @import("event.zig");
const Gateway = @import("stream.zig").Gateway;
const Accumulator = event.Accumulator;
const Sink = event.Sink;
const Event = event.Event;

fn writeScript(dir: std.Io.Dir, io: std.Io, lines: []const u8) !void {
    try dir.writeFile(io, .{ .sub_path = "script.jsonl", .data = lines });
}

pub const Harness = struct {
    tmp: std.testing.TmpDir,
    home: [:0]u8,
    env: std.process.Environ.Map,
    cfg: config.Config,
    net: shared.net.Client,
    creds: auth.credentials.Credentials,
    gw: Gateway,
    acc: Accumulator,

    /// Heap-allocated so the pointers between fields (gw → creds → net/cfg/env) stay valid.
    pub fn init(script: []const u8) !*Harness {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        const h = try gpa.create(Harness);
        errdefer gpa.destroy(h);
        h.tmp = std.testing.tmpDir(.{});
        errdefer h.tmp.cleanup();
        try writeScript(h.tmp.dir, io, script);
        h.home = try h.tmp.dir.realPathFileAlloc(io, ".", gpa);
        h.env = .init(gpa);
        const script_path = try std.fs.path.join(gpa, &.{ h.home, "script.jsonl" });
        defer gpa.free(script_path);
        const log_path = try std.fs.path.join(gpa, &.{ h.home, "fake.log" });
        defer gpa.free(log_path);
        try h.env.put("CX_FAKE_SCRIPT", script_path);
        try h.env.put("CX_FAKE_LOG", log_path);
        try h.env.put("CX_HOME", h.home);
        try h.env.put("CX_NO_KEYCHAIN", "1");
        h.cfg = .{};
        h.net = try shared.net.Client.init(gpa, io, &h.env);
        h.creds = auth.credentials.Credentials.init(gpa, io, &h.env, h.home, &h.cfg, &h.net);
        h.gw = Gateway.init(gpa, io, &h.env, &h.cfg, &h.net, &h.creds);
        h.acc = Accumulator.init(gpa);
        return h;
    }

    pub fn deinit(h: *Harness) void {
        const gpa = std.testing.allocator;
        h.acc.deinit();
        h.gw.deinit();
        h.creds.deinit();
        h.net.deinit();
        h.cfg.provider.map.deinit(gpa);
        h.env.deinit();
        gpa.free(h.home);
        h.tmp.cleanup();
        gpa.destroy(h);
    }

    /// Points `id` at `base_url` (as the user's global config would).
    pub fn provider(h: *Harness, id: []const u8, base_url: []const u8) !void {
        try h.cfg.provider.map.put(std.testing.allocator, id, .{ .baseURL = base_url });
    }
};

/// Counts `.retry` and `.failure` events and forwards everything to an inner sink.
pub const Recorder = struct {
    retries: u32 = 0,
    failures: u32 = 0,
    inner: Sink = undefined,
    fn emit(ctx: *anyopaque, ev: Event) anyerror!void {
        const self: *Recorder = @ptrCast(@alignCast(ctx));
        switch (ev) {
            .retry => self.retries += 1,
            .failure => self.failures += 1,
            else => {},
        }
        try self.inner.emit(ev);
    }
    pub fn tee(self: *Recorder, inner: Sink) Sink {
        self.inner = inner;
        return .{ .ctx = self, .emitFn = emit };
    }
};

/// Fails a test that blocks for longer than 10 s instead of hanging the suite.
pub fn watchdog(io: std.Io) void {
    io.sleep(.fromSeconds(10), .awake) catch return;
    @panic("stream test timed out after 10 s");
}

pub const Resp = struct { bytes: []const u8, stall: bool = false };

/// Answers one request per entry of `responses`, in order. A `stall` response is
/// sent without closing the connection, which then stays silent.
pub const Server = struct {
    lb: shared.net.Loopback,
    responses: []const Resp,
    first: ?shared.net.Request = null,
    served: std.atomic.Value(u32) = .init(0),

    pub fn start(responses: []const Resp) !Server {
        return .{ .lb = try shared.net.Loopback.listen(std.testing.io), .responses = responses };
    }

    pub fn serve(self: *Server, io: std.Io) void {
        const gpa = std.testing.allocator;
        for (self.responses) |r| {
            var req = self.lb.acceptRequest(gpa, io, 1 << 20) catch return;
            if (self.first == null) self.first = req else req.deinit(gpa);
            _ = self.served.fetchAdd(1, .release);
            if (r.stall) self.lb.send(io, r.bytes) catch return else self.lb.respondRaw(io, r.bytes) catch return;
        }
        io.sleep(.fromSeconds(30), .awake) catch {};
    }

    pub fn url(self: *const Server, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "http://127.0.0.1:{d}", .{self.lb.port()}) catch unreachable;
    }

    pub fn deinit(self: *Server) void {
        if (self.first) |*f| f.deinit(std.testing.allocator);
        self.lb.deinit(std.testing.io);
    }
};

pub fn sseResponse(comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{body.len}) ++ body;
}

pub fn plainResponse(comptime status: []const u8, comptime extra: []const u8, comptime body: []const u8) []const u8 {
    return std.fmt.comptimePrint("HTTP/1.1 {s}\r\n{s}Content-Length: {d}\r\nConnection: close\r\n\r\n", .{ status, extra, body.len }) ++ body;
}
