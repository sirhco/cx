//! Tools front door: the tool interface, the registry with its output cap, the meta
//! tools (`todo`, `question`, `read_tool_result`), the file tools (`read`, `write`,
//! `edit`, `apply_patch`), the search tools (`glob`, `grep`), `shell` with background
//! jobs, and `web_fetch`. `builtin` is the list offered to the model.
const std = @import("std");
const config = @import("../config/config.zig");
const tool = @import("tool.zig");
const registry = @import("registry.zig");
pub const meta_tools = @import("meta_tools.zig");
pub const file_tools = @import("file_tools.zig");
pub const edit_apply = @import("edit_apply.zig");
pub const patch = @import("patch.zig");
pub const preview_mod = @import("preview.zig");
pub const preview = preview_mod.preview;
pub const Preview = preview_mod.Preview;
pub const PreviewFile = preview_mod.File;
pub const search_tools = @import("search_tools.zig");
pub const shell_tool = @import("shell_tool.zig");
pub const web_tools = @import("web_tools.zig");
pub const skill_tool = @import("skill_tool.zig");
pub const html_md = @import("html_md.zig");
pub const targets = @import("targets.zig");
/// M3b R30: `checkAt` is `vcs`'s safety check.
pub const git_files = @import("git_files.zig");
pub const mcp_tools = @import("mcp_tools.zig");
pub const mcp_targets = @import("mcp_targets.zig");
pub const McpSet = mcp_tools.McpSet;
pub const offered = @import("offered.zig");
pub const Offered = offered.Offered;
/// Background shell jobs at most; each holds one process group (M3a: `runtime` checks the table).
pub const max_shell_jobs = @import("shell_jobs.zig").max_jobs;
pub const Mounts = tool.Mounts;
pub const projectFiles = @import("file_list.zig").projectFiles;

pub const Context = tool.Context;
pub const Asker = tool.Asker;
pub const Spawner = tool.Spawner;
pub const Diagnoser = tool.Diagnoser;
pub const Written = tool.Written;
pub const WrittenFile = tool.WrittenFile;
pub const diagnose = @import("diagnose.zig");
/// The registry refuses larger arguments before `run` (the `task` tool checks first, M3b R22).
pub const max_args_bytes = registry.max_args_bytes;
pub const Output = tool.Output;
/// LA R1: what a tool gives the terminal beside its result, and the helpers that write it.
pub const Shown = tool.Shown;
pub const Change = tool.Change;
pub const max_summary_bytes = tool.max_summary_bytes;
pub const max_change_paths = tool.max_change_paths;
pub const summary = @import("summary.zig");
pub const Executed = registry.Executed;
pub const Tool = tool.Tool;
pub const TodoList = tool.TodoList;
pub const ReadTracker = tool.ReadTracker;
pub const ShellJobs = tool.ShellJobs;
pub const FetchJobs = tool.FetchJobs;
pub const decodeArgs = tool.decodeArgs;
pub const sanitized = tool.sanitized;
pub const sanitizedPrefix = tool.sanitizedPrefix;
pub const private_state = @import("state_guard.zig").private_state;
pub const Guard = @import("state_guard.zig").Guard;
pub const Registry = registry.Registry;
pub const outputHandle = registry.outputHandle;

/// Per-session tool state shared by every call: what the model has read, its todo list,
/// and its background shell jobs.
pub const State = struct {
    reads: ReadTracker,
    todos: TodoList,
    shells: ShellJobs,
    fetches: FetchJobs,
    mounts: tool.Mounts = .{},
    /// Of the last warning about instruction files: see `isNew`.
    told: u64 = 0,

    pub fn init(gpa: std.mem.Allocator) State {
        return .{
            .reads = ReadTracker.init(gpa),
            .todos = .{ .arena = std.heap.ArenaAllocator.init(gpa) },
            .shells = ShellJobs.init(gpa),
            .fetches = FetchJobs.init(gpa),
        };
    }

    /// Forgets what belongs to one session: files read, todos, and background jobs, which
    /// are killed. Returns how many of those still had something running. Job ids go on, so
    /// that an id from before never names a new job.
    pub fn resetSession(self: *State, io: std.Io) usize {
        const gpa = self.shells.gpa;
        const running = self.shells.liveCount();
        const next_id = self.shells.next_id;
        self.shells.deinit(io);
        self.shells = ShellJobs.init(gpa);
        self.shells.next_id = next_id;
        self.reads.deinit();
        self.reads = ReadTracker.init(gpa);
        self.todos.items = .empty;
        _ = self.todos.arena.reset(.free_all);
        self.told = 0;
        return running;
    }

    /// Whether the user has not just been told `text` in this session: the same would be said in every turn.
    pub fn isNew(self: *State, text: []const u8) bool {
        const hash = std.hash.Wyhash.hash(1, text);
        defer self.told = hash;
        return self.told != hash;
    }

    /// Kills every background job's process group, waits for abandoned fetches, then frees
    /// everything. Fetches use the HTTP client, so call this before freeing it.
    pub fn deinit(self: *State, io: std.Io) void {
        self.shells.deinit(io);
        self.fetches.deinit(io);
        self.todos.arena.deinit();
        self.reads.deinit();
        self.* = undefined;
    }
};

/// `skill` comes last: the agent leaves it out while no skill is found (M2c R29).
const builtin_list = file_tools.list ++ search_tools.list ++ [_]Tool{ shell_tool.tool, web_tools.web_fetch } ++ meta_tools.list ++ [_]Tool{skill_tool.tool};

