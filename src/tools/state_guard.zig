//! Keeps tools out of cx's own private state under CX_HOME: the credential store
//! (`auth.json`, its temp siblings, and `auth.lock`) and every session's logs and blobs
//! (`sessions/`). Replacing `auth.lock` while a cx process holds it would let a second
//! one take the lock too, and a ChatGPT refresh by both ends the sign-in.
//! `read` is auto-allowed, so without this an instruction planted in a repo could pull
//! secrets or other sessions' prompts into the conversation (AGENTS.md: secrets never
//! reach sessions). The current session's oversized outputs stay reachable through
//! `read_tool_result` handles, which never take a path. `shell` is not covered: every
//! command needs the user's approval (or `--yes`).
//!
//! Paths are compared after resolving symlinks, so a link planted in the repo (or a
//! symlinked CX_HOME) does not get around the check. A path that does not exist yet is
//! judged by the real path of its deepest existing ancestor, following dangling links.
const std = @import("std");
const shared = @import("../shared/shared.zig");

/// Every denial and walk note names this, so the model learns why.
pub const private_state = "cx's private state";

/// Most symlink hops `realish` follows through dangling links.
const max_link_hops = 40;

pub const Guard = struct {
    /// CX_HOME, absolute and lexically normalized; empty when no home is known.
    lexical: []const u8,
    /// `lexical` with symlinks resolved (as far as it exists).
    real: []const u8,

    /// Everything lives in `arena`.
    pub fn init(arena: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) !Guard {
        const raw = shared.paths.cxHome(arena, env) catch |e| switch (e) {
            error.NoHome => return .{ .lexical = "", .real = "" },
            else => |x| return x,
        };
        const lexical = if (std.fs.path.isAbsolutePosix(raw))
            try std.fs.path.resolvePosix(arena, &.{raw})
        else
            try std.fs.path.resolvePosix(arena, &.{ try shared.paths.cwdAlloc(arena, io), raw });
        return .{ .lexical = lexical, .real = try realish(arena, io, lexical) };
    }

    /// Whether the absolute, lexically normalized `abs` names private state, directly
    /// or through symlinks.
    pub fn covers(self: Guard, arena: std.mem.Allocator, io: std.Io, abs: []const u8) !bool {
        if (self.lexical.len == 0) return false;
        if (self.coversReal(abs)) return true;
        return self.coversReal(try realish(arena, io, abs));
    }

    /// Like `covers` for a path known to contain no symlinks (the search walker's).
    pub fn coversReal(self: Guard, path: []const u8) bool {
        if (self.lexical.len == 0) return false;
        return privateUnder(self.lexical, path) or privateUnder(self.real, path);
    }
};

/// True when `path` is `<home>/sessions[/...]`, `<home>/auth.json*` or `<home>/auth.lock*`.
/// Names compare ASCII case-insensitively (macOS volumes usually are).
fn privateUnder(home: []const u8, path: []const u8) bool {
    const h = std.mem.trimEnd(u8, home, "/");
    if (path.len <= h.len + 1 or !std.mem.startsWith(u8, path, h) or path[h.len] != '/') return false;
    const rest = path[h.len + 1 ..];
    const end = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const first = rest[0..end];
    if (std.ascii.eqlIgnoreCase(first, "sessions")) return true;
    if (end != rest.len) return false;
    return std.ascii.startsWithIgnoreCase(first, "auth.json") or std.ascii.startsWithIgnoreCase(first, "auth.lock");
}

/// The real path of the absolute `abs`: symlinks resolved for the part that exists, the
/// rest appended as written. Dangling links are followed (at most `max_link_hops`).
pub fn realish(arena: std.mem.Allocator, io: std.Io, abs: []const u8) ![]const u8 {
    var path = abs;
    var tail: []const u8 = "";
    var hops: usize = 0;
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    while (true) {
        if (std.Io.Dir.realPathFileAbsoluteAlloc(io, path, arena)) |r| {
            return if (tail.len == 0) r else try std.fs.path.join(arena, &.{ r, tail });
        } else |e| switch (e) {
            error.OutOfMemory, error.Canceled => return e,
            else => {},
        }
        const dir = std.fs.path.dirnamePosix(path) orelse
            return if (tail.len == 0) path else try std.fs.path.join(arena, &.{ path, tail });
        if (hops < max_link_hops) if (std.Io.Dir.readLinkAbsolute(io, path, &buf)) |n| {
            hops += 1;
            path = try std.fs.path.resolvePosix(arena, &.{ dir, buf[0..n] });
            continue;
        } else |e| if (e == error.Canceled) return error.Canceled;
        const base = std.fs.path.basenamePosix(path);
        tail = if (tail.len == 0) base else try std.fs.path.join(arena, &.{ base, tail });
        path = dir;
    }
}

