//! Keeps tools out of cx's own private state under CX_HOME: the credential store
//! (`auth.json`, its temp siblings, and `auth.lock`), the user's config, which can hold API
//! keys (`config.jsonc`, every other name that starts with `config.json`, and the file that
//! `config.jsonc` links to), and every session's logs and blobs (`sessions/`). Also out of
//! the environment of processes (`/proc/<pid>/environ` on Linux), which holds API keys too.
//! A project's own config (`cx.jsonc`, `.cx/config.jsonc`) is open. Replacing `auth.lock` while a cx process holds it would let a second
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
pub const explained = private_state ++ " (credentials, config and session logs under CX_HOME, and the environment of processes)";

/// Most symlink hops `realish` follows through dangling links.
const max_link_hops = 40;

pub const Guard = struct {
    /// CX_HOME, absolute and lexically normalized; empty when no home is known.
    lexical: []const u8,
    /// `lexical` with symlinks resolved (as far as it exists).
    real: []const u8,
    /// Where `config.jsonc` in CX_HOME leads: cx loads it also when it is a link.
    config: []const u8 = "",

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
        const config = try std.fs.path.join(arena, &.{ lexical, "config.jsonc" });
        return .{ .lexical = lexical, .real = try realish(arena, io, lexical), .config = try realish(arena, io, config) };
    }

    /// Whether the absolute, lexically normalized `abs` names private state, directly
    /// or through symlinks.
    pub fn covers(self: Guard, arena: std.mem.Allocator, io: std.Io, abs: []const u8) !bool {
        if (self.coversReal(abs)) return true;
        return self.coversReal(try realish(arena, io, abs));
    }

    /// Like `covers` for a path known to contain no symlinks (the search walker's).
    pub fn coversReal(self: Guard, path: []const u8) bool {
        if (isEnviron(path)) return true;
        if (self.lexical.len == 0) return false;
        return privateUnder(self.lexical, path) or privateUnder(self.real, path) or std.mem.eql(u8, path, self.config);
    }
};

/// True for `/proc/<pid>/environ` and `/proc/<pid>/task/<tid>/environ`.
fn isEnviron(path: []const u8) bool {
    var parts = std.mem.splitScalar(u8, path, '/');
    if (parts.next().?.len != 0 or !std.mem.eql(u8, parts.next() orelse return false, "proc")) return false;
    _ = parts.next() orelse return false; // the process
    var name = parts.next() orelse return false;
    if (std.mem.eql(u8, name, "task")) {
        _ = parts.next() orelse return false;
        name = parts.next() orelse return false;
    }
    return std.mem.eql(u8, name, "environ") and parts.next() == null;
}

