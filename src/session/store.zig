//! On-disk session store. Layout under `<cx_home>/sessions/`:
//!   index.jsonl                         one `{"id","project","created_ms"}` line per session;
//!                                       a child's (M3b R17) adds `"parent"` and `"agent"`
//!   <projhash>/<id>/log.jsonl           one `record.Record` per line
//!   <projhash>/<id>/meta.json           `Meta`, replaced atomically (tmp + rename)
//!   <projhash>/<id>/lock                exclusive advisory lock held by the single writer
//!   <projhash>/<id>/blobs/<handle>      large tool outputs, handle = "b" ++ 16 hex
//! Files are created 0600 and directories 0700: they hold user content.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const record = @import("record.zig");
pub const Record = record.Record;

pub const max_log_bytes: u64 = 512 * 1024 * 1024;
/// Cap on `index.jsonl` bytes read by `children` and `childIds`.
const max_index_bytes: usize = 64 << 20;
/// Caps on the blobs of one session. Past either, `putBlob` fails and the tool result
/// keeps only its preview.
pub const max_blobs: usize = 10_000;
pub const max_blob_bytes: u64 = 1 << 30;
/// Cap on bytes returned by one `readBlob`.
const max_blob_read: usize = 1 << 30;

/// `agent`: the primary agent of the last turn (M3b R10), or a child's agent; empty in sessions of
/// older versions. `parent`: for a child (M3b R17), the session whose `task` call made it.
/// `worktree`, `worktree_path` and `worktree_id`: the name, folder and identity (its `cx-id`) of a
/// task's worktree (M3b R32).
/// `mode` (M3c R8): the permission mode `cx acp` last used for the session; empty when none.
/// `acp_turn` (C1 R29): the last turn number `cx acp` took in the session, so ids never repeat
/// across processes; 0 for a session `cx acp` never ran.
pub const Meta = struct { id: []const u8, project_root: []const u8, created_ms: i64, updated_ms: i64, title: []const u8 = "", model: []const u8 = "", agent: []const u8 = "", parent: []const u8 = "", worktree: []const u8 = "", worktree_path: []const u8 = "", worktree_id: []const u8 = "", mode: []const u8 = "", acp_turn: u64 = 0 };

/// One session in `Store.list`.
pub const Summary = struct { id: []const u8, title: []const u8, updated_ms: i64 };
/// Most `meta.json` files `Store.list` reads.
pub const max_listed_metas = 1000;

/// `parent` and `agent` only on a child's line (M3b R17).
const IndexLine = struct { id: []const u8, project: []const u8, created_ms: i64, parent: ?[]const u8 = null, agent: ?[]const u8 = null };

/// What a child session records besides a session's usual fields.
pub const ChildOf = struct { parent: []const u8, agent: []const u8, title: []const u8, worktree: []const u8 = "", worktree_path: []const u8 = "", worktree_id: []const u8 = "" };

const Permissions = std.Io.File.Permissions;
const file_perm: Permissions = if (@hasDecl(Permissions, "fromMode")) .fromMode(0o600) else .default_file;
const dir_perm: Permissions = if (@hasDecl(Permissions, "fromMode")) .fromMode(0o700) else .default_dir;

fn makeDirPath(io: std.Io, path: []const u8) !void {
    _ = try std.Io.Dir.cwd().createDirPathStatus(io, path, dir_perm);
}

