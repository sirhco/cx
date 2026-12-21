//! Where agents come from (M3b R3–R5, R9). Later sources win: the built-ins, the user's
//! config, `~/.cx/agents/*.md`, then the project's `.cx/agents/*.md` and `.claude/agents/*.md`,
//! which can only add. Also: the lines about what was skipped, and which agent a conversation
//! starts with.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const config = @import("../config/config.zig");
const gateway = @import("../gateway/gateway.zig");
const permissions = @import("../permissions/permissions.zig");
const defs = @import("defs.zig");
const frontmatter = @import("frontmatter.zig");
const Agent = defs.Agent;

/// R35: agent files in all, the user's counted first.
pub const max_files = 200;
/// R35: per agent file.
pub const max_file_bytes = 64 * 1024;
/// R5: lines at session start.
pub const max_start_lines = 10;
/// Names read from one folder at most, before the 200-file cap.
const max_listed = 4096;

pub const outside_text = "links to a place outside the project";
pub const too_large_text = "the file is over 64 KiB";
pub const reuse_text = "a project agent cannot replace one that exists";

/// A definition that is not used (R5).
pub const Skipped = struct { source: []const u8, name: []const u8 = "", reason: []const u8 };

pub const Set = struct {
    arena: std.heap.ArenaAllocator,
    agents: []const Agent,
    skipped: []const Skipped = &.{},
    notes: []const []const u8 = &.{},

    /// Only the built-ins: before `find` ran.
    pub fn builtinsOnly(gpa: std.mem.Allocator) Set {
        return .{ .arena = .init(gpa), .agents = &defs.builtins };
    }

    pub fn deinit(self: *Set) void {
        self.arena.deinit();
    }

    pub fn get(self: *const Set, name: []const u8) ?*const Agent {
        for (self.agents) |*x| if (std.mem.eql(u8, x.name, name)) return x;
        return null;
    }

    /// R9: an agent that may be the primary one, hidden ones too.
    pub fn primary(self: *const Set, name: []const u8) ?*const Agent {
        const x = self.get(name) orelse return null;
        return if (x.usableAsPrimary()) x else null;
    }

    /// R5: said once at session start: a line per skip, then the notes; at most 10, then
    /// how many more there are.
    pub fn startLines(self: *const Set, a: std.mem.Allocator) error{OutOfMemory}![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (self.skipped) |s| try out.append(a, try skipLine(a, s));
        try out.appendSlice(a, self.notes);
        if (out.items.len <= max_start_lines) return out.items;
        const more = out.items.len - max_start_lines;
        out.items.len = max_start_lines;
        try out.append(a, try std.fmt.allocPrint(a, "… {d} more (cx agent list)", .{more}));
        return out.items;
    }
};

pub fn skipLine(a: std.mem.Allocator, s: Skipped) error{OutOfMemory}![]const u8 {
    if (s.name.len == 0) return std.fmt.allocPrint(a, "{s} skipped: {s}", .{ s.source, s.reason });
    return std.fmt.allocPrint(a, "agent {s} in {s} skipped: {s}", .{ s.name, s.source, s.reason });
}

/// R3–R5: every agent the user and the project define, over the built-ins. Reads files: never
/// before the first paint.
pub fn find(gpa: std.mem.Allocator, io: std.Io, home: []const u8, root: []const u8, user: config.agent_rules.UserAgents, cfg: *const config.Config) error{ OutOfMemory, Canceled }!Set {
    var set: Set = .{ .arena = .init(gpa), .agents = &.{} };
    errdefer set.arena.deinit();
    var f: Found = .{ .a = set.arena.allocator(), .io = io, .cfg = cfg };
    const a = f.a;
    try f.agents.appendSlice(a, &defs.builtins);
    for (user.entries) |e| try f.user(e);
    for (user.bad) |b| try f.skip(b.source, b.name, b.reason);
    if (user.left_out > 0) try f.note("more than 200 agents in the user's config; {d} left out", .{user.left_out});
    const user_folder = try std.fs.path.join(a, &.{ home, "agents" });
    try f.folder(user_folder, "~/.cx/agents", null);
    const real_root = try realPath(a, io, root) orelse root;
    const project_folder = try std.fs.path.join(a, &.{ root, ".cx", "agents" });
    // C1 R26: with the project at `$HOME`, `.cx/agents` is the user's folder, read just above.
    if (!try sameFolder(a, io, user_folder, project_folder)) try f.folder(project_folder, ".cx/agents", real_root);
    try f.folder(try std.fs.path.join(a, &.{ root, ".claude", "agents" }), ".claude/agents", real_root);
    if (f.left_out > 0) try f.note("more than 200 agent files; {d} left out", .{f.left_out});
    try f.checkModels();
    // C1 R16: an agent's absolute patterns also match the real spelling of their folder.
    for (f.agents.items) |*x| x.rules = try permissions.resolveRules(a, io, x.rules);
    set.agents = f.agents.items;
    set.skipped = f.skipped.items;
    set.notes = f.notes.items;
    return set;
}

