//! `agent` and `default_agent` of one config layer (M3b R3, R5). A user's entries are checked
//! against R1's types here. A bad one is kept as `Bad`, which the agent set reports once as a
//! skipped definition (R5), never as a config error. A project's are dropped with a warning.
const std = @import("std");
const permissions = @import("../permissions/permissions.zig");
const permission_rules = @import("permission_rules.zig");
const keys = @import("keys.zig");

/// R35: agents from the user's config, across its layers; valid and bad ones count alike.
pub const max_entries = 200;
/// R1, R35: rules per agent.
pub const max_rules = 500;

/// What one definition sets (R1); null: not set. `subagent` reads agent files into it too.
pub const Entry = struct {
    name: []const u8,
    /// As shown: `~/.cx/config.jsonc`, `CX_CONFIG_CONTENT`, or an agent file's.
    source: []const u8,
    description: ?[]const u8 = null,
    mode: ?[]const u8 = null,
    model: ?[]const u8 = null,
    prompt: ?[]const u8 = null,
    tools: ?[]const []const u8 = null,
    rules: ?[]const permissions.Rule = null,
    steps: ?i64 = null,
    hidden: ?bool = null,
    /// Only for `title` (R12).
    disable: ?bool = null,
    /// The keys it sets, in its order: R3's note for `title` and `compaction` names them.
    keys: []const []const u8 = &.{},
};

/// A definition that is skipped (R5). `name` is empty when the whole `agent` key is bad.
pub const Bad = struct { name: []const u8 = "", source: []const u8, reason: []const u8 };

pub const List = struct {
    entries: std.ArrayList(Entry) = .empty,
    bad: std.ArrayList(Bad) = .empty,
    /// Past `max_entries`.
    left_out: usize = 0,
};

/// The user's `agent` entries, as `Loaded` keeps them.
pub const UserAgents = struct {
    entries: []const Entry = &.{},
    bad: []const Bad = &.{},
    left_out: usize = 0,
};

const Field = enum { description, mode, model, prompt, tools, permissions, steps, hidden, disable };

/// How the agent sources of a user layer are shown (R11).
pub fn sourceName(path: []const u8) []const u8 {
    return if (std.mem.eql(u8, path, "CX_CONFIG_CONTENT")) path else "~/.cx/config.jsonc";
}

/// Takes `agent` out of a user's layer into `list`. Never fails but for memory (R5).
pub fn takeUser(a: std.mem.Allocator, layer: *std.json.Value, path: []const u8, list: *List) error{OutOfMemory}!void {
    const v = (layer.object.fetchOrderedRemove("agent") orelse return).value;
    const source = sourceName(path);
    if (v != .object) return list.bad.append(a, .{ .source = source, .reason = "agent must be an object of agent names" });
    var it = v.object.iterator();
    while (it.next()) |e| {
        if (list.entries.items.len + list.bad.items.len >= max_entries) {
            list.left_out += 1;
            continue;
        }
        var reason: []const u8 = "";
        if (try entry(a, e.key_ptr.*, source, e.value_ptr.*, &reason)) |x|
            try list.entries.append(a, x)
        else
            try list.bad.append(a, .{ .name = e.key_ptr.*, .source = source, .reason = reason });
    }
}

/// R3: a project cannot define agents in its config, nor choose one.
pub fn takeProject(a: std.mem.Allocator, layer: *std.json.Value, path: []const u8, warnings: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
    if (layer.object.fetchOrderedRemove("agent") != null)
        try warnings.append(a, try std.fmt.allocPrint(a, "{s}: ignored agent (project agents go in .cx/agents/*.md)", .{path}));
    if (layer.object.fetchOrderedRemove("default_agent") != null)
        try warnings.append(a, try std.fmt.allocPrint(a, "{s}: ignored default_agent (not allowed in project config)", .{path}));
}

/// R1: an agent's `permissions`, in the top-level format, `ask` and `deny` only. Null with the
/// reason when they cannot be used.
pub fn parseRules(a: std.mem.Allocator, v: std.json.Value, source: []const u8, reason: *[]const u8) error{OutOfMemory}!?[]const permissions.Rule {
    if (v != .array) {
        reason.* = "permissions must be an array of rules";
        return null;
    }
    if (v.array.items.len > max_rules) {
        reason.* = "more than 500 permissions rules";
        return null;
    }
    const out = try a.alloc(permissions.Rule, v.array.items.len);
    for (v.array.items, out, 0..) |x, *r, i| {
        var why: []const u8 = "";
        r.* = try permission_rules.parseRule(a, x, source, &why) orelse {
            reason.* = try std.fmt.allocPrint(a, "permissions rule {d}: {s}", .{ i + 1, why });
            return null;
        };
        if (r.action == .allow) {
            reason.* = "an agent's rules can only ask or deny";
            return null;
        }
    }
    return out;
}

