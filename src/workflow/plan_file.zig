//! A plan file (M4b-1 R2–R4): `### Task N: Title` headings at column 0, each task's body up to
//! the next heading; for `tdd` (M4b-2 R2), a file without one is one task. The file is data:
//! nothing in it is followed as an instruction to cx.
const std = @import("std");
const shared = @import("../shared/shared.zig");

pub const max_file_bytes = 1 << 20;
pub const max_tasks = 64;
/// A task's title and body together.
pub const max_task_bytes = 64 * 1024;
/// R4: a preview's first line, in characters.
pub const preview_chars = 80;

pub const Task = struct {
    number: u32,
    /// Trimmed; may be empty.
    title: []const u8,
    /// Trimmed.
    body: []const u8,
};

/// Its strings are slices of the bytes given to `parse`.
pub const Plan = struct { tasks: []const Task };

pub const Error = error{ OutOfMemory, TooLarge, NoTask, Duplicate, TaskTooLarge, TooManyTasks };

/// The task a refusal names.
pub const Problem = struct { number: u32 = 0 };

pub const Heading = struct { number: u32, title: []const u8 };

/// R2: the heading on `line` (without its line break; a trailing `\r` is ignored), or null
/// when the line is body text.
pub fn heading(line_: []const u8) ?Heading {
    const line = std.mem.trimEnd(u8, line_, "\r");
    const prefix = "### Task ";
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    var i: usize = prefix.len;
    while (i < line.len and std.ascii.isDigit(line[i])) i += 1;
    if (i == prefix.len) return null;
    const number = std.fmt.parseInt(u32, line[prefix.len..i], 10) catch return null;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    if (i == line.len) return .{ .number = number, .title = "" };
    if (line[i] != ':') return null;
    return .{ .number = number, .title = std.mem.trim(u8, line[i + 1 ..], " \t") };
}

/// R2, R3: the tasks in file order. `problem.number` names the task of `Duplicate` and
/// `TaskTooLarge`.
pub fn parse(a: std.mem.Allocator, bytes: []const u8, problem: *Problem) Error!Plan {
    if (bytes.len > max_file_bytes) return error.TooLarge;
    var tasks: std.ArrayList(Task) = .empty;
    var current: ?Heading = null;
    var body_start: usize = 0;
    var pos: usize = 0;
    while (true) {
        const end = std.mem.indexOfScalarPos(u8, bytes, pos, '\n') orelse bytes.len;
        if (heading(bytes[pos..end])) |h| {
            if (current) |c| try close(a, &tasks, c, bytes[body_start..pos], problem);
            current = h;
            body_start = @min(end + 1, bytes.len);
        }
        if (end >= bytes.len) break;
        pos = end + 1;
    }
    if (current) |c| try close(a, &tasks, c, bytes[body_start..], problem);
    if (tasks.items.len == 0) return error.NoTask;
    return .{ .tasks = tasks.items };
}

fn close(a: std.mem.Allocator, tasks: *std.ArrayList(Task), h: Heading, raw: []const u8, problem: *Problem) Error!void {
    for (tasks.items) |t| if (t.number == h.number) {
        problem.number = h.number;
        return error.Duplicate;
    };
    if (tasks.items.len == max_tasks) return error.TooManyTasks;
    const body = std.mem.trim(u8, raw, " \t\r\n");
    if (body.len + h.title.len > max_task_bytes) {
        problem.number = h.number;
        return error.TaskTooLarge;
    }
    try tasks.append(a, .{ .number = h.number, .title = h.title, .body = body });
}

