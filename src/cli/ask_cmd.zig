//! `cx ask`: one headless agent turn. Output is NDJSON (`--json`) or plain text (see
//! `sinks.zig`); nobody can answer a permission prompt, so a tool that needs one is
//! denied unless `--yes` was given, and the exit code says so.
//!
//! Exit codes: 0 done, 2 a tool was denied for want of `--yes`, 1 anything else
//! (failed, cancelled, usage or setup error).
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("../shared/shared.zig");
const agent = @import("../agent/agent.zig");
const runtime = @import("../runtime/runtime.zig");
const session = @import("../session/session.zig");
const config = @import("../config/config.zig");
const gateway = @import("../gateway/gateway.zig");
const tools = @import("../tools/tools.zig");
const sinks = @import("sinks.zig");
const chat = shared.chat;

pub const usage_text = "usage: cx ask [flags] <prompt>";
pub const no_model_text = "no model configured: pass --model provider/model or set \"model\" in ~/.cx/config.jsonc";
pub const no_session_text = "no session to continue in this project";
/// Most bytes of the prompt words joined with spaces.
pub const max_prompt_words_bytes = 64 * 1024;
/// Most bytes read from a non-terminal stdin.
pub const max_stdin_bytes = 1 << 20;
/// A new session's title: the first this many characters of its first prompt.
pub const title_chars = 60;

pub const AskArgs = struct {
    json: bool = false,
    yes: bool = false,
    cont: bool = false,
    help: bool = false,
    resume_id: ?[]const u8 = null,
    model: ?[]const u8 = null,
    /// Positional words joined with single spaces. Points into a static buffer that
    /// the next `parseAskArgs` call overwrites.
    prompt_words_joined: []const u8 = "",
};

pub const ParseError = error{ MissingValue, UnknownFlag, PromptTooLong, ConflictingFlags };

var joined_buf: [max_prompt_words_bytes]u8 = undefined;

/// Parses argv after "ask". Flags may appear anywhere; `--` ends them.
pub fn parseAskArgs(args: []const []const u8) ParseError!AskArgs {
    var a: AskArgs = .{};
    var n: usize = 0;
    var flags = true;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (flags and arg.len > 1 and arg[0] == '-') {
            if (eql(arg, "--")) {
                flags = false;
            } else if (eql(arg, "--json")) {
                a.json = true;
            } else if (eql(arg, "--yes")) {
                a.yes = true;
            } else if (eql(arg, "-c") or eql(arg, "--continue")) {
                a.cont = true;
            } else if (eql(arg, "-h") or eql(arg, "--help")) {
                a.help = true;
            } else if (eql(arg, "-r") or eql(arg, "--resume")) {
                i += 1;
                if (i == args.len) return error.MissingValue;
                a.resume_id = args[i];
            } else if (eql(arg, "--model")) {
                i += 1;
                if (i == args.len) return error.MissingValue;
                a.model = args[i];
            } else return error.UnknownFlag;
            continue;
        }
        const sep: usize = if (n > 0) 1 else 0;
        if (n + sep + arg.len > joined_buf.len) return error.PromptTooLong;
        if (sep == 1) joined_buf[n] = ' ';
        @memcpy(joined_buf[n + sep ..][0..arg.len], arg);
        n += sep + arg.len;
    }
    if (a.cont and a.resume_id != null) return error.ConflictingFlags;
    a.prompt_words_joined = joined_buf[0..n];
    return a;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn exitCode(status: agent.TurnResult.Status) u8 {
    return switch (status) {
        .done => 0,
        .denied_noninteractive => 2,
        .failed, .cancelled => 1,
    };
}

pub const Ctx = struct {
    /// Must be thread-safe (see `agent.Turn.gpa`).
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    /// Absolute.
    cwd: []const u8,
    /// What stdin held when it is not a terminal; null when it is.
    stdin_text: ?[]const u8,
    /// Install the SIGINT/SIGTERM/SIGHUP handlers for the turn (off in tests).
    handle_sigint: bool,
    /// Plain mode streams text only to a terminal; otherwise it holds each step's text
    /// until the step completed, so a retried stream is not repeated (`sinks.PlainSink.hold`).
    stdout_tty: bool = false,
};