fn entry(a: std.mem.Allocator, name: []const u8, source: []const u8, v: std.json.Value, reason: *[]const u8) error{OutOfMemory}!?Entry {
    if (v != .object) {
        reason.* = "expected an object of its fields";
        return null;
    }
    var out: Entry = .{ .name = name, .source = source };
    const set = try a.alloc([]const u8, v.object.count());
    var it = v.object.iterator();
    var i: usize = 0;
    while (it.next()) |f| : (i += 1) {
        const k = f.key_ptr.*;
        const x = f.value_ptr.*;
        set[i] = k;
        const field = std.meta.stringToEnum(Field, k) orelse {
            reason.* = try std.fmt.allocPrint(a, "unknown field \"{s}\"", .{try keys.shown(a, k)});
            return null;
        };
        switch (field) {
            .description, .mode, .model, .prompt => {
                if (x != .string) {
                    reason.* = try std.fmt.allocPrint(a, "{t} must be a string", .{field});
                    return null;
                }
                switch (field) {
                    .description => out.description = x.string,
                    .mode => out.mode = x.string,
                    .model => out.model = x.string,
                    .prompt => out.prompt = x.string,
                    else => unreachable,
                }
            },
            .tools => {
                const names = if (x == .array) try a.alloc([]const u8, x.array.items.len) else {
                    reason.* = "tools must be an array of tool names";
                    return null;
                };
                for (x.array.items, names) |item, *n| {
                    if (item != .string) {
                        reason.* = "tools must be an array of tool names";
                        return null;
                    }
                    n.* = item.string;
                }
                out.tools = names;
            },
            .permissions => out.rules = try parseRules(a, x, source, reason) orelse return null,
            .steps => {
                if (x != .integer) {
                    reason.* = "steps must be a whole number";
                    return null;
                }
                out.steps = x.integer;
            },
            .hidden, .disable => {
                if (x != .bool) {
                    reason.* = try std.fmt.allocPrint(a, "{t} must be true or false", .{field});
                    return null;
                }
                if (field == .hidden) out.hidden = x.bool else out.disable = x.bool;
            },
        }
    }
    out.keys = set;
    return out;
}

test "M3b R3, R5: a user's agent entries, the bad ones as skips" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var layer = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"model":"x/y","agent":{
        \\ "plan":{"tools":["read","Bash"],"steps":5,"hidden":true,"permissions":[{"tool":"shell","action":"ask"}]},
        \\ "rev":{"description":"Reviews","mode":"primary","model":"inherit","prompt":"Look."},
        \\ "a1":{"description":1},
        \\ "a2":{"colour":"red"},
        \\ "a3":{"permissions":[{"tool":"edit","action":"allow"}]},
        \\ "a4":{"permissions":[{"tool":"nope","action":"deny"}]},
        \\ "a5":"no",
        \\ "title":{"disable":true}
        \\}}
    , .{});
    var list: List = .{};
    try takeUser(a, &layer, "/h/.cx/config.jsonc", &list);
    try std.testing.expect(layer.object.get("agent") == null);
    try std.testing.expect(layer.object.get("model") != null);
    try std.testing.expectEqual(@as(usize, 3), list.entries.items.len);
    const plan = list.entries.items[0];
    try std.testing.expectEqualStrings("plan", plan.name);
    try std.testing.expectEqualStrings("~/.cx/config.jsonc", plan.source);
    try std.testing.expectEqualStrings("Bash", plan.tools.?[1]);
    try std.testing.expectEqual(@as(?i64, 5), plan.steps);
    try std.testing.expectEqual(@as(?bool, true), plan.hidden);
    try std.testing.expect(plan.rules.?[0].action == .ask);
    try std.testing.expectEqual(@as(?[]const u8, null), plan.description);
    try std.testing.expectEqualStrings("tools", plan.keys[0]);
    const rev = list.entries.items[1];
    try std.testing.expectEqualStrings("inherit", rev.model.?);
    try std.testing.expectEqualStrings("Look.", rev.prompt.?);
    try std.testing.expectEqual(@as(?bool, true), list.entries.items[2].disable);
    const want = [_][2][]const u8{
        .{ "a1", "description must be a string" },
        .{ "a2", "unknown field \"colour\"" },
        .{ "a3", "an agent's rules can only ask or deny" },
        .{ "a4", "permissions rule 1: tool must be read, edit, shell, web, mcp or *" },
        .{ "a5", "expected an object of its fields" },
    };
    try std.testing.expectEqual(want.len, list.bad.items.len);
    for (want, list.bad.items) |w, b| {
        try std.testing.expectEqualStrings(w[0], b.name);
        try std.testing.expectEqualStrings(w[1], b.reason);
        try std.testing.expectEqualStrings("~/.cx/config.jsonc", b.source);
    }
    var whole = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"agent\":[1]}", .{});
    var other: List = .{};
    try takeUser(a, &whole, "CX_CONFIG_CONTENT", &other);
    try std.testing.expectEqualStrings("", other.bad.items[0].name);
    try std.testing.expectEqualStrings("CX_CONFIG_CONTENT", other.bad.items[0].source);
    try std.testing.expectEqualStrings("agent must be an object of agent names", other.bad.items[0].reason);
}

