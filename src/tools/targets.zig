//! What a tool call touches, and all that has to be known about it for a decision: real paths,
//! whether they are secret or private, what a command would do. Everything is read from disk
//! here, so that `permissions.decide` needs no I/O.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("../shared/shared.zig");
const permissions = @import("../permissions/permissions.zig");
const tool = @import("tool.zig");
const patch = @import("patch.zig");
const registry = @import("registry.zig");
const shell_tool = @import("shell_tool.zig");
const state_guard = @import("state_guard.zig");
const git_files = @import("git_files.zig");
const chat = shared.chat;
const command = permissions.command;
const danger = permissions.danger;
const Context = tool.Context;
const Target = permissions.Target;
const Places = permissions.patterns.Places;

pub const Facts = struct {
    targets: []const Target = &.{},
    /// For `Context.decided`.
    paths: []const tool.Decided = &.{},
    /// For `Context.git_dir`, when the command runs because it is read-only.
    git_dir: ?[]const u8 = null,
};

/// Most different names of a command whose files are looked at. With more of them, a line that could
/// run without a question is dangerous.
const max_looked_at = 1024;
/// Most files of a command that rules about reading are compared with. With more, each may match.
const max_reads = 1024;

/// The project and the user's home folder, with symlinks resolved. All in `arena`.
pub fn places(arena: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, root: []const u8) !Places {
    const home = if (env.get("HOME")) |h| (if (h.len > 0 and h[0] == '/') try std.fs.path.resolvePosix(arena, &.{h}) else null) else null;
    return .{
        .root = try arena.dupe(u8, root),
        .real_root = try state_guard.realPath(arena, io, root) orelse try arena.dupe(u8, root),
        .home = home,
        .real_home = if (home) |h| try state_guard.realPath(arena, io, h) orelse h else null,
    };
}

/// No targets for a call that only keeps books, and for one whose arguments the tool will
/// refuse. Fails only with `error.OutOfMemory` and `error.Canceled`.
pub fn collect(ctx: *Context, at: Places, t: tool.Tool, call: chat.ToolCall) error{ OutOfMemory, Canceled }!Facts {
    return collectAny(ctx, at, t, call) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        // The arguments: the tool tells what is wrong with them.
        error.InvalidArguments, error.InvalidPatch => .{},
        // Not known what it touches: that is for the user to decide, whatever is allowed.
        else => .{ .targets = try ctx.arena.dupe(Target, &.{.{
            .text = t.name,
            .danger = try std.fmt.allocPrint(ctx.arena, "cx cannot tell what it touches ({t})", .{e}),
            .subject = .other,
        }}) },
    };
}

fn collectAny(ctx: *Context, at: Places, t: tool.Tool, call: chat.ToolCall) !Facts {
    var c: Collector = .{ .ctx = ctx, .at = at, .guard = try state_guard.Guard.init(ctx.arena, ctx.io, ctx.env, ctx.mounts) };
    if (call.args_json.len > registry.max_args_bytes) return .{};
    const args = std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, call.args_json, .{}) catch |e| return if (e == error.OutOfMemory) e else .{};
    if (args != .object) return .{};
    const is = struct {
        fn f(x: tool.Tool, names: []const []const u8) bool {
            return command.isOneOf(names, x.name);
        }
    }.f;
    if (is(t, &.{"read"})) {
        try c.path(false, (try tool.decodeArgs(struct { path: []const u8 }, ctx, args)).path, true);
    } else if (is(t, &.{ "glob", "grep" })) {
        try c.path(false, (try tool.decodeArgs(struct { path: ?[]const u8 = null }, ctx, args)).path orelse ".", true);
    } else if (is(t, &.{ "write", "edit" })) {
        try c.path(true, (try tool.decodeArgs(struct { path: []const u8 }, ctx, args)).path, true);
    } else if (is(t, &.{"apply_patch"})) {
        const text = (try tool.decodeArgs(struct { patch: []const u8 }, ctx, args)).patch;
        if (text.len > patch.max_patch_bytes) return .{};
        var diag: patch.Diag = .{};
        for (try patch.parseDiag(ctx.arena, text, &diag)) |op| switch (op) {
            .add => |x| try c.path(true, x.path, true),
            .delete => |p| try c.path(true, p, false),
            .update => |x| {
                try c.path(true, x.path, x.move_to == null);
                if (x.move_to) |to| try c.path(true, to, true);
            },
        };
    } else if (is(t, &.{"shell"})) {
        const a = try tool.decodeArgs(shell_tool.Args, ctx, args);
        if (!std.mem.eql(u8, a.action, "run")) return .{};
        const text = a.command orelse return .{};
        if (text.len == 0 or text.len > shell_tool.max_command_bytes) return .{};
        try c.line(text, a.background);
    } else if (is(t, &.{ "web_fetch", "web_search" })) {
        const url = (try tool.decodeArgs(struct { url: []const u8 = "" }, ctx, args)).url;
        try c.targets.append(ctx.arena, .{ .text = url, .subject = .{ .web = try shared.net.siteOf(ctx.arena, url) orelse "" } });
    } else switch (t.effect) {
        .read, .meta => {},
        .write, .exec, .net => try c.targets.append(ctx.arena, .{ .text = t.name, .subject = .other }),
    }
    return .{ .targets = c.targets.items, .paths = c.paths.items, .git_dir = c.git_dir };
}

