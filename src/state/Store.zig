const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const atomic = @import("../fs/atomic.zig");
const dirs = @import("../fs/dirs.zig");
const text = @import("../term/text.zig");
const State = @import("State.zig");
const Audio = @import("audio.zig").Audio;
const ActiveCores = @import("active_cores.zig").ActiveCores;
const catalog = @import("../cores/catalog.zig");

const log = std.log.scoped(.state);
const os = builtin.os.tag;

const Store = @This();

const file_name = "state.json";
const lock_name = "state.lock";
const legacy_file_name = "browser-state.json";
const version = 1;

const max_bytes = 64 * 1024;

const audio_delay_ns: i96 = std.time.ns_per_s;
const retry_ns: i96 = 50 * std.time.ns_per_ms;
const busy_warning_ns: i96 = 5 * std.time.ns_per_s;
const flush_poll: Io.Duration = .fromMilliseconds(5);

const not_json = file_name ++ " contains invalid json";
const not_read = file_name ++ " cannot be read";
const stays_locked = file_name ++ " stays locked by another remoo";
pub const not_written = file_name ++ " cannot be written";

io: Io,
gpa: Allocator,
dir: ?Io.Dir,
state: State = .{},
arenas: std.EnumArray(State.Item, ArenaAllocator),
changed: Items = .empty,
save_at: ?i96 = null,
busy_since: ?i96 = null,
flush_wait: Io.Duration = .fromSeconds(1),
save_failed: bool = false,
warning: ?[]const u8 = null,

const Items = std.EnumSet(State.Item);

pub fn open(gpa: Allocator, io: Io, env: *const std.process.Environ.Map) Store {
    const dir = openDir(gpa, io, env);
    var s: Store = .openIn(gpa, io, dir);
    if (dir == null) s.warning = not_written;
    return s;
}

pub fn openIn(gpa: Allocator, io: Io, dir: ?Io.Dir) Store {
    if (dir) |d| {
        if (atomic.sweepTemps(io, d, Io.Clock.real.now(io), atomic.default_temp_max_age)) |n| {
            if (n > 0) log.info("removed {d} stale temporary file(s) from the state directory", .{n});
        } else |err| log.warn("sweeping the state directory: {t}", .{err});
    }
    return .init(gpa, io, dir);
}

pub fn init(gpa: Allocator, io: Io, dir: ?Io.Dir) Store {
    var s: Store = .{ .io = io, .gpa = gpa, .dir = dir, .arenas = .initFill(.init(gpa)) };
    const d = dir orelse return s;
    var arena: ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const loaded = load(io, arena.allocator(), d, &s.warning);
    inline for (comptime std.enums.values(State.Item)) |item| {
        if (@field(loaded, @tagName(item))) |v| s.keep(item, v);
    }
    s.changed = .empty;
    return s;
}

pub fn takeWarning(s: *Store) ?[]const u8 {
    defer s.warning = null;
    return s.warning;
}

pub fn deinit(s: *Store) void {
    for (&s.arenas.values) |*arena| arena.deinit();
    if (s.dir) |*d| d.close(s.io);
    s.* = undefined;
}

pub fn startAudio(s: *const Store, configured: ?u8) Audio {
    if (configured) |pct| return .{ .volume_pct = pct, .muted = false };
    return s.state.audio orelse .full;
}

pub fn launched(s: *Store, dir: ?[]const u8, rom: []const u8, core: []const u8, now: i96) void {
    if (dir) |d| s.keep(.dir, .{ .path = d });
    s.keep(.last_rom, .{ .path = rom, .core = core });
    s.save(now);
}

fn keep(s: *Store, comptime item: State.Item, v: State.Value(item)) void {
    if (v.check()) |why| return log.warn("not remembering {t} {f}: {s}", .{ item, std.json.fmt(v, .{}), why });
    var arena: ArenaAllocator = .init(s.gpa);
    const own = State.clone(arena.allocator(), v) catch {
        arena.deinit();
        return log.warn("not remembering {t}: out of memory", .{item});
    };
    s.arenas.getPtr(item).deinit();
    s.arenas.set(item, arena);
    @field(s.state, @tagName(item)) = own;
    s.changed.insert(item);
}

