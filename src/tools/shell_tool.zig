//! The `shell` tool: runs `$SHELL -c command` (falling back to `/bin/sh`) in the project
//! root, in the foreground through `shared.process.run` (timeout, cancel, 1 MiB output
//! cap, whole-group kill) or in the background through `ShellJobs`.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const tool_mod = @import("tool.zig");
const shell_jobs = @import("shell_jobs.zig");
const git_files = @import("git_files.zig");
const state_guard = @import("state_guard.zig");
const chat = shared.chat;

const Context = tool_mod.Context;
const Output = tool_mod.Output;
const Tool = tool_mod.Tool;

pub const default_timeout_ms = 120_000;
pub const max_timeout_ms = 600_000;
/// Combined output kept from a foreground run.
pub const max_output_bytes = 1 << 20;
/// Log bytes shown by `action=status`.
pub const status_tail_bytes = 16 * 1024;
/// Longest command accepted, in bytes.
pub const max_command_bytes = 64 * 1024;

const schema =
    \\{"type":"object","properties":{"command":{"type":"string","description":"Shell command line to run in the project root (required for action=run)"},"timeout_ms":{"type":"integer","minimum":1,"maximum":600000,"description":"Foreground timeout in milliseconds (default 120000)"},"background":{"type":"boolean","description":"Start as a background job and return its id at once"},"action":{"type":"string","enum":["run","status","stop"],"description":"run (default), or status/stop of a background job"},"id":{"type":"integer","minimum":1,"description":"Background job id for status/stop"}}}
;

pub const tool: Tool = .{
    .name = "shell",
    .description = "Run a shell command in the project root. Output is stdout then stderr, followed by the exit code. Use background=true for servers and watchers, then action=status or action=stop with the job id.",
    .schema_json = schema,
    .effect = .exec,
    .run = run,
};

pub const Args = struct {
    command: ?[]const u8 = null,
    timeout_ms: ?i64 = null,
    background: bool = false,
    action: []const u8 = "run",
    id: ?i64 = null,
};

fn run(ctx: *Context, args: std.json.Value) anyerror!Output {
    const a = try tool_mod.decodeArgs(Args, ctx, args);
    const is_status = std.mem.eql(u8, a.action, "status");
    const is_stop = std.mem.eql(u8, a.action, "stop");
    if (is_status or is_stop) {
        const raw = a.id orelse return tool_mod.invalid(ctx, "invalid arguments: id is required for action={s}", .{a.action});
        const id = std.math.cast(u32, raw) orelse return failed(ctx, "no background job with id {d}", .{raw});
        if (is_stop) {
            ctx.shells.stop(ctx.io, id) catch |e| switch (e) {
                error.UnknownJob => return failed(ctx, "no background job with id {d}", .{id}),
                else => return e,
            };
            return .{ .text = try std.fmt.allocPrint(ctx.arena, "stopped job {d}", .{id}) };
        }
        const s = ctx.shells.status(ctx.io, ctx.arena, id, status_tail_bytes) catch |e| switch (e) {
            error.UnknownJob => return failed(ctx, "no background job with id {d}", .{id}),
            else => return e,
        };
        const state = if (s.running)
            "running"
        else if (s.exit_code) |c|
            try std.fmt.allocPrint(ctx.arena, "exited (exit code {d})", .{c})
        else
            "exited (killed by a signal)";
        return .{ .text = try std.fmt.allocPrint(ctx.arena, "job {d}: {s}\n{s}", .{ id, state, s.output_tail }) };
    }
    if (!std.mem.eql(u8, a.action, "run"))
        return tool_mod.invalid(ctx, "invalid arguments: action must be run, status or stop", .{});

    const command = a.command orelse return tool_mod.invalid(ctx, "invalid arguments: command is required", .{});
    if (command.len == 0) return tool_mod.invalid(ctx, "invalid arguments: command is empty", .{});
    if (command.len > max_command_bytes) return tool_mod.invalid(ctx, "invalid arguments: command is longer than {d} bytes", .{max_command_bytes});
    try tool_mod.checkRefused(ctx);
    const shell = shellPath(ctx.env);
    const argv: []const []const u8 = &.{ shell, "-c", command };

    if (a.background) {
        const id = ctx.shells.startInSession(ctx.io, ctx.env, ctx.root, argv, ctx.session.dir_path) catch |e| switch (e) {
            error.TooManyJobs => return failed(ctx, "{d} background jobs are already running; stop one first", .{shell_jobs.max_jobs}),
            else => return e,
        };
        return .{ .text = try std.fmt.allocPrint(ctx.arena, "started job {d}; use shell action=status id={d} to see its output, action=stop id={d} to end it", .{ id, id, id }) };
    }

    var git_env: ?std.process.Environ.Map = if (ctx.git_dir) |d| try gitEnv(ctx, d) else null;
    defer if (git_env) |*m| m.deinit();
    const timeout: u64 = @intCast(std.math.clamp(a.timeout_ms orelse default_timeout_ms, 1, max_timeout_ms));
    const r = try shared.process.run(ctx.gpa, ctx.io, .{
        .argv = argv,
        .cwd = ctx.root,
        .env = if (git_env) |*m| m else ctx.env,
        .timeout_ms = timeout,
        .cancel = ctx.cancel,
        .max_output_bytes = max_output_bytes,
    });
    defer ctx.gpa.free(r.output);
    const tail = if (r.cancelled)
        "\n[cancelled]"
    else if (r.timed_out)
        try std.fmt.allocPrint(ctx.arena, "\n[timed out after {d}s]", .{(timeout + 999) / 1000})
    else if (r.exit_code) |c|
        try std.fmt.allocPrint(ctx.arena, "\n[exit code {d}]", .{c})
    else
        "\n[killed by a signal]";
    return .{
        .text = try std.mem.concat(ctx.arena, u8, &.{ r.output, if (r.truncated) "\n[output capped at 1 MiB]" else "", tail }),
        .status = if (r.cancelled) .cancelled else .ok,
    };
}

