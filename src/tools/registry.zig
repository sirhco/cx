//! Tool registry: lookup, argument parsing, execution, and the output cap. Output longer
//! than `cfg.tool_output.max_bytes` is stored as a session blob and replaced by a preview
//! plus a handle the model can page through with `read_tool_result`.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("../shared/shared.zig");
const config = @import("../config/config.zig");
const session = @import("../session/session.zig");
const tool_mod = @import("tool.zig");
const meta_tools = @import("meta_tools.zig");
const chat = shared.chat;

const Context = tool_mod.Context;
const Tool = tool_mod.Tool;
const Output = tool_mod.Output;
const TodoList = tool_mod.TodoList;
const ReadTracker = tool_mod.ReadTracker;
const ShellJobs = tool_mod.ShellJobs;
const FetchJobs = tool_mod.FetchJobs;

/// LA R1: a call's result, and what its tool gave the terminal alone.
pub const Executed = struct { result: chat.ToolResult, shown: tool_mod.Shown = .{} };

pub const Registry = struct {
    list: []const Tool,

    pub fn init(list: []const Tool) Registry {
        return .{ .list = list };
    }

    /// Tool specs for the model request, in registration order.
    pub fn specs(self: *const Registry, arena: std.mem.Allocator) ![]const chat.ToolSpec {
        const out = try arena.alloc(chat.ToolSpec, self.list.len);
        for (self.list, out) |t, *s| s.* = .{ .name = t.name, .description = t.description, .schema_json = t.schema_json, .json_schema = t.json_schema };
        return out;
    }

    pub fn find(self: *const Registry, name: []const u8) ?Tool {
        for (self.list) |t| if (std.mem.eql(u8, t.name, name)) return t;
        return null;
    }

    /// Runs `call`. Never fails: an unknown tool, invalid JSON, invalid arguments, or a tool
    /// error each become a `.failed` result with a message. Content is always valid UTF-8
    /// (invalid bytes become U+FFFD) and at most the output cap; longer output is stored as a session blob behind a preview and handle.
    /// Content may point into `ctx.arena`.
    ///
    /// The tool runs with task cancellation unblocked whatever the caller's setting; a tool
    /// that ends with `error.Canceled` gives a `.cancelled` result and `ctx.task_canceled`.
    pub fn execute(self: *const Registry, ctx: *Context, call: chat.ToolCall) chat.ToolResult {
        var shown: tool_mod.Shown = .{};
        return self.executeInto(ctx, call, &shown);
    }

    /// LA R1: `execute`, with the `Shown` of an `ok` call (in `ctx.arena`) beside the result. A
    /// call that is not `ok` has none, whatever its tool set. The `Shown` is not in the result,
    /// so neither the model nor the session gets it.
    pub fn executeShown(self: *const Registry, ctx: *Context, call: chat.ToolCall) Executed {
        var shown: tool_mod.Shown = .{};
        const result = self.executeInto(ctx, call, &shown);
        return .{ .result = result, .shown = shown };
    }

    fn executeInto(self: *const Registry, ctx: *Context, call: chat.ToolCall, shown: *tool_mod.Shown) chat.ToolResult {
        const tool = self.find(call.name) orelse {
            const name = tool_mod.sanitized(ctx.arena, call.name, max_name_in_message);
            return fail(ctx, call, std.fmt.allocPrint(ctx.arena, "unknown tool '{s}'", .{name}) catch "unknown tool");
        };
        if (call.args_json.len > max_args_bytes)
            return fail(ctx, call, std.fmt.allocPrint(ctx.arena, "invalid arguments: larger than {d} bytes", .{max_args_bytes}) catch "invalid arguments: too large");
        const args = std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, call.args_json, .{}) catch
            return fail(ctx, call, "invalid arguments: not valid JSON");
        if (args != .object) return fail(ctx, call, "invalid arguments: expected a JSON object");
        ctx.arg_error = "";
        ctx.call_name = call.name;
        ctx.call_id = call.id;
        const was = ctx.io.swapCancelProtection(.unblocked);
        if (builtin.mode == .debug) faultForTest(ctx, call.name);
        const ran = tool.run(ctx, args);
        // Storing the output must not be what notices a cancel: it would hide it.
        _ = ctx.io.swapCancelProtection(.blocked);
        defer _ = ctx.io.swapCancelProtection(was);
        const out = ran catch |e| {
            if (e == error.Canceled or e == error.Cancelled) {
                if (e == error.Canceled) ctx.task_canceled = true;
                return .{ .call_id = call.id, .name = call.name, .content = cancelled_text, .status = .cancelled };
            }
            if (e == error.InvalidArguments) return fail(ctx, call, if (ctx.arg_error.len > 0) ctx.arg_error else "invalid arguments");
            if (e == error.PathDenied) {
                const r = fail(ctx, call, if (ctx.arg_error.len > 0) ctx.arg_error else "denied");
                return .{ .call_id = r.call_id, .name = r.name, .content = r.content, .status = .denied };
            }
            return fail(ctx, call, std.fmt.allocPrint(ctx.arena, "{s} failed: {t}", .{ call.name, e }) catch "tool failed");
        };
        const content = capOutput(ctx, out.text) catch |e| unstoredPreview(ctx, out.text, e);
        // LA R2: a failed, denied or cancelled call has no summary.
        if (out.status == .ok) shown.* = out.shown;
        return .{ .call_id = call.id, .name = call.name, .content = content, .status = out.status };
    }
};

