//! ML R9: reads the reply of Copilot's `GET /models`: the models the account may use in chat.
//! Total: any bytes give a list, at worst an empty one, never a crash. The endpoint is not
//! documented; its field names (`data`, `id`, `capabilities.type`,
//! `capabilities.limits.max_context_window_tokens`, `model_picker_enabled`, `policy.state`) are
//! taken from how other open-source clients read it, so every field but `id` is optional.
const std = @import("std");

/// R9: the most models kept, and the longest id.
pub const max_models = 512;
pub const max_id_bytes = 128;
/// R9: the deepest `{}`/`[]` nesting read; a real reply is 5 deep. Deeper gives an empty list.
pub const max_depth = 32;

pub const Entry = struct {
    id: []const u8,
    /// `capabilities.limits.max_context_window_tokens`, when it is a positive integer.
    context_window: ?u64,
};

/// R9: the kept models, in the reply's order, each id once (the first wins), at most
/// `max_models`. A model is kept when its `id` is valid (`validId`), `capabilities.type` is
/// `chat` when present, `model_picker_enabled` is not `false` when present, and `policy.state`
/// is `enabled` when present. When no model passes because of `model_picker_enabled` alone —
/// some business accounts mark every model `false` — that rule is dropped: the models the
/// other rules keep are the list. Of a key that appears twice in one object, the first counts.
/// Anything that is not one well-formed object with a `data` array, or that nests deeper than
/// `max_depth`, gives an empty list. The reply is read as a stream of tokens, never as a tree,
/// so memory is a small multiple of the input's size at most. Everything is allocated in `a`:
/// pass a scratch arena and copy what you keep.
pub fn parse(a: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}![]const Entry {
    var s = Scanner.initCompleteInput(a, bytes);
    defer s.deinit();
    var out: std.ArrayList(Entry) = .empty;
    readRoot(a, &s, &out) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Bad => return &.{},
    };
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

const Scanner = std.json.Scanner;

/// `Bad`: the bytes are not a reply `parse` reads; it gives an empty list.
const Fail = error{ Bad, OutOfMemory };

fn readRoot(a: std.mem.Allocator, s: *Scanner, out: *std.ArrayList(Entry)) Fail!void {
    if (try next(s) != .object_begin) return error.Bad;
    var seen_data = false;
    while (try key(a, s)) |k| {
        if (!seen_data and eql(k, "data")) {
            seen_data = true;
            try readData(a, s, out);
        } else try skip(s);
    }
    if (try next(s) != .end_of_document) return error.Bad;
}

/// Picker-enabled models go to `out`, picker-hidden ones to a second list, each capped at
/// `max_models` with each id once. The second list is used only when `out` stays empty.
fn readData(a: std.mem.Allocator, s: *Scanner, out: *std.ArrayList(Entry)) Fail!void {
    if (try peek(s) != .array_begin) return error.Bad;
    _ = try next(s);
    var hidden: std.ArrayList(Entry) = .empty;
    while (try peek(s) != .array_end) {
        if (out.items.len == max_models) {
            try skip(s);
            continue;
        }
        const m = try readModel(a, s) orelse continue;
        const list = if (m.hidden) &hidden else out;
        if (list.items.len == max_models or has(list.items, m.entry.id)) continue;
        try list.append(a, .{ .id = try a.dupe(u8, m.entry.id), .context_window = m.entry.context_window });
    }
    _ = try next(s);
    if (out.items.len == 0) out.* = hidden;
}

/// A model `readModel` keeps. `hidden`: its `model_picker_enabled` is `false`.
const Model = struct { entry: Entry, hidden: bool };

/// One element of `data`: its entry, or null when a rule drops it. `id` may point into the
/// input or a scratch copy; `readData` copies the ones it keeps.
fn readModel(a: std.mem.Allocator, s: *Scanner) Fail!?Model {
    if (try peek(s) != .object_begin) {
        try skip(s);
        return null;
    }
    _ = try next(s);
    var id: ?[]const u8 = null;
    var drop = false;
    var hidden = false;
    var context: ?u64 = null;
    var seen: struct { id: bool = false, caps: bool = false, picker: bool = false, policy: bool = false } = .{};
    while (try key(a, s)) |k| {
        if (!seen.id and eql(k, "id")) {
            seen.id = true;
            id = try string(a, s);
        } else if (!seen.caps and eql(k, "capabilities")) {
            seen.caps = true;
            try readCapabilities(a, s, &drop, &context);
        } else if (!seen.picker and eql(k, "model_picker_enabled")) {
            seen.picker = true;
            if (try peek(s) == .false) hidden = true;
            try skip(s);
        } else if (!seen.policy and eql(k, "policy")) {
            seen.policy = true;
            try readPolicy(a, s, &drop);
        } else try skip(s);
    }
    const i = id orelse return null;
    if (drop or !validId(i)) return null;
    return .{ .entry = .{ .id = i, .context_window = context }, .hidden = hidden };
}

