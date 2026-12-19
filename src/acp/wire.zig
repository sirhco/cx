//! ACP v1 wire shapes (M3c R2–R13): the params cx reads and the results and updates it writes.
//! Pure: no I/O. Field names are ACP's (camelCase), so `std.json.Stringify` writes the structs as
//! they are. The shapes follow `../fx/src/protocol/spec/acp/v1/schema.json`; no fx code is used.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const jsonrpc = shared.jsonrpc;
const tools = @import("../tools/tools.zig");
const permissions = @import("../permissions/permissions.zig");
const commands = @import("commands.zig");

pub const protocol_version: i64 = 1;
pub const Error = error{OutOfMemory};
pub const Invalid = error{InvalidParams};

// ---------------------------------------------------------------- reading

pub const Initialize = struct { protocol_version: i64 };
pub const New = struct { cwd: []const u8, mcp_servers: usize };
pub const Load = struct { session_id: []const u8, cwd: []const u8, mcp_servers: usize };
pub const Block = union(enum) {
    text: []const u8,
    /// A `resource_link`'s uri.
    link: []const u8,
    /// An embedded text `resource`.
    resource: struct { uri: []const u8, text: []const u8 },
};
pub const Prompt = struct { session_id: []const u8, blocks: []const Block };
pub const SetMode = struct { session_id: []const u8, mode_id: []const u8 };
pub const SetConfig = struct { session_id: []const u8, config_id: []const u8, value: []const u8 };
pub const Cancel = struct { session_id: []const u8 };
pub const PermissionReply = union(enum) { selected: []const u8, cancelled };

fn fail(why: *[]const u8, text: []const u8) Invalid {
    why.* = text;
    return error.InvalidParams;
}

fn object(v: ?std.json.Value, why: *[]const u8) Invalid!std.json.ObjectMap {
    const x = v orelse return fail(why, "params are missing");
    if (x != .object) return fail(why, "params must be an object");
    return x.object;
}

/// The string at `key`; `text` says why when there is none.
fn string(o: std.json.ObjectMap, key: []const u8, why: *[]const u8, text: []const u8) Invalid![]const u8 {
    const x = o.get(key) orelse return fail(why, text);
    if (x != .string) return fail(why, text);
    return x.string;
}

/// R3: how many MCP servers the editor named; cx starts none of them.
fn serverCount(o: std.json.ObjectMap, why: *[]const u8) Invalid!usize {
    const x = o.get("mcpServers") orelse return 0;
    if (x != .array) return fail(why, "mcpServers must be an array");
    return x.array.items.len;
}

/// R2: the client's version is read and answered with 1 whatever it is.
pub fn decodeInitialize(v: ?std.json.Value, why: *[]const u8) Invalid!Initialize {
    const o = try object(v, why);
    const ver = o.get("protocolVersion") orelse return .{ .protocol_version = protocol_version };
    if (ver != .integer) return fail(why, "protocolVersion must be an integer");
    return .{ .protocol_version = ver.integer };
}

pub fn decodeNew(v: ?std.json.Value, why: *[]const u8) Invalid!New {
    const o = try object(v, why);
    return .{ .cwd = try string(o, "cwd", why, "cwd must be a string"), .mcp_servers = try serverCount(o, why) };
}

pub fn decodeLoad(v: ?std.json.Value, why: *[]const u8) Invalid!Load {
    const o = try object(v, why);
    return .{
        .session_id = try string(o, "sessionId", why, "sessionId must be a string"),
        .cwd = try string(o, "cwd", why, "cwd must be a string"),
        .mcp_servers = try serverCount(o, why),
    };
}

