//! Credential store front door: `auth.json` (0600), encrypted on macOS with a
//! Keychain-held key. The Keychain holds the key, not the credentials, because
//! `security -w` limits stored values to 128 bytes.
const std = @import("std");
pub const store = @import("store.zig");
pub const keychain = @import("keychain.zig");
pub const oauth = @import("oauth.zig");
pub const google_cloud = @import("google_cloud.zig");
pub const jwt = @import("jwt.zig");
pub const chatgpt = @import("chatgpt.zig");
pub const github_device = @import("github_device.zig");
pub const credentials = @import("credentials.zig");
pub const Store = store.Store;
pub const Credential = store.Credential;
pub const OAuth = store.OAuth;
pub const Entry = store.Entry;
pub const Credentials = credentials.Credentials;

test {
    std.testing.refAllDecls(@This());
    _ = @import("store.zig");
    _ = @import("keychain.zig");
    _ = @import("oauth.zig");
    _ = @import("google_cloud.zig");
    _ = @import("jwt.zig");
    _ = @import("chatgpt.zig");
    _ = @import("github_device.zig");
    _ = @import("credentials.zig");
}
