//! One open session with everything a turn continues: its history, its recorded model and its
//! usage ledger. Shared by `cx ask` and the inline UI.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const session = @import("../session/session.zig");
const Ledger = @import("ledger.zig").Ledger;
const hooks = @import("../hooks/hooks.zig");
const skills = @import("../skills/skills.zig");
const tools = @import("../tools/tools.zig");
const chat = shared.chat;

pub const no_session_text = "no session to continue in this project";
/// A new session's title: the first this many characters of its first prompt.
pub const title_chars = 60;

/// Heap-allocated: `Turn` keeps pointers to `history`. Uses one task at a time.
pub const Conversation = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// Borrowed; outlives the conversation.
    root: []const u8,
    sess: *session.Session,
    /// Holds `history` and its strings, and `recorded_model`.
    arena: std.heap.ArenaAllocator,
    history: std.ArrayList(chat.Message) = .empty,
    ledger: Ledger,
    /// The model in the session's meta data; empty when unknown.
    recorded_model: []const u8 = "",
    /// The primary agent in the session's meta data (M3b R10); empty when unknown.
    recorded_agent: []const u8 = "",
    /// For a child (M3b R17): the parent session's id; empty otherwise.
    recorded_parent: []const u8 = "",
    /// The permission mode in the meta data (M3c R8, `cx acp`); empty when unknown.
    recorded_mode: []const u8 = "",
    /// C1 R29: the last turn number `cx acp` took in this session, from the meta data; 0 when
    /// unknown.
    recorded_acp_turn: u64 = 0,
    /// What the estimate of context use starts from (compaction R1); empty after a load.
    gauge: chat.Gauge = .{},
    /// Whether SessionStart fired for this session, with which source, and its context that
    /// waits for a message (M2c R16). A new conversation, also after `/clear` or `/resume`,
    /// starts again.
    hook_session: hooks.Session = .{},
    /// The skills found when it was opened (M2c R28); borrowed from the UI or `cx ask`, which
    /// outlive it. Null: none.
    skills: ?*const skills.Set = null,
    /// The MCP set its first turn fixed (M3a R13); owned. Null until then: `/clear`, `/resume`
    /// and `cx -c` open a conversation that fixes a new one.
    mcp: ?*tools.McpSet = null,
    /// The tool list of `mcp` and the `task` tool's description (M3b R14): freed after `mcp`.
    tools_arena: std.heap.ArenaAllocator,

    /// Which session to open. `new` takes the model to record.
    pub const Choice = union(enum) { new: []const u8, newest, id: []const u8 };

    pub const Error = error{ Reported, Canceled, OutOfMemory };

    /// Creates a session, or opens one and loads its history. On `error.Reported`, `diag` says why.
    pub fn start(store: *session.Store, root: []const u8, choice: Choice, diag: *Diag) Error!*Conversation {
        const self = try open(store, root, choice, diag);
        errdefer self.close();
        if (choice != .new) try self.load(diag);
        return self;
    }

    /// The first half of `start`: `recorded_model` is set, the history is not loaded, and the
    /// log is untouched. Call `load` before a turn, unless the session is new.
    pub fn open(store: *session.Store, root: []const u8, choice: Choice, diag: *Diag) Error!*Conversation {
        var newest: ?[]u8 = null;
        defer if (newest) |n| store.gpa.free(n);
        var id: ?[]const u8 = null;
        const got: anyerror!*Conversation = got: switch (choice) {
            .new => |model| wrap(store, root, store.create(root, model) catch |e| break :got e, false),
            .newest => {
                newest = store.newest(store.gpa, root) catch |e| break :got e;
                id = newest orelse break :got error.NoSession;
                break :got wrap(store, root, store.open(root, id.?) catch |e| break :got e, true);
            },
            .id => |x| {
                id = x;
                const c = wrap(store, root, store.open(root, x) catch |e| break :got e, true) catch |e| break :got e;
                if (c.recorded_parent.len == 0) break :got c;
                // M3b R17: a child is resumed through its parent's `task_id`.
                diag.text = std.fmt.bufPrint(&diag.buf, "session {s} is a task of session {s}; resume that one", .{ printableId(x), printableId(c.recorded_parent) }) catch "this session is a task of another session; resume that one";
                c.close();
                return error.Reported;
            },
        };
        return got catch |e| diag.report(choice, id, e);
    }

    /// Loads the history and the ledger from the log. Calls that a kill left without a result
    /// get an `interrupted` one, in the log too. On `error.Reported`, `diag` says why.
    pub fn load(self: *Conversation, diag: *Diag) Error!void {
        self.replay() catch |e| return diag.report(.{ .id = self.sess.id }, self.sess.id, e);
    }

    /// Takes over `sess`, also on errors.
    fn wrap(store: *session.Store, root: []const u8, sess: *session.Session, resumed: bool) !*Conversation {
        errdefer sess.close();
        const self = try store.gpa.create(Conversation);
        errdefer store.gpa.destroy(self);
        self.* = .{ .gpa = store.gpa, .io = store.io, .root = root, .sess = sess, .arena = .init(store.gpa), .tools_arena = .init(store.gpa), .ledger = .init(store.gpa), .hook_session = .{ .source = if (resumed) .@"resume" else .startup } };
        errdefer self.arena.deinit();
        errdefer self.tools_arena.deinit();
        errdefer self.ledger.deinit();
        if (resumed) try self.readModel();
        return self;
    }

    /// Closes the session and frees everything.
    pub fn close(self: *Conversation) void {
        self.sess.close();
        self.ledger.deinit();
        self.arena.deinit();
        if (self.mcp) |s| s.destroy();
        self.tools_arena.deinit();
        self.gpa.destroy(self);
    }

    /// A session whose meta data cannot be read still opens, without a recorded model.
    fn readModel(self: *Conversation) error{ Canceled, OutOfMemory }!void {
        const meta = readMeta(self.arena.allocator(), self.io, self.sess) catch |e| switch (e) {
            error.Canceled, error.OutOfMemory => |x| return x,
            else => return,
        };
        if (meta) |m| {
            self.recorded_model = m.model;
            self.recorded_agent = m.agent;
            self.recorded_parent = m.parent;
            self.recorded_mode = m.mode;
            self.recorded_acp_turn = m.acp_turn;
        }
    }

    fn replay(self: *Conversation) !void {
        const a = self.arena.allocator();
        const h = try self.readLog(a);
        try self.history.appendSlice(a, h.messages);
        // A compaction's usage says nothing about how full the context is (R18).
        for (h.records) |r| try self.ledger.add(r.model, r.usage, if (r.step) r.usage.input_tokens +| r.usage.output_tokens else 0);
        // A compaction after the last step: the estimate without a reported response (R1).
        if (h.compacted_last) self.ledger.context_tokens = (chat.historyBytes(self.history.items) +| self.gauge.system_bytes) / 4;
        try self.logRepairs(h);
    }

    /// For after a turn that could not write to the log: makes `history` again what the log has,
    /// with a result for every call, as `load` would. The ledger stays, as it only counts what
    /// was written. Returns false when the turn's prompt is not in the log. On errors nothing
    /// has changed, and the conversation must be closed.
    pub fn reload(self: *Conversation) !bool {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const h = try self.readLog(a);
        var history: std.ArrayList(chat.Message) = .empty;
        try history.appendSlice(a, h.messages);
        const model = try a.dupe(u8, self.recorded_model);
        const recorded_agent = try a.dupe(u8, self.recorded_agent);
        const recorded_parent = try a.dupe(u8, self.recorded_parent);
        const recorded_mode = try a.dupe(u8, self.recorded_mode);
        // It lives in the arena that is replaced.
        const pending = try a.dupe(u8, self.hook_session.pending_context);
        const complete = prompts(history.items) == prompts(self.history.items);
        self.arena.deinit();
        self.arena = arena;
        self.history = history;
        self.recorded_model = model;
        self.recorded_agent = recorded_agent;
        self.recorded_parent = recorded_parent;
        self.recorded_mode = recorded_mode;
        self.hook_session.pending_context = pending;
        self.gauge.reset();
        // The log may still take nothing. Every later load makes the same repairs then.
        self.logRepairs(h) catch |e| if (e == error.Canceled) self.io.recancel();
        return complete;
    }

    fn prompts(messages: []const chat.Message) usize {
        var n: usize = 0;
        for (messages) |m| n += @intFromBool(m.role == .user);
        return n;
    }

    fn readLog(self: *Conversation, a: std.mem.Allocator) !session.replay.History {
        const bytes = try self.sess.logBytes(self.gpa);
        defer self.gpa.free(bytes);
        return session.replay.load(a, bytes);
    }

    fn logRepairs(self: *Conversation, h: session.replay.History) !void {
        if (h.repaired_tail == 0) return;
        for (h.messages[h.messages.len - h.repaired_tail ..]) |m| try self.sess.append(.{ .message = m });
        try self.sess.sync();
    }

    /// Records the turn just run in the meta data: time, model, and the title if there is none.
    /// Writes nothing when the present meta data cannot be read.
    /// `agent`: the turn's primary agent (M3b R10). `mode` (M3c R8): the session's permission
    /// mode, from `cx acp`; null keeps the recorded one (`cx ask` and the UI have one per process).
    pub fn updateMeta(self: *Conversation, model: []const u8, agent: []const u8, mode: ?[]const u8, prompt: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const now = std.Io.Timestamp.now(self.io, .real).toMilliseconds();
        var meta: session.Meta = try readMeta(arena.allocator(), self.io, self.sess) orelse .{ .id = self.sess.id, .project_root = self.root, .created_ms = now, .updated_ms = now };
        meta.updated_ms = now;
        meta.model = model;
        meta.agent = agent;
        if (mode) |m| meta.mode = m;
        var buf: [title_chars * 4]u8 = undefined;
        if (meta.title.len == 0) meta.title = makeTitle(&buf, prompt);
        try self.sess.writeMeta(meta);
    }

    /// M3c R8, R9: a model or mode the editor chose, in the meta data now; null keeps each. Without
    /// a meta there is nothing to change.
    pub fn recordChoice(self: *Conversation, model: ?[]const u8, mode: ?[]const u8) !void {
        if (model == null and mode == null) return;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        var meta = try readMeta(arena.allocator(), self.io, self.sess) orelse return;
        if (model) |m| meta.model = m;
        if (mode) |m| meta.mode = m;
        try self.sess.writeMeta(meta);
    }

    /// C1 R29: `cx acp`'s turn number `n`, in the meta data now, with `recordChoice`'s
    /// read-modify-write. Without a meta there is nothing to change.
    pub fn recordTurn(self: *Conversation, n: u64) !void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        var meta = try readMeta(arena.allocator(), self.io, self.sess) orelse return;
        meta.acp_turn = n;
        try self.sess.writeMeta(meta);
        self.recorded_acp_turn = n;
    }

    /// M3b R12: the title agent's title, cleaned as the first message's is. Empty: nothing
    /// changes. Without a meta yet, there is nothing to name.
    pub fn setTitle(self: *Conversation, text: []const u8) !void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        var meta = try readMeta(arena.allocator(), self.io, self.sess) orelse return;
        var buf: [title_chars * 4]u8 = undefined;
        const title = makeTitle(&buf, text);
        if (title.len == 0) return;
        meta.title = title;
        try self.sess.writeMeta(meta);
    }
};

