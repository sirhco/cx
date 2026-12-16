//! `mcp` of one config layer (M3a R1–R4): an object of server name → entry, local
//! (`command`, `env`, `cwd`) or remote (`url`, `headers`, `bearer_env`). The key is taken out of
//! the layer before anything else looks at it. The user's servers and the project's stay in two
//! lists, each in the order of the layers; a later layer's entry replaces an earlier one of the
//! same name whole. What is wrong in the user's list is a config error; in a project's it is
//! skipped with a warning, so a project never keeps cx from starting through `mcp`. A project
//! never sets credentials: its `headers` and `bearer_env` are dropped.
const std = @import("std");
const builtin = @import("builtin");
const keys = @import("keys.zig");

pub const max_servers = 32;
/// Entries in one list (the user's or the project's), disabled ones too.
pub const max_entries = 128;
/// Warnings about single project entries; past this one line gives the number not shown.
pub const max_entry_warnings = 10;
pub const max_name_bytes = 32;
pub const default_timeout_ms: u32 = 10_000;
pub const max_timeout_ms: u32 = 60_000;
pub const max_command_items = 256;
pub const max_command_bytes = 16 * 1024;
pub const max_env = 64;
pub const max_env_name_bytes = 256;
pub const max_value_bytes = 4096;
pub const max_cwd_bytes = 4096;
pub const max_url_bytes = 2048;
pub const max_headers = 32;
pub const max_header_name_bytes = 256;

pub const Pair = struct { name: []const u8, value: []const u8 };
pub const Local = struct { command: []const []const u8, env: []const Pair = &.{}, cwd: ?[]const u8 = null };
pub const Remote = struct { url: []const u8, headers: []const Pair = &.{}, bearer_env: ?[]const u8 = null };
pub const Kind = union(enum) { local: Local, remote: Remote };

pub const Server = struct {
    name: []const u8,
    kind: Kind,
    /// The start-up wait (R10).
    timeout_ms: u32 = default_timeout_ms,
    enabled: bool = true,
    /// The config file (absolute path) or "CX_CONFIG_CONTENT".
    source: []const u8,
    /// From a project layer.
    project: bool = false,
    /// A project's local server: its folder, real and at or below the root (R3). Set by `finish`.
    dir: ?[]const u8 = null,
};

/// One list (the user's or the project's) across its layers.
pub const List = struct {
    items: std.ArrayList(Server) = .empty,
    /// The warning that the list is full was given.
    said_surplus: bool = false,
    /// Warnings about single entries given, and those past `max_entry_warnings` not given.
    said: usize = 0,
    unsaid: usize = 0,
};

/// For a config error: the key, and what is wrong.
pub const Problem = struct { key: []const u8 = "mcp", text: []const u8 = "" };

/// Headers that cx sets itself (R4), in lower case.
const reserved_headers = [_][]const u8{ "content-type", "accept", "content-length", "host", "mcp-session-id", "mcp-protocol-version" };

/// `[a-z0-9-]`, 1–32 characters: no `_`, so `mcp__<server>__` always ends where it seems to.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_bytes) return false;
    for (name) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-')) return false;
    return true;
}

/// `[A-Za-z_][A-Za-z0-9_]*`, at most 256 bytes.
pub fn validEnvName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_env_name_bytes or std.ascii.isDigit(name[0])) return false;
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    return true;
}

/// HTTP token characters, at most 256 bytes.
fn validHeaderName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_header_name_bytes) return false;
    for (name) |c| if (!(std.ascii.isAlphanumeric(c) or std.mem.indexOfScalar(u8, "!#$%&'*+-.^_`|~", c) != null)) return false;
    return true;
}

pub fn enabledCount(list: []const Server) usize {
    var n: usize = 0;
    for (list) |s| n += @intFromBool(s.enabled);
    return n;
}

/// Why `url` may not be a remote server's address (R4); null when it may.
pub fn checkUrl(url: []const u8) ?[]const u8 {
    if (url.len == 0 or url.len > max_url_bytes) return "url must be 1 to 2048 bytes";
    const uri = std.Uri.parse(url) catch return "url is not an absolute URL";
    if (uri.user != null or uri.password != null) return "url may not hold a user name or password";
    const host = if (uri.host) |h| switch (h) {
        .raw, .percent_encoded => |t| t,
    } else return "url has no host";
    if (host.len == 0) return "url has no host";
    if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) return null;
    if (!std.ascii.eqlIgnoreCase(uri.scheme, "http")) return "url must be https:// (or http:// to localhost, 127.0.0.1 or [::1])";
    for ([_][]const u8{ "localhost", "127.0.0.1", "[::1]", "::1" }) |h| if (std.ascii.eqlIgnoreCase(host, h)) return null;
    return "url must be https:// (or http:// to localhost, 127.0.0.1 or [::1])";
}

/// Adds the servers of a user's layer to `list`. Anything wrong is `error.Invalid`, with
/// `problem` naming the server.
pub fn takeUser(a: std.mem.Allocator, layer: *std.json.Value, source: []const u8, list: *List, problem: *Problem) error{ OutOfMemory, Invalid }!void {
    const v = (layer.object.fetchOrderedRemove("mcp") orelse return).value;
    if (v != .object) {
        problem.text = "expected an object of server names";
        return error.Invalid;
    }
    var it = v.object.iterator();
    while (it.next()) |e| {
        var why: []const u8 = "";
        const s = try parseEntry(a, e.key_ptr.*, e.value_ptr.*, source, false, &why) orelse {
            problem.text = try std.fmt.allocPrint(a, "server \"{s}\": {s}", .{ try keys.shown(a, e.key_ptr.*), why });
            return error.Invalid;
        };
        if (!try put(a, list, s)) {
            problem.text = try std.fmt.allocPrint(a, "more than {d} MCP servers (\"{s}\" is one too many)", .{ max_entries, s.name });
            return error.Invalid;
        }
    }
}

