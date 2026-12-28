const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const cli = @import("../cli.zig");
const env = @import("../libretro/env.zig");
const fs_path = @import("../fs/path.zig");
const log_files = @import("../log_files.zig");
const Saves = @import("../config/Config.zig").Saves;
const StateArg = @import("../saves/layout.zig").StateArg;
const Speed = @import("../play/Pacer.zig").Speed;
const core_resolve = @import("../cores/resolve.zig");
const client = @import("../control/client.zig");
const detach = @import("../control/detach.zig");
const registry = @import("../control/registry.zig");

const os = builtin.os.tag;

pub const Game = struct {
    rom: []const u8,
    core: []const u8 = "",
    kind: registry.Kind,
    speed: Speed = .normal,
    paused: bool = false,
    state: ?StateArg = null,
    options: []const env.Override = &.{},
    system_dir: ?[]const u8 = null,
    save_dir: ?[]const u8 = null,
    saves: Saves = .{},
};

pub const Log = struct {
    level: std.log.Level = .info,
    file: ?[]const u8 = null,
    dir: ?[]const u8 = null,
    nth: u32 = 1,

    pub fn ofSession(l: Log, arena: Allocator, io: Io, pid: u32) Allocator.Error!?[]const u8 {
        if (l.file) |f| return try sessionFile(arena, f, l.nth);
        const dir = l.dir orelse return null;
        return log_files.newestOf(arena, io, dir, pid) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
    }
};

fn sessionFile(arena: Allocator, file: []const u8, nth: u32) Allocator.Error![]const u8 {
    if (nth > 1) return arena.print("{s}.session-{d}", .{ file, nth });
    return arena.print("{s}.session", .{file});
}

pub fn args(arena: Allocator, g: Game, l: Log, cwd: []const u8) Allocator.Error![]const []const u8 {
    var a: std.ArrayList([]const u8) = .empty;
    try a.appendSlice(arena, &.{ "--playable", "--await-client", "--no-config", "--kind", @tagName(g.kind), "--log.level", @tagName(l.level) });
    if (l.file) |f| try a.appendSlice(arena, &.{ "--log-file", try sessionFile(arena, f, l.nth) });
    try a.appendSlice(arena, &.{ "--rom", try fs_path.join(arena, cwd, g.rom, os) });
    if (g.core.len > 0) try a.appendSlice(arena, &.{ "--core", if (core_resolve.isPath(g.core)) try fs_path.join(arena, cwd, g.core, os) else g.core });
    try a.appendSlice(arena, &.{ "--speed", switch (g.speed) {
        .max => "max",
        .x => |x| try arena.print("{d}", .{x}),
    } });
    if (g.paused) try a.append(arena, "--paused");
    if (g.state) |s| try a.appendSlice(arena, &.{ "--state", switch (s) {
        .path => |p| p,
        .which => |w| switch (w) {
            .slot => |n| try arena.print("{d}", .{n}),
            .quick => "quick",
            .@"resume" => "resume",
            .named => |n| n,
        },
    } });
    for (g.options) |o| try a.appendSlice(arena, &.{ "--option", try arena.print("{s}={s}", .{ o.key, o.value }) });
    for ([_][]const u8{ "--system-dir", "--save-dir" }, [_]?[]const u8{ g.system_dir, g.save_dir }) |flag, dir| {
        if (dir) |d| try a.appendSlice(arena, &.{ flag, try fs_path.join(arena, cwd, d, os) });
    }
    if (g.saves.dir) |d| try a.appendSlice(arena, &.{ "--saves.dir", d });
    try a.appendSlice(arena, &.{
        "--saves.autosave_interval", try arena.print("{d}", .{g.saves.autosave_interval}),
        "--saves.resume",            if (g.saves.@"resume") "true" else "false",
    });
    return a.items;
}

pub const Started = struct {
    meta: registry.Metadata,
    held: detach.Held,
};

pub fn start(arena: Allocator, io: Io, how: detach.Options, g: Game, l: Log, cwd: []const u8, dir: Io.Dir, said: *Io.Writer) !?Started {
    var held: detach.Held = .{};
    errdefer held.letGo(io);
    var o = how;
    o.held = &held;
    const id = switch (try client.spawn(arena, io, try args(arena, g, l, cwd), o, said)) {
        .id => |id| id,
        .failed => {
            if (held.crashed) try tellLog(arena, io, l, held.pid.?, said);
            return null;
        },
    };
    const live = try registry.list(arena, io, dir);
    for (live.entries) |e| if (std.mem.eql(u8, &e.id, &id)) return .{ .meta = e.meta, .held = held };
    held.letGo(io);
    try said.print("temui: session {s} ended before it could be shown\n", .{id});
    try tellLog(arena, io, l, held.pid.?, said);
    return null;
}

fn tellLog(arena: Allocator, io: Io, l: Log, pid: u32, w: *Io.Writer) !void {
    if (try l.ofSession(arena, io, pid)) |p| try w.print("temui: the session's log: {s}\n", .{p});
}

const testing = std.testing;
const Instances = @import("../testing/Instances.zig");
const rundir = @import("../control/rundir.zig");
const dirs = @import("../fs/dirs.zig");

