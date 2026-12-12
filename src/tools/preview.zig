//! What a `write`, `edit` or `apply_patch` call would change, worked out before the user is
//! asked to allow it. Uses the tools' own planning code (`planWrite`, `planEdit`,
//! `patch.plan`), so it passes the same path, state and read checks, and writes nothing.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const tool = @import("tool.zig");
const file_tools = @import("file_tools.zig");
const patch = @import("patch.zig");
const chat = shared.chat;

const Context = tool.Context;

/// Larger files have no preview: a diff of them would hold up the question.
pub const max_preview_bytes = 1 << 20;
/// All old and new texts of one call together.
const max_total_bytes = 8 * max_preview_bytes;

pub const File = struct {
    pub const Kind = enum { created, changed, deleted, moved };
    kind: Kind,
    /// As the model wrote it.
    path: []const u8,
    /// Where a moved file goes; empty otherwise.
    to: []const u8 = "",
    /// The file that `path` or `to` really names when a symlink leads somewhere else; else empty.
    real: []const u8 = "",
    real_to: []const u8 = "",
    old: []const u8,
    new: []const u8,
};

pub const Preview = struct {
    files: []const File,
    /// False: too large to compare, so every `old` and `new` is empty.
    texts: bool = true,
};

/// Null for other tools and for calls the tool would refuse. Without texts above
/// `max_preview_bytes` in any file, and above 8 MiB in all. Everything is in `ctx.arena`.
///
/// Like `Registry.execute`, works with task cancellation unblocked whatever the caller's
/// setting; a cancel gives null and `ctx.task_canceled`.
pub fn preview(ctx: *Context, call: chat.ToolCall) ?Preview {
    const files = (build(ctx, call) catch |e| {
        if (e == error.Canceled) ctx.task_canceled = true;
        return null;
    }) orelse return null;
    var total: usize = 0;
    var large = false;
    for (files) |f| {
        if (f.old.len > max_preview_bytes or f.new.len > max_preview_bytes) large = true;
        total += f.old.len + f.new.len;
    }
    if (!large and total <= max_total_bytes) return .{ .files = files };
    for (files) |*f| {
        f.old = "";
        f.new = "";
    }
    return .{ .files = files, .texts = false };
}

fn build(ctx: *Context, call: chat.ToolCall) !?[]File {
    const run = for ([_]struct { []const u8, *const fn (*Context, std.json.Value) anyerror!?[]File }{
        .{ "write", ofWrite }, .{ "edit", ofEdit }, .{ "apply_patch", ofPatch },
    }) |t| {
        if (std.mem.eql(u8, call.name, t[0])) break t[1];
    } else return null;
    const args = try std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, call.args_json, .{});
    const was = ctx.io.swapCancelProtection(.unblocked);
    defer _ = ctx.io.swapCancelProtection(was);
    return run(ctx, args);
}

fn ofWrite(ctx: *Context, args: std.json.Value) anyerror!?[]File {
    const p = switch (try file_tools.planWrite(ctx, args)) {
        .failed => return null,
        .ok => |p| p,
    };
    const old = if (p.exists) try readSmall(ctx, p.abs) else "";
    return try one(ctx, .{ .kind = if (p.exists) .changed else .created, .path = p.path, .real = try redirected(ctx, p.abs, true), .old = old, .new = p.content });
}

fn ofEdit(ctx: *Context, args: std.json.Value) anyerror!?[]File {
    const p = switch (try file_tools.planEdit(ctx, args)) {
        .failed => return null,
        .ok => |p| p,
    };
    defer ctx.gpa.free(p.applied.text);
    return try one(ctx, .{ .kind = .changed, .path = p.path, .real = try redirected(ctx, p.abs, true), .old = p.old, .new = try ctx.arena.dupe(u8, p.applied.text) });
}

