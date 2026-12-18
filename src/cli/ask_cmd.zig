//! `cx ask`: one headless agent turn. Output is NDJSON (`--json`) or plain text (see
//! `sinks.zig`); nobody can answer a permission prompt, so a call that needs one is denied,
//! and the exit code says so. `--yes` approves such calls, except those that are dangerous or
//! that a "deny" rule may cover.
//!
//! Exit codes: 0 done, 2 a call was denied as nobody could be asked or a hook blocked the
//! message, 1 anything else (failed, cancelled, usage or setup error).
const std = @import("std");
const shared = @import("../shared/shared.zig");
const agent = @import("../agent/agent.zig");
const runtime = @import("../runtime/runtime.zig");
const config = @import("../config/config.zig");
const gateway = @import("../gateway/gateway.zig");
const permissions = @import("../permissions/permissions.zig");
const skills = @import("../skills/skills.zig");
const subagent = @import("../subagent/subagent.zig");
const sinks = @import("sinks.zig");
const chat = shared.chat;

pub const usage_text = "usage: cx ask [--json] [--model <p/m>] [--mode <mode>] [--agent <name>] [--yes] [--trust-project] [-c | -r <id>] <prompt>";
/// M3a R9: on stderr, once, when the project's hooks and servers do not run; a part whose count
/// is 0 is left out. The longest line, with two 20-digit counts, is under 200 bytes, so the
/// writes into 256 bytes cannot fail.
pub fn skippedLine(buf: *[256]u8, hooks_: usize, servers: usize) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    if (hooks_ > 0) w.print("{d} project hook{s}", .{ hooks_, if (hooks_ == 1) "" else "s" }) catch unreachable;
    if (hooks_ > 0 and servers > 0) w.writeAll(" and ") catch unreachable;
    if (servers > 0) w.print("{d} project MCP server{s}", .{ servers, if (servers == 1) "" else "s" }) catch unreachable;
    w.writeAll(" skipped: this project is not trusted; answer the question in cx, or pass --trust-project") catch unreachable;
    return w.buffered();
}
pub const no_model_text = "no model configured: pass --model provider/model or set \"model\" in ~/.cx/config.jsonc";
/// Most bytes of the prompt words joined with spaces.
pub const max_prompt_words_bytes = 64 * 1024;
/// Most bytes read from a non-terminal stdin.
pub const max_stdin_bytes = 1 << 20;

pub const AskArgs = struct {
    json: bool = false,
    yes: bool = false,
    cont: bool = false,
    help: bool = false,
    resume_id: ?[]const u8 = null,
    model: ?[]const u8 = null,
    mode: ?permissions.Mode = null,
    /// M3b R9: the primary agent of this turn.
    agent: ?[]const u8 = null,
    /// R10: the project's hooks run this time, whatever is stored; nothing is stored.
    trust_project: bool = false,
    /// Positional words joined with single spaces. Points into a static buffer that
    /// the next `parseAskArgs` call overwrites.
    prompt_words_joined: []const u8 = "",
};

pub const ParseError = error{ MissingValue, UnknownFlag, PromptTooLong, ConflictingFlags, UnknownMode };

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
            } else if (eql(arg, "--trust-project")) {
                a.trust_project = true;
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
            } else if (eql(arg, "--mode")) {
                i += 1;
                if (i == args.len) return error.MissingValue;
                a.mode = permissions.Mode.parse(args[i]) orelse return error.UnknownMode;
            } else if (eql(arg, "--agent")) {
                i += 1;
                if (i == args.len) return error.MissingValue;
                a.agent = args[i];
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
        .denied_noninteractive, .blocked => 2,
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
    /// M3a R17: set after the servers ended: whether one left a task stuck where no cancel
    /// reaches it (`Manager.leaked`), so that the process must end through `std.process.exit`.
    mcp_leaked: ?*bool = null,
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
    var leaked = false;
    const result = execute(.{
        .gpa = gpa,
        .io = io,
        .env = init.environ_map,
        .cwd = cwd,
        .stdin_text = stdin_text,
        .handle_sigint = true,
        .stdout_tty = std.Io.File.stdout().isTty(io) catch false,
        .mcp_leaked = &leaked,
    }, a, out, err);
    if (leaked) {
        // std's exit would join the thread of the stuck task: end here, output flushed first.
        const code = result catch |e| blk: {
            err.print("cx: {t}\n", .{e}) catch {};
            break :blk 1;
        };
        out.flush() catch {};
        err.flush() catch {};
        shared.process.killAll();
        std.process.exit(code);
    }
    return result;
}

