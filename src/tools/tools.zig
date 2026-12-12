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
pub const search_tools = @import("search_tools.zig");
pub const shell_tool = @import("shell_tool.zig");
pub const web_tools = @import("web_tools.zig");
pub const html_md = @import("html_md.zig");

pub const Context = tool.Context;
pub const Asker = tool.Asker;
pub const Output = tool.Output;
pub const Tool = tool.Tool;
pub const TodoList = tool.TodoList;
pub const ReadTracker = tool.ReadTracker;
pub const ShellJobs = tool.ShellJobs;
pub const FetchJobs = tool.FetchJobs;
pub const decodeArgs = tool.decodeArgs;
pub const Registry = registry.Registry;
pub const outputHandle = registry.outputHandle;

/// Per-session tool state shared by every call: what the model has read, its todo list,
/// and its background shell jobs.
pub const State = struct {
    reads: ReadTracker,
    todos: TodoList,
    shells: ShellJobs,
    fetches: FetchJobs,

    pub fn init(gpa: std.mem.Allocator) State {
        return .{
            .reads = ReadTracker.init(gpa),
            .todos = .{ .arena = std.heap.ArenaAllocator.init(gpa) },
            .shells = ShellJobs.init(gpa),
            .fetches = FetchJobs.init(gpa),
        };
    }

    /// Forgets what belongs to one session: files read, todos, and background jobs, which
    /// are killed. Returns how many of those were still running.
    pub fn resetSession(self: *State, io: std.Io) usize {
        const gpa = self.shells.gpa;
        var running: usize = 0;
        for (self.shells.jobs.items) |job| running += @intFromBool(!job.exited.load(.acquire));
        self.shells.deinit(io);
        self.shells = ShellJobs.init(gpa);
        self.reads.deinit();
        self.reads = ReadTracker.init(gpa);
        self.todos.items = .empty;
        _ = self.todos.arena.reset(.free_all);
        return running;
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

const builtin_list = file_tools.list ++ search_tools.list ++ [_]Tool{ shell_tool.tool, web_tools.web_fetch } ++ meta_tools.list;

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
    const pid = s.shells.jobs.items[0].pid;
    try std.testing.expectEqual(@as(usize, 1), s.resetSession(io));
    try std.testing.expectEqual(@as(usize, 0), s.todos.items.items.len);
    try std.testing.expectError(error.NotRead, s.reads.check(io, "/x"));
    try std.testing.expectError(error.ProcessNotFound, std.posix.kill(pid, @fromBackingInt(@intCast(0))));
    try std.testing.expectEqual(@as(usize, 0), s.resetSession(io));
}

test "builtin list hides web_search and includes core tools" {
    const cfg: config.Config = .{};
    const list = builtin(&cfg);
    var names: [32][]const u8 = undefined;
    for (list, 0..) |t, i| names[i] = t.name;
    for ([_][]const u8{ "read", "write", "edit", "apply_patch", "glob", "grep", "shell", "web_fetch", "todo", "question", "read_tool_result" }) |want| {
        var found = false;
        for (names[0..list.len]) |n| found = found or std.mem.eql(u8, n, want);
        try std.testing.expect(found);
    }
    for (names[0..list.len]) |n| try std.testing.expect(!std.mem.eql(u8, n, "web_search"));
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("tool.zig");
    _ = @import("registry.zig");
    _ = @import("meta_tools.zig");
    _ = @import("read_tracker.zig");
    _ = @import("edit_apply.zig");
    _ = @import("file_tools.zig");
    _ = @import("state_guard.zig");
    _ = @import("patch.zig");
    _ = @import("preview.zig");
    _ = @import("shell_jobs.zig");
    _ = @import("shell_tool.zig");
    _ = @import("web_tools.zig");
    _ = @import("fetch_jobs.zig");
    _ = @import("html_md.zig");
    _ = @import("search_tools.zig");
    _ = @import("search/regex.zig");
    _ = @import("search/wildmatch.zig");
    _ = @import("search/ignore.zig");
    _ = @import("search/walk.zig");
    _ = @import("search/search_fuzz.zig");
}