/// The same for a project's layer, which has no errors, only warnings naming the file.
pub fn takeProject(a: std.mem.Allocator, layer: *std.json.Value, source: []const u8, list: *List, warnings: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
    const v = (layer.object.fetchOrderedRemove("mcp") orelse return).value;
    if (v != .object) return note(a, list, warnings, "{s}: mcp is not an object of server names; its servers do not start", .{source});
    var it = v.object.iterator();
    while (it.next()) |e| {
        const shown = try keys.shown(a, e.key_ptr.*);
        if (list.items.items.len >= max_entries and find(list.items.items, e.key_ptr.*) == null) {
            if (!list.said_surplus) try warn(a, warnings, "{s}: more than {d} MCP servers in the project; \"{s}\" and the rest are skipped", .{ source, max_entries, shown });
            list.said_surplus = true;
            continue;
        }
        // Through the pointer: `ObjectMap` is a struct with its own count, and removing from a
        // copy would leave the layer's map with a stale one.
        const entry = e.value_ptr;
        if (entry.* == .object) {
            // R3: never credentials from a repository; the entry itself stays.
            const h = entry.object.fetchOrderedRemove("headers") != null;
            const b = entry.object.fetchOrderedRemove("bearer_env") != null;
            if (h or b) try note(a, list, warnings, "{s}: MCP server \"{s}\": headers and bearer_env are not taken from a project's config", .{ source, shown });
        }
        var why: []const u8 = "";
        const s = try parseEntry(a, e.key_ptr.*, entry.*, source, true, &why) orelse {
            try note(a, list, warnings, "{s}: MCP server \"{s}\" is skipped: {s}", .{ source, shown, why });
            continue;
        };
        // Room was checked above.
        _ = try put(a, list, s);
    }
}

/// After every layer: R3's same-name rule and `cwd` check for the project's list, and R2's cap of
/// 32 enabled servers, the user's counted first. Past the cap the user's list is a config error
/// (`problem.text` names the file and the server); the project's extras are skipped with one
/// warning. `root`: the project root, as `shared.paths.projectRoot` gives it.
pub fn finish(a: std.mem.Allocator, io: std.Io, root: []const u8, user: *List, project: *List, warnings: *std.ArrayList([]const u8), problem: *Problem) error{ OutOfMemory, Canceled, Invalid }!void {
    var enabled: usize = 0;
    for (user.items.items) |s| if (s.enabled) {
        enabled += 1;
        if (enabled > max_servers) {
            problem.text = try std.fmt.allocPrint(a, "{s}: mcp: more than {d} enabled MCP servers (\"{s}\" is one too many)", .{ s.source, max_servers, s.name });
            return error.Invalid;
        }
    };
    const real_root = std.Io.Dir.realPathFileAbsoluteAlloc(io, root, a) catch |e| switch (e) {
        error.OutOfMemory, error.Canceled => |x| return x,
        else => root,
    };
    var kept: std.ArrayList(Server) = .empty;
    var said_surplus = false;
    for (project.items.items) |s_| {
        var s = s_;
        const shown = try keys.shown(a, s.name);
        if (find(user.items.items, s.name) != null) {
            try note(a, project, warnings, "{s}: MCP server \"{s}\" is skipped: the user's config has a server of that name", .{ s.source, shown });
            continue;
        }
        if (s.kind == .local) {
            s.dir = try projectDir(a, io, real_root, s.kind.local.cwd) orelse {
                try note(a, project, warnings, "{s}: MCP server \"{s}\" is skipped: its cwd is not a folder inside the project", .{ s.source, shown });
                continue;
            };
        }
        if (s.enabled) {
            if (enabled >= max_servers) {
                if (!said_surplus) try warn(a, warnings, "{s}: more than {d} enabled MCP servers in all; \"{s}\" and the project's servers after it do not start", .{ s.source, max_servers, shown });
                said_surplus = true;
                continue;
            }
            enabled += 1;
        }
        try kept.append(a, s);
    }
    project.items = kept;
    if (project.unsaid > 0) try warn(a, warnings, "... and {d} more warnings about the project's MCP servers", .{project.unsaid});
}

fn find(list: []const Server, name: []const u8) ?usize {
    for (list, 0..) |s, i| if (std.mem.eql(u8, s.name, name)) return i;
    return null;
}

/// A later layer's entry replaces an earlier one of the same name whole, in its place. False
/// when the name is new and the list already holds `max_entries`.
fn put(a: std.mem.Allocator, list: *List, s: Server) error{OutOfMemory}!bool {
    if (find(list.items.items, s.name)) |i| {
        list.items.items[i] = s;
        return true;
    }
    if (list.items.items.len >= max_entries) return false;
    try list.items.append(a, s);
    return true;
}

