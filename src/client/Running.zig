const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fs_path = @import("../fs/path.zig");
const reason = @import("../fs/reason.zig");
const layout = @import("../saves/layout.zig");
const registry = @import("../control/registry.zig");
const SameSaves = @import("../control/SameSaves.zig");

const log = std.log.scoped(.app);

const Running = @This();

place: SameSaves.Place,
sessions: []const registry.Metadata,

pub const Rom = struct {
    path: []const u8,
    core: []const u8,
    save_dir: ?[]const u8,
    cwd: []const u8,
};

pub fn find(arena: Allocator, io: Io, dir: Io.Dir, rom: Rom, except: ?registry.Id) Allocator.Error!Running {
    const place = try placeOf(arena, io, rom);
    const live = registry.list(arena, io, dir) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        log.warn("cannot look for sessions of this game: {s}", .{reason.of(err)});
        return .{ .place = place, .sessions = &.{} };
    };
    var found: std.ArrayList(registry.Metadata) = .empty;
    for (live.entries) |*e| {
        if (e.meta.ending or !place.isOf(&e.meta)) continue;
        if (except) |id| if (std.mem.eql(u8, &e.id, &id)) continue;
        try found.append(arena, e.meta);
    }
    return .{ .place = place, .sessions = found.items };
}

fn placeOf(arena: Allocator, io: Io, rom: Rom) Allocator.Error!SameSaves.Place {
    const path = try fs_path.join(arena, rom.cwd, rom.path, builtin.os.tag);
    return .{ .saves = try sramOf(arena, io, rom), .rom = try utf8(arena, path) };
}

fn sramOf(arena: Allocator, io: Io, rom: Rom) Allocator.Error!?[]const u8 {
    const save_dir = rom.save_dir orelse return null;
    const saved_as = layout.Rom.init(rom.path, .forRom(rom.path, rom.core)) catch return null;
    const path = try layout.existingSramPath(arena, io, save_dir, &saved_as) orelse return null;
    return try utf8(arena, path);
}

fn utf8(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    return arena.print("{f}", .{std.unicode.fmtUtf8(s)});
}

const testing = std.testing;
const Instances = @import("../testing/Instances.zig");
const rundir = @import("../control/rundir.zig");
const test_rom = @import("test_options").testcore_rom;

test "a ROM's live sessions are those that save to the same place, however the save directory is reached" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const root = Io.Dir.path.dirname(in.path).?;
    const saves = try Io.Dir.path.join(arena, &.{ root, "saves" });
    const cwd = try Io.Dir.cwd().realPathFileAlloc(testing.io, ".", arena);
    var runtime = (try rundir.open(arena, testing.io, in.env())).ok;
    defer runtime.deinit(arena, testing.io);
    const rom: Rom = .{ .path = test_rom, .core = "", .save_dir = saves, .cwd = cwd };

    try testing.expectEqual(0, (try find(arena, testing.io, runtime.dir, rom, null)).sessions.len);
    _ = try in.start(&.{ "--rom", test_rom, "--paused" });
    try testing.expectEqual(0, (try find(arena, testing.io, runtime.dir, rom, null)).sessions.len);
    const id = try in.start(&.{ "--rom", test_rom, "--paused", "--playable", "--saves.dir", saves });
    const found = try find(arena, testing.io, runtime.dir, rom, null);
    try testing.expectEqual(1, found.sessions.len);
    try testing.expectEqualStrings(&id, found.sessions[0].id);
    try testing.expectEqual(0, (try find(arena, testing.io, runtime.dir, rom, id)).sessions.len);

    var other = rom;
    other.save_dir = try Io.Dir.path.join(arena, &.{ root, "elsewhere" });
    try testing.expectEqual(0, (try find(arena, testing.io, runtime.dir, other, null)).sessions.len);
    other.save_dir = null;
    try testing.expectEqual(0, (try find(arena, testing.io, runtime.dir, other, null)).sessions.len);
    other = rom;
    other.path = "/elsewhere/testcore.rom";
    try testing.expectEqual(1, (try find(arena, testing.io, runtime.dir, other, null)).sessions.len);
    if (builtin.os.tag == .windows) return;
    const link = try Io.Dir.path.join(arena, &.{ root, "link" });
    try Io.Dir.cwd().symLink(testing.io, saves, link, .{ .is_directory = true });
    other = rom;
    other.save_dir = link;
    try testing.expectEqual(1, (try find(arena, testing.io, runtime.dir, other, null)).sessions.len);
}
