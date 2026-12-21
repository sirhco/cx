//! ML R14: other names of providers in model references: `vertex` is `google-cloud`.
const std = @import("std");

/// The provider id that `id` names: `google-cloud` for `vertex`, else `id`.
pub fn canonicalProvider(id: []const u8) []const u8 {
    return if (std.mem.eql(u8, id, "vertex")) "google-cloud" else id;
}

/// `google-cloud/<m>` (in `a`) for `vertex/<m>`, else `ref` itself. The result may alias `ref`,
/// so callers never free it, and `a` must outlive what keeps it.
pub fn canonicalRef(a: std.mem.Allocator, ref: []const u8) error{OutOfMemory}![]const u8 {
    const slash = std.mem.indexOfScalar(u8, ref, '/') orelse return ref;
    const provider = canonicalProvider(ref[0..slash]);
    if (std.mem.eql(u8, provider, ref[0..slash])) return ref;
    return std.mem.concat(a, u8, &.{ provider, ref[slash..] });
}

const T = std.testing;

test "ML R14: canonicalRef maps vertex/<m> to google-cloud/<m> and leaves other refs alone" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try T.expectEqualStrings("google-cloud/gemini-2.5-pro", try canonicalRef(a, "vertex/gemini-2.5-pro"));
    for ([_][]const u8{ "google/x", "vertexai/x", "google-cloud/x", "vertex", "", "x/vertex/y" }) |ref| {
        const got = try canonicalRef(a, ref);
        // The same bytes, not a copy.
        try T.expect(got.ptr == ref.ptr and got.len == ref.len);
    }
    try T.expectEqualStrings("google-cloud", canonicalProvider("vertex"));
    try T.expectEqualStrings("anthropic", canonicalProvider("anthropic"));
}