/// argv after "ask". Returns the exit code.
pub fn run(init: std.process.Init, args: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const a = parseAskArgs(args) catch |e| return usageError(err, e);
    if (a.help) {
        try out.print("{s}\n", .{usage_text});
        return 0;
    }
    const stdin = std.Io.File.stdin();
    var stdin_text: ?[]u8 = null;
    defer if (stdin_text) |t| gpa.free(t);
    if (!(stdin.isTty(io) catch true)) {
        var buf: [4096]u8 = undefined;
        var r = stdin.readerStreaming(io, &buf);
        stdin_text = r.interface.allocRemaining(gpa, .limited(max_stdin_bytes)) catch |e| switch (e) {
            error.StreamTooLong => {
                try err.print("cx: stdin is larger than {d} bytes\n", .{max_stdin_bytes});
                return 1;
            },
            else => |x| return x,
        };
    }
    const cwd = try shared.paths.cwdAlloc(gpa, io);
    defer gpa.free(cwd);
    return execute(.{
        .gpa = gpa,
        .io = io,
        .env = init.environ_map,
        .cwd = cwd,
        .stdin_text = stdin_text,
        .handle_sigint = true,
        .stdout_tty = std.Io.File.stdout().isTty(io) catch false,
    }, a, out, err);
}

fn usageError(err: *std.Io.Writer, e: ParseError) !u8 {
    switch (e) {
        error.MissingValue => try err.writeAll("cx: --model and --resume need a value\n"),
        error.UnknownFlag => try err.writeAll("cx: unknown flag\n"),
        error.PromptTooLong => try err.print("cx: prompt longer than {d} bytes; pipe long input on stdin\n", .{max_prompt_words_bytes}),
        error.ConflictingFlags => try err.writeAll("cx: use --continue or --resume, not both\n"),
    }
    try err.print("{s}\n", .{usage_text});
    return 1;
}

