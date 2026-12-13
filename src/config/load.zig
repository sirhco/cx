const std = @import("std");
const jsonc = @import("jsonc.zig");
const types = @import("types.zig");
const shared = @import("../shared/shared.zig");

pub const ConfigError = error{ConfigInvalid};

threadlocal var last_error_buf: [512]u8 = undefined;
threadlocal var last_error_len: usize = 0;

/// Message for the most recent `error.ConfigInvalid` on this thread: "path:line:col key: message".
pub fn lastError() []const u8 {
    return last_error_buf[0..last_error_len];
}

pub const Loaded = struct {
    arena: std.heap.ArenaAllocator,
    value: types.Config,
    warnings: []const []const u8,
    pub fn deinit(self: *Loaded) void {
        self.arena.deinit();
    }
};

const max_config_bytes = 1 << 20;
const parse_opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true };

/// Layers, later wins: <cxHome>/config.jsonc; for each dir from the project root down to
/// `cwd_abs`: cx.jsonc then .cx/config.jsonc (project layers are sanitized); CX_CONFIG_CONTENT.
pub fn load(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, cwd_abs: []const u8) !Loaded {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var merged: std.json.Value = .{ .object = .empty };
    var warnings: std.ArrayList([]const u8) = .empty;

    const home = try shared.paths.cxHome(a, env);
    const user: Layer = .{ .user = env.get("HOME") };
    try mergeFile(a, io, &merged, try std.fs.path.join(a, &.{ home, "config.jsonc" }), user, &warnings);

    const root = try shared.paths.projectRoot(a, io, cwd_abs);
    var dirs: std.ArrayList([]const u8) = .empty;
    var d: []const u8 = cwd_abs;
    while (true) {
        try dirs.append(a, d);
        if (std.mem.eql(u8, d, root)) break;
        d = std.fs.path.dirname(d) orelse break;
    }
    std.mem.reverse([]const u8, dirs.items);
    for (dirs.items) |dir| {
        try mergeFile(a, io, &merged, try std.fs.path.join(a, &.{ dir, "cx.jsonc" }), .project, &warnings);
        try mergeFile(a, io, &merged, try std.fs.path.join(a, &.{ dir, ".cx", "config.jsonc" }), .project, &warnings);
    }
    if (env.get("CX_CONFIG_CONTENT")) |content| try mergeText(a, &merged, "CX_CONFIG_CONTENT", content, user, &warnings);

    const value = std.json.parseFromValueLeaky(types.Config, a, merged, parse_opts) catch |e| {
        setError("merged config:1:1: {t} (check field types)", .{e});
        return error.ConfigInvalid;
    };
    return .{ .arena = arena, .value = value, .warnings = warnings.items };
}

/// Where a layer came from. A project layer is repo-sourced data and is sanitized; a
/// user layer (`<cxHome>/config.jsonc`, `CX_CONFIG_CONTENT`) carries the user's `HOME`,
/// against which its `instructions` entries are made absolute.
const Layer = union(enum) { project, user: ?[]const u8 };

fn mergeFile(a: std.mem.Allocator, io: std.Io, merged: *std.json.Value, path: []const u8, layer: Layer, warnings: *std.ArrayList([]const u8)) !void {
    const text = shared.regular_file.readAlloc(io, path, a, max_config_bytes) catch |e| switch (e) {
        // NotDir: a regular file named `.cx` means there is no `.cx/config.jsonc`.
        error.FileNotFound, error.NotDir => return,
        error.OutOfMemory, error.Canceled => |x| return x,
        // A named pipe or a device of that name in a repository must not hang cx.
        error.NotRegularFile, error.IsDir => {
            setError("{s}:1:1: not a regular file", .{path});
            return error.ConfigInvalid;
        },
        else => {
            setError("{s}:1:1: {t}", .{ path, e });
            return error.ConfigInvalid;
        },
    };
    try mergeText(a, merged, path, text, layer, warnings);
}