const Collector = struct {
    ctx: *Context,
    at: Places,
    guard: state_guard.Guard,
    targets: std.ArrayList(Target) = .empty,
    paths: std.ArrayList(tool.Decided) = .empty,
    git_dir: ?[]const u8 = null,
    /// Names that are not private.
    looked_at: std.StringHashMapUnmanaged(void) = .empty,
    /// There were more than `max_looked_at`.
    too_many: bool = false,

    /// `through`: a symlink at the end is followed. False when the link itself is removed.
    fn path(c: *Collector, edit: bool, text: []const u8, through: bool) !void {
        const a = c.ctx.arena;
        // As `file_tools.resolve` refuses them.
        if (text.len == 0 or text.len > std.Io.Dir.max_path_bytes or std.mem.indexOfScalar(u8, text, 0) != null) return error.InvalidArguments;
        const abs = try c.absolute(text);
        if (abs.len > std.Io.Dir.max_path_bytes) return error.InvalidArguments;
        const followed = try state_guard.realPath(a, c.ctx.io, abs);
        const folder = try state_guard.realPath(a, c.ctx.io, std.fs.path.dirnamePosix(abs) orelse "/");
        const place = if (folder) |f| try std.fs.path.join(a, &.{ f, std.fs.path.basenamePosix(abs) }) else null;
        const real = if (through) followed else try c.itself(abs, place, followed);
        var p: Target.Path = .{ .given = abs, .real = real orelse abs, .inside = false };
        if (real) |r| p.inside = c.inside(r) and !(edit and c.homeIsProject());
        if (edit) p.guarded = permissions.patterns.guarded(abs) or permissions.patterns.guarded(p.real);
        if (std.Io.Dir.cwd().statFile(c.ctx.io, abs, .{})) |st| {
            p.folder = st.kind == .directory;
        } else |e| if (e == error.Canceled) return e;
        // A link that is removed leaves the file that it leads to alone, but a move reads it.
        const is_secret = c.secret(abs) or c.secret(p.real) or (if (followed) |f| c.secret(f) else false);
        try c.targets.append(a, .{
            .text = text,
            .danger = if (is_secret) "secret file" else null,
            .subject = if (edit) .{ .edit = p } else .{ .read = p },
        });
        try c.paths.append(a, .{ .abs = abs, .real = followed, .place = place });
    }

    /// What is at `abs`, which can be a symlink, with its name as the disk has it: a pattern of a
    /// rule may have that one. `place`: the name as given, for what does not exist.
    fn itself(c: *Collector, abs: []const u8, place: ?[]const u8, followed: ?[]const u8) !?[]const u8 {
        const io = c.ctx.io;
        const st = std.Io.Dir.cwd().statFile(io, abs, .{ .follow_symlinks = false }) catch |e| return switch (e) {
            error.Canceled => e,
            error.FileNotFound, error.NotDir => place,
            else => null,
        };
        if (st.kind != .sym_link) return followed;
        var flags: std.posix.O = .{ .CLOEXEC = true };
        if (builtin.os.tag == .linux) {
            flags.PATH = true;
            flags.NOFOLLOW = true;
        } else flags.SYMLINK = true;
        const link: std.Io.File = .{ .handle = std.posix.openat(std.posix.AT.FDCWD, abs, flags, 0) catch return null, .flags = .{ .nonblocking = false } };
        defer link.close(io);
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const n = link.realPath(io, &buf) catch |e| return if (e == error.Canceled) e else null;
        return try c.ctx.arena.dupe(u8, buf[0..n]);
    }

    fn absolute(c: *Collector, text: []const u8) ![]const u8 {
        return std.fs.path.resolvePosix(c.ctx.arena, &.{ c.ctx.root, text });
    }

    fn inside(c: *const Collector, real: []const u8) bool {
        return permissions.patterns.below(real, c.at.real_root) != null;
    }

    /// The project is the home folder or one above it.
    fn homeIsProject(c: *const Collector) bool {
        if (std.mem.eql(u8, c.at.real_root, "/")) return true;
        return c.inside(c.at.real_home orelse return false);
    }

    fn secret(c: *const Collector, abs: []const u8) bool {
        return danger.secretFile(abs, c.at.home) or danger.secretFile(abs, c.at.real_home);
    }

    fn line(c: *Collector, text: []const u8, background: bool) !void {
        const a = c.ctx.arena;
        const all = try command.all(a, text);
        const known_shell = command.isOneOf(&.{ "sh", "bash", "dash", "ksh", "zsh" }, command.baseName(shell_tool.shellPath(c.ctx.env)));
        const plain = if (known_shell) try command.plain(a, text, c.at.home) else null;
        var why = danger.ofLine(all);
        if (why == null) why = for (all.every) |x| {
            if (try c.namesPrivate(x)) |w| break w;
        } else null;
        // `plain` has the home folder in place of `~`.
        if (why == null) if (plain) |list| for (list) |x| if (try c.namesPrivate(x)) |w| {
            why = w;
            break;
        };
        // Only such a line can run without a question.
        if (why == null and plain != null and c.too_many) why = "too long to check";
        var out: Target.Command = .{ .all = all.every, .parsed = all.parsed };
        if (plain) |list| {
            if (list.len == 1) {
                out.plain = list[0].words;
                out.operands_inside = try c.operandsInside(list[0]);
                out.walks = out.operands_inside and try c.grepWalks(list[0].words);
                if (out.walks) out.operands_inside = false;
            }
            if (all.parsed and why == null and !background) out.read_only = try c.readOnly(list);
        }
        // `collect` does not need the policy, but without such a rule this is work for nothing.
        if (if (c.ctx.policy) |p| p.asksAboutReading() else true) {
            const reads = try c.filesRead(all, if (all.parsed) plain else null);
            out.reads = reads.list.items;
            out.reads_cut = reads.cut;
        }
        try c.targets.append(a, .{ .text = text, .danger = why, .subject = .{ .command = out } });
    }

    /// The files that rules about reading are compared with: of programs of the table in
    /// `read_only.zig`, without git, and what any program gets as its input.
    fn filesRead(c: *Collector, all: command.Line, plain: ?[]const command.Simple) !Reads {
        var out: Reads = .{ .cut = all.cut };
        // In these words a `*` or `$` is only that character.
        if (plain) |list| for (list) |x| try c.readBy(&out, x, true);
        var next: usize = 0;
        for (all.every) |x| {
            if (plain != null and next < all.commands.len and x.words.ptr == all.commands[next].words.ptr) {
                next += 1;
                continue;
            }
            try c.readBy(&out, x, false);
        }
        return out;
    }

    fn readBy(c: *Collector, out: *Reads, x_: command.Simple, exact: bool) !void {
        const a = c.ctx.arena;
        const how: Reads.How = .{ .exact = exact, .guessed = x_.guessed };
        for (x_.redirects) |r| if (command.isOneOf(&.{ "<", "<>" }, r.op)) try c.fileRead(out, r.target, how);
        if (x_.words.len == 0) return;
        // `/bin/cat` reads the same files.
        const words = try a.dupe([]const u8, x_.words);
        words[0] = command.baseName(words[0]);
        const of = for (permissions.read_only.programs) |p| {
            if (std.mem.eql(u8, p.name, words[0])) break p.operands;
        } else return;
        if (try permissions.read_only.judge(a, &.{.{ .words = words }})) |f| {
            for (f.paths) |p| try c.fileRead(out, p.text, how);
        } else if (of == .pattern) {
            for ((try grepFiles(a, words)).files) |w| try c.fileRead(out, w, how);
        } else if (of == .paths) {
            // An option that the table does not have: in doubt each word is a file.
            for (words[1..]) |w| {
                const long = std.mem.startsWith(u8, w, "--");
                const from = if (long) (std.mem.indexOfScalar(u8, w, '=') orelse continue) + 1 else 0;
                if (long or !std.mem.startsWith(u8, w, "-")) try c.fileRead(out, w[from..], how);
            }
        }
    }

    const Reads = struct {
        list: std.ArrayList(Target.Read) = .empty,
        cut: bool,
        seen: std.StringHashMapUnmanaged(void) = .empty,

        const How = struct { exact: bool, guessed: bool };
    };

    fn fileRead(c: *Collector, out: *Reads, text: []const u8, how: Reads.How) !void {
        const a = c.ctx.arena;
        if (text.len == 0 or out.cut) return;
        const key = try std.fmt.allocPrint(a, "{d}{d}{s}", .{ @intFromBool(how.exact), @intFromBool(how.guessed), text });
        if ((try out.seen.getOrPut(a, key)).found_existing) return;
        if (out.list.items.len == max_reads) {
            out.cut = true;
            return;
        }
        var read: Target.Read = .{ .path = .{ .given = "", .real = "", .inside = false }, .guessed = how.guessed };
        var name = text;
        if (!how.exact) {
            if (name[0] == '~') {
                const rest = name[1..];
                if (c.at.home != null and (rest.len == 0 or rest[0] == '/')) name = try std.mem.concat(a, u8, &.{ c.at.home.?, rest }) else read.what = .unknown;
            }
            // Where the shell puts something else in. What is before it is a folder up to the last `/`.
            if (read.what == .file) if (std.mem.indexOfAny(u8, name, "*?[$`{")) |at| {
                if (std.mem.lastIndexOfScalar(u8, name[0..at], '/')) |slash| {
                    name = name[0 .. slash + 1];
                    read.what = .below;
                } else read.what = .unknown;
            };
        }
        if (name.len > std.Io.Dir.max_path_bytes or std.mem.indexOfScalar(u8, name, 0) != null) read.what = .unknown;
        if (read.what != .unknown) {
            const abs = try c.absolute(name);
            const opened = try c.openedBy(name);
            const real = if (opened) |o| try state_guard.realPath(a, c.ctx.io, o) else null;
            var kind: ?std.Io.File.Kind = null;
            const in = try c.examine(name, &kind);
            read.path = .{ .given = abs, .real = real orelse abs, .inside = in, .folder = read.what == .below or kind == .directory };
            // The project may be in there.
            if (read.what == .below and (permissions.patterns.below(c.at.real_root, read.path.real) != null or permissions.patterns.below(c.at.root, abs) != null)) read.what = .unknown;
        }
        try out.list.append(a, read);
    }

    fn namesPrivate(c: *Collector, x: command.Simple) !?[]const u8 {
        for (x.words) |w| if (try c.wordPrivate(w)) |why| return why;
        for (x.assignments) |w| if (try c.wordPrivate(w)) |why| return why;
        for (x.redirects) |r| if (try c.wordPrivate(r.target)) |why| return why;
        return null;
    }

    /// The word, each part of it after a `:`, `=` or `@`, and what is glued to a short option.
    fn wordPrivate(c: *Collector, word: []const u8) !?[]const u8 {
        if (word.len > 2 and word[0] == '-' and word[1] != '-') {
            if (try c.namePrivate(word[2..])) |why| return why;
            // After a bundle, as in `-nf.env`. Only by the name, or a path that looks like one:
            // looking for each of them on the disk takes too long.
            for (3..@min(word.len, 10)) |k| if (c.secret(word[k..])) return "secret file";
            const end = for (word[1..], 1..) |b, k| {
                if (!std.ascii.isAlphanumeric(b)) break k;
            } else word.len;
            if (end > 2 and end < word.len and std.mem.indexOfScalar(u8, "/.~$", word[end]) != null) {
                if (try c.namePrivate(word[end..])) |why| return why;
            }
        }
        var rest = word;
        while (true) {
            if (try c.namePrivate(rest)) |why| return why;
            const at = std.mem.indexOfAny(u8, rest, ":=@") orelse return null;
            rest = rest[at + 1 ..];
        }
    }

    fn namePrivate(c: *Collector, name_: []const u8) !?[]const u8 {
        if (name_.len == 0) return null;
        const a = c.ctx.arena;
        const name = name: {
            const home = c.at.home orelse break :name name_;
            for ([_][]const u8{ "~", "$HOME" }) |h| if (std.mem.startsWith(u8, name_, h)) {
                const rest = name_[h.len..];
                if (rest.len > 0 and rest[0] == '/') break :name try std.mem.concat(a, u8, &.{ home, rest });
            };
            break :name name_;
        };
        if (c.secret(name)) return "secret file";
        // Not a path that the system would open.
        if (name.len > std.Io.Dir.max_path_bytes or std.mem.indexOfScalar(u8, name, 0) != null) return null;
        if (c.looked_at.contains(name)) return null;
        if (c.looked_at.count() == max_looked_at) {
            c.too_many = true;
            return null;
        }
        try c.looked_at.put(a, name, {});
        const abs = try c.absolute(name);
        if (try c.filePrivate(abs)) |why| return why;
        const opened = try c.openedBy(name) orelse return null;
        return if (std.mem.eql(u8, opened, abs)) null else c.filePrivate(opened);
    }

    fn filePrivate(c: *Collector, abs: []const u8) !?[]const u8 {
        const a = c.ctx.arena;
        if (c.secret(abs)) return "secret file";
        if (try state_guard.realPath(a, c.ctx.io, abs)) |r| if (c.secret(r)) return "secret file";
        const private = c.guard.covers(abs) catch |e| switch (e) {
            error.OutOfMemory, error.Canceled => return e,
            // Any file may be one of its private ones.
            error.OwnFolder => return try std.fmt.allocPrint(a, "cx cannot check its own folder ({t})", .{c.guard.reason}),
            else => false, // a commit message, for example
        };
        return if (private) state_guard.private_state else null;
    }

    /// The path that a program opens for `name`. The system goes to the folder that a symlink leads
    /// to before a `..` after it, unlike `absolute`. Null when that cannot be told.
    fn openedBy(c: *Collector, name: []const u8) !?[]const u8 {
        const a = c.ctx.arena;
        var parts = std.mem.splitScalar(u8, name, '/');
        while (parts.next()) |p| {
            if (std.mem.eql(u8, p, "..")) break;
        } else return try c.absolute(name);
        var at: []const u8 = if (name[0] == '/') "/" else c.at.real_root;
        parts.reset();
        while (parts.next()) |p| {
            if (p.len == 0 or std.mem.eql(u8, p, ".")) continue;
            at = if (std.mem.eql(u8, p, ".."))
                std.fs.path.dirnamePosix(try state_guard.realPath(a, c.ctx.io, at) orelse return null) orelse "/"
            else
                try std.fs.path.join(a, &.{ at, p });
        }
        return at;
    }

    /// Whether `text` is in the project. `what`: null when it is not there or cannot be examined.
    fn examine(c: *Collector, text: []const u8, what: *?std.Io.File.Kind) !bool {
        what.* = null;
        const abs = try c.openedBy(text) orelse return false;
        const real = try state_guard.realPath(c.ctx.arena, c.ctx.io, abs) orelse return false;
        if (!c.inside(real)) return false;
        if (std.Io.Dir.cwd().statFile(c.ctx.io, abs, .{})) |st| {
            what.* = st.kind;
            return true;
        } else |e| return switch (e) {
            error.Canceled => e,
            error.FileNotFound, error.NotDir => true,
            else => false,
        };
    }

    /// For the approval of a program with any files of the project.
    fn operandsInside(c: *Collector, x: command.Simple) !bool {
        var kind: ?std.Io.File.Kind = null;
        // Knows which operand of `grep` is the pattern.
        if (try permissions.read_only.judge(c.ctx.arena, &.{x})) |f| if (!f.git) {
            for (f.paths) |p| if (!try c.examine(p.text, &kind)) return false;
            return true;
        };
        var operands = false;
        var only_operands = false;
        for (x.words[1..]) |w| {
            const option = w.len > 1 and w[0] == '-' and !only_operands;
            if (option and std.mem.eql(u8, w, "--")) {
                only_operands = true;
                if (!operands) continue;
            } else if (option) {
                // A value that is part of the word: `-flist`, `--file=list`.
                const from = if (w[1] == '-') (std.mem.indexOfScalar(u8, w, '=') orelse w.len - 1) + 1 else 2;
                const to = if (w[1] == '-') @min(from + 1, w.len) else w.len;
                for (from..to) |k| if (!try c.examine(w[k..], &kind)) return false;
                // `-f/etc/x`, `--file=/etc/x`, and a file with the names of others.
                if (std.mem.indexOfScalar(u8, w, '/') != null or std.mem.startsWith(u8, w, "--files0")) return false;
                if (std.mem.indexOf(u8, w, "..") != null) return false;
                // Some systems read no options after the first operand.
                if (!operands) continue;
            }
            operands = true;
            if (!try c.examine(w, &kind)) return false;
        }
        return true;
    }

    /// Whether `words` are a `grep` that may search through folders. In doubt they are.
    fn grepWalks(c: *Collector, words: []const []const u8) !bool {
        if (!std.mem.eql(u8, words[0], "grep")) return false;
        const g = try grepFiles(c.ctx.arena, words);
        if (g.recursive) return true;
        for (g.files) |w| {
            var kind: ?std.Io.File.Kind = null;
            _ = try c.examine(w, &kind);
            if (kind == .directory) return true;
        }
        return false;
    }

    fn readOnly(c: *Collector, list: []const command.Simple) !bool {
        const f = try permissions.read_only.judge(c.ctx.arena, list) orelse return false;
        for (f.paths) |p| {
            var kind: ?std.Io.File.Kind = null;
            if (!try c.examine(p.text, &kind)) return false;
            if (kind) |k| if (k != .file and !(k == .directory and p.folder_allowed)) return false;
        }
        for (f.programs) |name| if (!try c.programOutside(name)) return false;
        if (!try c.startUpOutside()) return false;
        if (f.git) c.git_dir = try git_files.check(c.ctx, c.at.real_root) orelse return false;
        return true;
    }

    /// Whether no variable makes the shell start with a file of the project.
    fn startUpOutside(c: *Collector) !bool {
        for ([_][]const u8{ "BASH_ENV", "ENV", "ZDOTDIR" }) |name| {
            const path_ = c.ctx.env.get(name) orelse continue;
            if (path_.len == 0) continue;
            // Relative to the project, or the shell puts something in: `$PWD/x`.
            if (path_[0] != '/' or std.mem.indexOfAny(u8, path_, "$`\x00") != null) return false;
            if (c.inside(try state_guard.realPath(c.ctx.arena, c.ctx.io, path_) orelse return false)) return false;
        }
        return true;
    }

    /// Whether the shell finds the program `name`, and not in the project.
    fn programOutside(c: *Collector, name: []const u8) !bool {
        const a = c.ctx.arena;
        var dirs = std.mem.splitScalar(u8, c.ctx.env.get("PATH") orelse return false, ':');
        while (dirs.next()) |dir| {
            if (dir.len == 0 or dir[0] != '/') return false; // depends on the folder it runs in
            const file = try std.fs.path.join(a, &.{ dir, name });
            std.Io.Dir.cwd().access(c.ctx.io, file, .{ .execute = true }) catch |e| if (e == error.Canceled) return e else continue;
            // A shell passes over a folder with that name.
            const st = std.Io.Dir.cwd().statFile(c.ctx.io, file, .{}) catch |e| if (e == error.Canceled) return e else continue;
            if (st.kind != .file) continue;
            const real = try state_guard.realPath(a, c.ctx.io, file) orelse return false;
            const real_dir = try state_guard.realPath(a, c.ctx.io, dir) orelse return false;
            return !c.inside(real) and !c.inside(real_dir);
        }
        return false;
    }
};

