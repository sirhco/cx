// Ported from vercel-labs/fx src/core/auth/secret.zig (Apache-2.0).
const std = @import("std");

/// Overwrite an owned secret before returning its allocation to the allocator.
pub noinline fn zeroAndFree(alloc: std.mem.Allocator, value: []u8) void {
    if (value.len == 0) return;
    std.crypto.secureZero(u8, @volatileCast(value));
    alloc.free(value);
}

/// `Allocator.print` for text that holds a secret, such as a bearer header.
/// The text grows as it is written, and each block the growth gives back
/// holds part of the secret, so it is built through `Wiping`. The caller
/// frees the result with `zeroAndFree`.
pub fn allocPrint(alloc: std.mem.Allocator, comptime fmt: []const u8, args: anytype) std.mem.Allocator.Error![]u8 {
    var wiping: Wiping = .init(alloc);
    return wiping.allocator().print(fmt, args);
}

/// `reader.allocRemaining` for a body that may quote a secret, such as a
/// provider's error body that echoes the key it refused. The body grows as it
/// is read, so it is read through `Wiping`: each block the growth gives back,
/// and the partial body on any error, is wiped first. The caller frees the
/// result with `zeroAndFree`.
pub fn allocRemaining(alloc: std.mem.Allocator, reader: *std.Io.Reader, limit: std.Io.Limit) std.Io.Reader.LimitedAllocError![]u8 {
    var wiping: Wiping = .init(alloc);
    return reader.allocRemaining(wiping.allocator(), limit);
}

/// An allocator for memory that may hold a secret: a std.json parse of a
/// token reply or an auth file, the writer of a request body or a saved
/// session, or a buffer that reads one. Every block it gives back to `child`
/// is wiped first. `free` overwrites the whole block, and `resize` and
/// `remap` succeed only for growth in place, so a block that has to move or
/// shrink is copied by its caller and the old block wiped and freed, never
/// handed to a realloc that frees it as it is. Blocks come straight from
/// `child`, so a caller may free a result through `child` with
/// `zeroAndFree` (`tests/tla/secret/SecretWipe.tla` NoSecretReleased).
pub const Wiping = struct {
    child: std.mem.Allocator,

    pub fn init(child: std.mem.Allocator) Wiping {
        return .{ .child = child };
    }

    pub fn allocator(self: *Wiping) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *Wiping = @ptrCast(@alignCast(ctx));
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *Wiping = @ptrCast(@alignCast(ctx));
        // A shrink would give its tail back unwiped.
        if (new_len < memory.len) return false;
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        return if (resize(ctx, memory, alignment, new_len, ret_addr)) memory.ptr else null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *Wiping = @ptrCast(@alignCast(ctx));
        std.crypto.secureZero(u8, @volatileCast(memory));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

test "zeroAndFree overwrites bytes before release" {
    var value = [_]u8{ 1, 2, 3 };
    std.crypto.secureZero(u8, @volatileCast(value[0..]));
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0 }, &value);
}

/// Replaces each non-empty secret in `text` with "[REDACTED]". Caller owns the result.
pub fn redact(gpa: std.mem.Allocator, text: []const u8, secrets: []const []const u8) std.mem.Allocator.Error![]u8 {
    return redactUntil(gpa, text, secrets, text.len);
}

/// `redact` for the part of `text` before `end`. Every byte any secret occurrence
/// covers is hidden, so overlapping secrets (or one a prefix of another) leak nothing;
/// a run of covered bytes becomes one "[REDACTED]". An occurrence that starts before
/// `end` is hidden whole and the output stops after it, so a caller that reads past its
/// limit by the longest secret's length can cut at the limit without leaving a prefix.
/// Caller owns the result.
pub fn redactUntil(gpa: std.mem.Allocator, text: []const u8, secrets: []const []const u8, end: usize) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var covered_to: usize = 0;
    var in_run = false;
    var i: usize = 0;
    while (i < text.len and (i < end or i < covered_to)) : (i += 1) {
        if (i < end) for (secrets) |s| {
            if (s.len > 0 and i + s.len > covered_to and std.mem.startsWith(u8, text[i..], s)) covered_to = i + s.len;
        };
        if (i < covered_to) {
            if (!in_run) try out.appendSlice(gpa, "[REDACTED]");
            in_run = true;
        } else {
            in_run = false;
            try out.append(gpa, text[i]);
        }
    }
    return out.toOwnedSlice(gpa);
}

test "redact replaces every secret occurrence" {
    const got = try redact(std.testing.allocator, "key=abc123 again abc123", &.{ "abc123", "" });
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("key=[REDACTED] again [REDACTED]", got);
}

test "redact replaces the longest secret when one is a prefix of another" {
    const gpa = std.testing.allocator;
    for ([_][]const []const u8{ &.{ "abc", "abcdef" }, &.{ "abcdef", "abc" } }) |secrets| {
        const got = try redact(gpa, "tok=abcdef", secrets);
        defer gpa.free(got);
        try std.testing.expectEqualStrings("tok=[REDACTED]", got);
    }
}

test "redact hides every byte of overlapping secrets" {
    const gpa = std.testing.allocator;
    const got = try redact(gpa, "x abcdefxyz y", &.{ "abcdef", "defxyz" });
    defer gpa.free(got);
    try std.testing.expectEqualStrings("x [REDACTED] y", got);
}

test "redactUntil keeps text before the end, finishing a secret that crosses it" {
    const gpa = std.testing.allocator;
    const got = try redactUntil(gpa, "aaSECRETbbSECRET", &.{"SECRET"}, 4);
    defer gpa.free(got);
    try std.testing.expectEqualStrings("aa[REDACTED]", got);
    const plain = try redactUntil(gpa, "abcdef", &.{"zz"}, 3);
    defer gpa.free(plain);
    try std.testing.expectEqualStrings("abc", plain);
}