/// `capabilities`: `type` must be the string `chat`; `limits.max_context_window_tokens` is
/// the context window when it is a positive integer that fits an i64.
fn readCapabilities(a: std.mem.Allocator, s: *Scanner, drop: *bool, context: *?u64) Fail!void {
    if (try peek(s) != .object_begin) return skip(s);
    _ = try next(s);
    var seen_type = false;
    var seen_limits = false;
    while (try key(a, s)) |k| {
        if (!seen_type and eql(k, "type")) {
            seen_type = true;
            const t = try string(a, s);
            if (t == null or !eql(t.?, "chat")) drop.* = true;
        } else if (!seen_limits and eql(k, "limits")) {
            seen_limits = true;
            if (try peek(s) != .object_begin) {
                try skip(s);
                continue;
            }
            _ = try next(s);
            var seen_max = false;
            while (try key(a, s)) |lk| {
                if (!seen_max and eql(lk, "max_context_window_tokens")) {
                    seen_max = true;
                    context.* = try positive(a, s);
                } else try skip(s);
            }
        } else try skip(s);
    }
}

/// `policy`: `state` must be the string `enabled`.
fn readPolicy(a: std.mem.Allocator, s: *Scanner, drop: *bool) Fail!void {
    if (try peek(s) != .object_begin) return skip(s);
    _ = try next(s);
    var seen_state = false;
    while (try key(a, s)) |k| {
        if (!seen_state and eql(k, "state")) {
            seen_state = true;
            const st = try string(a, s);
            if (st == null or !eql(st.?, "enabled")) drop.* = true;
        } else try skip(s);
    }
}

/// The next value when it is a string; any other value is skipped and gives null.
fn string(a: std.mem.Allocator, s: *Scanner) Fail!?[]const u8 {
    if (try peek(s) != .string) {
        try skip(s);
        return null;
    }
    return switch (try nextAlloc(a, s)) {
        .string => |v| v,
        .allocated_string => |v| v,
        else => error.Bad,
    };
}

/// The next value when it is a positive integer that fits an i64; anything else gives null.
fn positive(a: std.mem.Allocator, s: *Scanner) Fail!?u64 {
    if (try peek(s) != .number) {
        try skip(s);
        return null;
    }
    const text = switch (try nextAlloc(a, s)) {
        .number => |v| v,
        .allocated_number => |v| v,
        else => return error.Bad,
    };
    if (!std.json.isNumberFormattedLikeAnInteger(text)) return null;
    const n = std.fmt.parseInt(i64, text, 10) catch return null;
    return if (n > 0) @intCast(n) else null;
}

/// The next key of the open object, or null at its end.
fn key(a: std.mem.Allocator, s: *Scanner) Fail!?[]const u8 {
    return switch (try nextAlloc(a, s)) {
        .object_end => null,
        .string => |v| v,
        .allocated_string => |v| v,
        else => error.Bad,
    };
}

/// Skips the next value without keeping any of it; nesting past `max_depth` is `Bad`.
fn skip(s: *Scanner) Fail!void {
    const height = s.stackHeight();
    while (true) {
        switch (try next(s)) {
            .object_begin, .array_begin => {},
            .partial_number, .partial_string, .partial_string_escaped_1, .partial_string_escaped_2, .partial_string_escaped_3, .partial_string_escaped_4 => {},
            .end_of_document => return error.Bad,
            else => if (s.stackHeight() == height) return,
        }
    }
}

fn next(s: *Scanner) Fail!std.json.Token {
    const t = s.next() catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Bad,
    };
    if (s.stackHeight() > max_depth) return error.Bad;
    return t;
}

/// The next string or number whole, allocated in `a` only when it has escapes.
fn nextAlloc(a: std.mem.Allocator, s: *Scanner) Fail!std.json.Token {
    const t = s.nextAllocMax(a, .alloc_if_needed, s.input.len) catch |e| return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Bad,
    };
    if (s.stackHeight() > max_depth) return error.Bad;
    return t;
}

fn peek(s: *Scanner) Fail!std.json.TokenType {
    return s.peekNextTokenType() catch error.Bad;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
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
        .{ "{\"data\":[{\"id\":\"m\",\"model_picker_enabled\":false},{\"id\":\"n\",\"model_picker_enabled\":true}]}", "n" },
        .{ "{\"data\":[{\"id\":\"m\",\"model_picker_enabled\":true}]}", "m" },
        .{ "{\"data\":[{\"id\":\"m\",\"model_picker_enabled\":null}]}", "m" },
        .{ "{\"data\":[{\"id\":\"m\",\"policy\":{\"state\":\"disabled\"}}]}", "" },
        .{ "{\"data\":[{\"id\":\"m\",\"policy\":{\"state\":\"unconfigured\"}}]}", "" },
        .{ "{\"data\":[{\"id\":\"m\",\"policy\":{\"state\":\"enabled\"}}]}", "m" },
        .{ "{\"data\":[{\"id\":\"m\",\"policy\":{}}]}", "m" },
    }) |c| try T.expectEqualStrings(c[1], try ids(a, c[0]));
}