const Grep = struct {
    /// In doubt true.
    recursive: bool,
    /// What it searches, and files with patterns.
    files: []const []const u8,
};

/// Also for options that the table in `read_only.zig` does not have.
fn grepFiles(a: std.mem.Allocator, words: []const []const u8) !Grep {
    var operands: std.ArrayList([]const u8) = .empty;
    var files: std.ArrayList([]const u8) = .empty;
    var recursive = false;
    var pattern_due = true;
    var options = true;
    var i: usize = 1;
    while (i < words.len) : (i += 1) {
        const w = words[i];
        if (!options or w.len < 2 or w[0] != '-') {
            try operands.append(a, w);
        } else if (std.mem.eql(u8, w, "--")) {
            // It may be the value of a long option before it.
            options = std.mem.startsWith(u8, words[i - 1], "--");
        } else if (w[1] == '-') {
            const end = std.mem.indexOfScalar(u8, w, '=') orelse w.len;
            const name = w[0..end];
            for ([_][]const u8{ "--recursive", "--dereference-recursive", "--directories" }) |o| if (std.mem.startsWith(u8, o, name)) {
                recursive = true;
            };
            for ([_][]const u8{ "--regexp", "--file" }) |o| if (std.mem.startsWith(u8, o, name)) {
                pattern_due = false;
                if (end < w.len and std.mem.eql(u8, o, "--file")) try files.append(a, w[end + 1 ..]);
            };
        } else for (w[1..], 2..) |o, rest| switch (o) {
            'r', 'R' => recursive = true,
            'e', 'f', 'd', 'D' => {
                if (o == 'e' or o == 'f') pattern_due = false;
                if (rest == w.len) i += 1;
                const value = if (rest < w.len) w[rest..] else if (i < words.len) words[i] else "";
                if (o == 'f') try files.append(a, value);
                if (o == 'd' and !command.isOneOf(&.{ "skip", "read" }, value)) recursive = true;
                break;
            },
            // A number, here or in the next word.
            'A', 'B', 'C', 'm' => {
                if (rest < w.len and std.ascii.isDigit(w[rest])) break;
                if (rest == w.len and i + 1 < words.len and std.mem.indexOfNone(u8, words[i + 1], "0123456789") == null) i += 1;
            },
            else => {},
        };
    }
    try files.appendSlice(a, operands.items[@intFromBool(pattern_due and operands.items.len > 0)..]);
    return .{ .recursive = recursive, .files = files.items };
}

// ---------------------------------------------------------------- tests

const TestEnv = registry.TestEnv;
const decide = permissions.decide;