const Found = struct {
    a: std.mem.Allocator,
    io: std.Io,
    cfg: *const config.Config,
    agents: std.ArrayList(Agent) = .empty,
    skipped: std.ArrayList(Skipped) = .empty,
    notes: std.ArrayList([]const u8) = .empty,
    files: usize = 0,
    left_out: usize = 0,

    fn note(f: *Found, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!void {
        try f.notes.append(f.a, try std.fmt.allocPrint(f.a, fmt, args));
    }

    fn skip(f: *Found, source: []const u8, name: []const u8, reason: []const u8) error{OutOfMemory}!void {
        try f.skipped.append(f.a, .{ .source = source, .name = defs.shown(try shared.sanitize.line(f.a, name)), .reason = reason });
    }

    fn index(f: *Found, name: []const u8) ?usize {
        for (f.agents.items, 0..) |x, i| if (std.mem.eql(u8, x.name, name)) return i;
        return null;
    }

    /// A user's definition: overrides the agent of its name, or adds one.
    fn user(f: *Found, def: defs.Def) error{OutOfMemory}!void {
        const at = f.index(def.name) orelse return f.put(def, null, null);
        const old = &f.agents.items[at];
        if (old.mode == .internal) return f.internal(old, def);
        return f.put(def, old.*, at);
    }

    /// A project's definition: only adds (R3).
    fn project(f: *Found, def: defs.Def) error{OutOfMemory}!void {
        if (f.index(def.name) != null) return f.skip(def.source, def.name, reuse_text);
        return f.put(def, null, null);
    }

    fn put(f: *Found, def: defs.Def, base: ?Agent, at: ?usize) error{OutOfMemory}!void {
        const r = switch (try defs.build(f.a, def, base)) {
            .bad => |why| return f.skip(def.source, def.name, why),
            .ok => |r| r,
        };
        for (r.dropped) |d| try f.note("agent {s} in {s}: {s} has no cx tool; dropped", .{ r.agent.name, def.source, defs.shown(try shared.sanitize.line(f.a, d)) });
        if (at) |i| f.agents.items[i] = r.agent else try f.agents.append(f.a, r.agent);
    }

    /// R3, R13: `title` takes `disable`; `compaction` takes nothing. The rest is noted.
    fn internal(f: *Found, old: *Agent, def: defs.Def) error{OutOfMemory}!void {
        const title = std.mem.eql(u8, old.name, "title");
        var ignored: std.ArrayList(u8) = .empty;
        var prompt_named = false;
        for (def.keys) |k| {
            if (std.mem.eql(u8, k, "name") or (title and std.mem.eql(u8, k, "disable"))) continue;
            prompt_named = prompt_named or std.mem.eql(u8, k, "prompt");
            if (ignored.items.len > 0) try ignored.appendSlice(f.a, ", ");
            try ignored.appendSlice(f.a, try shared.sanitize.line(f.a, k));
        }
        // A file's body is its prompt.
        if (!prompt_named) if (def.prompt) |p| if (std.mem.trim(u8, p, " \t\r\n").len > 0) {
            if (ignored.items.len > 0) try ignored.appendSlice(f.a, ", ");
            try ignored.appendSlice(f.a, "prompt");
        };
        if (title) if (def.disable) |d| {
            old.disabled = d;
        };
        if (ignored.items.len > 0) try f.note("agent {s} in {s}: ignored {s} ({s})", .{ old.name, def.source, ignored.items, if (title) "title takes only disable" else "compaction cannot be changed" });
    }

    /// The `*.md` files directly in `path`, by name. `inside`: the real project root that a
    /// project file must resolve in.
    fn folder(f: *Found, path: []const u8, shown: []const u8, inside: ?[]const u8) error{ OutOfMemory, Canceled }!void {
        const a = f.a;
        var dir = std.Io.Dir.cwd().openDir(f.io, path, .{ .iterate = true }) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            error.FileNotFound, error.NotDir => return,
            else => return f.note("{s}: cannot be read ({t})", .{ shown, e }),
        };
        defer dir.close(f.io);
        var names: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (true) {
            const entry = it.next(f.io) catch |e| switch (e) {
                error.Canceled => return error.Canceled,
                else => break,
            } orelse break;
            if (names.items.len == max_listed) break;
            if (entry.name.len <= 3 or entry.name[0] == '.' or !std.mem.endsWith(u8, entry.name, ".md")) continue;
            switch (entry.kind) {
                .file, .sym_link, .unknown => {},
                else => continue,
            }
            try names.append(a, try a.dupe(u8, entry.name));
        }
        std.mem.sort([]const u8, names.items, {}, struct {
            fn lt(_: void, l: []const u8, r: []const u8) bool {
                return std.mem.order(u8, l, r) == .lt;
            }
        }.lt);
        for (names.items) |name| {
            if (f.files == max_files) {
                f.left_out += 1;
                continue;
            }
            f.files += 1;
            const source = try std.fmt.allocPrint(a, "{s}/{s}", .{ shown, try shared.sanitize.line(a, name) });
            try f.one(try std.fs.path.join(a, &.{ path, name }), source, name[0 .. name.len - 3], inside);
        }
    }

    fn one(f: *Found, path: []const u8, source: []const u8, stem: []const u8, inside: ?[]const u8) error{ OutOfMemory, Canceled }!void {
        var read_path = path;
        if (inside) |root| {
            const real = try realPath(f.a, f.io, path) orelse return;
            if (!below(real, root)) return f.skip(source, stem, outside_text);
            // Read what was checked, not the link again.
            read_path = real;
        }
        const text = shared.regular_file.readAlloc(f.io, read_path, f.a, max_file_bytes + 1) catch |e| {
            if (e == error.Canceled) return error.Canceled;
            if (e == error.OutOfMemory) return error.OutOfMemory;
            if (e == error.IsDir) return;
            const reason = switch (e) {
                error.StreamTooLong => too_large_text,
                error.NotRegularFile => "not a regular file",
                else => try std.fmt.allocPrint(f.a, "cannot be read ({t})", .{e}),
            };
            return f.skip(source, stem, reason);
        };
        const def = switch (try frontmatter.parse(f.a, text, stem, source)) {
            .bad => |why| return f.skip(source, stem, why),
            .ok => |d| d,
        };
        if (inside == null) try f.user(def) else try f.project(def);
        if (inside != null) if (f.index(def.name)) |i| {
            const x = &f.agents.items[i];
            if (std.mem.eql(u8, x.source, source)) {
                x.prompt_source = .project;
                x.prompt_path = source;
            }
        };
    }

    /// R5: a model that is not `provider/model` of a provider cx knows becomes the
    /// conversation's, with a note. ML R14: `vertex/<m>` is kept as `google-cloud/<m>`, from
    /// config `agent.*.model` and from front matter alike.
    fn checkModels(f: *Found) error{OutOfMemory}!void {
        for (f.agents.items) |*x| if (x.model) |m| {
            const ref = try gateway.models.canonicalRef(f.a, m);
            if (known(f.cfg, ref)) {
                x.model = ref;
                continue;
            }
            try f.note("agent {s}: model \"{s}\" is not one cx knows; it uses the conversation's model", .{ x.name, defs.shown(try shared.sanitize.line(f.a, m)) });
            x.model = null;
        };
    }
};

