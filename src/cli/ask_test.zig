//! `cx ask` end to end inside the test process: a temp project and CX_HOME, the fake
//! provider (`CX_FAKE_SCRIPT`), no Keychain, no network.
const std = @import("std");
const ask = @import("ask_cmd.zig");
const session = @import("../session/session.zig");
const runtime = @import("../runtime/runtime.zig");
const shared = @import("../shared/shared.zig");
const hooks = @import("../hooks/hooks.zig");

const Harness = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    base: []const u8,
    repo: []const u8,
    home: []const u8,
    env: std.process.Environ.Map,

    fn init(script: []const u8) !*Harness {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        const h = try gpa.create(Harness);
        errdefer gpa.destroy(h);
        h.* = .{ .gpa = gpa, .io = io, .tmp = std.testing.tmpDir(.{}), .arena = .init(gpa), .base = "", .repo = "", .home = "", .env = .init(gpa) };
        errdefer h.deinitFields();
        const a = h.arena.allocator();
        try h.tmp.dir.createDirPath(io, "repo/.git");
        try h.tmp.dir.createDirPath(io, "home");
        h.base = try h.tmp.dir.realPathFileAlloc(io, ".", a);
        h.repo = try std.fs.path.join(a, &.{ h.base, "repo" });
        h.home = try std.fs.path.join(a, &.{ h.base, "home" });
        try h.env.put("CX_HOME", h.home);
        try h.env.put("CX_NO_KEYCHAIN", "1");
        try h.env.put("CX_FAKE_SCRIPT", try std.fs.path.join(a, &.{ h.base, "script.jsonl" }));
        try h.setScript(script);
        return h;
    }

    fn deinitFields(h: *Harness) void {
        h.env.deinit();
        h.arena.deinit();
        h.tmp.cleanup();
    }

    fn deinit(h: *Harness) void {
        h.deinitFields();
        h.gpa.destroy(h);
    }

    fn setScript(h: *Harness, script: []const u8) !void {
        try h.tmp.dir.writeFile(h.io, .{ .sub_path = "script.jsonl", .data = script });
    }

    const Out = struct { code: u8, out: []const u8, err: []const u8 };

    fn ask_(h: *Harness, args: []const []const u8, stdin_text: ?[]const u8) !Out {
        var out: std.Io.Writer.Allocating = .init(h.gpa);
        defer out.deinit();
        var err: std.Io.Writer.Allocating = .init(h.gpa);
        defer err.deinit();
        const parsed = try ask.parseAskArgs(args);
        // Every run goes through the servers' end before `rt.deinit`; none leaks here.
        var leaked = false;
        defer std.testing.expect(!leaked) catch @panic("an MCP transport leaked");
        const code = try ask.execute(.{
            .gpa = h.gpa,
            .io = h.io,
            .env = &h.env,
            .cwd = h.repo,
            .stdin_text = stdin_text,
            .handle_sigint = false,
            .mcp_leaked = &leaked,
        }, parsed, &out.writer, &err.writer);
        const a = h.arena.allocator();
        return .{ .code = code, .out = try a.dupe(u8, out.written()), .err = try a.dupe(u8, err.written()) };
    }

    /// The id from plain mode's final `session: <id>` line.
    fn sessionId(o: Out) []const u8 {
        const tag = "session: ";
        const at = std.mem.lastIndexOf(u8, o.err, tag).?;
        return std.mem.trimEnd(u8, o.err[at + tag.len ..], "\n");
    }

    fn sessionLog(h: *Harness, id: []const u8) ![]const u8 {
        var store = session.Store.init(h.gpa, h.io, h.home);
        const s = try store.open(h.repo, id);
        defer s.close();
        const bytes = try s.logBytes(h.gpa);
        defer h.gpa.free(bytes);
        return h.arena.allocator().dupe(u8, bytes);
    }

    fn meta(h: *Harness, id: []const u8) !session.Meta {
        const a = h.arena.allocator();
        const hash = shared.paths.projectHash(h.repo);
        const p = try std.fs.path.join(a, &.{ h.home, "sessions", &hash, id, "meta.json" });
        const text = try std.Io.Dir.cwd().readFileAlloc(h.io, p, a, .limited(1 << 16));
        return std.json.parseFromSliceLeaky(session.Meta, a, text, .{ .ignore_unknown_fields = true });
    }

    fn exists(h: *Harness, sub_path: []const u8) bool {
        h.tmp.dir.access(h.io, sub_path, .{}) catch return false;
        return true;
    }

    /// C1 R9: the folder of session `id` of the project is there.
    fn sessionExists(h: *Harness, id: []const u8) bool {
        const hash = shared.paths.projectHash(h.repo);
        var buf: [128]u8 = undefined;
        const rel = std.fmt.bufPrint(&buf, "home/sessions/{s}/{s}", .{ &hash, id }) catch return false;
        return h.exists(rel);
    }
};

const text_script = "{\"text\":\"hello from fake\",\"finish\":\"stop\"}\n";
const write_script = "{\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"x.txt\",\"content\":\"x\"}}]}\n{\"text\":\"ok\"}\n";

test "ask plain: text to stdout, session id to stderr, exit 0, meta title and model" {
    const h = try Harness.init(text_script);
    defer h.deinit();
    const o = try h.ask_(&.{ "--model", "fake/m", "say", "hi" }, null);
    try std.testing.expectEqual(@as(u8, 0), o.code);
    try std.testing.expectEqualStrings("hello from fake\n", o.out);
    const id = Harness.sessionId(o);
    try std.testing.expectEqual(@as(usize, 20), id.len);
    const m = try h.meta(id);
    try std.testing.expectEqualStrings("say hi", m.title);
    try std.testing.expectEqualStrings("fake/m", m.model);
    try std.testing.expect(m.updated_ms >= m.created_ms);
}

