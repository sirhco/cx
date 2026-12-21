//! Credential store: `<home>/auth.json`, a JSON object `{ "<provider>":
//! Credential }`. On macOS (unless `CX_NO_KEYCHAIN=1`) the file holds
//! `cx1:` + base64(nonce(24) ‖ ciphertext ‖ tag(16)), XChaCha20-Poly1305 under
//! a 32-byte key kept in the login Keychain (see keychain.zig).
//!
//! Every write goes to a fresh temp file created 0600, then renamed over
//! `auth.json`; the home dir is created 0700. Writers hold `auth.lock` from the
//! read to the rename; readers need no lock. A file that cannot be read,
//! decrypted, or parsed is an error and is never overwritten. Plaintext only
//! lives in memory from a wiping allocator.
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("../shared/shared.zig");
const keychain = @import("keychain.zig");
const secret = shared.secret;

pub const OAuth = struct { refresh_token: []const u8, access_token: []const u8 = "", expires_ms: i64 = 0 };
pub const Credential = union(enum) { api_key: []const u8, oauth: OAuth };
pub const Entry = struct { provider: []const u8, kind: []const u8 };
pub const Map = std.json.ArrayHashMap(Credential);
const XC = std.crypto.aead.chacha_poly.XChaCha20Poly1305;
const b64 = std.base64.standard;

/// Cap on `auth.json` size, enforced on read and write.
pub const max_file_bytes: usize = 1 << 20;
const file_name = "auth.json";
const lock_name = "auth.lock";
const magic = "cx1:";
const aad = "cx-auth-v1";
const nonce_len = XC.nonce_length;
const tag_len = XC.tag_length;

const Permissions = std.Io.File.Permissions;
const file_perm: Permissions = if (@hasDecl(Permissions, "fromMode")) .fromMode(0o600) else .default_file;
const dir_perm: Permissions = if (@hasDecl(Permissions, "fromMode")) .fromMode(0o700) else .default_dir;

/// Tests only: how many times a store was read (`readMap`), to show what reads it and what not.
pub var test_reads: std.atomic.Value(usize) = .init(0);

