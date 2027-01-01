const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const Reader = @import("../gamepad/Reader.zig");
const Instances = @import("Instances.zig");

const TestPads = @This();

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

in: *const Instances,
env: [:0]u8,
file: Io.File,

pub fn init(in: *const Instances) !TestPads {
    const env = try testing.allocator.printSentinel(Reader.Source.env_name ++ "={s}/pads", .{Io.Dir.path.dirname(in.path).?}, 0);
    errdefer testing.allocator.free(env);
    const path = env[Reader.Source.env_name.len + 1 ..];
    try testing.expectEqual(0, mkfifo(path, 0o600));
    return .{ .in = in, .env = env, .file = try Io.Dir.cwd().openFile(testing.io, path, .{ .mode = .read_write }) };
}

pub fn deinit(p: *const TestPads) void {
    p.file.close(testing.io);
    testing.allocator.free(p.env);
}

pub fn write(p: *const TestPads, lines: []const u8) !void {
    try p.file.writeStreamingAll(testing.io, lines);
}