test "ML R9: when no model is picker-enabled, as for some business accounts, the picker flag is ignored" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A business account's reply: every model has the picker flag off; policy still decides.
    try T.expectEqualStrings("gpt-4.1 claude-haiku-4.5", try ids(a,
        \\{"data":[
        \\ {"id":"gpt-4.1","capabilities":{"type":"chat"},"model_picker_enabled":false,"policy":{"state":"enabled"}},
        \\ {"id":"claude-opus-4.6","capabilities":{"type":"chat"},"model_picker_enabled":false,"policy":{"state":"disabled"}},
        \\ {"id":"text-embedding-3-small","capabilities":{"type":"embeddings"},"model_picker_enabled":false},
        \\ {"id":"claude-haiku-4.5","capabilities":{"type":"chat"},"model_picker_enabled":false,"policy":{"state":"enabled"}}
        \\]}
    ));
    // One picker-enabled model anywhere, even last: only the picker-enabled ones are kept.
    try T.expectEqualStrings("b", try ids(a,
        \\{"data":[{"id":"a","model_picker_enabled":false},{"id":"b"},{"id":"c","model_picker_enabled":false}]}
    ));
    // An id hidden first and shown later is kept once, in its shown place.
    try T.expectEqualStrings("b a", try ids(a,
        \\{"data":[{"id":"a","model_picker_enabled":false},{"id":"b"},{"id":"a"}]}
    ));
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

test "ML R9: a repeated key keeps its first value; escaped keys and ids are read" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "{\"data\":[{\"id\":\"m\",\"id\":\"n\"}]}", "m" },
        .{ "{\"data\":[{\"id\":\"m\"}],\"data\":[{\"id\":\"n\"}]}", "m" },
        .{ "{\"data\":[{\"id\":\"m\",\"policy\":{\"state\":\"enabled\",\"state\":\"disabled\"}}]}", "m" },
        .{ "{\"data\":[{\"id\":\"m\",\"capabilities\":{\"type\":\"embeddings\",\"type\":\"chat\"}}]}", "" },
        .{ "{\"x\":1,\"x\":2,\"\\u0064ata\":[{\"\\u0069d\":\"\\u006d1\"}]}", "m1" },
        .{ "{\"data\":[{\"id\":\"m\"}]} trailing", "" },
        .{ "{\"data\":[{\"id\":\"m\"},]}", "" },
    }) |c| try T.expectEqualStrings(c[1], try ids(a, c[0]));
}

test "ML R9: nesting deeper than max_depth gives an empty list; a real reply's depth is read" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const deep = "{\"data\":[{\"id\":\"m\",\"x\":" ++ @as([max_depth - 3]u8, @splat('[')) ++ @as([max_depth - 3]u8, @splat(']')) ++ "}]}";
    try T.expectEqualStrings("m", try ids(a, deep));
    const too_deep = "{\"data\":[{\"id\":\"m\",\"x\":" ++ @as([max_depth - 2]u8, @splat('[')) ++ @as([max_depth - 2]u8, @splat(']')) ++ "}]}";
    try T.expectEqualStrings("", try ids(a, too_deep));
}

test "ML R9: 1 MiB of hostile input parses in under 4 MiB" {
    const input = try T.allocator.alloc(u8, 1 << 20);
    defer T.allocator.free(input);
    const budget = try T.allocator.alloc(u8, 4 << 20);
    defer T.allocator.free(budget);

    @memset(input, '[');
    {
        var fixed = std.heap.FixedBufferAllocator.init(budget);
        var arena = std.heap.ArenaAllocator.init(fixed.allocator());
        defer arena.deinit();
        try T.expectEqual(@as(usize, 0), (try parse(arena.allocator(), input)).len);
    }

    // `{"data":[{"id":"m"},{"id":"m"},…,{"id":"m"}]}`, 1 MiB long.
    const head = "{\"data\":[";
    const item = "{\"id\":\"m\"},";
    const tail = "{\"id\":\"m\"}]}";
    const n = (input.len - head.len - tail.len) / item.len;
    var w: usize = 0;
    @memcpy(input[w..][0..head.len], head);
    w += head.len;
    for (0..n) |_| {
        @memcpy(input[w..][0..item.len], item);
        w += item.len;
    }
    @memcpy(input[w..][0..tail.len], tail);
    w += tail.len;
    {
        var fixed = std.heap.FixedBufferAllocator.init(budget);
        var arena = std.heap.ArenaAllocator.init(fixed.allocator());
        defer arena.deinit();
        const list = try parse(arena.allocator(), input[0..w]);
        try T.expectEqual(@as(usize, 1), list.len);
        try T.expectEqualStrings("m", list[0].id);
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
