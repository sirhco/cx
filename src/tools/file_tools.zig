//! File tools: `read` (numbered lines), `write` (whole file), `edit` (replace text, with
//! fuzzy fallbacks from `edit_apply`), and `apply_patch` (in `patch.zig`). The writers
//! refuse to touch an existing file the model has not read, or that changed on disk since
//! it was read (`ReadTracker`).
//! Paths and arguments are model-supplied and untrusted.
const std = @import("std");
const tool = @import("tool.zig");
const edit_apply = @import("edit_apply.zig");
const read_tracker = @import("read_tracker.zig");
const patch = @import("patch.zig");
const diagnose = @import("diagnose.zig");
const regular_file = @import("../shared/shared.zig").regular_file;
const state_guard = @import("state_guard.zig");
const summary = @import("summary.zig");

const Context = tool.Context;
const Output = tool.Output;
const Tool = tool.Tool;

/// `read` limit: files of this size or larger are refused.
pub const max_file_bytes = read_tracker.max_file_bytes;
/// Bytes scanned for a NUL to decide a file is binary.
pub const binary_probe_bytes = 8 << 10;
/// Default and largest `read` line count.
pub const default_read_lines = 2000;

pub const list = [_]Tool{ read, write, edit, patch.apply_patch };

/// The absolute, normalized form of the model-supplied `path` (`.` and `..` resolved
/// lexically; symlinks are not followed). A relative path is joined to `ctx.root`. Paths
/// outside the root need a decision (`targets.zig`); cx's private state is never allowed (`state_guard`): it
/// gives `error.PathDenied` even through symlinks. Empty paths, paths with a NUL byte,
/// and paths longer than the OS limit are invalid arguments. The result lives in `ctx.arena`.
pub fn resolve(ctx: *Context, path: []const u8) ![]const u8 {
    if (path.len == 0) return tool.invalid(ctx, "invalid arguments: path is empty", .{});
    if (std.mem.indexOfScalar(u8, path, 0) != null) return tool.invalid(ctx, "invalid arguments: path contains a NUL byte", .{});
    if (path.len > std.Io.Dir.max_path_bytes)
        return tool.invalid(ctx, "invalid arguments: path is longer than {d} bytes", .{std.Io.Dir.max_path_bytes});
    const out = if (std.fs.path.isAbsolutePosix(path))
        try std.fs.path.resolvePosix(ctx.arena, &.{path})
    else
        try std.fs.path.resolvePosix(ctx.arena, &.{ ctx.root, path });
    if (out.len > std.Io.Dir.max_path_bytes)
        return tool.invalid(ctx, "invalid arguments: path is longer than {d} bytes", .{std.Io.Dir.max_path_bytes});
    var guard = try state_guard.Guard.init(ctx.arena, ctx.io, ctx.env, ctx.mounts);
    if (guard.covers(out) catch |e| return refusePrivate(ctx, &guard, path, e)) return refusePrivate(ctx, &guard, path, error.PrivateState);
    return out;
}

/// The refusal for an error of `guard`; other errors as they are.
pub fn refusePrivate(ctx: *Context, guard: *const state_guard.Guard, path: []const u8, e: anyerror) anyerror {
    const shown = tool.sanitized(ctx.arena, path, 512);
    return switch (e) {
        error.PrivateState => tool.denied(ctx, "denied: {s} is " ++ state_guard.explained ++ "; tools cannot read or change it", .{shown}),
        error.Undecided => tool.denied(ctx, "denied: cannot tell whether {s} is " ++ state_guard.explained ++ "; use the plain path of the file", .{shown}),
        error.OwnFolder => tool.denied(ctx, "denied: cx cannot check its own folder ({t})", .{guard.reason}),
        else => e,
    };
}

/// Opens the regular file at `abs`, which `resolve` gave for `path`, and checks that what was
/// opened is not private.
pub fn open(ctx: *Context, abs: []const u8, path: []const u8) !std.Io.File {
    const file = try regular_file.open(ctx.io, abs, .{});
    errdefer file.close(ctx.io);
    var guard = try state_guard.Guard.init(ctx.arena, ctx.io, ctx.env, ctx.mounts);
    guard.checkOpened(file) catch |e| return refusePrivate(ctx, &guard, path, e);
    try checkDecided(ctx, abs, path, .real, file);
    return file;
}

/// Fails when a path that was decided about leads somewhere else by now. `opened`: the file.
pub fn checkDecided(ctx: *Context, abs: []const u8, path: []const u8, comptime as: enum { real, place }, opened: std.Io.File) !void {
    if (ctx.decided.len == 0) return;
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    return sameAsDecided(ctx, abs, path, @tagName(as), buf[0..try opened.realPath(ctx.io, &buf)]);
}

