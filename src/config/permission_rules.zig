//! `permissions` and `permission_mode` of one config layer. They are taken out of the layer
//! before anything else looks at it: what a project writes there can neither allow something
//! nor keep cx from starting. What cx does not understand in a project counts as a "deny"
//! that may match, so that the user is asked.
const std = @import("std");
const permissions = @import("../permissions/permissions.zig");
const keys = @import("keys.zig");
const Rule = permissions.Rule;

/// For a config error: the key, and what is wrong.
pub const Problem = struct { key: []const u8 = "permissions", text: []const u8 = "" };

const tools = [_]struct { name: []const u8, tool: permissions.RuleTool }{
    .{ .name = "read", .tool = .read },
    .{ .name = "edit", .tool = .edit },
    .{ .name = "shell", .tool = .shell },
    .{ .name = "web", .tool = .web },
    .{ .name = "mcp", .tool = .mcp },
    .{ .name = "*", .tool = .any },
};

/// Adds the rules of a user's layer to `rules`.
pub fn takeUser(a: std.mem.Allocator, layer: *std.json.Value, source: []const u8, rules: *std.ArrayList(Rule), problem: *Problem) error{ OutOfMemory, Invalid }!void {
    if (layer.object.get("permission_mode")) |m| if (m == .string and permissions.Mode.parse(m.string) == null) {
        problem.* = .{ .key = "permission_mode", .text = "expected ask, accept-edits, auto or full-access" };
        return error.Invalid;
    };
    const v = (layer.object.fetchOrderedRemove("permissions") orelse return).value;
    if (v != .array) {
        problem.text = "expected array";
        return error.Invalid;
    }
    for (v.array.items, 1..) |item, n| {
        if (n > permissions.max_rules) {
            problem.text = try std.fmt.allocPrint(a, "more than {d} rules", .{permissions.max_rules});
            return error.Invalid;
        }
        var why: []const u8 = "";
        const r = try parse(a, item, source, &why) orelse {
            problem.text = try std.fmt.allocPrint(a, "rule {d}: {s}", .{ n, why });
            return error.Invalid;
        };
        try rules.append(a, r);
    }
}

/// The same for a project's layer, which has no errors, only warnings.
pub fn takeProject(a: std.mem.Allocator, layer: *std.json.Value, source: []const u8, rules: *std.ArrayList(Rule), warnings: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
    if (layer.object.orderedRemove("permission_mode")) try warn(a, warnings, source, "ignored permission_mode (not allowed in project config)", .{});
    const v = (layer.object.fetchOrderedRemove("permissions") orelse return).value;
    if (v != .array) {
        try unclear(a, rules, .any, source);
        return warn(a, warnings, source, "permissions is not a list; cx will ask before every call", .{});
    }
    var allows: usize = 0;
    var broken: usize = 0;
    var first: usize = 0;
    var first_why: []const u8 = "";
    var surplus = false;
    for (v.array.items, 1..) |item, n| {
        if (isAllow(item)) {
            allows += 1;
            continue;
        }
        var why: []const u8 = "";
        const r = try parse(a, item, source, &why);
        if (r != null and count(rules.items) < permissions.max_rules) {
            try rules.append(a, r.?);
            continue;
        }
        if (r != null) surplus = true else {
            broken += 1;
            if (first == 0) {
                first = n;
                first_why = why;
            }
        }
        try unclear(a, rules, if (r) |x| x.tool else toolOf(item) orelse .any, source);
    }
    if (allows > 0) try warn(a, warnings, source, "ignored {d} \"allow\" in permissions (not allowed in project config)", .{allows});
    if (broken == 1) try warn(a, warnings, source, "permissions has 1 rule that cx does not understand (rule {d}: {s}); cx will ask before the calls it could deny", .{ first, first_why });
    if (broken > 1) try warn(a, warnings, source, "permissions has {d} rules that cx does not understand (the first is rule {d}: {s}); cx will ask before the calls they could deny", .{ broken, first, first_why });
    if (surplus) try warn(a, warnings, source, "more than {d} permissions in the project; cx will ask before the calls that the others could deny", .{permissions.max_rules});
}

const max_star_warnings = 20;

/// Warns about rules for commands such as `git push*`, whose `*` stands for nothing but itself.
pub fn warnOfStars(a: std.mem.Allocator, lists: []const []const Rule, warnings: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
    var n: usize = 0;
    for (lists) |rules| for (rules) |r| {
        if (r.tool != .shell and r.tool != .any) continue;
        const pattern = r.pattern orelse continue;
        const glued = try permissions.patterns.starApart(a, pattern) orelse continue;
        // As a path the `*` means something, and apart from its word the rule would lose files.
        if (r.tool == .any and glued.path_like) continue;
        n += 1;
        if (n > max_star_warnings) return warn(a, warnings, r.source, "more permissions end with such a *; only the first {d} are shown", .{max_star_warnings});
        const p = try keys.shown(a, pattern);
        if (r.tool == .any) {
            try warn(a, warnings, r.source, "in the permission \"{s}\" for \"*\" the last * is only that character when it is compared with a command, as it is not a word of its own; the pattern still works for paths, and commands need a rule of their own for \"shell\"", .{p});
        } else try warn(a, warnings, r.source, "in the permission \"{s}\" the last * is only that character, as it is not a word of its own; write \"{s}\" if any words may follow", .{ p, try keys.shown(a, glued.apart) });
    };
}

