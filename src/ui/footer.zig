//! The last row: model, mode, context use and cost. Also how tokens and money are written.
const std = @import("std");
const gateway = @import("../gateway/gateway.zig");
const permissions = @import("../permissions/permissions.zig");
const runtime = @import("../runtime/runtime.zig");
const picker = @import("picker.zig");
const style = @import("style.zig");
const width_mod = @import("width.zig");
const Row = @import("wrap.zig").Row;
const Span = style.Span;

const faint: style.Style = .{ .fg = .gray };

/// Columns of the model's name below which it is left out, and a name before that is cut.
const min_name = 4;

/// `model` is empty while there is none. It and `mode` are null while cx still loads. The mode
/// comes first when there is little room. `agent` (M3b R10) goes with the model, so it is cut
/// first; empty: none is shown.
pub fn row(arena: std.mem.Allocator, model: ?[]const u8, agent: []const u8, mode: ?permissions.Mode, ledger: ?*const runtime.Ledger, width: usize) !Row {
    const name = if (model) |m| (if (m.len > 0) m else "no model") else "loading…";
    const used = if (ledger) |l| l.context_tokens else null;
    const context = if (used != null and model != null and model.?.len > 0)
        try std.fmt.allocPrint(arena, "context {d}%", .{percent(used.?, window(model.?))})
    else
        "context –";
    const one = try picker.oneLine(arena, name);
    const whole = if (model != null and agent.len > 0) try std.mem.concat(arena, u8, &.{ one, " · ", agent }) else one;
    const shown_mode: Span = .{ .text = if (mode) |m| m.name() else "", .style = switch (mode orelse .ask) {
        .ask => faint,
        .accept_edits, .auto => .{ .fg = .yellow },
        .full_access => .{ .fg = .red, .bold = true },
    } };
    const left = width -| (width_mod.columns(" · ") + shown_mode.text.len);
    if (mode != null and width_mod.columns(whole) > left) {
        if (left < min_name) return picker.cut(arena, &.{shown_mode}, width);
        const start = try std.mem.concat(arena, u8, &.{ width_mod.prefix(whole, left - 1), "…" });
        return picker.cut(arena, &.{ .{ .text = start, .style = .{ .fg = .cyan } }, .{ .text = " · ", .style = faint }, shown_mode }, width);
    }
    return picker.cut(arena, &.{
        .{ .text = whole, .style = .{ .fg = .cyan } },
        .{ .text = " · ", .style = faint },
        shown_mode,
        .{ .text = if (mode != null) " · " else "", .style = faint },
        .{ .text = context, .style = faint },
        .{ .text = " · ", .style = faint },
        .{ .text = try cost(arena, model orelse "", ledger), .style = faint },
    }, width);
}

fn window(model: []const u8) u64 {
    const ref = gateway.models.splitRef(model) catch return gateway.models.lookup("", "").context_window;
    return gateway.models.lookup(ref.provider, ref.model).context_window;
}

fn percent(used: u64, all: u64) u64 {
    return (used *| 100) / @max(all, 1);
}

/// The session's cost; tokens when nothing has a price; a `+` when only a part has one.
fn cost(arena: std.mem.Allocator, model: []const u8, ledger: ?*const runtime.Ledger) ![]const u8 {
    const t = if (ledger) |l| l.total() else null;
    if (t == null or ledger.?.rows.items.len == 0)
        return if (gateway.prices.cost(model, .{}) != null) "$0.00" else "0 tokens";
    if (!t.?.priced) return std.fmt.allocPrint(arena, "{s} tokens", .{try tokens(arena, t.?.row.usage.input_tokens +| t.?.row.usage.output_tokens)});
    return std.fmt.allocPrint(arena, "{s}{s}", .{ try money(arena, t.?.row.cost), if (t.?.row.unpriced) "+" else "" });
}

/// From 10^-12 dollars: `$1.24`, and four digits below ten cents.
pub fn money(arena: std.mem.Allocator, pico: u64) ![]const u8 {
    const ten_thousandths = (pico +| 50_000_000) / 100_000_000;
    if (ten_thousandths < 1000) return if (pico == 0) "$0.00" else std.fmt.allocPrint(arena, "$0.{d:0>4}", .{ten_thousandths});
    const cents = (pico +| 5_000_000_000) / 10_000_000_000;
    return std.fmt.allocPrint(arena, "${d}.{d:0>2}", .{ cents / 100, cents % 100 });
}