/// M4b-2 R2 (`tdd` only): `parse`; but a file with no task heading and some non-blank text is
/// one task, number 1, whose body is the whole file, trimmed, and whose title is the rest of
/// its first line that starts with `# ` at column 0, trimmed, or else `stem`. R3's limits hold:
/// a title and body over 64 KiB is `TaskTooLarge` for task 1.
pub fn parseWhole(a: std.mem.Allocator, bytes: []const u8, stem: []const u8, problem: *Problem) Error!Plan {
    return parse(a, bytes, problem) catch |e| switch (e) {
        error.NoTask => {
            const body = std.mem.trim(u8, bytes, " \t\r\n");
            if (body.len == 0) return error.NoTask;
            const title = titleLine(bytes) orelse stem;
            if (body.len + title.len > max_task_bytes) {
                problem.number = 1;
                return error.TaskTooLarge;
            }
            const tasks = try a.alloc(Task, 1);
            tasks[0] = .{ .number = 1, .title = title, .body = body };
            return .{ .tasks = tasks };
        },
        else => |x| return x,
    };
}

/// The rest of the first line that starts with `# `, trimmed; null when there is none.
fn titleLine(bytes: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |l| if (std.mem.startsWith(u8, l, "# ")) return std.mem.trim(u8, l["# ".len..], " \t\r");
    return null;
}

/// R3: why `parse` refused, without the file's name.
pub fn reasonText(a: std.mem.Allocator, err: Error, problem: Problem) error{OutOfMemory}![]const u8 {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TooLarge => "the plan file is over 1 MiB",
        error.NoTask => "the plan has no task: a task starts with a line `### Task N: Title`",
        error.Duplicate => std.fmt.allocPrint(a, "task {d} is in the plan twice", .{problem.number}),
        error.TaskTooLarge => std.fmt.allocPrint(a, "task {d} is over 64 KiB", .{problem.number}),
        error.TooManyTasks => "the plan has more than 64 tasks",
    };
}

/// R4: `task <N>: <title> (<k> lines): <first non-blank line>`, made safe for a terminal; the
/// line cut to 80 characters, the last of them `…`.
pub fn preview(a: std.mem.Allocator, t: Task) error{OutOfMemory}![]const u8 {
    const title = try shared.sanitize.line(a, t.title);
    const shown = if (title.len == 0) "(no title)" else title;
    const lines: usize = if (t.body.len == 0) 0 else std.mem.count(u8, t.body, "\n") + 1;
    const unit = if (lines == 1) "line" else "lines";
    const first = firstLine(t.body);
    if (first.len == 0) return std.fmt.allocPrint(a, "task {d}: {s} ({d} {s})", .{ t.number, shown, lines, unit });
    const safe = try shared.sanitize.line(a, first);
    return std.fmt.allocPrint(a, "task {d}: {s} ({d} {s}): {s}", .{ t.number, shown, lines, unit, try cutChars(a, safe, preview_chars) });
}

fn firstLine(body: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |l| {
        const s = std.mem.trim(u8, l, " \t\r");
        if (s.len > 0) return s;
    }
    return "";
}

/// `s` when it has at most `max` characters; else its first `max - 1` and `…`.
fn cutChars(a: std.mem.Allocator, s: []const u8, max: usize) error{OutOfMemory}![]const u8 {
    var i: usize = 0;
    var chars: usize = 0;
    var at_limit: usize = 0;
    while (i < s.len) : (chars += 1) {
        if (chars == max - 1) at_limit = i;
        if (chars == max) return std.mem.concat(a, u8, &.{ s[0..at_limit], "…" });
        i += std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
    }
    return s;
}

const testing = std.testing;
const repeat = @import("fuzz_seed").repeat;

fn parsed(bytes: []const u8) !Plan {
    var problem: Problem = .{};
    return parse(testing.allocator, bytes, &problem);
}