/// R5: text, `resource_link` and embedded text resources; any other block is refused here,
/// before a turn starts.
pub fn decodePrompt(a: std.mem.Allocator, v: ?std.json.Value, why: *[]const u8) (Invalid || Error)!Prompt {
    const o = try object(v, why);
    const id = try string(o, "sessionId", why, "sessionId must be a string");
    const list = o.get("prompt") orelse return fail(why, "prompt must be an array");
    if (list != .array) return fail(why, "prompt must be an array");
    const blocks = try a.alloc(Block, list.array.items.len);
    for (list.array.items, blocks) |item, *b| b.* = try block(item, why);
    return .{ .session_id = id, .blocks = blocks };
}

fn block(item: std.json.Value, why: *[]const u8) Invalid!Block {
    if (item != .object) return fail(why, "a prompt block must be an object");
    const o = item.object;
    const kind = try string(o, "type", why, "a prompt block needs a type");
    if (std.mem.eql(u8, kind, "text")) return .{ .text = try string(o, "text", why, "a text block needs text") };
    if (std.mem.eql(u8, kind, "resource_link")) return .{ .link = try string(o, "uri", why, "a resource_link block needs a uri") };
    if (std.mem.eql(u8, kind, "resource")) {
        const r = o.get("resource") orelse return fail(why, "a resource block needs a resource");
        if (r != .object) return fail(why, "a resource block needs a resource");
        const uri = try string(r.object, "uri", why, "a resource needs a uri");
        const text = r.object.get("text") orelse return fail(why, "only text resources are supported");
        if (text != .string) return fail(why, "only text resources are supported");
        return .{ .resource = .{ .uri = uri, .text = text.string } };
    }
    if (std.mem.eql(u8, kind, "image")) return fail(why, "images are not supported");
    if (std.mem.eql(u8, kind, "audio")) return fail(why, "audio is not supported");
    return fail(why, "unknown prompt block type");
}

pub fn decodeSetMode(v: ?std.json.Value, why: *[]const u8) Invalid!SetMode {
    const o = try object(v, why);
    return .{ .session_id = try string(o, "sessionId", why, "sessionId must be a string"), .mode_id = try string(o, "modeId", why, "modeId must be a string") };
}

pub fn decodeSetConfig(v: ?std.json.Value, why: *[]const u8) Invalid!SetConfig {
    const o = try object(v, why);
    return .{
        .session_id = try string(o, "sessionId", why, "sessionId must be a string"),
        .config_id = try string(o, "configId", why, "configId must be a string"),
        .value = try string(o, "value", why, "value must be a string"),
    };
}

pub fn decodeCancel(v: ?std.json.Value, why: *[]const u8) Invalid!Cancel {
    const o = try object(v, why);
    return .{ .session_id = try string(o, "sessionId", why, "sessionId must be a string") };
}

/// R7: `{outcome: {outcome: "cancelled"}}` or `{outcome: {outcome: "selected", optionId}}`.
pub fn decodePermissionReply(v: std.json.Value) Invalid!PermissionReply {
    if (v != .object) return error.InvalidParams;
    const out = v.object.get("outcome") orelse return error.InvalidParams;
    if (out != .object) return error.InvalidParams;
    const kind = out.object.get("outcome") orelse return error.InvalidParams;
    if (kind != .string) return error.InvalidParams;
    if (std.mem.eql(u8, kind.string, "cancelled")) return .cancelled;
    if (!std.mem.eql(u8, kind.string, "selected")) return error.InvalidParams;
    const id = out.object.get("optionId") orelse return error.InvalidParams;
    if (id != .string) return error.InvalidParams;
    return .{ .selected = id.string };
}

// ---------------------------------------------------------------- writing

pub const Kind = enum { read, edit, delete, move, search, execute, think, fetch, switch_mode, other };
pub const Status = enum { pending, in_progress, completed, failed };
pub const Text = struct { type: []const u8 = "text", text: []const u8 };
pub const Location = struct { path: []const u8, line: ?u32 = null };