test "ask --json: every line is an object with type; the last is turn_end with the session" {
    const h = try Harness.init(text_script);
    defer h.deinit();
    const o = try h.ask_(&.{ "--json", "--model", "fake/m", "hi" }, null);
    try std.testing.expectEqual(@as(u8, 0), o.code);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, o.out, "\n"), '\n');
    var last: []const u8 = "";
    var saw_text = false;
    while (lines.next()) |l| {
        const v = try std.json.parseFromSlice(std.json.Value, h.gpa, l, .{});
        defer v.deinit();
        const t = v.value.object.get("type").?.string;
        if (std.mem.eql(u8, t, "text_delta")) saw_text = true;
        last = l;
    }
    try std.testing.expect(saw_text);
    const v = try std.json.parseFromSlice(std.json.Value, h.gpa, last, .{});
    defer v.deinit();
    try std.testing.expectEqualStrings("turn_end", v.value.object.get("type").?.string);
    try std.testing.expectEqualStrings("done", v.value.object.get("status").?.string);
    try std.testing.expectEqual(@as(i64, 1), v.value.object.get("steps").?.integer);
    try std.testing.expectEqual(@as(usize, 20), v.value.object.get("session").?.string.len);
}

test "ask: a write without --yes is denied with exit 2 and nothing written; --yes runs it" {
    const h = try Harness.init(write_script);
    defer h.deinit();
    const o = try h.ask_(&.{ "--json", "--model", "fake/m", "write" }, null);
    try std.testing.expectEqual(@as(u8, 2), o.code);
    try std.testing.expect(std.mem.indexOf(u8, o.out, "\"type\":\"tool_result\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, o.out, "rerun with --yes") != null);
    try std.testing.expect(std.mem.indexOf(u8, o.out, "\"status\":\"denied_noninteractive\"") != null);
    try std.testing.expect(!h.exists("repo/x.txt"));

    const p = try h.ask_(&.{ "--model", "fake/m", "--yes", "write" }, null);
    try std.testing.expectEqual(@as(u8, 0), p.code);
    try std.testing.expect(std.mem.indexOf(u8, p.err, "• write {") != null);
    try std.testing.expect(h.exists("repo/x.txt"));
}

test "ask: usage, missing model, -c without a session, bad config, unknown provider" {
    const h = try Harness.init(text_script);
    defer h.deinit();
    const u = try h.ask_(&.{"--json"}, " \n");
    try std.testing.expectEqual(@as(u8, 1), u.code);
    try std.testing.expectEqualStrings(ask.usage_text ++ "\n", u.err);

    const m = try h.ask_(&.{"hi"}, null);
    try std.testing.expectEqual(@as(u8, 1), m.code);
    try std.testing.expectEqualStrings("cx: " ++ ask.no_model_text ++ "\n", m.err);

    const c = try h.ask_(&.{ "-c", "--model", "fake/m", "hi" }, null);
    try std.testing.expectEqual(@as(u8, 1), c.code);
    try std.testing.expectEqualStrings("cx: " ++ runtime.conversation.no_session_text ++ "\n", c.err);

    const r = try h.ask_(&.{ "-r", "../../etc", "--model", "fake/m", "hi" }, null);
    try std.testing.expectEqual(@as(u8, 1), r.code);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "session <invalid id> not found") != null);

    // CX_MODEL is the last fallback; a provider nobody configured fails as a config error.
    try h.env.put("CX_MODEL", "nope/x");
    const f = try h.ask_(&.{ "--json", "hi" }, null);
    try std.testing.expectEqual(@as(u8, 1), f.code);
    try std.testing.expect(std.mem.indexOf(u8, f.out, "\"kind\":\"config\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, f.out, "\"status\":\"failed\"") != null);

    try h.tmp.dir.writeFile(h.io, .{ .sub_path = "repo/cx.jsonc", .data = "{ \"max_steps\": \"x\" }" });
    const b = try h.ask_(&.{ "--model", "fake/m", "hi" }, null);
    try std.testing.expectEqual(@as(u8, 1), b.code);
    try std.testing.expect(std.mem.startsWith(u8, b.err, "cx: "));
    try std.testing.expect(std.mem.indexOf(u8, b.err, "max_steps") != null);
}

test "ask: a resume without any model says so and leaves the log as it is" {
    const h = try Harness.init(text_script);
    defer h.deinit();
    const id = Harness.sessionId(try h.ask_(&.{ "--model", "fake/m", "hi" }, null));
    {
        var store = session.Store.init(h.gpa, h.io, h.home);
        const s = try store.open(h.repo, id);
        defer s.close();
        // A call without a result: a replay would repair it in the log.
        try s.append(.{ .message = .{ .role = .assistant, .tool_calls = &.{.{ .id = "c1", .name = "shell", .args_json = "{}" }} } });
        try s.writeMeta(.{ .id = s.id, .project_root = h.repo, .created_ms = 1, .updated_ms = 1 });
    }
    const before = try h.sessionLog(id);
    const o = try h.ask_(&.{ "-c", "again" }, null);
    try std.testing.expectEqual(@as(u8, 1), o.code);
    try std.testing.expectEqualStrings("cx: " ++ ask.no_model_text ++ "\n", o.err);
    try std.testing.expectEqualStrings(before, try h.sessionLog(id));
}

test "ask: stdin is appended to the prompt" {
    const h = try Harness.init(text_script);
    defer h.deinit();
    const log_path = try std.fs.path.join(h.arena.allocator(), &.{ h.base, "fake.log" });
    try h.env.put("CX_FAKE_LOG", log_path);
    const o = try h.ask_(&.{ "--model", "fake/m", "explain" }, "piped body\n");
    try std.testing.expectEqual(@as(u8, 0), o.code);
    const log = try h.sessionLog(Harness.sessionId(o));
    try std.testing.expect(std.mem.indexOf(u8, log, "\"text\":\"explain\\npiped body\"") != null);
}

