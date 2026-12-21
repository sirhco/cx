const std = @import("std");
const jsonc = @import("jsonc.zig");
const types = @import("types.zig");
const keys = @import("keys.zig");
const permission_rules = @import("permission_rules.zig");
const hook_rules = @import("hook_rules.zig");
const mcp_rules = @import("mcp_rules.zig");
const lsp_rules = @import("lsp_rules.zig");
const agent_rules = @import("agent_rules.zig");
const workflow_rules = @import("workflow_rules.zig");
const permissions = @import("../permissions/permissions.zig");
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
    /// `permissions` of the user's layers and of the project's, each in the order of the layers.
    user_rules: []const permissions.Rule,
    project_rules: []const permissions.Rule,
    /// `hooks` of the user's layers and of the project's, each in the order of the layers (M2c R2).
    user_hooks: []const hook_rules.Hook,
    project_hooks: []const hook_rules.Hook,
    /// `mcp` of the user's layers and of the project's (M3a R2, R3): the project's after every
    /// skip, with each local server's folder resolved.
    user_mcp: []const mcp_rules.Server,
    project_mcp: []const mcp_rules.Server,
    /// `agent` of the user's layers (M3b R3); a project's is dropped with a warning.
    user_agents: agent_rules.UserAgents = .{},
    /// `lsp` of every layer (M4a R1–R3).
    lsp: lsp_rules.Rules = .{},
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
    var rules: Rules = .{};

    const home = try shared.paths.cxHome(a, env);
    const user: Layer = .{ .user = env.get("HOME") };
    try mergeFile(a, io, &merged, try std.fs.path.join(a, &.{ home, "config.jsonc" }), user, &rules, &warnings);

    const root = try shared.paths.projectRoot(a, io, cwd_abs);
    var dirs: std.ArrayList([]const u8) = .empty;
    var d: []const u8 = cwd_abs;
    while (true) {
        try dirs.append(a, d);
        if (std.mem.eql(u8, d, root)) break;
        d = std.fs.path.dirname(d) orelse break;
    }
    std.mem.reverse([]const u8, dirs.items);
    // In the home folder `.cx/config.jsonc` is the user's, not a project's.
    const users = try realPath(a, io, try std.fs.path.join(a, &.{ home, "config.jsonc" }));
    for (dirs.items) |dir| for ([_][]const u8{ "cx.jsonc", ".cx/config.jsonc" }) |name| {
        const path = try std.fs.path.join(a, &.{ dir, name });
        if (users) |u| if (try realPath(a, io, path)) |p| if (std.mem.eql(u8, u, p)) continue;
        try mergeFile(a, io, &merged, path, .project, &rules, &warnings);
    };
    if (env.get("CX_CONFIG_CONTENT")) |content| try mergeText(a, &merged, "CX_CONFIG_CONTENT", content, user, &rules, &warnings);

    var mcp_problem: mcp_rules.Problem = .{};
    mcp_rules.finish(a, io, root, &rules.user_mcp, &rules.project_mcp, &warnings, &mcp_problem) catch |e| switch (e) {
        error.OutOfMemory, error.Canceled => |x| return x,
        error.Invalid => {
            setError("{s}", .{mcp_problem.text});
            return error.ConfigInvalid;
        },
    };
    var lsp_problem: lsp_rules.Problem = .{};
    const lsp = lsp_rules.finish(a, &rules.lsp, &warnings, &lsp_problem) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => {
            setError("{s}", .{lsp_problem.text});
            return error.ConfigInvalid;
        },
    };
    try keys.warn(a, &.{ rules.user_unknown.items, rules.project_unknown.items }, &warnings);
    try permission_rules.warnOfStars(a, &.{ rules.user.items, rules.project.items }, &warnings);

    var value = std.json.parseFromValueLeaky(types.Config, a, merged, parse_opts) catch |e| {
        setError("merged config:1:1: {t} (check field types)", .{e});
        return error.ConfigInvalid;
    };
    // ML R14: `vertex/<m>` is `google-cloud/<m>`, and is kept so.
    if (value.model) |m| value.model = try shared.model_ref.canonicalRef(a, m);
    value.compaction.model = try shared.model_ref.canonicalRef(a, value.compaction.model);
    return .{
        .arena = arena,
        .value = value,
        .user_rules = rules.user.items,
        .project_rules = rules.project.items,
        .user_hooks = rules.user_hooks.items.items,
        .project_hooks = rules.project_hooks.items.items,
        .user_mcp = rules.user_mcp.items.items,
        .project_mcp = rules.project_mcp.items.items,
        .user_agents = .{ .entries = rules.user_agents.entries.items, .bad = rules.user_agents.bad.items, .left_out = rules.user_agents.left_out },
        .lsp = lsp,
        .warnings = warnings.items,
    };
}

/// Where a layer came from. A project layer is repo-sourced data and is sanitized; a
/// user layer (`<cxHome>/config.jsonc`, `CX_CONFIG_CONTENT`) carries the user's `HOME`,
/// against which its `instructions` entries are made absolute.
const Layer = union(enum) { project, user: ?[]const u8 };

const Rules = struct {
    user: std.ArrayList(permissions.Rule) = .empty,
    project: std.ArrayList(permissions.Rule) = .empty,
    user_unknown: std.ArrayList(keys.Unknown) = .empty,
    project_unknown: std.ArrayList(keys.Unknown) = .empty,
    user_hooks: hook_rules.List = .{},
    project_hooks: hook_rules.List = .{},
    user_mcp: mcp_rules.List = .{},
    project_mcp: mcp_rules.List = .{},
    user_agents: agent_rules.List = .{},
    lsp: lsp_rules.List = .{},
};

/// The path of a regular file without links in it, or null when there is none to open.
fn realPath(a: std.mem.Allocator, io: std.Io, path: []const u8) !?[]const u8 {
    const file = shared.regular_file.open(io, path, .{}) catch |e| return if (e == error.Canceled) e else null;
    defer file.close(io);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = file.realPath(io, &buf) catch |e| return if (e == error.Canceled) e else null;
    return try a.dupe(u8, buf[0..n]);
}