/// A tool call's content: `{type: "content", content}` or `{type: "diff", path, oldText, newText}`.
pub const Content = struct {
    type: []const u8,
    content: ?Text = null,
    path: ?[]const u8 = null,
    oldText: ?[]const u8 = null,
    newText: ?[]const u8 = null,

    pub fn text(t: []const u8) Content {
        return .{ .type = "content", .content = .{ .text = t } };
    }
    /// `old` null: a new file.
    pub fn diff(path: []const u8, old: ?[]const u8, new: []const u8) Content {
        return .{ .type = "diff", .path = path, .oldText = old, .newText = new };
    }
};

pub const ToolCall = struct {
    sessionUpdate: []const u8 = "tool_call",
    toolCallId: []const u8,
    title: []const u8,
    kind: Kind,
    status: Status = .pending,
    rawInput: ?std.json.Value = null,
    locations: ?[]const Location = null,
};

pub const ToolUpdate = struct {
    sessionUpdate: []const u8 = "tool_call_update",
    toolCallId: []const u8,
    status: ?Status = null,
    content: ?[]const Content = null,
};

/// `toolCall` of `session/request_permission`: a ToolCallUpdate, without `sessionUpdate`.
pub const AskedCall = struct {
    toolCallId: []const u8,
    title: []const u8,
    kind: Kind,
    status: Status = .pending,
    content: ?[]const Content = null,
};

pub const OptionKind = enum { allow_once, allow_always, reject_once, reject_always };
pub const Option = struct { optionId: []const u8, name: []const u8, kind: OptionKind };

pub const ChunkKind = enum { user_message_chunk, agent_message_chunk, agent_thought_chunk };
pub const Chunk = struct { sessionUpdate: []const u8, content: Text };

pub fn chunk(kind: ChunkKind, text: []const u8) Chunk {
    return .{ .sessionUpdate = @tagName(kind), .content = .{ .text = text } };
}

pub const PlanStatus = enum { pending, in_progress, completed };
pub const PlanEntry = struct { content: []const u8, priority: []const u8 = "medium", status: PlanStatus };
pub const Plan = struct { sessionUpdate: []const u8 = "plan", entries: []const PlanEntry };

pub const Hint = struct { hint: []const u8 };
pub const Command = struct { name: []const u8, description: []const u8, input: ?Hint = null };
pub const Commands = struct { sessionUpdate: []const u8 = "available_commands_update", availableCommands: []const Command };

pub const ModeUpdate = struct { sessionUpdate: []const u8 = "current_mode_update", currentModeId: []const u8 };
pub const ModeInfo = struct { id: []const u8, name: []const u8, description: []const u8 };
pub const ModeState = struct { currentModeId: []const u8, availableModes: []const ModeInfo };
pub const Choice = struct { value: []const u8, name: []const u8 };
pub const ConfigOption = struct { id: []const u8, name: []const u8, category: []const u8, type: []const u8 = "select", currentValue: []const u8, options: []const Choice };
pub const ConfigUpdate = struct { sessionUpdate: []const u8 = "config_option_update", configOptions: []const ConfigOption };

pub const StopReason = enum { end_turn, max_turn_requests, refusal, cancelled };

/// R8: the modes, in the order of `permissions.Mode.names`, each with one line.
pub const modes = [_]ModeInfo{
    .{ .id = "ask", .name = "Ask", .description = "Asks before edits, commands and anything outside the project" },
    .{ .id = "accept-edits", .name = "Accept edits", .description = "Edits files in the project without asking" },
    .{ .id = "auto", .name = "Auto", .description = "Also runs commands that only read without asking" },
    .{ .id = "full-access", .name = "Full access", .description = "Runs everything but what a deny rule covers" },
};

comptime {
    // R8: the pickers' ids are the modes cx parses, in their order.
    if (modes.len != permissions.Mode.names.len) @compileError("wire.modes must list permissions.Mode.names");
    for (modes, permissions.Mode.names) |m, n| {
        if (!std.mem.eql(u8, m.id, n)) @compileError("wire.modes must follow permissions.Mode.names");
    }
}