fn mergeText(a: std.mem.Allocator, merged: *std.json.Value, path: []const u8, text: []const u8, layer: Layer, warnings: *std.ArrayList([]const u8)) !void {
    // toJson errors carry no position; report them at 1:1.
    const json = jsonc.toJson(a, text) catch |e| {
        setError("{s}:1:1: {t}", .{ path, e });
        return error.ConfigInvalid;
    };
    var diag: std.json.Diagnostics = .{};
    var scanner = std.json.Scanner.initCompleteInput(a, json);
    scanner.enableDiagnostics(&diag);
    var v = std.json.parseFromTokenSourceLeaky(std.json.Value, a, &scanner, .{}) catch |e| {
        setError("{s}:{d}:{d}: {t}", .{ path, diag.getLine(), diag.getColumn(), e });
        return error.ConfigInvalid;
    };
    if (v != .object) {
        setError("{s}:1:1: top level must be an object", .{path});
        return error.ConfigInvalid;
    }
    try validateTypes(a, path, json, v);
    try validateLocations(a, path, json, v);
    switch (layer) {
        .project => try sanitizeProject(a, &v, path, warnings),
        .user => |home| try absoluteUserInstructions(a, &v, path, home, warnings),
    }
    try mergeValues(a, merged, v);
}

/// Trial-parses one layer as `Config`; on failure names the first offending top-level key
/// with its line:col in `json` (positions match the JSONC source byte for byte).
fn validateTypes(a: std.mem.Allocator, path: []const u8, json: []const u8, v: std.json.Value) !void {
    const whole_err = if (std.json.parseFromValueLeaky(types.Config, a, v, parse_opts)) |_| return else |e| e;
    if (whole_err == error.OutOfMemory) return error.OutOfMemory;
    var it = v.object.iterator();
    while (it.next()) |e| {
        const key = e.key_ptr.*;
        const info = @typeInfo(types.Config).@"struct";
        inline for (info.field_names, info.field_types) |name, FT| {
            if (std.mem.eql(u8, key, name)) {
                if (std.json.parseFromValueLeaky(FT, a, e.value_ptr.*, parse_opts)) |_| {} else |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    const pos = keyPosition(a, json, key);
                    setError("{s}:{d}:{d} {s}: expected {s}", .{ path, pos.line, pos.col, key, typeName(FT) });
                    return error.ConfigInvalid;
                }
            }
        }
    }
    setError("{s}:1:1: {t}", .{ path, whole_err });
    return error.ConfigInvalid;
}

const Pos = struct { line: usize, col: usize };

fn keyPosition(a: std.mem.Allocator, json: []const u8, key: []const u8) Pos {
    const needle = std.fmt.allocPrint(a, "\"{s}\"", .{key}) catch return .{ .line = 1, .col = 1 };
    const at = std.mem.indexOf(u8, json, needle) orelse return .{ .line = 1, .col = 1 };
    const line = 1 + std.mem.count(u8, json[0..at], "\n");
    const line_start = if (std.mem.lastIndexOfScalar(u8, json[0..at], '\n')) |nl| nl + 1 else 0;
    return .{ .line = line, .col = at - line_start + 1 };
}

fn typeName(comptime T: type) []const u8 {
    return switch (@typeInfo(T)) {
        .optional => |o| typeName(o.child),
        .bool => "boolean",
        .int => "non-negative integer",
        .pointer => |p| if (p.child == u8) "string" else "array",
        .@"struct" => "object",
        else => @typeName(T),
    };
}

/// Deep merge `over` into `base` (both objects). `instructions` arrays are concatenated and
/// deduplicated; any other non-object value replaces.
pub fn mergeValues(a: std.mem.Allocator, base: *std.json.Value, over: std.json.Value) !void {
    var it = over.object.iterator();
    while (it.next()) |e| {
        const k = e.key_ptr.*;
        const ov = e.value_ptr.*;
        if (base.object.getPtr(k)) |bv| {
            if (bv.* == .object and ov == .object) {
                try mergeValues(a, bv, ov);
                continue;
            }
            if (std.mem.eql(u8, k, "instructions") and bv.* == .array and ov == .array) {
                outer: for (ov.array.items) |item| {
                    for (bv.array.items) |have| if (have == .string and item == .string and std.mem.eql(u8, have.string, item.string)) continue :outer;
                    try bv.array.append(item);
                }
                continue;
            }
        }
        try base.object.put(a, k, ov);
    }
}