const Fixture = struct {
    t: *TestEnv,
    at: Places,

    /// A project `repo` next to the user's home folder `user`.
    fn init() !Fixture {
        const t = try TestEnv.init(32768);
        errdefer t.deinit();
        try t.tmp.dir.createDirPath(std.testing.io, "user");
        try t.env.put("HOME", try std.fs.path.join(t.ctx.arena, &.{ t.base, "user" }));
        try t.env.put("SHELL", "/bin/sh");
        return .{ .t = t, .at = try places(t.ctx.arena, std.testing.io, &t.env, t.root) };
    }
    fn deinit(f: Fixture) void {
        f.t.deinit();
    }
    fn facts(f: Fixture, name: []const u8, args: []const u8) !Facts {
        const t = for (@import("tools.zig").builtin(&f.t.cfg)) |x| {
            if (std.mem.eql(u8, x.name, name)) break x;
        } else unreachable;
        return collect(&f.t.ctx, f.at, t, .{ .id = "1", .name = name, .args_json = args });
    }
    fn one(f: Fixture, name: []const u8, key: []const u8, value: []const u8) !Target {
        const x = try f.facts(name, try std.fmt.allocPrint(f.t.ctx.arena, "{{\"{s}\":{f}}}", .{ key, std.json.fmt(value, .{}) }));
        try std.testing.expectEqual(@as(usize, 1), x.targets.len);
        return x.targets[0];
    }
    fn shell(f: Fixture, text: []const u8) !Target {
        return f.one("shell", "command", text);
    }
    fn line(f: Fixture, text: []const u8) ![]const Target {
        return (try f.facts("shell", try std.fmt.allocPrint(f.t.ctx.arena, "{{\"command\":{f}}}", .{std.json.fmt(text, .{})}))).targets;
    }
    fn link(f: Fixture, to: []const u8, at: []const u8) !void {
        try f.t.tmp.dir.symLink(std.testing.io, to, at, .{});
    }
};

test "R2, R9, R10: what is known about a path" {
    const f = try Fixture.init();
    defer f.deinit();
    const a = f.t.ctx.arena;
    try f.t.writeProjectFile("src/a.zig", "");
    try f.t.writeProjectFile(".env", "X=1");
    try f.t.writeProjectFile(".git/config", "");
    try f.link(".env", "repo/notes");
    try f.link(".git/config", "repo/settings");
    try f.link("../user", "repo/out");
    try f.link("loop", "repo/loop");
    const C = struct { []const u8, enum { in, out }, enum { plain, secret }, enum { free, guarded } };
    for ([_]C{
        .{ "src/a.zig", .in, .plain, .free },   .{ "new/x", .in, .plain, .free },             .{ "../x", .out, .plain, .free },
        .{ "out/new", .out, .plain, .free },    .{ ".env", .in, .secret, .free },             .{ "notes", .in, .secret, .free },
        .{ "settings", .in, .plain, .guarded }, .{ ".GIT/config", .in, .plain, .guarded },    .{ "loop/x", .out, .plain, .free },
        .{ "/etc/hosts", .out, .plain, .free }, .{ "out/.ssh/config", .out, .secret, .free },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        const x = try f.one("write", "path", c[0]);
        try std.testing.expectEqual(c[1] == .in, x.subject.edit.inside);
        try std.testing.expectEqual(c[2] == .secret, x.danger != null);
        try std.testing.expectEqual(c[3] == .guarded, x.subject.edit.guarded);
    }
    try std.testing.expect((try f.one("grep", "path", "src")).subject.read.folder);
    // No path: the project.
    try std.testing.expect((try f.facts("grep", "{\"pattern\":\"x\"}")).targets[0].subject.read.inside);
    // Every file of a patch.
    const x = try f.facts("apply_patch", "{\"patch\":\"*** Begin Patch\\n*** Add File: n\\n+x\\n*** Delete File: notes\\n*** Update File: src/a.zig\\n*** Move to: ../b\\n@@\\n-a\\n+b\\n*** End Patch\"}");
    try std.testing.expectEqual(@as(usize, 4), x.targets.len);
    try std.testing.expect(x.targets[1].danger != null and !x.targets[3].subject.edit.inside);
    // Only the link goes.
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ f.t.root, "notes" }), x.targets[1].subject.edit.real);
    for ([_][2][]const u8{ .{ "write", "{" }, .{ "write", "{}" }, .{ "write", "{\"path\":\"\"}" }, .{ "shell", "{\"action\":\"status\"}" }, .{ "todo", "{}" }, .{ "apply_patch", "{\"patch\":\"x\"}" } }) |c|
        try std.testing.expectEqual(@as(usize, 0), (try f.facts(c[0], c[1])).targets.len);
}

test "R1: with the home folder or one above it as project, every edit is outside" {
    var f = try Fixture.init();
    defer f.deinit();
    for ([_][]const u8{ "repo", "repo/me" }) |home| {
        try f.t.tmp.dir.createDirPath(std.testing.io, home);
        try f.t.env.put("HOME", try std.fs.path.join(f.t.ctx.arena, &.{ f.t.base, home }));
        f.at = try places(f.t.ctx.arena, std.testing.io, &f.t.env, f.t.root);
        try std.testing.expect(!(try f.one("write", "path", "x")).subject.edit.inside);
        try std.testing.expect((try f.one("read", "path", "x")).subject.read.inside);
    }
}

test "R10: commands that name secret files or private state" {
    const f = try Fixture.init();
    defer f.deinit();
    const a = f.t.ctx.arena;
    try f.t.writeProjectFile(".env", "X=1");
    try f.link(".env", "repo/notes");
    try f.t.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "home/auth.json", .data = "{}" });
    const long: [300]u8 = @splat('m');
    const auth = try std.fs.path.join(a, &.{ f.t.base, "home/auth.json" });
    for ([_][]const u8{ "git show HEAD:.env", "x --file=.env", "x < .env", "cat notes", "A=.env x", "cat ~/.ssh/id", "cat $HOME/.ssh/id", "cat \"${HOME}/.ssh/id\"", "bash -c 'cat .env'", "curl -T .env x", try std.mem.concat(a, u8, &.{ "cat ", auth }), try std.mem.concat(a, u8, &.{ "x 'cat ", auth }) }) |t| {
        errdefer std.debug.print("{s}\n", .{t});
        try std.testing.expect((try f.shell(t)).danger != null);
    }
    for ([_][]const u8{ "git commit -m " ++ &long, "cat .env.example", "ls" }) |t| try std.testing.expect((try f.shell(t)).danger == null);
}

test "R10, R12: a .. after a symlink leaves the folder that it leads to" {
    const f = try Fixture.init();
    defer f.deinit();
    const a = f.t.ctx.arena;
    try f.t.writeProjectFile("a/b/x", "");
    try f.t.writeProjectFile("x", "");
    try f.link("../..", "repo/a/b/up");
    try f.t.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "outside", .data = "" });
    try f.t.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "home/auth.json", .data = "{}" });
    for ([_][]const u8{ "cat a/b/up/../outside", "cat a/b/up/../home/auth.json", "ls a/b/up/..", "cat ../repo/a/b/up/../outside", try std.fmt.allocPrint(a, "cat {s}/a/b/up/../outside", .{f.t.root}) }) |t| {
        errdefer std.debug.print("{s}\n", .{t});
        const c = (try f.shell(t)).subject.command;
        try std.testing.expect(!c.read_only and !c.operands_inside);
    }
    try std.testing.expect((try f.shell("cat a/b/up/../home/auth.json")).danger != null);
    for ([_][]const u8{ "cat a/../x", "cat a/b/../../x", "cat a/b/up/x", "cat ../repo/x", "ls a/.." }) |t| {
        errdefer std.debug.print("{s}\n", .{t});
        try std.testing.expect((try f.shell(t)).subject.command.read_only);
    }
}

test "R10: too many names before a private one" {
    const f = try Fixture.init();
    defer f.deinit();
    const a = f.t.ctx.arena;
    try f.t.writeProjectFile(".cx/auth.json", "{}");
    try f.t.env.put("CX_HOME", try std.fs.path.join(a, &.{ f.t.root, ".cx" }));
    for ([_]struct { usize, []const u8 }{ .{ 200, state_guard.private_state }, .{ 1500, "too long to check" } }) |c| {
        var t: std.ArrayList(u8) = .empty;
        try t.appendSlice(a, "cat ");
        for (0..c[0]) |i| try t.print(a, "{x}{s}", .{ i, if (i % 50 == 49) " " else ":" });
        try t.appendSlice(a, " .cx/auth.json");
        const x = try f.shell(t.items);
        try std.testing.expect(x.subject.command.plain != null and !x.subject.command.read_only);
        try std.testing.expectEqualStrings(c[1], x.danger.?);
    }
    // The same name again costs nothing.
    var t: std.ArrayList(u8) = .empty;
    try t.appendSlice(a, "echo");
    for (0..2000) |_| try t.appendSlice(a, " ab");
    try std.testing.expect((try f.shell(t.items)).subject.command.read_only);
}

