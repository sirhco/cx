//! What a `write`, `edit` or `apply_patch` call would change, worked out before the user is
//! asked to allow it. Uses the tools' own planning code (`planWrite`, `planEdit`,
//! `patch.plan`), so it passes the same path, state and read checks, and writes nothing.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const tool = @import("tool.zig");
const file_tools = @import("file_tools.zig");
const patch = @import("patch.zig");
const registry = @import("registry.zig");
const regular_file = @import("regular_file.zig");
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
    /// A moved file overwrites the file that is at `to` now, whose text is not shown here.
    replaces: bool = false,
    /// `path` is a symlink, and the delete or move removes only that: the file it leads to, in
    /// `real`, stays. `old` is empty for a delete; for a move it is the text of that file.
    link_only: bool = false,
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
    return build(ctx, call) catch |e| {
        if (e == error.Canceled) ctx.task_canceled = true;
        return null;
    };
}

fn build(ctx: *Context, call: chat.ToolCall) !?Preview {
    const run = for ([_]struct { []const u8, *const fn (*Context, std.json.Value, *Texts) anyerror!?[]File }{
        .{ "write", ofWrite }, .{ "edit", ofEdit }, .{ "apply_patch", ofPatch },
    }) |t| {
        if (std.mem.eql(u8, call.name, t[0])) break t[1];
    } else return null;
    if (call.args_json.len > registry.max_args_bytes) return null;
    const args = try std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, call.args_json, .{});
    const was = ctx.io.swapCancelProtection(.unblocked);
    defer _ = ctx.io.swapCancelProtection(was);
    var texts: Texts = .{};
    const files = try run(ctx, args, &texts) orelse return null;
    if (texts.large) for (files) |*f| {
        f.old = "";
        f.new = "";
    };
    return .{ .files = files, .texts = !texts.large };
}

/// Counts the texts of one call against the limits, so that none is loaded past them.
const Texts = struct {
    total: usize = 0,
    /// Over a limit: the preview has no texts.
    large: bool = false,

    fn count(self: *Texts, len: u64) void {
        if (len > max_preview_bytes or len > max_total_bytes - self.total) {
            self.large = true;
        } else self.total += @intCast(len);
    }

    /// The content of the file at `abs`; empty once over a limit.
    fn load(self: *Texts, ctx: *Context, abs: []const u8) ![]const u8 {
        if (self.large) return "";
        const file = try regular_file.open(ctx.io, abs, .{});
        defer file.close(ctx.io);
        const size = (try file.stat(ctx.io)).size;
        self.count(size);
        if (self.large) return "";
        // One allocation of the right size: a growing one would leave its old buffers in the arena.
        const buf = try ctx.arena.alloc(u8, @intCast(size + 1));
        const n = try file.readPositionalAll(ctx.io, buf, 0);
        if (n == buf.len) self.large = true; // it grew meanwhile
        return buf[0..n];
    }
};

fn ofWrite(ctx: *Context, args: std.json.Value, texts: *Texts) anyerror!?[]File {
    const p = switch (try file_tools.planWrite(ctx, args)) {
        .failed => return null,
        .ok => |p| p,
    };
    texts.count(p.content.len);
    const old = if (p.exists) try texts.load(ctx, p.abs) else "";
    return try one(ctx, .{ .kind = if (p.exists) .changed else .created, .path = p.path, .real = try redirected(ctx, p.abs, true), .old = old, .new = p.content });
}

fn ofEdit(ctx: *Context, args: std.json.Value, texts: *Texts) anyerror!?[]File {
    const p = switch (try file_tools.planEdit(ctx, args)) {
        .failed => return null,
        .ok => |p| p,
    };
    defer ctx.gpa.free(p.applied.text);
    texts.count(p.old.len);
    texts.count(p.applied.text.len);
    const new = if (texts.large) "" else try ctx.arena.dupe(u8, p.applied.text);
    return try one(ctx, .{ .kind = .changed, .path = p.path, .real = try redirected(ctx, p.abs, true), .old = p.old, .new = new });
}