pub fn setAudio(s: *Store, a: Audio, now: i96) void {
    if (s.state.audio) |old| if (std.meta.eql(old, a)) return;
    s.keep(.audio, a);
    if (s.save_at == null) s.save_at = now + audio_delay_ns;
}

pub fn activeCores(s: *const Store) ActiveCores {
    const known = s.state.active_cores orelse ActiveCores{};
    const d = s.dir orelse return known;
    if (s.changed.contains(.active_cores)) return known;
    return readActiveCoresIn(s.gpa, s.io, d) catch |err| {
        log.warn("cannot read {s}: {t}; using the active cores read before", .{ file_name, err });
        return known;
    };
}

pub fn setActiveCore(s: *Store, console: catalog.Console, core: ?catalog.CoreName, now: i96) void {
    var cores = s.activeCores();
    cores.set(console, core);
    s.keep(.active_cores, cores);
    s.save(now);
}

pub fn readActiveCores(gpa: Allocator, io: Io, env: dirs.Env) ActiveCores {
    const p = dirs.stateDir(gpa, os, env) catch return .{};
    defer gpa.free(p);
    const d = Io.Dir.cwd().openDir(io, p, .{}) catch |err| {
        if (err != error.FileNotFound) log.warn("cannot open the state directory {f}: {t}", .{ text.escaped(p), err });
        return .{};
    };
    defer d.close(io);
    return readActiveCoresIn(gpa, io, d) catch |err| {
        log.warn("cannot read {s}: {t}; no core is known to be active", .{ file_name, err });
        return .{};
    };
}

fn readActiveCoresIn(gpa: Allocator, io: Io, dir: Io.Dir) !ActiveCores {
    var arena: ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var only_logged: ?[]const u8 = null;
    const obj = try readObject(io, arena.allocator(), dir, file_name, &only_logged) orelse return .{};
    return State.parseItem(.active_cores, arena.allocator(), file_name, &obj) orelse .{};
}

pub fn deadline(s: *const Store) ?i96 {
    return s.save_at;
}

pub fn tick(s: *Store, now: i96) void {
    const at = s.save_at orelse return;
    if (now >= at) s.save(now);
}

pub fn flush(s: *Store) void {
    _ = s.saveNow();
}

pub fn saveNow(s: *Store) ?[]const u8 {
    if (s.dir == null) return not_written;
    if (s.changed.count() == 0) return null;
    var why: []const u8 = not_written;
    const give_up = Io.Clock.awake.now(s.io).addDuration(s.flush_wait);
    while (s.trySave() == .busy) {
        const waited = Io.Clock.awake.now(s.io).nanoseconds >= give_up.nanoseconds;
        if (!waited) if (s.io.sleep(flush_poll, .awake)) |_| continue else |_| {};
        log.warn("{s}", .{stays_locked});
        why = stays_locked;
        break;
    }
    s.save_at = null;
    if (s.changed.count() == 0) return null;
    var lost = s.changed.iterator();
    while (lost.next()) |item| log.warn("{t} isn't saved", .{item});
    return why;
}

fn save(s: *Store, now: i96) void {
    if (s.trySave() == .settled) {
        s.save_at = null;
        s.busy_since = null;
        return;
    }
    const since = s.busy_since orelse now;
    s.busy_since = since;
    s.save_at = now + retry_ns;
    if (now - since >= busy_warning_ns) s.failed(stays_locked);
}

fn trySave(s: *Store) enum { settled, busy } {
    const d = s.dir orelse {
        s.changed = .empty;
        return .settled;
    };
    const lock = Lock.tryAcquire(s.io, d) catch |err| {
        log.warn("cannot open {s}: {t}", .{ lock_name, err });
        s.failed(not_written);
        return .settled;
    } orelse return .busy;
    defer lock.release();
    merge(s.io, s.gpa, d, s.state, s.changed) catch |err| {
        log.warn("cannot save {s}: {t}", .{ file_name, err });
        s.failed(not_written);
        return .settled;
    };
    s.changed = .empty;
    s.save_failed = false;
    return .settled;
}

fn failed(s: *Store, why: []const u8) void {
    if (s.save_failed) return;
    s.warning = why;
    s.save_failed = true;
}