fn parsed(arena: Allocator, g: Game, l: Log, cwd: []const u8) !cli.Options {
    const plain = try args(arena, g, l, cwd);
    const all = try arena.alloc([:0]const u8, plain.len + 2);
    all[0] = "run";
    all[1] = "--headless";
    for (plain, all[2..]) |p, *a| a.* = try arena.dupeSentinel(u8, p, 0);
    const r = cli.parse(all);
    if (r == .ok) return r.ok;
    std.debug.print("refused: {s} {s}\n", .{ r.err.arg, r.err.value });
    return error.TestUnexpectedResult;
}

fn setText(o: *const cli.Options, path: []const u8) ?[]const u8 {
    const schema = @import("../config/schema.zig");
    for (o.sets()) |s| if (s.key == schema.find(path).?) return s.text;
    return null;
}

test "a session's command line says all that play was told, with absolute paths" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = if (os == .windows) "C:\\games" else "/games";
    const o = try parsed(arena, .{
        .rom = "-a b.sfc",
        .core = "cores/x.so",
        .kind = .play,
        .speed = .{ .x = 0.25 },
        .paused = true,
        .state = .{ .which = .{ .slot = 3 } },
        .options = &.{ .{ .key = "k", .value = "v=w" }, .{ .key = "e", .value = "" } },
        .system_dir = "bios",
        .save_dir = "../s",
        .saves = .{ .dir = cwd, .autosave_interval = 0, .@"resume" = false },
    }, .{ .level = .debug, .file = "x.log" }, cwd);
    const r = &o.run;
    try testing.expect(r.playable and r.await_client and r.paused and o.no_config and r.kind == .play);
    try testing.expectEqual(0.25, r.speed.x);
    try testing.expectEqual(3, r.state.?.which.slot);
    try testing.expectEqual(2, r.options().len);
    try testing.expectEqualStrings("v=w", r.options()[0].value);
    try testing.expectEqualStrings("x.log.session", o.log_file.?);
    const second = try parsed(arena, .{ .rom = "a.sfc", .kind = .browser }, .{ .file = "x.log", .nth = 2 }, cwd);
    try testing.expectEqualStrings("x.log.session-2", second.log_file.?);
    try testing.expectEqualStrings("debug", setText(&o, "log.level").?);
    try testing.expectEqualStrings("0", setText(&o, "saves.autosave_interval").?);
    try testing.expectEqualStrings("false", setText(&o, "saves.resume").?);
    try testing.expectEqualStrings(cwd, setText(&o, "saves.dir").?);
    const s = Io.Dir.path.sep_str;
    try testing.expectEqualStrings(cwd ++ s ++ "-a b.sfc", r.rom);
    try testing.expectEqualStrings(cwd ++ s ++ "cores" ++ s ++ "x.so", r.core);
    try testing.expectEqualStrings(cwd ++ s ++ "bios", r.system_dir.?);
    try testing.expectEqualStrings(if (os == .windows) "C:\\s" else "/s", r.save_dir.?);
}

test "what play wasn't told is left to the session; a core's name stays a name" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const abs = if (os == .windows) "C:\\a.sfc" else "/a.sfc";
    const o = try parsed(arena, .{ .rom = abs, .core = "snes", .kind = .browser, .speed = .max, .state = .{ .which = .{ .named = "boss fight" } } }, .{}, "/");
    try testing.expectEqualStrings(abs, o.run.rom);
    try testing.expectEqualStrings("snes", o.run.core);
    try testing.expectEqualStrings("boss fight", o.run.state.?.which.named);
    try testing.expect(o.run.speed == .max and !o.run.paused);
    try testing.expectEqual(null, o.log_file);
    try testing.expectEqual(null, o.run.system_dir);
    try testing.expectEqual(null, setText(&o, "saves.dir"));
}

test "a session whose starter goes away before joining ends itself, and runs no frame until then" {
    if (os == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    var environ: std.process.Environ.Map = .init(arena);
    try environ.put("TEMUI_RUNTIME_DIR", in.path);
    var runtime = (try rundir.open(arena, testing.io, dirs.envFromProcess(&environ))).ok;
    defer runtime.deinit(arena, testing.io);
    const o = @import("test_options");
    const tmp = Io.Dir.path.dirname(in.path).?;
    var said: Io.Writer.Allocating = .init(arena);
    var s = try start(arena, testing.io, .{ .exe = o.temui_exe, .environ = &environ }, .{
        .rom = try Io.Dir.cwd().realPathFileAlloc(testing.io, o.testcore_rom, arena),
        .core = try Io.Dir.cwd().realPathFileAlloc(testing.io, o.test_core_path, arena),
        .kind = .play,
        .saves = .{ .dir = tmp },
    }, .{ .file = try Io.Dir.path.join(arena, &.{ tmp, "x.log" }) }, tmp, runtime.dir, &said.writer) orelse {
        std.debug.print("{s}\n", .{said.written()});
        return error.NotStarted;
    };
    try in.expectCommand(&.{ "info", "--json" }, 0, "\"frame\":0,");
    s.held.letGo(testing.io);
    try in.waitForNone();
}