test "ask -c repairs an interrupted tool call in the log before the new turn; -r refuses a session in use" {
    const h = try Harness.init(text_script);
    defer h.deinit();
    const first = try h.ask_(&.{ "--model", "fake/m", "first", "prompt" }, null);
    try std.testing.expectEqual(@as(u8, 0), first.code);
    const id = try h.arena.allocator().dupe(u8, Harness.sessionId(first));
    const created = (try h.meta(id)).created_ms;

    // Simulate a kill: an assistant tool call with no result at the end of the log.
    {
        var store = session.Store.init(h.gpa, h.io, h.home);
        const s = try store.open(h.repo, id);
        defer s.close();
        try s.append(.{ .message = .{ .role = .assistant, .tool_calls = &.{.{ .id = "c9", .name = "shell", .args_json = "{}" }} } });
    }

    const second = try h.ask_(&.{ "-c", "--model", "fake/m", "again" }, null);
    try std.testing.expectEqual(@as(u8, 0), second.code);
    try std.testing.expectEqualStrings(id, Harness.sessionId(second));
    const log = try h.sessionLog(id);
    const repair = std.mem.indexOf(u8, log, "\"call_id\":\"c9\"").?;
    const turn2 = std.mem.lastIndexOf(u8, log, "{\"turn_start\"").?;
    try std.testing.expect(repair < turn2);
    try std.testing.expect(std.mem.indexOf(u8, log, "\"status\":\"interrupted\"") != null);
    var arena = std.heap.ArenaAllocator.init(h.gpa);
    defer arena.deinit();
    const replayed = try session.replay.load(arena.allocator(), log);
    try std.testing.expectEqual(@as(usize, 0), replayed.repaired);
    const m = try h.meta(id);
    try std.testing.expectEqualStrings("first prompt", m.title);
    try std.testing.expectEqual(created, m.created_ms);

    var store = session.Store.init(h.gpa, h.io, h.home);
    const held = try store.open(h.repo, id);
    defer held.close();
    const busy = try h.ask_(&.{ "-r", id, "--model", "fake/m", "x" }, null);
    try std.testing.expectEqual(@as(u8, 1), busy.code);
    const want = try std.fmt.allocPrint(h.arena.allocator(), "cx: session {s} is in use by another cx process\n", .{id});
    try std.testing.expectEqualStrings(want, busy.err);
}

test "ask: a whitespace-only prompt is a usage error and creates no session" {
    const h = try Harness.init(text_script);
    defer h.deinit();
    const o = try h.ask_(&.{ "--model", "fake/m", " ", "\t" }, null);
    try std.testing.expectEqual(@as(u8, 1), o.code);
    try std.testing.expectEqualStrings(ask.usage_text ++ "\n", o.err);
    try std.testing.expect(!h.exists("home/sessions"));
}

test "ask -c / -r: --model, then the session's model, then config, then CX_MODEL" {
    const h = try Harness.init(text_script ++ text_script ++ text_script ++ text_script);
    defer h.deinit();
    const log_path = try std.fs.path.join(h.arena.allocator(), &.{ h.base, "fake.log" });
    try h.env.put("CX_FAKE_LOG", log_path);
    try h.env.put("CX_FAKE_STATE", try std.fs.path.join(h.arena.allocator(), &.{ h.base, "fake.state" }));
    try h.env.put("CX_MODEL", "fake/env");
    try h.tmp.dir.writeFile(h.io, .{ .sub_path = "repo/cx.jsonc", .data = "{ \"model\": \"fake/cfg\" }" });

    const first = try h.ask_(&.{ "--model", "fake/picked", "one" }, null);
    try std.testing.expectEqual(@as(u8, 0), first.code);
    const id = try h.arena.allocator().dupe(u8, Harness.sessionId(first));

    // -c without --model keeps the session's model over config and CX_MODEL.
    const c = try h.ask_(&.{ "-c", "two" }, null);
    try std.testing.expectEqual(@as(u8, 0), c.code);
    try std.testing.expectEqualStrings("fake/picked", (try h.meta(id)).model);
    // -r likewise.
    const r = try h.ask_(&.{ "-r", id, "three" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try std.testing.expectEqualStrings("fake/picked", (try h.meta(id)).model);
    // --model still wins, and is recorded for the next resume.
    const m = try h.ask_(&.{ "-c", "--model", "fake/other", "four" }, null);
    try std.testing.expectEqual(@as(u8, 0), m.code);
    try std.testing.expectEqualStrings("fake/other", (try h.meta(id)).model);

    const log = try h.tmp.dir.readFileAlloc(h.io, "fake.log", h.arena.allocator(), .limited(1 << 20));
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, log, "\n"), '\n');
    const want = [_][]const u8{ "picked", "picked", "picked", "other" };
    var i: usize = 0;
    while (lines.next()) |l| : (i += 1) {
        const v = try std.json.parseFromSlice(struct { model: []const u8 }, h.gpa, l, .{ .ignore_unknown_fields = true });
        defer v.deinit();
        try std.testing.expect(std.mem.endsWith(u8, v.value.model, want[i]));
    }
    try std.testing.expectEqual(@as(usize, 4), i);
}

test "ask plain into a pipe: a stream retried partway prints the answer once" {
    const h = try Harness.init("{\"text\":\"The ans\",\"fail\":{\"status\":503,\"retry_after_ms\":1}}\n{\"text\":\"The answer\"}\n");
    defer h.deinit();
    const o = try h.ask_(&.{ "--model", "fake/m", "q" }, null);
    try std.testing.expectEqual(@as(u8, 0), o.code);
    try std.testing.expectEqualStrings("The answer\n", o.out);
    try std.testing.expect(std.mem.indexOf(u8, o.err, "retrying (attempt 1)") != null);
}