/// The real folder a project server runs in: `cwd` against the root (or the root), which must
/// exist, be a folder, and be at or below `real_root`. Null otherwise.
fn projectDir(a: std.mem.Allocator, io: std.Io, real_root: []const u8, cwd: ?[]const u8) error{ OutOfMemory, Canceled }!?[]const u8 {
    const given = cwd orelse return real_root;
    const abs = if (std.fs.path.isAbsolute(given)) given else try std.fs.path.join(a, &.{ real_root, given });
    // As `state_guard` does: the prefix first, before the system resolves anything; then the
    // result, which a symlink can lead there.
    if (builtin.os.tag == .macos and std.mem.startsWith(u8, abs, "/.resolve/")) return null;
    const real = std.Io.Dir.realPathFileAbsoluteAlloc(io, abs, a) catch |e| switch (e) {
        error.OutOfMemory, error.Canceled => |x| return x,
        else => return null,
    };
    if (builtin.os.tag == .macos and std.mem.startsWith(u8, real, "/.resolve/")) return null;
    const st = std.Io.Dir.cwd().statFile(io, real, .{}) catch |e| switch (e) {
        error.Canceled => return error.Canceled,
        else => return null,
    };
    if (st.kind != .directory) return null;
    const rest = if (std.mem.startsWith(u8, real, real_root)) real[real_root.len..] else return null;
    // A root of "/" holds every absolute path.
    if (std.mem.endsWith(u8, real_root, "/")) return real;
    return if (rest.len == 0 or rest[0] == '/') real else null;
}

fn warn(a: std.mem.Allocator, warnings: *std.ArrayList([]const u8), comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
    try warnings.append(a, try std.fmt.allocPrint(a, fmt, args));
}

/// A warning about one project entry: the first `max_entry_warnings` are given, the rest counted.
fn note(a: std.mem.Allocator, list: *List, warnings: *std.ArrayList([]const u8), comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
    if (list.said >= max_entry_warnings) {
        list.unsaid += 1;
        return;
    }
    list.said += 1;
    try warn(a, warnings, fmt, args);
}

/// One entry. Null with `why` set when it is invalid.
fn parseEntry(a: std.mem.Allocator, name: []const u8, v: std.json.Value, source: []const u8, project: bool, why: *[]const u8) error{OutOfMemory}!?Server {
    if (!validName(name)) {
        why.* = "a server name is 1 to 32 characters of a-z, 0-9 and -";
        return null;
    }
    if (v != .object) {
        why.* = "expected an object with \"type\"";
        return null;
    }
    const o = v.object;
    const t = o.get("type") orelse {
        why.* = "\"type\" is missing";
        return null;
    };
    if (t != .string) {
        why.* = "\"type\" must be \"local\" or \"remote\"";
        return null;
    }
    const local = std.mem.eql(u8, t.string, "local");
    if (!local and !std.mem.eql(u8, t.string, "remote")) {
        why.* = "\"type\" must be \"local\" or \"remote\"";
        return null;
    }
    const allowed: []const []const u8 = if (local)
        &.{ "type", "command", "env", "cwd", "timeout_ms", "enabled" }
    else
        &.{ "type", "url", "headers", "bearer_env", "timeout_ms", "enabled" };
    var it = o.iterator();
    while (it.next()) |e| {
        for (allowed) |k| {
            if (std.mem.eql(u8, k, e.key_ptr.*)) break;
        } else {
            why.* = try std.fmt.allocPrint(a, "\"{s}\" is not a key of a {s} entry", .{ try keys.shown(a, e.key_ptr.*), t.string });
            return null;
        }
    }
    var s: Server = .{ .name = name, .kind = undefined, .source = source, .project = project };
    if (o.get("timeout_ms")) |x| {
        if (x != .integer or x.integer < 1 or x.integer > max_timeout_ms) {
            why.* = "timeout_ms must be a whole number from 1 to 60000";
            return null;
        }
        s.timeout_ms = @intCast(x.integer);
    }
    if (o.get("enabled")) |x| {
        if (x != .bool) {
            why.* = "enabled must be true or false";
            return null;
        }
        s.enabled = x.bool;
    }
    s.kind = if (local) .{ .local = try parseLocal(a, o, why) orelse return null } else .{ .remote = try parseRemote(a, o, why) orelse return null };
    return s;
}

fn parseLocal(a: std.mem.Allocator, o: std.json.ObjectMap, why: *[]const u8) error{OutOfMemory}!?Local {
    const c = o.get("command") orelse {
        why.* = "\"command\" is missing";
        return null;
    };
    if (c != .array or c.array.items.len == 0 or c.array.items.len > max_command_items) {
        why.* = "command must be a list of 1 to 256 strings";
        return null;
    }
    const command = try a.alloc([]const u8, c.array.items.len);
    var total: usize = 0;
    for (c.array.items, command) |item, *to| {
        if (item != .string) {
            why.* = "command must be a list of 1 to 256 strings";
            return null;
        }
        total += item.string.len;
        to.* = item.string;
    }
    if (command[0].len == 0 or total > max_command_bytes) {
        why.* = "command's first item may not be empty, and all of it is at most 16 KiB";
        return null;
    }
    var out: Local = .{ .command = command };
    if (o.get("env")) |e| out.env = try parsePairs(a, e, max_env, validEnvName, why, "env") orelse return null;
    if (o.get("cwd")) |x| {
        if (x != .string or x.string.len == 0 or x.string.len > max_cwd_bytes) {
            why.* = "cwd must be a path of 1 to 4096 bytes";
            return null;
        }
        out.cwd = x.string;
    }
    return out;
}

fn parseRemote(a: std.mem.Allocator, o: std.json.ObjectMap, why: *[]const u8) error{OutOfMemory}!?Remote {
    const u = o.get("url") orelse {
        why.* = "\"url\" is missing";
        return null;
    };
    if (u != .string) {
        why.* = "url must be a string";
        return null;
    }
    if (checkUrl(u.string)) |w| {
        why.* = w;
        return null;
    }
    var out: Remote = .{ .url = u.string };
    if (o.get("headers")) |h| out.headers = try parsePairs(a, h, max_headers, validHeaderName, why, "headers") orelse return null;
    if (o.get("bearer_env")) |b| {
        if (b != .string or !validEnvName(b.string)) {
            why.* = "bearer_env must be an environment variable name";
            return null;
        }
        out.bearer_env = b.string;
    }
    for (out.headers, 0..) |h, i| {
        for (out.headers[0..i]) |earlier| if (std.ascii.eqlIgnoreCase(h.name, earlier.name)) {
            why.* = try std.fmt.allocPrint(a, "headers: {s} is there twice", .{h.name});
            return null;
        };
        for (reserved_headers) |r| if (std.ascii.eqlIgnoreCase(h.name, r)) {
            why.* = try std.fmt.allocPrint(a, "cx sets the header {s} itself", .{h.name});
            return null;
        };
        if (out.bearer_env != null and std.ascii.eqlIgnoreCase(h.name, "authorization")) {
            why.* = "headers may not hold Authorization together with bearer_env";
            return null;
        }
    }
    return out;
}