fn known(cfg: *const config.Config, m: []const u8) bool {
    const ref = gateway.models.splitRef(m) catch return false;
    _ = gateway.providers.resolve(ref.provider, ref.model, cfg.provider.map.get(ref.provider)) catch return false;
    return true;
}

/// R9's result: the agent, and what to say about the names that could not be used.
pub const Chosen = struct {
    agent: *const Agent,
    /// `--agent` named no agent that can be the primary one.
    refused: ?[]const u8 = null,
    /// The recorded agent or `default_agent` cannot be used; `build` is.
    fell_back: ?[]const u8 = null,
};

/// R9: `given` (`--agent`), then `recorded` (the session's, when resuming), then
/// `default_agent`, then `build`.
pub fn choose(set: *const Set, given: ?[]const u8, recorded: []const u8, default_agent: ?[]const u8) Chosen {
    var out: Chosen = .{ .agent = set.get("build").? };
    if (given) |g| {
        if (set.primary(g)) |x| return .{ .agent = x };
        out.refused = g;
    }
    const next: ?[]const u8 = if (recorded.len > 0) recorded else default_agent;
    if (next) |n| {
        if (set.primary(n)) |x| out.agent = x else out.fell_back = n;
    }
    return out;
}

/// C1 R10 (D2): the model a conversation starts on. `--model`; the model of the agent that
/// `--agent` named, unless it was refused; the session's recorded model (empty: none); the model
/// of the agent in effect without `--agent` (the session's, else `default_agent`); then
/// `fallback` (`model` in config, then `CX_MODEL`). Null: none.
pub fn startModel(set: *const Set, model_flag: ?[]const u8, given: ?[]const u8, recorded_agent: []const u8, recorded_model: []const u8, default_agent: ?[]const u8, fallback: ?[]const u8) ?[]const u8 {
    if (model_flag) |m| return m;
    if (given) |g| if (set.primary(g)) |x| if (x.model) |m| return m;
    if (recorded_model.len > 0) return recorded_model;
    if (choose(set, null, recorded_agent, default_agent).agent.model) |m| return m;
    return fallback;
}

