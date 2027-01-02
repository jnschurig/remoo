const std = @import("std");
const max_controllers = @import("../controls/map.zig").max_controllers;
const Labels = @import("labels.zig").Labels;

const Ports = @This();

ports: [max_controllers]Port = @splat(.{}),

const Port = struct {
    taken: bool = false,
    last: ?Identity = null,
};

pub const Identity = struct {
    vendor: u16,
    product: u16,
    name: Text(128),
    serial: ?Text(64),
    labels: Labels,

    pub const Fields = struct {
        name: []const u8,
        vendor: u16 = 0,
        product: u16 = 0,
        serial: ?[]const u8 = null,
        labels: Labels = .positions,
    };

    pub fn init(f: Fields) Identity {
        const serial = f.serial orelse "";
        return .{
            .vendor = f.vendor,
            .product = f.product,
            .name = .init(f.name),
            .serial = if (serial.len > 0) .init(serial) else null,
            .labels = f.labels,
        };
    }

    fn same(a: *const Identity, b: *const Identity) bool {
        if (a.serial) |*x| if (b.serial) |*y| return x.eql(y);
        return a.vendor == b.vendor and a.product == b.product and a.name.eql(&b.name);
    }

    pub fn format(i: Identity, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{s} ({x:0>4}:{x:0>4})", .{ i.name.slice(), i.vendor, i.product });
    }
};

fn Text(comptime capacity: usize) type {
    return struct {
        bytes: [capacity]u8,
        len: usize,

        const Self = @This();

        fn init(text: []const u8) Self {
            var t: Self = .{ .bytes = undefined, .len = @min(text.len, capacity) };
            @memcpy(t.bytes[0..t.len], text[0..t.len]);
            return t;
        }

        pub fn slice(t: *const Self) []const u8 {
            return t.bytes[0..t.len];
        }

        fn eql(a: *const Self, b: *const Self) bool {
            return std.mem.eql(u8, a.slice(), b.slice());
        }
    };
}

pub fn connect(p: *Ports, identity: Identity) ?u8 {
    const n = p.lastOf(&identity) orelse p.lowestFree() orelse return null;
    p.ports[n] = .{ .taken = true, .last = identity };
    return n;
}

pub fn disconnect(p: *Ports, n: u8) void {
    std.debug.assert(p.ports[n].taken);
    p.ports[n].taken = false;
}

fn lastOf(p: *const Ports, identity: *const Identity) ?u8 {
    for (&p.ports, 0..) |*port, n| {
        if (port.taken) continue;
        if (port.last) |*last| if (last.same(identity)) return @intCast(n);
    }
    return null;
}

fn lowestFree(p: *const Ports) ?u8 {
    for (&p.ports, 0..) |*port, n| if (!port.taken) return @intCast(n);
    return null;
}

const testing = std.testing;

const dualsense: Identity = .init(.{ .name = "DualSense", .vendor = 0x54c, .product = 0xce6, .serial = "aa-01" });
const dualsense_2: Identity = .init(.{ .name = "DualSense", .vendor = 0x54c, .product = 0xce6, .serial = "aa-02" });
const xbox: Identity = .init(.{ .name = "Xbox", .vendor = 0x45e, .product = 0xb13 });
const generic: Identity = .init(.{ .name = "USB Gamepad", .vendor = 0x79, .product = 0x11 });

test "each gamepad takes the lowest free number" {
    var p: Ports = .{};
    try testing.expectEqual(0, p.connect(dualsense));
    try testing.expectEqual(1, p.connect(xbox));
    try testing.expectEqual(2, p.connect(dualsense_2));
    p.disconnect(1);
    try testing.expectEqual(1, p.connect(generic));
}

test "a gamepad that returns gets its old number, unless another took it" {
    var p: Ports = .{};
    _ = p.connect(dualsense);
    _ = p.connect(xbox);
    p.disconnect(0);
    p.disconnect(1);
    try testing.expectEqual(1, p.connect(xbox));
    try testing.expectEqual(0, p.connect(generic));
    try testing.expectEqual(2, p.connect(dualsense));
    p.disconnect(0);
    p.disconnect(2);
    try testing.expectEqual(2, p.connect(dualsense));
}

test "a serial number tells two of one model apart" {
    var p: Ports = .{};
    _ = p.connect(dualsense);
    _ = p.connect(dualsense_2);
    p.disconnect(0);
    p.disconnect(1);
    try testing.expectEqual(1, p.connect(dualsense_2));
    try testing.expectEqual(0, p.connect(dualsense));
}

test "two of one model without serial numbers get the two numbers they had" {
    var p: Ports = .{};
    try testing.expectEqual(0, p.connect(xbox));
    try testing.expectEqual(1, p.connect(xbox));
    p.disconnect(1);
    try testing.expectEqual(1, p.connect(xbox));
    p.disconnect(0);
    p.disconnect(1);
    try testing.expectEqual(0, p.connect(xbox));
    try testing.expectEqual(1, p.connect(xbox));
}

test "the same ids under another name are another gamepad" {
    const other: Identity = .init(.{ .name = "Arcade Stick", .vendor = 0x79, .product = 0x11 });
    var p: Ports = .{};
    _ = p.connect(xbox);
    _ = p.connect(generic);
    p.disconnect(0);
    p.disconnect(1);
    try testing.expectEqual(0, p.connect(other));
    try testing.expectEqual(1, p.connect(generic));
}

test "a gamepad beyond the last number gets none until one is free" {
    var p: Ports = .{};
    for (0..max_controllers) |n| try testing.expectEqual(@as(u8, @intCast(n)), p.connect(xbox));
    try testing.expectEqual(null, p.connect(generic));
    p.disconnect(5);
    try testing.expectEqual(5, p.connect(generic));
}

test "an identity prints without its serial number, and long texts are cut" {
    try testing.expectFmt("DualSense (054c:0ce6)", "{f}", .{dualsense});
    const text: [300]u8 = @splat('n');
    const long: Identity = .init(.{ .name = &text, .serial = &text });
    try testing.expectEqual(128, long.name.slice().len);
    try testing.expect(long.same(&long));
    try testing.expectEqual(null, Identity.init(.{ .name = "x", .serial = "" }).serial);
}
