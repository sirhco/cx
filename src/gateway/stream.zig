//! `Gateway.run`: one model step end to end. Builds the request, sends it through
//! `shared.net`, decodes the SSE stream into events, and retries per `recovery`.
//!
//! Each HTTP attempt runs in an `io.concurrent` task. The calling task watches it
//! every `poll_ms`: caller cancellation and the connect/idle deadlines stop it.
//! A stopped attempt is cancelled by a reaper task; if it has not finished within
//! `abandon_grace_ms` (a call that ignores cancellation, such as a blocking DNS
//! lookup), `run` returns anyway and the attempt is kept as an orphan until it
//! ends. Orphans are reaped by later `run` calls and, blocking, by `deinit`.
//!
//! Events reach the caller's sink in order, from one task at a time: the attempt
//! task while it runs, then the calling task. Once an attempt is stopped, it can
//! no longer reach the sink.
//!
//! Stream endings:
//! - 200 with no decoded events: `empty_stream`, retried.
//! - events but no finish event (a connection that ended early, or an Anthropic
//!   stream without `stop_reason`): `transport`, retried, so a partial tool call
//!   never reaches the tool executor.
//! - a decoder `.failure{ .http_status }` mid-stream: classified like an HTTP
//!   status; a message that names a context overflow is `context_overflow`
//!   whatever its status (OpenAI-compatible servers report every stream error as 500).
//! - a decoder `.failure` of any other kind (`stream_malformed`), or a stream past
//!   the SSE byte caps: terminal.
//!
//! Every provider error text is redacted with the credential (and any long extra
//! header value) as secrets before it is classified or reported.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const config = @import("../config/config.zig");
const auth = @import("../auth/auth.zig");
const event = @import("event.zig");
const sse = @import("sse.zig");
const recovery = @import("recovery.zig");
const models = @import("models.zig");
const providers = @import("providers.zig");
const fake_mod = @import("fake.zig");
const anthropic = @import("protocols/anthropic.zig");
const openai_chat = @import("protocols/openai_chat.zig");
const openai_responses = @import("protocols/openai_responses.zig");
const gemini = @import("protocols/gemini.zig");
const net = shared.net;
const secret = shared.secret;
const Deadlines = shared.deadlines.Deadlines;

pub const Outcome = enum { completed, failed, cancelled };

/// How often the watcher checks cancellation and deadlines, and the slice of a retry wait.
pub const poll_ms = 50;
/// The most bytes of a non-200 body that are read.
pub const max_error_body_bytes = 64 * 1024;
/// The most bytes of provider text a `.failure` message carries.
pub const max_message_bytes = 1024;
/// Attempts that ignored cancellation and are still running. Past this, `run`
/// blocks until the oldest ends.
pub const max_orphans = 4;
/// Extra header values shorter than this are not treated as secrets (redacting
/// a value like "1" would garble every message).
pub const min_header_secret_len = 8;

const default_max_output = (event.Request{ .model = "", .system = "", .messages = &.{}, .tools = &.{} }).max_output_tokens;

/// Runs in the attempt task before it fetches credentials. Tests only.
pub const Hook = struct { ctx: *anyopaque, run: *const fn (*anyopaque) void };

const Failed = struct {
    kind: recovery.Kind,
    retry_after_ms: ?u64 = null,
    status: u16 = 0,
    /// Reported instead of `toErrorKind(kind)`.
    report: ?event.ErrorKind = null,
    message: []const u8 = "",
};

const AttemptResult = union(enum) { ok, cancelled, failure: Failed };