/// Session ids are `shared.ids` output: exactly 20 lowercase hex chars. Anything else
/// (including path separators or "..") cannot name a session.
fn validId(id: []const u8) bool {
    if (id.len != 20) return false;
    for (id) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

/// Length of `log` up to and including its last '\n' (0 if none). Scans backwards in
/// fixed-size chunks so a large log is never loaded whole.
fn completeLength(io: std.Io, log: std.Io.File) !u64 {
    var buf: [4096]u8 = undefined;
    var end = try log.length(io);
    while (end > 0) {
        const start = end - @min(end, buf.len);
        const chunk = buf[0..@intCast(end - start)];
        const n = try log.readPositionalAll(io, chunk, start);
        if (n != chunk.len) return error.UnexpectedEndOfFile;
        if (std.mem.lastIndexOfScalar(u8, chunk, '\n')) |i| return start + i + 1;
        end = start;
    }
    return 0;
}

/// Blob handles are `putBlob` output: "b" followed by exactly 16 lowercase hex chars.
/// Anything else (path separators, "..", NUL, other lengths) cannot name a blob.
pub fn validBlobHandle(handle: []const u8) bool {
    if (handle.len != 17 or handle[0] != 'b') return false;
    for (handle[1..]) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return true;
}

/// The blob handle in the truncation notice that ends a tool result, or null.
pub fn outputHandle(content: []const u8) ?[]const u8 {
    if (!std.mem.endsWith(u8, content, ")]")) return null;
    const line = if (std.mem.lastIndexOfScalar(u8, content, '\n')) |i| content[i + 1 ..] else content;
    if (!std.mem.startsWith(u8, line, "[output truncated: ")) return null;
    const key = "read_tool_result(handle=\"";
    const at = (std.mem.indexOf(u8, line, key) orelse return null) + key.len;
    const len = std.mem.indexOfScalar(u8, line[at..], '"') orelse return null;
    const handle = line[at..][0..len];
    return if (validBlobHandle(handle)) handle else null;
}

pub const Store = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    home: []const u8,
    /// Lowered by tests.
    max_listed_metas: usize = max_listed_metas,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, home: []const u8) Store {
        return .{ .gpa = gpa, .io = io, .home = home };
    }

    fn sessionDir(self: *Store, gpa: std.mem.Allocator, project_root: []const u8, id: []const u8) ![]u8 {
        const h = shared.paths.projectHash(project_root);
        return std.fs.path.join(gpa, &.{ self.home, "sessions", &h, id });
    }

    pub fn create(self: *Store, project_root: []const u8, model: []const u8) !*Session {
        return self.make(project_root, model, null);
    }

    /// M3b R17: a new session of the `task` call of `parent`, running `agent`, titled `title`.
    pub fn createChild(self: *Store, project_root: []const u8, model: []const u8, parent: []const u8, agent: []const u8, title: []const u8) !*Session {
        return self.createChildIn(project_root, model, .{ .parent = parent, .agent = agent, .title = title });
    }

    /// `createChild` with all of `ChildOf`: M3b R32's worktree too.
    pub fn createChildIn(self: *Store, project_root: []const u8, model: []const u8, child: ChildOf) !*Session {
        return self.make(project_root, model, child);
    }

    fn make(self: *Store, project_root: []const u8, model: []const u8, child: ?ChildOf) !*Session {
        var idbuf: [20]u8 = undefined;
        const id = shared.ids.newId(self.io, &idbuf);
        const dir_path = try self.sessionDir(self.gpa, project_root, id);
        defer self.gpa.free(dir_path);
        try makeDirPath(self.io, dir_path);
        const s = try Session.openAt(self.gpa, self.io, dir_path, id);
        errdefer s.close();
        const now = std.Io.Timestamp.now(self.io, .real).toMilliseconds();
        var meta: Meta = .{ .id = id, .project_root = project_root, .created_ms = now, .updated_ms = now, .model = model };
        var line: IndexLine = .{ .id = id, .project = project_root, .created_ms = now };
        if (child) |c| {
            meta.parent = c.parent;
            meta.agent = c.agent;
            meta.title = c.title;
            meta.worktree = c.worktree;
            meta.worktree_path = c.worktree_path;
            meta.worktree_id = c.worktree_id;
            line.parent = c.parent;
            line.agent = c.agent;
        }
        try s.writeMeta(meta);
        try self.appendIndex(line);
        return s;
    }

    /// M3b R18: the meta of the session `id` of the project, read directly; null when the id is
    /// not valid, the session does not exist or its meta cannot be read. In `arena`.
    pub fn childMeta(self: *Store, arena: std.mem.Allocator, project_root: []const u8, id: []const u8) !?Meta {
        if (!validId(id)) return null;
        const dir = try self.sessionDir(arena, project_root, id);
        const path = try std.fs.path.join(arena, &.{ dir, "meta.json" });
        const text = std.Io.Dir.cwd().readFileAlloc(self.io, path, arena, .limited(64 << 10)) catch |e| switch (e) {
            error.OutOfMemory, error.Canceled => return e,
            else => return null,
        };
        return std.json.parseFromSliceLeaky(Meta, arena, text, .{ .ignore_unknown_fields = true }) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => null,
        };
    }

    /// M3b R18: the ids of the project's children of `parent` that run `agent`, by the index,
    /// newest first, at most `max`. In `arena`.
    pub fn children(self: *Store, arena: std.mem.Allocator, project_root: []const u8, parent: []const u8, agent: []const u8, max: usize) ![]const []const u8 {
        const bytes = try self.readIndex() orelse return &.{};
        defer self.gpa.free(bytes);
        // Sorted newest first; never more than `max`.
        var best: std.ArrayList([20]u8) = .empty;
        defer best.deinit(self.gpa);
        try best.ensureTotalCapacity(self.gpa, max + 1);
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const p = std.json.parseFromSlice(IndexLine, self.gpa, line, .{ .ignore_unknown_fields = true }) catch |e| switch (e) {
                error.OutOfMemory => return e,
                else => continue,
            };
            defer p.deinit();
            const v = p.value;
            if (!validId(v.id) or !std.mem.eql(u8, v.project, project_root)) continue;
            if (!std.mem.eql(u8, v.parent orelse continue, parent) or !std.mem.eql(u8, v.agent orelse continue, agent)) continue;
            var at = best.items.len;
            while (at > 0 and std.mem.lessThan(u8, &best.items[at - 1], v.id)) at -= 1;
            if (at == max) continue;
            best.insertAssumeCapacity(at, v.id[0..20].*);
            if (best.items.len > max) _ = best.pop();
        }
        const out = try arena.alloc([]const u8, best.items.len);
        for (out, best.items) |*o, *id| o.* = try arena.dupe(u8, id);
        return out;
    }

    /// The whole `index.jsonl`, at most `max_index_bytes`; null when there is none. Caller owns it.
    fn readIndex(self: *Store) !?[]u8 {
        const path = try std.fs.path.join(self.gpa, &.{ self.home, "sessions", "index.jsonl" });
        defer self.gpa.free(path);
        return std.Io.Dir.cwd().readFileAlloc(self.io, path, self.gpa, .limited(max_index_bytes)) catch |e| switch (e) {
            error.FileNotFound => null,
            else => e,
        };
    }

    /// M3b R17: the ids of the project's children, by the index.
    fn childIds(self: *Store, project_root: []const u8, out: *std.AutoHashMapUnmanaged([20]u8, void)) !void {
        const bytes = try self.readIndex() orelse return;
        defer self.gpa.free(bytes);
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const p = std.json.parseFromSlice(IndexLine, self.gpa, line, .{ .ignore_unknown_fields = true }) catch |e| switch (e) {
                error.OutOfMemory => return e,
                else => continue,
            };
            defer p.deinit();
            if (p.value.parent == null or !validId(p.value.id) or !std.mem.eql(u8, p.value.project, project_root)) continue;
            try out.put(self.gpa, p.value.id[0..20].*, {});
        }
    }

    /// Opens an existing session for writing. `error.SessionInUse` if another writer
    /// (in this or another process) holds it; `error.SessionNotFound` if it does not exist.
    pub fn open(self: *Store, project_root: []const u8, id: []const u8) !*Session {
        if (!validId(id)) return error.SessionNotFound;
        const dir_path = try self.sessionDir(self.gpa, project_root, id);
        defer self.gpa.free(dir_path);
        std.Io.Dir.cwd().access(self.io, dir_path, .{}) catch |e| switch (e) {
            error.FileNotFound => return error.SessionNotFound,
            else => return e,
        };
        return Session.openAt(self.gpa, self.io, dir_path, id);
    }

    /// C1 R30: whether the session `id` of the project has a folder; false for an id that is not
    /// valid. Opens nothing and takes no lock.
    pub fn exists(self: *Store, project_root: []const u8, id: []const u8) error{ OutOfMemory, Canceled }!bool {
        if (!validId(id)) return false;
        const dir_path = try self.sessionDir(self.gpa, project_root, id);
        defer self.gpa.free(dir_path);
        std.Io.Dir.cwd().access(self.io, dir_path, .{}) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            error.FileNotFound => return false,
            // `open` says what is wrong.
            else => return true,
        };
        return true;
    }

    /// C1 R9: deletes the folder of the closed session `id`: log, meta, lock and blobs. Its line
    /// in `index.jsonl` stays; `newest` (R8) and `list` read folders, and `open` refuses the id
    /// as `error.SessionNotFound`. A folder that is gone already is no error.
    pub fn discard(self: *Store, project_root: []const u8, id: []const u8) !void {
        if (!validId(id)) return error.SessionNotFound;
        const dir_path = try self.sessionDir(self.gpa, project_root, id);
        defer self.gpa.free(dir_path);
        try std.Io.Dir.cwd().deleteTree(self.io, dir_path);
    }

    /// C1 R8 (D1): the project's top-level session that was used last, as `/resume` lists them:
    /// the greatest `updated_ms` in `meta.json`, the greater id on equal times; never a child.
    /// Reads what `list` reads. Null when there is none. Caller owns it.
    pub fn newest(self: *Store, gpa: std.mem.Allocator, project_root: []const u8) !?[]u8 {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const got = try self.list(arena.allocator(), project_root, 1);
        if (got.len == 0) return null;
        return try gpa.dupe(u8, got[0].id);
    }

    /// The project's sessions, last used first, at most `max`. Reads the metas of the newest
    /// `max_listed_metas` sessions and skips what it cannot read. The result is in `arena`.
    pub fn list(self: *Store, arena: std.mem.Allocator, project_root: []const u8, max: usize) ![]const Summary {
        const path = try self.sessionDir(self.gpa, project_root, "");
        defer self.gpa.free(path);
        var dir = std.Io.Dir.cwd().openDir(self.io, path, .{ .iterate = true }) catch |e| switch (e) {
            error.FileNotFound => return &.{},
            else => return e,
        };
        defer dir.close(self.io);

        // M3b R17: children go before the cap, so that they never push a parent out.
        var children_ids: std.AutoHashMapUnmanaged([20]u8, void) = .empty;
        defer children_ids.deinit(self.gpa);
        try self.childIds(project_root, &children_ids);

        // Never more than twice the cap: when full, the older half goes.
        var ids: std.ArrayList([20]u8) = .empty;
        defer ids.deinit(self.gpa);
        var it = dir.iterate();
        while (try it.next(self.io)) |e| {
            if (!validId(e.name)) continue;
            if (children_ids.contains(e.name[0..20].*)) continue;
            if (ids.items.len == 2 * self.max_listed_metas) keepNewest(&ids, self.max_listed_metas);
            try ids.append(self.gpa, e.name[0..20].*);
        }
        keepNewest(&ids, self.max_listed_metas);

        // Sorted, at most `max`; the titles are in `gpa`.
        var best: std.ArrayList(Summary) = .empty;
        defer {
            for (best.items) |s| self.gpa.free(s.title);
            best.deinit(self.gpa);
        }
        var scratch = std.heap.ArenaAllocator.init(self.gpa);
        defer scratch.deinit();
        for (ids.items) |*id| {
            _ = scratch.reset(.retain_capacity);
            const a = scratch.allocator();
            const meta_path = try std.fs.path.join(a, &.{ id, "meta.json" });
            const text = dir.readFileAlloc(self.io, meta_path, a, .limited(64 << 10)) catch |e| switch (e) {
                error.OutOfMemory, error.Canceled => return e,
                else => continue,
            };
            const m = std.json.parseFromSliceLeaky(Meta, a, text, .{ .ignore_unknown_fields = true }) catch |e| switch (e) {
                error.OutOfMemory => return e,
                else => continue,
            };
            // A child whose index line is gone.
            if (m.parent.len > 0) continue;
            // Equal times: the newer id, which came first, stays first.
            var at = best.items.len;
            while (at > 0 and best.items[at - 1].updated_ms < m.updated_ms) at -= 1;
            if (at == max) continue;
            try best.ensureUnusedCapacity(self.gpa, 1);
            const title = try self.gpa.dupe(u8, m.title);
            if (best.items.len == max) self.gpa.free(best.pop().?.title);
            best.insertAssumeCapacity(at, .{ .id = id, .title = title, .updated_ms = m.updated_ms });
        }

        const out = try arena.alloc(Summary, best.items.len);
        for (out, best.items) |*o, s| o.* = .{ .id = try arena.dupe(u8, s.id), .title = try arena.dupe(u8, s.title), .updated_ms = s.updated_ms };
        return out;
    }

    /// Sorts `ids`, newest first, and drops what is past `max`.
    fn keepNewest(ids: *std.ArrayList([20]u8), max: usize) void {
        std.mem.sort([20]u8, ids.items, {}, struct {
            fn newer(_: void, a: [20]u8, b: [20]u8) bool {
                return std.mem.lessThan(u8, &b, &a);
            }
        }.newer);
        ids.shrinkRetainingCapacity(@min(ids.items.len, max));
    }

    fn appendIndex(self: *Store, line: IndexLine) !void {
        const dir = try std.fs.path.join(self.gpa, &.{ self.home, "sessions" });
        defer self.gpa.free(dir);
        try makeDirPath(self.io, dir);
        const path = try std.fs.path.join(self.gpa, &.{ dir, "index.jsonl" });
        defer self.gpa.free(path);
        var out: std.Io.Writer.Allocating = .init(self.gpa);
        defer out.deinit();
        // A parent's line stays as it was before M3b.
        try std.json.Stringify.value(line, .{ .emit_null_optional_fields = false }, &out.writer);
        try out.writer.writeByte('\n');
        // Blocking exclusive lock: concurrent cx processes append whole lines in turn.
        var f = try std.Io.Dir.cwd().createFile(self.io, path, .{ .truncate = false, .lock = .exclusive, .permissions = file_perm });
        defer f.close(self.io);
        const end = try f.length(self.io);
        try f.writePositionalAll(self.io, out.written(), end);
    }
};

