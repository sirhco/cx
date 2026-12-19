//! M4a R21, R25, R26: after `edit`, `write` or `apply_patch` wrote its files, the language
//! servers' errors are appended to its text through `Context.diagnoser`. `tools` never imports
//! `lsp`: `runtime` sets the diagnoser.
const std = @import("std");
const tool = @import("tool.zig");

/// R21, R25: `text` with what the diagnoser appends for `files` and `gone`. A cancelled wait
/// returns `text` with status `ok` (the files were written), and Io cancellation also sets
/// `ctx.task_canceled`, as `std.Io` will not report it again. Out of memory loses only the
/// diagnostics.
pub fn append(ctx: *tool.Context, text: []const u8, files: []const tool.WrittenFile, gone: []const []const u8, patch: bool) tool.Output {
    const d = ctx.diagnoser orelse return .{ .text = text };
    if (files.len == 0 and gone.len == 0) return .{ .text = text };
    const more = d.afterWrite(ctx.arena, .{ .root = ctx.root, .files = files, .gone = gone, .cancel = ctx.cancel, .patch = patch }) catch |e| switch (e) {
        error.OutOfMemory => return .{ .text = text },
        error.Canceled => {
            ctx.task_canceled = true;
            return .{ .text = text };
        },
    };
    if (more.len == 0) return .{ .text = text };
    return .{ .text = std.mem.concat(ctx.arena, u8, &.{ text, more }) catch text };
}

const testing = std.testing;

/// A diagnoser that keeps what it was given and answers `reply`.
const Stub = struct {
    arena: std.heap.ArenaAllocator = .init(testing.allocator),
    calls: usize = 0,
    root: []const u8 = "",
    files: []const tool.WrittenFile = &.{},
    gone: []const []const u8 = &.{},
    patch: bool = false,
    reply: error{ OutOfMemory, Canceled }![]const u8 = "",

    fn afterWrite(ctx: *anyopaque, _: std.mem.Allocator, w: tool.Written) error{ OutOfMemory, Canceled }![]const u8 {
        const s: *Stub = @ptrCast(@alignCast(ctx));
        const a = s.arena.allocator();
        s.calls += 1;
        s.root = try a.dupe(u8, w.root);
        const files = try a.alloc(tool.WrittenFile, w.files.len);
        for (w.files, files) |f, *o| o.* = .{ .abs = try a.dupe(u8, f.abs), .text = try a.dupe(u8, f.text) };
        s.files = files;
        const gone = try a.alloc([]const u8, w.gone.len);
        for (w.gone, gone) |g, *o| o.* = try a.dupe(u8, g);
        s.gone = gone;
        s.patch = w.patch;
        return s.reply;
    }

    fn diagnoser(s: *Stub) tool.Diagnoser {
        return .{ .ctx = s, .afterWriteFn = afterWrite };
    }
};

const registry = @import("registry.zig");
const file_tools = @import("file_tools.zig");
const shared = @import("../shared/shared.zig");
const chat = shared.chat;

fn call(t: *registry.TestEnv, name: []const u8, args: []const u8) chat.ToolResult {
    return registry.Registry.init(&file_tools.list).execute(&t.ctx, .{ .id = "1", .name = name, .args_json = args });
}

fn join(t: *registry.TestEnv, rel: []const u8) ![]const u8 {
    return std.fs.path.join(t.ctx.arena, &.{ t.root, rel });
}

const lsp_text = "\n\nLSP errors detected in this file, please fix:\n<diagnostics file=\"a.zig\">\nERROR [1:1] x\n</diagnostics>";

test "M4a R21: write and edit give their file and text, and append what comes back" {
    const t = try registry.TestEnv.init(32768);
    defer t.deinit();
    var s: Stub = .{ .reply = lsp_text };
    defer s.arena.deinit();
    t.ctx.diagnoser = s.diagnoser();
    const w = call(t, "write", "{\"path\":\"a.zig\",\"content\":\"const x = 1;\"}");
    try testing.expectEqual(chat.ToolStatus.ok, w.status);
    try testing.expectEqualStrings("wrote 12 bytes to a.zig" ++ lsp_text, w.content);
    try testing.expectEqualStrings(t.root, s.root);
    try testing.expectEqual(@as(usize, 1), s.files.len);
    try testing.expectEqualStrings(try join(t, "a.zig"), s.files[0].abs);
    try testing.expectEqualStrings("const x = 1;", s.files[0].text);
    try testing.expect(!s.patch and s.gone.len == 0);
    const e = call(t, "edit", "{\"path\":\"a.zig\",\"old_string\":\"1\",\"new_string\":\"2\"}");
    try testing.expectEqualStrings("edited a.zig (exact, 1 replacement(s))" ++ lsp_text, e.content);
    try testing.expectEqualStrings("const x = 2;", s.files[0].text);
    try testing.expectEqual(@as(usize, 2), s.calls);
    // A failed tool does not ask.
    const bad = call(t, "edit", "{\"path\":\"a.zig\",\"old_string\":\"nothing here\",\"new_string\":\"2\"}");
    try testing.expectEqual(chat.ToolStatus.failed, bad.status);
    try testing.expectEqual(@as(usize, 2), s.calls);
}