/// Why a function of `Conversation` returned `error.Reported`, for the user.
pub const Diag = struct {
    buf: [160]u8 = undefined,
    text: []const u8 = "",

    /// `id`: the session being opened, if it is known.
    fn report(d: *Diag, choice: Conversation.Choice, id: ?[]const u8, err: anyerror) Conversation.Error {
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => {},
        }
        d.text = if (err == error.NoSession) no_session_text else (if (id) |x| switch (err) {
            error.SessionInUse => std.fmt.bufPrint(&d.buf, "session {s} is in use by another cx process", .{printableId(x)}),
            error.SessionNotFound => std.fmt.bufPrint(&d.buf, "session {s} not found in this project", .{printableId(x)}),
            else => std.fmt.bufPrint(&d.buf, "could not open session {s}: {t}", .{ printableId(x), err }),
        } else if (choice == .newest)
            std.fmt.bufPrint(&d.buf, "could not read the list of sessions: {t}", .{err})
        else
            std.fmt.bufPrint(&d.buf, "could not create a session: {t}", .{err})) catch "could not open the session";
        return error.Reported;
    }
};

/// User-typed ids are echoed only when well-formed (20 lowercase hex characters).
fn printableId(id: []const u8) []const u8 {
    if (id.len != 20) return "<invalid id>";
    for (id) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return "<invalid id>",
    };
    return id;
}

