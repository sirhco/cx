//! ML R10, R11: the terminal UI's side of Copilot's model list (`runtime.copilot_list`). It
//! starts the list once loading is done, and looks at it on every loop iteration: the runtime
//! keeps the state, so a wake that came early is never lost. Here, not in `run.zig` and
//! `app.zig`, which are near the file size cap.
const std = @import("std");
const runtime = @import("../runtime/runtime.zig");
const gateway = @import("../gateway/gateway.zig");
const commands = @import("commands.zig");
const picker = @import("picker.zig");
const run = @import("run.zig");
const App = @import("app.zig").App;
const Ui = run.Ui;

/// R11: the dim line when the list could not be had.
pub const note_fmt = "could not get your Copilot model list ({s}); /model shows cx's built-in Copilot models";

/// What the UI keeps of the list (`Ui.copilot`).
pub const State = struct {
    /// The list was acted on (taken in, noted, or there was none): nothing more to do.
    settled: bool = false,
    /// Holds `app.catalog` once Copilot's rows are merged in. Freed by `deinit`, after the `App`.
    arena: ?std.heap.ArenaAllocator = null,
};

/// R8: right after loading. No I/O: the credential check runs on the list's own task. The wake is
/// MCP's (`Ui.wake` on the terminal); `shutdownServers` clears it before the terminal closes.
pub fn startCopilotList(ui: *Ui) void {
    const rt = ui.rt orelse return;
    rt.startCopilotList(.{ .ctx = &ui.tty, .f = Ui.wake });
}

/// R10, R11: on every loop iteration once loaded. The first time the list is in, `/model` gets
/// Copilot's rows, also a model list that is open; the first time it failed, one dim line.
pub fn pollCopilotList(ui: *Ui) !void {
    if (ui.copilot.settled) return;
    const rt = ui.rt orelse return;
    switch (rt.copilotList()) {
        .pending => {},
        .none => ui.copilot.settled = true,
        .failed => |reason| {
            ui.copilot.settled = true;
            try ui.app.noteFmt(note_fmt, .{reason}, .{ .fg = .gray });
        },
        .ready => |entries| {
            ui.copilot.settled = true;
            const base = ui.app.catalog orelse return;
            var arena = std.heap.ArenaAllocator.init(ui.o.gpa);
            // The config part again, from the config alone: no second credential check.
            const merged = mergeCopilot(arena.allocator(), base, entries, rt) catch |e| {
                arena.deinit();
                return e;
            };
            ui.copilot.arena = arena;
            ui.app.catalog = merged;
            ui.app.copilot = entries;
            try rebuildPicker(&ui.app);
        },
    }
}

fn mergeCopilot(a: std.mem.Allocator, base: []const []const u8, entries: []const gateway.copilot_models.Entry, rt: *const runtime.Runtime) error{OutOfMemory}![]const []const u8 {
    return runtime.model_list.withCopilot(a, base, entries, try runtime.model_list.configRefs(a, &rt.cfg));
}

/// Frees what `pollCopilotList` made; after `app.deinit`.
pub fn deinit(ui: *Ui) void {
    if (ui.copilot.arena) |*a| a.deinit();
    ui.copilot.arena = null;
}

/// R10: an open model list gets the new rows, with its filter, and its chosen row by label
/// (else the first).
fn rebuildPicker(app: *App) !void {
    const l = if (app.list) |*l| l else return;
    if (l.of != .models) return;
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const items = try commands.modelItems(a, app.model, app.catalog, app.copilot);
    var p = try picker.Picker.init(app.gpa, l.picker.title, items);
    errdefer p.deinit();
    const chosen = if (l.picker.selectedLabel()) |s| try a.dupe(u8, s) else null;
    try p.setFilter(l.picker.filter.items);
    if (chosen) |c| p.selectLabel(c);
    l.picker.deinit();
    l.picker = p;
    // Another row may be the chosen one now (as after a resize).
    l.seen = false;
}