const Lock = struct {
    io: Io,
    file: Io.File,
    held: bool,

    fn tryAcquire(io: Io, dir: Io.Dir) !?Lock {
        const file = dir.createFile(io, lock_name, .{ .truncate = false }) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        const held = file.tryLock(io, .exclusive) catch |err| {
            log.info("saving without a lock: {t}", .{err});
            return .{ .io = io, .file = file, .held = false };
        };
        if (held) return .{ .io = io, .file = file, .held = true };
        file.close(io);
        return null;
    }

    fn release(l: Lock) void {
        if (l.held) l.file.unlock(l.io);
        l.file.close(l.io);
    }
};

fn openDir(gpa: Allocator, io: Io, env: *const std.process.Environ.Map) ?Io.Dir {
    const p = dirs.stateDir(gpa, os, dirs.envFromProcess(env)) catch |err| {
        log.warn("no state directory: {t}; nothing will be remembered", .{err});
        return null;
    };
    defer gpa.free(p);
    Io.Dir.cwd().createDirPath(io, p) catch |err| {
        log.warn("cannot create the state directory {f}: {t}", .{ text.escaped(p), err });
        return null;
    };
    return Io.Dir.cwd().openDir(io, p, .{ .iterate = true }) catch |err| {
        log.warn("cannot open the state directory {f}: {t}", .{ text.escaped(p), err });
        return null;
    };
}

fn load(io: Io, arena: Allocator, dir: Io.Dir, warning: *?[]const u8) State {
    var st = loadFile(io, arena, dir, file_name, warning);
    if (st.dir == null) {
        var only_logged: ?[]const u8 = null;
        st.dir = loadFile(io, arena, dir, legacy_file_name, &only_logged).dir;
        if (st.dir) |d| log.info("the launch directory {f} is from {s}", .{ text.escaped(d.path), legacy_file_name });
    }
    return st;
}

fn loadFile(io: Io, arena: Allocator, dir: Io.Dir, name: []const u8, warning: *?[]const u8) State {
    const obj = readObject(io, arena, dir, name, warning) catch |err| {
        log.warn("ignoring {s}: cannot read it: {t}", .{ name, err });
        warning.* = not_read;
        return .{};
    } orelse return .{};
    return .parse(arena, name, &obj);
}

fn readObject(io: Io, arena: Allocator, dir: Io.Dir, name: []const u8, warning: *?[]const u8) !?std.json.ObjectMap {
    const bytes = dir.readFileAlloc(io, name, arena, .limited(max_bytes)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |err| {
        if (err == error.OutOfMemory) return err;
        log.warn("ignoring {s}: it doesn't parse: {t}", .{ name, err });
        warning.* = not_json;
        return null;
    };
    const obj = switch (parsed) {
        .object => |o| o,
        else => {
            log.warn("ignoring {s}: it isn't an object", .{name});
            warning.* = not_json;
            return null;
        },
    };
    const v = obj.get("version") orelse .null;
    if (v != .integer or v.integer != version) {
        log.warn("ignoring {s}: unknown version", .{name});
        warning.* = file_name ++ " is from another remoo version";
        return null;
    }
    return obj;
}

fn merge(io: Io, gpa: Allocator, dir: Io.Dir, st: State, changed: Items) !void {
    var arena_state: ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var only_logged: ?[]const u8 = null;
    const old = try readObject(io, arena, dir, file_name, &only_logged);
    var obj = old orelse std.json.ObjectMap.empty;
    if (old == null) try obj.put(arena, "version", .{ .integer = version });
    const items: Items = if (old == null) .full else changed;
    inline for (comptime std.enums.values(State.Item)) |item| {
        if (items.contains(item)) try st.put(item, arena, &obj);
    }
    const json = try std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = obj }, .{ .whitespace = .indent_2 });
    try atomic.writeAtomic(io, dir, file_name, json, .{});
    log.debug("saved {s}", .{file_name});
}

pub fn saveForTest(gpa: Allocator, env: dirs.Env, st: State) !void {
    var d = try dirForTest(gpa, env);
    defer d.close(testing.io);
    try merge(testing.io, gpa, d, st, .full);
}

pub fn loadForTest(arena: Allocator, env: dirs.Env) !State {
    var d = try dirForTest(arena, env);
    defer d.close(testing.io);
    var warning: ?[]const u8 = null;
    return load(testing.io, arena, d, &warning);
}