/// The session's `meta.json`, or null if it is missing or not valid. Lives in `ar`.
pub fn readMeta(ar: std.mem.Allocator, io: std.Io, sess: *session.Session) !?session.Meta {
    const path = try std.fs.path.join(ar, &.{ sess.dir_path, "meta.json" });
    var file = std.Io.Dir.cwd().openFile(io, path, .{}) catch |e| switch (e) {
        error.FileNotFound => return null,
        else => return e,
    };
    defer file.close(io);
    // C1 R31: not `readFileAlloc`. Its `Writer.Allocating.sendFile` drops any error of the
    // size's `stat`, `error.Canceled` too, and a cancel of the task that arrives then is lost.
    // `positional_simple` reads without `sendFile`, so every error reaches `reader.err`.
    var reader = file.reader(io, &.{});
    reader.mode = .positional_simple;
    const text = reader.interface.allocRemainingAlignedSentinel(ar, .limited(1 << 20), .of(u8), null) catch |e| switch (e) {
        error.ReadFailed => return reader.err.?,
        error.OutOfMemory, error.StreamTooLong => |x| return x,
    };
    return std.json.parseFromSliceLeaky(session.Meta, ar, text, .{ .ignore_unknown_fields = true }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
}

/// C1 R30: whether `id` is a stored session of `project_root` among the sessions of `home`
/// (`~/.cx`), without opening it or starting a runtime.
pub fn sessionExists(gpa: std.mem.Allocator, io: std.Io, home: []const u8, project_root: []const u8, id: []const u8) error{ OutOfMemory, Canceled }!bool {
    var store = session.Store.init(gpa, io, home);
    return store.exists(project_root, id);
}

/// The first `title_chars` characters of `prompt` on one line, as valid UTF-8:
/// whitespace and control bytes become spaces, invalid bytes '?'.
pub fn makeTitle(buf: *[title_chars * 4]u8, prompt: []const u8) []const u8 {
    const p = std.mem.trim(u8, prompt, " \t\r\n");
    var n: usize = 0;
    var chars: usize = 0;
    var i: usize = 0;
    while (i < p.len and chars < title_chars) : (chars += 1) {
        const len = std.unicode.utf8ByteSequenceLength(p[i]) catch 0;
        if (len == 0 or i + len > p.len or !std.unicode.utf8ValidateSlice(p[i .. i + len])) {
            buf[n] = '?';
            n += 1;
            i += 1;
            continue;
        }
        if (len == 1) {
            const c = p[i];
            buf[n] = if (c < 0x20 or c == 0x7f) ' ' else c;
        } else if (len == 2 and p[i] == 0xC2 and p[i + 1] <= 0x9f) {
            buf[n] = ' '; // C1 control
            n += 1;
            i += 2;
            continue;
        } else @memcpy(buf[n..][0..len], p[i .. i + len]);
        n += len;
        i += len;
    }
    return buf[0..n];
}

test "R2, R23: a reopened conversation has the history, the model and the same ledger" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var store = session.Store.init(gpa, io, home);
    var d: Diag = .{};
    try std.testing.expectError(error.Reported, Conversation.start(&store, "/p", .newest, &d));
    try std.testing.expectEqualStrings(no_session_text, d.text);

    const c = try Conversation.start(&store, "/p", .{ .new = "a/first" }, &d);
    const id = try gpa.dupe(u8, c.sess.id);
    defer gpa.free(id);
    for ([_]session.Record{
        .{ .turn_start = .{ .model = "anthropic/claude-sonnet-5-5" } },
        .{ .message = .{ .role = .user, .text = "hi" } },
        .{ .usage = .{ .input_tokens = 1_000_000 } },
        .{ .turn_start = .{ .model = "fake/m" } },
        .{ .usage = .{ .input_tokens = 10, .output_tokens = 5 } },
        .{ .message = .{ .role = .assistant, .tool_calls = &.{.{ .id = "c1", .name = "shell", .args_json = "{}" }} } },
    }) |r| try c.sess.append(r);
    try c.updateMeta("fake/m", "build", null, "hi there");
    // `-c` names the session it found in use.
    try std.testing.expectError(error.Reported, Conversation.start(&store, "/p", .newest, &d));
    var want: [160]u8 = undefined;
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&want, "session {s} is in use by another cx process", .{id}), d.text);
    c.close();

    for (0..2) |_| { // the second time the repair is already in the log
        const r = try Conversation.start(&store, "/p", .newest, &d);
        defer r.close();
        try std.testing.expectEqualStrings("fake/m", r.recorded_model);
        try std.testing.expectEqual(@as(usize, 3), r.history.items.len);
        try std.testing.expectEqual(chat.ToolStatus.interrupted, r.history.items[2].tool_result.?.status);
        try std.testing.expectEqual(@as(usize, 2), r.ledger.rows.items.len);
        try std.testing.expectEqual(@as(u64, 2_000_000_000_000), r.ledger.total().row.cost);
        try std.testing.expectEqual(@as(?u64, 15), r.ledger.context_tokens);
    }
    try std.testing.expectError(error.Reported, Conversation.start(&store, "/p", .{ .id = "../x" }, &d));
    try std.testing.expectEqualStrings("session <invalid id> not found in this project", d.text);
}