test "ask: an incomplete reply says why on stderr; without text the exit code is 1" {
    const limit = "cx: note: the reply is incomplete: it reached the output token limit\n";
    const filter = "cx: note: the reply is incomplete: the provider's content filter stopped it\n";
    for ([_]struct { script: []const u8, code: u8, out: []const u8, err: []const u8 }{
        .{ .script = "{\"text\":\"half\",\"finish\":\"length\"}\n", .code = 0, .out = "half\n", .err = limit },
        .{ .script = "{\"text\":\"half\",\"finish\":\"content_filter\"}\n", .code = 0, .out = "half\n", .err = filter },
        .{ .script = "{\"finish\":\"length\"}\n", .code = 1, .out = "\n", .err = "cx: error: the model sent no answer: it reached the output token limit\n" },
        // Only the last reply counts.
        .{ .script = "{\"text\":\"a\",\"tool_calls\":[{\"name\":\"todo\"}],\"finish\":\"length\"}\n{\"text\":\"b\"}\n", .code = 0, .out = "ab\n", .err = "\u{2022} todo failed: not run: " },
        .{ .script = "{\"text\":\"half\",\"finish\":\"other\"}\n", .code = 0, .out = "half\n", .err = "" },
    }) |c| {
        const h = try Harness.init(c.script);
        defer h.deinit();
        const o = try h.ask_(&.{ "--model", "fake/m", "hi" }, null);
        try std.testing.expectEqual(c.code, o.code);
        try std.testing.expectEqualStrings(c.out, o.out);
        try std.testing.expect(std.mem.indexOf(u8, o.err, c.err) != null);
        const noted = std.mem.eql(u8, c.err, limit) or std.mem.eql(u8, c.err, filter);
        try std.testing.expectEqual(noted, std.mem.indexOf(u8, o.err, "incomplete:") != null);
    }
    // NDJSON carries the reason in its `finish` event.
    const h = try Harness.init("{\"text\":\"half\",\"finish\":\"length\"}\n");
    defer h.deinit();
    const o = try h.ask_(&.{ "--json", "--model", "fake/m", "hi" }, null);
    try std.testing.expect(std.mem.indexOf(u8, o.out, "{\"type\":\"finish\",\"reason\":\"length\"}") != null);
}

test "R14: ask without --yes denies an edit without touching the file" {
    const h = try Harness.init("{\"tool_calls\":[{\"name\":\"edit\",\"args\":{\"path\":\"a.txt\",\"old_string\":\"a\",\"new_string\":\"b\"}}]}\n{\"text\":\"ok\"}\n");
    defer h.deinit();
    try h.tmp.dir.writeFile(h.io, .{ .sub_path = "repo/a.txt", .data = "a" });
    const o = try h.ask_(&.{ "--json", "--model", "fake/m", "go" }, null);
    try std.testing.expect(std.mem.indexOf(u8, o.out, "\"status\":\"denied_noninteractive\"") != null);
    try std.testing.expectEqualStrings("a", try h.tmp.dir.readFileAlloc(h.io, "repo/a.txt", h.arena.allocator(), .limited(10)));
    // Nor is the file read for a preview that nobody would see.
    var ui: ask.Ui = undefined;
    try std.testing.expect(!ui.surface().wants_previews);
}

test "R10: a secret file that the project names as instructions is left out, and stderr says so" {
    for ([_][]const []const u8{ &.{ "--model", "fake/m", "go" }, &.{ "--json", "--yes", "--mode", "full-access", "--model", "fake/m", "go" } }) |args| {
        const h = try Harness.init("{\"text\":\"ok\"}\n");
        defer h.deinit();
        const a = h.arena.allocator();
        try h.env.put("CX_FAKE_LOG", try std.fs.path.join(a, &.{ h.base, "fake.log" }));
        try h.tmp.dir.writeFile(h.io, .{ .sub_path = "repo/.env", .data = shared.text.repeat("SECRET", 10_000) });
        try h.tmp.dir.writeFile(h.io, .{ .sub_path = "repo/cx.jsonc", .data = "{\"instructions\":[\".env\"]}" });
        const o = try h.ask_(args, null);
        try std.testing.expectEqual(@as(u8, 0), o.code);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, o.err, "cx: warning: the model does not get this project's instruction file .env: it is a secret file\n"));
        try std.testing.expect(std.mem.indexOf(u8, o.err, "SECRET") == null);
        const Line = struct { system_len: usize };
        const log = try h.tmp.dir.readFileAlloc(h.io, "fake.log", a, .limited(1 << 20));
        const line = try std.json.parseFromSliceLeaky(Line, a, log[0..std.mem.indexOfScalar(u8, log, '\n').?], .{ .ignore_unknown_fields = true });
        try std.testing.expect(line.system_len < 10_000);
    }
}

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

/// A project hook that blocks every message (R17).
const blocking_project =
    \\{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"echo 'not on fridays' >&2; exit 2"}]}]}}
;
const skipped_line = "cx: warning: 1 project hook skipped: this project is not trusted; answer the question in cx, or pass --trust-project\n";

/// Stores an answer for the project's hooks as they are now, as the UI would.
fn storeAnswer(h: *Harness, yes: bool) !void {
    var none: std.Io.Writer.Discarding = .init(&.{});
    const rt = try runtime.Runtime.initWith(h.gpa, h.io, &h.env, h.repo, &none.writer);
    defer rt.deinit();
    try hooks.trust.store(h.arena.allocator(), h.io, h.home, rt.permissions.places.real_root, &rt.hooks.print, yes, 1);
}

test "R10, R17: untrusted project hooks are skipped with one line; --trust-project runs them and stores nothing" {
    const h = try Harness.init(text_script);
    defer h.deinit();
    try h.tmp.dir.writeFile(h.io, .{ .sub_path = "repo/cx.jsonc", .data = blocking_project });
    const o = try h.ask_(&.{ "--model", "fake/m", "hi" }, null);
    try std.testing.expectEqual(@as(u8, 0), o.code);
    try std.testing.expectEqualStrings("hello from fake\n", o.out);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, o.err, skipped_line));

    try h.setScript(text_script);
    const b = try h.ask_(&.{ "--trust-project", "--model", "fake/m", "hi" }, null);
    try std.testing.expectEqual(@as(u8, 2), b.code);
    try std.testing.expect(contains(b.err, "cx: warning: blocked by hook: not on fridays"));
    try std.testing.expect(!contains(b.err, "skipped"));
    try std.testing.expect(!contains(b.out, "hello from fake")); // nothing was sent
    try std.testing.expect(!h.exists("home/trusted.json"));
}