pub const Gateway = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    cfg: *const config.Config,
    net: *net.Client,
    creds: *auth.credentials.Credentials,
    fake: fake_mod.Script = .{},
    /// Multiplies planned retry delays. Tests set it below 1; any other value
    /// than 1 also turns jitter off.
    retry_scale: f64 = 1.0,
    /// How long a stopped attempt may take to honour cancellation before it is
    /// left behind as an orphan. Below the 500 ms a cancelled turn has to stop in (R15).
    abandon_grace_ms: u64 = 250,
    before_request: ?Hook = null,
    /// Under `orphans_mutex`: several turns (M3b children) run requests at once.
    orphans: std.ArrayList(*Attempt) = .empty,
    orphans_mutex: std.Io.Mutex = .init,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, cfg: *const config.Config, net_client: *net.Client, creds: *auth.credentials.Credentials) Gateway {
        return .{ .gpa = gpa, .io = io, .env = env, .cfg = cfg, .net = net_client, .creds = creds };
    }

    /// Blocks until every orphaned attempt has ended. Orphans use `net`, `creds`,
    /// `cfg` and `env`, so call this before any of those is freed.
    pub fn deinit(self: *Gateway) void {
        for (self.orphans.items) |att| att.reapBlocking();
        self.orphans.deinit(self.gpa);
    }

    /// Whether `deinit` would have to wait.
    pub fn busy(self: *Gateway) bool {
        self.reapFinishedOrphans();
        self.orphans_mutex.lockUncancelable(self.io);
        defer self.orphans_mutex.unlock(self.io);
        return self.orphans.items.len > 0;
    }

    pub fn run(self: *Gateway, req: event.Request, model_ref: []const u8, sink: event.Sink, cancel: *const std.atomic.Value(bool)) !Outcome {
        self.reapFinishedOrphans();
        const ref = try models.splitRef(model_ref);
        const pcfg = self.cfg.provider.map.get(ref.provider);
        const prov = try providers.resolve(ref.provider, ref.model, pcfg);
        var r = req;
        r.model = ref.model;
        if (r.max_output_tokens == default_max_output) r.max_output_tokens = models.lookup(ref.provider, ref.model).max_output;

        var st: recovery.State = .{ .budget_ms = self.cfg.retry.budget_ms, .jitter_seed = self.seed() };
        var attempt: u32 = 0;
        var msg_buf: [max_message_bytes + 64]u8 = undefined;
        while (true) {
            if (cancel.load(.acquire)) return .cancelled;
            const result = try self.attemptOnce(prov, pcfg, r, sink, cancel, &msg_buf);
            const now = nowAwake(self.io);
            const fail: Failed = switch (result) {
                .ok => {
                    _ = recovery.step(&st, .success, now);
                    return .completed;
                },
                .cancelled => return .cancelled,
                .failure => |f| f,
            };
            const plan = recovery.step(&st, .{ .failure = .{ .kind = fail.kind, .retry_after_ms = fail.retry_after_ms } }, now);
            switch (plan) {
                .retry_after_ms => |ms| {
                    attempt += 1;
                    try sink.emit(.{ .retry = .{ .attempt = attempt, .delay_ms = ms, .reason = @tagName(fail.kind) } });
                    if (!try self.sleepCancellable(self.scaled(ms), cancel)) return .cancelled;
                },
                .refresh_auth_then_retry => {
                    attempt += 1;
                    try sink.emit(.{ .retry = .{ .attempt = attempt, .delay_ms = 0, .reason = "auth_expired" } });
                },
                // M1a has no compaction: an overflow is a failure the caller can act on.
                .compact_then_retry, .fail => {
                    try sink.emit(.{ .failure = .{ .kind = fail.report orelse toErrorKind(fail.kind), .status = fail.status, .message = fail.message } });
                    return .failed;
                },
                .done => return .completed,
            }
        }
    }

    fn seed(self: *const Gateway) ?u64 {
        if (self.retry_scale != 1.0) return null;
        return nowAwake(self.io);
    }

    fn scaled(self: *const Gateway, ms: u64) u64 {
        if (self.retry_scale == 1.0) return ms;
        if (!(self.retry_scale >= 0)) return 0;
        const f = @as(f64, @floatFromInt(ms)) * self.retry_scale;
        return if (f >= 1e15) ms else @intFromFloat(f);
    }

    /// Sleeps `ms` in `poll_ms` slices. False when `cancel` was set.
    fn sleepCancellable(self: *Gateway, ms: u64, cancel: *const std.atomic.Value(bool)) !bool {
        var left = ms;
        while (true) {
            if (cancel.load(.acquire)) return false;
            if (left == 0) return true;
            const slice = @min(left, poll_ms);
            try self.io.sleep(.fromMilliseconds(@intCast(slice)), .awake);
            left -= slice;
        }
    }

    fn attemptOnce(self: *Gateway, prov: providers.Provider, pcfg: ?config.ProviderConfig, req: event.Request, sink: event.Sink, cancel: *const std.atomic.Value(bool), msg_buf: []u8) !AttemptResult {
        if (prov.protocol == .fake) {
            return switch (try self.fake.play(self.gpa, self.io, self.env, req, sink, cancel)) {
                .ok => .ok,
                .cancelled => .cancelled,
                .http => |h| blk: {
                    const kind = recovery.classifyStatus(h.status, h.body());
                    if (kind == .auth_expired) self.creds.invalidate(prov.id, "");
                    const message = if (h.body().len > 0)
                        std.fmt.bufPrint(msg_buf, "HTTP {d}: {s}", .{ h.status, h.body() })
                    else
                        std.fmt.bufPrint(msg_buf, "HTTP {d}", .{h.status});
                    break :blk .{ .failure = .{
                        .kind = kind,
                        .retry_after_ms = h.retry_after_ms,
                        .status = h.status,
                        .message = message catch "HTTP error",
                    } };
                },
            };
        }
        return self.httpAttempt(prov, pcfg, req, sink, cancel, msg_buf);
    }

    fn httpAttempt(self: *Gateway, prov: providers.Provider, pcfg: ?config.ProviderConfig, req: event.Request, sink: event.Sink, cancel: *const std.atomic.Value(bool), msg_buf: []u8) !AttemptResult {
        const att = try Attempt.create(self, prov, pcfg, sink);
        {
            errdefer att.destroy();
            const a = att.arena.allocator();
            // `prov.id` (and a custom provider's base_url) borrow from the caller's
            // model ref; an orphan outlives it.
            att.prov.id = try a.dupe(u8, prov.id);
            att.prov.base_url = try a.dupe(u8, prov.base_url);
            att.url = try providers.endpointUrl(a, prov, pcfg, self.env, req.model);
            att.body = try buildBody(a, prov, req);
            att.last_role = if (req.messages.len > 0) req.messages[req.messages.len - 1].role else null;
            att.fut = try self.io.concurrent(Attempt.main, .{att});
        }

        var verdict = self.watch(att, cancel);
        if (verdict != .done and !att.stop()) verdict = .done;
        if (verdict == .done) {
            att.fut.await(self.io);
            defer att.destroy();
            if (att.hard_err) |e| return e;
            return switch (att.result) {
                .ok => .ok,
                .cancelled => .cancelled,
                .failure => |f| blk: {
                    var copy = f;
                    const n = @min(f.message.len, msg_buf.len);
                    @memcpy(msg_buf[0..n], f.message[0..n]);
                    copy.message = msg_buf[0..n];
                    break :blk .{ .failure = copy };
                },
            };
        }
        self.retire(att);
        return switch (verdict) {
            .cancelled => .cancelled,
            .interrupted => error.Canceled,
            .deadline => |w| .{ .failure = .{ .kind = .deadline, .report = .deadline, .message = switch (w) {
                .connecting, .awaiting_head => "no response from the provider within timeouts.connect_ms",
                .streaming => "the provider stream was silent for timeouts.idle_ms",
            } } },
            .done => unreachable,
        };
    }

    const Verdict = union(enum) { done, cancelled, interrupted, deadline: shared.deadlines.Wait };

    fn watch(self: *Gateway, att: *Attempt, cancel: *const std.atomic.Value(bool)) Verdict {
        const t = self.cfg.timeouts;
        var dl = Deadlines.init(.{ .connect_ms = t.connect_ms, .first_response_ms = t.connect_ms, .stall_ms = t.idle_ms }, nowAwake(self.io));
        while (true) {
            att.done.waitTimeout(self.io, .{ .duration = .{ .raw = .fromMilliseconds(poll_ms), .clock = .awake } }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => return .interrupted,
            };
            if (att.done.isSet()) return .done;
            if (cancel.load(.acquire)) return .cancelled;
            if (att.streaming.load(.acquire)) {
                if (dl.wait != .streaming) dl.headArrived(att.head_ms.load(.acquire));
                dl.bytes(@max(dl.last_bytes_ms, att.progress_ms.load(.acquire)));
            }
            if (dl.expired(nowAwake(self.io))) |w| return .{ .deadline = w };
        }
    }

    /// Cancels a stopped attempt and frees it, or keeps it as an orphan when it
    /// does not end within `abandon_grace_ms`.
    fn retire(self: *Gateway, att: *Attempt) void {
        att.reaper = self.io.concurrent(Attempt.reapMain, .{att}) catch null;
        if (att.reaper == null) {
            // No task to spare: cancel inline.
            att.fut.cancel(self.io);
            att.destroy();
            return;
        }
        att.reaped.waitTimeout(self.io, .{ .duration = .{ .raw = .fromMilliseconds(@intCast(@min(self.abandon_grace_ms, std.math.maxInt(i32)))), .clock = .awake } }) catch {};
        if (att.reaped.isSet()) {
            att.reapBlocking();
            return;
        }
        // The waits happen after the lock is let go: other turns' requests and `busy` take it.
        var oldest: ?*Attempt = null;
        const kept = kept: {
            self.orphans_mutex.lockUncancelable(self.io);
            defer self.orphans_mutex.unlock(self.io);
            if (self.orphans.items.len >= max_orphans) oldest = self.orphans.orderedRemove(0);
            self.orphans.append(self.gpa, att) catch break :kept false;
            break :kept true;
        };
        if (oldest) |o| o.reapBlocking();
        if (!kept) att.reapBlocking();
    }

    fn reapFinishedOrphans(self: *Gateway) void {
        self.orphans_mutex.lockUncancelable(self.io);
        defer self.orphans_mutex.unlock(self.io);
        var i: usize = 0;
        while (i < self.orphans.items.len) {
            const att = self.orphans.items[i];
            if (att.reaped.isSet()) {
                _ = self.orphans.swapRemove(i);
                att.reapBlocking();
            } else i += 1;
        }
    }
};

fn buildBody(a: std.mem.Allocator, prov: providers.Provider, req: event.Request) ![]u8 {
    return switch (prov.protocol) {
        .anthropic_messages => anthropic.buildRequest(a, req),
        .openai_chat => openai_chat.buildRequestWith(a, req, .{
            .limit = if (std.mem.eql(u8, prov.id, "openai"))
                .max_completion_tokens
            else if (prov.dialect == .copilot and std.mem.startsWith(u8, req.model, "gpt"))
                .none
            else
                .max_tokens,
        }),
        .openai_responses => openai_responses.buildRequest(a, req, .{ .codex = prov.dialect == .codex }),
        .gemini => gemini.buildRequest(a, req),
        .fake => unreachable,
    };
}