/// What the mode and model pickers show (R8, R9).
pub const Choices = struct { mode: []const u8, model: []const u8, models: []const []const u8 };

/// R8, R9: the `mode` and `model` options, as `configOptions` and `config_option_update` carry them.
pub fn configOptions(a: std.mem.Allocator, c: Choices) Error![]const ConfigOption {
    const mode_choices = try a.alloc(Choice, modes.len);
    for (modes, mode_choices) |m, *o| o.* = .{ .value = m.id, .name = m.name };
    const model_choices = try a.alloc(Choice, c.models.len);
    for (c.models, model_choices) |m, *o| o.* = .{ .value = m, .name = m };
    return a.dupe(ConfigOption, &.{
        .{ .id = "mode", .name = "Mode", .category = "mode", .currentValue = c.mode, .options = mode_choices },
        .{ .id = "model", .name = "Model", .category = "model", .currentValue = c.model, .options = model_choices },
    });
}

fn json(a: std.mem.Allocator, v: anytype) Error![]u8 {
    return std.json.Stringify.valueAlloc(a, try valid(a, v), .{ .emit_null_optional_fields = false });
}

/// R13: `s` as valid UTF-8, each byte that does not start a valid sequence as U+FFFD; `s` itself
/// when it is valid. `std.json.Stringify` writes a string that is not valid UTF-8 as an array of
/// numbers, and ACP wants strings (a file's old text in a diff or a hook's stderr may be neither).
pub fn utf8(a: std.mem.Allocator, s: []const u8) Error![]const u8 {
    // Each byte becomes at most the 3 bytes of U+FFFD: the budget never cuts.
    return (try tools.sanitizedPrefix(a, s, s.len * 3, false)).text;
}

/// `v` with every string `utf8`: a copy, in `a`, of the structs, optionals, slices, arrays and
/// unions that hold one. A type with its own `jsonStringify`, and `std.json.Value` (raw JSON,
/// already valid), is kept as it is.
fn valid(a: std.mem.Allocator, v: anytype) Error!@TypeOf(v) {
    const V = @TypeOf(v);
    switch (@typeInfo(V)) {
        .@"struct" => |info| {
            if (V == std.json.Value or comptime std.meta.hasFn(V, "jsonStringify")) return v;
            var out = v;
            inline for (info.field_names, info.field_attrs) |name, attrs| {
                if (!attrs.@"comptime") @field(out, name) = try valid(a, @field(v, name));
            }
            return out;
        },
        .optional => return if (v) |x| try valid(a, x) else null,
        .@"union" => |info| {
            if (info.tag_type == null or V == std.json.Value or comptime std.meta.hasFn(V, "jsonStringify")) return v;
            switch (v) {
                inline else => |x, tag| return @unionInit(V, @tagName(tag), try valid(a, x)),
            }
        },
        .pointer => |info| {
            if (info.size != .slice) return v;
            if (V == []const u8) return utf8(a, v);
            if (V == []u8) return @constCast(try utf8(a, v));
            if (info.child == u8) return v; // sentinel-terminated: cx's own text
            const out = try a.alloc(info.child, v.len);
            for (v, out) |x, *o| o.* = try valid(a, x);
            return out;
        },
        .array => |info| {
            if (info.child == u8) return v;
            var out = v;
            for (&out, v) |*o, x| o.* = try valid(a, x);
            return out;
        },
        else => return v,
    }
}

fn modeState(mode: []const u8) ModeState {
    return .{ .currentModeId = mode, .availableModes = &modes };
}

/// R2.
pub fn initializeResult(a: std.mem.Allocator, version: []const u8) Error![]u8 {
    return json(a, .{
        .protocolVersion = protocol_version,
        .agentCapabilities = .{
            .loadSession = true,
            .promptCapabilities = .{ .image = false, .audio = false, .embeddedContext = true },
            .mcpCapabilities = .{ .http = false, .sse = false },
        },
        .authMethods = @as([]const ModeInfo, &.{}),
        .agentInfo = .{ .name = "cx", .version = version },
    });
}