fn ofPatch(ctx: *Context, args: std.json.Value, texts: *Texts) anyerror!?[]File {
    const steps = switch (try patch.plan(ctx, args)) {
        .failed => return null,
        .ok => |s| s,
    };
    defer patch.freeSteps(ctx, steps);
    const files = try ctx.arena.alloc(File, steps.len);
    // What the plan holds comes first, so that nothing is loaded or copied in vain.
    for (steps, files) |s, *f| {
        f.* = try ofStep(ctx, s);
        texts.count(f.old.len);
        texts.count(f.new.len);
    }
    for (steps, files) |s, *f| {
        if (s.op == .add and s.replaces) f.old = try texts.load(ctx, s.abs);
        // The plan's own copy is freed above.
        if (s.owned) f.new = if (texts.large) "" else try ctx.arena.dupe(u8, s.content);
    }
    return files;
}

/// Without the old text of an added file that replaces one. `new` may belong to the step.
fn ofStep(ctx: *Context, s: patch.Step) !File {
    switch (s.op) {
        .add => |x| return .{ .kind = if (s.replaces) .changed else .created, .path = x.path, .real = try redirected(ctx, s.abs, true), .old = "", .new = s.content },
        .delete => |path| {
            const link = try isLink(ctx, s.abs);
            return .{ .kind = .deleted, .path = path, .real = try redirected(ctx, s.abs, link), .link_only = link, .old = if (link) "" else s.old, .new = "" };
        },
        .update => |x| {
            const dest = x.move_to orelse return .{ .kind = .changed, .path = x.path, .real = try redirected(ctx, s.abs, true), .old = s.old, .new = s.content };
            const link = try isLink(ctx, s.abs);
            return .{ .kind = .moved, .path = x.path, .to = dest, .real = try redirected(ctx, s.abs, link), .real_to = try redirected(ctx, s.abs_dest, true), .link_only = link, .replaces = s.replaces, .old = s.old, .new = s.content };
        },
    }
}

/// A file that goes away is removed itself, not what it links to.
fn isLink(ctx: *Context, abs: []const u8) !bool {
    return (try std.Io.Dir.cwd().statFile(ctx.io, abs, .{ .follow_symlinks = false })).kind == .sym_link;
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

// ---------------------------------------------------------------- tests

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
    // Deleting a link removes the link, and no text.
    const gone = preview(&t.ctx, .{ .id = "1", .name = "apply_patch", .args_json = "{\"patch\":\"*** Begin Patch\\n*** Delete File: notes.md\\n*** End Patch\"}" }).?;
    try std.testing.expectEqual(File.Kind.deleted, gone.files[0].kind);
    try std.testing.expect(gone.files[0].link_only);
    try std.testing.expectEqualStrings(target, gone.files[0].real);
    try std.testing.expectEqualStrings("", gone.files[0].old);
    const moved = preview(&t.ctx, .{ .id = "1", .name = "apply_patch", .args_json = "{\"patch\":\"*** Begin Patch\\n*** Update File: notes.md\\n*** Move to: up/m.txt\\n@@\\n-one\\n+2\\n*** End Patch\"}" }).?;
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ outside, "m.txt" }), moved.files[0].real_to);
    // Moving a link removes the link too; the text is the linked file's.
    try std.testing.expect(moved.files[0].link_only);
    try std.testing.expectEqualStrings(target, moved.files[0].real);
    try std.testing.expectEqualStrings("one\n", moved.files[0].old);
    try std.testing.expectEqualStrings("2\n", moved.files[0].new);
    // And this is what the tool does.
    const move: chat.ToolCall = .{ .id = "1", .name = "apply_patch", .args_json = "{\"patch\":\"*** Begin Patch\\n*** Update File: notes.md\\n*** Move to: m.txt\\n@@\\n-one\\n+2\\n*** End Patch\"}" };
    try std.testing.expectEqual(chat.ToolStatus.ok, reg.execute(&t.ctx, move).status);
    try std.testing.expectError(error.FileNotFound, dir.statFile(t.ctx.io, "notes.md", .{ .follow_symlinks = false }));
    try std.testing.expectEqualStrings("one\n", try dir.readFileAlloc(t.ctx.io, "../outside.txt", a, .limited(64)));
    try std.testing.expectEqualStrings("2\n", try dir.readFileAlloc(t.ctx.io, "m.txt", a, .limited(64)));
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

