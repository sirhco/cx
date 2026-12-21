//! Where skills are found (M2c R25, R27): `<name>/SKILL.md` in `~/.cx/skills`, then the project
//! root's `.cx/skills`, `.claude/skills` and `.agents/skills`. The first of a name wins. Files are
//! opened as regular files only, so a pipe or a device in a repository holds nothing up.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const frontmatter = @import("frontmatter.zig");

pub const Origin = enum { user, cx, claude, agents };

/// As `/skills` names the folder.
pub fn folderName(o: Origin) []const u8 {
    return switch (o) {
        .user => "~/.cx/skills",
        .cx => ".cx/skills",
        .claude => ".claude/skills",
        .agents => ".agents/skills",
    };
}

pub const Skill = struct {
    name: []const u8,
    /// One line, at most 1,024 characters.
    description: []const u8,
    /// The skill's folder, absolute, as found.
    dir: []const u8,
    /// Its `SKILL.md`.
    file: []const u8,
    origin: Origin,
    /// C1 R19: the real project root, for a project's skill: `load` checks that `SKILL.md` is
    /// still inside it. Null for a user skill (`~/.cx/skills`), which may link anywhere.
    inside: ?[]const u8 = null,
};
pub const Shadowed = struct { name: []const u8, dir: []const u8, origin: Origin, by: Origin };
pub const Skipped = struct { dir: []const u8, origin: Origin, reason: []const u8 };

/// Everything in `arena`.
pub const Set = struct {
    arena: std.heap.ArenaAllocator,
    skills: []const Skill = &.{},
    shadowed: []const Shadowed = &.{},
    skipped: []const Skipped = &.{},
    /// Lines such as "more than 200 skills; 3 left out".
    notes: []const []const u8 = &.{},
    /// Real paths of the skills' folders (R32), one per skill.
    dirs: []const []const u8 = &.{},

    pub fn empty(gpa: std.mem.Allocator) Set {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(s: *Set) void {
        s.arena.deinit();
        s.* = undefined;
    }

    pub fn get(s: *const Set, name: []const u8) ?Skill {
        for (s.skills) |k| if (std.mem.eql(u8, k.name, name)) return k;
        return null;
    }
};

pub const max_folders = 256;
pub const max_skills = 200;
pub const max_file_bytes = 256 * 1024;
/// Most entries of one skills folder that are looked at, before the 256 first by name are taken.
pub const max_listed = 4096;

pub const outside_text = "links to a place outside the project";
pub const too_large_text = "SKILL.md is larger than 256 KiB";
pub const now_outside_text = "SKILL.md is now outside the project";

const Found = struct {
    gpa: std.mem.Allocator,
    a: std.mem.Allocator,
    io: std.Io,
    skills: std.ArrayList(Skill) = .empty,
    dirs: std.ArrayList([]const u8) = .empty,
    shadowed: std.ArrayList(Shadowed) = .empty,
    skipped: std.ArrayList(Skipped) = .empty,
    notes: std.ArrayList([]const u8) = .empty,
    /// Valid skills past `max_skills`.
    left_out: usize = 0,
};

/// R25, R27. `home` is CX_HOME; `root` the project root. What cannot be read is skipped or noted,
/// never an error.
pub fn find(gpa: std.mem.Allocator, io: std.Io, home: []const u8, root: []const u8) error{ OutOfMemory, Canceled }!Set {
    var set: Set = .empty(gpa);
    errdefer set.arena.deinit();
    const a = set.arena.allocator();
    var f: Found = .{ .gpa = gpa, .a = a, .io = io };
    try folder(&f, try std.fs.path.join(a, &.{ home, "skills" }), .user, null);
    // A root that does not resolve confines nothing: no project skills then.
    if (try realPath(a, io, root)) |real_root| {
        for ([_]struct { []const u8, Origin }{ .{ ".cx/skills", .cx }, .{ ".claude/skills", .claude }, .{ ".agents/skills", .agents } }) |x|
            try folder(&f, try std.fs.path.join(a, &.{ root, x[0] }), x[1], real_root);
    }
    if (f.left_out > 0) try f.notes.append(a, try std.fmt.allocPrint(a, "more than {d} skills; {d} left out", .{ max_skills, f.left_out }));
    set.skills = f.skills.items;
    set.dirs = f.dirs.items;
    set.shadowed = f.shadowed.items;
    set.skipped = f.skipped.items;
    set.notes = f.notes.items;
    return set;
}

/// One skills folder. `inside`: the real project root, for a project's folder.
fn folder(f: *Found, path: []const u8, origin: Origin, inside: ?[]const u8) !void {
    const a = f.a;
    var dir = std.Io.Dir.cwd().openDir(f.io, path, .{ .iterate = true }) catch |e| switch (e) {
        error.Canceled => return error.Canceled,
        error.FileNotFound, error.NotDir => return,
        else => return f.notes.append(a, try std.fmt.allocPrint(a, "{s}: cannot be read ({t})", .{ folderName(origin), e })),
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
        if (entry.name.len == 0 or entry.name[0] == '.') continue;
        // A skill is a folder, or a link to one.
        switch (entry.kind) {
            .directory, .sym_link, .unknown => {},
            else => continue,
        }
        try names.append(a, try a.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, l: []const u8, r: []const u8) bool {
            return std.mem.order(u8, l, r) == .lt;
        }
    }.lt);
    if (names.items.len > max_folders) {
        try f.notes.append(a, try std.fmt.allocPrint(a, "{s}: more than {d} folders; the last {d} by name are not read", .{ folderName(origin), max_folders, names.items.len - max_folders }));
        names.items.len = max_folders;
    }
    for (names.items) |name| try one(f, try std.fs.path.join(a, &.{ path, name }), origin, inside);
}