/// R3.
pub fn newResult(a: std.mem.Allocator, session_id: []const u8, c: Choices) Error![]u8 {
    return json(a, .{ .sessionId = session_id, .modes = modeState(c.mode), .configOptions = try configOptions(a, c) });
}

/// R4.
pub fn loadResult(a: std.mem.Allocator, c: Choices) Error![]u8 {
    return json(a, .{ .modes = modeState(c.mode), .configOptions = try configOptions(a, c) });
}

/// R8, R9: `session/set_config_option`'s answer.
pub fn configResult(a: std.mem.Allocator, c: Choices) Error![]u8 {
    return json(a, .{ .configOptions = try configOptions(a, c) });
}

/// R5.
pub fn stopResult(a: std.mem.Allocator, reason: StopReason) Error![]u8 {
    return json(a, .{ .stopReason = reason });
}

/// `session/update`'s params with `u` (one of the update structs above) as the update.
pub fn update(a: std.mem.Allocator, session_id: []const u8, u: anytype) Error![]u8 {
    return json(a, .{ .sessionId = session_id, .update = u });
}

/// R7, R11.
pub fn permissionParams(a: std.mem.Allocator, session_id: []const u8, call: AskedCall, options: []const Option) Error![]u8 {
    return json(a, .{ .sessionId = session_id, .toolCall = call, .options = options });
}

// ---------------------------------------------------------------- fuzz body

/// R16: what the reader does with one line, short of running anything.
pub fn drive(a: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!void {
    const m = jsonrpc.parse(a, bytes) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooLarge, error.Invalid => {
            const code = try jsonrpc.refusalCode(a, bytes);
            std.debug.assert(code == jsonrpc.parse_error or code == jsonrpc.invalid_request);
            return;
        },
    };
    var why: []const u8 = "";
    switch (m) {
        .request => |r| {
            _ = decodeInitialize(r.params, &why) catch {};
            _ = decodeNew(r.params, &why) catch {};
            _ = decodeLoad(r.params, &why) catch {};
            _ = decodeSetMode(r.params, &why) catch {};
            _ = decodeSetConfig(r.params, &why) catch {};
            if (decodePrompt(a, r.params, &why)) |p| {
                const text = try commands.promptText(a, p.blocks);
                _ = commands.call(text, null);
            } else |e| if (e == error.OutOfMemory) return error.OutOfMemory;
        },
        .notification => |n| _ = decodeCancel(n.params, &why) catch {},
        .result => |r| _ = decodePermissionReply(r.value) catch {},
        .failure => {},
    }
}

const testing = std.testing;

fn value(a: std.mem.Allocator, text: []const u8) !?std.json.Value {
    return try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
}

test "M3c R13: strings that are not valid UTF-8 are written as strings with U+FFFD" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Pick = union(enum) { word: []const u8, n: u32 };
    const contents = [_]Content{ .text("a\xffb"), .diff("/p/x", "old \xe2\x82", "new") };
    const Shape = struct { update: ToolUpdate, maybe: ?[]const u8, picks: []const Pick, fine: []const u8 };
    const out = try json(a, Shape{
        .update = .{ .toolCallId = "1-c", .content = &contents },
        .maybe = "\xff",
        .picks = &.{ .{ .word = "\xc3" }, .{ .n = 2 } },
        .fine = "caf\u{e9}",
    });
    try std.testing.expect(std.unicode.utf8ValidateSlice(out));
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, out, .{});
    const c = v.object.get("update").?.object.get("content").?.array.items;
    try std.testing.expectEqualStrings("a\u{fffd}b", c[0].object.get("content").?.object.get("text").?.string);
    try std.testing.expectEqualStrings("old \u{fffd}\u{fffd}", c[1].object.get("oldText").?.string);
    try std.testing.expectEqualStrings("\u{fffd}", v.object.get("maybe").?.string);
    try std.testing.expectEqualStrings("\u{fffd}", v.object.get("picks").?.array.items[0].object.get("word").?.string);
    try std.testing.expectEqualStrings("caf\u{e9}", v.object.get("fine").?.string);
    // A valid string is not copied, and nothing is allocated for it.
    const s: []const u8 = "the message is larger than 4 MiB";
    try std.testing.expectEqual(s.ptr, (try utf8(a, s)).ptr);
    try std.testing.expectEqual(s.ptr, (try utf8(std.testing.failing_allocator, s)).ptr);
}

