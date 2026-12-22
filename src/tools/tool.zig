//! The tool interface: what a tool receives (`Context`), what it returns (`Output`), and
//! how it decodes the model's arguments. Arguments come from the model and are untrusted:
//! every tool validates types and lengths before acting on them.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const config = @import("../config/config.zig");
const session = @import("../session/session.zig");
const permissions = @import("../permissions/permissions.zig");
const skills = @import("../skills/skills.zig");
const chat = shared.chat;

pub const ReadTracker = @import("read_tracker.zig").ReadTracker;
pub const ShellJobs = @import("shell_jobs.zig").ShellJobs;
pub const FetchJobs = @import("fetch_jobs.zig").FetchJobs;
pub const Mounts = @import("state_guard.zig").Mounts;
pub const McpSet = @import("mcp_tools.zig").McpSet;
pub const Offered = @import("offered.zig").Offered;

/// Asks the interactive user a question. The asker owns the answer it returns, which is valid
/// only until it is asked again: a tool copies it before it returns. An asker that returns an
/// answer leaves a cancel of the task pending.
pub const Asker = struct {
    ctx: *anyopaque,
    askFn: *const fn (ctx: *anyopaque, question: []const u8, options: []const []const u8) anyerror![]const u8,
    /// M3c R11: whether a question without choices can be answered. `cx acp`'s editor offers
    /// only buttons, so its asker sets this false.
    free_text: bool = true,

    pub fn ask(self: Asker, question: []const u8, options: []const []const u8) anyerror![]const u8 {
        return self.askFn(self.ctx, question, options);
    }
};

/// M3b R14–R16: how the `task` tool starts a child. Set on the turn of a primary agent only;
/// children never have one. `subagent.Runner` implements it; `tools` and `agent` never import it.
pub const Spawner = struct {
    ctx: *anyopaque,
    /// On the parent turn's task, in call order, before the call starts (after its question):
    /// R15's and R18's checks, the turn's count, the child's session and its ticket. Null: it may
    /// start; else the text of its failed result, in `arena`.
    prepareFn: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, call: chat.ToolCall) error{OutOfMemory}!?[]const u8,
    /// Runs the child that `prepare` readied for `tctx.call_id`; the R16 result.
    runFn: *const fn (ctx: *anyopaque, tctx: *Context) anyerror!Output,
    /// R23: a child's question had nobody to answer it in this turn.
    nobodyAnsweredFn: *const fn (ctx: *anyopaque) bool,
    /// Called on the call's own task right after `Registry.execute` returned for a prepared
    /// call. A call whose `run` never happened (the registry refused it first) gives back its
    /// ticket here, so the calls after it do not wait for it forever (R22).
    finishedFn: *const fn (ctx: *anyopaque, call_id: []const u8) void,
    /// C1 R27: called by `agent.loop.runBatch` once per model reply, before it prepares any of
    /// that reply's calls. Null: the whole turn counts as one reply.
    beginReplyFn: ?*const fn (ctx: *anyopaque) void = null,
    /// The agents a call may name (R15); empty: `task` is not offered (R14).
    startable: []const []const u8 = &.{},

    pub fn prepare(self: Spawner, arena: std.mem.Allocator, call: chat.ToolCall) error{OutOfMemory}!?[]const u8 {
        return self.prepareFn(self.ctx, arena, call);
    }
    pub fn run(self: Spawner, tctx: *Context) anyerror!Output {
        return self.runFn(self.ctx, tctx);
    }
    pub fn nobodyAnswered(self: Spawner) bool {
        return self.nobodyAnsweredFn(self.ctx);
    }
    pub fn finished(self: Spawner, call_id: []const u8) void {
        self.finishedFn(self.ctx, call_id);
    }
    pub fn beginReply(self: Spawner) void {
        if (self.beginReplyFn) |f| f(self.ctx);
    }
};

/// M4a R21: a file that `edit`, `write` or `apply_patch` wrote, with the text written.
pub const WrittenFile = struct { abs: []const u8, text: []const u8 };