/// True when `path` is `<home>/sessions[/...]`, `<home>/auth.json*`, `<home>/auth.lock*` or
/// `<home>/config.json*`.
/// Names compare ASCII case-insensitively (macOS volumes usually are).
fn privateUnder(home: []const u8, path: []const u8) bool {
    const h = std.mem.trimEnd(u8, home, "/");
    if (path.len <= h.len + 1 or !std.mem.startsWith(u8, path, h) or path[h.len] != '/') return false;
    const rest = path[h.len + 1 ..];
    const end = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
    const first = rest[0..end];
    if (std.ascii.eqlIgnoreCase(first, "sessions")) return true;
    if (end != rest.len) return false;
    for ([_][]const u8{ "auth.json", "auth.lock", "config.json" }) |name| if (std.ascii.startsWithIgnoreCase(first, name)) return true;
    return false;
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

test "privateUnder matches sessions, auth.json siblings, auth.lock and the config only" {
    try std.testing.expect(privateUnder("/h/.cx", "/h/.cx/auth.json"));
    try std.testing.expect(privateUnder("/h/.cx/", "/h/.cx/auth.json.12ab.tmp"));
    try std.testing.expect(privateUnder("/h/.cx", "/h/.cx/auth.lock"));
    try std.testing.expect(privateUnder("/h/.cx", "/h/.cx/Auth.Lock"));
    try std.testing.expect(!privateUnder("/h/.cx", "/h/.cx/sub/auth.lock"));
    try std.testing.expect(privateUnder("/h/.cx", "/h/.cx/sessions"));
    try std.testing.expect(privateUnder("/h/.cx", "/h/.cx/Sessions/x/log.jsonl"));
    try std.testing.expect(!privateUnder("/h/.cx", "/h/.cx"));
    for ([_][]const u8{ "config.jsonc", "Config.JSONC", "config.json", "config.jsonc.bak", "config.jsonc~" }) |name| {
        var buf: [64]u8 = undefined;
        try std.testing.expect(privateUnder("/h/.cx", try std.fmt.bufPrint(&buf, "/h/.cx/{s}", .{name})));
    }
    try std.testing.expect(!privateUnder("/h", "/h/.cx/config.jsonc")); // a project's
    try std.testing.expect(!privateUnder("/h/.cx", "/h/.cx/AGENTS.md"));
    try std.testing.expect(!privateUnder("/h/.cx", "/h/cx.jsonc"));
    try std.testing.expect(!privateUnder("/h/.cx", "/h/.cxx/auth.json"));
    try std.testing.expect(!privateUnder("/h/.cx", "/h/.cx/sub/auth.json"));
    try std.testing.expect(!privateUnder("/h/.cx", "/h/.cx/sessionsx"));
}

test "the environment of processes is private, whatever CX_HOME is" {
    const none: Guard = .{ .lexical = "", .real = "" };
    for ([_][]const u8{ "/proc/1/environ", "/proc/self/environ", "/proc/thread-self/environ", "/proc/1/task/2/environ" }) |p| try std.testing.expect(none.coversReal(p));
    for ([_][]const u8{ "/proc/1/status", "/proc/environ", "/proc/1/environ/x", "/proc/1/task/environ", "/x/proc/1/environ", "proc/1/environ", "/proc", "/" }) |p| try std.testing.expect(!none.coversReal(p));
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
    try t.tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = "{\"provider\":{\"x\":{\"apiKey\":\"SECRET-KEY\"}}}" });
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
    // CX_HOME itself stays open.
    try t.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "home/AGENTS.md", .data = "be kind" });
    try std.testing.expectEqual(chat.ToolStatus.ok, call(t, "read", "{\"path\":\"../home/AGENTS.md\"}").status);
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
    try std.testing.expect(std.mem.indexOf(u8, gl.content, "config.jsonc") == null);
}

test "no tool reads or changes the user's config, also behind links" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const io = std.testing.io;
    const a = t.ctx.arena;
    try plantState(t);
    try t.tmp.dir.createDirPath(io, "dots");
    const secret = "{\"provider\":{\"x\":{\"apiKey\":\"SECRET-KEY\"}}}";
    const target = try std.fs.path.join(a, &.{ t.base, "dots/cx.jsonc" });
    try t.tmp.dir.symLink(io, try std.fs.path.join(a, &.{ t.base, "home/config.jsonc" }), "repo/conf", .{});
    // A plain file, then a link of a link to a file elsewhere, then to one that is not there yet.
    for ([_]enum { file, link, missing }{ .file, .link, .missing }) |config| {
        errdefer std.debug.print("config.jsonc: {t}\n", .{config});
        if (config == .link) {
            try t.tmp.dir.writeFile(io, .{ .sub_path = "dots/cx.jsonc", .data = secret });
            try t.tmp.dir.symLink(io, target, "dots/step", .{});
            try t.tmp.dir.deleteFile(io, "home/config.jsonc");
            try t.tmp.dir.symLink(io, "../dots/step", "home/config.jsonc", .{});
        }
        if (config == .missing) try t.tmp.dir.deleteFile(io, "dots/cx.jsonc");
        try t.tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc.bak", .data = secret });
        const paths: []const []const u8 = if (config == .file) &.{ "../home/config.jsonc", "../home/config.jsonc.bak", "conf" } else &.{ "../home/config.jsonc", "conf", "../dots/cx.jsonc", "../dots/step" };
        // A macOS volume usually takes a name in any case.
        const any_case = if (t.tmp.dir.access(io, "DOTS", .{})) |_| true else |_| false;
        if (config == .link and any_case) for ([_][]const u8{ "../DOTS/cx.jsonc", "../dots/CX.jsonc", "../HOME/CONFIG.jsonc" }) |path|
            try expectDenied(call(t, "read", try std.fmt.allocPrint(a, "{{\"path\":\"{s}\"}}", .{path})));
        for (paths) |path| {
            for ([_][]const u8{ "read", "grep", "write", "edit", "apply_patch" }) |tool| {
                const args = if (std.mem.eql(u8, tool, "read"))
                    "{{\"path\":\"{s}\"}}"
                else if (std.mem.eql(u8, tool, "grep"))
                    "{{\"path\":\"{s}\",\"pattern\":\"apiKey\"}}"
                else if (std.mem.eql(u8, tool, "write"))
                    "{{\"path\":\"{s}\",\"content\":\"x\"}}"
                else if (std.mem.eql(u8, tool, "edit"))
                    "{{\"path\":\"{s}\",\"old_string\":\"apiKey\",\"new_string\":\"x\"}}"
                else
                    "{{\"patch\":\"*** Begin Patch\\n*** Delete File: {s}\\n*** End Patch\"}}";
                errdefer std.debug.print("{s} {s}\n", .{ tool, path });
                try expectDenied(call(t, tool, try std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, try std.mem.replaceOwned(u8, a, args, "{{", "{"), "}}", "}"), "{s}", path)));
            }
        }
        // And nothing finds it.
        for ([_][]const u8{ "..", "../home", "../dots" }) |from| {
            const g = call(t, "grep", try std.fmt.allocPrint(a, "{{\"pattern\":\"apiKey\",\"path\":\"{s}\"}}", .{from}));
            try std.testing.expect(std.mem.indexOf(u8, g.content, "SECRET-") == null);
            const gl = call(t, "glob", try std.fmt.allocPrint(a, "{{\"pattern\":\"**\",\"path\":\"{s}\"}}", .{from}));
            try std.testing.expect(std.mem.indexOf(u8, gl.content, "config.json") == null);
            try std.testing.expect(std.mem.indexOf(u8, gl.content, "cx.jsonc") == null);
        }
    }
    // The preview of a change would show the file too.
    const preview = @import("preview.zig").preview(&t.ctx, .{ .id = "1", .name = "write", .args_json = "{\"path\":\"conf\",\"content\":\"x\"}" });
    if (preview) |p| try std.testing.expect(std.mem.indexOf(u8, try std.fmt.allocPrint(a, "{any}", .{p}), "SECRET-") == null);
}