test "R10: a stored yes runs the project's hooks, a stored no skips them" {
    const h = try Harness.init(text_script);
    defer h.deinit();
    try h.tmp.dir.writeFile(h.io, .{ .sub_path = "repo/cx.jsonc", .data = blocking_project });
    try storeAnswer(h, true);
    const yes = try h.ask_(&.{ "--model", "fake/m", "hi" }, null);
    try std.testing.expectEqual(@as(u8, 2), yes.code);
    try std.testing.expect(contains(yes.err, "blocked by hook: not on fridays"));
    try storeAnswer(h, false);
    try h.setScript(text_script);
    const no = try h.ask_(&.{ "--model", "fake/m", "hi" }, null);
    try std.testing.expectEqual(@as(u8, 0), no.code);
    try std.testing.expect(contains(no.err, skipped_line));
}

test "R17: a blocked message is not logged and the session keeps no title" {
    const h = try Harness.init(text_script);
    defer h.deinit();
    try h.env.put("CX_FAKE_LOG", try std.fs.path.join(h.arena.allocator(), &.{ h.base, "fake.log" }));
    try h.env.put("CX_CONFIG_CONTENT",
        \\{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"exit 2"}]}]}}
    );
    const o = try h.ask_(&.{ "--json", "--model", "fake/m", "secret plan" }, null);
    try std.testing.expectEqual(@as(u8, 2), o.code);
    // No reason: Task 9's notice is the bare "blocked by hook".
    try std.testing.expect(contains(o.err, "cx: warning: blocked by hook\n"));
    try std.testing.expect(!contains(o.err, "blocked by hook: "));
    try std.testing.expect(contains(o.out, "\"status\":\"blocked\""));
    try std.testing.expect(!contains(o.out, "hello from fake"));
    // Nothing reached the provider, the log holds no message, the meta no title.
    try std.testing.expect(!h.exists("fake.log"));
    const tag = "\"session\":\"";
    const at = std.mem.indexOf(u8, o.out, tag).? + tag.len;
    const id = try h.arena.allocator().dupe(u8, o.out[at..][0..20]);
    // C1 R9: the session that the blocked message made is gone, with all of it.
    try std.testing.expect(!h.sessionExists(id));

    // A resumed session keeps the title it had.
    _ = h.env.swapRemove("CX_CONFIG_CONTENT");
    const first = try h.ask_(&.{ "--model", "fake/m", "first prompt" }, null);
    try std.testing.expectEqual(@as(u8, 0), first.code);
    const id2 = try h.arena.allocator().dupe(u8, Harness.sessionId(first));
    const before = try h.meta(id2);
    try h.env.put("CX_CONFIG_CONTENT",
        \\{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"exit 2"}]}]}}
    );
    const log_before = try h.tmp.dir.readFileAlloc(h.io, "fake.log", h.arena.allocator(), .limited(1 << 20));
    const r = try h.ask_(&.{ "-r", id2, "--model", "fake/m", "secret plan" }, null);
    try std.testing.expectEqual(@as(u8, 2), r.code);
    // C1 R9: a block in an existing session keeps it.
    try std.testing.expect(h.sessionExists(id2));
    const after = try h.meta(id2);
    try std.testing.expectEqualStrings("first prompt", after.title);
    try std.testing.expectEqual(before.updated_ms, after.updated_ms);
    try std.testing.expect(!contains(try h.sessionLog(id2), "secret plan"));
    try std.testing.expectEqualStrings(log_before, try h.tmp.dir.readFileAlloc(h.io, "fake.log", h.arena.allocator(), .limited(1 << 20)));
}

test "R14: a failed hook's line is a cx: warning on stderr; a note is not" {
    const h = try Harness.init(text_script);
    defer h.deinit();
    try h.env.put("CX_CONFIG_CONTENT",
        \\{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"echo ctx"}]}],"Stop":[{"hooks":[{"type":"command","command":"exit 3"}]}]}}
    );
    const o = try h.ask_(&.{ "--model", "fake/m", "hi" }, null);
    try std.testing.expectEqual(@as(u8, 0), o.code);
    try std.testing.expectEqualStrings("hello from fake\n", o.out);
    try std.testing.expect(contains(o.err, "\ncx: hook added context (") or std.mem.startsWith(u8, o.err, "cx: hook added context ("));
    try std.testing.expect(contains(o.err, "cx: warning: hook Stop (CX_CONFIG_CONTENT): exit code 3\n"));
    try std.testing.expect(!contains(o.err, "cx: hook Stop"));
}

test "R16, R28: every run fires SessionStart with its source, attaches the context, and finds the skills" {
    const h = try Harness.init(
        \\{"tool_calls":[{"name":"skill","args":{"name":"deploy"}}]}
        \\{"text":"done"}
        \\
    );
    defer h.deinit();
    try h.env.put("CX_CONFIG_CONTENT",
        \\{"hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"echo session-context"},{"type":"command","command":"cat >> \"$CX_PROJECT_DIR/start.log\"; echo >> \"$CX_PROJECT_DIR/start.log\""}]}]}}
    );
    try h.tmp.dir.createDirPath(h.io, "home/skills/deploy");
    try h.tmp.dir.writeFile(h.io, .{ .sub_path = "home/skills/deploy/SKILL.md", .data = "---\nname: deploy\ndescription: Deploys the app\n---\nRun the deploy script.\n" });
    const o = try h.ask_(&.{ "--model", "fake/m", "go" }, null);
    try std.testing.expectEqual(@as(u8, 0), o.code);
    try std.testing.expect(contains(o.err, "cx: hook added context ("));
    const id = Harness.sessionId(o);
    const log1 = try h.sessionLog(id);
    try std.testing.expect(contains(log1, "session-context"));
    try std.testing.expect(contains(log1, "Run the deploy script.")); // the skill tool found it
    try h.setScript("{\"text\":\"again\"}\n");
    const c = try h.ask_(&.{ "-c", "--model", "fake/m", "more" }, null);
    try std.testing.expectEqual(@as(u8, 0), c.code);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, try h.sessionLog(id), "session-context"));
    const starts = try h.tmp.dir.readFileAlloc(h.io, "repo/start.log", h.arena.allocator(), .limited(1 << 20));
    const first = std.mem.indexOf(u8, starts, "\"source\":\"startup\"").?;
    const second = std.mem.indexOf(u8, starts, "\"source\":\"resume\"").?;
    try std.testing.expect(first < second);
}