fn shownName(a: std.mem.Allocator, name: []const u8) error{OutOfMemory}![]const u8 {
    return defs.shown(try shared.sanitize.line(a, name));
}

pub fn refusedText(a: std.mem.Allocator, name: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(a, "no primary agent named \"{s}\"; /agent lists them", .{try shownName(a, name)});
}

pub fn refusedCliText(a: std.mem.Allocator, name: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(a, "no primary agent named \"{s}\" (cx agent list shows them)", .{try shownName(a, name)});
}

pub fn fellBackText(a: std.mem.Allocator, name: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(a, "agent \"{s}\" is not available; using build", .{try shownName(a, name)});
}

fn realPath(a: std.mem.Allocator, io: std.Io, path: []const u8) error{ OutOfMemory, Canceled }!?[]const u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(io, path, a) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        else => null,
    };
}

/// C1 R26: both exist and have one real path.
fn sameFolder(a: std.mem.Allocator, io: std.Io, x: []const u8, y: []const u8) error{ OutOfMemory, Canceled }!bool {
    const rx = try realPath(a, io, x) orelse return false;
    const ry = try realPath(a, io, y) orelse return false;
    return std.mem.eql(u8, rx, ry);
}

fn below(path: []const u8, folder_: []const u8) bool {
    return std.mem.startsWith(u8, path, folder_) and (path.len == folder_.len or path[folder_.len] == '/');
}

const test_io = std.testing.io;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    base: []const u8,
    home: []const u8,
    root: []const u8,

    fn init() !Fixture {
        var f: Fixture = .{ .tmp = std.testing.tmpDir(.{}), .arena = .init(std.testing.allocator), .base = "", .home = "", .root = "" };
        try f.tmp.dir.createDirPath(test_io, "home/agents");
        try f.tmp.dir.createDirPath(test_io, "repo/.git");
        const a = f.arena.allocator();
        f.base = try f.tmp.dir.realPathFileAlloc(test_io, ".", a);
        f.home = try std.fs.path.join(a, &.{ f.base, "home" });
        f.root = try std.fs.path.join(a, &.{ f.base, "repo" });
        return f;
    }
    fn deinit(f: *Fixture) void {
        f.arena.deinit();
        f.tmp.cleanup();
    }
    fn write(f: *Fixture, rel: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(rel)) |d| try f.tmp.dir.createDirPath(test_io, d);
        try f.tmp.dir.writeFile(test_io, .{ .sub_path = rel, .data = data });
    }
    fn find_(f: *Fixture, user: config.agent_rules.UserAgents, cfg: *const config.Config) !Set {
        return find(std.testing.allocator, test_io, f.home, f.root, user, cfg);
    }
};

