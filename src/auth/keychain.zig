//! The auth-file key in the macOS login Keychain (service `cx`, account
//! `auth-key`), stored as 64 lowercase hex chars. The key is read with
//! `security find-generic-password -w` and written through the stdin of
//! `security -i`, so it never appears in any process's argv. Every buffer that
//! held the key is wiped before it is freed.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const secret = shared.secret;

const security = "/usr/bin/security";
/// `security` exit status for errSecItemNotFound.
const exit_not_found: u8 = 44;
const timeout_ms = 10_000;

/// Reads the key. Returns null only when the Keychain has no such item. Any
/// other failure is an error, so a caller never mistakes a locked or denied
/// Keychain for a missing key and replaces a key that still encrypts a file.
pub fn loadKey(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) !?[32]u8 {
    var wiping: secret.Wiping = .init(gpa);
    const found = try shared.process.run(wiping.allocator(), io, .{
        .argv = &.{ security, "find-generic-password", "-s", "cx", "-a", "auth-key", "-w" },
        .env = env,
        .timeout_ms = timeout_ms,
        .max_output_bytes = 256,
    });
    defer secret.zeroAndFree(gpa, found.output);
    if (found.timed_out or found.cancelled or found.signaled) return error.KeychainUnavailable;
    const code = found.exit_code orelse return error.KeychainUnavailable;
    if (code == exit_not_found) return null;
    if (code != 0) return error.KeychainUnavailable;
    if (found.truncated) return error.KeychainKeyCorrupt;
    return try decodeKey(found.output);
}

/// Reads the key, or generates and stores one if the Keychain has none.
pub fn loadOrCreateKey(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) ![32]u8 {
    if (try loadKey(gpa, io, env)) |k| return k;
    var key: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &key);
    // `randomSecure`, not `random`: the latter falls back to a weak seed when
    // the OS has no entropy. This fails with `error.EntropyUnavailable` instead.
    try io.randomSecure(&key);
    var hex = std.fmt.bytesToHex(key, .lower);
    defer std.crypto.secureZero(u8, &hex);
    // No `-U`: if another cx stored a key since the read above, the add fails
    // instead of replacing a key that may already encrypt a file.
    const cmd = try secret.allocPrint(gpa, "add-generic-password -s cx -a auth-key -w {s}\n", .{&hex});
    defer secret.zeroAndFree(gpa, cmd);
    var wiping: secret.Wiping = .init(gpa);
    const added = try shared.process.run(wiping.allocator(), io, .{
        .argv = &.{ security, "-i" },
        .env = env,
        .timeout_ms = timeout_ms,
        .max_output_bytes = 4096,
        .stdin_bytes = cmd,
    });
    secret.zeroAndFree(gpa, added.output);
    // Read back whether the add succeeded or lost a race: the stored key is
    // the one every later read gets.
    return (try loadKey(gpa, io, env)) orelse error.KeychainUnavailable;
}

/// Parses `security -w` output: exactly 64 hex chars, then optional whitespace.
pub fn decodeKey(text: []const u8) ![32]u8 {
    const hex = std.mem.trim(u8, text, " \r\n");
    if (hex.len != 64) return error.KeychainKeyCorrupt;
    var key: [32]u8 = undefined;
    _ = std.fmt.hexToBytes(&key, hex) catch {
        std.crypto.secureZero(u8, &key);
        return error.KeychainKeyCorrupt;
    };
    return key;
}

test "decodeKey accepts exactly 32 hex-encoded bytes" {
    const hex = "00112233445566778899aabbccddeeff00112233445566778899AABBCCDDEEFF";
    const key = try decodeKey(hex ++ "\n");
    try std.testing.expectEqual(@as(u8, 0x00), key[0]);
    try std.testing.expectEqual(@as(u8, 0xff), key[31]);
    try std.testing.expectError(error.KeychainKeyCorrupt, decodeKey(hex[0..62]));
    try std.testing.expectError(error.KeychainKeyCorrupt, decodeKey(hex ++ "00"));
    try std.testing.expectError(error.KeychainKeyCorrupt, decodeKey(""));
    try std.testing.expectError(error.KeychainKeyCorrupt, decodeKey("zz" ++ hex[2..]));
    try std.testing.expectError(error.KeychainKeyCorrupt, decodeKey("password: " ++ hex));
}