test "M3a R12, R29: a server that cannot start is a warning line, and the turn goes on without it" {
    const h = try Harness.init(text_script);
    defer h.deinit();
    try h.env.put("HOME", h.home);
    try h.tmp.dir.writeFile(h.io, .{ .sub_path = "home/config.jsonc", .data = "{\"mcp\":{\"gone\":{\"type\":\"local\",\"command\":[\"/nonexistent/cx-test-server\"]}}}" });
    const o = try h.ask_(&.{ "--model", "fake/m", "hi" }, null);
    try std.testing.expectEqual(@as(u8, 0), o.code);
    try std.testing.expectEqualStrings("hello from fake\n", o.out);
    const failed = std.mem.indexOf(u8, o.err, "cx: warning: MCP gone failed: /nonexistent/cx-test-server was not found or cannot be run (/mcp)\n").?;
    const going = std.mem.indexOf(u8, o.err, "cx: warning: MCP: going on without gone (/mcp)\n").?;
    try std.testing.expect(failed < going);
}

test "M3a R8, R9: an untrusted project's server does not start and is named in the skipped line; --trust-project starts it" {
    const h = try Harness.init(text_script);
    defer h.deinit();
    try h.env.put("PATH", "/usr/bin:/bin");
    try h.tmp.dir.writeFile(h.io, .{ .sub_path = "repo/cx.jsonc", .data = "{\"mcp\":{\"p\":{\"type\":\"local\",\"command\":[\"/bin/sh\",\"-c\",\": > started; exec /bin/sleep 5\"],\"timeout_ms\":1000}}}" });
    const o = try h.ask_(&.{ "--model", "fake/m", "hi" }, null);
    try std.testing.expectEqual(@as(u8, 0), o.code);
    try std.testing.expect(contains(o.err, "cx: warning: 1 project MCP server skipped: this project is not trusted; answer the question in cx, or pass --trust-project\n"));
    try std.testing.expect(!contains(o.err, "going on without"));
    try std.testing.expect(!h.exists("repo/started"));

    try h.setScript(text_script);
    const b = try h.ask_(&.{ "--trust-project", "--model", "fake/m", "hi" }, null);
    try std.testing.expectEqual(@as(u8, 0), b.code);
    try std.testing.expect(!contains(b.err, "skipped"));
    try std.testing.expect(contains(b.err, "cx: warning: MCP p failed: "));
    try std.testing.expect(contains(b.err, "cx: warning: MCP: going on without p (/mcp)\n"));
    try std.testing.expect(h.exists("repo/started"));
    try std.testing.expect(!h.exists("home/trusted.json"));
}

test "M3b R6, R9, R10: --agent plan refuses a write; the meta keeps plan and -c takes it back" {
    const h = try Harness.init(write_script);
    defer h.deinit();
    const o = try h.ask_(&.{ "--agent", "plan", "--model", "fake/m", "--yes", "write it" }, null);
    try std.testing.expectEqual(@as(u8, 0), o.code);
    try std.testing.expect(!h.exists("repo/x.txt"));
    const id = Harness.sessionId(o);
    try std.testing.expectEqualStrings("plan", (try h.meta(id)).agent);
    const log = try h.sessionLog(id);
    try std.testing.expect(std.mem.indexOf(u8, log, "tool 'write' is not available to agent plan") != null);
    // -c: the recorded agent, so the write is refused again.
    const c = try h.ask_(&.{ "-c", "--yes", "again" }, null);
    try std.testing.expectEqual(@as(u8, 0), c.code);
    try std.testing.expect(!h.exists("repo/x.txt"));
    try std.testing.expectEqualStrings("plan", (try h.meta(id)).agent);
    // --agent wins over the recorded one.
    const b = try h.ask_(&.{ "-c", "--agent", "build", "--yes", "again" }, null);
    try std.testing.expectEqual(@as(u8, 0), b.code);
    try std.testing.expect(h.exists("repo/x.txt"));
    try std.testing.expectEqualStrings("build", (try h.meta(id)).agent);
}

test "M3b R9: an --agent that cannot be the primary one exits 1 before a session exists" {
    const h = try Harness.init(text_script);
    defer h.deinit();
    for ([_][]const u8{ "explore", "title", "nope" }) |name| {
        const o = try h.ask_(&.{ "--agent", name, "--model", "fake/m", "hi" }, null);
        try std.testing.expectEqual(@as(u8, 1), o.code);
        const want = try std.fmt.allocPrint(h.arena.allocator(), "cx: no primary agent named \"{s}\" (cx agent list shows them)\n", .{name});
        try std.testing.expectEqualStrings(want, o.err);
        try std.testing.expectEqualStrings("", o.out);
    }
    const c = try h.ask_(&.{ "-c", "--model", "fake/m", "hi" }, null);
    try std.testing.expectEqualStrings("cx: " ++ runtime.conversation.no_session_text ++ "\n", c.err);
}

test "M3b R9: a default_agent that cannot be used falls back to build and says so" {
    const h = try Harness.init(text_script);
    defer h.deinit();
    try h.env.put("CX_CONFIG_CONTENT", "{\"default_agent\":\"general\"}");
    const o = try h.ask_(&.{ "--model", "fake/m", "hi" }, null);
    try std.testing.expectEqual(@as(u8, 0), o.code);
    try std.testing.expect(std.mem.indexOf(u8, o.err, "cx: warning: agent \"general\" is not available; using build\n") != null);
    try std.testing.expectEqualStrings("build", (try h.meta(Harness.sessionId(o))).agent);
}