/// Runs one turn for already parsed arguments.
pub fn execute(ctx: Ctx, a: AskArgs, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    const gpa = ctx.gpa;
    const prompt = try buildPrompt(gpa, a.prompt_words_joined, ctx.stdin_text);
    defer gpa.free(prompt);
    // A blank prompt is a usage error: providers reject blank user content.
    if (chat.isBlank(prompt)) {
        try err.print("{s}\n", .{usage_text});
        return 1;
    }

    const rt = runtime.Runtime.initWith(gpa, ctx.io, ctx.env, ctx.cwd, err) catch |e| {
        if (e == error.ConfigInvalid) {
            try fail(err, config.lastError());
        } else try err.print("cx: could not start: {t}\n", .{e});
        return 1;
    };
    defer rt.deinit();

    const resumed = a.cont or a.resume_id != null;
    // Model precedence: --model, then (when resuming) the session's recorded model,
    // then config, then CX_MODEL. A new session needs one before it is created.
    const fallback_model = rt.cfg.model orelse nonEmpty(ctx.env.get("CX_MODEL"));
    if (!resumed and a.model == null and fallback_model == null) {
        try fail(err, no_model_text);
        return 1;
    }

    const sess = openSession(rt, a, a.model orelse fallback_model orelse "", err) catch |e| switch (e) {
        error.Reported => return 1,
        else => |x| return x,
    };
    var sess_open = true;
    defer if (sess_open) sess.close();

    var model_arena = std.heap.ArenaAllocator.init(gpa);
    defer model_arena.deinit();
    const recorded: ?[]const u8 = if (resumed and a.model == null) blk: {
        const m = readMeta(model_arena.allocator(), ctx.io, sess) orelse break :blk null;
        break :blk nonEmpty(m.model);
    } else null;
    const model = a.model orelse recorded orelse fallback_model orelse {
        try fail(err, no_model_text);
        return 1;
    };

    var history_arena = std.heap.ArenaAllocator.init(gpa);
    defer history_arena.deinit();
    const ha = history_arena.allocator();
    var history: std.ArrayList(chat.Message) = .empty;
    if (resumed) try replayInto(gpa, ha, sess, &history);

    var ui: Ui = if (a.json) .{ .json = .{ .w = out } } else .{ .plain = .{ .out = out, .err = err, .hold = if (ctx.stdout_tty) null else gpa } };
    defer switch (ui) {
        .plain => |*p| p.deinit(),
        .json => {},
    };
    var turn: agent.Turn = .{
        .gpa = gpa,
        .io = ctx.io,
        .env = ctx.env,
        .cfg = &rt.cfg,
        .gw = &rt.gw,
        .registry = &rt.registry,
        .session = sess,
        .history = &history,
        .history_arena = ha,
        .surface = ui.surface(),
        .cancel = &rt.cancel,
        .model_ref = model,
        .root = rt.root,
        .cwd = rt.cwd,
        .yes = a.yes,
        .tool_state = &rt.tool_state,
        .net = &rt.net,
    };

    if (ctx.handle_sigint) installCancelSignals(&rt.cancel);
    const outcome = agent.runTurn(&turn, prompt);
    if (ctx.handle_sigint) restoreCancelSignals();

    var status: []const u8 = "failed";
    var steps: u32 = 0;
    var code: u8 = 1;
    if (outcome) |r| {
        status = @tagName(r.status);
        steps = r.steps;
        code = exitCode(r.status);
    } else |e| {
        if (e == error.OutOfMemory) return e;
        // Most likely the output went away (a closed pipe) or the session disk failed.
        err.print("cx: the turn stopped: {t}\n", .{e}) catch {};
        err.flush() catch {};
    }

    updateMeta(gpa, ctx.io, sess, rt.root, model, prompt) catch |e| {
        err.print("cx: warning: could not update the session meta: {t}\n", .{e}) catch {};
    };
    var id_buf: [20]u8 = undefined;
    const id_len = sess.id.len;
    @memcpy(id_buf[0..id_len], sess.id);
    sess.close();
    sess_open = false;

    const id = id_buf[0..id_len];
    switch (ui) {
        .json => |*j| j.turnEnd(status, steps, id) catch {},
        .plain => |*p| p.turnEnd(status, id) catch {},
    }
    return code;
}

fn nonEmpty(s: ?[]const u8) ?[]const u8 {
    const v = s orelse return null;
    return if (v.len == 0) null else v;
}

/// Prints `cx: <msg>` with control bytes as '?' (messages may quote repo text).
fn fail(err: *std.Io.Writer, msg: []const u8) !void {
    try err.writeAll("cx: ");
    for (msg) |c| try err.writeByte(if (c < 0x20 or c == 0x7f) '?' else c);
    try err.writeByte('\n');
}

/// The words, then stdin (its trailing newlines trimmed) on a new line. Stdin that is
/// only whitespace adds nothing. Caller owns the result.
pub fn buildPrompt(gpa: std.mem.Allocator, words: []const u8, stdin_text: ?[]const u8) ![]u8 {
    const raw = stdin_text orelse "";
    const piped = if (std.mem.trim(u8, raw, " \t\r\n").len == 0) "" else std.mem.trimEnd(u8, raw, "\r\n");
    if (piped.len == 0) return gpa.dupe(u8, words);
    if (words.len == 0) return gpa.dupe(u8, piped);
    return std.mem.concat(gpa, u8, &.{ words, "\n", piped });
}

/// Opens the session `a` asks for, or creates one. Errors the user should see are
/// printed and returned as `error.Reported`.
fn openSession(rt: *runtime.Runtime, a: AskArgs, model: []const u8, err: *std.Io.Writer) !*session.Session {
    if (a.cont) {
        const id = try rt.store.newest(rt.gpa, rt.root) orelse {
            try fail(err, no_session_text);
            return error.Reported;
        };
        defer rt.gpa.free(id);
        return openId(rt, id, err);
    }
    if (a.resume_id) |id| return openId(rt, id, err);
    return rt.store.create(rt.root, model) catch |e| {
        try err.print("cx: could not create a session: {t}\n", .{e});
        return error.Reported;
    };
}

