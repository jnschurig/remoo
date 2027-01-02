const std = @import("std");
const catalog = @import("catalog.zig");
const text = @import("text.zig");
const store_mod = @import("store.zig");
const term_text = @import("../term/text.zig");
const ActiveCores = @import("../state/active_cores.zig").ActiveCores;
const Store = store_mod.Store;

const log = std.log.scoped(.cores);

pub const Reason = term_text.Message(1024);

pub const Cores = union(enum) {
    dir: Store,
    none,
    no_home,
};

pub fn openCores(io: std.Io, path: ?[]const u8) std.Io.Dir.OpenError!Cores {
    const p = path orelse return .no_home;
    const dir = std.Io.Dir.cwd().openDir(io, p, .{}) catch |err| switch (err) {
        error.FileNotFound => return .none,
        else => return err,
    };
    return .{ .dir = .{ .io = io, .dir = dir, .path = p, .platform = .native() } };
}

pub fn openCoresFor(io: std.Io, path: ?[]const u8, core_arg: []const u8, why: *Reason) error{ Reported, Canceled }!Cores {
    if (core_arg.len > 0 and isPath(core_arg)) return .none;
    return openCores(io, path) catch |e| switch (e) {
        error.Canceled => return error.Canceled,
        else => {
            cannotOpenCores(why, path.?, e);
            return error.Reported;
        },
    };
}

pub fn cannotOpenCores(why: *Reason, path: []const u8, e: anyerror) void {
    why.set("cannot open the cores directory {s}: {t}", .{ path, e });
    log.err("cannot open the cores directory {f}: {t}", .{ text.sanitized(path), e });
}

pub fn closeCores(cores: Cores) void {
    switch (cores) {
        .dir => |s| s.dir.close(s.io),
        .none, .no_home => {},
    }
}

pub fn isPath(arg: []const u8) bool {
    if (std.mem.findAny(u8, arg, "/\\") != null) return true;
    const ext = std.Io.Dir.path.extension(arg);
    for ([_][]const u8{ ".so", ".dylib", ".dll" }) |e| if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    return false;
}

pub const Outcome = union(enum) {
    path: []u8,
    not_installed: NotInstalled,
};

pub const NotInstalled = struct {
    core: catalog.CoreName,
    system: ?catalog.System,
    chosen: bool = false,

    pub fn chosenFor(n: *const NotInstalled) ?catalog.Console {
        return if (n.chosen) n.system.?.console() else null;
    }
};

const Pick = enum {
    flag,
    active,
    default,
    alternative,

    fn text(p: Pick) []const u8 {
        return switch (p) {
            .flag => "--core",
            .active => "the active core",
            .default => "the default core",
            .alternative => "the first downloaded alternative",
        };
    }
};

pub fn activeCore(console: catalog.Console, choices: ActiveCores, downloaded: []const []const u8) ?catalog.CoreName {
    if (choices.get(console)) |chosen| return chosen;
    for (console.cores()) |core| for (downloaded) |d| {
        if (std.mem.eql(u8, core, d)) return catalog.CoreName.init(core) catch unreachable;
    };
    return null;
}

pub fn resolve(gpa: std.mem.Allocator, cores: Cores, core_arg: []const u8, rom: []const u8, active: ?ActiveCores, why: *Reason) ![]u8 {
    return switch (try resolveOutcome(gpa, cores, core_arg, rom, active, why)) {
        .path => |p| p,
        .not_installed => |n| if (n.chosenFor()) |console|
            fail(why, "{s} uses {s}, which isn't downloaded; run: remoo core install {s}", .{ console.label(), n.core.slice(), n.core.slice() })
        else
            notInstalled(why, if (core_arg.len > 0) core_arg else @tagName(n.system.?)),
    };
}

