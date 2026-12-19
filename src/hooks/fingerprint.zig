//! The project's hook, MCP server and language server fingerprint (M2c R5, M3a R6, M4a R7): what
//! a trust answer is stored for.
const std = @import("std");
const config = @import("../config/config.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;

/// Comes first, so that no answer stored by M2c (hooks only) matches (M3a R6).
pub const version_tag = "cx trust 2: hooks and MCP servers";

/// Lowercase hex SHA-256 of the canonical form: the version tag; the number of hooks, then for
/// each in order its event, matcher and command, each with its length before it, and its
/// timeout; the number of enabled servers, then for each in order its name, type, command items,
/// env entries in order, cwd as written and url. What file an entry came from, how that file was
/// written, a server's `timeout_ms` and disabled servers do not count. Then, only when there is at
/// least one (M4a R7), the number of listed language servers' lines and each line in order: so a
/// project without one keeps the answer that M3a stored, under the same version tag.
pub fn fingerprint(list: []const config.Hook, servers: []const config.McpServer, lsp_lines: []const []const u8) [64]u8 {
    var h = Sha256.init(.{});
    str(&h, version_tag);
    int(&h, list.len);
    for (list) |x| {
        str(&h, @tagName(x.event));
        str(&h, x.matcher);
        str(&h, x.command);
        int(&h, x.timeout_s);
    }
    int(&h, config.mcp_rules.enabledCount(servers));
    for (servers) |s| if (s.enabled) {
        str(&h, s.name);
        str(&h, @tagName(s.kind));
        switch (s.kind) {
            .local => |l| {
                int(&h, l.command.len);
                for (l.command) |c| str(&h, c);
                int(&h, l.env.len);
                for (l.env) |e| {
                    str(&h, e.name);
                    str(&h, e.value);
                }
                int(&h, @intFromBool(l.cwd != null));
                str(&h, l.cwd orelse "");
            },
            .remote => |r| str(&h, r.url),
        }
    };
    if (lsp_lines.len > 0) {
        int(&h, lsp_lines.len);
        for (lsp_lines) |l| str(&h, l);
    }
    var digest: [Sha256.digest_length]u8 = undefined;
    h.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn int(h: *Sha256, n: u64) void {
    var b: [8]u8 = undefined;
    std.mem.writeInt(u64, &b, n, .little);
    h.update(&b);
}

fn str(h: *Sha256, s: []const u8) void {
    int(h, s.len);
    h.update(s);
}

/// The project's hooks of a repository with `files` (path, content) and no user config.
fn printOf(files: []const [2][]const u8) ![64]u8 {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/.git");
    try tmp.dir.createDirPath(io, "repo/.cx");
    try tmp.dir.createDirPath(io, "home");
    for (files) |f| try tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("CX_HOME", try std.fs.path.join(a, &.{ base, "home" }));
    var l = try config.load(std.testing.allocator, io, &env, try std.fs.path.join(a, &.{ base, "repo" }));
    defer l.deinit();
    // Only skipped servers may be warned about (M3a R6 counts none of them).
    for (l.warnings) |w| try std.testing.expect(std.mem.indexOf(u8, w, "is skipped") != null);
    return fingerprint(l.project_hooks, l.project_mcp, &.{});
}

test "R5: layout, comments, key order and the file split keep the fingerprint; any change of a hook changes it" {
    const one = "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"Bash\",\"hooks\":[{\"type\":\"command\",\"command\":\"./check.sh\",\"timeout\":30}]}],\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"say done\"}]}]}}";
    const base = try printOf(&.{.{ "repo/cx.jsonc", one }});
    for ([_][]const [2][]const u8{
        &.{.{ "repo/cx.jsonc", "// hooks\n{\n  \"hooks\": {\n    \"PreToolUse\": [ { \"hooks\": [ { \"timeout\": 30, \"command\": \"./check.sh\", \"type\": \"command\" } ], \"matcher\": \"Bash\" } ],\n    /* end */ \"Stop\": [{\"hooks\":[{\"type\":\"command\",\"command\":\"say done\"}]}]\n  }\n}\n" }},
        &.{
            .{ "repo/cx.jsonc", "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"Bash\",\"hooks\":[{\"type\":\"command\",\"command\":\"./check.sh\",\"timeout\":30}]}]}}" },
            .{ "repo/.cx/config.jsonc", "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"say done\"}]}]}}" },
        },
    }) |files| try std.testing.expectEqualStrings(&base, &try printOf(files));
    for ([_][]const u8{
        "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"Bash\",\"hooks\":[{\"type\":\"command\",\"command\":\"./check2.sh\",\"timeout\":30}]}],\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"say done\"}]}]}}",
        "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"Bash\",\"hooks\":[{\"type\":\"command\",\"command\":\"./check.sh\",\"timeout\":31}]}],\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"say done\"}]}]}}",
        "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"Edit\",\"hooks\":[{\"type\":\"command\",\"command\":\"./check.sh\",\"timeout\":30}]}],\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"say done\"}]}]}}",
        "{\"hooks\":{\"PostToolUse\":[{\"matcher\":\"Bash\",\"hooks\":[{\"type\":\"command\",\"command\":\"./check.sh\",\"timeout\":30}]}],\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"say done\"}]}]}}",
        // The order.
        "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"say done\"}]}],\"PreToolUse\":[{\"matcher\":\"Bash\",\"hooks\":[{\"type\":\"command\",\"command\":\"./check.sh\",\"timeout\":30}]}]}}",
    }) |other| {
        errdefer std.debug.print("{s}\n", .{other});
        try std.testing.expect(!std.mem.eql(u8, &base, &try printOf(&.{.{ "repo/cx.jsonc", other }})));
    }
    // No hooks have a fingerprint too, and it is not that of any list.
    try std.testing.expect(!std.mem.eql(u8, &base, &fingerprint(&.{}, &.{}, &.{})));
    for (base) |c| try std.testing.expect(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'));
}

test "M3a R6: servers count by name, type, command, env, cwd and url; not by timeout, disabled or skipped ones; M2c prints are stale" {
    const one = "{\"mcp\":{\"a\":{\"type\":\"local\",\"command\":[\"srv\",\"--x\"],\"env\":{\"K\":\"v\",\"L\":\"w\"},\"cwd\":\".\",\"timeout_ms\":5000},\"b\":{\"type\":\"remote\",\"url\":\"https://h/m\"}}}";
    const base = try printOf(&.{.{ "repo/cx.jsonc", one }});
    for ([_][]const [2][]const u8{
        &.{.{ "repo/cx.jsonc", "// servers\n{ \"mcp\": { \"a\": { \"cwd\": \".\", \"timeout_ms\": 9000, \"env\": { \"K\": \"v\", \"L\": \"w\" }, \"command\": [\"srv\", \"--x\"], \"type\": \"local\" },\n \"b\": { \"url\": \"https://h/m\", \"type\": \"remote\", \"timeout_ms\": 1 } } }" }},
        &.{.{ "repo/cx.jsonc", "{\"mcp\":{\"a\":{\"type\":\"local\",\"command\":[\"srv\",\"--x\"],\"env\":{\"K\":\"v\",\"L\":\"w\"},\"cwd\":\".\"},\"b\":{\"type\":\"remote\",\"url\":\"https://h/m\"},\"c\":{\"type\":\"local\",\"command\":[\"off\"],\"enabled\":false},\"d\":{\"type\":\"local\",\"command\":[\"x\"],\"cwd\":\"/\"}}}" }},
    }) |files| try std.testing.expectEqualStrings(&base, &try printOf(files));
    for ([_][]const u8{
        "{\"mcp\":{\"a\":{\"type\":\"local\",\"command\":[\"srv\",\"--y\"],\"env\":{\"K\":\"v\",\"L\":\"w\"},\"cwd\":\".\"},\"b\":{\"type\":\"remote\",\"url\":\"https://h/m\"}}}",
        "{\"mcp\":{\"a\":{\"type\":\"local\",\"command\":[\"srv\",\"--x\"],\"env\":{\"K\":\"v2\",\"L\":\"w\"},\"cwd\":\".\"},\"b\":{\"type\":\"remote\",\"url\":\"https://h/m\"}}}",
        "{\"mcp\":{\"a\":{\"type\":\"local\",\"command\":[\"srv\",\"--x\"],\"env\":{\"L\":\"w\",\"K\":\"v\"},\"cwd\":\".\"},\"b\":{\"type\":\"remote\",\"url\":\"https://h/m\"}}}",
        "{\"mcp\":{\"a\":{\"type\":\"local\",\"command\":[\"srv\",\"--x\"],\"env\":{\"K\":\"v\",\"L\":\"w\"},\"cwd\":\"./\"},\"b\":{\"type\":\"remote\",\"url\":\"https://h/m\"}}}",
        "{\"mcp\":{\"a\":{\"type\":\"local\",\"command\":[\"srv\",\"--x\"],\"env\":{\"K\":\"v\",\"L\":\"w\"},\"cwd\":\".\"},\"b\":{\"type\":\"remote\",\"url\":\"https://h/n\"}}}",
        "{\"mcp\":{\"b\":{\"type\":\"remote\",\"url\":\"https://h/m\"},\"a\":{\"type\":\"local\",\"command\":[\"srv\",\"--x\"],\"env\":{\"K\":\"v\",\"L\":\"w\"},\"cwd\":\".\"}}}",
        "{\"mcp\":{\"a\":{\"type\":\"local\",\"command\":[\"srv\",\"--x\"],\"env\":{\"K\":\"v\",\"L\":\"w\"},\"cwd\":\".\"},\"b\":{\"type\":\"remote\",\"url\":\"https://h/m\"},\"c\":{\"type\":\"local\",\"command\":[\"off\"]}}}",
    }) |other| {
        errdefer std.debug.print("{s}\n", .{other});
        try std.testing.expect(!std.mem.eql(u8, &base, &try printOf(&.{.{ "repo/cx.jsonc", other }})));
    }
    // What M2c stored for the same hooks (none here) no longer matches.
    var old = Sha256.init(.{});
    int(&old, 0);
    var digest: [Sha256.digest_length]u8 = undefined;
    old.final(&digest);
    try std.testing.expect(!std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), &fingerprint(&.{}, &.{}, &.{})));
}

test "M4a R7: without language servers the print is M3a's, byte for byte; each line counts, in order" {
    // M3a's canonical form for no hooks and no servers.
    var old = Sha256.init(.{});
    str(&old, version_tag);
    int(&old, 0);
    int(&old, 0);
    var digest: [Sha256.digest_length]u8 = undefined;
    old.final(&digest);
    try std.testing.expectEqualStrings(&std.fmt.bytesToHex(digest, .lower), &fingerprint(&.{}, &.{}, &.{}));
    const one = [_][]const u8{"LSP zls: /usr/bin/zls"};
    const base = fingerprint(&.{}, &.{}, &one);
    try std.testing.expect(!std.mem.eql(u8, &base, &fingerprint(&.{}, &.{}, &.{})));
    for ([_][]const []const u8{
        &.{"LSP zls: /opt/bin/zls"},
        &.{"LSP zls: /usr/bin/zls --x"},
        &.{ "LSP zls: /usr/bin/zls", "LSP gopls: /usr/bin/gopls" },
        &.{ "LSP gopls: /usr/bin/gopls", "LSP zls: /usr/bin/zls" },
    }) |lines| try std.testing.expect(!std.mem.eql(u8, &base, &fingerprint(&.{}, &.{}, lines)));
    const two_a = fingerprint(&.{}, &.{}, &.{ "LSP a: /x", "LSP b: /y" });
    const two_b = fingerprint(&.{}, &.{}, &.{ "LSP b: /y", "LSP a: /x" });
    try std.testing.expect(!std.mem.eql(u8, &two_a, &two_b));
    // Length prefixes: moving text between lines changes the print.
    try std.testing.expect(!std.mem.eql(u8, &fingerprint(&.{}, &.{}, &.{ "ab", "c" }), &fingerprint(&.{}, &.{}, &.{ "a", "bc" })));
}