fn one(f: *Found, dir: []const u8, origin: Origin, inside: ?[]const u8) !void {
    const a = f.a;
    const file = try std.fs.path.join(a, &.{ dir, "SKILL.md" });
    // Not a folder, or no SKILL.md in it: no skill, and nothing to say.
    const real_dir = try realPath(a, f.io, dir) orelse return;
    const real_file = try realPath(a, f.io, file) orelse return;
    if (inside) |root| if (!below(real_dir, root) or !below(real_file, root))
        return f.skipped.append(a, .{ .dir = dir, .origin = origin, .reason = outside_text });
    // The text, and what `parse` builds from it, live in a scratch arena freed when this file is
    // done: the set lives for the whole conversation, and a repository could fill it with up to
    // 768 files of 256 KiB. Only paths, the name and the one-line description are copied into it;
    // a skipped skill's reason is a constant of `frontmatter` or made here in `a`.
    var scratch: std.heap.ArenaAllocator = .init(f.gpa);
    defer scratch.deinit();
    const text = shared.regular_file.readAlloc(f.io, file, scratch.allocator(), max_file_bytes + 1) catch |e| {
        if (e == error.Canceled) return error.Canceled;
        if (e == error.OutOfMemory) return error.OutOfMemory;
        if (e == error.IsDir) return;
        const reason = switch (e) {
            error.StreamTooLong => too_large_text,
            error.NotRegularFile => "SKILL.md is not a regular file",
            else => try std.fmt.allocPrint(a, "SKILL.md cannot be read ({t})", .{e}),
        };
        return f.skipped.append(a, .{ .dir = dir, .origin = origin, .reason = reason });
    };
    const front = switch (try frontmatter.parse(scratch.allocator(), text)) {
        .bad => |why| return f.skipped.append(a, .{ .dir = dir, .origin = origin, .reason = why }),
        .ok => |x| x,
    };
    for (f.skills.items) |s| if (std.mem.eql(u8, s.name, front.name))
        return f.shadowed.append(a, .{ .name = try a.dupe(u8, front.name), .dir = dir, .origin = origin, .by = s.origin });
    if (f.skills.items.len == max_skills) {
        f.left_out += 1;
        return;
    }
    const line = try shared.sanitize.line(a, front.description);
    try f.skills.append(a, .{ .name = try a.dupe(u8, front.name), .description = line, .dir = dir, .file = file, .origin = origin, .inside = inside });
    try f.dirs.append(a, real_dir);
}

