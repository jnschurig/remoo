const std = @import("std");
const zon = @import("build.zig.zon");

const cross_targets = [_]struct { name: []const u8, triple: []const u8 }{
    .{ .name = "linux-x86_64", .triple = "x86_64-linux-gnu.2.28" },
    .{ .name = "linux-aarch64", .triple = "aarch64-linux-gnu.2.28" },
    .{ .name = "macos-x86_64", .triple = "x86_64-macos" },
    .{ .name = "macos-aarch64", .triple = "aarch64-macos" },
    .{ .name = "windows-x86_64", .triple = "x86_64-windows.win10_rs4" },
    .{ .name = "windows-aarch64", .triple = "aarch64-windows.win10_rs4" },
};

pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = makeExe(b, target, optimize);
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run remoo").dependOn(&run_cmd.step);

    const testcore = makeTestCore(b, target, optimize);
    b.getInstallStep().dependOn(&b.addInstallArtifact(testcore, .{
        .dest_sub_path = testCoreFileName(b, target),
        .implib_dir = .disabled,
    }).step);

    const test_options = b.addOptions();
    test_options.addOptionPath("test_core_path", testcore.getEmittedBin());
    test_options.addOptionPath("testcore_rom", b.path("testdata/testcore.rom"));
    test_options.addOptionPath("sig_vector", b.path("testdata/sig/snes9x_libretro.so.sig"));
    test_options.addOptionPath("protocol_doc", b.path("docs/protocol.md"));
    test_options.addOptionPath("remoo_exe", exe.getEmittedBin());
    for ([_][]const u8{ "xrgb8888", "rgb565", "0rgb1555" }) |f| {
        test_options.addOptionPath(b.fmt("golden_{s}", .{f}), b.path(b.fmt("testdata/golden/testcore-{s}-f60.ppm", .{f})));
    }
    const update_goldens = b.option(bool, "update-goldens", "Rewrite renderer golden files that differ (the test still fails)") orelse false;
    test_options.addOption(bool, "update_goldens", update_goldens);
    test_options.addOption([]const u8, "golden_dir", try b.root.joinString(b.allocator, "testdata/golden"));
    const test_mod = makeModule(b, target, optimize, "src/main.zig");
    test_mod.addImport("test_options", test_options.createModule());
    test_mod.addImport("testcore_spec", b.createModule(.{ .root_source_file = b.path("testcore/spec.zig") }));
    const test_filters = b.option([]const []const u8, "test-filter", "Run only the tests whose names contain this (repeatable)") orelse &.{};
    test_mod.addImport("stock_runner", b.createModule(.{ .root_source_file = std.Build.LazyPath.zig_lib.path(b, "compiler/test_runner.zig") }));
    const tests = b.addTest(.{
        .root_module = test_mod,
        .filters = test_filters,
        .test_runner = .{ .path = b.path("scripts/test_runner.zig"), .mode = .server },
    });
    const check_tests = addCheckTests(b);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(check_tests);
    const default_shards = @min(8, @max(1, (std.Thread.getCpuCount() catch 2) / 2));
    const shards = b.option(usize, "test-shards", "Processes the unit tests are spread over (default: half the CPUs, at most 8)") orelse default_shards;
    if (shards == 0) return error.TestShardsIsZero;
    for (1..shards + 1) |i| {
        const run = b.addRunArtifact(tests);
        run.setName(b.fmt("run test shard {d}/{d}", .{ i, shards }));
        run.addArg(b.fmt("--shard={d}/{d}", .{ i, shards }));
        try addRenderGoldenInputs(b, run);
        if (update_goldens) run.has_side_effects = true;
        test_step.dependOn(&run.step);
    }
    b.step("test-bin", "Build the unit-test binary (for scripts/stress-tests.sh)").dependOn(
        &b.addInstallArtifact(tests, .{ .dest_sub_path = b.fmt("remoo-tests{s}", .{target.result.exeFileExt()}) }).step,
    );

    const cross_step = b.step("cross", "Build all six release targets");
    const cross_os_steps = [_]*std.Build.Step{
        b.step("cross-linux", "Build both Linux release targets"),
        b.step("cross-windows", "Build both Windows release targets"),
        b.step("cross-macos", "Build both macOS release targets (needs a macOS host)"),
    };
    for (cross_os_steps) |s| cross_step.dependOn(s);
    for (cross_targets) |ct| {
        const query = try std.Target.Query.parse(.{ .arch_os_abi = ct.triple });
        const cross_target = b.resolveTargetQuery(query);
        const os_step = cross_os_steps[
            switch (cross_target.result.os.tag) {
                .linux => 0,
                .windows => 1,
                .macos => 2,
                else => unreachable,
            }
        ];
        const cross_exe = makeExe(b, cross_target, optimize);
        const install = b.addInstallArtifact(cross_exe, .{
            .dest_dir = .{ .override = .{ .custom = ct.name } },
        });
        os_step.dependOn(&install.step);
        const install_core = b.addInstallArtifact(makeTestCore(b, cross_target, optimize), .{
            .dest_dir = .{ .override = .{ .custom = ct.name } },
            .dest_sub_path = testCoreFileName(b, cross_target),
            .implib_dir = .disabled,
            .pdb_dir = .disabled,
        });
        os_step.dependOn(&install_core.step);
    }

    addBench(b, target, check_tests);
    addLint(b);
}