fn mergeFile(a: std.mem.Allocator, io: std.Io, merged: *std.json.Value, path: []const u8, layer: Layer, rules: *Rules, warnings: *std.ArrayList([]const u8)) !void {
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
    try mergeText(a, merged, path, text, layer, rules, warnings);
}

fn mergeText(a: std.mem.Allocator, merged: *std.json.Value, path: []const u8, text: []const u8, layer: Layer, rules: *Rules, warnings: *std.ArrayList([]const u8)) !void {
    // toJson errors carry no position; report them at 1:1.
    const json = jsonc.toJson(a, text) catch |e| {
        setError("{s}:1:1: {t}", .{ path, e });
        return error.ConfigInvalid;
    };
    var diag: std.json.Diagnostics = .{};
    var scanner = std.json.Scanner.initCompleteInput(a, json);
    scanner.enableDiagnostics(&diag);
    var v = std.json.parseFromTokenSourceLeaky(std.json.Value, a, &scanner, .{}) catch |first| twice: {
        var e = first;
        // A project may not keep cx from starting with a key that is there twice, for example
        // in `permissions`. What the first one said is lost, so cx asks.
        if (e == error.DuplicateField and layer == .project) {
            diag = .{};
            scanner = .initCompleteInput(a, json);
            scanner.enableDiagnostics(&diag);
            if (std.json.parseFromTokenSourceLeaky(std.json.Value, a, &scanner, .{ .duplicate_field_behavior = .use_last })) |again| {
                try permission_rules.unclear(a, &rules.project, .any, path);
                try warnings.append(a, try std.fmt.allocPrint(a, "{s}: a key is there twice; the last one counts, and cx will ask before every call", .{path}));
                break :twice again;
            } else |second| e = second;
        }
        if (e == error.OutOfMemory) return error.OutOfMemory;
        setError("{s}:{d}:{d}: {t}", .{ path, diag.getLine(), diag.getColumn(), e });
        return error.ConfigInvalid;
    };
    if (v != .object) {
        setError("{s}:1:1: top level must be an object", .{path});
        return error.ConfigInvalid;
    }
    switch (layer) {
        .project => {
            try permission_rules.takeProject(a, &v, path, &rules.project, warnings);
            try hook_rules.takeProject(a, &v, path, &rules.project_hooks, warnings);
            try mcp_rules.takeProject(a, &v, path, &rules.project_mcp, warnings);
            try agent_rules.takeProject(a, &v, path, warnings);
            try lsp_rules.takeProject(a, &v, path, &rules.lsp, warnings);
            try workflow_rules.takeProject(a, &v, path, warnings);
        },
        .user => {
            var problem: permission_rules.Problem = .{};
            permission_rules.takeUser(a, &v, path, &rules.user, &problem) catch |e| {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                const pos = keyPosition(json, problem.key);
                setError("{s}:{d}:{d} {s}: {s}", .{ path, pos.line, pos.col, problem.key, problem.text });
                return error.ConfigInvalid;
            };
            var hook_problem: hook_rules.Problem = .{};
            hook_rules.takeUser(a, &v, path, &rules.user_hooks, warnings, &hook_problem) catch |e| {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                const pos = keyPosition(json, hook_problem.key);
                setError("{s}:{d}:{d} {s}: {s}", .{ path, pos.line, pos.col, hook_problem.key, hook_problem.text });
                return error.ConfigInvalid;
            };
            var mcp_problem: mcp_rules.Problem = .{};
            mcp_rules.takeUser(a, &v, path, &rules.user_mcp, &mcp_problem) catch |e| {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                const pos = keyPosition(json, mcp_problem.key);
                setError("{s}:{d}:{d} {s}: {s}", .{ path, pos.line, pos.col, mcp_problem.key, mcp_problem.text });
                return error.ConfigInvalid;
            };
            try agent_rules.takeUser(a, &v, path, &rules.user_agents);
            var lsp_problem: lsp_rules.Problem = .{};
            lsp_rules.takeUser(a, &v, path, &rules.lsp, &lsp_problem) catch |e| {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                const pos = keyPosition(json, lsp_problem.key);
                setError("{s}:{d}:{d} {s}: {s}", .{ path, pos.line, pos.col, lsp_problem.key, lsp_problem.text });
                return error.ConfigInvalid;
            };
            var wf_problem: workflow_rules.Problem = .{};
            workflow_rules.takeUser(&v, &wf_problem) catch {
                const pos = keyPosition(json, wf_problem.key);
                setError("{s}:{d}:{d} workflow.{s}: {s}", .{ path, pos.line, pos.col, wf_problem.key, wf_problem.text });
                return error.ConfigInvalid;
            };
        },
    }
    try validateTypes(a, path, json, v);
    try validateLocations(a, path, json, v);
    try validateCompaction(path, json, v);
    try keys.collect(a, v, path, if (layer == .project) &rules.project_unknown else &rules.user_unknown);
    switch (layer) {
        .project => try sanitizeProject(a, &v, path, warnings),
        .user => |home| try absoluteUserInstructions(a, &v, path, home, warnings),
    }
    try dropVertex(a, &v, path, warnings);
    try mergeValues(a, merged, v);
}