fn ofPatch(ctx: *Context, args: std.json.Value) anyerror!?[]File {
    const steps = switch (try patch.plan(ctx, args)) {
        .failed => return null,
        .ok => |s| s,
    };
    defer patch.freeSteps(ctx, steps);
    const files = try ctx.arena.alloc(File, steps.len);
    for (steps, files) |s, *f| {
        f.* = try ofStep(ctx, s);
        // A file that goes away is removed itself, not what it links to.
        f.real = try redirected(ctx, s.abs, f.kind == .created or f.kind == .changed);
        if (s.abs_dest.len > 0) f.real_to = try redirected(ctx, s.abs_dest, true);
    }
    return files;
}

fn ofStep(ctx: *Context, s: patch.Step) !File {
    return switch (s.op) {
        .add => |x| add: {
            const old = readSmall(ctx, s.abs) catch |e| switch (e) {
                error.FileNotFound => break :add .{ .kind = .created, .path = x.path, .old = "", .new = x.content },
                else => return e,
            };
            break :add .{ .kind = .changed, .path = x.path, .old = old, .new = x.content };
        },
        .delete => |path| .{ .kind = .deleted, .path = path, .old = s.old, .new = "" },
        .update => |x| .{ .kind = if (x.move_to != null) .moved else .changed, .path = x.path, .to = x.move_to orelse "", .old = s.old, .new = try ctx.arena.dupe(u8, s.content) },
    };
}

/// The real path behind `abs` when a symlink below the project's root, or anywhere in a path
/// outside of it, leads somewhere else; else empty. `follow`: also when the file itself is one.
fn redirected(ctx: *Context, abs: []const u8, follow: bool) ![]const u8 {
    const real = try realPath(ctx, abs, follow);
    const below = std.mem.startsWith(u8, abs, ctx.root) and abs.len > ctx.root.len and abs[ctx.root.len] == '/';
    const plain = if (below) try std.mem.concat(ctx.arena, u8, &.{ try realPath(ctx, ctx.root, true), abs[ctx.root.len..] }) else abs;
    return if (std.mem.eql(u8, real, plain)) "" else real;
}

/// Resolves as much of `abs` as exists.
fn realPath(ctx: *Context, abs: []const u8, follow: bool) ![]const u8 {
    var part = if (follow) abs else std.fs.path.dirnamePosix(abs) orelse return abs;
    while (true) {
        if (std.Io.Dir.realPathFileAbsoluteAlloc(ctx.io, part, ctx.arena)) |real| {
            const rest = std.mem.trimStart(u8, abs[part.len..], "/");
            return if (rest.len == 0) real else std.fs.path.join(ctx.arena, &.{ real, rest });
        } else |e| switch (e) {
            error.FileNotFound => part = std.fs.path.dirnamePosix(part) orelse return abs,
            else => return e,
        }
    }
}

fn one(ctx: *Context, f: File) ![]File {
    const out = try ctx.arena.alloc(File, 1);
    out[0] = f;
    return out;
}

fn readSmall(ctx: *Context, abs: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(ctx.io, abs, ctx.arena, .limited(file_tools.max_file_bytes));
}

// ---------------------------------------------------------------- tests

const registry = @import("registry.zig");

fn expectFile(p: ?Preview, want: File) !void {
    try std.testing.expectEqual(@as(usize, 1), p.?.files.len);
    const f = p.?.files[0];
    try std.testing.expectEqual(want.kind, f.kind);
    try std.testing.expectEqualStrings(want.path, f.path);
    try std.testing.expectEqualStrings(want.old, f.old);
    try std.testing.expectEqualStrings(want.new, f.new);
}

