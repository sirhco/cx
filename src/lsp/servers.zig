//! The language servers cx knows (M4a R4), with the user's and the project's changes (R2, R3);
//! the server a file goes to (R4), its language id (R15), its root (R12), and the servers a
//! project lists (R6). Pure apart from `stat` and `access`.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const config = @import("../config/config.zig");

pub const Builtin = struct {
    name: []const u8,
    command: []const []const u8,
    extensions: []const []const u8,
    /// R12: a server's root is the nearest folder holding one of these…
    workspace: []const []const u8,
    /// …else the nearest holding one of these. Detection (R6) takes both.
    markers: []const []const u8,
};

/// R4, in the order a file's extension is matched in.
pub const builtins = [_]Builtin{
    .{ .name = "rust-analyzer", .command = &.{"rust-analyzer"}, .extensions = &.{".rs"}, .workspace = &.{"Cargo.lock"}, .markers = &.{"Cargo.toml"} },
    .{ .name = "gopls", .command = &.{"gopls"}, .extensions = &.{".go"}, .workspace = &.{"go.work"}, .markers = &.{"go.mod"} },
    .{
        .name = "typescript-language-server",
        .command = &.{ "typescript-language-server", "--stdio" },
        .extensions = &.{ ".ts", ".tsx", ".mts", ".cts", ".js", ".jsx", ".mjs", ".cjs" },
        .workspace = &.{ "package-lock.json", "pnpm-lock.yaml", "yarn.lock", "bun.lockb", "bun.lock" },
        .markers = &.{ "package.json", "tsconfig.json" },
    },
    .{ .name = "pyright", .command = &.{ "pyright-langserver", "--stdio" }, .extensions = &.{ ".py", ".pyi" }, .workspace = &.{}, .markers = &.{"pyproject.toml"} },
    .{ .name = "zls", .command = &.{"zls"}, .extensions = &.{ ".zig", ".zon" }, .workspace = &.{"build.zig"}, .markers = &.{"build.zig"} },
    .{ .name = "clangd", .command = &.{"clangd"}, .extensions = &.{ ".c", ".h", ".cc", ".cpp", ".cxx", ".hpp", ".hh", ".hxx" }, .workspace = &.{"compile_commands.json"}, .markers = &.{"compile_commands.json"} },
};

/// A server after the config (R2, R3).
pub const Server = struct {
    name: []const u8,
    command: []const []const u8,
    extensions: []const []const u8,
    workspace: []const []const u8 = &.{},
    markers: []const []const u8 = &.{},
    builtin: bool = false,
    enabled: bool = true,
};

/// A server the project lists (R6).
pub const Listed = struct {
    server: Server,
    /// The resolved program (as found on `PATH`), then the command's other items.
    argv: []const []const u8,
    /// `LSP <name>: <path> <other items>`: what trust covers (R7).
    line: []const u8,
};

const language_ids = [_][2][]const u8{
    .{ ".rs", "rust" },        .{ ".go", "go" },
    .{ ".ts", "typescript" },  .{ ".mts", "typescript" },
    .{ ".cts", "typescript" }, .{ ".tsx", "typescriptreact" },
    .{ ".js", "javascript" },  .{ ".mjs", "javascript" },
    .{ ".cjs", "javascript" }, .{ ".jsx", "javascriptreact" },
    .{ ".py", "python" },      .{ ".pyi", "python" },
    .{ ".zig", "zig" },        .{ ".zon", "zig" },
    .{ ".c", "c" },            .{ ".h", "c" },
    .{ ".cc", "cpp" },         .{ ".cpp", "cpp" },
    .{ ".cxx", "cpp" },        .{ ".hpp", "cpp" },
    .{ ".hh", "cpp" },         .{ ".hxx", "cpp" },
};

/// R15: a built-in server's id for the extension; else (and for a user-added server) the
/// extension without its dot.
pub fn languageId(builtin: bool, ext: []const u8) []const u8 {
    if (builtin) for (language_ids) |p| if (std.mem.eql(u8, p[0], ext)) return p[1];
    return if (ext.len > 0 and ext[0] == '.') ext[1..] else ext;
}

