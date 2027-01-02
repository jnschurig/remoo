const std = @import("std");
const Allocator = std.mem.Allocator;
const ObjectMap = std.json.ObjectMap;
const Dir = @import("dir.zig").Dir;
const LastRom = @import("last_rom.zig").LastRom;
const Audio = @import("audio.zig").Audio;
const ActiveCores = @import("active_cores.zig").ActiveCores;

const log = std.log.scoped(.state);

const State = @This();

dir: ?Dir = null,
last_rom: ?LastRom = null,
audio: ?Audio = null,
active_cores: ?ActiveCores = null,

pub const Item = std.meta.FieldEnum(State);

pub fn Value(comptime item: Item) type {
    return @typeInfo(@FieldType(State, @tagName(item))).optional.child;
}

comptime {
    const info = @typeInfo(State).@"struct";
    for (info.field_names, info.field_types) |name, F| {
        if (@typeInfo(F) != .optional) @compileError("State." ++ name ++ " must be optional: it may not be in the file");
        const T = @typeInfo(F).optional.child;
        if (!std.meta.hasFn(T, "check") or @TypeOf(T.check) != fn (T) ?[]const u8)
            @compileError("State." ++ name ++ ": " ++ @typeName(T) ++ " needs `pub fn check(" ++ @typeName(T) ++ ") ?[]const u8`, which says why a value is unusable");
    }
}

pub fn parse(arena: Allocator, file: []const u8, obj: *const ObjectMap) State {
    var st: State = .{};
    inline for (comptime std.enums.values(Item)) |item| {
        @field(st, @tagName(item)) = parseItem(item, arena, file, obj);
    }
    return st;
}

pub fn parseItem(comptime item: Item, arena: Allocator, file: []const u8, obj: *const ObjectMap) ?Value(item) {
    const v = obj.get(@tagName(item)) orelse return null;
    const parsed = std.json.parseFromValueLeaky(Value(item), arena, v, .{ .ignore_unknown_fields = true }) catch |err| {
        log.warn("{s}: ignoring {t}: {t}", .{ file, item, err });
        return null;
    };
    if (parsed.check()) |why| {
        log.warn("{s}: ignoring {t}: {s}", .{ file, item, why });
        return null;
    }
    return parsed;
}

pub fn put(st: *const State, comptime item: Item, arena: Allocator, obj: *ObjectMap) !void {
    const v = @field(st, @tagName(item)) orelse return;
    const json = try std.json.Stringify.valueAlloc(arena, v, .{ .emit_null_optional_fields = false });
    try obj.put(arena, @tagName(item), try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}));
}

pub fn clone(arena: Allocator, v: anytype) Allocator.Error!@TypeOf(v) {
    const T = @TypeOf(v);
    if (T == []const u8) return arena.dupe(u8, v);
    return switch (@typeInfo(T)) {
        .@"struct" => |info| {
            var copy = v;
            inline for (info.field_names) |name| @field(copy, name) = try clone(arena, @field(v, name));
            return copy;
        },
        .optional => if (v) |some| try clone(arena, some) else null,
        .pointer => @compileError("State can't copy a " ++ @typeName(T)),
        else => v,
    };
}