fn openId(rt: *runtime.Runtime, id: []const u8, err: *std.Io.Writer) !*session.Session {
    return rt.store.open(rt.root, id) catch |e| {
        var buf: [128]u8 = undefined;
        const msg = switch (e) {
            error.SessionInUse => std.fmt.bufPrint(&buf, "session {s} is in use by another cx process", .{printableId(id)}),
            error.SessionNotFound => std.fmt.bufPrint(&buf, "session {s} not found in this project", .{printableId(id)}),
            else => std.fmt.bufPrint(&buf, "could not open session {s}: {t}", .{ printableId(id), e }),
        } catch "could not open the session";
        try fail(err, msg);
        return error.Reported;
    };
}

/// User-typed ids are echoed only when well-formed (20 lowercase hex characters).
fn printableId(id: []const u8) []const u8 {
    if (id.len != 20) return "<invalid id>";
    for (id) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return "<invalid id>",
    };
    return id;
}

/// Loads the session's history. Tool calls a kill left without a result get
/// `interrupted` results, and those at the end of the log are appended to it now, so
/// the log itself is repaired before the new turn is written after it.
fn replayInto(gpa: std.mem.Allocator, ha: std.mem.Allocator, sess: *session.Session, history: *std.ArrayList(chat.Message)) !void {
    const bytes = try sess.logBytes(gpa);
    defer gpa.free(bytes);
    const h = try session.replay.load(ha, bytes);
    try history.appendSlice(ha, h.messages);
    if (h.repaired_tail == 0) return;
    for (h.messages[h.messages.len - h.repaired_tail ..]) |m| try sess.append(.{ .message = m });
    try sess.sync();
}

/// Sets `updated_ms` and `model`, and the title if the session has none yet.
fn updateMeta(gpa: std.mem.Allocator, io: std.Io, sess: *session.Session, root: []const u8, model: []const u8, prompt: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    const now = std.Io.Timestamp.now(io, .real).toMilliseconds();
    var meta: session.Meta = readMeta(ar, io, sess) orelse .{ .id = sess.id, .project_root = root, .created_ms = now, .updated_ms = now };
    meta.updated_ms = now;
    meta.model = model;
    var title_buf: [title_chars * 4]u8 = undefined;
    if (meta.title.len == 0) meta.title = makeTitle(&title_buf, prompt);
    try sess.writeMeta(meta);
}

/// The session's `meta.json`, or null if it is missing or unreadable. Lives in `ar`.
fn readMeta(ar: std.mem.Allocator, io: std.Io, sess: *session.Session) ?session.Meta {
    const path = std.fs.path.join(ar, &.{ sess.dir_path, "meta.json" }) catch return null;
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, ar, .limited(1 << 20)) catch return null;
    return std.json.parseFromSliceLeaky(session.Meta, ar, text, .{ .ignore_unknown_fields = true }) catch null;
}

/// The first `title_chars` characters of `prompt` on one line, as valid UTF-8:
/// whitespace and control bytes become spaces, invalid bytes '?'.
pub fn makeTitle(buf: *[title_chars * 4]u8, prompt: []const u8) []const u8 {
    const p = std.mem.trim(u8, prompt, " \t\r\n");
    var n: usize = 0;
    var chars: usize = 0;
    var i: usize = 0;
    while (i < p.len and chars < title_chars) : (chars += 1) {
        const len = std.unicode.utf8ByteSequenceLength(p[i]) catch 0;
        if (len == 0 or i + len > p.len or !std.unicode.utf8ValidateSlice(p[i .. i + len])) {
            buf[n] = '?';
            n += 1;
            i += 1;
            continue;
        }
        if (len == 1) {
            const c = p[i];
            buf[n] = if (c < 0x20 or c == 0x7f) ' ' else c;
        } else if (len == 2 and p[i] == 0xC2 and p[i + 1] <= 0x9f) {
            buf[n] = ' '; // C1 control
            n += 1;
            i += 2;
            continue;
        } else @memcpy(buf[n..][0..len], p[i .. i + len]);
        n += len;
        i += len;
    }
    return buf[0..n];
}