/// R2, R3: the built-ins with the entries applied, then the user's new servers in config order.
/// Empty when `lsp` is off.
pub fn resolve(a: std.mem.Allocator, rules: config.lsp_rules.Rules) error{OutOfMemory}![]const Server {
    if (rules.off) return &.{};
    var out: std.ArrayList(Server) = .empty;
    for (builtins) |b| try out.append(a, .{ .name = b.name, .command = b.command, .extensions = b.extensions, .workspace = b.workspace, .markers = b.markers, .builtin = true });
    for (rules.entries) |e| {
        const i = find(out.items, e.name) orelse new: {
            // `lsp_rules.finish` keeps a project's entry only for a known name, and a new user
            // server only with its command and extensions.
            if (e.project) continue;
            try out.append(a, .{ .name = e.name, .command = e.command.?, .extensions = e.extensions.? });
            break :new out.items.len - 1;
        };
        const s = &out.items[i];
        if (e.command) |c| s.command = c;
        if (e.extensions) |x| s.extensions = x;
        if (e.disabled) |d| s.enabled = !d;
    }
    return out.items;
}

fn find(list: []const Server, name: []const u8) ?usize {
    for (list, 0..) |s, i| if (std.mem.eql(u8, s.name, name)) return i;
    return null;
}

/// R4: the first listed server whose extensions hold `path`'s extension, compared
/// case-sensitively.
pub fn serverFor(listed: []const Listed, path: []const u8) ?usize {
    const ext = std.fs.path.extension(path);
    if (ext.len < 2) return null;
    for (listed, 0..) |l, i| for (l.server.extensions) |x| if (std.mem.eql(u8, x, ext)) return i;
    return null;
}

/// R12: walking up from `file`'s folder to `root` (both included), the nearest folder holding a
/// workspace marker; else the nearest holding a marker; else `root`. A user-added server has
/// no markers: `root`.
pub fn rootFor(a: std.mem.Allocator, io: std.Io, s: Server, file: []const u8, root: []const u8) error{ OutOfMemory, Canceled }![]const u8 {
    for ([_][]const []const u8{ s.workspace, s.markers }) |names| {
        if (names.len == 0) continue;
        var dir: []const u8 = std.fs.path.dirname(file) orelse root;
        while (shared.paths.below(dir, root)) {
            for (names) |n| if (try isFile(a, io, dir, n)) return dir;
            const up = std.fs.path.dirname(dir) orelse break;
            if (up.len >= dir.len) break;
            dir = up;
        }
    }
    return root;
}

/// R6: the enabled servers that the project lists, each with its argv and its line. A built-in
/// needs one of its markers as a regular file in `root` itself; every server needs its first
/// command item to resolve: a bare name through the entries of `path_value` that
/// `shared.paths.programPath` keeps (absolute, resolving, not inside `real_root` nor
/// `excluded`), an absolute path as it is.
pub fn detect(a: std.mem.Allocator, io: std.Io, path_value: ?[]const u8, list: []const Server, root: []const u8, real_root: []const u8, excluded: []const []const u8) error{ OutOfMemory, Canceled }![]const Listed {
    if (list.len == 0) return &.{};
    const path = try shared.paths.programPath(a, io, path_value, real_root, excluded);
    var out: std.ArrayList(Listed) = .empty;
    for (list) |s| {
        if (!s.enabled) continue;
        if (s.builtin and !try hasMarker(a, io, root, s)) continue;
        const exe = try shared.paths.resolveCommand(a, io, s.command[0], real_root, path) orelse continue;
        const argv = try a.alloc([]const u8, s.command.len);
        argv[0] = exe;
        @memcpy(argv[1..], s.command[1..]);
        var line: std.ArrayList(u8) = .empty;
        try line.print(a, "LSP {s}: {s}", .{ s.name, exe });
        for (s.command[1..]) |c| try line.print(a, " {s}", .{c});
        try out.append(a, .{ .server = s, .argv = argv, .line = line.items });
    }
    return out.items;
}

fn hasMarker(a: std.mem.Allocator, io: std.Io, root: []const u8, s: Server) error{ OutOfMemory, Canceled }!bool {
    for ([_][]const []const u8{ s.workspace, s.markers }) |names| for (names) |n| if (try isFile(a, io, root, n)) return true;
    return false;
}

fn isFile(a: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8) error{ OutOfMemory, Canceled }!bool {
    const path = try std.fs.path.join(a, &.{ dir, name });
    defer a.free(path);
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch |e| return if (e == error.Canceled) error.Canceled else false;
    return st.kind == .file;
}

const testing = std.testing;
const Entry = config.lsp_rules.Entry;

/// Every enabled server as listed, without detection.
fn allListed(a: std.mem.Allocator, list: []const Server) ![]const Listed {
    var out: std.ArrayList(Listed) = .empty;
    for (list) |s| if (s.enabled) try out.append(a, .{ .server = s, .argv = s.command, .line = "" });
    return out.items;
}