fn dirForTest(gpa: Allocator, env: dirs.Env) !Io.Dir {
    const p = try dirs.stateDir(gpa, os, env);
    defer gpa.free(p);
    return Io.Dir.cwd().createDirPathOpen(testing.io, p, .{});
}

const testing = std.testing;
const logs = @import("../testing/logs.zig");
const tmp_mod = @import("../testing/tmp.zig");

fn ownDir(tmp: *const testing.TmpDir) !Io.Dir {
    return tmp.dir.openDir(testing.io, ".", .{ .iterate = true });
}

fn writeFile(dir: Io.Dir, name: []const u8, data: []const u8) !void {
    try dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
}

const Loaded = struct {
    arena: ArenaAllocator,
    st: State,

    fn from(dir: Io.Dir) Loaded {
        var l: Loaded = .{ .arena = .init(testing.allocator), .st = undefined };
        var warning: ?[]const u8 = null;
        l.st = load(testing.io, l.arena.allocator(), dir, &warning);
        return l;
    }

    fn path(l: *const Loaded) ?[]const u8 {
        return if (l.st.dir) |d| d.path else null;
    }
};

fn expectStr(want: ?[]const u8, got: ?[]const u8) !void {
    if (want) |w| return testing.expectEqualStrings(w, got orelse return error.TestExpectedEqual);
    try testing.expectEqual(null, got);
}

const abs = if (os == .windows) "C:\\roms" else "/roms";
const abs_rom = if (os == .windows) "C:\\roms\\Super Game (USA) 日本.sfc" else "/roms/Super Game (USA) 日本.sfc";
const abs_core = if (os == .windows) "C:\\cores\\snes9x.dll" else "/cores/snes9x.so";

inline fn js(comptime s: []const u8) []const u8 {
    return comptime blk: {
        var out: []const u8 = "\"";
        for (s) |c| out = out ++ if (c == '\\') "\\\\" else &[_]u8{c};
        break :blk out ++ "\"";
    };
}

test "round trip, one file and its lock, no temporaries left" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var s: Store = .init(testing.allocator, testing.io, try ownDir(&tmp));
    defer s.deinit();
    s.launched(abs, abs_rom, abs_core, 0);
    s.setAudio(.{ .volume_pct = 60, .muted = true }, 0);
    s.flush();
    var st: Loaded = .from(tmp.dir);
    defer st.arena.deinit();
    try expectStr(abs, st.path());
    try expectStr(abs_rom, st.st.last_rom.?.path);
    try expectStr(abs_core, st.st.last_rom.?.core);
    try testing.expectEqual(Audio{ .volume_pct = 60, .muted = true }, st.st.audio.?);
    try testing.expectEqual(@as(usize, 2), try tmp_mod.countEntries(tmp.dir));
}

test "play's launch keeps the browser's directory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s: Store = .init(testing.allocator, testing.io, try ownDir(&tmp));
    defer s.deinit();
    s.launched(abs, abs_rom, abs_core, 0);
    s.launched(null, abs_core, abs_core, 0);
    var st: Loaded = .from(tmp.dir);
    defer st.arena.deinit();
    try expectStr(abs, st.path());
    try expectStr(abs_core, st.st.last_rom.?.path);
}

test "a missing file loads nothing; garbage loads nothing" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "", "not json {", "[]", "{}", "{\"version\":2,\"dir\":" ++ js(abs) ++ "}", "{\"version\":true}" }) |data| {
        if (data.len > 0) try writeFile(tmp.dir, file_name, data);
        var st: Loaded = .from(tmp.dir);
        defer st.arena.deinit();
        try testing.expectEqual(State{}, st.st);
    }
}