test "M3c R2: the initialize result, field for field; any client version is read" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings(
        "{\"protocolVersion\":1,\"agentCapabilities\":{\"loadSession\":true,\"promptCapabilities\":{\"image\":false,\"audio\":false,\"embeddedContext\":true},\"mcpCapabilities\":{\"http\":false,\"sse\":false}},\"authMethods\":[],\"agentInfo\":{\"name\":\"cx\",\"version\":\"0.3.0\"}}",
        try initializeResult(a, "0.3.0"),
    );
    var why: []const u8 = "";
    try testing.expectEqual(@as(i64, 7), (try decodeInitialize(try value(a, "{\"protocolVersion\":7,\"clientCapabilities\":{}}"), &why)).protocol_version);
    try testing.expectEqual(@as(i64, 1), (try decodeInitialize(try value(a, "{}"), &why)).protocol_version);
    try testing.expectError(error.InvalidParams, decodeInitialize(null, &why));
    try testing.expectError(error.InvalidParams, decodeInitialize(try value(a, "{\"protocolVersion\":\"1\"}"), &why));
}

test "M3c R3, R4: new and load params; bad ones say why" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var why: []const u8 = "";
    const n = try decodeNew(try value(a, "{\"cwd\":\"/p\",\"mcpServers\":[{},{}]}"), &why);
    try testing.expectEqualStrings("/p", n.cwd);
    try testing.expectEqual(@as(usize, 2), n.mcp_servers);
    try testing.expectEqual(@as(usize, 0), (try decodeNew(try value(a, "{\"cwd\":\"/p\"}"), &why)).mcp_servers);
    try testing.expectError(error.InvalidParams, decodeNew(try value(a, "{\"cwd\":3}"), &why));
    try testing.expectEqualStrings("cwd must be a string", why);
    try testing.expectError(error.InvalidParams, decodeNew(try value(a, "{\"cwd\":\"/p\",\"mcpServers\":{}}"), &why));
    const l = try decodeLoad(try value(a, "{\"sessionId\":\"abc\",\"cwd\":\"/p\",\"mcpServers\":[]}"), &why);
    try testing.expectEqualStrings("abc", l.session_id);
    try testing.expectError(error.InvalidParams, decodeLoad(try value(a, "{\"cwd\":\"/p\"}"), &why));
    try testing.expectEqualStrings("sessionId must be a string", why);
}

