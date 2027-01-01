const std = @import("std");
const Io = std.Io;
const Warnings = @import("Warnings.zig");
const fs_reason = @import("../fs/reason.zig");
const sdl = @import("sdl.zig");

const log = std.log.scoped(.gamepad);

pub const file_name = "gamecontrollerdb.txt";

const max_bytes = 8 << 20;
const max_line = 4096;

pub fn load(io: Io, gpa: std.mem.Allocator, path: []const u8, warnings: *Warnings) void {
    const text = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(max_bytes)) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return warnings.add("Unreadable: {s} ({s})", .{ path, fs_reason.of(err) }),
    };
    defer gpa.free(text);
    const counts = add(text, path);
    log.info("{s}: {d} mappings added, {d} bad lines, {d} for other platforms", .{ path, counts.added, counts.bad, counts.foreign });
    if (counts.bad > 0) warnings.add("{s}: {d} bad line{s}", .{ file_name, counts.bad, if (counts.bad == 1) "" else "s" });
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
const tmp_path = @import("../testing/tmp.zig");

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
    var warnings: Warnings = .{};
    load(testing.io, testing.allocator, "no/such/" ++ file_name, &warnings);
    try testing.expectEqual(null, warnings.first());
}

fn warnsOnceForAFile() !void {
    try sdl.start(.virtual_only);
    defer sdl.stop();
    const level = logs.quiet();
    defer logs.restore(level);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: tmp_path.PathBuf = undefined;
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "# nothing\n", null },
        .{ "nonsense\n", "gamecontrollerdb.txt: 1 bad line" },
        .{ "nonsense\nmore\n", "gamecontrollerdb.txt: 2 bad lines" },
    }) |c| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = file_name, .data = c[0] });
        var warnings: Warnings = .{};
        load(testing.io, testing.allocator, tmp_path.tmpPath(&buf, &tmp, file_name), &warnings);
        const want = c[1] orelse {
            try testing.expectEqual(null, warnings.first());
            continue;
        };
        try testing.expectEqual(1, warnings.len);
        try testing.expectEqualStrings(want, warnings.first().?.message());
    }
    try tmp.dir.createDir(testing.io, "dir", .default_dir);
    var warnings: Warnings = .{};
    load(testing.io, testing.allocator, tmp_path.tmpPath(&buf, &tmp, "dir"), &warnings);
    try testing.expectStringStartsWith(warnings.first().?.message(), "Unreadable: ");
}

test "bad lines and a file that can't be read give one warning" {
    try sdl.for_tests.onAnotherThread(warnsOnceForAFile);
}