test "a state file or directory that can't be used is told once, and so is a save that fails, again after one that worked" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for ([_]struct { ?[]const u8, ?[]const u8 }{
        .{ null, null },
        .{ "{\"version\":1}", null },
        .{ "not json {", "state.json contains invalid json" },
        .{ "{\"version\":2}", "state.json is from another remoo version" },
    }) |c| {
        if (c[0]) |data| try writeFile(tmp.dir, file_name, data);
        var s: Store = .init(testing.allocator, testing.io, try ownDir(&tmp));
        defer s.deinit();
        try expectStr(c[1], s.takeWarning());
        try expectStr(null, s.takeWarning());
    }

    var s: Store = .init(testing.allocator, testing.io, try ownDir(&tmp));
    defer s.deinit();
    _ = s.takeWarning();
    for (0..2) |_| {
        try tmp.dir.deleteFile(testing.io, file_name);
        try tmp.dir.createDir(testing.io, file_name, .default_dir);
        s.launched(abs, abs_rom, abs_core, 0);
        try expectStr("state.json cannot be written", s.takeWarning());
        s.launched(abs, abs_rom, abs_core, 0);
        try expectStr(null, s.takeWarning());
        try tmp.dir.deleteDir(testing.io, file_name);
        s.launched(abs, abs_rom, abs_core, 0);
        try expectStr(null, s.takeWarning());
    }

    var env: std.process.Environ.Map = .init(testing.allocator);
    defer env.deinit();
    var homeless: Store = .open(testing.allocator, testing.io, &env);
    defer homeless.deinit();
    try expectStr("state.json cannot be written", homeless.takeWarning());
}

test "an unusable field is dropped alone" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cases = [_][]const u8{
        "{\"version\":1,\"dir\":42,\"audio\":{\"volume_pct\":40,\"muted\":false}}",
        "{\"version\":1,\"dir\":\"relative/roms\",\"audio\":{\"volume_pct\":40,\"muted\":false},\"later\":true}",
        "{\"version\":1,\"dir\":[47,255],\"last_rom\":{\"path\":\"x\",\"core\":" ++ js(abs_core) ++ "},\"audio\":{\"volume_pct\":40,\"muted\":false}}",
        "{\"version\":1,\"last_rom\":{\"path\":" ++ js(abs_rom) ++ "},\"audio\":{\"volume_pct\":40,\"muted\":false}}",
    };
    for (cases) |data| {
        try writeFile(tmp.dir, file_name, data);
        var st: Loaded = .from(tmp.dir);
        defer st.arena.deinit();
        try testing.expectEqual(null, st.path());
        try testing.expectEqual(null, st.st.last_rom);
        try testing.expectEqual(Audio{ .volume_pct = 40, .muted = false }, st.st.audio.?);
    }
    for ([_][]const u8{ "{\"volume_pct\":101,\"muted\":false}", "{\"volume_pct\":50}", "{\"volume_pct\":-1,\"muted\":true}", "7" }) |a| {
        var buf: [256]u8 = undefined;
        try writeFile(tmp.dir, file_name, try std.mem.print(&buf, "{{\"version\":1,\"dir\":{s},\"audio\":{s}}}", .{ js(abs), a }));
        var st: Loaded = .from(tmp.dir);
        defer st.arena.deinit();
        try expectStr(abs, st.path());
        try testing.expectEqual(null, st.st.audio);
    }
}

test "browser-state.json gives the directory when state.json has none, and isn't written" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, legacy_file_name, "{\"version\":1,\"dir\":" ++ js(abs) ++ "}");
    var s: Store = .init(testing.allocator, testing.io, try ownDir(&tmp));
    defer s.deinit();
    try expectStr(abs, s.state.dir.?.path);
    s.setAudio(.{ .volume_pct = 20, .muted = false }, 0);
    s.flush();
    var st: Loaded = .from(tmp.dir);
    defer st.arena.deinit();
    try expectStr(abs, st.path());
    const old = try tmp.dir.readFileAlloc(testing.io, legacy_file_name, testing.allocator, .limited(1024));
    defer testing.allocator.free(old);
    try testing.expectEqualStrings("{\"version\":1,\"dir\":" ++ js(abs) ++ "}", old);
    try writeFile(tmp.dir, file_name, "{\"version\":1,\"dir\":" ++ js(abs ++ "2") ++ "}");
    var st2: Loaded = .from(tmp.dir);
    defer st2.arena.deinit();
    try expectStr(abs ++ "2", st2.path());
}

test "a path that isn't absolute or valid UTF-8 isn't remembered; the rest is" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s: Store = .init(testing.allocator, testing.io, try ownDir(&tmp));
    defer s.deinit();
    s.launched(abs, abs_rom, abs_core, 0);
    const bad = if (os == .windows) "C:\\roms\\\xff" else "/roms/\xff\xfe";
    s.launched(bad, "relative.sfc", abs_core, 0);
    var st: Loaded = .from(tmp.dir);
    defer st.arena.deinit();
    try expectStr(abs, st.path());
    try expectStr(abs_rom, st.st.last_rom.?.path);
}