/// Never returns from the tool that `CX_TEST_HANG` names, whatever is cancelled: for tests of
/// how cx is left then. Panics in the one that `CX_TEST_PANIC` names. Not in release builds.
fn faultForTest(ctx: *Context, name: []const u8) void {
    if (std.mem.eql(u8, ctx.env.get("CX_TEST_PANIC") orelse "", name)) @panic("test");
    if (!std.mem.eql(u8, ctx.env.get("CX_TEST_HANG") orelse return, name)) return;
    _ = ctx.io.swapCancelProtection(.blocked);
    while (true) ctx.io.sleep(.fromSeconds(3600), .awake) catch {};
}

/// Largest argument object accepted, in bytes (room for a whole file in a write call).
pub const max_args_bytes = 8 << 20;

/// The result of a call that was cancelled while it ran.
pub const cancelled_text = "[cancelled]";

/// Longest tool name echoed back in an "unknown tool" message.
const max_name_in_message = 128;

fn fail(ctx: *Context, call: chat.ToolCall, msg: []const u8) chat.ToolResult {
    const content = tool_mod.sanitized(ctx.arena, msg, tool_mod.outputCap(ctx));
    return .{ .call_id = call.id, .name = call.name, .content = content, .status = .failed };
}

/// `text` as valid UTF-8 (invalid bytes become U+FFFD) if that fits the cap. Otherwise
/// stores the raw `text` as a blob and returns a sanitized preview of at most
/// `cap - notice_reserve` bytes plus a notice naming the handle and the raw offset where
/// the preview stops.
fn capOutput(ctx: *Context, text: []const u8) ![]const u8 {
    const max = tool_mod.outputCap(ctx);
    const whole = try tool_mod.sanitizedPrefix(ctx.arena, text, max, false);
    if (whole.consumed == text.len) return whole.text;
    const handle = try ctx.session.putBlob(text);
    const preview = try tool_mod.sanitizedPrefix(ctx.arena, text, max - tool_mod.notice_reserve, true);
    return std.fmt.allocPrint(ctx.arena, "{s}\n[output truncated: {d} bytes total. Read more with read_tool_result(handle=\"{s}\", offset={d})]", .{ preview.text, text.len, handle, preview.consumed });
}

/// The blob handle in the truncation notice that ends a tool result, or null. In `session` since
/// M2b, which `compactor` uses too.
pub const outputHandle = session.outputHandle;

/// The preview without a handle, for when the blob could not be stored.
fn unstoredPreview(ctx: *Context, text: []const u8, err: anyerror) []const u8 {
    const max = tool_mod.outputCap(ctx);
    const preview = tool_mod.sanitized(ctx.arena, text, max - tool_mod.notice_reserve);
    return std.fmt.allocPrint(ctx.arena, "{s}\n[output truncated: {d} bytes total; the rest could not be stored ({t})]", .{ preview, text.len, err }) catch preview;
}