pub const Session = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    id_buf: [20]u8,
    id: []const u8,
    dir_path: []u8,
    log: std.Io.File,
    log_len: u64,
    /// Held open with an exclusive advisory lock for the session's lifetime.
    lock: std.Io.File,
    /// Blob handles returned by `putBlob`; freed in `close`.
    handles: std.ArrayList([]u8) = .empty,
    /// Serializes `putBlob`: concurrent tool calls may store blobs at once.
    blob_mutex: std.Io.Mutex = .init,
    /// What `blobs/` holds, earlier runs included. Null until the first `putBlob` and
    /// after a failed write: the next `putBlob` counts from disk.
    blob_use: ?BlobUse = null,
    /// Lowered by tests.
    max_log_bytes: u64 = max_log_bytes,
    max_blobs: usize = max_blobs,
    max_blob_bytes: u64 = max_blob_bytes,

    const BlobUse = struct { count: usize = 0, bytes: u64 = 0 };

    fn openAt(gpa: std.mem.Allocator, io: std.Io, dir_path: []const u8, id: []const u8) !*Session {
        std.debug.assert(id.len <= 20);
        const s = try gpa.create(Session);
        errdefer gpa.destroy(s);
        s.* = .{
            .gpa = gpa,
            .io = io,
            .id_buf = undefined,
            .id = undefined,
            .dir_path = try gpa.dupe(u8, dir_path),
            .log = undefined,
            .log_len = 0,
            .lock = undefined,
        };
        errdefer gpa.free(s.dir_path);
        @memcpy(s.id_buf[0..id.len], id);
        s.id = s.id_buf[0..id.len];

        const lock_path = try std.fs.path.join(gpa, &.{ dir_path, "lock" });
        defer gpa.free(lock_path);
        s.lock = std.Io.Dir.cwd().createFile(io, lock_path, .{
            .truncate = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
            .permissions = file_perm,
        }) catch |e| switch (e) {
            error.WouldBlock => return error.SessionInUse,
            else => return e,
        };
        errdefer s.lock.close(io);

        const log_path = try std.fs.path.join(gpa, &.{ dir_path, "log.jsonl" });
        defer gpa.free(log_path);
        s.log = try std.Io.Dir.cwd().createFile(io, log_path, .{ .truncate = false, .read = true, .permissions = file_perm });
        errdefer s.log.close(io);
        s.log_len = try completeLength(io, s.log);
        // A torn trailing line (crash mid-write, failed append) would otherwise glue onto the
        // next record. Safe to truncate: the single-writer lock is held.
        if (s.log_len != try s.log.length(io)) try s.log.setLength(io, s.log_len);

        const blobs = try std.fs.path.join(gpa, &.{ dir_path, "blobs" });
        defer gpa.free(blobs);
        try makeDirPath(io, blobs);
        return s;
    }

    /// Appends one record line (no fsync). `error.SessionFull` if the log would exceed
    /// `max_log_bytes`.
    pub fn append(self: *Session, rec: Record) !void {
        const line = try record.encodeLine(self.gpa, rec);
        defer self.gpa.free(line);
        if (self.log_len + line.len > self.max_log_bytes) return error.SessionFull;
        try self.log.writePositionalAll(self.io, line, self.log_len);
        self.log_len += line.len;
    }

    pub fn sync(self: *Session) !void {
        try self.log.sync(self.io);
    }

    /// The whole `log.jsonl`. Caller owns it.
    pub fn logBytes(self: *Session, gpa: std.mem.Allocator) ![]u8 {
        const len: usize = @intCast(@min(self.log_len, max_log_bytes));
        const buf = try gpa.alloc(u8, len);
        errdefer gpa.free(buf);
        const n = try self.log.readPositionalAll(self.io, buf, 0);
        if (n != len) return error.UnexpectedEndOfFile;
        return buf;
    }

    /// Counts the blobs already on disk, stopping once there are too many anyway.
    fn blobsOnDisk(self: *Session) !BlobUse {
        var use: BlobUse = .{};
        const path = try std.fs.path.join(self.gpa, &.{ self.dir_path, "blobs" });
        defer self.gpa.free(path);
        var dir = try std.Io.Dir.cwd().openDir(self.io, path, .{ .iterate = true });
        defer dir.close(self.io);
        var it = dir.iterate();
        while (try it.next(self.io)) |e| {
            if (use.count >= self.max_blobs) break;
            const st = dir.statFile(self.io, e.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => continue, // deleted since it was listed
                else => return err,
            };
            use.count += 1;
            use.bytes +|= st.size;
        }
        return use;
    }

    /// Stores `bytes` and returns a handle ("b" ++ 16 hex) valid until `close`.
    /// `error.TooManyBlobs` past `max_blobs` or `max_blob_bytes`.
    /// Safe to call from concurrent tasks.
    pub fn putBlob(self: *Session, bytes: []const u8) ![]const u8 {
        try self.blob_mutex.lock(self.io);
        defer self.blob_mutex.unlock(self.io);
        const use = self.blob_use orelse try self.blobsOnDisk();
        self.blob_use = use;
        if (use.count >= self.max_blobs or use.bytes +| bytes.len > self.max_blob_bytes) return error.TooManyBlobs;
        var r: [8]u8 = undefined;
        self.io.random(&r);
        const hex = std.fmt.bytesToHex(r, .lower);
        const handle = try std.fmt.allocPrint(self.gpa, "b{s}", .{&hex});
        errdefer self.gpa.free(handle);
        const p = try std.fs.path.join(self.gpa, &.{ self.dir_path, "blobs", handle });
        defer self.gpa.free(p);
        // A failed write can leave part of the blob behind, so the next call counts again.
        self.blob_use = null;
        try std.Io.Dir.cwd().writeFile(self.io, .{
            .sub_path = p,
            .data = bytes,
            .flags = .{ .exclusive = true, .permissions = file_perm },
        });
        self.blob_use = .{ .count = use.count + 1, .bytes = use.bytes + bytes.len };
        try self.handles.append(self.gpa, handle);
        return handle;
    }

    /// Up to `limit` bytes of blob `handle` starting at `offset`. Caller owns the result.
    pub fn readBlob(self: *Session, gpa: std.mem.Allocator, handle: []const u8, offset: usize, limit: usize) ![]u8 {
        var f = try self.openBlob(handle);
        defer f.close(self.io);
        const size = try f.length(self.io);
        const start: u64 = @min(offset, size);
        const want: usize = @intCast(@min(size - start, limit, max_blob_read));
        const buf = try gpa.alloc(u8, want);
        errdefer gpa.free(buf);
        const n = try f.readPositionalAll(self.io, buf, start);
        if (n == want) return buf;
        return gpa.realloc(buf, n);
    }

    /// Total byte length of blob `handle`.
    pub fn blobSize(self: *Session, handle: []const u8) !u64 {
        var f = try self.openBlob(handle);
        defer f.close(self.io);
        return f.length(self.io);
    }

    /// Opens blob `handle` read-only. `error.BlobNotFound` for a malformed handle (it
    /// can then never name a path outside `blobs/`) or a missing blob.
    fn openBlob(self: *Session, handle: []const u8) !std.Io.File {
        if (!validBlobHandle(handle)) return error.BlobNotFound;
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const p = std.fmt.bufPrint(&buf, "{s}/blobs/{s}", .{ self.dir_path, handle }) catch return error.NameTooLong;
        return std.Io.Dir.cwd().openFile(self.io, p, .{}) catch |e| switch (e) {
            error.FileNotFound => error.BlobNotFound,
            else => e,
        };
    }

    /// Replaces `meta.json` atomically: write + fsync a temp file, then rename.
    pub fn writeMeta(self: *Session, meta: Meta) !void {
        const text = try std.json.Stringify.valueAlloc(self.gpa, meta, .{ .whitespace = .indent_2 });
        defer self.gpa.free(text);
        const tmp = try std.fs.path.join(self.gpa, &.{ self.dir_path, "meta.json.tmp" });
        defer self.gpa.free(tmp);
        const final = try std.fs.path.join(self.gpa, &.{ self.dir_path, "meta.json" });
        defer self.gpa.free(final);
        const cwd = std.Io.Dir.cwd();
        {
            var f = try cwd.createFile(self.io, tmp, .{ .permissions = file_perm });
            defer f.close(self.io);
            try f.writeStreamingAll(self.io, text);
            try f.sync(self.io);
        }
        try cwd.rename(tmp, cwd, final, self.io);
    }

    /// Releases the lock and frees the session.
    pub fn close(self: *Session) void {
        for (self.handles.items) |h| self.gpa.free(h);
        self.handles.deinit(self.gpa);
        self.log.close(self.io);
        self.lock.unlock(self.io);
        self.lock.close(self.io);
        self.gpa.free(self.dir_path);
        self.gpa.destroy(self);
    }
};

