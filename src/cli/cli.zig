const std = @import("std");
const shared = @import("../shared/shared.zig");
pub const help = @import("help.zig");
pub const auth_cmd = @import("auth_cmd.zig");
pub const ask_cmd = @import("ask_cmd.zig");
pub const sinks = @import("sinks.zig");
pub const ui_cmd = @import("ui_cmd.zig");
pub const agent_cmd = @import("agent_cmd.zig");
pub const worktree_cmd = @import("worktree_cmd.zig");
pub const acp_cmd = @import("acp_cmd.zig");
pub const workflow_cmd = @import("workflow_cmd.zig");

/// Most arguments any subcommand but `ask` takes; more is a usage error.
const max_args = 64;
/// Most arguments `ask` takes. Every prompt word adds at least one byte (its separating
/// space) to the joined prompt, so past `max_prompt_words_bytes + 1` words the 64 KiB
/// prompt cap has already failed; the rest is room for flags.
pub const max_ask_args = 2 * ask_cmd.max_prompt_words_bytes;

/// The rest of `it` as an allocated slice of at most `cap` items (the strings are
/// borrowed from the iterator). Caller frees the slice.
pub fn collectArgs(gpa: std.mem.Allocator, it: anytype, cap: usize) error{ OutOfMemory, TooManyArgs }![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(gpa);
    while (it.next()) |a| {
        if (list.items.len == cap) return error.TooManyArgs;
        try list.append(gpa, a);
    }
    return list.toOwnedSlice(gpa);
}

/// Parses argv and dispatches. Returns the process exit code.
pub fn run(init: std.process.Init) !u8 {
    const io = init.io;
    var it = init.minimal.args.iterate();
    _ = it.next(); // argv[0]
    // When that fails, what needs the folder fails later and says so.
    shared.paths.makeHomeAbsolute(init.gpa, io, init.environ_map) catch {};
    const first = it.next() orelse return if (ui_cmd.usable(init)) ui_cmd.run(init, .{}) else printOut(io, help.text, 0);
    if (std.mem.eql(u8, first, "--version") or std.mem.eql(u8, first, "-V")) {
        return printOut(io, help.version ++ "\n", 0);
    }
    if (std.mem.eql(u8, first, "--help") or std.mem.eql(u8, first, "-h")) {
        return printOut(io, help.text, 0);
    }
    var buf: [256]u8 = undefined;
    var w = std.Io.File.stderr().writerStreaming(io, &buf);
    const is_auth = std.mem.eql(u8, first, "auth");
    const is_agent = std.mem.eql(u8, first, "agent");
    const is_worktree = std.mem.eql(u8, first, "worktree");
    const is_acp = std.mem.eql(u8, first, "acp");
    const is_workflow = std.mem.eql(u8, first, "workflow");
    if (is_auth or is_agent or is_worktree or is_acp or is_workflow or std.mem.eql(u8, first, "ask")) {
        // `ask` prompt words are capped by bytes (`parseAskArgs`); this count cap is set
        // so that the byte cap always binds first.
        const cap: usize = if (is_auth or is_agent or is_worktree or is_acp or is_workflow) max_args else max_ask_args;
        const rest = collectArgs(init.gpa, &it, cap) catch |e| {
            try w.interface.writeAll(if (e == error.TooManyArgs) "cx: too many arguments\n" else "cx: out of memory\n");
            try w.interface.flush();
            return 1;
        };
        defer init.gpa.free(rest);
        var out_buf: [4096]u8 = undefined;
        var out = std.Io.File.stdout().writerStreaming(io, &out_buf);
        const cmd = if (is_auth) &auth_cmd.run else if (is_agent) &agent_cmd.run else if (is_worktree) &worktree_cmd.run else if (is_acp) &acp_cmd.run else if (is_workflow) &workflow_cmd.run else &ask_cmd.run;
        const code = cmd(init, rest, &out.interface, &w.interface) catch |e| blk: {
            w.interface.print("cx: {t}\n", .{e}) catch {};
            break :blk 1;
        };
        out.interface.flush() catch {};
        try w.interface.flush();
        return code;
    }
    if (first.len > 1 and first[0] == '-') {
        const rest = collectArgs(init.gpa, &it, max_args) catch |e| {
            try w.interface.writeAll(if (e == error.TooManyArgs) "cx: too many arguments\n" else "cx: out of memory\n");
            try w.interface.flush();
            return 1;
        };
        defer init.gpa.free(rest);
        const a = ui_cmd.parse(first, rest) catch |e| {
            try w.interface.print("cx: {s}\n", .{ui_cmd.errorText(e)});
            try w.interface.flush();
            return 1;
        };
        if (ui_cmd.usable(init)) return ui_cmd.run(init, a);
        try w.interface.writeAll("cx: the interactive UI needs a terminal; use cx ask\n");
        try w.interface.flush();
        return 1;
    }
    try w.interface.print("cx: unknown command '{s}'. Run cx --help.\n", .{first});
    try w.interface.flush();
    return 1;
}

fn printOut(io: std.Io, bytes: []const u8, code: u8) !u8 {
    try std.Io.File.stdout().writeStreamingAll(io, bytes);
    return code;
}

test "collectArgs takes far more than 64 words for ask and still has a hard cap" {
    const gpa = std.testing.allocator;
    const Iter = struct {
        left: usize,
        fn next(self: *@This()) ?[]const u8 {
            if (self.left == 0) return null;
            self.left -= 1;
            return "w";
        }
    };
    var it: Iter = .{ .left = 70 };
    const args = try collectArgs(gpa, &it, max_ask_args);
    defer gpa.free(args);
    try std.testing.expectEqual(@as(usize, 70), args.len);
    const a = try ask_cmd.parseAskArgs(args);
    try std.testing.expectEqual(@as(usize, 70 * 2 - 1), a.prompt_words_joined.len);

    var over: Iter = .{ .left = max_ask_args + 1 };
    try std.testing.expectError(error.TooManyArgs, collectArgs(gpa, &over, max_ask_args));
    var few: Iter = .{ .left = max_args + 1 };
    try std.testing.expectError(error.TooManyArgs, collectArgs(gpa, &few, max_args));
}

test "the ask argument cap lets the 64 KiB prompt cap bind first" {
    const gpa = std.testing.allocator;
    // One-byte words: max_prompt_words_bytes / 2 + 1 words already exceed 64 KiB.
    const n = ask_cmd.max_prompt_words_bytes / 2 + 1;
    try std.testing.expect(n < max_ask_args);
    const words = try gpa.alloc([]const u8, n);
    defer gpa.free(words);
    @memset(words, "w");
    try std.testing.expectError(error.PromptTooLong, ask_cmd.parseAskArgs(words));
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("help.zig");
    _ = @import("auth_cmd.zig");
    _ = @import("ask_cmd.zig");
    _ = @import("sinks.zig");
    _ = @import("signals.zig");
    _ = @import("ui_cmd.zig");
    _ = @import("agent_cmd.zig");
    _ = @import("worktree_cmd.zig");
    _ = @import("workflow_cmd.zig");
    _ = @import("workflow_test.zig");
}