/// Runs `f(args)` on its own task with a cancel of that task already pending, for tests.
pub fn runCanceled(comptime f: anytype, args: anytype) anyerror!void {
    const io = std.testing.io;
    const S = struct {
        fn go(ready: *std.Io.Event, a: @TypeOf(args)) anyerror!void {
            const was = io.swapCancelProtection(.blocked);
            ready.set(io);
            io.sleep(.fromMilliseconds(150), .awake) catch {};
            _ = io.swapCancelProtection(was);
            return @call(.auto, f, a);
        }
    };
    var ready: std.Io.Event = .unset;
    var fut = try io.concurrent(S.go, .{ &ready, args });
    ready.waitUncancelable(io);
    return fut.cancel(io);
}

/// Shared by the tool tests in Tasks 22–26 via `@import("registry.zig").TestEnv`.
pub const TestEnv = struct {
    gpa: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    base: [:0]u8,
    root: []u8,
    env: std.process.Environ.Map,
    cfg: config.Config,
    store: session.Store,
    sess: *session.Session,
    arena: std.heap.ArenaAllocator,
    reads: ReadTracker,
    todos: TodoList,
    shells: ShellJobs,
    fetches: FetchJobs,
    mounts: tool_mod.Mounts,
    net: shared.net.Client,
    cancel: std.atomic.Value(bool),
    ctx: Context,

    pub fn init(max_bytes: usize) !*TestEnv {
        return initAlloc(std.testing.allocator, max_bytes);
    }

    /// Like `init`, with everything owned by `gpa` (the fuzz test passes an allocator
    /// that outlives `std.testing.allocator`, which fuzz mode re-creates per input).
    pub fn initAlloc(gpa: std.mem.Allocator, max_bytes: usize) !*TestEnv {
        const io = std.testing.io;
        const t = try gpa.create(TestEnv);
        errdefer gpa.destroy(t);
        t.gpa = gpa;
        t.tmp = std.testing.tmpDir(.{});
        errdefer t.tmp.cleanup();
        try t.tmp.dir.createDirPath(io, "repo/.git");
        try t.tmp.dir.createDirPath(io, "home");
        t.base = try t.tmp.dir.realPathFileAlloc(io, ".", gpa);
        t.root = try std.fs.path.join(gpa, &.{ t.base, "repo" });
        const home = try std.fs.path.join(gpa, &.{ t.base, "home" });
        defer gpa.free(home);
        t.env = .init(gpa);
        try t.env.put("CX_HOME", home);
        try t.env.put("CX_NO_KEYCHAIN", "1");
        try t.env.put("PATH", "/usr/bin:/bin");
        t.cfg = .{};
        t.cfg.tool_output.max_bytes = max_bytes;
        t.store = session.Store.init(gpa, io, home);
        t.sess = try t.store.create(t.root, "fake/m");
        t.arena = std.heap.ArenaAllocator.init(gpa);
        t.reads = ReadTracker.init(gpa);
        t.todos = .{ .arena = std.heap.ArenaAllocator.init(gpa) };
        t.shells = ShellJobs.init(gpa);
        t.fetches = FetchJobs.init(gpa);
        t.mounts = .{};
        t.net = try shared.net.Client.init(gpa, io, &t.env);
        t.cancel = std.atomic.Value(bool).init(false);
        t.ctx = .{
            .gpa = gpa,
            .io = io,
            .arena = t.arena.allocator(),
            .env = &t.env,
            .root = t.root,
            .cfg = &t.cfg,
            .session = t.sess,
            .reads = &t.reads,
            .todos = &t.todos,
            .cancel = &t.cancel,
            .net = &t.net,
            .shells = &t.shells,
            .fetches = &t.fetches,
            .mounts = &t.mounts,
            .asker = null,
        };
        return t;
    }

    pub fn deinit(t: *TestEnv) void {
        const gpa = t.gpa;
        const io = std.testing.io;
        t.fetches.deinit(io);
        t.net.deinit();
        t.shells.deinit(io);
        t.todos.arena.deinit();
        t.reads.deinit();
        t.arena.deinit();
        t.sess.close();
        t.env.deinit();
        gpa.free(t.root);
        gpa.free(t.base);
        t.tmp.cleanup();
        gpa.destroy(t);
    }

    /// Makes `<root>/<rel>` a named pipe.
    pub fn makeProjectPipe(t: *TestEnv, rel: []const u8) !void {
        return shared.regular_file.makePipe(try std.fs.path.join(t.ctx.arena, &.{ t.root, rel }));
    }

    /// Writes `data` to `<root>/<rel>`, creating parent directories.
    pub fn writeProjectFile(t: *TestEnv, rel: []const u8, data: []const u8) !void {
        const io = std.testing.io;
        const full = try std.fs.path.join(t.ctx.arena, &.{ "repo", rel });
        if (std.fs.path.dirname(full)) |d| try t.tmp.dir.createDirPath(io, d);
        try t.tmp.dir.writeFile(io, .{ .sub_path = full, .data = data });
    }

    /// Reads `<root>/<rel>` into the context arena (freed by deinit).
    pub fn readProjectFile(t: *TestEnv, rel: []const u8) ![]u8 {
        const full = try std.fs.path.join(t.ctx.arena, &.{ "repo", rel });
        return t.tmp.dir.readFileAlloc(std.testing.io, full, t.ctx.arena, .limited(16 << 20));
    }
};

