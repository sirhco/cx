//! Bookkeeping tools that touch neither the project nor the network: `todo` (the model's
//! plan), `question` (ask the interactive user), and `read_tool_result` (page through an
//! output the registry stored as a blob). All arguments are model-supplied and untrusted.
const std = @import("std");
const session = @import("../session/session.zig");
const tool = @import("tool.zig");
const summary = @import("summary.zig");

const Context = tool.Context;
const Output = tool.Output;
const Tool = tool.Tool;

/// Most items one `todo` call may set.
pub const max_todos = 50;
/// Longest `todo` item content, in bytes.
pub const max_todo_bytes = 500;
/// Longest `question` text, in bytes.
pub const max_question_bytes = 4096;
/// Most `question` options.
pub const max_options = 10;
/// Longest `question` option, in bytes.
pub const max_option_bytes = 200;

pub const list = [_]Tool{ todo, question, read_tool_result };

// ---------------------------------------------------------------- todo

const todo_schema =
    \\{"type":"object","properties":{"todos":{"type":"array","items":{"type":"object","properties":{"content":{"type":"string"},"status":{"type":"string","enum":["pending","in_progress","done"]}},"required":["content","status"]}}},"required":["todos"]}
;

pub const todo: Tool = .{
    .name = "todo",
    .description = "Replace your task list for this session. Pass the whole list each time; it is shown back as `- [ ]` pending, `- [~]` in progress, `- [x]` done.",
    .schema_json = todo_schema,
    .effect = .meta,
    .run = runTodo,
};

const TodoStatus = enum { pending, in_progress, done };
const TodoArgs = struct {
    todos: []const struct { content: []const u8, status: TodoStatus },
};

fn runTodo(ctx: *Context, args: std.json.Value) anyerror!Output {
    const a = try tool.decodeArgs(TodoArgs, ctx, args);
    if (a.todos.len > max_todos)
        return tool.invalid(ctx, "invalid arguments: at most {d} todos are allowed (got {d})", .{ max_todos, a.todos.len });
    for (a.todos, 0..) |t, i| {
        if (t.content.len == 0) return tool.invalid(ctx, "invalid arguments: todos[{d}].content is empty", .{i});
        if (t.content.len > max_todo_bytes)
            return tool.invalid(ctx, "invalid arguments: todos[{d}].content is longer than {d} bytes", .{ i, max_todo_bytes });
    }

    // Validated: replace the list. Only allocation can fail from here on.
    const list_ = ctx.todos;
    list_.mutex.lockUncancelable(ctx.io);
    defer list_.mutex.unlock(ctx.io);
    list_.items = .empty;
    _ = list_.arena.reset(.retain_capacity);
    const a_alloc = list_.arena.allocator();
    try list_.items.ensureTotalCapacityPrecise(a_alloc, a.todos.len);
    for (a.todos) |t| {
        const content = try a_alloc.dupe(u8, t.content);
        // One item per line: line breaks in the content would forge extra items.
        for (content) |*c| if (c.* == '\n' or c.* == '\r') {
            c.* = ' ';
        };
        list_.items.appendAssumeCapacity(.{ .content = content, .status = @tagName(t.status) });
    }

    var out: std.Io.Writer.Allocating = .init(ctx.arena);
    for (list_.items.items) |it| {
        const box: []const u8 = switch (std.meta.stringToEnum(TodoStatus, it.status).?) {
            .pending => "- [ ] ",
            .in_progress => "- [~] ",
            .done => "- [x] ",
        };
        try out.writer.print("{s}{s}\n", .{ box, it.content });
    }
    if (list_.items.items.len == 0) try out.writer.writeAll("(todo list is empty)\n");
    return .{ .text = out.written() };
}

// ---------------------------------------------------------------- question

const question_schema =
    \\{"type":"object","properties":{"question":{"type":"string"},"options":{"type":"array","items":{"type":"string"}}},"required":["question"]}
;