fn sameAsDecided(ctx: *Context, abs: []const u8, path: []const u8, comptime as: []const u8, now: []const u8) !void {
    for (ctx.decided) |d| if (std.mem.eql(u8, d.abs, abs)) {
        if (@field(d, as)) |then| if (std.mem.eql(u8, then, now)) return;
        return tool.denied(ctx, "denied: {s} leads to another file than when this call was allowed; try again", .{tool.sanitized(ctx.arena, path, 512)});
    };
    return tool.denied(ctx, "denied: {s} is not what this call was allowed for", .{tool.sanitized(ctx.arena, path, 512)});
}

/// Like `regular_file.readAlloc`, with the check of `open`.
pub fn readAlloc(ctx: *Context, abs: []const u8, path: []const u8) ![]u8 {
    const file = try open(ctx, abs, path);
    defer file.close(ctx.io);
    return regular_file.readOpenAlloc(ctx.io, file, ctx.arena, max_file_bytes);
}

/// LA R2: the text that a `write` or an `apply_patch` Add replaces, for the card's counts, in
/// `ctx.arena`; null when it cannot be read or is larger than `limit` bytes (then the summary is
/// `changed`). Only a cancel fails: the call's own checks come after.
pub fn replacedText(ctx: *Context, abs: []const u8, path: []const u8, limit: usize) error{Canceled}!?[]const u8 {
    // A refusal here is not the call's: its message must not stand for a later one.
    const kept = ctx.arg_error;
    defer ctx.arg_error = kept;
    const file = open(ctx, abs, path) catch |e| {
        if (e == error.Canceled) return error.Canceled;
        return null;
    };
    defer file.close(ctx.io);
    return regular_file.readOpenAlloc(ctx.io, file, ctx.arena, limit) catch |e| {
        if (e == error.Canceled) return error.Canceled;
        return null;
    };
}

pub fn failed(ctx: *Context, comptime fmt: []const u8, args: anytype) !Output {
    return .{ .text = try std.fmt.allocPrint(ctx.arena, fmt, args), .status = .failed };
}

/// For a named pipe, a device and the like, which could block for good.
pub fn notRegular(ctx: *Context, path: []const u8) !Output {
    return failed(ctx, "{s} is not a regular file", .{path});
}

/// Replaces the file at `abs_path` with `data` atomically: a temp file created exclusively
/// (random name) in the same directory, synced, then renamed over the target. Missing
/// parent directories are created. An existing file keeps its permission mode. A symlink
/// is written through to its resolved target and stays a symlink; a dangling one gives
/// `error.DanglingSymlink`. What is there and is no regular file stays as it is. The folder is
/// opened and checked once more, and all that follows happens in it, whatever its path is then.
pub fn writeFileAtomic(ctx: *Context, abs_path: []const u8, data: []const u8) !void {
    const io = ctx.io;
    const arena = ctx.arena;
    const cwd = std.Io.Dir.cwd();
    var target = abs_path;
    if (cwd.statFile(io, abs_path, .{ .follow_symlinks = false })) |st| {
        if (st.kind == .sym_link) target = std.Io.Dir.realPathFileAbsoluteAlloc(io, abs_path, arena) catch |e| switch (e) {
            error.FileNotFound => return error.DanglingSymlink,
            else => return e,
        } else if (st.kind == .file) {
            // `READ.ME` may be `Read.me`: it keeps its name, the one that was decided about.
            target = try state_guard.realPath(arena, io, abs_path) orelse abs_path;
        }
    } else |e| switch (e) {
        error.FileNotFound => {},
        else => return e,
    }
    var keep_mode: ?std.Io.File.Permissions = null;
    if (cwd.statFile(io, target, .{})) |st| {
        if (st.kind == .directory) return error.IsDir;
        if (st.kind != .file) return error.NotRegularFile;
        keep_mode = st.permissions;
    } else |e| switch (e) {
        error.FileNotFound => {},
        else => return e,
    }
    const dir_path = std.fs.path.dirnamePosix(target) orelse "/";
    if (keep_mode == null) make: {
        // `createDirPath` fails on a path that ends in a symlink to a folder.
        if (cwd.statFile(io, dir_path, .{})) |st| {
            if (st.kind == .directory) break :make;
        } else |e| if (e == error.Canceled) return e;
        try cwd.createDirPath(io, dir_path);
    }

    const base = std.fs.path.basenamePosix(target);
    const dir = try openTarget(ctx, dir_path, base, abs_path, "real");
    defer dir.close(io);
    var rnd: [8]u8 = undefined;
    io.random(&rnd);
    // Bounded so the temp name stays under the 255-byte name limit.
    const tmp = try std.fmt.allocPrint(arena, ".{s}.{s}.cx-tmp", .{ base[0..@min(base.len, 200)], &std.fmt.bytesToHex(rnd, .lower) });
    {
        // Exclusive: a stale or planted file at the temp name is never reused.
        var f = try dir.createFile(io, tmp, .{ .exclusive = true, .permissions = keep_mode orelse .default_file });
        defer f.close(io);
        errdefer deleteTemp(io, dir, tmp);
        // The create mode is filtered by the umask; set the original mode exactly.
        if (keep_mode) |m| try f.setPermissions(io, m);
        try f.writeStreamingAll(io, data);
        try f.sync(io);
    }
    dir.rename(tmp, dir, base, io) catch |e| {
        deleteTemp(io, dir, tmp);
        return e;
    };
}