fn bigTool(_: *Context, _: std.json.Value) anyerror!Output {
    return .{ .text = shared.text.repeat("x", 5000) };
}
fn binaryTool(_: *Context, _: std.json.Value) anyerror!Output {
    return .{ .text = "ok \xff\xfe\xc0\xaf end" };
}
const invalid_big: [1000]u8 = @splat(0x80);
fn invalidBigTool(_: *Context, _: std.json.Value) anyerror!Output {
    // 1000 raw bytes fit a 1024 cap, but U+FFFD triples them; must still be capped.
    return .{ .text = &invalid_big };
}
fn failingTool(_: *Context, _: std.json.Value) anyerror!Output {
    return error.Boom;
}

test "oversized output becomes preview + handle; read_tool_result returns the rest" {
    const t = try TestEnv.init(1024);
    defer t.deinit();
    const list = [_]Tool{.{ .name = "big", .description = "", .schema_json = "{}", .effect = .read, .run = bigTool }} ++ meta_tools.list;
    const reg = Registry.init(&list);
    const r = reg.execute(&t.ctx, .{ .id = "1", .name = "big", .args_json = "{}" });
    try std.testing.expect(r.content.len <= 1024);
    const h_start = std.mem.indexOf(u8, r.content, "handle=\"").? + 8;
    const handle = r.content[h_start .. h_start + 17];
    try std.testing.expectEqualStrings(handle, outputHandle(r.content).?);
    try std.testing.expect(outputHandle("x\n[output truncated: 9 bytes total. Read more with read_tool_result(handle=\"../../etc/passwd\", offset=1)]") == null);
    try std.testing.expect(outputHandle("plain") == null);
    const args = try std.fmt.allocPrint(t.ctx.arena, "{{\"handle\":\"{s}\",\"offset\":1000,\"limit\":100}}", .{handle});
    const r2 = reg.execute(&t.ctx, .{ .id = "2", .name = "read_tool_result", .args_json = args });
    try std.testing.expectEqual(chat.ToolStatus.ok, r2.status);
    try std.testing.expect(std.mem.startsWith(u8, r2.content, shared.text.repeat("x", 100)));
    try std.testing.expect(std.mem.indexOf(u8, r2.content, "of 5000") != null);
}