fn addLint(b: *std.Build) void {
    const run = std.Build.Step.Run.create(b, "lint package");
    run.addFileArg(.zig_exe);
    run.addArgs(&.{ "build", "lint" });
    run.setCwd(b.path("lint"));
    run.has_side_effects = true;
    b.step("lint", "Run every linter (lint/, a package of its own)").dependOn(&run.step);
}

fn addCheckTests(b: *std.Build) *std.Build.Step {
    const exe = b.addExecutable(.{ .name = "check_tests", .root_module = b.createModule(.{
        .root_source_file = b.path("scripts/check_tests.zig"),
        .target = b.graph.host,
    }) });
    const run = b.addRunArtifact(exe);
    run.setCwd(b.path("."));
    run.addArgs(&.{ "src/main.zig", "bench/main.zig" });
    run.has_side_effects = true;
    const step = b.step("check-tests", "Check that every file with tests is imported by its test root");
    step.dependOn(&run.step);
    return step;
}

fn addBench(b: *std.Build, target: std.Build.ResolvedTarget, check_tests: *std.Build.Step) void {
    const optimize = b.option(std.lang.Optimize, "bench-optimize", "Optimize mode for remoo-bench (default fast)") orelse .fast;
    const exe = b.addExecutable(.{ .name = "remoo-bench", .root_module = benchModule(b, target, optimize) });
    b.step("bench", "Build remoo-bench (renderer, wake, control server, memory and delay benchmarks)").dependOn(&b.addInstallArtifact(exe, .{}).step);
    const wake = b.addRunArtifact(exe);
    wake.addArg("wake");
    wake.addPassthruArgs();
    b.step("bench-wake", "Run remoo-bench wake (deadline wake accuracy; pass options after --)").dependOn(&wake.step);

    const control = b.addRunArtifact(exe);
    control.addArg("control");
    control.addPassthruArgs();
    b.step("bench-control", "Run remoo-bench control (the control server's cost; pass options after --)").dependOn(&control.step);

    const memory = b.addRunArtifact(exe);
    memory.addArg("memory");
    memory.addPassthruArgs();
    b.step("bench-memory", "Run remoo-bench memory (reads by bus address; pass options after --)").dependOn(&memory.step);

    const delay = b.addRunArtifact(exe);
    delay.addArg("delay");
    delay.addPassthruArgs();
    b.step("bench-delay", "Run remoo-bench delay (key or gamepad press to drawn frame; pass options after --)").dependOn(&delay.step);

    const tests = b.addTest(.{ .root_module = benchModule(b, target, .debug) });
    const test_step = b.step("bench-test", "Run remoo-bench unit tests");
    test_step.dependOn(check_tests);
    test_step.dependOn(&b.addRunArtifact(tests).step);
}