test "R14: a preview of a move says when it overwrites a file" {
    const t = try registry.TestEnv.init(32768);
    defer t.deinit();
    const reg = registry.Registry.init(&file_tools.list);
    try t.writeProjectFile("a.txt", "one\n");
    try t.writeProjectFile("b.txt", "PRECIOUS\n");
    for ([_][]const u8{ "{\"path\":\"a.txt\"}", "{\"path\":\"b.txt\"}" }) |args| _ = reg.execute(&t.ctx, .{ .id = "0", .name = "read", .args_json = args });
    for ([_]struct { []const u8, bool }{ .{ "b.txt", true }, .{ "c.txt", false } }) |c| {
        const args = try std.fmt.allocPrint(t.ctx.arena, "{{\"patch\":\"*** Begin Patch\\n*** Update File: a.txt\\n*** Move to: {s}\\n@@\\n-one\\n+2\\n*** End Patch\"}}", .{c[0]});
        const p = preview(&t.ctx, .{ .id = "1", .name = "apply_patch", .args_json = args }).?;
        try std.testing.expectEqual(File.Kind.moved, p.files[0].kind);
        try std.testing.expectEqualStrings(c[0], p.files[0].to);
        try std.testing.expectEqual(c[1], p.files[0].replaces);
        try std.testing.expect(!p.files[0].link_only);
    }
}

test "R14: no preview of a call that the tool refuses for a dangling symlink or its size" {
    const t = try registry.TestEnv.init(32768);
    defer t.deinit();
    const io = t.ctx.io;
    const reg = registry.Registry.init(&file_tools.list);
    try t.tmp.dir.symLink(io, "../nowhere.txt", "repo/d.md", .{});
    try t.tmp.dir.symLink(io, "../nowhere", "repo/dir", .{ .is_directory = true });
    for ([_]chat.ToolCall{
        .{ .id = "1", .name = "write", .args_json = "{\"path\":\"d.md\",\"content\":\"x\"}" },
        .{ .id = "1", .name = "write", .args_json = "{\"path\":\"dir/sub/f.md\",\"content\":\"x\"}" },
        .{ .id = "1", .name = "apply_patch", .args_json = "{\"patch\":\"*** Begin Patch\\n*** Add File: dir/sub/f.md\\n+x\\n*** End Patch\"}" },
    }) |call| {
        try std.testing.expect(preview(&t.ctx, call) == null);
        const res = reg.execute(&t.ctx, call);
        try std.testing.expectEqual(chat.ToolStatus.failed, res.status);
        try std.testing.expect(std.mem.indexOf(u8, res.content, "symlink to a missing") != null);
    }
    const body = try t.ctx.arena.alloc(u8, registry.max_args_bytes);
    @memset(body, 'x');
    const large: chat.ToolCall = .{ .id = "1", .name = "write", .args_json = try std.fmt.allocPrint(t.ctx.arena, "{{\"path\":\"b\",\"content\":\"{s}\"}}", .{body}) };
    try std.testing.expect(preview(&t.ctx, large) == null);
    try std.testing.expectEqual(chat.ToolStatus.failed, reg.execute(&t.ctx, large).status);
}

test "R14: a preview of large files names them all and loads little" {
    const Case = struct { files: usize, size: usize, texts: bool, most: usize };
    for ([_]Case{
        .{ .files = 6, .size = 3 * max_preview_bytes, .texts = false, .most = 1 << 20 },
        // Each is small enough; together they are not.
        .{ .files = 20, .size = max_preview_bytes - 8, .texts = false, .most = 2 * max_total_bytes },
        .{ .files = 1, .size = max_preview_bytes, .texts = true, .most = 4 * max_preview_bytes },
    }) |c| {
        const t = try registry.TestEnv.init(32768);
        defer t.deinit();
        const body = try t.ctx.arena.alloc(u8, c.size);
        @memset(body, 'x');
        var patch_text: std.Io.Writer.Allocating = .init(t.ctx.arena);
        try patch_text.writer.writeAll("{\"patch\":\"*** Begin Patch\\n");
        for (0..c.files) |i| {
            const name = try std.fmt.allocPrint(t.ctx.arena, "f{d}.txt", .{i});
            try t.writeProjectFile(name, body);
            try t.ctx.reads.record(t.ctx.io, try file_tools.resolve(&t.ctx, name), body);
            try patch_text.writer.print("*** Add File: {s}\\n+new\\n", .{name});
        }
        try patch_text.writer.writeAll("*** End Patch\"}");
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        var ctx = t.ctx;
        ctx.arena = arena.allocator();
        const p = preview(&ctx, .{ .id = "1", .name = "apply_patch", .args_json = patch_text.written() }).?;
        try std.testing.expectEqual(c.texts, p.texts);
        try std.testing.expectEqual(c.files, p.files.len);
        for (p.files) |f| {
            try std.testing.expectEqual(File.Kind.changed, f.kind);
            try std.testing.expectEqual(if (c.texts) c.size else 0, f.old.len);
        }
        try std.testing.expect(arena.queryCapacity() <= c.most);
    }
}

