const std = @import("std");
const shared = @import("../shared/shared.zig");
const config = @import("../config/config.zig");
const models = @import("models.zig");
const chat = shared.chat;
const net = shared.net;

pub const Protocol = enum { gemini, anthropic_messages, openai_chat, openai_responses, fake };
pub const AuthKind = enum { none, api_key, google_cloud, chatgpt, oauth_token };
pub const HeaderStyle = enum { none, bearer, x_api_key, x_goog_api_key };
/// What a provider's endpoint wants beyond its protocol: other URLs, headers, or fields.
pub const Dialect = enum { standard, vertex, codex, copilot };
pub const Provider = struct { id: []const u8, protocol: Protocol, base_url: []const u8, auth: AuthKind, header: HeaderStyle, dialect: Dialect = .standard };

const builtins = [_]Provider{
    .{ .id = "anthropic", .protocol = .anthropic_messages, .base_url = "https://api.anthropic.com", .auth = .api_key, .header = .x_api_key },
    .{ .id = "google-cloud", .protocol = .gemini, .base_url = "", .auth = .google_cloud, .header = .bearer, .dialect = .vertex },
    .{ .id = "google", .protocol = .gemini, .base_url = "https://generativelanguage.googleapis.com", .auth = .api_key, .header = .x_goog_api_key },
    // `openai` and `copilot` speak a protocol per model; see `resolve`.
    .{ .id = "openai", .protocol = .openai_chat, .base_url = "https://api.openai.com/v1", .auth = .api_key, .header = .bearer },
    .{ .id = "chatgpt", .protocol = .openai_responses, .base_url = "https://chatgpt.com/backend-api", .auth = .chatgpt, .header = .bearer, .dialect = .codex },
    .{ .id = "copilot", .protocol = .openai_chat, .base_url = "https://api.githubcopilot.com", .auth = .oauth_token, .header = .bearer, .dialect = .copilot },
    .{ .id = "fake", .protocol = .fake, .base_url = "", .auth = .none, .header = .none },
};

/// The provider for `model`. `cfg.baseURL` comes only from user config or
/// CX_CONFIG_CONTENT; the config loader strips it from project config.
pub fn resolve(id: []const u8, model: []const u8, cfg: ?config.ProviderConfig) !Provider {
    const base: ?[]const u8 = if (cfg) |c| c.baseURL else null;
    if (base) |u| if (!std.mem.startsWith(u8, u, "https://") and !std.mem.startsWith(u8, u, "http://")) return error.InvalidBaseUrl;
    for (builtins) |b| if (std.mem.eql(u8, b.id, id)) {
        var p = b;
        if (base) |u| p.base_url = u;
        const by_model = std.mem.eql(u8, id, "openai") or p.dialect == .copilot;
        if (p.dialect == .copilot and std.mem.startsWith(u8, model, "claude-")) {
            p.protocol = .anthropic_messages;
        } else if (by_model and models.lookup(id, model).reasoning) {
            p.protocol = .openai_responses;
        }
        return p;
    };
    return .{ .id = id, .protocol = .openai_chat, .base_url = base orelse return error.UnknownProvider, .auth = .api_key, .header = .bearer };
}

/// Headers every request of `p` carries besides credentials, for a conversation whose last
/// message has role `last`. They hold no secrets.
pub fn fixedHeaders(p: Provider, last: ?chat.Role, buf: *[6]net.Header) []const net.Header {
    var n: usize = 0;
    const add = struct {
        fn add(b: *[6]net.Header, i: *usize, name: []const u8, value: []const u8) void {
            b[i.*] = .{ .name = name, .value = value };
            i.* += 1;
        }
    }.add;
    if (p.protocol == .anthropic_messages) add(buf, &n, "anthropic-version", "2023-06-01");
    switch (p.dialect) {
        .standard, .vertex => {},
        .codex => {
            add(buf, &n, "originator", "cx");
            add(buf, &n, "openai-beta", "responses=experimental");
        },
        .copilot => {
            add(buf, &n, "openai-intent", "conversation-edits");
            add(buf, &n, "x-github-api-version", "2026-06-01");
            // Who started the request. GitHub does not document how it uses this.
            add(buf, &n, "x-initiator", if (last == .tool) "agent" else "user");
        },
    }
    return buf[0..n];
}