test "audio: saved once, a second after the first unsaved change; nothing when unchanged" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s: Store = .init(testing.allocator, testing.io, try ownDir(&tmp));
    defer s.deinit();
    const ms = std.time.ns_per_ms;
    s.setAudio(.{ .volume_pct = 80, .muted = false }, 0);
    try testing.expectEqual(@as(?i96, audio_delay_ns), s.deadline());
    s.setAudio(.{ .volume_pct = 60, .muted = false }, 500 * ms);
    try testing.expectEqual(@as(?i96, audio_delay_ns), s.deadline());
    s.tick(999 * ms);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, file_name, .{}));
    s.tick(1000 * ms);
    try testing.expectEqual(null, s.deadline());
    {
        var st: Loaded = .from(tmp.dir);
        defer st.arena.deinit();
        try testing.expectEqual(Audio{ .volume_pct = 60, .muted = false }, st.st.audio.?);
    }
    s.setAudio(.{ .volume_pct = 60, .muted = false }, 2000 * ms);
    try testing.expectEqual(null, s.deadline());
    s.setAudio(.{ .volume_pct = 60, .muted = true }, 3000 * ms);
    s.flush();
    try testing.expectEqual(null, s.deadline());
    var st: Loaded = .from(tmp.dir);
    defer st.arena.deinit();
    try testing.expectEqual(Audio{ .volume_pct = 60, .muted = true }, st.st.audio.?);
}

test "startAudio: a number unmuted; last is the saved level, else full volume" {
    var s: Store = .init(testing.allocator, testing.io, null);
    try testing.expectEqual(Audio{ .volume_pct = 100, .muted = false }, s.startAudio(null));
    s.setAudio(.{ .volume_pct = 40, .muted = true }, 0);
    try testing.expectEqual(Audio{ .volume_pct = 40, .muted = true }, s.startAudio(null));
    try testing.expectEqual(Audio{ .volume_pct = 70, .muted = false }, s.startAudio(70));
    s.flush();
    s.deinit();
}

test "openIn sweeps stale temp files of state.json, then loads" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeFile(tmp.dir, file_name, "{\"version\":1,\"dir\":" ++ js(abs) ++ "}");
    var old = try atomic.createTemp(testing.io, tmp.dir, file_name);
    try old.close();
    {
        const f = try tmp.dir.openFile(testing.io, old.name(), .{ .mode = .read_write });
        defer f.close(testing.io);
        const two_hours_ago = Io.Timestamp.now(testing.io, .real).subDuration(.fromSeconds(2 * 60 * 60));
        try f.setTimestamps(testing.io, .{ .modify_timestamp = .{ .new = two_hours_ago } });
    }
    var s: Store = .openIn(testing.allocator, testing.io, try ownDir(&tmp));
    defer s.deinit();
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, old.name(), .{}));
    try expectStr(abs, s.state.dir.?.path);
}

test "every item comes back after saving and loading" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var full: State = .{};
    inline for (comptime std.enums.values(State.Item)) |item| @field(full, @tagName(item)) = State.Value(item).sample;
    try merge(testing.io, testing.allocator, tmp.dir, full, .full);
    var s: Store = .init(testing.allocator, testing.io, try ownDir(&tmp));
    defer s.deinit();
    try testing.expectEqualDeep(full, s.state);
}

fn open2(tmp: *const testing.TmpDir) !Store {
    return .init(testing.allocator, testing.io, try ownDir(tmp));
}

fn expectBoth(tmp: *const testing.TmpDir) !void {
    var st: Loaded = .from(tmp.dir);
    defer st.arena.deinit();
    try expectStr(abs_rom, st.st.last_rom.?.path);
    try testing.expectEqual(Audio{ .volume_pct = 20, .muted = false }, st.st.audio.?);
}

