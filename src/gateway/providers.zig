const std = @import("std");
const config = @import("../config/config.zig");

pub const Protocol = enum { gemini, anthropic_messages, openai_chat, fake };
pub const AuthKind = enum { none, api_key, google_cloud };
pub const HeaderStyle = enum { none, bearer, x_api_key };
pub const Provider = struct { id: []const u8, protocol: Protocol, base_url: []const u8, auth: AuthKind, header: HeaderStyle };

const builtins = [_]Provider{
    .{ .id = "anthropic", .protocol = .anthropic_messages, .base_url = "https://api.anthropic.com", .auth = .api_key, .header = .x_api_key },
    .{ .id = "google-cloud", .protocol = .gemini, .base_url = "", .auth = .google_cloud, .header = .bearer },
    .{ .id = "fake", .protocol = .fake, .base_url = "", .auth = .none, .header = .none },
};

/// `cfg.baseURL` comes only from user config or CX_CONFIG_CONTENT; the config loader strips it
/// from project config.
pub fn resolve(id: []const u8, cfg: ?config.ProviderConfig) !Provider {
    for (builtins) |b| if (std.mem.eql(u8, b.id, id)) {
        var p = b;
        if (cfg) |c| if (c.baseURL) |u| {
            p.base_url = u;
        };
        return p;
    };
    const c = cfg orelse return error.UnknownProvider;
    const base = c.baseURL orelse return error.UnknownProvider;
    return .{ .id = id, .protocol = .openai_chat, .base_url = base, .auth = .api_key, .header = .bearer };
}

pub fn endpointUrl(gpa: std.mem.Allocator, p: Provider, cfg: ?config.ProviderConfig, env: *const std.process.Environ.Map, model: []const u8) ![]u8 {
    switch (p.protocol) {
        .anthropic_messages => return std.fmt.allocPrint(gpa, "{s}/v1/messages", .{std.mem.trimEnd(u8, p.base_url, "/")}),
        .openai_chat => return std.fmt.allocPrint(gpa, "{s}/chat/completions", .{std.mem.trimEnd(u8, p.base_url, "/")}),
        .gemini => {
            const location = (if (cfg) |c| c.location else null) orelse env.get("GOOGLE_CLOUD_LOCATION") orelse "global";
            const project = (if (cfg) |c| c.project else null) orelse env.get("GOOGLE_CLOUD_PROJECT") orelse return error.MissingProject;
            // Defense in depth: the config loader validates cfg.location, but env is unchecked and
            // every one of these values lands in the hostname or path.
            if (!validLabel(location)) return error.InvalidLocation;
            if (!validLabel(project)) return error.InvalidProject;
            if (!validModelId(model)) return error.InvalidModelId;
            if (std.mem.eql(u8, location, "global")) {
                return std.fmt.allocPrint(gpa, "https://aiplatform.googleapis.com/v1/projects/{s}/locations/global/publishers/google/models/{s}:streamGenerateContent?alt=sse", .{ project, model });
            }
            return std.fmt.allocPrint(gpa, "https://{s}-aiplatform.googleapis.com/v1/projects/{s}/locations/{s}/publishers/google/models/{s}:streamGenerateContent?alt=sse", .{ location, project, location, model });
        },
        .fake => return gpa.dupe(u8, "fake://"),
    }
}

/// `^[a-z0-9-]{1,63}$`: safe as a DNS label and as a URL path segment.
fn validLabel(s: []const u8) bool {
    if (s.len == 0 or s.len > 63) return false;
    for (s) |c| switch (c) {
        'a'...'z', '0'...'9', '-' => {},
        else => return false,
    };
    return true;
}

/// A single URL path segment: `[A-Za-z0-9._@-]{1,128}`, not `.` or `..`.
fn validModelId(s: []const u8) bool {
    if (s.len == 0 or s.len > 128) return false;
    if (std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..")) return false;
    for (s) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '_', '@', '-' => {},
        else => return false,
    };
    return true;
}

