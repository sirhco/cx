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
    try mergeFile(a, io, &merged, try std.fs.path.join(a, &.{ home, "config.jsonc" }), false, &warnings);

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
        try mergeFile(a, io, &merged, try std.fs.path.join(a, &.{ dir, "cx.jsonc" }), true, &warnings);
        try mergeFile(a, io, &merged, try std.fs.path.join(a, &.{ dir, ".cx", "config.jsonc" }), true, &warnings);
    }
    if (env.get("CX_CONFIG_CONTENT")) |content| try mergeText(a, &merged, "CX_CONFIG_CONTENT", content, false, &warnings);

    const value = std.json.parseFromValueLeaky(types.Config, a, merged, parse_opts) catch |e| {
        setError("merged config:1:1: {t} (check field types)", .{e});
        return error.ConfigInvalid;
    };
    return .{ .arena = arena, .value = value, .warnings = warnings.items };
}

fn mergeFile(a: std.mem.Allocator, io: std.Io, merged: *std.json.Value, path: []const u8, is_project: bool, warnings: *std.ArrayList([]const u8)) !void {
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_config_bytes)) catch |e| switch (e) {
        error.FileNotFound => return,
        else => return e,
    };
    try mergeText(a, merged, path, text, is_project, warnings);
}

fn mergeText(a: std.mem.Allocator, merged: *std.json.Value, path: []const u8, text: []const u8, is_project: bool, warnings: *std.ArrayList([]const u8)) !void {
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
    if (is_project) try sanitizeProject(a, &v, path, warnings);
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

/// Project config is repo-sourced data: strip provider credentials and full-access mode.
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
        };
    };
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
    try std.testing.expectEqualStrings("http://h", p.baseURL.?);
    try std.testing.expectEqual(@as(usize, 2), loaded.warnings.len);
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