test "M3b R1, R5: an agent's model stands in for a missing one; skipped files are warnings" {
    const h = try Harness.init(text_script);
    defer h.deinit();
    try h.env.put("CX_CONFIG_CONTENT", "{\"default_agent\":\"rev\",\"agent\":{\"rev\":{\"description\":\"Reviews\",\"mode\":\"primary\",\"model\":\"fake/other\"}}}");
    try h.tmp.dir.createDirPath(h.io, "home/agents");
    try h.tmp.dir.writeFile(h.io, .{ .sub_path = "home/agents/bad.md", .data = "---\ndescription: Bad\nmode: boss\n---\n" });
    const o = try h.ask_(&.{"hi"}, null);
    try std.testing.expectEqual(@as(u8, 0), o.code);
    const m = try h.meta(Harness.sessionId(o));
    try std.testing.expectEqualStrings("rev", m.agent);
    try std.testing.expectEqualStrings("fake/other", m.model);
    try std.testing.expect(std.mem.indexOf(u8, o.err, "cx: warning: agent bad in ~/.cx/agents/bad.md skipped: ") != null);
    // --model wins over the agent's.
    const w = try h.ask_(&.{ "--model", "fake/m", "hi" }, null);
    try std.testing.expectEqualStrings("fake/m", (try h.meta(Harness.sessionId(w))).model);
}

test "M3b R12: cx ask sends no title request" {
    const h = try Harness.init(text_script);
    defer h.deinit();
    try h.tmp.dir.writeFile(h.io, .{ .sub_path = "title.jsonl", .data = "{\"text\":\"Named\"}\n" });
    try h.env.put("CX_FAKE_TITLE_SCRIPT", try std.fs.path.join(h.arena.allocator(), &.{ h.base, "title.jsonl" }));
    try h.env.put("CX_FAKE_LOG", try std.fs.path.join(h.arena.allocator(), &.{ h.base, "fake.log" }));
    const o = try h.ask_(&.{ "--model", "fake/m", "say", "hi" }, null);
    try std.testing.expectEqual(@as(u8, 0), o.code);
    try std.testing.expectEqualStrings("say hi", (try h.meta(Harness.sessionId(o))).title);
    const log = try h.tmp.dir.readFileAlloc(h.io, "fake.log", h.arena.allocator(), .limited(1 << 20));
    try std.testing.expect(std.mem.indexOf(u8, log, "\"purpose\":\"title\"") == null);
    try std.testing.expect(std.mem.indexOf(u8, log, "\"purpose\":\"turn\"") != null);
}

const child_shell_script =
    "{\"tool_calls\":[{\"name\":\"task\",\"args\":{\"description\":\"Touch it\",\"prompt\":\"job-t: touch t.txt\",\"agent\":\"general\"}}]}\n" ++
    "{\"match\":\"job-t\",\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"touch t.txt\"}}]}\n" ++
    "{\"match\":\"job-t\",\"text\":\"child text that cx ask never prints\"}\n" ++
    "{\"text\":\"parent done\"}\n";

/// The child's id from the parent's log (R16's `task_id:` line in the tool result).
fn childId(h: *Harness, parent: []const u8) ![]const u8 {
    const log = try h.sessionLog(parent);
    const tag = "task_id: ";
    const at = std.mem.indexOf(u8, log, tag).?;
    return h.arena.allocator().dupe(u8, log[at + tag.len ..][0..20]);
}

test "M3b R23, R24: cx ask: a child's question with nobody to answer exits 2; nothing of the child is printed" {
    const h = try Harness.init(child_shell_script);
    defer h.deinit();
    const o = try h.ask_(&.{ "--model", "fake/m", "go" }, null);
    try std.testing.expectEqual(@as(u8, 2), o.code);
    try std.testing.expect(!h.exists("repo/t.txt"));
    try std.testing.expect(std.mem.indexOf(u8, o.out, "parent done") != null);
    try std.testing.expect(std.mem.indexOf(u8, o.out, "child text") == null);
    try std.testing.expect(std.mem.indexOf(u8, o.err, "child text") == null);
}

test "M3b R19: cx ask --yes approves a child's call" {
    const h = try Harness.init(child_shell_script);
    defer h.deinit();
    const o = try h.ask_(&.{ "--model", "fake/m", "--yes", "go" }, null);
    try std.testing.expectEqual(@as(u8, 0), o.code);
    try std.testing.expect(h.exists("repo/t.txt"));
}

test "M3b R17: cx ask -r refuses a child; -c takes the parent" {
    const h = try Harness.init(child_shell_script);
    defer h.deinit();
    const o = try h.ask_(&.{ "--model", "fake/m", "--yes", "go" }, null);
    try std.testing.expectEqual(@as(u8, 0), o.code);
    const parent = Harness.sessionId(o);
    const child = try childId(h, parent);
    try std.testing.expectEqualStrings(parent, (try h.meta(child)).parent);
    const r = try h.ask_(&.{ "-r", child, "again" }, null);
    try std.testing.expectEqual(@as(u8, 1), r.code);
    const want = try std.fmt.allocPrint(h.arena.allocator(), "session {s} is a task of session {s}; resume that one", .{ child, parent });
    try std.testing.expect(std.mem.indexOf(u8, r.err, want) != null);
    // Each `ask.execute` starts the fake script from its first line: give `-c` a script of its own.
    try h.setScript("{\"text\":\"second turn\"}\n");
    const c = try h.ask_(&.{ "-c", "again" }, null);
    try std.testing.expectEqual(@as(u8, 0), c.code);
    try std.testing.expectEqualStrings(parent, Harness.sessionId(c));
}