fn usageError(err: *std.Io.Writer, e: ParseError) !u8 {
    switch (e) {
        error.MissingValue => try err.writeAll("cx: --model, --mode, --agent and --resume need a value\n"),
        error.UnknownFlag => try err.writeAll("cx: unknown flag\n"),
        error.UnknownMode => try err.writeAll("cx: --mode must be ask, accept-edits, auto or full-access\n"),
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
            try fail(gpa, err, config.lastError());
        } else try err.print("cx: could not start: {t}\n", .{e});
        return 1;
    };
    defer rt.deinit();
    // R17: from before the servers start until after they end, SIGINT/SIGTERM/SIGHUP only set
    // `rt.cancel` (a second SIGINT or SIGTERM ends every command group and cx at once): on the
    // default action cx would die with server groups alive and remote sessions open.
    if (ctx.handle_sigint) installCancelSignals(&rt.cancel);
    // Before `rt.deinit` (defers run last first): the servers end here, and the caller learns
    // whether one left a stuck task behind; the old handlers come back only after that.
    defer {
        rt.mcp.shutdown();
        if (ctx.mcp_leaked) |flag| flag.* = rt.mcp.leaked();
        if (ctx.handle_sigint) restoreCancelSignals();
    }
    if (a.mode) |m| rt.permissions.setMode(m);
    // R10: nobody can be asked, so only a stored "yes" or the flag lets the project's hooks run.
    rt.hooks.setProjectRuns(ctx.io, a.trust_project or rt.trust_answer == true);
    if (rt.hooks.hasProject() and !rt.hooks.projectRuns(ctx.io)) {
        var buf: [256]u8 = undefined;
        sinks.warning(err, skippedLine(&buf, rt.hooks.project.len, rt.hooks.projectServers())) catch {};
    }
    // M3a R8, R10: the user's servers, and the project's when the answer above lets them. The
    // trust goes only through `startMcp` (`hooks.projectRuns`): never `setProjectTrusted` here.
    try rt.startMcp();
    printMcpEvents(rt, err);
    if (rt.cancel.load(.acquire)) return cancelledStarting(err);
    // R28: once per run; the conversation borrows the set.
    var skill_set = try skills.find(gpa, ctx.io, rt.home, rt.root);
    defer skill_set.deinit();
    // M3b R3–R5, R9: the agents; what was skipped, once; a refused --agent before a session.
    try rt.findAgents();
    var agent_arena = std.heap.ArenaAllocator.init(gpa);
    defer agent_arena.deinit();
    for (try rt.agents.startLines(agent_arena.allocator())) |l| sinks.warning(err, l) catch {};
    if (a.agent) |g| if (rt.agents.primary(g) == null) {
        try fail(gpa, err, try subagent.discover.refusedCliText(agent_arena.allocator(), g));
        return 1;
    };
    if (rt.cancel.load(.acquire)) return cancelledStarting(err);

    const resumed = a.cont or a.resume_id != null;
    // Model precedence: --model, then (when resuming) the session's recorded model, then the
    // agent's, then config, then CX_MODEL. A new session needs one before it is created.
    const fallback_model = rt.cfg.model orelse nonEmpty(ctx.env.get("CX_MODEL"));
    const first_agent = subagent.choose(&rt.agents, a.agent, "", rt.cfg.default_agent).agent;
    if (!resumed and a.model == null and first_agent.model == null and fallback_model == null) {
        try fail(gpa, err, no_model_text);
        return 1;
    }

    // M3a R12: a new session waits for starting servers before it exists, so that SIGINT
    // meanwhile leaves no empty session behind. A resumed one waits in `prepareTools` below.
    if (!resumed) {
        const waited = rt.mcp.waitStarting(&rt.cancel);
        printMcpEvents(rt, err);
        waited catch |e| switch (e) {
            error.Canceled => return e,
            error.Cancelled => return cancelledStarting(err),
        };
    }
    // The last look before a session opens; a signal after it ends the turn below as cancelled.
    if (rt.cancel.load(.acquire)) return cancelledStarting(err);
    const conv = openConversation(rt, a, a.model orelse first_agent.model orelse fallback_model orelse "", err) catch |e| switch (e) {
        error.Reported => return 1,
        else => |x| return x,
    };
    var conv_open = true;
    defer if (conv_open) conv.close();
    conv.skills = &skill_set;

    const chosen = subagent.choose(&rt.agents, a.agent, conv.recorded_agent, rt.cfg.default_agent);
    if (chosen.fell_back) |n| sinks.warning(err, try subagent.discover.fellBackText(agent_arena.allocator(), n)) catch {};
    const model = a.model orelse (if (resumed) nonEmpty(conv.recorded_model) else null) orelse chosen.agent.model orelse fallback_model orelse {
        try fail(gpa, err, no_model_text);
        return 1;
    };
    if (resumed) loadConversation(conv, err) catch |e| switch (e) {
        error.Reported => return 1,
        else => |x| return x,
    };

    var ui: Ui = if (a.json) .{ .json = .{ .w = out, .err = err } } else .{ .plain = .{ .out = out, .err = err, .hold = if (ctx.stdout_tty) null else gpa } };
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
        .session = conv.sess,
        .history = &conv.history,
        .history_arena = conv.arena.allocator(),
        .surface = ui.surface(),
        .cancel = &rt.cancel,
        .model_ref = model,
        .root = rt.root,
        .cwd = rt.cwd,
        .yes = a.yes,
        .tool_state = &rt.tool_state,
        .permissions = &rt.permissions,
        .net = &rt.net,
        .gauge = &conv.gauge,
        .hooks = &rt.hooks,
        .hook_session = &conv.hook_session,
        .skills = &skill_set,
    };
    // M3b R1, R6–R8: next to `turn`, which points into it.
    var running: subagent.Running = undefined;
    running.init(chosen.agent);
    running.apply(&turn, rt.cfg.max_steps);
    // M3b R14–R27: the turn's `task` calls; next to `turn`, which points into it.
    var runner: subagent.Runner = undefined;
    try runner.init(gpa, &turn, .{ .store = &rt.store, .agents = &rt.agents, .parent = chosen.agent, .max_steps = rt.cfg.max_steps });
    defer runner.deinit();

    // M3a R12, R13: the first request waits for starting servers (a resumed session's wait; a
    // new one's is over), SIGINT meanwhile (or since the session opened) cancels the turn; then
    // the turn uses the set fixed here. Its errors become the outcome.
    var waited = std.heap.ArenaAllocator.init(gpa);
    defer waited.deinit();
    const prepared = rt.prepareTools(waited.allocator(), conv);
    printMcpEvents(rt, err);
    const outcome: anyerror!agent.TurnResult = if (prepared) |line| run: {
        if (line) |text| sinks.warning(err, text) catch {};
        turn.registry = &conv.mcp.?.registry;
        turn.mcp = conv.mcp;
        break :run agent.runTurn(&turn, prompt);
    } else |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        error.Cancelled => .{ .status = .cancelled, .steps = 0, .usage = .{} },
    };
    // Cancelled while waiting: no request was sent, so the meta stays as it was.
    const waited_out = if (prepared) |_| false else |_| true;
    printMcpEvents(rt, err);
    // The turn is over: its background jobs end now (once the old handlers are back, a signal
    // would end cx at once).
    rt.tool_state.shells.killRunning(ctx.io);

    var status: []const u8 = "failed";
    var steps: u32 = 0;
    var code: u8 = 1;
    // R17: a blocked message is not logged, so the session's meta stays as it was.
    var blocked = false;
    if (outcome) |r| {
        status = @tagName(r.status);
        steps = r.steps;
        code = exitCode(r.status);
        blocked = r.status == .blocked;
    } else |e| {
        if (e == error.OutOfMemory or e == error.Canceled) return e;
        // Most likely the output went away (a closed pipe) or the session disk failed.
        err.print("cx: the turn stopped: {t}\n", .{e}) catch {};
        err.flush() catch {};
    }

    if (!blocked and !waited_out) conv.updateMeta(model, chosen.agent.name, null, prompt) catch |e| {
        err.print("cx: warning: could not update the session meta: {t}\n", .{e}) catch {};
    };
    var id_buf: [20]u8 = undefined;
    const id_len = conv.sess.id.len;
    @memcpy(id_buf[0..id_len], conv.sess.id);
    conv.close();
    conv_open = false;

    const id = id_buf[0..id_len];
    switch (ui) {
        .json => |*j| j.turnEnd(status, steps, id) catch {},
        .plain => |*p| p.turnEnd(status, id) catch {},
    }
    return code;
}

