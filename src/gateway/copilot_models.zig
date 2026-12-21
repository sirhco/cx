//! ML R9: reads the reply of Copilot's `GET /models`: the models the account may use in chat.
//! Total: any bytes give a list, at worst an empty one, never a crash. The endpoint is not
//! documented; its field names (`data`, `id`, `capabilities.type`,
//! `capabilities.limits.max_context_window_tokens`, `model_picker_enabled`, `policy.state`) are
//! taken from how other open-source clients read it, so every field but `id` is optional.
const std = @import("std");

/// R9: the most models kept, and the longest id.
pub const max_models = 512;
pub const max_id_bytes = 128;

pub const Entry = struct {
    id: []const u8,
    /// `capabilities.limits.max_context_window_tokens`, when it is a positive integer.
    context_window: ?u64,
};

/// R9: the kept models, in the reply's order, each id once (the first wins), at most
/// `max_models`. A model is kept when its `id` is valid (`validId`), `capabilities.type` is
/// `chat` when present, `model_picker_enabled` is not `false` when present, and `policy.state`
/// is `enabled` when present. Anything that is not an object with a `data` array gives an empty
/// list. Everything, the parse tree too, is allocated in `a`: pass a scratch arena and copy what
/// you keep.
pub fn parse(a: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}![]const Entry {
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{ .allocate = .alloc_always }) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return &.{};
    };
    const data = field(root, "data") orelse return &.{};
    if (data != .array) return &.{};
    var out: std.ArrayList(Entry) = .empty;
    for (data.array.items) |m| {
        if (out.items.len == max_models) break;
        const e = entry(m) orelse continue;
        if (has(out.items, e.id)) continue;
        try out.append(a, e);
    }
    return out.items;
}

/// R9: 1 to `max_id_bytes` bytes of `A-Z a-z 0-9 . _ -`.
pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_id_bytes) return false;
    for (id) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '.', '_', '-' => {},
        else => return false,
    };
    return true;
}

/// `v.name` when `v` is an object that has it.
fn field(v: std.json.Value, name: []const u8) ?std.json.Value {
    if (v != .object) return null;
    return v.object.get(name);
}

fn entry(m: std.json.Value) ?Entry {
    const id = field(m, "id") orelse return null;
    if (id != .string or !validId(id.string)) return null;
    const caps = field(m, "capabilities");
    if (caps) |c| if (field(c, "type")) |t| {
        if (t != .string or !std.mem.eql(u8, t.string, "chat")) return null;
    };
    if (field(m, "model_picker_enabled")) |p| if (p == .bool and !p.bool) return null;
    if (field(m, "policy")) |pol| if (field(pol, "state")) |s| {
        if (s != .string or !std.mem.eql(u8, s.string, "enabled")) return null;
    };
    var context: ?u64 = null;
    if (caps) |c| if (field(c, "limits")) |l| if (field(l, "max_context_window_tokens")) |n| {
        if (n == .integer and n.integer > 0) context = @intCast(n.integer);
    };
    return .{ .id = id.string, .context_window = context };
}

fn has(list: []const Entry, id: []const u8) bool {
    for (list) |e| if (std.mem.eql(u8, e.id, id)) return true;
    return false;
}

const T = std.testing;

/// The ids of `parse(a, bytes)`, joined by spaces.
fn ids(a: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    const list = try parse(a, bytes);
    var out: std.ArrayList(u8) = .empty;
    for (list, 0..) |e, i| {
        if (i > 0) try out.append(a, ' ');
        try out.appendSlice(a, e.id);
    }
    return out.items;
}

test "ML R9: a well-formed reply gives its chat models in order, with their context windows" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const list = try parse(arena.allocator(),
        \\{"data":[
        \\ {"id":"gpt-4.1","name":"GPT-4.1","capabilities":{"type":"chat","limits":{"max_context_window_tokens":128000,"max_output_tokens":16384}},"model_picker_enabled":true,"policy":{"state":"enabled"}},
        \\ {"id":"text-embedding-3-small","capabilities":{"type":"embeddings"}},
        \\ {"id":"claude-sonnet-4.6","capabilities":{"type":"chat"}}
        \\],"object":"list"}
    );
    try T.expectEqual(@as(usize, 2), list.len);
    try T.expectEqualStrings("gpt-4.1", list[0].id);
    try T.expectEqual(@as(?u64, 128000), list[0].context_window);
    try T.expectEqualStrings("claude-sonnet-4.6", list[1].id);
    try T.expectEqual(@as(?u64, null), list[1].context_window);
}