pub fn resolveOutcome(gpa: std.mem.Allocator, cores: Cores, core_arg: []const u8, rom: []const u8, active: ?ActiveCores, why: *Reason) !Outcome {
    if (core_arg.len > 0 and isPath(core_arg)) {
        log.info("core {f}: {s}", .{ text.sanitized(core_arg), Pick.flag.text() });
        return .{ .path = try gpa.dupe(u8, core_arg) };
    }

    const system: ?catalog.System = if (core_arg.len > 0)
        catalog.System.fromName(core_arg)
    else
        catalog.systemForRom(rom) orelse
            return fail(why, "cannot tell the system from the extension of {f} (known: " ++ catalog.rom_extensions_text ++ "); pass --core <name|path>", .{text.sanitized(rom)});
    const chosen: ?catalog.CoreName = if (system) |s| if (active) |a| a.get(s.console()) else null else null;
    const missing: NotInstalled = if (chosen) |c|
        .{ .core = c, .system = system, .chosen = true }
    else if (system) |s|
        .{ .core = catalog.CoreName.init(s.defaultCore()) catch unreachable, .system = s }
    else
        .{ .core = catalog.CoreName.init(core_arg) catch
            return fail(why, "'{f}' is not a core path, a system (" ++ catalog.systems_text ++ ") or a core name (" ++ catalog.core_name_rule ++ ")", .{text.sanitized(core_arg)}), .system = null };
    const one: [1][]const u8 = .{missing.core.slice()};
    const candidates: []const []const u8 = if (system != null and chosen == null) system.?.cores() else &one;

    const store = switch (cores) {
        .dir => |s| s,
        .none => return .{ .not_installed = missing },
        .no_home => return fail(why, "no cores directory (home directory not set); pass --core <path>", .{}),
    };

    for (candidates, 0..) |core, i| {
        const c = store.check(gpa, core) catch |e| switch (e) {
            error.NotInstalled => continue,
            else => return e,
        };
        defer c.deinit();
        const lib_path = try store.libPath(gpa, core);
        errdefer gpa.free(lib_path);
        switch (c.status) {
            .ok => {
                const pick: Pick = if (system == null) .flag else if (chosen != null) .active else if (i == 0) .default else .alternative;
                log.info("core {s}: {s}{s}{s} ({f})", .{
                    core,                                        pick.text(),              if (system != null) " for " else "",
                    if (system) |s| s.console().label() else "", text.sanitized(lib_path),
                });
                return .{ .path = lib_path };
            },
            .modified => return fail(why, "{f} was modified since it was pinned (its sha256 no longer matches); run: remoo core update {s}", .{ text.sanitized(lib_path), core }),
            .missing => return fail(why, "{s} has a pin record but no library at {f}; run: remoo core update {s}", .{ core, text.sanitized(lib_path), core }),
            .broken => {
                var pbuf: store_mod.PinNameBuf = undefined;
                const pin_path = try store.pathOf(gpa, Store.pinName(&pbuf, core));
                defer gpa.free(pin_path);
                return fail(why, "{s} has a broken pin record ({f}); run: remoo core update {s}", .{ core, text.sanitized(pin_path), core });
            },
        }
    }
    return .{ .not_installed = missing };
}

fn notInstalled(why: *Reason, label: []const u8) error{Reported} {
    return fail(why, "no core installed for {s}; run: remoo core install {s}", .{ label, label });
}

fn fail(why: *Reason, comptime fmt: []const u8, args: anytype) error{Reported} {
    why.set(fmt, args);
    log.warn(fmt, args);
    return error.Reported;
}

const testing = std.testing;
const logs = @import("../testing/logs.zig");

const Fixture = struct {
    tmp: testing.TmpDir,
    why: Reason = .{},
    active: ?ActiveCores = null,
    log_level: std.log.Level,

    fn init() Fixture {
        return .{ .tmp = testing.tmpDir(.{}), .log_level = logs.quiet() };
    }

    fn deinit(f: *Fixture) void {
        logs.restore(f.log_level);
        f.tmp.cleanup();
    }

    fn store(f: *Fixture) Store {
        return .{ .io = testing.io, .dir = f.tmp.dir, .path = "cores", .platform = .linux_x86_64 };
    }

    fn cores(f: *Fixture) Cores {
        return .{ .dir = f.store() };
    }

    fn install(f: *Fixture, core: []const u8, lib: []const u8) !void {
        try store_mod.installForTest(f.store(), testing.allocator, core, lib, null);
    }

    fn expectPath(f: *Fixture, want_core: []const u8, core_arg: []const u8, rom: []const u8) !void {
        const got = try resolve(testing.allocator, f.cores(), core_arg, rom, f.active, &f.why);
        defer testing.allocator.free(got);
        const want = try f.store().libPath(testing.allocator, want_core);
        defer testing.allocator.free(want);
        try testing.expectEqualStrings(want, got);
        try testing.expectEqualStrings("", f.why.message());
    }

    fn expectRefused(f: *Fixture, cores_: Cores, core_arg: []const u8, rom: []const u8, want: []const u8) !void {
        f.why.clear();
        try testing.expectError(error.Reported, resolve(testing.allocator, cores_, core_arg, rom, f.active, &f.why));
        const got = try testing.allocator.print("remoo: {s}\n", .{f.why.message()});
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(want, got);
    }
};

test "isPath" {
    for ([_][]const u8{ "c.so", "x/c", "x\\c", "./c", "C.DLL", "a.dylib", "/abs/core_libretro.so" }) |p| try testing.expect(isPath(p));
    for ([_][]const u8{ "snes", "snes9x", "mame2003_plus", "c.sox", "Foo" }) |p| try testing.expect(!isPath(p));
}