test "a project's own config stays open, also around and above CX_HOME" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    try plantState(t);
    // `t.base` as the project: CX_HOME, `home`, lies inside it.
    t.ctx.root = t.base;
    try t.tmp.dir.createDirPath(std.testing.io, ".cx");
    for ([_][]const u8{ "cx.jsonc", ".cx/config.jsonc" }) |path| {
        try t.tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = "{\"model\":\"a/b\"}" });
        const r = call(t, "read", try std.fmt.allocPrint(t.ctx.arena, "{{\"path\":\"{s}\"}}", .{path}));
        try std.testing.expectEqual(chat.ToolStatus.ok, r.status);
        const w = call(t, "write", try std.fmt.allocPrint(t.ctx.arena, "{{\"path\":\"{s}\",\"content\":\"{{}}\"}}", .{path}));
        try std.testing.expectEqual(chat.ToolStatus.ok, w.status);
    }
    const gl = call(t, "glob", "{\"pattern\":\"**/*.jsonc\"}");
    try std.testing.expect(std.mem.indexOf(u8, gl.content, "cx.jsonc") != null and std.mem.indexOf(u8, gl.content, ".cx/config.jsonc") != null);
    try std.testing.expect(std.mem.indexOf(u8, gl.content, "home/config.jsonc") == null);
    try expectDenied(call(t, "read", "{\"path\":\"home/config.jsonc\"}"));
}

test "the environment of cx is not read on Linux, whatever name leads to it" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const io = std.testing.io;
    const a = t.ctx.arena;
    try t.tmp.dir.symLink(io, "/proc/self/environ", "repo/env", .{});
    try t.tmp.dir.symLink(io, "/proc/self", "repo/me", .{ .is_directory = true });
    const pid = std.os.linux.getpid();
    for ([_][]const u8{ "/proc/self/environ", "/proc/thread-self/environ", "/proc/self/task/../environ", "env", "me/environ", "/proc/self/root/proc/self/environ", try std.fmt.allocPrint(a, "/proc/{d}/environ", .{pid}), try std.fmt.allocPrint(a, "/proc/self/task/{d}/environ", .{pid}) }) |path| {
        errdefer std.debug.print("{s}\n", .{path});
        for ([_][]const u8{ "read", "grep" }) |tool| try expectDenied(call(t, tool, try std.fmt.allocPrint(a, "{{\"path\":\"{s}\",\"pattern\":\"PATH\"}}", .{path})));
    }
    for ([_][]const u8{ "/proc/self", "me" }) |dir| {
        const g = call(t, "grep", try std.fmt.allocPrint(a, "{{\"pattern\":\"PATH=\",\"path\":\"{s}\",\"glob\":\"environ\"}}", .{dir}));
        try std.testing.expect(std.mem.indexOf(u8, g.content, "PATH=/") == null);
    }
}