fn nameFor(listed: []const Listed, path: []const u8) ?[]const u8 {
    return listed[serverFor(listed, path) orelse return null].server.name;
}

test "M4a R4: the built-ins in their order, and config knows the same names" {
    try testing.expectEqual(config.lsp_rules.builtin_names.len, builtins.len);
    for (builtins, config.lsp_rules.builtin_names) |b, n| try testing.expectEqualStrings(n, b.name);
    try testing.expectEqualStrings("typescript-language-server", builtins[2].command[0]);
    try testing.expectEqualStrings("--stdio", builtins[2].command[1]);
    try testing.expectEqualStrings("pyright-langserver", builtins[3].command[0]);
    try testing.expectEqual(@as(usize, 0), builtins[3].workspace.len);
    try testing.expectEqualStrings("build.zig", builtins[4].workspace[0]);
    try testing.expectEqual(@as(usize, 5), builtins[2].workspace.len);
}

test "M4a R4: a file goes to the first enabled, listed server with its extension, case-sensitively" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plain = try allListed(a, try resolve(a, .{}));
    try testing.expectEqualStrings("typescript-language-server", nameFor(plain, "/p/a.ts").?);
    try testing.expectEqualStrings("zls", nameFor(plain, "/p/build.zig.zon").?);
    try testing.expectEqualStrings("clangd", nameFor(plain, "/p/x.hpp").?);
    for ([_][]const u8{ "/p/main.RS", "/p/Makefile", "/p/.zig", "/p/a." }) |p| try testing.expectEqual(@as(?[]const u8, null), nameFor(plain, p));
    const mine: Entry = .{ .name = "mine", .command = &.{"/x/m"}, .extensions = &.{".go"}, .source = "u" };
    try testing.expectEqualStrings("gopls", nameFor(try allListed(a, try resolve(a, .{ .entries = &.{mine} })), "/p/a.go").?);
    const off: Entry = .{ .name = "gopls", .disabled = true, .source = "p", .project = true };
    try testing.expectEqualStrings("mine", nameFor(try allListed(a, try resolve(a, .{ .entries = &.{ mine, off } })), "/p/a.go").?);
    try testing.expectEqual(@as(usize, 0), (try resolve(a, .{ .off = true })).len);
}

test "M4a R2, R15: a user entry replaces a built-in's fields; language ids by extension" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const over: Entry = .{ .name = "zls", .command = &.{ "/opt/zls", "--x" }, .extensions = &.{".zig2"}, .source = "u" };
    const list = try resolve(a, .{ .entries = &.{over} });
    try testing.expectEqual(builtins.len, list.len);
    try testing.expectEqualStrings("/opt/zls", list[4].command[0]);
    try testing.expectEqualStrings(".zig2", list[4].extensions[0]);
    try testing.expect(list[4].builtin and list[4].enabled);
    for ([_][2][]const u8{
        .{ ".rs", "rust" },        .{ ".go", "go" },               .{ ".ts", "typescript" }, .{ ".mts", "typescript" },
        .{ ".cts", "typescript" }, .{ ".tsx", "typescriptreact" }, .{ ".js", "javascript" }, .{ ".mjs", "javascript" },
        .{ ".cjs", "javascript" }, .{ ".jsx", "javascriptreact" }, .{ ".py", "python" },     .{ ".pyi", "python" },
        .{ ".zig", "zig" },        .{ ".zon", "zig" },             .{ ".c", "c" },           .{ ".h", "c" },
        .{ ".cc", "cpp" },         .{ ".cpp", "cpp" },             .{ ".cxx", "cpp" },       .{ ".hpp", "cpp" },
        .{ ".hh", "cpp" },         .{ ".hxx", "cpp" },
    }) |p| try testing.expectEqualStrings(p[1], languageId(true, p[0]));
    try testing.expectEqualStrings("zig2", languageId(true, ".zig2"));
    try testing.expectEqualStrings("my", languageId(false, ".my"));
    try testing.expectEqualStrings("go", languageId(false, ".go"));
}

/// A temp folder with `dirs`, the regular files `files` and the runnable files `programs`.
fn makeTree(tmp: *testing.TmpDir, dirs: []const []const u8, files: []const []const u8, programs: []const []const u8) !void {
    const io = testing.io;
    for (dirs) |d| try tmp.dir.createDirPath(io, d);
    for (files) |f| try tmp.dir.writeFile(io, .{ .sub_path = f, .data = "" });
    for (programs) |p| (try tmp.dir.createFile(io, p, .{ .permissions = .executable_file })).close(io);
}