pub const Store = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    home: []const u8,
    /// When set, encrypt with this key on every platform and never touch the
    /// Keychain. For tests.
    key_override: ?[32]u8 = null,

    pub fn init(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, home: []const u8) Store {
        return .{ .gpa = gpa, .io = io, .env = env, .home = home };
    }

    fn encrypts(self: *const Store) bool {
        if (self.key_override != null) return true;
        return builtin.os.tag == .macos and self.env.get("CX_NO_KEYCHAIN") == null;
    }

    /// The key for an existing `cx1:` file. Never creates one: a new key could
    /// not open the file.
    fn readKey(self: *const Store, gpa: std.mem.Allocator) ![32]u8 {
        if (self.key_override) |k| return k;
        if (!self.encrypts()) return error.AuthFileEncrypted;
        return (try keychain.loadKey(gpa, self.io, self.env)) orelse error.KeychainKeyMissing;
    }

    fn writeKey(self: *const Store, gpa: std.mem.Allocator) ![32]u8 {
        if (self.key_override) |k| return k;
        return keychain.loadOrCreateKey(gpa, self.io, self.env);
    }

    /// Every entry, in `arena`, which should wipe. One read of the file (and on macOS, of the
    /// Keychain key for an encrypted one).
    pub fn readAll(self: *Store, arena: std.mem.Allocator) !Map {
        return self.readMap(arena);
    }

    fn readMap(self: *Store, arena: std.mem.Allocator) !Map {
        if (builtin.is_test) _ = test_reads.fetchAdd(1, .monotonic);
        const path = try std.fs.path.join(arena, &.{ self.home, file_name });
        const raw = std.Io.Dir.cwd().readFileAlloc(self.io, path, arena, .limited(max_file_bytes)) catch |e| switch (e) {
            error.FileNotFound => return .{},
            error.StreamTooLong => return error.AuthFileTooLarge,
            else => return e,
        };
        if (!std.mem.startsWith(u8, raw, magic)) return parse(arena, raw, null);
        var key = try self.readKey(arena);
        defer std.crypto.secureZero(u8, &key);
        return parse(arena, raw, key);
    }

    fn writeMap(self: *Store, map: Map) !void {
        var wiping: secret.Wiping = .init(self.gpa);
        var arena = std.heap.ArenaAllocator.init(wiping.allocator());
        defer arena.deinit();
        const a = arena.allocator();
        const json = try std.json.Stringify.valueAlloc(a, map, .{});
        const data = if (self.encrypts()) blk: {
            var key = try self.writeKey(a);
            defer std.crypto.secureZero(u8, &key);
            var nonce: [nonce_len]u8 = undefined;
            // Never the `io.random` fallback seed: fail with EntropyUnavailable.
            try self.io.randomSecure(&nonce);
            break :blk try seal(a, key, nonce, json);
        } else json;
        // `readFileAlloc` rejects a file whose size reaches its limit, so a
        // file of exactly `max_file_bytes` could never be read back.
        if (data.len >= max_file_bytes) return error.AuthFileTooLarge;

        const cwd = std.Io.Dir.cwd();
        _ = try cwd.createDirPathStatus(self.io, self.home, dir_perm);
        var rnd: [8]u8 = undefined;
        self.io.random(&rnd);
        const tmp_name = try std.fmt.allocPrint(a, file_name ++ ".{s}.tmp", .{&std.fmt.bytesToHex(rnd, .lower)});
        const tmp = try std.fs.path.join(a, &.{ self.home, tmp_name });
        const final = try std.fs.path.join(a, &.{ self.home, file_name });
        {
            // Exclusive: a stale or planted temp file with a looser mode is never reused.
            var f = try cwd.createFile(self.io, tmp, .{ .exclusive = true, .permissions = file_perm });
            defer f.close(self.io);
            errdefer cwd.deleteFile(self.io, tmp) catch {};
            try f.writeStreamingAll(self.io, data);
            try f.sync(self.io);
        }
        cwd.rename(tmp, cwd, final, self.io) catch |e| {
            cwd.deleteFile(self.io, tmp) catch {};
            return e;
        };
    }

    /// The credential for `provider`, copied into `arena`, or null.
    pub fn get(self: *Store, arena: std.mem.Allocator, provider: []const u8) !?Credential {
        var wiping: secret.Wiping = .init(self.gpa);
        var scratch = std.heap.ArenaAllocator.init(wiping.allocator());
        defer scratch.deinit();
        const m = try self.readMap(scratch.allocator());
        const c = m.map.get(provider) orelse return null;
        return switch (c) {
            .api_key => |k| .{ .api_key = try arena.dupe(u8, k) },
            .oauth => |o| .{ .oauth = .{
                .refresh_token = try arena.dupe(u8, o.refresh_token),
                .access_token = try arena.dupe(u8, o.access_token),
                .expires_ms = o.expires_ms,
            } },
        };
    }

    /// Held while `auth.json` is read, changed and written back, so cx processes never
    /// lose each other's updates. A second `lock`, even in this process, waits for the
    /// first `release`: call only the `…Locked` methods while holding one.
    pub const Lock = struct {
        io: std.Io,
        file: std.Io.File,
        pub fn release(self: Lock) void {
            self.file.close(self.io);
        }
    };

    pub fn lock(self: *Store) !Lock {
        const cwd = std.Io.Dir.cwd();
        _ = try cwd.createDirPathStatus(self.io, self.home, dir_perm);
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}/" ++ lock_name, .{self.home}) catch return error.NameTooLong;
        // C1 R17: a pipe or a device in its place must not block; the wait for the lock can
        // still be cancelled.
        const file = try shared.regular_file.openLock(self.io, path, file_perm);
        errdefer file.close(self.io);
        try file.lock(self.io, .exclusive);
        return .{ .io = self.io, .file = file };
    }

    /// Fails where a later `put` would, so that nobody signs in for a credential that cannot
    /// be stored. Holds the lock only meanwhile, and creates no state directory.
    pub fn check(self: *Store) !void {
        const cwd = std.Io.Dir.cwd();
        if (cwd.access(self.io, self.home, .{})) |_| {
            const held = try self.lock();
            defer held.release();
            // An old lock file can be opened in a directory that takes no new files.
            try cwd.access(self.io, self.home, .{ .write = true });
            var wiping: secret.Wiping = .init(self.gpa);
            var arena = std.heap.ArenaAllocator.init(wiping.allocator());
            defer arena.deinit();
            _ = try self.readMap(arena.allocator());
            return;
        } else |e| if (e != error.FileNotFound) return e;

        // Try the same in a directory of its own, next to where the missing one would go.
        var parent: []const u8 = std.fs.path.dirname(self.home) orelse ".";
        while (true) {
            cwd.access(self.io, parent, .{}) catch |e| {
                if (e != error.FileNotFound or std.mem.eql(u8, parent, ".")) return e;
                parent = std.fs.path.dirname(parent) orelse ".";
                continue;
            };
            break;
        }
        var rnd: [8]u8 = undefined;
        self.io.random(&rnd);
        const name: []const u8 = &(".cx-check-".* ++ std.fmt.bytesToHex(rnd, .lower));
        var trial = self.*;
        trial.home = try std.fs.path.join(self.gpa, &.{ parent, name });
        defer self.gpa.free(trial.home);
        defer cwd.deleteTree(self.io, trial.home) catch {};
        const held = try trial.lock();
        held.release();
    }

    pub fn put(self: *Store, provider: []const u8, cred: Credential) !void {
        const held = try self.lock();
        defer held.release();
        return self.putLocked(provider, cred);
    }

    /// `put` for a caller that holds `lock`.
    pub fn putLocked(self: *Store, provider: []const u8, cred: Credential) !void {
        var wiping: secret.Wiping = .init(self.gpa);
        var arena = std.heap.ArenaAllocator.init(wiping.allocator());
        defer arena.deinit();
        var m = try self.readMap(arena.allocator());
        try m.map.put(arena.allocator(), provider, cred);
        try self.writeMap(m);
    }

    /// Returns whether `provider` had a credential.
    pub fn remove(self: *Store, provider: []const u8) !bool {
        const held = try self.lock();
        defer held.release();
        var wiping: secret.Wiping = .init(self.gpa);
        var arena = std.heap.ArenaAllocator.init(wiping.allocator());
        defer arena.deinit();
        var m = try self.readMap(arena.allocator());
        const had = m.map.orderedRemove(provider);
        if (had) try self.writeMap(m);
        return had;
    }

    /// Provider names and credential kinds, copied into `arena`. No secrets.
    pub fn list(self: *Store, arena: std.mem.Allocator) ![]const Entry {
        var wiping: secret.Wiping = .init(self.gpa);
        var scratch = std.heap.ArenaAllocator.init(wiping.allocator());
        defer scratch.deinit();
        const m = try self.readMap(scratch.allocator());
        const out = try arena.alloc(Entry, m.map.count());
        for (m.map.keys(), m.map.values(), out) |k, v, *e| e.* = .{ .provider = try arena.dupe(u8, k), .kind = @tagName(v) };
        return out;
    }
};