test "R10, R12: a link that leads to nothing yet counts from the folder that it is in" {
    const f = try Fixture.init();
    defer f.deinit();
    try f.t.writeProjectFile("a/b/x", "");
    try f.link("../..", "repo/a/b/up");
    try f.link("../new", "repo/out");
    try f.link("a/b/up/../home/auth.json", "repo/key");
    for ([_][]const u8{ "touch out", "touch a/b/up/out", "touch key", "touch a/b/up/key" }) |t| {
        errdefer std.debug.print("{s}\n", .{t});
        try std.testing.expect(!(try f.shell(t)).subject.command.operands_inside);
    }
    for ([_][]const u8{ "touch key", "touch a/b/up/key", "x > a/b/up/../home/auth.json", "find . -exec cat a/b/up/../home/auth.json ';'" }) |t| {
        errdefer std.debug.print("{s}\n", .{t});
        try std.testing.expectEqualStrings(state_guard.private_state, (try f.shell(t)).danger orelse "");
    }
    try std.testing.expect(!(try f.one("read", "path", "a/b/up/out")).subject.read.inside);
}

test "R10: names after an @ and glued to a short option" {
    const f = try Fixture.init();
    defer f.deinit();
    const a = f.t.ctx.arena;
    try f.t.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "home/auth.json", .data = "{}" });
    const auth = try std.fs.path.join(a, &.{ f.t.base, "home/auth.json" });
    for ([_][]const u8{
        "curl -d @.env x",    "curl -d@.env x",         "curl -F f=@.env x",          "curl -T.env x", "grep -f.env a.c",                                  "grep -nf.env a.c",                                    "grep -nfid_rsa a.c",
        "curl -T~/.ssh/id x", "curl -T$HOME/.ssh/id x", "curl -T../home/auth.json x", "x -f'.env'",    try std.fmt.allocPrint(a, "curl -T{s} x", .{auth}), try std.fmt.allocPrint(a, "grep -nf{s} a.c", .{auth}), try std.fmt.allocPrint(a, "curl -d @{s} x", .{auth}),
    }) |t| {
        errdefer std.debug.print("{s}\n", .{t});
        try std.testing.expect((try f.shell(t)).danger != null);
    }
    var compile: std.ArrayList(u8) = .empty;
    try compile.appendSlice(a, "cc -O2 -Wall");
    for (0..120) |i| try compile.print(a, " -DNAME_{d}=1 -Isrc/lib{d}/include", .{ i, i });
    for ([_][]const u8{
        "git show HEAD@{1}", "npm i a@1.2.3",       "npm i @types/node",                "ssh user@host",           "git clone git@github.com:a/b.git", "cc -DNAME -DA=1 -Iinclude -lfoo a.c",
        "tar -xzf a.tgz",    "sed -i.bak s/a/b/ x", "git commit -m'fix: a @ b' -- a.c", "docker pull a@sha256:12", "head -n5 a.c",                     compile.items,
    }) |t| {
        errdefer std.debug.print("{s}\n", .{t});
        try std.testing.expectEqualStrings("", (try f.shell(t)).danger orelse "");
    }
}

test "R21: rules for reading hold for cat and the like in every mode" {
    const f = try Fixture.init();
    defer f.deinit();
    const a = f.t.ctx.arena;
    for ([_][]const u8{ "gen/b.txt", "a", "d/x", ".env", "src/Up.txt" }) |p| try f.t.writeProjectFile(p, "");
    try f.t.tmp.dir.createDirPath(std.testing.io, "user/x");
    try f.t.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "user/x/y", .data = "" });
    try f.link("gen/b.txt", "repo/lnk");
    try f.link("../gen", "repo/d/up");
    const modes = [_]permissions.Mode{ .ask, .accept_edits, .auto, .full_access };
    const C = struct { []const u8, []const []const u8 };
    for ([_]C{
        .{ ".env", &.{ "cat .env", "cat a .env", "cat a && cat .env", "grep x .env", "tail -f .env", "/bin/cat .env" } },
        .{ "~/x/", &.{ "cat ~/x/y", "ls ~/x", "cat ../user/x/y" } },
        .{ "gen/", &.{
            "cat gen/b.txt",            "cat lnk",               "cat d/up/../gen/b.txt", "head -n1 gen/b.txt",         "cat a gen/b.txt",      "cat a && cat gen/b.txt",                        "cat a | grep x gen/b.txt",
            "cat gen/new",              "ls gen",                "cat gen",               "grep -r x gen",              "grep -rf a gen",       "grep -f gen/b.txt a",                           "grep --file=gen/b.txt a",
            "grep --color x gen/b.txt", "grep -r x a gen/b.txt", "wc --files gen/b.txt",  "wc --files0-from=gen/b.txt", "stat -f %z gen/b.txt", "ls; ls; ls; ls; ls; ls; ls; ls; cat gen/b.txt",
        } },
    }) |c| for (c[1]) |t| {
        const targets = try f.line(t);
        for ([_]permissions.RuleTool{ .read, .any }) |of| for ([_]permissions.Decision{ .deny, .ask }) |action| for (modes) |mode| {
            errdefer std.debug.print("{s}: {t} {t} {t}\n", .{ t, of, action, mode });
            const rules: []const permissions.Rule = &.{.{ .tool = of, .pattern = c[0], .action = action }};
            for ([_]decide.Policy{ .{ .mode = mode, .user_rules = rules, .places = f.at }, .{ .mode = mode, .project_rules = rules, .places = f.at } }) |p| try std.testing.expectEqual(action, decide.decide(p, targets).decision);
        };
    };
    // What is no file, and programs that cx does not know to read.
    const deny: []const permissions.Rule = &.{.{ .tool = .read, .pattern = "gen", .action = .deny }};
    for ([_][]const u8{ "cat a", "echo gen", "grep gen a", "grep -r gen src", "grep --color -e gen a", "basename gen", "python gen/b.txt", "cp gen/b.txt x" }) |t| {
        errdefer std.debug.print("{s}\n", .{t});
        try std.testing.expectEqual(.allow, decide.decide(.{ .mode = .full_access, .user_rules = deny, .places = f.at }, try f.line(t)).decision);
    }
    // An approval comes after the user's rules, and before the project's (R6).
    const cat: permissions.Approval = .{ .command = .{ .words = &.{"cat"}, .start = true } };
    const ask: []const permissions.Rule = &.{.{ .tool = .read, .pattern = "gen/", .action = .ask }};
    const b = try f.line("cat gen/b.txt");
    try std.testing.expectEqual(.allow, decide.decide(.{ .user_rules = ask, .session_approvals = &.{cat}, .places = f.at }, b).decision);
    try std.testing.expectEqual(.ask, decide.decide(.{ .project_rules = ask, .session_approvals = &.{cat}, .places = f.at }, b).decision);
    // To allow reading allows no command, and to allow the command needs nothing else.
    const out = try f.line("cat ~/x/y");
    for ([_]permissions.RuleTool{ .read, .shell }) |of| {
        const p: decide.Policy = .{ .user_rules = &.{.{ .tool = of, .pattern = if (of == .read) "~/x/" else "cat *", .action = .allow }}, .places = f.at };
        try std.testing.expectEqual(if (of == .read) permissions.Decision.ask else .allow, decide.decide(p, out).decision);
    }
    const folder: permissions.Approval = .{ .folder = .{ .path = try std.fs.path.join(a, &.{ f.t.base, "user/x" }), .edit = false } };
    try std.testing.expectEqual(.ask, decide.decide(.{ .session_approvals = &.{folder}, .places = f.at }, out).decision);
    // Without a rule nothing is different.
    for ([_]struct { []const u8, bool, bool }{ .{ "cat a", true, true }, .{ "cat gen/new", true, true }, .{ "cat -", true, true }, .{ "cat ~/x/y", false, false }, .{ "cat a && cat gen/b.txt", true, false } }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        const targets = try f.line(c[0]);
        try std.testing.expectEqual(@as(usize, 1), targets.len);
        try std.testing.expectEqual(c[1], decide.decide(.{ .mode = .auto, .places = f.at }, targets).decision == .allow);
        try std.testing.expectEqual(.allow, decide.decide(.{ .mode = .full_access, .places = f.at }, targets).decision);
        const p: decide.Policy = .{ .places = f.at };
        const o = try permissions.suggest.offers(a, p, targets, decide.decide(p, targets));
        if (c[2]) try std.testing.expect(o.session.?.eql(cat) and o.project.?.eql(cat)) else try std.testing.expectEqual(permissions.suggest.Offers{}, o);
    }
    // Both spellings of what is read.
    const up = (try f.shell("cat d/up/../src/Up.txt")).subject.command.reads[0].path;
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ f.t.root, "d/src/Up.txt" }), up.given);
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ f.t.root, "src/Up.txt" }), up.real);
}