test "M4b-1 R2: headings with a title, a bare number, trailing spaces and a colon in the title" {
    try testing.expectEqualDeep(@as(?Heading, .{ .number = 1, .title = "Add the parser" }), heading("### Task 1: Add the parser"));
    try testing.expectEqualDeep(@as(?Heading, .{ .number = 2, .title = "" }), heading("### Task 2"));
    try testing.expectEqualDeep(@as(?Heading, .{ .number = 3, .title = "" }), heading("### Task 3 \t"));
    try testing.expectEqualDeep(@as(?Heading, .{ .number = 4, .title = "Parse: the rest" }), heading("### Task 4 :  Parse: the rest  "));
    try testing.expectEqualDeep(@as(?Heading, .{ .number = 5, .title = "x" }), heading("### Task 5:x\r"));
    for ([_][]const u8{ "### Task 1 Title", "#### Task 1", " ### Task 1", "### Task x", "### Task", "### Task -1", "### Task 99999999999: too big", "### task 1: lower" }) |l| {
        errdefer std.debug.print("{s}\n", .{l});
        try testing.expectEqual(null, heading(l));
    }
}

test "M4b-1 R2: the preamble is ignored, bodies are trimmed and other lines are body text" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var problem: Problem = .{};
    const plan = try parse(arena.allocator(), "# Plan\n\nintro\n### Task 2: Second\n\n  do b\n#### Task 9\n\n### Task 1\nbody one\n### Task 1 Title\n", &problem);
    try testing.expectEqual(@as(usize, 2), plan.tasks.len);
    try testing.expectEqual(@as(u32, 2), plan.tasks[0].number);
    try testing.expectEqualStrings("Second", plan.tasks[0].title);
    try testing.expectEqualStrings("do b\n#### Task 9", plan.tasks[0].body);
    try testing.expectEqual(@as(u32, 1), plan.tasks[1].number);
    try testing.expectEqualStrings("", plan.tasks[1].title);
    try testing.expectEqualStrings("body one\n### Task 1 Title", plan.tasks[1].body);
}

test "M4b-1 R3: each refusal and its reason" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var problem: Problem = .{};
    try testing.expectError(error.NoTask, parse(a, "# nothing here\n### Task x\n", &problem));
    const big = try a.alloc(u8, max_file_bytes + 1);
    @memset(big, 'x');
    try testing.expectError(error.TooLarge, parse(a, big, &problem));
    try testing.expectError(error.Duplicate, parse(a, "### Task 3: a\n### Task 4: b\n### Task 3: c\n", &problem));
    try testing.expectEqual(@as(u32, 3), problem.number);
    try testing.expectEqualStrings("task 3 is in the plan twice", try reasonText(a, error.Duplicate, problem));
    const task = try a.alloc(u8, "### Task 7: big\n".len + max_task_bytes);
    @memcpy(task[0.."### Task 7: big\n".len], "### Task 7: big\n");
    @memset(task["### Task 7: big\n".len..], 'y');
    try testing.expectError(error.TaskTooLarge, parse(a, task, &problem));
    try testing.expectEqual(@as(u32, 7), problem.number);
    try testing.expectEqualStrings("task 7 is over 64 KiB", try reasonText(a, error.TaskTooLarge, problem));
    var many: std.ArrayList(u8) = .empty;
    for (0..max_tasks + 1) |i| try many.print(a, "### Task {d}: t\n", .{i + 1});
    try testing.expectError(error.TooManyTasks, parse(a, many.items, &problem));
    try testing.expectEqualStrings("the plan has more than 64 tasks", try reasonText(a, error.TooManyTasks, problem));
    try testing.expectEqualStrings("the plan file is over 1 MiB", try reasonText(a, error.TooLarge, problem));
    try testing.expectEqualStrings("the plan has no task: a task starts with a line `### Task N: Title`", try reasonText(a, error.NoTask, problem));
    // Exactly the limits are fine.
    many.clearRetainingCapacity();
    for (0..max_tasks) |i| try many.print(a, "### Task {d}: t\n", .{i + 1});
    try testing.expectEqual(@as(usize, max_tasks), (try parse(a, many.items, &problem)).tasks.len);
}

