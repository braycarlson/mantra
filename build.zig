const std = @import("std");

const assert = std.debug.assert;

const Artifact = struct {
    name: []const u8,
    root: []const u8,
};

const Context = struct {
    builder: *std.Build,
    filters: []const []const u8,
    optimize: std.lang.Optimize,
    steps: Steps,
    target: std.Build.ResolvedTarget,
};

const Steps = struct {
    check: *std.Build.Step,
    continuous_integration: *std.Build.Step,
    examples: *std.Build.Step,
    fuzz: *std.Build.Step,
    fuzz_build: *std.Build.Step,
    fuzz_smoke: *std.Build.Step,
    test_all: *std.Build.Step,
    test_fake: *std.Build.Step,
    test_format: *std.Build.Step,
    test_linux: *std.Build.Step,
    test_live: *std.Build.Step,
    test_unit: *std.Build.Step,
    test_windows: *std.Build.Step,
};

const artifact_examples = [_]Artifact{
    .{ .name = "devices", .root = "examples/devices.zig" },
};

const artifact_fake_tests: Artifact = .{ .name = "fake_tests", .root = "src/fake_tests.zig" };
const artifact_fuzz: Artifact = .{ .name = "fuzz", .root = "src/fuzz_tests.zig" };
const artifact_linux_tests: Artifact = .{ .name = "linux_tests", .root = "src/linux_tests.zig" };
const artifact_live_tests: Artifact = .{ .name = "live_tests", .root = "src/live_tests.zig" };
const artifact_unit_tests: Artifact = .{ .name = "unit_tests", .root = "src/unit_tests.zig" };

const artifact_windows_tests: Artifact = .{
    .name = "windows_tests",
    .root = "src/windows_tests.zig",
};

const format_paths = [_][]const u8{ "build.zig", "examples", "src" };
const module_root = "src/mantra.zig";

const supported_targets = [_]std.Target.Query{
    .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .gnu },
    .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu },
};

const windows_libraries = [_][]const u8{ "kernel32", "ole32" };

comptime {
    assert(artifact_examples.len == 1);
    assert(format_paths.len == 3);
    assert(supported_targets.len == 2);
    assert(windows_libraries.len == 2);
}

pub fn build(builder: *std.Build) void {
    assert(builder.graph.host.result.ptrBitWidth() == 64);

    const filters = builder.option(
        []const []const u8,
        "test-filter",
        "Skip tests that do not match any filter",
    ) orelse &.{};

    const context = Context{
        .builder = builder,
        .filters = filters,
        .optimize = builder.standardOptimizeOption(.{ .preferred_optimize_mode = null }),
        .steps = steps_declare(builder),
        .target = builder.standardTargetOptions(.{ .whitelist = null, .default_target = .{} }),
    };

    const mantra = builder.addModule("mantra", .{
        .root_source_file = builder.path(module_root),
        .target = context.target,
        .optimize = context.optimize,
    });

    link_platform(mantra, context.target);

    add_check(&context);
    add_examples(&context);
    add_fake_tests(&context);
    add_format(&context);
    add_fuzz(&context);
    add_linux_tests(&context);
    add_live_tests(&context);
    add_unit_tests(&context);
    add_windows_tests(&context);

    context.steps.continuous_integration.dependOn(context.steps.check);
    context.steps.continuous_integration.dependOn(context.steps.fuzz_smoke);
    context.steps.continuous_integration.dependOn(context.steps.test_all);
}

fn steps_declare(builder: *std.Build) Steps {
    assert(builder.graph.host.result.ptrBitWidth() == 64);

    const result = Steps{
        .check = builder.step("check", "Compile every artifact for Linux and Windows"),
        .continuous_integration = builder.step("ci", "Run every check, test, and fuzz smoke"),
        .examples = builder.step("examples", "Build every example"),
        .fuzz = builder.step("fuzz", "Run a fuzzer: zig build fuzz -- <fuzzer> [seed] [events]"),
        .fuzz_build = builder.step("fuzz:build", "Compile the fuzzers without running them"),
        .fuzz_smoke = builder.step("fuzz:smoke", "Run every fuzzer briefly with a fixed seed"),
        .test_all = builder.step("test", "Run every test suite and the format check"),
        .test_fake = builder.step("test:fake", "Run the end to end tests against the fake backend"),
        .test_format = builder.step("test:fmt", "Check that every source file is formatted"),
        .test_linux = builder.step("test:linux", "Run the Linux backend tests on a Linux host"),
        .test_live = builder.step(
            "test:live",
            "Load a null sink and stream through it on the session sound server",
        ),
        .test_unit = builder.step("test:unit", "Run the unit tests and the tidy check"),
        .test_windows = builder.step(
            "test:windows",
            "Run the Windows backend tests on a Windows host",
        ),
    };

    assert(result.check != result.test_all);
    assert(result.fuzz != result.fuzz_smoke);

    return result;
}

