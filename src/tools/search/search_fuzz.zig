// Ported from vercel-labs/fx src/core/regex/regex_fuzz.zig (Apache-2.0).
//! Fuzz targets `regex_compile_match` and `gitignore_parse` (tests/fuzz/targets.json). They
//! live beside the parsers so `wildmatch.zig` and `ignore.zig` import only `std` (and each
//! other); `regex.zig` lives in `shared`. The grep pattern comes from the model and
//! `.gitignore` text from the repo, so both parsers take outside bytes.
const std = @import("std");
const regex = @import("../../shared/shared.zig").regex;
const ignore = @import("ignore.zig");
const testing = std.testing;
const fuzz_seed = @import("fuzz_seed");

/// One seed: the two slices the target reads, each length-prefixed.
fn pair(comptime a: []const u8, comptime b: []const u8) []const u8 {
    return comptime fuzz_seed.slice(a) ++ fuzz_seed.slice(b);
}

/// Larger than `regex.max_pattern_bytes` so fuzzing reaches `error.PatternTooLong`.
const regex_pattern_buffer_bytes: usize = 1536;

test "fuzz: regex_compile_match" {
    const seeds = [_][]const u8{
        pair("a|b", "xxb"),
        pair("^(?:[a-z]+|\\d+)$", "ready"),
        pair("caf\xc3\xa9?", "caf\xc3\xa9 \xff"),
        pair("(a*)*b", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaac"),
        pair("a{2}", "aa"),
    };
    try testing.fuzz({}, fuzzRegex, .{ .corpus = &(seeds ++ @import("fuzz_corpus").regex_compile_match.*) });
}

fn fuzzRegex(_: void, smith: *testing.Smith) !void {
    const alloc = testing.allocator;
    var pattern_buffer: [regex_pattern_buffer_bytes]u8 = undefined;
    var text_buffer: [512]u8 = undefined;
    const pattern = pattern_buffer[0..smith.slice(&pattern_buffer)];
    const text = text_buffer[0..smith.slice(&text_buffer)];

    const diag = regex.diagnose(pattern);
    var compiled = regex.compile(alloc, pattern) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.InvalidPattern => {
            // `diagnose` ignores size limits, so an over-large valid program has no problem.
            if (diag) |problem| {
                try testing.expect(problem.offset <= pattern.len);
                try testing.expect(problem.offset + problem.len <= pattern.len);
            }
            return;
        },
        error.PatternTooLong => {
            try testing.expect(pattern.len > regex.max_pattern_bytes);
            return;
        },
    };
    defer compiled.deinit(alloc);
    try testing.expect(diag == null);

    const first = compiled.matches(text);
    try testing.expectEqual(first, compiled.matches(text));
    // Bounded matching agrees when the budget suffices and never overspends a small one.
    var big: u64 = std.math.maxInt(u64);
    try testing.expectEqual(@as(?bool, first), compiled.matchesBounded(text, &big, null));
    var small: u64 = 64;
    if (compiled.matchesBounded(text, &small, null)) |m| try testing.expectEqual(first, m) else try testing.expectEqual(@as(u64, 0), small);

    if (pattern.len == 0) {
        try testing.expect(first);
    } else if (isLiteralOnly(pattern)) {
        try testing.expectEqual(std.mem.indexOf(u8, text, pattern) != null, first);
    }
}

fn isLiteralOnly(pattern: []const u8) bool {
    for (pattern) |c| switch (c) {
        '.', '^', '$', '(', ')', '[', ']', '\\', '*', '+', '?', '|', '{', '}' => return false,
        else => {},
    };
    return true;
}

test "fuzz: gitignore_parse" {
    const seeds = [_][]const u8{
        pair("*.log\n!keep.log\nbuild/\n/a/**/b\n\\#x \\ \n", "sub/a/x/y/b"),
        pair("\xef\xbb\xbf**/**/**/c\r\n[a-\n[[:alpha:]]x\n", "sub/q/r/"),
        pair("*a*a*a*a*a*a*a*a*a*a*c\n", "sub/aaaaaaaaaaaaaaaaaaaaaaaaab"),
    };
    try testing.fuzz({}, fuzzIgnore, .{ .corpus = &(seeds ++ @import("fuzz_corpus").gitignore_parse.*) });
}

fn fuzzIgnore(_: void, smith: *testing.Smith) !void {
    var contents_buffer: [4096]u8 = undefined;
    var path_buffer: [256]u8 = undefined;
    const contents = contents_buffer[0..smith.slice(&contents_buffer)];
    var path: []const u8 = path_buffer[0..smith.slice(&path_buffer)];
    // A trailing slash marks a directory, as the walker reports it.
    const is_dir = path.len > 0 and path[path.len - 1] == '/';
    path = std.mem.trim(u8, path, "/");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try ignore.PatternList.parse(arena, "", contents);
    const nested = try ignore.PatternList.parse(arena, "sub/", contents);
    for (root.patterns) |p| try testing.expect(p.literal_len <= p.text.len and p.text.len > 0);
    const lists = [_]*const ignore.PatternList{ &root, &nested };
    try ignore.expectShortcutsAgree(&lists, path, is_dir);
    for ([_]bool{ false, true }) |fold| {
        const excluded = ignore.isPathExcluded(&lists, path, is_dir, fold);
        try testing.expectEqual(excluded, ignore.isPathExcluded(&lists, path, is_dir, fold));
        // An excluded path is excluded by itself or through an excluded ancestor.
        const decision = ignore.decide(&lists, path, is_dir, fold);
        if (decision == .excluded) try testing.expect(excluded);
        // The metered form decides the same and always charges for the lists it tried.
        var work: u64 = 0;
        try testing.expectEqual(@as(?ignore.Decision, decision), ignore.decideCounted(&lists, path, is_dir, fold, &work, std.math.maxInt(u64)));
        try testing.expect(work >= lists.len);
        // Under a smaller limit it either agrees or gives up, having passed the limit.
        const limit = work / 2;
        var part: u64 = 0;
        if (ignore.decideCounted(&lists, path, is_dir, fold, &part, limit)) |d| {
            try testing.expectEqual(decision, d);
            try testing.expect(part <= limit);
        } else try testing.expect(part > limit);
    }
}