test "M4b-1 R4: the preview: number, title, line count, first non-blank line cut to 80 characters" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("task 1: Add a (3 lines): Write a.txt.", try preview(a, .{ .number = 1, .title = "Add a", .body = "\nWrite a.txt.\nThen stop." }));
    // `shared.sanitize.line` removes the escape byte.
    try testing.expectEqualStrings("task 2: (no title) (1 line): xy", try preview(a, .{ .number = 2, .title = "", .body = "x\x07y" }));
    try testing.expectEqualStrings("task 3: T (0 lines)", try preview(a, .{ .number = 3, .title = "T", .body = "" }));
    const long = try preview(a, .{ .number = 4, .title = "L", .body = repeat("é", 100) });
    try testing.expect(std.mem.endsWith(u8, long, repeat("é", 79) ++ "…"));
    const exact = try preview(a, .{ .number = 5, .title = "E", .body = repeat("a", 80) });
    try testing.expect(std.mem.endsWith(u8, exact, ": " ++ repeat("a", 80)));
}

test "M4b-2 R2: a file with no task heading is one task: its # line's title, else the stem, and the whole file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var problem: Problem = .{};
    const titled = try parseWhole(a, "\n# Add a greeting \r\n\nWrite greet.txt.\n## Notes\nnone\n", "stem", &problem);
    try testing.expectEqual(@as(usize, 1), titled.tasks.len);
    try testing.expectEqual(@as(u32, 1), titled.tasks[0].number);
    try testing.expectEqualStrings("Add a greeting", titled.tasks[0].title);
    try testing.expectEqualStrings("# Add a greeting \r\n\nWrite greet.txt.\n## Notes\nnone", titled.tasks[0].body);
    // The first line that starts with `# ` at column 0, wherever it is.
    try testing.expectEqualStrings("Later", (try parseWhole(a, "intro\n #x\n##y\n# Later\n# Second\n", "stem", &problem)).tasks[0].title);
    // None: the stem.
    const bare = try parseWhole(a, "Just do it.\n#no space\n", "my-plan", &problem);
    try testing.expectEqualStrings("my-plan", bare.tasks[0].title);
    try testing.expectEqualStrings("Just do it.\n#no space", bare.tasks[0].body);
    // `# ` with nothing after it is an empty title, not the stem.
    try testing.expectEqualStrings("", (try parseWhole(a, "# \nbody\n", "stem", &problem)).tasks[0].title);
}

test "M4b-2 R2: parseWhole refuses an empty or blank file and a task over 64 KiB; with headings it is parse" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var problem: Problem = .{};
    try testing.expectError(error.NoTask, parseWhole(a, "", "stem", &problem));
    try testing.expectError(error.NoTask, parseWhole(a, " \n\t\r\n\n", "stem", &problem));
    const big = try a.alloc(u8, 65 * 1024);
    @memset(big, 'z');
    try testing.expectError(error.TaskTooLarge, parseWhole(a, big, "stem", &problem));
    try testing.expectEqual(@as(u32, 1), problem.number);
    // The title counts too: a body of exactly 64 KiB with the stem as title is over.
    try testing.expectError(error.TaskTooLarge, parseWhole(a, big[0..max_task_bytes], "s", &problem));
    try testing.expectEqual(@as(usize, 1), (try parseWhole(a, big[0 .. max_task_bytes - 1], "s", &problem)).tasks.len);
    const headed = try parseWhole(a, "# Plan\n### Task 2: B\nb\n### Task 1: A\na\n", "stem", &problem);
    try testing.expectEqual(@as(usize, 2), headed.tasks.len);
    try testing.expectEqualStrings("B", headed.tasks[0].title);
    try testing.expectError(error.Duplicate, parseWhole(a, "### Task 2: A\n### Task 2: B\n", "stem", &problem));
    const huge = try a.alloc(u8, max_file_bytes + 1);
    @memset(huge, 'x');
    try testing.expectError(error.TooLarge, parseWhole(a, huge, "stem", &problem));
}