test "create, append, sync, reopen after close, read log" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var store = Store.init(gpa, io, home);
    const s = try store.create("/proj", "anthropic/x");
    const id = try gpa.dupe(u8, s.id);
    defer gpa.free(id);
    try s.append(.{ .message = .{ .role = .user, .text = "hello" } });
    try s.sync();
    s.close();
    const s2 = try store.open("/proj", id);
    defer s2.close();
    const log = try s2.logBytes(gpa);
    defer gpa.free(log);
    try std.testing.expect(std.mem.indexOf(u8, log, "\"hello\"") != null);
    const newest = (try store.newest(gpa, "/proj")).?;
    defer gpa.free(newest);
    try std.testing.expectEqualStrings(id, newest);
}

test "R27: list gives the project's sessions, last used first" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var store = Store.init(gpa, io, home);
    try std.testing.expectEqual(@as(usize, 0), (try store.list(arena.allocator(), "/p", 50)).len);
    var ids: [3][20]u8 = undefined;
    for (&ids, [_]i64{ 300, 100, 200 }) |*id, at| {
        const s = try store.create("/p", "m");
        defer s.close();
        @memcpy(id, s.id);
        try s.writeMeta(.{ .id = s.id, .project_root = "/p", .created_ms = 1, .updated_ms = at, .title = "t" });
    }
    const other = try store.create("/other", "m");
    other.close();
    const got = try store.list(arena.allocator(), "/p", 2);
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try std.testing.expectEqualStrings(&ids[0], got[0].id);
    try std.testing.expectEqualStrings(&ids[2], got[1].id);
}

