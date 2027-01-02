const std = @import("std");
const paths = @import("paths.zig");

pub const Dir = struct {
    path: []const u8,

    pub const sample: Dir = .{ .path = paths.sample };

    pub fn check(d: Dir) ?[]const u8 {
        return paths.problem(d.path);
    }

    pub fn jsonParseFromValue(_: std.mem.Allocator, v: std.json.Value, _: std.json.ParseOptions) !Dir {
        return if (v == .string) .{ .path = v.string } else error.UnexpectedToken;
    }

    pub fn jsonStringify(d: Dir, jw: anytype) !void {
        try jw.write(d.path);
    }
};