pub fn endpointUrl(gpa: std.mem.Allocator, p: Provider, cfg: ?config.ProviderConfig, env: *const std.process.Environ.Map, model: []const u8) ![]u8 {
    switch (p.protocol) {
        .anthropic_messages => return std.fmt.allocPrint(gpa, "{s}/v1/messages", .{std.mem.trimEnd(u8, p.base_url, "/")}),
        .openai_chat => return std.fmt.allocPrint(gpa, "{s}/chat/completions", .{std.mem.trimEnd(u8, p.base_url, "/")}),
        .openai_responses => return std.fmt.allocPrint(gpa, "{s}{s}/responses", .{ std.mem.trimEnd(u8, p.base_url, "/"), if (p.dialect == .codex) "/codex" else "" }),
        .gemini => {
            if (p.dialect != .vertex) {
                if (!validModelId(model)) return error.InvalidModelId;
                return std.fmt.allocPrint(gpa, "{s}/v1beta/models/{s}:streamGenerateContent?alt=sse", .{ std.mem.trimEnd(u8, p.base_url, "/"), model });
            }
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
            // The multi-regions are not served at `<location>-aiplatform.googleapis.com`.
            if (std.mem.eql(u8, location, "us") or std.mem.eql(u8, location, "eu")) {
                return std.fmt.allocPrint(gpa, "https://aiplatform.{s}.rep.googleapis.com/v1/projects/{s}/locations/{s}/publishers/google/models/{s}:streamGenerateContent?alt=sse", .{ location, project, location, model });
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
    const p = try resolve("google-cloud", "m", null);
    const url1 = try endpointUrl(gpa, p, .{ .project = "proj", .location = "us-central1" }, &env, "gemini-2.5-pro");
    defer gpa.free(url1);
    try std.testing.expectEqualStrings("https://us-central1-aiplatform.googleapis.com/v1/projects/proj/locations/us-central1/publishers/google/models/gemini-2.5-pro:streamGenerateContent?alt=sse", url1);
    try env.put("GOOGLE_CLOUD_PROJECT", "envproj");
    const url2 = try endpointUrl(gpa, p, null, &env, "gemini-2.5-flash");
    defer gpa.free(url2);
    try std.testing.expectEqualStrings("https://aiplatform.googleapis.com/v1/projects/envproj/locations/global/publishers/google/models/gemini-2.5-flash:streamGenerateContent?alt=sse", url2);
}

test "vertex multi-regions us and eu have their own hosts" {
    const gpa = std.testing.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const p = try resolve("google-cloud", "m", null);
    try env.put("GOOGLE_CLOUD_PROJECT", "proj");
    try env.put("GOOGLE_CLOUD_LOCATION", "us");
    const us = try endpointUrl(gpa, p, null, &env, "gemini-3.8-flash");
    defer gpa.free(us);
    try std.testing.expectEqualStrings("https://aiplatform.us.rep.googleapis.com/v1/projects/proj/locations/us/publishers/google/models/gemini-3.8-flash:streamGenerateContent?alt=sse", us);
    const eu = try endpointUrl(gpa, p, .{ .location = "eu" }, &env, "gemini-3.8-flash");
    defer gpa.free(eu);
    try std.testing.expectEqualStrings("https://aiplatform.eu.rep.googleapis.com/v1/projects/proj/locations/eu/publishers/google/models/gemini-3.8-flash:streamGenerateContent?alt=sse", eu);
}

test "missing project is an error" {
    const gpa = std.testing.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try std.testing.expectError(error.MissingProject, endpointUrl(gpa, try resolve("google-cloud", "m", null), null, &env, "m"));
}

test "custom provider needs baseURL and speaks openai_chat" {
    try std.testing.expectError(error.UnknownProvider, resolve("ollama", "m", null));
    // baseURL here stands for user (global) config or CX_CONFIG_CONTENT; project config cannot set it.
    const p = try resolve("ollama", "m", .{ .baseURL = "http://localhost:11434/v1/" });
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
    const p = try resolve("google-cloud", "m", null);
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
    const a = try resolve("anthropic", "m", .{});
    try std.testing.expectEqual(Protocol.anthropic_messages, a.protocol);
    try std.testing.expectEqual(HeaderStyle.x_api_key, a.header);
    const u = try endpointUrl(gpa, a, null, &env, "claude-sonnet-5-5");
    defer gpa.free(u);
    try std.testing.expectEqualStrings("https://api.anthropic.com/v1/messages", u);
    const f = try resolve("fake", "m", null);
    try std.testing.expectEqual(Protocol.fake, f.protocol);
}

test "openai, google, chatgpt and copilot pick protocol and URL per model" {
    const gpa = std.testing.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    const cases = [_]struct { id: []const u8, model: []const u8, protocol: Protocol, url: []const u8 }{
        .{ .id = "openai", .model = "gpt-5.5", .protocol = .openai_responses, .url = "https://api.openai.com/v1/responses" },
        .{ .id = "openai", .model = "gpt-4.1", .protocol = .openai_chat, .url = "https://api.openai.com/v1/chat/completions" },
        .{ .id = "openai", .model = "not-in-the-table", .protocol = .openai_chat, .url = "https://api.openai.com/v1/chat/completions" },
        .{ .id = "google", .model = "gemini-2.5-pro", .protocol = .gemini, .url = "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-pro:streamGenerateContent?alt=sse" },
        .{ .id = "chatgpt", .model = "gpt-5.5", .protocol = .openai_responses, .url = "https://chatgpt.com/backend-api/codex/responses" },
        .{ .id = "copilot", .model = "claude-sonnet-4.6", .protocol = .anthropic_messages, .url = "https://api.githubcopilot.com/v1/messages" },
        .{ .id = "copilot", .model = "gpt-5.5", .protocol = .openai_responses, .url = "https://api.githubcopilot.com/responses" },
        .{ .id = "copilot", .model = "gpt-4.1", .protocol = .openai_chat, .url = "https://api.githubcopilot.com/chat/completions" },
    };
    for (cases) |c| {
        const p = try resolve(c.id, c.model, null);
        try std.testing.expectEqual(c.protocol, p.protocol);
        const u = try endpointUrl(gpa, p, null, &env, c.model);
        defer gpa.free(u);
        try std.testing.expectEqualStrings(c.url, u);
    }
    try std.testing.expectError(error.InvalidModelId, endpointUrl(gpa, try resolve("google", "a/b", null), null, &env, "a/b"));
}

test "a baseURL must be http or https" {
    for ([_][]const u8{ "", "localhost:1234/v1", "file:///etc/passwd", "HTTPS://x" }) |u| {
        try std.testing.expectError(error.InvalidBaseUrl, resolve("my-llm", "m", .{ .baseURL = u }));
        try std.testing.expectError(error.InvalidBaseUrl, resolve("openai", "m", .{ .baseURL = u }));
    }
}

test "copilot requests name who started them" {
    var buf: [6]net.Header = undefined;
    const p = try resolve("copilot", "claude-sonnet-4.6", null);
    const first = fixedHeaders(p, .user, &buf);
    try std.testing.expectEqualStrings("anthropic-version", first[0].name);
    try std.testing.expectEqualStrings("user", first[first.len - 1].value);
    const later = fixedHeaders(p, .tool, &buf);
    try std.testing.expectEqualStrings("x-initiator", later[later.len - 1].name);
    try std.testing.expectEqualStrings("agent", later[later.len - 1].value);
    try std.testing.expectEqual(@as(usize, 0), fixedHeaders(try resolve("openai", "gpt-5.5", null), .user, &buf).len);
}