test "tool output that is not UTF-8 comes out valid with U+FFFD, within the cap" {
    const t = try TestEnv.init(1024);
    defer t.deinit();
    const list = [_]Tool{
        .{ .name = "bin", .description = "", .schema_json = "{}", .effect = .read, .run = binaryTool },
        .{ .name = "binbig", .description = "", .schema_json = "{}", .effect = .read, .run = invalidBigTool },
    } ++ meta_tools.list;
    const reg = Registry.init(&list);
    const r = reg.execute(&t.ctx, .{ .id = "1", .name = "bin", .args_json = "{}" });
    try std.testing.expectEqual(chat.ToolStatus.ok, r.status);
    try std.testing.expectEqualStrings("ok \u{fffd}\u{fffd}\u{fffd}\u{fffd} end", r.content);

    const big = reg.execute(&t.ctx, .{ .id = "2", .name = "binbig", .args_json = "{}" });
    try std.testing.expect(big.content.len <= 1024);
    try std.testing.expect(std.unicode.utf8ValidateSlice(big.content));
    // The preview covers 256 raw bytes (768 output bytes); the blob keeps the raw bytes.
    try std.testing.expect(std.mem.indexOf(u8, big.content, "1000 bytes total") != null);
    try std.testing.expect(std.mem.indexOf(u8, big.content, "offset=256)") != null);
    const h_start = std.mem.indexOf(u8, big.content, "handle=\"").? + 8;
    const raw = try t.sess.readBlob(t.ctx.arena, big.content[h_start .. h_start + 17], 0, 2000);
    try std.testing.expectEqualSlices(u8, &invalid_big, raw);
}

test "unknown tool, bad JSON, and tool errors are failed results, never errors" {
    const t = try TestEnv.init(1024);
    defer t.deinit();
    const list = [_]Tool{.{ .name = "boom", .description = "", .schema_json = "{}", .effect = .read, .run = failingTool }};
    const reg = Registry.init(&list);
    try std.testing.expectEqual(chat.ToolStatus.failed, reg.execute(&t.ctx, .{ .id = "1", .name = "nope", .args_json = "{}" }).status);
    try std.testing.expectEqual(chat.ToolStatus.failed, reg.execute(&t.ctx, .{ .id = "2", .name = "boom", .args_json = "{not json" }).status);
    const r = reg.execute(&t.ctx, .{ .id = "3", .name = "boom", .args_json = "{}" });
    try std.testing.expect(std.mem.indexOf(u8, r.content, "Boom") != null);
}

test "oversized arguments and long unknown names stay within the cap" {
    const t = try TestEnv.init(1024);
    defer t.deinit();
    const reg = Registry.init(&meta_tools.list);
    const big = try t.ctx.arena.alloc(u8, max_args_bytes + 1);
    @memset(big, ' ');
    const r = reg.execute(&t.ctx, .{ .id = "1", .name = "todo", .args_json = big });
    try std.testing.expectEqual(chat.ToolStatus.failed, r.status);
    try std.testing.expect(std.mem.indexOf(u8, r.content, "larger than") != null);
    const r2 = reg.execute(&t.ctx, .{ .id = "2", .name = big[0..4096], .args_json = "{}" });
    try std.testing.expectEqual(chat.ToolStatus.failed, r2.status);
    try std.testing.expect(r2.content.len < 200);
    try std.testing.expectEqual(chat.ToolStatus.failed, reg.execute(&t.ctx, .{ .id = "3", .name = "todo", .args_json = "[1]" }).status);
}

test "question without an interactive user fails with guidance" {
    const t = try TestEnv.init(1024);
    defer t.deinit();
    const reg = Registry.init(&meta_tools.list);
    const r = reg.execute(&t.ctx, .{ .id = "1", .name = "question", .args_json = "{\"question\":\"which?\"}" });
    try std.testing.expectEqual(chat.ToolStatus.failed, r.status);
    try std.testing.expect(std.mem.indexOf(u8, r.content, "no interactive user") != null);
}

test "todo replaces and renders the list" {
    const t = try TestEnv.init(1024);
    defer t.deinit();
    const reg = Registry.init(&meta_tools.list);
    const r = reg.execute(&t.ctx, .{ .id = "1", .name = "todo", .args_json = "{\"todos\":[{\"content\":\"a\",\"status\":\"done\"},{\"content\":\"b\",\"status\":\"pending\"}]}" });
    try std.testing.expectEqualStrings("- [x] a\n- [ ] b\n", r.content);
}