test "the file tools and their previews refuse a named pipe, at once, and leave it there" {
    const t = try registry.TestEnv.init(32768);
    defer t.deinit();
    const io = std.testing.io;
    const reg = registry.Registry.init(&(file_tools.list ++ @import("search_tools.zig").list));
    try t.makeProjectPipe("ff");
    try t.tmp.dir.symLink(io, "ff", "repo/link", .{});
    try t.writeProjectFile("a.txt", "needle\n");
    try t.tmp.dir.symLink(io, "a.txt", "repo/to_a", .{});
    const patches = "{{\"patch\":\"*** Begin Patch\\n{s}\\n*** End Patch\"}}";
    const calls = [_]struct { name: []const u8, args: []const u8 }{
        .{ .name = "read", .args = "{\"path\":\"ff\"}" },
        .{ .name = "read", .args = "{\"path\":\"link\"}" },
        .{ .name = "grep", .args = "{\"pattern\":\"x\",\"path\":\"ff\"}" },
        .{ .name = "grep", .args = "{\"pattern\":\"x\",\"path\":\"link\"}" },
        .{ .name = "write", .args = "{\"path\":\"ff\",\"content\":\"x\"}" },
        .{ .name = "write", .args = "{\"path\":\"link\",\"content\":\"x\"}" },
        .{ .name = "edit", .args = "{\"path\":\"ff\",\"old_string\":\"a\",\"new_string\":\"b\"}" },
        .{ .name = "apply_patch", .args = std.fmt.comptimePrint(patches, .{"*** Delete File: ff"}) },
        .{ .name = "apply_patch", .args = std.fmt.comptimePrint(patches, .{"*** Update File: ff\\n@@\\n-a\\n+b"}) },
        .{ .name = "apply_patch", .args = std.fmt.comptimePrint(patches, .{"*** Add File: ff\\n+x"}) },
        .{ .name = "apply_patch", .args = std.fmt.comptimePrint(patches, .{"*** Update File: a.txt\\n*** Move to: ff\\n@@\\n-needle\\n+b"}) },
    };
    _ = reg.execute(&t.ctx, .{ .id = "0", .name = "read", .args_json = "{\"path\":\"a.txt\"}" });
    // Also when the model read a file there before.
    for ([_]bool{ false, true }) |was_read| {
        if (was_read) for ([_][]const u8{ "ff", "link" }) |name| try t.reads.record(io, try std.fs.path.join(t.ctx.arena, &.{ t.root, name }), "a\n");
        for (calls) |c| {
            const call: chat.ToolCall = .{ .id = "1", .name = c.name, .args_json = c.args };
            try std.testing.expectEqual(null, preview(&t.ctx, call));
            const r = reg.execute(&t.ctx, call);
            try std.testing.expectEqual(chat.ToolStatus.failed, r.status);
            try std.testing.expectEqualStrings(if (std.mem.indexOf(u8, c.args, "link") != null) "link is not a regular file" else "ff is not a regular file", r.content);
        }
    }
    const abs = try std.fs.path.join(t.ctx.arena, &.{ t.root, "ff" });
    try std.testing.expectError(error.NotRegularFile, file_tools.writeFileAtomic(io, t.ctx.arena, abs, "x"));
    try std.testing.expectEqual(std.Io.File.Kind.named_pipe, (try std.Io.Dir.cwd().statFile(io, abs, .{})).kind);

    // Walks pass it by, also as a list of ignored files; a symlink to a regular file is read.
    try t.makeProjectPipe(".gitignore");
    const found = reg.execute(&t.ctx, .{ .id = "2", .name = "grep", .args_json = "{\"pattern\":\"needle\"}" });
    try std.testing.expectEqualStrings("a.txt:1:needle\n", found.content);
    const linked = reg.execute(&t.ctx, .{ .id = "3", .name = "read", .args_json = "{\"path\":\"to_a\"}" });
    try std.testing.expectEqualStrings("     1\tneedle\n", linked.content);
}
