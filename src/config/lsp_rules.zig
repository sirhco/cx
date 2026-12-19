//! `lsp` of one config layer (M4a R1–R3): `false`, `true`, or an object of server name → entry
//! `{disabled?, command?, extensions?}`. The key is taken out of the layer before anything else
//! looks at it. The user's layers merge field by field, the later one winning; a wrong entry
//! there is a config error naming the file and the server. A project can only turn servers off:
//! anything else it says under `lsp` is ignored with a warning, so a project never keeps cx from
//! starting through `lsp`.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const keys = @import("keys.zig");

/// Servers in all, the six built-ins included (R1).
pub const max_servers = 32;
pub const max_name_bytes = 32;
pub const max_command_items = 64;
pub const max_command_bytes = 16 * 1024;
pub const max_extensions = 32;
/// After the dot.
pub const max_extension_chars = 15;
/// Warnings about single project entries; past this one line gives the number not shown.
pub const max_entry_warnings = 10;
/// Project entries that turn a server off, kept until `finish` checks their names.
pub const max_project_entries = 128;

/// The built-in servers' names, in `lsp/servers.zig`'s order. `config` cannot import `lsp`; a
/// test there keeps the two lists equal.
pub const builtin_names = [_][]const u8{ "rust-analyzer", "gopls", "typescript-language-server", "pyright", "zls", "clangd" };

pub const Entry = struct {
    name: []const u8,
    command: ?[]const []const u8 = null,
    extensions: ?[]const []const u8 = null,
    disabled: ?bool = null,
    /// The config file (absolute path), or "CX_CONFIG_CONTENT", that named it last.
    source: []const u8,
    /// From a project layer: then only `disabled = true` is set (R3).
    project: bool = false,
};

/// `Loaded.lsp`: what every layer said.
pub const Rules = struct {
    /// Language servers are off: `false` in the user's last word on `lsp`, or in a project (R1–R3).
    off: bool = false,
    /// The user's entries, merged, in the order their names first came; then the project's.
    entries: []const Entry = &.{},
};

/// The layers read so far.
pub const List = struct {
    user_off: bool = false,
    project_off: bool = false,
    user: std.ArrayList(Entry) = .empty,
    /// Project entries that turn a server off; `finish` keeps those of known names.
    project: std.ArrayList(Entry) = .empty,
    /// Warnings about single project entries given, and those past `max_entry_warnings` not given.
    said: usize = 0,
    unsaid: usize = 0,
};

/// For a config error: the key, and what is wrong.
pub const Problem = struct { key: []const u8 = "lsp", text: []const u8 = "" };

const ignored = " is ignored: a project can only turn a language server off";

/// `[a-z0-9-]`, 1–32 characters, not starting with `-` (R1).
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name_bytes or name[0] == '-') return false;
    for (name) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-')) return false;
    return true;
}

pub fn isBuiltin(name: []const u8) bool {
    for (builtin_names) |b| if (std.mem.eql(u8, b, name)) return true;
    return false;
}

/// `.` and 1–15 of `[A-Za-z0-9_+-]` (R1).
pub fn validExtension(ext: []const u8) bool {
    if (ext.len < 2 or ext.len > 1 + max_extension_chars or ext[0] != '.') return false;
    for (ext[1..]) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '+' or c == '-')) return false;
    return true;
}

/// R1, R2: a user's layer. `false` turns every server off, `true` or an object turns them on
/// again; an entry merges into the one of the same name field by field. Anything wrong is
/// `error.Invalid`, with `problem` naming the server.
pub fn takeUser(a: std.mem.Allocator, layer: *std.json.Value, source: []const u8, list: *List, problem: *Problem) error{ OutOfMemory, Invalid }!void {
    const v = (layer.object.fetchOrderedRemove("lsp") orelse return).value;
    switch (v) {
        .bool => |on| {
            list.user_off = !on;
            return;
        },
        .object => list.user_off = false,
        else => {
            problem.text = "expected false, true or an object of server names";
            return error.Invalid;
        },
    }
    var it = v.object.iterator();
    while (it.next()) |e| {
        const name = e.key_ptr.*;
        var why: []const u8 = "";
        const got = try parseEntry(a, name, e.value_ptr.*, source, &why) orelse {
            problem.text = try std.fmt.allocPrint(a, "server \"{s}\": {s}", .{ try keys.shown(a, name), why });
            return error.Invalid;
        };
        if (find(list.user.items, name)) |i| {
            merge(&list.user.items[i], got);
            continue;
        }
        if (!isBuiltin(name) and builtin_names.len + newCount(list.user.items) >= max_servers) {
            problem.text = try std.fmt.allocPrint(a, "more than {d} language servers, the {d} built-in ones included (\"{s}\" is one too many)", .{ max_servers, builtin_names.len, name });
            return error.Invalid;
        }
        try list.user.append(a, got);
    }
}