/// Null when there is nothing at `path`, or it cannot be followed.
fn realPath(a: std.mem.Allocator, io: std.Io, path: []const u8) error{ OutOfMemory, Canceled }!?[]const u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(io, path, a) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        else => null,
    };
}

fn below(path: []const u8, folder_: []const u8) bool {
    return std.mem.startsWith(u8, path, folder_) and (path.len == folder_.len or path[folder_.len] == '/');
}

pub const Loaded = union(enum) { body: []const u8, failed: []const u8 };

/// R29: `SKILL.md` read again, the body without front matter. C1 R19: a project skill's file is
/// opened, and the real path of what was opened must still be inside the real project root, as
/// discovery checked; the body is read from that same descriptor, so a swap cannot get between.
pub fn load(a: std.mem.Allocator, io: std.Io, skill: Skill) error{ OutOfMemory, Canceled }!Loaded {
    var file = shared.regular_file.open(io, skill.file, .{}) catch |e| return switch (e) {
        error.Canceled => error.Canceled,
        else => .{ .failed = try std.fmt.allocPrint(a, "{t}", .{e}) },
    };
    defer file.close(io);
    if (skill.inside) |root| if (!try opensInside(a, io, file, root)) return .{ .failed = now_outside_text };
    const text = shared.regular_file.readOpenAlloc(io, file, a, max_file_bytes + 1) catch |e| return switch (e) {
        error.Canceled => error.Canceled,
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => .{ .failed = too_large_text },
        else => .{ .failed = try std.fmt.allocPrint(a, "{t}", .{e}) },
    };
    return .{ .body = frontmatter.body(text) };
}

/// C1 R19: true when the open `file` is below `root` (a real path). False, too, when where it
/// is cannot be told: its path does not resolve, or now names another file (Linux gives a file
/// deleted meanwhile another name).
fn opensInside(a: std.mem.Allocator, io: std.Io, file: std.Io.File, root: []const u8) error{ OutOfMemory, Canceled }!bool {
    const buf = try a.alloc(u8, std.Io.Dir.max_path_bytes);
    defer a.free(buf);
    const path = buf[0 .. file.realPath(io, buf) catch |e| return if (e == error.Canceled) error.Canceled else false];
    const there = std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch |e|
        return if (e == error.Canceled) error.Canceled else false;
    const opened = file.stat(io) catch |e| return if (e == error.Canceled) error.Canceled else false;
    return there.inode == opened.inode and below(path, root);
}

const Fixture = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    home: []const u8,
    root: []const u8,
    base: []const u8,

    fn init() !Fixture {
        const io = std.testing.io;
        var f: Fixture = .{ .tmp = std.testing.tmpDir(.{}), .arena = .init(std.testing.allocator), .home = "", .root = "", .base = "" };
        try f.tmp.dir.createDirPath(io, "home");
        try f.tmp.dir.createDirPath(io, "repo/.git");
        const a = f.arena.allocator();
        f.base = try f.tmp.dir.realPathFileAlloc(io, ".", a);
        f.home = try std.fs.path.join(a, &.{ f.base, "home" });
        f.root = try std.fs.path.join(a, &.{ f.base, "repo" });
        return f;
    }
    fn deinit(f: *Fixture) void {
        f.arena.deinit();
        f.tmp.cleanup();
    }
    /// A skill `name` in `folder` (relative to the temp dir) under the folder name `sub`.
    fn skill(f: *Fixture, folder_: []const u8, sub: []const u8, name: []const u8, description: []const u8) !void {
        const a = f.arena.allocator();
        const dir = try std.fs.path.join(a, &.{ folder_, sub });
        try f.tmp.dir.createDirPath(std.testing.io, dir);
        try f.tmp.dir.writeFile(std.testing.io, .{ .sub_path = try std.fs.path.join(a, &.{ dir, "SKILL.md" }), .data = try std.fmt.allocPrint(a, "---\nname: {s}\ndescription: {s}\n---\nBody of {s}\n", .{ name, description, name }) });
    }
    fn find_(f: *Fixture) !Set {
        return find(std.testing.allocator, std.testing.io, f.home, f.root);
    }
};