/// The `agent.Surface` for one `cx ask` run.
const Ui = union(enum) {
    json: sinks.JsonSink,
    plain: sinks.PlainSink,

    fn surface(self: *Ui) agent.Surface {
        return .{
            .ctx = self,
            .onEventFn = onEvent,
            .onToolStartFn = onToolStart,
            .onToolResultFn = onToolResult,
            .askPermissionFn = askPermission,
            .wants_previews = false,
            .asker = null,
        };
    }
    fn of(ctx: *anyopaque) *Ui {
        return @ptrCast(@alignCast(ctx));
    }
    fn onEvent(ctx: *anyopaque, ev: gateway.Event) anyerror!void {
        switch (of(ctx).*) {
            .json => |*j| try j.event(ev),
            .plain => |*p| try p.event(ev),
        }
    }
    fn onToolStart(ctx: *anyopaque, call: chat.ToolCall) anyerror!void {
        switch (of(ctx).*) {
            .json => |*j| try j.toolStart(call),
            .plain => |*p| try p.toolStart(call),
        }
    }
    fn onToolResult(ctx: *anyopaque, r: chat.ToolResult) anyerror!void {
        switch (of(ctx).*) {
            .json => |*j| try j.toolResult(r),
            .plain => |*p| try p.toolResult(r),
        }
    }
    /// Headless: nobody can answer. (`--yes` approves before this is asked.)
    fn askPermission(_: *anyopaque, _: chat.ToolCall, _: ?tools.Preview) agent.Decision {
        return .deny_noninteractive;
    }
};

// ---------------------------------------------------------------- SIGINT, SIGTERM, SIGHUP
//
// The first of these signals sets the runtime's cancel flag, which the turn polls, so a
// running tool's process group is stopped before cx exits (dying on the default action
// would leave it running); a second one exits at once with code 1. The handler only
// touches atomics and `_exit`.

const cancel_signals = [_]std.posix.SIG{ .INT, .TERM, .HUP };

var signal_count = std.atomic.Value(u8).init(0);
var cancel_flag = std.atomic.Value(?*std.atomic.Value(bool)).init(null);
var saved_actions: [cancel_signals.len]std.posix.Sigaction = undefined;

fn onCancelSignal(_: std.posix.SIG) callconv(.c) void {
    if (signal_count.fetchAdd(1, .monotonic) >= 1) exitNow(1);
    if (cancel_flag.load(.acquire)) |c| c.store(true, .release);
}

/// Async-signal-safe exit: libc's `exit` runs atexit handlers, `_exit` does not.
fn exitNow(code: u8) noreturn {
    if (builtin.link_libc) std.c._exit(code);
    std.process.exit(code);
}

fn installCancelSignals(flag: *std.atomic.Value(bool)) void {
    signal_count.store(0, .monotonic);
    cancel_flag.store(flag, .release);
    const act: std.posix.Sigaction = .{ .handler = .{ .handler = onCancelSignal }, .mask = std.posix.sigemptyset(), .flags = 0 };
    for (cancel_signals, &saved_actions) |sig, *saved| std.posix.sigaction(sig, &act, saved);
}

/// Puts back the handlers `installCancelSignals` replaced, then forgets the flag.
fn restoreCancelSignals() void {
    for (cancel_signals, &saved_actions) |sig, *saved| std.posix.sigaction(sig, saved, null);
    cancel_flag.store(null, .release);
    signal_count.store(0, .monotonic);
}

// ---------------------------------------------------------------- tests