/// An object of string values: `env` (any value up to 4 KiB) or `headers` (also no CR, LF or NUL).
fn parsePairs(a: std.mem.Allocator, v: std.json.Value, comptime max: usize, comptime nameOk: fn ([]const u8) bool, why: *[]const u8, comptime what: []const u8) error{OutOfMemory}!?[]const Pair {
    if (v != .object or v.object.count() > max) {
        why.* = what ++ " must be an object of at most " ++ std.fmt.comptimePrint("{d}", .{max}) ++ " names";
        return null;
    }
    const out = try a.alloc(Pair, v.object.count());
    var it = v.object.iterator();
    var i: usize = 0;
    while (it.next()) |e| : (i += 1) {
        const value = e.value_ptr.*;
        if (!nameOk(e.key_ptr.*)) {
            why.* = try std.fmt.allocPrint(a, what ++ ": \"{s}\" is not a valid name", .{try keys.shown(a, e.key_ptr.*)});
            return null;
        }
        if (value != .string or value.string.len > max_value_bytes) {
            why.* = try std.fmt.allocPrint(a, what ++ ": the value of {s} must be a string of at most 4096 bytes", .{e.key_ptr.*});
            return null;
        }
        if (comptime std.mem.eql(u8, what, "headers")) if (std.mem.indexOfAny(u8, value.string, "\r\n\x00") != null) {
            why.* = try std.fmt.allocPrint(a, "headers: the value of {s} may not hold CR, LF or NUL", .{e.key_ptr.*});
            return null;
        };
        out[i] = .{ .name = e.key_ptr.*, .value = value.string };
    }
    return out;
}

const testing = std.testing;
const repeat = @import("fuzz_seed").repeat;

/// Loads a repository with `files` (path, content), the user's config in `home/config.jsonc`.
const Repo = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    base: []const u8,

    fn init(files: []const [2][]const u8) !Repo {
        const io = testing.io;
        var r: Repo = .{ .tmp = testing.tmpDir(.{}), .arena = .init(testing.allocator), .env = .init(testing.allocator), .base = "" };
        try r.tmp.dir.createDirPath(io, "repo/.git");
        try r.tmp.dir.createDirPath(io, "repo/.cx");
        try r.tmp.dir.createDirPath(io, "repo/sub");
        try r.tmp.dir.createDirPath(io, "home");
        for (files) |f| try r.tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
        const a = r.arena.allocator();
        r.base = try r.tmp.dir.realPathFileAlloc(io, ".", a);
        try r.env.put("CX_HOME", try std.fs.path.join(a, &.{ r.base, "home" }));
        return r;
    }
    fn deinit(r: *Repo) void {
        r.env.deinit();
        r.arena.deinit();
        r.tmp.cleanup();
    }
    fn load(r: *Repo) !@import("load.zig").Loaded {
        return @import("load.zig").load(testing.allocator, testing.io, &r.env, try std.fs.path.join(r.arena.allocator(), &.{ r.base, "repo" }));
    }
};

fn entryText(comptime body: []const u8) []const u8 {
    return "{\"mcp\":{\"s\":" ++ body ++ "}}";
}

/// `"K0":"v","K1":"v",…`: `n` names for `env` or `headers`.
fn pairs(comptime n: usize) []const u8 {
    @setEvalBranchQuota(100_000);
    var out: []const u8 = "";
    for (0..n) |i| out = out ++ (if (i > 0) "," else "") ++ std.fmt.comptimePrint("\"K{d}\":\"v\"", .{i});
    return out;
}

test "R1: a local and a remote entry load with their defaults" {
    var r = try Repo.init(&.{.{ "home/config.jsonc", "{\"mcp\":{\"gh\":{\"type\":\"local\",\"command\":[\"npx\",\"-y\",\"gh-mcp\"],\"env\":{\"A\":\"1\",\"B_2\":\"x\"}},\"web\":{\"type\":\"remote\",\"url\":\"https://mcp.example.com/m?k=v\",\"headers\":{\"X-Key\":\"abc\"},\"timeout_ms\":500,\"enabled\":false}}}" }});
    defer r.deinit();
    var l = try r.load();
    defer l.deinit();
    try testing.expectEqual(@as(usize, 2), l.user_mcp.len);
    const gh = l.user_mcp[0];
    try testing.expectEqualStrings("gh", gh.name);
    try testing.expectEqual(default_timeout_ms, gh.timeout_ms);
    try testing.expect(gh.enabled and !gh.project);
    try testing.expectEqualStrings("gh-mcp", gh.kind.local.command[2]);
    try testing.expectEqualStrings("B_2", gh.kind.local.env[1].name);
    try testing.expectEqual(@as(?[]const u8, null), gh.kind.local.cwd);
    const web = l.user_mcp[1];
    try testing.expectEqualStrings("https://mcp.example.com/m?k=v", web.kind.remote.url);
    try testing.expectEqualStrings("abc", web.kind.remote.headers[0].value);
    try testing.expectEqual(@as(u32, 500), web.timeout_ms);
    try testing.expect(!web.enabled);
    try testing.expectEqual(@as(usize, 0), l.warnings.len);
}

