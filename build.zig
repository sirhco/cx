const std = @import("std");

const fuzz_registry_path = "tests/fuzz/targets.json";
const fuzz_corpus_dir = "tests/fuzz/corpus";
const max_fuzz_input_bytes = 1 << 20;

const FuzzTarget = struct { name: []const u8, module: []const u8, @"test": []const u8, iterations: u64 };
const FuzzRegistry = struct { targets: []const FuzzTarget };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const options = b.addOptions();
    options.addOption([]const u8, "version", "0.1.0");
    options.addOption(?[]const u8, "google_cloud_client_id", b.option([]const u8, "google-cloud-client-id", "OAuth client id for cx auth login google-cloud"));
    options.addOption(?[]const u8, "google_cloud_client_secret", b.option([]const u8, "google-cloud-client-secret", "OAuth client secret for cx auth login google-cloud"));

    options.addOption(?[]const u8, "chatgpt_client_id", b.option([]const u8, "chatgpt-client-id", "OAuth client id for cx auth login chatgpt"));
    options.addOption(?[]const u8, "copilot_client_id", b.option([]const u8, "copilot-client-id", "OAuth client id for cx auth login copilot"));

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = optimize != .debug,
    });
    exe_mod.addOptions("build_options", options);
    const exe = b.addExecutable(.{ .name = "cx", .root_module = exe_mod });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run cx").dependOn(&run_cmd.step);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/all_tests.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_mod.addOptions("build_options", options);

    const fuzz_target = b.option([]const u8, "fuzz-target", "Run only this fuzz target");
    const fuzz_input = b.option([]const u8, "fuzz-input", "Extra saved input for -Dfuzz-target (fuzz:repro)");
    const registry = readFuzzRegistry(b);
    const corpus_opts = b.addOptions();
    for (registry.targets) |t| {
        var inputs = readFuzzInputs(b, t.name);
        if (fuzz_input) |path| if (fuzz_target != null and std.mem.eql(u8, fuzz_target.?, t.name)) {
            b.dependOnFileContents(.{ .cwd_relative = path });
            const extra = b.root.root_dir.handle.readFileAlloc(b.graph.io, b.pathJoin(&.{ b.root.sub_path, path }), b.allocator, .limited(max_fuzz_input_bytes)) catch |e|
                std.process.fatal("cannot read -Dfuzz-input {s}: {t}", .{ path, e });
            inputs = std.mem.concat(b.allocator, []const u8, &.{ inputs, &.{extra} }) catch @panic("OOM");
        };
        corpus_opts.addOption([]const []const u8, t.name, inputs);
    }
    const fuzz_corpus = corpus_opts.createModule();
    const fuzz_seed = b.createModule(.{ .root_source_file = b.path("src/fuzz_seed.zig"), .target = target, .optimize = optimize });
    const fixtures = b.createModule(.{ .root_source_file = b.path("tests/fixtures/fixtures.zig"), .target = target, .optimize = optimize });
    const pty = b.createModule(.{ .root_source_file = b.path("tests/e2e/pty.zig"), .target = target, .optimize = optimize });
    const vt = b.createModule(.{ .root_source_file = b.path("tests/e2e/vt.zig"), .target = target, .optimize = optimize });
    // The fake MCP server (M3a): built for tests, never installed. Every module that can load
    // `src/mcp/` gets its path, as Zig resolves the imports of test blocks too.
    const fake_mcp = b.addExecutable(.{ .name = "fake_mcp", .root_module = b.createModule(.{ .root_source_file = b.path("tests/fake_mcp/fake_mcp.zig"), .target = target, .optimize = optimize }) });
    const mcp_test_opts = b.addOptions();
    mcp_test_opts.addOptionPath("fake_mcp_path", fake_mcp.getEmittedBin());
    // The fake language server (M4a R28), the same way.
    const fake_lsp = b.addExecutable(.{ .name = "fake_lsp", .root_module = b.createModule(.{ .root_source_file = b.path("tests/fake_lsp/fake_lsp.zig"), .target = target, .optimize = optimize }) });
    mcp_test_opts.addOptionPath("fake_lsp_path", fake_lsp.getEmittedBin());
    const mcp_test_options = mcp_test_opts.createModule();
    // The exe never runs a test block: an empty path, so `zig build` (and a release build)
    // never compiles the fake server.
    const mcp_exe_opts = b.addOptions();
    mcp_exe_opts.addOption([]const u8, "fake_mcp_path", "");
    mcp_exe_opts.addOption([]const u8, "fake_lsp_path", "");
    const mcp_exe_options = mcp_exe_opts.createModule();
    for ([_]*std.Build.Module{ exe_mod, test_mod }) |m| {
        m.addImport("fuzz_corpus", fuzz_corpus);
        m.addImport("fuzz_seed", fuzz_seed);
        m.addImport("fixtures", fixtures);
        m.addImport("pty", pty);
        m.addImport("vt", vt);
    }
    exe_mod.addImport("mcp_test_options", mcp_exe_options);
    test_mod.addImport("mcp_test_options", mcp_test_options);

    const schema_mod = b.createModule(.{ .root_source_file = b.path("src/config/schema_main.zig"), .target = b.graph.host, .optimize = .debug });
    const schema_exe = b.addExecutable(.{ .name = "cx-schema", .root_module = schema_mod });
    const run_schema = b.addRunArtifact(schema_exe);
    run_schema.addPassthruArgs();
    run_schema.setCwd(b.path("."));
    b.step("schema", "Generate (or --check) schema/config.json").dependOn(&run_schema.step);

    // C1 R4: the startup timer of scripts/bench-startup.sh when hyperfine is missing. Built for
    // the host, fast, and installed by this step only: it runs nothing.
    const bench_mod = b.createModule(.{ .root_source_file = b.path("scripts/bench_startup.zig"), .target = b.graph.host, .optimize = .fast });
    const bench_exe = b.addExecutable(.{ .name = "cx-bench-startup", .root_module = bench_mod });
    b.step("bench-startup", "Build the startup timer as zig-out/bin/cx-bench-startup").dependOn(&b.addInstallArtifact(bench_exe, .{}).step);

    const test_filter = b.option([]const u8, "test-filter", "Run only unit or e2e tests whose name contains this text, every time");
    const unit_tests = b.addTest(.{ .root_module = test_mod, .test_runner = testRunner(b), .filters = if (test_filter) |f| b.allocator.dupe([]const u8, &.{f}) catch @panic("OOM") else &.{} });
    const test_step = b.step("test", "Run unit tests");
    const run_unit = b.addRunArtifact(unit_tests);
    // A filtered run is for repeating a test; never answer it from the cache.
    run_unit.has_side_effects = test_filter != null;
    // Paths that the build hands to tests (`mcp_test_options`) are relative to the build root.
    run_unit.setCwd(b.path("."));
    test_step.dependOn(&run_unit.step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "fuzz_seed", .root_module = fuzz_seed })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "vt", .root_module = vt })).step);

    const fuzz_mod = b.createModule(.{ .root_source_file = b.path("src/fuzz_targets.zig"), .target = target, .optimize = optimize });
    fuzz_mod.addOptions("build_options", options);
    fuzz_mod.addImport("fuzz_corpus", fuzz_corpus);
    fuzz_mod.addImport("fuzz_seed", fuzz_seed);
    fuzz_mod.addImport("fixtures", fixtures);
    fuzz_mod.addImport("mcp_test_options", mcp_test_options);
    var filters: std.ArrayList([]const u8) = .empty;
    for (registry.targets) |t| {
        if (fuzz_target) |only| if (!std.mem.eql(u8, only, t.name)) continue;
        filters.append(b.allocator, t.@"test") catch @panic("OOM");
    }
    const fuzz_step = b.step("fuzz", "Replay saved fuzz inputs; add --fuzz=N to search N new inputs");
    if (fuzz_target != null and filters.items.len == 0) {
        fuzz_step.dependOn(&b.addFail(b.fmt("unknown fuzz target '{s}'", .{fuzz_target.?})).step);
    } else if (filters.items.len > 0) {
        const fuzz_tests = b.addTest(.{ .name = "fuzz", .root_module = fuzz_mod, .filters = filters.items, .use_llvm = true });
        fuzz_step.dependOn(&b.addRunArtifact(fuzz_tests).step);
    }

    const e2e_step = b.step("e2e", "End-to-end tests against the built binary");
    if (fileExists(b, "tests/e2e/e2e.zig")) {
        const e2e_mod = b.createModule(.{ .root_source_file = b.path("tests/e2e/e2e.zig"), .target = target, .optimize = optimize });
        e2e_mod.addImport("pty", pty);
        e2e_mod.addImport("vt", vt);
        e2e_mod.addImport("mcp_test_options", mcp_test_options);
        e2e_mod.addImport("width", b.createModule(.{ .root_source_file = b.path("src/ui/width.zig"), .target = target, .optimize = optimize }));
        // C1 R2: `zig build e2e -Dtest-filter=<text>` repeats one test; `has_side_effects` below
        // already keeps every e2e run out of the cache.
        const e2e_tests = b.addTest(.{ .root_module = e2e_mod, .filters = if (test_filter) |f| b.allocator.dupe([]const u8, &.{f}) catch @panic("OOM") else &.{} });
        const run_e2e = b.addRunArtifact(e2e_tests);
        run_e2e.step.dependOn(b.getInstallStep());
        run_e2e.has_side_effects = true; // always rerun; reads CX_BIN set by the Taskfile
        run_e2e.setCwd(b.path(".")); // the R33 test reads docs/ and README.md, as `run_schema` does

        e2e_step.dependOn(&run_e2e.step);
    } else e2e_step.dependOn(&b.addSystemCommand(&.{ "echo", "no e2e tests" }).step);

    const smoke_step = b.step("smoke", "Live provider round-trips (opt-in via CX_SMOKE_*)");
    if (fileExists(b, "tests/smoke_root.zig")) {
        const smoke_mod = b.createModule(.{ .root_source_file = b.path("tests/smoke_root.zig"), .target = target, .optimize = optimize });
        // ML: the Copilot model-list check compares against cx's built-in rows. `model_table.zig`
        // imports nothing, so it can be a module of its own here (`models.zig` cannot: it
        // imports `../shared/shared.zig`).
        smoke_mod.addImport("cx_models", b.createModule(.{ .root_source_file = b.path("src/gateway/model_table.zig"), .target = target, .optimize = optimize }));
        const run_smoke = b.addRunArtifact(b.addTest(.{ .root_module = smoke_mod }));
        run_smoke.step.dependOn(b.getInstallStep());
        run_smoke.has_side_effects = true;

        smoke_step.dependOn(&run_smoke.step);
    } else smoke_step.dependOn(&b.addSystemCommand(&.{ "echo", "skipped" }).step);
}