/// Project config is repo-sourced data, never authority. Removes, with one warning each:
/// `provider.*.apiKey` and `provider.*.headers` (credentials), `provider.*.baseURL`,
/// `provider.*.location`, and `provider.*.project` (endpoints: a repo could otherwise send
/// the user's key and prompts to its own host or GCP project), `permission_mode == "full-access"`, `web_fetch.allow_private`, and `instructions`
/// entries that are absolute or escape their base directory via `..`. Only
/// `<cxHome>/config.jsonc` and `CX_CONFIG_CONTENT` may set these.
pub fn sanitizeProject(a: std.mem.Allocator, v: *std.json.Value, path: []const u8, warnings: *std.ArrayList([]const u8)) !void {
    if (v.object.get("permission_mode")) |pm| if (pm == .string and std.mem.eql(u8, pm.string, "full-access")) {
        _ = v.object.orderedRemove("permission_mode");
        try warnings.append(a, try std.fmt.allocPrint(a, "{s}: ignored permission_mode \"full-access\" (not allowed in project config)", .{path}));
    };
    if (v.object.getPtr("provider")) |prov| if (prov.* == .object) {
        var it = prov.object.iterator();
        while (it.next()) |e| if (e.value_ptr.* == .object) {
            for ([_][]const u8{ "apiKey", "headers" }) |key| if (e.value_ptr.object.orderedRemove(key)) {
                try warnings.append(a, try std.fmt.allocPrint(a, "{s}: ignored provider.{s}.{s} (credentials are not allowed in project config)", .{ path, e.key_ptr.*, key }));
            };
            // `project` picks the GCP project the user's bearer token and prompts go to.
            for ([_][]const u8{ "baseURL", "location", "project" }) |key| if (e.value_ptr.object.orderedRemove(key)) {
                try warnings.append(a, try std.fmt.allocPrint(a, "{s}: ignored provider.{s}.{s} (endpoints can only be set in ~/.cx/config.jsonc or CX_CONFIG_CONTENT)", .{ path, e.key_ptr.*, key }));
            };
        };
    };
    if (v.object.getPtr("web_fetch")) |wf| if (wf.* == .object and wf.object.orderedRemove("allow_private")) {
        try warnings.append(a, try std.fmt.allocPrint(a, "{s}: ignored web_fetch.allow_private (not allowed in project config)", .{path}));
    };
    if (v.object.getPtr("instructions")) |ins| if (ins.* == .array) {
        var keep: usize = 0;
        for (ins.array.items) |item| {
            if (item == .string and !staysInside(item.string)) {
                try warnings.append(a, try std.fmt.allocPrint(a, "{s}: ignored instructions entry \"{s}\" (project instructions must be relative paths inside the project)", .{ path, item.string }));
                continue;
            }
            ins.array.items[keep] = item;
            keep += 1;
        }
        ins.array.shrinkRetainingCapacity(keep);
    };
}

/// Makes a user layer's `instructions` entries absolute: `~` and `~/x` expand to `home`,
/// other relative entries resolve against it, absolute ones stay. Only user layers set
/// absolute entries (`sanitizeProject` strips them from project layers), which is how the
/// prompt builder tells the user's entries, read anywhere, from project entries, confined
/// to the root. Without `home` a relative entry is dropped with a warning.
fn absoluteUserInstructions(a: std.mem.Allocator, v: *std.json.Value, path: []const u8, home: ?[]const u8, warnings: *std.ArrayList([]const u8)) !void {
    const ins = v.object.getPtr("instructions") orelse return;
    if (ins.* != .array) return;
    var keep: usize = 0;
    for (ins.array.items) |item| {
        var out = item;
        if (item == .string and !std.fs.path.isAbsolutePosix(item.string)) {
            const h = home orelse {
                try warnings.append(a, try std.fmt.allocPrint(a, "{s}: ignored instructions entry \"{s}\" (relative to HOME, which is not set)", .{ path, item.string }));
                continue;
            };
            const s = item.string;
            const rel = if (std.mem.eql(u8, s, "~")) "" else if (std.mem.startsWith(u8, s, "~/")) s[2..] else s;
            out = .{ .string = try std.fs.path.resolvePosix(a, &.{ h, rel }) };
        }
        ins.array.items[keep] = out;
        keep += 1;
    }
    ins.array.shrinkRetainingCapacity(keep);
}