fn hasLine(lines: []const []const u8, want: []const u8) !void {
    for (lines) |l| if (std.mem.eql(u8, l, want)) return;
    for (lines) |l| std.debug.print("  {s}\n", .{l});
    std.debug.print("missing: {s}\n", .{want});
    return error.Missing;
}

test "M3b R3: built-ins, then the user's config, then user files, then project files that only add" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("home/agents/rev.md", "---\ndescription: Reviews from a file\n---\nUser prompt.\n");
    try f.write("home/agents/explore.md", "---\nsteps: 7\n---\n");
    try f.write("repo/.cx/agents/foo.md", "---\ndescription: Foo\nmode: primary\n---\nProject prompt.\n");
    try f.write("repo/.cx/agents/plan.md", "---\ndescription: Not the plan\n---\n");
    try f.write("repo/.claude/agents/foo.md", "---\ndescription: Second foo\n---\n");
    try f.write("repo/.claude/agents/bar.md", "---\nname: bar\ndescription: Bar\ntools: Read, NotebookEdit\n---\n");
    try f.write("repo/.cx/agents/notes.txt", "not an agent");
    const cfg: config.Config = .{};
    var set = try f.find_(.{ .entries = &.{
        .{ .name = "plan", .source = "~/.cx/config.jsonc", .tools = &.{ "read", "Task(general)" } },
        .{ .name = "rev", .source = "~/.cx/config.jsonc", .description = "Reviews", .prompt = "Config prompt.", .model = "inherit" },
    } }, &cfg);
    defer set.deinit();
    var names: std.ArrayList(u8) = .empty;
    defer names.deinit(std.testing.allocator);
    for (set.agents) |x| try names.print(std.testing.allocator, "{s} ", .{x.name});
    try std.testing.expectEqualStrings("build plan explore general title compaction rev foo bar ", names.items);
    const plan = set.get("plan").?;
    try std.testing.expectEqualStrings(defs.builtins[1].description, plan.description);
    try std.testing.expect(plan.tools.mayStart("general") and !plan.tools.offers("grep"));
    try std.testing.expectEqualStrings("~/.cx/config.jsonc", plan.source);
    try std.testing.expectEqualStrings("built-in", plan.overrides.?);
    const rev = set.get("rev").?;
    try std.testing.expectEqualStrings("Reviews from a file", rev.description);
    try std.testing.expectEqualStrings("User prompt.\n", rev.prompt);
    try std.testing.expectEqualStrings("~/.cx/agents/rev.md", rev.source);
    try std.testing.expectEqualStrings("~/.cx/config.jsonc", rev.overrides.?);
    try std.testing.expectEqual(defs.PromptSource.user, rev.prompt_source);
    try std.testing.expectEqual(@as(?u32, 7), set.get("explore").?.steps);
    try std.testing.expectEqualStrings(defs.explore_prompt, set.get("explore").?.prompt);
    const foo = set.get("foo").?;
    try std.testing.expectEqualStrings("Foo", foo.description);
    try std.testing.expectEqual(defs.PromptSource.project, foo.prompt_source);
    try std.testing.expectEqualStrings(".cx/agents/foo.md", foo.prompt_path);
    try std.testing.expectEqualStrings(".cx/agents/foo.md", foo.source);
    var lines_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer lines_arena.deinit();
    const lines = try set.startLines(lines_arena.allocator());
    try hasLine(lines, "agent plan in .cx/agents/plan.md skipped: a project agent cannot replace one that exists");
    try hasLine(lines, "agent foo in .claude/agents/foo.md skipped: a project agent cannot replace one that exists");
    try hasLine(lines, "agent bar in .claude/agents/bar.md: NotebookEdit has no cx tool; dropped");
    try std.testing.expectEqual(@as(usize, 3), lines.len);
}