pub const question: Tool = .{
    .name = "question",
    .description = "Ask the user a question and wait for the answer. Offer up to 10 short options when the choice is between known alternatives. Use only when you cannot proceed sensibly without the user's input.",
    .schema_json = question_schema,
    .effect = .meta,
    .run = runQuestion,
};

pub const no_user_message = "no interactive user is available; proceed using your best judgment without the user's input";
/// M3c R11: a question without choices, where only choices can be answered.
pub const no_free_text_message = "this editor cannot take a typed answer; ask in your reply instead";

const QuestionArgs = struct {
    question: []const u8,
    options: ?[]const []const u8 = null,
};

fn runQuestion(ctx: *Context, args: std.json.Value) anyerror!Output {
    const a = try tool.decodeArgs(QuestionArgs, ctx, args);
    if (a.question.len == 0) return tool.invalid(ctx, "invalid arguments: question is empty", .{});
    if (a.question.len > max_question_bytes)
        return tool.invalid(ctx, "invalid arguments: question is longer than {d} bytes", .{max_question_bytes});
    const options = a.options orelse &.{};
    if (options.len > max_options)
        return tool.invalid(ctx, "invalid arguments: at most {d} options are allowed (got {d})", .{ max_options, options.len });
    for (options, 0..) |o, i| {
        if (o.len == 0) return tool.invalid(ctx, "invalid arguments: options[{d}] is empty", .{i});
        if (o.len > max_option_bytes)
            return tool.invalid(ctx, "invalid arguments: options[{d}] is longer than {d} bytes", .{ i, max_option_bytes });
    }
    const asker = ctx.asker orelse return .{ .text = no_user_message, .status = .failed };
    if (!asker.free_text and options.len == 0) return .{ .text = no_free_text_message, .status = .failed };
    const answer = try asker.ask(a.question, options);
    // An allocator's lock may wait and so use up a cancel, which the turn has to see.
    const was = ctx.io.swapCancelProtection(.blocked);
    defer _ = ctx.io.swapCancelProtection(was);
    // The asker's next answer takes the place of this one, and results are read after that.
    return .{ .text = try ctx.arena.dupe(u8, answer) };
}

// ---------------------------------------------------------------- read_tool_result

const read_tool_result_schema =
    \\{"type":"object","properties":{"handle":{"type":"string","pattern":"^b[0-9a-f]{16}$"},"offset":{"type":"integer","minimum":0},"limit":{"type":"integer","minimum":1}},"required":["handle"]}
;

pub const read_tool_result: Tool = .{
    .name = "read_tool_result",
    .description = "Read part of a tool output that was too long to show in full. Pass the handle and offset given in the truncation notice; limit defaults to the most that fits in one result.",
    .schema_json = read_tool_result_schema,
    .effect = .meta,
    .run = runReadToolResult,
};

const ReadArgs = struct {
    handle: []const u8,
    offset: i64 = 0,
    limit: ?i64 = null,
};