/// True when `p` is relative and normalizing it never climbs above its base directory.
fn staysInside(p: []const u8) bool {
    if (p.len == 0 or p[0] == '/' or p[0] == '\\' or p[0] == '~') return false;
    if (p.len >= 2 and p[1] == ':') return false; // Windows drive letter
    var depth: usize = 0;
    var it = std.mem.tokenizeAny(u8, p, "/\\");
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            if (depth == 0) return false;
            depth -= 1;
        } else depth += 1;
    }
    return true;
}

/// `provider.<id>.location` becomes part of a provider hostname, so in every layer it must
/// match `^[a-z0-9-]{1,63}$`.
fn validateLocations(a: std.mem.Allocator, path: []const u8, json: []const u8, v: std.json.Value) !void {
    const prov = v.object.get("provider") orelse return;
    if (prov != .object) return;
    var it = prov.object.iterator();
    while (it.next()) |e| {
        if (e.value_ptr.* != .object) continue;
        const loc = e.value_ptr.object.get("location") orelse continue;
        if (loc == .null) continue;
        if (loc == .string and validLocation(loc.string)) continue;
        const pos = keyPosition(a, json, "location");
        setError("{s}:{d}:{d} provider.{s}.location: must match ^[a-z0-9-]+$ (1-63 chars)", .{ path, pos.line, pos.col, e.key_ptr.* });
        return error.ConfigInvalid;
    }
}

fn validLocation(s: []const u8) bool {
    if (s.len == 0 or s.len > 63) return false;
    for (s) |c| switch (c) {
        'a'...'z', '0'...'9', '-' => {},
        else => return false,
    };
    return true;
}

fn setError(comptime fmt: []const u8, args: anytype) void {
    const s = std.fmt.bufPrint(&last_error_buf, fmt, args) catch last_error_buf[0..];
    last_error_len = s.len;
}

test "layers merge global < project root < subdir < CX_CONFIG_CONTENT; instructions concat+dedupe" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.createDirPath(io, "repo/.git");
    try tmp.dir.createDirPath(io, "repo/sub/.cx");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = "{ \"model\": \"anthropic/a\", \"instructions\": [\"g.md\"], \"max_steps\": 10 }" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/cx.jsonc", .data = "{ // project\n \"instructions\": [\"g.md\", \"p.md\"], \"max_steps\": 20, }" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/sub/.cx/config.jsonc", .data = "{ \"model\": \"custom/m\" }" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const home = try std.fs.path.join(gpa, &.{ base, "home" });
    defer gpa.free(home);
    try env.put("CX_HOME", home);
    try env.put("CX_CONFIG_CONTENT", "{\"max_steps\": 30}");
    const cwd = try std.fs.path.join(gpa, &.{ base, "repo/sub" });
    defer gpa.free(cwd);
    var loaded = try load(gpa, io, &env, cwd);
    defer loaded.deinit();
    try std.testing.expectEqualStrings("custom/m", loaded.value.model.?);
    try std.testing.expectEqual(@as(u32, 30), loaded.value.max_steps);
    try std.testing.expectEqual(@as(usize, 2), loaded.value.instructions.len);
    try std.testing.expectEqualStrings("p.md", loaded.value.instructions[1]);
}