test "list skips metas it cannot use and gives the caller only what it returns" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var store = Store.init(gpa, io, home);
    const title = try gpa.alloc(u8, 65 << 10);
    defer gpa.free(title);
    @memset(title, 't');
    const Kind = enum { good, missing, corrupt, oversized };
    for (0..24) |i| {
        const s = try store.create("/p", "m");
        defer s.close();
        const kind: Kind = @fromBackingInt(@intCast(i % 4));
        // Large, but of use: what `list` does not return must not fill the caller's arena.
        const model = title[0 .. 40 << 10];
        try s.writeMeta(.{ .id = s.id, .project_root = "/p", .created_ms = 1, .updated_ms = @intCast(i), .title = if (kind == .oversized) title else "ok", .model = model });
        const path = try std.fs.path.join(gpa, &.{ s.dir_path, "meta.json" });
        defer gpa.free(path);
        switch (kind) {
            .good, .oversized => {},
            .missing => try std.Io.Dir.cwd().deleteFile(io, path),
            .corrupt => try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "{\"id\":" }),
        }
    }
    var buf: [4096]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buf);
    const got = try store.list(fixed.allocator(), "/p", 50);
    try std.testing.expectEqual(@as(usize, 6), got.len);
    for (got, 0..) |s, i| {
        try std.testing.expectEqual(@as(i64, @intCast(20 - 4 * i)), s.updated_ms);
        try std.testing.expectEqualStrings("ok", s.title);
    }
}