/// The user's own settings count, so those are set here that would make git start a program that
/// the project has: its own one by a relative name, or one that the settings of a submodule name.
const git_settings = [_][2][]const u8{
    .{ "diff.autoRefreshIndex", "false" },
    .{ "core.fsmonitor", "false" },
    .{ "core.hooksPath", "/dev/null" },
    // These run git in a submodule, also in one that only a commit names.
    .{ "diff.submodule", "short" },
    .{ "status.submoduleSummary", "false" },
    // These start the programs for signatures, which nothing that runs unasked needs.
    .{ "log.showSignature", "false" },
    .{ "format.pretty", "medium" },
    // So does `branch.sort`, and a setting cannot clear that.
    .{ "gpg.program", "/dev/null" },
    .{ "gpg.openpgp.program", "/dev/null" },
    .{ "gpg.x509.program", "/dev/null" },
    .{ "gpg.ssh.program", "/dev/null" },
};

/// The environment in which git uses the repository that was checked, whatever it would find by
/// itself, and writes nothing to it.
fn gitEnv(ctx: *Context, git_dir: []const u8) !std.process.Environ.Map {
    var m = try ctx.env.clone(ctx.gpa);
    errdefer m.deinit();
    // They choose other repositories, objects, settings, programs and files to write to. Only what
    // stands for the user's own settings files stays.
    for (ctx.env.keys()) |k| {
        if (!std.mem.startsWith(u8, k, "GIT_")) continue;
        const own = for ([_][]const u8{ "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM", "GIT_CONFIG_NOSYSTEM", "GIT_CONFIG_COUNT", "GIT_ATTR_NOSYSTEM" }) |x| {
            if (std.mem.eql(u8, k, x)) break true;
        } else std.mem.startsWith(u8, k, "GIT_CONFIG_KEY_") or std.mem.startsWith(u8, k, "GIT_CONFIG_VALUE_");
        if (!own) _ = m.swapRemove(k);
    }
    try m.put("GIT_DIR", git_dir);
    try m.put("GIT_WORK_TREE", ctx.root);
    try m.put("GIT_OPTIONAL_LOCKS", "0");
    // Nothing is found in `/dev/null`. An empty PATH would be the current folder for some programs.
    const root = try state_guard.realPath(ctx.arena, ctx.io, ctx.root);
    try m.put("PATH", if (root) |r| try git_files.programPath(ctx, r, git_dir) orelse "/dev/null" else "/dev/null");
    // git would start a transport for an object that is missing.
    try m.put("GIT_NO_LAZY_FETCH", "1");
    // After the settings that the user's environment already has.
    const n: u32 = std.fmt.parseInt(u16, ctx.env.get("GIT_CONFIG_COUNT") orelse "0", 10) catch 0;
    for (git_settings, n..) |s, i| {
        try m.put(try std.fmt.allocPrint(ctx.arena, "GIT_CONFIG_KEY_{d}", .{i}), s[0]);
        try m.put(try std.fmt.allocPrint(ctx.arena, "GIT_CONFIG_VALUE_{d}", .{i}), s[1]);
    }
    try m.put("GIT_CONFIG_COUNT", try std.fmt.allocPrint(ctx.arena, "{d}", .{n + git_settings.len}));
    return m;
}