/// One HTTP attempt, shared by the attempt task and the watcher. Heap-allocated so
/// an orphan can outlive the `run` that started it. Everything it reads from `run`'s
/// arguments (url, body, provider id and base_url) is copied into its arena;
/// `pcfg` points into `cfg`, which like `net`, `creds` and `io` must outlive the
/// Gateway (see `Gateway.deinit`).
const Attempt = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    net: *net.Client,
    creds: *auth.credentials.Credentials,
    hook: ?Hook,
    /// Backs `arena`: every block the arena frees is wiped (headers, bodies, errors).
    wiping: secret.Wiping,
    arena: std.heap.ArenaAllocator,
    prov: providers.Provider,
    pcfg: ?config.ProviderConfig,
    url: []const u8 = "",
    body: []const u8 = "",
    last_role: ?shared.chat.Role = null,
    secrets: std.ArrayList([]const u8) = .empty,
    /// The bearer token sent, in `arena`; empty when there is none.
    token: []const u8 = "",

    sink: event.Sink,
    /// Guards `stopped` and every call into `sink`.
    lock: std.Io.Mutex = .init,
    stopped: bool = false,
    abort: std.atomic.Value(bool) = .init(false),
    streaming: std.atomic.Value(bool) = .init(false),
    head_ms: std.atomic.Value(u64) = .init(0),
    progress_ms: std.atomic.Value(u64) = .init(0),

    /// Set by the attempt task when `result`/`hard_err` are final.
    done: std.Io.Event = .unset,
    result: AttemptResult = .cancelled,
    /// An error `run` returns as is: the caller's sink failed, or memory ran out.
    hard_err: ?anyerror = null,
    fut: std.Io.Future(void) = undefined,
    reaper: ?std.Io.Future(void) = null,
    reaped: std.Io.Event = .unset,

    fn create(gw: *Gateway, prov: providers.Provider, pcfg: ?config.ProviderConfig, sink: event.Sink) !*Attempt {
        const att = try gw.gpa.create(Attempt);
        att.* = .{
            .gpa = gw.gpa,
            .io = gw.io,
            .net = gw.net,
            .creds = gw.creds,
            .hook = gw.before_request,
            .wiping = .init(gw.gpa),
            .arena = undefined,
            .prov = prov,
            .pcfg = pcfg,
            .sink = sink,
        };
        att.arena = .init(att.wiping.allocator());
        return att;
    }

    fn destroy(att: *Attempt) void {
        att.arena.deinit();
        att.gpa.destroy(att);
    }

    /// Waits for the reaper (or the attempt) to end, then frees the attempt.
    fn reapBlocking(att: *Attempt) void {
        if (att.reaper) |*r| r.await(att.io) else att.fut.cancel(att.io);
        att.destroy();
    }

    fn reapMain(att: *Attempt) void {
        att.fut.cancel(att.io);
        att.reaped.set(att.io);
    }

    /// Cuts the attempt off from the sink. False when it had already finished.
    fn stop(att: *Attempt) bool {
        att.lock.lockUncancelable(att.io);
        defer att.lock.unlock(att.io);
        if (att.done.isSet()) return false;
        att.stopped = true;
        att.abort.store(true, .release);
        return true;
    }

    fn forward(att: *Attempt, ev: event.Event) !void {
        att.lock.lockUncancelable(att.io);
        defer att.lock.unlock(att.io);
        if (att.stopped) return error.Canceled;
        att.sink.emit(ev) catch |err| {
            att.hard_err = err;
            return error.SinkFailed;
        };
    }

    fn markProgress(ctx: *anyopaque) void {
        const att: *Attempt = @ptrCast(@alignCast(ctx));
        att.progress_ms.store(nowAwake(att.io), .release);
    }

    fn main(att: *Attempt) void {
        if (att.runHttp()) {
            att.result = .ok;
        } else |err| switch (err) {
            error.AttemptFailed => {},
            error.Canceled, error.SinkFailed => att.result = .cancelled,
            error.OutOfMemory => att.hard_err = error.OutOfMemory,
            else => att.result = .{ .failure = .{ .kind = .transport, .message = @errorName(err) } },
        }
        att.done.set(att.io);
    }

    fn failWith(att: *Attempt, f: Failed) error{AttemptFailed} {
        att.result = .{ .failure = f };
        return error.AttemptFailed;
    }

    fn addSecret(att: *Attempt, s: []const u8) !void {
        if (s.len > 0) try att.secrets.append(att.arena.allocator(), s);
    }

    /// Rules out the token a 401 was for, also when no retry follows: the next request must
    /// not use it either. Google's and ChatGPT's caches drop it only while it is the cached one.
    fn rejectToken(att: *Attempt) void {
        att.creds.invalidate(att.prov.id, att.token);
    }

    /// `text` with every secret replaced, trimmed and capped at `max_message_bytes`.
    fn redacted(att: *Attempt, text: []const u8) ![]const u8 {
        const clean = try secret.redact(att.arena.allocator(), text, att.secrets.items);
        return capUtf8(std.mem.trim(u8, clean, " \t\r\n"), max_message_bytes);
    }

    fn runHttp(att: *Attempt) !void {
        if (att.hook) |h| h.run(h.ctx);
        if (att.abort.load(.acquire)) return error.Canceled;
        const a = att.arena.allocator();
        const now_real = std.Io.Timestamp.now(att.io, .real).toMilliseconds();
        const auth_headers = att.creds.headers(a, att.prov.id, credStyle(att.prov.header), credAuth(att.prov.auth), now_real) catch |err|
            return att.credentialFailure(err);

        var headers: std.ArrayList(net.Header) = .empty;
        for (auth_headers) |h| {
            try headers.append(a, h);
            try att.addSecret(h.value);
            if (std.mem.startsWith(u8, h.value, "Bearer ")) {
                att.token = h.value["Bearer ".len..];
                try att.addSecret(att.token);
            }
        }
        var fixed_buf: [6]net.Header = undefined;
        try headers.appendSlice(a, providers.fixedHeaders(att.prov, att.last_role, &fixed_buf));
        try headers.append(a, .{ .name = "accept", .value = "text/event-stream" });
        if (att.pcfg) |pc| if (pc.headers) |extra| {
            var it = extra.map.iterator();
            while (it.next()) |e| {
                try headers.append(a, .{ .name = e.key_ptr.*, .value = e.value_ptr.* });
                if (e.value_ptr.len >= min_header_secret_len) try att.addSecret(e.value_ptr.*);
            }
        };

        // An attempt stopped while fetching credentials must never send a request.
        if (att.abort.load(.acquire)) return error.Canceled;
        var stream = att.net.open(.POST, att.url, headers.items, att.body) catch |err| {
            const any: anyerror = err;
            if (any == error.Canceled or any == error.OutOfMemory or att.abort.load(.acquire)) return if (any == error.OutOfMemory) error.OutOfMemory else error.Canceled;
            // Trying again would not help.
            if (any == error.HttpsProxyUnsupported) return att.failWith(.{ .kind = .client_error, .report = .transport, .message = net.httpsProxyMessage(try a.alloc(u8, 512), att.url) });
            return att.failWith(.{ .kind = .transport, .message = try std.fmt.allocPrint(a, "could not reach the provider: {s}", .{@errorName(err)}) });
        };
        defer stream.deinit();
        const now = nowAwake(att.io);
        att.head_ms.store(now, .release);
        att.progress_ms.store(now, .release);
        att.streaming.store(true, .release);

        // 3xx included: redirects are never followed (see `net.Client.open`).
        if (stream.status != 200) return att.statusFailure(&stream);
        try att.consume(stream.reader());
    }

    fn credentialFailure(att: *Attempt, err: anyerror) anyerror {
        if (err == error.Canceled or att.abort.load(.acquire)) return error.Canceled;
        if (err == error.OutOfMemory) return error.OutOfMemory;
        const a = att.arena.allocator();
        // `describe` needs about 360 bytes for a 64-character id.
        var buf: [512]u8 = undefined;
        const message = if (auth.credentials.describe(&buf, err, att.prov.id)) |m|
            try a.dupe(u8, m)
        else
            try std.fmt.allocPrint(a, "could not get credentials for {s}: {s}", .{ if (auth.credentials.validProviderId(att.prov.id)) att.prov.id else "<invalid>", @errorName(err) });
        return att.failWith(.{ .kind = .client_error, .report = if (err == error.HttpsProxyUnsupported) .transport else .auth_expired, .message = message });
    }

    fn statusFailure(att: *Attempt, stream: *net.Stream) !void {
        // Before the body, which may never arrive, or be cut off by a cancel.
        if (stream.status == 401) att.rejectToken();
        // Before the body too: reading it reuses the buffer the response head lives in.
        const retry_after_ms = stream.retryAfterMs();
        // Read past the limit by the longest secret, so a secret that starts before the
        // limit is redacted whole rather than cut to a prefix that no longer matches.
        var longest: usize = 0;
        for (att.secrets.items) |sec| longest = @max(longest, sec.len);
        const buf = try att.arena.allocator().alloc(u8, max_error_body_bytes + @min(longest, max_error_body_bytes));
        const n = stream.reader().readSliceShort(buf) catch 0;
        if (att.abort.load(.acquire)) return error.Canceled;
        const clean = try secret.redactUntil(att.arena.allocator(), buf[0..n], att.secrets.items, max_error_body_bytes);
        const body = capUtf8(std.mem.trim(u8, clean, " \t\r\n"), max_message_bytes);
        const message = if (body.len == 0)
            try std.fmt.allocPrint(att.arena.allocator(), "HTTP {d}", .{stream.status})
        else
            try std.fmt.allocPrint(att.arena.allocator(), "HTTP {d}: {s}", .{ stream.status, body });
        return att.failWith(.{
            // The code in a 429 may come after a long message, and only a whole body parses.
            .kind = recovery.classifyStatus(stream.status, if (stream.status == 429) clean else body),
            .retry_after_ms = retry_after_ms,
            .status = stream.status,
            .message = message,
        });
    }

    fn consume(att: *Attempt, source: *std.Io.Reader) !void {
        return switch (att.prov.protocol) {
            .anthropic_messages => att.pump(anthropic.Decoder, source),
            .openai_chat => att.pump(openai_chat.Decoder, source),
            .openai_responses => att.pump(openai_responses.Decoder, source),
            .gemini => att.pump(gemini.Decoder, source),
            .fake => unreachable,
        };
    }

    fn pump(att: *Attempt, comptime Decoder: type, source: *std.Io.Reader) !void {
        // A fresh decoder per attempt: decoders keep per-stream state (open tool blocks).
        var dec = Decoder.init(att.gpa);
        defer dec.deinit();
        // Gemini sends no call ids, and the history may go to a provider that needs them unique.
        if (Decoder == gemini.Decoder) att.io.random(std.mem.asBytes(&dec.response_tag));
        // The Anthropic decoder reports only what is new. The others pass on a running
        // total: only the last report counts, also when the stream then fails.
        var fwd: Fwd = .{ .att = att, .keep_last_usage = Decoder != anthropic.Decoder };
        const result = att.decode(Decoder, &dec, &fwd, source);
        if (result) |_| {} else |err| if (err != error.AttemptFailed) return err;
        if (fwd.last_usage) |u| try att.forward(.{ .usage = u });
        return result;
    }

    fn decode(att: *Attempt, comptime Decoder: type, dec: *Decoder, fwd: *Fwd, source: *std.Io.Reader) !void {
        var reader = sse.Reader{
            .max_event_bytes = 4 << 20,
            .max_total_bytes = 256 << 20,
            .line_events = Decoder == gemini.Decoder,
            .progress = .{ .context = att, .mark_fn = markProgress },
        };
        defer reader.deinit(att.gpa);
        while (true) {
            const payload = reader.next(att.gpa, source, &att.abort) catch |err| switch (err) {
                error.Cancelled => return error.Canceled,
                error.OutOfMemory => return error.OutOfMemory,
                error.ReadFailed => {
                    if (att.abort.load(.acquire)) return error.Canceled;
                    return att.failWith(.{ .kind = .transport, .message = "the provider stream broke off" });
                },
                error.EventTooLarge, error.StreamTooLarge => return att.failWith(.{ .kind = .client_error, .report = .stream_malformed, .message = "the provider stream exceeded the size limit" }),
            } orelse break;
            try dec.feed(payload, fwd.sink());
        }
        try dec.finish(fwd.sink());
        if (fwd.events == 0) return att.failWith(.{ .kind = .empty_stream, .report = .transport, .message = "the provider sent an empty response" });
        if (!fwd.saw_finish) return att.failWith(.{ .kind = .transport, .message = "the provider stream ended before the response finished" });
    }

    /// A decoder `.failure`: becomes the attempt's result instead of reaching the sink.
    fn decoderFailure(att: *Attempt, f: event.Failure) !void {
        const message = try att.redacted(f.message);
        if (f.kind != .http_status) return att.failWith(.{ .kind = .client_error, .report = f.kind, .status = f.status, .message = message });
        // C1 R14: a used-up quota sent mid-stream ends the turn, as an HTTP 429 with its code does.
        if (f.quota) return att.failWith(.{ .kind = .client_error, .status = 429, .message = message });
        const kind: recovery.Kind = if (recovery.classifyStatus(400, message) == .context_overflow) .context_overflow else recovery.classifyStatus(f.status, message);
        if (kind == .auth_expired) att.rejectToken();
        return att.failWith(.{ .kind = kind, .status = f.status, .message = message });
    }
};