test "R19: previews show the change and write nothing" {
    const t = try registry.TestEnv.init(32768);
    defer t.deinit();
    const reg = registry.Registry.init(&file_tools.list);
    try t.writeProjectFile("a.txt", "one\ntwo\n");
    const edit_a: chat.ToolCall = .{ .id = "1", .name = "edit", .args_json = "{\"path\":\"a.txt\",\"old_string\":\"two\",\"new_string\":\"2\"}" };
    const write_a: chat.ToolCall = .{ .id = "1", .name = "write", .args_json = "{\"path\":\"a.txt\",\"content\":\"new\\n\"}" };
    // The tools would refuse: not read yet.
    try std.testing.expect(preview(&t.ctx, edit_a) == null);
    try std.testing.expect(preview(&t.ctx, write_a) == null);
    _ = reg.execute(&t.ctx, .{ .id = "0", .name = "read", .args_json = "{\"path\":\"a.txt\"}" });
    try expectFile(preview(&t.ctx, edit_a), .{ .kind = .changed, .path = "a.txt", .old = "one\ntwo\n", .new = "one\n2\n" });
    try expectFile(preview(&t.ctx, write_a), .{ .kind = .changed, .path = "a.txt", .old = "one\ntwo\n", .new = "new\n" });
    try expectFile(preview(&t.ctx, .{ .id = "1", .name = "write", .args_json = "{\"path\":\"b.txt\",\"content\":\"x\"}" }), .{ .kind = .created, .path = "b.txt", .old = "", .new = "x" });
    try std.testing.expectEqualStrings("one\ntwo\n", try t.readProjectFile("a.txt"));
    try std.testing.expectError(error.FileNotFound, t.readProjectFile("b.txt"));
    // The tool still works afterwards and gives what the preview said.
    try std.testing.expectEqual(chat.ToolStatus.ok, reg.execute(&t.ctx, edit_a).status);
    try std.testing.expectEqualStrings("one\n2\n", try t.readProjectFile("a.txt"));
}

test "R19: a patch preview lists every file" {
    const t = try registry.TestEnv.init(32768);
    defer t.deinit();
    const reg = registry.Registry.init(&file_tools.list);
    try t.writeProjectFile("a.txt", "one\ntwo\n");
    try t.writeProjectFile("gone.txt", "bye\n");
    for ([_][]const u8{ "{\"path\":\"a.txt\"}", "{\"path\":\"gone.txt\"}" }) |args| _ = reg.execute(&t.ctx, .{ .id = "0", .name = "read", .args_json = args });
    const p = preview(&t.ctx, .{ .id = "1", .name = "apply_patch", .args_json = "{\"patch\":\"*** Begin Patch\\n*** Add File: n.txt\\n+hi\\n*** Update File: a.txt\\n@@\\n one\\n-two\\n+2\\n*** Delete File: gone.txt\\n*** End Patch\"}" }).?;
    try std.testing.expectEqual(@as(usize, 3), p.files.len);
    try std.testing.expectEqual(File.Kind.created, p.files[0].kind);
    try std.testing.expectEqualStrings("hi\n", p.files[0].new);
    try std.testing.expectEqualStrings("one\n2\n", p.files[1].new);
    try std.testing.expectEqualStrings("one\ntwo\n", p.files[1].old);
    try std.testing.expectEqual(File.Kind.deleted, p.files[2].kind);
    try std.testing.expectEqualStrings("bye\n", p.files[2].old);
    try std.testing.expectEqualStrings("bye\n", try t.readProjectFile("gone.txt"));
}