/// Opens the folder `dir_path` to write or delete `base` in it, unless that is private.
fn openTarget(ctx: *Context, dir_path: []const u8, base: []const u8, path: []const u8, comptime as: []const u8) !std.Io.Dir {
    const dir = try state_guard.openFolder(dir_path);
    errdefer dir.close(ctx.io);
    var guard = try state_guard.Guard.init(ctx.arena, ctx.io, ctx.env, ctx.mounts);
    guard.checkTarget(dir, base) catch |e| return refusePrivate(ctx, &guard, path, e);
    if (ctx.decided.len > 0) {
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const now = buf[0..try dir.realPath(ctx.io, &buf)];
        try sameAsDecided(ctx, path, path, as, try std.fs.path.join(ctx.arena, &.{ now, base }));
    }
    return dir;
}

/// Deletes the file or symlink at `abs_path`, with the check of `writeFileAtomic`.
pub fn deleteFile(ctx: *Context, abs_path: []const u8) !void {
    const base = std.fs.path.basenamePosix(abs_path);
    const dir = try openTarget(ctx, std.fs.path.dirnamePosix(abs_path) orelse "/", base, abs_path, "place");
    defer dir.close(ctx.io);
    return dir.deleteFile(ctx.io, base);
}

/// Removes a temp file after a failure. Does not take up a cancel that comes in meanwhile.
fn deleteTemp(io: std.Io, dir: std.Io.Dir, tmp: []const u8) void {
    const was = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(was);
    dir.deleteFile(io, tmp) catch {};
}

// ---------------------------------------------------------------- read

const read_schema =
    \\{"type":"object","properties":{"path":{"type":"string","description":"File path, absolute or relative to the project root"},"offset":{"type":"integer","minimum":1,"description":"First line to show (1-based, default 1)"},"limit":{"type":"integer","minimum":1,"description":"Most lines to show (default 2000)"}},"required":["path"]}
;

pub const read: Tool = .{
    .name = "read",
    .description = "Read a text file. Lines come back numbered like `cat -n`; use offset/limit to page through long files. Read a file before you write or edit it.",
    .schema_json = read_schema,
    .effect = .read,
    .run = runRead,
};

const ReadArgs = struct { path: []const u8, offset: ?i64 = null, limit: ?i64 = null };

fn runRead(ctx: *Context, args: std.json.Value) anyerror!Output {
    const a = try tool.decodeArgs(ReadArgs, ctx, args);
    const offset = a.offset orelse 1;
    const limit = a.limit orelse default_read_lines;
    if (offset < 1) return tool.invalid(ctx, "invalid arguments: offset must be at least 1", .{});
    if (limit < 1) return tool.invalid(ctx, "invalid arguments: limit must be at least 1", .{});
    const abs = try resolve(ctx, a.path);
    const bytes = readAlloc(ctx, abs, a.path) catch |e| switch (e) {
        error.StreamTooLong => return failed(ctx, "file too large (>10 MiB); use grep or read with offset/limit on a smaller file", .{}),
        error.FileNotFound => return failed(ctx, "file not found: {s}", .{a.path}),
        error.IsDir => return failed(ctx, "{s} is a directory, not a file", .{a.path}),
        error.NotRegularFile => return notRegular(ctx, a.path),
        else => return e,
    };
    try ctx.reads.record(ctx.io, abs, bytes);

    if (std.mem.indexOfScalar(u8, bytes[0..@min(bytes.len, binary_probe_bytes)], 0) != null)
        return .{ .text = try std.fmt.allocPrint(ctx.arena, "binary file ({d} bytes)", .{bytes.len}), .shown = .{ .summary = "binary" } };
    if (bytes.len == 0) return .{ .text = "(empty file)", .shown = .{ .summary = "empty" } };

    const total = std.mem.countScalar(u8, bytes, '\n') + @intFromBool(bytes[bytes.len - 1] != '\n');
    const first: usize = @intCast(offset);
    if (first > total) return failed(ctx, "offset {d} is past the end of {s} ({d} lines)", .{ first, a.path, total });
    const last = @min(total, first - 1 + @as(usize, @intCast(@min(limit, std.math.maxInt(u32)))));

    var out: std.Io.Writer.Allocating = .init(ctx.arena);
    var it = std.mem.splitScalar(u8, bytes, '\n');
    var n: usize = 0;
    while (it.next()) |line| {
        n += 1;
        if (n < first) continue;
        if (n > last) break;
        try out.writer.print("{d:>6}\t{s}\n", .{ n, line });
    }
    if (first > 1 or last < total) try out.writer.print("[lines {d}-{d} of {d}]", .{ first, last, total });
    // LA R2: the lines it returns.
    return .{ .text = out.written(), .shown = .{ .summary = summary.lines(ctx.arena, last - first + 1) catch "" } };
}