test "M4a R6: a marker in the root lists a server; member folders do not; programs inside the project do not count" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try makeTree(&tmp, &.{ "repo/.git", "repo/services/api", "repo/sub", "repo/bin", "bin" }, &.{
        "repo/build.zig", "repo/services/api/go.mod", "repo/compile_commands.json", "repo/pyproject.toml",
    }, &.{ "bin/zls", "bin/gopls", "bin/mine", "bin/pyright-langserver", "repo/bin/clangd" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const root = try std.fs.path.join(a, &.{ base, "repo" });
    const bin = try std.fs.path.join(a, &.{ base, "bin" });
    const inside = try std.fs.path.join(a, &.{ base, "repo/bin" });
    const path_value = try std.mem.join(a, ":", &.{ inside, bin, "relative", "/nonexistent" });
    const mine: Entry = .{ .name = "mine", .command = try a.dupe([]const u8, &.{ try std.fs.path.join(a, &.{ bin, "mine" }), "--stdio" }), .extensions = &.{".m"}, .source = "u" };
    const got = try detect(a, io, path_value, try resolve(a, .{ .entries = &.{mine} }), root, root, &.{});
    const lines = [_][]const u8{
        try std.fmt.allocPrint(a, "LSP pyright: {s}/pyright-langserver --stdio", .{bin}),
        try std.fmt.allocPrint(a, "LSP zls: {s}/zls", .{bin}),
        try std.fmt.allocPrint(a, "LSP mine: {s}/mine --stdio", .{bin}),
    };
    try testing.expectEqual(lines.len, got.len);
    for (lines, got) |want, l| try testing.expectEqualStrings(want, l.line);
    try testing.expectEqualStrings(try std.fs.path.join(a, &.{ bin, "zls" }), got[1].argv[0]);
    try testing.expectEqual(@as(usize, 1), got[1].argv.len);
    try testing.expectEqualStrings("--stdio", got[0].argv[1]);
    // `disabled` and `lsp: false`.
    const off: Entry = .{ .name = "zls", .disabled = true, .source = "p", .project = true };
    const fewer = try detect(a, io, path_value, try resolve(a, .{ .entries = &.{ mine, off } }), root, root, &.{});
    try testing.expectEqual(@as(usize, 2), fewer.len);
    try testing.expectEqualStrings("pyright", fewer[0].server.name);
    try testing.expectEqual(@as(usize, 0), (try detect(a, io, path_value, try resolve(a, .{ .off = true }), root, root, &.{})).len);
    // Without PATH no bare name resolves; a missing absolute command is not listed.
    const gone: Entry = .{ .name = "mine", .command = &.{"/nonexistent/cx-test-lsp"}, .source = "u" };
    const none = try detect(a, io, null, try resolve(a, .{ .entries = &.{ mine, gone } }), root, root, &.{});
    try testing.expectEqual(@as(usize, 0), none.len);
}

test "M4a R12: the root is the nearest workspace marker, else the nearest marker, else the project root" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try makeTree(&tmp, &.{ "repo/.git", "repo/ws/crates/a/src", "repo/ws/crates/b", "repo/solo/src", "repo/none/x" }, &.{
        "Cargo.lock", "repo/ws/Cargo.lock", "repo/ws/crates/a/Cargo.toml", "repo/ws/crates/b/Cargo.toml", "repo/solo/Cargo.toml",
    }, &.{});
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const root = try std.fs.path.join(a, &.{ base, "repo" });
    const p = struct {
        fn f(al: std.mem.Allocator, r: []const u8, rel: []const u8) ![]const u8 {
            return std.fs.path.join(al, &.{ r, rel });
        }
    }.f;
    const ra = (try resolve(a, .{}))[0];
    try testing.expectEqualStrings("rust-analyzer", ra.name);
    try testing.expectEqualStrings(try p(a, root, "ws"), try rootFor(a, io, ra, try p(a, root, "ws/crates/a/src/lib.rs"), root));
    try testing.expectEqualStrings(try p(a, root, "ws"), try rootFor(a, io, ra, try p(a, root, "ws/crates/b/x.rs"), root));
    try testing.expectEqualStrings(try p(a, root, "solo"), try rootFor(a, io, ra, try p(a, root, "solo/src/main.rs"), root));
    // `Cargo.lock` above the project root does not count.
    try testing.expectEqualStrings(root, try rootFor(a, io, ra, try p(a, root, "none/x/y.rs"), root));
    const user: Server = .{ .name = "m", .command = &.{"m"}, .extensions = &.{".rs"} };
    try testing.expectEqualStrings(root, try rootFor(a, io, user, try p(a, root, "ws/crates/a/src/lib.rs"), root));
}