/// The sink decoders write to: tracks progress, counts events, holds back
/// cumulative usage and decoder failures, and forwards the rest.
const Fwd = struct {
    att: *Attempt,
    keep_last_usage: bool,
    events: u32 = 0,
    saw_finish: bool = false,
    last_usage: ?shared.chat.Usage = null,

    fn sink(self: *Fwd) event.Sink {
        return .{ .ctx = self, .emitFn = emit };
    }

    fn emit(ctx: *anyopaque, ev: event.Event) anyerror!void {
        const self: *Fwd = @ptrCast(@alignCast(ctx));
        Attempt.markProgress(self.att);
        // Usage alone is not a response: a usage-only stream is retried as empty.
        if (ev != .usage) self.events +|= 1;
        switch (ev) {
            .failure => |f| return self.att.decoderFailure(f),
            .usage => |u| if (self.keep_last_usage) {
                self.last_usage = u;
                return;
            },
            .finish => self.saw_finish = true,
            else => {},
        }
        try self.att.forward(ev);
    }
};

fn credStyle(h: providers.HeaderStyle) auth.credentials.HeaderStyle {
    return switch (h) {
        .none => .none,
        .bearer => .bearer,
        .x_api_key => .x_api_key,
        .x_goog_api_key => .x_goog_api_key,
    };
}

pub fn credAuth(k: providers.AuthKind) auth.credentials.AuthKind {
    return switch (k) {
        .none => .none,
        .api_key => .api_key,
        .google_cloud => .google_cloud,
        .chatgpt => .chatgpt,
        .oauth_token => .oauth_token,
    };
}

pub fn toErrorKind(k: recovery.Kind) event.ErrorKind {
    return switch (k) {
        .rate_limited, .server_error, .client_error => .http_status,
        .transport, .empty_stream => .transport,
        .deadline => .deadline,
        .context_overflow => .context_overflow,
        .auth_expired => .auth_expired,
        .cancelled => .cancelled,
    };
}

fn nowAwake(io: std.Io) u64 {
    return @intCast(@max(0, std.Io.Timestamp.now(io, .awake).toMilliseconds()));
}

/// The first `max` bytes of `s`, cut back to a UTF-8 boundary.
fn capUtf8(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var cut = max;
    while (cut > 0 and (s[cut] & 0xC0) == 0x80) cut -= 1;
    return s[0..cut];
}

// ---------------------------------------------------------------- tests

const Accumulator = event.Accumulator;
const Sink = event.Sink;
const Event = event.Event;
const testkit = @import("stream_testkit.zig");
const Harness = testkit.Harness;
const Recorder = testkit.Recorder;
const Server = testkit.Server;
const watchdog = testkit.watchdog;
const sseResponse = testkit.sseResponse;
const plainResponse = testkit.plainResponse;

const empty_req: event.Request = .{ .model = "m", .system = "", .messages = &.{}, .tools = &.{} };