/// M4a R21: what a writing tool wrote, for the language servers.
pub const Written = struct {
    /// `Context.root`: the project, or a worktree child's worktree (R12).
    root: []const u8,
    /// In the order written; a move's destination with its text.
    files: []const WrittenFile,
    /// Deleted files, and moved files' old paths.
    gone: []const []const u8 = &.{},
    cancel: *const std.atomic.Value(bool),
    /// From `apply_patch`: a heading per file (R24).
    patch: bool = false,
};

/// M4a R26: gives written files to the language servers and returns the text to append to the
/// tool's result ("" for none). `runtime` implements it over `lsp.Manager`.
pub const Diagnoser = struct {
    ctx: *anyopaque,
    afterWriteFn: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, w: Written) error{ OutOfMemory, Canceled }![]const u8,

    pub fn afterWrite(self: Diagnoser, arena: std.mem.Allocator, w: Written) error{ OutOfMemory, Canceled }![]const u8 {
        return self.afterWriteFn(self.ctx, arena, w);
    }
};

/// The model's plan, replaced wholesale by each `todo` call. `items` and their strings
/// live in `arena`. `todo` calls may run concurrently (the agent loop batches `.meta`
/// tools), so every read or write of `items`/`arena` holds `mutex`.
pub const TodoList = struct {
    pub const Item = struct { content: []const u8, status: []const u8 };

    items: std.ArrayList(Item) = .empty,
    arena: std.heap.ArenaAllocator,
    mutex: std.Io.Mutex = .init,
};

pub const Context = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// Per-call scratch; tool results may point into it.
    arena: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    root: []const u8,
    cfg: *const config.Config,
    session: *session.Session,
    reads: *ReadTracker,
    todos: *TodoList,
    cancel: *const std.atomic.Value(bool),
    net: *shared.net.Client,
    shells: *ShellJobs,
    fetches: *FetchJobs,
    mounts: *Mounts,
    asker: ?Asker,
    /// The conversation's skills, for the `skill` tool (M2c R29); null outside of turns.
    skills: ?*const skills.Set = null,
    /// The conversation's MCP tools (M3a R13); null: none.
    mcp: ?*const McpSet = null,
    /// What the turn's agent offers (M3b R6); null: every tool.
    offered: ?*const Offered = null,
    /// The name the model called: one `run` serves every MCP tool. Set by `Registry.execute`.
    call_name: []const u8 = "",
    /// The call's id (M3b R16: the `task` tool finds its prepared child by it). Set by
    /// `Registry.execute`.
    call_id: []const u8 = "",
    /// The turn's `task` starter (M3b R14); null: `task` cannot run.
    spawner: ?Spawner = null,
    /// The language servers (M4a R26); null: no diagnostics after writes.
    diagnoser: ?Diagnoser = null,
    /// The paths that a decision was made about, as they were then. A file tool fails when
    /// it opens something else under one of them.
    decided: []const Decided = &.{},
    /// The call was let through without a decision, as the tool will not accept its arguments.
    refused: bool = false,
    /// What a walk must respect; null outside of turns.
    policy: ?*const permissions.decide.Policy = null,
    /// The repository that was checked, for a git command that runs because it only reads.
    git_dir: ?[]const u8 = null,
    /// Set by `Registry.execute` when the tool ended with `error.Canceled`, and by a tool that
    /// got it and returns a result all the same: the task that ran it was cancelled, and
    /// `std.Io` will not report that again.
    task_canceled: bool = false,
    /// Set by `decodeArgs` (or a tool) before returning `error.InvalidArguments`.
    arg_error: []const u8 = "",
};

pub const Decided = struct {
    /// As `file_tools.resolve` gives it.
    abs: []const u8,
    /// With symlinks resolved. Null when that could not be done.
    real: ?[]const u8,
    /// The same, but for a symlink at the end: what a delete removes.
    place: ?[]const u8,
};

/// LA R1: what a finished call changed in files, for the terminal.
pub const Change = struct {
    added: u32 = 0,
    removed: u32 = 0,
    /// From the project's root when below it, else absolute; at most `max_change_paths` (the
    /// lines of more are counted in `added` and `removed`, their paths not named).
    paths: []const []const u8 = &.{},
};