test "M3b R3, R13: title takes only disable, compaction nothing; both are noted" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("home/agents/compaction.md", "---\ndescription: Mine\n---\nSummarize.\n");
    const cfg: config.Config = .{};
    var set = try f.find_(.{ .entries = &.{
        .{ .name = "title", .source = "CX_CONFIG_CONTENT", .disable = true, .model = "x/y", .keys = &.{ "disable", "model" } },
    } }, &cfg);
    defer set.deinit();
    try std.testing.expect(set.get("title").?.disabled);
    try std.testing.expectEqual(null, set.get("title").?.model);
    try std.testing.expectEqualStrings("built-in", set.get("compaction").?.source);
    try std.testing.expectEqualStrings("", set.get("compaction").?.prompt);
    try hasLine(set.notes, "agent title in CX_CONFIG_CONTENT: ignored model (title takes only disable)");
    try hasLine(set.notes, "agent compaction in ~/.cx/agents/compaction.md: ignored description, prompt (compaction cannot be changed)");
}

test "M3b R4, R5: what is skipped, and why" {
    var f = try Fixture.init();
    defer f.deinit();
    const big: [max_file_bytes + 1]u8 = @splat('x');
    try f.write("repo/.cx/agents/big.md", &big);
    // 26 bytes of front matter: the file is exactly 64 KiB.
    const fits = "---\ndescription: Fits\n---\n" ++ @as([max_file_bytes - 26]u8, @splat('y'));
    try f.write("repo/.cx/agents/fits.md", fits);
    try f.write("outside.md", "---\ndescription: Outside\n---\n");
    try f.tmp.dir.symLink(test_io, "../../../outside.md", "repo/.cx/agents/out.md", .{});
    try f.tmp.dir.symLink(test_io, "../../outside.md", "home/agents/mine.md", .{});
    try f.write("repo/.cx/agents/new.md", "---\ntools: Read\n---\n");
    try f.write("repo/.cx/agents/odd.md", "---\ndescription: Odd\ntools: Frobnicate\n---\n");
    try f.write("repo/.cx/agents/sonnet.md", "---\ndescription: S\nmodel: sonnet\n---\n");
    try f.write("repo/.cx/agents/known.md", "---\ndescription: K\nmodel: fake/m\n---\n");
    try f.write("repo/.cx/agents/nofront.md", "just text");
    const cfg: config.Config = .{};
    var set = try f.find_(.{ .bad = &.{.{ .name = "a1", .source = "~/.cx/config.jsonc", .reason = "description must be a string" }} }, &cfg);
    defer set.deinit();
    try std.testing.expect(set.get("fits") != null);
    try std.testing.expect(set.get("mine") != null); // a user's file may link anywhere
    try std.testing.expect(set.get("out") == null and set.get("big") == null and set.get("new") == null and set.get("odd") == null);
    try std.testing.expectEqual(null, set.get("sonnet").?.model);
    try std.testing.expectEqualStrings("fake/m", set.get("known").?.model.?);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const lines = try set.startLines(arena.allocator());
    try hasLine(lines, "agent a1 in ~/.cx/config.jsonc skipped: description must be a string");
    try hasLine(lines, "agent big in .cx/agents/big.md skipped: the file is over 64 KiB");
    try hasLine(lines, "agent out in .cx/agents/out.md skipped: links to a place outside the project");
    try hasLine(lines, "agent new in .cx/agents/new.md skipped: a new agent needs a description");
    try hasLine(lines, "agent odd in .cx/agents/odd.md skipped: tool \"Frobnicate\" is not one cx knows");
    try hasLine(lines, "agent nofront in .cx/agents/nofront.md skipped: no front matter (a --- block at the top)");
    try hasLine(lines, "agent sonnet: model \"sonnet\" is not one cx knows; it uses the conversation's model");
}

test "M3b R4, R35: 200 agent files, the user's first; the rest are counted" {
    var f = try Fixture.init();
    defer f.deinit();
    var buf: [64]u8 = undefined;
    for (0..150) |i| try f.write(try std.fmt.bufPrint(&buf, "home/agents/u{d:0>3}.md", .{i}), "---\ndescription: U\n---\n");
    for (0..51) |i| try f.write(try std.fmt.bufPrint(&buf, "repo/.cx/agents/p{d:0>3}.md", .{i}), "---\ndescription: P\n---\n");
    const cfg: config.Config = .{};
    var set = try f.find_(.{}, &cfg);
    defer set.deinit();
    try std.testing.expectEqual(@as(usize, defs.builtins.len + 200), set.agents.len);
    try std.testing.expect(set.get("p049") != null and set.get("p050") == null);
    try hasLine(set.notes, "more than 200 agent files; 1 left out");
}

