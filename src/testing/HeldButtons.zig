const std = @import("std");
const testing = std.testing;
const client = @import("../control/client.zig");
const Instances = @import("Instances.zig");
const pty = @import("pty.zig");
const wait = @import("wait.zig");
const testcore = @import("testcore_spec");
const lr = @import("libretro");

const HeldButtons = @This();

pub const a: u16 = 1 << lr.RETRO_DEVICE_ID_JOYPAD_A;
pub const b: u16 = 1 << lr.RETRO_DEVICE_ID_JOYPAD_B;
pub const y: u16 = 1 << lr.RETRO_DEVICE_ID_JOYPAD_Y;

in: *const Instances,
want: u16,

pub fn act(h: *const HeldButtons) pty.Act {
    return .{ .ctx = h, .func = do };
}

fn do(ctx: *const anyopaque) anyerror!void {
    const h: *const HeldButtons = @ptrCast(@alignCast(ctx));
    try h.untilSeen();
}

pub fn untilSeen(h: *const HeldButtons) !void {
    var l = try h.in.list();
    defer l.deinit();
    var conn: client.Conn = try .open(testing.allocator, &l.entries[0].meta, wait.default_timeout);
    defer conn.close();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const d: wait.Deadline = .start(testing.io, "the core to see the buttons");
    while (true) : (try d.tick()) {
        const sram = (try conn.call(.read_ram, arena.allocator(), .{ .space = "save_ram", .addr = 0, .len = testcore.sram_size })).ok.data.bytes;
        if (testcore.sramButtons(sram, 0) == h.want) return;
    }
}