test "M4a R21: apply_patch gives written files in patch order (a move's destination) and gone paths" {
    const t = try registry.TestEnv.init(32768);
    defer t.deinit();
    var s: Stub = .{ .reply = "\n\nmore" };
    defer s.arena.deinit();
    try t.writeProjectFile("m.zig", "old\n");
    try t.writeProjectFile("d.zig", "gone\n");
    _ = call(t, "read", "{\"path\":\"m.zig\"}");
    _ = call(t, "read", "{\"path\":\"d.zig\"}");
    t.ctx.diagnoser = s.diagnoser();
    const p = call(t, "apply_patch", "{\"patch\":\"*** Begin Patch\\n*** Add File: n.zig\\n+new\\n*** Update File: m.zig\\n*** Move to: m2.zig\\n@@\\n-old\\n+changed\\n*** Delete File: d.zig\\n*** End Patch\"}");
    try testing.expectEqual(chat.ToolStatus.ok, p.status);
    try testing.expectEqualStrings("A n.zig\nR m.zig -> m2.zig\nD d.zig\n\nmore", p.content);
    try testing.expect(s.patch);
    try testing.expectEqual(@as(usize, 2), s.files.len);
    try testing.expectEqualStrings(try join(t, "n.zig"), s.files[0].abs);
    try testing.expectEqualStrings("new\n", s.files[0].text);
    try testing.expectEqualStrings(try join(t, "m2.zig"), s.files[1].abs);
    try testing.expectEqualStrings("changed\n", s.files[1].text);
    try testing.expectEqual(@as(usize, 2), s.gone.len);
    try testing.expectEqualStrings(try join(t, "m.zig"), s.gone[0]);
    try testing.expectEqualStrings(try join(t, "d.zig"), s.gone[1]);
}

test "M4a R25: a cancelled wait keeps the tool's text and status; Io cancellation is noted; out of memory loses only the diagnostics" {
    const t = try registry.TestEnv.init(32768);
    defer t.deinit();
    var s: Stub = .{ .reply = error.Canceled };
    defer s.arena.deinit();
    t.ctx.diagnoser = s.diagnoser();
    const w = call(t, "write", "{\"path\":\"a.zig\",\"content\":\"x\"}");
    try testing.expectEqual(chat.ToolStatus.ok, w.status);
    try testing.expectEqualStrings("wrote 1 bytes to a.zig", w.content);
    try testing.expect(t.ctx.task_canceled);
    t.ctx.task_canceled = false;
    s.reply = error.OutOfMemory;
    const o = call(t, "write", "{\"path\":\"b.zig\",\"content\":\"y\"}");
    try testing.expectEqualStrings("wrote 1 bytes to b.zig", o.content);
    try testing.expect(!t.ctx.task_canceled);
    s.reply = "";
    try testing.expectEqualStrings("wrote 1 bytes to c.zig", call(t, "write", "{\"path\":\"c.zig\",\"content\":\"z\"}").content);
}

test "M4a R24: text with diagnostics over the output cap goes through the registry's cap: a preview and a blob handle" {
    const t = try registry.TestEnv.init(1024);
    defer t.deinit();
    const long = "\n\nLSP errors detected in this file, please fix:\n<diagnostics file=\"a.zig\">\n" ++ shared.text.repeat("ERROR [1:1] " ++ shared.text.repeat("x", 100) ++ "\n", 20) ++ "</diagnostics>";
    var s: Stub = .{ .reply = long };
    defer s.arena.deinit();
    t.ctx.diagnoser = s.diagnoser();
    const w = call(t, "write", "{\"path\":\"a.zig\",\"content\":\"x\"}");
    try testing.expectEqual(chat.ToolStatus.ok, w.status);
    try testing.expect(w.content.len <= 1024);
    try testing.expect(std.mem.startsWith(u8, w.content, "wrote 1 bytes to a.zig\n\nLSP errors detected"));
    const handle = registry.outputHandle(w.content).?;
    const raw = try t.sess.readBlob(t.ctx.arena, handle, 0, 1 << 20);
    try testing.expectEqualStrings("wrote 1 bytes to a.zig" ++ long, raw);
}

test "M4a R21: a stopped patch does not call the diagnoser" {
    const t = try registry.TestEnv.init(32768);
    defer t.deinit();
    const io = std.testing.io;
    var s: Stub = .{ .reply = lsp_text };
    defer s.arena.deinit();
    try t.writeProjectFile("ro/keep", "");
    // Without `iterate` Linux opens the directory O_PATH, where fchmod fails.
    var d = try t.tmp.dir.openDir(io, "repo/ro", .{ .iterate = true });
    try d.setPermissions(io, .fromMode(0o555));
    d.close(io);
    defer if (t.tmp.dir.openDir(io, "repo/ro", .{ .iterate = true })) |dd| {
        var dm = dd;
        dm.setPermissions(io, .fromMode(0o755)) catch {};
        dm.close(io);
    } else |_| {};
    // Running as root ignores the mode; nothing to test then.
    if (t.tmp.dir.createFile(io, "repo/ro/probe", .{})) |f| {
        f.close(io);
        return;
    } else |_| {}
    t.ctx.diagnoser = s.diagnoser();
    // The first file is written, the second is not: the patch stops.
    const p = call(t, "apply_patch", "{\"patch\":\"*** Begin Patch\\n*** Add File: ok.zig\\n+ok\\n*** Add File: ro/new.zig\\n+x\\n*** End Patch\"}");
    try testing.expectEqual(chat.ToolStatus.failed, p.status);
    try testing.expect(std.mem.startsWith(u8, p.content, "apply_patch stopped at operation 2 (ro/new.zig): "));
    try testing.expect(std.mem.indexOf(u8, p.content, "LSP errors") == null);
    try testing.expectEqual(@as(usize, 0), s.calls);
}