fn benchModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Module {
    const options = b.addOptions();
    options.addOption([]const u8, "optimize", @tagName(optimize));
    options.addOptionPath("remoo_exe", makeExe(b, target, optimize).getEmittedBin());
    options.addOptionPath("test_core_path", makeTestCore(b, target, optimize).getEmittedBin());
    options.addOptionPath("testcore_rom", b.path("testdata/testcore.rom"));
    return b.createModule(.{
        .root_source_file = b.path("bench/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = target.result.os.tag != .windows,
        .imports = &.{
            .{ .name = "bench_options", .module = options.createModule() },
            .{ .name = "testcore_spec", .module = b.createModule(.{ .root_source_file = b.path("testcore/spec.zig") }) },
            .{ .name = "remoo", .module = makeModule(b, target, optimize, "src/lib.zig") },
        },
    });
}

fn makeExe(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Step.Compile {
    return b.addExecutable(.{ .name = "remoo", .root_module = makeModule(b, target, optimize, "src/main.zig") });
}

fn libretroModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Module {
    return b.addTranslateC(.{
        .root_source_file = b.path("vendor/libretro/libretro.h"),
        .target = target,
        .optimize = optimize,
    }).createModule();
}

fn makeTestCore(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Step.Compile {
    return b.addLibrary(.{
        .name = "remoo_test_libretro",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("testcore/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "libretro", .module = libretroModule(b, target, optimize) }},
        }),
    });
}

fn testCoreFileName(b: *std.Build, target: std.Build.ResolvedTarget) []const u8 {
    return b.fmt("remoo_test_libretro{s}", .{target.result.dynamicLibSuffix()});
}

fn makeModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    root: []const u8,
) *std.Build.Module {
    const options = b.addOptions();
    options.addOption([]const u8, "version", zon.version);

    const mod = b.createModule(.{
        .root_source_file = b.path(root),
        .target = target,
        .optimize = optimize,
        .link_libc = target.result.os.tag != .windows,
        .imports = &.{
            .{ .name = "build_options", .module = options.createModule() },
            .{ .name = "libretro", .module = libretroModule(b, target, optimize) },
        },
    });

    mod.addIncludePath(b.path("vendor/stb_sprintf"));
    mod.addCSourceFile(.{ .file = b.path("src/libretro/core_log.c"), .flags = &.{"-std=c99"} });
    mod.linkLibrary(miniaudio(b, target, optimize));
    mod.linkLibrary(lua(b, target, optimize));
    mod.linkLibrary(sdl3(b, target, optimize));
    if (target.result.os.tag == .macos) if (macSdk(b, target)) |sdk| addMacFrameworks(b, mod, sdk);
    return mod;
}

const lua_sources = [_][]const u8{
    "lapi.c",    "lauxlib.c",  "lbaselib.c", "lcode.c",    "lcorolib.c", "lctype.c",
    "ldblib.c",  "ldebug.c",   "ldo.c",      "ldump.c",    "lfunc.c",    "lgc.c",
    "linit.c",   "liolib.c",   "llex.c",     "lmathlib.c", "lmem.c",     "loadlib.c",
    "lobject.c", "lopcodes.c", "loslib.c",   "lparser.c",  "lstate.c",   "lstring.c",
    "lstrlib.c", "ltable.c",   "ltablib.c",  "ltm.c",      "lundump.c",  "lutf8lib.c",
    "lvm.c",     "lzio.c",
};

var static_libs: std.StringHashMapUnmanaged(*std.Build.Step.Compile) = .empty;

fn cachedLib(
    b: *std.Build,
    name: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    make: *const fn (*std.Build, std.Build.ResolvedTarget, std.lang.Optimize) *std.Build.Step.Compile,
) *std.Build.Step.Compile {
    const triple = target.result.zigTriple(b.allocator) catch @panic("OOM");
    const cpu = target.result.cpu;
    const features: []const u8 = std.mem.asBytes(&cpu.features.ints);
    const key = b.fmt("{s}/{s}/{s}/{x}/{s}", .{ name, triple, cpu.model.name, features, @tagName(optimize) });
    if (static_libs.get(key)) |lib| return lib;
    const lib = make(b, target, optimize);
    static_libs.put(b.allocator, key, lib) catch @panic("OOM");
    return lib;
}

fn lua(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Step.Compile {
    return cachedLib(b, "lua", target, optimize, makeLua);
}

fn makeLua(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Step.Compile {
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const flags: []const []const u8 = switch (target.result.os.tag) {
        .linux, .macos => &.{ "-std=c99", "-DLUA_USE_POSIX" },
        else => &.{"-std=c99"},
    };
    mod.addIncludePath(b.path("vendor/lua"));
    mod.addCSourceFiles(.{ .root = b.path("vendor/lua"), .files = &lua_sources, .flags = flags });
    mod.addCSourceFile(.{ .file = b.path("src/config/lua_shim.c"), .flags = flags });
    return b.addLibrary(.{ .name = "lua", .linkage = .static, .root_module = mod });
}

fn miniaudio(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Step.Compile {
    return cachedLib(b, "miniaudio", target, optimize, makeMiniaudio);
}

fn makeMiniaudio(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Step.Compile {
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    mod.addIncludePath(b.path("vendor/miniaudio"));
    mod.addCSourceFile(.{ .file = b.path("src/audio/ma_shim.c"), .flags = &.{"-std=c99"} });
    const lib = b.addLibrary(.{ .name = "miniaudio", .linkage = .static, .root_module = mod });
    if (target.result.os.tag == .macos) addMacSdk(b, lib, target);
    return lib;
}

const sdl3_common = [_][]const u8{
    "SDL.c",
    "SDL_assert.c",
    "SDL_error.c",
    "SDL_guid.c",
    "SDL_hashtable.c",
    "SDL_hints.c",
    "SDL_list.c",
    "SDL_log.c",
    "SDL_properties.c",
    "SDL_utils.c",
    "atomic/SDL_atomic.c",
    "atomic/SDL_spinlock.c",
    "cpuinfo/SDL_cpuinfo.c",
    "events/SDL_events.c",
    "events/SDL_eventwatch.c",
    "events/SDL_quit.c",
    "io/SDL_iostream.c",
    "joystick/SDL_gamepad.c",
    "joystick/SDL_joystick.c",
    "joystick/SDL_steam_virtual_gamepad.c",
    "joystick/controller_type.c",
    "joystick/virtual/SDL_virtualjoystick.c",
    "stdlib/SDL_crc16.c",
    "stdlib/SDL_crc32.c",
    "stdlib/SDL_getenv.c",
    "stdlib/SDL_iconv.c",
    "stdlib/SDL_malloc.c",
    "stdlib/SDL_memcpy.c",
    "stdlib/SDL_memmove.c",
    "stdlib/SDL_memset.c",
    "stdlib/SDL_murmur3.c",
    "stdlib/SDL_qsort.c",
    "stdlib/SDL_random.c",
    "stdlib/SDL_stdlib.c",
    "stdlib/SDL_string.c",
    "stdlib/SDL_strtokr.c",
    "thread/SDL_thread.c",
    "timer/SDL_timer.c",
    "time/SDL_time.c",
    "filesystem/SDL_filesystem.c",
};

const sdl3_hidapi = [_][]const u8{
    "hidapi/SDL_hidapi.c",
    "joystick/hidapi/SDL_hidapi_8bitdo.c",
    "joystick/hidapi/SDL_hidapi_combined.c",
    "joystick/hidapi/SDL_hidapi_flydigi.c",
    "joystick/hidapi/SDL_hidapi_gamecube.c",
    "joystick/hidapi/SDL_hidapi_gip.c",
    "joystick/hidapi/SDL_hidapi_lg4ff.c",
    "joystick/hidapi/SDL_hidapi_luna.c",
    "joystick/hidapi/SDL_hidapi_ps3.c",
    "joystick/hidapi/SDL_hidapi_ps4.c",
    "joystick/hidapi/SDL_hidapi_ps5.c",
    "joystick/hidapi/SDL_hidapi_rumble.c",
    "joystick/hidapi/SDL_hidapi_shield.c",
    "joystick/hidapi/SDL_hidapi_sinput.c",
    "joystick/hidapi/SDL_hidapi_stadia.c",
    "joystick/hidapi/SDL_hidapi_steam.c",
    "joystick/hidapi/SDL_hidapi_steam_hori.c",
    "joystick/hidapi/SDL_hidapi_steam_triton.c",
    "joystick/hidapi/SDL_hidapi_steamdeck.c",
    "joystick/hidapi/SDL_hidapi_switch.c",
    "joystick/hidapi/SDL_hidapi_switch2.c",
    "joystick/hidapi/SDL_hidapi_wii.c",
    "joystick/hidapi/SDL_hidapi_xbox360.c",
    "joystick/hidapi/SDL_hidapi_xbox360w.c",
    "joystick/hidapi/SDL_hidapi_xboxone.c",
    "joystick/hidapi/SDL_hidapi_zuiki.c",
    "joystick/hidapi/SDL_hidapijoystick.c",
    "joystick/hidapi/SDL_report_descriptor.c",
};

const sdl3_posix = [_][]const u8{
    "core/unix/SDL_poll.c",
    "core/unix/SDL_appid.c",
    "loadso/dlopen/SDL_sysloadso.c",
    "thread/pthread/SDL_syscond.c",
    "thread/pthread/SDL_sysmutex.c",
    "thread/pthread/SDL_sysrwlock.c",
    "thread/pthread/SDL_syssem.c",
    "thread/pthread/SDL_systhread.c",
    "thread/pthread/SDL_systls.c",
    "time/unix/SDL_systime.c",
    "timer/unix/SDL_systimer.c",
    "filesystem/posix/SDL_sysfsops.c",
};

const sdl3_linux = [_][]const u8{
    "core/linux/SDL_evdev_capabilities.c",
    "core/linux/SDL_threadprio.c",
    "joystick/linux/SDL_sysjoystick.c",
};

const sdl3_macos = [_][]const u8{
    "joystick/darwin/SDL_iokitjoystick.c",
};

const sdl3_windows = [_][]const u8{
    "core/windows/SDL_hid.c",
    "core/windows/SDL_windows.c",
    "core/windows/SDL_xinput.c",
    "joystick/windows/SDL_dinputjoystick.c",
    "joystick/windows/SDL_rawinputjoystick.c",
    "joystick/windows/SDL_windowsjoystick.c",
    "joystick/windows/SDL_xinputjoystick.c",
    "joystick/windows/SDL_windows_gaming_input.c",
    "loadso/windows/SDL_sysloadso.c",
    "thread/generic/SDL_syscond.c",
    "thread/generic/SDL_sysrwlock.c",
    "thread/windows/SDL_syscond_cv.c",
    "thread/windows/SDL_sysmutex.c",
    "thread/windows/SDL_sysrwlock_srw.c",
    "thread/windows/SDL_syssem.c",
    "thread/windows/SDL_systhread.c",
    "thread/windows/SDL_systls.c",
    "time/windows/SDL_systime.c",
    "timer/windows/SDL_systimer.c",
    "filesystem/windows/SDL_sysfilesystem.c",
    "filesystem/windows/SDL_sysfsops.c",
};

fn sdl3(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Step.Compile {
    return cachedLib(b, "sdl3", target, optimize, makeSdl3);
}

fn makeSdl3(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Step.Compile {
    const mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    for ([_][]const u8{ "src/gamepad", "vendor/sdl3/include", "vendor/sdl3/src", "vendor/sdl3/src/hidapi/hidapi" }) |dir| {
        mod.addIncludePath(b.path(dir));
    }
    const flags: []const []const u8 = &.{
        "-std=gnu99",
        "-DSDL_STATIC_LIB",
        "-DSDL_BUILDING_LIBRARY",
        "-DUSING_GENERATED_CONFIG_H",
        "-fno-sanitize=undefined",
    };
    const os_sources: []const []const []const u8 = switch (target.result.os.tag) {
        .linux => &.{ &sdl3_posix, &sdl3_linux },
        .macos => &.{ &sdl3_hidapi, &sdl3_posix, &sdl3_macos },
        .windows => &.{ &sdl3_hidapi, &sdl3_windows },
        else => @panic("SDL3 has no source list for this OS"),
    };
    mod.addCSourceFiles(.{ .root = b.path("vendor/sdl3/src"), .files = &sdl3_common, .flags = flags });
    for (os_sources) |files| {
        mod.addCSourceFiles(.{ .root = b.path("vendor/sdl3/src"), .files = files, .flags = flags });
    }
    mod.addCSourceFiles(.{ .root = b.path("src/gamepad"), .files = &.{ "sdl_stubs.c", "sdl_shim.c" }, .flags = flags });
    const lib = b.addLibrary(.{ .name = "sdl3", .linkage = .static, .root_module = mod });
    switch (target.result.os.tag) {
        .macos => {
            addMacSdk(b, lib, target);
            for ([_][]const u8{ "IOKit", "CoreFoundation", "ForceFeedback" }) |framework| mod.linkFramework(framework, .{});
        },
        .windows => for ([_][]const u8{ "advapi32", "dxguid", "gdi32", "ole32", "oleaut32", "setupapi", "shell32", "user32", "winmm" }) |dll| {
            mod.linkSystemLibrary(dll, .{ .use_pkg_config = .no });
        },
        else => {},
    }
    return lib;
}

var mac_sdk: ?[]const u8 = null;

fn macSdk(b: *std.Build, target: std.Build.ResolvedTarget) ?[]const u8 {
    if (b.graph.host.result.os.tag != .macos) return null;
    if (mac_sdk == null) mac_sdk = std.zig.system.darwin.getSdk(b.allocator, b.graph.io, &target.result);
    return mac_sdk;
}

fn addMacSdk(b: *std.Build, lib: *std.Build.Step.Compile, target: std.Build.ResolvedTarget) void {
    const root = macSdk(b, target) orelse {
        const msg = if (b.graph.host.result.os.tag == .macos)
            "macOS targets need the macOS SDK (for Core Audio and IOKit): run `xcode-select --install`"
        else
            "macOS targets need a macOS host (the macOS SDK, for Core Audio and IOKit)";
        lib.step.dependOn(&b.addFail(msg).step);
        return;
    };
    lib.root_module.addSystemIncludePath(.{ .cwd_relative = b.pathJoin(&.{ root, "usr/include" }) });
    addMacFrameworks(b, lib.root_module, root);
}

fn addMacFrameworks(b: *std.Build, mod: *std.Build.Module, sdk: []const u8) void {
    mod.addSystemFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "System/Library/Frameworks" }) });
    mod.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ sdk, "usr/lib" }) });
}

fn addRenderGoldenInputs(b: *std.Build, run: *std.Build.Step.Run) !void {
    const io = b.graph.io;
    var dir = try b.root.openDir(io, "testdata/golden", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .file or !std.mem.startsWith(u8, e.name, "render-")) continue;
        run.addFileInput(b.path(b.fmt("testdata/golden/{s}", .{e.name})));
    }
}