/// Decodes `auth.json` bytes into `arena`. A `cx1:` envelope needs `key` and
/// must authenticate before its JSON is parsed.
pub fn parse(arena: std.mem.Allocator, bytes: []const u8, key: ?[32]u8) !Map {
    const json = if (std.mem.startsWith(u8, bytes, magic))
        try open(arena, key orelse return error.AuthFileEncrypted, bytes)
    else
        bytes;
    return std.json.parseFromSliceLeaky(Map, arena, json, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.AuthFileCorrupt,
    };
}

/// `cx1:` + base64(nonce ‖ ciphertext ‖ tag). Caller owns the result.
pub fn seal(gpa: std.mem.Allocator, key: [32]u8, nonce: [nonce_len]u8, plain: []const u8) ![]u8 {
    const raw = try gpa.alloc(u8, nonce_len + plain.len + tag_len);
    defer gpa.free(raw);
    @memcpy(raw[0..nonce_len], &nonce);
    var tag: [tag_len]u8 = undefined;
    XC.encrypt(raw[nonce_len .. nonce_len + plain.len], &tag, plain, aad, nonce, key);
    @memcpy(raw[nonce_len + plain.len ..], &tag);
    const out = try gpa.alloc(u8, magic.len + b64.Encoder.calcSize(raw.len));
    @memcpy(out[0..magic.len], magic);
    _ = b64.Encoder.encode(out[magic.len..], raw);
    return out;
}