test "list reads the metas of the newest sessions only" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var store = Store.init(gpa, io, home);
    store.max_listed_metas = 3;
    var ids: [10][20]u8 = undefined;
    for (&ids, 0..) |*id, i| {
        const s = try store.create("/p", "m");
        defer s.close();
        @memcpy(id, s.id);
        // The older the session, the later its last use.
        try s.writeMeta(.{ .id = s.id, .project_root = "/p", .created_ms = 1, .updated_ms = @intCast(100 - i) });
    }
    std.mem.sort([20]u8, &ids, {}, struct {
        fn newer(_: void, a: [20]u8, b: [20]u8) bool {
            return std.mem.lessThan(u8, &b, &a);
        }
    }.newer);
    const got = try store.list(arena.allocator(), "/p", 50);
    try std.testing.expectEqual(@as(usize, 3), got.len);
    for (got) |s| {
        const among = for (ids[0..3]) |*id| {
            if (std.mem.eql(u8, id, s.id)) break true;
        } else false;
        try std.testing.expect(among);
    }
    try std.testing.expectEqual(@as(usize, 1), (try store.list(arena.allocator(), "/p", 1)).len);
    try std.testing.expectEqual(@as(usize, 0), (try store.list(arena.allocator(), "/p", 0)).len);
}

test "second writer gets SessionInUse" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var store = Store.init(gpa, io, home);
    const s = try store.create("/proj", "m");
    defer s.close();
    try std.testing.expectError(error.SessionInUse, store.open("/proj", s.id));
}

test "blobs round-trip with offset and limit" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var store = Store.init(gpa, io, home);
    const s = try store.create("/proj", "m");
    defer s.close();
    const h = try s.putBlob("0123456789");
    const part = try s.readBlob(gpa, h, 3, 4);
    defer gpa.free(part);
    try std.testing.expectEqualStrings("3456", part);
    try std.testing.expectError(error.BlobNotFound, s.readBlob(gpa, "bdeadbeefdeadbeef", 0, 1));
    try std.testing.expectEqual(@as(u64, 10), try s.blobSize(h));
    try std.testing.expectError(error.BlobNotFound, s.blobSize("bdeadbeefdeadbeef"));
}

test "malformed blob handles never reach the filesystem" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var store = Store.init(gpa, io, home);
    const s = try store.create("/proj", "m");
    defer s.close();
    // A real file one level up from blobs/ that a traversal would reach.
    const bad = [_][]const u8{ "../meta.json", "b/../../meta.js", "b..............." ++ "/", "b000000000000000\x00", "bABCDEF0123456789", "b0123456789abcdef0", "b0123456789abcde", "", "../../../../etc/passwd", "c0123456789abcdef", "b0123456789abcd/." };
    for (bad) |h| {
        try std.testing.expect(!validBlobHandle(h));
        try std.testing.expectError(error.BlobNotFound, s.readBlob(gpa, h, 0, 16));
        try std.testing.expectError(error.BlobNotFound, s.blobSize(h));
    }
    try std.testing.expect(!validBlobHandle("b0123456789abcd\x00e"[0..17]));
    try std.testing.expect(validBlobHandle("b0123456789abcdef"));
}