/// A session in a temporary home, for the tests of failures.
const TestHome = struct {
    tmp: std.testing.TmpDir,
    home: [:0]u8,
    store: session.Store,

    fn init(t: *TestHome) !void {
        t.tmp = std.testing.tmpDir(.{});
        errdefer t.tmp.cleanup();
        t.home = try t.tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
        // In debug builds the testing allocator can swallow a cancel (it takes a lock).
        t.store = .init(std.heap.smp_allocator, std.testing.io, t.home);
    }

    fn deinit(t: *TestHome) void {
        std.testing.allocator.free(t.home);
        t.tmp.cleanup();
    }
};

/// Returns with a cancel of this task pending, to be reported by the next wait.
fn waitForCancel(io: std.Io) void {
    io.sleep(.fromSeconds(60), .awake) catch io.recancel();
}

test "a failed read of meta.json leaves it as it is" {
    const io = std.testing.io;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var d: Diag = .{};
    const c = try Conversation.start(&t.store, "/p", .{ .new = "m" }, &d);
    defer c.close();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try std.fs.path.join(a, &.{ c.sess.dir_path, "meta.json" });
    const Task = struct {
        fn update(conv: *Conversation) anyerror!void {
            waitForCancel(conv.io);
            return conv.updateMeta("m2", "build", null, "second prompt");
        }
        fn model(conv: *Conversation) anyerror!void {
            waitForCancel(conv.io);
            return conv.readModel();
        }
    };
    var read = try io.concurrent(Task.model, .{c});
    try std.testing.expectError(error.Canceled, read.cancel(io));
    // Cancelled, then too large to be read.
    for ([_]usize{ 11, 2 << 20 }, [_]anyerror{ error.Canceled, error.StreamTooLong }) |title_len, want| {
        const title = try a.alloc(u8, title_len);
        @memset(title, 't');
        try c.sess.writeMeta(.{ .id = c.sess.id, .project_root = "/p", .created_ms = 1, .updated_ms = 1, .title = title });
        const before = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited);
        if (want == error.Canceled) {
            var fut = try io.concurrent(Task.update, .{c});
            try std.testing.expectError(want, fut.cancel(io));
        } else try std.testing.expectError(want, c.updateMeta("m2", "build", null, "second prompt"));
        try std.testing.expect(std.mem.eql(u8, before, try std.Io.Dir.cwd().readFileAlloc(io, path, a, .unlimited)));
    }
}