test "fake step streams text and a tool call" {
    const h = try Harness.init("{\"text\":\"hi\",\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"a\"}}],\"finish\":\"tool_calls\"}\n");
    defer h.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    const out = try h.gw.run(.{ .model = "m", .system = "", .messages = &.{}, .tools = &.{} }, "fake/m", h.acc.sink(), &cancel);
    try std.testing.expectEqual(Outcome.completed, out);
    const m = try h.acc.message();
    try std.testing.expectEqualStrings("hi", m.text);
    try std.testing.expectEqualStrings("{\"path\":\"a\"}", m.tool_calls[0].args_json);
    try std.testing.expectEqualStrings("fake_0_0", m.tool_calls[0].id);
}

test "429 then success retries with a retry event and Retry-After" {
    const h = try Harness.init(
        "{\"fail\":{\"status\":429,\"retry_after_ms\":10}}\n" ++
            "{\"text\":\"ok\",\"finish\":\"stop\"}\n",
    );
    defer h.deinit();
    h.gw.retry_scale = 0.01; // test-only: multiply planned delays (1 s → 10 ms)
    var cancel = std.atomic.Value(bool).init(false);
    var rec = Recorder{};
    const out = try h.gw.run(.{ .model = "m", .system = "", .messages = &.{}, .tools = &.{} }, "fake/m", rec.tee(h.acc.sink()), &cancel);
    try std.testing.expectEqual(Outcome.completed, out);
    try std.testing.expectEqual(@as(u32, 1), rec.retries);
    try std.testing.expectEqualStrings("ok", (try h.acc.message()).text);
}

test "client error fails once with a single failure event" {
    const h = try Harness.init("{\"fail\":{\"status\":400}}\n");
    defer h.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    var rec = Recorder{};
    try std.testing.expectEqual(Outcome.failed, try h.gw.run(.{ .model = "m", .system = "", .messages = &.{}, .tools = &.{} }, "fake/m", rec.tee(h.acc.sink()), &cancel));
    try std.testing.expectEqual(@as(u32, 1), rec.failures);
    try std.testing.expectEqual(@as(u16, 400), h.acc.failure.?.status);
}

test "R7: a 401 invalidates credentials and retries exactly once" {
    const h = try Harness.init("{\"fail\":{\"status\":401}}\n{\"text\":\"ok\",\"finish\":\"stop\"}\n");
    defer h.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    var rec = Recorder{};
    try std.testing.expectEqual(Outcome.completed, try h.gw.run(.{ .model = "m", .system = "", .messages = &.{}, .tools = &.{} }, "fake/m", rec.tee(h.acc.sink()), &cancel));
    try std.testing.expectEqual(@as(u32, 1), rec.retries);
    try std.testing.expectEqual(@as(u32, 1), h.creds.invalidations);

    const h2 = try Harness.init("{\"fail\":{\"status\":401}}\n{\"fail\":{\"status\":401}}\n{\"text\":\"never\"}\n");
    defer h2.deinit();
    var rec2 = Recorder{};
    try std.testing.expectEqual(Outcome.failed, try h2.gw.run(.{ .model = "m", .system = "", .messages = &.{}, .tools = &.{} }, "fake/m", rec2.tee(h2.acc.sink()), &cancel));
    try std.testing.expectEqual(@as(u32, 1), rec2.failures);
    // The token of the retry was rejected too, so the next request must not use it.
    try std.testing.expectEqual(@as(u32, 2), h2.creds.invalidations);
    try std.testing.expectEqual(event.ErrorKind.auth_expired, h2.acc.failure.?.kind);
}

test "cancel during sleep returns cancelled before the sleep is over" {
    const sleep_ms = 30_000; // far more than a slow machine needs
    const h = try Harness.init(std.fmt.comptimePrint("{{\"sleep_ms\":{d},\"text\":\"late\"}}\n", .{sleep_ms}));
    defer h.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    const io = std.testing.io;
    const Flip = struct {
        fn go(c: *std.atomic.Value(bool), i: std.Io) void {
            i.sleep(.fromMilliseconds(50), .awake) catch {};
            c.store(true, .release);
        }
    };
    var fut = try io.concurrent(Flip.go, .{ &cancel, io });
    defer fut.cancel(io);
    const t0 = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    try std.testing.expectEqual(Outcome.cancelled, try h.gw.run(.{ .model = "m", .system = "", .messages = &.{}, .tools = &.{} }, "fake/m", h.acc.sink(), &cancel));
    try std.testing.expect(std.Io.Timestamp.now(io, .awake).toMilliseconds() - t0 < sleep_ms);
}

test "fake log records tool names and the last user text" {
    const h = try Harness.init("{\"text\":\"x\",\"finish\":\"stop\"}\n");
    defer h.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    const msgs = [_]shared.chat.Message{.{ .role = .user, .text = "do it" }};
    _ = try h.gw.run(.{ .model = "m", .system = "s", .messages = &msgs, .tools = &.{.{ .name = "read", .description = "", .schema_json = "{}" }} }, "fake/m", h.acc.sink(), &cancel);
    const log = try h.tmp.dir.readFileAlloc(std.testing.io, "fake.log", std.testing.allocator, .limited(4096));
    defer std.testing.allocator.free(log);
    try std.testing.expect(std.mem.indexOf(u8, log, "\"read\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, log, "do it") != null);
}

test "context overflow is a failure in M1a" {
    const h = try Harness.init("{\"fail\":{\"status\":413}}\n");
    defer h.deinit();
    // 413 without an overflow phrase is a client error; the overflow path is covered over HTTP below.
    var cancel = std.atomic.Value(bool).init(false);
    try std.testing.expectEqual(Outcome.failed, try h.gw.run(empty_req, "fake/m", h.acc.sink(), &cancel));
    try std.testing.expectEqual(event.ErrorKind.http_status, h.acc.failure.?.kind);
}

test "toErrorKind" {
    try std.testing.expectEqual(event.ErrorKind.http_status, toErrorKind(.rate_limited));
    try std.testing.expectEqual(event.ErrorKind.transport, toErrorKind(.empty_stream));
    try std.testing.expectEqual(event.ErrorKind.deadline, toErrorKind(.deadline));
    try std.testing.expectEqual(event.ErrorKind.context_overflow, toErrorKind(.context_overflow));
}

// ---- HTTP through loopback servers. No test contacts a real provider.

const anthropic_ok = sseResponse(
    "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":3}}}\n\n" ++
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\"}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"hello\"}}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n" ++
        "data: {\"type\":\"message_stop\"}\n\n",
);

const test_key = "sk-ant-test-0123456789abcdef";

/// A harness whose `anthropic` provider points at `srv`, with `test_key` in env.
fn anthropicHarness(srv: *Server, url_buf: []u8) !*Harness {
    const h = try Harness.init("");
    errdefer h.deinit();
    try h.provider("anthropic", srv.url(url_buf));
    try h.env.put("ANTHROPIC_API_KEY", test_key);
    h.gw.retry_scale = 0.01;
    return h;
}

test "anthropic over HTTP: headers, body, and streamed text" {
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    var srv = try Server.start(&.{.{ .bytes = anthropic_ok }});
    defer srv.deinit();
    var fut = try io.concurrent(Server.serve, .{ &srv, io });
    var url_buf: [64]u8 = undefined;
    const h = try anthropicHarness(&srv, &url_buf);
    defer h.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    const out = try h.gw.run(empty_req, "anthropic/claude-sonnet-5-5", h.acc.sink(), &cancel);
    fut.cancel(io);
    try std.testing.expectEqual(Outcome.completed, out);
    try std.testing.expectEqualStrings("hello", (try h.acc.message()).text);
    try std.testing.expectEqual(@as(u64, 3), h.acc.usage.input_tokens);
    const req = srv.first.?;
    try std.testing.expectEqualStrings("/v1/messages", req.target);
    try std.testing.expect(std.mem.indexOf(u8, req.head, "x-api-key: " ++ test_key) != null);
    try std.testing.expect(std.mem.indexOf(u8, req.head, "anthropic-version: 2023-06-01") != null);
    try std.testing.expect(std.mem.indexOf(u8, req.head, "accept: text/event-stream") != null);
    // max_output_tokens left at the default takes the model table's value.
    try std.testing.expect(std.mem.indexOf(u8, req.body, "\"max_tokens\":64000") != null);
    try std.testing.expect(std.mem.indexOf(u8, req.body, "\"model\":\"claude-sonnet-5-5\"") != null);
}