test "R25: the user's skills first, then .cx, .claude and .agents; the others of a name are shadowed" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.skill("repo/.agents/skills", "a", "same", "agents");
    try f.skill("repo/.claude/skills", "c", "same", "claude");
    try f.skill("repo/.cx/skills", "x", "same", "cx");
    try f.skill("repo/.agents/skills", "only", "only-agents", "only here");
    var s = try f.find_();
    defer s.deinit();
    try std.testing.expectEqual(@as(usize, 2), s.skills.len);
    try std.testing.expectEqualStrings("cx", s.get("same").?.description);
    try std.testing.expectEqual(Origin.cx, s.get("same").?.origin);
    try std.testing.expectEqual(Origin.agents, s.get("only-agents").?.origin);
    try std.testing.expectEqual(@as(usize, 2), s.shadowed.len);
    try std.testing.expectEqual(Origin.claude, s.shadowed[0].origin);
    try std.testing.expectEqual(Origin.cx, s.shadowed[0].by);
    try std.testing.expectEqual(Origin.agents, s.shadowed[1].origin);
    // The user's wins over all of them; its name need not be the folder's.
    try f.skill("home/skills", "folder-name", "same", "user");
    var u = try f.find_();
    defer u.deinit();
    try std.testing.expectEqual(Origin.user, u.get("same").?.origin);
    try std.testing.expect(std.mem.endsWith(u8, u.get("same").?.dir, "home/skills/folder-name"));
    try std.testing.expectEqual(@as(usize, 3), u.shadowed.len);
    try std.testing.expectEqual(u.skills.len, u.dirs.len);
}

test "R26: a skill without a valid name and description is skipped with its reason" {
    var f = try Fixture.init();
    defer f.deinit();
    const io = std.testing.io;
    try f.skill("repo/.cx/skills", "bad", "Bad Name", "d");
    try f.tmp.dir.createDirPath(io, "repo/.cx/skills/plain");
    try f.tmp.dir.writeFile(io, .{ .sub_path = "repo/.cx/skills/plain/SKILL.md", .data = "no front matter\n" });
    // A folder without SKILL.md, and a file, are no skills at all.
    try f.tmp.dir.createDirPath(io, "repo/.cx/skills/empty");
    try f.tmp.dir.writeFile(io, .{ .sub_path = "repo/.cx/skills/README.md", .data = "x" });
    var s = try f.find_();
    defer s.deinit();
    try std.testing.expectEqual(@as(usize, 0), s.skills.len);
    try std.testing.expectEqual(@as(usize, 2), s.skipped.len);
    try std.testing.expectEqualStrings(frontmatter.bad_name, s.skipped[0].reason);
    try std.testing.expectEqualStrings(frontmatter.no_block, s.skipped[1].reason);
}

test "R27: 257 folders: the last by name is not read" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    // One name for all: only the first is a skill, the others are shadowed, and none is left out.
    for (0..max_folders + 1) |i| try f.skill("home/skills", try std.fmt.allocPrint(a, "s{d:0>3}", .{i}), "same", "d");
    var s = try f.find_();
    defer s.deinit();
    try std.testing.expectEqual(@as(usize, 1), s.skills.len);
    try std.testing.expectEqual(@as(usize, max_folders - 1), s.shadowed.len);
    try std.testing.expect(std.mem.endsWith(u8, s.shadowed[s.shadowed.len - 1].dir, "/s255"));
    try std.testing.expectEqualStrings("~/.cx/skills: more than 256 folders; the last 1 by name are not read", s.notes[0]);
}

test "R27: 201 skills over the four folders: the 201st in R25's order is left out, with one note" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const folders = [_][]const u8{ "home/skills", "repo/.cx/skills", "repo/.claude/skills", "repo/.agents/skills" };
    for (0..max_skills + 1) |i| {
        const n = try std.fmt.allocPrint(a, "k{d:0>3}", .{i});
        try f.skill(folders[i / 51], n, n, "d");
    }
    var s = try f.find_();
    defer s.deinit();
    try std.testing.expectEqual(@as(usize, max_skills), s.skills.len);
    try std.testing.expect(s.get("k200") == null);
    try std.testing.expectEqual(Origin.agents, s.get("k199").?.origin);
    try std.testing.expectEqual(@as(usize, 1), s.notes.len);
    try std.testing.expectEqualStrings("more than 200 skills; 1 left out", s.notes[0]);
}