/// `$SHELL` when it is an absolute path, else `/bin/sh`.
pub fn shellPath(env: *const std.process.Environ.Map) []const u8 {
    const s = env.get("SHELL") orelse return "/bin/sh";
    return if (s.len > 0 and s[0] == '/') s else "/bin/sh";
}

fn failed(ctx: *Context, comptime fmt: []const u8, args: anytype) !Output {
    return .{ .text = try std.fmt.allocPrint(ctx.arena, fmt, args), .status = .failed };
}

const Registry = @import("registry.zig").Registry;
const TestEnv = @import("registry.zig").TestEnv;

test "shell runs in the project root with exit code" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    try t.writeProjectFile("marker.txt", "");
    const reg = Registry.init(&.{tool});
    const r = reg.execute(&t.ctx, .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"ls marker.txt; exit 4\"}" });
    try std.testing.expect(std.mem.indexOf(u8, r.content, "marker.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.content, "[exit code 4]") != null);
}

test "background job: start, status, stop" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const reg = Registry.init(&.{tool});
    const s = reg.execute(&t.ctx, .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"echo started; sleep 30\",\"background\":true}" });
    try std.testing.expect(std.mem.indexOf(u8, s.content, "job 1") != null);
    try t.ctx.io.sleep(.fromMilliseconds(200), .awake);
    const st = reg.execute(&t.ctx, .{ .id = "2", .name = "shell", .args_json = "{\"action\":\"status\",\"id\":1}" });
    try std.testing.expect(std.mem.indexOf(u8, st.content, "started") != null);
    try std.testing.expect(std.mem.indexOf(u8, st.content, "running") != null);
    const sp = reg.execute(&t.ctx, .{ .id = "3", .name = "shell", .args_json = "{\"action\":\"stop\",\"id\":1}" });
    try std.testing.expectEqual(chat.ToolStatus.ok, sp.status);
    const after = reg.execute(&t.ctx, .{ .id = "4", .name = "shell", .args_json = "{\"action\":\"status\",\"id\":1}" });
    try std.testing.expect(std.mem.indexOf(u8, after.content, "exited") != null);
}

test "status and stop reject unknown and hostile ids" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const reg = Registry.init(&.{tool});
    for ([_][]const u8{
        "{\"action\":\"status\",\"id\":7}",
        "{\"action\":\"stop\",\"id\":-1}",
        "{\"action\":\"status\",\"id\":99999999999}",
    }) |args| {
        const r = reg.execute(&t.ctx, .{ .id = "1", .name = "shell", .args_json = args });
        try std.testing.expectEqual(chat.ToolStatus.failed, r.status);
        try std.testing.expect(std.mem.indexOf(u8, r.content, "no background job") != null);
    }
    const bad = reg.execute(&t.ctx, .{ .id = "2", .name = "shell", .args_json = "{\"action\":\"status\",\"id\":\"../../x\"}" });
    try std.testing.expectEqual(chat.ToolStatus.failed, bad.status);
    const missing = reg.execute(&t.ctx, .{ .id = "3", .name = "shell", .args_json = "{\"action\":\"status\"}" });
    try std.testing.expectEqual(chat.ToolStatus.failed, missing.status);
}

test "a background child does not hold a foreground run open" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const reg = Registry.init(&.{tool});
    const start = std.Io.Timestamp.now(t.ctx.io, .awake).toMilliseconds();
    const r = reg.execute(&t.ctx, .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"sleep 100 & echo hi\",\"timeout_ms\":10000}" });
    try std.testing.expect(std.Io.Timestamp.now(t.ctx.io, .awake).toMilliseconds() - start < 2000);
    try std.testing.expectEqualStrings("hi\n\n[exit code 0]", r.content);
}

test "timeout and cancel are reported" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const reg = Registry.init(&.{tool});
    const r = reg.execute(&t.ctx, .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"sleep 30\",\"timeout_ms\":200}" });
    try std.testing.expect(std.mem.endsWith(u8, r.content, "[timed out after 1s]"));
    t.cancel.store(true, .release);
    const c = reg.execute(&t.ctx, .{ .id = "2", .name = "shell", .args_json = "{\"command\":\"sleep 30\"}" });
    try std.testing.expectEqual(chat.ToolStatus.cancelled, c.status);
    try std.testing.expect(std.mem.endsWith(u8, c.content, "[cancelled]"));
}
