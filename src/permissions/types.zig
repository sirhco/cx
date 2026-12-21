//! What the parts of `permissions` share.
const std = @import("std");
const command = @import("command.zig");

pub const Effect = enum { read, write, exec, net, meta };
pub const Decision = enum { allow, ask, deny };

pub const Mode = enum {
    ask,
    accept_edits,
    auto,
    full_access,

    pub const names = [_][]const u8{ "ask", "accept-edits", "auto", "full-access" };

    pub fn name(m: Mode) []const u8 {
        return names[@backingInt(m)];
    }
    pub fn parse(text: []const u8) ?Mode {
        for (names, 0..) |n, i| if (std.mem.eql(u8, n, text)) return @fromBackingInt(@intCast(i));
        return null;
    }
    /// The mode after this one for Shift-Tab, which never leads to `full_access`.
    pub fn next(m: Mode) Mode {
        return switch (m) {
            .ask => .accept_edits,
            .accept_edits => .auto,
            .auto, .full_access => .ask,
        };
    }
};

pub const Tool = enum { read, edit, shell, web, mcp, any };

pub const max_rules = 500;
pub const max_pattern_bytes = 1024;

pub const Rule = struct {
    tool: Tool,
    /// Null: everything.
    pattern: ?[]const u8 = null,
    action: Decision,
    /// cx does not understand it, so it may match anything of its tool. Only a project has these.
    unclear: bool = false,
    /// The config file, for messages.
    source: []const u8 = "",
    /// C1 R16: `pattern` with the real spelling of its folder, when that differs. Set by
    /// `permissions.resolveRules` for deny and ask rules only. A deny or ask matches by either
    /// form; an allow never gets one and is matched as written, so a repository symlink
    /// cannot widen it.
    real_pattern: ?[]const u8 = null,
};

pub const Approval = union(enum) {
    /// Every edit in the project. Only for a session.
    edits,
    /// A folder outside the project with all that is in it, symlinks resolved.
    folder: struct { path: []const u8, edit: bool },
    command: Command,
    /// A host in lower case, with its port if that is not the usual one. See `patterns.siteMatches`.
    site: []const u8,
    /// One MCP tool by its offered name, `mcp__<server>__<tool>` (M3a R24).
    tool: []const u8,

    pub const Command = struct {
        words: []const []const u8,
        /// More words may follow.
        start: bool,
    };

    pub fn eql(a: Approval, b: Approval) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .edits => true,
            .folder => |x| x.edit == b.folder.edit and std.mem.eql(u8, x.path, b.folder.path),
            .site => |x| std.mem.eql(u8, x, b.site),
            .tool => |x| std.mem.eql(u8, x, b.tool),
            .command => |x| same: {
                if (x.start != b.command.start or x.words.len != b.command.words.len) break :same false;
                for (x.words, b.command.words) |v, w| if (!std.mem.eql(u8, v, w)) break :same false;
                break :same true;
            },
        };
    }

    /// What is copied cannot be freed one by one.
    pub fn dupe(a: Approval, arena: std.mem.Allocator) std.mem.Allocator.Error!Approval {
        return switch (a) {
            .edits => .edits,
            .folder => |x| .{ .folder = .{ .path = try arena.dupe(u8, x.path), .edit = x.edit } },
            .site => |x| .{ .site = try arena.dupe(u8, x) },
            .tool => |x| .{ .tool = try arena.dupe(u8, x) },
            .command => |x| copy: {
                const words = try arena.alloc([]const u8, x.words.len);
                for (words, x.words) |*to, w| to.* = try arena.dupe(u8, w);
                break :copy .{ .command = .{ .words = words, .start = x.start } };
            },
        };
    }
};

/// One thing that a call touches, with all that was found out about it.
pub const Target = struct {
    subject: Subject,
    /// For messages and prompts.
    text: []const u8,
    /// Why it is dangerous; null when it is not.
    danger: ?[]const u8 = null,

    pub const Subject = union(enum) {
        read: Path,
        edit: Path,
        command: Command,
        /// A host in lower case, with its port if that is not the usual one. See `patterns.siteMatches`.
        web: []const u8,
        /// Of a tool that cx knows nothing more about.
        other,
        /// An MCP tool by its offered name (M3a R24).
        mcp: []const u8,
    };
    pub const Path = struct {
        /// Both absolute; `real` has symlinks resolved.
        given: []const u8,
        real: []const u8,
        /// In the project, judged by `real`.
        inside: bool,
        /// cx's or git's own settings: see `patterns.guarded`.
        guarded: bool = false,
        folder: bool = false,
    };
    pub const Read = struct {
        path: Path,
        /// What follows below the folder `path`, with glob characters in its first part: `b*/c`.
        tail: ?[]const u8 = null,
        /// The program shows what is in a folder: `ls`, or a `grep` that searches through it.
        lists: bool = false,
        /// The command is a guess, or it may run in another folder.
        guessed: bool = false,
    };
    pub const Command = struct {
        /// Every simple command, as `command.Line.every` has them.
        all: []const command.Simple,
        parsed: bool,
        /// The line is this one command. It is understood completely only if `parsed`, too.
        plain: ?[]const []const u8 = null,
        /// Every operand of `plain` is a path in the project.
        operands_inside: bool = false,
        /// They are, but `plain` is a `grep` that may search through folders: `operands_inside` is
        /// false, and only an approval of the exact words covers it.
        walks: bool = false,
        /// The files that the line gives to programs of the table in `read_only.zig` or as input,
        /// wherever they are. For rules about reading that ask or deny.
        reads: []const Read = &.{},
        /// There are more than `reads` has, or cx did not see all of the line.
        reads_cut: bool = false,
        read_only: bool = false,
    };
};