test "R21: rules for reading see every command of a line" {
    const f = try Fixture.init();
    defer f.deinit();
    const a = f.t.ctx.arena;
    for ([_][]const u8{ "gen/b.txt", "a", "other/x", "x.py" }) |p| try f.t.writeProjectFile(p, "");
    const modes = [_]permissions.Mode{ .auto, .full_access };
    // Null: not different from what is decided without the rule.
    const C = struct { []const u8, ?permissions.Decision, []const []const u8 };
    const cases = [_]C{
        .{ "gen/", .deny, &.{
            "cat gen/b.txt || true",                  "cat gen/b.txt > x",       "cat gen/b.txt &",    "cat < gen/b.txt",       "python x.py < gen/b.txt", "python x.py 0<> gen/b.txt",      "cat gen/*",             "cat gen/$x",  "cat ./gen/b*",
            "X=1 cat gen/b.txt",                      "(cat gen/b.txt)",         "sudo cat gen/b.txt", "sh -c 'cat gen/b.txt'", "sh -c 'cat gen/*'",       "find . -exec cat gen/b.txt \\;", "echo $(cat gen/b.txt)", "< gen/b.txt", "cat $x gen/b.txt",
            "while true; do cat a; done < gen/b.txt", "$x | /bin/cat gen/b.txt", "grep $x gen/b.txt",
        } },
        .{ "gen/", .ask, &.{
            "cat $x/b",         "cat *",           "cat ./*", "cat *.txt", "cat ../*/gen/b.txt", "cat $x", "cat < $x", "cat ~root/x", "cat `echo gen`/b.txt", "find . -exec cat {} +", "sh -c 'cat *'",
            "cat $'gen/b.txt'", "cat \"gen/b.txt",
        } },
        .{ "gen/", null, &.{
            "echo gen/b.txt",   "cat a || true",     "cat other/*", "git commit -m \"cat gen/b.txt\"", "cat a > gen/b.txt", "cat <<< gen/b.txt", "cat <&3", "echo *", "grep 'gen/*' a", "cat '*'", "cat 'x$y'",
            "python gen/b.txt", "cat a # gen/b.txt", "grep $x a",   "cat /nowhere/*",
        } },
        .{ "gen/b.txt", .ask, &.{ "cat gen/*", "cat gen/$x" } },
        .{ "gen/b.txt", null, &.{ "cat other/*", "cat gen/c || true" } },
        .{ "/nowhere/**/k", .ask, &.{ "cat /nowhere/x/*", "cat /*/x/k" } },
        .{ "~/x/", .deny, &.{ "cat ~/x/y || true", "cat ~/x/*", "cat < ~/x/y" } },
        .{ "~/x/", .ask, &.{ "cat ~/*", "cat ~/*/y" } },
        .{ "~/x/", null, &.{ "cat ~/z || true", "cat gen/*" } },
    };
    for ([_][]const u8{ "/bin/sh", "/usr/bin/fish" }) |sh| {
        try f.t.env.put("SHELL", sh);
        for (cases) |c| for (c[2]) |t| {
            // cx cannot tell what fish does with quotes.
            if (std.mem.endsWith(u8, sh, "fish") and (std.mem.eql(u8, t, "cat '*'") or std.mem.eql(u8, t, "cat 'x$y'"))) continue;
            const targets = try f.line(t);
            try std.testing.expectEqual(@as(usize, 1), targets.len);
            for ([_]permissions.Decision{ .deny, .ask }) |action| for (modes) |mode| {
                errdefer std.debug.print("{s} {s}: {s} {t} {t}\n", .{ sh, c[0], t, action, mode });
                const rules: []const permissions.Rule = &.{.{ .tool = .read, .pattern = c[0], .action = action }};
                const without = decide.decide(.{ .mode = mode, .places = f.at }, targets);
                for ([_]decide.Policy{ .{ .mode = mode, .user_rules = rules, .places = f.at }, .{ .mode = mode, .project_rules = rules, .places = f.at } }) |p| {
                    const v = decide.decide(p, targets);
                    if (c[1]) |want| try std.testing.expectEqual(if (want == .deny) action else .ask, v.decision) else try std.testing.expectEqualDeep(without, v);
                }
                if (mode == .full_access) try std.testing.expectEqual(.allow, without.decision);
            };
        };
    }
    try f.t.env.put("SHELL", "/bin/sh");
    // More files than cx looks at.
    const deny: []const permissions.Rule = &.{.{ .tool = .read, .pattern = "gen/", .action = .deny }};
    const p: decide.Policy = .{ .mode = .full_access, .user_rules = deny, .places = f.at };
    for ([_]struct { usize, permissions.Decision }{ .{ 1000, .allow }, .{ 1100, .ask } }) |c| {
        var t: std.ArrayList(u8) = .empty;
        try t.appendSlice(a, "cat");
        for (0..c[0]) |i| try t.print(a, " {x}", .{i});
        const x = try f.line(t.items);
        try std.testing.expectEqual(c[1], decide.decide(p, x).decision);
        try std.testing.expect(x[0].subject.command.reads.len <= 1024);
        try std.testing.expectEqual(.allow, decide.decide(.{ .mode = .full_access, .places = f.at }, x).decision);
    }
    // Without a rule about reading there is nothing to look at.
    for ([_]struct { decide.Policy, bool }{
        .{ p, true },
        .{ .{ .places = f.at }, false },
        .{ .{ .places = f.at, .user_rules = &.{ .{ .tool = .read, .action = .allow }, .{ .tool = .shell, .action = .deny } } }, false },
        .{ .{ .places = f.at, .project_rules = &.{.{ .tool = .any, .action = .ask }} }, true },
    }) |c| {
        f.t.ctx.policy = &c[0];
        defer f.t.ctx.policy = null;
        try std.testing.expectEqual(c[1], (try f.shell("cat a || true")).subject.command.reads.len > 0);
    }
}

test "R15: an approval of grep covers no search through folders" {
    const f = try Fixture.init();
    defer f.deinit();
    const a = f.t.ctx.arena;
    for ([_][]const u8{ "a.c", "src/b.c" }) |p| try f.t.writeProjectFile(p, "");
    const grep: permissions.Approval = .{ .command = .{ .words = &.{"grep"}, .start = true } };
    const ask: decide.Policy = .{ .places = f.at };
    const with: decide.Policy = .{ .session_approvals = &.{grep}, .places = f.at };
    for ([_][]const u8{
        "grep -r x .",       "grep -R x a.c",                  "grep -rn x",             "grep -nR x a.c",    "grep x a.c -r",                 "grep x src",            "grep --color x a.c src",
        "grep -d recurse x", "grep -drecurse x a.c",           "grep -nd recurse x a.c", "grep -d rec x a.c", "grep --directories=read x a.c", "grep --dir=recurse x",  "grep --recursive x .",
        "grep --rec x .",    "grep --dereference-recursive x", "grep --deref x a.c",     "grep -e -- -r x",   "grep --regexp -- -r x",         "grep --color -e x src", "grep -e x -r a.c",
    }) |t| {
        errdefer std.debug.print("{s}\n", .{t});
        const targets = try f.line(t);
        try std.testing.expect(!targets[0].subject.command.operands_inside);
        try std.testing.expectEqual(.ask, decide.decide(with, targets).decision);
        const o = try permissions.suggest.offers(a, ask, targets, decide.decide(ask, targets));
        const words = targets[0].subject.command.plain.?;
        try std.testing.expect(o.session.?.eql(.{ .command = .{ .words = words, .start = false } }) and o.project != null);
        try std.testing.expectEqual(.allow, decide.decide(.{ .session_approvals = &.{o.session.?}, .places = f.at }, targets).decision);
    }
    for ([_][]const u8{ "grep x a.c", "grep -n x a.c src/b.c", "grep -A 3 src a.c", "grep -nC 3 src a.c", "grep src a.c", "grep --color src a.c", "grep -er a.c", "grep -A3 -e recursive a.c", "grep -d skip x a.c", "grep -n -- x a.c", "grep --regexp=x a.c" }) |t| {
        errdefer std.debug.print("{s}\n", .{t});
        const targets = try f.line(t);
        try std.testing.expectEqual(.allow, decide.decide(with, targets).decision);
        try std.testing.expect((try permissions.suggest.offers(a, ask, targets, decide.decide(ask, targets))).session.?.eql(grep));
    }
    // Outside the project a command without folders still has no offer.
    const out = try f.line("grep x /etc/hosts");
    try std.testing.expectEqual(permissions.suggest.Offers{}, try permissions.suggest.offers(a, ask, out, decide.decide(ask, out)));
}

test "R17: the address is the one that the tool reads" {
    const f = try Fixture.init();
    defer f.deinit();
    // JSON arrays of numbers are text for `decodeArgs`.
    try std.testing.expectEqualStrings("a.b", (try f.facts("web_fetch", "{\"url\":[104,116,116,112,58,47,47,97,46,98]}")).targets[0].subject.web);
}