test "parseAskArgs handles flags and joins the prompt" {
    const a = try parseAskArgs(&.{ "--json", "--model", "anthropic/x", "fix", "the", "bug", "--yes" });
    try std.testing.expect(a.json and a.yes);
    try std.testing.expectEqualStrings("anthropic/x", a.model.?);
    try std.testing.expectEqualStrings("fix the bug", a.prompt_words_joined);
    try std.testing.expectError(error.MissingValue, parseAskArgs(&.{"--model"}));
    const r = try parseAskArgs(&.{ "-r", "abc", "go" });
    try std.testing.expectEqualStrings("abc", r.resume_id.?);
}

test "parseAskArgs: --continue, --, unknown flags, conflicts, and the 64 KiB cap" {
    const c = try parseAskArgs(&.{ "-c", "--", "--json", "-" });
    try std.testing.expect(c.cont and !c.json);
    try std.testing.expectEqualStrings("--json -", c.prompt_words_joined);
    try std.testing.expectError(error.UnknownFlag, parseAskArgs(&.{ "--bogus", "x" }));
    try std.testing.expectError(error.ConflictingFlags, parseAskArgs(&.{ "-c", "-r", "abc" }));
    try std.testing.expectError(error.MissingValue, parseAskArgs(&.{ "x", "-r" }));
    const big = shared.text.repeat("y", max_prompt_words_bytes / 2);
    _ = try parseAskArgs(&.{ big[0 .. big.len - 1], big });
    try std.testing.expectError(error.PromptTooLong, parseAskArgs(&.{ big, big }));
}

test "exit codes: done 0, denied_noninteractive 2, failed and cancelled 1" {
    try std.testing.expectEqual(@as(u8, 0), exitCode(.done));
    try std.testing.expectEqual(@as(u8, 2), exitCode(.denied_noninteractive));
    try std.testing.expectEqual(@as(u8, 1), exitCode(.failed));
    try std.testing.expectEqual(@as(u8, 1), exitCode(.cancelled));
}

test "buildPrompt appends trimmed stdin on a new line and ignores blank stdin" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { words: []const u8, stdin: ?[]const u8, want: []const u8 }{
        .{ .words = "fix", .stdin = null, .want = "fix" },
        .{ .words = "fix", .stdin = "log line\n\n", .want = "fix\nlog line" },
        .{ .words = "fix", .stdin = " \n\t\n", .want = "fix" },
        .{ .words = "", .stdin = "only stdin\r\n", .want = "only stdin" },
        .{ .words = "", .stdin = "", .want = "" },
    };
    for (cases) |c| {
        const p = try buildPrompt(gpa, c.words, c.stdin);
        defer gpa.free(p);
        try std.testing.expectEqualStrings(c.want, p);
    }
}

test "makeTitle keeps 60 characters on one line as valid UTF-8" {
    var buf: [title_chars * 4]u8 = undefined;
    try std.testing.expectEqualStrings("fix the bug in x", makeTitle(&buf, "  fix the\nbug\tin x\n"));
    const long = shared.text.repeat("é", 70);
    const t = makeTitle(&buf, long);
    try std.testing.expectEqual(@as(usize, 120), t.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(t));
    try std.testing.expectEqualStrings("a?b c ", makeTitle(&buf, "a\xffb\xc2\x9bc\x1b"));
}

test "SIGINT, SIGTERM and SIGHUP set the cancel flag once installed, and restore puts the old handlers back" {
    var before: [cancel_signals.len]std.posix.Sigaction = undefined;
    for (cancel_signals, &before) |sig, *b| std.posix.sigaction(sig, null, b);
    for (cancel_signals) |sig| {
        var flag = std.atomic.Value(bool).init(false);
        installCancelSignals(&flag);
        defer restoreCancelSignals();
        try std.posix.raise(sig);
        try std.testing.expect(flag.load(.acquire));
        try std.testing.expectEqual(@as(u8, 1), signal_count.load(.monotonic));
    }
    for (cancel_signals, before) |sig, b| {
        var after: std.posix.Sigaction = undefined;
        std.posix.sigaction(sig, null, &after);
        try std.testing.expectEqual(b.handler.handler, after.handler.handler);
    }
    try std.testing.expect(cancel_flag.load(.acquire) == null);
}

test {
    _ = @import("ask_test.zig");
}