test "a non-200 body is redacted before it is reported" {
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    var srv = try Server.start(&.{.{ .bytes = plainResponse("400 Bad Request", "", "{\"error\":\"bad key " ++ test_key ++ "\"}") }});
    defer srv.deinit();
    var fut = try io.concurrent(Server.serve, .{ &srv, io });
    defer fut.cancel(io);
    var url_buf: [64]u8 = undefined;
    const h = try anthropicHarness(&srv, &url_buf);
    defer h.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    var rec = Recorder{};
    try std.testing.expectEqual(Outcome.failed, try h.gw.run(empty_req, "anthropic/m", rec.tee(h.acc.sink()), &cancel));
    try std.testing.expectEqual(@as(u32, 1), rec.failures);
    const f = h.acc.failure.?;
    try std.testing.expectEqual(@as(u16, 400), f.status);
    try std.testing.expect(std.mem.indexOf(u8, f.message, test_key) == null);
    try std.testing.expect(std.mem.indexOf(u8, f.message, "[REDACTED]") != null);
}

test "a secret straddling the error-body read limit does not leak its prefix" {
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    // Leading whitespace is trimmed, so only the key's first bytes would be left.
    const body = shared.text.repeat(" ", max_error_body_bytes - 8) ++ test_key;
    var srv = try Server.start(&.{.{ .bytes = plainResponse("400 Bad Request", "", body) }});
    defer srv.deinit();
    var fut = try io.concurrent(Server.serve, .{ &srv, io });
    defer fut.cancel(io);
    var url_buf: [64]u8 = undefined;
    const h = try anthropicHarness(&srv, &url_buf);
    defer h.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    try std.testing.expectEqual(Outcome.failed, try h.gw.run(empty_req, "anthropic/m", h.acc.sink(), &cancel));
    const f = h.acc.failure.?;
    try std.testing.expect(std.mem.indexOf(u8, f.message, test_key[0..8]) == null);
    try std.testing.expect(std.mem.indexOf(u8, f.message, "[REDACTED]") != null);
}

test "a mid-stream decoder failure is redacted and classified" {
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    const bad = sseResponse("data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"text\":\"par\"}}\n\n" ++
        "data: {\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"key " ++ test_key ++ " rejected\"}}\n\n");
    const overflow = sseResponse("data: {\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"message\":\"prompt is too long: 9 tokens > 8 maximum\"}}\n\n");
    var srv = try Server.start(&.{ .{ .bytes = bad }, .{ .bytes = overflow } });
    defer srv.deinit();
    var fut = try io.concurrent(Server.serve, .{ &srv, io });
    defer fut.cancel(io);
    var url_buf: [64]u8 = undefined;
    const h = try anthropicHarness(&srv, &url_buf);
    defer h.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    var rec = Recorder{};
    try std.testing.expectEqual(Outcome.failed, try h.gw.run(empty_req, "anthropic/m", rec.tee(h.acc.sink()), &cancel));
    try std.testing.expectEqual(@as(u32, 0), rec.retries);
    const f = h.acc.failure.?;
    try std.testing.expectEqual(event.ErrorKind.http_status, f.kind);
    try std.testing.expectEqual(@as(u16, 400), f.status);
    try std.testing.expect(std.mem.indexOf(u8, f.message, test_key) == null);
    try std.testing.expect(std.mem.indexOf(u8, f.message, "[REDACTED]") != null);

    var acc2 = Accumulator.init(std.testing.allocator);
    defer acc2.deinit();
    try std.testing.expectEqual(Outcome.failed, try h.gw.run(empty_req, "anthropic/m", acc2.sink(), &cancel));
    try std.testing.expectEqual(event.ErrorKind.context_overflow, acc2.failure.?.kind);
}

test "a stream that ends without a finish event is retried with a fresh decoder" {
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    const tool_open = "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"t1\",\"name\":\"read\"}}\n\n" ++
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{}\"}}\n\n";
    const truncated = sseResponse(tool_open);
    const complete = sseResponse(tool_open ++ "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}\n\n");
    var srv = try Server.start(&.{ .{ .bytes = truncated }, .{ .bytes = complete } });
    defer srv.deinit();
    var fut = try io.concurrent(Server.serve, .{ &srv, io });
    defer fut.cancel(io);
    var url_buf: [64]u8 = undefined;
    const h = try anthropicHarness(&srv, &url_buf);
    defer h.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    var rec = Recorder{};
    try std.testing.expectEqual(Outcome.completed, try h.gw.run(empty_req, "anthropic/m", rec.tee(h.acc.sink()), &cancel));
    try std.testing.expectEqual(@as(u32, 1), rec.retries);
    try std.testing.expectEqual(@as(u32, 0), rec.failures);
    const m = try h.acc.message();
    try std.testing.expectEqual(@as(usize, 1), m.tool_calls.len);
    try std.testing.expectEqual(shared.chat.FinishReason.tool_calls, h.acc.finish.?);
}

test "openai chat: [DONE] without finish_reason completes; no [DONE] is truncation" {
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    const text = "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\n";
    var srv = try Server.start(&.{
        .{ .bytes = sseResponse(text ++ "data: [DONE]\n\n") },
        .{ .bytes = sseResponse(text) },
        .{ .bytes = sseResponse(text ++ "data: [DONE]\n\n") },
    });
    defer srv.deinit();
    var fut = try io.concurrent(Server.serve, .{ &srv, io });
    defer fut.cancel(io);
    var url_buf: [64]u8 = undefined;
    const h = try Harness.init("");
    defer h.deinit();
    try h.provider("local", srv.url(&url_buf));
    try h.env.put("LOCAL_API_KEY", test_key);
    h.gw.retry_scale = 0.01;
    var cancel = std.atomic.Value(bool).init(false);
    var rec = Recorder{};
    try std.testing.expectEqual(Outcome.completed, try h.gw.run(empty_req, "local/m", rec.tee(h.acc.sink()), &cancel));
    try std.testing.expectEqual(@as(u32, 0), rec.retries);
    try std.testing.expectEqualStrings("hi", (try h.acc.message()).text);
    try std.testing.expectEqual(shared.chat.FinishReason.stop, h.acc.finish.?);

    var rec2 = Recorder{};
    var acc2 = Accumulator.init(std.testing.allocator);
    defer acc2.deinit();
    try std.testing.expectEqual(Outcome.completed, try h.gw.run(empty_req, "local/m", rec2.tee(acc2.sink()), &cancel));
    try std.testing.expectEqual(@as(u32, 1), rec2.retries);
    try std.testing.expectEqualStrings("hi", (try acc2.message()).text);
}

test "openai chat: a [DONE]-only or usage-only stream is retried as empty_stream" {
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    const ok = sseResponse("data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\ndata: [DONE]\n\n");
    var srv = try Server.start(&.{
        .{ .bytes = sseResponse("data: [DONE]\n\n") },
        .{ .bytes = ok },
        .{ .bytes = sseResponse("data: {\"choices\":[],\"usage\":{\"prompt_tokens\":5}}\n\ndata: [DONE]\n\n") },
        .{ .bytes = ok },
    });
    defer srv.deinit();
    var fut = try io.concurrent(Server.serve, .{ &srv, io });
    defer fut.cancel(io);
    var url_buf: [64]u8 = undefined;
    const h = try Harness.init("");
    defer h.deinit();
    try h.provider("local", srv.url(&url_buf));
    try h.env.put("LOCAL_API_KEY", test_key);
    h.gw.retry_scale = 0.01;
    const Reasons = struct {
        empty: u32 = 0,
        other: u32 = 0,
        inner: Sink = undefined,
        fn emit(ctx: *anyopaque, ev: Event) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (ev == .retry) {
                if (std.mem.eql(u8, ev.retry.reason, "empty_stream")) self.empty += 1 else self.other += 1;
            }
            try self.inner.emit(ev);
        }
    };
    var cancel = std.atomic.Value(bool).init(false);
    for (0..2) |_| {
        var acc = Accumulator.init(std.testing.allocator);
        defer acc.deinit();
        var reasons: Reasons = .{ .inner = acc.sink() };
        try std.testing.expectEqual(Outcome.completed, try h.gw.run(empty_req, "local/m", .{ .ctx = &reasons, .emitFn = Reasons.emit }, &cancel));
        try std.testing.expectEqual(@as(u32, 1), reasons.empty);
        try std.testing.expectEqual(@as(u32, 0), reasons.other);
        try std.testing.expectEqualStrings("hi", (try acc.message()).text);
    }
}

