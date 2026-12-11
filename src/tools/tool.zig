//! The tool interface: what a tool receives (`Context`), what it returns (`Output`), and
//! how it decodes the model's arguments. Arguments come from the model and are untrusted:
//! every tool validates types and lengths before acting on them.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const config = @import("../config/config.zig");
const session = @import("../session/session.zig");
const permissions = @import("../permissions/permissions.zig");
const chat = shared.chat;

pub const ReadTracker = @import("read_tracker.zig").ReadTracker;
pub const ShellJobs = @import("shell_jobs.zig").ShellJobs;

/// Asks the interactive user a question. Returns the answer (owned by the asker or
/// `Context.arena`).
pub const Asker = struct {
    ctx: *anyopaque,
    askFn: *const fn (ctx: *anyopaque, question: []const u8, options: []const []const u8) anyerror![]const u8,

    pub fn ask(self: Asker, question: []const u8, options: []const []const u8) anyerror![]const u8 {
        return self.askFn(self.ctx, question, options);
    }
};

/// The model's plan, replaced wholesale by each `todo` call. `items` and their strings
/// live in `arena`.
pub const TodoList = struct {
    pub const Item = struct { content: []const u8, status: []const u8 };

    items: std.ArrayList(Item) = .empty,
    arena: std.heap.ArenaAllocator,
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
    asker: ?Asker,
    /// Set by `decodeArgs` (or a tool) before returning `error.InvalidArguments`.
    arg_error: []const u8 = "",
};

pub const Output = struct {
    text: []const u8,
    status: chat.ToolStatus = .ok,
};

pub const Tool = struct {
    name: []const u8,
    description: []const u8,
    /// JSON Schema object text for the arguments.
    schema_json: []const u8,
    effect: permissions.Effect,
    run: *const fn (ctx: *Context, args: std.json.Value) anyerror!Output,
};

/// Bytes reserved under `max_bytes` for the registry's truncation notice and `read_tool_result`'s footer.
pub const notice_reserve = 256;

/// The effective output cap. Configured caps below this floor are raised to it so the
/// preview and notice always fit.
pub fn outputCap(ctx: *const Context) usize {
    return @max(ctx.cfg.tool_output.max_bytes, 2 * notice_reserve);
}

/// Parses `args` into `T` (unknown fields ignored). Strings in the result may point into
/// `args`. On failure sets `ctx.arg_error` and returns `error.InvalidArguments`.
pub fn decodeArgs(comptime T: type, ctx: *Context, args: std.json.Value) !T {
    return std.json.parseFromValueLeaky(T, ctx.arena, args, .{ .ignore_unknown_fields = true }) catch |e|
        return invalid(ctx, "invalid arguments ({t}); call the tool again with arguments matching its schema", .{e});
}

/// Sets `ctx.arg_error` to the formatted message and returns `error.InvalidArguments`.
pub fn invalid(ctx: *Context, comptime fmt: []const u8, args: anytype) error{InvalidArguments} {
    ctx.arg_error = std.fmt.allocPrint(ctx.arena, fmt, args) catch "invalid arguments";
    return error.InvalidArguments;
}

/// The longest prefix of `text` of at most `n` bytes that does not end inside a UTF-8
/// sequence (assuming `text` is valid UTF-8; arbitrary bytes still yield a prefix ≤ n).
pub fn utf8Prefix(text: []const u8, n: usize) []const u8 {
    if (text.len <= n) return text;
    var end = n;
    var back: usize = 0;
    while (end > 0 and back < 3 and (text[end] & 0xC0) == 0x80) : (back += 1) end -= 1;
    if ((text[end] & 0xC0) == 0x80) return text[0..n]; // not UTF-8 here; cut at n
    return text[0..end];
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

test "utf8Prefix never splits a code point" {
    try std.testing.expectEqualStrings("ab", utf8Prefix("ab", 5));
    try std.testing.expectEqualStrings("a", utf8Prefix("a\u{e9}", 2)); // é is 2 bytes
    try std.testing.expectEqualStrings("a\u{e9}", utf8Prefix("a\u{e9}b", 3));
    try std.testing.expectEqualStrings("", utf8Prefix("\u{1f600}", 3));
    try std.testing.expectEqual(@as(usize, 4), utf8Prefix("\x80\x80\x80\x80\x80\x80", 4).len);
}