/// Authenticates and decrypts a `seal` result. Caller owns the plaintext and
/// should free it with `secret.zeroAndFree`.
pub fn open(gpa: std.mem.Allocator, key: [32]u8, sealed: []const u8) ![]u8 {
    if (!std.mem.startsWith(u8, sealed, magic)) return error.AuthFileCorrupt;
    const enc = std.mem.trim(u8, sealed[magic.len..], " \r\n");
    const n = b64.Decoder.calcSizeForSlice(enc) catch return error.AuthFileCorrupt;
    if (n < nonce_len + tag_len) return error.AuthFileCorrupt;
    const raw = try gpa.alloc(u8, n);
    defer gpa.free(raw);
    b64.Decoder.decode(raw, enc) catch return error.AuthFileCorrupt;
    const nonce = raw[0..nonce_len].*;
    const ct = raw[nonce_len .. n - tag_len];
    const tag = raw[n - tag_len ..][0..tag_len].*;
    const plain = try gpa.alloc(u8, ct.len);
    errdefer gpa.free(plain);
    XC.decrypt(plain, ct, tag, aad, nonce, key) catch return error.AuthFileCorrupt;
    return plain;
}

test "put/get/list/remove round-trip with 0600 file" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("CX_NO_KEYCHAIN", "1");
    var st = Store.init(gpa, io, &env, home);
    try st.put("anthropic", .{ .api_key = "sk-ant-1" });
    try st.put("google-cloud", .{ .oauth = .{ .refresh_token = "1//r" } });
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const got = (try st.get(arena.allocator(), "anthropic")).?;
    try std.testing.expectEqualStrings("sk-ant-1", got.api_key);
    const entries = try st.list(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expect(try st.remove("anthropic"));
    try std.testing.expect((try st.get(arena.allocator(), "anthropic")) == null);
    const stat = try tmp.dir.statFile(io, "auth.json", .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
}

test "concurrent writers do not lose each other's credentials" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var env = try testEnv(gpa);
    defer env.deinit();
    const Writer = struct {
        fn go(i: std.Io, e: *const std.process.Environ.Map, h: []const u8, n: u8) anyerror!void {
            // Its own Store, as another cx process would have.
            var st = Store.init(std.testing.allocator, i, e, h);
            const id = [_]u8{ 'p', 'a' + n };
            try st.put(&id, .{ .api_key = "k" });
        }
    };
    var futs: [8]std.Io.Future(anyerror!void) = undefined;
    for (&futs, 0..) |*f, i| f.* = try io.concurrent(Writer.go, .{ io, &env, home, @as(u8, @intCast(i)) });
    var first_err: ?anyerror = null;
    for (&futs) |*f| f.await(io) catch |e| {
        first_err = e;
    };
    if (first_err) |e| return e;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var st = Store.init(gpa, io, &env, home);
    try std.testing.expectEqual(@as(usize, 8), (try st.list(arena.allocator())).len);
}

test "waiting for the lock can be cancelled" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var env = try testEnv(gpa);
    defer env.deinit();
    var st = Store.init(gpa, io, &env, home);
    const held = try st.lock();
    var released = false;
    defer if (!released) held.release();
    const Waiter = struct {
        fn go(s: *Store) anyerror!void {
            try s.put("p", .{ .api_key = "k" });
        }
    };
    var fut = try io.concurrent(Waiter.go, .{&st});
    io.sleep(.fromMilliseconds(20), .awake) catch {};
    try std.testing.expectError(error.Canceled, fut.cancel(io));
    held.release();
    released = true;
    // Nothing was written, and the cancelled wait holds no lock.
    try std.testing.expect(!try st.remove("p"));
}

test "C1 R17: a pipe in the place of auth.lock is an error, not a hang" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    const lock_path = try std.fs.path.join(gpa, &.{ home, lock_name });
    defer gpa.free(lock_path);
    try shared.regular_file.makePipe(lock_path);
    var env = try testEnv(gpa);
    defer env.deinit();
    var st = Store.init(gpa, io, &env, home);
    try std.testing.expectError(error.NotRegularFile, st.put("p", .{ .api_key = "k" }));
}

test "encrypted envelope round-trips and rejects tampering" {
    const gpa = std.testing.allocator;
    const key: [32]u8 = @splat(7);
    var nonce: [24]u8 = @splat(1);
    const sealed = try seal(gpa, key, nonce, "{\"a\":1}");
    defer gpa.free(sealed);
    try std.testing.expect(std.mem.startsWith(u8, sealed, "cx1:"));
    const opened = try open(gpa, key, sealed);
    defer gpa.free(opened);
    try std.testing.expectEqualStrings("{\"a\":1}", opened);
    var bad = try gpa.dupe(u8, sealed);
    defer gpa.free(bad);
    bad[bad.len - 2] ^= 1;
    try std.testing.expectError(error.AuthFileCorrupt, open(gpa, key, bad));
    nonce[0] = 2;
}

