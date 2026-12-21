//! ML R1: the model list that the terminal's `/model` and the editor's model picker show
//! (moved from `src/acp/sessions.zig`, M3c R9).
const std = @import("std");
const gateway = @import("../gateway/gateway.zig");
const Runtime = @import("runtime.zig").Runtime;
const config = @import("../config/config.zig");

/// ML R1, R10: `builtCatalog`, with Copilot's own list in place of the built-in `copilot/` rows
/// once `rt.copilotList()` is ready (`withCopilot`). In `a`.
pub fn catalog(a: std.mem.Allocator, rt: *Runtime) error{ OutOfMemory, Canceled }![]const []const u8 {
    const cat = try builtCatalog(a, rt);
    return switch (rt.copilotList()) {
        .ready => |fetched| try withCopilot(a, cat, fetched, try configRefs(a, &rt.cfg)),
        .none, .pending, .failed => cat,
    };
}

/// ML R1: the built-in models of providers with a credential, in table order, then
/// `configRefs`, each once. In `a`.
fn builtCatalog(a: std.mem.Allocator, rt: *Runtime) error{ OutOfMemory, Canceled }![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var checked: std.StringHashMapUnmanaged(bool) = .empty;
    for (gateway.models.table) |m| {
        const ref = try std.fmt.allocPrint(a, "{s}/{s}", .{ m.provider, m.id });
        const got = try checked.getOrPut(a, m.provider);
        if (!got.found_existing) got.value_ptr.* = try gateway.secrets.hasCredential(&rt.gw, ref);
        if (got.value_ptr.*) try appendNew(a, &out, ref);
    }
    for (try configRefs(a, &rt.cfg)) |ref| try appendNew(a, &out, ref);
    return out.items;
}

/// ML R1, R10: `<id>/<model>` for each model a `provider.<id>.models` entry of `cfg` lists, in
/// config order, each once. Reads only `cfg`: no I/O, no credential check. In `a`.
pub fn configRefs(a: std.mem.Allocator, cfg: *const config.Config) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = cfg.provider.map.iterator();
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

/// ML R10: rebuilt from three parts, each ref once: the built-in rows of `cat` (from
/// `builtCatalog` or `App.catalog`) other than `copilot/` ones, in order; `copilot/<id>` for each
/// `fetched` entry, in Copilot's order, where the first built-in `copilot/` row was (after the
/// last built-in row when there is none); then `cfg_refs` (`configRefs`). So a config ref stays
/// even when it names a built-in Copilot model Copilot did not list; one equal to a fetched ref
/// stays at the fetched place, and one equal to a kept built-in row at that row. In `a`.
pub fn withCopilot(a: std.mem.Allocator, cat: []const []const u8, fetched: []const gateway.copilot_models.Entry, cfg_refs: []const []const u8) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var placed = false;
    for (cat) |ref| {
        const m = builtinRow(ref) orelse continue;
        if (std.mem.eql(u8, m.provider, "copilot")) {
            if (!placed) try appendFetched(a, &out, fetched);
            placed = true;
            continue;
        }
        try appendNew(a, &out, ref);
    }
    if (!placed) try appendFetched(a, &out, fetched);
    for (cfg_refs) |ref| try appendNew(a, &out, ref);
    return out.items;
}

/// The row of the built-in table that `ref` names.
fn builtinRow(ref: []const u8) ?gateway.models.Model {
    const r = gateway.models.splitRef(ref) catch return null;
    for (gateway.models.table) |m| {
        if (std.mem.eql(u8, m.provider, r.provider) and std.mem.eql(u8, m.id, r.model)) return m;
    }
    return null;
}

fn appendFetched(a: std.mem.Allocator, out: *std.ArrayList([]const u8), fetched: []const gateway.copilot_models.Entry) error{OutOfMemory}!void {
    for (fetched) |e| try appendNew(a, out, try std.fmt.allocPrint(a, "copilot/{s}", .{e.id}));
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

test "ML R10: withCopilot puts Copilot's rows where its first built-in row was, drops the other built-in ones, keeps config refs" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fetched = [_]gateway.copilot_models.Entry{
        .{ .id = "o9-copilot-only", .context_window = null },
        .{ .id = "gpt-4.1", .context_window = 64_000 },
    };
    const Case = struct { cat: []const []const u8, cfg: []const []const u8, want: []const []const u8 };
    for ([_]Case{
        // Built-ins of another provider, Copilot's built-ins, then config refs: one equal to a
        // fetched id (it stays at the fetched place), one Copilot does not list.
        .{
            .cat = &.{ "anthropic/claude-opus-5-5", "copilot/claude-sonnet-5", "copilot/gpt-4.1", "copilot/gpt-5-mini", "fake/m", "copilot/o9-copilot-only", "copilot/mine" },
            .cfg = &.{ "fake/m", "copilot/o9-copilot-only", "copilot/mine" },
            .want = &.{ "anthropic/claude-opus-5-5", "copilot/o9-copilot-only", "copilot/gpt-4.1", "fake/m", "copilot/mine" },
        },
        // R10 "config entries still follow": a config ref that is a built-in Copilot id Copilot
        // did not list stays, after the fetched rows (`builtCatalog` had it at its built-in place).
        .{
            .cat = &.{ "anthropic/claude-opus-5-5", "copilot/claude-sonnet-5", "copilot/gpt-4.1", "copilot/gpt-5-mini", "fake/m" },
            .cfg = &.{ "fake/m", "copilot/gpt-5-mini" },
            .want = &.{ "anthropic/claude-opus-5-5", "copilot/o9-copilot-only", "copilot/gpt-4.1", "fake/m", "copilot/gpt-5-mini" },
        },
        // No built-in Copilot row: after the last built-in row.
        .{ .cat = &.{ "anthropic/claude-opus-5-5", "fake/m" }, .cfg = &.{"fake/m"}, .want = &.{ "anthropic/claude-opus-5-5", "copilot/o9-copilot-only", "copilot/gpt-4.1", "fake/m" } },
        // No built-in row at all: first.
        .{ .cat = &.{"fake/m"}, .cfg = &.{"fake/m"}, .want = &.{ "copilot/o9-copilot-only", "copilot/gpt-4.1", "fake/m" } },
        .{ .cat = &.{}, .cfg = &.{}, .want = &.{ "copilot/o9-copilot-only", "copilot/gpt-4.1" } },
    }) |c| {
        const got = try withCopilot(a, c.cat, &fetched, c.cfg);
        try T.expectEqual(c.want.len, got.len);
        for (c.want, got) |w, g| try T.expectEqualStrings(w, g);
    }
}
