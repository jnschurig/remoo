const paths = @import("paths.zig");

pub const LastRom = struct {
    path: []const u8,
    core: []const u8,

    pub const sample: LastRom = .{ .path = paths.sample, .core = paths.sample };

    pub fn check(r: LastRom) ?[]const u8 {
        return paths.problem(r.path) orelse paths.problem(r.core);
    }
};