test "ML R9: each rule drops a model; a field that is absent keeps it" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "{\"data\":[{\"id\":\"m\"}]}", "m" },
        .{ "{\"data\":[{\"id\":\"m\",\"capabilities\":{}}]}", "m" },
        .{ "{\"data\":[{\"id\":\"m\",\"capabilities\":{\"type\":\"chat\"}}]}", "m" },
        .{ "{\"data\":[{\"id\":\"m\",\"capabilities\":{\"type\":\"completion\"}}]}", "" },
        .{ "{\"data\":[{\"id\":\"m\",\"capabilities\":{\"type\":1}}]}", "" },
        .{ "{\"data\":[{\"id\":\"m\",\"model_picker_enabled\":false}]}", "" },
        .{ "{\"data\":[{\"id\":\"m\",\"model_picker_enabled\":true}]}", "m" },
        .{ "{\"data\":[{\"id\":\"m\",\"model_picker_enabled\":null}]}", "m" },
        .{ "{\"data\":[{\"id\":\"m\",\"policy\":{\"state\":\"disabled\"}}]}", "" },
        .{ "{\"data\":[{\"id\":\"m\",\"policy\":{\"state\":\"unconfigured\"}}]}", "" },
        .{ "{\"data\":[{\"id\":\"m\",\"policy\":{\"state\":\"enabled\"}}]}", "m" },
        .{ "{\"data\":[{\"id\":\"m\",\"policy\":{}}]}", "m" },
    }) |c| try T.expectEqualStrings(c[1], try ids(a, c[0]));
}

test "ML R9: only a positive integer is a context window" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "0", "-5", "1.5", "\"128000\"", "null", "true", "99999999999999999999" }) |v| {
        const json = try std.fmt.allocPrint(a, "{{\"data\":[{{\"id\":\"m\",\"capabilities\":{{\"limits\":{{\"max_context_window_tokens\":{s}}}}}}}]}}", .{v});
        const list = try parse(a, json);
        try T.expectEqual(@as(usize, 1), list.len);
        try T.expectEqual(@as(?u64, null), list[0].context_window);
    }
}

test "ML R9: an id is 1 to 128 bytes of A-Z a-z 0-9 . _ -" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long = &@as([128]u8, @splat('a'));
    for ([_][2][]const u8{
        .{ "{\"data\":[{\"id\":\"\"}]}", "" },
        .{ "{\"data\":[{\"id\":\"" ++ long ++ "\"}]}", long },
        .{ "{\"data\":[{\"id\":\"" ++ long ++ "a\"}]}", "" },
        .{ "{\"data\":[{\"id\":\"a/b\"},{\"id\":\"a b\"},{\"id\":\"caf\\u00e9\"},{\"id\":\"x\\n\"},{\"id\":5},{\"name\":\"no id\"}]}", "" },
        .{ "{\"data\":[{\"id\":\"Gpt_4.1-x\"}]}", "Gpt_4.1-x" },
    }) |c| try T.expectEqualStrings(c[1], try ids(a, c[0]));
}

test "ML R9: at most 512 models, each id once" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var json: std.ArrayList(u8) = .empty;
    try json.appendSlice(a, "{\"data\":[{\"id\":\"m0\"}");
    // `m0` again is dropped, so the kept ones are m0 … m511.
    for (0..600) |i| try json.print(a, ",{{\"id\":\"m{d}\"}}", .{i});
    try json.appendSlice(a, "]}");
    const list = try parse(a, json.items);
    try T.expectEqual(@as(usize, max_models), list.len);
    try T.expectEqualStrings("m0", list[0].id);
    try T.expectEqualStrings("m1", list[1].id);
    try T.expectEqualStrings("m511", list[511].id);
}

test "ML R9: any other shape gives an empty list" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "", "{", "[]", "42", "\"x\"", "null", "{}", "{\"data\":{}}", "{\"data\":\"x\"}", "{\"data\":[1,\"x\",null,[]]}", "<html>forbidden</html>" }) |bytes| {
        try T.expectEqual(@as(usize, 0), (try parse(a, bytes)).len);
    }
}

test "fuzz: copilot_models (ML R9)" {
    const Probe = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [4096]u8 = undefined;
            const n = smith.slice(&buf);
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const list = try parse(arena.allocator(), buf[0..n]);
            try std.testing.expect(list.len <= max_models);
            for (list, 0..) |e, i| {
                try std.testing.expect(validId(e.id));
                if (e.context_window) |c| try std.testing.expect(c > 0);
                for (list[0..i]) |prev| try std.testing.expect(!std.mem.eql(u8, prev.id, e.id));
            }
        }
    };
    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{
        "{\"data\":[{\"id\":\"gpt-4.1\"},{\"id\":\"gpt-4.1\"}]}",
        "{\"data\":[{\"id\":\"\"},{\"id\":\"a b\"},{\"id\":\"m\",\"capabilities\":{\"limits\":{\"max_context_window_tokens\":-1}}}]}",
    }) ++ @import("fuzz_corpus").copilot_models.*) });
}