/// R3: a project's layer: `false` and `{"<name>": {"disabled": true}}` count; each other thing
/// is one warning naming the file (and the server).
pub fn takeProject(a: std.mem.Allocator, layer: *std.json.Value, source: []const u8, list: *List, warnings: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
    const v = (layer.object.fetchOrderedRemove("lsp") orelse return).value;
    switch (v) {
        .bool => |on| {
            if (on) return note(a, list, warnings, "lsp in {s}" ++ ignored, .{source});
            list.project_off = true;
            return;
        },
        .object => {},
        else => return note(a, list, warnings, "lsp in {s}" ++ ignored, .{source}),
    }
    var it = v.object.iterator();
    while (it.next()) |e| {
        const name = e.key_ptr.*;
        const entry = e.value_ptr.*;
        const off = entry == .object and if (entry.object.get("disabled")) |d| d == .bool and d.bool else false;
        const kept = off and validName(name) and list.project.items.len < max_project_entries;
        if (kept) try list.project.append(a, .{ .name = name, .disabled = true, .source = source, .project = true });
        if (!kept or entry.object.count() > 1) try note(a, list, warnings, "lsp.{s} in {s}" ++ ignored, .{ try keys.shown(a, name), source });
    }
}

/// After every layer: a new user server needs `command` and `extensions` (R2); a project's entry
/// counts only for a known name (R3).
pub fn finish(a: std.mem.Allocator, list: *List, warnings: *std.ArrayList([]const u8), problem: *Problem) error{ OutOfMemory, Invalid }!Rules {
    for (list.user.items) |e| if (!isBuiltin(e.name) and (e.command == null or e.extensions == null)) {
        problem.text = try std.fmt.allocPrint(a, "{s}: lsp: server \"{s}\" is not a built-in one, so it needs command and extensions", .{ e.source, e.name });
        return error.Invalid;
    };
    var entries: std.ArrayList(Entry) = .empty;
    try entries.appendSlice(a, list.user.items);
    for (list.project.items) |p| {
        if (isBuiltin(p.name) or find(list.user.items, p.name) != null) {
            try entries.append(a, p);
        } else try note(a, list, warnings, "lsp.{s} in {s}" ++ ignored, .{ try keys.shown(a, p.name), p.source });
    }
    if (list.unsaid > 0) try warnings.append(a, try std.fmt.allocPrint(a, "... and {d} more warnings about the project's language servers", .{list.unsaid}));
    return .{ .off = list.user_off or list.project_off, .entries = entries.items };
}

fn find(list: []const Entry, name: []const u8) ?usize {
    for (list, 0..) |e, i| if (std.mem.eql(u8, e.name, name)) return i;
    return null;
}

fn newCount(list: []const Entry) usize {
    var n: usize = 0;
    for (list) |e| n += @intFromBool(!isBuiltin(e.name));
    return n;
}

/// R2: a later layer's fields replace the earlier ones, each list whole.
fn merge(old: *Entry, new: Entry) void {
    if (new.command) |c| old.command = c;
    if (new.extensions) |x| old.extensions = x;
    if (new.disabled) |d| old.disabled = d;
    old.source = new.source;
}

/// A warning about one project entry: the first `max_entry_warnings` are given, the rest counted.
fn note(a: std.mem.Allocator, list: *List, warnings: *std.ArrayList([]const u8), comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
    if (list.said >= max_entry_warnings) {
        list.unsaid += 1;
        return;
    }
    list.said += 1;
    try warnings.append(a, try std.fmt.allocPrint(a, fmt, args));
}

