const std = @import("std");

/// Targets `zig build check` type-checks: the hosts znfsd runs on (Linux
/// and macOS, each on x86_64 and aarch64), Linux with both C libraries.
/// Windows and Android are no hosts of znfsd's (Windows is a client).
const check_targets = [_][]const u8{
    "aarch64-macos",
    "x86_64-macos",
    "aarch64-linux-musl",
    "x86_64-linux-musl",
    "aarch64-linux-gnu",
    "x86_64-linux-gnu",
};

/// libnfsd's module, znfsd's executable, and znfst, the protocol test
/// client, with its self-tests, for one target.
const Artifacts = struct {
    libnfsd: *std.Build.Module,
    znfsd: *std.Build.Step.Compile,
    znfst: *std.Build.Step.Compile,
    /// znfst's self-tests: their root module.
    torture_tests: *std.Build.Module,
};

fn artifacts(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, build_options: *std.Build.Module) Artifacts {
    const libnfsd = b.createModule(.{
        .root_source_file = b.path("src/libnfsd/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const znfsd = b.addExecutable(.{
        .name = "znfsd",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/znfsd/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "libnfsd", .module = libnfsd },
                .{ .name = "build_options", .module = build_options },
            },
        }),
    });
    // For config.zig's test that the example parses.
    znfsd.root_module.addAnonymousImport("example_config", .{ .root_source_file = b.path("examples/znfsd.conf") });
    // znfst (test/torture) sees libnfsd only through its wire module, XDR
    // and RPC; Zig keeps its files from importing outside test/torture.
    const wire = b.createModule(.{ .root_source_file = b.path("src/libnfsd/wire.zig") });
    const znfst = b.addExecutable(.{
        .name = "znfst",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/torture/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "wire", .module = wire },
                .{ .name = "build_options", .module = build_options },
            },
        }),
    });
    // Its self-tests serve libnfsd in-process, so there `wire` is libnfsd
    // itself, whose `xdr` and `rpc` are the same files.
    const torture_tests = b.createModule(.{
        .root_source_file = b.path("test/torture/selftest.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "wire", .module = libnfsd },
            .{ .name = "libnfsd", .module = libnfsd },
            .{ .name = "build_options", .module = build_options },
        },
    });
    return .{ .libnfsd = libnfsd, .znfsd = znfsd, .znfst = znfst, .torture_tests = torture_tests };
}

/// locker (tools/locktest), a client-side tool for timing blocked locks'
/// grants: it runs in client VMs, so it builds for any client target.
fn locker(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    return b.addExecutable(.{
        .name = "locker",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/locktest/locker.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
}

/// The guest tools (tools/perf, tools/crash, test/interop): each a role's
/// commands, run as root in Linux VMs and containers, sharing
/// tools/guest.zig. `set` is the build step that installs it.
const GuestSet = enum { perf, crash, interop };

const guest_tools = [_]struct { name: []const u8, path: []const u8, set: GuestSet }{
    .{ .name = "perf-server", .path = "tools/perf/server.zig", .set = .perf },
    .{ .name = "perf-client", .path = "tools/perf/client.zig", .set = .perf },
    .{ .name = "crash-server", .path = "tools/crash/server.zig", .set = .crash },
    .{ .name = "crash-client", .path = "tools/crash/client.zig", .set = .crash },
    .{ .name = "interop", .path = "test/interop/interop.zig", .set = .interop },
};

fn guestModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("tools/guest.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
}

fn guestTool(b: *std.Build, tool: @TypeOf(guest_tools[0]), target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Step.Compile {
    const shared = guestModule(b, target, optimize);
    return b.addExecutable(.{
        .name = tool.name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(tool.path),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "guest", .module = shared }},
        }),
    });
}