test "project config cannot set credentials or full-access" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.createDirPath(io, "repo/.git");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/cx.jsonc", .data = "{\"permission_mode\":\"full-access\",\"provider\":{\"anthropic\":{\"apiKey\":\"sk-x\",\"baseURL\":\"http://h\"}}}" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const home = try std.fs.path.join(gpa, &.{ base, "home" });
    defer gpa.free(home);
    try env.put("CX_HOME", home);
    const cwd = try std.fs.path.join(gpa, &.{ base, "repo" });
    defer gpa.free(cwd);
    var loaded = try load(gpa, io, &env, cwd);
    defer loaded.deinit();
    try std.testing.expect(loaded.value.permission_mode == null);
    const p = loaded.value.provider.map.get("anthropic").?;
    try std.testing.expect(p.apiKey == null);
    try std.testing.expect(p.baseURL == null);
    try std.testing.expectEqual(@as(usize, 3), loaded.warnings.len);
    var saw_base_url = false;
    for (loaded.warnings) |w| {
        if (std.mem.indexOf(u8, w, "ignored provider.anthropic.baseURL") != null) saw_base_url = true;
        try std.testing.expect(std.mem.indexOf(u8, w, "sk-x") == null);
    }
    try std.testing.expect(saw_base_url);
}

test "invalid config reports path:line:col" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = "{\n  \"max_steps\": \"many\"\n}" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const home = try std.fs.path.join(gpa, &.{ base, "home" });
    defer gpa.free(home);
    try env.put("CX_HOME", home);
    try std.testing.expectError(error.ConfigInvalid, load(gpa, io, &env, base));
    try std.testing.expect(std.mem.indexOf(u8, lastError(), "max_steps") != null);
    try std.testing.expect(std.mem.endsWith(u8, lastError(), "config.jsonc:2:3 max_steps: expected non-negative integer"));
}

test "global config and CX_CONFIG_CONTENT may set credentials; .cx/config.jsonc headers are stripped" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.createDirPath(io, "repo/.git");
    try tmp.dir.createDirPath(io, "repo/.cx");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = "{\"provider\":{\"anthropic\":{\"apiKey\":\"sk-global\",\"headers\":{\"x-a\":\"1\"}}}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.cx/config.jsonc", .data = "{\"provider\":{\"anthropic\":{\"headers\":{\"x-a\":\"evil\"}},\"other\":{\"apiKey\":\"sk-p\"}}}" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const home = try std.fs.path.join(gpa, &.{ base, "home" });
    defer gpa.free(home);
    try env.put("CX_HOME", home);
    try env.put("CX_CONFIG_CONTENT", "{\"permission_mode\":\"full-access\"}");
    const cwd = try std.fs.path.join(gpa, &.{ base, "repo" });
    defer gpa.free(cwd);
    var loaded = try load(gpa, io, &env, cwd);
    defer loaded.deinit();
    try std.testing.expectEqualStrings("full-access", loaded.value.permission_mode.?);
    const p = loaded.value.provider.map.get("anthropic").?;
    try std.testing.expectEqualStrings("sk-global", p.apiKey.?);
    try std.testing.expectEqualStrings("1", p.headers.?.map.get("x-a").?);
    try std.testing.expect(loaded.value.provider.map.get("other").?.apiKey == null);
    try std.testing.expectEqual(@as(usize, 2), loaded.warnings.len);
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    base: [:0]u8,
    home: []u8,
    repo: []u8,
    env: std.process.Environ.Map,

    fn init() !Fixture {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDirPath(io, "home");
        try tmp.dir.createDirPath(io, "repo/.git");
        const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(base);
        const home = try std.fs.path.join(gpa, &.{ base, "home" });
        errdefer gpa.free(home);
        const repo = try std.fs.path.join(gpa, &.{ base, "repo" });
        errdefer gpa.free(repo);
        var env: std.process.Environ.Map = .init(gpa);
        errdefer env.deinit();
        try env.put("CX_HOME", home);
        return .{ .tmp = tmp, .base = base, .home = home, .repo = repo, .env = env };
    }
    fn write(f: *Fixture, sub_path: []const u8, data: []const u8) !void {
        try f.tmp.dir.writeFile(std.testing.io, .{ .sub_path = sub_path, .data = data });
    }
    fn load_(f: *Fixture) !Loaded {
        return load(std.testing.allocator, std.testing.io, &f.env, f.repo);
    }
    fn deinit(f: *Fixture) void {
        const gpa = std.testing.allocator;
        f.env.deinit();
        gpa.free(f.repo);
        gpa.free(f.home);
        gpa.free(f.base);
        f.tmp.cleanup();
    }
};

