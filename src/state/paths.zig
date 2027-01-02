const builtin = @import("builtin");
const path = @import("../fs/path.zig");

const os = builtin.os.tag;

pub const sample = if (os == .windows) "C:\\roms\\Super Game (USA) 日本.sfc" else "/roms/Super Game (USA) 日本.sfc";

pub fn problem(p: []const u8) ?[]const u8 {
    if (!path.isAbsolute(p, os)) return "a path isn't absolute";
    if (!path.storable(p, os)) return if (os == .windows) "a path isn't valid WTF-8" else "a path isn't valid UTF-8";
    return null;
}