/// The process tests (test/process): the built znfsd, run unprivileged as
/// processes of their own, calling it with znfst's client. `znfsd` is the
/// binary they run; null for `check`, which only type-checks them.
fn processTests(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, znfsd: ?std.Build.LazyPath, filters: []const []const u8) *std.Build.Step.Compile {
    const options = b.addOptions();
    if (znfsd) |path| options.addOptionPath("znfsd", path) else options.addOption([]const u8, "znfsd", "");
    const client = b.createModule(.{
        .root_source_file = b.path("test/torture/client.zig"),
        .imports = &.{.{ .name = "wire", .module = b.createModule(.{ .root_source_file = b.path("src/libnfsd/wire.zig") }) }},
    });
    return b.addTest(.{
        .name = "process-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/process/process.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "client", .module = client },
                .{ .name = "process_options", .module = options.createModule() },
            },
        }),
        .filters = filters,
    });
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The version has one source, build.zig.zon; znfsd and znfst read it
    // as @import("build_options").version.
    const options = b.addOptions();
    options.addOption([]const u8, "version", @import("build.zig.zon").version);
    const build_options = options.createModule();

    const main = artifacts(b, target, optimize, build_options);
    // Embedders import libnfsd by name.
    b.modules.put(b.graph.arena, "libnfsd", main.libnfsd) catch @panic("OOM");
    b.installArtifact(main.znfsd);

    const run = b.addRunArtifact(main.znfsd);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Run znfsd").dependOn(&run.step);

    b.step("torture", "Build znfst, the protocol test client").dependOn(&b.addInstallArtifact(main.znfst, .{}).step);

    b.step("locktest", "Build locker, the fcntl lock holder for grant timing (tools/locktest)").dependOn(&b.addInstallArtifact(locker(b, target, optimize), .{}).step);

    const perf_step = b.step("perf", "Build perf-server and perf-client, the performance baseline's guest tools (tools/perf)");
    const crash_step = b.step("crash", "Build crash-server and crash-client, the crash-consistency audit's guest tools (tools/crash)");
    const interop_step = b.step("interop", "Build interop, the interoperability tests (test/interop)");
    for (guest_tools) |tool| {
        const step = switch (tool.set) {
            .perf => perf_step,
            .crash => crash_step,
            .interop => interop_step,
        };
        step.dependOn(&b.addInstallArtifact(guestTool(b, tool, target, optimize), .{}).step);
    }

    const test_step = b.step("test", "Run unit tests");
    const filters = b.option([]const []const u8, "test-filter", "Run only tests whose names contain this (repeatable)") orelse &.{};
    for ([_]*std.Build.Module{ main.libnfsd, main.znfsd.root_module, main.torture_tests }) |module| {
        const tests = b.addTest(.{ .root_module = module, .filters = filters });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }
    // The guest tools' pure helpers (parsing, arithmetic), on the host.
    for (guest_tools) |tool| {
        const tests = b.addTest(.{ .root_module = guestTool(b, tool, target, optimize).root_module, .filters = filters });
        test_step.dependOn(&b.addRunArtifact(tests).step);
    }
    const guest_tests = b.addTest(.{ .root_module = guestModule(b, target, optimize), .filters = filters });
    test_step.dependOn(&b.addRunArtifact(guest_tests).step);

    // The built znfsd as a process of its own: signals, restarts, the
    // state file across them, and the descriptor limit.
    const process_tests = processTests(b, target, optimize, main.znfsd.getEmittedBin(), filters);
    const run_process = b.addRunArtifact(process_tests);
    // It runs znfsd, which the test binary's hash doesn't cover whole.
    run_process.has_side_effects = true;
    test_step.dependOn(&run_process.step);
    b.step("process", "Run the process tests: znfsd run unprivileged as processes of its own (test/process)").dependOn(&run_process.step);
    // The test binary, for running in a container (ZNFSD names the znfsd).
    b.step("process-build", "Install the process tests' binary as bin/process-test").dependOn(&b.addInstallArtifact(process_tests, .{}).step);

    // ARCHITECTURE.md's module dependencies, checked against the sources.
    const paths = b.addOptions();
    paths.addOptionPathUntracked("root", b.path("."));
    const layering = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/layering.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "paths", .module = paths.createModule() }},
        }),
        .filters = filters,
    });
    const run_layering = b.addRunArtifact(layering);
    // It reads the sources and ARCHITECTURE.md, which the compiler doesn't
    // see as its inputs.
    run_layering.has_side_effects = true;
    test_step.dependOn(&run_layering.step);

    // Compiles libnfsd, znfsd, and both test binaries for every host
    // target without emitting them (`-fno-emit-bin`, as nothing asks for
    // a binary), so a break on another OS shows from this one.
    const check_step = b.step("check", "Type-check libnfsd, znfsd, znfst, their tests, locker, and the guest tools (interop included) for every host target");
    for (check_targets) |triple| {
        const query = std.Target.Query.parse(.{ .arch_os_abi = triple }) catch @panic("bad check target");
        const each = artifacts(b, b.resolveTargetQuery(query), optimize, build_options);
        check_step.dependOn(&each.znfsd.step);
        check_step.dependOn(&each.znfst.step);
        check_step.dependOn(&locker(b, b.resolveTargetQuery(query), optimize).step);
        for (guest_tools) |tool| check_step.dependOn(&guestTool(b, tool, b.resolveTargetQuery(query), optimize).step);
        const process_check = processTests(b, b.resolveTargetQuery(query), optimize, null, &.{});
        process_check.name = b.fmt("process-test-{s}", .{triple});
        check_step.dependOn(&process_check.step);
        for ([_]*std.Build.Module{ each.libnfsd, each.znfsd.root_module, each.torture_tests }) |module| {
            check_step.dependOn(&b.addTest(.{ .root_module = module, .name = b.fmt("test-{s}", .{triple}) }).step);
        }
    }
}