fn runReadToolResult(ctx: *Context, args: std.json.Value) anyerror!Output {
    const a = try tool.decodeArgs(ReadArgs, ctx, args);
    // The handle is model-supplied: accept only the exact `putBlob` format so it can never
    // name a path outside the session's blob directory.
    if (!session.validBlobHandle(a.handle))
        return tool.invalid(ctx, "invalid arguments: handle must be \"b\" followed by 16 lowercase hex digits, as given in a truncation notice", .{});
    if (a.offset < 0) return tool.invalid(ctx, "invalid arguments: offset must be >= 0", .{});
    const page = tool.outputCap(ctx) - tool.notice_reserve;
    const limit: usize = if (a.limit) |l| blk: {
        if (l < 1) return tool.invalid(ctx, "invalid arguments: limit must be >= 1", .{});
        break :blk @intCast(@min(l, page));
    } else page;

    const total = ctx.session.blobSize(a.handle) catch |e| switch (e) {
        error.BlobNotFound => return tool.invalid(ctx, "no tool result with handle \"{s}\" in this session", .{a.handle}),
        else => return e,
    };
    const offset: u64 = @intCast(a.offset);
    if (offset > total)
        return tool.invalid(ctx, "invalid arguments: offset {d} is past the end ({d} bytes total)", .{ offset, total });
    // Blobs hold raw tool output. Each page is converted to valid UTF-8 (invalid bytes
    // become U+FFFD) and never ends mid-character; the footer reports the raw byte range
    // it covers, so the next offset stays on a character boundary. Read a few spare bytes
    // so a character straddling the limit can complete, and allow at least one whole
    // character even for a tiny limit.
    const budget = @max(limit, 4);
    var start = offset;
    var bytes = ctx.session.readBlob(ctx.arena, a.handle, @intCast(start), budget + 3) catch |e| switch (e) {
        error.BlobNotFound => return tool.invalid(ctx, "no tool result with handle \"{s}\" in this session", .{a.handle}),
        else => return e,
    };
    // An offset inside a character moves forward to the next character start.
    if (start > 0) {
        var skip: usize = 0;
        while (skip < 3 and skip < bytes.len and (bytes[skip] & 0xC0) == 0x80) skip += 1;
        start += skip;
        bytes = bytes[skip..];
    }
    const more_follows = start + bytes.len < total;
    const page_out = try tool.sanitizedPrefix(ctx.arena, bytes, budget, more_follows);
    const end = start + page_out.consumed;
    const more = if (end < total) " Read more with the next offset." else "";
    return .{
        .text = try std.fmt.allocPrint(ctx.arena, "{s}\n[bytes {d}-{d} of {d}]{s}", .{ page_out.text, start, end, total, more }),
        // LA R2: of the page, not of its footer.
        .shown = .{ .summary = summary.ofPage(ctx.arena, page_out.text) catch "" },
    };
}

test "todo enforces caps and keeps one item per line" {
    const TestEnv = @import("registry.zig").TestEnv;
    const Registry = @import("registry.zig").Registry;
    const t = try TestEnv.init(1 << 16);
    defer t.deinit();
    const reg = Registry.init(&list);
    const r = reg.execute(&t.ctx, .{ .id = "1", .name = "todo", .args_json = "{\"todos\":[{\"content\":\"a\\n- [x] forged\",\"status\":\"in_progress\"}]}" });
    try std.testing.expectEqualStrings("- [~] a - [x] forged\n", r.content);
    try std.testing.expectEqual(@as(usize, 1), t.todos.items.items.len);

    var many: std.Io.Writer.Allocating = .init(t.ctx.arena);
    try many.writer.writeAll("{\"todos\":[");
    for (0..max_todos + 1) |i| try many.writer.print("{s}{{\"content\":\"x\",\"status\":\"done\"}}", .{if (i == 0) "" else ","});
    try many.writer.writeAll("]}");
    const r2 = reg.execute(&t.ctx, .{ .id = "2", .name = "todo", .args_json = many.written() });
    try std.testing.expectEqual(@import("../shared/shared.zig").chat.ToolStatus.failed, r2.status);
    try std.testing.expect(std.mem.indexOf(u8, r2.content, "at most 50 todos") != null);
    // A rejected call leaves the previous list in place.
    try std.testing.expectEqual(@as(usize, 1), t.todos.items.items.len);

    const long = "{\"todos\":[{\"content\":\"" ++ @import("../shared/shared.zig").text.repeat("y", max_todo_bytes + 1) ++ "\",\"status\":\"done\"}]}";
    try std.testing.expectEqual(@import("../shared/shared.zig").chat.ToolStatus.failed, reg.execute(&t.ctx, .{ .id = "3", .name = "todo", .args_json = long }).status);
    const bad_status = "{\"todos\":[{\"content\":\"a\",\"status\":\"finished\"}]}";
    try std.testing.expectEqual(@import("../shared/shared.zig").chat.ToolStatus.failed, reg.execute(&t.ctx, .{ .id = "4", .name = "todo", .args_json = bad_status }).status);
    const empty = reg.execute(&t.ctx, .{ .id = "5", .name = "todo", .args_json = "{\"todos\":[]}" });
    try std.testing.expectEqualStrings("(todo list is empty)\n", empty.content);
    try std.testing.expectEqual(@as(usize, 0), t.todos.items.items.len);
}

