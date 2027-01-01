const std = @import("std");
const text = @import("../term/text.zig");
const Kind = @import("../ui/common.zig").Kind;

const Notices = @This();

pub const kept = 16;

pub const Number = u64;

pub const Notice = struct {
    number: Number,
    kind: Kind,
    text: []const u8,
};

const Entry = struct {
    kind: Kind = .news,
    msg: text.Message(256) = .{},
};

entries: [kept]Entry = @splat(.{}),
last: Number = 0,

pub fn say(n: *Notices, kind: Kind, comptime fmt: []const u8, args: anytype) void {
    var raw: text.Message(256) = .{};
    raw.set(fmt, args);
    n.last += 1;
    const e = &n.entries[n.last % kept];
    e.kind = kind;
    e.msg.set("{f}", .{std.unicode.fmtUtf8(raw.message())});
}

pub fn after(n: *const Notices, heard: Number) ?Notice {
    if (heard >= n.last) return null;
    const number = @max(heard + 1, (n.last + 1) -| kept);
    const e = &n.entries[number % kept];
    return .{ .number = number, .kind = e.kind, .text = e.msg.message() };
}

const testing = std.testing;

test "each notice is given once, in order, with its kind; only the last ones are kept" {
    var n: Notices = .{};
    try testing.expectEqual(null, n.after(0));
    n.say(.result, "Saved {s}", .{"a\xffb"});
    n.say(.err, "Can't save", .{});
    const first = n.after(0).?;
    try testing.expectEqualStrings("Saved a\u{FFFD}b", first.text);
    try testing.expectEqual(.result, first.kind);
    const second = n.after(first.number).?;
    try testing.expectEqualStrings("Can't save", second.text);
    try testing.expectEqual(.err, second.kind);
    try testing.expectEqual(null, n.after(second.number));

    for (0..kept) |i| n.say(.news, "{d}", .{i});
    var heard = first.number;
    for (0..kept) |i| {
        const got = n.after(heard).?;
        var buf: [4]u8 = undefined;
        try testing.expectEqualStrings(try std.mem.print(&buf, "{d}", .{i}), got.text);
        heard = got.number;
    }
    try testing.expectEqual(null, n.after(heard));
}