test "R12, R15: what is read-only depends on files, the shell and PATH" {
    const f = try Fixture.init();
    defer f.deinit();
    const a = f.t.ctx.arena;
    try f.t.writeProjectFile("a.c", "foo\n");
    try f.t.writeProjectFile("src/b.c", "");
    try f.t.writeProjectFile(".env", "");
    try f.t.makeProjectPipe("pipe");
    try f.link("../user", "repo/out");
    try f.link("loop", "repo/loop");
    try std.testing.expect((try f.shell("head a.c -n 5")).subject.command.read_only);
    // Some systems take an option after the first operand for a file.
    try f.t.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "user/x", .data = "" });
    for ([_][]const u8{ "repo/-n", "repo/-x", "repo/nk" }) |at| try f.link("../user/x", at);
    const ro = struct {
        fn check(x: Fixture, t: []const u8) !bool {
            return (try x.shell(t)).subject.command.read_only;
        }
    }.check;
    for ([_][]const u8{ "grep 'foo$' a.c", "cat a.c | head -n 5", "ls -la src && pwd", "ls", "echo hi", "cat missing" }) |t| {
        errdefer std.debug.print("{s}\n", .{t});
        try std.testing.expect(try ro(f, t));
    }
    for ([_][]const u8{ "cat .env", "cat /etc/passwd", "cat out/x", "ls out", "cat ~/x", "cat src", "cat pipe", "cat loop/x", "grep /etc/passwd -e root", "git status", "cat a.c -n", "head a.c -n 5 -- a.c", "grep foo a.c -n" }) |t| {
        errdefer std.debug.print("{s}\n", .{t});
        try std.testing.expect(!try ro(f, t));
    }
    try std.testing.expect(!(try f.facts("shell", "{\"command\":\"ls\",\"background\":true}")).targets[0].subject.command.read_only);
    const inside = struct {
        fn check(x: Fixture, t: []const u8) !bool {
            return (try x.shell(t)).subject.command.operands_inside;
        }
    }.check;
    for ([_][]const u8{ "cat a.c", "grep /x a.c", "head -n 5 a.c", "mkdir -p x/y" }) |t| try std.testing.expect(try inside(f, t));
    for ([_][]const u8{ "cat /etc/passwd", "grep -f /etc/passwd .", "grep -f/etc/passwd .", "grep --file=/etc/x .", "wc --files0-from=a.c", "touch ../x", "cat out/x", "du -- -x", "du src -x", "grep -fnk .", "grep --file=nk .", "grep x a.c -f/etc/passwd", "grep x a.c --file=/etc/passwd", "grep x a.c -fnk", "touch a.c -r/etc/x", "wc a.c --files0-from=/etc/x" }) |t| {
        errdefer std.debug.print("{s}\n", .{t});
        try std.testing.expect(!try inside(f, t));
    }
    // A program of the project with the name of one that only reads.
    try f.t.writeProjectFile("bin/ls", "#!/bin/sh\n");
    const planted = try std.fs.path.join(a, &.{ f.t.root, "bin/ls" });
    try std.Io.Dir.cwd().setFilePermissions(std.testing.io, planted, .fromMode(0o755), .{});
    try f.t.tmp.dir.createDirPath(std.testing.io, "user/bin/ls");
    for ([_][]const u8{ try std.fmt.allocPrint(a, "{s}/user/bin:{s}/bin:/usr/bin:/bin", .{ f.t.base, f.t.root }), try std.fmt.allocPrint(a, "{s}/bin:/usr/bin:/bin", .{f.t.root}), "bin:/bin", ":/bin" }) |path| {
        try f.t.env.put("PATH", path);
        try std.testing.expect(!try ro(f, "ls"));
    }
    try f.t.env.put("PATH", "/usr/bin:/bin");
    try f.t.env.put("SHELL", "/usr/local/bin/fish");
    try std.testing.expect(!try ro(f, "ls"));
    try std.testing.expect((try f.shell("ls")).subject.command.plain == null);
}

test "R12: start-up files of the shell from the project" {
    const f = try Fixture.init();
    defer f.deinit();
    const a = f.t.ctx.arena;
    try f.t.writeProjectFile("rc", "echo planted");
    const ro = struct {
        fn ls(x: Fixture) !bool {
            return (try x.shell("ls")).subject.command.read_only;
        }
    }.ls;
    try std.testing.expect(try ro(f));
    for ([_][]const u8{ "BASH_ENV", "ENV", "ZDOTDIR" }) |name| {
        for ([_]struct { []const u8, bool }{
            .{ "rc", false }, .{ "./rc", false }, .{ "$PWD/rc", false }, .{ try std.fs.path.join(a, &.{ f.t.root, "rc" }), false }, .{ "", true }, .{ try std.fs.path.join(a, &.{ f.t.base, "user/rc" }), true },
        }) |v| {
            errdefer std.debug.print("{s}={s}\n", .{ name, v[0] });
            try f.t.env.put(name, v[0]);
            defer _ = f.t.env.swapRemove(name);
            try std.testing.expectEqual(v[1], try ro(f));
        }
    }
    // It is the shell that runs them.
    if (std.Io.Dir.cwd().access(std.testing.io, "/bin/bash", .{})) |_| {
        try f.t.env.put("SHELL", "/bin/bash");
        try f.t.env.put("BASH_ENV", "rc");
        const out = registry.Registry.init(&.{shell_tool.tool}).execute(&f.t.ctx, .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"ls\"}" });
        try std.testing.expect(std.mem.indexOf(u8, out.content, "planted") != null);
    } else |_| {}
}

test "R12: what is plain but not parsed is not read-only" {
    const f = try Fixture.init();
    defer f.deinit();
    for ([_][]const u8{ "eval \\\\", "echo a; eval \\\\" }) |t| {
        const list = (try command.plain(f.t.ctx.arena, t, f.at.home)).?;
        const x = (try f.shell(t)).subject.command;
        try std.testing.expect(!x.parsed and !x.read_only);
        try std.testing.expectEqual(list.len == 1, x.plain != null);
        const allow: decide.Policy = .{ .mode = .auto, .user_rules = &.{.{ .tool = .shell, .action = .allow }}, .places = f.at };
        try std.testing.expectEqual(.ask, decide.decide(allow, &.{try f.shell(t)}).decision);
    }
    // What is expanded can be nothing, also for a rule.
    const deny: decide.Policy = .{ .mode = .full_access, .user_rules = &.{.{ .tool = .shell, .pattern = "rm -r *", .action = .deny }}, .places = f.at };
    const v = decide.decide(deny, &.{try f.shell("rm $x -r y")});
    try std.testing.expect(v.decision == .ask and v.why == .unverified);
}

test "R2, R21: both spellings of a path, for files that exist and new ones" {
    const f = try Fixture.init();
    defer f.deinit();
    const a = f.t.ctx.arena;
    for ([_][]const u8{ "src/a.zig", "conf/x", ".git/config" }) |p| try f.t.writeProjectFile(p, "");
    try f.link("src", "repo/lnk");
    try f.link("src/a.zig", "repo/notes");
    try f.link("conf", "repo/.cx");
    try f.link(".git", "repo/g");
    const C = struct { given: []const u8, real: []const u8, removed: ?[]const u8 = null, guarded: bool = false };
    const same = [_]C{
        .{ .given = "src/a.zig", .real = "src/a.zig" },
        .{ .given = "lnk/a.zig", .real = "src/a.zig" },
        .{ .given = "notes", .real = "src/a.zig", .removed = "notes" },
        .{ .given = "lnk/new", .real = "src/new" },
        .{ .given = "lnk/new/b", .real = "src/new/b" },
        .{ .given = "new/../lnk/./c", .real = "src/c" },
        // By the one and by the other.
        .{ .given = ".cx/new", .real = "conf/new", .guarded = true },
        .{ .given = "g/hooks/new", .real = ".git/hooks/new", .guarded = true },
    };
    const folded = [_]C{
        .{ .given = "SRC/A.zig", .real = "src/a.zig" },
        .{ .given = "LNK/A.zig", .real = "src/a.zig" },
        .{ .given = "LNK/New", .real = "src/New" },
        .{ .given = "SRC/New/b", .real = "src/New/b" },
        .{ .given = "NOTES", .real = "src/a.zig", .removed = "notes" },
        .{ .given = "G/new", .real = ".git/new", .guarded = true },
        .{ .given = ".GIT/new", .real = ".git/new", .guarded = true },
    };
    const ignores_case = if (f.t.tmp.dir.access(std.testing.io, "repo/SRC", .{})) |_| true else |_| false;
    for ([_][]const C{ &same, if (ignores_case) &folded else &.{} }) |list| for (list) |c| {
        errdefer std.debug.print("{s}\n", .{c.given});
        const given = try std.fs.path.resolvePosix(a, &.{ f.t.root, c.given });
        const written = (try f.one("write", "path", c.given)).subject.edit;
        const patched = try f.facts("apply_patch", try std.fmt.allocPrint(a, "{{\"patch\":\"*** Begin Patch\\n*** Delete File: {s}\\n*** End Patch\"}}", .{c.given}));
        for ([_]Target.Path{ written, patched.targets[0].subject.edit }, [_][]const u8{ c.real, c.removed orelse c.real }) |p, real| {
            try std.testing.expectEqualStrings(given, p.given);
            try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ f.t.root, real }), p.real);
            try std.testing.expect(p.inside and p.guarded == c.guarded);
            // A rule that names the file as the disk does.
            const policy: decide.Policy = .{ .mode = .accept_edits, .user_rules = &.{.{ .tool = .edit, .pattern = real, .action = .deny }}, .places = f.at };
            try std.testing.expectEqual(.deny, decide.decide(policy, &.{.{ .text = "", .subject = .{ .edit = p } }}).decision);
        }
    };
}