test "M3b R5: at most 10 lines at start, then how many more" {
    var f = try Fixture.init();
    defer f.deinit();
    const cfg: config.Config = .{};
    var bad: [12]config.agent_rules.Bad = undefined;
    var buf: [12][8]u8 = undefined;
    for (&bad, 0..) |*b, i| b.* = .{ .name = try std.fmt.bufPrint(&buf[i], "b{d}", .{i}), .source = "~/.cx/config.jsonc", .reason = "r" };
    var set = try f.find_(.{ .bad = &bad }, &cfg);
    defer set.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const lines = try set.startLines(arena.allocator());
    try std.testing.expectEqual(@as(usize, 11), lines.len);
    try std.testing.expectEqualStrings("agent b9 in ~/.cx/config.jsonc skipped: r", lines[9]);
    try std.testing.expectEqualStrings("… 2 more (cx agent list)", lines[10]);
}

fn expectOptStr(want: ?[]const u8, got: ?[]const u8) !void {
    if (want) |w| try std.testing.expectEqualStrings(w, got orelse return error.TestExpectedEqual) else try std.testing.expect(got == null);
}

test "M3b R9, R13: the choice of the primary agent, and its texts" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("home/agents/both.md", "---\ndescription: B\nmode: all\nhidden: true\n---\n");
    const cfg: config.Config = .{};
    var set = try f.find_(.{}, &cfg);
    defer set.deinit();
    const C = struct { ?[]const u8, []const u8, ?[]const u8, []const u8, ?[]const u8, ?[]const u8 };
    for ([_]C{
        .{ null, "", null, "build", null, null },
        .{ "plan", "both", "both", "plan", null, null },
        .{ null, "both", "plan", "both", null, null },
        .{ null, "", "plan", "plan", null, null },
        .{ "explore", "", null, "build", "explore", null },
        .{ "title", "plan", null, "plan", "title", null },
        .{ "compaction", "", null, "build", "compaction", null },
        .{ null, "explore", "plan", "build", null, "explore" },
        .{ null, "gone", null, "build", null, "gone" },
        .{ null, "", "nope", "build", null, "nope" },
    }) |c| {
        const got = choose(&set, c[0], c[1], c[2]);
        try std.testing.expectEqualStrings(c[3], got.agent.name);
        try expectOptStr(c[4], got.refused);
        try expectOptStr(c[5], got.fell_back);
    }
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("no primary agent named \"nope\"; /agent lists them", try refusedText(a, "nope"));
    try std.testing.expect(std.mem.indexOfScalar(u8, try refusedText(a, "x\x1by"), 0x1b) == null);
    try std.testing.expectEqualStrings("no primary agent named \"explore\" (cx agent list shows them)", try refusedCliText(a, "explore"));
    try std.testing.expectEqualStrings("agent \"gone\" is not available; using build", try fellBackText(a, "gone"));
}

test "C1 R26: with the project at $HOME, .cx/agents is ~/.cx/agents and is read once, as the user's" {
    var f = try Fixture.init();
    defer f.deinit();
    var buf: [64]u8 = undefined;
    // 150 files: read twice they would count 300 toward the cap of 200.
    for (0..150) |i| try f.write(try std.fmt.bufPrint(&buf, ".cx/agents/a{d:0>3}.md", .{i}), "---\ndescription: A\nmode: primary\n---\nPrompt.\n");
    const home = try std.fs.path.join(f.arena.allocator(), &.{ f.base, ".cx" });
    const cfg: config.Config = .{};
    var set = try find(std.testing.allocator, test_io, home, f.base, .{}, &cfg);
    defer set.deinit();
    try std.testing.expectEqual(@as(usize, defs.builtins.len + 150), set.agents.len);
    try std.testing.expectEqual(@as(usize, 0), set.skipped.len);
    try std.testing.expectEqual(@as(usize, 0), set.notes.len);
    const x = set.get("a000").?;
    try std.testing.expectEqualStrings("~/.cx/agents/a000.md", x.source);
    try std.testing.expectEqual(defs.PromptSource.user, x.prompt_source);
}