test "M3c R5: prompt blocks: text, resource_link and text resources; images, audio and blobs are refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var why: []const u8 = "";
    const p = try decodePrompt(a, try value(a,
        \\{"sessionId":"s","prompt":[{"type":"text","text":"hi"},{"type":"resource_link","uri":"file:///a","name":"a"},{"type":"resource","resource":{"uri":"file:///b","text":"B"}}]}
    ), &why);
    try testing.expectEqualStrings("s", p.session_id);
    try testing.expectEqual(@as(usize, 3), p.blocks.len);
    try testing.expectEqualStrings("hi", p.blocks[0].text);
    try testing.expectEqualStrings("file:///a", p.blocks[1].link);
    try testing.expectEqualStrings("B", p.blocks[2].resource.text);
    try testing.expectError(error.InvalidParams, decodePrompt(a, try value(a, "{\"sessionId\":\"s\",\"prompt\":[{\"type\":\"image\",\"data\":\"x\",\"mimeType\":\"image/png\"}]}"), &why));
    try testing.expectEqualStrings("images are not supported", why);
    try testing.expectError(error.InvalidParams, decodePrompt(a, try value(a, "{\"sessionId\":\"s\",\"prompt\":[{\"type\":\"audio\"}]}"), &why));
    try testing.expectError(error.InvalidParams, decodePrompt(a, try value(a, "{\"sessionId\":\"s\",\"prompt\":[{\"type\":\"resource\",\"resource\":{\"uri\":\"u\",\"blob\":\"AA==\"}}]}"), &why));
    try testing.expectEqualStrings("only text resources are supported", why);
    try testing.expectError(error.InvalidParams, decodePrompt(a, try value(a, "{\"sessionId\":\"s\",\"prompt\":{}}"), &why));
}

test "M3c R7, R8, R9, R12: set_mode, set_config_option, cancel and permission replies" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var why: []const u8 = "";
    try testing.expectEqualStrings("auto", (try decodeSetMode(try value(a, "{\"sessionId\":\"s\",\"modeId\":\"auto\"}"), &why)).mode_id);
    const c = try decodeSetConfig(try value(a, "{\"sessionId\":\"s\",\"configId\":\"model\",\"value\":\"fake/n\"}"), &why);
    try testing.expectEqualStrings("model", c.config_id);
    try testing.expectEqualStrings("fake/n", c.value);
    try testing.expectError(error.InvalidParams, decodeSetConfig(try value(a, "{\"sessionId\":\"s\",\"configId\":\"model\",\"value\":3}"), &why));
    try testing.expectEqualStrings("s", (try decodeCancel(try value(a, "{\"sessionId\":\"s\"}"), &why)).session_id);
    try testing.expectEqualStrings("allow", (try decodePermissionReply((try value(a, "{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"allow\"}}")).?)).selected);
    try testing.expect((try decodePermissionReply((try value(a, "{\"outcome\":{\"outcome\":\"cancelled\"}}")).?)) == .cancelled);
    for ([_][]const u8{ "{}", "[]", "{\"outcome\":\"selected\"}", "{\"outcome\":{\"outcome\":\"selected\"}}", "{\"outcome\":{\"outcome\":\"maybe\"}}" }) |bad| {
        try testing.expectError(error.InvalidParams, decodePermissionReply((try value(a, bad)).?));
    }
}