/// LA R1: what the terminal shows of a call besides its result. It never reaches the model or
/// the session log: `chat.ToolResult` does not hold it.
pub const Shown = struct {
    /// Numbers and fixed words only (`summary.zig`), at most `max_summary_bytes`; "" for none.
    summary: []const u8 = "",
    change: ?Change = null,
};

pub const max_summary_bytes = 64;
pub const max_change_paths = 64;

pub const Output = struct {
    text: []const u8,
    status: chat.ToolStatus = .ok,
    /// LA R1: for the terminal only, in `Context.arena`. The registry drops it from a call that
    /// is not `ok`.
    shown: Shown = .{},
};

pub const Tool = struct {
    name: []const u8,
    description: []const u8,
    /// JSON Schema object text for the arguments.
    schema_json: []const u8,
    effect: permissions.Effect,
    run: *const fn (ctx: *Context, args: std.json.Value) anyerror!Output,
    /// `schema_json` is full JSON Schema (M3a R21); see `chat.ToolSpec.json_schema`.
    json_schema: bool = false,
};

/// Bytes reserved under `max_bytes` for the registry's truncation notice and `read_tool_result`'s footer.
pub const notice_reserve = 256;

/// The effective output cap. Configured caps below this floor are raised to it so the
/// preview and notice always fit.
pub fn outputCap(ctx: *const Context) usize {
    return @max(ctx.cfg.tool_output.max_bytes, 2 * notice_reserve);
}

/// Parses `args` into `T` (unknown fields ignored). Strings in the result may point into
/// `args`. Sets `ctx.arg_error` and returns `error.InvalidArguments` when they do not fit, which
/// is never said of a lack of memory: `targets.collect` lets such a call through to its refusal.
pub fn decodeArgs(comptime T: type, ctx: *Context, args: std.json.Value) !T {
    return std.json.parseFromValueLeaky(T, ctx.arena, args, .{ .ignore_unknown_fields = true }) catch |e|
        return if (e == error.OutOfMemory) error.OutOfMemory else invalid(ctx, "invalid arguments ({t}); call the tool again with arguments matching its schema", .{e});
}

/// Sets `ctx.arg_error` to the formatted message and returns `error.InvalidArguments`.
pub fn invalid(ctx: *Context, comptime fmt: []const u8, args: anytype) error{InvalidArguments} {
    ctx.arg_error = std.fmt.allocPrint(ctx.arena, fmt, args) catch "invalid arguments";
    return error.InvalidArguments;
}

/// For a tool without paths, before it does anything: the second guard of `Context.refused`.
pub fn checkRefused(ctx: *Context) error{PathDenied}!void {
    if (ctx.refused) return denied(ctx, "denied: cx did not understand the arguments when it decided about this call; try again", .{});
}

/// Sets `ctx.arg_error` to the formatted message and returns `error.PathDenied`; the
/// registry reports it as a `.denied` result.
pub fn denied(ctx: *Context, comptime fmt: []const u8, args: anytype) error{PathDenied} {
    ctx.arg_error = std.fmt.allocPrint(ctx.arena, fmt, args) catch "denied";
    return error.PathDenied;
}

/// U+FFFD, written in place of each byte that does not start a valid UTF-8 sequence.
pub const replacement = "\u{fffd}";

pub const Prefix = struct {
    /// Valid UTF-8, at most the requested budget in bytes.
    text: []const u8,
    /// Bytes of the raw input that `text` covers; the next read starts here.
    consumed: usize,
};