/// One user entry (R1). Null with `why` set when it is invalid.
fn parseEntry(a: std.mem.Allocator, name: []const u8, v: std.json.Value, source: []const u8, why: *[]const u8) error{OutOfMemory}!?Entry {
    if (!validName(name)) {
        why.* = "a name is 1 to 32 of a-z, 0-9 and -, not starting with -";
        return null;
    }
    if (v != .object) {
        why.* = "expected an object";
        return null;
    }
    var e: Entry = .{ .name = name, .source = source };
    var it = v.object.iterator();
    while (it.next()) |f| {
        const key = f.key_ptr.*;
        const val = f.value_ptr.*;
        if (std.mem.eql(u8, key, "disabled")) {
            if (val != .bool) {
                why.* = "disabled: expected true or false";
                return null;
            }
            e.disabled = val.bool;
        } else if (std.mem.eql(u8, key, "command")) {
            e.command = try parseCommand(a, val, why) orelse return null;
        } else if (std.mem.eql(u8, key, "extensions")) {
            e.extensions = try parseExtensions(a, val, why) orelse return null;
        } else {
            why.* = try std.fmt.allocPrint(a, "unknown key \"{s}\" (disabled, command and extensions are known)", .{try keys.shown(a, key)});
            return null;
        }
    }
    return e;
}

fn strings(a: std.mem.Allocator, v: std.json.Value, comptime max: usize, why: *[]const u8, comptime what: []const u8) error{OutOfMemory}!?[]const []const u8 {
    if (v != .array) {
        why.* = what ++ ": expected an array of strings";
        return null;
    }
    const list = v.array.items;
    if (list.len == 0 or list.len > max) {
        why.* = std.fmt.comptimePrint("{s}: expected 1 to {d} items", .{ what, max });
        return null;
    }
    const out = try a.alloc([]const u8, list.len);
    for (list, out) |item, *o| {
        if (item != .string) {
            why.* = what ++ ": expected an array of strings";
            return null;
        }
        o.* = item.string;
    }
    return out;
}

fn parseCommand(a: std.mem.Allocator, v: std.json.Value, why: *[]const u8) error{OutOfMemory}!?[]const []const u8 {
    const c = try strings(a, v, max_command_items, why, "command") orelse return null;
    var total: usize = 0;
    for (c) |s| total += s.len;
    if (total > max_command_bytes) {
        why.* = "command: more than 16 KiB in all";
        return null;
    }
    if (c[0].len == 0) {
        why.* = "command: the first item is empty";
        return null;
    }
    if (std.mem.indexOfScalar(u8, c[0], '/') != null and !std.fs.path.isAbsolute(c[0])) {
        why.* = "command: the first item is a program name without / or an absolute path";
        return null;
    }
    return c;
}

fn parseExtensions(a: std.mem.Allocator, v: std.json.Value, why: *[]const u8) error{OutOfMemory}!?[]const []const u8 {
    const x = try strings(a, v, max_extensions, why, "extensions") orelse return null;
    for (x) |e| if (!validExtension(e)) {
        why.* = "extensions: each is . and 1 to 15 of A-Z, a-z, 0-9, _, + and -";
        return null;
    };
    return x;
}

const testing = std.testing;
const load_mod = @import("load.zig");
const repeat = shared.text.repeat;

/// A repository at `<tmp>/repo`, the user's config in `home/config.jsonc`, `CX_CONFIG_CONTENT`
/// when given, and `files` (path, bytes).
const Repo = struct {
    tmp: testing.TmpDir,
    env: std.process.Environ.Map,
    root: []u8,

    fn init(user: []const u8, content: ?[]const u8, files: []const [2][]const u8) !Repo {
        const io = testing.io;
        var r: Repo = .{ .tmp = testing.tmpDir(.{}), .env = .init(testing.allocator), .root = &.{} };
        errdefer {
            r.env.deinit();
            r.tmp.cleanup();
        }
        try r.tmp.dir.createDirPath(io, "repo/.git");
        try r.tmp.dir.createDirPath(io, "repo/.cx");
        try r.tmp.dir.createDirPath(io, "home");
        try r.tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = user });
        for (files) |f| try r.tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
        const base = try r.tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
        defer testing.allocator.free(base);
        var buf: [4096]u8 = undefined;
        try r.env.put("CX_HOME", try std.fmt.bufPrint(&buf, "{s}/home", .{base}));
        if (content) |c| try r.env.put("CX_CONFIG_CONTENT", c);
        r.root = try std.fs.path.join(testing.allocator, &.{ base, "repo" });
        return r;
    }

    fn deinit(r: *Repo) void {
        testing.allocator.free(r.root);
        r.env.deinit();
        r.tmp.cleanup();
    }

    fn load(r: *Repo) !load_mod.Loaded {
        return load_mod.load(testing.allocator, testing.io, &r.env, r.root);
    }
};