test "open of a missing or malformed id is SessionNotFound" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var store = Store.init(gpa, io, home);
    try std.testing.expectError(error.SessionNotFound, store.open("/proj", "0000000003e8ffffffff"));
    try std.testing.expectError(error.SessionNotFound, store.open("/proj", "../../../../etc"));
    try std.testing.expectEqual(@as(?[]u8, null), try store.newest(gpa, "/proj"));
}

test "append past max_log_bytes is SessionFull and leaves the log intact" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var store = Store.init(gpa, io, home);
    const s = try store.create("/proj", "m");
    defer s.close();
    try s.append(.{ .turn_start = .{ .model = "m" } });
    const real_len = s.log_len;
    s.log_len = max_log_bytes - 4;
    try std.testing.expectError(error.SessionFull, s.append(.{ .turn_end = .{ .status = "ok" } }));
    try std.testing.expectEqual(max_log_bytes - 4, s.log_len);
    s.log_len = real_len;
    const log = try s.logBytes(gpa);
    defer gpa.free(log);
    try std.testing.expectEqualStrings("{\"turn_start\":{\"model\":\"m\"}}\n", log);
}

test "meta, index, and newest per project; files are private" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var store = Store.init(gpa, io, home);
    const a = try store.create("/a", "m1");
    defer a.close();
    try io.sleep(.fromMilliseconds(2), .awake);
    const b = try store.create("/b", "m2");
    defer b.close();
    try a.writeMeta(.{ .id = a.id, .project_root = "/a", .created_ms = 1, .updated_ms = 2, .title = "t" });

    const meta_path = try std.fs.path.join(gpa, &.{ a.dir_path, "meta.json" });
    defer gpa.free(meta_path);
    const meta_text = try std.Io.Dir.cwd().readFileAlloc(io, meta_path, gpa, .limited(1 << 16));
    defer gpa.free(meta_text);
    const meta = try std.json.parseFromSlice(Meta, gpa, meta_text, .{});
    defer meta.deinit();
    try std.testing.expectEqualStrings("t", meta.value.title);
    try std.testing.expectEqual(@as(i64, 2), meta.value.updated_ms);

    const na = (try store.newest(gpa, "/a")).?;
    defer gpa.free(na);
    try std.testing.expectEqualStrings(a.id, na);
    const nb = (try store.newest(gpa, "/b")).?;
    defer gpa.free(nb);
    try std.testing.expectEqualStrings(b.id, nb);
    try std.testing.expectEqual(@as(?[]u8, null), try store.newest(gpa, "/c"));

    if (@hasDecl(Permissions, "fromMode")) {
        const log_path = try std.fs.path.join(gpa, &.{ a.dir_path, "log.jsonl" });
        defer gpa.free(log_path);
        const st = try std.Io.Dir.cwd().statFile(io, log_path, .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0), st.permissions.toMode() & 0o077);
        const dst = try std.Io.Dir.cwd().statFile(io, a.dir_path, .{});
        try std.testing.expectEqual(@as(std.posix.mode_t, 0), dst.permissions.toMode() & 0o077);
    }
}

test "blob caps hold within a run and after a resume" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var store = Store.init(gpa, io, home);
    const s = try store.create("/proj", "m");
    const id = try gpa.dupe(u8, s.id);
    defer gpa.free(id);
    s.max_blobs = 2;
    _ = try s.putBlob("aaaa");
    _ = try s.putBlob("bbbb");
    try std.testing.expectError(error.TooManyBlobs, s.putBlob("c"));
    s.close();

    const again = try store.open("/proj", id);
    defer again.close();
    again.max_blob_bytes = 10; // 8 are on disk
    try std.testing.expectError(error.TooManyBlobs, again.putBlob("123"));
    const h = try again.putBlob("12");
    try std.testing.expectEqual(@as(u64, 2), try again.blobSize(h));
    try std.testing.expectError(error.TooManyBlobs, again.putBlob("1"));
}

test "a failed blob write is followed by a fresh count" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var store = Store.init(gpa, io, home);
    const s = try store.create("/proj", "m");
    defer s.close();
    s.max_blob_bytes = 10;
    _ = try s.putBlob("a");
    var dir = try std.Io.Dir.cwd().openDir(io, s.dir_path, .{});
    defer dir.close(io);
    try dir.deleteTree(io, "blobs");
    try std.testing.expectError(error.FileNotFound, s.putBlob("b"));
    // Stands in for the part of a blob that a full disk leaves behind.
    try dir.createDir(io, "blobs", dir_perm);
    try dir.writeFile(io, .{ .sub_path = "blobs/b0123456789abcdef", .data = "12345678" });
    try std.testing.expectError(error.TooManyBlobs, s.putBlob("123"));
    _ = try s.putBlob("12");
}

fn reopenWithTail(tail: []const u8) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var store = Store.init(gpa, io, home);
    const s = try store.create("/proj", "m");
    const id = try gpa.dupe(u8, s.id);
    defer gpa.free(id);
    const log_path = try std.fs.path.join(gpa, &.{ s.dir_path, "log.jsonl" });
    defer gpa.free(log_path);
    s.close();
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = log_path, .data = tail });

    const s2 = try store.open("/proj", id);
    defer s2.close();
    try s2.append(.{ .turn_start = .{ .model = "m" } });
    const log = try s2.logBytes(gpa);
    defer gpa.free(log);
    const kept = tail[0..if (std.mem.lastIndexOfScalar(u8, tail, '\n')) |i| i + 1 else 0];
    try std.testing.expect(std.mem.startsWith(u8, log, kept));
    const new = log[kept.len..];
    try std.testing.expectEqualStrings("{\"turn_start\":{\"model\":\"m\"}}\n", new);
    var lines = std.mem.splitScalar(u8, log[0 .. log.len - 1], '\n');
    while (lines.next()) |line| {
        const p = try std.json.parseFromSlice(Record, gpa, line, .{});
        p.deinit();
    }
    const on_disk = try std.Io.Dir.cwd().readFileAlloc(io, log_path, gpa, .limited(1 << 20));
    defer gpa.free(on_disk);
    try std.testing.expectEqualStrings(log, on_disk);
}

