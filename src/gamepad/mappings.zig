const std = @import("std");
const Io = std.Io;
const sdl = @import("sdl.zig");

const log = std.log.scoped(.gamepad);

pub const file_name = "gamecontrollerdb.txt";

const max_bytes = 8 << 20;
const max_line = 4096;

pub fn load(io: Io, gpa: std.mem.Allocator, path: []const u8) void {
    const text = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_bytes)) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return log.warn("cannot read {s}: {t}", .{ path, err }),
    };
    defer gpa.free(text);
    const counts = add(text, path);
    log.info("{s}: {d} mappings added, {d} bad lines, {d} for other platforms", .{ path, counts.added, counts.bad, counts.foreign });
}

const Counts = struct {
    added: usize = 0,
    bad: usize = 0,
    foreign: usize = 0,
};

fn add(text: []const u8, path: []const u8) Counts {
    var counts: Counts = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    var number: usize = 0;
    while (lines.next()) |raw| {
        number += 1;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        if (isForeign(line, sdl.platform())) {
            counts.foreign += 1;
            continue;
        }
        if (addLine(line)) |why| {
            counts.bad += 1;
            log.warn("{s}:{d}: bad mapping: {s}", .{ path, number, why });
        } else counts.added += 1;
    }
    return counts;
}

fn addLine(line: []const u8) ?[]const u8 {
    var buf: [max_line]u8 = undefined;
    const mapping = std.mem.printSentinel(&buf, "{s}", .{line}, 0) catch return "the line is too long";
    sdl.addMapping(mapping) catch return sdl.lastError();
    return null;
}

fn isForeign(line: []const u8, ours: []const u8) bool {
    const field = "platform:";
    const start = (std.mem.find(u8, line, field) orelse return false) + field.len;
    const end = std.mem.findScalarPos(u8, line, start, ',') orelse line.len;
    const name = line[start..end];
    if (std.ascii.eqlIgnoreCase(name, ours)) return false;
    const is_sdl2_macos = std.ascii.eqlIgnoreCase(name, "Mac OS X") and std.mem.eql(u8, ours, "macOS");
    return !is_sdl2_macos;
}

const testing = std.testing;
const logs = @import("../testing/logs.zig");

test "a line for another platform is foreign, under SDL2's and SDL3's names" {
    try testing.expect(!isForeign("03,Pad,a:b0,platform:macOS,", "macOS"));
    try testing.expect(!isForeign("03,Pad,a:b0,platform:Mac OS X,", "macOS"));
    try testing.expect(isForeign("03,Pad,a:b0,platform:Mac OS X,", "Linux"));
    try testing.expect(isForeign("03,Pad,a:b0,platform:Windows", "Linux"));
    try testing.expect(!isForeign("03,Pad,a:b0,platform:Linux", "Linux"));
    try testing.expect(!isForeign("03,Pad,a:b0,", "Linux"));
}

fn addsAroundBadLines() !void {
    try sdl.start(.virtual_only);
    defer sdl.stop();
    const long: [max_line]u8 = @splat('x');
    const text = "# a comment\r\n\r\n" ++
        "03000000341200007856000000000000,Mapped Pad,a:b0,b:b1,\r\n" ++
        "nonsense\n" ++
        "03000000341200007856000000000000,Elsewhere,a:b0,platform:Amiga,\n" ++
        long ++ "\n" ++
        "03000000341200007956000000000000,Last Pad,a:b0,b:b1,";
    const level = logs.quiet();
    defer logs.restore(level);
    try testing.expectEqual(Counts{ .added = 2, .bad = 2, .foreign = 1 }, add(text, "db.txt"));
}

test "a bad mapping line doesn't stop the ones after it" {
    try sdl.for_tests.onAnotherThread(addsAroundBadLines);
}

test "a file that isn't there is no error" {
    load(testing.io, testing.allocator, "no/such/" ++ file_name);
}