test "R13: a cancel while a session is opened is a cancel, not a missing session" {
    const io = std.testing.io;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var d: Diag = .{};
    const c = try Conversation.start(&t.store, "/p", .{ .new = "m" }, &d);
    const id = try std.testing.allocator.dupe(u8, c.sess.id);
    defer std.testing.allocator.free(id);
    c.close();
    const Task = struct {
        fn open(store: *session.Store, choice: Conversation.Choice, diag: *Diag) anyerror!void {
            waitForCancel(store.io);
            const conv = try Conversation.start(store, "/p", choice, diag);
            conv.close();
        }
    };
    for ([_]Conversation.Choice{ .{ .id = id }, .newest, .{ .new = "m" } }) |choice| {
        var fut = try io.concurrent(Task.open, .{ &t.store, choice, &d });
        try std.testing.expectError(error.Canceled, fut.cancel(io));
        try std.testing.expectEqualStrings("", d.text);
    }
}

test "an unreadable index is not reported as a failed creation" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var d: Diag = .{};
    // C1 R8: `newest` reads the index (for the children) only when the project has sessions.
    (try Conversation.start(&t.store, "/p", .{ .new = "m" }, &d)).close();
    try t.tmp.dir.deleteFile(std.testing.io, "sessions/index.jsonl");
    try t.tmp.dir.createDirPath(std.testing.io, "sessions/index.jsonl");
    try std.testing.expectError(error.Reported, Conversation.start(&t.store, "/p", .newest, &d));
    try std.testing.expectEqualStrings("could not read the list of sessions: IsDir", d.text);
}