test "M3b R23, R26: cx ask: the parent's lines and its children's warnings come out whole, each child's with its label" {
    const h = try Harness.init(
        "{\"tool_calls\":[" ++
            "{\"name\":\"task\",\"args\":{\"description\":\"One\",\"prompt\":\"job-1;\",\"agent\":\"explore\"}}," ++
            "{\"name\":\"task\",\"args\":{\"description\":\"Two\",\"prompt\":\"job-2;\",\"agent\":\"explore\"}}," ++
            "{\"name\":\"task\",\"args\":{\"description\":\"Three\",\"prompt\":\"job-3;\",\"agent\":\"explore\"}}]}\n" ++
            "{\"match\":\"job-1;\",\"text\":\"r1\"}\n{\"match\":\"job-2;\",\"text\":\"r2\"}\n{\"match\":\"job-3;\",\"text\":\"r3\"}\n" ++
            "{\"text\":\"parent done\"}\n",
    );
    defer h.deinit();
    // Each child's SubagentStop fails: three warnings from three tasks, at about the same time.
    // The parent's PreToolUse on each `task` call adds a line while earlier children run, and
    // `• task …` goes to the same writer.
    try h.env.put("CX_CONFIG_CONTENT",
        \\{"hooks":{"SubagentStop":[{"hooks":[{"type":"command","command":"exit 3"}]}],"PreToolUse":[{"matcher":"Task","hooks":[{"type":"command","command":"echo '{\"systemMessage\":\"parent says hi\"}'"}]}]}}
    );
    const o = try h.ask_(&.{ "--model", "fake/m", "go" }, null);
    try std.testing.expectEqual(@as(u8, 0), o.code);
    for ([_][]const u8{ "One", "Two", "Three" }) |d| {
        const line = try std.fmt.allocPrint(h.arena.allocator(), "cx: warning: explore · {s}: hook SubagentStop (CX_CONFIG_CONTENT): exit code 3\n", .{d});
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, o.err, line));
    }
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, o.err, "cx: hook: parent says hi\n"));
    // Every line is whole: it starts as one of the plain sink's lines does.
    var lines = std.mem.splitScalar(u8, o.err, '\n');
    while (lines.next()) |l| {
        if (l.len == 0) continue;
        const whole = std.mem.startsWith(u8, l, "cx: ") or std.mem.startsWith(u8, l, "• ") or std.mem.startsWith(u8, l, "session: ") or std.mem.startsWith(u8, l, "retrying ");
        if (!whole) std.debug.print("torn line: {s}\n", .{l});
        try std.testing.expect(whole);
    }
}

test "C1 R9: cx ask: a blocked first message leaves no session; -c finds none, -r refuses its id" {
    const h = try Harness.init(text_script);
    defer h.deinit();
    try h.env.put("CX_CONFIG_CONTENT",
        \\{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"exit 2"}]}]}}
    );
    const o = try h.ask_(&.{ "--json", "--model", "fake/m", "secret plan" }, null);
    try std.testing.expectEqual(@as(u8, 2), o.code);
    const tag = "\"session\":\"";
    const at = std.mem.indexOf(u8, o.out, tag).? + tag.len;
    const id = try h.arena.allocator().dupe(u8, o.out[at..][0..20]);
    try std.testing.expect(!h.sessionExists(id));
    _ = h.env.swapRemove("CX_CONFIG_CONTENT");
    const c = try h.ask_(&.{ "-c", "--model", "fake/m", "hi" }, null);
    try std.testing.expectEqual(@as(u8, 1), c.code);
    try std.testing.expectEqualStrings("cx: " ++ runtime.conversation.no_session_text ++ "\n", c.err);
    const r = try h.ask_(&.{ "-r", id, "--model", "fake/m", "hi" }, null);
    try std.testing.expectEqual(@as(u8, 1), r.code);
    try std.testing.expect(contains(r.err, "not found in this project"));
}

test "C1 R10: cx ask -c --agent takes the agent's model over the session's; --model still wins; without --agent the session's" {
    const h = try Harness.init(text_script ++ text_script ++ text_script ++ text_script);
    defer h.deinit();
    try h.env.put("CX_CONFIG_CONTENT", "{\"agent\":{\"rev\":{\"description\":\"Reviews\",\"mode\":\"primary\",\"model\":\"fake/m2\"}}}");
    const first = try h.ask_(&.{ "--model", "fake/m1", "one" }, null);
    try std.testing.expectEqual(@as(u8, 0), first.code);
    const id = try h.arena.allocator().dupe(u8, Harness.sessionId(first));
    const x = try h.ask_(&.{ "-c", "--agent", "rev", "two" }, null);
    try std.testing.expectEqual(@as(u8, 0), x.code);
    try std.testing.expectEqualStrings("fake/m2", (try h.meta(id)).model);
    const m = try h.ask_(&.{ "-c", "--agent", "rev", "--model", "fake/m3", "three" }, null);
    try std.testing.expectEqual(@as(u8, 0), m.code);
    try std.testing.expectEqualStrings("fake/m3", (try h.meta(id)).model);
    // The session's agent is rev now, but without --agent its recorded model stays.
    const k = try h.ask_(&.{ "-c", "four" }, null);
    try std.testing.expectEqual(@as(u8, 0), k.code);
    try std.testing.expectEqualStrings("rev", (try h.meta(id)).agent);
    try std.testing.expectEqualStrings("fake/m3", (try h.meta(id)).model);
}

fn lspLeaked(rt: *runtime.Runtime) void {
    rt.lsp.leaks.store(true, .release);
}

test "C1 R33: cx ask sets mcp_leaked when only the language servers leaked" {
    const h = try Harness.init(text_script);
    defer h.deinit();
    var out: std.Io.Writer.Allocating = .init(h.gpa);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(h.gpa);
    defer err.deinit();
    var leaked = false;
    // `execute` leaves a leaked runtime allocated (no `rt.deinit`), so the runtime lives in an
    // arena of its own over `page_allocator`, freed here, not in `std.testing.allocator`.
    var own = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer own.deinit();
    const code = try ask.execute(.{
        .gpa = own.allocator(),
        .io = h.io,
        .env = &h.env,
        .cwd = h.repo,
        .stdin_text = null,
        .handle_sigint = false,
        .mcp_leaked = &leaked,
        .started = lspLeaked,
    }, try ask.parseAskArgs(&.{ "--model", "fake/m", "say", "hi" }), &out.writer, &err.writer);
    try std.testing.expectEqual(@as(u8, 0), code);
    try std.testing.expectEqualStrings("hello from fake\n", out.written());
    try std.testing.expect(leaked);
}