const FakeAsker = struct {
    got_options: usize = 0,
    fn ask(p: *anyopaque, q: []const u8, options: []const []const u8) anyerror![]const u8 {
        const self: *FakeAsker = @ptrCast(@alignCast(p));
        self.got_options = options.len;
        return if (std.mem.eql(u8, q, "which?")) "the second" else "?";
    }
};

test "question asks the interactive user and caps options" {
    const shared = @import("../shared/shared.zig");
    const TestEnv = @import("registry.zig").TestEnv;
    const Registry = @import("registry.zig").Registry;
    const t = try TestEnv.init(1024);
    defer t.deinit();
    var fake: FakeAsker = .{};
    t.ctx.asker = .{ .ctx = &fake, .askFn = FakeAsker.ask };
    const reg = Registry.init(&list);
    const r = reg.execute(&t.ctx, .{ .id = "1", .name = "question", .args_json = "{\"question\":\"which?\",\"options\":[\"one\",\"two\"]}" });
    try std.testing.expectEqual(shared.chat.ToolStatus.ok, r.status);
    try std.testing.expectEqualStrings("the second", r.content);
    try std.testing.expectEqual(@as(usize, 2), fake.got_options);
    const eleven = "{\"question\":\"q\",\"options\":[\"1\",\"2\",\"3\",\"4\",\"5\",\"6\",\"7\",\"8\",\"9\",\"10\",\"11\"]}";
    const r2 = reg.execute(&t.ctx, .{ .id = "2", .name = "question", .args_json = eleven });
    try std.testing.expectEqual(shared.chat.ToolStatus.failed, r2.status);
    try std.testing.expect(std.mem.indexOf(u8, r2.content, "at most 10 options") != null);
    try std.testing.expectEqual(shared.chat.ToolStatus.failed, reg.execute(&t.ctx, .{ .id = "3", .name = "question", .args_json = "{\"question\":7}" }).status);
    try std.testing.expectEqual(shared.chat.ToolStatus.failed, reg.execute(&t.ctx, .{ .id = "4", .name = "question", .args_json = "{\"question\":\"\"}" }).status);
}

/// Keeps one answer at a time, and then makes the next allocation wait, as a debug allocator can.
const OneAnswer = struct {
    arena: std.mem.Allocator,
    text: [1]u8 = "0".*,
    armed: bool = false,

    fn ask(p: *anyopaque, _: []const u8, _: []const []const u8) anyerror![]const u8 {
        const self: *OneAnswer = @ptrCast(@alignCast(p));
        self.text[0] += 1;
        self.armed = true;
        return &self.text;
    }
    fn allocator(self: *OneAnswer) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{ .alloc = alloc, .resize = std.mem.Allocator.noResize, .remap = std.mem.Allocator.noRemap, .free = std.mem.Allocator.noFree } };
    }
    fn alloc(p: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *OneAnswer = @ptrCast(@alignCast(p));
        if (self.armed) std.testing.io.sleep(.fromMilliseconds(1), .awake) catch {};
        self.armed = false;
        return self.arena.rawAlloc(len, alignment, ra);
    }
};

test "question copies its answer, and a cancel meanwhile is not lost" {
    const shared = @import("../shared/shared.zig");
    const registry = @import("registry.zig");
    const t = try registry.TestEnv.init(1024);
    defer t.deinit();
    var one: OneAnswer = .{ .arena = t.arena.allocator() };
    t.ctx.arena = one.allocator();
    t.ctx.asker = .{ .ctx = &one, .askFn = OneAnswer.ask };
    const reg = registry.Registry.init(&list);
    const call: shared.chat.ToolCall = .{ .id = "1", .name = "question", .args_json = "{\"question\":\"q\"}" };
    const first = reg.execute(&t.ctx, call);
    const second = reg.execute(&t.ctx, call);
    try std.testing.expectEqualStrings("1", first.content);
    try std.testing.expectEqualStrings("2", second.content);

    const Run = struct {
        fn go(r: *const registry.Registry, ctx: *Context, c: shared.chat.ToolCall) anyerror!void {
            const result = r.execute(ctx, c);
            try std.testing.expectEqualStrings("3", result.content);
            try std.testing.io.checkCancel();
        }
    };
    try std.testing.expectError(error.Canceled, registry.runCanceled(Run.go, .{ &reg, &t.ctx, call }));
}