test "makeTitle keeps 60 characters on one line as valid UTF-8" {
    var buf: [title_chars * 4]u8 = undefined;
    try std.testing.expectEqualStrings("fix the bug in x", makeTitle(&buf, "  fix the\nbug\tin x\n"));
    const long = shared.text.repeat("é", 70);
    const t = makeTitle(&buf, long);
    try std.testing.expectEqual(@as(usize, 120), t.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(t));
    try std.testing.expectEqualStrings("a?b c ", makeTitle(&buf, "a\xffb\xc2\x9bc\x1b"));
}

test "R18: a compaction's usage is charged to its model and says nothing about the context" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var store = session.Store.init(gpa, io, home);
    var d: Diag = .{};
    const c = try Conversation.start(&store, "/p", .{ .new = "fake/m" }, &d);
    const id = try gpa.dupe(u8, c.sess.id);
    defer gpa.free(id);
    for ([_]session.Record{
        .{ .turn_start = .{ .model = "fake/m" } },
        .{ .usage = .{ .input_tokens = 10, .output_tokens = 5 } },
        .{ .usage = .{ .input_tokens = 100, .output_tokens = 7, .model = "anthropic/claude-haiku-5-5" } },
    }) |r| try c.sess.append(r);
    c.close();
    const again = try Conversation.start(&store, "/p", .{ .id = id }, &d);
    defer again.close();
    try std.testing.expectEqual(@as(usize, 2), again.ledger.rows.items.len);
    try std.testing.expectEqualStrings("anthropic/claude-haiku-5-5", again.ledger.rows.items[1].model);
    try std.testing.expectEqual(@as(?u64, 15), again.ledger.context_tokens);
    try std.testing.expectEqual(null, again.gauge.reported);
}

test "R18: after a compaction that follows the last step, a resumed session estimates the context from its history" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var store = session.Store.init(gpa, io, home);
    var d: Diag = .{};
    const c = try Conversation.start(&store, "/p", .{ .new = "fake/m" }, &d);
    const id = try gpa.dupe(u8, c.sess.id);
    defer gpa.free(id);
    for ([_]session.Record{
        .{ .turn_start = .{ .model = "fake/m" } },
        .{ .message = .{ .role = .user, .text = "one" } },
        .{ .message = .{ .role = .assistant, .text = "A" } },
        .{ .message = .{ .role = .user, .text = "two" } },
        .{ .message = .{ .role = .assistant, .text = "B" } },
        .{ .usage = .{ .input_tokens = 50_000, .output_tokens = 5 } },
        .{ .compaction = .{ .keep_from = 2, .summary = "S", .model = "fake/m" } },
        .{ .usage = .{ .input_tokens = 100, .output_tokens = 7, .model = "fake/m" } },
    }) |r| try c.sess.append(r);
    c.close();
    const again = try Conversation.start(&store, "/p", .{ .id = id }, &d);
    try std.testing.expectEqual(@as(usize, 4), again.history.items.len);
    try std.testing.expectEqual(@as(?u64, chat.historyBytes(again.history.items) / 4), again.ledger.context_tokens);
    // A step after the compaction says again how full the context is.
    try again.sess.append(.{ .usage = .{ .input_tokens = 900, .output_tokens = 9 } });
    again.close();
    const third = try Conversation.start(&store, "/p", .{ .id = id }, &d);
    defer third.close();
    try std.testing.expectEqual(@as(?u64, 909), third.ledger.context_tokens);
}