fn module(
    context: *const Context,
    target: std.Build.ResolvedTarget,
    root: []const u8,
) *std.Build.Module {
    assert(target.result.ptrBitWidth() == 64);
    assert(std.mem.endsWith(u8, root, ".zig"));

    const result = context.builder.createModule(.{
        .root_source_file = context.builder.path(root),
        .target = target,
        .optimize = context.optimize,
    });

    link_platform(result, target);

    return result;
}

fn link_platform(root_module: *std.Build.Module, target: std.Build.ResolvedTarget) void {
    assert(root_module.resolved_target != null);
    assert(root_module.resolved_target.?.result.os.tag == target.result.os.tag);

    if (target.result.os.tag != .windows) return;

    for (windows_libraries) |library| {
        root_module.linkSystemLibrary(library, .{ .use_pkg_config = .no });
    }
}

fn executable(
    context: *const Context,
    target: std.Build.ResolvedTarget,
    artifact: *const Artifact,
) *std.Build.Step.Compile {
    assert(target.result.ptrBitWidth() == 64);
    assert(std.mem.startsWith(u8, artifact.root, "src/"));

    return context.builder.addExecutable(.{
        .name = artifact.name,
        .root_module = module(context, target, artifact.root),
    });
}

fn example(
    context: *const Context,
    target: std.Build.ResolvedTarget,
    artifact: *const Artifact,
) *std.Build.Step.Compile {
    assert(target.result.ptrBitWidth() == 64);
    assert(std.mem.startsWith(u8, artifact.root, "examples/"));

    return context.builder.addExecutable(.{
        .name = artifact.name,
        .root_module = context.builder.createModule(.{
            .root_source_file = context.builder.path(artifact.root),
            .target = target,
            .optimize = context.optimize,
            .imports = &.{.{ .name = "mantra", .module = module(context, target, module_root) }},
        }),
    });
}

fn tests(
    context: *const Context,
    target: std.Build.ResolvedTarget,
    artifact: *const Artifact,
) *std.Build.Step.Compile {
    assert(target.result.ptrBitWidth() == 64);
    assert(context.filters.len < 64);
    assert(std.mem.endsWith(u8, artifact.root, "_tests.zig"));

    return context.builder.addTest(.{
        .name = artifact.name,
        .root_module = module(context, target, artifact.root),
        .filters = context.filters,
    });
}

fn add_check(context: *const Context) void {
    assert(supported_targets.len > 0);
    assert(context.steps.check != context.steps.test_all);

    for (supported_targets) |query| {
        const resolved = context.builder.resolveTargetQuery(query);

        for (&artifact_examples) |*artifact| {
            context.steps.check.dependOn(&example(context, resolved, artifact).step);
        }

        context.steps.check.dependOn(&executable(context, resolved, &artifact_fuzz).step);
        context.steps.check.dependOn(&tests(context, resolved, &artifact_fake_tests).step);
        context.steps.check.dependOn(&tests(context, resolved, &artifact_unit_tests).step);

        if (resolved.result.os.tag == .windows) {
            context.steps.check.dependOn(&tests(context, resolved, &artifact_windows_tests).step);
        } else {
            context.steps.check.dependOn(&tests(context, resolved, &artifact_linux_tests).step);
            context.steps.check.dependOn(&tests(context, resolved, &artifact_live_tests).step);
        }
    }
}

fn add_examples(context: *const Context) void {
    assert(context.steps.examples != context.steps.check);
    assert(artifact_examples.len > 0);

    const builder = context.builder;

    for (&artifact_examples) |*artifact| {
        const program = example(context, context.target, artifact);
        const install = builder.addInstallArtifact(program, .{});
        const run = builder.addRunArtifact(program);
        const description = builder.fmt("Run the {s} example", .{artifact.name});
        const step = builder.step(builder.fmt("run-{s}", .{artifact.name}), description);

        run.step.dependOn(&install.step);
        step.dependOn(&run.step);

        context.steps.examples.dependOn(&install.step);
    }
}