/// Converts the longest prefix of `raw` whose valid-UTF-8 form fits in `budget` bytes.
/// Each byte that does not start a valid sequence (stray continuation, overlong form,
/// surrogate, bad lead) becomes U+FFFD, so the result is always valid UTF-8 and never ends
/// mid-character. With `more_follows`, a sequence cut off by the end of `raw` is left
/// unconsumed (the next slice completes it) rather than replaced. `text` aliases `raw`
/// when `raw` needs no change.
pub fn sanitizedPrefix(arena: std.mem.Allocator, raw: []const u8, budget: usize, more_follows: bool) std.mem.Allocator.Error!Prefix {
    if (raw.len <= budget and std.unicode.utf8ValidateSlice(raw)) return .{ .text = raw, .consumed = raw.len };
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(arena, @min(budget, raw.len + 16));
    var i: usize = 0;
    while (i < raw.len) {
        const n = std.unicode.utf8ByteSequenceLength(raw[i]) catch 0;
        var unit: []const u8 = replacement;
        var adv: usize = 1;
        if (n != 0 and i + n > raw.len) {
            if (more_follows) break;
        } else if (n != 0) {
            if (std.unicode.utf8Decode(raw[i .. i + n])) |_| {
                unit = raw[i .. i + n];
                adv = n;
            } else |_| {}
        }
        if (out.items.len + unit.len > budget) break;
        try out.appendSlice(arena, unit);
        i += adv;
    }
    return .{ .text = out.items, .consumed = i };
}

/// `text` as valid UTF-8 of at most `budget` bytes (see `sanitizedPrefix`). Falls back to a
/// fixed notice if allocation fails.
pub fn sanitized(arena: std.mem.Allocator, text: []const u8, budget: usize) []const u8 {
    const p = sanitizedPrefix(arena, text, budget, false) catch return "[text omitted: out of memory]";
    return p.text;
}

test "decodeArgs reports a readable error" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var ctx: Context = undefined;
    ctx.arena = arena.allocator();
    ctx.arg_error = "";
    var obj: std.json.ObjectMap = .empty;
    try obj.put(ctx.arena, "n", .{ .string = "x" });
    const T = struct { n: i64 };
    try std.testing.expectError(error.InvalidArguments, decodeArgs(T, &ctx, .{ .object = obj }));
    try std.testing.expect(std.mem.startsWith(u8, ctx.arg_error, "invalid arguments ("));
    obj.clearRetainingCapacity();
    try obj.put(ctx.arena, "n", .{ .integer = 4 });
    try obj.put(ctx.arena, "extra", .{ .bool = true });
    try std.testing.expectEqual(@as(i64, 4), (try decodeArgs(T, &ctx, .{ .object = obj })).n);
}

test "sanitizedPrefix replaces invalid bytes and respects the budget" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ok = try sanitizedPrefix(a, "h\u{e9}llo", 100, false);
    try std.testing.expectEqualStrings("h\u{e9}llo", ok.text);
    try std.testing.expectEqual(@as(usize, 6), ok.consumed);
    // Stray continuation, bad lead, overlong '/', encoded surrogate: one U+FFFD per byte.
    const bad = try sanitizedPrefix(a, "a\x80b\xffc\xc0\xafd\xed\xa0\x80", 100, false);
    try std.testing.expect(std.unicode.utf8ValidateSlice(bad.text));
    try std.testing.expectEqualStrings("a\u{fffd}b\u{fffd}c\u{fffd}\u{fffd}d\u{fffd}\u{fffd}\u{fffd}", bad.text);
    // Budget counts output bytes: growth from replacement stops the prefix early.
    const grown = try sanitizedPrefix(a, "\xff\xff\xff\xff", 7, false);
    try std.testing.expectEqualStrings("\u{fffd}\u{fffd}", grown.text);
    try std.testing.expectEqual(@as(usize, 2), grown.consumed);
    // Never splits a character to fit the budget.
    const cut = try sanitizedPrefix(a, "a\u{1f600}", 4, false);
    try std.testing.expectEqualStrings("a", cut.text);
    try std.testing.expectEqual(@as(usize, 1), cut.consumed);
    // A truncated tail is left for the next slice when more follows, replaced otherwise.
    const tail = "ab\xe6\x97";
    try std.testing.expectEqual(@as(usize, 2), (try sanitizedPrefix(a, tail, 100, true)).consumed);
    const final = try sanitizedPrefix(a, tail, 100, false);
    try std.testing.expectEqual(@as(usize, 4), final.consumed);
    try std.testing.expect(std.unicode.utf8ValidateSlice(final.text));
}