test "an empty 200 stream is retried as empty_stream" {
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    var srv = try Server.start(&.{ .{ .bytes = sseResponse(": keepalive\n\n") }, .{ .bytes = anthropic_ok } });
    defer srv.deinit();
    var fut = try io.concurrent(Server.serve, .{ &srv, io });
    defer fut.cancel(io);
    var url_buf: [64]u8 = undefined;
    const h = try anthropicHarness(&srv, &url_buf);
    defer h.deinit();
    const Reasons = struct {
        empty: bool = false,
        inner: Sink = undefined,
        fn emit(ctx: *anyopaque, ev: Event) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (ev == .retry and std.mem.eql(u8, ev.retry.reason, "empty_stream")) self.empty = true;
            try self.inner.emit(ev);
        }
    };
    var reasons: Reasons = .{ .inner = h.acc.sink() };
    var cancel = std.atomic.Value(bool).init(false);
    try std.testing.expectEqual(Outcome.completed, try h.gw.run(empty_req, "anthropic/m", .{ .ctx = &reasons, .emitFn = Reasons.emit }, &cancel));
    try std.testing.expect(reasons.empty);
    try std.testing.expectEqualStrings("hello", (try h.acc.message()).text);
}

test "Retry-After: garbage is ignored, past the budget fails fast, and a redirect is a failure" {
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    var srv = try Server.start(&.{
        .{ .bytes = plainResponse("429 Too Many Requests", "Retry-After: soon\r\n", "") },
        .{ .bytes = plainResponse("429 Too Many Requests", "Retry-After: 99999999999999999999999\r\n", "") },
        .{ .bytes = anthropic_ok },
        .{ .bytes = plainResponse("429 Too Many Requests", "Retry-After: 400\r\n", "") },
        .{ .bytes = plainResponse("302 Found", "Location: http://127.0.0.1:1/\r\n", "") },
    });
    defer srv.deinit();
    var fut = try io.concurrent(Server.serve, .{ &srv, io });
    defer fut.cancel(io);
    var url_buf: [64]u8 = undefined;
    const h = try anthropicHarness(&srv, &url_buf);
    defer h.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    var rec = Recorder{};
    try std.testing.expectEqual(Outcome.completed, try h.gw.run(empty_req, "anthropic/m", rec.tee(h.acc.sink()), &cancel));
    try std.testing.expectEqual(@as(u32, 2), rec.retries);

    // 400 s exceeds the 300 s budget: no retry.
    var rec2 = Recorder{};
    var acc2 = Accumulator.init(std.testing.allocator);
    defer acc2.deinit();
    try std.testing.expectEqual(Outcome.failed, try h.gw.run(empty_req, "anthropic/m", rec2.tee(acc2.sink()), &cancel));
    try std.testing.expectEqual(@as(u32, 0), rec2.retries);
    try std.testing.expectEqual(@as(u16, 429), acc2.failure.?.status);

    var rec3 = Recorder{};
    var acc3 = Accumulator.init(std.testing.allocator);
    defer acc3.deinit();
    try std.testing.expectEqual(Outcome.failed, try h.gw.run(empty_req, "anthropic/m", rec3.tee(acc3.sink()), &cancel));
    try std.testing.expectEqual(@as(u32, 0), rec3.retries);
    try std.testing.expectEqual(@as(u16, 302), acc3.failure.?.status);
}

test "a missing API key fails without contacting the provider" {
    const h = try Harness.init("");
    defer h.deinit();
    try h.provider("anthropic", "http://127.0.0.1:1");
    var cancel = std.atomic.Value(bool).init(false);
    var rec = Recorder{};
    try std.testing.expectEqual(Outcome.failed, try h.gw.run(empty_req, "anthropic/m", rec.tee(h.acc.sink()), &cancel));
    try std.testing.expectEqual(@as(u32, 0), rec.retries);
    const f = h.acc.failure.?;
    try std.testing.expectEqual(event.ErrorKind.auth_expired, f.kind);
    try std.testing.expect(std.mem.indexOf(u8, f.message, "ANTHROPIC_API_KEY") != null);
}

test "the connect deadline stops a server that never answers" {
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    var srv = try Server.start(&.{});
    defer srv.deinit();
    // Nobody accepts: the connection sits in the backlog with no response.
    var url_buf: [64]u8 = undefined;
    const h = try anthropicHarness(&srv, &url_buf);
    defer h.deinit();
    h.cfg.timeouts.connect_ms = 100;
    h.cfg.retry.budget_ms = 1; // one retry, then fail
    var cancel = std.atomic.Value(bool).init(false);
    var rec = Recorder{};
    const t0 = nowAwake(io);
    try std.testing.expectEqual(Outcome.failed, try h.gw.run(empty_req, "anthropic/m", rec.tee(h.acc.sink()), &cancel));
    try std.testing.expect(nowAwake(io) - t0 < 2000);
    try std.testing.expectEqual(@as(u32, 1), rec.retries);
    try std.testing.expectEqual(event.ErrorKind.deadline, h.acc.failure.?.kind);
    try std.testing.expectEqual(@as(usize, 0), h.gw.orphans.items.len);
}

test "the idle deadline stops a stream that goes silent" {
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    const head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n";
    const chunk = "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"text\":\"x\"}}\n\n";
    const stalled = head ++ std.fmt.comptimePrint("{x}\r\n", .{chunk.len}) ++ chunk ++ "\r\n";
    var srv = try Server.start(&.{ .{ .bytes = stalled, .stall = true }, .{ .bytes = stalled, .stall = true } });
    defer srv.deinit();
    var fut = try io.concurrent(Server.serve, .{ &srv, io });
    defer fut.cancel(io);
    var url_buf: [64]u8 = undefined;
    const h = try anthropicHarness(&srv, &url_buf);
    defer h.deinit();
    h.cfg.timeouts.idle_ms = 150;
    h.cfg.retry.budget_ms = 1;
    var cancel = std.atomic.Value(bool).init(false);
    var rec = Recorder{};
    try std.testing.expectEqual(Outcome.failed, try h.gw.run(empty_req, "anthropic/m", rec.tee(h.acc.sink()), &cancel));
    try std.testing.expectEqual(@as(u32, 1), rec.retries);
    try std.testing.expectEqual(event.ErrorKind.deadline, h.acc.failure.?.kind);
    try std.testing.expect(std.mem.indexOf(u8, h.acc.failure.?.message, "idle_ms") != null);
}

test "cancel mid-stream returns cancelled promptly" {
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    const head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n";
    var srv = try Server.start(&.{.{ .bytes = head, .stall = true }});
    defer srv.deinit();
    var fut = try io.concurrent(Server.serve, .{ &srv, io });
    defer fut.cancel(io);
    var url_buf: [64]u8 = undefined;
    const h = try anthropicHarness(&srv, &url_buf);
    defer h.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    const Flip = struct {
        fn go(s: *Server, c: *std.atomic.Value(bool), i: std.Io) void {
            while (s.served.load(.acquire) == 0) i.sleep(.fromMilliseconds(5), .awake) catch return;
            i.sleep(.fromMilliseconds(50), .awake) catch return;
            c.store(true, .release);
        }
    };
    var flip = try io.concurrent(Flip.go, .{ &srv, &cancel, io });
    defer flip.cancel(io);
    const t0 = nowAwake(io);
    try std.testing.expectEqual(Outcome.cancelled, try h.gw.run(empty_req, "anthropic/m", h.acc.sink(), &cancel));
    try std.testing.expect(nowAwake(io) - t0 < 1000);
    try std.testing.expectEqual(@as(usize, 0), h.gw.orphans.items.len);
}