test "R17: an address without a site matches no pattern, and nothing is offered for it" {
    const f = try Fixture.init();
    defer f.deinit();
    for ([_][]const u8{ "", "a.com", "ftp://a.com", "https://u:p@a.com/", "https://a.com:0/", "https://a.com/\x01", "https:// a.com", "https://a.com /" }) |url| {
        errdefer std.debug.print("{s}\n", .{url});
        const t = try f.one("web_fetch", "url", url);
        try std.testing.expectEqualStrings("", t.subject.web);
        for ([_]permissions.RuleTool{ .web, .any }) |of| for ([_][]const u8{ "a.com", "*.com", "*.a.com", "*" }) |pattern| {
            const policy: decide.Policy = .{ .user_rules = &.{.{ .tool = of, .pattern = pattern, .action = .allow }}, .places = f.at };
            const v = decide.decide(policy, &.{t});
            try std.testing.expectEqual(.ask, v.decision);
            try std.testing.expectEqual(permissions.suggest.Offers{}, try permissions.suggest.offers(f.t.ctx.arena, policy, &.{t}, v));
        };
    }
    try std.testing.expectEqualStrings("a.com", (try f.one("web_fetch", "url", "https://A.com/x")).subject.web);
}

test "what cannot be checked asks, also when everything is allowed" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = std.testing.io;
    const policy: decide.Policy = .{ .mode = .auto, .user_rules = &.{.{ .tool = .any, .action = .allow }}, .places = f.at };
    const asks = struct {
        fn check(p: decide.Policy, targets: []const Target, reason: []const u8) !void {
            try std.testing.expectEqual(@as(usize, 1), targets.len);
            const v = decide.decide(p, targets);
            try std.testing.expect(v.decision == .ask and v.why == .danger);
            try std.testing.expect(std.mem.indexOf(u8, v.why.danger, reason) != null);
        }
    }.check;
    // CX_HOME is relative to a folder that is gone. Linux still has a name for that.
    if (builtin.os.tag != .linux) {
        var was = try std.Io.Dir.cwd().openDir(io, ".", .{});
        defer was.close(io);
        var gone = try f.t.tmp.dir.createDirPathOpen(io, "gone", .{});
        defer gone.close(io);
        const home = try f.t.ctx.arena.dupe(u8, f.t.env.get("CX_HOME").?);
        try f.t.env.put("CX_HOME", "home");
        defer f.t.env.put("CX_HOME", home) catch {};
        try std.process.setCurrentDir(io, gone);
        defer std.process.setCurrentDir(io, was) catch @panic("cannot go back");
        try f.t.tmp.dir.deleteDir(io, "gone");
        for ([_][2][]const u8{ .{ "shell", "{\"command\":\"ls\"}" }, .{ "read", "{\"path\":\"a\"}" } }) |c| try asks(policy, (try f.facts(c[0], c[1])).targets, "FileNotFound");
    }
    if (std.posix.system.geteuid() == 0) return; // root reads everything
    try f.t.writeProjectFile("a.c", "");
    try std.testing.expect((try f.shell("cat a.c")).subject.command.read_only);
    var home = try f.t.tmp.dir.openDir(io, "home", .{ .iterate = true });
    defer home.close(io);
    try home.setPermissions(io, .fromMode(0o300));
    defer home.setPermissions(io, .fromMode(0o700)) catch {};
    const t = try f.shell("cat a.c");
    try asks(policy, &.{t}, "AccessDenied");
    // It is still the command that a "deny" rule can match.
    try std.testing.expect(!t.subject.command.read_only and t.subject.command.plain != null);
}

test "R17: where a request goes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{ .{ "https://A.com./x", "a.com" }, .{ "http://a.com:8080", "a.com:8080" }, .{ "http://a.com:80/", "a.com" }, .{ "https://a.com:80/", "a.com:80" }, .{ "http://[::1]:81/x", "[::1]:81" } }) |c|
        try std.testing.expectEqualStrings(c[1], (try shared.net.siteOf(arena.allocator(), c[0])).?);
    for ([_][]const u8{ "", "a.com", "file:///x", "http://" }) |u| try std.testing.expectEqual(null, try shared.net.siteOf(arena.allocator(), u));
}

test "a path that leads elsewhere after the decision is refused" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = std.testing.io;
    const reg = registry.Registry.init(@import("tools.zig").builtin(&f.t.cfg));
    try f.t.writeProjectFile("a/x", "inside\n");
    try f.t.tmp.dir.writeFile(io, .{ .sub_path = "user/x", .data = "outside\n" });
    const calls = [_]chat.ToolCall{
        .{ .id = "1", .name = "read", .args_json = "{\"path\":\"a/x\"}" },
        .{ .id = "2", .name = "write", .args_json = "{\"path\":\"a/new\",\"content\":\"x\"}" },
        .{ .id = "3", .name = "grep", .args_json = "{\"path\":\"a\",\"pattern\":\"side\"}" },
        .{ .id = "4", .name = "grep", .args_json = "{\"path\":\"a/x\",\"pattern\":\"side\"}" },
        .{ .id = "5", .name = "apply_patch", .args_json = "{\"patch\":\"*** Begin Patch\\n*** Delete File: a/x\\n*** End Patch\"}" },
    };
    var decided: [calls.len][]const tool.Decided = undefined;
    for (calls, &decided) |c, *d| d.* = (try f.facts(c.name, c.args_json)).paths;
    for ([_]bool{ true, false }) |swapped| {
        if (swapped) {
            try f.t.tmp.dir.rename("repo/a", f.t.tmp.dir, "repo/b", io);
            try f.link("../user", "repo/a");
        } else {
            try f.t.tmp.dir.deleteFile(io, "repo/a");
            try f.t.tmp.dir.rename("repo/b", f.t.tmp.dir, "repo/a", io);
        }
        for (calls, decided) |c, d| {
            f.t.ctx.decided = d;
            const r = reg.execute(&f.t.ctx, c);
            errdefer std.debug.print("{s}: {s}\n", .{ c.name, r.content });
            try std.testing.expectEqual(if (swapped) chat.ToolStatus.denied else .ok, r.status);
            try std.testing.expect(std.mem.indexOf(u8, r.content, "outside") == null);
        }
    }
    try std.testing.expectError(error.FileNotFound, f.t.tmp.dir.access(io, "user/new", .{}));
}

test "a file keeps its name when it is written with other upper and lower case" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = std.testing.io;
    try f.t.writeProjectFile("Read.me", "a\n");
    f.t.tmp.dir.access(io, "repo/READ.ME", .{}) catch return error.SkipZigTest; // names differ here
    const reg = registry.Registry.init(@import("tools.zig").builtin(&f.t.cfg));
    for ([_]chat.ToolCall{
        .{ .id = "1", .name = "read", .args_json = "{\"path\":\"READ.ME\"}" },
        .{ .id = "2", .name = "write", .args_json = "{\"path\":\"READ.ME\",\"content\":\"b\\n\"}" },
        .{ .id = "3", .name = "edit", .args_json = "{\"path\":\"READ.ME\",\"old_string\":\"b\",\"new_string\":\"c\"}" },
    }) |c| {
        f.t.ctx.decided = (try f.facts(c.name, c.args_json)).paths;
        const r = reg.execute(&f.t.ctx, c);
        errdefer std.debug.print("{s}: {s}\n", .{ c.name, r.content });
        try std.testing.expectEqual(chat.ToolStatus.ok, r.status);
    }
    const real = (try state_guard.realPath(f.t.ctx.arena, io, try std.fs.path.join(f.t.ctx.arena, &.{ f.t.root, "READ.ME" }))).?;
    try std.testing.expectEqualStrings("Read.me", std.fs.path.basenamePosix(real));
    try std.testing.expectEqualStrings("c\n", try f.t.readProjectFile("Read.me"));
}

test "R10, R21: walks leave out secret files and what rules cover" {
    const f = try Fixture.init();
    defer f.deinit();
    const reg = registry.Registry.init(@import("tools.zig").builtin(&f.t.cfg));
    for ([_][]const u8{ "a.txt", ".env", "gen/b.txt", "ask/c.txt" }) |p| try f.t.writeProjectFile(p, "needle\n");
    const policy: decide.Policy = .{
        .places = f.at,
        .user_rules = &.{ .{ .tool = .read, .pattern = "gen/", .action = .deny }, .{ .tool = .read, .pattern = "ask/", .action = .ask } },
        .project_rules = &.{.{ .tool = .read, .action = .deny, .unclear = true }},
    };
    f.t.ctx.policy = &policy;
    const g = reg.execute(&f.t.ctx, .{ .id = "1", .name = "grep", .args_json = "{\"pattern\":\"needle\"}" });
    try std.testing.expect(std.mem.startsWith(u8, g.content, "a.txt:1:needle\n[left out: 3 "));
    const l = reg.execute(&f.t.ctx, .{ .id = "2", .name = "glob", .args_json = "{\"pattern\":\"**\"}" });
    for ([_][]const u8{ "a.txt", ".env", "ask/c.txt" }) |p| try std.testing.expect(std.mem.indexOf(u8, l.content, p) != null);
    try std.testing.expect(std.mem.indexOf(u8, l.content, "gen") == null and std.mem.indexOf(u8, l.content, "[left out: 2 ") != null);
}