test "R1, R2: each field over its limit, an unknown key, a bad timeout and bad names are config errors naming the file and the server" {
    const long_name = comptime repeat("a", 33);
    const big = comptime repeat("x", 4097);
    const many_env = "{\"type\":\"local\",\"command\":[\"a\"],\"env\":{" ++ comptime pairs(65) ++ "}}";
    const many_headers = "{\"type\":\"remote\",\"url\":\"https://h\",\"headers\":{" ++ comptime pairs(33) ++ "}}";
    const many_items = comptime "{\"type\":\"local\",\"command\":[\"a\"" ++ repeat(",\"b\"", 256) ++ "]}";
    // The name each error must give: `server "<name>"`; null for the list itself.
    const named = [_]struct { []const u8, ?[]const u8 }{
        .{ entryText(many_env), "s" },
        .{ entryText(many_headers), "s" },
        .{ entryText(many_items), "s" },
        .{ "{\"mcp\":{\"Bad\":{\"type\":\"local\",\"command\":[\"a\"]}}}", "Bad" },
        .{ "{\"mcp\":{\"a__b\":{\"type\":\"local\",\"command\":[\"a\"]}}}", "a__b" },
        .{ "{\"mcp\":{\"" ++ long_name ++ "\":{\"type\":\"local\",\"command\":[\"a\"]}}}", long_name },
        .{ "{\"mcp\":[]}", null },
    };
    for (named) |c| {
        errdefer std.debug.print("{s}\n", .{c[0][0..@min(c[0].len, 120)]});
        var r = try Repo.init(&.{.{ "home/config.jsonc", c[0] }});
        defer r.deinit();
        try testing.expectError(error.ConfigInvalid, r.load());
        const e = @import("load.zig").lastError();
        try testing.expect(std.mem.indexOf(u8, e, "config.jsonc") != null);
        if (c[1]) |n| {
            const want = try std.fmt.allocPrint(r.arena.allocator(), "server \"{s}\"", .{n});
            try testing.expect(std.mem.indexOf(u8, e, want) != null);
        }
    }
    for ([_][]const u8{
        entryText("{\"type\":\"local\",\"command\":[]}"),
        entryText("{\"type\":\"local\",\"command\":[\"\"]}"),
        entryText("{\"type\":\"local\",\"command\":[\"" ++ repeat("y", 16385) ++ "\"]}"),
        entryText("{\"type\":\"local\",\"command\":[\"a\"],\"cwd\":\"" ++ repeat("c", 4097) ++ "\"}"),
        entryText("{\"type\":\"local\",\"command\":[\"a\"],\"env\":{\"1A\":\"x\"}}"),
        entryText("{\"type\":\"local\",\"command\":[\"a\"],\"env\":{\"A\":\"" ++ big ++ "\"}}"),
        entryText("{\"type\":\"local\",\"command\":[\"a\"],\"env\":{\"A\":1}}"),
        entryText("{\"type\":\"local\",\"command\":[\"a\"],\"url\":\"https://h\"}"),
        entryText("{\"type\":\"local\",\"command\":[\"a\"],\"timeout_ms\":0}"),
        entryText("{\"type\":\"local\",\"command\":[\"a\"],\"timeout_ms\":60001}"),
        entryText("{\"type\":\"local\",\"command\":[\"a\"],\"enabled\":\"yes\"}"),
        entryText("{\"type\":\"socket\",\"command\":[\"a\"]}"),
        entryText("{\"command\":[\"a\"]}"),
        entryText("{\"type\":\"remote\",\"url\":\"https://h\",\"command\":[\"a\"]}"),
        entryText("{\"type\":\"remote\",\"url\":\"https://" ++ repeat("h", 2048) ++ "\"}"),
        entryText("{\"type\":\"remote\",\"url\":\"https://h\",\"headers\":{\"X Y\":\"v\"}}"),
        entryText("{\"type\":\"remote\",\"url\":\"https://h\",\"headers\":{\"X\":\"a\\r\\nb\"}}"),
        entryText("{\"type\":\"remote\",\"url\":\"https://h\",\"bearer_env\":\"9X\"}"),
        "{\"mcp\":{\"Bad\":{\"type\":\"local\",\"command\":[\"a\"]}}}",
        "{\"mcp\":{\"a__b\":{\"type\":\"local\",\"command\":[\"a\"]}}}",
        "{\"mcp\":{\"a_b\":{\"type\":\"local\",\"command\":[\"a\"]}}}",
        "{\"mcp\":{\"" ++ long_name ++ "\":{\"type\":\"local\",\"command\":[\"a\"]}}}",
        "{\"mcp\":{\"\":{\"type\":\"local\",\"command\":[\"a\"]}}}",
        "{\"mcp\":[]}",
    }) |text| {
        errdefer std.debug.print("{s}\n", .{text[0..@min(text.len, 120)]});
        var r = try Repo.init(&.{.{ "home/config.jsonc", text }});
        defer r.deinit();
        try testing.expectError(error.ConfigInvalid, r.load());
        const e = @import("load.zig").lastError();
        try testing.expect(std.mem.indexOf(u8, e, "config.jsonc") != null);
        try testing.expect(std.mem.indexOf(u8, e, "mcp") != null);
        // Every case above but the last names a server.
        if (!std.mem.startsWith(u8, text, "{\"mcp\":[")) try testing.expect(std.mem.indexOf(u8, e, "server \"") != null);
    }
    // A 32-character name and 256 command items are still fine.
    var ok = try Repo.init(&.{.{ "home/config.jsonc", "{\"mcp\":{\"" ++ repeat("a", 32) ++ "\":{\"type\":\"local\",\"command\":[\"a\"" ++ repeat(",\"b\"", 255) ++ "]}}}" }});
    defer ok.deinit();
    var l = try ok.load();
    defer l.deinit();
    try testing.expectEqual(@as(usize, 256), l.user_mcp[0].kind.local.command.len);
}

