const std = @import("std");

pub const Error = error{ OutOfMemory, UnterminatedComment, UnterminatedString };

pub fn toJson(gpa: std.mem.Allocator, src: []const u8) Error![]u8 {
    const out = try gpa.dupe(u8, src);
    errdefer gpa.free(out);
    var i: usize = 0;
    // Indexes of the last two significant (non-blank, non-comment) bytes.
    var last_sig: ?usize = null;
    var prev_sig: ?usize = null;
    while (i < out.len) {
        const c = out[i];
        if (c == '"') {
            i += 1;
            while (i < out.len and out[i] != '"') : (i += 1) {
                if (out[i] == '\\') i += 1;
            }
            if (i >= out.len) return error.UnterminatedString;
            prev_sig = last_sig;
            last_sig = i;
            i += 1;
        } else if (c == '/' and i + 1 < out.len and out[i + 1] == '/') {
            while (i < out.len and out[i] != '\n') : (i += 1) out[i] = ' ';
        } else if (c == '/' and i + 1 < out.len and out[i + 1] == '*') {
            const end = std.mem.indexOfPos(u8, out, i + 2, "*/") orelse return error.UnterminatedComment;
            for (out[i .. end + 2]) |*b| if (b.* != '\n') {
                b.* = ' ';
            };
            i = end + 2;
        } else if (c == '}' or c == ']') {
            // Only a comma that follows a value is trailing; `[1,,]` and `[,]`
            // stay invalid so the stripped output is idempotent.
            if (last_sig) |p| if (out[p] == ',' and prev_sig != null and
                std.mem.indexOfScalar(u8, ",[{:", out[prev_sig.?]) == null)
            {
                out[p] = ' ';
            };
            prev_sig = last_sig;
            last_sig = i;
            i += 1;
        } else {
            if (!std.ascii.isWhitespace(c)) {
                prev_sig = last_sig;
                last_sig = i;
            }
            i += 1;
        }
    }
    return out;
}

test "strips line and block comments and trailing commas, keeping positions" {
    const gpa = std.testing.allocator;
    const src = "{\n  // c\n  \"a\": 1, /* x */\n  \"b\": [1,2,],\n}";
    const out = try toJson(gpa, src);
    defer gpa.free(out);
    try std.testing.expectEqual(src.len, out.len);
    try std.testing.expectEqual(std.mem.count(u8, src, "\n"), std.mem.count(u8, out, "\n"));
    const v = try std.json.parseFromSlice(std.json.Value, gpa, out, .{});
    defer v.deinit();
    try std.testing.expectEqual(@as(i64, 1), v.value.object.get("a").?.integer);
}

test "comment markers inside strings are kept" {
    const gpa = std.testing.allocator;
    const out = try toJson(gpa, "{\"u\":\"http://x/*y*/\"}");
    defer gpa.free(out);
    try std.testing.expectEqualStrings("{\"u\":\"http://x/*y*/\"}", out);
}

test "unterminated block comment is an error" {
    try std.testing.expectError(error.UnterminatedComment, toJson(std.testing.allocator, "{ /* "));
}

test "only a comma after a value is stripped, so the output is idempotent" {
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "[1,,]", "[,]", "{,}", "{\"a\":,}" }) |src| {
        const out = try toJson(gpa, src);
        defer gpa.free(out);
        try std.testing.expectEqualStrings(src, out);
    }
    const out = try toJson(gpa, "{\"a\":[\"x\",{},[],] , }");
    defer gpa.free(out);
    try std.testing.expectEqualStrings("{\"a\":[\"x\",{},[] ]   }", out);
}

test "fuzz: jsonc_config" {
    const Probe = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [512]u8 = undefined;
            const n = smith.slice(&buf);
            const gpa = std.testing.allocator;
            const once = toJson(gpa, buf[0..n]) catch return;
            defer gpa.free(once);
            try std.testing.expectEqual(n, once.len);
            const twice = try toJson(gpa, once);
            defer gpa.free(twice);
            try std.testing.expectEqualStrings(once, twice); // idempotent
        }
    };
    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{ "{}", "{\"a\":1,}", "// x\n{}" }) ++ @import("fuzz_corpus").jsonc_config.*) });
}