/// Zig's own test runner, with the `std.debug` I/O of `src/shared/debug_io.zig`: only the root
/// file of a program can set that, and in a test it is the runner.
fn testRunner(b: *std.Build) std.Build.Step.Compile.TestRunner {
    const files = b.addWriteFiles();
    _ = files.addCopyFile(std.Build.LazyPath.zig_lib.path(b, "compiler/test_runner.zig"), "std_runner.zig");
    _ = files.addCopyFile(b.path("src/shared/debug_io.zig"), "debug_io.zig");
    return .{ .mode = .server, .path = files.add("runner.zig",
        \\const std_runner = @import("std_runner.zig");
        \\pub const main = std_runner.main;
        \\pub const std_options = std_runner.std_options;
        \\pub const fuzz = std_runner.fuzz;
        \\pub const std_options_debug_io = @import("debug_io.zig").io;
        \\
    ) };
}

fn fileExists(b: *std.Build, path: []const u8) bool {
    // The configure cache does not track access(): watch the entries of the
    // deepest existing ancestor directory so creating the file (or its parent
    // folder) reruns configure.
    var dir = std.fs.path.dirname(path);
    while (dir) |d| : (dir = std.fs.path.dirname(d)) {
        b.root.root_dir.handle.access(b.graph.io, b.pathJoin(&.{ b.root.sub_path, d }), .{}) catch continue;
        b.dependOnDirectoryContents(b.path(d));
        break;
    } else b.dependOnDirectoryContents(b.path("."));
    b.root.root_dir.handle.access(b.graph.io, b.pathJoin(&.{ b.root.sub_path, path }), .{}) catch return false;
    return true;
}

