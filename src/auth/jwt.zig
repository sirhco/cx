// Ported from vercel-labs/fx src/core/auth/jwt_claims.zig and src/core/auth/chatgpt_oauth.zig (Apache-2.0).
//! Reads claims of a JSON Web Token without checking its signature. cx reads them only
//! from a token it already holds, to learn its expiry and account; the issuer checks the
//! signature when cx sends the token.
const std = @import("std");

pub const Error = error{ InvalidJwt, OutOfMemory };
pub const max_account_bytes = 256;

pub const Claims = struct {
    /// `exp` in milliseconds, or null when absent or out of range.
    expires_ms: ?i64,
    /// ChatGPT's `chatgpt_account_id`, checked to be safe in an HTTP header, or null.
    account_id: ?[]const u8,
};

/// The claims of `token`, which must have exactly three dot-separated parts. Strings live
/// in `arena`; pass one over a `secret.Wiping` allocator, because claims are a credential's.
pub fn parse(arena: std.mem.Allocator, token: []const u8) Error!Claims {
    var parts = std.mem.splitScalar(u8, token, '.');
    _ = parts.next() orelse return error.InvalidJwt;
    const payload = parts.next() orelse return error.InvalidJwt;
    _ = parts.next() orelse return error.InvalidJwt;
    if (parts.next() != null) return error.InvalidJwt;

    const decoder = std.base64.url_safe_no_pad.Decoder;
    const decoded = try arena.alloc(u8, decoder.calcSizeForSlice(payload) catch return error.InvalidJwt);
    decoder.decode(decoded, payload) catch return error.InvalidJwt;
    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, decoded, .{ .allocate = .alloc_always }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidJwt,
    };
    if (v != .object) return error.InvalidJwt;
    return .{ .expires_ms = expiry(v.object), .account_id = account(v.object) };
}

fn expiry(claims: std.json.ObjectMap) ?i64 {
    const exp = claims.get("exp") orelse return null;
    if (exp != .integer or exp.integer <= 0) return null;
    return std.math.mul(i64, exp.integer, 1000) catch null;
}

fn account(claims: std.json.ObjectMap) ?[]const u8 {
    const auth = claims.get("https://api.openai.com/auth") orelse return null;
    if (auth != .object) return null;
    const id = auth.object.get("chatgpt_account_id") orelse return null;
    if (id != .string or id.string.len == 0 or id.string.len > max_account_bytes) return null;
    for (id.string) |c| if (c < 0x21 or c > 0x7e) return null;
    return id.string;
}

/// An unsigned token with `claims` as its payload, for tests of this module's callers.
pub fn testToken(buf: []u8, claims: []const u8) []const u8 {
    const header = "eyJhbGciOiJub25lIn0.";
    @memcpy(buf[0..header.len], header);
    const payload = std.base64.url_safe_no_pad.Encoder.encode(buf[header.len..], claims);
    const end = header.len + payload.len;
    @memcpy(buf[end..][0..4], ".sig");
    return buf[0 .. end + 4];
}

test "parse reads the expiry and the account, and refuses anything but a JWT" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var buf: [512]u8 = undefined;
    const c = try parse(a, testToken(&buf, "{\"exp\":1700000000,\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct_test\"}}"));
    try std.testing.expectEqual(@as(?i64, 1700000000000), c.expires_ms);
    try std.testing.expectEqualStrings("acct_test", c.account_id.?);
    const bare = try parse(a, testToken(&buf, "{\"exp\":9223372036854775807}"));
    try std.testing.expectEqual(@as(?i64, null), bare.expires_ms);
    try std.testing.expectEqual(@as(?[]const u8, null), bare.account_id);
    for ([_][]const u8{ "", "one", "two.parts", "four.parts.in.all", "h.%%%.s", testToken(&buf, "[1]") }) |t|
        try std.testing.expectError(error.InvalidJwt, parse(a, t));
}

test "an account id that is unsafe in an HTTP header is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var buf: [1024]u8 = undefined;
    for ([_][]const u8{ "acct\\r\\nx: 1", "", "a b", "\\u00e9", &@as([257]u8, @splat('a')) }) |id| {
        var claims: [640]u8 = undefined;
        const text = try std.fmt.bufPrint(&claims, "{{\"https://api.openai.com/auth\":{{\"chatgpt_account_id\":\"{s}\"}}}}", .{id});
        try std.testing.expectEqual(@as(?[]const u8, null), (try parse(arena.allocator(), testToken(&buf, text))).account_id);
    }
}

test "fuzz: jwt_claims" {
    const Probe = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [512]u8 = undefined;
            const n = smith.slice(&buf);
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            _ = parse(a, buf[0..n]) catch {};
            // The same bytes as a payload, so the JSON behind the base64 is reached too.
            var token: [1024]u8 = undefined;
            const c = parse(a, testToken(&token, buf[0..n])) catch return;
            if (c.account_id) |id| for (id) |b| try std.testing.expect(b > 0x20 and b < 0x7f);
        }
    };
    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{ "{\"exp\":1}", "a.e30.b" }) ++ @import("fuzz_corpus").jwt_claims.*) });
}