test "read_tool_result rejects traversal and malformed handles" {
    const shared = @import("../shared/shared.zig");
    const TestEnv = @import("registry.zig").TestEnv;
    const Registry = @import("registry.zig").Registry;
    const t = try TestEnv.init(1024);
    defer t.deinit();
    const reg = Registry.init(&list);
    const bad = [_][]const u8{
        "{\"handle\":\"../meta.json\"}",
        "{\"handle\":\"../../../../../../etc/passwd\"}",
        "{\"handle\":\"b/../../log.jsonl\"}",
        "{\"handle\":\"b000000000000000\\u0000\"}",
        "{\"handle\":\"/etc/passwd\"}",
        "{\"handle\":\"B0123456789ABCDEF\"}",
        "{\"handle\":\"b0123456789abcdef0\"}",
        "{\"handle\":\"\"}",
        "{\"handle\":7}",
        "{}",
    };
    for (bad) |args| {
        const r = reg.execute(&t.ctx, .{ .id = "1", .name = "read_tool_result", .args_json = args });
        try std.testing.expectEqual(shared.chat.ToolStatus.failed, r.status);
    }
    const r = reg.execute(&t.ctx, .{ .id = "1", .name = "read_tool_result", .args_json = "{\"handle\":\"../meta.json\"}" });
    try std.testing.expect(std.mem.indexOf(u8, r.content, "16 lowercase hex") != null);
    const missing = reg.execute(&t.ctx, .{ .id = "2", .name = "read_tool_result", .args_json = "{\"handle\":\"b0123456789abcdef\"}" });
    try std.testing.expect(std.mem.indexOf(u8, missing.content, "no tool result") != null);
}

test "read_tool_result pages with default limit, clamps large limits, rejects bad offsets" {
    const shared = @import("../shared/shared.zig");
    const TestEnv = @import("registry.zig").TestEnv;
    const Registry = @import("registry.zig").Registry;
    const t = try TestEnv.init(1024);
    defer t.deinit();
    const h = try t.sess.putBlob(shared.text.repeat("0123456789", 300));
    const reg = Registry.init(&list);
    const page = 1024 - tool.notice_reserve;

    const r = reg.execute(&t.ctx, .{ .id = "1", .name = "read_tool_result", .args_json = try std.fmt.allocPrint(t.ctx.arena, "{{\"handle\":\"{s}\"}}", .{h}) });
    try std.testing.expectEqual(shared.chat.ToolStatus.ok, r.status);
    try std.testing.expect(std.mem.indexOf(u8, r.content, "[bytes 0-768 of 3000]") != null);
    try std.testing.expect(r.content.len <= 1024);
    try std.testing.expectEqual(@as(usize, page), std.mem.indexOfScalar(u8, r.content, '\n').?);

    const huge = reg.execute(&t.ctx, .{ .id = "2", .name = "read_tool_result", .args_json = try std.fmt.allocPrint(t.ctx.arena, "{{\"handle\":\"{s}\",\"offset\":2900,\"limit\":99999999999}}", .{h}) });
    try std.testing.expect(std.mem.endsWith(u8, huge.content, "[bytes 2900-3000 of 3000]"));

    const at_end = reg.execute(&t.ctx, .{ .id = "3", .name = "read_tool_result", .args_json = try std.fmt.allocPrint(t.ctx.arena, "{{\"handle\":\"{s}\",\"offset\":3000}}", .{h}) });
    try std.testing.expectEqualStrings("\n[bytes 3000-3000 of 3000]", at_end.content);

    for ([_][]const u8{ "\"offset\":3001", "\"offset\":-1", "\"limit\":0", "\"offset\":1.5" }) |extra| {
        const args = try std.fmt.allocPrint(t.ctx.arena, "{{\"handle\":\"{s}\",{s}}}", .{ h, extra });
        try std.testing.expectEqual(shared.chat.ToolStatus.failed, reg.execute(&t.ctx, .{ .id = "4", .name = "read_tool_result", .args_json = args }).status);
    }
}