test "R27: a SKILL.md over 256 KiB is skipped, one of 256 KiB is read" {
    var f = try Fixture.init();
    defer f.deinit();
    const io = std.testing.io;
    const head = "---\nname: big\ndescription: d\n---\n";
    const gpa = std.testing.allocator;
    for ([_]usize{ max_file_bytes, max_file_bytes + 1 }) |size| {
        const data = try gpa.alloc(u8, size);
        defer gpa.free(data);
        @memset(data, 'x');
        @memcpy(data[0..head.len], head);
        try f.tmp.dir.createDirPath(io, "home/skills/big");
        try f.tmp.dir.writeFile(io, .{ .sub_path = "home/skills/big/SKILL.md", .data = data });
        var s = try f.find_();
        defer s.deinit();
        if (size == max_file_bytes) {
            try std.testing.expect(s.get("big") != null);
        } else {
            try std.testing.expect(s.get("big") == null);
            try std.testing.expectEqualStrings(too_large_text, s.skipped[0].reason);
        }
    }
}

test "R27: a project's links outside the root are skipped; the user's may link anywhere" {
    var f = try Fixture.init();
    defer f.deinit();
    const io = std.testing.io;
    try f.skill("elsewhere", "out", "out", "outside");
    try f.skill("elsewhere", "file", "file", "outside file");
    const a = f.arena.allocator();
    const out = try std.fs.path.join(a, &.{ f.base, "elsewhere/out" });
    try f.tmp.dir.createDirPath(io, "repo/.cx/skills/file");
    try f.tmp.dir.createDirPath(io, "home/skills");
    try f.tmp.dir.symLink(io, out, "repo/.cx/skills/out", .{ .is_directory = true });
    try f.tmp.dir.symLink(io, try std.fs.path.join(a, &.{ f.base, "elsewhere/file/SKILL.md" }), "repo/.cx/skills/file/SKILL.md", .{});
    try f.tmp.dir.symLink(io, out, "home/skills/linked", .{ .is_directory = true });
    // A link that stays inside is fine.
    try f.skill("repo/docs", "in", "inside", "in");
    try f.tmp.dir.symLink(io, try std.fs.path.join(a, &.{ f.root, "docs/in" }), "repo/.cx/skills/in", .{ .is_directory = true });
    var s = try f.find_();
    defer s.deinit();
    try std.testing.expectEqual(Origin.user, s.get("out").?.origin);
    try std.testing.expect(s.get("file") == null);
    try std.testing.expect(s.get("inside") != null);
    try std.testing.expectEqual(@as(usize, 2), s.skipped.len);
    for (s.skipped) |k| try std.testing.expectEqualStrings(outside_text, k.reason);
    // R32: the real folders.
    for (s.skills, s.dirs) |k, d| {
        if (std.mem.eql(u8, k.name, "out")) try std.testing.expectEqualStrings(out, d);
        if (std.mem.eql(u8, k.name, "inside")) try std.testing.expect(std.mem.endsWith(u8, d, "repo/docs/in"));
    }
}

test "R27: the text of a SKILL.md is not kept, whether the skill is found, shadowed or skipped" {
    var f = try Fixture.init();
    defer f.deinit();
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    const heads = [_]struct { []const u8, []const u8 }{
        .{ "home/skills/a", "---\nname: big\ndescription: d\n---\n" },
        .{ "repo/.cx/skills/b", "---\nname: big\ndescription: d\n---\n" },
        .{ "repo/.claude/skills/c", "---\nname: Bad\ndescription: d\n---\n" },
    };
    for (heads) |h| {
        const data = try gpa.alloc(u8, max_file_bytes);
        defer gpa.free(data);
        @memset(data, 'x');
        @memcpy(data[0..h[1].len], h[1]);
        try f.tmp.dir.createDirPath(io, h[0]);
        try f.tmp.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(f.arena.allocator(), &.{ h[0], "SKILL.md" }), .data = data });
    }
    var s = try f.find_();
    defer s.deinit();
    try std.testing.expect(s.get("big") != null);
    try std.testing.expectEqual(@as(usize, 1), s.shadowed.len);
    try std.testing.expectEqual(@as(usize, 1), s.skipped.len);
    // Three files of 256 KiB were read; the set holds paths and names only.
    try std.testing.expect(s.arena.queryCapacity() < 64 * 1024);
}