test "M2c R16: a conversation knows how its session was opened, and a reload keeps the context that waits" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var store = session.Store.init(gpa, io, home);
    var d: Diag = .{};
    const c = try Conversation.start(&store, "/p", .{ .new = "fake/m" }, &d);
    try std.testing.expectEqual(hooks.Source.startup, c.hook_session.source);
    try std.testing.expect(!c.hook_session.started);
    try std.testing.expectEqual(null, c.skills);
    try c.sess.append(.{ .message = .{ .role = .user, .text = "hi" } });
    try c.sess.sync();
    c.close();
    const again = try Conversation.start(&store, "/p", .newest, &d);
    defer again.close();
    try std.testing.expectEqual(hooks.Source.@"resume", again.hook_session.source);
    again.hook_session.pending_context = try again.arena.allocator().dupe(u8, "<hook_output event=\"SessionStart\">x</hook_output>");
    try std.testing.expect(try again.reload());
    try std.testing.expectEqualStrings("<hook_output event=\"SessionStart\">x</hook_output>", again.hook_session.pending_context);
}

test "M3b R10, R12: the agent in the meta is read back; setTitle cleans the title agent's title" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var d: Diag = .{};
    const c = try Conversation.start(&t.store, "/p", .{ .new = "fake/m" }, &d);
    try c.updateMeta("fake/m", "plan", null, "first prompt");
    try c.setTitle("  A better title\nwith a break");
    const id = try std.testing.allocator.dupe(u8, c.sess.id);
    defer std.testing.allocator.free(id);
    c.close();
    const r = try Conversation.start(&t.store, "/p", .{ .id = id }, &d);
    defer r.close();
    try std.testing.expectEqualStrings("plan", r.recorded_agent);
    try std.testing.expectEqualStrings("fake/m", r.recorded_model);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const meta = (try readMeta(arena.allocator(), r.io, r.sess)).?;
    try std.testing.expectEqualStrings("A better title with a break", meta.title);
    try std.testing.expectEqualStrings("plan", meta.agent);
    // An empty title changes nothing; a later turn keeps the title and writes its agent.
    try r.setTitle(" \n");
    try r.updateMeta("fake/m", "build", null, "second prompt");
    const again = (try readMeta(arena.allocator(), r.io, r.sess)).?;
    try std.testing.expectEqualStrings("A better title with a break", again.title);
    try std.testing.expectEqualStrings("build", again.agent);
    try std.testing.expect(try r.reload());
    try std.testing.expectEqualStrings("plan", r.recorded_agent);
}

test "M3b R17: a child's id is refused and names its parent; newest opens the parent" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var store = session.Store.init(gpa, io, home);
    const parent = try store.create("/p", "fake/m");
    const pid = try gpa.dupe(u8, parent.id);
    defer gpa.free(pid);
    parent.close();
    const child = try store.createChild("/p", "fake/m", pid, "explore", "Find x");
    const cid = try gpa.dupe(u8, child.id);
    defer gpa.free(cid);
    child.close();

    var diag: Diag = .{};
    try std.testing.expectError(error.Reported, Conversation.start(&store, "/p", .{ .id = cid }, &diag));
    const want = try std.fmt.allocPrint(gpa, "session {s} is a task of session {s}; resume that one", .{ cid, pid });
    defer gpa.free(want);
    try std.testing.expectEqualStrings(want, diag.text);
    // The refused child is closed again: it can be opened.
    const again = try store.open("/p", cid);
    again.close();
    const c = try Conversation.start(&store, "/p", .newest, &diag);
    defer c.close();
    try std.testing.expectEqualStrings(pid, c.sess.id);
}

test "M3b R27: after a resume, a child's usage is in the ledger and leaves the context as it was" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var store = session.Store.init(gpa, io, home);
    var d: Diag = .{};
    const c = try Conversation.start(&store, "/p", .{ .new = "fake/m" }, &d);
    const id = try gpa.dupe(u8, c.sess.id);
    defer gpa.free(id);
    const child = try store.createChild("/p", "anthropic/claude-haiku-5-5", id, "explore", "Find x");
    child.close();
    const child_usage: chat.Usage = .{ .input_tokens = 1000, .output_tokens = 70 };
    // As the runner writes them: the parent's step, then the child's request with its model.
    for ([_]session.Record{
        .{ .turn_start = .{ .model = "fake/m" } },
        .{ .usage = .{ .input_tokens = 10, .output_tokens = 5 } },
        .{ .usage = .of(child_usage, "anthropic/claude-haiku-5-5") },
    }) |r| try c.sess.append(r);
    c.close();
    const again = try Conversation.start(&store, "/p", .{ .id = id }, &d);
    defer again.close();
    try std.testing.expectEqualStrings(id, again.sess.id);
    try std.testing.expectEqual(@as(usize, 2), again.ledger.rows.items.len);
    const row = again.ledger.rows.items[1];
    try std.testing.expectEqualStrings("anthropic/claude-haiku-5-5", row.model);
    try std.testing.expectEqual(@as(u64, 1000), row.usage.input_tokens);
    try std.testing.expect(row.cost > 0 and !row.unpriced);
    try std.testing.expectEqual(row.cost, again.ledger.total().row.cost);
    // The context is the parent's last step, not the child's request.
    try std.testing.expectEqual(@as(?u64, 15), again.ledger.context_tokens);
    try std.testing.expectEqual(null, again.gauge.reported);
}