fn testEnv(gpa: std.mem.Allocator) !std.process.Environ.Map {
    var env: std.process.Environ.Map = .init(gpa);
    errdefer env.deinit();
    try env.put("CX_NO_KEYCHAIN", "1");
    return env;
}

test "encrypted store round-trips with an injected key and hides plaintext" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const home = try std.fs.path.join(gpa, &.{ root, "cxhome" });
    defer gpa.free(home);
    var env = try testEnv(gpa);
    defer env.deinit();
    var st = Store.init(gpa, io, &env, home);
    st.key_override = @splat(9);
    try st.put("anthropic", .{ .api_key = "sk-ant-secret" });
    try st.put("google-cloud", .{ .oauth = .{ .refresh_token = "1//refresh", .access_token = "ya29", .expires_ms = 42 } });

    const raw = try tmp.dir.readFileAlloc(io, "cxhome/auth.json", gpa, .limited(1 << 16));
    defer gpa.free(raw);
    try std.testing.expect(std.mem.startsWith(u8, raw, "cx1:"));
    try std.testing.expect(std.mem.indexOf(u8, raw, "sk-ant-secret") == null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "anthropic") == null);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const got = (try st.get(arena.allocator(), "google-cloud")).?;
    try std.testing.expectEqualStrings("1//refresh", got.oauth.refresh_token);
    try std.testing.expectEqualStrings("ya29", got.oauth.access_token);
    try std.testing.expectEqual(@as(i64, 42), got.oauth.expires_ms);
    const entries = try st.list(arena.allocator());
    try std.testing.expectEqual(@as(usize, 2), entries.len);
    try std.testing.expectEqualStrings("anthropic", entries[0].provider);
    try std.testing.expectEqualStrings("api_key", entries[0].kind);
    try std.testing.expectEqualStrings("oauth", entries[1].kind);

    const fst = try tmp.dir.statFile(io, "cxhome/auth.json", .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), fst.permissions.toMode() & 0o777);
    const dst = try tmp.dir.statFile(io, "cxhome", .{});
    try std.testing.expectEqual(@as(std.posix.mode_t, 0o700), dst.permissions.toMode() & 0o777);
    // Only auth.json is left: no temp files.
    var dir = try tmp.dir.openDir(io, "cxhome", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next(io)) |e| {
        if (std.mem.eql(u8, e.name, "auth.lock")) continue;
        try std.testing.expectEqualStrings("auth.json", e.name);
        count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), count);
}

/// Asserts every operation fails with `want` and `auth.json` keeps its bytes.
fn expectUntouched(st: *Store, dir: std.Io.Dir, want: anyerror, before: []const u8) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try std.testing.expectError(want, st.get(arena.allocator(), "anthropic"));
    try std.testing.expectError(want, st.list(arena.allocator()));
    try std.testing.expectError(want, st.put("anthropic", .{ .api_key = "new" }));
    try std.testing.expectError(want, st.remove("anthropic"));
    const after = try dir.readFileAlloc(io, "auth.json", gpa, .limited(1 << 16));
    defer gpa.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "tampered, wrong-key, or keychain-disabled cx1 file is an error and never overwritten" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var env = try testEnv(gpa);
    defer env.deinit();
    var st = Store.init(gpa, io, &env, home);
    st.key_override = @splat(3);
    try st.put("anthropic", .{ .api_key = "sk-1" });
    const good = try tmp.dir.readFileAlloc(io, "auth.json", gpa, .limited(1 << 16));
    defer gpa.free(good);

    // Wrong key.
    st.key_override = @splat(4);
    try expectUntouched(&st, tmp.dir, error.AuthFileCorrupt, good);

    // Keychain disabled: the store refuses rather than reading or replacing.
    st.key_override = null;
    try expectUntouched(&st, tmp.dir, error.AuthFileEncrypted, good);

    // Tampered ciphertext.
    st.key_override = @splat(3);
    const bad = try gpa.dupe(u8, good);
    defer gpa.free(bad);
    bad[10] = if (bad[10] == 'A') 'B' else 'A';
    try tmp.dir.writeFile(io, .{ .sub_path = "auth.json", .data = bad });
    try expectUntouched(&st, tmp.dir, error.AuthFileCorrupt, bad);
}