test "R27: a SKILL.md that is a pipe is skipped without waiting" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.tmp.dir.createDirPath(std.testing.io, "repo/.claude/skills/p");
    try shared.regular_file.makePipe(try std.fs.path.join(f.arena.allocator(), &.{ f.root, ".claude/skills/p/SKILL.md" }));
    var s = try f.find_();
    defer s.deinit();
    try std.testing.expectEqualStrings("SKILL.md is not a regular file", s.skipped[0].reason);
}

test "R29: load reads the file again and gives the body without front matter" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.skill("home/skills", "a", "a", "d");
    var s = try f.find_();
    defer s.deinit();
    const k = s.get("a").?;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("Body of a\n", (try load(arena.allocator(), std.testing.io, k)).body);
    try f.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "home/skills/a/SKILL.md", .data = "---\nname: a\ndescription: d\n---\nChanged\n" });
    try std.testing.expectEqualStrings("Changed\n", (try load(arena.allocator(), std.testing.io, k)).body);
    try f.tmp.dir.deleteFile(std.testing.io, "home/skills/a/SKILL.md");
    try std.testing.expectEqualStrings("FileNotFound", (try load(arena.allocator(), std.testing.io, k)).failed);
}

test "C1 R19: a project skill whose SKILL.md now links outside the root fails to load; a user skill may link anywhere" {
    var f = try Fixture.init();
    defer f.deinit();
    const io = std.testing.io;
    const a = f.arena.allocator();
    try f.skill("repo/.cx/skills", "p", "p", "project");
    try f.skill("home/skills", "u", "u", "user");
    try f.skill("elsewhere", "x", "x", "outside");
    var s = try f.find_();
    defer s.deinit();
    const p = s.get("p").?;
    const u = s.get("u").?;
    try std.testing.expect(p.inside != null);
    try std.testing.expect(u.inside == null);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("Body of p\n", (try load(arena.allocator(), io, p)).body);
    // After discovery, both files are swapped for links to a file outside the project.
    const outside = try std.fs.path.join(a, &.{ f.base, "elsewhere/x/SKILL.md" });
    for ([_][]const u8{ "repo/.cx/skills/p/SKILL.md", "home/skills/u/SKILL.md" }) |file| {
        try f.tmp.dir.deleteFile(io, file);
        try f.tmp.dir.symLink(io, outside, file, .{});
    }
    try std.testing.expectEqualStrings(now_outside_text, (try load(arena.allocator(), io, p)).failed);
    try std.testing.expectEqualStrings("Body of x\n", (try load(arena.allocator(), io, u)).body);
}

test "C1 R19: an opened SKILL.md whose place cannot be told is refused, not read" {
    var f = try Fixture.init();
    defer f.deinit();
    const io = std.testing.io;
    try f.skill("repo/.cx/skills", "p", "p", "project");
    const real_root = try f.tmp.dir.realPathFileAlloc(io, "repo", f.arena.allocator());
    const path = try std.fs.path.join(f.arena.allocator(), &.{ f.root, ".cx/skills/p/SKILL.md" });
    var file = try shared.regular_file.open(io, path, .{});
    defer file.close(io);
    try std.testing.expect(try opensInside(std.testing.allocator, io, file, real_root));
    // Deleted while open: its path no longer names it.
    try f.tmp.dir.deleteFile(io, "repo/.cx/skills/p/SKILL.md");
    try std.testing.expect(!try opensInside(std.testing.allocator, io, file, real_root));
}