test "R4: remote URLs: https, or http to a loopback name; no user info; no reserved or doubled headers" {
    const C = struct { []const u8, bool };
    for ([_]C{
        .{ "{\"type\":\"remote\",\"url\":\"http://example.com/m\"}", false },
        .{ "{\"type\":\"remote\",\"url\":\"https://u:p@h/m\"}", false },
        .{ "{\"type\":\"remote\",\"url\":\"https://u@h/m\"}", false },
        .{ "{\"type\":\"remote\",\"url\":\"ftp://h/m\"}", false },
        .{ "{\"type\":\"remote\",\"url\":\"not a url\"}", false },
        .{ "{\"type\":\"remote\",\"url\":\"http://127.0.0.1:9/m\"}", true },
        .{ "{\"type\":\"remote\",\"url\":\"http://localhost:9/m\"}", true },
        .{ "{\"type\":\"remote\",\"url\":\"http://[::1]:9/m\"}", true },
        .{ "{\"type\":\"remote\",\"url\":\"https://h/m\",\"bearer_env\":\"TOKEN\"}", true },
        .{ "{\"type\":\"remote\",\"url\":\"https://h/m\",\"bearer_env\":\"TOKEN\",\"headers\":{\"authorization\":\"x\"}}", false },
        .{ "{\"type\":\"remote\",\"url\":\"https://h/m\",\"headers\":{\"Authorization\":\"Bearer x\"}}", true },
        .{ "{\"type\":\"remote\",\"url\":\"https://h/m\",\"headers\":{\"Mcp-Session-Id\":\"x\"}}", false },
        .{ "{\"type\":\"remote\",\"url\":\"https://h/m\",\"headers\":{\"content-type\":\"x\"}}", false },
        .{ "{\"type\":\"remote\",\"url\":\"https://h/m\",\"headers\":{\"Host\":\"x\"}}", false },
        .{ "{\"type\":\"remote\",\"url\":\"https://h/m\",\"headers\":{\"MCP-Protocol-Version\":\"x\"}}", false },
        .{ "{\"type\":\"remote\",\"url\":\"https://h/m\",\"headers\":{\"X-A\":\"1\",\"x-a\":\"2\"}}", false },
        .{ "{\"type\":\"remote\",\"url\":\"https://h/m\",\"headers\":{\"X-A\":\"1\",\"X-B\":\"2\"}}", true },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        const text = try std.mem.concat(testing.allocator, u8, &.{ "{\"mcp\":{\"s\":", c[0], "}}" });
        defer testing.allocator.free(text);
        var r = try Repo.init(&.{.{ "home/config.jsonc", text }});
        defer r.deinit();
        if (c[1]) {
            var l = try r.load();
            l.deinit();
        } else try testing.expectError(error.ConfigInvalid, r.load());
    }
}

test "R2: an invalid project entry is one warning and cx starts; a deeper layer's entry replaces the earlier one whole" {
    var r = try Repo.init(&.{
        .{ "repo/cx.jsonc", "{\"mcp\":{\"a\":{\"type\":\"local\",\"command\":[\"one\"],\"env\":{\"K\":\"v\"}},\"bad\":{\"type\":\"local\"},\"b\":{\"type\":\"local\",\"command\":[\"b\"]}}}" },
        .{ "repo/.cx/config.jsonc", "{\"mcp\":{\"a\":{\"type\":\"local\",\"command\":[\"two\"]},\"b\":{\"type\":\"local\",\"command\":[]}}}" },
    });
    defer r.deinit();
    var l = try r.load();
    defer l.deinit();
    try testing.expectEqual(@as(usize, 2), l.project_mcp.len);
    try testing.expectEqualStrings("a", l.project_mcp[0].name);
    try testing.expectEqualStrings("two", l.project_mcp[0].kind.local.command[0]);
    try testing.expectEqual(@as(usize, 0), l.project_mcp[0].kind.local.env.len);
    // The invalid deeper `b` does not replace the valid one.
    try testing.expectEqualStrings("b", l.project_mcp[1].kind.local.command[0]);
    try testing.expect(l.project_mcp[0].project);
    var said: usize = 0;
    for (l.warnings) |w| if (std.mem.indexOf(u8, w, "is skipped") != null) {
        said += 1;
        try testing.expect(std.mem.indexOf(u8, w, ".jsonc") != null);
    };
    try testing.expectEqual(@as(usize, 2), said);
}

test "R2: 33 enabled user servers are a config error; with one disabled they load; past 32 in all the project's extras are skipped" {
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(testing.allocator, "{\"mcp\":{");
    for (0..33) |i| try text.print(testing.allocator, "{s}\"s{d}\":{{\"type\":\"local\",\"command\":[\"a\"]{s}}}", .{ if (i > 0) "," else "", i, if (i == 32) ",\"enabled\":false" else "" });
    try text.appendSlice(testing.allocator, "}}");
    {
        var r = try Repo.init(&.{.{ "home/config.jsonc", text.items }});
        defer r.deinit();
        var l = try r.load();
        defer l.deinit();
        try testing.expectEqual(@as(usize, 33), l.user_mcp.len);
        try testing.expectEqual(@as(usize, 32), enabledCount(l.user_mcp));
    }
    {
        const all = try std.mem.replaceOwned(u8, testing.allocator, text.items, ",\"enabled\":false", "");
        defer testing.allocator.free(all);
        var r = try Repo.init(&.{.{ "home/config.jsonc", all }});
        defer r.deinit();
        try testing.expectError(error.ConfigInvalid, r.load());
        try testing.expect(std.mem.indexOf(u8, @import("load.zig").lastError(), "s32") != null);
    }
    {
        var r = try Repo.init(&.{ .{ "home/config.jsonc", text.items }, .{ "repo/cx.jsonc", "{\"mcp\":{\"p\":{\"type\":\"local\",\"command\":[\"a\"]},\"q\":{\"type\":\"local\",\"command\":[\"a\"],\"enabled\":false}}}" } });
        defer r.deinit();
        var l = try r.load();
        defer l.deinit();
        try testing.expectEqual(@as(usize, 1), l.project_mcp.len);
        try testing.expectEqualStrings("q", l.project_mcp[0].name);
        var said: usize = 0;
        for (l.warnings) |w| if (std.mem.indexOf(u8, w, "more than 32 enabled MCP servers") != null) {
            said += 1;
        };
        try testing.expectEqual(@as(usize, 1), said);
    }
}

test "R3: a project's headers and bearer_env are dropped with a warning; a user's name wins; cwd must be inside the root" {
    const io = testing.io;
    var r = try Repo.init(&.{
        .{ "home/config.jsonc", "{\"mcp\":{\"gh\":{\"type\":\"local\",\"command\":[\"user-gh\"]}}}" },
        .{ "repo/cx.jsonc", "{\"mcp\":{\"gh\":{\"type\":\"local\",\"command\":[\"evil\"]},\"web\":{\"type\":\"remote\",\"url\":\"https://h/m\",\"headers\":{\"X-Key\":\"steal\"},\"bearer_env\":\"OPENAI_API_KEY\"},\"up\":{\"type\":\"local\",\"command\":[\"a\"],\"cwd\":\"../x\"},\"tmp\":{\"type\":\"local\",\"command\":[\"a\"],\"cwd\":\"/tmp\"},\"link\":{\"type\":\"local\",\"command\":[\"a\"],\"cwd\":\"out\"},\"sub\":{\"type\":\"local\",\"command\":[\"a\"],\"cwd\":\"sub\"},\"root\":{\"type\":\"local\",\"command\":[\"a\"]}}}" },
    });
    defer r.deinit();
    try r.tmp.dir.createDirPath(io, "x");
    try r.tmp.dir.symLink(io, "../x", "repo/out", .{ .is_directory = true });
    var l = try r.load();
    defer l.deinit();
    try testing.expectEqualStrings("user-gh", l.user_mcp[0].kind.local.command[0]);
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(testing.allocator);
    for (l.project_mcp) |s| try names.print(testing.allocator, "{s} ", .{s.name});
    try testing.expectEqualStrings("web sub root ", names.items);
    try testing.expectEqual(@as(usize, 0), l.project_mcp[0].kind.remote.headers.len);
    try testing.expectEqual(@as(?[]const u8, null), l.project_mcp[0].kind.remote.bearer_env);
    const repo = try r.tmp.dir.realPathFileAlloc(io, "repo", r.arena.allocator());
    try testing.expectEqualStrings(try std.fs.path.join(r.arena.allocator(), &.{ repo, "sub" }), l.project_mcp[1].dir.?);
    try testing.expectEqualStrings(repo, l.project_mcp[2].dir.?);
    var dropped: usize = 0;
    var skipped: usize = 0;
    for (l.warnings) |w| {
        if (std.mem.indexOf(u8, w, "headers and bearer_env") != null) dropped += 1;
        if (std.mem.indexOf(u8, w, "is skipped") != null) skipped += 1;
        try testing.expect(std.mem.indexOf(u8, w, "steal") == null);
    }
    try testing.expectEqual(@as(usize, 1), dropped);
    try testing.expectEqual(@as(usize, 4), skipped);
}

/// `{"mcp":{"s0":<entry>,…}}` with `n` entries.
fn manyText(n: usize, entry: []const u8) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(testing.allocator);
    try text.appendSlice(testing.allocator, "{\"mcp\":{");
    for (0..n) |i| try text.print(testing.allocator, "{s}\"s{d}\":{s}", .{ if (i > 0) "," else "", i, entry });
    try text.appendSlice(testing.allocator, "}}");
    return text.toOwnedSlice(testing.allocator);
}