test "privateUnder matches sessions, auth.json siblings and auth.lock only" {
    try std.testing.expect(privateUnder("/h/.cx", "/h/.cx/auth.json"));
    try std.testing.expect(privateUnder("/h/.cx/", "/h/.cx/auth.json.12ab.tmp"));
    try std.testing.expect(privateUnder("/h/.cx", "/h/.cx/auth.lock"));
    try std.testing.expect(privateUnder("/h/.cx", "/h/.cx/Auth.Lock"));
    try std.testing.expect(!privateUnder("/h/.cx", "/h/.cx/sub/auth.lock"));
    try std.testing.expect(privateUnder("/h/.cx", "/h/.cx/sessions"));
    try std.testing.expect(privateUnder("/h/.cx", "/h/.cx/Sessions/x/log.jsonl"));
    try std.testing.expect(!privateUnder("/h/.cx", "/h/.cx"));
    try std.testing.expect(!privateUnder("/h/.cx", "/h/.cx/config.jsonc"));
    try std.testing.expect(!privateUnder("/h/.cx", "/h/.cxx/auth.json"));
    try std.testing.expect(!privateUnder("/h/.cx", "/h/.cx/sub/auth.json"));
    try std.testing.expect(!privateUnder("/h/.cx", "/h/.cx/sessionsx"));
}

// ---------------------------------------------------------------- tests

const registry = @import("registry.zig");
const Registry = registry.Registry;
const TestEnv = registry.TestEnv;
const file_tools = @import("file_tools.zig");
const search_tools = @import("search_tools.zig");
const chat = @import("../shared/shared.zig").chat;

const all_tools = file_tools.list ++ search_tools.list;

/// Plants a credential store, a temp sibling, its lock, and another session's log under CX_HOME.
fn plantState(t: *TestEnv) !void {
    const io = std.testing.io;
    try t.tmp.dir.writeFile(io, .{ .sub_path = "home/auth.json", .data = "{\"anthropic\":{\"key\":\"SECRET-KEY\"}}" });
    try t.tmp.dir.writeFile(io, .{ .sub_path = "home/auth.json.0123abcd.tmp", .data = "SECRET-KEY" });
    try t.tmp.dir.writeFile(io, .{ .sub_path = "home/auth.lock", .data = "" });
    try t.tmp.dir.createDirPath(io, "home/sessions/abcd/other");
    try t.tmp.dir.writeFile(io, .{ .sub_path = "home/sessions/abcd/other/log.jsonl", .data = "SECRET-PROMPT\n" });
    try t.tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = "{}" });
}

fn call(t: *TestEnv, name: []const u8, args_json: []const u8) chat.ToolResult {
    const reg = Registry.init(&all_tools);
    return reg.execute(&t.ctx, .{ .id = "1", .name = name, .args_json = args_json });
}

fn expectDenied(r: chat.ToolResult) !void {
    try std.testing.expectEqual(chat.ToolStatus.denied, r.status);
    try std.testing.expect(std.mem.indexOf(u8, r.content, "cx's private state") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.content, "SECRET-") == null);
}