test "reopen drops a torn trailing line" {
    try reopenWithTail("{\"message\":");
}

test "reopen keeps complete lines before a torn fragment" {
    try reopenWithTail("{\"turn_end\":{\"status\":\"ok\"}}\n{\"message\":{\"ro");
}

test "reopen drops a torn line longer than one scan chunk" {
    const gpa = std.testing.allocator;
    const tail = try gpa.alloc(u8, 10_000 + 40);
    defer gpa.free(tail);
    const head = "{\"turn_end\":{\"status\":\"ok\"}}\n";
    @memcpy(tail[0..head.len], head);
    @memset(tail[head.len..], 'x');
    try reopenWithTail(tail);
}

test "M3c R8: the meta keeps a mode, and a meta without one reads as empty" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var store = Store.init(gpa, io, home);
    const s = try store.create("/a", "fake/m");
    defer s.close();
    try s.writeMeta(.{ .id = s.id, .project_root = "/a", .created_ms = 1, .updated_ms = 2, .model = "fake/m", .mode = "accept-edits" });
    const meta_path = try std.fs.path.join(gpa, &.{ s.dir_path, "meta.json" });
    defer gpa.free(meta_path);
    const text = try std.Io.Dir.cwd().readFileAlloc(io, meta_path, gpa, .limited(1 << 16));
    defer gpa.free(text);
    const meta = try std.json.parseFromSlice(Meta, gpa, text, .{ .ignore_unknown_fields = true });
    defer meta.deinit();
    try std.testing.expectEqualStrings("accept-edits", meta.value.mode);
    const old = try std.json.parseFromSlice(Meta, gpa, "{\"id\":\"x\",\"project_root\":\"/a\",\"created_ms\":1,\"updated_ms\":1}", .{ .ignore_unknown_fields = true });
    defer old.deinit();
    try std.testing.expectEqualStrings("", old.value.mode);
}

test "C1 R8: newest is the session used last; equal times go to the greater id; a child is passed by" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var store = Store.init(gpa, io, home);
    // Ids sort by their millisecond: one apart, A's id is the smaller.
    const a = try store.create("/p", "m");
    const a_id = a.id_buf;
    try io.sleep(.fromMilliseconds(2), .awake);
    const b = try store.create("/p", "m");
    const b_id = b.id_buf;
    try b.writeMeta(.{ .id = b.id, .project_root = "/p", .created_ms = 1, .updated_ms = 100 });
    try a.writeMeta(.{ .id = a.id, .project_root = "/p", .created_ms = 1, .updated_ms = 200 });
    a.close();
    b.close();
    {
        const n = (try store.newest(gpa, "/p")).?;
        defer gpa.free(n);
        try std.testing.expectEqualStrings(&a_id, n);
    }
    // A child used later is never continued.
    try io.sleep(.fromMilliseconds(2), .awake);
    const c = try store.createChild("/p", "m", &a_id, "explore", "Find x");
    try c.writeMeta(.{ .id = c.id, .project_root = "/p", .created_ms = 1, .updated_ms = 300, .parent = &a_id, .agent = "explore" });
    c.close();
    {
        const n = (try store.newest(gpa, "/p")).?;
        defer gpa.free(n);
        try std.testing.expectEqualStrings(&a_id, n);
    }
    // Equal times: the greater id, B.
    const b2 = try store.open("/p", &b_id);
    try b2.writeMeta(.{ .id = b2.id, .project_root = "/p", .created_ms = 1, .updated_ms = 200 });
    b2.close();
    {
        const n = (try store.newest(gpa, "/p")).?;
        defer gpa.free(n);
        try std.testing.expectEqualStrings(&b_id, n);
    }
    try std.testing.expectEqual(@as(?[]u8, null), try store.newest(gpa, "/other"));
}

test "C1 R9: discard deletes a closed session's folder; -r then finds it no more and newest passes it by" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var store = Store.init(gpa, io, home);
    const a = try store.create("/p", "m");
    const a_id = a.id_buf;
    a.close();
    try io.sleep(.fromMilliseconds(2), .awake);
    const b = try store.create("/p", "m");
    const b_id = b.id_buf;
    const b_dir = try gpa.dupe(u8, b.dir_path);
    defer gpa.free(b_dir);
    b.close();
    try store.discard("/p", &b_id);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, b_dir, .{}));
    try std.testing.expectError(error.SessionNotFound, store.open("/p", &b_id));
    // Its index line stays; `newest` reads the folders.
    const index = try tmp.dir.readFileAlloc(io, "sessions/index.jsonl", gpa, .limited(1 << 20));
    defer gpa.free(index);
    try std.testing.expect(std.mem.indexOf(u8, index, &b_id) != null);
    const n = (try store.newest(gpa, "/p")).?;
    defer gpa.free(n);
    try std.testing.expectEqualStrings(&a_id, n);
    // Again: nothing is left to delete, and that is no error. A bad id names no folder.
    try store.discard("/p", &b_id);
    try std.testing.expectError(error.SessionNotFound, store.discard("/p", "../../x"));
}