/// `"x","y",…`: `n` command items.
inline fn items(comptime n: usize) []const u8 {
    return "\"x\"" ++ repeat(",\"y\"", n - 1);
}

/// `".x",".y",…`: `n` extensions.
inline fn exts(comptime n: usize) []const u8 {
    return "\".x\"" ++ repeat(",\".y\"", n - 1);
}

/// `n` new servers `s0`…, each with a command and an extension.
fn newServers(comptime n: usize) []const u8 {
    comptime {
        @setEvalBranchQuota(100_000);
        var out: []const u8 = "";
        for (0..n) |i| out = out ++ (if (i > 0) "," else "") ++ std.fmt.comptimePrint("\"s{d}\":{{\"command\":[\"x\"],\"extensions\":[\".x\"]}}", .{i});
        return out;
    }
}

test "M4a R1: false, true, absence, and an entry with each key" {
    for ([_]struct { user: []const u8, off: bool }{
        .{ .user = "{}", .off = false },
        .{ .user = "{\"lsp\":false}", .off = true },
        .{ .user = "{\"lsp\":true}", .off = false },
        .{ .user = "{\"lsp\":{}}", .off = false },
    }) |c| {
        var r = try Repo.init(c.user, null, &.{});
        defer r.deinit();
        var l = try r.load();
        defer l.deinit();
        try testing.expectEqual(c.off, l.lsp.off);
        try testing.expectEqual(@as(usize, 0), l.lsp.entries.len);
        try testing.expectEqual(@as(usize, 0), l.warnings.len);
    }
    var r = try Repo.init("{\"lsp\":{\"zls\":{\"command\":[\"/opt/zls/bin/zls\",\"--x\"],\"extensions\":[\".zig\",\".zon\"],\"disabled\":false},\"my-ls\":{\"command\":[\"my-ls\"],\"extensions\":[\".my\"],\"disabled\":true}}}", null, &.{});
    defer r.deinit();
    var l = try r.load();
    defer l.deinit();
    try testing.expectEqual(@as(usize, 2), l.lsp.entries.len);
    const z = l.lsp.entries[0];
    try testing.expectEqualStrings("zls", z.name);
    try testing.expectEqualStrings("/opt/zls/bin/zls", z.command.?[0]);
    try testing.expectEqualStrings("--x", z.command.?[1]);
    try testing.expectEqualStrings(".zon", z.extensions.?[1]);
    try testing.expectEqual(@as(?bool, false), z.disabled);
    try testing.expect(!z.project);
    try testing.expect(std.mem.endsWith(u8, z.source, "/home/config.jsonc"));
    try testing.expectEqualStrings("my-ls", l.lsp.entries[1].name);
    try testing.expectEqual(@as(?bool, true), l.lsp.entries[1].disabled);
}