test "C1 R10: the start model: --model, --agent's, the session's, the agent in effect, then the fallback" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("home/agents/rev.md", "---\ndescription: R\nmode: primary\nmodel: fake/a\n---\n");
    try f.write("home/agents/bare.md", "---\ndescription: B\nmode: primary\n---\n");
    const cfg: config.Config = .{};
    var set = try f.find_(.{}, &cfg);
    defer set.deinit();
    const C = struct { flag: ?[]const u8, given: ?[]const u8, rec_agent: []const u8, rec_model: []const u8, default: ?[]const u8, fallback: ?[]const u8, want: ?[]const u8 };
    for ([_]C{
        .{ .flag = "fake/x", .given = "rev", .rec_agent = "", .rec_model = "fake/s", .default = null, .fallback = "fake/cfg", .want = "fake/x" },
        .{ .flag = null, .given = "rev", .rec_agent = "", .rec_model = "fake/s", .default = null, .fallback = "fake/cfg", .want = "fake/a" },
        .{ .flag = null, .given = "bare", .rec_agent = "rev", .rec_model = "fake/s", .default = null, .fallback = "fake/cfg", .want = "fake/s" },
        .{ .flag = null, .given = "explore", .rec_agent = "", .rec_model = "fake/s", .default = null, .fallback = "fake/cfg", .want = "fake/s" },
        .{ .flag = null, .given = null, .rec_agent = "rev", .rec_model = "fake/s", .default = null, .fallback = "fake/cfg", .want = "fake/s" },
        .{ .flag = null, .given = null, .rec_agent = "rev", .rec_model = "", .default = null, .fallback = "fake/cfg", .want = "fake/a" },
        .{ .flag = null, .given = "bare", .rec_agent = "", .rec_model = "", .default = "rev", .fallback = "fake/cfg", .want = "fake/a" },
        .{ .flag = null, .given = null, .rec_agent = "", .rec_model = "", .default = null, .fallback = "fake/cfg", .want = "fake/cfg" },
        .{ .flag = null, .given = null, .rec_agent = "", .rec_model = "", .default = null, .fallback = null, .want = null },
    }) |c| try expectOptStr(c.want, startModel(&set, c.flag, c.given, c.rec_agent, c.rec_model, c.default, c.fallback));
}

test "C1 R16: an agent's absolute rule pattern gets the real spelling of its folder" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.write("real/x", "");
    try f.tmp.dir.symLink(test_io, "real", "link", .{});
    const link_x = try std.fs.path.join(a, &.{ f.base, "link", "x" });
    const real_x = try std.fs.path.join(a, &.{ f.base, "real", "x" });
    try f.write("repo/.cx/agents/rev.md", try std.fmt.allocPrint(a, "---\ndescription: Reviews\npermissions: [{{\"tool\":\"edit\",\"pattern\":\"{s}\",\"action\":\"deny\"}}]\n---\n", .{link_x}));
    const cfg: config.Config = .{};
    var set = try f.find_(.{}, &cfg);
    defer set.deinit();
    const rules = set.get("rev").?.rules;
    try std.testing.expectEqual(@as(usize, 1), rules.len);
    try std.testing.expectEqualStrings(link_x, rules[0].pattern.?);
    try std.testing.expectEqualStrings(real_x, rules[0].real_pattern.?);
}

test "ML R14: an agent's vertex/<m> is google-cloud/<m>, a model cx knows, from a file and from config" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("repo/.cx/agents/vx.md", "---\ndescription: V\nmodel: vertex/gemini-2.5-pro\n---\n");
    const cfg: config.Config = .{};
    var set = try f.find_(.{ .entries = &.{
        .{ .name = "cv", .source = "~/.cx/config.jsonc", .description = "C", .prompt = "P.", .model = "vertex/gemini-2.5-flash" },
    } }, &cfg);
    defer set.deinit();
    try std.testing.expectEqualStrings("google-cloud/gemini-2.5-pro", set.get("vx").?.model.?);
    try std.testing.expectEqualStrings("google-cloud/gemini-2.5-flash", set.get("cv").?.model.?);
    try std.testing.expectEqual(@as(usize, 0), set.notes.len);
}