test "a path is used as is, with no cores dir and no pin check" {
    var f: Fixture = .init();
    defer f.deinit();
    for ([_]Cores{ .none, .no_home, f.cores() }) |c| {
        const got = try resolve(testing.allocator, c, "x/not_there.so", "g.zip", .sample, &f.why);
        defer testing.allocator.free(got);
        try testing.expectEqualStrings("x/not_there.so", got);
    }
}

test "openCoresFor: a path needs no cores dir, and a missing one is none" {
    var f = Fixture.init();
    defer f.deinit();
    try testing.expectEqual(.none, std.meta.activeTag(try openCoresFor(testing.io, "/nonexistent/cores", "./x_libretro.so", &f.why)));
    try testing.expectEqual(.none, std.meta.activeTag(try openCoresFor(testing.io, "/nonexistent/cores", "snes", &f.why)));
    try testing.expectEqual(.no_home, std.meta.activeTag(try openCoresFor(testing.io, null, "", &f.why)));
    try testing.expectEqualStrings("", f.why.message());
}

test "names and systems resolve to installed cores" {
    var f: Fixture = .init();
    defer f.deinit();
    try f.install("snes9x", "snes lib");
    try f.install("nestopia", "nes alt lib");
    try f.install("mgba", "gba lib");
    try f.expectPath("snes9x", "snes9x", "g.zip");
    try f.expectPath("snes9x", "snes", "g.zip");
    try f.expectPath("nestopia", "nes", "g.nes");
    try f.expectPath("mgba", "mgba", "g.gba");
    try f.install("fceumm", "nes lib");
    try f.expectPath("fceumm", "nes", "g.nes");
}

test "the ROM's extension picks the system" {
    var f: Fixture = .init();
    defer f.deinit();
    try f.install("snes9x", "snes lib");
    try f.install("sameboy", "gb alt lib");
    try f.expectPath("snes9x", "", "roms/Game.SFC");
    try f.expectPath("snes9x", "", "g.smc");
    try f.expectPath("sameboy", "", "g.GBC");
    try f.expectRefused(f.cores(), "", "g.zip", "remoo: cannot tell the system from the extension of g.zip (known: .sfc, .smc, .nes, .gb, .gbc); pass --core <name|path>\n");
    try f.expectRefused(f.cores(), "", "g\x1b[2J", "remoo: cannot tell the system from the extension of g?[2J (known: .sfc, .smc, .nes, .gb, .gbc); pass --core <name|path>\n");
}

test "not installed" {
    var f: Fixture = .init();
    defer f.deinit();
    const want_snes = "remoo: no core installed for snes; run: remoo core install snes\n";
    try f.expectRefused(f.cores(), "", "g.sfc", want_snes);
    try f.expectRefused(f.cores(), "snes", "g.zip", want_snes);
    try f.expectRefused(.none, "", "g.sfc", want_snes);
    try f.expectRefused(f.cores(), "nes", "g.nes", "remoo: no core installed for nes; run: remoo core install nes\n");
    try f.expectRefused(f.cores(), "mgba", "g.gba", "remoo: no core installed for mgba; run: remoo core install mgba\n");
    try f.expectRefused(.no_home, "snes", "g.sfc", "remoo: no cores directory (home directory not set); pass --core <path>\n");
    try f.expectRefused(f.cores(), "Foo\x1b", "g.sfc", "remoo: 'Foo?' is not a core path, a system (snes, nes, gb, gbc) or a core name ([a-z0-9_], 1-64 characters)\n");
}

test "resolveOutcome: not installed names the core to install" {
    var f: Fixture = .init();
    defer f.deinit();
    const Case = struct { cores: Cores, arg: []const u8, rom: []const u8, core: []const u8, system: ?catalog.System };
    for ([_]Case{
        .{ .cores = f.cores(), .arg = "", .rom = "g.sfc", .core = "snes9x", .system = .snes },
        .{ .cores = .none, .arg = "", .rom = "g.nes", .core = "fceumm", .system = .nes },
        .{ .cores = f.cores(), .arg = "gbc", .rom = "g.zip", .core = "gambatte", .system = .gbc },
        .{ .cores = f.cores(), .arg = "mgba", .rom = "g.gba", .core = "mgba", .system = null },
    }) |c| {
        const o = try resolveOutcome(testing.allocator, c.cores, c.arg, c.rom, null, &f.why);
        try testing.expectEqualStrings(c.core, o.not_installed.core.slice());
        try testing.expectEqual(c.system, o.not_installed.system);
    }
    try testing.expectEqualStrings("", f.why.message());

    try f.install("snes9x", "snes lib");
    const o = try resolveOutcome(testing.allocator, f.cores(), "", "g.sfc", null, &f.why);
    defer testing.allocator.free(o.path);
    try testing.expectError(error.Reported, resolveOutcome(testing.allocator, .no_home, "", "g.sfc", null, &f.why));
    try testing.expectError(error.Reported, resolveOutcome(testing.allocator, f.cores(), "", "g.zip", null, &f.why));
}