test "fuzz: tool_args" {
    const Probe = struct {
        // One environment for the whole search: creating a session per input is too slow
        // for `scripts/fuzz_nightly.sh short`. Each input gets a fresh per-call arena on
        // `std.testing.allocator`, so the per-input leak check still covers it.
        fn run(t: *TestEnv, smith: *std.testing.Smith) !void {
            var buf: [512]u8 = undefined;
            const n = smith.slice(&buf);
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            t.ctx.arena = arena.allocator();
            const reg = Registry.init(&meta_tools.list);
            for (meta_tools.list) |tool| {
                const r = reg.execute(&t.ctx, .{ .id = "f", .name = tool.name, .args_json = buf[0..n] });
                try std.testing.expect(r.content.len <= 1024); // property: cap always holds
                try std.testing.expect(std.unicode.utf8ValidateSlice(r.content));
            }
        }
    };
    const t = try TestEnv.initAlloc(std.heap.smp_allocator, 1024);
    defer t.deinit();
    try std.testing.fuzz(t, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{ "{}", "{\"todos\":[]}", "{\"handle\":\"b0000000000000000\"}" }) ++ @import("fuzz_corpus").tool_args.*) });
}

test "R21: specs copies json_schema" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const noop = struct {
        fn run(_: *Context, _: std.json.Value) anyerror!tool_mod.Output {
            return .{ .text = "" };
        }
    }.run;
    const list = [_]Tool{
        .{ .name = "a", .description = "", .schema_json = "{}", .effect = .read, .run = noop },
        .{ .name = "b", .description = "", .schema_json = "{}", .effect = .exec, .run = noop, .json_schema = true },
    };
    const r = Registry.init(&list);
    const specs = try r.specs(arena.allocator());
    try std.testing.expect(!specs[0].json_schema and specs[1].json_schema);
}

test "M3b R16: execute gives the tool the call's id" {
    const Probe = struct {
        fn run(ctx: *Context, _: std.json.Value) anyerror!tool_mod.Output {
            return .{ .text = try ctx.arena.dupe(u8, ctx.call_id) };
        }
    };
    const t = try TestEnv.init(1024);
    defer t.deinit();
    const list = [_]Tool{.{ .name = "probe", .description = "", .schema_json = "{}", .effect = .meta, .run = Probe.run }};
    const reg = Registry.init(&list);
    const r = reg.execute(&t.ctx, .{ .id = "call_7", .name = "probe", .args_json = "{}" });
    try std.testing.expectEqualStrings("call_7", r.content);
}

test "LA R1: executeShown gives an ok call's Shown beside its result, and nothing for another call" {
    const Probe = struct {
        fn ok(_: *Context, _: std.json.Value) anyerror!Output {
            return .{ .text = "done", .shown = .{ .summary = "2 lines", .change = .{ .added = 1, .paths = &.{"a.zig"} } } };
        }
        fn failed(_: *Context, _: std.json.Value) anyerror!Output {
            return .{ .text = "no", .status = .failed, .shown = .{ .summary = "2 lines" } };
        }
    };
    const t = try TestEnv.init(1024);
    defer t.deinit();
    const list = [_]Tool{
        .{ .name = "ok", .description = "", .schema_json = "{}", .effect = .read, .run = Probe.ok },
        .{ .name = "no", .description = "", .schema_json = "{}", .effect = .read, .run = Probe.failed },
        .{ .name = "boom", .description = "", .schema_json = "{}", .effect = .read, .run = failingTool },
    };
    const reg = Registry.init(&list);
    const e = reg.executeShown(&t.ctx, .{ .id = "1", .name = "ok", .args_json = "{}" });
    try std.testing.expectEqual(chat.ToolStatus.ok, e.result.status);
    try std.testing.expectEqualStrings("done", e.result.content);
    try std.testing.expectEqualStrings("2 lines", e.shown.summary);
    try std.testing.expectEqual(@as(u32, 1), e.shown.change.?.added);
    try std.testing.expectEqualStrings("a.zig", e.shown.change.?.paths[0]);
    // `execute` gives the same result.
    try std.testing.expectEqualStrings("done", reg.execute(&t.ctx, .{ .id = "2", .name = "ok", .args_json = "{}" }).content);
    // A failed result, a tool error and an unknown tool: no summary, whatever the tool set.
    for ([_][]const u8{ "no", "boom", "missing" }) |name| {
        const x = reg.executeShown(&t.ctx, .{ .id = "3", .name = name, .args_json = "{}" });
        try std.testing.expectEqual(chat.ToolStatus.failed, x.result.status);
        try std.testing.expectEqualStrings("", x.shown.summary);
        try std.testing.expect(x.shown.change == null);
    }
}