/// `950`, `12.3k`, `4.5M`.
pub fn tokens(arena: std.mem.Allocator, n: u64) ![]const u8 {
    if (n < 1000) return std.fmt.allocPrint(arena, "{d}", .{n});
    if (n < 1_000_000) return std.fmt.allocPrint(arena, "{d}.{d}k", .{ n / 1000, n % 1000 / 100 });
    return std.fmt.allocPrint(arena, "{d}.{d}M", .{ n / 1_000_000, n % 1_000_000 / 100_000 });
}

test "R22, R23: the footer" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var l = runtime.Ledger.init(std.testing.allocator);
    defer l.deinit();
    const expect = struct {
        fn f(al: std.mem.Allocator, model: ?[]const u8, ledger: *const runtime.Ledger, want: []const u8) !void {
            var out: std.ArrayList(u8) = .empty;
            for ((try row(al, model, "", if (model != null) .ask else null, ledger, 100)).spans) |s| try out.appendSlice(al, s.text);
            try std.testing.expectEqualStrings(want, out.items);
        }
    }.f;
    try expect(a, null, &l, "loading… · context – · 0 tokens");
    try expect(a, "", &l, "no model · ask · context – · 0 tokens");
    try expect(a, "anthropic/claude-sonnet-5-5", &l, "anthropic/claude-sonnet-5-5 · ask · context – · $0.00");
    try l.add("fake/m", .{ .input_tokens = 60_000, .output_tokens = 4_000 }, 64_000);
    try expect(a, "fake/m", &l, "fake/m · ask · context 50% · 64.0k tokens");
    try l.add("anthropic/claude-sonnet-5-5", .{ .input_tokens = 1_000_000 }, 500_000);
    const t = l.total().row.cost;
    try expect(a, "anthropic/claude-sonnet-5-5", &l, try std.fmt.allocPrint(a, "anthropic/claude-sonnet-5-5 · ask · context 50% · {s}+", .{try money(a, t)}));
    try std.testing.expectEqualStrings("$0.0012", try money(a, 1_200_000_000));
    try std.testing.expectEqualStrings("$12.35", try money(a, 12_345_000_000_000));
    try std.testing.expectEqualStrings("4.5M", try tokens(a, 4_540_000));
    try std.testing.expectEqual(@as(usize, 10), (try row(a, "fake/m", "", .full_access, &l, 10)).cols);
}

test "R5: the mode is whole in every width, and the model has what is left" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var l: runtime.Ledger = .init(std.testing.allocator);
    defer l.deinit();
    const long = "openrouter/nousresearch/hermes-3-llama-3.1-405b:free";
    for ([_][]const u8{ long, "fake/m", "" }) |model| for (std.enums.values(permissions.Mode)) |mode| for (10..101) |width| {
        const r = try row(a, model, "", mode, &l, width);
        try std.testing.expect(r.cols <= width);
        var out: std.ArrayList(u8) = .empty;
        for (r.spans) |s| try out.appendSlice(a, s.text);
        errdefer std.debug.print("{d}: {s}\n", .{ width, out.items });
        // Only `full-access` has more than 10 columns. cx shows nothing in so few.
        if (width < mode.name().len) continue;
        const at = std.mem.lastIndexOf(u8, out.items, mode.name()) orelse return error.NoMode;
        if (at == 0) {
            try std.testing.expectEqualStrings(mode.name(), out.items);
            try std.testing.expect(width < mode.name().len + 3 + 4);
            continue;
        }
        try std.testing.expect(std.mem.endsWith(u8, out.items[0..at], " · "));
        const name = out.items[0 .. at - " · ".len];
        const all: []const u8 = if (model.len > 0) model else "no model";
        if (std.mem.eql(u8, name, all)) continue;
        try std.testing.expect(width >= mode.name().len + 3 + 4); // not just a letter or two
        // Cut as little as possible.
        try std.testing.expect(std.mem.endsWith(u8, name, "…") and std.mem.startsWith(u8, all, name[0 .. name.len - "…".len]));
        try std.testing.expectEqual(width, r.cols);
    };
}

test "M3b R10: the agent goes with the model, and is cut first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var l: runtime.Ledger = .init(std.testing.allocator);
    defer l.deinit();
    const text = struct {
        fn f(al: std.mem.Allocator, r: Row) ![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            for (r.spans) |s| try out.appendSlice(al, s.text);
            return out.items;
        }
    }.f;
    try std.testing.expect(std.mem.startsWith(u8, try text(a, try row(a, "fake/m", "plan", .ask, &l, 100)), "fake/m · plan · ask · context"));
    const narrow = try text(a, try row(a, "fake/m", "plan", .ask, &l, 16));
    try std.testing.expectEqualStrings("fake/m · … · ask", narrow);
    try std.testing.expectEqualStrings("loading… · context – · 0 tokens", try text(a, try row(a, null, "plan", null, &l, 100)));
}