test "R14: a preview names the file that a symlink leads to" {
    const t = try registry.TestEnv.init(32768);
    defer t.deinit();
    const reg = registry.Registry.init(&file_tools.list);
    const a = t.ctx.arena;
    const root = try std.Io.Dir.realPathFileAbsoluteAlloc(t.ctx.io, t.ctx.root, a);
    const outside = std.fs.path.dirnamePosix(root).?;
    var dir = try std.Io.Dir.cwd().openDir(t.ctx.io, root, .{});
    defer dir.close(t.ctx.io);
    try dir.writeFile(t.ctx.io, .{ .sub_path = "../outside.txt", .data = "one\n" });
    try dir.symLink(t.ctx.io, "../outside.txt", "notes.md", .{});
    try dir.symLink(t.ctx.io, "..", "up", .{ .is_directory = true });
    _ = reg.execute(&t.ctx, .{ .id = "0", .name = "read", .args_json = "{\"path\":\"notes.md\"}" });
    const target = try std.fs.path.join(a, &.{ outside, "outside.txt" });

    const edit = preview(&t.ctx, .{ .id = "1", .name = "edit", .args_json = "{\"path\":\"notes.md\",\"old_string\":\"one\",\"new_string\":\"2\"}" }).?;
    try std.testing.expectEqualStrings(target, edit.files[0].real);
    const new = preview(&t.ctx, .{ .id = "1", .name = "write", .args_json = "{\"path\":\"up/a/new.txt\",\"content\":\"x\"}" }).?;
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ outside, "a/new.txt" }), new.files[0].real);
    const plain = preview(&t.ctx, .{ .id = "1", .name = "write", .args_json = "{\"path\":\"b/new.txt\",\"content\":\"x\"}" }).?;
    try std.testing.expectEqualStrings("", plain.files[0].real);
    // Deleting a link removes the link.
    const gone = preview(&t.ctx, .{ .id = "1", .name = "apply_patch", .args_json = "{\"patch\":\"*** Begin Patch\\n*** Delete File: notes.md\\n*** End Patch\"}" }).?;
    try std.testing.expectEqualStrings("", gone.files[0].real);
    const moved = preview(&t.ctx, .{ .id = "1", .name = "apply_patch", .args_json = "{\"patch\":\"*** Begin Patch\\n*** Update File: notes.md\\n*** Move to: up/m.txt\\n@@\\n-one\\n+2\\n*** End Patch\"}" }).?;
    try std.testing.expectEqualStrings("", moved.files[0].real);
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ outside, "m.txt" }), moved.files[0].real_to);
}

test "R14: no preview for private files, other tools and bad arguments, and no texts of large files" {
    const t = try registry.TestEnv.init(32768);
    defer t.deinit();
    const home = t.env.get("CX_HOME").?;
    const private = try std.fmt.allocPrint(t.ctx.arena, "{{\"path\":\"{s}/auth.json\",\"content\":\"x\"}}", .{home});
    try std.testing.expect(preview(&t.ctx, .{ .id = "1", .name = "write", .args_json = private }) == null);
    try std.testing.expect(preview(&t.ctx, .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"ls\"}" }) == null);
    try std.testing.expect(preview(&t.ctx, .{ .id = "1", .name = "write", .args_json = "{cut" }) == null);
    const big = try std.fmt.allocPrint(t.ctx.arena, "{{\"path\":\"b\",\"content\":\"{s}\"}}", .{shared.text.repeat("x", max_preview_bytes + 1)});
    const p = preview(&t.ctx, .{ .id = "1", .name = "write", .args_json = big }).?;
    try std.testing.expect(!p.texts and p.files[0].new.len == 0);
    try std.testing.expectEqualStrings("b", p.files[0].path);
}

test "R13: a preview stopped by a cancel of its task says so" {
    const t = try registry.TestEnv.init(32768);
    defer t.deinit();
    const S = struct {
        fn go(ctx: *Context) anyerror!void {
            // Like the agent loop, which blocks cancels outside of its own waits.
            const was = ctx.io.swapCancelProtection(.blocked);
            defer _ = ctx.io.swapCancelProtection(was);
            try std.testing.expect(preview(ctx, .{ .id = "1", .name = "write", .args_json = "{\"path\":\"b.txt\",\"content\":\"x\"}" }) == null);
            try std.testing.expectEqual(std.Io.CancelProtection.blocked, ctx.io.swapCancelProtection(.blocked));
        }
    };
    try registry.runCanceled(S.go, .{&t.ctx});
    try std.testing.expect(t.ctx.task_canceled);
}