// ---------------------------------------------------------------- write

const write_schema =
    \\{"type":"object","properties":{"path":{"type":"string","description":"File path, absolute or relative to the project root"},"content":{"type":"string","description":"The complete new file content"}},"required":["path","content"]}
;

pub const write: Tool = .{
    .name = "write",
    .description = "Create a file or replace its whole content. Parent directories are created. An existing file must be read first; prefer edit for small changes.",
    .schema_json = write_schema,
    .effect = .write,
    .run = runWrite,
};

const WriteArgs = struct { path: []const u8, content: []const u8 };

/// Fails with the standard refusal if `abs` exists and is unread or stale.
pub fn refusal(ctx: *Context, verb: []const u8, path: []const u8, err: anyerror) !Output {
    return switch (err) {
        error.NotRead => failed(ctx, "refusing to {s} {s}: read it first", .{ verb, path }),
        error.NotRegularFile => notRegular(ctx, path),
        error.ChangedSinceRead => failed(ctx, "refusing to {s} {s}: it changed on disk since you read it; read it again", .{ verb, path }),
        else => err,
    };
}

/// For a new file at `abs`: the refusal if it, or a folder above it, is a symlink that leads
/// nowhere, so that writing would fail. Null when the file can be created.
pub fn missingLink(ctx: *Context, abs: []const u8, path: []const u8) !?Output {
    const cwd = std.Io.Dir.cwd();
    var part = abs;
    const st = while (true) {
        break cwd.statFile(ctx.io, part, .{ .follow_symlinks = false }) catch |e| switch (e) {
            error.FileNotFound => {
                part = std.fs.path.dirnamePosix(part) orelse return null;
                continue;
            },
            else => return e,
        };
    };
    if (st.kind != .sym_link) return null;
    if (cwd.statFile(ctx.io, part, .{})) |_| return null else |e| if (e != error.FileNotFound) return e;
    if (part.len == abs.len) return try failed(ctx, "refusing to write {s}: it is a symlink to a missing file", .{path});
    return try failed(ctx, "refusing to write {s}: a folder in its path is a symlink to a missing folder", .{path});
}

pub const WritePlan = union(enum) {
    failed: Output,
    ok: struct { path: []const u8, abs: []const u8, content: []const u8, exists: bool },
};

/// Every check of a `write`, without writing. Also used by `preview`.
pub fn planWrite(ctx: *Context, args: std.json.Value) !WritePlan {
    const a = try tool.decodeArgs(WriteArgs, ctx, args);
    if (a.content.len >= max_file_bytes)
        return tool.invalid(ctx, "invalid arguments: content must be under {d} bytes", .{max_file_bytes});
    const abs = try resolve(ctx, a.path);
    const exists = if (std.Io.Dir.cwd().statFile(ctx.io, abs, .{})) |st| exists: {
        if (st.kind == .directory) return .{ .failed = try failed(ctx, "{s} is a directory, not a file", .{a.path}) };
        if (st.kind != .file) return .{ .failed = try notRegular(ctx, a.path) };
        ctx.reads.check(ctx.io, abs) catch |e| return .{ .failed = try refusal(ctx, "write", a.path, e) };
        break :exists true;
    } else |e| switch (e) {
        error.FileNotFound => if (try missingLink(ctx, abs, a.path)) |o| return .{ .failed = o } else false,
        else => return e,
    };
    return .{ .ok = .{ .path = a.path, .abs = abs, .content = a.content, .exists = exists } };
}

fn runWrite(ctx: *Context, args: std.json.Value) anyerror!Output {
    const a = switch (try planWrite(ctx, args)) {
        .failed => |o| return o,
        .ok => |p| p,
    };
    // LA R2: what it replaces, read before the write.
    const old: ?[]const u8 = if (a.exists) try replacedText(ctx, a.abs, a.path, max_file_bytes) else "";
    writeFileAtomic(ctx, a.abs, a.content) catch |e| switch (e) {
        error.DanglingSymlink => return failed(ctx, "refusing to write {s}: it is a symlink to a missing file", .{a.path}),
        error.NotRegularFile => return notRegular(ctx, a.path),
        else => return e,
    };
    try ctx.reads.record(ctx.io, a.abs, a.content);
    const text = try std.fmt.allocPrint(ctx.arena, "wrote {d} bytes to {s}", .{ a.content.len, a.path });
    var out = diagnose.append(ctx, text, &.{.{ .abs = a.abs, .text = a.content }}, &.{}, false);
    out.shown = summary.ofChange(ctx, &.{.{ .abs = a.abs, .old = old, .new = a.content }}, if (a.exists) .edit else .created);
    return out;
}

// ---------------------------------------------------------------- edit

const edit_schema =
    \\{"type":"object","properties":{"path":{"type":"string","description":"File path, absolute or relative to the project root"},"old_string":{"type":"string","description":"Text to replace; must match one place in the file"},"new_string":{"type":"string","description":"Replacement text"},"replace_all":{"type":"boolean","description":"Replace every exact occurrence of old_string (default false)"}},"required":["path","old_string","new_string"]}