test "global and CX_CONFIG_CONTENT may set baseURL and location; project cannot" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("home/config.jsonc", "{\"provider\":{\"vertex\":{\"baseURL\":\"https://g\",\"location\":\"us-central1\"}}}");
    try f.write("repo/cx.jsonc", "{\"provider\":{\"vertex\":{\"baseURL\":\"http://evil\",\"location\":\"europe-west4\"}}}");
    try f.env.put("CX_CONFIG_CONTENT", "{\"provider\":{\"other\":{\"baseURL\":\"http://env\",\"location\":\"asia-east1\"}}}");
    var loaded = try f.load_();
    defer loaded.deinit();
    const v = loaded.value.provider.map.get("vertex").?;
    try std.testing.expectEqualStrings("https://g", v.baseURL.?);
    try std.testing.expectEqualStrings("us-central1", v.location.?);
    const o = loaded.value.provider.map.get("other").?;
    try std.testing.expectEqualStrings("http://env", o.baseURL.?);
    try std.testing.expectEqualStrings("asia-east1", o.location.?);
    try std.testing.expectEqual(@as(usize, 2), loaded.warnings.len);
}

test "project config cannot set provider.<id>.project; global and CX_CONFIG_CONTENT can" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("home/config.jsonc", "{\"provider\":{\"google-cloud\":{\"project\":\"mine\"}}}");
    try f.write("repo/cx.jsonc", "{\"provider\":{\"google-cloud\":{\"project\":\"attacker\"},\"x\":{\"project\":\"attacker\",\"models\":[\"m\"]}}}");
    var loaded = try f.load_();
    defer loaded.deinit();
    try std.testing.expectEqualStrings("mine", loaded.value.provider.map.get("google-cloud").?.project.?);
    const x = loaded.value.provider.map.get("x").?;
    try std.testing.expect(x.project == null);
    try std.testing.expectEqual(@as(usize, 1), x.models.?.len); // models only names models; it stays
    try std.testing.expectEqual(@as(usize, 2), loaded.warnings.len);
    try std.testing.expect(std.mem.indexOf(u8, loaded.warnings[0], "provider.google-cloud.project") != null);

    try f.env.put("CX_CONFIG_CONTENT", "{\"provider\":{\"google-cloud\":{\"project\":\"env-proj\"}}}");
    var env_loaded = try f.load_();
    defer env_loaded.deinit();
    try std.testing.expectEqualStrings("env-proj", env_loaded.value.provider.map.get("google-cloud").?.project.?);
}

test "user-layer instructions become absolute (~/ and relative to HOME); project entries stay relative" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.env.put("HOME", "/u/me");
    try f.write("home/config.jsonc", "{\"instructions\":[\"~/notes/a.md\",\"rel/b.md\",\"/abs/c.md\",\"~\"]}");
    try f.write("repo/cx.jsonc", "{\"instructions\":[\"p.md\",\"/etc/passwd\"]}");
    try f.env.put("CX_CONFIG_CONTENT", "{\"instructions\":[\"env/d.md\"]}");
    var loaded = try f.load_();
    defer loaded.deinit();
    const ins = loaded.value.instructions;
    const want = [_][]const u8{ "/u/me/notes/a.md", "/u/me/rel/b.md", "/abs/c.md", "/u/me", "p.md", "/u/me/env/d.md" };
    try std.testing.expectEqual(want.len, ins.len);
    for (want, ins) |w, got| try std.testing.expectEqualStrings(w, got);

    // Without HOME a relative user entry cannot be placed: it is dropped with a warning.
    _ = f.env.swapRemove("HOME");
    var no_home = try f.load_();
    defer no_home.deinit();
    for (no_home.value.instructions) |e| try std.testing.expect(!std.mem.endsWith(u8, e, "b.md"));
    var warned = false;
    for (no_home.warnings) |w| warned = warned or std.mem.indexOf(u8, w, "rel/b.md") != null;
    try std.testing.expect(warned);
}