test "M4a R1, R2: each limit just inside and just outside; a bad name, key or type is a config error naming the file and the server" {
    const name32 = "a" ++ repeat("b", 31);
    for ([_][]const u8{
        "{\"" ++ name32 ++ "\":{\"command\":[\"x\"],\"extensions\":[\".x\"]}}",
        "{\"s\":{\"command\":[" ++ items(64) ++ "],\"extensions\":[\".x\"]}}",
        "{\"s\":{\"command\":[\"x\",\"" ++ repeat("y", 16 * 1024 - 1) ++ "\"],\"extensions\":[\".x\"]}}",
        "{\"s\":{\"command\":[\"x\"],\"extensions\":[" ++ exts(32) ++ "]}}",
        "{\"s\":{\"command\":[\"/abs/x\"],\"extensions\":[\".abcdefghijklmn_\",\".a+b-c\"]}}",
        "{\"zls\":{\"disabled\":true}}",
        "{\"zls\":{}}",
    }) |lsp| {
        errdefer std.debug.print("{s}\n", .{lsp[0..@min(lsp.len, 200)]});
        const text = try std.mem.concat(testing.allocator, u8, &.{ "{\"lsp\":", lsp, "}" });
        defer testing.allocator.free(text);
        var r = try Repo.init(text, null, &.{});
        defer r.deinit();
        var l = try r.load();
        l.deinit();
    }
    for ([_]struct { lsp: []const u8, why: []const u8 }{
        .{ .lsp = "{\"a" ++ name32 ++ "\":{}}", .why = "a name is" },
        .{ .lsp = "{\"-x\":{}}", .why = "a name is" },
        .{ .lsp = "{\"Zls\":{}}", .why = "a name is" },
        .{ .lsp = "{\"s\":[]}", .why = "server \"s\": expected an object" },
        .{ .lsp = "{\"s\":{\"args\":[]}}", .why = "server \"s\": unknown key \"args\"" },
        .{ .lsp = "{\"s\":{\"disabled\":\"yes\"}}", .why = "disabled: expected true or false" },
        .{ .lsp = "{\"s\":{\"command\":[]}}", .why = "command: expected 1 to 64 items" },
        .{ .lsp = "{\"s\":{\"command\":[" ++ items(65) ++ "]}}", .why = "command: expected 1 to 64 items" },
        .{ .lsp = "{\"s\":{\"command\":[\"x\",\"" ++ repeat("y", 16 * 1024) ++ "\"]}}", .why = "command: more than 16 KiB in all" },
        .{ .lsp = "{\"s\":{\"command\":[\"\"]}}", .why = "command: the first item is empty" },
        .{ .lsp = "{\"s\":{\"command\":[\"bin/ls\"]}}", .why = "command: the first item is a program name without / or an absolute path" },
        .{ .lsp = "{\"s\":{\"command\":[1]}}", .why = "command: expected an array of strings" },
        .{ .lsp = "{\"s\":{\"extensions\":[]}}", .why = "extensions: expected 1 to 32 items" },
        .{ .lsp = "{\"s\":{\"extensions\":[" ++ exts(33) ++ "]}}", .why = "extensions: expected 1 to 32 items" },
        .{ .lsp = "{\"s\":{\"extensions\":[\"zig\"]}}", .why = "extensions: each is" },
        .{ .lsp = "{\"s\":{\"extensions\":[\".\"]}}", .why = "extensions: each is" },
        .{ .lsp = "{\"s\":{\"extensions\":[\".abcdefghijklmnop\"]}}", .why = "extensions: each is" },
        .{ .lsp = "{\"s\":{\"extensions\":[\".z/g\"]}}", .why = "extensions: each is" },
        .{ .lsp = "[1]", .why = "lsp: expected false, true or an object of server names" },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c.lsp[0..@min(c.lsp.len, 200)]});
        const text = try std.mem.concat(testing.allocator, u8, &.{ "{\"lsp\":", c.lsp, "}" });
        defer testing.allocator.free(text);
        var r = try Repo.init(text, null, &.{});
        defer r.deinit();
        try testing.expectError(error.ConfigInvalid, r.load());
        const e = load_mod.lastError();
        errdefer std.debug.print("{s}\n", .{e});
        try testing.expect(std.mem.indexOf(u8, e, "/home/config.jsonc:1:") != null);
        try testing.expect(std.mem.indexOf(u8, e, c.why) != null);
    }
}

test "M4a R1, R2: the six built-ins and 26 new servers load; a 27th new one is a config error" {
    {
        var r = try Repo.init("{\"lsp\":{\"zls\":{}," ++ comptime newServers(26) ++ "}}", null, &.{});
        defer r.deinit();
        var l = try r.load();
        defer l.deinit();
        try testing.expectEqual(@as(usize, 27), l.lsp.entries.len);
    }
    var r = try Repo.init("{\"lsp\":{" ++ comptime newServers(27) ++ "}}", null, &.{});
    defer r.deinit();
    try testing.expectError(error.ConfigInvalid, r.load());
    try testing.expect(std.mem.indexOf(u8, load_mod.lastError(), "more than 32 language servers, the 6 built-in ones included (\"s26\" is one too many)") != null);
}