/// SIGINT before the conversation was opened: no session was made (a resumed one is untouched).
fn cancelledStarting(err: *std.Io.Writer) u8 {
    err.writeAll("cx: cancelled while MCP servers started; no session was created\n") catch {};
    err.flush() catch {};
    return exitCode(.cancelled);
}

fn nonEmpty(s: ?[]const u8) ?[]const u8 {
    const v = s orelse return null;
    return if (v.len == 0) null else v;
}

/// M3a R29: what the servers did since the last look, as `cx: warning: MCP …` lines (the
/// manager redacted them; `sinks.warning` cleans each of terminal controls).
fn printMcpEvents(rt: *runtime.Runtime, err: *std.Io.Writer) void {
    var arena = std.heap.ArenaAllocator.init(rt.gpa);
    defer arena.deinit();
    const lines = rt.mcp.takeEvents(arena.allocator()) catch return;
    for (lines) |l| sinks.warning(err, l) catch {};
}

/// Prints `cx: <msg>` in one line, safe for a terminal: messages may quote repo text.
fn fail(gpa: std.mem.Allocator, err: *std.Io.Writer, msg: []const u8) !void {
    const safe = try shared.sanitize.line(gpa, msg);
    defer gpa.free(safe);
    try err.print("cx: {s}\n", .{safe});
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

/// Opens the session `a` asks for, or creates one. A resumed one still has to be loaded.
/// Errors the user should see are printed and returned as `error.Reported`.
fn openConversation(rt: *runtime.Runtime, a: AskArgs, model: []const u8, err: *std.Io.Writer) !*runtime.Conversation {
    var diag: runtime.conversation.Diag = .{};
    const choice: runtime.Conversation.Choice = if (a.cont) .newest else if (a.resume_id) |id| .{ .id = id } else .{ .new = model };
    return runtime.Conversation.open(&rt.store, rt.root, choice, &diag) catch |e| {
        if (e == error.Reported) try fail(rt.gpa, err, diag.text);
        return e;
    };
}

fn loadConversation(conv: *runtime.Conversation, err: *std.Io.Writer) !void {
    var diag: runtime.conversation.Diag = .{};
    conv.load(&diag) catch |e| {
        if (e == error.Reported) try fail(conv.gpa, err, diag.text);
        return e;
    };
}

/// The `agent.Surface` for one `cx ask` run.
pub const Ui = union(enum) {
    json: sinks.JsonSink,
    plain: sinks.PlainSink,

    pub fn surface(self: *Ui) agent.Surface {
        return .{
            .ctx = self,
            .onEventFn = onEvent,
            .onToolStartFn = onToolStart,
            .onToolResultFn = onToolResult,
            .askPermissionFn = askPermission,
            // Nobody waits for a question: no Notification hook fires (M2c R23).
            .interactive = false,
            .onNoticeFn = onNotice,
            .onHookNoticeFn = onHookNotice,
            .onHookWarningFn = onNotice,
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
    fn onNotice(ctx: *anyopaque, text: []const u8) void {
        switch (of(ctx).*) {
            inline else => |s| sinks.warning(s.err, text) catch {},
        }
    }
    /// Hook lines (R14, R15, R22) go to stderr, so stdout keeps the reply or the events. A
    /// failed hook's line is a warning and goes through `onNotice` (`cx: warning: hook …`).
    fn onHookNotice(ctx: *anyopaque, text: []const u8) void {
        switch (of(ctx).*) {
            inline else => |s| sinks.note(s.err, text) catch {},
        }
    }
    /// Headless: nobody can answer. (`--yes` approves before this is asked.)
    fn askPermission(_: *anyopaque, _: agent.Ask) agent.Decision {
        return .deny_noninteractive;
    }
};

// ---------------------------------------------------------------- SIGINT, SIGTERM, SIGHUP
//
// The first of these signals sets the runtime's cancel flag, which the turn polls, so a
// running tool's process group is stopped before cx exits (dying on the default action
// would leave it running). A SIGINT or SIGTERM after that ends all commands and exits at
// once with code 1. A further SIGHUP does not: when a window closes, the terminal and the
// shell both send one, and the turn is to log its results. The handler only touches
// atomics, `kill` and `_exit`.

const cancel_signals = [_]std.posix.SIG{ .INT, .TERM, .HUP };

var cancel_requested = std.atomic.Value(bool).init(false);
var cancel_flag = std.atomic.Value(?*std.atomic.Value(bool)).init(null);
var saved_actions: [cancel_signals.len]std.posix.Sigaction = undefined;

fn onCancelSignal(sig: std.posix.SIG) callconv(.c) void {
    if (cancel_requested.swap(true, .seq_cst) and sig != .HUP) shared.process.endNow(nothing);
    if (cancel_flag.load(.acquire)) |c| c.store(true, .release);
}

fn nothing() void {}

fn installCancelSignals(flag: *std.atomic.Value(bool)) void {
    cancel_requested.store(false, .monotonic);
    cancel_flag.store(flag, .release);
    const act: std.posix.Sigaction = .{ .handler = .{ .handler = onCancelSignal }, .mask = std.posix.sigemptyset(), .flags = 0 };
    for (cancel_signals, &saved_actions) |sig, *saved| std.posix.sigaction(sig, &act, saved);
}

/// Puts back the handlers `installCancelSignals` replaced, then forgets the flag.
fn restoreCancelSignals() void {
    for (cancel_signals, &saved_actions) |sig, *saved| std.posix.sigaction(sig, saved, null);
    cancel_flag.store(null, .release);
    cancel_requested.store(false, .monotonic);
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

test "R3: parseAskArgs takes a mode by its name" {
    try std.testing.expectEqual(null, (try parseAskArgs(&.{"x"})).mode);
    for (permissions.Mode.names) |n| try std.testing.expectEqualStrings(n, (try parseAskArgs(&.{ "--mode", n, "x" })).mode.?.name());
    for ([_][]const u8{ "", "nope", "full_access", "Auto" }) |n| try std.testing.expectError(error.UnknownMode, parseAskArgs(&.{ "--mode", n, "x" }));
    try std.testing.expectError(error.MissingValue, parseAskArgs(&.{ "x", "--mode" }));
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

test "exit codes: done 0, denied_noninteractive and blocked 2, failed and cancelled 1" {
    try std.testing.expectEqual(@as(u8, 0), exitCode(.done));
    try std.testing.expectEqual(@as(u8, 2), exitCode(.denied_noninteractive));
    try std.testing.expectEqual(@as(u8, 2), exitCode(.blocked));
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

test "SIGINT, SIGTERM and SIGHUP set the cancel flag once installed, and restore puts the old handlers back" {
    var before: [cancel_signals.len]std.posix.Sigaction = undefined;
    for (cancel_signals, &before) |sig, *b| std.posix.sigaction(sig, null, b);
    for (cancel_signals) |sig| {
        var flag = std.atomic.Value(bool).init(false);
        installCancelSignals(&flag);
        defer restoreCancelSignals();
        try std.posix.raise(sig);
        try std.testing.expect(flag.load(.acquire));
        try std.testing.expect(cancel_requested.load(.monotonic));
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

test "an error is one line without controls of the terminal" {
    var buf: [100]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try fail(std.testing.allocator, &w, "a\u{9b}2Jb\u{202e}c\nd\te");
    try std.testing.expectEqualStrings("cx: abc d e\n", w.buffered());
}

test "M3b R9: parseAskArgs takes --agent" {
    try std.testing.expectEqual(null, (try parseAskArgs(&.{"x"})).agent);
    try std.testing.expectEqualStrings("plan", (try parseAskArgs(&.{ "--agent", "plan", "x" })).agent.?);
    try std.testing.expectError(error.MissingValue, parseAskArgs(&.{ "x", "--agent" }));
}

test "R3, R29: the usage line names every option that the help names" {
    for ([_][]const u8{ "--json", "--model <p/m>", "--mode <mode>", "--agent <name>", "--yes", "--trust-project", "-c", "-r <id>", "<prompt>" }) |o| {
        try std.testing.expect(std.mem.indexOf(u8, usage_text, o) != null);
        if (o[0] == '-') try std.testing.expect(std.mem.indexOf(u8, @import("help.zig").text, o) != null);
    }
}

test "R10: --trust-project is a flag anywhere in the line" {
    try std.testing.expect(!(try parseAskArgs(&.{"x"})).trust_project);
    const a = try parseAskArgs(&.{ "fix", "--trust-project", "it" });
    try std.testing.expect(a.trust_project);
    try std.testing.expectEqualStrings("fix it", a.prompt_words_joined);
}

test "M3a R9: the skipped line counts hooks and servers and leaves out a part that is 0" {
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings("2 project hooks skipped: this project is not trusted; answer the question in cx, or pass --trust-project", skippedLine(&buf, 2, 0));
    try std.testing.expectEqualStrings("1 project MCP server skipped: this project is not trusted; answer the question in cx, or pass --trust-project", skippedLine(&buf, 0, 1));
    try std.testing.expectEqualStrings("1 project hook and 3 project MCP servers skipped: this project is not trusted; answer the question in cx, or pass --trust-project", skippedLine(&buf, 1, 3));
    const most = std.math.maxInt(usize);
    try std.testing.expect(std.mem.endsWith(u8, skippedLine(&buf, most, most), "--trust-project"));
}