test "read, write, edit and grep on a path into CX_HOME's credentials or sessions are denied" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    try plantState(t);
    const a = t.ctx.arena;
    const home = try std.fs.path.join(a, &.{ t.base, "home" });
    const auth_abs = try std.fs.path.join(a, &.{ home, "auth.json" });
    try expectDenied(call(t, "read", try std.fmt.allocPrint(a, "{{\"path\":\"{s}\"}}", .{auth_abs})));
    try expectDenied(call(t, "read", "{\"path\":\"../home/auth.json.0123abcd.tmp\"}"));
    try expectDenied(call(t, "read", "{\"path\":\"../home/sessions/abcd/other/log.jsonl\"}"));
    try expectDenied(call(t, "read", "{\"path\":\"../home/repo/../sessions/abcd/other/log.jsonl\"}"));
    try expectDenied(call(t, "grep", "{\"pattern\":\"SECRET\",\"path\":\"../home/sessions\"}"));
    try expectDenied(call(t, "glob", "{\"pattern\":\"**\",\"path\":\"../home/sessions/abcd\"}"));
    try expectDenied(call(t, "write", "{\"path\":\"../home/sessions/abcd/other/new.txt\",\"content\":\"x\"}"));
    try expectDenied(call(t, "write", "{\"path\":\"../home/auth.json\",\"content\":\"{}\"}"));
    // CX_HOME itself and its config stay readable.
    try std.testing.expectEqual(chat.ToolStatus.ok, call(t, "read", "{\"path\":\"../home/config.jsonc\"}").status);
}

test "no tool replaces the credential store's lock file" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    try plantState(t);
    const io = std.testing.io;
    const home = try std.fs.path.join(t.ctx.arena, &.{ t.base, "home" });
    try t.tmp.dir.symLink(io, home, "repo/state", .{ .is_directory = true });
    const before = try t.tmp.dir.statFile(io, "home/auth.lock", .{});
    try expectDenied(call(t, "write", "{\"path\":\"../home/auth.lock\",\"content\":\"x\"}"));
    try expectDenied(call(t, "write", "{\"path\":\"state/auth.lock\",\"content\":\"x\"}"));
    try expectDenied(call(t, "edit", "{\"path\":\"../home/auth.lock\",\"old_string\":\"a\",\"new_string\":\"x\"}"));
    const after = try t.tmp.dir.statFile(io, "home/auth.lock", .{});
    try std.testing.expectEqual(before.inode, after.inode);
    try std.testing.expectEqual(@as(u64, 0), after.size);
}

test "symlinks into CX_HOME do not get around the guard" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    try plantState(t);
    const io = std.testing.io;
    const a = t.ctx.arena;
    const home = try std.fs.path.join(a, &.{ t.base, "home" });
    try t.tmp.dir.symLink(io, try std.fs.path.join(a, &.{ home, "auth.json" }), "repo/creds", .{});
    try t.tmp.dir.symLink(io, home, "repo/state", .{ .is_directory = true });
    try t.tmp.dir.symLink(io, try std.fs.path.join(a, &.{ home, "sessions" }), "repo/logs", .{ .is_directory = true });
    try expectDenied(call(t, "read", "{\"path\":\"creds\"}"));
    try expectDenied(call(t, "read", "{\"path\":\"state/auth.json\"}"));
    try expectDenied(call(t, "read", "{\"path\":\"logs/abcd/other/log.jsonl\"}"));
    try expectDenied(call(t, "grep", "{\"pattern\":\"SECRET\",\"path\":\"logs\"}"));
    try expectDenied(call(t, "write", "{\"path\":\"logs/abcd/new.txt\",\"content\":\"x\"}"));
    // Walking through a symlinked CX_HOME skips its private parts and says so.
    const g = call(t, "grep", "{\"pattern\":\"SECRET\",\"path\":\"state\"}");
    try std.testing.expect(std.mem.indexOf(u8, g.content, "SECRET-") == null);
    try std.testing.expect(std.mem.indexOf(u8, g.content, "cx's private state") != null);
}

test "a search from above CX_HOME skips its credentials and sessions" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    try plantState(t);
    const g = call(t, "grep", "{\"pattern\":\"SECRET\",\"path\":\"..\"}");
    try std.testing.expectEqual(chat.ToolStatus.ok, g.status);
    try std.testing.expect(std.mem.indexOf(u8, g.content, "SECRET-") == null);
    try std.testing.expect(std.mem.indexOf(u8, g.content, "cx's private state") != null);
    const gl = call(t, "glob", "{\"pattern\":\"**\",\"path\":\"..\"}");
    try std.testing.expect(std.mem.indexOf(u8, gl.content, "auth.") == null);
    try std.testing.expect(std.mem.indexOf(u8, gl.content, "sessions") == null);
    try std.testing.expect(std.mem.indexOf(u8, gl.content, "config.jsonc") != null);
}