test "two stores that save different items both keep their change, in either order" {
    for ([_]bool{ true, false }) |rom_first| {
        for ([_]?[]const u8{ null, "{\"version\":1,\"audio\":{\"volume_pct\":90,\"muted\":true}}" }) |before| {
            var tmp = testing.tmpDir(.{});
            defer tmp.cleanup();
            if (before) |data| try writeFile(tmp.dir, file_name, data);
            var a = try open2(&tmp);
            defer a.deinit();
            var b = try open2(&tmp);
            defer b.deinit();
            if (rom_first) a.launched(abs, abs_rom, abs_core, 0);
            b.setAudio(.{ .volume_pct = 20, .muted = false }, 0);
            b.flush();
            if (!rom_first) a.launched(abs, abs_rom, abs_core, 0);
            try expectBoth(&tmp);
        }
    }
}

fn expectActive(want: ?[]const u8, cores: ActiveCores, console: catalog.Console) !void {
    const got = cores.get(console);
    try expectStr(want, if (got) |*c| c.slice() else null);
}

test "active cores: one store's choice counts at once in another that started earlier, and survives its saves" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var a = try open2(&tmp);
    defer a.deinit();
    var b = try open2(&tmp);
    defer b.deinit();
    try expectActive(null, b.activeCores(), .nes);
    a.setActiveCore(.nes, try .init("nestopia"), 0);
    try expectActive("nestopia", b.activeCores(), .nes);
    b.setAudio(.{ .volume_pct = 20, .muted = false }, 0);
    b.flush();
    b.launched(abs, abs_rom, abs_core, 0);
    b.setActiveCore(.gb, try .init("sameboy"), 0);
    for ([_]*const Store{ &a, &b }) |s| {
        try expectActive("nestopia", s.activeCores(), .nes);
        try expectActive("sameboy", s.activeCores(), .gb);
        try expectActive(null, s.activeCores(), .snes);
    }
    a.setActiveCore(.nes, null, 0);
    try expectActive(null, b.activeCores(), .nes);
    try expectActive("sameboy", b.activeCores(), .gb);
    try expectBoth(&tmp);
}

test "active cores: a choice that isn't saved yet counts in its own store; a file that is gone means no choice" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = try open2(&tmp);
    defer s.deinit();
    const other = (try Lock.tryAcquire(testing.io, tmp.dir)).?;
    s.setActiveCore(.nes, try .init("nestopia"), 0);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, file_name, .{}));
    try expectActive("nestopia", s.activeCores(), .nes);
    other.release();
    s.tick(retry_ns);
    try expectActive("nestopia", s.activeCores(), .nes);
    try tmp.dir.deleteFile(testing.io, file_name);
    try expectActive(null, s.activeCores(), .nes);

    var homeless: Store = .init(testing.allocator, testing.io, null);
    defer homeless.deinit();
    homeless.setActiveCore(.nes, try .init("nestopia"), 0);
    try expectActive("nestopia", homeless.activeCores(), .nes);
}

test "active cores: a bad value drops only that console" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "7", "\"../x\"", "\"\"", "null", "{}" }) |bad| {
        var buf: [256]u8 = undefined;
        try writeFile(tmp.dir, file_name, try std.mem.print(&buf, "{{\"version\":1,\"active_cores\":{{\"nes\":{s},\"gb\":\"sameboy\",\"n64\":\"x\"}},\"audio\":{{\"volume_pct\":20,\"muted\":false}}}}", .{bad}));
        var s = try open2(&tmp);
        defer s.deinit();
        try expectActive(null, s.activeCores(), .nes);
        try expectActive("sameboy", s.activeCores(), .gb);
        try testing.expectEqual(20, s.state.audio.?.volume_pct);
    }
    try writeFile(tmp.dir, file_name, "{\"version\":1,\"active_cores\":\"nestopia\"}");
    var s = try open2(&tmp);
    defer s.deinit();
    try testing.expectEqual(ActiveCores{}, s.activeCores());
}

test "readActiveCores: what is in the file, and no directory made when there is none" {
    if (os == .windows) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(root);
    const env: dirs.Env = .{ .home = root };
    try testing.expectEqual(ActiveCores{}, readActiveCores(testing.allocator, testing.io, env));
    try testing.expectEqual(@as(usize, 0), try tmp_mod.countEntries(tmp.dir));
    try testing.expectEqual(ActiveCores{}, readActiveCores(testing.allocator, testing.io, .{}));
    try saveForTest(testing.allocator, env, .{ .active_cores = .sample });
    try testing.expectEqual(ActiveCores.sample, readActiveCores(testing.allocator, testing.io, env));
}

