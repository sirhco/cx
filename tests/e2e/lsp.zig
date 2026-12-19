//! End-to-end tests of language-server diagnostics (M4a R6, R9, R10, R20, R21): the built `cx`
//! against the fake provider, with the fake language server copied as `zls` into a folder that is
//! first on `PATH`, and `build.zig` in the project root.
const std = @import("std");
const H = @import("harness.zig");
const fake_lsp_path = @import("mcp_test_options").fake_lsp_path;

const io = std.testing.io;
const expect = std.testing.expect;

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

/// Two writes: `bad.zig` with the error, then `worse.zig` with it too.
const two_writes =
    "{\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"bad.zig\",\"content\":\"bad\"}}]}\n" ++
    "{\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"worse.zig\",\"content\":\"bad\"}}]}\n" ++
    "{\"text\":\"ok\"}\n";

/// Copies the fake to `<base>/<folder>/zls` (`folder` relative to the temp folder, such as
/// `bin` or `repo/bin`), sets `PATH` to that folder, `/usr/bin` and `/bin`, writes `build.zig`
/// in the project and the fake's script, and returns the fake's log path.
fn withZls(p: *H.Project, folder: []const u8) ![]const u8 {
    const a = p.arena.allocator();
    try std.Io.Dir.copyFile(std.Io.Dir.cwd(), fake_lsp_path, p.tmp.dir, try std.fs.path.join(a, &.{ folder, "zls" }), io, .{ .make_path = true });
    try p.env.put("PATH", try std.fmt.allocPrint(a, "{s}/{s}:/usr/bin:/bin", .{ p.base, folder }));
    try p.writeFile("build.zig", "");
    const log = try std.fs.path.join(a, &.{ p.base, "zls.log" });
    try p.tmp.dir.writeFile(io, .{ .sub_path = "zls.json", .data = try std.fmt.allocPrint(a, "{{\"log\":{f},\"rules\":[{{\"contains\":\"bad\",\"message\":\"no good\"}}]}}", .{std.json.fmt(log, .{})}) });
    try p.env.put("CX_FAKE_LSP_SCRIPT", try std.fs.path.join(a, &.{ p.base, "zls.json" }));
    return log;
}

/// The fake's log, or "" when it never started.
fn zlsLog(p: *H.Project, log: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, log, p.arena.allocator(), .limited(16 << 20)) catch |e| switch (e) {
        error.FileNotFound => "",
        else => e,
    };
}

test "M4a R9, R20, R21: with --trust-project an edit gets zls's errors, and zls ends with cx" {
    const p = try H.Project.init(two_writes);
    defer p.deinit();
    const log = try withZls(p, "bin");
    const r = try p.run(&.{ "ask", "--trust-project", "--yes", "w" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    const sent = try p.fakeLog();
    try expect(contains(sent, "wrote 3 bytes to bad.zig\\n\\nLSP errors detected in this file, please fix:\\n<diagnostics file=\\\"bad.zig\\\">\\nERROR [1:1] no good"));
    try expect(contains(sent, "<diagnostics file=\\\"worse.zig\\\">"));
    try expect(!contains(r.stderr, "skipped"));
    const text = try zlsLog(p, log);
    const first = text[0..std.mem.indexOfScalar(u8, text, '\n').?];
    const start = try std.json.parseFromSliceLeaky(std.json.Value, p.arena.allocator(), first, .{});
    try std.testing.expectEqualStrings("cx", start.object.get("ai_agent").?.string);
    try std.testing.expectEqualStrings(p.repo, start.object.get("cwd").?.string);
    // One server for both files.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "\"event\":\"start\""));
    try expect(contains(text, "\"method\":\"shutdown\""));
    try expect(H.groupGoneWithin(@intCast(start.object.get("pid").?.integer), 1000));
}

test "M4a R9, R10: untrusted, zls is skipped, never starts, and the warning comes once" {
    const p = try H.Project.init(two_writes);
    defer p.deinit();
    const log = try withZls(p, "bin");
    const r = try p.run(&.{ "ask", "--yes", "w" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try expect(contains(r.stderr, "cx: warning: 1 language server skipped: this project is not trusted; answer the question in cx, or pass --trust-project"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, r.stderr, "language server zls not started: this project is not trusted; answer the trust question in cx (/hooks), or pass --trust-project to cx ask"));
    const sent = try p.fakeLog();
    try expect(contains(sent, "\"text\":\"wrote 3 bytes to bad.zig\""));
    try expect(!contains(sent, "<diagnostics"));
    try std.testing.expectEqualStrings("", try zlsLog(p, log));
}

test "M4a R6: a zls inside the project is not used, and nothing is skipped" {
    const p = try H.Project.init(two_writes);
    defer p.deinit();
    const log = try withZls(p, "repo/bin");
    const r = try p.run(&.{ "ask", "--yes", "w" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try expect(!contains(r.stderr, "language server"));
    try expect(!contains(try p.fakeLog(), "<diagnostics"));
    try std.testing.expectEqualStrings("", try zlsLog(p, log));
}

test "M4a R30: the docs name the servers, detection, trust, the config key, the result and the limits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const title = "Trust this project's hooks, MCP servers and language servers?";
    const Doc = struct { path: []const u8, words: []const []const u8 };
    const docs = [_]Doc{
        .{ .path = "docs/lsp.md", .words = &.{
            "rust-analyzer",      "gopls",             "typescript-language-server --stdio",            "pyright-langserver --stdio",
            "zls",                "clangd",            "services/api/go.mod",                           "`\"lsp\": false`",
            "`disabled`",         "`command`",         "`extensions`",                                  "a project can only turn a language server off",
            title,                "--trust-project",   "LSP errors detected in this file, please fix:", "LSP errors detected in other files:",
            "<diagnostics file=", "3 s",               "4 servers",                                     "256",
            "could not start",    "until cx restarts", "`AI_AGENT=cx`",                                 "/dev/null",
        } },
        .{ .path = "docs/hooks.md", .words = &.{ title, "lsp.md" } },
        .{ .path = "docs/mcp.md", .words = &.{ title, "lsp.md" } },
        .{ .path = "docs/ui.md", .words = &.{ title, "language servers" } },
        .{ .path = "README.md", .words = &.{"docs/lsp.md"} },
        .{ .path = "docs/orchestration/specs/2026-12-11-cx-architecture-design.md", .words = &.{
            "2026-12-19-cx-m4a-lsp-design.md",
            "| `lsp/` | LSP clients per (server, root), full-text sync, diagnostics wait | `Manager.afterWrite` | shared, config |",
            "`lsp_frames`",
            "`lsp_config`",
        } },
    };
    for (docs) |d| {
        const text = try std.Io.Dir.cwd().readFileAlloc(io, d.path, a, .limited(1 << 20));
        for (d.words) |w| {
            errdefer std.debug.print("{s} lacks {s}\n", .{ d.path, w });
            try expect(contains(text, w));
        }
    }
}