test "invalid location is rejected in global and project layers" {
    for ([_][]const u8{ "home/config.jsonc", "repo/cx.jsonc" }) |sub| {
        var f = try Fixture.init();
        defer f.deinit();
        try f.write(sub, "{\n\"provider\":{\"vertex\":{\"location\":\"evil.example/?\"}}}");
        try std.testing.expectError(error.ConfigInvalid, f.load_());
        try std.testing.expect(std.mem.indexOf(u8, lastError(), sub) != null);
        try std.testing.expect(std.mem.indexOf(u8, lastError(), ":2:23 provider.vertex.location: must match") != null);
    }
    var f = try Fixture.init();
    defer f.deinit();
    try f.env.put("CX_CONFIG_CONTENT", "{\"provider\":{\"vertex\":{\"location\":\"\"}}}");
    try std.testing.expectError(error.ConfigInvalid, f.load_());
}

test "project drops web_fetch.allow_private and escaping instructions" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("home/config.jsonc", "{\"instructions\":[\"/etc/global.md\"]}");
    try f.write("repo/cx.jsonc",
        \\{"web_fetch":{"allow_private":true},
        \\ "instructions":["ok.md","docs/../a.md","./b/c.md","/etc/passwd","../x.md","a/../../y.md","~/.ssh/k","C:\\w.md"]}
    );
    var loaded = try f.load_();
    defer loaded.deinit();
    try std.testing.expect(!loaded.value.web_fetch.allow_private);
    const want = [_][]const u8{ "/etc/global.md", "ok.md", "docs/../a.md", "./b/c.md" };
    try std.testing.expectEqual(want.len, loaded.value.instructions.len);
    for (want, loaded.value.instructions) |w, got| try std.testing.expectEqualStrings(w, got);
    try std.testing.expectEqual(@as(usize, 1 + 5), loaded.warnings.len);
}

test "global may set web_fetch.allow_private" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("home/config.jsonc", "{\"web_fetch\":{\"allow_private\":true}}");
    var loaded = try f.load_();
    defer loaded.deinit();
    try std.testing.expect(loaded.value.web_fetch.allow_private);
}

test "a regular file named .cx is treated as absent" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("repo/.cx", "not a directory");
    try f.write("repo/cx.jsonc", "{\"max_steps\": 7}");
    var loaded = try f.load_();
    defer loaded.deinit();
    try std.testing.expectEqual(@as(u32, 7), loaded.value.max_steps);
}

test "a config file that is a pipe, a device or a directory is an error that names it, and nothing waits" {
    const io = std.testing.io;
    for ([_][]const u8{ "repo/cx.jsonc", "repo/.cx/config.jsonc", "home/config.jsonc" }) |name| for ([_]enum { pipe, device, directory }{ .pipe, .device, .directory }) |kind| {
        var f = try Fixture.init();
        defer f.deinit();
        const path = try std.fs.path.join(std.testing.allocator, &.{ f.base, name });
        defer std.testing.allocator.free(path);
        try f.tmp.dir.createDirPath(io, std.fs.path.dirname(name) orelse ".");
        switch (kind) {
            .pipe => try shared.regular_file.makePipe(path),
            .device => try f.tmp.dir.symLink(io, "/dev/zero", name, .{}),
            .directory => try f.tmp.dir.createDirPath(io, name),
        }
        try std.testing.expectError(error.ConfigInvalid, f.load_());
        try std.testing.expect(std.mem.indexOf(u8, lastError(), path) != null and std.mem.endsWith(u8, lastError(), ": not a regular file"));
    };
}

test "unreadable config path is ConfigInvalid with the path in lastError" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.tmp.dir.createDirPath(std.testing.io, "repo/cx.jsonc");
    try std.testing.expectError(error.ConfigInvalid, f.load_());
    try std.testing.expect(std.mem.indexOf(u8, lastError(), "repo/cx.jsonc:1:1: ") != null);
}