fn warn(a: std.mem.Allocator, warnings: *std.ArrayList([]const u8), source: []const u8, comptime fmt: []const u8, args: anytype) !void {
    try warnings.append(a, try std.fmt.allocPrint(a, "{s}: " ++ fmt, .{source} ++ args));
}

/// The rules that were understood.
fn count(rules: []const Rule) usize {
    var n: usize = 0;
    for (rules) |r| n += @intFromBool(!r.unclear);
    return n;
}

/// One of a kind is enough, which also limits how many there are.
pub fn unclear(a: std.mem.Allocator, rules: *std.ArrayList(Rule), tool: permissions.RuleTool, source: []const u8) !void {
    for (rules.items) |r| if (r.unclear and r.tool == tool) return;
    try rules.append(a, .{ .tool = tool, .action = .deny, .unclear = true, .source = source });
}

fn isAllow(v: std.json.Value) bool {
    if (v != .object) return false;
    const x = v.object.get("action") orelse return false;
    return x == .string and std.mem.eql(u8, x.string, "allow");
}

fn toolOf(v: std.json.Value) ?permissions.RuleTool {
    if (v != .object) return null;
    const x = v.object.get("tool") orelse return null;
    if (x != .string) return null;
    for (tools) |t| if (std.mem.eql(u8, t.name, x.string)) return t.tool;
    return null;
}

/// One rule in the top-level format; agents' rules use it too (M3b R1).
pub const parseRule = parse;

fn parse(a: std.mem.Allocator, v: std.json.Value, source: []const u8, why: *[]const u8) error{OutOfMemory}!?Rule {
    if (v != .object) {
        why.* = "expected object";
        return null;
    }
    for (v.object.keys()) |k| if (!std.mem.eql(u8, k, "tool") and !std.mem.eql(u8, k, "pattern") and !std.mem.eql(u8, k, "action")) {
        // It may be a misspelled "pattern", without which a rule matches everything.
        why.* = "only tool, pattern and action are known";
        return null;
    };
    const tool = toolOf(v) orelse {
        why.* = "tool must be read, edit, shell, web, mcp or *";
        return null;
    };
    const action = act: {
        if (v.object.get("action")) |x| if (x == .string) if (std.meta.stringToEnum(permissions.Decision, x.string)) |d| break :act d;
        why.* = "action must be allow, ask or deny";
        return null;
    };
    var pattern: ?[]const u8 = null;
    if (v.object.get("pattern")) |x| {
        if (x != .string) {
            why.* = "pattern must be a string";
            return null;
        }
        if (permissions.patterns.problem(tool, x.string)) |p| {
            why.* = try std.fmt.allocPrint(a, "pattern {s}", .{p});
            return null;
        }
        pattern = x.string;
    }
    return .{ .tool = tool, .pattern = pattern, .action = action, .source = source };
}

test "fuzz: permission_rules" {
    try std.testing.fuzz({}, struct {
        fn one(_: void, smith: *std.testing.Smith) !void {
            var buf: [2048]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const v = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{}) catch return;
            var layer: std.json.Value = .{ .object = .empty };
            try layer.object.put(a, "permissions", v);
            var rules: std.ArrayList(Rule) = .empty;
            var warnings: std.ArrayList([]const u8) = .empty;
            try takeProject(a, &layer, "p", &rules, &warnings);
            try std.testing.expect(layer.object.count() == 0 and rules.items.len <= permissions.max_rules + tools.len);
            for (rules.items) |r| try std.testing.expect(r.action != .allow);
            const n = if (v == .array) v.array.items.len else 1;
            if (n > 0) try std.testing.expect(rules.items.len + warnings.items.len > 0);
            const before = warnings.items.len;
            try warnOfStars(a, &.{rules.items}, &warnings);
            try std.testing.expect(warnings.items.len <= before + max_star_warnings + 1);
            for (rules.items) |r| if (r.pattern) |p| if (try permissions.patterns.starApart(a, p)) |apart| {
                try std.testing.expect(!permissions.patterns.validWords(p) or (permissions.patterns.validWords(apart.apart) and try permissions.patterns.starApart(a, apart.apart) == null));
            };
        }
    }.one, .{ .corpus = &.{@import("fuzz_seed").slice("[{\"tool\":\"shell\",\"pattern\":\"git push *\",\"action\":\"deny\"},{\"tool\":\"edit\",\"action\":\"ask\"},{\"tool\":\"*\",\"action\":\"allow\"},1]")} });
}

test "R29: the limits and modes in the schema are those of the permissions" {
    const types = @import("types.zig");
    try std.testing.expectEqual(permissions.max_rules, types.max_rules);
    try std.testing.expectEqual(permissions.max_pattern_bytes, types.max_pattern_bytes);
    for (types.modes, permissions.Mode.names) |x, y| try std.testing.expectEqualStrings(y, x);
}

test "M3a R24: rules of tool mcp" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var why: []const u8 = "";
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"tool\":\"mcp\",\"pattern\":\"mcp__github__*\",\"action\":\"allow\"}", .{});
    const r = (try parse(a, v, "s", &why)).?;
    try std.testing.expectEqual(permissions.RuleTool.mcp, r.tool);
    try std.testing.expectEqualStrings("mcp__github__*", r.pattern.?);
    const bad = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"tool\":\"mcps\",\"action\":\"allow\"}", .{});
    try std.testing.expectEqual(@as(?Rule, null), try parse(a, bad, "s", &why));
    try std.testing.expectEqualStrings("tool must be read, edit, shell, web, mcp or *", why);
}
