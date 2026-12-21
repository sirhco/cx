//! ML R1: the model list that the terminal's `/model` and the editor's model picker show
//! (moved from `src/acp/sessions.zig`, M3c R9).
const std = @import("std");
const gateway = @import("../gateway/gateway.zig");
const Runtime = @import("runtime.zig").Runtime;

/// The built-in models of providers with a credential, in table order, then every
/// `provider.<id>.models` entry of the config as `<id>/<model>`; each once. A credential check
/// may read the Keychain (a `security` process on macOS), so each provider is checked once per
/// call: callers call this once and reuse the list, and never on the UI loop. Reads only the
/// runtime's config and gateway. In `a`, which should be an arena: nothing is freed one by one.
pub fn catalog(a: std.mem.Allocator, rt: *Runtime) error{ OutOfMemory, Canceled }![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var checked: std.StringHashMapUnmanaged(bool) = .empty;
    for (gateway.models.table) |m| {
        const ref = try std.fmt.allocPrint(a, "{s}/{s}", .{ m.provider, m.id });
        const got = try checked.getOrPut(a, m.provider);
        if (!got.found_existing) got.value_ptr.* = try gateway.secrets.hasCredential(&rt.gw, ref);
        if (got.value_ptr.*) try appendNew(a, &out, ref);
    }
    var it = rt.cfg.provider.map.iterator();
    while (it.next()) |e| for (e.value_ptr.models orelse &.{}) |m| {
        try appendNew(a, &out, try std.fmt.allocPrint(a, "{s}/{s}", .{ e.key_ptr.*, m }));
    };
    return out.items;
}

/// `current`, then `cat` (from `catalog`) without it. In `a`.
pub fn withCurrent(a: std.mem.Allocator, current: []const u8, cat: []const []const u8) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(a, current);
    for (cat) |m| try appendNew(a, &out, m);
    return out.items;
}

fn appendNew(a: std.mem.Allocator, out: *std.ArrayList([]const u8), ref: []const u8) error{OutOfMemory}!void {
    for (out.items) |m| if (std.mem.eql(u8, m, ref)) return;
    try out.append(a, ref);
}

const T = std.testing;

test "ML R1: the built-in models of providers with a credential, in table order, then the config's models, each once" {
    const gpa = T.allocator;
    const io = T.io;
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/.git");
    try tmp.dir.createDirPath(io, "home");
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("HOME", base);
    try env.put("CX_HOME", try std.fs.path.join(a, &.{ base, "home" }));
    try env.put("CX_NO_KEYCHAIN", "1");
    try env.put("ANTHROPIC_API_KEY", "sk-ant-test-secret-1234567890");
    // `anthropic/claude-haiku-5-5` is a built-in too: it is listed once, at its table place.
    try env.put("CX_CONFIG_CONTENT", "{\"model\":\"fake/m\",\"provider\":{\"fake\":{\"models\":[\"m\",\"n\"]},\"anthropic\":{\"models\":[\"claude-haiku-5-5\"]}}}");
    var warn: std.Io.Writer.Discarding = .init(&.{});
    const rt = try Runtime.initWith(gpa, io, &env, try std.fs.path.join(a, &.{ base, "repo" }), &warn.writer);
    defer rt.deinit();
    const list = try catalog(a, rt);
    // Only anthropic has a credential: no openai/, google/, google-cloud/, chatgpt/ or copilot/ row.
    var want: std.ArrayList([]const u8) = .empty;
    for (gateway.models.table) |m| if (std.mem.eql(u8, m.provider, "anthropic")) {
        try want.append(a, try std.fmt.allocPrint(a, "anthropic/{s}", .{m.id}));
    };
    try T.expect(want.items.len >= 3);
    try want.appendSlice(a, &.{ "fake/m", "fake/n" });
    try T.expectEqual(want.items.len, list.len);
    for (want.items, list) |w, got| try T.expectEqualStrings(w, got);
}

test "ML R1: withCurrent puts the current model first and lists each model once" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cat = [_][]const u8{ "a/x", "a/y" };
    for ([_][]const u8{ "a/y", "b/z" }, [_][]const []const u8{ &.{ "a/y", "a/x" }, &.{ "b/z", "a/x", "a/y" } }) |current, want| {
        const got = try withCurrent(a, current, &cat);
        try T.expectEqual(want.len, got.len);
        for (want, got) |w, g| try T.expectEqualStrings(w, g);
    }
}