test "M3c R6, R8, R9: updates and results as ACP writes them; null fields are left out" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings(
        "{\"sessionId\":\"s\",\"update\":{\"sessionUpdate\":\"agent_message_chunk\",\"content\":{\"type\":\"text\",\"text\":\"hi\"}}}",
        try update(a, "s", chunk(.agent_message_chunk, "hi")),
    );
    try testing.expectEqualStrings(
        "{\"sessionId\":\"s\",\"update\":{\"sessionUpdate\":\"tool_call\",\"toolCallId\":\"1-c\",\"title\":\"read a.txt\",\"kind\":\"read\",\"status\":\"pending\",\"locations\":[{\"path\":\"/p/a.txt\"}]}}",
        try update(a, "s", ToolCall{ .toolCallId = "1-c", .title = "read a.txt", .kind = .read, .locations = &.{.{ .path = "/p/a.txt" }} }),
    );
    try testing.expectEqualStrings(
        "{\"sessionId\":\"s\",\"update\":{\"sessionUpdate\":\"tool_call_update\",\"toolCallId\":\"1-c\",\"status\":\"completed\",\"content\":[{\"type\":\"content\",\"content\":{\"type\":\"text\",\"text\":\"ok\"}},{\"type\":\"diff\",\"path\":\"/p/a.txt\",\"newText\":\"y\"}]}}",
        try update(a, "s", ToolUpdate{ .toolCallId = "1-c", .status = .completed, .content = &.{ Content.text("ok"), Content.diff("/p/a.txt", null, "y") } }),
    );
    try testing.expectEqualStrings(
        "{\"sessionId\":\"s\",\"update\":{\"sessionUpdate\":\"plan\",\"entries\":[{\"content\":\"t\",\"priority\":\"medium\",\"status\":\"completed\"}]}}",
        try update(a, "s", Plan{ .entries = &.{.{ .content = "t", .status = .completed }} }),
    );
    try testing.expectEqualStrings("{\"stopReason\":\"max_turn_requests\"}", try stopResult(a, .max_turn_requests));
    const c: Choices = .{ .mode = "ask", .model = "fake/m", .models = &.{ "fake/m", "fake/n" } };
    const new = try std.json.parseFromSliceLeaky(std.json.Value, a, try newResult(a, "sid", c), .{});
    try testing.expectEqualStrings("sid", new.object.get("sessionId").?.string);
    const modes_v = new.object.get("modes").?.object;
    try testing.expectEqualStrings("ask", modes_v.get("currentModeId").?.string);
    try testing.expectEqual(@as(usize, 4), modes_v.get("availableModes").?.array.items.len);
    const opts = new.object.get("configOptions").?.array.items;
    try testing.expectEqualStrings("mode", opts[0].object.get("id").?.string);
    try testing.expectEqualStrings("mode", opts[0].object.get("category").?.string);
    try testing.expectEqualStrings("select", opts[0].object.get("type").?.string);
    try testing.expectEqualStrings("model", opts[1].object.get("id").?.string);
    try testing.expectEqualStrings("fake/m", opts[1].object.get("currentValue").?.string);
    try testing.expectEqual(@as(usize, 2), opts[1].object.get("options").?.array.items.len);
    const load = try std.json.parseFromSliceLeaky(std.json.Value, a, try loadResult(a, c), .{});
    try testing.expect(load.object.get("sessionId") == null);
    try testing.expect(load.object.get("modes") != null);
    const ask = try permissionParams(a, "s", .{ .toolCallId = "1-c", .title = "write a.txt", .kind = .edit }, &.{.{ .optionId = "allow", .name = "Allow", .kind = .allow_once }});
    try testing.expectEqualStrings("{\"sessionId\":\"s\",\"toolCall\":{\"toolCallId\":\"1-c\",\"title\":\"write a.txt\",\"kind\":\"edit\",\"status\":\"pending\"},\"options\":[{\"optionId\":\"allow\",\"name\":\"Allow\",\"kind\":\"allow_once\"}]}", ask);
}

test "M3c R16: drive takes any line without a crash" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "",
        "not json",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"s\",\"prompt\":[{\"type\":\"text\",\"text\":\"/compact x\"}]}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"x\"}}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":7}",
    }) |line| try drive(a, line);
}

test "fuzz: jsonrpc_acp" {
    try testing.fuzz({}, struct {
        fn one(_: void, smith: *testing.Smith) !void {
            var buf: [4096]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            try drive(arena.allocator(), bytes);
        }
    }.one, .{ .corpus = &(@import("fuzz_seed").slices(.{
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"session/prompt\",\"params\":{\"sessionId\":\"s\",\"prompt\":[{\"type\":\"text\",\"text\":\"hi\"},{\"type\":\"resource\",\"resource\":{\"uri\":\"file:///a\",\"text\":\"``x``\"}},{\"type\":\"resource_link\",\"uri\":\"file:///b\",\"name\":\"b\"}]}}",
        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"outcome\":{\"outcome\":\"selected\",\"optionId\":\"allow\"}}}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"session/cancel\",\"params\":{\"sessionId\":\"s\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":\"n\",\"method\":\"session/new\",\"params\":{\"cwd\":\"/p\",\"mcpServers\":[]}}",
    }) ++ @import("fuzz_corpus").jsonrpc_acp.*) });
}