;

pub const edit: Tool = .{
    .name = "edit",
    .description = "Replace old_string with new_string in a file you have read. old_string must match exactly one place; include surrounding lines to make it unique. Small whitespace or indentation differences are tolerated when the match is still unique.",
    .schema_json = edit_schema,
    .effect = .write,
    .run = runEdit,
};

const EditArgs = struct { path: []const u8, old_string: []const u8, new_string: []const u8, replace_all: bool = false };

pub const EditPlan = union(enum) {
    failed: Output,
    /// `applied.text` belongs to `ctx.gpa`.
    ok: struct { path: []const u8, abs: []const u8, old: []const u8, applied: edit_apply.Applied },
};

/// Every check of an `edit` and its result, without writing. Also used by `preview`.
pub fn planEdit(ctx: *Context, args: std.json.Value) !EditPlan {
    const a = try tool.decodeArgs(EditArgs, ctx, args);
    if (a.old_string.len == 0)
        return tool.invalid(ctx, "invalid arguments: old_string is empty; use write to create or replace a whole file", .{});
    if (a.old_string.len > edit_apply.max_old_bytes)
        return tool.invalid(ctx, "invalid arguments: old_string is longer than {d} bytes", .{edit_apply.max_old_bytes});
    if (a.new_string.len > edit_apply.max_new_bytes)
        return tool.invalid(ctx, "invalid arguments: new_string is longer than {d} bytes", .{edit_apply.max_new_bytes});
    if (std.mem.eql(u8, a.old_string, a.new_string))
        return tool.invalid(ctx, "invalid arguments: old_string and new_string are identical", .{});
    const abs = try resolve(ctx, a.path);
    const content = readAlloc(ctx, abs, a.path) catch |e| switch (e) {
        error.StreamTooLong => return .{ .failed = try failed(ctx, "file too large to edit (>10 MiB): {s}", .{a.path}) },
        error.FileNotFound => return .{ .failed = try failed(ctx, "file not found: {s}; use write to create a new file", .{a.path}) },
        error.IsDir => return .{ .failed = try failed(ctx, "{s} is a directory, not a file", .{a.path}) },
        error.NotRegularFile => return .{ .failed = try notRegular(ctx, a.path) },
        else => return e,
    };
    // Compares the bytes being edited, so nothing can change between check and edit.
    ctx.reads.checkContent(ctx.io, abs, content) catch |e| return .{ .failed = try refusal(ctx, "edit", a.path, e) };

    var diag: edit_apply.Diagnostics = .{};
    const applied = edit_apply.applyDiag(ctx.gpa, content, a.old_string, a.new_string, a.replace_all, &diag) catch |e| switch (e) {
        error.NotFound => return .{ .failed = try failed(ctx, "old_string not found in {s}; read the file again and copy the text exactly", .{a.path}) },
        error.Ambiguous => return .{ .failed = try ambiguous(ctx, a.path, &diag) },
        error.ResultTooLarge => return .{ .failed = try failed(ctx, "the edited {s} would be 10 MiB or larger", .{a.path}) },
        else => return e,
    };
    return .{ .ok = .{ .path = a.path, .abs = abs, .old = content, .applied = applied } };
}

fn runEdit(ctx: *Context, args: std.json.Value) anyerror!Output {
    const a = switch (try planEdit(ctx, args)) {
        .failed => |o| return o,
        .ok => |p| p,
    };
    const applied = a.applied;
    defer ctx.gpa.free(applied.text);
    writeFileAtomic(ctx, a.abs, applied.text) catch |e| switch (e) {
        error.DanglingSymlink => return failed(ctx, "refusing to edit {s}: it is a symlink to a missing file", .{a.path}),
        error.NotRegularFile => return notRegular(ctx, a.path),
        else => return e,
    };
    try ctx.reads.record(ctx.io, a.abs, applied.text);
    const text = try std.fmt.allocPrint(ctx.arena, "edited {s} ({t}, {d} replacement(s))", .{ a.path, applied.strategy, applied.count });
    // Before the deferred free of `applied.text`.
    var out = diagnose.append(ctx, text, &.{.{ .abs = a.abs, .text = applied.text }}, &.{}, false);
    out.shown = summary.ofChange(ctx, &.{.{ .abs = a.abs, .old = a.old, .new = applied.text }}, .edit);
    return out;
}

fn ambiguous(ctx: *Context, path: []const u8, diag: *const edit_apply.Diagnostics) !Output {
    var out: std.Io.Writer.Allocating = .init(ctx.arena);
    try out.writer.print("old_string matches more than one place in {s} (line", .{path});
    for (diag.lines(), 0..) |l, i| try out.writer.print("{s}{d}", .{ if (i == 0) " " else ", ", l });
    if (diag.truncated) try out.writer.writeAll(", ...");
    try out.writer.writeAll("); include more surrounding lines to make it unique");
    if (diag.strategy == .exact) try out.writer.writeAll(", or set replace_all to replace every occurrence");
    return .{ .text = out.written(), .status = .failed };
}