test "an active core is used for its console, by extension and by system name; --core <name|path> beats it" {
    var f: Fixture = .init();
    defer f.deinit();
    for ([_][]const u8{ "fceumm", "nestopia", "gambatte", "sameboy", "snes9x" }) |core| try f.install(core, core);
    try f.expectPath("fceumm", "", "g.nes");
    f.active = .sample;
    try f.expectPath("nestopia", "", "g.nes");
    try f.expectPath("nestopia", "nes", "g.bin");
    for ([_][]const u8{ "gb", "gbc" }) |name| try f.expectPath("sameboy", name, "g.bin");
    for ([_][]const u8{ "g.gb", "g.gbc" }) |rom| try f.expectPath("sameboy", "", rom);
    try f.expectPath("snes9x", "", "g.sfc");
    try f.expectPath("fceumm", "fceumm", "g.nes");
    f.active = null;
    try f.expectPath("fceumm", "nes", "g.nes");
    try f.expectPath("gambatte", "gbc", "g.gbc");
}

test "activeCore: the choice, else the first downloaded mapped core" {
    const Case = struct { choices: ActiveCores, downloaded: []const []const u8, want: ?[]const u8 };
    for ([_]Case{
        .{ .choices = .{}, .downloaded = &.{ "fceumm", "nestopia" }, .want = "fceumm" },
        .{ .choices = .{}, .downloaded = &.{ "gambatte", "nestopia" }, .want = "nestopia" },
        .{ .choices = .{}, .downloaded = &.{"gambatte"}, .want = null },
        .{ .choices = .sample, .downloaded = &.{ "fceumm", "nestopia" }, .want = "nestopia" },
        .{ .choices = .sample, .downloaded = &.{"fceumm"}, .want = "nestopia" },
    }) |c| {
        const got = activeCore(.nes, c.choices, c.downloaded);
        if (c.want) |w| try testing.expectEqualStrings(w, got.?.slice()) else try testing.expectEqual(null, got);
    }
}

test "an active core that is gone is named, and no other core is used" {
    var f: Fixture = .init();
    defer f.deinit();
    try f.install("fceumm", "fceumm");
    f.active = .sample;
    const want = "remoo: NES uses nestopia, which isn't downloaded; run: remoo core install nestopia\n";
    for ([_]Cores{ f.cores(), .none }) |cores| {
        try f.expectRefused(cores, "", "g.nes", want);
        try f.expectRefused(cores, "nes", "g.nes", want);
    }
    const o = try resolveOutcome(testing.allocator, f.cores(), "", "g.nes", f.active, &f.why);
    try testing.expectEqualStrings("nestopia", o.not_installed.core.slice());
    try testing.expectEqual(catalog.Console.nes, o.not_installed.chosenFor().?);
}

test "a modified, missing or broken core is refused with the update hint" {
    var f: Fixture = .init();
    defer f.deinit();
    const s = f.store();
    var lbuf: catalog.LibNameBuf = undefined;

    try f.install("snes9x", "snes lib");
    try s.dir.writeFile(testing.io, .{ .sub_path = s.libName(&lbuf, "snes9x"), .data = "tampered" });
    const lib = try s.libPath(testing.allocator, "snes9x");
    defer testing.allocator.free(lib);
    const modified = try testing.allocator.print("remoo: {s} was modified since it was pinned (its sha256 no longer matches); run: remoo core update snes9x\n", .{lib});
    defer testing.allocator.free(modified);
    try f.expectRefused(f.cores(), "", "g.sfc", modified);

    try s.dir.deleteFile(testing.io, s.libName(&lbuf, "snes9x"));
    const missing = try testing.allocator.print("remoo: snes9x has a pin record but no library at {s}; run: remoo core update snes9x\n", .{lib});
    defer testing.allocator.free(missing);
    try f.expectRefused(f.cores(), "snes9x", "g.sfc", missing);

    try f.install("nestopia", "nes alt lib");
    try s.dir.writeFile(testing.io, .{ .sub_path = "fceumm.json", .data = "{" });
    const pin_path = try s.pathOf(testing.allocator, "fceumm.json");
    defer testing.allocator.free(pin_path);
    const broken = try testing.allocator.print("remoo: fceumm has a broken pin record ({s}); run: remoo core update fceumm\n", .{pin_path});
    defer testing.allocator.free(broken);
    try f.expectRefused(f.cores(), "nes", "g.nes", broken);
}