/// The built-in tools offered to the model. `web_search` is left out until a search
/// backend exists (R18: hidden); `cfg` is where that backend will be configured.
pub fn builtin(cfg: *const config.Config) []const Tool {
    _ = cfg;
    return &builtin_list;
}

test "R27: resetSession forgets reads and todos and kills background jobs" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const log = try std.fs.path.join(gpa, &.{ dir, "job.log" });
    defer gpa.free(log);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    var s = State.init(gpa);
    defer s.deinit(io);
    try s.reads.record(io, "/x", "x");
    try s.todos.items.append(s.todos.arena.allocator(), .{ .content = "c", .status = "pending" });
    _ = try s.shells.start(io, &env, dir, &.{ "sleep", "30" }, log);
    const pid = s.shells.jobs.items[0].cmd.pid;
    try std.testing.expectEqual(@as(usize, 1), s.resetSession(io));
    try std.testing.expectEqual(@as(usize, 0), s.todos.items.items.len);
    try std.testing.expectError(error.NotRead, s.reads.check(io, "/x"));
    try std.testing.expectError(error.ProcessNotFound, std.posix.kill(pid, @fromBackingInt(@intCast(0))));
    try std.testing.expectEqual(@as(usize, 0), s.resetSession(io));
}

test "R27: resetSession counts a job whose shell ended but whose child still runs" {
    const t = try registry.TestEnv.init(32768);
    defer t.deinit();
    const io = t.ctx.io;
    var s = State.init(std.testing.allocator);
    defer s.deinit(io);
    _ = try s.shells.startInSession(io, t.ctx.env, t.ctx.root, &.{ "/bin/sh", "-c", "echo first; sleep 30 &" }, t.ctx.session.dir_path);
    for (0..500) |_| {
        if (s.shells.jobs.items[0].exited.load(.acquire)) break;
        try io.sleep(.fromMilliseconds(10), .awake);
    } else return error.JobStillRunning;
    try std.testing.expectEqual(@as(usize, 1), s.resetSession(io));
}

test "R27: a job started after resetSession leaves the logs of earlier jobs alone" {
    const t = try registry.TestEnv.init(32768);
    defer t.deinit();
    const io = t.ctx.io;
    var s = State.init(std.testing.allocator);
    defer s.deinit(io);
    const dir = t.ctx.session.dir_path;
    const first = try s.shells.startInSession(io, t.ctx.env, t.ctx.root, &.{ "/bin/sh", "-c", "echo first" }, dir);
    try s.shells.stop(io, first);
    const log = try std.fs.path.join(t.ctx.arena, &.{ dir, "blobs/job-1.log" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = log, .data = "first\n" });
    _ = s.resetSession(io);
    const second = try s.shells.startInSession(io, t.ctx.env, t.ctx.root, &.{ "/bin/sh", "-c", "echo second" }, dir);
    try std.testing.expectEqualStrings("first\n", try std.Io.Dir.cwd().readFileAlloc(io, log, t.ctx.arena, .limited(64)));
    try std.testing.expectEqual(first + 1, second);
    // The old id is as unknown as any other, also through the tool.
    t.ctx.shells = &s.shells;
    const reg = Registry.init(&.{shell_tool.tool});
    for ([_][]const u8{ "{\"action\":\"status\",\"id\":1}", "{\"action\":\"stop\",\"id\":1}" }) |args| {
        const r = reg.execute(&t.ctx, .{ .id = "1", .name = "shell", .args_json = args });
        try std.testing.expectEqualStrings("no background job with id 1", r.content);
    }
}

test "builtin list hides web_search and includes core tools" {
    const cfg: config.Config = .{};
    const list = builtin(&cfg);
    var names: [32][]const u8 = undefined;
    for (list, 0..) |t, i| names[i] = t.name;
    for ([_][]const u8{ "read", "write", "edit", "apply_patch", "glob", "grep", "shell", "web_fetch", "todo", "question", "read_tool_result", "skill" }) |want| {
        var found = false;
        for (names[0..list.len]) |n| found = found or std.mem.eql(u8, n, want);
        try std.testing.expect(found);
    }
    for (names[0..list.len]) |n| try std.testing.expect(!std.mem.eql(u8, n, "web_search"));
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("tool.zig");
    _ = @import("summary.zig");
    _ = @import("summary_test.zig");
    _ = @import("registry.zig");
    _ = @import("offered.zig");
    _ = @import("meta_tools.zig");
    _ = @import("read_tracker.zig");
    _ = @import("edit_apply.zig");
    _ = @import("file_tools.zig");
    _ = @import("state_guard.zig");
    _ = @import("targets.zig");
    _ = @import("command_reads.zig");
    _ = @import("git_files.zig");
    _ = @import("real_shell_test.zig");
    _ = @import("file_list.zig");
    _ = @import("patch.zig");
    _ = @import("diagnose.zig");
    _ = @import("preview.zig");
    _ = @import("shell_jobs.zig");
    _ = @import("shell_tool.zig");
    _ = @import("web_tools.zig");
    _ = @import("fetch_jobs.zig");
    _ = @import("html_md.zig");
    _ = @import("skill_tool.zig");
    _ = @import("search_tools.zig");
    _ = @import("search/ignore.zig");
    _ = @import("search/walk.zig");
    _ = @import("search/search_fuzz.zig");
    _ = @import("mcp_tools.zig");
    _ = @import("mcp_targets.zig");
    _ = @import("mcp_tools_test.zig");
}