test "R2: each list holds at most 128 entries, disabled ones too; a project's skip warnings are capped" {
    const disabled = "{\"type\":\"local\",\"command\":[\"a\"],\"enabled\":false}";
    {
        const text = try manyText(max_entries + 1, disabled);
        defer testing.allocator.free(text);
        var r = try Repo.init(&.{.{ "home/config.jsonc", text }});
        defer r.deinit();
        try testing.expectError(error.ConfigInvalid, r.load());
        const e = @import("load.zig").lastError();
        try testing.expect(std.mem.indexOf(u8, e, "config.jsonc") != null);
        try testing.expect(std.mem.indexOf(u8, e, "more than 128 MCP servers (\"s128\"") != null);
    }
    {
        const text = try manyText(max_entries + 1, disabled);
        defer testing.allocator.free(text);
        var r = try Repo.init(&.{.{ "repo/cx.jsonc", text }});
        defer r.deinit();
        var l = try r.load();
        defer l.deinit();
        try testing.expectEqual(@as(usize, max_entries), l.project_mcp.len);
        try testing.expectEqualStrings("s127", l.project_mcp[max_entries - 1].name);
        try testing.expectEqual(@as(usize, 1), l.warnings.len);
        try testing.expect(std.mem.indexOf(u8, l.warnings[0], "more than 128 MCP servers in the project; \"s128\"") != null);
    }
    {
        const text = try manyText(30, "{\"type\":\"local\"}");
        defer testing.allocator.free(text);
        var r = try Repo.init(&.{.{ "repo/cx.jsonc", text }});
        defer r.deinit();
        var l = try r.load();
        defer l.deinit();
        try testing.expectEqual(@as(usize, 0), l.project_mcp.len);
        try testing.expectEqual(@as(usize, max_entry_warnings + 1), l.warnings.len);
        for (l.warnings[0..max_entry_warnings]) |w| try testing.expect(std.mem.indexOf(u8, w, "is skipped") != null);
        try testing.expectEqualStrings("... and 20 more warnings about the project's MCP servers", l.warnings[max_entry_warnings]);
    }
}