fn add_fake_tests(context: *const Context) void {
    assert(context.steps.test_fake != context.steps.test_all);
    assert(artifact_fake_tests.root.len > 0);

    const suite = tests(context, context.builder.graph.host, &artifact_fake_tests);
    const run = context.builder.addRunArtifact(suite);

    run.setCwd(context.builder.path("."));

    context.steps.test_fake.dependOn(&run.step);
    context.steps.test_all.dependOn(&run.step);
}

fn add_format(context: *const Context) void {
    assert(format_paths.len > 0);
    assert(context.steps.test_format != context.steps.test_all);

    const format = context.builder.addFmt(.{
        .paths = context.builder.pathList(&format_paths),
        .check = true,
    });

    context.steps.test_format.dependOn(&format.step);
    context.steps.test_all.dependOn(&format.step);
}

fn add_fuzz(context: *const Context) void {
    assert(context.steps.fuzz != context.steps.fuzz_smoke);
    assert(artifact_fuzz.root.len > 0);

    const fuzz = executable(context, context.builder.graph.host, &artifact_fuzz);
    const fuzz_run = context.builder.addRunArtifact(fuzz);
    const fuzz_smoke = context.builder.addRunArtifact(fuzz);

    const fuzz_install = context.builder.addInstallArtifact(fuzz, .{
        .dest_dir = .default,
        .pdb_dir = .default,
        .compiler_rt_dyn_lib_dir = .default,
        .h_dir = .default,
        .implib_dir = .default,
        .dylib_symlinks = null,
        .dest_sub_path = null,
    });

    fuzz_run.setCwd(context.builder.path("."));
    fuzz_run.addPassthruArgs();
    fuzz_smoke.setCwd(context.builder.path("."));
    fuzz_smoke.addArg("smoke");

    context.steps.fuzz.dependOn(&fuzz_run.step);
    context.steps.fuzz_build.dependOn(&fuzz_install.step);
    context.steps.fuzz_smoke.dependOn(&fuzz_smoke.step);
}

fn add_linux_tests(context: *const Context) void {
    assert(context.steps.test_linux != context.steps.test_all);
    assert(artifact_linux_tests.root.len > 0);

    const host = context.builder.graph.host;

    if (host.result.os.tag != .linux) return;

    const suite = tests(context, host, &artifact_linux_tests);
    const run = context.builder.addRunArtifact(suite);

    run.setCwd(context.builder.path("."));
    run.has_side_effects = true;

    context.steps.test_linux.dependOn(&run.step);
    context.steps.test_all.dependOn(&run.step);
}

fn add_live_tests(context: *const Context) void {
    assert(context.steps.test_live != context.steps.test_all);
    assert(artifact_live_tests.root.len > 0);

    const host = context.builder.graph.host;

    if (host.result.os.tag != .linux) return;

    const suite = tests(context, host, &artifact_live_tests);
    const run = context.builder.addRunArtifact(suite);

    run.setCwd(context.builder.path("."));
    run.has_side_effects = true;

    context.steps.test_live.dependOn(&run.step);
}

fn add_unit_tests(context: *const Context) void {
    assert(context.steps.test_unit != context.steps.test_all);
    assert(artifact_unit_tests.root.len > 0);

    const suite = tests(context, context.builder.graph.host, &artifact_unit_tests);
    const run = context.builder.addRunArtifact(suite);

    run.setCwd(context.builder.path("."));
    run.has_side_effects = true;

    context.steps.test_unit.dependOn(&run.step);
    context.steps.test_all.dependOn(&run.step);
}

fn add_windows_tests(context: *const Context) void {
    assert(context.steps.test_windows != context.steps.test_all);
    assert(artifact_windows_tests.root.len > 0);

    const host = context.builder.graph.host;

    if (host.result.os.tag != .windows) return;

    const suite = tests(context, host, &artifact_windows_tests);
    const run = context.builder.addRunArtifact(suite);

    run.setCwd(context.builder.path("."));
    run.has_side_effects = true;

    context.steps.test_windows.dependOn(&run.step);
    context.steps.test_all.dependOn(&run.step);
}