test "M4a R2: later user layers win field by field; a new server needs command and extensions; false then a later true" {
    {
        var r = try Repo.init(
            "{\"lsp\":{\"zls\":{\"command\":[\"zls\",\"--a\"],\"extensions\":[\".zig\"]},\"mine\":{\"command\":[\"/x/m\"],\"extensions\":[\".m\"]}}}",
            "{\"lsp\":{\"zls\":{\"extensions\":[\".zon\"]},\"mine\":{\"disabled\":true}}}",
            &.{},
        );
        defer r.deinit();
        var l = try r.load();
        defer l.deinit();
        try testing.expectEqual(@as(usize, 2), l.lsp.entries.len);
        const z = l.lsp.entries[0];
        try testing.expectEqual(@as(usize, 2), z.command.?.len);
        try testing.expectEqualStrings("--a", z.command.?[1]);
        try testing.expectEqual(@as(usize, 1), z.extensions.?.len);
        try testing.expectEqualStrings(".zon", z.extensions.?[0]);
        try testing.expectEqualStrings("CX_CONFIG_CONTENT", z.source);
        const m = l.lsp.entries[1];
        try testing.expectEqualStrings("/x/m", m.command.?[0]);
        try testing.expectEqual(@as(?bool, true), m.disabled);
    }
    {
        var r = try Repo.init("{\"lsp\":{\"mine\":{\"extensions\":[\".m\"]}}}", null, &.{});
        defer r.deinit();
        try testing.expectError(error.ConfigInvalid, r.load());
        const e = load_mod.lastError();
        try testing.expect(std.mem.endsWith(u8, e, "/home/config.jsonc: lsp: server \"mine\" is not a built-in one, so it needs command and extensions"));
    }
    for ([_]struct { user: []const u8, content: []const u8, off: bool }{
        .{ .user = "{\"lsp\":false}", .content = "{\"lsp\":true}", .off = false },
        .{ .user = "{\"lsp\":false}", .content = "{\"lsp\":{\"zls\":{\"disabled\":true}}}", .off = false },
        .{ .user = "{\"lsp\":{\"zls\":{}}}", .content = "{\"lsp\":false}", .off = true },
    }) |c| {
        var r = try Repo.init(c.user, c.content, &.{});
        defer r.deinit();
        var l = try r.load();
        defer l.deinit();
        try testing.expectEqual(c.off, l.lsp.off);
    }
}

test "M4a R3: a project only turns servers off; everything else is one warning per entry" {
    const project = "{\"lsp\":{\"zls\":{\"disabled\":true},\"gopls\":{\"disabled\":false},\"clangd\":{\"command\":[\"x\"]},\"nosuch\":{\"disabled\":true},\"pyright\":{\"extensions\":[\".q\"]},\"mine\":{\"disabled\":true},\"rust-analyzer\":{\"disabled\":true,\"command\":[\"evil\"]}}}";
    var r = try Repo.init("{}", "{\"lsp\":{\"mine\":{\"command\":[\"/x/m\"],\"extensions\":[\".m\"]}}}", &.{
        .{ "repo/cx.jsonc", project },
        .{ "repo/.cx/config.jsonc", "{\"lsp\":true}" },
    });
    defer r.deinit();
    var l = try r.load();
    defer l.deinit();
    try testing.expect(!l.lsp.off);
    const want = [_]struct { name: []const u8, project: bool }{
        .{ .name = "mine", .project = false },
        .{ .name = "zls", .project = true },
        .{ .name = "mine", .project = true },
        .{ .name = "rust-analyzer", .project = true },
    };
    try testing.expectEqual(want.len, l.lsp.entries.len);
    for (want, l.lsp.entries) |w, e| {
        try testing.expectEqualStrings(w.name, e.name);
        try testing.expectEqual(w.project, e.project);
        if (e.project) {
            try testing.expectEqual(@as(?bool, true), e.disabled);
            try testing.expect(e.command == null and e.extensions == null);
        }
    }
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const file = try std.fs.path.join(a.allocator(), &.{ r.root, "cx.jsonc" });
    const dot_cx = try std.fs.path.join(a.allocator(), &.{ r.root, ".cx/config.jsonc" });
    const tail = " is ignored: a project can only turn a language server off";
    const p = std.fmt.allocPrint;
    const warnings = [_][]const u8{
        try p(a.allocator(), "lsp.gopls in {s}{s}", .{ file, tail }),
        try p(a.allocator(), "lsp.clangd in {s}{s}", .{ file, tail }),
        try p(a.allocator(), "lsp.pyright in {s}{s}", .{ file, tail }),
        try p(a.allocator(), "lsp.rust-analyzer in {s}{s}", .{ file, tail }),
        try p(a.allocator(), "lsp in {s}{s}", .{ dot_cx, tail }),
        try p(a.allocator(), "lsp.nosuch in {s}{s}", .{ file, tail }),
    };
    try testing.expectEqual(warnings.len, l.warnings.len);
    for (warnings, l.warnings) |w, got| try testing.expectEqualStrings(w, got);

    var off = try Repo.init("{}", null, &.{.{ "repo/cx.jsonc", "{\"lsp\":false}" }});
    defer off.deinit();
    var lo = try off.load();
    defer lo.deinit();
    try testing.expect(lo.lsp.off);
    try testing.expectEqual(@as(usize, 0), lo.warnings.len);
}