test "vertex URL for a region and for global" {
    const gpa = std.testing.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const p = try resolve("google-cloud", null);
    const url1 = try endpointUrl(gpa, p, .{ .project = "proj", .location = "us-central1" }, &env, "gemini-2.5-pro");
    defer gpa.free(url1);
    try std.testing.expectEqualStrings("https://us-central1-aiplatform.googleapis.com/v1/projects/proj/locations/us-central1/publishers/google/models/gemini-2.5-pro:streamGenerateContent?alt=sse", url1);
    try env.put("GOOGLE_CLOUD_PROJECT", "envproj");
    const url2 = try endpointUrl(gpa, p, null, &env, "gemini-2.5-flash");
    defer gpa.free(url2);
    try std.testing.expectEqualStrings("https://aiplatform.googleapis.com/v1/projects/envproj/locations/global/publishers/google/models/gemini-2.5-flash:streamGenerateContent?alt=sse", url2);
}

test "missing project is an error" {
    const gpa = std.testing.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try std.testing.expectError(error.MissingProject, endpointUrl(gpa, try resolve("google-cloud", null), null, &env, "m"));
}

test "custom provider needs baseURL and speaks openai_chat" {
    try std.testing.expectError(error.UnknownProvider, resolve("ollama", null));
    // baseURL here stands for user (global) config or CX_CONFIG_CONTENT; project config cannot set it.
    const p = try resolve("ollama", .{ .baseURL = "http://localhost:11434/v1/" });
    try std.testing.expectEqual(Protocol.openai_chat, p.protocol);
    const gpa = std.testing.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const u = try endpointUrl(gpa, p, .{ .baseURL = "http://localhost:11434/v1/" }, &env, "llama3");
    defer gpa.free(u);
    try std.testing.expectEqualStrings("http://localhost:11434/v1/chat/completions", u);
}

test "malicious location, project, or model never reaches the vertex URL" {
    const gpa = std.testing.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const p = try resolve("google-cloud", null);
    // cfg values are validated at config load; re-checked here in depth.
    for ([_][]const u8{ "evil.com/x", "us-central1@attacker", "", "US-CENTRAL1", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" }) |loc| {
        try std.testing.expectError(error.InvalidLocation, endpointUrl(gpa, p, .{ .project = "proj", .location = loc }, &env, "gemini-2.5-pro"));
    }
    // env is not validated by the config loader.
    try env.put("GOOGLE_CLOUD_PROJECT", "proj");
    try env.put("GOOGLE_CLOUD_LOCATION", "evil.com/x");
    try std.testing.expectError(error.InvalidLocation, endpointUrl(gpa, p, null, &env, "gemini-2.5-pro"));
    try env.put("GOOGLE_CLOUD_LOCATION", "us-central1");
    try env.put("GOOGLE_CLOUD_PROJECT", "proj/../../x");
    try std.testing.expectError(error.InvalidProject, endpointUrl(gpa, p, null, &env, "gemini-2.5-pro"));
    try env.put("GOOGLE_CLOUD_PROJECT", "proj");
    for ([_][]const u8{ "", "..", ".", "a/b", "m?x=1", "m#f", "m:other", "m%2f", "m@evil.com/x", "a b" }) |m| {
        try std.testing.expectError(error.InvalidModelId, endpointUrl(gpa, p, null, &env, m));
    }
}

test "anthropic and fake endpoints; builtins ignore no-baseURL cfg" {
    const gpa = std.testing.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const a = try resolve("anthropic", .{});
    try std.testing.expectEqual(Protocol.anthropic_messages, a.protocol);
    try std.testing.expectEqual(HeaderStyle.x_api_key, a.header);
    const u = try endpointUrl(gpa, a, null, &env, "claude-sonnet-5-5");
    defer gpa.free(u);
    try std.testing.expectEqualStrings("https://api.anthropic.com/v1/messages", u);
    const f = try resolve("fake", null);
    try std.testing.expectEqual(Protocol.fake, f.protocol);
}