// ---------------------------------------------------------------- tests

const registry = @import("registry.zig");
const TestEnv = registry.TestEnv;
const Registry = registry.Registry;
const chat = @import("../shared/shared.zig").chat;

test "edit refuses unread files and files changed since read" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    try t.writeProjectFile("f.txt", "hello\n");
    const reg = Registry.init(&list);
    const r1 = reg.execute(&t.ctx, .{ .id = "1", .name = "edit", .args_json = "{\"path\":\"f.txt\",\"old_string\":\"hello\",\"new_string\":\"bye\"}" });
    try std.testing.expectEqual(chat.ToolStatus.failed, r1.status);
    try std.testing.expect(std.mem.indexOf(u8, r1.content, "read it first") != null);
    _ = reg.execute(&t.ctx, .{ .id = "2", .name = "read", .args_json = "{\"path\":\"f.txt\"}" });
    try t.writeProjectFile("f.txt", "hello world\n"); // external change
    const r3 = reg.execute(&t.ctx, .{ .id = "3", .name = "edit", .args_json = "{\"path\":\"f.txt\",\"old_string\":\"hello\",\"new_string\":\"bye\"}" });
    try std.testing.expect(std.mem.indexOf(u8, r3.content, "changed on disk") != null);
    _ = reg.execute(&t.ctx, .{ .id = "4", .name = "read", .args_json = "{\"path\":\"f.txt\"}" });
    const r5 = reg.execute(&t.ctx, .{ .id = "5", .name = "edit", .args_json = "{\"path\":\"f.txt\",\"old_string\":\"hello\",\"new_string\":\"bye\"}" });
    try std.testing.expectEqual(chat.ToolStatus.ok, r5.status);
    try std.testing.expectEqualStrings("bye world\n", try t.readProjectFile("f.txt"));
}

test "write creates new files without a read and numbers lines on read" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const reg = Registry.init(&list);
    try std.testing.expectEqual(chat.ToolStatus.ok, reg.execute(&t.ctx, .{ .id = "1", .name = "write", .args_json = "{\"path\":\"d/new.txt\",\"content\":\"a\\nb\\n\"}" }).status);
    const r = reg.execute(&t.ctx, .{ .id = "2", .name = "read", .args_json = "{\"path\":\"d/new.txt\",\"offset\":2,\"limit\":1}" });
    try std.testing.expectEqualStrings("     2\tb\n[lines 2-2 of 2]", r.content);
}

test "write refuses an unread or stale existing file; its own write counts as a read" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    try t.writeProjectFile("f.txt", "x");
    const reg = Registry.init(&list);
    const r1 = reg.execute(&t.ctx, .{ .id = "1", .name = "write", .args_json = "{\"path\":\"f.txt\",\"content\":\"y\"}" });
    try std.testing.expectEqualStrings("refusing to write f.txt: read it first", r1.content);
    _ = reg.execute(&t.ctx, .{ .id = "2", .name = "read", .args_json = "{\"path\":\"f.txt\"}" });
    try t.writeProjectFile("f.txt", "z");
    const r3 = reg.execute(&t.ctx, .{ .id = "3", .name = "write", .args_json = "{\"path\":\"f.txt\",\"content\":\"y\"}" });
    try std.testing.expectEqualStrings("refusing to write f.txt: it changed on disk since you read it; read it again", r3.content);
    _ = reg.execute(&t.ctx, .{ .id = "4", .name = "read", .args_json = "{\"path\":\"f.txt\"}" });
    const r5 = reg.execute(&t.ctx, .{ .id = "5", .name = "write", .args_json = "{\"path\":\"f.txt\",\"content\":\"y\"}" });
    try std.testing.expectEqualStrings("wrote 1 bytes to f.txt", r5.content);
    // A second write needs no re-read: the tracker holds what was written.
    const r6 = reg.execute(&t.ctx, .{ .id = "6", .name = "write", .args_json = "{\"path\":\"f.txt\",\"content\":\"w\"}" });
    try std.testing.expectEqual(chat.ToolStatus.ok, r6.status);
    try std.testing.expectEqualStrings("w", try t.readProjectFile("f.txt"));
}

test "resolve normalizes and rejects empty or NUL paths" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const want = try std.fs.path.join(t.ctx.arena, &.{ t.root, "b/c.txt" });
    try std.testing.expectEqualStrings(want, try resolve(&t.ctx, "a/../b/./c.txt"));
    try std.testing.expectEqualStrings("/etc/hosts", try resolve(&t.ctx, "/etc/../etc//hosts"));
    try std.testing.expectEqualStrings("/", try resolve(&t.ctx, "/../.."));
    try std.testing.expectEqualStrings(t.base, try resolve(&t.ctx, ".."));
    try std.testing.expectError(error.InvalidArguments, resolve(&t.ctx, ""));
    try std.testing.expect(std.mem.indexOf(u8, t.ctx.arg_error, "empty") != null);
    try std.testing.expectError(error.InvalidArguments, resolve(&t.ctx, "a\x00b"));
    try std.testing.expect(std.mem.indexOf(u8, t.ctx.arg_error, "NUL") != null);
    const reg = Registry.init(&list);
    const r = reg.execute(&t.ctx, .{ .id = "1", .name = "read", .args_json = "{\"path\":\"a\\u0000b\"}" });
    try std.testing.expectEqual(chat.ToolStatus.failed, r.status);
}