test "an attempt that ignores cancellation is left behind, not waited for" {
    const io = std.testing.io;
    var dog = try io.concurrent(watchdog, .{io});
    defer dog.cancel(io);
    const h = try Harness.init("");
    defer h.deinit();
    try h.provider("anthropic", "http://127.0.0.1:1");
    try h.env.put("ANTHROPIC_API_KEY", test_key);
    h.gw.abandon_grace_ms = 50;
    const Stuck = struct {
        release: std.atomic.Value(u32) = .init(0),
        fn run(ctx: *anyopaque) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            // Uncancelable, like a blocking DNS lookup.
            while (self.release.load(.acquire) == 0) std.testing.io.futexWaitUncancelable(u32, &self.release.raw, 0);
        }
    };
    var stuck: Stuck = .{};
    h.gw.before_request = .{ .ctx = &stuck, .run = Stuck.run };
    var cancel = std.atomic.Value(bool).init(false);
    const Flip = struct {
        fn go(c: *std.atomic.Value(bool), i: std.Io) void {
            i.sleep(.fromMilliseconds(50), .awake) catch return;
            c.store(true, .release);
        }
    };
    var flip = try io.concurrent(Flip.go, .{ &cancel, io });
    defer flip.cancel(io);
    const t0 = nowAwake(io);
    try std.testing.expectEqual(Outcome.cancelled, try h.gw.run(empty_req, "anthropic/m", h.acc.sink(), &cancel));
    try std.testing.expect(nowAwake(io) - t0 < 1000);
    try std.testing.expectEqual(@as(usize, 1), h.gw.orphans.items.len);
    try std.testing.expect(h.gw.busy());
    // Let it go; `deinit` (deferred above) reaps it, and the attempt never reaches the network.
    stuck.release.store(1, .release);
    io.futexWake(u32, &stuck.release.raw, 1);
}

test "Gemini usage is cumulative: only the last chunk's usage is forwarded" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var acc = Accumulator.init(gpa);
    defer acc.deinit();
    var cfg: config.Config = .{};
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var nc = try shared.net.Client.init(gpa, io, &env);
    defer nc.deinit();
    var creds = auth.credentials.Credentials.init(gpa, io, &env, "/nonexistent", &cfg, &nc);
    defer creds.deinit();
    var gw = Gateway.init(gpa, io, &env, &cfg, &nc, &creds);
    defer gw.deinit();
    const att = try Attempt.create(&gw, try providers.resolve("google-cloud", "m", null), null, acc.sink());
    defer att.destroy();
    // No blank lines between events (Vertex), three cumulative usage reports.
    var src = std.Io.Reader.fixed(
        "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"a\"}]}}],\"usageMetadata\":{\"promptTokenCount\":10,\"candidatesTokenCount\":1}}\n" ++
            "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"b\"}]}}],\"usageMetadata\":{\"promptTokenCount\":10,\"candidatesTokenCount\":2}}\n" ++
            "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"c\"}]},\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"promptTokenCount\":10,\"candidatesTokenCount\":3}}\n",
    );
    try att.consume(&src);
    try std.testing.expectEqualStrings("abc", (try acc.message()).text);
    try std.testing.expectEqual(@as(u64, 10), acc.usage.input_tokens);
    try std.testing.expectEqual(@as(u64, 3), acc.usage.output_tokens);
    try std.testing.expect(att.progress_ms.load(.acquire) > 0);
}

test "mid-stream decoder statuses classify sensibly" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var cfg: config.Config = .{};
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var nc = try shared.net.Client.init(gpa, io, &env);
    defer nc.deinit();
    var creds = auth.credentials.Credentials.init(gpa, io, &env, "/nonexistent", &cfg, &nc);
    defer creds.deinit();
    var gw = Gateway.init(gpa, io, &env, &cfg, &nc, &creds);
    defer gw.deinit();
    var acc = Accumulator.init(gpa);
    defer acc.deinit();
    const cases = [_]struct { status: u16, message: []const u8, want: recovery.Kind }{
        .{ .status = 529, .message = "Overloaded", .want = .server_error }, // anthropic overloaded/api_error
        .{ .status = 400, .message = "bad field", .want = .client_error }, // anthropic other error types
        .{ .status = 500, .message = "internal", .want = .server_error }, // gemini fallback, openai chat
        .{ .status = 429, .message = "quota", .want = .rate_limited }, // gemini in-range code
        .{ .status = 401, .message = "expired", .want = .auth_expired },
        .{ .status = 500, .message = "This model's maximum context length is 8192 tokens", .want = .context_overflow }, // openai chat
    };
    for (cases) |c| {
        const att = try Attempt.create(&gw, try providers.resolve("anthropic", "m", null), null, acc.sink());
        defer att.destroy();
        try std.testing.expectError(error.AttemptFailed, att.decoderFailure(.{ .kind = .http_status, .status = c.status, .message = c.message }));
        try std.testing.expectEqual(c.want, att.result.failure.kind);
    }
    const att = try Attempt.create(&gw, try providers.resolve("anthropic", "m", null), null, acc.sink());
    defer att.destroy();
    try std.testing.expectError(error.AttemptFailed, att.decoderFailure(.{ .kind = .stream_malformed, .message = "bad" }));
    try std.testing.expectEqual(recovery.Kind.client_error, att.result.failure.kind);
    try std.testing.expectEqual(event.ErrorKind.stream_malformed, att.result.failure.report.?);
}

test "C1 R14: a decoder's quota failure is a client error with status 429; a plain one a server error" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var cfg: config.Config = .{};
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var nc = try shared.net.Client.init(gpa, io, &env);
    defer nc.deinit();
    var creds = auth.credentials.Credentials.init(gpa, io, &env, "/nonexistent", &cfg, &nc);
    defer creds.deinit();
    var gw = Gateway.init(gpa, io, &env, &cfg, &nc, &creds);
    defer gw.deinit();
    var acc = Accumulator.init(gpa);
    defer acc.deinit();
    const quota = try Attempt.create(&gw, try providers.resolve("anthropic", "m", null), null, acc.sink());
    defer quota.destroy();
    try std.testing.expectError(error.AttemptFailed, quota.decoderFailure(.{ .kind = .http_status, .status = 429, .quota = true, .message = "m" }));
    try std.testing.expectEqual(recovery.Kind.client_error, quota.result.failure.kind);
    try std.testing.expectEqual(@as(u16, 429), quota.result.failure.status);
    const plain = try Attempt.create(&gw, try providers.resolve("anthropic", "m", null), null, acc.sink());
    defer plain.destroy();
    try std.testing.expectError(error.AttemptFailed, plain.decoderFailure(.{ .kind = .http_status, .status = 500, .message = "m" }));
    try std.testing.expectEqual(recovery.Kind.server_error, plain.result.failure.kind);
}

test "a failing fake step's body is classified like a provider's" {
    const h = try Harness.init("{\"fail\":{\"status\":400,\"body\":\"prompt is too long: 300000 tokens\"}}\n");
    defer h.deinit();
    var cancel = std.atomic.Value(bool).init(false);
    try std.testing.expectEqual(Outcome.failed, try h.gw.run(.{ .model = "m", .system = "", .messages = &.{}, .tools = &.{} }, "fake/m", h.acc.sink(), &cancel));
    try std.testing.expectEqual(event.ErrorKind.context_overflow, h.acc.failure.?.kind);
    try std.testing.expectEqualStrings("HTTP 400: prompt is too long: 300000 tokens", h.acc.failure.?.message);
}
