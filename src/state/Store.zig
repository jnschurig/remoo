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

const log = std.log.scoped(.state);
const os = builtin.os.tag;

const Store = @This();

const file_name = "state.json";
const legacy_file_name = "browser-state.json";
const version = 1;

const max_bytes = 64 * 1024;

const audio_delay_ns: i96 = std.time.ns_per_s;

const not_json = file_name ++ " contains invalid json";
pub const not_written = file_name ++ " cannot be written";

io: Io,
gpa: Allocator,
dir: ?Io.Dir,
state: State = .{},
arenas: std.EnumArray(State.Item, ArenaAllocator),
save_at: ?i96 = null,
save_failed: bool = false,
warning: ?[]const u8 = null,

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

pub fn launched(s: *Store, dir: ?[]const u8, rom: []const u8, core: []const u8) void {
    if (dir) |d| s.keep(.dir, .{ .path = d });
    s.keep(.last_rom, .{ .path = rom, .core = core });
    s.save();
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
}

pub fn setAudio(s: *Store, a: Audio, now: i96) void {
    if (s.state.audio) |old| if (std.meta.eql(old, a)) return;
    s.keep(.audio, a);
    if (s.save_at == null) s.save_at = now + audio_delay_ns;
}

pub fn deadline(s: *const Store) ?i96 {
    return s.save_at;
}

pub fn tick(s: *Store, now: i96) void {
    const at = s.save_at orelse return;
    if (now >= at) s.save();
}

pub fn flush(s: *Store) void {
    if (s.save_at != null) s.save();
}

fn save(s: *Store) void {
    s.save_at = null;
    const d = s.dir orelse return;
    write(s.io, s.gpa, d, s.state) catch |err| {
        log.warn("cannot save {s}: {t}", .{ file_name, err });
        if (!s.save_failed) s.warning = not_written;
        s.save_failed = true;
        return;
    };
    s.save_failed = false;
}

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

pub fn load(io: Io, arena: Allocator, dir: Io.Dir, warning: *?[]const u8) State {
    var st = loadFile(io, arena, dir, file_name, warning);
    if (st.dir == null) {
        var only_logged: ?[]const u8 = null;
        st.dir = loadFile(io, arena, dir, legacy_file_name, &only_logged).dir;
        if (st.dir) |d| log.info("the launch directory {f} is from {s}", .{ text.escaped(d.path), legacy_file_name });
    }
    return st;
}

fn loadFile(io: Io, arena: Allocator, dir: Io.Dir, name: []const u8, warning: *?[]const u8) State {
    const bytes = dir.readFileAlloc(io, name, arena, .limited(max_bytes)) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => {
            log.warn("ignoring {s}: cannot read it: {t}", .{ name, err });
            warning.* = file_name ++ " cannot be read";
            return .{};
        },
    };
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{}) catch |err| {
        log.warn("ignoring {s}: it doesn't parse: {t}", .{ name, err });
        warning.* = not_json;
        return .{};
    };
    const obj = switch (parsed) {
        .object => |o| o,
        else => {
            log.warn("ignoring {s}: it isn't an object", .{name});
            warning.* = not_json;
            return .{};
        },
    };
    const v = obj.get("version") orelse .null;
    if (v != .integer or v.integer != version) {
        log.warn("ignoring {s}: unknown version", .{name});
        warning.* = file_name ++ " is from another remoo version";
        return .{};
    }
    return .parse(arena, name, &obj);
}

pub fn write(io: Io, gpa: Allocator, dir: Io.Dir, st: State) !void {
    var arena_state: ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var obj: std.json.ObjectMap = .empty;
    try obj.put(arena, "version", .{ .integer = version });
    inline for (comptime std.enums.values(State.Item)) |item| try st.put(item, arena, &obj);
    const json = try std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = obj }, .{ .whitespace = .indent_2 });
    try atomic.writeAtomic(io, dir, file_name, json, .{});
    log.debug("saved {s}", .{file_name});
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

test "round trip, one file, no temporaries left" {
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var s: Store = .init(testing.allocator, testing.io, try ownDir(&tmp));
    defer s.deinit();
    s.launched(abs, abs_rom, abs_core);
    s.setAudio(.{ .volume_pct = 60, .muted = true }, 0);
    s.flush();
    var st: Loaded = .from(tmp.dir);
    defer st.arena.deinit();
    try expectStr(abs, st.path());
    try expectStr(abs_rom, st.st.last_rom.?.path);
    try expectStr(abs_core, st.st.last_rom.?.core);
    try testing.expectEqual(Audio{ .volume_pct = 60, .muted = true }, st.st.audio.?);
    try testing.expectEqual(@as(usize, 1), try tmp_mod.countEntries(tmp.dir));
}

test "play's launch keeps the browser's directory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var s: Store = .init(testing.allocator, testing.io, try ownDir(&tmp));
    defer s.deinit();
    s.launched(abs, abs_rom, abs_core);
    s.launched(null, abs_core, abs_core);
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
        s.launched(abs, abs_rom, abs_core);
        try expectStr("state.json cannot be written", s.takeWarning());
        s.launched(abs, abs_rom, abs_core);
        try expectStr(null, s.takeWarning());
        try tmp.dir.deleteDir(testing.io, file_name);
        s.launched(abs, abs_rom, abs_core);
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
    s.launched(abs, abs_rom, abs_core);
    const bad = if (os == .windows) "C:\\roms\\\xff" else "/roms/\xff\xfe";
    s.launched(bad, "relative.sfc", abs_core);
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
    try write(testing.io, testing.allocator, tmp.dir, full);
    var s: Store = .init(testing.allocator, testing.io, try ownDir(&tmp));
    defer s.deinit();
    try testing.expectEqualDeep(full, s.state);
}