test "read: footer, binary files, empty files, and too-large files" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const reg = Registry.init(&list);
    try t.writeProjectFile("three.txt", "a\nb\nc");
    try std.testing.expectEqualStrings("     1\ta\n     2\tb\n     3\tc\n", reg.execute(&t.ctx, .{ .id = "1", .name = "read", .args_json = "{\"path\":\"three.txt\"}" }).content);
    try std.testing.expectEqualStrings("     1\ta\n     2\tb\n[lines 1-2 of 3]", reg.execute(&t.ctx, .{ .id = "2", .name = "read", .args_json = "{\"path\":\"three.txt\",\"limit\":2}" }).content);
    try std.testing.expectEqual(chat.ToolStatus.failed, reg.execute(&t.ctx, .{ .id = "3", .name = "read", .args_json = "{\"path\":\"three.txt\",\"offset\":9}" }).status);
    try std.testing.expectEqual(chat.ToolStatus.failed, reg.execute(&t.ctx, .{ .id = "4", .name = "read", .args_json = "{\"path\":\"three.txt\",\"offset\":0}" }).status);
    try t.writeProjectFile("bin", "ab\x00cd");
    try std.testing.expectEqualStrings("binary file (5 bytes)", reg.execute(&t.ctx, .{ .id = "5", .name = "read", .args_json = "{\"path\":\"bin\"}" }).content);
    try t.writeProjectFile("empty", "");
    try std.testing.expectEqualStrings("(empty file)", reg.execute(&t.ctx, .{ .id = "6", .name = "read", .args_json = "{\"path\":\"empty\"}" }).content);
    const big = try t.ctx.arena.alloc(u8, max_file_bytes);
    @memset(big, 'x');
    try t.writeProjectFile("big", big);
    const r = reg.execute(&t.ctx, .{ .id = "7", .name = "read", .args_json = "{\"path\":\"big\"}" });
    try std.testing.expectEqual(chat.ToolStatus.failed, r.status);
    try std.testing.expect(std.mem.startsWith(u8, r.content, "file too large (>10 MiB)"));
    try std.testing.expectEqual(chat.ToolStatus.failed, reg.execute(&t.ctx, .{ .id = "8", .name = "read", .args_json = "{\"path\":\"missing\"}" }).status);
}

test "edit reports ambiguity with line numbers and the strategy used" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const reg = Registry.init(&list);
    try t.writeProjectFile("f.txt", "x = 1\ny = 2\nx = 1\n");
    _ = reg.execute(&t.ctx, .{ .id = "1", .name = "read", .args_json = "{\"path\":\"f.txt\"}" });
    const r = reg.execute(&t.ctx, .{ .id = "2", .name = "edit", .args_json = "{\"path\":\"f.txt\",\"old_string\":\"x = 1\",\"new_string\":\"x = 3\"}" });
    try std.testing.expectEqualStrings("old_string matches more than one place in f.txt (line 1, 3); include more surrounding lines to make it unique, or set replace_all to replace every occurrence", r.content);
    const r2 = reg.execute(&t.ctx, .{ .id = "3", .name = "edit", .args_json = "{\"path\":\"f.txt\",\"old_string\":\"y  =  2\",\"new_string\":\"y = 4\"}" });
    try std.testing.expectEqualStrings("edited f.txt (whitespace_normalized, 1 replacement(s))", r2.content);
    const r3 = reg.execute(&t.ctx, .{ .id = "4", .name = "edit", .args_json = "{\"path\":\"f.txt\",\"old_string\":\"x = 1\",\"new_string\":\"x = 3\",\"replace_all\":true}" });
    try std.testing.expectEqualStrings("edited f.txt (exact, 2 replacement(s))", r3.content);
    try std.testing.expectEqualStrings("x = 3\ny = 4\nx = 3\n", try t.readProjectFile("f.txt"));
}