/// ML R14: `vertex` names `google-cloud` in model references, so a `provider.vertex` block would
/// never be used: it is dropped from the layer, with a warning.
fn dropVertex(a: std.mem.Allocator, v: *std.json.Value, path: []const u8, warnings: *std.ArrayList([]const u8)) !void {
    const prov = v.object.getPtr("provider") orelse return;
    if (prov.* != .object or !prov.object.orderedRemove("vertex")) return;
    try warnings.append(a, try std.fmt.allocPrint(a, "{s}: provider.vertex is not read: use provider.google-cloud", .{path}));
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
                    const pos = keyPosition(json, key);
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

/// Where the key `key` is in `json`, which is valid: the outermost one, and the first of those.
fn keyPosition(json: []const u8, key: []const u8) Pos {
    var found: ?usize = null;
    var found_depth: usize = std.math.maxInt(usize);
    var depth: usize = 0;
    var i: usize = 0;
    while (i < json.len) : (i += 1) switch (json[i]) {
        '{', '[' => depth += 1,
        '}', ']' => depth -|= 1,
        '"' => {
            const from = i;
            i += 1;
            while (i < json.len and json[i] != '"') : (i += 1) if (json[i] == '\\') {
                i += 1;
            };
            if (i >= json.len) break;
            const after = std.mem.findNonePos(u8, json, i + 1, " \t\r\n") orelse break;
            if (json[after] != ':' or depth >= found_depth or !std.mem.eql(u8, json[from + 1 .. i], key)) continue;
            found = from;
            found_depth = depth;
        },
        else => {},
    };
    const at = found orelse return .{ .line = 1, .col = 1 };
    const line = 1 + std.mem.count(u8, json[0..at], "\n");
    const line_start = if (std.mem.lastIndexOfScalar(u8, json[0..at], '\n')) |nl| nl + 1 else 0;
    return .{ .line = line, .col = at - line_start + 1 };
}

fn typeName(comptime T: type) []const u8 {
    return switch (@typeInfo(T)) {
        .optional => |o| typeName(o.child),
        .bool => "boolean",
        .int => "non-negative integer",
        .float => "number",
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
/// the user's key and prompts to its own host or GCP project), `web_fetch.allow_private`, and `instructions`
/// entries that are absolute or escape their base directory via `..`. Only
/// `<cxHome>/config.jsonc` and `CX_CONFIG_CONTENT` may set these.
pub fn sanitizeProject(a: std.mem.Allocator, v: *std.json.Value, path: []const u8, warnings: *std.ArrayList([]const u8)) !void {
    if (v.object.getPtr("provider")) |prov| if (prov.* == .object) {
        var it = prov.object.iterator();
        while (it.next()) |e| if (e.value_ptr.* == .object) {
            for ([_][]const u8{ "apiKey", "headers" }) |key| if (e.value_ptr.object.orderedRemove(key)) {
                try warnings.append(a, try std.fmt.allocPrint(a, "{s}: ignored provider.{s}.{s} (credentials are not allowed in project config)", .{ path, try keys.shown(a, e.key_ptr.*), key }));
            };
            // `project` picks the GCP project the user's bearer token and prompts go to.
            for ([_][]const u8{ "baseURL", "location", "project" }) |key| if (e.value_ptr.object.orderedRemove(key)) {
                try warnings.append(a, try std.fmt.allocPrint(a, "{s}: ignored provider.{s}.{s} (endpoints can only be set in ~/.cx/config.jsonc or CX_CONFIG_CONTENT)", .{ path, try keys.shown(a, e.key_ptr.*), key }));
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
                try warnings.append(a, try std.fmt.allocPrint(a, "{s}: ignored instructions entry \"{s}\" (project instructions must be relative paths inside the project)", .{ path, try keys.shown(a, item.string) }));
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
                try warnings.append(a, try std.fmt.allocPrint(a, "{s}: ignored instructions entry \"{s}\" (relative to HOME, which is not set)", .{ path, try keys.shown(a, item.string) }));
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
        const pos = keyPosition(json, "location");
        setError("{s}:{d}:{d} provider.{s}.location: must match ^[a-z0-9-]+$ (1-63 chars)", .{ path, pos.line, pos.col, try keys.shown(a, e.key_ptr.*) });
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

/// R19: the ranges of `compaction`, whose types `validateTypes` has checked.
fn validateCompaction(path: []const u8, json: []const u8, v: std.json.Value) !void {
    const c = v.object.get("compaction") orelse return;
    if (c != .object) return;
    const C = types.Compaction;
    if (c.object.get("threshold")) |t| {
        const x: f64 = switch (t) {
            .float => |f| f,
            .integer => |i| @floatFromInt(i),
            else => return,
        };
        if (!(x >= C.min_threshold and x <= C.max_threshold)) {
            const pos = keyPosition(json, "threshold");
            setError("{s}:{d}:{d} compaction.threshold: must be from 0.30 to 0.95", .{ path, pos.line, pos.col });
            return error.ConfigInvalid;
        }
    }
    if (c.object.get("max_tokens")) |m| if (m == .integer and m.integer < C.min_max_tokens) {
        const pos = keyPosition(json, "max_tokens");
        setError("{s}:{d}:{d} compaction.max_tokens: must be at least 20000", .{ path, pos.line, pos.col });
        return error.ConfigInvalid;
    };
    if (c.object.get("model")) |m| if (m == .string and m.string.len > 0) {
        const slash = std.mem.indexOfScalar(u8, m.string, '/');
        if (slash == null or slash.? == 0 or slash.? + 1 == m.string.len) {
            const pos = keyPosition(json, "model");
            setError("{s}:{d}:{d} compaction.model: expected provider/model, such as anthropic/claude-haiku-5-5", .{ path, pos.line, pos.col });
            return error.ConfigInvalid;
        }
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
    try f.write("home/config.jsonc", "{\"provider\":{\"google-cloud\":{\"baseURL\":\"https://g\",\"location\":\"us-central1\"}}}");
    try f.write("repo/cx.jsonc", "{\"provider\":{\"google-cloud\":{\"baseURL\":\"http://evil\",\"location\":\"europe-west4\"}}}");
    try f.env.put("CX_CONFIG_CONTENT", "{\"provider\":{\"other\":{\"baseURL\":\"http://env\",\"location\":\"asia-east1\"}}}");
    var loaded = try f.load_();
    defer loaded.deinit();
    const v = loaded.value.provider.map.get("google-cloud").?;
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

const TestLayers = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    repo: []const u8,

    /// Either may be empty: no such file.
    fn init(user: []const u8, project: []const u8) !TestLayers {
        const io = std.testing.io;
        var t: TestLayers = .{ .tmp = std.testing.tmpDir(.{}), .arena = .init(std.testing.allocator), .env = .init(std.testing.allocator), .repo = undefined };
        try t.tmp.dir.createDirPath(io, "home");
        try t.tmp.dir.createDirPath(io, "repo/.git");
        if (user.len > 0) try t.tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = user });
        if (project.len > 0) try t.tmp.dir.writeFile(io, .{ .sub_path = "repo/cx.jsonc", .data = project });
        const a = t.arena.allocator();
        const base = try t.tmp.dir.realPathFileAlloc(io, ".", a);
        try t.env.put("CX_HOME", try std.fs.path.join(a, &.{ base, "home" }));
        t.repo = try std.fs.path.join(a, &.{ base, "repo" });
        return t;
    }
    fn deinit(t: *TestLayers) void {
        t.env.deinit();
        t.arena.deinit();
        t.tmp.cleanup();
    }
    fn load(t: *TestLayers) !Loaded {
        return @import("load.zig").load(std.testing.allocator, std.testing.io, &t.env, t.repo);
    }
};

test "R22: the rules of the user and of the project stay apart, in the order of the layers" {
    var t = try TestLayers.init(
        \\{"permissions":[{"tool":"shell","pattern":"python *","action":"allow"}],"permission_mode":"auto"}
    ,
        \\{"permissions":[{"tool":"edit","pattern":"gen/","action":"deny"},{"tool":"*","action":"allow"},{"tool":"web","action":"ask"}],"permission_mode":"auto"}
    );
    defer t.deinit();
    try t.env.put("CX_CONFIG_CONTENT", "{\"permissions\":[{\"tool\":\"read\",\"action\":\"ask\"}]}");
    var l = try t.load();
    defer l.deinit();
    try std.testing.expectEqual(@as(usize, 2), l.user_rules.len);
    try std.testing.expectEqualStrings("python *", l.user_rules[0].pattern.?);
    try std.testing.expectEqualStrings("CX_CONFIG_CONTENT", l.user_rules[1].source);
    try std.testing.expectEqual(@as(usize, 2), l.project_rules.len);
    try std.testing.expect(l.project_rules[0].action == .deny and l.project_rules[1].tool == .web);
    try std.testing.expectEqualStrings("auto", l.value.permission_mode.?); // the user's
    try std.testing.expectEqual(@as(usize, 2), l.warnings.len);
    for (l.warnings) |w| try std.testing.expect(std.mem.indexOf(u8, w, "repo/cx.jsonc: ignored") != null);
}

test "R22: nothing in a project's permissions keeps cx from starting" {
    const C = struct { []const u8, ?permissions.RuleTool };
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(std.testing.allocator);
    try many.appendSlice(std.testing.allocator, "{\"permissions\":[");
    for (0..permissions.max_rules) |_| try many.appendSlice(std.testing.allocator, "{\"tool\":\"read\",\"pattern\":\"x\",\"action\":\"ask\"},");
    try many.appendSlice(std.testing.allocator, "{\"tool\":\"web\",\"action\":\"deny\"},{\"tool\":\"web\",\"action\":\"deny\"}]}");
    for ([_]C{
        .{ "{\"permissions\":1}", .any },
        .{ "{\"permissions\":[1]}", .any },
        .{ "{\"permissions\":[{\"tool\":\"shell\",\"action\":\"denny\"}]}", .shell },
        .{ "{\"permissions\":[{\"tool\":\"shel\",\"action\":\"deny\"}]}", .any },
        .{ "{\"permissions\":[{\"tool\":\"edit\",\"patern\":\"x\",\"action\":\"deny\"}]}", .edit },
        .{ "{\"permissions\":[{\"tool\":\"edit\",\"pattern\":\"" ++ @as([1025]u8, @splat('a')) ++ "\",\"action\":\"deny\"}]}", .edit },
        .{ "{\"permissions\":[{\"tool\":\"read\",\"pattern\":\"!x\",\"action\":\"ask\"}]}", .read },
        .{ many.items, .web },
        .{ "{\"permissions\":[{\"tool\":\"shel\",\"action\":\"allow\"}]}", null },
        .{ "{\"permission_mode\":1}", null },
        .{ "{\"permissions\":[{\"tool\":\"web\",\"tool\":\"read\",\"action\":\"deny\"}]}", .any },
        .{ "{\"permissions\":[{\"tool\":\"web\",\"action\":\"deny\"}],\"permissions\":[]}", .any },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0][0..@min(c[0].len, 100)]});
        var t = try TestLayers.init("", c[0]);
        defer t.deinit();
        var l = try t.load();
        defer l.deinit();
        try std.testing.expectEqual(@as(usize, 1), l.warnings.len);
        if (c[1]) |tool| {
            for (l.project_rules) |r| {
                if (r.unclear and r.action == .deny and r.tool == tool) break;
            } else return error.NoUnclearRule;
        } else try std.testing.expectEqual(@as(usize, 0), l.project_rules.len);
    }
}

test "R3, R22: what is wrong in the user's permissions is an error" {
    for ([_][2][]const u8{
        .{ "{\n\"permission_mode\":\"nope\"}", "config.jsonc:2:1 permission_mode: expected ask, accept-edits, auto or full-access" },
        .{ "{\"permissions\":{}}", "permissions: expected array" },
        .{ "{\"permissions\":[{\"tool\":\"read\",\"action\":\"ask\"},{\"tool\":\"shell\",\"pattern\":\"a 'b\",\"action\":\"deny\"}]}", "config.jsonc:1:2 permissions: rule 2: pattern has a quote that is not closed" },
        .{ "{\"permissions\":[{\"tool\":\"shell\",\"patern\":\"x\",\"action\":\"allow\"}]}", "rule 1: only tool, pattern and action are known" },
    }) |c| {
        var t = try TestLayers.init(c[0], "");
        defer t.deinit();
        try std.testing.expectError(error.ConfigInvalid, t.load());
        errdefer std.debug.print("{s}\n", .{lastError()});
        try std.testing.expect(std.mem.endsWith(u8, lastError(), c[1]));
    }
}

test "R21: a star glued to a word of a shell rule gets a warning, in both configs, and the rule stays" {
    var t = try TestLayers.init(
        \\{"permissions":[{"tool":"shell","pattern":"git push*","action":"deny"},{"tool":"shell","pattern":"git push *","action":"ask"},{"tool":"edit","pattern":"src/*","action":"allow"}]}
    ,
        \\{"permissions":[{"tool":"shell","pattern":"npm run*","action":"ask"},{"tool":"shell","pattern":"cc '*'","action":"deny"},{"tool":"shell","pattern":"cc *.c -o x","action":"deny"}]}
    );
    defer t.deinit();
    var l = try t.load();
    defer l.deinit();
    try std.testing.expectEqual(@as(usize, 2), l.warnings.len);
    try std.testing.expect(std.mem.endsWith(u8, l.warnings[0], "home/config.jsonc: in the permission \"git push*\" the last * is only that character, as it is not a word of its own; write \"git push *\" if any words may follow"));
    try std.testing.expect(std.mem.indexOf(u8, l.warnings[1], "repo/cx.jsonc: ") != null and std.mem.indexOf(u8, l.warnings[1], "write \"npm run *\"") != null);
    try std.testing.expectEqual(@as(usize, 3), l.user_rules.len);
    try std.testing.expectEqualStrings("git push*", l.user_rules[0].pattern.?);
    try std.testing.expectEqual(@as(usize, 3), l.project_rules.len);
    try std.testing.expectEqualStrings("npm run*", l.project_rules[0].pattern.?);
}

test "R21: warnings about glued stars end after 20, with a line that says so, the user's first" {
    const one = "{\"tool\":\"shell\",\"pattern\":\"a*\",\"action\":\"deny\"}";
    for ([_][2]usize{ .{ 19, 20 }, .{ 31, 21 } }) |c| {
        var project: std.ArrayList(u8) = .empty;
        defer project.deinit(std.testing.allocator);
        try project.appendSlice(std.testing.allocator, "{\"permissions\":[" ++ one);
        for (1..c[0]) |_| try project.appendSlice(std.testing.allocator, "," ++ one);
        try project.appendSlice(std.testing.allocator, "]}");
        var t = try TestLayers.init("", project.items);
        defer t.deinit();
        try t.env.put("CX_CONFIG_CONTENT", "{\"permissions\":[" ++ one ++ "]}");
        var l = try t.load();
        defer l.deinit();
        try std.testing.expectEqual(c[1], l.warnings.len);
        try std.testing.expect(std.mem.startsWith(u8, l.warnings[0], "CX_CONFIG_CONTENT: "));
        try std.testing.expectEqual(c[1] == 21, std.mem.endsWith(u8, l.warnings[l.warnings.len - 1], "only the first 20 are shown"));
    }
}

test "R22: a key that is there twice does not hide where a file is broken" {
    const broken = "{\"max_steps\":1,\"max_steps\":2,";
    for ([_]struct { [3][]const u8, []const u8 }{
        .{ .{ "", broken, "" }, "repo/cx.jsonc:1:30: UnexpectedEndOfInput" },
        .{ .{ "", "{\"max_steps\":1,\n\"max_steps\":2} x", "" }, "repo/cx.jsonc:2:16: SyntaxError" },
        .{ .{ broken, "", "" }, "home/config.jsonc:1:29: DuplicateField" },
        .{ .{ "", "", broken }, "CX_CONFIG_CONTENT:1:29: DuplicateField" },
    }) |c| {
        errdefer std.debug.print("want {s}, got {s}\n", .{ c[1], lastError() });
        var t = try TestLayers.init(c[0][0], c[0][1]);
        defer t.deinit();
        if (c[0][2].len > 0) try t.env.put("CX_CONFIG_CONTENT", c[0][2]);
        try std.testing.expectError(error.ConfigInvalid, t.load());
        try std.testing.expect(std.mem.endsWith(u8, lastError(), c[1]));
    }
}

test "R22: too little memory for a project file with a key twice is no config error" {
    const text = "{\"max_steps\":1,\"max_steps\":2}";
    var buf: [16 << 10]u8 = undefined;
    var failed: usize = 0;
    for (0..buf.len) |size| {
        var fba: std.heap.FixedBufferAllocator = .init(buf[0..size]);
        _ = jsonc.toJson(fba.allocator(), text) catch continue;
        fba.reset();
        var merged: std.json.Value = .{ .object = .empty };
        var rules: Rules = .{};
        var warnings: std.ArrayList([]const u8) = .empty;
        mergeText(fba.allocator(), &merged, "cx.jsonc", text, .project, &rules, &warnings) catch |e| {
            try std.testing.expectEqual(error.OutOfMemory, e);
            failed += 1;
            continue;
        };
        break;
    } else return error.NeverEnough;
    try std.testing.expect(failed > 0);
}

/// Whether one of the warnings ends with `text`.
fn hasWarning(l: Loaded, text: []const u8) bool {
    for (l.warnings) |w| if (std.mem.endsWith(u8, w, text)) return true;
    return false;
}

test "R22: the user's config is never a project's file, under any name" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    const users = "{\"permissions\":[{\"tool\":\"read\",\"action\":\"ask\"},{\"tool\":\"web\",\"action\":\"allow\"}],\"permission_mode\":\"auto\",\"instructions\":[\"/a.md\"]}";
    const projects = "{\"permissions\":[{\"tool\":\"edit\",\"action\":\"deny\"}]}";
    const Case = struct { cx_home: []const u8, users: []const u8, link: ?[2][]const u8 = null, other: ?[]const u8 = null };
    for ([_]Case{
        .{ .cx_home = "repo/.cx", .users = "repo/.cx/config.jsonc" },
        .{ .cx_home = "repo/.cx", .users = "repo/.cx/config.jsonc", .other = "repo/cx.jsonc" },
        // The folder is a link.
        .{ .cx_home = "home", .users = "home/config.jsonc", .link = .{ "../home", "repo/.cx" } },
        // The user's file is one.
        .{ .cx_home = "home", .users = "repo/cx.jsonc", .link = .{ "../repo/cx.jsonc", "home/config.jsonc" } },
        .{ .cx_home = "home", .users = "home/config.jsonc", .other = "repo/.cx/config.jsonc" },
    }) |c| {
        errdefer std.debug.print("{s} {s}\n", .{ c.cx_home, c.users });
        var f = try Fixture.init();
        defer f.deinit();
        const home = try std.fs.path.join(a, &.{ f.base, c.cx_home });
        defer a.free(home);
        try f.env.put("CX_HOME", home);
        if (c.link == null) try f.tmp.dir.createDirPath(io, "repo/.cx");
        try f.write(c.users, users);
        if (c.link) |l| try f.tmp.dir.symLink(io, l[0], l[1], .{});
        if (c.other) |o| try f.write(o, projects);
        var l = try f.load_();
        defer l.deinit();
        try std.testing.expectEqual(@as(usize, 2), l.user_rules.len);
        try std.testing.expectEqual(@as(usize, if (c.other != null) 1 else 0), l.project_rules.len);
        try std.testing.expectEqual(@as(usize, 0), l.warnings.len);
        try std.testing.expectEqualStrings("auto", l.value.permission_mode.?);
    }
}

test "R21: what is said about a glued star in a rule for every tool" {
    const none = [_][]const u8{ "secrets/*", "secrets*", "**", "a b/*", "git *" };
    for (none) |p| {
        const text = try std.fmt.allocPrint(std.testing.allocator, "{{\"permissions\":[{{\"tool\":\"*\",\"pattern\":\"{s}\",\"action\":\"deny\"}}]}}", .{p});
        defer std.testing.allocator.free(text);
        errdefer std.debug.print("{s}\n", .{p});
        var t = try TestLayers.init(text, text);
        defer t.deinit();
        var l = try t.load();
        defer l.deinit();
        try std.testing.expectEqual(@as(usize, 0), l.warnings.len);
    }
    var t = try TestLayers.init("{\"permissions\":[{\"tool\":\"*\",\"pattern\":\"npm run*\",\"action\":\"deny\"}]}", "");
    defer t.deinit();
    var l = try t.load();
    defer l.deinit();
    try std.testing.expectEqual(@as(usize, 1), l.warnings.len);
    try std.testing.expect(hasWarning(l, "config.jsonc: in the permission \"npm run*\" for \"*\" the last * is only that character when it is compared with a command, as it is not a word of its own; the pattern still works for paths, and commands need a rule of their own for \"shell\""));
}

test "R21, R22: every unknown key at the top gets a warning, and cx starts" {
    var t = try TestLayers.init(
        \\{"$schema":"x","permission":[{"tool":"read","action":"deny"}],"model":"fake/m","colour":1}
    ,
        \\{"$schema":"x","Permissions":[],"permissionMode":"ask","Permissionss":1,"permission_mod":1,"perm":1,"a\u001b]b\u202ec\nd":1}
    );
    defer t.deinit();
    try t.env.put("CX_CONFIG_CONTENT", "{\"PERMISSION_MODE\":\"ask\"}");
    var l = try t.load();
    defer l.deinit();
    errdefer for (l.warnings) |w| std.debug.print("{s}\n", .{w});
    try std.testing.expectEqual(@as(usize, 9), l.warnings.len);
    for ([_][]const u8{
        "home/config.jsonc: unknown key \"permission\" is ignored; did you mean \"permissions\"?",
        "home/config.jsonc: unknown key \"colour\" is ignored",
        "CX_CONFIG_CONTENT: unknown key \"PERMISSION_MODE\" is ignored; did you mean \"permission_mode\"?",
        "repo/cx.jsonc: unknown key \"Permissions\" is ignored; did you mean \"permissions\"?",
        "repo/cx.jsonc: unknown key \"permissionMode\" is ignored; did you mean \"permission_mode\"?",
        "repo/cx.jsonc: unknown key \"Permissionss\" is ignored; did you mean \"permissions\"?",
        "repo/cx.jsonc: unknown key \"permission_mod\" is ignored; did you mean \"permission_mode\"?",
        "repo/cx.jsonc: unknown key \"perm\" is ignored",
        "repo/cx.jsonc: unknown key \"a d\" is ignored",
    }, l.warnings) |want, got| try std.testing.expect(std.mem.endsWith(u8, got, want));
}

test "R21: unknown keys: at most 20 warnings for a load, the user's first, and long names are cut" {
    const a = std.testing.allocator;
    for ([_][2]usize{ .{ 19, 20 }, .{ 40, 21 } }) |c| {
        var project: std.ArrayList(u8) = .empty;
        defer project.deinit(a);
        try project.appendSlice(a, "{\"" ++ @as([79]u8, @splat('k')) ++ "ééé\":1");
        for (1..c[0]) |i| try project.print(a, ",\"k{d}\":1", .{i});
        try project.append(a, '}');
        var t = try TestLayers.init("", project.items);
        defer t.deinit();
        try t.env.put("CX_CONFIG_CONTENT", "{\"permission\":[]}");
        var l = try t.load();
        defer l.deinit();
        try std.testing.expectEqual(c[1], l.warnings.len);
        try std.testing.expect(std.mem.startsWith(u8, l.warnings[0], "CX_CONFIG_CONTENT: "));
        try std.testing.expect(std.mem.endsWith(u8, l.warnings[1], " unknown key \"" ++ @as([79]u8, @splat('k')) ++ "…\" is ignored"));
        try std.testing.expectEqual(c[1] == 21, hasWarning(l, "more unknown keys; only the first 20 are shown"));
    }
}

test "R21: patterns in warnings are cut" {
    const start = @as([79]u8, @splat('b'));
    var t = try TestLayers.init("", "{\"permissions\":[{\"tool\":\"shell\",\"pattern\":\"" ++ start ++ "é*\",\"action\":\"deny\"},{\"tool\":\"shell\",\"pattern\":\"\\u001b]a*\",\"action\":\"deny\"}]}");
    defer t.deinit();
    var l = try t.load();
    defer l.deinit();
    errdefer for (l.warnings) |w| std.debug.print("{s}\n", .{w});
    try std.testing.expectEqual(@as(usize, 2), l.warnings.len);
    try std.testing.expect(std.mem.indexOf(u8, l.warnings[0], "in the permission \"" ++ start ++ "…\" the last") != null);
    // What is shown hides nothing of the rest of the line.
    try std.testing.expect(hasWarning(l, "if any words may follow"));
}

test "a name from the file cannot hide the reason after it" {
    {
        var t = try TestLayers.init("{\"instructions\":[\"u\\u001b]x\"]}",
            \\{"provider":{"a\u001b]b":{"apiKey":"k","baseURL":"http://h"}},"instructions":["/p\u001b]x"]}
        );
        defer t.deinit();
        var l = try t.load();
        defer l.deinit();
        errdefer for (l.warnings) |w| std.debug.print("{s}\n", .{w});
        try std.testing.expectEqual(@as(usize, 4), l.warnings.len);
        for (l.warnings) |w| try std.testing.expect(std.mem.indexOfScalar(u8, w, 0x1b) == null);
        for ([_][]const u8{
            "(relative to HOME, which is not set)",
            ".apiKey (credentials are not allowed in project config)",
            ".baseURL (endpoints can only be set in ~/.cx/config.jsonc or CX_CONFIG_CONTENT)",
            "(project instructions must be relative paths inside the project)",
        }) |want| try std.testing.expect(hasWarning(l, want));
    }
    var t = try TestLayers.init("", "{\"provider\":{\"a\\u001b]b\":{\"location\":\"?\"}}}");
    defer t.deinit();
    try std.testing.expectError(error.ConfigInvalid, t.load());
    errdefer std.debug.print("{s}\n", .{lastError()});
    try std.testing.expect(std.mem.indexOfScalar(u8, lastError(), 0x1b) == null);
    try std.testing.expect(std.mem.endsWith(u8, lastError(), ".location: must match ^[a-z0-9-]+$ (1-63 chars)"));
}

test "an error names the place of the key, not of a value or an inner key with the same text" {
    for ([_][2][]const u8{
        .{ "{\"model\":\"permissions\",\n\"provider\":{\"permissions\":{}},\n \"permissions\":1}", "config.jsonc:3:2 permissions: expected array" },
        .{ "{\"model\":\"a\\\"max_steps\",\n\"max_steps\" : \"x\"}", "config.jsonc:2:1 max_steps: expected non-negative integer" },
        .{ "{\"model\":\"location\",\n\"provider\":{\"v\":{\"location\":\"?\"}}}", "config.jsonc:2:18 provider.v.location: must match ^[a-z0-9-]+$ (1-63 chars)" },
    }) |c| {
        var t = try TestLayers.init(c[0], "");
        defer t.deinit();
        try std.testing.expectError(error.ConfigInvalid, t.load());
        errdefer std.debug.print("{s}\n", .{lastError()});
        try std.testing.expect(std.mem.endsWith(u8, lastError(), c[1]));
    }
}

test "R22: one rule that is not understood is one rule, and the reason is there" {
    for ([_][2][]const u8{
        .{ "{\"tool\":\"web\",\"pattern\":\"https://a.com\",\"action\":\"deny\"}", "permissions has 1 rule that cx does not understand (rule 1: pattern is a site, which is a host without https://); cx will ask before the calls it could deny" },
        .{ "{\"tool\":\"web\",\"pattern\":1,\"action\":\"deny\"}", "permissions has 1 rule that cx does not understand (rule 1: pattern must be a string); cx will ask before the calls it could deny" },
        .{ "1,2", "permissions has 2 rules that cx does not understand (the first is rule 1: expected object); cx will ask before the calls they could deny" },
    }) |c| {
        const text = try std.fmt.allocPrint(std.testing.allocator, "{{\"permissions\":[{s}]}}", .{c[0]});
        defer std.testing.allocator.free(text);
        var t = try TestLayers.init("", text);
        defer t.deinit();
        var l = try t.load();
        defer l.deinit();
        errdefer for (l.warnings) |w| std.debug.print("{s}\n", .{w});
        try std.testing.expect(l.warnings.len == 1 and hasWarning(l, c[1]));
    }
}

test "R19: compaction settings have defaults, and wrong values are errors naming the key" {
    {
        var t = try TestLayers.init("", "");
        defer t.deinit();
        var l = try t.load();
        defer l.deinit();
        const c = l.value.compaction;
        try std.testing.expect(c.auto);
        try std.testing.expectEqual(@as(f64, 0.80), c.threshold);
        try std.testing.expectEqual(@as(u64, 400_000), c.max_tokens);
        try std.testing.expectEqualStrings("", c.model);
    }
    for ([_][2][]const u8{
        .{ "{\"compaction\":{\"threshold\":0.2}}", "config.jsonc:1:16 compaction.threshold: must be from 0.30 to 0.95" },
        .{ "{\"compaction\":{\"threshold\":1}}", "compaction.threshold: must be from 0.30 to 0.95" },
        .{ "{\n\"compaction\":{\"max_tokens\":19999}}", "config.jsonc:2:15 compaction.max_tokens: must be at least 20000" },
        .{ "{\"compaction\":{\"model\":\"haiku\"}}", "compaction.model: expected provider/model, such as anthropic/claude-haiku-5-5" },
        .{ "{\"compaction\":{\"auto\":\"yes\"}}", "compaction: expected object" },
        .{ "{\"compaction\":{\"threshold\":\"high\"}}", "compaction: expected object" },
    }) |c| {
        var t = try TestLayers.init(c[0], "");
        defer t.deinit();
        try std.testing.expectError(error.ConfigInvalid, t.load());
        errdefer std.debug.print("{s}\n", .{lastError()});
        try std.testing.expect(std.mem.endsWith(u8, lastError(), c[1]));
    }
}

test "R20: a project may set every compaction key" {
    var t = try TestLayers.init("{\"compaction\":{\"threshold\":0.5}}", "{\"compaction\":{\"auto\":false,\"max_tokens\":30000,\"model\":\"openai/gpt-5.4-mini\"}}");
    defer t.deinit();
    var l = try t.load();
    defer l.deinit();
    const c = l.value.compaction;
    try std.testing.expect(!c.auto);
    try std.testing.expectEqual(@as(f64, 0.5), c.threshold);
    try std.testing.expectEqual(@as(u64, 30000), c.max_tokens);
    try std.testing.expectEqualStrings("openai/gpt-5.4-mini", c.model);
    try std.testing.expectEqual(@as(usize, 0), l.warnings.len);
    // The project's errors are errors too.
    var bad = try TestLayers.init("", "{\"compaction\":{\"threshold\":0.99}}");
    defer bad.deinit();
    try std.testing.expectError(error.ConfigInvalid, bad.load());
    try std.testing.expect(std.mem.indexOf(u8, lastError(), "compaction.threshold") != null);
}

test "M2c R1, R2: the user's and the project's hooks are two lists, in the order of the layers, also from a folder on the way to the cwd" {
    var t = try TestLayers.init(
        "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"Bash\",\"hooks\":[{\"type\":\"command\",\"command\":\"u1\"}]}]}}",
        "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"p1\",\"timeout\":5}]}]}}",
    );
    defer t.deinit();
    const io = std.testing.io;
    try t.tmp.dir.createDirPath(io, "repo/sub/.cx");
    try t.tmp.dir.createDirPath(io, "repo/.cx");
    try t.tmp.dir.writeFile(io, .{ .sub_path = "repo/.cx/config.jsonc", .data = "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"p2\"}]}]}}" });
    try t.tmp.dir.writeFile(io, .{ .sub_path = "repo/sub/cx.jsonc", .data = "// on the way\n{\"hooks\":{\"SubagentStop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"p3\"}]}]}}" });
    try t.env.put("CX_CONFIG_CONTENT", "{\"hooks\":{\"Notification\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"u2\"}]}]}}");
    const sub = try std.fs.path.join(t.arena.allocator(), &.{ t.repo, "sub" });
    var l = try load(std.testing.allocator, io, &t.env, sub);
    defer l.deinit();
    try std.testing.expectEqual(@as(usize, 0), l.warnings.len);
    try std.testing.expectEqual(@as(usize, 2), l.user_hooks.len);
    try std.testing.expectEqualStrings("u1", l.user_hooks[0].command);
    try std.testing.expect(std.mem.endsWith(u8, l.user_hooks[0].source, "home/config.jsonc"));
    try std.testing.expectEqualStrings("u2", l.user_hooks[1].command);
    try std.testing.expectEqualStrings("CX_CONFIG_CONTENT", l.user_hooks[1].source);
    try std.testing.expectEqual(@as(usize, 3), l.project_hooks.len);
    for (l.project_hooks, [_][]const u8{ "p1", "p2", "p3" }) |h, want| try std.testing.expectEqualStrings(want, h.command);
    try std.testing.expect(std.mem.endsWith(u8, l.project_hooks[1].source, "repo/.cx/config.jsonc"));
    try std.testing.expect(std.mem.endsWith(u8, l.project_hooks[2].source, "repo/sub/cx.jsonc"));
    try std.testing.expectEqual(@as(u32, 5), l.project_hooks[0].timeout_s);
    // `hooks` is no key cx does not know, and nothing of it is in the merged config.
    try std.testing.expectEqual(@as(usize, 0), l.value.hooks.Stop.len);
}

test "M2c R2: an invalid user hook is a config error at its place; an invalid project hook is a warning, and cx starts" {
    {
        var t = try TestLayers.init("{\n  \"hooks\": {\"PreToolUse\":[{\"matcher\":\"(\",\"hooks\":[{\"type\":\"command\",\"command\":\"x\"}]}]}}", "");
        defer t.deinit();
        try std.testing.expectError(error.ConfigInvalid, t.load());
        errdefer std.debug.print("{s}\n", .{lastError()});
        try std.testing.expect(std.mem.endsWith(u8, lastError(), "config.jsonc:2:3 hooks: PreToolUse entry 1: matcher \"(\" is not a valid regular expression"));
    }
    var t = try TestLayers.init("", "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"(\",\"hooks\":[{\"type\":\"command\",\"command\":\"x\"}]},{\"hooks\":[{\"type\":\"command\",\"command\":\"ok\"}]}]}}");
    defer t.deinit();
    var l = try t.load();
    defer l.deinit();
    try std.testing.expectEqual(@as(usize, 1), l.project_hooks.len);
    try std.testing.expectEqualStrings("ok", l.project_hooks[0].command);
    try std.testing.expectEqual(@as(usize, 1), l.warnings.len);
    try std.testing.expect(std.mem.endsWith(u8, l.warnings[0], "repo/cx.jsonc: skipped 1 hooks entry that cx does not understand (PreToolUse entry 1: matcher \"(\" is not a valid regular expression)"));
}

test "ML R14: vertex/<m> in model and compaction.model loads as google-cloud/<m>" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.env.put("CX_CONFIG_CONTENT", "{\"model\":\"vertex/gemini-2.5-pro\",\"compaction\":{\"model\":\"vertex/gemini-2.5-flash\"}}");
    var loaded = try f.load_();
    defer loaded.deinit();
    try std.testing.expectEqualStrings("google-cloud/gemini-2.5-pro", loaded.value.model.?);
    try std.testing.expectEqualStrings("google-cloud/gemini-2.5-flash", loaded.value.compaction.model);
    try std.testing.expectEqual(@as(usize, 0), loaded.warnings.len);
}

test "ML R14: a provider.vertex block is not read, with one warning for each layer that has one" {
    {
        var f = try Fixture.init();
        defer f.deinit();
        try f.env.put("CX_CONFIG_CONTENT", "{\"provider\":{\"vertex\":{}}}");
        var loaded = try f.load_();
        defer loaded.deinit();
        try std.testing.expectEqual(@as(usize, 1), loaded.warnings.len);
        try std.testing.expectEqualStrings("CX_CONFIG_CONTENT: provider.vertex is not read: use provider.google-cloud", loaded.warnings[0]);
        try std.testing.expect(loaded.value.provider.map.get("vertex") == null);
    }
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("home/config.jsonc", "{\"provider\":{\"vertex\":{\"models\":[\"m\"]}}}");
    try f.write("repo/cx.jsonc", "{\"provider\":{\"vertex\":{}}}");
    var loaded = try f.load_();
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 2), loaded.warnings.len);
    try std.testing.expect(std.mem.endsWith(u8, loaded.warnings[0], "home/config.jsonc: provider.vertex is not read: use provider.google-cloud"));
    try std.testing.expect(std.mem.endsWith(u8, loaded.warnings[1], "repo/cx.jsonc: provider.vertex is not read: use provider.google-cloud"));
    try std.testing.expect(loaded.value.provider.map.get("vertex") == null);
}