/// Pages through blob `h` with `limit` (null: default) from offset 0, checking that every
/// page is valid UTF-8 and within the cap; returns the pages concatenated.
fn pageAll(reg: anytype, ctx: *Context, h: []const u8, limit: ?usize) ![]u8 {
    var all: std.ArrayList(u8) = .empty;
    var offset: usize = 0;
    var pages: usize = 0;
    while (true) : (pages += 1) {
        try std.testing.expect(pages < 10_000);
        const args = if (limit) |l|
            try std.fmt.allocPrint(ctx.arena, "{{\"handle\":\"{s}\",\"offset\":{d},\"limit\":{d}}}", .{ h, offset, l })
        else
            try std.fmt.allocPrint(ctx.arena, "{{\"handle\":\"{s}\",\"offset\":{d}}}", .{ h, offset });
        const r = reg.execute(ctx, .{ .id = "p", .name = "read_tool_result", .args_json = args });
        try std.testing.expectEqual(@import("../shared/shared.zig").chat.ToolStatus.ok, r.status);
        try std.testing.expect(r.content.len <= tool.outputCap(ctx));
        try std.testing.expect(std.unicode.utf8ValidateSlice(r.content));
        const foot = std.mem.lastIndexOf(u8, r.content, "\n[bytes ").?;
        try all.appendSlice(ctx.arena, r.content[0..foot]);
        var it = std.mem.tokenizeAny(u8, r.content[foot + 8 ..], "- ]");
        const from = try std.fmt.parseInt(usize, it.next().?, 10);
        try std.testing.expectEqual(offset, from);
        const to = try std.fmt.parseInt(usize, it.next().?, 10);
        _ = it.next(); // "of"
        const total = try std.fmt.parseInt(usize, it.next().?, 10);
        if (to == total) return all.items;
        try std.testing.expect(to > offset);
        offset = to;
    }
}

test "read_tool_result pages multibyte text on character boundaries" {
    const shared = @import("../shared/shared.zig");
    const TestEnv = @import("registry.zig").TestEnv;
    const Registry = @import("registry.zig").Registry;
    const t = try TestEnv.init(1024);
    defer t.deinit();
    const reg = Registry.init(&list);
    // 3-byte CJK and 4-byte emoji with a 1-byte lead, so no page limit lands evenly.
    const text = "x" ++ shared.text.repeat("\u{65e5}\u{672c}\u{8a9e}\u{1f600}", 200);
    const h = try t.sess.putBlob(text);
    try std.testing.expectEqualStrings(text, try pageAll(reg, &t.ctx, h, null));
    try std.testing.expectEqualStrings(text, try pageAll(reg, &t.ctx, h, 1));
    try std.testing.expectEqualStrings(text, try pageAll(reg, &t.ctx, h, 5));

    // An offset inside a character advances to the next one.
    const r = reg.execute(&t.ctx, .{ .id = "1", .name = "read_tool_result", .args_json = try std.fmt.allocPrint(t.ctx.arena, "{{\"handle\":\"{s}\",\"offset\":2,\"limit\":3}}", .{h}) });
    try std.testing.expectEqualStrings("\u{672c}\n[bytes 4-7 of 2601] Read more with the next offset.", r.content);
}