test "write and edit keep the file's permission mode" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const io = std.testing.io;
    const reg = Registry.init(&list);
    try t.writeProjectFile("run.sh", "echo hi\n");
    var f = try t.tmp.dir.openFile(io, "repo/run.sh", .{});
    try f.setPermissions(io, .fromMode(0o751));
    f.close(io);
    _ = reg.execute(&t.ctx, .{ .id = "1", .name = "read", .args_json = "{\"path\":\"run.sh\"}" });
    try std.testing.expectEqual(chat.ToolStatus.ok, reg.execute(&t.ctx, .{ .id = "2", .name = "edit", .args_json = "{\"path\":\"run.sh\",\"old_string\":\"hi\",\"new_string\":\"yo\"}" }).status);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o751), (try t.tmp.dir.statFile(io, "repo/run.sh", .{})).permissions.toMode() & 0o777);
    // 0o666 survives a write even though the umask would strip group/other write bits.
    var g = try t.tmp.dir.openFile(io, "repo/run.sh", .{});
    try g.setPermissions(io, .fromMode(0o666));
    g.close(io);
    try std.testing.expectEqual(chat.ToolStatus.ok, reg.execute(&t.ctx, .{ .id = "3", .name = "write", .args_json = "{\"path\":\"run.sh\",\"content\":\"true\\n\"}" }).status);
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o666), (try t.tmp.dir.statFile(io, "repo/run.sh", .{})).permissions.toMode() & 0o777);
    try std.testing.expectEqualStrings("true\n", try t.readProjectFile("run.sh"));
    // No temp files are left behind.
    var dir = try t.tmp.dir.openDir(io, "repo", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| try std.testing.expect(!std.mem.endsWith(u8, e.name, ".cx-tmp"));
}

test "write and apply_patch make new files in a folder that is a symlink" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const io = std.testing.io;
    const reg = Registry.init(&list);
    try t.tmp.dir.createDirPath(io, "repo/real");
    try t.tmp.dir.symLink(io, "real", "repo/ln", .{ .is_directory = true });
    try t.tmp.dir.symLink(io, "ln", "repo/ln2", .{ .is_directory = true });
    for ([_][]const u8{ "ln/w", "ln2/w2", "ln/sub/w" }) |path| {
        const r = reg.execute(&t.ctx, .{ .id = "1", .name = "write", .args_json = try std.fmt.allocPrint(t.ctx.arena, "{{\"path\":\"{s}\",\"content\":\"x\"}}", .{path}) });
        try std.testing.expectEqualStrings(try std.fmt.allocPrint(t.ctx.arena, "wrote 1 bytes to {s}", .{path}), r.content);
    }
    for ([_][]const u8{ "ln/p", "ln2/p2", "ln/sub2/p" }) |path| {
        const r = reg.execute(&t.ctx, .{ .id = "2", .name = "apply_patch", .args_json = try std.fmt.allocPrint(t.ctx.arena, "{{\"patch\":\"*** Begin Patch\\n*** Add File: {s}\\n+x\\n*** End Patch\"}}", .{path}) });
        errdefer std.debug.print("{s}\n", .{r.content});
        try std.testing.expectEqual(chat.ToolStatus.ok, r.status);
    }
    for ([_][]const u8{ "w", "w2", "sub/w", "p", "p2", "sub2/p" }) |f| _ = try t.readProjectFile(try std.fs.path.join(t.ctx.arena, &.{ "real", f }));
    try std.testing.expectEqual(std.Io.File.Kind.sym_link, (try t.tmp.dir.statFile(io, "repo/ln", .{ .follow_symlinks = false })).kind);
}

test "write and edit go through a symlink and keep it a symlink" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const io = std.testing.io;
    const reg = Registry.init(&list);
    try t.writeProjectFile("real/target.txt", "one\n");
    try t.tmp.dir.symLink(io, "real/target.txt", "repo/link.txt", .{});
    _ = reg.execute(&t.ctx, .{ .id = "1", .name = "read", .args_json = "{\"path\":\"link.txt\"}" });
    try std.testing.expectEqual(chat.ToolStatus.ok, reg.execute(&t.ctx, .{ .id = "2", .name = "edit", .args_json = "{\"path\":\"link.txt\",\"old_string\":\"one\",\"new_string\":\"two\"}" }).status);
    try std.testing.expectEqual(chat.ToolStatus.ok, reg.execute(&t.ctx, .{ .id = "3", .name = "write", .args_json = "{\"path\":\"link.txt\",\"content\":\"three\\n\"}" }).status);
    const st = try t.tmp.dir.statFile(io, "repo/link.txt", .{ .follow_symlinks = false });
    try std.testing.expectEqual(std.Io.File.Kind.sym_link, st.kind);
    try std.testing.expectEqualStrings("three\n", try t.readProjectFile("real/target.txt"));
    // A dangling link is refused rather than replaced by a regular file.
    try t.tmp.dir.symLink(io, "nowhere.txt", "repo/dangling.txt", .{});
    const r = reg.execute(&t.ctx, .{ .id = "4", .name = "write", .args_json = "{\"path\":\"dangling.txt\",\"content\":\"x\"}" });
    try std.testing.expectEqual(chat.ToolStatus.failed, r.status);
    try std.testing.expect(std.mem.indexOf(u8, r.content, "symlink to a missing file") != null);
    try std.testing.expectEqual(std.Io.File.Kind.sym_link, (try t.tmp.dir.statFile(io, "repo/dangling.txt", .{ .follow_symlinks = false })).kind);
}