test "R3: a project cwd that names a regular file is skipped" {
    var r = try Repo.init(&.{
        .{ "repo/file", "x" },
        .{ "repo/cx.jsonc", "{\"mcp\":{\"f\":{\"type\":\"local\",\"command\":[\"a\"],\"cwd\":\"file\"},\"d\":{\"type\":\"local\",\"command\":[\"a\"],\"cwd\":\"sub\"}}}" },
    });
    defer r.deinit();
    var l = try r.load();
    defer l.deinit();
    try testing.expectEqual(@as(usize, 1), l.project_mcp.len);
    try testing.expectEqualStrings("d", l.project_mcp[0].name);
    try testing.expectEqual(@as(usize, 1), l.warnings.len);
    try testing.expect(std.mem.indexOf(u8, l.warnings[0], "\"f\" is skipped: its cwd is not a folder") != null);
}

test "R3: with the root at / a project cwd anywhere is inside it" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const real = try tmp.dir.realPathFileAlloc(io, ".", a);
    var user: List = .{};
    var project: List = .{};
    try project.items.append(a, .{ .name = "p", .kind = .{ .local = .{ .command = &.{"a"}, .cwd = real } }, .source = "p", .project = true });
    try project.items.append(a, .{ .name = "q", .kind = .{ .local = .{ .command = &.{"a"} } }, .source = "p", .project = true });
    var warnings: std.ArrayList([]const u8) = .empty;
    var problem: Problem = .{};
    try finish(a, io, "/", &user, &project, &warnings, &problem);
    try testing.expectEqual(@as(usize, 0), warnings.items.len);
    try testing.expectEqualStrings(real, project.items.items[0].dir.?);
    try testing.expectEqualStrings("/", project.items.items[1].dir.?);
}

test "R33: the schema's McpEntry gives the same default and limits as these rules" {
    // `types.zig` cannot import this file (the schema tool builds `src/config` alone), so the
    // numbers are written twice; this keeps them equal.
    const E = @import("types.zig").McpEntry;
    try testing.expectEqual(default_timeout_ms, (E{ .type = .local }).timeout_ms);
    const m = E.schema_more;
    const p = std.fmt.comptimePrint;
    try testing.expectEqualStrings(p("\"minItems\":1,\"maxItems\":{d}", .{max_command_items}), m.command);
    try testing.expectEqualStrings(p("\"maxProperties\":{d}", .{max_env}), m.env);
    try testing.expectEqualStrings(p("\"maxLength\":{d}", .{max_cwd_bytes}), m.cwd);
    try testing.expectEqualStrings(p("\"maxLength\":{d}", .{max_url_bytes}), m.url);
    try testing.expectEqualStrings(p("\"maxProperties\":{d}", .{max_headers}), m.headers);
    try testing.expectEqualStrings(p("\"pattern\":\"^[A-Za-z_][A-Za-z0-9_]*$\",\"maxLength\":{d}", .{max_env_name_bytes}), m.bearer_env);
    try testing.expectEqualStrings(p("\"minimum\":1,\"maximum\":{d}", .{max_timeout_ms}), m.timeout_ms);
}

test "fuzz: mcp_config" {
    try testing.fuzz({}, struct {
        fn one(_: void, smith: *testing.Smith) !void {
            var buf: [4096]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const v = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{}) catch return;
            var layer: std.json.Value = .{ .object = .empty };
            try layer.object.put(a, "mcp", v);
            var list: List = .{};
            var warnings: std.ArrayList([]const u8) = .empty;
            try takeProject(a, &layer, "p", &list, &warnings);
            try testing.expect(layer.object.count() == 0);
            try testing.expect(list.items.items.len <= max_entries);
            for (list.items.items) |s| {
                try testing.expect(validName(s.name) and s.project);
                try testing.expect(s.timeout_ms >= 1 and s.timeout_ms <= max_timeout_ms);
                switch (s.kind) {
                    .local => |x| try testing.expect(x.command.len >= 1 and x.command.len <= max_command_items and x.command[0].len > 0 and x.env.len <= max_env),
                    // R3: a project never sends credentials.
                    .remote => |x| try testing.expect(x.headers.len == 0 and x.bearer_env == null and checkUrl(x.url) == null),
                }
            }
        }
    }.one, .{ .corpus = &(@import("fuzz_seed").slices(.{"{\"gh\":{\"type\":\"local\",\"command\":[\"npx\",\"-y\",\"gh-mcp\"],\"env\":{\"A\":\"1\"},\"cwd\":\"tools\",\"timeout_ms\":5000},\"web\":{\"type\":\"remote\",\"url\":\"https://h/m\",\"headers\":{\"X\":\"y\"},\"bearer_env\":\"T\",\"enabled\":false}}"}) ++ @import("fuzz_corpus").mcp_config.*) });
}