test "M3c R8: updateMeta and recordChoice write the mode; null keeps it; it is read back" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var d: Diag = .{};
    const c = try Conversation.start(&t.store, "/p", .{ .new = "fake/m" }, &d);
    try c.updateMeta("fake/m", "build", "auto", "first prompt");
    try c.updateMeta("fake/m", "build", null, "second prompt");
    const id = try std.testing.allocator.dupe(u8, c.sess.id);
    defer std.testing.allocator.free(id);
    c.close();
    const r = try Conversation.start(&t.store, "/p", .{ .id = id }, &d);
    defer r.close();
    try std.testing.expectEqualStrings("auto", r.recorded_mode);
    try r.recordChoice("fake/n", "accept-edits");
    try r.recordChoice(null, null);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const meta = (try readMeta(arena.allocator(), r.io, r.sess)).?;
    try std.testing.expectEqualStrings("accept-edits", meta.mode);
    try std.testing.expectEqualStrings("fake/n", meta.model);
    try std.testing.expectEqualStrings("build", meta.agent);
    try std.testing.expectEqualStrings("first prompt", meta.title);
    // `reload` keeps what was read when the session opened.
    try std.testing.expect(try r.reload());
    try std.testing.expectEqualStrings("auto", r.recorded_mode);
}

test "C1 R8: .newest opens the session used last, not the one made last" {
    const io = std.testing.io;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var d: Diag = .{};
    const a = try Conversation.start(&t.store, "/p", .{ .new = "m" }, &d);
    const a_id = a.sess.id_buf;
    a.close();
    try io.sleep(.fromMilliseconds(2), .awake);
    const b = try Conversation.start(&t.store, "/p", .{ .new = "m" }, &d);
    b.close();
    try io.sleep(.fromMilliseconds(2), .awake);
    // A is used again: its meta's time is now the latest.
    const again = try Conversation.start(&t.store, "/p", .{ .id = &a_id }, &d);
    try again.updateMeta("m", "build", null, "later");
    again.close();
    const c = try Conversation.start(&t.store, "/p", .newest, &d);
    defer c.close();
    try std.testing.expectEqualStrings(&a_id, c.sess.id);
}

test "C1 R29: recordTurn writes acp_turn into the meta, and a reopened conversation reads it back" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var d: Diag = .{};
    const c = try Conversation.start(&t.store, "/p", .{ .new = "fake/m" }, &d);
    try c.recordTurn(4);
    try std.testing.expectEqual(@as(u64, 4), c.recorded_acp_turn);
    // `updateMeta` reads the meta first, so it keeps the number.
    try c.updateMeta("fake/m", "build", null, "first prompt");
    const id = try std.testing.allocator.dupe(u8, c.sess.id);
    defer std.testing.allocator.free(id);
    c.close();
    const r = try Conversation.start(&t.store, "/p", .{ .id = id }, &d);
    defer r.close();
    try std.testing.expectEqual(@as(u64, 4), r.recorded_acp_turn);
    try std.testing.expect(try sessionExists(std.testing.allocator, std.testing.io, t.home, "/p", id));
    try std.testing.expect(!try sessionExists(std.testing.allocator, std.testing.io, t.home, "/p", "ffffffffffffffffffff"));
    try std.testing.expect(!try sessionExists(std.testing.allocator, std.testing.io, t.home, "/other", id));
    try std.testing.expect(!try sessionExists(std.testing.allocator, std.testing.io, t.home, "/p", "../x"));
}
