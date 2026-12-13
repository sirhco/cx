//! Tokens and cost of one session, per model. Adds up the session log's usage records, so the
//! numbers are the same live and after a resume.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const gateway = @import("../gateway/gateway.zig");
const chat = shared.chat;

pub const Ledger = struct {
    /// Most models listed; the rest are added up in one row named `other_models`.
    pub const max_rows = 32;
    pub const other_models = "other models";

    pub const Row = struct {
        model: []const u8,
        usage: chat.Usage = .{},
        /// See `gateway.prices.cost`.
        cost: u64 = 0,
        /// Records of this model had no price.
        unpriced: bool = false,
    };

    gpa: std.mem.Allocator,
    rows: std.ArrayList(Row) = .empty,
    /// Input plus output tokens of the last model step, for the context percentage.
    context_tokens: ?u64 = null,

    pub fn init(gpa: std.mem.Allocator) Ledger {
        return .{ .gpa = gpa };
    }

    pub fn deinit(self: *Ledger) void {
        for (self.rows.items) |r| self.gpa.free(r.model);
        self.rows.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn add(self: *Ledger, model_ref: []const u8, u: chat.Usage, context_tokens: u64) !void {
        const row = try self.rowFor(model_ref);
        addUsage(&row.usage, u);
        if (gateway.prices.cost(model_ref, u)) |c| row.cost +|= c else row.unpriced = true;
        // 0: the provider did not say.
        if (context_tokens > 0) self.context_tokens = context_tokens;
    }

    fn rowFor(self: *Ledger, model_ref: []const u8) !*Row {
        for (self.rows.items) |*r| if (std.mem.eql(u8, r.model, model_ref)) return r;
        if (self.rows.items.len == max_rows) return &self.rows.items[max_rows - 1];
        const last = self.rows.items.len == max_rows - 1;
        const name = try self.gpa.dupe(u8, if (last) other_models else model_ref);
        errdefer self.gpa.free(name);
        try self.rows.append(self.gpa, .{ .model = name });
        return &self.rows.items[self.rows.items.len - 1];
    }

    /// The sum of all rows; `model` is empty. `priced` says whether any record had a price.
    pub fn total(self: *const Ledger) struct { row: Row, priced: bool } {
        var t: Row = .{ .model = "" };
        var priced = false;
        for (self.rows.items) |r| {
            addUsage(&t.usage, r.usage);
            t.cost +|= r.cost;
            t.unpriced = t.unpriced or r.unpriced;
            priced = priced or r.cost > 0 or !r.unpriced;
        }
        return .{ .row = t, .priced = priced };
    }
};

fn addUsage(sum: *chat.Usage, u: chat.Usage) void {
    sum.input_tokens +|= u.input_tokens;
    sum.output_tokens +|= u.output_tokens;
    sum.cache_read_tokens +|= u.cache_read_tokens;
    sum.cache_write_tokens +|= u.cache_write_tokens;
}

test "R23: rows per model, totals, and models without a price" {
    var l = Ledger.init(std.testing.allocator);
    defer l.deinit();
    try std.testing.expect(!l.total().priced);
    try l.add("fake/m", .{ .input_tokens = 5, .output_tokens = 2 }, 7);
    try std.testing.expect(!l.total().priced and l.total().row.unpriced);
    try l.add("anthropic/claude-sonnet-5-5", .{ .input_tokens = 1_000_000 }, 1_000_000);
    try l.add("anthropic/claude-sonnet-5-5", .{ .input_tokens = 1_000_000 }, 1_000_000);
    try l.add("fake/m", .{}, 0); // the provider reported nothing
    const t = l.total();
    try std.testing.expect(t.priced and t.row.unpriced);
    try std.testing.expectEqual(@as(u64, 4_000_000_000_000), t.row.cost);
    try std.testing.expectEqual(@as(u64, 2_000_005), t.row.usage.input_tokens);
    try std.testing.expectEqual(@as(usize, 2), l.rows.items.len);
    try std.testing.expectEqual(@as(?u64, 1_000_000), l.context_tokens);
}

test "more models than rows end up in one row, and no token is lost" {
    var l = Ledger.init(std.testing.allocator);
    defer l.deinit();
    var buf: [16]u8 = undefined;
    for (0..100) |i| try l.add(try std.fmt.bufPrint(&buf, "x/{d}", .{i}), .{ .input_tokens = 1 }, 1);
    try std.testing.expectEqual(@as(usize, Ledger.max_rows), l.rows.items.len);
    try std.testing.expectEqualStrings(Ledger.other_models, l.rows.items[Ledger.max_rows - 1].model);
    try std.testing.expectEqual(@as(u64, 100), l.total().row.usage.input_tokens);
}