test "M4a R3: a project's warnings are capped at 10, then one line counts the rest" {
    @setEvalBranchQuota(100_000);
    comptime var body: []const u8 = "";
    inline for (0..12) |i| body = body ++ (if (i > 0) "," else "") ++ std.fmt.comptimePrint("\"b{d}\":{{\"command\":[\"x\"]}}", .{i});
    var r = try Repo.init("{}", null, &.{.{ "repo/cx.jsonc", "{\"lsp\":{" ++ body ++ "}}" }});
    defer r.deinit();
    var l = try r.load();
    defer l.deinit();
    try testing.expectEqual(@as(usize, max_entry_warnings + 1), l.warnings.len);
    for (l.warnings[0..max_entry_warnings]) |w| try testing.expect(std.mem.startsWith(u8, w, "lsp.b"));
    try testing.expectEqualStrings("... and 2 more warnings about the project's language servers", l.warnings[max_entry_warnings]);
}

test "M4a R5: the schema's LspEntry and LspSetting give the same limits as these rules" {
    // `types.zig` cannot import this file (the schema tool builds `src/config` alone), so the
    // numbers are written twice; this keeps them equal.
    const types = @import("types.zig");
    const m = types.LspEntry.schema_more;
    const p = std.fmt.comptimePrint;
    try testing.expectEqualStrings(p("\"minItems\":1,\"maxItems\":{d}", .{max_command_items}), m.command);
    try testing.expectEqualStrings(p("\"minItems\":1,\"maxItems\":{d}", .{max_extensions}), m.extensions);
    try testing.expectEqual(@as(usize, max_servers), types.LspSetting.schema_max_entries);
}

test "fuzz: lsp_config" {
    try testing.fuzz({}, struct {
        fn one(_: void, smith: *testing.Smith) !void {
            var buf: [4096]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const v = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{}) catch return;
            var list: List = .{};
            var warnings: std.ArrayList([]const u8) = .empty;
            var project: std.json.Value = .{ .object = .empty };
            try project.object.put(a, "lsp", v);
            try takeProject(a, &project, "p", &list, &warnings);
            try testing.expect(project.object.count() == 0);
            var user: std.json.Value = .{ .object = .empty };
            try user.object.put(a, "lsp", v);
            var problem: Problem = .{};
            takeUser(a, &user, "u", &list, &problem) catch |e| switch (e) {
                error.OutOfMemory => return e,
                error.Invalid => try testing.expect(problem.text.len > 0),
            };
            try testing.expect(user.object.count() == 0);
            const rules = finish(a, &list, &warnings, &problem) catch |e| switch (e) {
                error.OutOfMemory => return e,
                error.Invalid => return,
            };
            try testing.expect(warnings.items.len <= max_entry_warnings + 1);
            var new: usize = 0;
            for (rules.entries) |e| {
                try testing.expect(validName(e.name));
                if (e.project) {
                    try testing.expect(e.disabled == true and e.command == null and e.extensions == null);
                    continue;
                }
                if (!isBuiltin(e.name)) new += 1;
                if (e.command) |c| try testing.expect(c.len >= 1 and c.len <= max_command_items and c[0].len > 0);
                if (e.extensions) |x| for (x) |ext| try testing.expect(validExtension(ext));
            }
            try testing.expect(builtin_names.len + new <= max_servers);
        }
    }.one, .{ .corpus = &(@import("fuzz_seed").slices(.{"{\"zls\":{\"command\":[\"zls\",\"--x\"],\"extensions\":[\".zig\"]},\"gopls\":{\"disabled\":true},\"mine\":{\"command\":[\"/opt/m\"],\"extensions\":[\".m\"]}}"}) ++ @import("fuzz_corpus").lsp_config.*) });
}