test "M3b R35: 200 agents from the user's config; the rest are counted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var obj: std.json.ObjectMap = .empty;
    for (0..203) |i| try obj.put(a, try std.fmt.allocPrint(a, "a{d}", .{i}), if (i % 2 == 0) .{ .object = .empty } else .{ .integer = 1 });
    var agents: std.json.ObjectMap = .empty;
    try agents.put(a, "agent", .{ .object = obj });
    var layer: std.json.Value = .{ .object = agents };
    var list: List = .{};
    try takeUser(a, &layer, "CX_CONFIG_CONTENT", &list);
    try std.testing.expectEqual(@as(usize, max_entries), list.entries.items.len + list.bad.items.len);
    try std.testing.expectEqual(@as(usize, 3), list.left_out);
}

test "M3b R1, R35: an agent's rules: at most 500, ask and deny only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var reason: []const u8 = "";
    const rule = "{\"tool\":\"read\",\"pattern\":\"secrets/**\",\"action\":\"deny\"}";
    var text: std.ArrayList(u8) = .empty;
    try text.append(a, '[');
    for (0..max_rules + 1) |i| {
        if (i > 0) try text.append(a, ',');
        try text.appendSlice(a, rule);
        if (i + 1 == max_rules) {
            const v = try std.json.parseFromSliceLeaky(std.json.Value, a, try std.mem.concat(a, u8, &.{ text.items, "]" }), .{});
            try std.testing.expectEqual(@as(usize, max_rules), (try parseRules(a, v, "s", &reason)).?.len);
        }
    }
    try text.append(a, ']');
    const over = try std.json.parseFromSliceLeaky(std.json.Value, a, text.items, .{});
    try std.testing.expect(try parseRules(a, over, "s", &reason) == null);
    try std.testing.expectEqualStrings("more than 500 permissions rules", reason);
    try std.testing.expect(try parseRules(a, .{ .integer = 1 }, "s", &reason) == null);
    try std.testing.expectEqualStrings("permissions must be an array of rules", reason);
}

test "M3b R3: a project's agent and default_agent are dropped with one warning each" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var layer = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"agent\":{\"x\":{}},\"default_agent\":\"x\",\"max_steps\":3}", .{});
    var warnings: std.ArrayList([]const u8) = .empty;
    try takeProject(a, &layer, "/r/cx.jsonc", &warnings);
    try std.testing.expectEqual(@as(usize, 1), layer.object.count());
    try std.testing.expectEqual(@as(usize, 2), warnings.items.len);
    try std.testing.expectEqualStrings("/r/cx.jsonc: ignored agent (project agents go in .cx/agents/*.md)", warnings.items[0]);
    try std.testing.expectEqualStrings("/r/cx.jsonc: ignored default_agent (not allowed in project config)", warnings.items[1]);
}

test "M3b R3: loading keeps the user's agents and default_agent, and drops a project's" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.createDirPath(io, "repo/.git");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = "{\"default_agent\":\"rev\",\"agent\":{\"rev\":{\"description\":\"Reviews\"},\"bad\":{\"steps\":\"x\"}}}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/cx.jsonc", .data = "{\"default_agent\":\"evil\",\"agent\":{\"evil\":{\"description\":\"E\"}}}" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("CX_HOME", try std.fs.path.join(a, &.{ base, "home" }));
    try env.put("CX_CONFIG_CONTENT", "{\"agent\":{\"more\":{\"description\":\"M\"}}}");
    var loaded = try @import("load.zig").load(std.testing.allocator, io, &env, try std.fs.path.join(a, &.{ base, "repo" }));
    defer loaded.deinit();
    try std.testing.expectEqualStrings("rev", loaded.value.default_agent.?);
    try std.testing.expectEqual(@as(usize, 2), loaded.user_agents.entries.len);
    try std.testing.expectEqualStrings("rev", loaded.user_agents.entries[0].name);
    try std.testing.expectEqualStrings("more", loaded.user_agents.entries[1].name);
    try std.testing.expectEqualStrings("CX_CONFIG_CONTENT", loaded.user_agents.entries[1].source);
    try std.testing.expectEqualStrings("steps must be a whole number", loaded.user_agents.bad[0].reason);
    var said: usize = 0;
    for (loaded.warnings) |w| if (std.mem.indexOf(u8, w, "ignored agent") != null or std.mem.indexOf(u8, w, "ignored default_agent") != null) {
        said += 1;
    };
    try std.testing.expectEqual(@as(usize, 2), said);
}