fn readFuzzRegistry(b: *std.Build) FuzzRegistry {
    b.dependOnFileContents(b.path(fuzz_registry_path));
    // The configure cache tracks file contents, not new files: without these
    // a seed or reproducer added to a corpus folder would not be replayed.
    b.dependOnDirectoryContents(b.path(fuzz_corpus_dir));
    const bytes = b.root.root_dir.handle.readFileAlloc(b.graph.io, b.pathJoin(&.{ b.root.sub_path, fuzz_registry_path }), b.allocator, .limited(max_fuzz_input_bytes)) catch |e|
        std.process.fatal("could not read {s}: {t}", .{ fuzz_registry_path, e });
    const reg = std.json.parseFromSliceLeaky(FuzzRegistry, b.allocator, bytes, .{}) catch |e|
        std.process.fatal("{s} is not a valid fuzz registry: {t}", .{ fuzz_registry_path, e });
    for (reg.targets, 0..) |t, i| for (reg.targets[0..i]) |prev| if (std.mem.eql(u8, prev.name, t.name))
        std.process.fatal("fuzz target '{s}' listed twice", .{t.name});
    return reg;
}

fn readFuzzInputs(b: *std.Build, name: []const u8) []const []const u8 {
    const io = b.graph.io;
    const folder = b.pathJoin(&.{ fuzz_corpus_dir, name });
    var dir = b.root.root_dir.handle.openDir(io, b.pathJoin(&.{ b.root.sub_path, folder }), .{ .iterate = true }) catch |e| switch (e) {
        error.FileNotFound => return &.{},
        else => std.process.fatal("could not open {s}: {t}", .{ folder, e }),
    };
    defer dir.close(io);
    b.dependOnDirectoryContents(b.path(folder));
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch |e| std.process.fatal("list {s}: {t}", .{ folder, e })) |entry| {
        if (entry.name[0] == '.' or entry.kind != .file) continue;
        names.append(b.allocator, b.dupe(entry.name)) catch @panic("OOM");
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, l: []const u8, r: []const u8) bool {
            return std.mem.lessThan(u8, l, r);
        }
    }.lt);
    const out = b.allocator.alloc([]const u8, names.items.len) catch @panic("OOM");
    for (names.items, out) |n, *o| {
        b.dependOnFileContents(b.path(b.pathJoin(&.{ folder, n })));
        o.* = dir.readFileAlloc(io, n, b.allocator, .limited(max_fuzz_input_bytes)) catch |e|
            std.process.fatal("read {s}/{s}: {t}", .{ folder, n, e });
    }
    return out;
}