test "what this version doesn't know stays in the file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFile(tmp.dir, file_name, "{\"version\":1,\"later\":{\"a\":[1,2.5,null]},\"audio\":7}");
    const lv = logs.quiet();
    defer logs.restore(lv);
    var s = try open2(&tmp);
    defer s.deinit();
    s.launched(null, abs_rom, abs_core, 0);
    const bytes = try tmp.dir.readFileAlloc(testing.io, file_name, testing.allocator, .limited(max_bytes));
    defer testing.allocator.free(bytes);
    const parsed = try std.json.parseFromSlice(struct {
        version: u8,
        later: struct { a: struct { u8, f64, ?u8 } },
        audio: u8,
        last_rom: struct { path: []const u8, core: []const u8 },
    }, testing.allocator, bytes, .{});
    defer parsed.deinit();
    try testing.expectEqual(.{ 1, 2.5, null }, parsed.value.later.a);
    try testing.expectEqual(7, parsed.value.audio);
    try testing.expectEqualStrings(abs_rom, parsed.value.last_rom.path);
}

test "a file that is gone or unusable is written anew with every item" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    for ([_]?[]const u8{ null, "not json {", "[]", "{\"version\":2,\"later\":1}" }) |data| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var s = try open2(&tmp);
        defer s.deinit();
        s.launched(abs, abs_rom, abs_core, 0);
        if (data) |bytes| try writeFile(tmp.dir, file_name, bytes) else try tmp.dir.deleteFile(testing.io, file_name);
        s.setAudio(.{ .volume_pct = 20, .muted = false }, 0);
        s.flush();
        try expectBoth(&tmp);
    }
}

test "a file that can't be read isn't replaced, and the change is saved once it can" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = try open2(&tmp);
    defer s.deinit();
    const big = try testing.allocator.alloc(u8, max_bytes + 1);
    defer testing.allocator.free(big);
    @memset(big, ' ');
    try writeFile(tmp.dir, file_name, big);
    s.launched(abs, abs_rom, abs_core, 0);
    try expectStr(not_written, s.takeWarning());
    try testing.expectEqual(big.len, (try tmp.dir.statFile(testing.io, file_name, .{})).size);
    try writeFile(tmp.dir, file_name, "{\"version\":1}");
    s.setAudio(.{ .volume_pct = 20, .muted = false }, 0);
    s.flush();
    try expectBoth(&tmp);
}

test "a held lock delays the save, warns once after five seconds, and the save follows its release" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = try open2(&tmp);
    defer s.deinit();
    const other = (try Lock.tryAcquire(testing.io, tmp.dir)).?;
    s.launched(abs, abs_rom, abs_core, 0);
    try testing.expectEqual(@as(?i96, retry_ns), s.deadline());
    s.setAudio(.{ .volume_pct = 20, .muted = false }, 0);
    try testing.expectEqual(@as(?i96, retry_ns), s.deadline());
    s.tick(busy_warning_ns - 1);
    try testing.expectEqual(@as(?i96, busy_warning_ns - 1 + retry_ns), s.deadline());
    try expectStr(null, s.takeWarning());
    s.tick(busy_warning_ns + retry_ns);
    try expectStr(stays_locked, s.takeWarning());
    s.tick(busy_warning_ns + 2 * retry_ns);
    try expectStr(null, s.takeWarning());
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, file_name, .{}));
    other.release();
    s.tick(busy_warning_ns + 3 * retry_ns);
    try testing.expectEqual(null, s.deadline());
    try expectBoth(&tmp);
}

test "flush gives up on a lock that stays held, and waits for one that is released" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s = try open2(&tmp);
    defer s.deinit();
    const other = (try Lock.tryAcquire(testing.io, tmp.dir)).?;
    s.launched(abs, abs_rom, abs_core, 0);
    s.setAudio(.{ .volume_pct = 20, .muted = false }, 0);
    s.flush_wait = .zero;
    try expectStr(stays_locked, s.saveNow());
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(testing.io, file_name, .{}));
    s.flush_wait = .fromSeconds(30);
    const releaser = try std.Thread.spawn(.{}, Lock.release, .{other});
    defer releaser.join();
    try expectStr(null, s.saveNow());
    try expectBoth(&tmp);
}
