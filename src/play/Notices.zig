const std = @import("std");
const text = @import("../term/text.zig");
const Level = @import("../ui/common.zig").Level;

const Notices = @This();

pub const kept = 16;

pub const Number = u64;

pub const Notice = struct {
    number: Number,
    level: Level,
    result: bool,
    text: []const u8,
};

const Entry = struct {
    level: Level = .info,
    result: bool = false,
    msg: text.Message(256) = .{},
};

entries: [kept]Entry = @splat(.{}),
last: Number = 0,

pub fn say(n: *Notices, level: Level, comptime fmt: []const u8, args: anytype) void {
    n.add(level, false, fmt, args);
}

pub fn sayResult(n: *Notices, level: Level, comptime fmt: []const u8, args: anytype) void {
    n.add(level, true, fmt, args);
}

fn add(n: *Notices, level: Level, result: bool, comptime fmt: []const u8, args: anytype) void {
    var raw: text.Message(256) = .{};
    raw.set(fmt, args);
    n.last += 1;
    const e = &n.entries[n.last % kept];
    e.level = level;
    e.result = result;
    e.msg.set("{f}", .{std.unicode.fmtUtf8(raw.message())});
}

pub fn after(n: *const Notices, heard: Number) ?Notice {
    if (heard >= n.last) return null;
    const number = @max(heard + 1, (n.last + 1) -| kept);
    const e = &n.entries[number % kept];
    return .{ .number = number, .level = e.level, .result = e.result, .text = e.msg.message() };
}

const testing = std.testing;

test "each notice is given once, in order, with its level; only the last ones are kept" {
    var n: Notices = .{};
    try testing.expectEqual(null, n.after(0));
    n.sayResult(.info, "Saved {s}", .{"a\xffb"});
    n.say(.err, "Can't save", .{});
    const first = n.after(0).?;
    try testing.expectEqualStrings("Saved a\u{FFFD}b", first.text);
    try testing.expect(first.level == .info and first.result);
    const second = n.after(first.number).?;
    try testing.expectEqualStrings("Can't save", second.text);
    try testing.expect(second.level == .err and !second.result);
    try testing.expectEqual(null, n.after(second.number));

    for (0..kept) |i| n.say(.info, "{d}", .{i});
    var heard = first.number;
    for (0..kept) |i| {
        const got = n.after(heard).?;
        var buf: [4]u8 = undefined;
        try testing.expectEqualStrings(try std.mem.print(&buf, "{d}", .{i}), got.text);
        heard = got.number;
    }
    try testing.expectEqual(null, n.after(heard));
}