test "read_tool_result replaces invalid bytes in stored raw output" {
    const TestEnv = @import("registry.zig").TestEnv;
    const Registry = @import("registry.zig").Registry;
    const t = try TestEnv.init(1024);
    defer t.deinit();
    const reg = Registry.init(&list);
    var raw: [3000]u8 = undefined;
    for (&raw, 0..) |*b, i| b.* = if (i % 3 == 0) 0xff else 'a';
    const h = try t.sess.putBlob(&raw);
    const all = try pageAll(reg, &t.ctx, h, null);
    try std.testing.expectEqual(@as(usize, 1000), std.mem.count(u8, all, tool.replacement));
    try std.testing.expectEqual(@as(usize, 2000), std.mem.count(u8, all, "a"));
}

test "concurrent todo calls each see a whole list, never a mix" {
    const TestEnv = @import("registry.zig").TestEnv;
    const Registry = @import("registry.zig").Registry;
    const t = try TestEnv.init(1 << 16);
    defer t.deinit();
    const reg = Registry.init(&list);
    const Worker = struct {
        fn run(env: *TestEnv, r: *const Registry, args: []const u8, want: []const u8, bad: *std.atomic.Value(u32)) void {
            for (0..300) |_| {
                var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
                defer arena.deinit();
                var ctx = env.ctx;
                ctx.arena = arena.allocator();
                const res = r.execute(&ctx, .{ .id = "c", .name = "todo", .args_json = args });
                if (!std.mem.eql(u8, res.content, want)) _ = bad.fetchAdd(1, .monotonic);
            }
        }
        /// `n` items whose content is `letter` repeated: long lists widen any race window.
        fn lists(a: std.mem.Allocator, letter: u8, n: usize) ![2][]const u8 {
            var args: std.Io.Writer.Allocating = .init(a);
            var want: std.Io.Writer.Allocating = .init(a);
            try args.writer.writeAll("{\"todos\":[");
            for (0..n) |i| {
                const content: [max_todo_bytes]u8 = @splat(letter);
                try args.writer.print("{s}{{\"content\":\"{s}\",\"status\":\"done\"}}", .{ if (i == 0) "" else ",", &content });
                try want.writer.print("- [x] {s}\n", .{&content});
            }
            try args.writer.writeAll("]}");
            return .{ args.written(), want.written() };
        }
    };
    const a = try Worker.lists(t.ctx.arena, 'a', max_todos);
    const b = try Worker.lists(t.ctx.arena, 'b', max_todos - 1);
    var bad = std.atomic.Value(u32).init(0);
    const io = std.testing.io;
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, Worker.run, .{ t, &reg, a[0], a[1], &bad });
    try group.concurrent(io, Worker.run, .{ t, &reg, b[0], b[1], &bad });
    try group.await(io);
    try std.testing.expectEqual(@as(u32, 0), bad.load(.monotonic));
    const n = t.todos.items.items.len;
    try std.testing.expect(n == max_todos or n == max_todos - 1);
}

test "M3c R11: an asker without typed answers fails a question without choices and is never asked" {
    const shared = @import("../shared/shared.zig");
    const TestEnv = @import("registry.zig").TestEnv;
    const Registry = @import("registry.zig").Registry;
    const t = try TestEnv.init(1024);
    defer t.deinit();
    var fake: FakeAsker = .{ .got_options = 99 };
    t.ctx.asker = .{ .ctx = &fake, .askFn = FakeAsker.ask, .free_text = false };
    const reg = Registry.init(&list);
    const r = reg.execute(&t.ctx, .{ .id = "1", .name = "question", .args_json = "{\"question\":\"which?\"}" });
    try std.testing.expectEqual(shared.chat.ToolStatus.failed, r.status);
    try std.testing.expect(std.mem.indexOf(u8, r.content, no_free_text_message) != null);
    // Not asked: the asker would have set the count.
    try std.testing.expectEqual(@as(usize, 99), fake.got_options);
    const with = reg.execute(&t.ctx, .{ .id = "2", .name = "question", .args_json = "{\"question\":\"which?\",\"options\":[\"one\",\"two\"]}" });
    try std.testing.expectEqual(shared.chat.ToolStatus.ok, with.status);
    try std.testing.expectEqualStrings("the second", with.content);
}