test "corrupt plain file is an error and never overwritten" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var env = try testEnv(gpa);
    defer env.deinit();
    var st = Store.init(gpa, io, &env, home);
    for ([_][]const u8{
        "{\"anthropic\":{\"api_key\":\"sk\"}",
        "{\"anthropic\":{\"api_key\":\"a\"},\"anthropic\":{\"api_key\":\"b\"}}",
        "{\"anthropic\":{\"password\":\"x\"}}",
        "{} trailing",
        "",
    }) |text| {
        try tmp.dir.writeFile(io, .{ .sub_path = "auth.json", .data = text });
        try expectUntouched(&st, tmp.dir, error.AuthFileCorrupt, text);
    }
}

test "size cap: largest writable file reads back, one byte more is refused" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var env = try testEnv(gpa);
    defer env.deinit();
    var st = Store.init(gpa, io, &env, home);
    // Plain file `{"p":{"api_key":"<k>"}}` is 21 bytes plus the key.
    const overhead = "{\"p\":{\"api_key\":\"\"}}".len;
    const key = try gpa.alloc(u8, max_file_bytes - overhead);
    defer gpa.free(key);
    @memset(key, 'k');
    // Exactly max_file_bytes: refused, nothing written.
    try std.testing.expectError(error.AuthFileTooLarge, st.put("p", .{ .api_key = key }));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "auth.json", .{}));
    // One byte under: written and readable.
    try st.put("p", .{ .api_key = key[1..] });
    const fst = try tmp.dir.statFile(io, "auth.json", .{});
    try std.testing.expectEqual(@as(u64, max_file_bytes - 1), fst.size);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const got = (try st.get(arena.allocator(), "p")).?;
    try std.testing.expectEqual(key.len - 1, got.api_key.len);
    // A file of exactly max_file_bytes on disk is refused on read.
    const full = try gpa.alloc(u8, max_file_bytes);
    defer gpa.free(full);
    @memset(full, ' ');
    try tmp.dir.writeFile(io, .{ .sub_path = "auth.json", .data = full });
    try std.testing.expectError(error.AuthFileTooLarge, st.get(arena.allocator(), "p"));
}

test "open rejects malformed envelopes" {
    const gpa = std.testing.allocator;
    const key: [32]u8 = @splat(5);
    try std.testing.expectError(error.AuthFileCorrupt, open(gpa, key, "{\"a\":1}"));
    try std.testing.expectError(error.AuthFileCorrupt, open(gpa, key, "cx1:"));
    try std.testing.expectError(error.AuthFileCorrupt, open(gpa, key, "cx1:!!!!"));
    // Valid base64 but shorter than nonce + tag.
    try std.testing.expectError(error.AuthFileCorrupt, open(gpa, key, "cx1:" ++ @as([52]u8, @splat('A'))));
    // Exactly nonce + tag with a bad tag: an empty plaintext must still authenticate.
    try std.testing.expectError(error.AuthFileCorrupt, open(gpa, key, "cx1:" ++ @as([56]u8, @splat('A'))));
    const sealed = try seal(gpa, key, @splat(0), "");
    defer gpa.free(sealed);
    const plain = try open(gpa, key, sealed);
    defer gpa.free(plain);
    try std.testing.expectEqual(@as(usize, 0), plain.len);
}

test "fuzz: auth_store_parse" {
    const Probe = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [4096]u8 = undefined;
            const n = smith.slice(&buf);
            const bytes = buf[0..n];
            const key: [32]u8 = @splat(0x5a);
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            // Plain-JSON path, or the cx1: path with a fixed key.
            const direct = parse(a, bytes, key);
            if (direct) |m| {
                for (m.map.values()) |v| _ = @tagName(v);
            } else |e| try std.testing.expect(e == error.AuthFileCorrupt);
            // Sealed bytes always open to themselves, and parse exactly as the
            // plaintext does.
            const sealed = try seal(a, key, @splat(1), bytes);
            try std.testing.expectEqualSlices(u8, bytes, try open(a, key, sealed));
            if (!std.mem.startsWith(u8, bytes, "cx1:")) {
                const via = parse(a, sealed, key);
                if (direct) |m| {
                    try std.testing.expectEqual(m.map.count(), (try via).map.count());
                } else |_| try std.testing.expectError(error.AuthFileCorrupt, via);
            }
        }
    };
    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{
        "{\"anthropic\":{\"api_key\":\"sk-ant-1\"},\"google-cloud\":{\"oauth\":{\"refresh_token\":\"1//r\",\"expires_ms\":5}}}",
        "cx1:AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEB",
    }) ++ @import("fuzz_corpus").auth_store_parse.*) });
}
